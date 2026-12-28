// SPDX-License-Identifier: Apache-2.0
// On-demand BuildKit daemon inside the guest VM, HTTP/2 (h2c) bridge for
// Engine /session and /grpc, and loopback OCI registry for local image
// mirroring and zero-tarball --load imports (single and multi-platform).

use crate::{client, layer, oci, util, vm};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::Write;
use std::net::TcpListener;
use std::os::fd::AsRawFd;
use std::process::Command;
use std::sync::{Arc, Mutex};

pub const CONTAINER_NAME: &str = "_linack_buildkit";
const STATE_VOLUME: &str = "_linack_buildkit_state";
const DEFAULT_IMAGE: &str = "moby/buildkit:buildx-stable-1";
const BK_PORT: &str = "1234";

// ---- Minimal RFC 7541 HPACK static table + dynamic table + Huffman decoder ----

const STATIC_TABLE: &[(&str, &str)] = &[
    (":authority", ""),
    (":method", "GET"),
    (":method", "POST"),
    (":path", "/"),
    (":path", "/index.html"),
    (":scheme", "http"),
    (":scheme", "https"),
    (":status", "200"),
    (":status", "204"),
    (":status", "206"),
    (":status", "304"),
    (":status", "400"),
    (":status", "404"),
    (":status", "500"),
    ("accept-charset", ""),
    ("accept-encoding", "gzip, deflate"),
    ("accept-language", ""),
    ("accept-ranges", ""),
    ("accept", ""),
    ("access-control-allow-origin", ""),
    ("age", ""),
    ("allow", ""),
    ("authorization", ""),
    ("cache-control", ""),
    ("content-disposition", ""),
    ("content-encoding", ""),
    ("content-language", ""),
    ("content-length", ""),
    ("content-location", ""),
    ("content-range", ""),
    ("content-type", ""),
    ("cookie", ""),
    ("date", ""),
    ("etag", ""),
    ("expect", ""),
    ("expires", ""),
    ("from", ""),
    ("host", ""),
    ("if-match", ""),
    ("if-modified-since", ""),
    ("if-none-match", ""),
    ("if-range", ""),
    ("if-unmodified-since", ""),
    ("last-modified", ""),
    ("link", ""),
    ("location", ""),
    ("max-forwards", ""),
    ("proxy-authenticate", ""),
    ("proxy-authorization", ""),
    ("range", ""),
    ("referer", ""),
    ("refresh", ""),
    ("retry-after", ""),
    ("server", ""),
    ("set-cookie", ""),
    ("strict-transport-security", ""),
    ("transfer-encoding", ""),
    ("user-agent", ""),
    ("vary", ""),
    ("via", ""),
    ("www-authenticate", ""),
];

// RFC 7541 Appendix B: (code, bit_len) for symbols 0..=255.
const HUFFMAN_CODES: &[(u32, u8)] = &[
    (0x1ff8, 13), (0x7fffd8, 23), (0xfffffe2, 28), (0xfffffe3, 28), (0xfffffe4, 28), (0xfffffe5, 28), (0xfffffe6, 28), (0xfffffe7, 28),
    (0xfffffe8, 28), (0xffffea, 24), (0x3ffffffc, 30), (0xfffffe9, 28), (0xfffffea, 28), (0x3ffffffd, 30), (0xfffffeb, 28), (0xfffffec, 28),
    (0xfffffed, 28), (0xfffffee, 28), (0xfffffef, 28), (0xffffff0, 28), (0xffffff1, 28), (0xffffff2, 28), (0x3ffffffe, 30), (0xffffff3, 28),
    (0xffffff4, 28), (0xffffff5, 28), (0xffffff6, 28), (0xffffff7, 28), (0xffffff8, 28), (0xffffff9, 28), (0xffffffa, 28), (0xffffffb, 28),
    (0x14, 6), (0x3f8, 10), (0x3f9, 10), (0xffa, 12), (0x1ff9, 13), (0x15, 6), (0xf8, 8), (0x7fa, 11),
    (0x3fa, 10), (0x3fb, 10), (0xf9, 8), (0x7fb, 11), (0xfa, 8), (0x16, 6), (0x17, 6), (0x18, 6),
    (0x0, 5), (0x1, 5), (0x2, 5), (0x19, 6), (0x1a, 6), (0x1b, 6), (0x1c, 6), (0x1d, 6),
    (0x1e, 6), (0x1f, 6), (0x5c, 7), (0xfb, 8), (0x7ffc, 15), (0x20, 6), (0xffb, 12), (0x3fc, 10),
    (0x1ffa, 13), (0x21, 6), (0x5d, 7), (0x5e, 7), (0x5f, 7), (0x60, 7), (0x61, 7), (0x62, 7),
    (0x63, 7), (0x64, 7), (0x65, 7), (0x66, 7), (0x67, 7), (0x68, 7), (0x69, 7), (0x6a, 7),
    (0x6b, 7), (0x6c, 7), (0x6d, 7), (0x6e, 7), (0x6f, 7), (0x70, 7), (0x71, 7), (0x72, 7),
    (0xfc, 8), (0x73, 7), (0xfd, 8), (0x1ffb, 13), (0x7fff0, 19), (0x1ffc, 13), (0x3ffc, 14), (0x22, 6),
    (0x7ffd, 15), (0x3, 5), (0x23, 6), (0x4, 5), (0x24, 6), (0x5, 5), (0x25, 6), (0x26, 6),
    (0x27, 6), (0x6, 5), (0x74, 7), (0x75, 7), (0x28, 6), (0x29, 6), (0x2a, 6), (0x7, 5),
    (0x2b, 6), (0x76, 7), (0x2c, 6), (0x8, 5), (0x9, 5), (0x2d, 6), (0x77, 7), (0x78, 7),
    (0x79, 7), (0x7a, 7), (0x7b, 7), (0x7ffe, 15), (0x7fc, 11), (0x3ffd, 14), (0x1ffd, 13), (0xffffffc, 28),
    (0xfffe6, 20), (0x3fffd2, 22), (0xfffe7, 20), (0xfffe8, 20), (0x3fffd3, 22), (0x3fffd4, 22), (0x3fffd5, 22), (0x7fffd9, 23),
    (0x3fffd6, 22), (0x7fffda, 23), (0x7fffdb, 23), (0x7fffdc, 23), (0x7fffdd, 23), (0x7fffde, 23), (0xffffeb, 24), (0x7fffdf, 23),
    (0xffffec, 24), (0xffffed, 24), (0x3fffd7, 22), (0x7fffe0, 23), (0xffffee, 24), (0x7fffe1, 23), (0x7fffe2, 23), (0x7fffe3, 23),
    (0x7fffe4, 23), (0x1fffdc, 21), (0x3fffd8, 22), (0x7fffe5, 23), (0x3fffd9, 22), (0x7fffe6, 23), (0x7fffe7, 23), (0xffffef, 24),
    (0x3fffda, 22), (0x1fffdd, 21), (0xfffe9, 20), (0x3fffdb, 22), (0x3fffdc, 22), (0x7fffe8, 23), (0x7fffe9, 23), (0x1fffde, 21),
    (0x7fffea, 23), (0x3fffdd, 22), (0x3fffde, 22), (0xfffff0, 24), (0x1fffdf, 21), (0x3fffdf, 22), (0x7fffeb, 23), (0x7fffec, 23),
    (0x1fffe0, 21), (0x1fffe1, 21), (0x3fffe0, 22), (0x1fffe2, 21), (0x7fffed, 23), (0x3fffe1, 22), (0x7fffee, 23), (0x7fffef, 23),
    (0xfffea, 20), (0x3fffe2, 22), (0x3fffe3, 22), (0x3fffe4, 22), (0x7ffff0, 23), (0x3fffe5, 22), (0x3fffe6, 22), (0x7ffff1, 23),
    (0x3ffffe0, 26), (0x3ffffe1, 26), (0xfffeb, 20), (0x7fff1, 19), (0x3fffe7, 22), (0x7ffff2, 23), (0x3fffe8, 22), (0x1ffffec, 25),
    (0x3ffffe2, 26), (0x3ffffe3, 26), (0x3ffffe4, 26), (0x7ffffde, 27), (0x7ffffdf, 27), (0x3ffffe5, 26), (0xfffff1, 24), (0x1ffffed, 25),
    (0x7fff2, 19), (0x1fffe3, 21), (0x3ffffe6, 26), (0x7ffffe0, 27), (0x7ffffe1, 27), (0x3ffffe7, 26), (0x7ffffe2, 27), (0xfffff2, 24),
    (0x1fffe4, 21), (0x1fffe5, 21), (0x3ffffe8, 26), (0x3ffffe9, 26), (0xffffffd, 28), (0x7ffffe3, 27), (0x7ffffe4, 27), (0x7ffffe5, 27),
    (0xfffec, 20), (0xfffff3, 24), (0xfffed, 20), (0x1fffe6, 21), (0x3fffe9, 22), (0x1fffe7, 21), (0x1fffe8, 21), (0x7ffff3, 23),
    (0x3fffea, 22), (0x3fffeb, 22), (0x1ffffee, 25), (0x1ffffef, 25), (0xfffff4, 24), (0xfffff5, 24), (0x3ffffea, 26), (0x7ffff4, 23),
    (0x3ffffeb, 26), (0x7ffffe6, 27), (0x3ffffec, 26), (0x3ffffed, 26), (0x7ffffe7, 27), (0x7ffffe8, 27), (0x7ffffe9, 27), (0x7ffffea, 27),
    (0x7ffffeb, 27), (0xffffffe, 28), (0x7ffffec, 27), (0x7ffffed, 27), (0x7ffffee, 27), (0x7ffffef, 27), (0x7fffff0, 27), (0x3ffffee, 26),
];

struct HuffNode {
    left: i32,
    right: i32,
    sym: i32,
}

