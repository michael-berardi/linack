// SPDX-License-Identifier: Apache-2.0
// The network of containers on the Mac's side: connections that they open leave through ordinary sockets of this process, and
// published ports lead back into them.

use std::net:: {
    SocketAddr, TcpListener, TcpStream
};
use std::os::fd::AsRawFd;
use std::sync::atomic:: {
    AtomicBool, Ordering
};
use std::sync::Arc;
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

/// `8080:80`, `127.0.0.1:8080:80` or `80`. Without an address the port is open for this Mac only.
pub fn port(text: &str) -> Result<Port, String> {
    let bad = format!("-p needs PORT:PORT or IP:PORT:PORT for TCP, not {}", text);
    let t = text.strip_suffix("/tcp").unwrap_or(text).to_string();
    let p: Vec<String> = t.split(':').map(|s| s.to_string()).collect::<Vec<String>>();
    let number = |s: &str| match s.parse::<i64>() {
        Ok(n) => if n > 0 && n < 65536 {
            n
        } else {
            0
        }, Err(_) => 0
    };
    let inside = number(p[p.len() - 1].as_str());
    let outside = if p.len() == 1 {
        inside
    } else {
        number(p[p.len() - 2].as_str())
    };
    let address = if p.len() == 3 {
        p[0].clone()
    } else {
        "127.0.0.1".to_string()
    };
    if p.len() > 3 || inside == 0 || outside == 0 || address.split('.').count() != 4 {
        return Err(bad);
    }
    Ok(Port {
        address: address, outside: outside, inside: inside
    })
}

/// The first name server that macOS uses now.
pub fn name_server(text: &str) -> Option<String> {
    for l in text.lines() {
        let w: Vec<String> = l.split_whitespace().map(|s| s.to_string()).collect::<Vec<String>>();
        if w.len() >= 2 && w[0] == "nameserver" {
            return Some(if w[1].contains(":") {
                format!("[{}]:53", w[1])
            } else {
                format!("{}:53", w[1])
            });
        }
    }
    None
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

/// Serves one connection from the guest: protocol, address and port, then the data.
pub fn carry(fd: i64) {
    util::quiet_pipes();
    let mut h: Vec<u8> = Vec::new();
    if util::read_full(fd, &mut h, 7) != 7 {
        util::close_fd(fd);
        return;
    }
    let to = target(&h);
    if h[0] == 6 {
        let addr: Option<SocketAddr> = to.parse::<SocketAddr>().ok();
        let made = match addr {
            Some(a) => TcpStream::connect_timeout(&a, Duration::from_secs(30)).ok(), None => None
        };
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
    let Some((host, port)) = to.rsplit_once(':') else {
        util::close_fd(fd);
        return;
    };
    let s = util::udp(host.trim_matches('[').trim_matches(']'), port);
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
    });
    let mut size: Vec<u8> = Vec::new();
    let mut b: Vec<u8> = Vec::new();
    while util::read_full(fd, &mut size, 2) == 2 {
        let n = size[0] as i64 + size[1] as i64 * 256;
        if util::read_full(fd, &mut b, n) != n {
            break;
        }
        util::write_fd(s, &b);
    }
    util::hang_up(s);
    let _ = _down.join();
    util::close_fd(s);
    util::close_fd(fd);
}

pub struct Listener {
    stop: Arc<AtomicBool>, at: String
}

impl Listener {
    /// Frees the port. The thread that waits for connections sees it with the next one, which is made here.
    pub fn close(&self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Ok(a) = self.at.parse::<SocketAddr>() {
            let _ = TcpStream::connect_timeout(&a, Duration::from_millis(500));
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
    let stop = Arc::new(AtomicBool::new(false));
    let seen = stop.clone();
    let inside = p.inside;
    let name = name.to_string();
    let _wait = std::thread::spawn(move || {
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
    });
    Ok(Listener {
        stop: stop, at: if p.address == "0.0.0.0" {
            format!("127.0.0.1:{}", p.outside)
        } else {
            at
        }
    })
}

#[test]
fn ports() {
    let p = port("8080:80").unwrap();
    assert!(p.address == "127.0.0.1" && p.outside == 8080 && p.inside == 80);
    assert_eq!(port("0.0.0.0:1:2/tcp").unwrap().address, "0.0.0.0".to_string());
    assert!(port("80:x").is_err());
    assert!(port("0:80").is_err());
    assert!(port("53:53/udp").is_err());
}

#[test]
fn name_servers() {
    assert_eq!(name_server("# c\nnameserver 9.9.9.9\nnameserver 1.1.1.1\n"), Some("9.9.9.9:53".to_string()));
    assert_eq!(name_server("nameserver ::1\n"), Some("[::1]:53".to_string()));
    assert_eq!(name_server(""), None);
    assert_eq!(target(&vec![6u8, 10, 0, 2, 2, 1, 0]), "127.0.0.1:256".to_string());
}
