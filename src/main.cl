// SPDX-License-Identifier: Apache-2.0
// Linack: Linux containers and x86-64 Linux programs on a Mac, each in a microVM.

mod util;
mod layer;
mod boot;
mod client;
mod net;
mod vm;
mod oci;
mod builder;
mod compose;
mod buildkit;
mod engine;
mod update;

use std::io::IsTerminal;
use std::os::fd::AsRawFd;
use std::process:: {
    Command, Stdio
};
use serde_json:: {
    json, Value
};
use client:: {
    attend, Ended, Request, Streams
};
use net::Port;
use vm:: {
    Session, Shape, Volume
};

const HELP: &str = "Linack runs Linux containers and x86-64 Linux programs in microVMs.

usage: linack COMMAND [OPTIONS]

Containers
  run [OPTIONS] IMAGE [COMMAND...]     run a command in a new container
  exec [OPTIONS] NAME COMMAND...       run a command in a running container (--vm: in the warm microVM)
  shell [IMAGE]                        open a shell
  ps [-a]                              list containers
  logs [-ft] [--tail N] [--since AGE] NAME           show the output of a detached container
  stop [-t SECONDS] NAME               stop a running container, otherwise the named VM
  kill [-s SIGNAL] NAME                send a signal (default KILL)
  start NAME                           start an exited detached container
  attach NAME                          attach to detached output and open stdin
  pause NAME, unpause NAME             freeze or resume a container
  top NAME, diff NAME                  show processes or writable changes
  export [-o FILE] NAME                archive the filesystem without volumes
  history IMAGE                        list image instructions
  commit NAME IMAGE                    save writable changes as an image
  restart [-t SECONDS] NAME            restart a detached container
  port NAME                            list published ports
  stats [--no-stream] [NAME]           show CPU, RSS and process counts
  inspect NAME...                      print container or image metadata as JSON
  wait NAME                            wait until it ends and return its exit code
  cp SOURCE TARGET                     copy files; NAME:PATH is inside a container
  rm [-f] NAME...                      remove containers

Images
  build [-t NAME] [-f FILE] FOLDER     build an image from a Dockerfile
  pull IMAGE                           download an image
  images                               list images
  login [SERVER] -u USER --password-stdin
  logout [SERVER]                      remove a saved login
  tag SOURCE DEST                      add an image name
  push IMAGE                           upload an image
  save [-o FILE] IMAGE...              export an image archive (default stdout)
  load [-i FILE]                       import an image archive (default stdin)
  rmi IMAGE...                         remove images

Projects and storage
  engine                               serve a Docker HTTP subset in the foreground
  compose [--profile NAME] [-f FILE] [-p PROJECT] up [-d] [--build] | down [-v] | ps | logs | exec | stop | restart | build
  network create|ls|inspect|rm         manage user-defined networks
  volume create|ls|inspect|rm|prune    manage named volumes
  system prune [-f] [--volumes]        clean up unused resources

Warm microVMs (also: linack vm start|stop|status|list|delete)
  start [NAME]                         keep a microVM running, so that commands start at once
  stop [NAME] [--all]                  stop it
  status [NAME]                        show one
  list                                 show all
  delete NAME                          stop one and remove its files

Maintenance
  init                                 download what microVMs start from
  info, doctor                         show versions and places; check this Mac
  gc [--all] [--older-than AGE] [--max-size SIZE]  delete unused layers, build cache, or old images
  update [--check | --skip | --auto on|off|status | --rollback]
  --version, --help

Options of run
  -i, --interactive    pass standard input on        -t, --tty        use a terminal
  -d, --detach         keep running in the background --name NAME      name of the container
  -v HOST:GUEST[:ro]   share a folder or a file       -e NAME=VALUE    set a variable (--env-file FILE)
  -w FOLDER            start in this folder           -u USER[:GROUP]  run as this user
  -p [IP:]PORT:PORT    open a port of the Mac         --network user | nat | none | NAME | container:NAME
  --platform linux/arm64 | linux/amd64
  --cpus N  --memory SIZE                             --entrypoint PROGRAM
  --hostname NAME  --pull always|missing|never        --rm             remove after exit
  --network-alias NAME  --add-host NAME:IP            -p HOST:PORT/udp publish UDP
  --cap-add NAME  --cap-drop NAME  --ulimit NAME=SOFT[:HARD]
  --read-only  --init  --pids-limit N  --tmpfs PATH[:OPTS]  --mount type=bind|volume|tmpfs,...
  --restart no|always|unless-stopped|on-failure  --shm-size SIZE  --dns IP  --label KEY=VALUE
  --cold               use a new microVM also when a warm one runs
  --profile NAME       use this warm microVM
start takes --cpus, --memory, --network and --no-rosetta. build takes --ssh default[=SOCKET], --secret id=NAME,src=FILE, --build-arg, --target, --platform, --no-cache, --network,
--cpus and --memory.";

/// Options and the words after them. Options end at the first other word unless `mixed`.
struct Args {
    values: Vec<(String, String)>, rest: Vec<String>
}

impl Args {
    fn parse(args: &[String], flags: &[&str], valued: &[&str], mixed: bool) -> Result<Args, String> {
        let mut out = Args {
            values: Vec::new(), rest: Vec::new()
        };
        let mut i: usize = 0;
        while i < args.len() {
            let a = args[i].clone();
            i += 1;
            if a == "--" {
                for x in &args[i..] {
                    out.rest.push(x.clone());
                } break;
            }
            if !a.starts_with("-") || a == "-" {
                out.rest.push(a);
                if !mixed {
                    for x in &args[i..] {
                        out.rest.push(x.clone());
                    } break;
                }
                continue;
            }
            if a.starts_with("--") {
                let (k, v) = match a.split_once('=') {
                    Some((x, y)) => (x.to_string(), Some(y.to_string())), None => (a.clone(), None)
                };
                if flags.contains(&k.as_str()) {
                    out.values.push((k, v.unwrap_or("true".to_string())));
                    continue;
                }
                if !valued.contains(&k.as_str()) {
                    return Err(unknown(k.as_str()));
                }
                match v {
                    Some(x) => out.values.push((k, x)), None => {
                        if i >= args.len() {
                            return Err(format!("{} needs a value", k));
                        } out.values.push((k, args[i].clone()));
                        i += 1;
                    }
                }
                continue;
            }
            // Short options may be joined, and the last one may carry its value: -it, -v/a:/b.
            let letters: Vec<char> = a.chars().collect();
            let mut j: usize = 1;
            while j < letters.len() {
                let k = format!("-{}", letters[j]);
                j += 1;
                if flags.contains(&k.as_str()) {
                    out.values.push((k, "true".to_string()));
                    continue;
                }
                if !valued.contains(&k.as_str()) {
                    return Err(unknown(k.as_str()));
                }
                let joined: String = letters[j..].iter().collect::<String>();
                if !joined.is_empty() {
                    out.values.push((k, joined.strip_prefix("=").unwrap_or(joined.as_str()).to_string()));
                }
                else {
                    if i >= args.len() {
                        return Err(format!("{} needs a value", k));
                    } out.values.push((k, args[i].clone()));
                    i += 1;
                }
                break;
            }
        }
        Ok(out)
    }
    fn has(&self, a: &str, b: &str) -> bool {
        self.values.iter().any(|v| (v.0 == a || v.0 == b) && v.1 != "false")
    }
    fn get(&self, a: &str, b: &str) -> Option<String> {
        let mut r: Option<String> = None;
        for v in &self.values {
            if v.0 == a || v.0 == b {
                r = Some(v.1.clone());
            }
        } r
    }
    fn all(&self, a: &str, b: &str) -> Vec<String> {
        self.values.iter().filter(|v| v.0 == a || v.0 == b).map(|v| v.1.clone()).collect::<Vec<String>>()
    }
}

fn unknown(option: &str) -> String {
    format!("unknown option {}; see linack --help", option)
}

fn shape_of(a: &Args) -> Result<Shape, String> {
    let mut s = vm::default_shape();
    if let Some(c) = a.get("--cpus", "--cpu") {
        let whole = if c.starts_with(".") { "0".to_string() } else { c.split('.').next().unwrap_or(String::new()) };
        s.cpus = match whole.parse::<i64>() {
            Ok(n) => if n < 1 {
                1
            } else {
                n
            }, Err(_) => {
                return Err(format!("--cpus needs a number, not {}", c));
            }
        };
    }
    if let Some(m) = a.get("--memory", "-m") {
        s.memory = match util::mebibytes(m.as_str()) {
            Some(n) => if n < 128 {
                128
            } else {
                n
            }, None => {
                return Err(format!("--memory needs a size such as 512m or 4g, not {}", m));
            }
        };
    }
    match a.get("--network", "--net").unwrap_or("user".to_string()).as_str() {
        "none" => {
            s.net = "none".to_string();
        } "nat" => {
            s.net = "nat".to_string();
        } "user" | "bridge" | "default" => {} n if n.starts_with("container:") && util::plain_name(&n[10..]) => {} n => {
            resource("network", n, false)?;
        }
    }
    Ok(s)
}

/// `host:guest[:ro]`; a host part without a slash is a named folder that Linack keeps.
fn volume(text: &str) -> Result<Volume, String> {
    let p: Vec<String> = text.split(':').map(|s| s.to_string()).collect::<Vec<String>>();
    if p.len() < 2 || p.len() > 3 || !p[1].starts_with("/") || p[1].contains("|") {
        return Err(format!("-v needs HOST:GUEST or HOST:GUEST:ro with a full path in the guest, not {}", text));
    }
    let ro = if p.len() == 3 {
        p[2].split(',').any(|o| o == "ro")
    } else {
        false
    };
    let mut host = p[0].clone();
    if host==format!("{}/docker.sock",vm::profile_dir("default")) {
        return Ok(Volume{path:host,guest:p[1].clone(),ro:ro,..Volume::default()});
    }
    if host.starts_with("~/") {
        host = format!("{}{}", util::home(), &host[1..]);
    }
    if util::plain_name(host.as_str()) && !host.contains("/") {
        host = format!("{}/{}", util::volumes_dir(), host);
        util::make_dir(host.as_str())?;
    }
    let full = match std::fs::canonicalize(host.as_str()) {
        Ok(x) => x.display().to_string(), Err(_) => {
            return Err(format!("-v {}: {} does not exist on this Mac", text, host));
        }
    };
    if util::is_dir(full.as_str()) {
        return Ok(Volume {
            path: full, name: String::new(), guest: p[1].clone(), ro: ro, disk:false, seed:false
        });
    }
    let (dir, name) = full.rsplit_once('/').unwrap();
    if name.contains("|") {
        return Err(format!("-v {}: a file with | in its name cannot be shared", text));
    }
    Ok(Volume {
        path: if dir.is_empty() {
            "/".to_string()
        } else {
            dir.to_string()
        }, name: name.to_string(), guest: p[1].clone(), ro: ro, disk:false, seed:false
    })
}

fn environment(a: &Args) -> Result<Vec<String>, String> {
    let mut out: Vec<String> = Vec::new();
    for f in a.all("--env-file", "--env-file") {
        let text = match std::fs::read_to_string(f.as_str()) {
            Ok(t) => t, Err(e) => {
                return Err(format!("cannot read {}: {}", f, e));
            }
        };
        for l in text.lines() {
            let t = l.trim_start();
            if t.is_empty() || t.starts_with("#") { continue; }
            if t.contains("=") { out.push(t.to_string()); }
            else if let Ok(value) = std::env::var(t.trim()) { out.push(format!("{}={}", t.trim(), value)); }
        }
    }
    for e in a.all("--env", "-e") {
        if e.contains("=") {
            out.push(e);
        } else if let Ok(v) = std::env::var(e.as_str()) {
            out.push(format!("{}={}", e, v));
        }
    }
    Ok(out)
}

fn terminal(r: &mut Request, a: &Args) -> Result<Streams, String> {
    let tty = a.has("--tty", "-t");
    if tty {
        if !a.has("-d","--detach") && !std::io::stdin().is_terminal() {
            return Err("-t needs a terminal as standard input; leave it out in scripts and pipes".to_string());
        }
        let (rows, cols) = util::tty_size();
        r.add("tty", "1");
        r.add("rows", format!("{}", rows).as_str());
        r.add("cols", format!("{}", cols).as_str());
        r.add("env", format!("TERM={}", std::env::var("TERM").unwrap_or("xterm".to_string())).as_str());
    }
    Ok(Streams {
        input: tty || a.has("--interactive", "-i"), tty: tty, tar: -1, keep: false, signals: true, timeout_ms: 0
    })
}