fn build_huff_tree() -> Vec<HuffNode> {
    let mut nodes: Vec<HuffNode> = Vec::new();
    nodes.push(HuffNode { left: -1, right: -1, sym: -1 });
    for (sym, &(code, bits)) in HUFFMAN_CODES.iter().enumerate() {
        let mut cur: usize = 0;
        let mut b: i32 = bits as i32 - 1;
        while b >= 0 {
            let bit = ((code >> (b as u32)) & 1) != 0;
            let next = if bit { nodes[cur].right } else { nodes[cur].left };
            if next < 0 {
                let idx = nodes.len() as i32;
                nodes.push(HuffNode { left: -1, right: -1, sym: -1 });
                if bit { nodes[cur].right = idx; } else { nodes[cur].left = idx; }
                cur = idx as usize;
            } else {
                cur = next as usize;
            }
            b -= 1;
        }
        nodes[cur].sym = sym as i32;
    }
    nodes
}

fn huff_decode(tree: &Vec<HuffNode>, data: &[u8]) -> Result<Vec<u8>, String> {
    let mut out: Vec<u8> = Vec::new();
    let mut cur: usize = 0;
    let mut depth: i32 = 0;
    for &byte in data {
        let mut shift: i32 = 7;
        while shift >= 0 {
            let bit = ((byte >> (shift as u8)) & 1) != 0;
            let next = if bit { tree[cur].right } else { tree[cur].left };
            if next < 0 {
                return Err("invalid hpack huffman".to_string());
            }
            cur = next as usize;
            depth += 1;
            if tree[cur].sym >= 0 {
                out.push(tree[cur].sym as u8);
                cur = 0;
                depth = 0;
            }
            shift -= 1;
        }
    }
    if depth > 7 {
        return Err("invalid hpack huffman padding".to_string());
    }
    Ok(out)
}

struct HpackDecoder {
    tree: Vec<HuffNode>,
    dyn_table: Vec<(String, String)>,
    dyn_size: usize,
    max_size: usize,
}

impl HpackDecoder {
    fn new() -> HpackDecoder {
        HpackDecoder {
            tree: build_huff_tree(),
            dyn_table: Vec::new(),
            dyn_size: 0,
            max_size: 4096,
        }
    }

    fn entry(&self, idx: usize) -> Option<(String, String)> {
        if idx == 0 { return None; }
        if idx <= STATIC_TABLE.len() {
            let (k, v) = STATIC_TABLE[idx - 1];
            return Some((k.to_string(), v.to_string()));
        }
        let d = idx - STATIC_TABLE.len() - 1;
        if d < self.dyn_table.len() {
            return Some(self.dyn_table[d].clone());
        }
        None
    }

    fn evict(&mut self) {
        while self.dyn_size > self.max_size && !self.dyn_table.is_empty() {
            let last = self.dyn_table.pop().unwrap();
            self.dyn_size -= last.0.len() + last.1.len() + 32;
        }
    }

    fn insert(&mut self, k: String, v: String) {
        let sz = k.len() + v.len() + 32;
        if sz > self.max_size {
            self.dyn_table.clear();
            self.dyn_size = 0;
            return;
        }
        self.dyn_table.insert(0, (k, v));
        self.dyn_size += sz;
        self.evict();
    }

    fn read_int(data: &[u8], pos: &mut usize, prefix_bits: u8) -> Result<usize, String> {
        if *pos >= data.len() { return Err("truncated hpack int".to_string()); }
        let mask = ((1u32 << (prefix_bits as u32)) - 1) as usize;
        let mut val = (data[*pos] as usize) & mask;
        *pos += 1;
        if val < mask { return Ok(val); }
        let mut m: u32 = 0;
        loop {
            if *pos >= data.len() || m > 28 { return Err("bad hpack int".to_string()); }
            let b = data[*pos];
            *pos += 1;
            val += ((b & 0x7f) as usize) << m;
            if (b & 0x80) == 0 { break; }
            m += 7;
        }
        Ok(val)
    }

    fn read_str(&self, data: &[u8], pos: &mut usize) -> Result<String, String> {
        if *pos >= data.len() { return Err("truncated hpack str".to_string()); }
        let huff = (data[*pos] & 0x80) != 0;
        let len = HpackDecoder::read_int(data, pos, 7)?;
        if *pos + len > data.len() { return Err("truncated hpack str body".to_string()); }
        let slice = &data[*pos..(*pos + len)];
        *pos += len;
        let raw = if huff { huff_decode(&self.tree, slice)? } else { slice.to_vec() };
        Ok(String::from_utf8_lossy(&raw).to_string())
    }

    fn decode(&mut self, data: &[u8]) -> Result<Vec<(String, String)>, String> {
        let mut out: Vec<(String, String)> = Vec::new();
        let mut pos: usize = 0;
        while pos < data.len() {
            let b = data[pos];
            if (b & 0x80) != 0 {
                let idx = HpackDecoder::read_int(data, &mut pos, 7)?;
                if let Some(kv) = self.entry(idx) { out.push(kv); }
            } else if (b & 0x40) != 0 {
                let idx = HpackDecoder::read_int(data, &mut pos, 6)?;
                let name = if idx > 0 {
                    self.entry(idx).map(|x| x.0).unwrap_or(String::new())
                } else {
                    self.read_str(data, &mut pos)?
                };
                let val = self.read_str(data, &mut pos)?;
                self.insert(name.clone(), val.clone());
                out.push((name, val));
            } else if (b & 0x20) != 0 {
                let sz = HpackDecoder::read_int(data, &mut pos, 5)?;
                self.max_size = sz;
                self.evict();
            } else {
                let idx = HpackDecoder::read_int(data, &mut pos, 4)?;
                let name = if idx > 0 {
                    self.entry(idx).map(|x| x.0).unwrap_or(String::new())
                } else {
                    self.read_str(data, &mut pos)?
                };
                let val = self.read_str(data, &mut pos)?;
                out.push((name, val));
            }
        }
        Ok(out)
    }
}

fn hpack_put_int(out: &mut Vec<u8>, first_bits: u8, prefix_bits: u8, mut val: usize) {
    let mask = ((1u32 << (prefix_bits as u32)) - 1) as usize;
    if val < mask {
        out.push(first_bits | (val as u8));
        return;
    }
    out.push(first_bits | (mask as u8));
    val -= mask;
    while val >= 128 {
        out.push(((val & 0x7f) as u8) | 0x80);
        val >>= 7;
    }
    out.push(val as u8);
}

fn hpack_encode_literal(headers: &Vec<(String, String)>) -> Vec<u8> {
    let mut out: Vec<u8> = Vec::new();
    for (k, v) in headers {
        let kb = k.as_bytes();
        let vb = v.as_bytes();
        out.push(0x00); // literal without indexing, new name
        hpack_put_int(&mut out, 0x00, 7, kb.len());
        out.extend_from_slice(kb);
        hpack_put_int(&mut out, 0x00, 7, vb.len());
        out.extend_from_slice(vb);
    }
    out
}

// ---- HTTP/2 frame helpers ----

struct H2Frame {
    ftype: u8,
    flags: u8,
    stream: u32,
    payload: Vec<u8>,
}

fn h2_read_frame(fd: i64) -> Option<H2Frame> {
    let mut hdr: Vec<u8> = Vec::new();
    if util::read_full(fd, &mut hdr, 9) != 9 { return None; }
    let len = ((hdr[0] as usize) << 16) | ((hdr[1] as usize) << 8) | (hdr[2] as usize);
    let ftype = hdr[3];
    let flags = hdr[4];
    let stream = (((hdr[5] & 0x7f) as u32) << 24) | ((hdr[6] as u32) << 16) | ((hdr[7] as u32) << 8) | (hdr[8] as u32);
    let mut payload: Vec<u8> = Vec::new();
    if len > 0 {
        if util::read_full(fd, &mut payload, len as i64) != len as i64 { return None; }
    }
    Some(H2Frame { ftype, flags, stream, payload })
}

fn h2_encode_frame(ftype: u8, flags: u8, stream: u32, payload: &[u8]) -> Vec<u8> {
    let len = payload.len();
    let mut out: Vec<u8> = Vec::with_capacity(9 + len);
    out.push(((len >> 16) & 0xff) as u8);
    out.push(((len >> 8) & 0xff) as u8);
    out.push((len & 0xff) as u8);
    out.push(ftype);
    out.push(flags);
    out.push(((stream >> 24) & 0x7f) as u8);
    out.push(((stream >> 16) & 0xff) as u8);
    out.push(((stream >> 8) & 0xff) as u8);
    out.push((stream & 0xff) as u8);
    out.extend_from_slice(payload);
    out
}

fn h2_write_frame(fd: i64, lock: &Mutex<()>, ftype: u8, flags: u8, stream: u32, payload: &[u8]) -> bool {
    let raw = h2_encode_frame(ftype, flags, stream, payload);
    let _g = lock.lock().unwrap();
    util::write_fd(fd, &raw)
}

fn h2_window_update(fd: i64, lock: &Mutex<()>, stream: u32, inc: u32) -> bool {
    if inc == 0 { return true; }
    let b = vec![
        ((inc >> 24) & 0x7f) as u8,
        ((inc >> 16) & 0xff) as u8,
        ((inc >> 8) & 0xff) as u8,
        (inc & 0xff) as u8,
    ];
    h2_write_frame(fd, lock, 8, 0, stream, &b)
}

fn h2_strip_header_block(flags: u8, payload: &[u8]) -> &[u8] {
    let mut start: usize = 0;
    let mut end: usize = payload.len();
    if (flags & 0x08) != 0 && !payload.is_empty() {
        let pad = payload[0] as usize;
        start += 1;
        if pad < end - start { end -= pad; }
    }
    if (flags & 0x20) != 0 && start + 5 <= end {
        start += 5;
    }
    &payload[start..end]
}

// ---- Protobuf wire helpers ----

fn pb_put_varint(out: &mut Vec<u8>, mut v: u64) {
    while v >= 0x80 {
        out.push(((v & 0x7f) as u8) | 0x80);
        v >>= 7;
    }
    out.push(v as u8);
}

fn pb_read_varint(data: &[u8], pos: &mut usize) -> Option<u64> {
    let mut val: u64 = 0;
    let mut shift: u32 = 0;
    while *pos < data.len() && shift < 64 {
        let b = data[*pos];
        *pos += 1;
        val |= ((b & 0x7f) as u64) << shift;
        if (b & 0x80) == 0 { return Some(val); }
        shift += 7;
    }
    None
}

fn pb_put_bytes(out: &mut Vec<u8>, field: u64, bytes: &[u8]) {
    pb_put_varint(out, (field << 3) | 2);
    pb_put_varint(out, bytes.len() as u64);
    out.extend_from_slice(bytes);
}

