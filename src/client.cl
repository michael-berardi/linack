// SPDX-License-Identifier: Apache-2.0
// Sends a request to the guest agent and moves standard input and output until it has ended.

use crate::util;

pub struct Request {
    bytes: Vec<u8>
}

impl Request {
    pub fn new(op: &str) -> Request {
        let mut r = Request {
            bytes: Vec::new()
        };
        r.add("op", op);
        r.add("time", format!("{}", util::now()).as_str());
        r
    }
    pub fn add(&mut self, key: &str, value: &str) {
        util::append(&mut self.bytes, &format!("{}={}\0", key, value).into_bytes());
    }
    pub fn flag(&mut self, key: &str, on: bool) {
        if on {
            self.add(key, "1");
        }
    }
    pub fn send(&self, fd: i64) -> bool {
        if self.bytes.len() > 4194304 { util::hang_up(fd); return false; }
        util::send(fd, b'R', &self.bytes)
    }
}

/// Whether a request has exactly this `key=value`.
pub fn has_field(request: &Vec<u8>, field: &str) -> bool {
    for part in String::from_utf8_lossy(request).to_string().split('\0') {
        if part == field {
            return true;
        }
    }
    false
}

/// The value of `key` in a request, or nothing.
pub fn field(request: &Vec<u8>, key: &str) -> String {
    let start = format!("{}=", key);
    for part in String::from_utf8_lossy(request).to_string().split('\0') {
        if part.starts_with(start.as_str()) {
            return part[start.len()..].to_string();
        }
    }
    String::new()
}

pub fn next_frame(fd: i64) -> Option<(u8, Vec<u8>)> {
    let mut h: Vec<u8> = Vec::new();
    if util::read_full(fd, &mut h, 5) != 5 {
        return None;
    }
    let n = h[1] as i64 + h[2] as i64 * 256 + h[3] as i64 * 65536 + h[4] as i64 * 16777216;
    if n > 16777216 {
        return None;
    }
    let mut b: Vec<u8> = Vec::new();
    if n > 0 && util::read_full(fd, &mut b, n) != n {
        return None;
    }
    Some((h[0], b))
}

/// What to do with the streams: pass standard input on, use a terminal, write layer data to `tar`, keep the output instead of showing it, forward signals.
#[derive(Clone, Default)]
pub struct Streams {
    pub input: bool, pub tty: bool, pub tar: i64, pub keep: bool, pub signals: bool
}

pub struct Ended {
    pub code: i32, pub output: Vec<u8>
}

