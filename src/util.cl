// SPDX-License-Identifier: Apache-2.0
// Places, names and small helpers, and the C side of platform/linack_platform.h.

use std::os::unix::fs::PermissionsExt;
use std::process::Command;

extern "C" {
    #[axiom]
    fn lk_read(fd: i64, out: &mut Vec<u8>, max: i64) -> i64;
    #[axiom]
    fn lk_read_full(fd: i64, out: &mut Vec<u8>, max: i64) -> i64;
    #[axiom]
    fn lk_write(fd: i64, data: &Vec<u8>) -> i64;
    #[axiom]
    fn lk_send_dgram(fd: i64, data: &Vec<u8>) -> i64;
    #[axiom]
    fn lk_frame(fd: i64, kind: i64, data: &Vec<u8>) -> i64;
    #[axiom]
    fn lk_append(to: &mut Vec<u8>, from: &Vec<u8>);
    #[axiom]
    fn lk_close(fd: i64);
    #[axiom]
    fn lk_shutdown(fd: i64);
    #[axiom]
    fn lk_no_more(fd: i64);
    #[axiom]
    fn lk_pipe_open() -> i64;
    #[axiom]
    fn lk_poll_read(fd: i64, stop_fd: i64, out: &mut Vec<u8>, max: i64) -> i64;
    #[axiom]
    fn lk_keep(fd: i64) -> i64;
    #[axiom]
    fn lk_udp(host: String, port: String) -> i64;
    #[axiom]
    fn lk_udp_timeout(host: String, port: String, timeout_ms: i64) -> i64;
    #[axiom]
    fn lk_quiet_pipes();
    #[axiom]
    fn lk_alive(pid: i64) -> i64;
    #[axiom]
    fn lk_kill(pid: i64, sig: i64) -> i64;
    #[axiom]
    fn lk_redirect_stderr(path: String) -> i64;
    #[axiom]
    fn lk_tty_raw(on: i64) -> i64;
    #[axiom]
    fn lk_tty_size() -> i64;
    #[axiom]
    fn lk_sig_watch(tty: i64) -> i64;
    #[axiom]
    fn lk_sig_unwatch();
    #[axiom]
    fn lk_poll_event(sig_fd: i64, stop_fd: i64, ms: i64) -> i64;
    #[axiom]
    fn lk_agent_bytes(out: &mut Vec<u8>);
    #[axiom]
    fn lk_agent_sha() -> String;
}

pub fn read_some(fd: i64, out: &mut Vec<u8>, max: i64) -> i64 {
    unsafe {
        lk_read(fd, out, max)
    }
}

pub fn read_full(fd: i64, out: &mut Vec<u8>, max: i64) -> i64 {
    unsafe {
        lk_read_full(fd, out, max)
    }
}

pub fn write_fd(fd: i64, data: &Vec<u8>) -> bool {
    unsafe {
        lk_write(fd, data) == 0
    }
}

pub fn send(fd: i64, kind: u8, data: &Vec<u8>) -> bool {
    unsafe {
        lk_frame(fd, kind as i64, data) == 0
    }
}

pub fn append(to: &mut Vec<u8>, from: &Vec<u8>) {
    unsafe {
        lk_append(to, from);
    }
}

pub fn close_fd(fd: i64) {
    unsafe {
        lk_close(fd);
    }
}

pub fn hang_up(fd: i64) {
    unsafe {
        lk_shutdown(fd);
    }
}

pub fn no_more(fd: i64) {
    unsafe {
        lk_no_more(fd);
    }
}

pub fn udp(host: &str, port: &str) -> i64 {
    unsafe {
        lk_udp(host.to_string(), port.to_string())
    }
}
/// A descriptor of its own for the same connection.
pub fn keep(fd: i64) -> i64 {
    unsafe {
        lk_keep(fd)
    }
}

pub fn quiet_pipes() {
    unsafe {
        lk_quiet_pipes();
    }
}

pub fn alive(pid: i64) -> bool {
    unsafe {
        lk_alive(pid) != 0
    }
}

pub fn signal(pid: i64, sig: i64) -> bool {
    unsafe {
        lk_kill(pid, sig) == 0
    }
}

pub fn tty_raw(on: bool) -> bool {
    unsafe {
        lk_tty_raw(if on {
            1
        } else {
            0
        }) == 0
    }
}

pub fn tty_size() -> (i64, i64) {
    let s = unsafe {
        lk_tty_size()
    };
    (s >> 16, s & 65535)
}