fn pb_put_str(out: &mut Vec<u8>, field: u64, s: &str) {
    pb_put_bytes(out, field, s.as_bytes());
}

fn pb_put_map_entry(out: &mut Vec<u8>, field: u64, k: &str, v: &str) {
    let mut entry: Vec<u8> = Vec::new();
    pb_put_str(&mut entry, 1, k);
    pb_put_str(&mut entry, 2, v);
    pb_put_bytes(out, field, &entry);
}

fn pb_parse_map_entry(data: &[u8]) -> (String, String) {
    let mut pos: usize = 0;
    let mut k = String::new();
    let mut v = String::new();
    while pos < data.len() {
        let Some(tag) = pb_read_varint(data, &mut pos) else { break; };
        let f = tag >> 3;
        let wt = tag & 7;
        if wt == 2 {
            let Some(len) = pb_read_varint(data, &mut pos) else { break; };
            let end = pos + len as usize;
            if end > data.len() { break; }
            let s = String::from_utf8_lossy(&data[pos..end]).to_string();
            if f == 1 { k = s; } else if f == 2 { v = s; }
            pos = end;
        } else if !pb_skip_value(data, &mut pos, wt) {
            break;
        }
    }
    (k, v)
}

fn pb_skip_value(data: &[u8], pos: &mut usize, wt: u64) -> bool {
    match wt {
        0 => pb_read_varint(data, pos).is_some(),
        1 => { if *pos + 8 > data.len() { return false; } *pos += 8; true }
        2 => {
            let Some(len) = pb_read_varint(data, pos) else { return false; };
            if *pos + len as usize > data.len() { return false; }
            *pos += len as usize;
            true
        }
        5 => { if *pos + 4 > data.len() { return false; } *pos += 4; true }
        _ => false,
    }
}

fn pb_decode_bytes_msg(data: &[u8]) -> Vec<u8> {
    let mut pos: usize = 0;
    let mut out: Vec<u8> = Vec::new();
    while pos < data.len() {
        let Some(tag) = pb_read_varint(data, &mut pos) else { break; };
        let f = tag >> 3;
        let wt = tag & 7;
        if f == 1 && wt == 2 {
            let Some(len) = pb_read_varint(data, &mut pos) else { break; };
            let end = pos + len as usize;
            if end > data.len() { break; }
            out.extend_from_slice(&data[pos..end]);
            pos = end;
        } else if !pb_skip_value(data, &mut pos, wt) {
            break;
        }
    }
    out
}

fn grpc_frame(proto: &[u8]) -> Vec<u8> {
    let n = proto.len();
    let mut out: Vec<u8> = Vec::with_capacity(5 + n);
    out.push(0);
    out.push(((n >> 24) & 0xff) as u8);
    out.push(((n >> 16) & 0xff) as u8);
    out.push(((n >> 8) & 0xff) as u8);
    out.push((n & 0xff) as u8);
    out.extend_from_slice(proto);
    out
}

// ---- Loopback OCI v2 Registry (local mirror + --load import target) ----

#[derive(Clone)]
struct LoadJob {
    tags: Vec<String>,
    orig_names: String,
    internal_ref: String,
    config_digest: String,
    manifest_digest: String,
}

struct RegInner {
    port: u16,
    token: String,
    work: String,
    jobs: HashMap<String, LoadJob>,
    // Active requested platforms for mirror matching
    want_platforms: Vec<String>,
    // Cached exported squashfs -> (tar_digest_hex, tar_size)
    exported_layers: HashMap<String, (String, u64)>,
}

type RegState = Arc<Mutex<RegInner>>;

fn reg_http_line(fd: i64) -> Option<String> {
    let mut bytes: Vec<u8> = Vec::new();
    let mut buf: Vec<u8> = Vec::new();
    while bytes.len() < 16384 && util::read_some(fd, &mut buf, 1) == 1 {
        if bytes.is_empty() && buf[0] == 0x16 { return None; }
        if buf[0] == 10 {
            return Some(String::from_utf8_lossy(&bytes).to_string().trim_end().to_string());
        }
        bytes.push(buf[0]);
    }
    None
}

fn reg_reply(fd: i64, status: i64, extra_headers: &str, ctype: &str, body: &[u8], head_only: bool) -> bool {
    let reason = match status {
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        400 => "Bad Request",
        404 => "Not Found",
        503 => "Service Unavailable",
        _ => "Internal Server Error",
    };
    let mut hdr = format!(
        "HTTP/1.1 {} {}\r\nDocker-Distribution-Api-Version: registry/2.0\r\nContent-Type: {}\r\nContent-Length: {}\r\n{}Connection: keep-alive\r\n\r\n",
        status, reason, ctype, body.len(), extra_headers
    );
    if !util::write_fd(fd, &hdr.into_bytes()) { return false; }
    if !head_only && !body.is_empty() {
        if !util::write_fd(fd, &body.to_vec()) { return false; }
    }
    true
}

fn reg_404(fd: i64, code: &str, head_only: bool) -> bool {
    let body = json!({"errors": [{"code": code, "message": "not found"}]}).to_string();
    reg_reply(fd, 404, "", "application/json", body.as_bytes(), head_only)
}

fn reg_stream_file(fd: i64, path: &str, extra_headers: &str, ctype: &str, head_only: bool) -> bool {
    let Ok(f) = std::fs::File::open(path) else { return reg_404(fd, "BLOB_UNKNOWN", head_only); };
    let size = util::size_of(path);
    let hdr = format!(
        "HTTP/1.1 200 OK\r\nDocker-Distribution-Api-Version: registry/2.0\r\nContent-Type: {}\r\nContent-Length: {}\r\n{}Connection: keep-alive\r\n\r\n",
        ctype, size, extra_headers
    );
    if !util::write_fd(fd, &hdr.into_bytes()) { return false; }
    if head_only { return true; }
    let mut buf: Vec<u8> = Vec::new();
    let ffd = f.as_raw_fd() as i64;
    while util::read_some(ffd, &mut buf, 65536) > 0 {
        if !util::write_fd(fd, &buf) { return false; }
    }
    true
}

fn reg_read_body(fd: i64, size: i64, chunked: bool, out_file: Option<&mut std::fs::File>) -> Result<Vec<u8>, String> {
    let mut mem: Vec<u8> = Vec::new();
    let mut buf: Vec<u8> = Vec::new();
    let mut f_opt = out_file;
    loop {
        let mut left = size;
        if left < 0 { return Err("invalid body length".to_string()); }
        if chunked {
            let Some(h) = reg_http_line(fd) else { return Err("truncated chunk".to_string()); };
            let digits = h.split(';').next().unwrap_or("");
            left = i64::from_str_radix(digits, 16).map_err(|_| "bad chunk size".to_string())?;
            if left == 0 {
                let _ = reg_http_line(fd);
                break;
            }
        }
        if left < 0 || (f_opt.is_none() && left > 16777216 - mem.len() as i64) { return Err("invalid registry body length".to_string()); }
        while left > 0 {
            let n = if left > 65536 { 65536 } else { left };
            if util::read_full(fd, &mut buf, n) != n { return Err("truncated body".to_string()); }
            if let Some(ref mut f) = f_opt {
                f.write_all(&buf).map_err(|e| e.to_string())?;
            } else {
                util::append(&mut mem, &buf);
            }
            left -= n;
        }
        if !chunked { break; }
        let _ = reg_http_line(fd);
    }
    Ok(mem)
}

// A load succeeds only after all non-attestation manifests and their blobs
// were processed. In particular, don't silently turn a missing amd64 child
// into a successful arm64-only build. Delay tag publication until then.
fn prepare_image(work: &str, manifest: &Value, digest: &str, lease: &oci::Lease, pinned: &mut Vec<String>) -> Result<(oci::Image, String), String> {
    let config = manifest["config"]["digest"].as_str().unwrap_or("");
    let cfg = oci::hex(config)?;
    let text = std::fs::read_to_string(format!("{}/blobs/{}", work, cfg)).map_err(|e| format!("missing config {}: {}", config, e))?;
    let val: Value = serde_json::from_str(text.as_str()).map_err(|_| "invalid image config".to_string())?;
    if val["os"].as_str() != Some("linux") { return Err("expected a Linux image".to_string()); }
    let plat = oci::platform(val["architecture"].as_str().ok_or("missing image architecture")?)?;
    let layers = manifest["layers"].as_array().ok_or("missing image layers")?;
    let mut ids = Vec::new();
    for l in layers { ids.push(oci::hex(l["digest"].as_str().unwrap_or(""))?); }
    if ids.is_empty() {
        // A config-only scratch image still needs a lowerdir for overlayfs.
        let empty = "\0".repeat(1024);
        let id = std::crypto::sha256::str(empty.as_str());
        util::write_file(format!("{}/blobs/{}", work, id).as_str(), empty.as_str())?;
        ids.push(id);
    }
    for id in &ids { pinned.push(id.clone()); }
    lease.update("", pinned);
    for id in &ids {
        let target = util::layer_path(id.as_str());
        if !util::exists(target.as_str()) {
            layer::convert(format!("{}/blobs/{}", work, id).as_str(), target.as_str())?;
        }
    }
    Ok((oci::Image {
        name: String::new(), platform: plat, digest: digest.to_string(), layers: ids,
        settings: oci::settings_of(&val), created: util::now(), built: true, repo_digests: Vec::new(),
    }, config.to_string()))
}

fn image_manifests(work: &str, manifest: &Value, digest: &str) -> Result<Vec<(Value, String)>, String> {
    let Some(sub) = manifest["manifests"].as_array() else { return Ok(vec![(manifest.clone(), digest.to_string())]); };
    let mut children = Vec::new();
    for desc in sub {
        if desc["annotations"]["vnd.docker.reference.type"].as_str() == Some("attestation-manifest")
            || desc["platform"]["os"].as_str() == Some("unknown") { continue; }
        let d = desc["digest"].as_str().unwrap_or("");
        let path = format!("{}/manifests/{}", work, oci::hex(d)?);
        let text = std::fs::read_to_string(path.as_str()).map_err(|e| format!("missing image manifest {}: {}", d, e))?;
        let m: Value = serde_json::from_str(text.as_str()).map_err(|_| "invalid child manifest".to_string())?;
        children.push((m, d.to_string()));
    }
    if children.is_empty() { return Err("image index contains no runnable manifest".to_string()); }
    Ok(children)
}