fn session_of(name: &str) -> Result<Session, String> {
    if !util::plain_name(name) {
        return Err(format!("not a profile name: {}", name));
    }
    match vm::running(name) {
        Some(_) => Ok(Session {
            profile: name.to_string()
        }), None => Err(format!("no microVM is running for profile {}; start it with: linack start{}", name, if name == "default" {
            String::new()
        } else {
            format!(" {}", name)
        }))
    }
}

fn profile_of(a: &Args) -> String {
    a.get("--profile", "--profile").unwrap_or("default".to_string())
}

fn simple_timeout(s: &Session, r: &Request, keep: bool, timeout_ms: i64) -> Result<Ended, String> {
    let fd = s.open()?;
    r.send(fd);
    let e = attend(fd, &Streams {
        input: false, tty: false, tar: -1, keep: keep, signals: false, timeout_ms: timeout_ms
    });
    util::close_fd(fd);
    e
}

fn simple(s: &Session, r: &Request, keep: bool) -> Result<Ended, String> {
    simple_timeout(s, r, keep, util::rpc_timeout_ms())
}

fn mount_options(text: &str) -> std::collections::HashMap<String,String> {
    let mut out = std::collections::HashMap::new();
    for opt in text.split(',') {
        let (k, v) = opt.split_once('=').unwrap_or((opt.as_str(), "true"));
        let key = match k { "dst" | "dest" | "destination" => "target", "src" => "source", "readonly" => "ro", _ => k };
        out.insert(key.to_string(), v.to_string());
    }
    out
}

fn configure_health(a:&Args,cfg:&mut Value,r:&mut Request,detach:bool)->Result<(),String> {
    if a.has("--no-healthcheck","--no-healthcheck") {cfg["Healthcheck"]=json!({"Test":["NONE"]});return Ok(());}
    if let Some(cmd)=a.get("--health-cmd","--health-cmd") {cfg["Healthcheck"]["Test"]=json!(["CMD-SHELL",cmd]);}
    if let Some(raw)=a.get("--health-test","--health-test") {cfg["Healthcheck"]["Test"]=serde_json::from_str(raw.as_str()).map_err(|_|"invalid health test".to_string())?;}
    if cfg["Healthcheck"]["Test"].is_null() {return Ok(());}
    let hc=&mut cfg["Healthcheck"];
    let mut test:Vec<String>=serde_json::from_value(hc["Test"].clone()).map_err(|_|"invalid health test".to_string())?;
    if test.len()==1 && test[0]=="NONE" {return Ok(());}
    if test.len()<2 {return Err("healthcheck needs a command".to_string());}
    let kind=test.remove(0);
    if kind=="CMD-SHELL" {test=row(&["/bin/sh","-c",test.join(" ").as_str()]);}
    else if kind!="CMD" {return Err("invalid healthcheck type".to_string());}
    if !detach {return Ok(());}
    for x in test {r.add("probe",x.as_str());}
    for (opt,k,field) in [("--health-interval","Interval","interval"),("--health-timeout","Timeout","timeout"),("--health-start-period","StartPeriod","period")] {
        if let Some(v)=a.get(opt,opt) {hc[k]=json!(builder::duration_ns(v.as_str())?);}
        let mut ms=hc[k].as_u64().unwrap_or(0)/1000000;
        if ms==0 && k!="StartPeriod" {ms=30000;}
        r.add(field,format!("{}",ms).as_str());
    }
    let retries=if let Some(v)=a.get("--health-retries","--health-retries") {v.parse::<i64>().unwrap_or(0)} else {hc["Retries"].as_i64().unwrap_or(3)};
    if retries<1 || retries>2147483647 {return Err("invalid health retries".to_string());}
    hc["Retries"]=json!(retries); r.add("retries",format!("{}",retries).as_str()); Ok(())
}

// Linux capability and RLIMIT numbers are guest ABI, not macOS values.
fn limits(a:&Args,r:&mut Request)->Result<Value,String> {
    let names="CHOWN DAC_OVERRIDE DAC_READ_SEARCH FOWNER FSETID KILL SETGID SETUID SETPCAP LINUX_IMMUTABLE NET_BIND_SERVICE NET_BROADCAST NET_ADMIN NET_RAW IPC_LOCK IPC_OWNER SYS_MODULE SYS_RAWIO SYS_CHROOT SYS_PTRACE SYS_PACCT SYS_ADMIN SYS_BOOT SYS_NICE SYS_RESOURCE SYS_TIME SYS_TTY_CONFIG MKNOD LEASE AUDIT_WRITE AUDIT_CONTROL SETFCAP MAC_OVERRIDE MAC_ADMIN SYSLOG WAKE_ALARM BLOCK_SUSPEND AUDIT_READ PERFMON BPF CHECKPOINT_RESTORE";
    let all=(1u64<<41)-1;
    let privileged=a.has("--privileged","--privileged");
    let mut caps=if privileged {all}else{0xa80425fb};
    let mut opts=json!({"Privileged":privileged});
    for (flag,key) in [("--cap-drop","CapDrop"),("--cap-add","CapAdd")] {
        let values=a.all(flag,flag);
        for value in &values {
            let upper=value.to_uppercase();let name=upper.strip_prefix("CAP_").unwrap_or(upper.as_str());
            let bits=if name=="ALL" {all} else {1u64<<names.split_whitespace().position(|n|n==name).ok_or(format!("unknown capability {}",value))?};
            if flag=="--cap-drop" {caps &= !bits;} else {caps |= bits;}
        }
        opts[key]=json!(values);
    }
    r.add("caps",format!("{}",caps).as_str());
    r.flag("priv",privileged);
    let mut limits=Vec::new();
    let mut wire=Vec::new();
    for spec in a.all("--ulimit","--ulimit") {
        let (key,value)=spec.split_once('=').ok_or("expected --ulimit NAME=SOFT[:HARD]".to_string())?;
        let n="cpu fsize data stack core rss nproc nofile memlock as locks sigpending msgqueue nice rtprio rttime".split_whitespace().position(|k|k==key).ok_or(format!("unknown limit {}",key))?;
        let (a,b)=value.split_once(':').unwrap_or((value,value));
        let soft=a.parse::<i64>().unwrap_or(-2);let hard=b.parse::<i64>().unwrap_or(-2);
        if soft< -1 || hard< -1 || (hard>=0 && (soft<0 || soft>hard)) {return Err(format!("invalid limit {}",spec));}
        wire.push(format!("{}:{}:{}",n,soft,hard));limits.push(json!({"Name":key,"Soft":soft,"Hard":hard}));
    }
    if !wire.is_empty() {r.add("rlimits",wire.join(",").as_str());}
    opts["Ulimits"]=json!(limits);Ok(opts)
}

