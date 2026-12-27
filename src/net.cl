// SPDX-License-Identifier: Apache-2.0
// The network of containers on the Mac's side: connections that they open leave through ordinary sockets of this process, and
// published ports lead back into them.

use std::net:: {
    SocketAddr, TcpListener, TcpStream
};
use std::os::fd::AsRawFd;
use std::process::Command;
use std::sync::atomic:: {
    AtomicBool, Ordering
};
use std::sync:: {
    Arc, Mutex
};
use std::time::Duration;
use crate::client;
use crate::util;
use crate::vm;

pub const PORT: i64 = 5557;

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct Port {
    pub address: String, pub outside: i64, pub inside: i64
}

fn valid_ipv4(s: &str) -> bool {
    let parts: Vec<String> = s.split('.').map(|x| x.to_string()).collect::<Vec<String>>();
    if parts.len() != 4 {
        return false;
    }
    for part in &parts {
        if part.is_empty() || part.len() > 3 || !part.chars().all(|c| c.is_ascii_digit()) {
            return false;
        }
        let n = part.parse::<i64>().unwrap_or(-1);
        if n < 0 || n > 255 {
            return false;
        }
    }
    true
}

/// `8080:80`, `127.0.0.1:8080:80` or `80` (ephemeral host port). Without an address the port is open for this Mac only.
pub fn port(text: &str) -> Result<Port, String> {
    let bad = format!("-p needs PORT:PORT, IP:PORT:PORT or PORT for TCP, not {}", text);
    let t = text.strip_suffix("/tcp").unwrap_or(text).to_string();
    let p: Vec<String> = t.split(':').map(|s| s.to_string()).collect::<Vec<String>>();
    let number = |s: &str| match s.parse::<i64>() {
        Ok(n) => if n > 0 && n < 65536 {
            n
        } else {
            0
        }, Err(_) => 0
    };
    if p.len() > 3 {
        return Err(bad);
    }
    let inside = number(p[p.len() - 1].as_str());
    let outside = if p.len() == 1 {
        0 // ephemeral host port
    } else {
        number(p[p.len() - 2].as_str())
    };
    let address = if p.len() == 3 {
        p[0].clone()
    } else {
        "127.0.0.1".to_string()
    };
    if inside == 0 || (p.len() >= 2 && outside == 0) || !valid_ipv4(address.as_str()) {
        return Err(bad);
    }
    Ok(Port {
        address: address, outside: outside, inside: inside
    })
}

fn format_dns(ip: &str) -> String {
    if ip.contains(":") {
        format!("[{}]:53", ip)
    } else {
        format!("{}:53", ip)
    }
}

/// All name servers listed in a resolv.conf file.
pub fn name_servers(text: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for l in text.lines() {
        let w: Vec<String> = l.split_whitespace().map(|s| s.to_string()).collect::<Vec<String>>();
        if w.len() >= 2 && w[0] == "nameserver" {
            let s = format_dns(w[1].as_str());
            if !out.contains(&s) {
                out.push(s);
            }
        }
    }
    out
}

/// Name servers parsed from macOS `scutil --dns` output.
pub fn scutil_name_servers(text: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for l in text.lines() {
        let t = l.trim();
        if t.starts_with("nameserver[") {
            if let Some((_, rhs)) = t.split_once(':') {
                let ip = rhs.trim();
                if !ip.is_empty() && !ip.contains('%') {
                    let s = format_dns(ip);
                    if !out.contains(&s) {
                        out.push(s);
                    }
                }
            }
        }
    }
    out
}

/// The first name server that macOS uses now.
pub fn name_server(text: &str) -> Option<String> {
    name_servers(text).into_iter().next()
}

fn host_dns_servers() -> Vec<String> {
    let mut out = name_servers(std::fs::read_to_string("/etc/resolv.conf").unwrap_or(String::new()).as_str());
    if std::env::consts::OS == "macos" {
        if let Ok(o) = Command::new("scutil").arg("--dns").output() {
            if o.status.success() {
                for s in scutil_name_servers(String::from_utf8_lossy(&o.stdout).to_string().as_str()) {
                    if !out.contains(&s) {
                        out.push(s);
                    }
                }
            }
        }
    }
    out
}

/// Where a connection of a container goes: 10.0.2.2 is this Mac, 10.0.2.3 its name server.
fn target(h: &Vec<u8>) -> String {
    let port = h[5] as i64 * 256 + h[6] as i64;
    let ip = format!("{}.{}.{}.{}", h[1], h[2], h[3], h[4]);
    if ip == "10.0.2.2" {
        return format!("127.0.0.1:{}", port);
    }
    if ip == "10.0.2.3" {
        return name_server(std::fs::read_to_string("/etc/resolv.conf").unwrap_or(String::new()).as_str()).unwrap_or(String::new());
    }
    format!("{}:{}", ip, port)
}