fn import_index(work: &str, manifest: &Value, digest: &str, tags: &Vec<String>, lease: &oci::Lease) -> Result<String, String> {
    let children = image_manifests(work, manifest, digest)?;
    util::make_dir(util::store_dir().as_str())?;
    let mut images: Vec<oci::Image> = Vec::new();
    let mut pinned = Vec::new();
    let mut first = String::new();
    for (m, d) in children {
        let (img, config) = prepare_image(work, &m, d.as_str(), lease, &mut pinned)?;
        if images.iter().any(|i| i.platform == img.platform) { return Err(format!("duplicate {} in image index", img.platform)); }
        if first.is_empty() { first = config; }
        images.push(img);
    }
    let mut names = Vec::new();
    for t in tags { names.push(oci::Reference::parse(t.as_str())?.full()); }
    if names.is_empty() { names.push(format!("docker.io/library/sha256-load:{}", &first[7..19])); }
    for name in names {
        for img in &mut images {
            img.name = name.clone();
            oci::save(img)?;
        }
    }
    Ok(first)
}

fn mirror_manifest_for(reg: &RegState, repo: &str, reference: &str) -> Option<(String, String, Vec<u8>)> {
    // Only serve local images when every currently requested platform exists locally.
    let (work, want_plats) = {
        let g = reg.lock().unwrap();
        (g.work.clone(), g.want_platforms.clone())
    };
    // A reconstructed layer tar has a different digest from the original.
    // Let upstream serve digest-pinned bases unless we have the exact bytes.
    if reference.starts_with("sha256:") { return None; }
    let full = format!("docker.io/{}:{}", repo, reference);
    let mut matches = Vec::new();
    for p in ["linux/arm64", "linux/amd64"] {
        if let Ok(Some(i)) = oci::find(full.as_str(), p) { matches.push(i); }
    }
    let need_plats = if want_plats.is_empty() { vec![oci::native_platform()] } else { want_plats };
    for wp in &need_plats {
        if !matches.iter().any(|i| i.platform == *wp) {
            // Missing a requested platform locally: fall back to upstream registry!
            return None;
        }
    }
    let selected: Vec<oci::Image> = matches;
    let mdir = format!("{}/mirror", work);
    let _ = util::make_dir(mdir.as_str());
    let mut manifest_descs: Vec<Value> = Vec::new();
    let mut last_manifest_bytes: Vec<u8> = Vec::new();
    let mut last_manifest_digest = String::new();
    for img in &selected {
        let mut diff_ids: Vec<String> = Vec::new();
        let mut layer_descs: Vec<Value> = Vec::new();
        for lid in &img.layers {
            let cached = { reg.lock().unwrap().exported_layers.get(lid).cloned() };
            let (tar_hex, tar_size) = if let Some(c) = cached {
                c
            } else {
                let sq = util::layer_path(lid.as_str());
                let tmp = format!("{}/tmp-{}-{}.tar", mdir, lid, util::random_id());
                if layer::to_tar(sq.as_str(), tmp.as_str()).is_err() {
                    let _ = std::fs::remove_file(tmp.as_str());
                    return None;
                }
                let Ok(h) = std::crypto::sha256::file(tmp.as_str()) else {
                    let _ = std::fs::remove_file(tmp.as_str());
                    return None;
                };
                let sz = util::size_of(tmp.as_str());
                let dst = format!("{}/{}", mdir, h);
                std::fs::rename(tmp.as_str(), dst.as_str()).ok()?;
                reg.lock().unwrap().exported_layers.insert(lid.clone(), (h.clone(), sz));
                (h, sz)
            };
            diff_ids.push(format!("sha256:{}", tar_hex));
            layer_descs.push(json!({
                "mediaType": "application/vnd.oci.image.layer.v1.tar",
                "digest": format!("sha256:{}", tar_hex),
                "size": tar_size
            }));
        }
        let cfg = oci::config_json_of(img, &diff_ids).to_string();
        let cfg_hex = std::crypto::sha256::str(cfg.as_str());
        let cfg_path = format!("{}/{}", mdir, cfg_hex);
        util::write_file(cfg_path.as_str(), cfg.as_str()).ok()?;
        let man = json!({
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "config": {
                "mediaType": "application/vnd.oci.image.config.v1+json",
                "digest": format!("sha256:{}", cfg_hex),
                "size": cfg.len()
            },
            "layers": layer_descs
        }).to_string();
        let man_hex = std::crypto::sha256::str(man.as_str());
        let man_path = format!("{}/man-{}", mdir, man_hex);
        util::write_file(man_path.as_str(), man.as_str()).ok()?;
        let arch = img.platform.strip_prefix("linux/").unwrap_or("arm64");
        manifest_descs.push(json!({
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "digest": format!("sha256:{}", man_hex),
            "size": man.len(),
            "platform": { "os": "linux", "architecture": arch }
        }));
        last_manifest_bytes = man.into_bytes();
        last_manifest_digest = format!("sha256:{}", man_hex);
    }
    if selected.len() == 1 {
        return Some((
            "application/vnd.oci.image.manifest.v1+json".to_string(),
            last_manifest_digest,
            last_manifest_bytes,
        ));
    }
    let idx = json!({
        "schemaVersion": 2,
        "mediaType": "application/vnd.oci.image.index.v1+json",
        "manifests": manifest_descs
    }).to_string();
    let idx_hex = std::crypto::sha256::str(idx.as_str());
    let idx_path = format!("{}/idx-{}", mdir, idx_hex);
    util::write_file(idx_path.as_str(), idx.as_str()).ok()?;
    Some((
        "application/vnd.oci.image.index.v1+json".to_string(),
        format!("sha256:{}", idx_hex),
        idx.into_bytes(),
    ))
}

fn reg_query_digest(query: &str) -> String {
    for p in query.split('&') {
        if let Some((k, v)) = p.split_once('=') {
            if k == "digest" { return v.replace("%3A", ":").replace("%3a", ":"); }
        }
    }
    String::new()
}

fn commit_blob(fd: i64, repo: &str, work: &str, path: &str, dig: &str) -> bool {
    let actual = std::crypto::sha256::file(path);
    if actual.is_err() || actual.as_ref().ok() != oci::hex(dig).as_ref().ok() {
        let _ = std::fs::remove_file(path);
        return reg_reply(fd, 400, "", "application/json", b"{\"errors\":[{\"code\":\"DIGEST_INVALID\"}]}", false);
    }
    let dst = format!("{}/blobs/{}", work, actual.unwrap());
    if std::fs::rename(path, dst.as_str()).is_err() { return false; }
    let hdr = format!("Docker-Content-Digest: {}\r\nLocation: /v2/{}/blobs/{}\r\n", dig, repo, dig);
    reg_reply(fd, 201, hdr.as_str(), "application/octet-stream", b"", false)
}

fn reg_handle_upload(fd: i64, method: &str, repo: &str, tail: &str, query: &str, size: i64, chunked: bool, head: bool, work: &str, load_prefix: &str) -> bool {
    if !repo.starts_with(load_prefix) { return false; }
    let start = method == "POST" && tail.is_empty();
    if !start && !matches!(method, "PUT" | "PATCH") { return false; }
    let uuid = if start { util::random_id() } else { tail.trim_end_matches('/').to_string() };
    if uuid.len() != 12 || !uuid.chars().all(|c| c.is_ascii_hexdigit()) { return false; }
    let path = format!("{}/uploads/{}", work, uuid);
    let Ok(mut f) = std::fs::OpenOptions::new().create(start).append(true).open(path.as_str()) else { return false; };
    if reg_read_body(fd, size, chunked, Some(&mut f)).is_err() { return false; }
    drop(f);
    let dig = reg_query_digest(query);
    if method == "PUT" || (start && !dig.is_empty()) {
        return commit_blob(fd, repo, work, path.as_str(), dig.as_str());
    }
    let sz = util::size_of(path.as_str());
    let end = if sz > 0 { sz - 1 } else { 0 };
    let hdr = format!("Location: /v2/{}/blobs/uploads/{}\r\nDocker-Upload-UUID: {}\r\nRange: 0-{}\r\n", repo, uuid, uuid, end);
    reg_reply(fd, 202, hdr.as_str(), "application/octet-stream", b"", head)
}

fn store_manifest(reg: &RegState, id: &str, reference: &str, work: &str, text: &str) -> Result<String, String> {
    let tags = reg.lock().unwrap().jobs.get(id).map(|j| j.tags.clone()).ok_or("unknown BuildKit load")?;
    let value: Value = serde_json::from_str(text).map_err(|_| "invalid manifest JSON".to_string())?;
    let hex = std::crypto::sha256::str(text);
    let digest = format!("sha256:{}", hex);
    if reference.starts_with("sha256:") && digest != reference { return Err("manifest checksum mismatch".to_string()); }
    util::write_file(format!("{}/manifests/{}", work, hex).as_str(), text)?;
    if !reference.starts_with("sha256:") {
        let lease = oci::Lease::acquire("", &Vec::new());
        let result = import_index(work, &value, digest.as_str(), &tags, &lease);
        lease.release();
        let config = result?;
        if let Some(job) = reg.lock().unwrap().jobs.get_mut(id) {
            job.manifest_digest = digest.clone();
            job.config_digest = config;
        }
    }
    Ok(digest)
}

fn reg_handle_manifest_put(fd: i64, reg: &RegState, repo: &str, reference: &str, size: i64, chunked: bool, head: bool, work: &str, load_prefix: &str) -> bool {
    let Some(id) = repo.strip_prefix(load_prefix) else { return false; };
    let Ok(body) = reg_read_body(fd, size, chunked, None) else { return false; };
    let Ok(text) = String::from_utf8(body) else { return false; };
    match store_manifest(reg, id, reference, work, text.as_str()) {
        Ok(digest) => {
            let hdr = format!("Docker-Content-Digest: {}\r\n", digest);
            reg_reply(fd, 201, hdr.as_str(), "application/json", b"", head)
        }
        Err(e) => {
            let body = json!({"errors": [{"code": "MANIFEST_INVALID", "message": e}]}).to_string();
            reg_reply(fd, 400, "", "application/json", body.as_bytes(), head)
        }
    }
}