fn run(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["-i", "--interactive", "-t", "--tty", "-d", "--detach", "--rm", "--cold", "--init", "--privileged", "--read-only", "--no-healthcheck"],
    &["-v", "--volume", "-e", "--env", "--env-file", "-w", "--workdir", "-u", "--user", "--name", "--platform", "--network", "--net", "--cpus", "--cpu", "-m", "--memory", "--entrypoint", "-h", "--hostname", "--pull", "--profile", "-p", "--publish", "--network-alias", "--tmpfs", "--add-host", "--restart", "--pids-limit", "--mount", "--seed", "--label", "-l", "--dns", "--shm-size", "--health-cmd", "--health-test", "--health-retries", "--health-interval", "--health-timeout", "--health-start-period","--cap-add","--cap-drop","--ulimit"], false)?;
    if a.rest.is_empty() {
        return Err("run needs an image, for example: linack run alpine:3.20 uname -a".to_string());
    }
    let platform = oci::platform(a.get("--platform", "--platform").unwrap_or(String::new()).as_str())?;
    if platform == "linux/amd64" && !vm::has_rosetta() {
        return Err("linux/amd64 needs Rosetta; install it with: softwareupdate --install-rosetta --agree-to-license".to_string());
    }
    let shape = shape_of(&a)?;
    let mut volumes: Vec<Volume> = Vec::new();
    for v in a.all("--volume", "-v") {
        volumes.push(volume(v.as_str())?);
    }
    let mut tmpfs = a.all("--tmpfs", "--tmpfs");
    for spec in a.all("--seed", "--seed") {
        let mut v = volume(spec.as_str())?;
        v.ro = true; v.seed = true;
        volumes.push(v);
    }
    for m in a.all("--mount", "--mount") {
        let opts = mount_options(m.as_str());
        let kind = opts.get("type").map(|x| x.as_str()).unwrap_or("volume");
        let src = opts.get("source").cloned().unwrap_or(String::new());
        let dst = opts.get("target").ok_or("--mount needs a target".to_string())?;
        let ro = opts.contains_key("ro");
        if kind == "tmpfs" {
            let mut data = Vec::new();
            for key in ["size", "mode"] { if let Some(v) = opts.get(&format!("tmpfs-{}", key)) { data.push(format!("{}={}", key, v)); } }
            if ro { data.push("ro".to_string()); }
            tmpfs.push(format!("{}:{}", dst, data.join(",")));
        } else {
            if (kind != "bind" && kind != "volume") || src.is_empty() || (kind == "volume" && !util::plain_name(src.as_str())) {
                return Err(format!("invalid mount: {}", m));
            }
            let prefix = if kind == "bind" && !src.contains("/") { "./" } else { "" };
            volumes.push(volume(format!("{}{}:{}:{}", prefix, src, dst, if ro {"ro"} else {"rw"}).as_str())?);
        }
    }
    let mut networks = Vec::new();let mut peer=String::new();
    for n in a.all("--network", "--net") {
        if let Some(name)=n.strip_prefix("container:") {
            if !util::plain_name(name) || a.all("--network","--net").len()!=1 || a.has("--cold","--cold") || a.get("--publish","-p").is_some() || a.get("--dns","--dns").is_some() {return Err("container:NAME needs one warm network without -p or --dns".to_string());}
            peer=name.to_string();continue;
        }
        if !["user", "bridge", "default", "none", "nat"].contains(&n.as_str()) {
            resource("network", n.as_str(), false)?; networks.push(n);
        }
    }
    if !networks.is_empty() && a.all("--network", "--net").len() != networks.len() {
        return Err("cannot combine a named network with user, none or nat".to_string());
    }
    let aliases = a.all("--network-alias", "--network-alias");
    if aliases.iter().any(|n| !util::plain_name(n.as_str())) || (!aliases.is_empty() && networks.is_empty()) {
        return Err("--network-alias needs a valid name and user-defined network".to_string());
    }
    let mut ports: Vec<Port> = Vec::new();
    for p in a.all("--publish", "-p") {
        for port in net::ports_of(p.as_str())? {ports.push(port);}
    }
    if !ports.is_empty() && shape.net != "user" {
        return Err("-p works with --network user only".to_string());
    }
    let detach = a.has("--detach", "-d");

    let name = a.get("--name", "--name").unwrap_or(format!("c-{}", util::random_id()));
    if !util::plain_name(name.as_str()) {
        return Err(format!("not a name for a container: {}", name));
    }
    let image = match a.get("--pull","--pull").unwrap_or("missing".to_string()).as_str() {
        "never" => oci::find(a.rest[0].as_str(),platform.as_str())?.ok_or(format!("no local image {} (--pull never)",a.rest[0]))?,
        "missing" | "if-not-present" => oci::need(a.rest[0].as_str(),platform.as_str(),false)?,
        "always" => oci::pull(a.rest[0].as_str(),platform.as_str(),false)?,
        _ => return Err("--pull needs always, missing or never".to_string())
    };

    if let Some(size) = a.get("--shm-size","--shm-size") { tmpfs.push(format!("/dev/shm:mode=1777,size={}",util::parse_bytes(size.as_str())?)); }
    // An image VOLUME is writable even on a read-only root. A user mount
    // always takes precedence over an anonymous volume.
    for dest in &image.settings.volumes {
        if !dest.starts_with("/") || dest.contains(":") || dest.contains("|") { return Err("invalid image volume".to_string()); }
        if volumes.iter().any(|v| v.guest == *dest) || tmpfs.iter().any(|v| v.split(':').next() == Some(dest.clone())) { continue; }
        tmpfs.push(dest.clone());
    }
    let mut r = Request::new("run");
    let limits=limits(&a,&mut r)?;
    let streams = terminal(&mut r, &a)?;
    for l in &image.layers {
        r.add("layer", l.as_str());
    }
    let mut argv = image.settings.entrypoint.clone();
    let mut own: Vec<String> = a.rest[1..].to_vec();
    if let Some(e) = a.get("--entrypoint", "--entrypoint") {
        argv = if e.is_empty() {
            Vec::new()
        } else {
            vec![e]
        };
    } else if own.is_empty() {
        own = image.settings.cmd.clone();
    }
    let cmd = own.clone();
    for x in own {
        argv.push(x);
    }
    if argv.is_empty() {
        return Err(format!("{} names no command to run; add one", a.rest[0]));
    }
    for x in &argv {
        r.add("arg", x.as_str());
    }
    let mut env = image.settings.env.clone();
    if streams.tty { builder::set_env(&mut env,"TERM",std::env::var("TERM").unwrap_or("xterm".to_string()).as_str()); }
    for e in environment(&a)? {
        if let Some((k, v)) = e.split_once('=') { builder::set_env(&mut env, k, v); }
    }
    for e in &env {
        r.add("env", e.as_str());
    }
    r.add("cwd", a.get("--workdir", "-w").unwrap_or(image.settings.cwd.clone()).as_str());
    r.add("user", a.get("--user", "-u").unwrap_or(image.settings.user.clone()).as_str());
    r.add("name", name.as_str());
    r.add("host", a.get("--hostname", "-h").unwrap_or(name.clone()).as_str());
    r.add("info", format!("{}\t{}", oci::short(image.name.as_str()), argv.join(" ").replace("\n", " ").replace("\t", " ").chars().take(200).collect::<String>()).as_str());
    r.add("net", shape.net.as_str());
    if !peer.is_empty() {r.add("peer",peer.as_str());}
    r.flag("detach", detach);
    r.flag("keep", detach && !a.has("--rm", "--rm"));

    let host = a.get("--hostname", "-h").unwrap_or(name.clone());
    if !util::plain_name(host.as_str()) { return Err("invalid hostname".to_string()); }
    let spec=a.get("--restart","--restart").unwrap_or("no".to_string());
    let (policy,count)=spec.split_once(':').unwrap_or((spec.as_str(),"0"));
    let retries=count.parse::<i32>().unwrap_or(-1);
    if retries<0 || (spec.contains(":") && policy!="on-failure") || (policy!="no" && a.has("--rm","--rm")) {return Err("invalid restart policy or conflict with --rm".to_string());}
    if retries>0 {r.add("maxretry",count);}
    let policy=policy.to_string();
    if !["no", "always", "on-failure", "unless-stopped"].contains(&policy.as_str()) || (policy != "no" && !detach) {
        return Err("--restart requires -d and no, always, on-failure or unless-stopped".to_string());
    }
    r.add("policy", policy.as_str());
    r.flag("readonly", a.has("--read-only", "--read-only"));
    r.flag("init", a.has("--init", "--init"));
    if let Some(mem) = a.get("--memory", "-m") {
        r.add("memory", format!("{}", util::mebibytes(mem.as_str()).unwrap() * 1048576).as_str());
    }
    if let Some(cpu) = a.get("--cpus", "--cpu") {
        let quota = (cpu.parse::<f64>().unwrap_or(0.0) * 100000.0) as i64;
        if quota < 1000 { return Err("--cpus needs at least 0.01".to_string()); }
        r.add("quota", format!("{} 100000", quota).as_str());
    }
    if let Some(n) = a.get("--pids-limit", "--pids-limit") {
        if n != "-1" {
            if n.parse::<i64>().unwrap_or(0) < 1 { return Err("invalid --pids-limit".to_string()); }
            r.add("pids", n.as_str());
        }
    }
    let mut hosts = String::new();
    for entry in a.all("--add-host", "--add-host") {
        let (key, ip) = entry.split_once(':').or(entry.split_once('=')).ok_or("--add-host needs HOST:IP".to_string())?;
        let ip = if ip == "host-gateway" { "10.0.2.2" } else { ip };
        if !util::plain_name(key) || !net::valid_ipv4(ip) { return Err(format!("invalid host: {}", entry)); }
        hosts.push_str(format!("{}\t{}\n", ip, key).as_str());
    }
    let mut dns=String::new();
    for ip in a.all("--dns","--dns") {
        if !net::valid_ipv4(ip.as_str()) { return Err("--dns expects an IPv4 address".to_string()); }
        dns.push_str(format!("nameserver {}\n",ip).as_str());
    }
    if !dns.is_empty() { r.add("dns",dns.as_str()); }
    r.add("hosts", hosts.as_str());
    r.add("networks", networks.join(",").as_str());
    r.add("aliases", aliases.join(" ").as_str());
    let mut mounts = Vec::new();
    for v in &mut volumes {
        let prefix = format!("{}/", std::fs::canonicalize(util::volumes_dir()).map(|x| x.display().to_string()).unwrap_or(util::volumes_dir()));
        let key = v.path.strip_prefix(prefix.as_str()).unwrap_or("");
        if !key.is_empty() && v.name.is_empty() {
            let marker=format!("{}/.linux-volume",v.path);
            if image.settings.volumes.contains(&v.guest) && util::files_in(v.path.as_str()).is_empty() { util::write_file(marker.as_str(),"1")?; }
            v.disk=util::exists(marker.as_str());
        }
        mounts.push(json!({"LinuxVolume":v.disk,"Type":if key.is_empty() {"bind"} else {"volume"}, "Name":key, "Source":if v.name.is_empty() {v.path.clone()} else {format!("{}/{}", v.path, v.name)}, "Destination":v.guest, "RW":!v.ro}));
    }
    for t in &tmpfs {
        if !t.starts_with("/") { return Err("tmpfs needs an absolute target".to_string()); }
        r.add("tmpfs", t.as_str());
        mounts.push(json!({"Type":"tmpfs", "Destination":t.split(':').next().unwrap()}));
    }
    let mut netmap = json!({});
    for key in &networks { netmap[key.as_str()] = json!({"Aliases":aliases}); }
    let mut restart = Vec::new();
    if detach { restart.push(name.clone()); }
    let mut cfg = oci::config_json_of(&image, &Vec::new())["config"].clone();
    for pair in a.all("-l","--label") {
        let (k,val)=pair.split_once('=').unwrap_or((pair.as_str(),""));
        if k.is_empty() { return Err("empty label".to_string()); }
        cfg["Labels"][k]=json!(val);
    }
    cfg["Tty"]=json!(streams.tty);
    cfg["OpenStdin"]=json!(streams.input); r.flag("input",streams.input);
    configure_health(&a,&mut cfg,&mut r,detach)?;
    cfg["Image"] = json!(a.rest[0]); cfg["Hostname"] = json!(host);
    cfg["User"] = json!(a.get("--user", "-u").unwrap_or(image.settings.user.clone()));
    cfg["WorkingDir"] = json!(a.get("--workdir", "-w").unwrap_or(image.settings.cwd.clone()));
    cfg["Env"] = json!(env); cfg["Cmd"] = json!(cmd);
    if let Some(ep) = a.get("--entrypoint", "--entrypoint") { cfg["Entrypoint"] = json!([ep]); }
    let mut meta = json!({"Created":util::now(),"Id":util::random_id(), "Name":name, "Image":image.digest, "Config":cfg, "Mounts":mounts, "Architecture":image.platform.replace("linux/", ""), "Layers": image.layers,
        "NetworkSettings":{"Networks":netmap,"Ports":{}}, "RunArgs":restart, "HostConfig":{"RestartPolicy":{"Name":policy,"MaximumRetryCount":retries},"ReadonlyRootfs":a.has("--read-only", "--read-only")}});
    if !peer.is_empty(){meta["HostConfig"]["NetworkMode"]=json!(format!("container:{}",peer));}
    for (k,v) in limits.as_object().unwrap() {meta["HostConfig"][k.as_str()]=v.clone();}
    let profile = profile_of(&a);
    let named = a.get("--profile", "--profile").is_some();
    if a.has("--cold", "--cold") && (detach || named) {
        return Err("--cold does not go together with -d or --profile".to_string());
    }
    let own_vm = a.has("--cold", "--cold");
    // A held connection: the microVM of a profile cannot end between here and the request.
    let mut held: i64 = -1;
    let lease = oci::Lease::acquire(image.name.as_str(), &image.layers);
    let session = if detach {
        held = vm::start_and_hold(profile.as_str(), &Shape {
            net: if shape.net == "none" {
                "user".to_string()
            } else {
                shape.net.clone()
            },..shape.clone()
        })?;
        Session {
            profile: profile.clone()
        }
    } else if named || !peer.is_empty() {
        let s = session_of(profile.as_str())?;
        held = match vm::hold(profile.as_str()) {
            Some(fd) => fd, None => s.open()?
        };
        s
    }
    else if own_vm {
        vm::cold(&shape, &volumes)?
    }
    else {
        match vm::state("default") {
            Some(p) if (p.shape.net == shape.net || shape.net == "none") && (p.shape.rosetta || platform != "linux/amd64") => match vm::hold("default") {
                Some(fd) => {
                    held = fd;
                    Session {
                        profile: "default".to_string()
                    }
                }
                None => vm::cold(&shape, &volumes)?
            }, _ => vm::cold(&shape, &volumes)?
        }
    };
    let fd = if held >= 0 {
        held
    } else {
        match session.open() {
            Ok(f) => f,
            Err(e) => {
                session.end();
                return Err(e);
            }
        }
    };
    let setup_err=connect_mounts(&session,fd,&volumes,&ports,name.as_str(),&mut meta,&mut r);
    if !setup_err.is_empty() {
        lease.release();
        util::close_fd(fd);
        session.end();
        return Err(setup_err);
    }
    if !detach && streams.input {
        if !session.is_cold() && !vm::state(session.profile.as_str()).map(|p|p.credit).unwrap_or(false) {
            util::close_fd(fd);lease.release();return Err("restart the VM to update its agent before using interactive input".to_string());
        }
        r.flag("credit",true);
    }
    r.add("meta", meta.to_string().as_str());
    r.send(fd);
    let ended = attend(fd, &if detach {
        Streams {
            input: false, tty: false, tar: -1, keep: true, signals: false, timeout_ms: util::rpc_timeout_ms()
        }
    } else {
        streams
    });
    util::close_fd(fd);
    session.end();
    if detach && ended.as_ref().map(|e|e.code==0).unwrap_or(false) {
        oci::record_container_use(session.profile.as_str(),name.as_str(),&image);
        if !a.has("--rm","--rm") {
            // Reconnect mounts from trusted host input only, never from guest metadata.
            let trusted=json!({"Id":meta["Id"],"HostConfig":meta["HostConfig"],"Mounts":meta["Mounts"],"NetworkSettings":meta["NetworkSettings"]});
            util::write_secret_file(saved_path(session.profile.as_str(),name.as_str()).as_str(),trusted.to_string().as_str())?;
        }
        println!("{}", name);
    }
    lease.release();
    let code=ended?.code;
    Ok(code)
}

fn connect_mounts(session:&Session, fd:i64, volumes:&Vec<Volume>, ports:&Vec<Port>, name:&str, meta:&mut Value, r:&mut Request) -> String {
    let mut setup_err = String::new();
    for (i, v) in volumes.iter().enumerate() {
        if v.path==format!("{}/docker.sock",vm::profile_dir("default")) {
            if session.is_cold() {return "Engine sockets need a warm VM".to_string();}
            util::send(fd,b'J',&Vec::new());
            match client::next_frame(fd) {
                Some((b'J',b))=>r.add("vol",format!("socket|{}|{}|rw",String::from_utf8_lossy(&b).to_string(),v.guest).as_str()),
                _=>return "cannot forward the Engine socket; restart the default user-network VM".to_string()
            }
            continue;
        }
        match session.attach(fd, i, v) {
            Ok(tag) => {
                let sub = if v.name.is_empty() {
                    tag
                } else {
                    format!("{}/{}", tag, v.name)
                };
                r.add("vol", format!("vols|{}|{}|{}", sub, v.guest, if v.seed { "seed" } else if v.disk { if v.ro {"diskro"} else {"disk"} } else if v.ro {
                    "ro"
                } else {
                    "rw"
                }).as_str());
            }
            Err(e) => {
                setup_err = e;
                break;
            }
        }
    }
    if setup_err.is_empty() {
        for p in ports {
            let bound = match session.publish(fd, name, p) {
                Ok(n) => n, Err(e) => { setup_err = e; break; }
            };
            let key = format!("{}/{}", p.inside, if p.udp {"udp"} else {"tcp"});
            let map = &mut meta["NetworkSettings"]["Ports"];
            if !map[key.as_str()].is_array() { map[key.as_str()] = json!([]); }
            map[key.as_str()].as_array_mut().unwrap().push(json!({"HostIp":p.address,"HostPort":format!("{}",bound)}));
        }
    }
    setup_err
}

