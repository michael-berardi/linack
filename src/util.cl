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
    fn lk_read_full_wait(fd: i64, out: &mut Vec<u8>, max: i64, stop_fd: i64, timeout_ms: i64) -> i64;
    #[axiom]
    fn lk_write(fd: i64, data: &Vec<u8>) -> i64;
    #[axiom]
    fn lk_send_dgram(fd: i64, data: &Vec<u8>) -> i64;
    #[axiom]
    fn lk_frame(fd: i64, kind: i64, data: &Vec<u8>) -> i64;
    #[axiom]
    fn lk_frame_timeout(fd: i64, kind: i64, data: &Vec<u8>, timeout_ms: i64) -> i64;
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
    fn lk_udp_bind(host: String, port: String) -> i64;
    #[axiom]
    fn lk_udp_port(fd: i64) -> i64;
    #[axiom]
    fn lk_password() -> String;
    #[axiom]
    fn lk_secret_open(path: String) -> i64;
    #[axiom]
    fn lk_udp_recvfrom(fd: i64, out: &mut Vec<u8>, peer: &mut Vec<u8>, timeout_ms: i64) -> i64;
    #[axiom]
    fn lk_udp_sendto(fd: i64, data: &Vec<u8>, peer: &Vec<u8>) -> i64;
    #[axiom]
    fn lk_quiet_pipes();
    #[axiom]
    fn lk_alive(pid: i64) -> i64;
    #[axiom]
    fn lk_kill(pid: i64, sig: i64) -> i64;
    #[axiom]
    fn lk_redirect_stderr(path: String) -> i64;
    #[axiom]
    fn lk_touch(path: String, mtime_secs: i64) -> i64;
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
    #[axiom]
    fn lk_lz4_compress(src: &Vec<u8>, dst: &mut Vec<u8>) -> i64;
    #[axiom]
    fn lk_lz4_decompress(src: &Vec<u8>, dst: &mut Vec<u8>, want: i64) -> i64;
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