fn targets(h: &Vec<u8>) -> Vec<String> {
    let ip = format!("{}.{}.{}.{}", h[1], h[2], h[3], h[4]);
    if ip == "10.0.2.3" {
        return host_dns_servers();
    }
    vec![target(h)]
}

fn one_way(from: i64, to: i64) {
    let mut b: Vec<u8> = Vec::new();
    while util::read_some(from, &mut b, 262144) > 0 {
        if !util::write_fd(to, &b) {
            break;
        }
    }
    util::no_more(to);
}

fn both_ways(a: i64, b: i64) {
    let up = std::thread::spawn(move || {
        one_way(a, b); 0
    });
    one_way(b, a);
    let _ = up.join();
    util::close_fd(a);
    util::close_fd(b);
}

fn split_host_port(to: &str) -> Option<(String, String)> {
    let (host, port) = to.rsplit_once(':')?;
    Some((host.trim_matches('[').trim_matches(']').to_string(), port.to_string()))
}

/// Serves one connection from the guest: protocol, address and port, then the data.
pub fn carry(fd: i64) {
    util::quiet_pipes();
    let mut h: Vec<u8> = Vec::new();
    if util::read_full(fd, &mut h, 7) != 7 {
        util::close_fd(fd);
        return;
    }
    let list = targets(&h);
    if h[0] == 6 {
        let mut made: Option<TcpStream> = None;
        let timeout = if list.len() > 1 { Duration::from_secs(5) } else { Duration::from_secs(30) };
        for to in &list {
            if let Ok(a) = to.parse::<SocketAddr>() {
                if let Ok(s) = TcpStream::connect_timeout(&a, timeout) {
                    made = Some(s);
                    break;
                }
            }
        }
        match made {
            Some(s) => {
                let _ = s.set_nodelay(true);
                util::write_fd(fd, &vec![0u8]);
                let own = util::keep(s.as_raw_fd() as i64);
                drop(s);
                both_ways(fd, own);
            }
            None => {
                util::write_fd(fd, &vec![1u8]);
                util::close_fd(fd);
            }
        }
        return;
    }
    let is_dns = h[1] == 10 && h[2] == 0 && h[3] == 2 && h[4] == 3;
    if is_dns && list.len() > 1 {
        // Read the first DNS query and fall back across all host resolvers until one answers.
        let mut size: Vec<u8> = Vec::new();
        let mut first: Vec<u8> = Vec::new();
        if util::read_full(fd, &mut size, 2) != 2 {
            util::close_fd(fd);
            return;
        }
        let n = size[0] as i64 + size[1] as i64 * 256;
        if n > 0 && util::read_full(fd, &mut first, n) != n {
            util::close_fd(fd);
            return;
        }
        let mut chosen: i64 = -1;
        let mut reply: Vec<u8> = Vec::new();
        for to in &list {
            let Some((host, port)) = split_host_port(to.as_str()) else { continue; };
            let cand = util::udp_timeout(host.as_str(), port.as_str(), 2000);
            if cand < 0 { continue; }
            if util::send_dgram(cand, &first) {
                let rn = util::read_some(cand, &mut reply, 65535);
                if rn >= 0 {
                    let mut m: Vec<u8> = vec![(rn & 255) as u8, (rn >> 8) as u8];
                    util::append(&mut m, &reply);
                    let _ = util::write_fd(fd, &m);
                    chosen = cand;
                    break;
                }
            }
            util::close_fd(cand);
        }
        if chosen < 0 {
            util::close_fd(fd);
            return;
        }
        // Continue streaming any further queries on this DNS flow using the working resolver.
        let _down = std::thread::spawn(move || {
            let mut b: Vec<u8> = Vec::new();
            loop {
                let n = util::read_some(chosen, &mut b, 65535);
                if n < 0 { break; }
                let mut m: Vec<u8> = vec![(n & 255) as u8, (n >> 8) as u8];
                util::append(&mut m, &b);
                if !util::write_fd(fd, &m) { break; }
            }
            util::hang_up(fd);
            0
        });
        let mut b: Vec<u8> = Vec::new();
        while util::read_full(fd, &mut size, 2) == 2 {
            let n = size[0] as i64 + size[1] as i64 * 256;
            if n > 0 {
                if util::read_full(fd, &mut b, n) != n { break; }
            } else {
                b.clear();
            }
            util::send_dgram(chosen, &b);
        }
        util::hang_up(chosen);
        let _ = _down.join();
        util::close_fd(chosen);
        util::close_fd(fd);
        return;
    }
    let Some(to) = list.first() else {
        util::close_fd(fd);
        return;
    };
    let Some((host, port)) = split_host_port(to.as_str()) else {
        util::close_fd(fd);
        return;
    };
    let s = util::udp(host.as_str(), port.as_str());
    if s < 0 {
        util::close_fd(fd);
        return;
    }
    let _down = std::thread::spawn(move || {
        let mut b: Vec<u8> = Vec::new();
        loop {
            let n = util::read_some(s, &mut b, 65535);
            // A server that is not there: the program in the container finds out by itself. Nothing for a minute: the end.
            if n < 0 {
                break;
            }
            let mut m: Vec<u8> = vec![(n & 255) as u8, (n >> 8) as u8];
            util::append(&mut m, &b);
            if !util::write_fd(fd, &m) {
                break;
            }
        }
        util::hang_up(fd);
        0
    });
    let mut size: Vec<u8> = Vec::new();
    let mut b: Vec<u8> = Vec::new();
    while util::read_full(fd, &mut size, 2) == 2 {
        let n = size[0] as i64 + size[1] as i64 * 256;
        if n > 0 {
            if util::read_full(fd, &mut b, n) != n {
                break;
            }
        } else {
            b.clear();
        }
        util::send_dgram(s, &b);
    }
    util::hang_up(s);
    let _ = _down.join();
    util::close_fd(s);
    util::close_fd(fd);
}