fn saved_path(profile:&str,name:&str)->String {format!("{}/container-{}.json",vm::profile_dir(profile),name)}

fn saved(profile:&str,name:&str)->Result<Value,String> {
    if !util::plain_name(name) {return Err("invalid container name".to_string());}
    let data=std::fs::read_to_string(saved_path(profile,name)).map_err(|_|format!("no retained configuration for {}",name))?;
    serde_json::from_str(data.as_str()).map_err(|_|"bad saved container".to_string())
}

fn restore_profile(profile:&str)->Result<(),String> {
    let s=Session{profile:profile.to_string()};
    for c in containers(&s)? {
        let n=c[0].as_str();
        let Ok(v)=saved(profile,n) else {continue;};
        let policy=v["HostConfig"]["RestartPolicy"]["Name"].as_str().unwrap_or("no");
        if policy=="unless-stopped" {
            let mut r=Request::new("manual"); r.add("name",n);
            if !simple(&s,&r,true)?.output.is_empty() {continue;}
        } else if policy!="always" {continue;}
        if let Err(e)=resume(&s,n,&mut metadata(&s,n)?) {eprintln!("cannot restore {}: {}",n,e);}
    }
    Ok(())
}

fn resume(s:&Session, name:&str, current:&mut Value) -> Result<(),String> {
    let mut v=saved(s.profile.as_str(),name)?;
    if v["Id"].as_str()!=current["Id"].as_str() {return Err("saved container identity mismatch".to_string());}
    let mut volumes=Vec::new(); let mut ports=Vec::new();
    if let Some(ms)=v["Mounts"].as_array() {
        for m in ms {
            if m["Type"].as_str()==Some("tmpfs") { continue; }
            let source=m["Source"].as_str().unwrap_or("");
            if std::fs::canonicalize(source).map(|p|p.display().to_string()).unwrap_or_default()!=source {
                return Err("mount source moved or missing; check the original path".to_string());
            }
            let mut vol=volume(format!("{}:{}:{}",m["Source"].as_str().unwrap_or(""),m["Destination"].as_str().unwrap_or(""),if m["RW"].as_bool()==Some(true) {"rw"} else {"ro"}).as_str())?;
            vol.disk=m["LinuxVolume"].as_bool()==Some(true); volumes.push(vol);
        }
    }
    if let Some(map)=v["NetworkSettings"]["Ports"].as_object() {
        for (key,bindings) in map {
            if let Some(list)=bindings.as_array() { for b in list {
                ports.push(net::ports_of(format!("{}:{}:{}",b["HostIp"].as_str().unwrap_or(""),b["HostPort"].as_str().unwrap_or(""),key).as_str())?[0].clone());
            } }
        }
    }
    let mut r=Request::new("resume"); r.add("name",name); r.add("detach","1");
    let fd=s.open()?;
    let err=connect_mounts(s,fd,&volumes,&ports,name,&mut v,&mut r);
    if !err.is_empty() { util::close_fd(fd); return Err(err); }
    r.send(fd);
    let end=attend(fd,&Streams{keep:true,..Streams::default()}); util::close_fd(fd);
    if end?.code!=0 { return Err(format!("could not start {}",name)); }
    println!("{}",name); Ok(())
}

fn export_fs(s:&Session,name:&str,to:i64)->Result<(),String> {
    let mut r=Request::new("export"); r.add("name",name);
    let fd=s.open()?; r.send(fd);
    let result=attend(fd,&Streams{tar:to,..Streams::default()});util::close_fd(fd);
    if result?.code!=0 {return Err("export failed".to_string());} Ok(())
}
fn snapshot(op:&str,args:&[String])->Result<i32,String> {
    let a=Args::parse(args,&[],&["--profile","-o","--output"],true)?;
    if a.rest.len()!=1 {return Err(format!("{} needs a container",op));}
    let name=a.rest[0].as_str();let s=session_of(profile_of(&a).as_str())?;
    if op=="export" {
        let path=a.get("--output","-o").unwrap_or("-".to_string());
        if path=="-" {export_fs(&s,name,1)?;}
        else {
            let out=std::fs::File::create(path.as_str()).map_err(|e|e.to_string())?;
            export_fs(&s,name,out.as_raw_fd() as i64)?;
        }
    } else {
        let v=engine::details(&s,name,op)?;
        if op=="top" {
            let mut rows=vec![row(&["UID","PID","PPID","CMD"])];
            for item in v["Processes"].as_array().unwrap() {rows.push(serde_json::from_value(item.clone()).map_err(|e|e.to_string())?);}
            table(&rows);
        } else {for item in v.as_array().unwrap() {
            println!("{} {}",["C","A","D"][item["Kind"].as_i64().unwrap() as usize],item["Path"].as_str().unwrap());
        }}
    }
    Ok(0)
}

fn commit(args:&[String]) -> Result<i32,String> {
    let a=Args::parse(args,&[],&["--profile"],true)?;
    if a.rest.len()!=2 { return Err("commit needs CONTAINER IMAGE".to_string()); }
    let name=oci::Reference::parse(a.rest[1].as_str())?.full();
    let s=session_of(profile_of(&a).as_str())?; let n=a.rest[0].as_str();
    let v=metadata(&s,n)?;
    let mut layers:Vec<String>=serde_json::from_value(v["Layers"].clone()).map_err(|e| e.to_string())?;
    let mut r=Request::new("commit"); r.add("name",n);
    let id=builder::export_layer(&s,&r,"commit",true)?;
    if !id.is_empty() { layers.push(id); }
    let digest=format!("sha256:{}",std::crypto::sha256::str(format!("{} {}",layers.join(" "),v["Config"]).as_str()));
    oci::save(&oci::Image{name:name, platform:oci::platform(v["Architecture"].as_str().unwrap_or(""))?, layers:layers, settings:oci::settings_of(&json!({"config":v["Config"]})), digest:digest.clone(), created:util::now(), built:true, repo_digests:Vec::new()})?;
    println!("{}",digest); Ok(0)
}

fn exec(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["-i", "--interactive", "-t", "--tty", "--vm"], &["-e", "--env", "--env-file", "-w", "--workdir", "-u", "--user", "--profile"], false)?;
    let in_vm = a.has("--vm", "--vm");
    if in_vm {
        if a.rest.is_empty() {
            return Err("exec --vm needs a command to run in the warm microVM".to_string());
        }
    } else if a.rest.len() < 2 {
        return Err("exec needs a container and a command (or --vm COMMAND for the warm microVM)".to_string());
    }
    let s = session_of(profile_of(&a).as_str())?;
    let mut r = Request::new(if in_vm { "run" } else { "exec" });
    let streams = terminal(&mut r, &a)?;
    if in_vm {
        for x in &a.rest {
            r.add("arg", x.as_str());
        }
    } else {
        r.add("name", a.rest[0].as_str());
        for x in &a.rest[1..] {
            r.add("arg", x.as_str());
        }
    }
    for e in environment(&a)? {
        r.add("env", e.as_str());
    }
    if let Some(w) = a.get("--workdir", "-w") {
        r.add("cwd", w.as_str());
    }
    if let Some(u) = a.get("--user", "-u") {
        r.add("user", u.as_str());
    }
    if streams.input {
        if !vm::state(s.profile.as_str()).map(|p|p.credit).unwrap_or(false) {return Err("restart the VM to update its agent before using interactive input".to_string());}
        r.flag("credit",true);
    }
    let _ = oci::touch_container_image(s.profile.as_str(), a.rest[0].as_str());
    let fd = s.open()?;
    r.send(fd);
    let e = attend(fd, &streams);
    util::close_fd(fd);
    Ok(e?.code)
}

fn shell(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &[], &["--profile", "--platform", "-v", "--volume"], true)?;
    let mut list = vec!["-it".to_string()];
    for v in &a.values {
        list.push(v.0.clone());
        list.push(v.1.clone());
    }
    if !a.rest.is_empty() {
        for x in &a.rest {
            list.push(x.clone());
        } if a.rest.len() == 1 {
            list.push("/bin/sh".to_string());
        }
        return run(&list);
    }
    if a.get("--platform","--platform").is_some() || !a.all("-v","--volume").is_empty() { list.push("alpine:3.21".to_string()); list.push("/bin/sh".to_string()); return run(&list); }
    if vm::running(profile_of(&a).as_str()).is_some() {
        list.push("--vm".to_string());
        list.push("/bin/sh".to_string());
        return exec(&list);
    }
    let s = vm::shell_vm(&vm::default_shape())?;
    let mut r = Request::new("run");
    let t = Args::parse(&["-it".to_string()], &["-i", "-t"], &[], false)?;
    let streams = terminal(&mut r, &t)?;
    r.add("arg", "/bin/sh"); r.flag("credit",true);
    let fd = match s.open() {
        Ok(f) => f,
        Err(e) => { s.end(); return Err(e); }
    };
    r.send(fd);
    let e = attend(fd, &streams);
    util::close_fd(fd);
    s.end();
    Ok(e?.code)
}

/// The containers of a microVM: name, state, age in seconds, image, command.
fn containers(s: &Session) -> Result<Vec<Vec<String>>, String> {
    let e = simple(s, &Request::new("list"), true)?;
    let mut out: Vec<Vec<String>> = Vec::new();
    for l in String::from_utf8_lossy(&e.output).to_string().lines() {
        let p: Vec<String> = l.split('\t').map(|x| x.to_string()).collect::<Vec<String>>();
        if p.len() >= 5 {
            out.push(p);
        }
    }
    Ok(out)
}

fn table(rows: &Vec<Vec<String>>) {
    let mut wide: Vec<usize> = Vec::new();
    for r in rows {
        for (i, c) in r.iter().enumerate() {
            if i >= wide.len() {
                wide.push(0);
            }
            let n = c.chars().count();
            if n > wide[i] {
                wide[i] = n;
            }
        }
    }
    for r in rows {
        let mut line = String::new();
        for (i, c) in r.iter().enumerate() {
            line.push_str(c.as_str());
            if i + 1 < r.len() {
                let mut k = c.chars().count();
                while k < wide[i] + 3 {
                    line.push(' ');
                    k += 1;
                }
            }
        }
        println!("{}", line);
    }
}

fn row(cells: &[&str]) -> Vec<String> {
    cells.iter().map(|c| c.to_string()).collect::<Vec<String>>()
}

fn ps(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["-a", "--all", "--json", "-q"], &["--profile"], true)?;
    let mut rows: Vec<Vec<String>> = vec![row(&["NAME", "IMAGE", "STATE", "AGE", "COMMAND"])];
    let mut list: Vec<Value> = Vec::new();
    let names = if a.get("--profile", "--profile").is_some() {
        vec![profile_of(&a)]
    } else {
        vm::profiles()
    };
    for p in names {
        if vm::running(p.as_str()).is_none() {
            continue;
        }
        let found = match containers(&Session {
            profile: p.clone()
        }) {
            Ok(c) => c,
            // It ended with its last container just now.
            Err(_) if vm::running(p.as_str()).is_none() => Vec::new(),
            Err(e) => {
                return Err(e);
            }
        };
        for c in found {
            if c[1] != "running" && !a.has("--all", "-a") {
                continue;
            }
            if a.has("-q", "-q") {
                println!("{}", c[0]);
            }
            list.push(json!( {
                "name": c[0].clone(), "profile": p.clone(), "state": c[1].clone(), "seconds": c[2].parse::<i64>().unwrap_or(0), "image": c[3].clone(), "command": c[4].clone()
            }));
            rows.push(vec![c[0].clone(), c[3].clone(), c[1].clone(), util::ago(c[2].parse::<u64>().unwrap_or(0)), c[4].chars().take(60).collect::<String>()]);
        }
    }
    if a.has("--json", "--json") {
        println!("{}", Value::Array(list).to_string());
    } else if !a.has("-q", "-q") {
        table(&rows);
    }
    Ok(0)
}