fn reg_handle_manifest_get(fd: i64, reg: &RegState, repo: &str, reference: &str, head: bool, work: &str, load_prefix: &str) -> bool {
    if let Ok(hex) = oci::hex(reference) {
        let ip = format!("{}/mirror/idx-{}", work, hex);
        if util::exists(ip.as_str()) {
            let hdr = format!("Docker-Content-Digest: {}\r\n", reference);
            return reg_stream_file(fd, ip.as_str(), hdr.as_str(), "application/vnd.oci.image.index.v1+json", head);
        }
        let mp = format!("{}/mirror/man-{}", work, hex);
        if util::exists(mp.as_str()) {
            let hdr = format!("Docker-Content-Digest: {}\r\n", reference);
            return reg_stream_file(fd, mp.as_str(), hdr.as_str(), "application/vnd.oci.image.manifest.v1+json", head);
        }
    }
    if !repo.starts_with(load_prefix) {
        if let Some((ct, dig, bytes)) = mirror_manifest_for(reg, repo, reference) {
            let hdr = format!("Docker-Content-Digest: {}\r\n", dig);
            return reg_reply(fd, 200, hdr.as_str(), ct.as_str(), &bytes, head);
        }
    }
    reg_404(fd, "MANIFEST_UNKNOWN", head)
}

fn reg_serve_conn(fd: i64, reg: RegState) {
    loop {
        let Some(first) = reg_http_line(fd) else { break; };
        if first.is_empty() { continue; }
        let mut parts = first.split_whitespace();
        let method = parts.next().unwrap_or("");
        let raw = parts.next().unwrap_or("");
        let (path, query) = raw.split_once('?').unwrap_or((raw, ""));
        let mut size: i64 = 0;
        let mut chunked = false;
        let mut expect = false;
        let mut close_after = false;
        loop {
            let Some(h) = reg_http_line(fd) else { util::close_fd(fd); return; };
            if h.is_empty() { break; }
            if let Some((k, v)) = h.split_once(':') {
                let vl = v.trim();
                if k.eq_ignore_ascii_case("content-length") { size = vl.parse::<i64>().unwrap_or(-1); }
                else if k.eq_ignore_ascii_case("transfer-encoding") && vl.eq_ignore_ascii_case("chunked") { chunked = true; }
                else if k.eq_ignore_ascii_case("expect") { expect = true; }
                else if k.eq_ignore_ascii_case("connection") && vl.eq_ignore_ascii_case("close") { close_after = true; }
            }
        }
        if expect {
            let _ = util::write_fd(fd, &"HTTP/1.1 100 Continue\r\n\r\n".to_string().into_bytes());
        }
        let head = method == "HEAD";
        let (work, token) = {
            let g = reg.lock().unwrap();
            (g.work.clone(), g.token.clone())
        };
        let load_prefix = format!("linack-load-{}/", token);
        let mirror_prefix = format!("linack-mirror-{}/", token);
        let ok = if path == "/v2/" || path == "/v2" {
            let _ = reg_read_body(fd, size, chunked, None);
            reg_reply(fd, 200, "", "application/json", b"{}", head)
        } else if let Some(rest) = path.strip_prefix("/v2/") {
            let mirror = rest.strip_prefix(mirror_prefix.as_str());
            if mirror.is_none() && !rest.starts_with(load_prefix.as_str()) {
                let _ = reg_404(fd, "NAME_UNKNOWN", head);
                break;
            }
            let rest = mirror.unwrap_or(rest);
            if let Some((repo, tail)) = rest.split_once("/blobs/uploads/") {
                reg_handle_upload(fd, method, repo, tail, query, size, chunked, head, work.as_str(), load_prefix.as_str())
            } else if let Some((repo, dig)) = rest.split_once("/blobs/") {
                let _ = reg_read_body(fd, size, chunked, None);
                if let Ok(hex) = oci::hex(dig) {
                    let p1 = format!("{}/blobs/{}", work, hex);
                    let p2 = format!("{}/mirror/{}", work, hex);
                    let hdr = format!("Docker-Content-Digest: {}\r\n", dig);
                    if util::exists(p1.as_str()) {
                        reg_stream_file(fd, p1.as_str(), hdr.as_str(), "application/octet-stream", head)
                    } else if !repo.starts_with(load_prefix.as_str()) && util::exists(p2.as_str()) {
                        reg_stream_file(fd, p2.as_str(), hdr.as_str(), "application/octet-stream", head)
                    } else {
                        reg_404(fd, "BLOB_UNKNOWN", head)
                    }
                } else {
                    reg_404(fd, "BLOB_UNKNOWN", head)
                }
            } else if let Some((repo, reference)) = rest.split_once("/manifests/") {
                if method == "PUT" {
                    reg_handle_manifest_put(fd, &reg, repo, reference, size, chunked, head, work.as_str(), load_prefix.as_str())
                } else {
                    let _ = reg_read_body(fd, size, chunked, None);
                    reg_handle_manifest_get(fd, &reg, repo, reference, head, work.as_str(), load_prefix.as_str())
                }
            } else {
                let _ = reg_read_body(fd, size, chunked, None);
                reg_404(fd, "NAME_UNKNOWN", head)
            }
        } else {
            let _ = reg_read_body(fd, size, chunked, None);
            reg_404(fd, "NAME_UNKNOWN", head)
        };
        if !ok || close_after { break; }
    }
    util::close_fd(fd);
}

fn start_registry() -> Result<RegState, String> {
    let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| format!("buildkit registry bind: {}", e))?;
    let port = listener.local_addr().map_err(|e| e.to_string())?.port();
    let work = format!("{}/run/bkreg-{}-{}", util::cache_dir(), std::process::id(), util::random_id());
    util::make_dir(work.as_str())?;
    for folder in ["blobs", "manifests", "uploads"] { util::make_dir(format!("{}/{}", work, folder).as_str())?; }
    let state: RegState = Arc::new(Mutex::new(RegInner {
        port,
        token: format!("{}{}{}", util::random_id(), util::random_id(), util::random_id()),
        work,
        jobs: HashMap::new(),
        want_platforms: Vec::new(),
        exported_layers: HashMap::new(),
    }));
    let st = state.clone();
    let _t = std::thread::spawn(move || {
        while let Ok((stream, _)) = listener.accept() {
            let fd = util::keep(stream.as_raw_fd() as i64);
            drop(stream);
            let s = st.clone();
            let _w = std::thread::spawn(move || {
                reg_serve_conn(fd, s);
            });
        }
    });
    Ok(state)
}

// ---- SolveRequest / SolveResponse / StatusResponse rewriting ----

#[derive(Clone)]
struct SolveRewrite {
    solve_id: String,
    orig_names: String,
    internal_ref: String,
}

fn rewrite_moby_attrs(attrs: &Vec<(String, String)>, reg: &RegState) -> (Vec<(String, String)>, SolveRewrite) {
    let mut orig_names = String::new();
    let mut kept: Vec<(String, String)> = Vec::new();
    for (k, v) in attrs {
        if k == "name" {
            orig_names = v.clone();
        } else if matches!(k.as_str(), "unpack" | "name-canonical" | "dangling-name-prefix" | "push" | "prefer-image-digest") {
            continue;
        } else {
            kept.push((k.clone(), v.clone()));
        }
    }
    let tags: Vec<String> = orig_names
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    let solve_id = util::random_id();
    let internal_ref = {
        let mut g = reg.lock().unwrap();
        let r = format!("10.0.2.2:{}/linack-load-{}/{}:latest", g.port, g.token, solve_id);
        g.jobs.insert(solve_id.clone(), LoadJob {
            tags,
            orig_names: orig_names.clone(),
            internal_ref: r.clone(),
            config_digest: String::new(),
            manifest_digest: String::new(),
        });
        r
    };
    kept.push(("name".to_string(), internal_ref.clone()));
    kept.push(("push".to_string(), "true".to_string()));
    if !kept.iter().any(|(k, _)| k == "oci-mediatypes") {
        kept.push(("oci-mediatypes".to_string(), "true".to_string()));
    }
    let rw = SolveRewrite { solve_id, orig_names, internal_ref };
    (kept, rw)
}

fn rewrite_exporter_msg(data: &[u8], reg: &RegState) -> (Vec<u8>, Option<SolveRewrite>) {
    let mut pos: usize = 0;
    let mut etype = String::new();
    let mut attrs: Vec<(String, String)> = Vec::new();
    while pos < data.len() {
        let Some(tag) = pb_read_varint(data, &mut pos) else { return (data.to_vec(), None); };
        let f = tag >> 3;
        let wt = tag & 7;
        if wt == 2 {
            let Some(len) = pb_read_varint(data, &mut pos) else { return (data.to_vec(), None); };
            let end = pos + len as usize;
            if end > data.len() { return (data.to_vec(), None); }
            if f == 1 {
                etype = String::from_utf8_lossy(&data[pos..end]).to_string();
            } else if f == 2 {
                attrs.push(pb_parse_map_entry(&data[pos..end]));
            }
            pos = end;
        } else if !pb_skip_value(data, &mut pos, wt) {
            return (data.to_vec(), None);
        }
    }
    if etype != "moby" {
        return (data.to_vec(), None);
    }
    let (new_attrs, rw) = rewrite_moby_attrs(&attrs, reg);
    let mut out: Vec<u8> = Vec::new();
    pb_put_str(&mut out, 1, "image");
    for (k, v) in &new_attrs {
        pb_put_map_entry(&mut out, 2, k.as_str(), v.as_str());
    }
    (out, Some(rw))
}

