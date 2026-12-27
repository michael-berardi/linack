// SPDX-License-Identifier: Apache-2.0
// A small YAML reader for Compose. Scalars stay strings: 080, no, 1:2 and
// tags containing colons must survive a round trip to a command argument.
use serde_json::{json, Value};
use std::collections::HashMap;
use std::process::{Command, Stdio};
use crate::{Args, builder, oci, util};

fn split(text: &str, sep: char) -> Vec<String> {
    let mut parts = Vec::new();
    let mut current = String::new();
    let mut quote = ' ';
    let mut depth = 0;
    let mut escape = false;
    let mut space = true;
    for c in text.chars() {
        if escape { escape = false; }
        else if quote != ' ' {
            if c == quote { quote = ' '; }
            else if quote == '"' && c == '\\' { escape = true; }
        } else if c == '\'' || c == '"' { quote = c; }
        else if c == '[' || c == '{' { depth += 1; }
        else if c == ']' || c == '}' { depth -= 1; }
        else if c == '#' && space { break; }
        else if depth == 0 && c == sep {
            parts.push(current.trim().to_string()); current.clear(); space = true; continue;
        }
        current.push(c); space = c == ' ' || c == '\t';
    }
    parts.push(current.trim().to_string());
    parts
}

fn unquote(x: &str) -> String {
    if x.len() > 1 && x.starts_with("'") && x.ends_with("'") {
        return x[1..x.len()-1].replace("''", "'");
    }
    if x.starts_with("\"") && x.ends_with("\"") {
        if let Ok(s) = serde_json::from_str::<String>(x) { return s; }
    }
    x.to_string()
}

fn scalar(x: &str, vars: &HashMap<String,String>, depth: usize) -> Result<Value,String> {
    if depth > 64 { return Err("too many levels of YAML".to_string()); }
    let array = x.starts_with("[") && x.ends_with("]");
    if array || (x.starts_with("{") && x.ends_with("}")) {
        let mut list = Vec::new(); let mut map = json!({});
        for item in split(&x[1..x.len()-1], ',') {
            if item.is_empty() { continue; }
            if array { list.push(scalar(item.as_str(), vars, depth+1)?); }
            else {
                let (key, val) = item.split_once(':').ok_or(format!("invalid flow mapping {}", item))?;
                map[unquote(key.trim()).as_str()] = scalar(val.trim(), vars, depth+1)?;
            }
        }
        return Ok(if array { Value::Array(list) } else { map });
    }
    let text = unquote(x);
    if x.starts_with("'") { return Ok(json!(text)); }
    // Expand after parsing: an interpolated value never changes YAML structure.
    let mut values = vars.clone();
    for suffix in text.split('$').skip(1) {
        let tail = suffix.trim_start_matches('{');
        let key: String = tail.chars().take_while(|c| c.is_ascii_alphanumeric() || *c == '_').collect();
        if let Ok(v) = std::env::var(key.as_str()) { values.insert(key,v); }
    }
    let value = builder::expand(text.replace("$$", "\\$").as_str(), &values);
    Ok(json!(value))
}

fn block(lines: &Vec<(usize,String)>, pos: &mut usize, vars: &HashMap<String,String>, depth: usize) -> Result<Value,String> {
    if depth > 64 { return Err("too many levels of YAML".to_string()); }
    let indent = lines[*pos].0;
    let array = lines[*pos].1.starts_with("- ");
    let mut map = json!({}); let mut list = Vec::new();
    while *pos < lines.len() && lines[*pos].0 == indent {
        let line = lines[*pos].1.clone();
        if line.starts_with("- ") != array { break; }
        *pos += 1;
        if array { list.push(scalar(line[2..].trim(), vars, depth+1)?); continue; }
        let (key, rest) = line.split_once(':').ok_or(format!("expected key: value, got {}",line))?;
        let key = unquote(key.trim()); let rest = rest.trim();
        if !map[key.as_str()].is_null() { return Err(format!("duplicate key: {}", key)); }
        let child = *pos < lines.len() && (lines[*pos].0 > indent || (lines[*pos].0 == indent && lines[*pos].1.starts_with("- ")));
        let val = if rest.is_empty() {
            if child { block(lines, pos, vars, depth+1)? } else { Value::Null }
        } else if ["|", "|-", ">", ">-"].contains(&rest) {
            let mut body = Vec::new();
            while *pos < lines.len() && lines[*pos].0 > indent { body.push(lines[*pos].1.clone()); *pos += 1; }
            scalar(body.join(if rest.starts_with("|") {"\n"} else {" "}).as_str(),vars,depth+1)?
        } else { scalar(rest, vars, depth+1)? };
        map[key.as_str()] = val;
    }
    Ok(if array { Value::Array(list) } else { map })
}