fn rm(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["-f", "--force"], &["--profile"], true)?;
    if a.rest.is_empty() {
        return Err("rm needs the name of a container".to_string());
    }
    let s = session_of(profile_of(&a).as_str())?;
    let mut errors=Vec::new();
    for n in &a.rest {
        let mut r = Request::new("remove");
        r.add("name", n.as_str());
        r.flag("keep", a.has("--force", "-f"));
        if let Err(e)=simple(&s,&r,false) { errors.push(e); continue; }
        oci::clear_container_use(s.profile.as_str(), n.as_str());
        if util::plain_name(n.as_str()) {let _=std::fs::remove_file(saved_path(s.profile.as_str(),n.as_str()));}
        println!("{}", n);
    }
    // A microVM that only started for a detached container ends with the last one.
    if let Some(p) = vm::running(s.profile.as_str()) {
        if p.holds {
            vm::retire(s.profile.as_str());
        } else if p.on_demand && containers(&s)?.is_empty() {
            vm::stop_warm(s.profile.as_str())?;
        }
    }
    oci::collect(false);
    if !errors.is_empty() { return Err(errors.join("; ")); }
    Ok(0)
}

fn attach(args:&[String])->Result<i32,String> {
    let a=Args::parse(args,&["--no-stdin"],&["--profile"],true)?;
    if a.rest.len()!=1 {return Err("attach needs a running container".to_string());}
    let s=session_of(profile_of(&a).as_str())?; let n=a.rest[0].as_str();
    let v=metadata(&s,n)?;
    let input=!a.has("--no-stdin","--no-stdin") && v["Config"]["OpenStdin"].as_bool()==Some(true);
    let tty=input && v["Config"]["Tty"].as_bool()==Some(true);
    let mut r=Request::new("logs");r.add("name",n);r.flag("follow",true);r.add("tail","0");r.flag("input",input);r.flag("tty",tty);
    let fd=s.open()?;r.send(fd);
    let e=attend(fd,&Streams{input:input,tty:tty && std::io::stdin().is_terminal(),signals:input,tar:-1,keep:false,timeout_ms:0});
    util::close_fd(fd);Ok(e?.code)
}

fn logs(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["-f", "--follow", "-t", "--timestamps"], &["--profile", "--tail", "-n", "--since"], true)?;
    if a.rest.len() != 1 {
        return Err("logs needs the name of a container".to_string());
    }
    let mut r = Request::new("logs");
    if let Some(value)=a.get("--since","--since") {
        let stamp=if value.contains("T") && value.len()>=19 && value.ends_with("Z") { value } else {
            let secs=match value.parse::<u64>() { Ok(x)=>x, Err(_)=>util::now().saturating_sub(util::parse_duration(value.as_str())?) };
            let out=Command::new("date").args(["-u","-r",format!("{}",secs).as_str(),"+%Y-%m-%dT%H:%M:%SZ"]).output().map_err(|e|e.to_string())?;
            if !out.status.success() { return Err("invalid --since".to_string()); }
            String::from_utf8_lossy(&out.stdout).to_string()
        };
        r.add("since",stamp.trim());
    }
    r.flag("follow", a.has("-f", "--follow"));
    r.flag("timestamps", a.has("-t", "--timestamps"));
    if let Some(n) = a.get("--tail", "-n") {
        if n != "all" {
            if n.parse::<u64>().is_err() { return Err("invalid tail count".to_string()); }
            r.add("tail", n.as_str());
        }
    }
    r.add("name", a.rest[0].as_str());
    let t = if a.has("-f", "--follow") { 0 } else { util::rpc_timeout_ms() };
    Ok(simple_timeout(&session_of(profile_of(&a).as_str())?, &r, false, t)?.code)
}

fn wait(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &[], &["--profile"], true)?;
    if a.rest.len() != 1 {
        return Err("wait needs the name of a container".to_string());
    }
    let mut r = Request::new("wait");
    r.add("name", a.rest[0].as_str());
    Ok(simple_timeout(&session_of(profile_of(&a).as_str())?, &r, false, 0)?.code)
}

fn split_place(text: &str) -> (String, String) {
    match text.split_once(':') {
        Some((n, p)) if util::plain_name(n) => (n.to_string(), if p.starts_with("/") {
            p.to_string()
        } else {
            format!("/{}", p)
        }), _ => (String::new(), text.to_string())
    }
}

fn copy(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &[], &["--profile"], true)?;
    if a.rest.len() != 2 {
        return Err("cp needs a source and a target, one of them as NAME:PATH".to_string());
    }
    let (from_box, from) = split_place(a.rest[0].as_str());
    let (to_box, to) = split_place(a.rest[1].as_str());
    if from_box.is_empty() == to_box.is_empty() {
        return Err("one side of cp has to be NAME:PATH, the other one a path on this Mac".to_string());
    }
    let s = session_of(profile_of(&a).as_str())?;
    let ask = |internal: &str, name: &str, path: &str| {
        let mut r = Request::new("exec");
        r.add("name", name);
        r.add("internal", internal);
        r.add("dst", path);
        r
    };
    // The copy goes through a private folder, so that it can get its new name there and nothing half done is left.
    let work = format!("{}/run/cp-{}-{}", util::cache_dir(), std::process::id(), util::random_id());
    util::make_dir(format!("{}/x", work).as_str())?;
    let result = if to_box.is_empty() {
        copy_out(&s, &ask("tarout", from_box.as_str(), from.as_str()), from.as_str(), to.as_str(), work.as_str())
    } else {
        let is_dir = simple(&s, &ask("isdir", to_box.as_str(), to.as_str()), true).map(|e| e.code == 0);
        match is_dir {
            Err(e) => Err(e),
            Ok(inside) => {
                let up = if inside {
                    to.clone()
                } else {
                    match to.trim_end_matches('/').rsplit_once('/') {
                        Some((d, _)) => if d.is_empty() {
                            "/".to_string()
                        } else {
                            d.to_string()
                        }, None => "/".to_string()
                    }
                };
                let name = if inside {
                    String::new()
                } else {
                    to.trim_end_matches('/').rsplit('/').next().unwrap_or(String::new())
                };
                copy_in(&s, &ask("tarin", to_box.as_str(), up.as_str()), from.as_str(), name.as_str(), work.as_str())
            }
        }
    };
    let _ = std::fs::remove_dir_all(std::path::Path::new(work.as_str()));
    result?;
    Ok(0)
}

fn sys(program: &str, args: &[&str]) -> Result<(), String> {
    match Command::new(program).args(args).env("COPYFILE_DISABLE", "1").status() {
        Ok(s) => if s.success() {
            Ok(())
        } else {
            Err(format!("{} failed", program))
        }, Err(e) => Err(format!("cannot run {}: {}", program, e))
    }
}

fn copy_out(s: &Session, r: &Request, from: &str, to: &str, work: &str) -> Result<(), String> {
    let tar = format!("{}/a.tar", work);
    let file = match std::fs::File::create(tar.as_str()) {
        Ok(f) => f, Err(e) => {
            return Err(format!("cannot create {}: {}", tar, e));
        }
    };
    let fd = s.open()?;
    r.send(fd);
    let received=receive_copy(fd,&file,from);
    util::close_fd(fd); received?;
    let inner = format!("{}/x", work);
    sys("tar", &["-xf", tar.as_str(), "--no-same-owner", "-C", inner.as_str()])?;
    let names = util::files_in(inner.as_str());
    if util::is_dir(to) {
        for n in &names {
            sys("cp", &["-RPp", format!("{}/{}", inner, n).as_str(), format!("{}/", to.trim_end_matches('/')).as_str()])?;
        }
        return Ok(());
    }
    if names.len() != 1 {
        return Err(format!("{} has to be a folder to take all of {}", to, from));
    }
    sys("cp", &["-RPp", format!("{}/{}", inner, names[0]).as_str(), to])
}

fn receive_copy(fd:i64,file:&std::fs::File,from:&str) -> Result<(),String> {
    let mut complete=false;
    let mut said = String::new();
    while let Some((kind, body)) = client::next_frame(fd) {
        if kind == b'O' {
            if !util::write_fd(file.as_raw_fd() as i64, &body) {
                return Err("cannot write; is the disk full?".to_string());
            }
        }
        else if kind == b'e' {
            util::write_fd(2, &body);
        }
        else if kind == b'M' {
            said = String::from_utf8_lossy(&body).to_string();
        }
        else if kind == b'X' {
            if body.len() == 4 && body[0] != 0 {
                return Err(if said.is_empty() {
                    format!("cannot copy {}", from)
                } else {
                    said
                });
            } complete=body.len()==4; break;
        }
    }
    if !complete { return Err("copy interrupted".to_string()); }
    Ok(())
}

fn copy_in(s: &Session, r: &Request, from: &str, name: &str, work: &str) -> Result<(), String> {
    let full=if from.starts_with("/") { from.to_string() } else { format!("{}/{}",std::env::current_dir().map_err(|e|e.to_string())?.display(),from) };
    let full=full.trim_end_matches('/');
    if full.is_empty() || name==".." {return Err("invalid copy path".to_string());}
    let (dir, base) = full.rsplit_once('/').unwrap();
    let mut top = dir.to_string();
    let mut item = base.to_string();
    if !name.is_empty() && name != base {
        top = format!("{}/x", work);
        item = name.to_string();
        sys("cp", &["-RPp", full, format!("{}/{}", top, item).as_str()])?;
    }
    if top.is_empty() {
        top = "/".to_string();
    }
    util::quiet_pipes();
    let mut child = match Command::new("tar").args(["--format", "gnutar", "--no-xattrs", "--no-mac-metadata", "-cf", "-", "-C", top.as_str(), "--"]).arg(format!("./{}", item)).env("COPYFILE_DISABLE", "1").stdout(Stdio::piped()).spawn() {
        Ok(c) => c, Err(e) => {
            return Err(format!("cannot run tar: {}", e));
        }
    };
    let out = child.stdout.take().unwrap();
    let fd = s.open()?;
    r.send(fd);
    let sender=std::thread::spawn(move || {
        let mut b: Vec<u8> = Vec::new();
        while util::read_some(out.as_raw_fd() as i64, &mut b, 65536) > 0 {
            if !util::send(fd, b'I', &b) {
                break;
            }
        }
        drop(out);
        util::send(fd,b'E',&Vec::new()); 0
    });
    let e=attend(fd,&Streams{input:false,tty:false,tar:-2,keep:false,signals:false,timeout_ms:0});
    util::no_more(fd);
    let _=sender.join();
    util::close_fd(fd);
    let packed = match child.wait() {
        Ok(x) => x.success(), Err(_) => false
    };
    let e = e?;
    if e.code != 0 || !packed {
        return Err(format!("cannot copy {}", from));
    }
    Ok(())
}

fn platforms(spec:&str)->Result<Vec<String>,String> {
    let mut result=Vec::new();
    for p in spec.split(',') {
        let arch=oci::platform(p)?;
        if p.is_empty() || result.contains(&arch) {return Err("missing or duplicate platform".to_string());}
        result.push(arch);
    }
    Ok(result)
}

