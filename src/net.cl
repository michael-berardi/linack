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

pub type Sockets=Arc<Mutex<std::collections::HashMap<String,String>>>;

pub fn grant(sockets:&Sockets,path:&str)->String {
    let token=format!("{}{}{}{}",util::random_id(),util::random_id(),util::random_id(),util::random_id());
    sockets.lock().unwrap().insert(token.clone(),path.to_string());token
}

pub const PORT: i64 = 5557;

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct Port {
    pub address: String, pub outside: i64, pub inside: i64, pub udp: bool
}

pub fn valid_ipv4(s: &str) -> bool {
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
    let bad = format!("-p needs PORT:PORT, IP:PORT:PORT or PORT for TCP/UDP, not {}", text);
    let t = text.strip_suffix("/tcp").unwrap_or(text.strip_suffix("/udp").unwrap_or(text)).to_string();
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
        address: address, outside: outside, inside: inside, udp: text.ends_with("/udp")
    })
}

/// Matching bounded host and guest ranges; a guest-only range requests
/// one ephemeral port per service. IPv6 host literals must be bracketed.
pub fn ports_of(spec:&str)->Result<Vec<Port>,String> {
    let (addr,rest)=if spec.starts_with("[") {
        let (ip,rest)=spec.split_once("]:").ok_or("invalid IPv6 bind".to_string())?;
        let addr=format!("{}]",ip);
        if format!("{}:1",addr).parse::<SocketAddr>().is_err() {return Err("invalid IPv6 bind".to_string());}
        (addr,rest.to_string())
    } else {(String::new(),spec.to_string())};
    let (nums,proto)=rest.split_once('/').unwrap_or((rest.as_str(),"tcp"));
    if !matches!(proto,"tcp"|"udp") {return Err("expected tcp or udp".to_string());}
    let mut parts:Vec<String>=nums.split(':').map(|s|s.to_string()).collect();
    let mut width=None;let mut starts=Vec::new();
    for part in &parts {
        if let Some((a,b))=part.split_once('-') {
            let first=a.parse::<i64>().unwrap_or(0);let last=b.parse::<i64>().unwrap_or(0);
            if first<1 || last>65535 || last<first || last-first>127 || width.unwrap_or(last-first)!=last-first {return Err("invalid port range (limit 128)".to_string());}
            width=Some(last-first);starts.push(first);
        } else {starts.push(0);}
    }
    if width.is_some() && starts.iter().rev().take(2).any(|n|*n==0) {return Err("port ranges must match".to_string());}
    let mut result=Vec::new();
    for i in 0..=width.unwrap_or(0) {
        for j in 0..parts.len() {if starts[j]>0 {parts[j]=format!("{}",starts[j]+i);}}
        let mut p=port(format!("{}/{}",parts.join(":"),proto).as_str())?;
        if !addr.is_empty() {if parts.len()!=2 {return Err("expected [IPv6]:HOST:CONTAINER".to_string());} p.address=addr.clone();}
        result.push(p);
    }
    Ok(result)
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

// Prefer the longest matching resolver domain; never leak split-DNS
// names to an unrelated default resolver on timeout.
fn scoped_dns(text:&str,name:&str)->Vec<String> {
    let mut best=0;let mut out=Vec::new();
    for block in text.split("resolver #") {
        let mut domain=String::new();
        for l in block.lines() {
            if let Some((k,v))=l.split_once(':') { if k.trim()=="domain" {domain=v.trim().trim_end_matches('.').to_lowercase();} }
        }
        if domain.len()<best || domain.is_empty() || !(name==domain || name.ends_with(format!(".{}",domain).as_str())) {continue;}
        let servers=scutil_name_servers(block.as_str()); if servers.is_empty() {continue;}
        if domain.len()>best {best=domain.len();out.clear();}
        for s in servers {if !out.contains(&s){out.push(s);}}
    }
    out
}
fn question(q:&Vec<u8>)->String {
    let mut at=12; let mut parts=Vec::new();
    while at<q.len() && q[at]!=0 {
        let n=q[at] as usize;at+=1;
        if n>63 || at+n>=q.len(){return String::new();}
        parts.push(String::from_utf8_lossy(&q[at..at+n]).to_string()); at+=n;
    }
    parts.join(".").to_lowercase()
}
fn host_dns_servers(name:&str) -> Vec<String> {
    let mut out = name_servers(std::fs::read_to_string("/etc/resolv.conf").unwrap_or(String::new()).as_str());
    if std::env::consts::OS == "macos" {
        if let Ok(o) = Command::new("scutil").arg("--dns").output() {
            if o.status.success() {
                let dump=String::from_utf8_lossy(&o.stdout).to_string();
                let scoped=scoped_dns(dump.as_str(),name);
                if !scoped.is_empty(){return scoped;}
                for s in scutil_name_servers(dump.split("resolver #").nth(1).unwrap_or(String::new()).as_str()) {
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
        return host_dns_servers("");
    }
    vec![target(h)]
}

extern "C" {
    #[axiom]
    fn lk_lookup(name:String,v6:i64,out:&mut Vec<u8>)->i64;
    #[axiom]
    fn lk_echo(fd:i64,h:&Vec<u8>);
    #[axiom]
    fn lk_relay(a:i64,b:i64,udp:i64);
}
fn both_ways(a:i64,b:i64) {
    unsafe { lk_relay(a,b,0); }

}

fn split_host_port(to: &str) -> Option<(String, String)> {
    let (host, port) = to.rsplit_once(':')?;
    Some((host.trim_matches('[').trim_matches(']').to_string(), port.to_string()))
}

/// One uncompressed DNS question. Internal names are authoritative, including
/// empty AAAA answers; never send a sibling name to an external resolver.
fn local_answer(q: &Vec<u8>, table: &str) -> Option<Vec<u8>> {
    if q.len() < 17 || q[2] & 248 != 0 || q[4] != 0 || q[5] != 1 { return None; }
    let mut at: usize = 12;
    let mut parts: Vec<String> = Vec::new();
    while at < q.len() && q[at] != 0 {
        let size = q[at] as usize;
        at += 1;
        if size > 63 || at + size >= q.len() { return None; }
        parts.push(String::from_utf8_lossy(&q[at..at+size]).to_string());
        at += size;
    }
    if at + 5 > q.len() || q[at+3] != 0 || q[at+4] != 1 { return None; }
    let name = parts.join(".").to_lowercase();
    let mut ip = String::new();
    for row in table.lines() {
        let Some((addr, names)) = row.split_once(' ') else { continue; };
        if names.split_whitespace().any(|x| x.to_lowercase() == name) {
            ip = addr.to_string();
            break;
        }
    }
    if !valid_ipv4(ip.as_str()) { return None; }
    let mut a = q[..at+5].to_vec();
    a[2] = 133; a[3] = 128;
    for i in 6..12 { a[i] = 0; }
    if q[at+1] == 0 && (q[at+2] == 1 || q[at+2] == 255) {
        a[7] = 1;
        util::append(&mut a, &vec![192u8,12,0,1,0,1,0,0,0,0,0,4]);
        for x in ip.split('.') { a.push(x.parse::<i64>().ok()? as u8); }
    }
    Some(a)
}

fn packet(fd: i64, tcp: bool) -> Option<Vec<u8>> {
    let mut size: Vec<u8> = Vec::new();
    if util::read_full(fd, &mut size, 2) != 2 { return None; }
    let len = if tcp { size[0] as i64 * 256 + size[1] as i64 } else { size[1] as i64 * 256 + size[0] as i64 };
    let mut body: Vec<u8> = Vec::new();
    if len > 0 && util::read_full(fd, &mut body, len) != len { return None; }
    Some(body)
}

fn send_packet(fd: i64, data: &Vec<u8>, tcp: bool) -> bool {
    let n = data.len();
    let mut m = if tcp { vec![(n >> 8) as u8, (n & 255) as u8] } else { vec![(n & 255) as u8, (n >> 8) as u8] };
    util::append(&mut m, data);
    util::write_fd(fd, &m)
}

fn native_answer(q:&Vec<u8>)->Option<Vec<u8>> {
    if std::env::consts::OS!="macos" || q.len()<17 || q[2]&248!=0 || q[4]!=0 || q[5]!=1 {return None;}
    let name=question(q);
    if name.is_empty() || !name.chars().all(|x|x.is_ascii_alphanumeric() || "-_.".contains(x)) {return None;}
    let at=13+name.len();
    if at+5>q.len() || q[at]!=0 || q[at+1]!=0 || !matches!(q[at+2],1|28) || q[at+3]!=0 || q[at+4]!=1 {return None;}
    let v6=q[at+2]==28;let width=if v6 {16}else{4};let mut bytes=Vec::new();
    let count=unsafe {lk_lookup(format!("{}.",name),if v6 {1}else{0},&mut bytes)};
    let mut reply=q[..at+5].to_vec();reply[2]=129;reply[3]=if count<0 {130}else{128};
    for i in 6..12 {reply[i]=0;}
    if count>0 {
        reply[7]=count as u8;
        for address in bytes.chunks(width) {
            util::append(&mut reply,&vec![192u8,12,0,q[at+2],0,1,0,0,0,0,0,width as u8]);
            util::append(&mut reply,&address.to_vec());
        }
    }
    Some(reply)
}

fn dns(fd: i64, tcp: bool) {
    let Some(rows) = packet(fd, false) else { return; };
    let table = format!("10.0.2.2 host.linack.internal host.docker.internal\n{}", String::from_utf8_lossy(&rows).to_string());
    if tcp && !util::write_fd(fd, &vec![0u8]) { return; }

    while let Some(query) = packet(fd, tcp) {
        if let Some(a) = local_answer(&query, table.as_str()) {
            if !send_packet(fd, &a, tcp) { break; }
            continue;
        }
        if let Some(a)=native_answer(&query) {
            if !send_packet(fd,&a,tcp) {break;}
            continue;
        }
        let resolvers=host_dns_servers(question(&query).as_str());
        for to in &resolvers {
            let Some((host, port)) = split_host_port(to.as_str()) else { continue; };
            if tcp {
                let Ok(addr) = to.parse::<SocketAddr>() else { continue; };
                if let Ok(stream) = TcpStream::connect_timeout(&addr, Duration::from_secs(3)) {
                    let s = stream.as_raw_fd() as i64;
                    if send_packet(s, &query, true) {
                        if let Some(reply) = packet(s, true) { send_packet(fd, &reply, true); break; }
                    }
                }
            } else {
                let s = util::udp_timeout(host.as_str(), port.as_str(), 1500);
                if s < 0 { continue; }
                let mut reply: Vec<u8> = Vec::new();
                let ok = util::send_dgram(s, &query) && util::read_some(s, &mut reply, 65535) >= 12;
                util::close_fd(s);
                if ok { send_packet(fd, &reply, false); break; }
            }
        }
    }
}

/// Serves one connection from the guest: protocol, address and port, then the data.
pub fn carry(fd: i64, sockets: &Sockets) {
    util::quiet_pipes();
    let mut h: Vec<u8> = Vec::new();
    if util::read_full(fd, &mut h, 7) != 7 {
        util::close_fd(fd);
        return;
    }
    if h[0] == 1 {
        // Only the host grants a target. No pathname received over vsock.
        let mut token=Vec::new();
        if util::read_full(fd,&mut token,48)==48 {
            let id=String::from_utf8_lossy(&token).to_string();
            let target=sockets.lock().unwrap().get(&id).cloned();
            if let Some(path)=target {
                if let Ok(stream)=std::os::unix::net::UnixStream::connect(path.as_str()) {
                    both_ways(fd,util::keep(stream.as_raw_fd() as i64));return;
                }
            }
        }
        util::close_fd(fd);return;
    }
    if h[0] & 128 != 0 {
        dns(fd, h[0] == 134);
        util::close_fd(fd);
        return;
    }
    if h[0]==2 || h[0]==66 {unsafe {lk_echo(fd,&h);}util::close_fd(fd);return;}
    let list = if h[0]&64!=0 {
        let mut addr=Vec::new();
        if util::read_full(fd,&mut addr,16)!=16 {util::close_fd(fd);return;}
        let mut parts=Vec::new();
        for i in 0..8 {parts.push(format!("{:x}",addr[i*2] as u16*256+addr[i*2+1] as u16));}
        h[0]&=63;
        vec![format!("[{}]:{}",parts.join(":"),h[5] as u16*256+h[6] as u16)]
    } else {targets(&h)};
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
    unsafe { lk_relay(fd,s,1); }
}

pub struct Listener {
    pub bound: i64,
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
    if p.udp { return listen_udp(p, name); }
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
                let to = vm::dial_timeout(5000);
                let mut r = client::Request::new("dial");
                r.add("name", who.as_str());
                r.add("port", format!("{}", inside).as_str());
                if to < 0 || !r.send(to) {
                    util::close_fd(fd); util::close_fd(to); return;
                }
                match client::next_frame_timeout(to, 10000) {
                    Ok((b'S', _)) => both_ways(fd, to), _ => {
                        util::close_fd(fd); util::close_fd(to);
                    }
                }
            });
        }
        0
    });
    let wake_addr = if p.address=="[::]" {format!("[::1]:{}",bound_port)} else if p.address == "0.0.0.0" {
        format!("127.0.0.1:{}", bound_port)
    } else {
        format!("{}:{}", p.address, bound_port)
    };
    Ok(Listener {
        bound: bound_port, stop: stop, at: wake_addr, thread: Mutex::new(Some(wait))
    })
}