fn parse(text: &str, vars: &HashMap<String,String>) -> Result<Value,String> {
    let mut lines = Vec::new();
    for raw in text.lines() {
        let line = split(raw.trim_start(), '\0')[0].clone();
        if line.is_empty() || line == "---" || line == "..." { continue; }
        lines.push((raw.len() - raw.trim_start().len(), line));
    }
    if lines.is_empty() { return Err("empty compose file".to_string()); }
    let mut pos = 0;
    let result = block(&lines, &mut pos, vars, 0)?;
    if pos < lines.len() { return Err(format!("invalid indentation near {}", lines[pos].1)); }
    if !result["services"].is_object() { return Err("compose needs a services map".to_string()); }
    Ok(result)
}

fn strings(v: &Value) -> Vec<String> {
    if let Some(x) = v.as_str() { return vec![x.to_string()]; }
    if let Some(a) = v.as_array() { return a.iter().filter_map(|s| s.as_str().map(|x| x.to_string())).collect(); }
    if let Some(o) = v.as_object() { return o.keys().cloned().collect(); }
    Vec::new()
}

fn argv(v: &Value) -> Vec<String> {
    if let Some(s) = v.as_str() { builder::words(s) } else { strings(v) }
}

fn flag(args: &mut Vec<String>, option: &str, value: &str) {
    args.push(option.to_string()); args.push(value.to_string());
}

fn pairs(v: &Value, args: &mut Vec<String>, option: &str, join: &str) {
    for k in strings(v) {
        if let Some(value) = v[k.as_str()].as_str() { flag(args, option, format!("{}{}{}", k,join,value).as_str()); }
        else { flag(args, option, k.as_str()); }
    }
}

fn absolute(base: &str, path: &str) -> String {
    if path.starts_with("/") || path.starts_with("~/") { path.to_string() } else { format!("{}/{}",base,path) }
}

fn truth(v: &Value) -> bool { ["true", "1", "yes", "on"].contains(&v.as_str().unwrap_or("")) }

fn visit(services: &Value, name: &str, order: &mut Vec<String>, stack: &mut Vec<String>) -> Result<(),String> {
    if order.contains(&name.to_string()) { return Ok(()); }
    if stack.contains(&name.to_string()) || stack.len() > 128 { return Err(format!("dependency cycle at {}", name)); }
    if !util::plain_name(name) || !services[name].is_object() { return Err(format!("invalid or unknown service: {}", name)); }
    stack.push(name.to_string());
    for dep in strings(&services[name]["depends_on"]) { visit(services, dep.as_str(), order, stack)?; }
    stack.pop(); order.push(name.to_string()); Ok(())
}

struct Project { name: String, dir: String, cfg: Value }