pub fn attend(fd: i64, how: &Streams) -> Result<Ended, String> {
    let mut output: Vec<u8> = Vec::new();
    let (stop_r, stop_w) = match util::pipe_open() {
        Some(p) => p, None => (-1, -1)
    };
    // One frame of credit: a process that stops reading its stdin must
    // never leave K or W stuck behind a full vsock send buffer.
    let (credit_r,credit_w)=if how.input {
        if stop_r<0 {return Err("cannot create input stop pipe".to_string());}
        match util::pipe_open() {
            Some(pair)=>pair, None=>{util::close_fd(stop_r);util::close_fd(stop_w);return Err("cannot create input pipe".to_string());}
        }
    } else {(-1,-1)};
    let mut in_thread: Option<std::thread::JoinHandle<i32>> = None;
    if how.input {
        let sr = stop_r;
        in_thread = Some(std::thread::spawn(move || {
            let mut b: Vec<u8> = Vec::new();
            loop {
                let n = if sr >= 0 {
                    util::poll_read(0, sr, &mut b, 65536)
                } else {
                    util::read_some(0, &mut b, 65536)
                };
                if n > 0 {
                    if !util::send(fd, b'I', &b) {break;}
                    if util::poll_read(credit_r,sr,&mut b,1)!=1 {break;}
                } else if n == 0 {
                    util::send(fd, b'E', &Vec::new());
                    break;
                } else {
                    break;
                }
            }
            0
        }));
    } else if how.tar != -2 { // cp sends its own E after the tar stream
        util::send(fd, b'E', &Vec::new());
    }
    if how.tty {
        util::tty_raw(true);
    }
    let sig_fd = if how.signals || how.tty {
        util::sig_watch(how.tty)
    } else {
        -1
    };
    let mut ctrl_thread: Option<std::thread::JoinHandle<i32>> = None;
    if (how.tty || sig_fd >= 0) && stop_r >= 0 {
        let is_tty = how.tty;
        let sr = stop_r;
        let sf = sig_fd;
        ctrl_thread = Some(std::thread::spawn(move || {
            let mut last: (i64, i64) = (0, 0);
            if is_tty {
                let (r, c) = util::tty_size();
                let b: Vec<u8> = vec![(r & 255) as u8, (r >> 8) as u8, (c & 255) as u8, (c >> 8) as u8];
                if !util::send(fd, b'W', &b) {
                    return 0;
                }
                last = (r, c);
            }
            loop {
                let ev = util::poll_event(sf, sr, if is_tty { 200 } else { -1 });
                if ev == -2 || ev == -1 {
                    break;
                }
                if ev == 2 || ev == 15 {
                    if !util::send(fd, b'K', &vec![ev as u8]) {
                        break;
                    }
                }
                if is_tty && (ev == 0 || ev == 28) {
                    let (r, c) = util::tty_size();
                    if r != last.0 || c != last.1 {
                        let b: Vec<u8> = vec![(r & 255) as u8, (r >> 8) as u8, (c & 255) as u8, (c >> 8) as u8];
                        if !util::send(fd, b'W', &b) {
                            break;
                        }
                        last = (r, c);
                    }
                }
            }
            0
        }));
    }
    let mut said = String::new();
    let mut code: i64 = -1;
    let mut head: Vec<u8> = Vec::new();
    while let Some((kind, body)) = next_frame(fd) {
        if kind==b'A' && credit_w>=0 {util::write_fd(credit_w,&vec![1u8]);}
        else if kind == b'O' {
            if how.keep {
                util::append(&mut output, &body);
            } else if !util::write_fd(1, &body) {
                break;
            }
        }
        else if kind == b'e' {
            util::write_fd(2, &body);
        }
        else if kind == b'T' {
            if !util::write_fd(how.tar, &body) {
                said = "cannot write the layer; is the disk full?".to_string();
                break;
            }
        }
        else if kind == b'M' {
            said = String::from_utf8_lossy(&body).to_string();
        }
        else if kind == b'X' {
            head = body;
            if head.len() == 4 {
                code = head[0] as i64;
            } break;
        }
    }
    util::close_fd(stop_w);
    if how.input { util::no_more(fd); }
    if let Some(t) = in_thread {
        let _ = t.join();
    }
    if let Some(t) = ctrl_thread {
        let _ = t.join();
    }
    util::close_fd(credit_r);util::close_fd(credit_w);
    util::close_fd(stop_r);
    if sig_fd >= 0 {
        util::sig_unwatch();
    }
    if how.tty {
        util::tty_raw(false);
    }
    if !said.is_empty() {
        if code < 0 || code == 125 {
            return Err(said);
        }
        eprintln!("linack: {}", said);
    }
    if code < 0 {
        return Err("the microVM ended before the command did".to_string());
    }
    Ok(Ended {
        code: code as i32, output: output
    })
}

#[test]
fn requests_are_lists_of_fields() {
    let mut r = Request {
        bytes: Vec::new()
    };
    r.add("op", "run");
    r.flag("detach", true);
    r.flag("tty", false);
    assert!(has_field(&r.bytes, "detach=1"));
    assert!(has_field(&r.bytes, "op=run"));
    assert!(!has_field(&r.bytes, "tty=1"));
    r.add("arg", "name=wrong");
    assert_eq!(field(&r.bytes, "name"), "");
    r.add("name", "box");
    assert_eq!(field(&r.bytes, "name"), "box");
}