pub fn send_dgram(fd: i64, data: &Vec<u8>) -> bool {
    unsafe { lk_send_dgram(fd, data) == 0 }
}

pub fn pipe_open() -> Option<(i64, i64)> {
    let v = unsafe { lk_pipe_open() };
    if v < 0 { None } else { Some(((v >> 32) & 4294967295, v & 4294967295)) }
}

pub fn poll_read(fd: i64, stop_fd: i64, out: &mut Vec<u8>, max: i64) -> i64 {
    unsafe { lk_poll_read(fd, stop_fd, out, max) }
}

pub fn udp_timeout(host: &str, port: &str, timeout_ms: i64) -> i64 {
    unsafe { lk_udp_timeout(host.to_string(), port.to_string(), timeout_ms) }
}

pub fn redirect_stderr(path: &str) -> bool {
    unsafe { lk_redirect_stderr(path.to_string()) == 0 }
}

pub fn sig_watch(tty: bool) -> i64 {
    unsafe { lk_sig_watch(if tty { 1 } else { 0 }) }
}

pub fn sig_unwatch() {
    unsafe { lk_sig_unwatch(); }
}

pub fn poll_event(sig_fd: i64, stop_fd: i64, ms: i64) -> i64 {
    unsafe { lk_poll_event(sig_fd, stop_fd, ms) }
}

pub fn agent() -> Vec<u8> {
    let mut v: Vec<u8> = Vec::new();
    unsafe {
        lk_agent_bytes(&mut v);
    } v
}

pub fn agent_sha256() -> String {
    unsafe { lk_agent_sha() }
}

/// Formats HTTP headers as a curl `-K -` stdin config so tokens never appear in process arguments.
pub fn curl_headers_config(headers: &Vec<String>) -> Vec<u8> {
    let mut cfg = String::new();
    for h in headers {
        let mut clean = String::new();
        for ch in h.chars() {
            if ch == '\r' || ch == '\n' { continue; }
            if ch == '\\' || ch == '"' { clean.push('\\'); }
            clean.push(ch);
        }
        cfg.push_str(format!("header = \"{}\"\n", clean).as_str());
    }
    cfg.into_bytes()
}

pub fn home() -> String {
    std::env::var("HOME").unwrap_or(".".to_string())
}

fn under(name: &str, xdg: &str, rest: &str) -> String {
    let own = std::env::var(name).unwrap_or(String::new());
    if !own.is_empty() {
        return own;
    }
    let base = std::env::var(xdg).unwrap_or(String::new());
    if !base.is_empty() {
        format!("{}/linack", base)
    } else {
        format!("{}/{}/linack", home(), rest)
    }
}

pub fn cache_dir() -> String {
    under("LINACK_CACHE_DIR", "XDG_CACHE_HOME", ".cache")
}

pub fn data_dir() -> String {
    under("LINACK_DATA_DIR", "XDG_DATA_HOME", ".local/share")
}

pub fn config_dir() -> String {
    under("LINACK_CONFIG_DIR", "XDG_CONFIG_HOME", ".config")
}

pub fn boot_dir() -> String {
    format!("{}/boot", cache_dir())
}

pub fn blob_dir() -> String {
    format!("{}/oci/blobs/sha256", cache_dir())
}

pub fn store_dir() -> String {
    format!("{}/oci/rootfs", cache_dir())
}

pub fn image_dir() -> String {
    format!("{}/images", cache_dir())
}

pub fn build_dir() -> String {
    format!("{}/build", cache_dir())
}

pub fn layer_path(id: &str) -> String {
    format!("{}/{}.sqfs", store_dir(), id)
}

pub fn exists(path: &str) -> bool {
    std::path::Path::new(path).exists()
}

pub fn is_dir(path: &str) -> bool {
    std::path::Path::new(path).is_dir()
}

/// Makes a folder that only its owner can enter.
pub fn make_dir(path: &str) -> Result<(), String> {
    if is_dir(path) {
        return Ok(());
    }
    if let Err(e) = std::fs::create_dir_all(path) {
        return Err(format!("cannot create {}: {}", path, e));
    }
    match std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)) {
        Ok(_) => Ok(()),
        Err(e) => Err(format!("cannot protect {}: {}", path, e)),
    }
}

pub fn now() -> u64 {
    match std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH) {
        Ok(d) => d.as_secs(), Err(_) => 0
    }
}