fn build(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["--no-cache", "--pull", "-q", "--quiet", "--push"], &["-t", "--tag", "-f", "--file", "--build-arg", "--target", "--platform", "--network", "--net", "--cpus", "--cpu", "-m", "--memory", "--progress", "--secret", "--ssh", "--cache-from", "--cache-to", "--iidfile"], true)?;
    if a.rest.len() != 1 {
        return Err("build needs the folder with the files, for example: linack build -t app .".to_string());
    }
    let spec=a.get("--platform","--platform").unwrap_or("linux/arm64".to_string());
    if spec.contains(",") || a.has("--push","--push") {
        let targets=platforms(spec.as_str())?;
        let tags=a.all("-t","--tag");
        if tags.is_empty() || (targets.len()>1 && a.get("--iidfile","--iidfile").is_some()) {return Err("provide -t and omit --iidfile for a multi-platform build".to_string());}
        // Each child owns and shuts down its own VZ instance.
        for target in &targets {
            let mut batch=row(&["build","--platform",target.as_str()]);
            for (key,val) in &a.values {
                if key=="--platform" || key=="--push" {continue;}
                if ["-q","--quiet","--no-cache","--pull"].contains(&key.as_str()) {if val!="false" {batch.push(key.clone());}}
                else {batch.push(key.clone());batch.push(val.clone());}
            }
            batch.push(a.rest[0].clone());
            let status=Command::new(std::env::current_exe().map_err(|e|e.to_string())?).args(&batch).status().map_err(|e|e.to_string())?;
            if !status.success() {return Err(format!("build failed for {}",target));}
        }
        if a.has("--push","--push") {
            for tag in tags {println!("{}",oci::push(tag.as_str(),spec.as_str(),a.has("-q","--quiet"))?);}
        }
        return Ok(0);
    }
    let context = a.rest[0].clone();
    let mut file = a.get("--file", "-f").unwrap_or(format!("{}/Dockerfile", context));
    if a.get("--file", "-f").is_none() && !util::exists(file.as_str()) {
        let other = format!("{}/Containerfile", context);
        if util::exists(other.as_str()) {
            file = other;
        }
    }
    let shape = shape_of(&a)?;
    let since = std::time::Instant::now();
    let platform = oci::platform(a.get("--platform", "--platform").unwrap_or(String::new()).as_str())?;
    if platform == "linux/amd64" && !vm::has_rosetta() {
        return Err("linux/amd64 needs Rosetta; install it with: softwareupdate --install-rosetta --agree-to-license".to_string());
    }
    let progress=a.get("--progress","--progress").unwrap_or("auto".to_string());
    if !["auto","plain","quiet"].contains(&progress.as_str()) { return Err("--progress expects auto, plain or quiet".to_string()); }
    let quiet = a.has("--quiet", "-q") || progress=="quiet";
    let image = builder::build(&builder::Options {
        import:a.all("--cache-from","--cache-from"),export:a.all("--cache-to","--cache-to"),ssh:a.all("--ssh","--ssh"), secrets: a.all("--secret", "--secret"), context: context, file: file, tags: a.all("--tag", "-t"), platform: platform, target: a.get("--target", "--target").unwrap_or(String::new()), args: a.all("--build-arg", "--build-arg"), no_cache: a.has("--no-cache", "--no-cache"), pull: a.has("--pull", "--pull"), quiet: quiet, shape: shape
    })?;
    if !quiet {
        eprintln!("linack: built {} in {:.1} s", oci::short(image.name.as_str()), since.elapsed().as_millis() as f64 / 1000.0);
    }
    if let Some(path)=a.get("--iidfile","--iidfile") { util::write_file(path.as_str(),image.digest.as_str())?; }
    println!("{}", image.digest);
    Ok(0)
}

fn images(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["--json", "-q"], &[], true)?;
    let mut rows: Vec<Vec<String>> = vec![row(&["IMAGE", "PLATFORM", "SIZE", "AGE"])];
    let mut list: Vec<Value> = Vec::new();
    for i in oci::all() {
        let mut size: u64 = 0;
        for l in &i.layers {
            size += util::size_of(util::layer_path(l.as_str()).as_str());
        }
        if a.has("-q", "-q") {
            println!("{}", oci::short(i.name.as_str()));
        }
        list.push(json!( {
            "name": oci::short(i.name.as_str()), "platform": i.platform.clone(), "digest": i.digest.clone(), "bytes": size as i64, "created": i.created as i64, "built": i.built
        }));
        let age = if util::now() >= i.created { util::now() - i.created } else { 0 };
        rows.push(vec![oci::short(i.name.as_str()), i.platform.clone(), util::human(size), util::ago(age)]);
    }
    if a.has("--json", "--json") {
        println!("{}", Value::Array(list).to_string());
    } else if !a.has("-q", "-q") {
        table(&rows);
    }
    Ok(0)
}

fn profile_arg(a: &Args) -> Result<String, String> {
    let n = if a.rest.is_empty() {
        profile_of(a)
    } else {
        a.rest[0].clone()
    };
    if util::plain_name(n.as_str()) {
        Ok(n)
    } else {
        Err(format!("not a profile name: {}", n))
    }
}

fn start(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["--rosetta", "--no-rosetta"], &["--profile", "--cpus", "--cpu", "-m", "--memory", "--network", "--net"], true)?;
    let name = profile_arg(&a)?;
    if vm::keep_up(name.as_str()) {
        println!("{} is running already", name);
        return Ok(0);
    }
    let mut shape = shape_of(&a)?;
    let config=format!("{}/shape.json",vm::profile_dir(name.as_str()));
    if let Ok(text)=std::fs::read_to_string(config.as_str()) {
        if let Ok(old)=serde_json::from_str::<Shape>(text.as_str()) {
            if a.get("--cpus","--cpu").is_none() { shape.cpus=old.cpus; }
            if a.get("--memory","-m").is_none() { shape.memory=old.memory; }
            if a.get("--network","--net").is_none() { shape.net=old.net; }
            if !a.has("--rosetta","--rosetta") {shape.rosetta=old.rosetta && vm::has_rosetta();}
        }
    }
    if a.has("--rosetta", "--rosetta") && !shape.rosetta {
        return Err("Rosetta is not installed; install it with: softwareupdate --install-rosetta --agree-to-license".to_string());
    }
    if a.has("--no-rosetta", "--no-rosetta") {
        shape.rosetta = false;
    }
    let since = std::time::Instant::now();
    vm::start_warm(name.as_str(), &shape, false)?;
    util::write_file(config.as_str(),serde_json::to_string(&shape).unwrap().as_str())?;
    println!("{} started in {} ms ({} CPUs, {} MiB)", name, since.elapsed().as_millis(), shape.cpus, shape.memory);
    Ok(0)
}

fn stop(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["--all", "-a", "-f", "--force"], &["--profile"], true)?;
    let names = if a.has("--all", "-a") {
        vm::profiles()
    } else {
        vec![profile_arg(&a)?]
    };
    for n in names {
        let was = vm::stop_warm(n.as_str())?;
        if was || !a.has("--all", "-a") {
            println!("{} {}", n, if was {
                "stopped"
            } else {
                "is not running"
            });
        }
    }
    Ok(0)
}

fn delete(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["-f", "--force"], &["--profile"], true)?;
    let n = profile_arg(&a)?;
    if !util::is_dir(vm::profile_dir(n.as_str()).as_str()) {
        return Err(format!("there is no profile {}", n));
    }
    vm::stop_warm(n.as_str())?;
    if let Err(e) = std::fs::remove_dir_all(std::path::Path::new(vm::profile_dir(n.as_str()).as_str())) {
        return Err(format!("cannot delete the profile: {}", e));
    }
    oci::collect(false);
    println!("{} deleted", n);
    Ok(0)
}

fn describe(name: &str) -> Value {
    match vm::running(name) {
        None => json!( {
            "name": name, "state": "stopped"
        }),
        Some(p) => {
            let s = Session {
                profile: name.to_string()
            };
            let ping = simple_timeout(&s, &Request::new("ping"), true, 5000);
            let up_secs = if util::now() >= p.started { util::now() - p.started } else { 0 };
            match ping {
                Ok(e) => {
                    let said = String::from_utf8_lossy(&e.output).to_string();
                    let n = match containers(&s) {
                        Ok(c) => c.iter().filter(|x| x[1] == "running").count(), Err(_) => 0
                    };
                    json!( {
                        "name": name, "state": "running", "pid": p.pid, "cpus": p.shape.cpus, "memory_mib": p.shape.memory, "rosetta": p.shape.rosetta, "network": p.shape.net.clone(), "address": said.split('\t').nth(1).unwrap_or(String::new()), "containers": n as i64, "seconds": up_secs as i64
                    })
                }
                Err(_) => {
                    json!( {
                        "name": name, "state": "unresponsive", "pid": p.pid, "cpus": p.shape.cpus, "memory_mib": p.shape.memory, "rosetta": p.shape.rosetta, "network": p.shape.net.clone(), "address": "", "containers": 0, "seconds": up_secs as i64
                    })
                }
            }
        }
    }
}

fn status(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["--json"], &["--profile"], true)?;
    let v = describe(profile_arg(&a)?.as_str());
    if a.has("--json", "--json") {
        println!("{}", v.to_string());
    }
    else if v["state"].as_str() == Some("unresponsive") {
        let pname = v["name"].as_str().unwrap_or("");
        println!("{} is unresponsive (process {}); run 'linack vm stop{}' to recover", pname, v["pid"].as_i64().unwrap_or(0), if pname == "default" { String::new() } else { format!(" {}", pname) });
    }
    else if v["state"].as_str() == Some("running") {
        println!("{} is running (process {})", v["name"].as_str().unwrap_or(""), v["pid"].as_i64().unwrap_or(0));
        println!("CPUs {}, memory {} MiB, x86-64 programs {}", v["cpus"].as_i64().unwrap_or(0), v["memory_mib"].as_i64().unwrap_or(0), if v["rosetta"].as_bool() == Some(true) {
            "yes"
        } else {
            "no"
        });
        println!("network {}{}, containers {}, up for {}", v["network"].as_str().unwrap_or(""), if v["address"].as_str().unwrap_or("").is_empty() {
            String::new()
        } else {
            format!(" at {}", v["address"].as_str().unwrap_or(""))
        }, v["containers"].as_i64().unwrap_or(0), util::ago(v["seconds"].as_i64().unwrap_or(0) as u64));
    } else {
        println!("{} is stopped", v["name"].as_str().unwrap_or(""));
    }
    Ok(if v["state"].as_str() == Some("running") {
        0
    } else {
        3
    })
}

fn list(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["--json"], &[], true)?;
    let mut rows: Vec<Vec<String>> = vec![row(&["PROFILE", "STATE", "CPUS", "MEMORY", "NETWORK", "CONTAINERS"])];
    let mut all: Vec<Value> = Vec::new();
    for n in vm::profiles() {
        let v = describe(n.as_str());
        let on = v["state"].as_str() == Some("running");
        rows.push(vec![n, v["state"].as_str().unwrap_or("").to_string(), if on {
            format!("{}", v["cpus"].as_i64().unwrap_or(0))
        } else {
            "-".to_string()
        }, if on {
            format!("{} MiB", v["memory_mib"].as_i64().unwrap_or(0))
        } else {
            "-".to_string()
        }, v["network"].as_str().unwrap_or("-").to_string(), format!("{}", v["containers"].as_i64().unwrap_or(0))]);
        all.push(v);
    }
    if a.has("--json", "--json") {
        println!("{}", Value::Array(all).to_string());
    } else {
        table(&rows);
    }
    Ok(0)
}

fn system() -> String {
    match Command::new("sw_vers").arg("-productVersion").output() {
        Ok(o) => format!("macOS {}", String::from_utf8_lossy(&o.stdout).to_string().trim()), Err(_) => std::env::consts::OS.to_string()
    }
}

fn info() -> Result<i32, String> {
    let v = vm::info();
    println!("linack      {}", update::VERSION);
    println!("system      {} on {}", system(), std::env::consts::ARCH);
    println!("rosetta     {}", v["rosetta"].as_str().unwrap_or("unknown"));
    println!("boot files  {} ({})", util::boot_dir(), if boot::ready() {
        "ready"
    } else {
        "not downloaded yet"
    });
    println!("images      {} ({}, {})", util::store_dir(), oci::all().len(), util::human(util::disk_use(util::store_dir().as_str())));
    println!("profiles    {}/profiles", util::data_dir());
    Ok(0)
}

