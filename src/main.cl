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
  logs NAME                            show the output of a detached container
  wait NAME                            wait until it ends and return its exit code
  cp SOURCE TARGET                     copy files; NAME:PATH is inside a container
  rm [-f] NAME...                      remove containers

Images
  build [-t NAME] [-f FILE] FOLDER     build an image from a Dockerfile
  pull IMAGE                           download an image
  images                               list images
  rmi IMAGE...                         remove images

Warm microVMs
  start [NAME]                         keep a microVM running, so that commands start at once
  stop [NAME] [--all]                  stop it
  status [NAME]                        show one
  list                                 show all
  delete NAME                          stop one and remove its files

Maintenance
  init                                 download what microVMs start from
  info, doctor                         show versions and places; check this Mac
  gc [--all]                           delete unused layers; with --all the build cache, too
  update [--check | --skip | --auto on|off|status | --rollback]
  --version, --help

Options of run
  -i, --interactive    pass standard input on        -t, --tty        use a terminal
  -d, --detach         keep running in the background --name NAME      name of the container
  -v HOST:GUEST[:ro]   share a folder or a file       -e NAME=VALUE    set a variable (--env-file FILE)
  -w FOLDER            start in this folder           -u USER[:GROUP]  run as this user
  -p [IP:]PORT:PORT    open a port of the Mac         --network user | nat | none
  --platform linux/arm64 | linux/amd64
  --cpus N  --memory SIZE                             --entrypoint PROGRAM
  --hostname NAME  --pull always                      --rm             (containers are always removed)
  --cold               use a new microVM also when a warm one runs
  --profile NAME       use this warm microVM