impl Project {
    fn container(&self, svc: &str) -> String { format!("{}-{}-1",self.name,svc) }
    fn image(&self, name: &str) -> String {
        self.cfg["services"][name]["image"].as_str().map(|s| s.to_string()).unwrap_or(format!("{}-{}", self.name,name))
    }
    fn resource(&self, kind: &str, key: &str, create: bool) -> Result<String,String> {
        let cfg = &self.cfg[format!("{}s", kind).as_str()][key];
        let external = truth(&cfg["external"]);
        let id = cfg["name"].as_str().map(|s| s.to_string()).unwrap_or(if external { key.to_string() } else { format!("{}_{}",self.name,key) });
        if create { crate::resource(kind,id.as_str(), !external)?; }
        Ok(id)
    }
    fn build(&self, name: &str) -> Result<(),String> {
        let build = &self.cfg["services"][name]["build"];
        if build.is_null() { return Ok(()); }
        let context = absolute(self.dir.as_str(),build.as_str().unwrap_or(build["context"].as_str().unwrap_or(".")));
        let mut args = crate::row(&["build", "-t",self.image(name).as_str()]);
        if let Some(file) = build["dockerfile"].as_str() { flag(&mut args,"-f",absolute(context.as_str(),file).as_str()); }
        if let Some(target) = build["target"].as_str() { flag(&mut args,"--target",target); }
        pairs(&build["args"], &mut args, "--build-arg", "=");
        args.push(context);
        // A build owns its cold VM; do not keep a VM listener across builds.
        let exe = std::env::current_exe().map_err(|e| e.to_string())?;
        let status = Command::new(exe).args(&args).status().map_err(|e| e.to_string())?;
        if !status.success() { return Err(format!("build of {} failed",name)); }
        Ok(())
    }
    fn launch(&self, name: &str) -> Result<(),String> {
        let svc = &self.cfg["services"][name];
        if svc["image"].is_null() && svc["build"].is_null() { return Err(format!("{} needs image or build",name)); }
        let mut args = crate::row(&["-d", "--name", self.container(name).as_str(), "--network-alias", name]);
        let mut networks = strings(&svc["networks"]);
        if networks.is_empty() { networks.push("default".to_string()); }
        for n in networks {
            flag(&mut args, "--network",self.resource("network",n.as_str(),true)?.as_str());
            for a in strings(&svc["networks"][n.as_str()]["aliases"]) { flag(&mut args,"--network-alias",a.as_str()); }
        }
        for (key, opt) in [("hostname","--hostname"),("user","--user"),("working_dir","--workdir"),("restart","--restart"),("shm_size","--shm-size"),("mem_limit","--memory"),("cpus","--cpus"),("pids_limit","--pids-limit"),("platform","--platform")] {
            if let Some(v) = svc[key].as_str() { flag(&mut args,opt,v); }
        }
        let hc=&svc["healthcheck"];
        if truth(&hc["disable"]) {args.push("--no-healthcheck".to_string());}
        else if hc.is_object() {
            if let Some(cmd)=hc["test"].as_str() {flag(&mut args,"--health-cmd",cmd);}
            else if hc["test"].is_array() {flag(&mut args,"--health-test",hc["test"].to_string().as_str());}
            for (k,opt) in [("interval","--health-interval"),("timeout","--health-timeout"),("retries","--health-retries"),("start_period","--health-start-period")] {
                if let Some(v)=hc[k].as_str() {flag(&mut args,opt,v);}
            }
        }
        if truth(&svc["read_only"]) { args.push("--read-only".to_string()); }
        if truth(&svc["init"]) { args.push("--init".to_string()); }
        for f in strings(&svc["env_file"]) { flag(&mut args,"--env-file",absolute(self.dir.as_str(),f.as_str()).as_str()); }
        pairs(&svc["labels"],&mut args,"--label","=");
        for dns in strings(&svc["dns"]) {flag(&mut args,"--dns",dns.as_str());}
        pairs(&svc["environment"],&mut args,"-e","=");
        pairs(&svc["extra_hosts"],&mut args,"--add-host",":");
        for p in strings(&svc["ports"]) { flag(&mut args,"-p",p.as_str()); }
        for t in strings(&svc["tmpfs"]) { flag(&mut args,"--tmpfs",t.as_str()); }
        for volume in strings(&svc["volumes"]) {
            let (src,rest) = volume.split_once(':').ok_or(format!("expected source:target in {}",volume))?;
            let host = if util::plain_name(src) { self.resource("volume",src,true)? } else { absolute(self.dir.as_str(),src) };
            flag(&mut args,"-v",format!("{}:{}",host,rest).as_str());
        }
        let entry = argv(&svc["entrypoint"]);
        if !svc["entrypoint"].is_null() { flag(&mut args,"--entrypoint",entry.first().cloned().unwrap_or(String::new()).as_str()); }
        args.push(self.image(name));
        for a in entry.into_iter().skip(1) { args.push(a); }
        for a in argv(&svc["command"]) { args.push(a); }
        if crate::run(&args)? != 0 { return Err(format!("{} failed to start",name)); }
        Ok(())
    }
    fn healthy(&self, name: &str) -> Result<(),String> {
        let hc = &self.cfg["services"][name]["healthcheck"];
        let mut check = if hc.is_null() {
            oci::find_any(self.image(name).as_str(), "")?.and_then(|i| i.settings.healthcheck).unwrap_or_default()
        } else {
            let mut h = oci::Healthcheck::default();
            h.test = if let Some(s) = hc["test"].as_str() { crate::row(&["CMD-SHELL",s]) } else { strings(&hc["test"]) };
            h.interval_ns = builder::duration_ns(hc["interval"].as_str().unwrap_or("1s"))?;
            h.timeout_ns = builder::duration_ns(hc["timeout"].as_str().unwrap_or("10s"))?;
            h.start_period_ns = builder::duration_ns(hc["start_period"].as_str().unwrap_or("0s"))?;
            h.retries = hc["retries"].as_str().unwrap_or("3").parse::<i64>().unwrap_or(3); h
        };
        if truth(&hc["disable"]) || check.test.len() < 2 { return Err(format!("{} has no healthcheck",name)); }
        let kind = check.test.remove(0);
        if kind == "CMD-SHELL" { check.test = crate::row(&["sh","-c",check.test.join(" ").as_str()]); }
        else if kind != "CMD" { return Err("invalid healthcheck test".to_string()); }
        let start = std::time::Instant::now();
        let mut failures = 0;
        let exe = std::env::current_exe().map_err(|e| e.to_string())?;
        loop {
            let mut child = Command::new(&exe).arg("exec").arg(self.container(name)).args(&check.test).stdout(Stdio::null()).stderr(Stdio::null()).spawn().map_err(|e| e.to_string())?;
            let attempt = std::time::Instant::now();
            loop {
                if let Some(status) = child.try_wait().map_err(|e| e.to_string())? {
                    if status.success() { return Ok(()); }
                    break;
                }
                if attempt.elapsed().as_nanos() as u64 > if check.timeout_ns > 0 { check.timeout_ns } else { 30000000000 } {
                    let _ = child.kill(); let _ = child.wait(); break;
                }
                std::time::sleep_ms(20);
            }
            if start.elapsed().as_nanos() as u64 >= check.start_period_ns { failures += 1; }
            if failures >= if check.retries > 0 { check.retries } else { 3 } { return Err(format!("service {} is unhealthy", name)); }
            std::time::sleep_ms(if check.interval_ns > 0 { (check.interval_ns / 1000000) as i64 } else { 1000 });
        }
    }
    fn logs(&self, order: &Vec<String>, follow: bool) -> Result<i32,String> {
        let mut jobs = Vec::new();
        for svc in order {
            let name = self.container(svc.as_str());
            jobs.push(std::thread::spawn(move || {
                let mut args = vec![name];
                if follow { args.push("--follow".to_string()); }
                crate::logs(&args)
            }));
        }
        for j in jobs { j.join().map_err(|_| "failed to read logs".to_string())??; }
        Ok(0)
    }
}