fn rewrite_solve_request(msg: &[u8], reg: &RegState) -> (Vec<u8>, Option<SolveRewrite>) {
    let mut pos: usize = 0;
    let mut legacy_exporter = String::new();
    let mut legacy_attrs: Vec<(String, String)> = Vec::new();
    let mut platforms: Vec<String> = Vec::new();
    let mut fields: Vec<(u64, Vec<u8>)> = Vec::new();
    while pos < msg.len() {
        let fstart = pos;
        let Some(tag) = pb_read_varint(msg, &mut pos) else { return (msg.to_vec(), None); };
        let f = tag >> 3;
        let wt = tag & 7;
        let vstart = pos;
        if !pb_skip_value(msg, &mut pos, wt) { return (msg.to_vec(), None); }
        let raw_field = msg[fstart..pos].to_vec();
        if wt == 2 {
            let mut vp = vstart;
            if let Some(len) = pb_read_varint(msg, &mut vp) {
                let payload = &msg[vp..(vp + len as usize)];
                if f == 3 {
                    legacy_exporter = String::from_utf8_lossy(payload).to_string();
                } else if f == 4 {
                    legacy_attrs.push(pb_parse_map_entry(payload));
                } else if f == 7 {
                    let (k, v) = pb_parse_map_entry(payload);
                    if k == "platform" {
                        for p in v.split(',') {
                            if let Ok(norm) = oci::platform(p.trim()) {
                                if !platforms.contains(&norm) { platforms.push(norm); }
                            }
                        }
                    }
                }
            }
        }
        fields.push((f, raw_field));
    }
    if !platforms.is_empty() || !legacy_exporter.is_empty() || fields.iter().any(|(f, _)| *f == 13) {
        let mut g = reg.lock().unwrap();
        g.want_platforms = platforms;
    }
    let mut out: Vec<u8> = Vec::new();
    let mut rewrite: Option<SolveRewrite> = None;
    let has_f13 = fields.iter().any(|(f, _)| *f == 13);
    let rewrite_legacy = legacy_exporter == "moby" && !has_f13;
    let mut emitted_legacy = false;
    for (f, raw) in &fields {
        if has_f13 && legacy_exporter == "moby" && (*f == 3 || *f == 4) { continue; }
        if rewrite_legacy && (*f == 3 || *f == 4) {
            if !emitted_legacy {
                let (new_attrs, rw) = rewrite_moby_attrs(&legacy_attrs, reg);
                pb_put_str(&mut out, 3, "image");
                for (k, v) in &new_attrs {
                    pb_put_map_entry(&mut out, 4, k.as_str(), v.as_str());
                }
                rewrite = Some(rw);
                emitted_legacy = true;
            }
            continue;
        }
        if *f == 13 {
            let mut p: usize = 0;
            let _ = pb_read_varint(raw, &mut p);
            if let Some(len) = pb_read_varint(raw, &mut p) {
                let (new_exp, rw) = rewrite_exporter_msg(&raw[p..(p + len as usize)], reg);
                if rw.is_some() {
                    rewrite = rw;
                    pb_put_bytes(&mut out, 13, &new_exp);
                    continue;
                }
            }
        }
        out.extend_from_slice(raw);
    }
    (out, rewrite)
}

fn rewrite_solve_response(msg: &[u8], rw: &SolveRewrite, reg: &RegState) -> Vec<u8> {
    let mut pos: usize = 0;
    let mut entries: Vec<(String, String)> = Vec::new();
    let mut other: Vec<u8> = Vec::new();
    while pos < msg.len() {
        let fstart = pos;
        let Some(tag) = pb_read_varint(msg, &mut pos) else { return msg.to_vec(); };
        let f = tag >> 3;
        let wt = tag & 7;
        let vstart = pos;
        if !pb_skip_value(msg, &mut pos, wt) { return msg.to_vec(); }
        if f == 1 && wt == 2 {
            let mut vp = vstart;
            if let Some(len) = pb_read_varint(msg, &mut vp) {
                let (k, mut v) = pb_parse_map_entry(&msg[vp..(vp + len as usize)]);
                if k == "image.name" {
                    if rw.orig_names.is_empty() { continue; }
                    v = rw.orig_names.clone();
                }
                entries.push((k, v));
                continue;
            }
        }
        other.extend_from_slice(&msg[fstart..pos]);
    }
    let job_opt = { reg.lock().unwrap().jobs.get(&rw.solve_id).cloned() };
    if let Some(job) = job_opt {
        if !job.config_digest.is_empty() && !entries.iter().any(|(k, _)| k == "containerimage.config.digest") {
            entries.push(("containerimage.config.digest".to_string(), job.config_digest));
        }
        if !job.manifest_digest.is_empty() && !entries.iter().any(|(k, _)| k == "containerimage.digest") {
            entries.push(("containerimage.digest".to_string(), job.manifest_digest));
        }
    }
    let mut out = other;
    for (k, v) in &entries {
        pb_put_map_entry(&mut out, 1, k.as_str(), v.as_str());
    }
    out
}

fn sanitize_vertex_names(msg: &[u8], replacements: &Vec<(String, String)>) -> Vec<u8> {
    if replacements.is_empty() { return msg.to_vec(); }
    let mut pos: usize = 0;
    let mut out: Vec<u8> = Vec::with_capacity(msg.len());
    while pos < msg.len() {
        let fstart = pos;
        let Some(tag) = pb_read_varint(msg, &mut pos) else { return msg.to_vec(); };
        let f = tag >> 3;
        let wt = tag & 7;
        let vstart = pos;
        if !pb_skip_value(msg, &mut pos, wt) { return msg.to_vec(); }
        if (f == 1 || f == 2) && wt == 2 {
            let target_field: u64 = if f == 1 { 3 } else { 1 };
            // Vertex (f=1 -> name=3) or VertexStatus (f=2 -> ID=1): rewrite internal ref
            let mut vp = vstart;
            if let Some(len) = pb_read_varint(msg, &mut vp) {
                let vbytes = &msg[vp..(vp + len as usize)];
                let mut vpos: usize = 0;
                let mut vout: Vec<u8> = Vec::with_capacity(vbytes.len());
                let mut changed = false;
                while vpos < vbytes.len() {
                    let vfstart = vpos;
                    let Some(vtag) = pb_read_varint(vbytes, &mut vpos) else { changed = false; break; };
                    let vf = vtag >> 3;
                    let vwt = vtag & 7;
                    let vvstart = vpos;
                    if !pb_skip_value(vbytes, &mut vpos, vwt) { changed = false; break; }
                    if vf == target_field && vwt == 2 {
                        let mut svp = vvstart;
                        if let Some(slen) = pb_read_varint(vbytes, &mut svp) {
                            let mut s = String::from_utf8_lossy(&vbytes[svp..(svp + slen as usize)]).to_string();
                            for (from, to) in replacements {
                                if s.contains(from.as_str()) {
                                    s = s.replace(from.as_str(), to.as_str());
                                    s = s.replace("pushing manifest for ", "loading image ");
                                    changed = true;
                                }
                            }
                            pb_put_str(&mut vout, target_field, s.as_str());
                            continue;
                        }
                    }
                    vout.extend_from_slice(&vbytes[vfstart..vpos]);
                }
                if changed {
                    pb_put_bytes(&mut out, f, &vout);
                    continue;
                }
            }
        }
        out.extend_from_slice(&msg[fstart..pos]);
    }
    out
}

// ---- On-demand buildkitd lifecycle ----

pub struct Buildkit {
    gate: Mutex<Option<RegState>>,
}

impl Buildkit {
    // The Engine owns only the worker it labelled, never an arbitrary
    // container with the same name. The named cache volume survives exit.
    fn remove_worker(owner: &str) -> Result<(), String> {
        let session = vm::Session { profile: "default".to_string() };
        if !crate::containers(&session)?.iter().any(|c| c[0] == CONTAINER_NAME) { return Ok(()); }
        let meta = crate::metadata(&session, CONTAINER_NAME)?;
        let label = meta["Config"]["Labels"]["io.linack.buildkit.owner"].as_str().unwrap_or("");
        if label.is_empty() || (!owner.is_empty() && owner != label) {
            return Err(format!("container name {} already in use", CONTAINER_NAME));
        }
        let exe = std::env::current_exe().map_err(|e| e.to_string())?;
        let out = Command::new(exe).env("LINACK_NO_UPDATE_CHECK", "1").args(["rm", "-f", CONTAINER_NAME]).output().map_err(|e|e.to_string())?;
        if !out.status.success() { return Err(String::from_utf8_lossy(&out.stderr).to_string()); }
        Ok(())
    }

    pub fn shutdown(&self) {
        let mut guard = self.gate.lock().unwrap();
        if let Some(reg) = guard.take() {
            let work = reg.lock().unwrap().work.clone();
            if let Err(e) = Buildkit::remove_worker(work.as_str()) { eprintln!("linack: {}", e); }
            let _ = std::fs::remove_dir_all(std::path::Path::new(work.as_str()));
        }
    }

    pub fn new() -> Arc<Buildkit> {
        Arc::new(Buildkit { gate: Mutex::new(None) })
    }

    fn dial_raw() -> Result<i64, String> {
        let session = vm::Session { profile: "default".to_string() };
        let g = session.open()?;
        let mut r = client::Request::new("dial");
        r.add("name", CONTAINER_NAME);
        r.add("port", BK_PORT);
        r.send(g);
        match client::next_frame(g) {
            Some((b'S', _)) => Ok(g),
            _ => {
                util::close_fd(g);
                Err("buildkitd not ready".to_string())
            }
        }
    }