start takes --cpus, --memory, --network and --no-rosetta. build takes --build-arg, --target, --platform, --no-cache, --network,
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
        s.cpus = match c.split('.').next().unwrap_or(String::new()).parse::<i64>() {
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
        } "user" | "bridge" | "default" => {} n => {
            return Err(format!("unknown network {}; use user, nat or none", n));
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
    if host.starts_with("~/") {
        host = format!("{}{}", util::home(), &host[1..]);
    }
    if util::plain_name(host.as_str()) && !host.contains("/") {
        host = format!("{}/volumes/{}", util::data_dir(), host);
        util::make_dir(host.as_str())?;
    }
    let full = match std::fs::canonicalize(host.as_str()) {
        Ok(x) => x.display().to_string(), Err(_) => {
            return Err(format!("-v {}: {} does not exist on this Mac", text, host));
        }
    };
    if util::is_dir(full.as_str()) {
        return Ok(Volume {
            path: full, name: String::new(), guest: p[1].clone(), ro: ro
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
        }, name: name.to_string(), guest: p[1].clone(), ro: ro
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
            let t = l.trim();
            if !t.is_empty() && !t.starts_with("#") && t.contains("=") {
                out.push(t.to_string());
            }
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
        if !std::io::stdin().is_terminal() {
            return Err("-t needs a terminal as standard input; leave it out in scripts and pipes".to_string());
        }
        let (rows, cols) = util::tty_size();
        r.add("tty", "1");
        r.add("rows", format!("{}", rows).as_str());
        r.add("cols", format!("{}", cols).as_str());
        r.add("env", format!("TERM={}", std::env::var("TERM").unwrap_or("xterm".to_string())).as_str());
    }
    Ok(Streams {
        input: tty || a.has("--interactive", "-i"), tty: tty, tar: -1, keep: false, signals: true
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

fn simple(s: &Session, r: &Request, keep: bool) -> Result<Ended, String> {
    let fd = s.open()?;
    r.send(fd);
    let e = attend(fd, &Streams {
        input: false, tty: false, tar: -1, keep: keep, signals: false
    });
    util::close_fd(fd);
    e
}

fn run(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["-i", "--interactive", "-t", "--tty", "-d", "--detach", "--rm", "--cold", "--init", "--privileged"],
    &["-v", "--volume", "-e", "--env", "--env-file", "-w", "--workdir", "-u", "--user", "--name", "--platform", "--network", "--net", "--cpus", "--cpu", "-m", "--memory", "--entrypoint", "-h", "--hostname", "--pull", "--profile", "-p", "--publish"], false)?;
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
    let mut ports: Vec<Port> = Vec::new();
    for p in a.all("--publish", "-p") {
        ports.push(net::port(p.as_str())?);
    }
    if !ports.is_empty() && shape.net != "user" {
        return Err("-p works with --network user only".to_string());
    }
    let detach = a.has("--detach", "-d");
    if detach && a.has("--tty", "-t") {
        return Err("-d and -t do not go together".to_string());
    }
    let name = a.get("--name", "--name").unwrap_or(format!("c-{}", util::random_id()));
    if !util::plain_name(name.as_str()) {
        return Err(format!("not a name for a container: {}", name));
    }
    let image = oci::need(a.rest[0].as_str(), platform.as_str(), a.get("--pull", "--pull") == Some("always".to_string()))?;
    let mut r = Request::new("run");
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
    for x in own {
        argv.push(x);
    }
    if argv.is_empty() {
        return Err(format!("{} names no command to run; add one", a.rest[0]));
    }
    for x in &argv {
        r.add("arg", x.as_str());
    }
    for e in &image.settings.env {
        r.add("env", e.as_str());
    }
    for e in environment(&a)? {
        r.add("env", e.as_str());
    }
    r.add("cwd", a.get("--workdir", "-w").unwrap_or(image.settings.cwd.clone()).as_str());
    r.add("user", a.get("--user", "-u").unwrap_or(image.settings.user.clone()).as_str());
    r.add("name", name.as_str());
    r.add("host", a.get("--hostname", "-h").unwrap_or(name.clone()).as_str());
    r.add("info", format!("{}\t{}", oci::short(image.name.as_str()), argv.join(" ").replace("\n", " ").replace("\t", " ").chars().take(200).collect::<String>()).as_str());
    r.add("net", shape.net.as_str());
    r.flag("detach", detach);
    r.flag("keep", detach && !a.has("--rm", "--rm"));

    let profile = profile_of(&a);
    let named = a.get("--profile", "--profile").is_some();
    if a.has("--cold", "--cold") && (detach || named) {
        return Err("--cold does not go together with -d or --profile".to_string());
    }
    let own_vm = a.has("--cold", "--cold") || ((a.get("--cpus", "--cpu").is_some() || a.get("--memory", "-m").is_some()) && !named && !detach);
    // A held connection: the microVM of a profile cannot end between here and the request.
    let mut held: i64 = -1;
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
    } else if named {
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
        match vm::running("default") {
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
    let mut setup_err = String::new();
    for (i, v) in volumes.iter().enumerate() {
        match session.attach(fd, i, v) {
            Ok(tag) => {
                let sub = if v.name.is_empty() {
                    tag
                } else {
                    format!("{}/{}", tag, v.name)
                };
                r.add("vol", format!("vols|{}|{}|{}", sub, v.guest, if v.ro {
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
        for p in &ports {
            if let Err(e) = session.publish(fd, name.as_str(), p) {
                setup_err = e;
                break;
            }
        }
    }
    if !setup_err.is_empty() {
        util::close_fd(fd);
        session.end();
        return Err(setup_err);
    }
    r.send(fd);
    let ended = attend(fd, &if detach {
        Streams {
            input: false, tty: false, tar: -1, keep: true, signals: false
        }
    } else {
        streams
    });
    util::close_fd(fd);
    session.end();
    let code = ended?.code;
    if detach && code == 0 {
        println!("{}", name);
    }
    Ok(code)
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
    if vm::running(profile_of(&a).as_str()).is_some() {
        list.push("--vm".to_string());
        list.push("/bin/sh".to_string());
        return exec(&list);
    }
    let s = vm::cold(&vm::default_shape(), &Vec::new())?;
    let mut r = Request::new("run");
    let t = Args::parse(&["-it".to_string()], &["-i", "-t"], &[], false)?;
    let streams = terminal(&mut r, &t)?;
    r.add("arg", "/bin/sh");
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
    for n in &a.rest {
        let mut r = Request::new("remove");
        r.add("name", n.as_str());
        r.flag("keep", a.has("--force", "-f"));
        simple(&s, &r, false)?;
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
    Ok(0)
}

fn logs(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &[], &["--profile"], true)?;
    if a.rest.len() != 1 {
        return Err("logs needs the name of a container".to_string());
    }
    let mut r = Request::new("logs");
    r.add("name", a.rest[0].as_str());
    Ok(simple(&session_of(profile_of(&a).as_str())?, &r, false)?.code)
}

fn wait(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &[], &["--profile"], true)?;
    if a.rest.len() != 1 {
        return Err("wait needs the name of a container".to_string());
    }
    let mut r = Request::new("wait");
    r.add("name", a.rest[0].as_str());
    Ok(simple(&session_of(profile_of(&a).as_str())?, &r, false)?.code)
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
    let work = format!("{}/run/cp-{}", util::cache_dir(), util::random_id());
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
            } break;
        }
    }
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

fn copy_in(s: &Session, r: &Request, from: &str, name: &str, work: &str) -> Result<(), String> {
    let full = match std::fs::canonicalize(from) {
        Ok(p) => p.display().to_string(), Err(e) => {
            return Err(format!("{}: {}", from, e));
        }
    };
    let (dir, base) = full.rsplit_once('/').unwrap();
    let mut top = dir.to_string();
    let mut item = base.to_string();
    if !name.is_empty() && name != base {
        top = format!("{}/x", work);
        item = name.to_string();
        sys("cp", &["-RPp", full.as_str(), format!("{}/{}", top, item).as_str()])?;
    }
    if top.is_empty() {
        top = "/".to_string();
    }
    let mut child = match Command::new("tar").args(["--format", "gnutar", "--no-xattrs", "--no-mac-metadata", "-cf", "-", "-C", top.as_str(), "--"]).arg(format!("./{}", item)).env("COPYFILE_DISABLE", "1").stdout(Stdio::piped()).spawn() {
        Ok(c) => c, Err(e) => {
            return Err(format!("cannot run tar: {}", e));
        }
    };
    let out = child.stdout.take().unwrap();
    let fd = s.open()?;
    r.send(fd);
    let mut b: Vec<u8> = Vec::new();
    while util::read_some(out.as_raw_fd() as i64, &mut b, 65536) > 0 {
        if !util::send(fd, b'I', &b) {
            break;
        }
    }
    drop(out);
    let packed = match child.wait() {
        Ok(x) => x.success(), Err(_) => false
    };
    let e = attend(fd, &Streams {
        input: false, tty: false, tar: -1, keep: false, signals: false
    });
    util::close_fd(fd);
    let e = e?;
    if e.code != 0 || !packed {
        return Err(format!("cannot copy {}", from));
    }
    Ok(())
}

fn build(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["--no-cache", "--pull", "-q", "--quiet"], &["-t", "--tag", "-f", "--file", "--build-arg", "--target", "--platform", "--network", "--net", "--cpus", "--cpu", "-m", "--memory", "--progress"], true)?;
    if a.rest.len() != 1 {
        return Err("build needs the folder with the files, for example: linack build -t app .".to_string());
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
    let quiet = a.has("--quiet", "-q");
    let image = builder::build(&builder::Options {
        context: context, file: file, tags: a.all("--tag", "-t"), platform: platform, target: a.get("--target", "--target").unwrap_or(String::new()), args: a.all("--build-arg", "--build-arg"), no_cache: a.has("--no-cache", "--no-cache"), pull: a.has("--pull", "--pull"), quiet: quiet, shape: shape
    })?;
    if !quiet {
        eprintln!("linack: built {} in {:.1} s", oci::short(image.name.as_str()), since.elapsed().as_millis() as f64 / 1000.0);
    }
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
    if a.has("--rosetta", "--rosetta") && !shape.rosetta {
        return Err("Rosetta is not installed; install it with: softwareupdate --install-rosetta --agree-to-license".to_string());
    }
    if a.has("--no-rosetta", "--no-rosetta") {
        shape.rosetta = false;
    }
    let since = std::time::Instant::now();
    vm::start_warm(name.as_str(), &shape, false)?;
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
            let said = match simple(&s, &Request::new("ping"), true) {
                Ok(e) => String::from_utf8_lossy(&e.output).to_string(), Err(_) => String::new()
            };
            let n = match containers(&s) {
                Ok(c) => c.iter().filter(|x| x[1] == "running").count(), Err(_) => 0
            };
            let up_secs = if util::now() >= p.started { util::now() - p.started } else { 0 };
            json!( {
                "name": name, "state": "running", "pid": p.pid, "cpus": p.shape.cpus, "memory_mib": p.shape.memory, "rosetta": p.shape.rosetta, "network": p.shape.net.clone(), "address": said.split('\t').nth(1).unwrap_or(String::new()), "containers": n as i64, "seconds": up_secs as i64
            })
        }
    }
}

fn status(args: &[String]) -> Result<i32, String> {
    let a = Args::parse(args, &["--json"], &["--profile"], true)?;
    let v = describe(profile_arg(&a)?.as_str());
    if a.has("--json", "--json") {
        println!("{}", v.to_string());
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
    let booted = vm::cold(&shape, &Vec::new()).and_then(|s| {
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

fn command(name: &str, rest: &[String]) -> Result<i32, String> {
    match name {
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
        "rmi" => {
            let a = Args::parse(rest, &["-f", "--force"], &[], true)?;
            if a.rest.is_empty() {
                return Err("rmi needs an image".to_string());
            }
            for n in &a.rest {
                oci::remove(n.as_str())?;
                println!("removed {}", n);
            }
            if !vm::profiles().iter().any(|p| vm::running(p.as_str()).is_some()) {
                oci::collect(false);
            }
            Ok(0)
        }
        "ps" => ps(rest),
        "rm" => rm(rest),
        "logs" => logs(rest),
        "wait" => wait(rest),
        "cp" => copy(rest),
        "start" => start(rest),
        "stop" => stop(rest),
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
            let a = Args::parse(rest, &["--all", "-a"], &[], true)?;
            if vm::profiles().iter().any(|p| vm::running(p.as_str()).is_some()) {
                return Err("stop the warm microVMs first, they may be using these files: linack stop --all".to_string());
            }
            println!("freed {}", util::human(oci::collect(a.has("--all", "-a"))));
            Ok(0)
        }
        _ => Err(format!("unknown command {}; see linack --help", name)),
    }
}

fn main() {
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
    update::maybe_print_notice();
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
