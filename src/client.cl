// SPDX-License-Identifier: Apache-2.0
// Sends a request to the guest agent and moves standard input and output until it has ended.

use std::sync::{Arc, Mutex};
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

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum FrameErr {
    Eof, Stopped, Timeout
}

pub fn next_frame_wait(fd: i64, stop_fd: i64, timeout_ms: i64) -> Result<(u8, Vec<u8>), FrameErr> {
    let since = std::time::Instant::now();
    let mut h: Vec<u8> = Vec::new();
    let r = util::read_full_wait(fd, &mut h, 5, stop_fd, timeout_ms);
    if r == -2 { return Err(FrameErr::Stopped); }
    if r == -3 { return Err(FrameErr::Timeout); }
    if r != 5 { return Err(FrameErr::Eof); }
    let n = h[1] as i64 + h[2] as i64 * 256 + h[3] as i64 * 65536 + h[4] as i64 * 16777216;
    if n > 16777216 {
        return Err(FrameErr::Eof);
    }
    let mut b: Vec<u8> = Vec::new();
    if n > 0 {
        let rem = if timeout_ms > 0 {
            let left = timeout_ms - since.elapsed().as_millis() as i64;
            if left <= 0 { return Err(FrameErr::Timeout); }
            left
        } else {
            -1
        };
        let r2 = util::read_full_wait(fd, &mut b, n, stop_fd, rem);
        if r2 == -2 { return Err(FrameErr::Stopped); }
        if r2 == -3 { return Err(FrameErr::Timeout); }
        if r2 != n { return Err(FrameErr::Eof); }
    }
    Ok((h[0], b))
}

pub fn next_frame_timeout(fd: i64, timeout_ms: i64) -> Result<(u8, Vec<u8>), FrameErr> {
    next_frame_wait(fd, -1, timeout_ms)
}

pub fn next_frame(fd: i64) -> Option<(u8, Vec<u8>)> {
    next_frame_wait(fd, -1, -1).ok()
}