fn doctor() -> Result<i32, String> {
    let v = vm::info();
    let mut bad = 0;
    let mut check = |ok: bool, what: &str, fix: &str| {
        println!("{} {}{}", if ok {
            "ok  "
        } else {
            "FAIL"
        }, what, if ok || fix.is_empty() {
            String::new()
        } else {
            format!(": {}", fix)
        });
        if !ok {
            bad += 1;
        }
    };
    check(std::env::consts::OS == "macos" && std::env::consts::ARCH == "aarch64", "Mac with Apple silicon", "Linack needs one");
    check(v["supported"].as_bool() == Some(true), "virtualization is available", "this Mac, or the virtual machine it is in, does not allow it");
    let exe = match std::env::current_exe() {
        Ok(p) => p.display().to_string(), Err(_) => String::new()
    };
    let signed = match Command::new("codesign").args(["-d", "--entitlements", "-", exe.as_str()]).output() {
        Ok(o) => String::from_utf8_lossy(&o.stdout).to_string().contains("com.apple.security.virtualization"), Err(_) => false
    };
    check(signed, "signed for virtualization", "run scripts/sign_local.sh, or install a release");
    let rosetta = v["rosetta"].as_str() == Some("installed");
    println!("{} x86-64 programs{}", if rosetta {
        "ok  "
    } else {
        "note"
    }, if rosetta {
        ""
    } else {
        ": install Rosetta with: softwareupdate --install-rosetta --agree-to-license"
    });
    let files = boot::prepare(false);
    check(files.is_ok(), "boot files", files.err().unwrap_or(String::new()).as_str());
    let since = std::time::Instant::now();
    let mut shape = vm::default_shape();
    shape.net = "none".to_string();
    let booted = vm::shell_vm(&shape).and_then(|s| {
        let mut r = Request::new("run"); r.add("arg", "/bin/true"); let e = simple(&s, &r, true); let ms = since.elapsed().as_millis(); s.end(); e.map(|x| (x.code, ms))
    });
    match booted {
        Ok((0, ms)) => check(true, format!("a microVM started and ran a command in {} ms", ms).as_str(), ""), Ok((c, _)) => check(false, "a command in a microVM", format!("it ended with exit code {}", c).as_str()), Err(e) => check(false, "start of a microVM", e.as_str())
    }
    Ok(if bad == 0 {
        0
    } else {
        1
    })
}

fn registry(op: &str, args: &[String]) -> Result<i32, String> {
    let a = match op {
        "login" => Args::parse(args, &["--password-stdin"], &["-u", "--username", "-p", "--password"], true)?,
        "logout" => Args::parse(args, &[], &[], true)?,
        "load" => Args::parse(args, &[], &["-i", "--input"], true)?,
        "save" => Args::parse(args, &[], &["-o", "--output", "--platform"], true)?,
        _ => Args::parse(args, &["-q", "--quiet"], &["--platform"], true)?
    };
    let name = a.rest.first().cloned().unwrap_or(String::new());
    let platform = match a.get("--platform", "--platform") {
        Some(p) if op=="push" => p, Some(p) => oci::platform(p.as_str())?, None => String::new()
    };
    match op {
        "login" if a.rest.len() <= 1 => {
            let mut user = a.get("--username", "-u").unwrap_or(String::new());
            let terminal = std::io::stdin().is_terminal() && !a.has("--password-stdin", "--password-stdin");
            if user.is_empty() && terminal {
                eprint!("Username: ");
                let _ = std::io::stdin().read_line(&mut user);
                user = user.trim().to_string();
            }
            let mut pass = a.get("--password", "-p").unwrap_or(String::new());
            if pass.is_empty() && terminal { pass = util::password(); }
            if a.has("--password-stdin", "--password-stdin") {
                if !pass.is_empty() { return Err("use either -p or --password-stdin".to_string()); }
                let _ = std::io::stdin().read_line(&mut pass);
                pass = pass.trim_end_matches('\n').trim_end_matches('\r').to_string();
            }
            if user.is_empty() || user.contains(":") || pass.is_empty() { return Err("provide -u USER and --password-stdin".to_string()); }
            println!("logged in to {}", oci::login(name.as_str(), user.as_str(), pass.as_str())?);
        }
        "logout" if a.rest.len() <= 1 => {
            oci::logout(name.as_str())?;
            println!("logged out of {}", oci::normalize_server(name.as_str()));
        }
        "tag" if a.rest.len() == 2 => { oci::tag(name.as_str(), a.rest[1].as_str(), platform.as_str())?; }
        "push" if a.rest.len() == 1 => println!("{}", oci::push(name.as_str(), platform.as_str(), a.has("-q", "--quiet"))?),
        "save" => oci::save_archive(&a.rest, a.get("--output", "-o").unwrap_or(String::new()).as_str(), platform.as_str())?,
        "load" if a.rest.is_empty() => for tag in oci::load_archive(a.get("--input", "-i").unwrap_or(String::new()).as_str())? { println!("Loaded image: {}", tag); },
        _ => return Err(format!("invalid arguments for {}", op))
    }
    Ok(0)
}

fn resource_dir(kind: &str) -> String { format!("{}/{}s", util::data_dir(), kind) }
fn resource(kind: &str, name: &str, create: bool) -> Result<String, String> {
    if !util::plain_name(name) { return Err(format!("invalid {} name: {}", kind, name)); }
    if kind == "network" && ["none", "user", "default", "bridge", "nat"].contains(&name) {
        return Err(format!("reserved network name: {}", name));
    }
    let path = format!("{}/{}", resource_dir(kind), name);
    if create { util::make_dir(path.as_str())?; }
    if !util::is_dir(path.as_str()) { return Err(format!("no such {}: {}", kind, name)); }
    Ok(path)
}

fn metadata(s: &Session, name: &str) -> Result<Value, String> {
    let mut r = Request::new("meta"); r.add("name", name);
    let bytes = simple(s, &r, true)?.output;
    let text = String::from_utf8_lossy(&bytes).to_string();
    let (ip, data) = text.split_once('\n').ok_or("missing metadata".to_string())?;
    let mut v: Value = serde_json::from_str(data).map_err(|_| "invalid metadata".to_string())?;
    v["NetworkSettings"]["IPAddress"] = json!(ip);
    if let Some(networks) = v["NetworkSettings"]["Networks"].as_object_mut() {
        for (_, net) in networks.iter_mut() { net["IPAddress"] = json!(ip); }
    }
    Ok(v)
}

fn uses(kind: &str, name: &str) -> Result<Vec<Value>, String> {
    let mut users = Vec::new();
    for p in vm::profiles() {
        if vm::running(p.as_str()).is_none() {
            for f in util::files_in(vm::profile_dir(p.as_str()).as_str()) {
                if let Some(n)=f.strip_prefix("container-").and_then(|x|x.strip_suffix(".json")) {
                    let v=saved(p.as_str(),n)?;
                    if v["NetworkSettings"]["Networks"][name].is_object() && kind=="network" || kind=="volume" && v["Mounts"].as_array().map(|l|l.iter().any(|m|m["Name"].as_str()==Some(name))).unwrap_or(false) {
                        users.push(json!({"Name":n}));
                    }
                }
            }
            continue;
        }
        let s = Session { profile: p };
        for c in containers(&s)? {
            let v = metadata(&s, c[0].as_str())?;
            let used = if kind == "network" { v["NetworkSettings"]["Networks"][name].is_object() }
            else { v["Mounts"].as_array().map(|l| l.iter().any(|m| m["Name"].as_str() == Some(name))).unwrap_or(false) };
            if used { users.push(json!({"Name":c[0], "IPv4Address":v["NetworkSettings"]["IPAddress"]})); }
        }
    }
    Ok(users)
}

fn resources(kind: &str, args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["-q", "-f", "--force"], &[], true)?;
    if a.rest.is_empty() { return Err(format!("{} create|ls|inspect|rm|prune", kind)); }
    let op = a.rest[0].as_str();
    let all = ["ls", "list", "prune"].contains(&op);
    let names = if all { util::files_in(resource_dir(kind).as_str()) } else { a.rest[1..].to_vec() };
    if !all && names.is_empty() { return Err(format!("{} {} needs a name", kind, op)); }
    let mut inspected = Vec::new();
    for n in &names {
        if all && !util::plain_name(n.as_str()) { continue; }
        let path = resource(kind, n.as_str(), op == "create")?;
        match op {
            "create" | "ls" | "list" => println!("{}", n),
            "inspect" => inspected.push(json!({"Name": n, "Id": std::crypto::sha256::str(path.as_str()), "Driver": if kind == "network" { "bridge" } else { "local" }, "Mountpoint":path, "Containers":uses(kind, n.as_str())?})),
            "rm" | "prune" => {
                if !uses(kind, n.as_str())?.is_empty() {
                    if op == "prune" { continue; }
                    return Err(format!("{} {} is in use", kind, n));
                }
                std::fs::remove_dir_all(std::path::Path::new(path.as_str())).map_err(|e| format!("cannot remove {}: {}", n, e))?;
                let _=std::fs::remove_file(engine::resource_labels(kind,n.as_str()));
                println!("{}", n);
            }
            _ => return Err(format!("unknown {} command {}", kind, op))
        }
    }
    if op == "inspect" { println!("{}", serde_json::to_string_pretty(&inspected).unwrap()); }
    Ok(0)
}

fn system_prune(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["-f", "--force", "--volumes"], &[], true)?;
    if a.rest != vec!["prune".to_string()] { return Err("usage: linack system prune [-f]".to_string()); }
    if !a.has("-f", "--force") {
        eprintln!("Remove stopped containers, unused networks and build cache? [y/N]");
        let mut line = String::new(); let _ = std::io::stdin().read_line(&mut line);
        if !line.trim().eq_ignore_ascii_case("y") { return Ok(0); }
    }
    for p in vm::profiles() {
        if vm::running(p.as_str()).is_some() {
            for c in containers(&Session { profile: p.clone() })? {
                if c[1].starts_with("exited") { rm(&row(&["--profile", p.as_str(), c[0].as_str()]))?; }
            }
        }
    }
    resources("network", &row(&["prune"]))?;
    if a.has("--volumes", "--volumes") { resources("volume", &row(&["prune"]))?; }
    if !vm::profiles().iter().any(|p| vm::running(p.as_str()).is_some()) {
        println!("freed {}", util::human(oci::collect(true)));
    }
    Ok(0)
}

fn signal_number(text: &str) -> Result<i64, String> {
    let names = ["", "HUP", "INT", "QUIT", "ILL", "TRAP", "ABRT", "BUS", "FPE", "KILL", "USR1", "SEGV", "USR2", "PIPE", "ALRM", "TERM", "STKFLT", "CHLD", "CONT", "STOP", "TSTP", "TTIN", "TTOU", "URG", "XCPU", "XFSZ", "VTALRM", "PROF", "WINCH", "IO", "PWR", "SYS"];
    let up = text.to_uppercase();
    let code = up.strip_prefix("SIG").unwrap_or(up.as_str());
    let n = code.parse::<i64>().unwrap_or(names.iter().position(|x| *x == code).unwrap_or(0) as i64);
    if n < 1 || n > 64 { return Err(format!("invalid signal {}", text)); }
    Ok(n)
}