    pub fn ensure(&self) -> Result<RegState, String> {
        let mut guard = self.gate.lock().unwrap();
        if let Some(ref reg) = *guard {
            if let Ok(fd) = Buildkit::dial_raw() {
                util::close_fd(fd);
                return Ok(reg.clone());
            }
        }
        let reg = if let Some(ref existing) = *guard {
            existing.clone()
        } else {
            let r = start_registry()?;
            *guard = Some(r.clone());
            r
        };
        let (port, work, token) = {
            let g = reg.lock().unwrap();
            (g.port, g.work.clone(), g.token.clone())
        };
        let image = std::env::var("LINACK_BUILDKIT_IMAGE").unwrap_or(DEFAULT_IMAGE.to_string());
        oci::need(image.as_str(), "linux/arm64", false)?;
        let plats = if vm::has_rosetta() {
            "[\"linux/arm64\", \"linux/amd64\"]"
        } else {
            "[\"linux/arm64\"]"
        };
        let toml = format!(
            "[worker.oci]\n  enabled = true\n  platforms = {}\n  snapshotter = \"overlayfs\"\n[worker.containerd]\n  enabled = false\n[registry.\"10.0.2.2:{}\"]\n  http = true\n[registry.\"docker.io\"]\n  mirrors = [\"10.0.2.2:{}/linack-mirror-{}\"]\n",
            plats, port, port, token
        );
        let cfg_path = format!("{}/buildkitd.toml", work);
        std::fs::write(cfg_path.as_str(), toml.as_bytes()).map_err(|e| e.to_string())?;
        let exe = std::env::current_exe().map_err(|e| e.to_string())?;
        Buildkit::remove_worker("")?;
        let out = Command::new(&exe)
            .env("LINACK_NO_UPDATE_CHECK", "1")
            .args([
                "run", "-d", "--name", CONTAINER_NAME, "--privileged", "--pull", "never",
                "--label", format!("io.linack.buildkit.owner={}", work).as_str(),
                "-v", format!("{}:/var/lib/buildkit", STATE_VOLUME).as_str(),
                "-v", format!("{}:/etc/buildkit/buildkitd.toml:ro", cfg_path).as_str(),
                "--entrypoint", "/bin/sh",
                image.as_str(),
                "-c", format!("rm -f /usr/bin/buildkit-qemu-x86_64; exec buildkitd --config /etc/buildkit/buildkitd.toml --addr tcp://127.0.0.1:{}", BK_PORT).as_str(),
            ])
            .output()
            .map_err(|e| e.to_string())?;
        if !out.status.success() {
            return Err(format!("cannot start buildkitd: {}", String::from_utf8_lossy(&out.stderr).trim()));
        }
        for _ in 0..100 {
            if let Ok(fd) = Buildkit::dial_raw() {
                util::close_fd(fd);
                return Ok(reg);
            }
            std::time::sleep_ms(50);
        }
        Err("buildkitd did not become ready".to_string())
    }

    pub fn dial(&self) -> Result<(i64, RegState), String> {
        let reg = self.ensure()?;
        let fd = Buildkit::dial_raw()?;
        Ok((fd, reg))
    }
}

// ---- Engine POST /session bridge (h2c -> buildkitd Control.Session) ----

pub fn handle_session(client_fd: i64, req_headers: &Vec<(String, String)>, bk: &Arc<Buildkit>) -> Result<(), String> {
    let (bk_fd, _reg) = bk.dial()?;
    let upgrade = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: h2c\r\n\r\n";
    if !util::write_fd(client_fd, &upgrade.to_string().into_bytes()) {
        util::close_fd(bk_fd);
        return Ok(());
    }
    let write_lock: Arc<Mutex<()>> = Arc::new(Mutex::new(()));
    // 1. Send HTTP/2 client preface + SETTINGS + large connection WINDOW_UPDATE
    let preface = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".to_vec();
    if !util::write_fd(bk_fd, &preface) {
        util::close_fd(bk_fd);
        return Ok(());
    }
    // Initial SETTINGS: INITIAL_WINDOW_SIZE = 16 MiB
    let settings_payload = vec![0x00, 0x04, 0x01, 0x00, 0x00, 0x00];
    if !h2_write_frame(bk_fd, &write_lock, 4, 0, 0, &settings_payload) {
        util::close_fd(bk_fd);
        return Ok(());
    }
    let _ = h2_window_update(bk_fd, &write_lock, 0, 16 * 1024 * 1024);

    // 2. Open stream 1: POST /moby.buildkit.v1.Control/Session with forwarded X-Docker-Expose-Session-* headers
    let mut h2_hdrs: Vec<(String, String)> = vec![
        (":method".to_string(), "POST".to_string()),
        (":scheme".to_string(), "http".to_string()),
        (":path".to_string(), "/moby.buildkit.v1.Control/Session".to_string()),
        (":authority".to_string(), "localhost".to_string()),
        ("content-type".to_string(), "application/grpc".to_string()),
        ("te".to_string(), "trailers".to_string()),
    ];
    for (k, v) in req_headers {
        let kl = k.to_lowercase();
        if kl.starts_with("x-docker-expose-session-") {
            h2_hdrs.push((kl, v.clone()));
        }
    }
    let hblock = hpack_encode_literal(&h2_hdrs);
    if !h2_write_frame(bk_fd, &write_lock, 1, 0x04, 1, &hblock) {
        util::close_fd(bk_fd);
        return Ok(());
    }

    // Track outbound flow-control windows (conn, stream 1)
    let send_win: Arc<Mutex<(i64, i64, bool)>> = Arc::new(Mutex::new((65535, 65535, false)));
    let wlock_r = write_lock.clone();
    let swin_r = send_win.clone();
    let reader = std::thread::spawn(move || {
        let mut grpc_buf: Vec<u8> = Vec::new();
        let mut initial = 65535;
        while let Some(f) = h2_read_frame(bk_fd) {
            if f.ftype == 4 && (f.flags & 1) == 0 {
                // SETTINGS -> check INITIAL_WINDOW_SIZE (id 4) and ACK
                let mut i: usize = 0;
                while i + 6 <= f.payload.len() {
                    let id = ((f.payload[i] as u16) << 8) | (f.payload[i + 1] as u16);
                    let val = ((f.payload[i + 2] as u32) << 24) | ((f.payload[i + 3] as u32) << 16)
                        | ((f.payload[i + 4] as u32) << 8) | (f.payload[i + 5] as u32);
                    if id == 4 {
                        let mut w = swin_r.lock().unwrap();
                        w.1 += (val as i64) - initial; initial = val as i64;
                    }
                    i += 6;
                }
                let _ = h2_write_frame(bk_fd, &wlock_r, 4, 1, 0, &[]);
            } else if f.ftype == 6 && (f.flags & 1) == 0 {
                let _ = h2_write_frame(bk_fd, &wlock_r, 6, 1, 0, &f.payload);
            } else if f.ftype == 8 && f.payload.len() == 4 {
                let inc = (((f.payload[0] & 0x7f) as u32) << 24) | ((f.payload[1] as u32) << 16)
                    | ((f.payload[2] as u32) << 8) | (f.payload[3] as u32);
                let mut w = swin_r.lock().unwrap();
                if f.stream == 0 { w.0 += inc as i64; } else if f.stream == 1 { w.1 += inc as i64; }
            } else if f.ftype == 0 && f.stream == 1 {
                let n = f.payload.len() as u32;
                if n > 0 {
                    let _ = h2_window_update(bk_fd, &wlock_r, 0, n);
                    let _ = h2_window_update(bk_fd, &wlock_r, 1, n);
                }
                grpc_buf.extend_from_slice(&f.payload);
                while grpc_buf.len() >= 5 {
                    let mlen = ((grpc_buf[1] as usize) << 24) | ((grpc_buf[2] as usize) << 16)
                        | ((grpc_buf[3] as usize) << 8) | (grpc_buf[4] as usize);
                    if grpc_buf.len() < 5 + mlen { break; }
                    let raw = pb_decode_bytes_msg(&grpc_buf[5..(5 + mlen)]);
                    grpc_buf.drain(0..(5 + mlen));
                    if !raw.is_empty() && !util::write_fd(client_fd, &raw) {
                        swin_r.lock().unwrap().2 = true;
                        util::no_more(bk_fd);
                        return;
                    }
                }
                if (f.flags & 1) != 0 { break; }
            } else if f.ftype == 1 && f.stream == 1 && (f.flags & 1) != 0 {
                break;
            } else if f.ftype == 3 || f.ftype == 7 {
                break;
            }
        }
        swin_r.lock().unwrap().2 = true;
        util::hang_up(client_fd);
    });

    // Forward client raw HTTP/2 bytes -> BytesMessage DATA frames on stream 1
    let mut rbuf: Vec<u8> = Vec::new();
    loop {
        let n = util::read_some(client_fd, &mut rbuf, 16000);
        if n <= 0 { break; }
        let mut proto: Vec<u8> = Vec::with_capacity(rbuf.len() + 6);
        pb_put_bytes(&mut proto, 1, &rbuf);
        let framed = grpc_frame(&proto);
        let mut off: usize = 0;
        while off < framed.len() {
            let take = loop {
                let mut w = send_win.lock().unwrap();
                if w.2 { break 0; }
                let avail = if w.0 < w.1 { w.0 } else { w.1 };
                if avail > 0 {
                    let left = framed.len() - off;
                    let mut t = if left > 16384 { 16384 } else { left };
                    if t as i64 > avail { t = avail as usize; }
                    w.0 -= t as i64;
                    w.1 -= t as i64;
                    break t;
                }
                drop(w);
                std::time::sleep_ms(1);
            };
            if take == 0 || !h2_write_frame(bk_fd, &write_lock, 0, 0, 1, &framed[off..(off + take)]) {
                off = framed.len() + 1;
                break;
            }
            off += take;
        }
        if off > framed.len() { break; }
    }
    let _ = h2_write_frame(bk_fd, &write_lock, 0, 1, 1, &[]);
    let _ = reader.join();
    util::close_fd(bk_fd);
    Ok(())
}

// ---- Engine POST /grpc proxy (h2c <-> buildkitd with Solve moby->image rewrite) ----