pub struct Listener {
    stop: Arc<AtomicBool>, at: String, thread: Mutex<Option<std::thread::JoinHandle<i32>>>
}

impl Listener {
    /// Frees the port and waits for the accept thread to drop the socket.
    pub fn close(&self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Ok(a) = self.at.parse::<SocketAddr>() {
            let _ = TcpStream::connect_timeout(&a, Duration::from_millis(500));
        }
        if let Some(h) = self.thread.lock().unwrap().take() {
            let _ = h.join();
        }
    }
}

/// Opens a port on the Mac that leads to one of a container.
pub fn listen(p: &Port, name: &str) -> Result<Listener, String> {
    let at = format!("{}:{}", p.address, p.outside);
    let l = match TcpListener::bind(at.as_str()) {
        Ok(l) => l, Err(e) => {
            return Err(format!("cannot open port {}: {}", at, e));
        }
    };
    let bound_port = match l.local_addr() {
        Ok(a) => a.port() as i64, Err(_) => p.outside
    };
    let stop = Arc::new(AtomicBool::new(false));
    let seen = stop.clone();
    let inside = p.inside;
    let name = name.to_string();
    let wait = std::thread::spawn(move || {
        while let Ok((s, _)) = l.accept() {
            if seen.load(Ordering::SeqCst) {
                break;
            }
            let _ = s.set_nodelay(true);
            let fd = util::keep(s.as_raw_fd() as i64);
            drop(s);
            let who = name.clone();
            let _one = std::thread::spawn(move || {
                let to = vm::dial();
                let mut r = client::Request::new("dial");
                r.add("name", who.as_str());
                r.add("port", format!("{}", inside).as_str());
                if to < 0 || !r.send(to) {
                    util::close_fd(fd); util::close_fd(to); return;
                }
                match client::next_frame(to) {
                    Some((b'S', _)) => both_ways(fd, to), _ => {
                        util::close_fd(fd); util::close_fd(to);
                    }
                }
            });
        }
        0
    });
    let wake_addr = if p.address == "0.0.0.0" {
        format!("127.0.0.1:{}", bound_port)
    } else {
        format!("{}:{}", p.address, bound_port)
    };
    Ok(Listener {
        stop: stop, at: wake_addr, thread: Mutex::new(Some(wait))
    })
}

#[test]
fn ports() {
    let p = port("8080:80").unwrap();
    assert!(p.address == "127.0.0.1" && p.outside == 8080 && p.inside == 80);
    assert_eq!(port("0.0.0.0:1:2/tcp").unwrap().address, "0.0.0.0".to_string());
    let eph = port("80").unwrap();
    assert!(eph.address == "127.0.0.1" && eph.outside == 0 && eph.inside == 80);
    assert!(port("80:x").is_err());
    assert!(port("0:80").is_err());
    assert!(port("53:53/udp").is_err());
    assert!(port("a.b.c.d:80:80").is_err());
    assert!(port("999.0.0.1:80:80").is_err());
}

#[test]
fn name_servers_and_scutil() {
    assert_eq!(name_server("# c\nnameserver 9.9.9.9\nnameserver 1.1.1.1\n"), Some("9.9.9.9:53".to_string()));
    assert_eq!(name_servers("nameserver 9.9.9.9\nnameserver 1.1.1.1\n").len(), 2);
    assert_eq!(name_server("nameserver ::1\n"), Some("[::1]:53".to_string()));
    assert_eq!(name_server(""), None);
    assert_eq!(scutil_name_servers("  nameserver[0] : 100.100.100.100\n  nameserver[1] : 1.1.1.1\n"), vec!["100.100.100.100:53".to_string(), "1.1.1.1:53".to_string()]);
    assert_eq!(target(&vec![6u8, 10, 0, 2, 2, 1, 0]), "127.0.0.1:256".to_string());
}