pub fn read_full_wait(fd: i64, out: &mut Vec<u8>, max: i64, stop_fd: i64, timeout_ms: i64) -> i64 {
    unsafe {
        lk_read_full_wait(fd, out, max, stop_fd, timeout_ms)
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

pub fn send_timeout(fd: i64, kind: u8, data: &Vec<u8>, timeout_ms: i64) -> bool {
    unsafe {
        lk_frame_timeout(fd, kind as i64, data, timeout_ms) == 0
    }
}

pub fn rpc_timeout_ms() -> i64 {
    match std::env::var("LINACK_RPC_TIMEOUT_MS") {
        Ok(v) => match v.trim().parse::<i64>() {
            Ok(n) if n > 0 => if n < 500 { 500 } else { n },
            _ => 30000,
        },
        Err(_) => 30000,
    }
}

pub fn sig_grace_ms() -> i64 {
    match std::env::var("LINACK_SIGNAL_GRACE_MS") {
        Ok(v) => match v.trim().parse::<i64>() {
            Ok(n) if n >= 100 && n <= 30000 => n,
            _ => 2000,
        },
        Err(_) => 2000,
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

pub fn touch(path: &str) -> bool {
    unsafe {
        lk_touch(path.to_string(), -1) == 0
    }
}

pub fn set_mtime(path: &str, secs: u64) -> bool {
    unsafe {
        lk_touch(path.to_string(), secs as i64) == 0
    }
}

pub fn mtime(path: &str) -> Option<u64> {
    let m = std::fs::metadata(path).ok()?;
    let t = m.modified().ok()?;
    t.duration_since(std::time::UNIX_EPOCH).ok().map(|d| d.as_secs())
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

pub fn udp_bind(host: &str, port: &str) -> i64 {
    unsafe { lk_udp_bind(host.to_string(), port.to_string()) }
}

pub fn password() -> String { unsafe { lk_password() } }

pub fn udp_port(fd: i64) -> i64 { unsafe { lk_udp_port(fd) } }

pub fn udp_recvfrom(fd: i64, out: &mut Vec<u8>, peer: &mut Vec<u8>, timeout_ms: i64) -> i64 {
    unsafe { lk_udp_recvfrom(fd, out, peer, timeout_ms) }
}

pub fn udp_sendto(fd: i64, data: &Vec<u8>, peer: &Vec<u8>) -> bool {
    unsafe { lk_udp_sendto(fd, data, peer) == 0 }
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

pub fn lz4_compress(src: &Vec<u8>, dst: &mut Vec<u8>) -> i64 {
    unsafe { lk_lz4_compress(src, dst) }
}
pub fn lz4_decompress(src: &Vec<u8>, dst: &mut Vec<u8>, want: i64) -> i64 {
    unsafe { lk_lz4_decompress(src, dst, want) }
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

pub fn build_cache_dir() -> String {
    format!("{}/build-cache", cache_dir())
}

pub fn volumes_dir() -> String {
    format!("{}/volumes", data_dir())
}

pub fn auth_path() -> String {
    format!("{}/auth.json", config_dir())
}

pub fn is_loopback_host(host: &str) -> bool {
    let h = host.to_lowercase();
    for name in ["localhost", "127.0.0.1", "[::1]"] {
        if h == name { return true; }
        if let Some(p) = h.strip_prefix(format!("{}:",name).as_str()) {
            let port = p.parse::<i64>().unwrap_or(0);
            return port > 0 && port <= 65535 && p.chars().all(|c| c.is_ascii_digit());
        }
    }
    false
}

pub fn ca_cert_for_host(host: &str) -> String {
    let custom = format!("{}/certs.d/{}/ca.crt", config_dir(), host);
    if exists(custom.as_str()) {
        return custom;
    }
    if let Ok(env_ca) = std::env::var("SSL_CERT_FILE") {
        if !env_ca.is_empty() && exists(env_ca.as_str()) {
            return env_ca;
        }
    }
    String::new()
}

pub fn write_secret_file(path: &str, text: &str) -> Result<(), String> {
    let tmp = partial(path);
    let fd = unsafe { lk_secret_open(tmp.clone()) };
    if fd < 0 { return Err(format!("cannot create {}", path)); }
    let ok = write_fd(fd, &text.to_string().into_bytes());
    close_fd(fd);
    if !ok {
        let _ = std::fs::remove_file(tmp.as_str());
        return Err(format!("cannot write {}", path));
    }
    match std::fs::rename(tmp.as_str(), path) {
        Ok(_) => Ok(()),
        Err(e) => {
            let _ = std::fs::remove_file(tmp.as_str());
            Err(format!("cannot write {}: {}", path, e))
        }
    }
}

pub fn base64_encode(data: &Vec<u8>) -> String {
    let tbl: Vec<u8> = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".to_string().into_bytes();
    let mut out = String::new();
    let mut i: usize = 0;
    while i < data.len() {
        let b0 = data[i] as usize;
        let b1 = if i + 1 < data.len() { data[i + 1] as usize } else { 0 };
        let b2 = if i + 2 < data.len() { data[i + 2] as usize } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(tbl[(n >> 18) & 63] as char);
        out.push(tbl[(n >> 12) & 63] as char);
        if i + 1 < data.len() {
            out.push(tbl[(n >> 6) & 63] as char);
        } else {
            out.push('=');
        }
        if i + 2 < data.len() {
            out.push(tbl[n & 63] as char);
        } else {
            out.push('=');
        }
        i += 3;
    }
    out
}

pub fn base64_decode(text: &str) -> Option<Vec<u8>> {
    let mut vals: Vec<u8> = Vec::new();
    for ch in text.bytes() {
        if ch == b' ' || ch == b'\r' || ch == b'\n' || ch == b'\t' {
            continue;
        }
        if ch == b'=' {
            vals.push(64);
        } else if ch >= b'A' && ch <= b'Z' {
            vals.push(ch - b'A');
        } else if ch >= b'a' && ch <= b'z' {
            vals.push(ch - b'a' + 26);
        } else if ch >= b'0' && ch <= b'9' {
            vals.push(ch - b'0' + 52);
        } else if ch == b'+' {
            vals.push(62);
        } else if ch == b'/' {
            vals.push(63);
        } else {
            return None;
        }
    }
    if vals.len() % 4 != 0 {
        return None;
    }
    let mut out: Vec<u8> = Vec::new();
    let mut i: usize = 0;
    while i < vals.len() {
        let a = vals[i] as u32;
        let b = vals[i + 1] as u32;
        let c = vals[i + 2] as u32;
        let d = vals[i + 3] as u32;
        if a >= 64 || b >= 64 {
            return None;
        }
        out.push(((a << 2) | (b >> 4)) as u8);
        if c < 64 {
            out.push((((b & 15) << 4) | (c >> 2)) as u8);
            if d < 64 {
                out.push((((c & 3) << 6) | d) as u8);
            }
        }
        i += 4;
    }
    Some(out)
}

pub fn base64_decode_any(text: &str) -> Option<Vec<u8>> {
    let mut norm = String::new();
    for ch in text.bytes() {
        if ch == b' ' || ch == b'\r' || ch == b'\n' || ch == b'\t' { continue; }
        if ch == b'-' { norm.push('+'); }
        else if ch == b'_' { norm.push('/'); }
        else { norm.push(ch as char); }
    }
    let rem = norm.len() % 4;
    if rem == 1 { return None; }
    if rem == 2 { norm.push_str("=="); }
    else if rem == 3 { norm.push('='); }
    base64_decode(norm.as_str())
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

pub const CACHEDIR_TAG: &str = "Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by Linack.\n";

fn make_dir_only(path: &str) -> Result<(), String> {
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

/// Ensures a cache root exists with owner-only permissions and a standard CACHEDIR.TAG.
pub fn ensure_cache_dir_at(dir: &str) -> Result<(), String> {
    let root = dir.trim_end_matches('/');
    make_dir_only(root)?;
    let tag = format!("{}/CACHEDIR.TAG", root);
    if !exists(tag.as_str()) {
        write_file(tag.as_str(), CACHEDIR_TAG)?;
    }
    Ok(())
}

pub fn ensure_cache_dir() -> Result<String, String> {
    let dir = cache_dir();
    ensure_cache_dir_at(dir.as_str())?;
    Ok(dir)
}

fn under_cache_dir(path: &str) -> bool {
    let root = cache_dir();
    let p = path.trim_end_matches('/');
    let r = root.trim_end_matches('/');
    !r.is_empty() && (p == r || p.starts_with(format!("{}/", r).as_str()))
}

/// Makes a folder that only its owner can enter.
pub fn make_dir(path: &str) -> Result<(), String> {
    if under_cache_dir(path) {
        ensure_cache_dir()?;
    }
    make_dir_only(path)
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

/// Parses a duration such as `7d`, `24h`, `30m`, or `60s` into seconds.
pub fn parse_duration(text: &str) -> Result<u64, String> {
    let t = text.trim().to_lowercase();
    let digits: String = t.chars().take_while(|c| c.is_ascii_digit()).collect::<String>();
    if digits.is_empty() {
        return Err(format!("invalid duration '{}'; use e.g. 7d or 24h", text));
    }
    let n = digits.parse::<u64>().map_err(|_| format!("invalid duration '{}'; use e.g. 7d or 24h", text))?;
    let unit = t[digits.len()..].trim().to_string();
    let mult: u64 = match unit.as_str() {
        "s" | "sec" | "secs" | "second" | "seconds" => 1,
        "m" | "min" | "mins" | "minute" | "minutes" => 60,
        "h" | "hr" | "hrs" | "hour" | "hours" => 3600,
        "d" | "day" | "days" => 86400,
        "w" | "wk" | "wks" | "week" | "weeks" => 604800,
        _ => return Err(format!("invalid duration '{}'; use e.g. 7d or 24h", text)),
    };
    n.checked_mul(mult).ok_or(format!("duration '{}' is too large", text))
}

/// Parses a byte size such as `4G`, `512M`, `1.5GiB`, or `4294967296` into bytes.
pub fn parse_bytes(text: &str) -> Result<u64, String> {
    let t = text.trim().to_lowercase();
    let mut num_len: usize = 0;
    let mut saw_dot = false;
    for c in t.chars() {
        if c.is_ascii_digit() {
            num_len += 1;
        } else if c == '.' && !saw_dot {
            saw_dot = true;
            num_len += 1;
        } else {
            break;
        }
    }
    let num_str = t[..num_len].to_string();
    if num_str.is_empty() || num_str == "." {
        return Err(format!("invalid size '{}'; use e.g. 4G, 512M, or bytes", text));
    }
    let unit = t[num_len..].trim().to_string();
    let mult: u64 = match unit.as_str() {
        "" | "b" => 1,
        "k" | "kb" | "kib" => 1024,
        "m" | "mb" | "mib" => 1048576,
        "g" | "gb" | "gib" => 1073741824,
        "t" | "tb" | "tib" => 1099511627776,
        _ => return Err(format!("invalid size '{}'; use e.g. 4G, 512M, or bytes", text)),
    };
    if !saw_dot {
        let n = num_str.parse::<u64>().map_err(|_| format!("invalid size '{}'; use e.g. 4G, 512M, or bytes", text))?;
        n.checked_mul(mult).ok_or(format!("size '{}' is too large", text))
    } else {
        let f = num_str.parse::<f64>().map_err(|_| format!("invalid size '{}'; use e.g. 4G, 512M, or bytes", text))?;
        if f < 0.0 || !f.is_finite() {
            return Err(format!("invalid size '{}'; use e.g. 4G, 512M, or bytes", text));
        }
        Ok((f * mult as f64) as u64)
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

#[test]
fn cachedir_tag_is_written_on_ensure() {
    let dir = format!("{}/linack-tag-{}", std::env::temp_dir().display(), random_id());
    ensure_cache_dir_at(dir.as_str()).unwrap();
    let tag_path = format!("{}/CACHEDIR.TAG", dir);
    let text = std::fs::read_to_string(tag_path.as_str()).unwrap();
    assert_eq!(text, CACHEDIR_TAG.to_string());
    assert_eq!(text[..43].to_string(), "Signature: 8a477f597d28d172789f06886806bc55".to_string());
    // Calling again is idempotent.
    ensure_cache_dir_at(dir.as_str()).unwrap();
    assert_eq!(std::fs::read_to_string(tag_path.as_str()).unwrap(), CACHEDIR_TAG.to_string());
    let _ = std::fs::remove_dir_all(std::path::Path::new(dir.as_str()));
}

#[test]
fn durations_and_byte_sizes() {
    assert_eq!(parse_duration("7d").unwrap(), 7 * 86400);
    assert_eq!(parse_duration("24h").unwrap(), 24 * 3600);
    assert_eq!(parse_duration("30m").unwrap(), 1800);
    assert_eq!(parse_duration("45s").unwrap(), 45);
    assert_eq!(parse_duration("2w").unwrap(), 14 * 86400);
    assert!(parse_duration("7").is_err());
    assert!(parse_duration("-1d").is_err());
    assert!(parse_duration("abc").is_err());
    assert_eq!(parse_bytes("0").unwrap(), 0);
    assert_eq!(parse_bytes("4G").unwrap(), 4294967296);
    assert_eq!(parse_bytes("512M").unwrap(), 536870912);
    assert_eq!(parse_bytes("1.5G").unwrap(), 1610612736);
    assert_eq!(parse_bytes("4096").unwrap(), 4096);
    assert_eq!(parse_bytes("4096B").unwrap(), 4096);
    assert_eq!(parse_bytes("2KiB").unwrap(), 2048);
    assert!(parse_bytes("-5M").is_err());
    assert!(parse_bytes("12x").is_err());
    assert!(parse_bytes("").is_err());
}

#[test]
fn touch_and_mtime_work() {
    let dir = format!("{}/linack-mtime-{}", std::env::temp_dir().display(), random_id());
    make_dir_only(dir.as_str()).unwrap();
    let f = format!("{}/x", dir);
    write_file(f.as_str(), "hi").unwrap();
    assert!(set_mtime(f.as_str(), 1700000000));
    assert_eq!(mtime(f.as_str()), Some(1700000000));
    assert!(touch(f.as_str()));
    assert!(mtime(f.as_str()).unwrap() > 1700000000);
    let _ = std::fs::remove_dir_all(std::path::Path::new(dir.as_str()));
}