fn manage(op: &str, args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["--no-stream"], &["--profile", "-s", "--signal", "-t", "--time", "--timeout"], true)?;
    if !util::plain_name(profile_of(&a).as_str()) { return Err("invalid VM profile".to_string()); }
    if op == "stats" { return stats(&a); }
    if a.rest.is_empty() { return Err(format!("{} needs a name", op)); }
    let s = Session { profile: profile_of(&a) };
    let list = if vm::running(s.profile.as_str()).is_some() { containers(&s)? } else { Vec::new() };
    let mut out = Vec::new();
    for n in &a.rest {
        let Some(c) = list.iter().find(|c| c[0] == *n) else {
            if op == "inspect" {
                if let Some(i) = oci::find_any(n.as_str(), "")? { out.push(oci::inspect_json(&i)); continue; }
            }
            return Err(format!("no such container or image: {}", n));
        };
        let running = c[1] == "running";
        let mut v = metadata(&s, n.as_str())?;
        if op == "inspect" {
            v["State"] = json!({"Status": if running { "running" } else { "exited" }, "Running": running, "ExitCode": c[1].strip_prefix("exited ").unwrap_or("0").parse::<i64>().unwrap_or(0)});
            if v["Config"]["Healthcheck"].is_object() {
                let mut r=Request::new("health"); r.add("name",n.as_str());
                let status=String::from_utf8_lossy(&simple(&s,&r,true)?.output).to_string();
                if let Some((health,count))=status.split_once(' ') {v["State"]["Health"]=json!({"Status":health,"FailingStreak":count.parse::<i64>().unwrap_or(0)});}
            }
            v.as_object_mut().unwrap().remove("RunArgs"); out.push(v); continue;
        }
        if op == "port" {
            if let Some(ports) = v["NetworkSettings"]["Ports"].as_object() {
                for (key, values) in ports {
                    if let Some(bindings) = values.as_array() {
                        for b in bindings { println!("{} -> {}:{}", key, b["HostIp"].as_str().unwrap_or(""), b["HostPort"].as_str().unwrap_or("")); }
                    }
                }
            }
            continue;
        }
        if (op=="restart" || op=="start") && !running { resume(&s,n.as_str(),&mut v)?; continue; }
        if op=="start" { println!("{}",n); continue; }
        if op=="pause" || op=="unpause" {
            let mut r=Request::new(op); r.add("name",n.as_str()); simple(&s,&r,false)?;
            println!("{}",n); continue;
        }
        if op == "restart" && v["RunArgs"].as_array().map(|a| a.is_empty()).unwrap_or(true) {
            return Err("only detached containers can restart".to_string());
        }
        let mut r = Request::new(if op == "restart" { "restart" } else { "signal" });
        r.add("name", n.as_str());
        let default = if op == "kill" { "KILL" } else { v["Config"]["StopSignal"].as_str().unwrap_or("TERM") };
        let sig = signal_number(a.get("-s", "--signal").unwrap_or(default.to_string()).as_str())?;
        r.add("sig", format!("{}", sig).as_str());
        let mut rpc_ms = util::rpc_timeout_ms();
        if op != "kill" {
            let timeout = a.get("-t", "--time").or(a.get("--timeout", "--timeout")).unwrap_or("10".to_string());
            let secs = timeout.parse::<i64>().unwrap_or(-1);
            if secs < 0 { return Err("invalid timeout".to_string()); }
            r.add("grace", timeout.as_str());
            let want = (secs + 30) * 1000;
            if want > rpc_ms { rpc_ms = want; }
        }
        simple_timeout(&s, &r, false, rpc_ms)?;
        println!("{}", n);
    }
    if op == "inspect" { println!("{}", serde_json::to_string_pretty(&out).unwrap()); }
    Ok(0)
}

fn stats(a: &Args) -> Result<i32, String> {
    let s = session_of(profile_of(a).as_str())?;
    let mut prev = std::collections::HashMap::new();
    let mut sampled = false;
    let mut start = std::time::Instant::now();
    loop {
        let mut rows = vec![row(&["NAME", "CPU %", "RSS", "PIDS"])];
        let elapsed = start.elapsed().as_micros() as f64;
        start = std::time::Instant::now();
        for c in containers(&s)? {
            if c[1] != "running" || (!a.rest.is_empty() && !a.rest.contains(&c[0])) { continue; }
            let mut r = Request::new("stats"); r.add("name", c[0].as_str());
            let text = String::from_utf8_lossy(&simple(&s, &r, true)?.output).to_string();
            let values: Vec<u64> = text.split_whitespace().map(|x| x.parse::<u64>().unwrap_or(0)).collect();
            if values.len() != 3 { continue; }
            let old = prev.insert(c[0].clone(), values[0]);
            if let Some(before) = old {
                let pct = (values[0] as f64 - before as f64) * 100.0 / elapsed;
                rows.push(vec![c[0].clone(), format!("{:.2}%", pct), util::human(values[1]), format!("{}", values[2])]);
            }
        }
        if sampled && rows.len() == 1 && !a.rest.is_empty() { return Err("no matching running container".to_string()); }
        if sampled || prev.is_empty() {
            table(&rows);
            if a.has("--no-stream", "--no-stream") || prev.is_empty() { break; }
        }
        sampled = true;
        std::time::sleep_ms(if rows.len() > 1 { 1000 } else { 100 });
    }
    Ok(0)
}

fn command(name: &str, rest: &[String]) -> Result<i32, String> {
    match name {
        "compose" => compose::run(rest),
        "engine" if rest.len()==1 && rest[0]=="--host" => {println!("unix://{}/docker.sock",vm::profile_dir("default"));Ok(0)},
        "engine" if rest.is_empty() => engine::serve(),
        "_container" if rest.len()>=2 && ["start","stop","restart","pause","unpause","kill"].contains(&rest[0].as_str()) => manage(rest[0].as_str(),&rest[1..]),
        "run" => run(rest),
        "exec" => exec(rest),
        "shell" => shell(rest),
        "build" => build(rest),
        "pull" => {
            let a = Args::parse(rest, &["-q", "--quiet"], &["--platform"], true)?;
            if a.rest.is_empty() {
                return Err("pull needs an image".to_string());
            }
            for n in &a.rest {
                let i = oci::pull(n.as_str(), oci::platform(a.get("--platform", "--platform").unwrap_or(String::new()).as_str())?.as_str(), a.has("--quiet", "-q"))?;
                println!("{}", i.digest);
            }
            Ok(0)
        }
        "images" => images(rest),
        "history" if rest.len()==1 => {
            let image=oci::find_any(rest[0].as_str(),"")?.ok_or("no such image".to_string())?;
            for entry in oci::history(&image) {println!("{}\t{}",entry["Size"],entry["CreatedBy"].as_str().unwrap_or(""));}
            Ok(0)
        }
        "rmi" => {
            let a = Args::parse(rest, &["-f", "--force"], &[], true)?;
            if a.rest.is_empty() {
                return Err("rmi needs an image".to_string());
            }
            for n in &a.rest {
                oci::remove(n.as_str())?;
                println!("removed {}", n);
            }
            oci::collect(false);
            Ok(0)
        }
        "ps" => ps(rest),
        "rm" => rm(rest),
        "logs" => logs(rest),
        "wait" => wait(rest),
        "cp" => copy(rest),
        "start" => {
            let a=Args::parse(rest,&["--rosetta","--no-rosetta"], &["--profile","--cpus","--cpu","-m","--memory","--network","--net"],true)?;
            if !a.rest.is_empty() && util::plain_name(profile_of(&a).as_str()) && saved(profile_of(&a).as_str(),a.rest[0].as_str()).is_ok() {
                vm::start_warm(profile_of(&a).as_str(),&vm::default_shape(),true)?;
            }
            if !a.rest.is_empty() { if let Ok(s)=session_of(profile_of(&a).as_str()) {
                if containers(&s)?.iter().any(|c|c[0]==a.rest[0]) { return manage("start",rest); }
            } }
            start(rest)
        },
        "commit" => commit(rest),
        "top" | "diff" | "export" => snapshot(name,rest),
        "attach" => attach(rest),
        "stop" => {
            let a = Args::parse(rest, &["--all", "-a", "-f", "--force"], &["--profile", "--time", "-t", "--timeout", "--signal", "-s"], true)?;
            if !a.has("-a", "--all") && !a.rest.is_empty() {
                if let Ok(s) = session_of(profile_of(&a).as_str()) {
                    if containers(&s)?.iter().any(|c| c[0] == a.rest[0] && c[1] == "running") { return manage("stop", rest); }
                }
            }
            stop(rest)
        }
        "vm" if !rest.is_empty() => match rest[0].as_str() {
            "stop" => stop(&rest[1..]), "start" => start(&rest[1..]), "status" | "list" | "ls" | "delete" => command(rest[0].as_str(), &rest[1..]),
            _ => Err("vm start|stop|status|list|delete".to_string())
        },
        "pause" | "unpause" | "kill" | "restart" | "port" | "inspect" | "stats" => manage(name, rest),
        "system" => system_prune(rest),
        "volume" | "network" => resources(name, rest),
        "tag" | "push" | "save" | "load" | "login" | "logout" => registry(name, rest),
        "delete" => delete(rest),
        "status" => status(rest),
        "list" | "ls" => list(rest),
        "init" | "boot-assets" => {
            let a = Args::parse(rest, &["--force", "-f"], &[], true)?;
            boot::prepare(a.has("--force", "-f"))?;
            println!("boot files are ready in {}", util::boot_dir());
            Ok(0)
        }
        "info" => info(),
        "doctor" => doctor(),
        "gc" => {
            let a = Args::parse(rest, &["--all", "-a"], &["--older-than", "--max-size"], true)?;
            if !a.rest.is_empty() {
                return Err(format!("gc takes no positional arguments: {}", a.rest[0]));
            }
            let older_than = match a.get("--older-than", "--older-than") {
                Some(v) => Some(util::parse_duration(v.as_str())?),
                None => None,
            };
            let max_size = match a.get("--max-size", "--max-size") {
                Some(v) => Some(util::parse_bytes(v.as_str())?),
                None => None,
            };
            let freed = oci::collect_with(&oci::GcOptions {
                all: a.has("--all", "-a"),
                older_than: older_than,
                max_size: max_size,
            })?;
            for p in vm::profiles() {
                if vm::running(p.as_str()).is_some() {simple(&Session{profile:p},&Request::new("trim"),true)?;}
            }
            println!("freed {}", util::human(freed));
            Ok(0)
        }
        _ => Err(format!("unknown command {}; see linack --help", name)),
    }
}

fn main() {
    util::quiet_pipes();
    let args: Vec<String> = std::env::args().collect::<Vec<String>>();
    let name = if args.len() > 1 {
        args[1].clone()
    } else {
        "--help".to_string()
    };
    let rest: Vec<String> = if args.len() > 2 {
        args[2..].to_vec()
    } else {
        Vec::new()
    };
    if name == "_unzstd" { std::process::exit(layer::unzstd()); }
    if name == "_vm-host" {
        if let Err(e) = vm::host(if rest.is_empty() {
            ""
        } else {
            rest[0].as_str()
        }) {
            eprintln!("linack: {}", e);
        }
        std::process::exit(1);
    }
    if name == "--version" || name == "-V" || name == "version" {
        println!("linack {}", update::VERSION);
        return;
    }
    if name == "--help" || name == "-h" || name == "help" {
        println!("{}", HELP);
        return;
    }
    if name == "update" {
        std::process::exit(update::run_update_cli(&rest));
    }
    let code = match command(name.as_str(), &rest) {
        Ok(c) => c, Err(e) => {
            eprintln!("linack: {}", e);
            125
        }
    };
    if name != "save" { update::maybe_print_notice(); }
    std::process::exit(code);
}

#[test]
fn options_are_read_as_docker_does() {
    let list: Vec<String> = ["-it", "-v/a:/b", "--name=x", "-e", "A=1", "alpine", "ls", "-l"].iter().map(|s| s.to_string()).collect::<Vec<String>>();
    let a = Args::parse(&list, &["-i", "-t"], &["-v", "--name", "-e"], false).unwrap();
    assert!(a.has("-i", "-i") && a.has("-t", "-t"));
    assert_eq!(a.get("-v", "-v"), Some("/a:/b".to_string()));
    assert_eq!(a.get("--name", "--name"), Some("x".to_string()));
    assert_eq!(a.rest, vec!["alpine".to_string(), "ls".to_string(), "-l".to_string()]);
    assert!(Args::parse(&["--nope".to_string()], &[], &[], false).is_err());
}

#[test]
fn volumes_need_full_guest_paths() {
    assert!(volume("/tmp:relative").is_err());
    assert!(volume("/tmp").is_err());
    assert!(volume("/no/such/place:/x").is_err());
    let v = volume("/tmp:/x:ro").unwrap();
    assert!(v.ro && v.guest == "/x" && v.name.is_empty());
    let f = volume("/etc/hosts:/h").unwrap();
    assert_eq!(f.name, "hosts".to_string());
}

#[test]
fn places_of_cp() {
    assert_eq!(split_place("web:/a").0, "web".to_string());
    assert_eq!(split_place("./a").0, String::new());
}

#[test]
fn gc_options_parse_older_than_and_max_size() {
    let a = Args::parse(&["--all".to_string(), "--older-than".to_string(), "7d".to_string(), "--max-size=4G".to_string()], &["--all", "-a"], &["--older-than", "--max-size"], true).unwrap();
    assert!(a.has("--all", "-a"));
    assert_eq!(a.get("--older-than", "--older-than"), Some("7d".to_string()));
    assert_eq!(a.get("--max-size", "--max-size"), Some("4G".to_string()));
    assert_eq!(util::parse_duration("7d").unwrap(), 604800);
    assert_eq!(util::parse_bytes("4G").unwrap(), 4294967296);
}