// Keep a single guest UDP socket per publisher/client tuple until idle.
fn listen_udp(p: &Port, name: &str) -> Result<Listener, String> {
    let fd = util::udp_bind(p.address.trim_start_matches('[').trim_end_matches(']'), format!("{}", p.outside).as_str());
    if fd < 0 { return Err(format!("cannot bind UDP {}:{}", p.address, p.outside)); }
    let bound = util::udp_port(fd);
    let stop = Arc::new(AtomicBool::new(false));
    let seen = stop.clone();
    let inside = p.inside;
    let name = name.to_string();
    let wait = std::thread::spawn(move || {
        let flows: Arc<Mutex<Vec<(Vec<u8>, i64)>>> = Arc::new(Mutex::new(Vec::new()));
        let mut data: Vec<u8> = Vec::new();
        let mut peer: Vec<u8> = Vec::new();
        while !seen.load(Ordering::SeqCst) {
            let n = util::udp_recvfrom(fd, &mut data, &mut peer, 100);
            if n == -2 { continue; }
            if n < 0 { break; }
            let mut map = flows.lock().unwrap();
            if let Some((_, to)) = map.iter().find(|x| x.0 == peer) {
                send_packet(*to, &data, false);
                continue;
            }
            if map.len() >= 256 { continue; }
            let to = vm::dial_timeout(5000);
            let mut req = client::Request::new("dial");
            req.add("name", name.as_str()); req.add("udp", "1");
            req.add("port", format!("{}", inside).as_str());
            if to < 0 || !req.send(to) || !matches!(client::next_frame_timeout(to, 10000), Ok((b'S', _))) {
                util::close_fd(to); continue;
            }
            map.push((peer.clone(), to));
            send_packet(to, &data, false);
            let dst = peer.clone(); let active = flows.clone();
            let _relay = std::thread::spawn(move || {
                while let Some(reply) = packet(to, false) {
                    let map = active.lock().unwrap();
                    if !map.iter().any(|x| x.1 == to) { break; }
                    util::udp_sendto(fd, &reply, &dst);
                }
                let mut map = active.lock().unwrap();
                if let Some(i) = map.iter().position(|x| x.1 == to) { map.remove(i); }
                util::close_fd(to);
            });
        }
        let mut map = flows.lock().unwrap();
        for (_, to) in map.iter() { util::hang_up(*to); }
        map.clear();
        util::close_fd(fd);
        0
    });
    Ok(Listener { bound: bound, stop: stop, at: String::new(), thread: Mutex::new(Some(wait)) })
}