pub fn handle_grpc(client_fd: i64, bk: &Arc<Buildkit>) -> Result<(), String> {
    let (bk_fd, reg) = bk.dial()?;
    let upgrade = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: h2c\r\n\r\n";
    if !util::write_fd(client_fd, &upgrade.to_string().into_bytes()) {
        util::close_fd(bk_fd);
        return Ok(());
    }
    // Forward 24-byte HTTP/2 client preface
    let mut preface: Vec<u8> = Vec::new();
    if util::read_full(client_fd, &mut preface, 24) != 24 || !util::write_fd(bk_fd, &preface) {
        util::close_fd(bk_fd);
        return Ok(());
    }

    let c_write_lock: Arc<Mutex<()>> = Arc::new(Mutex::new(()));
    let b_write_lock: Arc<Mutex<()>> = Arc::new(Mutex::new(()));
    // Shared maps: stream_id -> SolveRewrite, and status_streams -> true
    let rewrites: Arc<Mutex<HashMap<u32, SolveRewrite>>> = Arc::new(Mutex::new(HashMap::new()));
    let status_streams: Arc<Mutex<HashMap<u32, bool>>> = Arc::new(Mutex::new(HashMap::new()));

    // Thread: buildkitd -> client
    let cw_r = c_write_lock.clone();
    let rw_r = rewrites.clone();
    let ss_r = status_streams.clone();
    let reg_r = reg.clone();
    let s2c = std::thread::spawn(move || {
        let mut resp_bufs: HashMap<u32, Vec<u8>> = HashMap::new();
        let mut status_bufs: HashMap<u32, Vec<u8>> = HashMap::new();
        while let Some(f) = h2_read_frame(bk_fd) {
            let rw_opt = { rw_r.lock().unwrap().get(&f.stream).cloned() };
            let is_status = { ss_r.lock().unwrap().contains_key(&f.stream) };
            if let Some(rw) = rw_opt {
                if f.ftype == 0 {
                    let entry = resp_bufs.entry(f.stream).or_insert_with(Vec::new);
                    entry.extend_from_slice(&f.payload);
                    if entry.len() >= 5 {
                        let mlen = ((entry[1] as usize) << 24) | ((entry[2] as usize) << 16)
                            | ((entry[3] as usize) << 8) | (entry[4] as usize);
                        if entry.len() >= 5 + mlen {
                            let new_msg = rewrite_solve_response(&entry[5..(5 + mlen)], &rw, &reg_r);
                            let framed = grpc_frame(&new_msg);
                            entry.drain(0..(5 + mlen));
                            let mut off: usize = 0;
                            while off < framed.len() {
                                let take = if framed.len() - off > 16384 { 16384 } else { framed.len() - off };
                                let end_flag = if (f.flags & 1) != 0 && off + take == framed.len() { 1 } else { 0 };
                                if !h2_write_frame(client_fd, &cw_r, 0, end_flag, f.stream, &framed[off..(off + take)]) {
                                    util::no_more(client_fd);
                                    return;
                                }
                                off += take;
                            }
                        }
                    }
                    continue;
                }
                if (f.ftype == 1 || f.ftype == 3) && (f.flags & 1) != 0 {
                    // Flush any leftover bytes before trailers
                    if let Some(rem) = resp_bufs.remove(&f.stream) {
                        if !rem.is_empty() {
                            let _ = h2_write_frame(client_fd, &cw_r, 0, 0, f.stream, &rem);
                        }
                    }
                    rw_r.lock().unwrap().remove(&f.stream);
                }
            } else if is_status && f.ftype == 0 {
                let reps: Vec<(String, String)> = {
                    let g = reg_r.lock().unwrap();
                    g.jobs.values()
                        .map(|j| (j.internal_ref.clone(), if j.orig_names.is_empty() { "local image".to_string() } else { j.orig_names.clone() }))
                        .collect()
                };
                if !reps.is_empty() {
                    let entry = status_bufs.entry(f.stream).or_insert_with(Vec::new);
                    entry.extend_from_slice(&f.payload);
                    let mut out_bytes: Vec<u8> = Vec::new();
                    while entry.len() >= 5 {
                        let comp = entry[0];
                        let mlen = ((entry[1] as usize) << 24) | ((entry[2] as usize) << 16)
                            | ((entry[3] as usize) << 8) | (entry[4] as usize);
                        if entry.len() < 5 + mlen { break; }
                        if comp == 0 {
                            let clean = sanitize_vertex_names(&entry[5..(5 + mlen)], &reps);
                            out_bytes.extend_from_slice(&grpc_frame(&clean));
                        } else {
                            out_bytes.extend_from_slice(&entry[0..(5 + mlen)]);
                        }
                        entry.drain(0..(5 + mlen));
                    }
                    let mut off: usize = 0;
                    while off < out_bytes.len() {
                        let take = if out_bytes.len() - off > 16384 { 16384 } else { out_bytes.len() - off };
                        let end_flag = if (f.flags & 1) != 0 && off + take == out_bytes.len() { 1 } else { 0 };
                        if !h2_write_frame(client_fd, &cw_r, 0, end_flag, f.stream, &out_bytes[off..(off + take)]) {
                            util::no_more(client_fd);
                            return;
                        }
                        off += take;
                    }
                    continue;
                }
            } else if is_status && (f.ftype == 1 || f.ftype == 3) && (f.flags & 1) != 0 {
                status_bufs.remove(&f.stream);
                ss_r.lock().unwrap().remove(&f.stream);
            }
            if !h2_write_frame(client_fd, &cw_r, f.ftype, f.flags, f.stream, &f.payload) {
                break;
            }
        }
        util::no_more(client_fd);
    });

    // Main thread: client -> buildkitd
    let mut hpack = HpackDecoder::new();
    let mut pending_hdr_stream: u32 = 0;
    let mut pending_hdr_block: Vec<u8> = Vec::new();
    let mut solve_streams: HashMap<u32, Vec<u8>> = HashMap::new();
    while let Some(f) = h2_read_frame(client_fd) {
        if f.ftype == 1 || f.ftype == 9 {
            // Forward HEADERS / CONTINUATION verbatim, while passively decoding :path
            if f.ftype == 1 {
                pending_hdr_stream = f.stream;
                pending_hdr_block.clear();
                pending_hdr_block.extend_from_slice(h2_strip_header_block(f.flags, &f.payload));
            } else if f.stream == pending_hdr_stream {
                pending_hdr_block.extend_from_slice(&f.payload);
            }
            if (f.flags & 0x04) != 0 && pending_hdr_stream != 0 {
                if let Ok(hdrs) = hpack.decode(&pending_hdr_block) {
                    for (k, v) in hdrs {
                        if k == ":path" {
                            if v == "/moby.buildkit.v1.Control/Solve" {
                                solve_streams.insert(pending_hdr_stream, Vec::new());
                            } else if v == "/moby.buildkit.v1.Control/Status" {
                                status_streams.lock().unwrap().insert(pending_hdr_stream, true);
                            }
                        }
                    }
                }
                pending_hdr_stream = 0;
                pending_hdr_block.clear();
            }
            if !h2_write_frame(bk_fd, &b_write_lock, f.ftype, f.flags, f.stream, &f.payload) { break; }
            continue;
        }
        if f.ftype == 0 && solve_streams.contains_key(&f.stream) {
            let buf = solve_streams.get_mut(&f.stream).unwrap();
            buf.extend_from_slice(&f.payload);
            if (f.flags & 1) != 0 {
                let data = solve_streams.remove(&f.stream).unwrap();
                let to_send = if data.len() >= 5 && data[0] == 0 {
                    let mlen = ((data[1] as usize) << 24) | ((data[2] as usize) << 16)
                        | ((data[3] as usize) << 8) | (data[4] as usize);
                    if data.len() >= 5 + mlen {
                        let (new_msg, rw_opt) = rewrite_solve_request(&data[5..(5 + mlen)], &reg);
                        if let Some(rw) = rw_opt {
                            rewrites.lock().unwrap().insert(f.stream, rw);
                        }
                        let mut out = grpc_frame(&new_msg);
                        if data.len() > 5 + mlen {
                            out.extend_from_slice(&data[(5 + mlen)..]);
                        }
                        out
                    } else {
                        data
                    }
                } else {
                    data
                };
                let mut off: usize = 0;
                while off < to_send.len() {
                    let take = if to_send.len() - off > 16384 { 16384 } else { to_send.len() - off };
                    let end_flag = if off + take == to_send.len() { 1 } else { 0 };
                    if !h2_write_frame(bk_fd, &b_write_lock, 0, end_flag, f.stream, &to_send[off..(off + take)]) {
                        break;
                    }
                    off += take;
                }
                if to_send.is_empty() {
                    let _ = h2_write_frame(bk_fd, &b_write_lock, 0, 1, f.stream, &[]);
                }
            }
            continue;
        }
        if !h2_write_frame(bk_fd, &b_write_lock, f.ftype, f.flags, f.stream, &f.payload) {
            break;
        }
    }
    util::no_more(bk_fd);
    let _ = s2c.join();
    util::close_fd(bk_fd);
    Ok(())
}

#[test]
fn hpack_and_solve_rewrite() {
    let mut dec = HpackDecoder::new();
    let enc = hpack_encode_literal(&vec![
        (":method".to_string(), "POST".to_string()),
        (":path".to_string(), "/moby.buildkit.v1.Control/Solve".to_string()),
    ]);
    let got = dec.decode(&enc).unwrap();
    assert_eq!(got.len(), 2);
    assert_eq!(got[1].1, "/moby.buildkit.v1.Control/Solve".to_string());

    // Verify Huffman decoding of "www.example.com" from RFC 7541 C.4.1
    let tree = build_huff_tree();
    let huff_bytes = vec![0xf1u8, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff];
    let decoded = huff_decode(&tree, &huff_bytes).unwrap();
    assert_eq!(String::from_utf8_lossy(&decoded).to_string(), "www.example.com".to_string());

    // Verify SolveRequest moby -> image exporter rewrite
    let reg: RegState = Arc::new(Mutex::new(RegInner {
        port: 43210,
        token: "tok123".to_string(),
        work: "/tmp".to_string(),
        jobs: HashMap::new(),
        want_platforms: Vec::new(),
        exported_layers: HashMap::new(),
    }));
    let mut req: Vec<u8> = Vec::new();
    pb_put_str(&mut req, 1, "ref1");
    pb_put_str(&mut req, 6, "dockerfile.v0");
    let mut exp: Vec<u8> = Vec::new();
    pb_put_str(&mut exp, 1, "moby");
    pb_put_map_entry(&mut exp, 2, "name", "docker.io/library/app:latest");
    pb_put_map_entry(&mut exp, 2, "unpack", "true");
    pb_put_bytes(&mut req, 13, &exp);
    let (rewritten, rw_opt) = rewrite_solve_request(&req, &reg);
    let rw = rw_opt.unwrap();
    assert_eq!(rw.orig_names, "docker.io/library/app:latest".to_string());
    assert!(rw.internal_ref.starts_with("10.0.2.2:43210/linack-load-tok123/"));
    assert!(String::from_utf8_lossy(&rewritten).contains("10.0.2.2:43210/linack-load-tok123/"));
}

#[test]
fn load_rejects_incomplete_indexes() {
    let dir = format!("{}/run/missing-{}", util::cache_dir(), util::random_id());
    let unknown = json!({"platform":{"os":"unknown"}});
    assert!(image_manifests(dir.as_str(), &json!({"manifests":[unknown]}), "").is_err());
    let child = json!({"digest":format!("sha256:{}", "a".repeat(64)),"platform":{"os":"linux","architecture":"amd64"}});
    assert!(image_manifests(dir.as_str(), &json!({"manifests":[child]}), "").is_err());
}