/// Twelve hexadecimal digits that no other call returns, also not in another process.
pub fn random_id() -> String {
    let nanos = match std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH) {
        Ok(d) => d.as_nanos() as u64, Err(_) => 0
    };
    let mut seed = format!("{} {}", nanos, std::process::id());
    if let Ok(f) = std::fs::File::open("/dev/urandom") {
        let mut b: Vec<u8> = vec![0u8; 16];
        if f.read_exact_at(&mut b, 0).is_ok() {
            seed = format!("{} {:?}", seed, b);
        }
    }
    std::crypto::sha256::str(seed.as_str())[..12].to_string()
}

/// A place next to `path`; renamed over it when it is complete, so a stopped run leaves nothing half written behind the name.
pub fn partial(path: &str) -> String {
    format!("{}.{}.tmp", path, random_id())
}

pub fn write_file(path: &str, text: &str) -> Result<(), String> {
    let tmp = partial(path);
    if let Err(e) = std::fs::write(tmp.as_str(), text) {
        return Err(format!("cannot write {}: {}", path, e));
    }
    match std::fs::rename(tmp.as_str(), path) {
        Ok(_) => Ok(()),
        Err(e) => {
            let _ = std::fs::remove_file(tmp.as_str());
            Err(format!("cannot write {}: {}", path, e))
        }
    }
}

pub fn files_in(dir: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    if let Ok(list) = std::fs::read_dir(std::path::Path::new(dir)) {
        for e in list {
            if let Ok(x) = e {
                out.push(x.file_name().to_string_lossy().to_string());
            }
        }
    }
    out.sort();
    out
}

pub fn size_of(path: &str) -> u64 {
    match std::fs::metadata(path) {
        Ok(m) => m.len(), Err(_) => 0
    }
}

/// Space that the files below a folder take on the disk.
pub fn disk_use(path: &str) -> u64 {
    match Command::new("du").arg("-sk").arg(path).output() {
        Ok(o) => String::from_utf8_lossy(&o.stdout).to_string().split_whitespace().next().unwrap_or("0".to_string()).parse::<u64>().unwrap_or(0) * 1024,
        Err(_) => 0,
    }
}

pub fn human(bytes: u64) -> String {
    if bytes >= 1000000000 {
        format!("{:.1} GB", bytes as f64 / 1000000000.0)
    } else if bytes >= 1000000 {
        format!("{:.1} MB", bytes as f64 / 1000000.0)
    } else {
        format!("{} kB", (bytes + 999) / 1000)
    }
}

pub fn ago(seconds: u64) -> String {
    if seconds >= 172800 {
        format!("{} days", seconds / 86400)
    } else if seconds >= 7200 {
        format!("{} hours", seconds / 3600)
    } else if seconds >= 120 {
        format!("{} minutes", seconds / 60)
    } else {
        format!("{} seconds", seconds)
    }
}

/// Names of profiles and containers: letters, digits, `-`, `_` and `.`, not beginning with a dot.
pub fn plain_name(s: &str) -> bool {
    !s.is_empty() && s.len() <= 64 && !s.starts_with(".") && !s.starts_with("-") && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.')
}

/// `512`, `512m`, `2g` or `2GiB` as MiB.
pub fn mebibytes(text: &str) -> Option<i64> {
    let t = text.trim().to_lowercase();
    let digits: String = t.chars().take_while(|c| c.is_ascii_digit()).collect::<String>();
    let n = digits.parse::<i64>().ok()?;
    let unit = t[digits.len()..].to_string();
    if n <= 0 || n > 1048576 {
        return None;
    }
    match unit.as_str() {
        "" | "m" | "mb" | "mib" => Some(n), "g" | "gb" | "gib" => Some(n * 1024), _ => None
    }
}

#[test]
fn sizes_and_names() {
    assert_eq!(mebibytes("2g"), Some(2048));
    assert_eq!(mebibytes("512"), Some(512));
    assert_eq!(mebibytes("1GiB"), Some(1024));
    assert_eq!(mebibytes("12x"), None);
    assert_eq!(mebibytes("-1"), None);
    assert!(plain_name("web-1"));
    assert!(!plain_name("../x"));
    assert!(!plain_name(".hidden"));
    assert!(random_id() != random_id());
}

#[test]
fn the_embedded_agent_is_built_from_this_source() {
    let source = std::crypto::sha256::str(include_str!("../platform/linux/linack_ns.c"));
    assert!(include_str!("../platform/linux/linack_agent.inc").contains(format!("source-sha256: {}", source).as_str()), "run scripts/build_agent.sh");
    assert!(agent().len() > 10000);
}
