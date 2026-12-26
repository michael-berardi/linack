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

/// What to do with the streams: pass standard input on, use a terminal, write layer data to `tar`, keep the output instead of showing it.
#[derive(Clone, Default)]
pub struct Streams {
    pub input: bool, pub tty: bool, pub tar: i64, pub keep: bool
}

pub struct Ended {
    pub code: i32, pub output: Vec<u8>
}

pub fn attend(fd: i64, how: &Streams) -> Result<Ended, String> {
    let mut output: Vec<u8> = Vec::new();
    if how.input {
        let _in = std::thread::spawn(move || {
            let mut b: Vec<u8> = Vec::new();
            while util::read_some(0, &mut b, 65536) > 0 {
                if !util::send(fd, b'I', &b) {
                    break;
                }
            }
            util::send(fd, b'E', &Vec::new());
        });
    } else {
        util::send(fd, b'E', &Vec::new());
    }
    if how.tty {
        util::tty_raw(true);
        let _size = std::thread::spawn(move || {
            let mut last: (i64, i64) = (0, 0);
            loop {
                let (r, c) = util::tty_size();
                if r != last.0 || c != last.1 {
                    let b: Vec<u8> = vec![(r & 255) as u8, (r >> 8) as u8, (c & 255) as u8, (c >> 8) as u8];
                    if !util::send(fd, b'W', &b) {
                        break;
                    }
                    last = (r, c);
                }
                std::time::sleep_ms(200);
            }
        });
    }
    let mut said = String::new();
    let mut code: i64 = -1;
    let mut head: Vec<u8> = Vec::new();
    while let Some((kind, body)) = next_frame(fd) {
        if kind == b'O' {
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