pub fn run(args: &[String]) -> Result<i32,String> {
    let a = Args::parse(args,&[], &["-f","--file","-p","--project-name","--profile"],false)?;
    if a.rest.is_empty() { return Err("compose up|down|ps|logs|exec|stop|restart|build".to_string()); }
    let file = a.get("-f","--file").unwrap_or(["compose.yaml","compose.yml","docker-compose.yml","docker-compose.yaml"].iter().find(|x| util::exists(x)).unwrap_or(&"compose.yaml").to_string());
    let path = std::fs::canonicalize(file.as_str()).map_err(|e| format!("{}: {}",file,e))?.display().to_string();
    let dir = path.rsplit_once('/').unwrap().0.to_string();
    let mut vars = HashMap::new();
    if let Ok(env) = std::fs::read_to_string(format!("{}/.env",dir)) {
        for line in env.lines() { if let Some((k,v)) = line.split_once('=') { vars.insert(k.trim().to_string(), unquote(v.trim())); } }
    }
    let text = std::fs::read_to_string(path.as_str()).map_err(|e| e.to_string())?;
    let cfg = parse(text.as_str(),&vars)?;
    let base: String = dir.rsplit('/').next().unwrap().to_lowercase().chars().filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-').collect();
    let name = a.get("-p","--project-name").or(std::env::var("COMPOSE_PROJECT_NAME").ok()).unwrap_or(cfg["name"].as_str().unwrap_or(base.as_str()).to_string());
    if !util::plain_name(name.as_str()) { return Err("invalid project name".to_string()); }
    let project = Project { name:name, dir:dir, cfg:cfg };
    let services = &project.cfg["services"];
    let op = a.rest[0].as_str();
    let sub = Args::parse(&a.rest[1..], &["-d","--detach","--build","-v","--volumes","-f","--follow","-T"], &[], op != "exec")?;
    if op == "exec" {
        if sub.rest.len() < 2 || !services[sub.rest[0].as_str()].is_object() { return Err("compose exec SERVICE COMMAND".to_string()); }
        let mut cmd = sub.rest; cmd[0] = project.container(cmd[0].as_str()); return crate::exec(&cmd);
    }
    if op == "up" {
        project.resource("network", "default", true)?;
    }
    let mut order = Vec::new();
    let mut selected = if sub.rest.is_empty() { strings(services) } else { sub.rest.clone() };
    if sub.rest.is_empty() && (op=="up" || op=="build") {
        let mut profiles=a.all("--profile","--profile");
        for p in std::env::var("COMPOSE_PROFILES").unwrap_or(String::new()).split(',') { profiles.push(p.trim().to_string()); }
        selected.retain(|n| {
            let enabled=strings(&services[n.as_str()]["profiles"]);
            enabled.is_empty() || profiles.contains(&"*".to_string()) || enabled.iter().any(|p|profiles.contains(p))
        });
    }
    for name in &selected { visit(services, name.as_str(), &mut order, &mut Vec::new())?; }
    if op != "up" { order.retain(|n| selected.contains(n)); }
    if op == "logs" { return project.logs(&order,sub.has("-f","--follow")); }
    if op == "down" || op == "stop" { order.reverse(); }
    let current = if let Ok(s) = crate::session_of("default") { crate::containers(&s)? } else { Vec::new() };
    let mut rows = vec![crate::row(&["NAME","SERVICE","IMAGE","STATE"])];
    let mut volumes = strings(&project.cfg["volumes"]);
    let mut networks = strings(&project.cfg["networks"]);
    if !networks.contains(&"default".to_string()) { networks.push("default".to_string()); }
    for svc in &order {
        let key = svc.as_str(); let name = project.container(key);
        let existing = current.iter().find(|c| c[0] == name);
        match op {
            "build" => project.build(key)?,
            "up" => {
                let rebuild = sub.has("--build","--build");
                if !services[key]["build"].is_null() && (rebuild || oci::find_any(project.image(key).as_str(),"")?.is_none()) { project.build(key)?; }
                for dep in strings(&services[key]["depends_on"]) {
                    match services[key]["depends_on"][dep.as_str()]["condition"].as_str().unwrap_or("service_started") {
                        "service_healthy" => project.healthy(dep.as_str())?,
                        "service_started" => {},
                        other => return Err(format!("unknown dependency condition {}",other))
                    }
                }
                if let Some(c) = existing {
                    if !rebuild { if c[1]!="running" {crate::manage("start",&vec![name.clone()])?;} continue; }
                    crate::rm(&crate::row(&["-f",name.as_str()]))?;
                }
                project.launch(key)?;
            }
            "ps" => if let Some(c) = existing { rows.push(vec![name,svc.clone(),c[3].clone(),c[1].clone()]); },
            "stop" | "restart" => if let Some(c) = existing {
                if op == "restart" || c[1] == "running" { crate::manage(op,&crate::row(&["-t","2",name.as_str()]))?; }
            },
            "down" => {
                if let Some(c) = existing {
                    if c[1] == "running" { crate::manage("stop", &crate::row(&["-t", "1", name.as_str()]))?; }
                    crate::rm(&crate::row(&["-f",name.as_str()]))?;
                }
                for n in strings(&services[key]["networks"]) { if !networks.contains(&n) { networks.push(n); } }
                for v in strings(&services[key]["volumes"]) {
                    if let Some((src,_)) = v.split_once(':') { if util::plain_name(src) && !volumes.contains(&src.to_string()) { volumes.push(src.to_string()); } }
                }
            }
            _ => return Err(format!("unknown compose command {}", op))
        }
    }
    if op == "ps" { crate::table(&rows); }
    if op == "up" && !sub.has("-d","--detach") { return project.logs(&order,true); }
    if op == "down" && sub.rest.is_empty() {
        for (kind, names) in [("network",networks),("volume",volumes)] {
            if kind == "volume" && !sub.has("-v","--volumes") { continue; }
            for key in names {
                if truth(&project.cfg[format!("{}s",kind).as_str()][key.as_str()]["external"]) { continue; }
                let id = project.resource(kind,key.as_str(),false)?;
                if util::plain_name(id.as_str()) && util::is_dir(format!("{}/{}", crate::resource_dir(kind),id).as_str()) {
                    crate::resources(kind,&crate::row(&["rm",id.as_str()]))?;
                }
            }
        }
    }
    Ok(0)
}

#[test]
fn compose_yaml() {
    let cfg = parse("services:\n  web:\n    depends_on: {db: {condition: service_healthy}}\n    ports:\n      - '8000:80' # port\n    environment: {X: '${ONLY:-a}', Y: ${UNCONFIGURED_COMPOSE_VAR:-b}}\n  db: {image: db:2, command: [sh, -c, 'a,b']}", &HashMap::new()).unwrap();
    assert_eq!(cfg["services"]["web"]["environment"]["Y"].as_str(),Some("b"));
    assert_eq!(cfg["services"]["web"]["environment"]["X"].as_str(),Some("${ONLY:-a}"));
    assert_eq!(cfg["services"]["web"]["ports"][0].as_str(),Some("8000:80"));
    assert_eq!(cfg["services"]["db"]["command"][2].as_str(),Some("a,b"));
    let mut order = Vec::new();
    visit(&cfg["services"], "web", &mut order, &mut Vec::new()).unwrap();
    assert_eq!(order,crate::row(&["db","web"]));
}