#[test]
fn scoped_answers() {
    let mut q = vec![3u8,4,1,0,0,1,0,0,0,0,0,0,2,100,98,0,0,1,0,1];
    assert!(local_answer(&q, "").is_none());
    assert_eq!(local_answer(&q, "10.89.0.4 redis db").unwrap()[7], 1);
    q[17] = 28;
    assert_eq!(local_answer(&q, "10.89.0.4 db").unwrap()[7], 0);
}

#[test]
fn ports() {
    assert_eq!(ports_of("127.0.0.1:8001-8003:81-83").unwrap()[2].inside,83);
    assert!(ports_of("80-81:8000").is_err());
    assert_eq!(ports_of("[::1]:8000:80").unwrap()[0].address,"[::1]".to_string());
    assert!(ports_of("[::1]:8000:80/udp").unwrap()[0].udp);
    let p = port("8080:80").unwrap();
    assert!(p.address == "127.0.0.1" && p.outside == 8080 && p.inside == 80);
    assert_eq!(port("0.0.0.0:1:2/tcp").unwrap().address, "0.0.0.0".to_string());
    let eph = port("80").unwrap();
    assert!(eph.address == "127.0.0.1" && eph.outside == 0 && eph.inside == 80);
    assert!(port("80:x").is_err());
    assert!(port("0:80").is_err());
    assert!(port("53:53/udp").unwrap().udp);
    assert!(port("a.b.c.d:80:80").is_err());
    assert!(port("999.0.0.1:80:80").is_err());
}

#[test]
fn name_servers_and_scutil() {
    assert_eq!(scoped_dns("resolver #1\n domain : example.test\n nameserver[0] : 10.0.0.2\nresolver #2\n domain : test\n nameserver[0] : 10.0.0.3","db.example.test"),vec!["10.0.0.2:53".to_string()]);
    assert_eq!(name_server("# c\nnameserver 9.9.9.9\nnameserver 1.1.1.1\n"), Some("9.9.9.9:53".to_string()));
    assert_eq!(name_servers("nameserver 9.9.9.9\nnameserver 1.1.1.1\n").len(), 2);
    assert_eq!(name_server("nameserver ::1\n"), Some("[::1]:53".to_string()));
    assert_eq!(name_server(""), None);
    assert_eq!(scutil_name_servers("  nameserver[0] : 100.100.100.100\n  nameserver[1] : 1.1.1.1\n"), vec!["100.100.100.100:53".to_string(), "1.1.1.1:53".to_string()]);
    assert_eq!(target(&vec![6u8, 10, 0, 2, 2, 1, 0]), "127.0.0.1:256".to_string());
}