/// What to do with the streams: pass standard input on, use a terminal, write layer data to `tar`, keep the output instead of showing it, forward signals.
#[derive(Clone, Default)]
pub struct Streams {
    pub input: bool, pub tty: bool, pub tar: i64, pub keep: bool, pub signals: bool, pub timeout_ms: i64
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
    let (abort_r, abort_w) = match util::pipe_open() {
        Some(p) => p, None => (-1, -1)
    };
    let aborted_sig = Arc::new(Mutex::new(0i32));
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
        let aw = abort_w;
        let sig_out = aborted_sig.clone();
        let grace_ms = util::sig_grace_ms();
        ctrl_thread = Some(std::thread::spawn(move || {
            let mut last: (i64, i64) = (0, 0);
            let mut term_sig: i32 = 0;
            let mut term_at: Option<std::time::Instant> = None;
            let mut killed = false;
            if is_tty {
                let (r, c) = util::tty_size();
                let b: Vec<u8> = vec![(r & 255) as u8, (r >> 8) as u8, (c & 255) as u8, (c >> 8) as u8];
                if !util::send_timeout(fd, b'W', &b, 2000) {
                    return 0;
                }
                last = (r, c);
            }
            loop {
                let poll_ms = if term_sig != 0 { 50 } else if is_tty { 200 } else { -1 };
                let ev = util::poll_event(sf, sr, poll_ms);
                if ev == -2 || ev == -1 {
                    break;
                }
                if ev == 2 || ev == 15 {
                    if term_sig == 0 {
                        term_sig = ev as i32;
                        term_at = Some(std::time::Instant::now());
                        if !util::send_timeout(fd, b'K', &vec![ev as u8], 1000) {
                            *sig_out.lock().unwrap() = term_sig;
                            util::hang_up(fd);
                            if aw >= 0 { util::write_fd(aw, &vec![1u8]); }
                            break;
                        }
                    } else {
                        let _ = util::send_timeout(fd, b'K', &vec![9u8], 300);
                        *sig_out.lock().unwrap() = ev as i32;
                        util::hang_up(fd);
                        if aw >= 0 { util::write_fd(aw, &vec![1u8]); }
                        break;
                    }
                }
                if term_sig != 0 {
                    let elapsed = term_at.as_ref().map(|t| t.elapsed().as_millis() as i64).unwrap_or(0);
                    if !killed && elapsed >= grace_ms {
                        killed = true;
                        if !util::send_timeout(fd, b'K', &vec![9u8], 500) {
                            *sig_out.lock().unwrap() = term_sig;
                            util::hang_up(fd);
                            if aw >= 0 { util::write_fd(aw, &vec![1u8]); }
                            break;
                        }
                    } else if killed && elapsed >= grace_ms + 500 {
                        *sig_out.lock().unwrap() = term_sig;
                        util::hang_up(fd);
                        if aw >= 0 { util::write_fd(aw, &vec![1u8]); }
                        break;
                    }
                }
                if is_tty && (ev == 0 || ev == 28) {
                    let (r, c) = util::tty_size();
                    if r != last.0 || c != last.1 {
                        let b: Vec<u8> = vec![(r & 255) as u8, (r >> 8) as u8, (c & 255) as u8, (c >> 8) as u8];
                        if !util::send_timeout(fd, b'W', &b, 2000) {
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
    let mut timed_out = false;
    let since = std::time::Instant::now();
    loop {
        let rem_ms = if how.timeout_ms > 0 {
            let left = how.timeout_ms - since.elapsed().as_millis() as i64;
            if left <= 0 {
                timed_out = true;
                break;
            }
            left
        } else {
            -1
        };
        let (kind, body) = match next_frame_wait(fd, abort_r, rem_ms) {
            Ok(f) => f,
            Err(FrameErr::Timeout) => { timed_out = true; break; }
            Err(FrameErr::Stopped) => { break; }
            Err(FrameErr::Eof) => { break; }
        };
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
    let sig_abort = *aborted_sig.lock().unwrap();
    if timed_out || sig_abort != 0 {
        util::hang_up(fd);
    } else if how.input {
        util::no_more(fd);
    }
    if let Some(t) = in_thread {
        let _ = t.join();
    }
    if let Some(t) = ctrl_thread {
        let _ = t.join();
    }
    util::close_fd(abort_r);
    util::close_fd(abort_w);
    util::close_fd(credit_r);util::close_fd(credit_w);
    util::close_fd(stop_r);
    if sig_fd >= 0 {
        util::sig_unwatch();
    }
    if how.tty {
        util::tty_raw(false);
    }
    if code >= 0 {
        if !said.is_empty() {
            if code == 125 {
                return Err(said);
            }
            eprintln!("linack: {}", said);
        }
        return Ok(Ended {
            code: code as i32, output: output
        });
    }
    if sig_abort != 0 {
        return Ok(Ended {
            code: 128 + sig_abort, output: output
        });
    }
    if timed_out {
        return Err("timed out waiting for the microVM to respond".to_string());
    }
    if !said.is_empty() {
        return Err(said);
    }
    Err("the microVM ended before the command did".to_string())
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

#[test]
fn next_frame_wait_times_out_and_wakes_on_stop() {
    let (r, w) = util::pipe_open().unwrap();
    let (sr, sw) = util::pipe_open().unwrap();
    let since = std::time::Instant::now();
    assert_eq!(next_frame_wait(r, sr, 120), Err(FrameErr::Timeout));
    assert!(since.elapsed().as_millis() >= 80);
    assert!(since.elapsed().as_millis() < 2000);
    // Wakes immediately when stop_fd fires.
    let t = std::thread::spawn(move || {
        std::time::sleep_ms(40);
        util::write_fd(sw, &vec![1u8]);
        0
    });
    let s2 = std::time::Instant::now();
    assert_eq!(next_frame_wait(r, sr, 5000), Err(FrameErr::Stopped));
    assert!(s2.elapsed().as_millis() < 1500);
    let _ = t.join();
    util::close_fd(r); util::close_fd(w);
    util::close_fd(sr); util::close_fd(sw);
}

#[test]
fn attend_times_out_on_unresponsive_peer() {
    let (r, w) = util::pipe_open().unwrap();
    let since = std::time::Instant::now();
    let res = attend(r, &Streams {
        input: false, tty: false, tar: -1, keep: true, signals: false, timeout_ms: 150
    });
    assert!(res.is_err());
    let msg = res.err().unwrap();
    assert!(msg.contains("timed out"), "unexpected error: {}", msg);
    assert!(since.elapsed().as_millis() >= 100);
    assert!(since.elapsed().as_millis() < 2000);
    util::close_fd(r); util::close_fd(w);
}
