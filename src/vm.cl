// SPDX-License-Identifier: Apache-2.0
// MicroVMs. A cold one lives inside the command that needs it and ends with it. A warm one belongs to a profile: a process in the
// background owns it and passes connections from a private Unix socket on to the guest.

use std::os::fd::AsRawFd;
use std::os::fd::IntoRawFd;
use std::os::unix::net:: {
    UnixListener, UnixStream
};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::process:: {
    Command, Stdio
};
use std::sync:: {
    Arc, Mutex
};
use serde_json:: {
    json, Value
};
use crate::boot;
use crate::client;
use crate::net;
use crate::net::Port;
use crate::util;

extern "C" {
    #[axiom]
    fn lk_vm_info() -> String;
    #[axiom]
    fn lk_vm_start(config: String) -> String;
    #[axiom]
    fn lk_vm_connect(port: i64) -> i64;
    #[axiom]
    fn lk_vm_connect_timeout(port: i64, timeout_ms: i64) -> i64;
    #[axiom]
    fn lk_vm_accept() -> i64;
    #[axiom]
    fn lk_vm_share(tag: String, path: String, ro: i64) -> String;
    #[axiom]
    fn lk_vm_running() -> i64;
    #[axiom]
    fn lk_vm_stop();
}

const PORT: i64 = 5555;
const SCRATCH: u64 = 17179869184;
const BUSY: i32 = 75; // another process of this profile is starting or stopping

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct Shape {
    pub cpus: i64, pub memory: i64, pub net: String, pub rosetta: bool
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct Volume {
    pub path: String, pub name: String, pub guest: String, pub ro: bool, pub disk:bool, pub seed:bool
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct Profile {
    pub name: String, pub pid: i64, pub shape: Shape, pub started: u64, pub on_demand: bool, pub holds: bool, pub credit: bool, pub health: bool
}

/// Where a request goes: the microVM of this process, or that of a profile.
#[derive(Clone, Debug)]
pub struct Session {
    pub profile: String
}

pub fn info() -> Value {
    serde_json::from_str(unsafe {
        lk_vm_info()
    }.as_str()).unwrap_or(json!( {}))
}

pub fn has_rosetta() -> bool {
    info()["rosetta"].as_str() == Some("installed")
}

pub fn default_shape() -> Shape {
    let cpus = info()["cpus"].as_i64().unwrap_or(4);
    Shape {
        cpus: if cpus > 4 {
            4
        } else {
            cpus
        }, memory: 2048, net: "user".to_string(), rosetta: has_rosetta()
    }
}

fn disk_journal(path: &str) -> Option<bool> {
    let Ok(f) = std::fs::File::open(path) else { return None; };
    let mut sb = vec![0u8; 1024];
    if f.read_exact_at(&mut sb, 1024).is_err() { return None; }
    let magic = (sb[56] as u16) | ((sb[57] as u16) << 8);
    let compat = (sb[92] as u32) | ((sb[93] as u32) << 8) | ((sb[94] as u32) << 16) | ((sb[95] as u32) << 24);
    if magic == 0xef53 { Some((compat & 4) != 0) } else { None }
}

fn start(shape: &Shape, volumes: &Vec<Volume>, profile: &str, sockets:net::Sockets,lean:bool) -> Result<(), String> {
    boot::prepare(false)?;
    util::make_dir(util::store_dir().as_str())?;
    let dir = format!("{}/run", util::cache_dir());
    util::make_dir(dir.as_str())?;
    let id = util::random_id();
    let mut locks=Vec::new();
    for v in volumes { if v.disk { locks.push(lock_disk(v.path.as_str())?); } }
    let swap = format!("{}/{}.swap", dir, id);
    let console = format!("{}/{}.log", dir, id);
    let made = std::fs::File::create(swap.as_str()).and_then(|f| f.set_len(SCRATCH));
    if let Err(e) = made {
        let _ = std::fs::remove_file(swap.as_str());
        return Err(format!("cannot create {}: {}", swap, e));
    }
    // Only a newly created staging file may be formatted. Publish it after
    // the guest has mounted it, while the profile lock is held.
    let warm_vols=!profile.is_empty();
    let disk=format!("{}/containers.ext",profile_dir(profile));
    let fresh=warm_vols && !util::exists(disk.as_str());
    let migrate=warm_vols && !fresh && disk_journal(disk.as_str()) == Some(false);
    let attach=if fresh {format!("{}.new",disk)} else if migrate {format!("{}.migrating",disk)} else {disk.clone()};
    if fresh || migrate {
        let _=std::fs::remove_file(attach.as_str());
        if let Err(e)=std::fs::File::create(attach.as_str()).and_then(|f| f.set_len(4294967296)) {
            let _=std::fs::remove_file(swap.as_str()); return Err(format!("cannot create profile disk: {}",e));
        }
    }
    let mut shares: Vec<Value> = Vec::new();
    for (i, v) in volumes.iter().enumerate() {
        shares.push(json!( {
            "tag": format!("vol{}", i), "path": v.path.clone(), "ro": v.ro && !v.disk, "disk":v.disk
        }));
    }
    let config = json!( {
        "kernel": boot::kernel(), "initrd": if lean {boot::lean()}else{boot::initrd()}, "modules": boot::modules(), "swap": swap.clone(), "console": console.clone(),
        "persistent":attach.clone(),
        "migrate_src":if migrate {disk.clone()} else {String::new()},
        "cmdline": format!("console=hvc0 quiet panic=1 root=/dev/ram0 rdinit=/init linack.disk={} linack.net={} linack.rosetta={}",if migrate {3} else if fresh {2} else if warm_vols {1} else {0}, if shape.net == "nat" {
            1
        } else if shape.net == "user" {
            2
        } else {
            0
        }, if shape.rosetta {
            1
        } else {
            0
        }),
        "store": util::store_dir(), "cpus": shape.cpus, "memory": shape.memory, "net": shape.net == "nat", "out": if shape.net == "user" {
            net::PORT
        } else {
            0
        }, "rosetta": shape.rosetta, "volumes": Value::Array(shares), "vols": warm_vols
    });
    let failed = unsafe {
        lk_vm_start(config.to_string())
    };
    // The microVM has the scratch disk open, so its space is free again as soon as the microVM ends, however it ends.
    let _ = std::fs::remove_file(swap.as_str());
    let mut result: Result<(), String> = Ok(());
    if !failed.is_empty() {
        let hint = if failed.contains("entitlement") {
            "\nlinack: this copy is not signed for virtualization; run scripts/sign_local.sh"
        } else {
            ""
        };
        result = Err(format!("{}{}", failed, hint));
    } else {
        if shape.net == "user" {
            let _out = std::thread::spawn(move || {
                loop {
                    let fd = unsafe {
                        lk_vm_accept()
                    };
                    if fd < 0 {
                        break;
                    }
                    let allowed=sockets.clone();
                    let _one = std::thread::spawn(move || {
                        net::carry(fd,&allowed);
                    });
                }
            });
        }
        let since = std::time::Instant::now();
        loop {
            let fd = unsafe {
                lk_vm_connect(PORT)
            };
            if fd >= 0 {
                util::close_fd(fd);
                break;
            }
            let ended = unsafe {
                lk_vm_running()
            } == 0;
            let timeout = if migrate { 300 } else { 30 };
            if ended || since.elapsed().as_secs() >= timeout {
                let said = std::fs::read_to_string(console.as_str()).unwrap_or(String::new());
                result = Err(format!("the microVM {}. Its console said:\n{}", if ended {
                    "ended while it started"
                } else {
                    "timed out waiting for the guest"
                }, said));
                unsafe {
                    lk_vm_stop();
                }
                break;
            }
            std::time::sleep_ms(3);
        }
    }
    if result.is_ok() {
        // Cold VM ends with this process. Keep exclusive access until exit.
        for file in locks { let _ = file.into_raw_fd(); }
    }
    let _ = std::fs::remove_file(console.as_str());
    if fresh || migrate {
        if result.is_ok() && (!migrate || disk_journal(attach.as_str()) == Some(true)) {
            std::fs::rename(attach.as_str(),disk.as_str()).map_err(|e|format!("cannot save profile disk: {}",e))?;
        } else {
            let _=std::fs::remove_file(attach.as_str());
            if result.is_ok() && migrate { return Err("migrated profile disk missing journal; kept original disk".to_string()); }
        }
    }
    result
}

pub fn shell_vm(shape:&Shape)->Result<Session,String> {
    start(shape,&Vec::new(),"",net::Sockets::default(),false)?;
    Ok(Session{profile:String::new()})
}

pub fn cold(shape: &Shape, volumes: &Vec<Volume>) -> Result<Session, String> {
    cold_with_sockets(shape,volumes,net::Sockets::default())
}

pub fn cold_with_sockets(shape:&Shape,volumes:&Vec<Volume>,sockets:net::Sockets)->Result<Session,String> {
    start(shape, volumes, "",sockets,true)?;
    Ok(Session {
        profile: String::new()
    })
}

impl Session {
    pub fn is_cold(&self) -> bool {
        self.profile.is_empty()
    }

    /// A new connection to the guest.
    pub fn open(&self) -> Result<i64, String> {
        if self.is_cold() {
            let fd = unsafe {
                lk_vm_connect(PORT)
            };
            return if fd >= 0 {
                Ok(fd)
            } else {
                Err("the microVM does not answer".to_string())
            };
        }
        match UnixStream::connect(socket_path(self.profile.as_str()).as_str()) {
            Ok(s) => Ok(s.into_raw_fd() as i64),
            Err(e) => Err(format!("cannot reach the microVM of profile {}: {}", self.profile, e)),
        }
    }

    /// The tag under which the guest finds a folder. A cold microVM got its folders when it started.
    pub fn attach(&self, fd: i64, index: usize, v: &Volume) -> Result<String, String> {
        if self.is_cold() {
            return Ok(format!("vol{}", index));
        }
        if !util::send_timeout(fd, b'V', &json!( {
            "path": v.path.clone(), "ro": v.ro && !v.disk, "disk":v.disk
        }).to_string().into_bytes(), 5000) {
            return Err("timed out sending share request to microVM".to_string());
        }
        match client::next_frame_timeout(fd, 10000) {
            Ok((b'V', b)) => Ok(String::from_utf8_lossy(&b).to_string()),
            Ok((b'M', b)) => Err(String::from_utf8_lossy(&b).to_string()),
            Err(client::FrameErr::Timeout) => Err("timed out waiting for microVM to attach folder".to_string()),
            _ => Err("the microVM closed the connection".to_string()),
        }
    }

    /// Opens a port of the Mac for a container.
    pub fn publish(&self, fd: i64, name: &str, p: &Port) -> Result<i64, String> {
        if self.is_cold() {
            return Ok(net::listen(p, name)?.bound);
        }
        if !util::send_timeout(fd, b'P', &json!( {
            "name": name, "port": serde_json::to_value(p).unwrap()
        }).to_string().into_bytes(), 5000) {
            return Err("timed out sending port request to microVM".to_string());
        }
        match client::next_frame_timeout(fd, 10000) {
            Ok((b'P', b)) => Ok(String::from_utf8_lossy(&b).to_string().parse::<i64>().unwrap_or(p.outside)),
            Ok((b'M', b)) => Err(String::from_utf8_lossy(&b).to_string()),
            Err(client::FrameErr::Timeout) => Err("timed out waiting for microVM to publish port".to_string()),
            _ => Err("the microVM closed the connection".to_string()),
        }
    }

    pub fn end(&self) {
        if self.is_cold() {
            unsafe {
                lk_vm_stop();
            }
        }
    }
}

/// A connection to the guest of this process.
pub fn dial() -> i64 {
    unsafe {
        lk_vm_connect(PORT)
    }
}

pub fn dial_timeout(timeout_ms: i64) -> i64 {
    unsafe {
        lk_vm_connect_timeout(PORT, timeout_ms)
    }
}

pub fn profile_dir(name: &str) -> String {
    format!("{}/profiles/{}", util::data_dir(), name)
}

fn socket_path(name: &str) -> String {
    format!("{}/vm.sock", profile_dir(name))
}

fn state_path(name: &str) -> String {
    format!("{}/state.json", profile_dir(name))
}

fn log_path(name: &str) -> String {
    format!("{}/vm.log", profile_dir(name))
}

/// The profile when its microVM runs.
pub fn state(name: &str) -> Option<Profile> {
    let text = std::fs::read_to_string(state_path(name)).unwrap_or(String::new());
    let p: Profile = serde_json::from_str(text.as_str()).unwrap_or(Profile::default());
    if p.pid <= 1 || !util::alive(p.pid) {
        return None;
    }
    Some(p)
}

pub fn running(name:&str) -> Option<Profile> {
    let p=state(name)?;
    match UnixStream::connect(socket_path(name).as_str()) {
        Ok(_) => Some(p), Err(_) => None
    }
}

pub fn profiles() -> Vec<String> {
    util::files_in(format!("{}/profiles", util::data_dir()).as_str()).into_iter().filter(|n| util::plain_name(n.as_str())).collect::<Vec<String>>()
}

/// A connection that keeps the microVM of a profile up until it is closed. None when the microVM does not run or is just ending.
pub fn hold(name: &str) -> Option<i64> {
    let p = state(name)?;
    let fd = match UnixStream::connect(socket_path(name).as_str()) {
        Ok(s) => s.into_raw_fd() as i64, Err(_) => {
            return None;
        }
    };
    // A microVM that an older Linack started does not know this request, and does not end by itself.
    if !p.holds || ask(fd, b'H') {
        return Some(fd);
    }
    util::close_fd(fd);
    None
}

fn ask_timeout(fd: i64, kind: u8, timeout_ms: i64) -> bool {
    if !util::send_timeout(fd, kind, &Vec::new(), timeout_ms) {
        return false;
    }
    match client::next_frame_timeout(fd, timeout_ms) {
        Ok((k, _)) => k == kind, Err(_) => false
    }
}

fn ask(fd: i64, kind: u8) -> bool {
    ask_timeout(fd, kind, 5000)
}

/// True when a `_vm-host` process currently holds the profile lock.
pub fn lock_held(name: &str) -> bool {
    let path = format!("{}/lock", profile_dir(name));
    match std::fs::File::open(path.as_str()) {
        Ok(f) => f.try_lock().is_err(),
        Err(_) => false,
    }
}

/// Removes stale socket/state files only when no `_vm-host` holds the profile lock.
pub fn clean_stale(name: &str) {
    if !lock_held(name) {
        let _ = std::fs::remove_file(socket_path(name).as_str());
        let _ = std::fs::remove_file(state_path(name).as_str());
    }
}

/// Verifies that the profile microVM and guest agent respond within `timeout_ms`.
pub fn probe_profile(name: &str, timeout_ms: i64) -> bool {
    let Some(p) = state(name) else {
        return false;
    };
    let fd = match UnixStream::connect(socket_path(name).as_str()) {
        Ok(s) => s.into_raw_fd() as i64,
        Err(_) => return false,
    };
    let ok = if p.health {
        if util::send_timeout(fd, b'?', &Vec::new(), timeout_ms) {
            match client::next_frame_timeout(fd, timeout_ms) {
                Ok((b'?', b)) => b.len() == 1 && b[0] == 1,
                _ => false,
            }
        } else {
            false
        }
    } else {
        let r = client::Request::new("ping");
        if r.send(fd) {
            let mut got = false;
            for _ in 0..4 {
                match client::next_frame_timeout(fd, timeout_ms) {
                    Ok((b'X', _)) => { got = true; break; }
                    Ok(_) => continue,
                    Err(_) => break,
                }
            }
            got
        } else {
            false
        }
    };
    util::close_fd(fd);
    ok
}

/// Like `hold`, but starts the microVM when it does not run.
pub fn start_and_hold(name: &str, shape: &Shape) -> Result<i64, String> {
    let since = std::time::Instant::now();
    while since.elapsed().as_secs() < 40 {
        start_warm(name, shape, true)?;
        if let Some(fd) = hold(name) {
            return Ok(fd);
        }
        std::time::sleep_ms(5);
    }
    Err(format!("cannot reach the microVM of profile {}", name))
}

/// Makes a running microVM stay until `linack stop`, also when it only started for a detached container. False when it does not run.
pub fn keep_up(name: &str) -> bool {
    let Some(p) = running(name) else {
        return false;
    };
    if !p.on_demand || !p.holds {
        return true;
    }
    let Some(fd) = hold(name) else {
        return false;
    };
    let kept = ask(fd, b'U');
    util::close_fd(fd);
    kept
}

/// Waits until a microVM that only started for detached containers has ended, if nothing uses it any more.
pub fn retire(name: &str) {
    let Some(p) = running(name) else {
        return;
    };
    if !p.on_demand || !p.holds {
        return;
    }
    let since = std::time::Instant::now();
    while util::alive(p.pid) && since.elapsed().as_secs() < 2 {
        if let Ok(s) = UnixStream::connect(socket_path(name).as_str()) {
            let fd = s.as_raw_fd() as i64;
            if !util::send_timeout(fd, b'G', &Vec::new(), 2000) {
                return;
            }
            match client::next_frame_timeout(fd, 2000) {
                Ok((b'G', b)) if b.len() == 1 && b[0] == 1 => return,
                Err(client::FrameErr::Timeout) => return,
                _ => {}
            }
        }
        std::time::sleep_ms(5);
    }
}

/// Starts the microVM of a profile in the background and waits until it answers.
pub fn start_warm(name: &str, shape: &Shape, on_demand: bool) -> Result<Session, String> {
    if up(name, on_demand) {
        if probe_profile(name, 3000) {
            return Ok(Session {
                profile: name.to_string()
            });
        }
        if lock_held(name) {
            eprintln!("linack: microVM of profile {} is unresponsive; restarting it", name);
            stop_warm(name)?;
        } else {
            clean_stale(name);
        }
    } else if let Some(p) = state(name) {
        if lock_held(name) {
            if p.started > 0 && !probe_profile(name, 3000) {
                eprintln!("linack: microVM of profile {} (pid {}) is unresponsive; restarting it", name, p.pid);
                stop_warm(name)?;
            }
        } else {
            clean_stale(name);
        }
    } else {
        clean_stale(name);
    }
    boot::prepare(false)?;
    let dir = profile_dir(name);
    util::make_dir(dir.as_str())?;
    if socket_path(name).len() > 100 {
        return Err(format!("the path of the profile is too long for a socket: {}", dir));
    }
    let exe = match std::env::current_exe() {
        Ok(p) => p.display().to_string(), Err(e) => {
            return Err(format!("cannot find this program: {}", e));
        }
    };
    let p = Profile {
        name: name.to_string(), pid: 0, shape: shape.clone(), started: 0, on_demand: on_demand, holds: false, credit: true, health: false
    };
    let payload = serde_json::to_string(&p).unwrap();
    let spawn_one = |exe: &str, payload: &str| {
        let mut c = Command::new(exe);
        c.arg("_vm-host").arg(payload).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).process_group(0);
        c.spawn()
    };
    let mut child = match spawn_one(exe.as_str(), payload.as_str()) {
        Ok(x) => x, Err(e) => {
            return Err(format!("cannot start the microVM: {}", e));
        }
    };
    let since = std::time::Instant::now();
    let timeout = if disk_journal(format!("{}/containers.ext", dir).as_str()) == Some(false) { 310 } else { 40 };
    while since.elapsed().as_secs() < timeout {
        if up(name, on_demand) {
            return Ok(Session {
                profile: name.to_string()
            });
        }
        if let Ok(Some(status)) = child.try_wait() {
            // Another start may have been faster, or an on-demand microVM started, served another command and ended cleanly,
            // or the one before is still stopping.
            if up(name, on_demand) {
                return Ok(Session {
                    profile: name.to_string()
                });
            }
            if status.code() == Some(BUSY) || status.code() == Some(0) {
                std::time::sleep_ms(20);
                if up(name, on_demand) {
                    return Ok(Session {
                        profile: name.to_string()
                    });
                }
                child = match spawn_one(exe.as_str(), payload.as_str()) {
                    Ok(x) => x, Err(e) => {
                        return Err(format!("cannot start the microVM: {}", e));
                    }
                };
                continue;
            }
            let msg = std::fs::read_to_string(log_path(name).as_str()).unwrap_or(String::new()).trim().trim_start_matches("linack: ").to_string();
            return Err(if msg.is_empty() { "the microVM ended before it was ready".to_string() } else { msg });
        }
        std::time::sleep_ms(5);
    }
    let _ = child.kill();
    Err("the microVM did not start before the start timeout".to_string())
}

fn up(name: &str, on_demand: bool) -> bool {
    if on_demand {
        running(name).is_some()
    } else {
        keep_up(name)
    }
}

/// Ends the microVM of a profile. False when it was not running.
pub fn stop_warm(name: &str) -> Result<bool, String> {
    let Some(p) = state(name) else {
        clean_stale(name);
        return Ok(false);
    };
    if !lock_held(name) {
        clean_stale(name);
        return Ok(false);
    }
    let mut graceful_ok = false;
    if let Ok(s) = UnixStream::connect(socket_path(name).as_str()) {
        let fd = s.as_raw_fd() as i64;
        if util::send_timeout(fd, b'Q', &Vec::new(), 2000) {
            graceful_ok = client::next_frame_timeout(fd, 5000).is_ok();
        }
    }
    let since = std::time::Instant::now();
    let mut sent_term = false;
    let mut sent_kill = false;
    while util::alive(p.pid) {
        let secs = since.elapsed().as_secs();
        if !sent_term && (!graceful_ok || secs >= 3) {
            util::signal(p.pid, 15);
            sent_term = true;
        }
        if !sent_kill && (secs >= 8 || (!graceful_ok && secs >= 3)) {
            util::signal(p.pid, 9);
            sent_kill = true;
        }
        if secs >= 15 {
            return Err(format!("the process {} of profile {} does not end", p.pid, name));
        }
        std::time::sleep_ms(10);
    }
    clean_stale(name);
    Ok(true)
}

/// Who uses the microVM of this process. One that only started for detached containers ends when nobody does.
struct Gate {
    p: Profile, active: i64, turn: i64, armed: bool, closing: bool, watched: bool
}

impl Gate {
    fn enter(&mut self) -> bool {
        if self.closing {
            return false;
        }
        self.active += 1;
        self.turn += 1;
        true
    }
    /// True when the caller must see whether the microVM is to end.
    fn leave(&mut self) -> bool {
        self.active -= 1;
        self.idle(0)
    }
    fn idle(&self, own: i64) -> bool {
        self.p.on_demand && self.armed && !self.closing && self.active == own
    }
    /// True for the one caller that is to look until the microVM ends or is in use again.
    fn watch(&mut self) -> bool {
        let first = !self.watched;
        self.watched = true;
        first
    }
    /// Stops looking, unless someone came since `turn`: they left that look to this one.
    fn unwatch(&mut self, turn: i64) -> bool {
        if self.turn == turn {
            self.watched = false;
        }
        !self.watched
    }
    /// Ends it, unless someone came since `turn`.
    fn close(&mut self, own: i64, turn: i64) -> bool {
        if self.turn == turn && self.idle(own) {
            self.closing = true;
        }
        self.closing
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Left {
    Nothing, Ended, Running, Unknown
}

fn left_in(list: &str) -> Left {
    let mut left = Left::Nothing;
    for l in list.lines() {
        if l.split('\t').nth(1) == Some("running") {
            return Left::Running;
        }
        left = Left::Ended;
    }
    left
}

struct Health {
    ok: bool, missed: i64, last_ok: std::time::Instant
}

fn probe_guest(timeout_ms: i64) -> bool {
    let vm = dial_timeout(timeout_ms);
    if vm < 0 {
        return false;
    }
    let ok = if client::Request::new("ping").send(vm) {
        let mut got = false;
        for _ in 0..4 {
            match client::next_frame_timeout(vm, timeout_ms) {
                Ok((b'X', _)) => { got = true; break; }
                Ok(_) => continue,
                Err(_) => break,
            }
        }
        got
    } else {
        false
    };
    util::close_fd(vm);
    ok
}

fn watchdog_config() -> (i64, i64, i64) {
    let interval = match std::env::var("LINACK_WATCHDOG_MS") {
        Ok(v) => match v.trim().parse::<i64>() {
            Ok(0) => 0,
            Ok(n) if n > 0 => if n < 250 { 250 } else { n },
            _ => 5000,
        },
        Err(_) => 5000,
    };
    let misses = match std::env::var("LINACK_WATCHDOG_MISSES") {
        Ok(v) => match v.trim().parse::<i64>() {
            Ok(n) if n >= 1 => n,
            _ => 3,
        },
        Err(_) => 3,
    };
    let probe_ms = match std::env::var("LINACK_WATCHDOG_PROBE_MS") {
        Ok(v) => match v.trim().parse::<i64>() {
            Ok(n) if n >= 250 => n,
            _ => 4000,
        },
        Err(_) => 4000,
    };
    (interval, misses, probe_ms)
}

fn left() -> Left {
    let vm = dial_timeout(5000);
    if vm < 0 {
        return Left::Unknown;
    }
    client::Request::new("list").send(vm);
    let said = client::attend(vm, &client::Streams {
        input: false, tty: false, tar: -1, keep: true, signals: false, timeout_ms: 10000
    });
    util::close_fd(vm);
    match said {
        Ok(e) => left_in(String::from_utf8_lossy(&e.output).to_string().as_str()), Err(_) => Left::Unknown
    }
}

/// Ends this process with its microVM if nobody but `own` connections uses it and it has no container. A container that ended without
/// --rm still counts, for its output and files, until it is removed.
fn end_if_unused(gate: &Arc<Mutex<Gate>>, own: i64, socket: &str) -> Left {
    loop {
        let turn = {
            let mut g = gate.lock().unwrap();
            if !g.idle(own) {
                if own == 0 {
                    g.watched = false;
                }
                return Left::Unknown;
            }
            g.turn
        };
        let l = left();
        if l == Left::Nothing {
            let ends = {
                let mut g = gate.lock().unwrap();
                g.close(own, turn)
            };
            if ends {
                let _ = std::fs::remove_file(socket);
                let pname = { gate.lock().unwrap().p.name.clone() };
                let _ = std::fs::remove_file(state_path(pname.as_str()).as_str());
                shutdown();
                std::process::exit(0);
            }
        }
        if own > 0 {
            return l;
        }
        if l != Left::Running {
            let done = {
                let mut g = gate.lock().unwrap();
                g.unwatch(turn)
            };
            if done {
                return l;
            }
            continue;
        }
        // Its command has ended, but the guest is still putting the container away.
        std::time::sleep_ms(200);
    }
}

fn lock_disk(path:&str) -> Result<std::fs::File,String> {
    let f=std::fs::File::open(format!("{}/.linux-volume",path)).map_err(|e|e.to_string())?;
    f.try_lock().map_err(|_| "Linux volume already mounted".to_string())?; Ok(f)
}

struct Share {
    tag: String, key: String, users: i64
}

struct Shares {
    sockets:net::Sockets,
    next: usize, list: Vec<Share>
}

fn take_share(shares: &mut Shares, path: &str, ro: bool) -> Result<String, String> {
    let key = format!("{}{}", if ro { "r" } else { "w" }, path);
    let mut i: usize = 0;
    while i < shares.list.len() {
        if shares.list[i].key == key {
            shares.list[i].users += 1;
            return Ok(shares.list[i].tag.clone());
        }
        i += 1;
    }
    let tag = format!("s{}", shares.next);
    shares.next += 1;
    let failed = unsafe {
        lk_vm_share(tag.clone(), path.to_string(), if ro { 1 } else { 0 })
    };
    if !failed.is_empty() {
        return Err(failed);
    }
    shares.list.push(Share { tag: tag.clone(), key: key, users: 1 });
    Ok(tag)
}

fn release_shares(shares: &mut Shares, held: &Vec<String>) {
    for tag in held {
        let mut i: usize = 0;
        while i < shares.list.len() {
            if shares.list[i].tag == *tag {
                shares.list[i].users -= 1;
                if shares.list[i].users <= 0 {
                    let _ = unsafe { lk_vm_share(tag.clone(), String::new(), 0) };
                    shares.list.remove(i);
                }
                break;
            }
            i += 1;
        }
    }
}

/// Passes frames of the client on. When the guest has ended already, what it said must still reach the client, so this only stops.
fn pump_in(client_fd: i64, vm: i64) {
    let mut b: Vec<u8> = Vec::new();
    while util::read_some(client_fd, &mut b, 262144) > 0 {
        if !util::write_fd(vm, &b) {
            return;
        }
    }
    util::hang_up(vm);
}

fn pump_out(vm: i64, client_fd: i64) {
    let mut b: Vec<u8> = Vec::new();
    while util::read_some(vm, &mut b, 262144) > 0 {
        if !util::write_fd(client_fd, &b) {
            break;
        }
    }
    util::hang_up(client_fd);
    util::hang_up(vm);
}

fn serve(client_fd: i64, shares: Arc<Mutex<Shares>>, gate: Arc<Mutex<Gate>>, health: Arc<Mutex<Health>>, socket: String) {
    let entered = {
        let mut g = gate.lock().unwrap();
        g.enter()
    };
    if !entered {
        util::close_fd(client_fd);
        return;
    }
    carry(client_fd, shares, &gate, &health, socket.as_str());
    let last = {
        let mut g = gate.lock().unwrap();
        g.leave() && g.watch()
    };
    if last {
        end_if_unused(&gate, 0, socket.as_str());
    }
}

fn shutdown() {
    let fd = dial_timeout(3000);
    if fd >= 0 {
        client::Request::new("shutdown").send(fd);
        let ack = client::next_frame_timeout(fd, 5000);
        util::close_fd(fd);
        if let Ok((b'X', _)) = ack {
            for _ in 0..200 {
                if unsafe { lk_vm_running() } == 0 { return; }
                std::time::sleep_ms(10);
            }
        }
        eprintln!("linack: guest power-off not confirmed; stopping VM");
    }
    unsafe { lk_vm_stop(); }
}

fn carry(client_fd: i64, shares: Arc<Mutex<Shares>>, gate: &Arc<Mutex<Gate>>, health: &Arc<Mutex<Health>>, socket: &str) {
    let mut grants=Vec::new();
    let mut disk_locks=Vec::new();
    let mut held: Vec<String> = Vec::new();
    let mut open: Vec<net::Listener> = Vec::new();
    let mut name = String::new();
    let mut detached = false;
    while let Some((kind, body)) = client::next_frame(client_fd) {
        if kind == b'?' {
            let fresh_ok = {
                let h = health.lock().unwrap();
                h.ok && h.last_ok.elapsed().as_millis() < 2000
            };
            let ok = if fresh_ok {
                true
            } else {
                let live = probe_guest(3000);
                let mut h = health.lock().unwrap();
                if live {
                    h.ok = true;
                    h.missed = 0;
                    h.last_ok = std::time::Instant::now();
                } else {
                    h.ok = false;
                }
                live
            };
            util::send_timeout(client_fd, b'?', &vec![if ok { 1u8 } else { 0u8 }], 2000);
            continue;
        }
        if kind == b'Q' {
            let _ = std::fs::remove_file(socket);
            let pname = { gate.lock().unwrap().p.name.clone() };
            let _ = std::fs::remove_file(state_path(pname.as_str()).as_str());
            shutdown();
            util::send_timeout(client_fd, b'X', &vec![0u8, 0, 0, 0], 2000);
            std::process::exit(0);
        }
        if kind == b'H' {
            let is_ok = { health.lock().unwrap().ok };
            if !is_ok {
                if !probe_guest(2500) {
                    util::send_timeout(client_fd, b'M', &"the microVM guest is unresponsive".to_string().into_bytes(), 2000);
                    break;
                }
                let mut h = health.lock().unwrap();
                h.ok = true;
                h.missed = 0;
                h.last_ok = std::time::Instant::now();
            }
            {
                let mut g = gate.lock().unwrap();
                g.armed = true;
            }
            util::send_timeout(client_fd, b'H', &Vec::new(), 2000);
            continue;
        }
        if kind == b'U' {
            let p = {
                let mut g = gate.lock().unwrap();
                g.p.on_demand = false;
                g.p.clone()
            };
            match util::write_file(state_path(p.name.as_str()).as_str(), serde_json::to_string(&p).unwrap().as_str()) {
                Ok(_) => {
                    util::send(client_fd, b'U', &Vec::new());
                }
                Err(e) => {
                    util::send(client_fd, b'M', &e.into_bytes());
                }
            }
            continue;
        }
        if kind == b'G' {
            let l = end_if_unused(gate, 1, socket);
            util::send(client_fd, b'G', &vec![if l == Left::Ended || l == Left::Running {
                1u8
            } else {
                0u8
            }]);
            continue;
        }
        if kind == b'J' {
            let g=gate.lock().unwrap();
            if g.p.name!="default" || g.p.shape.net!="user" || grants.len()>=64 {
                util::send(client_fd,b'M',&b"Engine socket requires the default user-network VM".to_vec());continue;
            }
            let id=net::grant(&shares.lock().unwrap().sockets,format!("{}/docker.sock",profile_dir("default")).as_str());
            grants.push(id.clone());util::send(client_fd,b'J',&id.into_bytes());continue;
        }
        if kind == b'V' {
            let v: Value = serde_json::from_str(String::from_utf8_lossy(&body).to_string().as_str()).unwrap_or(json!( {}));
            if v["disk"].as_bool()==Some(true) {
                match lock_disk(v["path"].as_str().unwrap_or("")) {
                    Ok(f)=>disk_locks.push(f),
                    Err(e)=>{ util::send(client_fd,b'M',&e.into_bytes()); continue; }
                }
            }
            let got = {
                let mut s = shares.lock().unwrap();
                take_share(&mut s, v["path"].as_str().unwrap_or(""), v["ro"].as_bool().unwrap_or(true))
            };
            match got {
                Ok(tag) => {
                    held.push(tag.clone());
                    util::send(client_fd, b'V', &tag.into_bytes());
                }
                Err(e) => {
                    util::send(client_fd, b'M', &e.into_bytes());
                }
            }
            continue;
        }
        if kind == b'P' {
            let v: Value = serde_json::from_str(String::from_utf8_lossy(&body).to_string().as_str()).unwrap_or(json!( {}));
            let name = v["name"].as_str().unwrap_or("").to_string();
            let p: Port = serde_json::from_value(v["port"].clone()).unwrap_or(Port::default());
            match net::listen(&p, name.as_str()) {
                Ok(l) => {
                    let port = format!("{}", l.bound);
                    open.push(l);
                    util::send(client_fd, b'P', &port.into_bytes());
                }
                Err(e) => {
                    util::send(client_fd, b'M', &e.into_bytes());
                }
            }
            continue;
        }
        if kind == b'R' {
            detached = client::has_field(&body, "detach=1");
            name = client::field(&body, "name");
            if detached {
                let mut g = gate.lock().unwrap();
                g.armed = true;
            }
            let vm = dial_timeout(10000);
            if vm < 0 {
                { health.lock().unwrap().ok = false; }
                util::send_timeout(client_fd, b'M', &"the microVM guest did not respond in time".to_string().into_bytes(), 2000);
                break;
            }
            if !util::send(vm, b'R', &body) {
                util::send(client_fd, b'M', &"cannot reach the guest agent".to_string().into_bytes());
                util::close_fd(vm);
                break;
            }
            let up = std::thread::spawn(move || {
                pump_in(client_fd, vm); 0
            });
            if detached {
                // A rejected duplicate name must not pin that container's
                // shares or leave the rejected request's ports open.
                detached=false;
                while let Some((k,b))=client::next_frame(vm) {
                    if k==b'S' { detached=true; }
                    util::send(client_fd,k,&b);
                    if k==b'X' {break;}
                }
                util::hang_up(client_fd);
            } else {pump_out(vm,client_fd);}
            let _ = up.join();
            util::close_fd(vm);
            break;
        }
        break;
    }
    util::close_fd(client_fd);
    let on_demand = {
        let g = gate.lock().unwrap();
        g.p.on_demand
    };
    if detached && (on_demand || !open.is_empty() || !held.is_empty() || !grants.is_empty()) {
        // Ports and shared folders stay active until the container exits, and so does an on-demand microVM.
        let vm = dial();
        if vm >= 0 {
            let mut r = client::Request::new("wait");
            r.add("name", name.as_str());
            if r.send(vm) {
                while client::next_frame(vm).is_some() {}
            }
            util::close_fd(vm);
        }
    }
    for l in &open {
        l.close();
    }
    drop(disk_locks);
    let mut s = shares.lock().unwrap();
    for id in grants {s.sockets.lock().unwrap().remove(&id);}
    release_shares(&mut s, &held);
}

/// The background process of a profile.
pub fn host(text: &str) -> Result<(), String> {
    let mut p: Profile = match serde_json::from_str(text) {
        Ok(p) => p, Err(_) => {
            return Err("bad profile".to_string());
        }
    };
    if !util::plain_name(p.name.as_str()) {
        return Err("bad profile name".to_string());
    }
    util::quiet_pipes();
    let lock = match std::fs::File::create(format!("{}/lock", profile_dir(p.name.as_str()))) {
        Ok(f) => f, Err(e) => {
            return Err(format!("cannot lock the profile: {}", e));
        }
    };
    if lock.try_lock().is_err() {
        std::process::exit(BUSY);
    }
    util::redirect_stderr(log_path(p.name.as_str()).as_str());
    let socket = socket_path(p.name.as_str());
    let _ = std::fs::remove_file(socket.as_str());
    let sockets=net::Sockets::default();
    start(&p.shape, &Vec::new(), p.name.as_str(),sockets.clone(),false)?;
    let listener = match UnixListener::bind(socket.as_str()) {
        Ok(l) => l, Err(e) => {
            return Err(format!("cannot listen on {}: {}", socket, e));
        }
    };
    let _ = std::fs::set_permissions(socket.as_str(), std::fs::Permissions::from_mode(0o600));
    p.pid = std::process::id() as i64;
    p.started = util::now();
    p.holds = true;
    p.health = true;
    let health = Arc::new(Mutex::new(Health {
        ok: true, missed: 0, last_ok: std::time::Instant::now()
    }));
    let gone = socket.clone();
    let state_file = state_path(p.name.as_str());
    let watch_health = health.clone();
    let _watch = std::thread::spawn(move || {
        let (interval_ms, max_misses, probe_ms) = watchdog_config();
        let tick_ms = if interval_ms > 0 && interval_ms < 1000 { interval_ms as u64 } else { 1000 };
        let mut last_probe = std::time::Instant::now();
        while unsafe { lk_vm_running() } != 0 {
            std::time::sleep_ms(tick_ms);
            if interval_ms > 0 && (last_probe.elapsed().as_millis() as i64) >= interval_ms {
                last_probe = std::time::Instant::now();
                let live = probe_guest(probe_ms);
                let missed = {
                    let mut h = watch_health.lock().unwrap();
                    if live {
                        h.ok = true;
                        h.missed = 0;
                        h.last_ok = std::time::Instant::now();
                        0
                    } else {
                        h.ok = false;
                        h.missed += 1;
                        h.missed
                    }
                };
                if missed >= max_misses {
                    eprintln!("linack: guest watchdog timed out after {} consecutive failed health checks; stopping unresponsive microVM", missed);
                    let _ = std::fs::remove_file(gone.as_str());
                    let _ = std::fs::remove_file(state_file.as_str());
                    unsafe { lk_vm_stop(); }
                    std::process::exit(1);
                }
            }
        }
        let _ = std::fs::remove_file(gone.as_str());
        let _ = std::fs::remove_file(state_file.as_str());
        std::process::exit(1);
    });
    let shares = Arc::new(Mutex::new(Shares {
        sockets:sockets, next: 0, list: Vec::new()
    }));
    let host=p.clone();
    let gate = Arc::new(Mutex::new(Gate {
        p: p, active: 1, turn: 0, armed: false, closing: false, watched: false
    }));
    let ready=gate.clone();
    let _restore=std::thread::spawn(move || {
        if let Err(e)=crate::restore_profile(host.name.as_str()) {eprintln!("restore: {}",e);}
        { let mut g=ready.lock().unwrap(); g.active-=1; }
        if let Err(e)=util::write_file(state_path(host.name.as_str()).as_str(),serde_json::to_string(&host).unwrap().as_str()) {
            eprintln!("{}",e); shutdown(); std::process::exit(1);
        }
    });
    loop {
        if let Ok((s, _)) = listener.accept() {
            let fd = s.into_raw_fd() as i64;
            let mine = shares.clone();
            let users = gate.clone();
            let h = health.clone();
            let at = socket.clone();
            let _one = std::thread::spawn(move || {
                serve(fd, mine, users, h, at);
            });
        }
    }
}

#[test]
fn an_on_demand_microvm_ends_only_when_nobody_uses_it() {
    let mut g = Gate {
        p: Profile {
            on_demand: true,..Profile::default()
        }, active: 0, turn: 0, armed: false, closing: false, watched: false
    };
    // The first look at a new microVM must not end it.
    assert!(g.enter());
    assert!(!g.leave());
    g.armed = true;
    assert!(g.enter());
    assert!(g.enter());
    assert!(!g.leave());
    assert!(g.leave());
    // Someone came while the containers were listed.
    let turn = g.turn;
    assert!(g.enter());
    assert!(!g.close(0, turn));
    assert!(g.leave());
    assert!(!g.close(0, turn));
    let now = g.turn;
    assert!(g.close(0, now));
    assert!(!g.enter());
}

#[test]
fn only_one_connection_watches_an_idle_microvm() {
    let mut g = Gate {
        p: Profile {
            on_demand: true,..Profile::default()
        }, active: 0, turn: 0, armed: true, closing: false, watched: false
    };
    assert!(g.enter());
    assert!(g.leave() && g.watch());
    let turn = g.turn;
    assert!(g.enter());
    assert!(!(g.leave() && g.watch()));
    // The one that watches looks again for the one that came and left meanwhile.
    assert!(!g.unwatch(turn));
    let now = g.turn;
    assert!(g.unwatch(now));
    assert!(g.watch());
}

#[test]
fn a_microvm_the_user_started_stays() {
    let mut g = Gate {
        p: Profile::default(), active: 0, turn: 0, armed: true, closing: false, watched: false
    };
    assert!(g.enter());
    assert!(!g.leave());
    let now = g.turn;
    assert!(!g.close(0, now));
}

#[test]
fn ended_containers_count_until_they_are_removed() {
    assert_eq!(left_in(""), Left::Nothing);
    assert_eq!(left_in("a\texited 0\t3\timage\tsh\n"), Left::Ended);
    assert_eq!(left_in("a\texited 0\t3\timage\tsh\nb\trunning\t1\timage\tsh\n"), Left::Running);
}

#[test]
fn unjournaled_ext_disk_is_detected() {
    use std::io::Write;
    let dir = format!("{}/run/test-mig-{}", util::cache_dir(), util::random_id());
    util::make_dir(dir.as_str()).unwrap();
    let p_old = format!("{}/old.ext", dir);
    let p_new = format!("{}/new.ext", dir);
    let mut b = vec![0u8; 4096];
    b[1024 + 56] = 0x53; b[1024 + 57] = 0xef; // ext magic, compat=0
    std::fs::File::create(p_old.as_str()).unwrap().write_all(&b).unwrap();
    assert_eq!(disk_journal(p_old.as_str()), Some(false));
    b[1024 + 92] = 4; // HAS_JOURNAL
    std::fs::File::create(p_new.as_str()).unwrap().write_all(&b).unwrap();
    assert_eq!(disk_journal(p_new.as_str()), Some(true));
    std::fs::write(p_new.as_str(), b"truncated").unwrap();
    assert_eq!(disk_journal(p_new.as_str()), None);
    let _ = std::fs::remove_dir_all(std::path::Path::new(dir.as_str()));
}

#[test]
fn stale_profile_files_removed_only_when_unlocked() {
    let name = format!("teststale{}", util::random_id());
    let dir = profile_dir(name.as_str());
    util::make_dir(dir.as_str()).unwrap();
    let sock = socket_path(name.as_str());
    let st = state_path(name.as_str());
    let lock_p = format!("{}/lock", dir);
    let lock_f = std::fs::File::create(lock_p.as_str()).unwrap();
    util::write_file(sock.as_str(), "stale").unwrap();
    util::write_file(st.as_str(), "{}").unwrap();
    // While lock is held, clean_stale must NOT delete socket/state.
    lock_f.try_lock().unwrap();
    assert!(lock_held(name.as_str()));
    clean_stale(name.as_str());
    assert!(util::exists(sock.as_str()));
    assert!(util::exists(st.as_str()));
    drop(lock_f);
    // Once unlocked, clean_stale removes stale socket and state.
    assert!(!lock_held(name.as_str()));
    clean_stale(name.as_str());
    assert!(!util::exists(sock.as_str()));
    assert!(!util::exists(st.as_str()));
    let _ = std::fs::remove_dir_all(std::path::Path::new(dir.as_str()));
}

#[test]
fn probe_and_stop_warm_recover_wedged_host() {
    let name = format!("testwedge{}", util::random_id());
    let dir = profile_dir(name.as_str());
    util::make_dir(dir.as_str()).unwrap();
    let sock = socket_path(name.as_str());
    let st = state_path(name.as_str());
    let lock_p = format!("{}/lock", dir);
    let lock_f = std::fs::File::create(lock_p.as_str()).unwrap();
    lock_f.try_lock().unwrap();
    // Bind a mock vm.sock that accepts connections and never replies.
    let listener = UnixListener::bind(sock.as_str()).unwrap();
    let _accept = std::thread::spawn(move || {
        let mut kept = Vec::new();
        while let Ok((conn, _)) = listener.accept() {
            kept.push(conn);
        }
        0
    });
    // Spawn a dummy sleep process to represent the wedged _vm-host PID, reaped by a background thread (like init).
    let mut child = Command::new("/bin/sleep").arg("60").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn().unwrap();
    let pid = child.id() as i64;
    let reaper = std::thread::spawn(move || { let _ = child.wait(); 0 });
    let p = Profile {
        name: name.clone(), pid: pid, shape: Shape::default(), started: util::now(), on_demand: true, holds: true, credit: true, health: true
    };
    util::write_file(st.as_str(), serde_json::to_string(&p).unwrap().as_str()).unwrap();
    // probe_profile must time out quickly and return false.
    let since = std::time::Instant::now();
    assert!(!probe_profile(name.as_str(), 250));
    assert!(since.elapsed().as_millis() < 2000);
    // stop_warm must terminate the wedged PID instead of hanging on Q.
    assert!(lock_held(name.as_str()));
    let stopped = stop_warm(name.as_str()).unwrap();
    assert!(stopped);
    let _ = reaper.join();
    assert!(!util::alive(pid));
    drop(lock_f);
    clean_stale(name.as_str());
    assert!(!util::exists(sock.as_str()));
    assert!(!util::exists(st.as_str()));
    let _ = std::fs::remove_dir_all(std::path::Path::new(dir.as_str()));
}
