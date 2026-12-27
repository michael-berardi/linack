// SPDX-License-Identifier: Apache-2.0
// Turns the tar archive of an image layer into a read-only squashfs file that the guest mounts.
// Nothing of an image is ever unpacked on the Mac: owners, modes, links and names that differ only in case stay exact, and
// a hostile archive cannot reach a file outside of its layer.

use std::collections::HashMap;
use std::io:: {
    Seek, SeekFrom
};
use std::os::fd::AsRawFd;
use std::process:: {
    Command, Stdio
};
use crate::util:: {
    append, partial, read_full, write_fd
};

const BLOCK: u64 = 131072;
const META: usize = 8192;
const NONE: u64 = 18446744073709551615;

const DIR: i64 = 1;
const FILE: i64 = 2;
const LINK: i64 = 3;
const BLOCK_DEVICE: i64 = 4;
const CHAR_DEVICE: i64 = 5;
const FIFO: i64 = 6;

struct Node {
    path: String,
    kind: i64,
    mode: i64,
    uid: i64,
    gid: i64,
    mtime: i64,
    size: u64,
    at: u64,
    target: String,
    device: i64,
    links: i64,
    number: i64,
    place: i64,
    attributes: Vec<(String, Vec<u8>)>,
    made: bool,
    whiteout: bool,
}

fn blank(path: &str, kind: i64, mode: i64) -> Node {
    Node {
        path: path.to_string(), kind: kind, mode: mode, uid: 0, gid: 0, mtime: 0, size: 0, at: 0, target: String::new(), device: 0, links: 1, number: 0, place: -1, attributes: Vec::new(), made: false, whiteout: false
    }
}

pub struct Layer {
    out: std::fs::File,
    tmp: String,
    path: String,
    at: u64,
    nodes: Vec<Node>,
    names: HashMap<String, usize>,
    pub entries: i64,
    pub tar_bytes: u64,
}

fn p16(b: &mut Vec<u8>, v: i64) {
    b.push((v & 255) as u8);
    b.push(((v >> 8) & 255) as u8);
}

fn p32(b: &mut Vec<u8>, v: i64) {
    p16(b, v & 65535);
    p16(b, (v >> 16) & 65535);
}

fn p64(b: &mut Vec<u8>, v: u64) {
    p32(b, (v & 4294967295) as i64);
    p32(b, (v >> 32) as i64);
}

/// Where byte `at` of a table is, given that each 8 KiB of it follow a header of two bytes: block start and offset.
fn meta_place(at: usize) -> (i64, i64) {
    (((at / META) * (META + 2)) as i64, (at % META) as i64)
}

fn meta_blocks(b: &Vec<u8>) -> Vec<u8> {
    let mut out: Vec<u8> = Vec::with_capacity(b.len() + 2 * (b.len() / META + 1));
    let mut i: usize = 0;
    while i < b.len() {
        let end = if i + META < b.len() {
            i + META
        } else {
            b.len()
        };
        p16(&mut out, 32768 + (end - i) as i64);
        while i < end {
            out.push(b[i]);
            i += 1;
        }
    }
    out
}

fn parent_of(path: &str) -> String {
    match path.rsplit_once('/') {
        Some((a, _)) => a.to_string(), None => String::new()
    }
}

fn name_of(path: &str) -> String {
    match path.rsplit_once('/') {
        Some((_, b)) => b.to_string(), None => path.to_string()
    }
}

/// The path without `.`, empty parts and a leading `/`. A `..` is refused.
pub fn clean_path(raw: &str) -> Result<String, String> {
    let mut parts: Vec<String> = Vec::new();
    for p in raw.split('/') {
        if p.is_empty() || p == "." {
            continue;
        }
        if p == ".." {
            return Err(format!("the archive names a file outside of its layer: {}", raw));
        }
        parts.push(p.to_string());
    }
    Ok(parts.join("/"))
}

impl Layer {
    pub fn create(path: &str) -> Result<Layer, String> {
        let tmp = partial(path);
        let mut out = match std::fs::File::create(tmp.as_str()) {
            Ok(f) => f, Err(e) => {
                return Err(format!("cannot create {}: {}", tmp, e));
            }
        };
        let zero: Vec<u8> = vec![0u8; 96];
        if !write_fd(out.as_raw_fd() as i64, &zero) {
            return Err(format!("cannot write {}", tmp));
        }
        let mut names: HashMap<String, usize> = HashMap::new();
        names.insert(String::new(), 0);
        Ok(Layer {
            out: out, tmp: tmp, path: path.to_string(), at: 96, nodes: vec![blank("", DIR, 0o755)], names: names, entries: 0, tar_bytes: 0
        })
    }

    fn put(&mut self, b: &Vec<u8>) -> Result<(), String> {
        if !write_fd(self.out.as_raw_fd() as i64, b) {
            return Err("cannot write the layer; is the disk full?".to_string());
        }
        self.at += b.len() as u64;
        Ok(())
    }

    fn drop_tree(&mut self, path: &str) {
        let below = format!("{}/", path);
        let gone: Vec<String> = self.names.keys().filter(|k| k.starts_with(below.as_str())).map(|k| k.clone()).collect::<Vec<String>>();
        for k in &gone {
            if let Some(i) = self.names.remove(k) {
                if self.nodes[i].links > 0 {
                    self.nodes[i].links -= 1;
                }
            }
        }
        if let Some(i) = self.names.remove(path) {
            if self.nodes[i].links > 0 {
                self.nodes[i].links -= 1;
            }
        }
    }

    fn parents(&mut self, path: &str) -> Result<(), String> {
        let up = parent_of(path);
        if let Some(i) = self.names.get(&up) {
            if self.nodes[*i].kind == DIR {
                return Ok(());
            }
        }
        if self.names.contains_key(&up) {
            self.drop_tree(up.as_str());
        }
        self.parents(up.as_str())?;
        let mut n = blank(up.as_str(), DIR, 0o755);
        n.made = true;
        self.names.insert(up, self.nodes.len());
        self.nodes.push(n);
        Ok(())
    }

    /// Adds an entry; a later one with the same path wins, but a folder that is there already keeps its content.
    fn add(&mut self, node: Node) -> Result<(), String> {
        self.entries += 1;
        let path = node.path.clone();
        if path.is_empty() {
            let mut n = node;
            n.links = 1;
            self.nodes[0] = n;
            return Ok(());
        }
        self.parents(path.as_str())?;
        let mut node = node;
        let old: i64 = match self.names.get(&path) {
            Some(i) => *i as i64, None => -1
        };
        if old >= 0 {
            let i = old as usize;
            let hides = self.nodes[i].whiteout || self.nodes[i].attributes.iter().any(|a| a.0 == "trusted.overlay.opaque");
            if node.whiteout {
                // Hides what lower layers have, not what this one brings.
                if self.nodes[i].kind == DIR && !hides {
                    self.nodes[i].attributes.push(("trusted.overlay.opaque".to_string(), vec![121u8]));
                }
                return Ok(());
            }
            if node.kind == DIR && hides && !node.attributes.iter().any(|a| a.0 == "trusted.overlay.opaque") {
                node.attributes.push(("trusted.overlay.opaque".to_string(), vec![121u8]));
            }
            if node.kind == DIR && self.nodes[i].kind == DIR {
                self.nodes[i] = node;
                return Ok(());
            }
            self.drop_tree(path.as_str());
        }
        self.names.insert(path, self.nodes.len());
        self.nodes.push(node);
        Ok(())
    }

    pub fn add_dir(&mut self, path: &str, mode: i64, mtime: i64) -> Result<(), String> {
        let mut n = blank(path, DIR, mode);
        n.mtime = mtime;
        self.add(n)
    }

    pub fn add_link(&mut self, path: &str, target: &str, mtime: i64) -> Result<(), String> {
        let mut n = blank(path, LINK, 0o777);
        n.target = target.to_string();
        n.mtime = mtime;
        self.add(n)
    }

    /// Adds a file whose `size` bytes come next from `fd`.
    pub fn add_file(&mut self, path: &str, fd: i64, size: u64, mode: i64, mtime: i64) -> Result<(), String> {
        let mut n = blank(path, FILE, mode);
        n.mtime = mtime;
        self.take_data(&mut n, fd, size)?;
        self.add(n)
    }

    fn take_data(&mut self, n: &mut Node, fd: i64, size: u64) -> Result<(), String> {
        n.size = size;
        n.at = self.at;
        let mut left = size;
        let mut b: Vec<u8> = Vec::new();
        while left > 0 {
            let want = if left > BLOCK {
                BLOCK
            } else {
                left
            };
            if read_full(fd, &mut b, want as i64) != want as i64 {
                return Err(format!("the data of {} ended early", n.path));
            }
            self.put(&b)?;
            left -= want;
        }
        Ok(())
    }

    /// Reads a tar archive to its end.
    pub fn add_tar(&mut self, fd: i64) -> Result<(), String> {
        let mut h: Vec<u8> = Vec::new();
        let mut waste: Vec<u8> = Vec::new();
        let mut long_name = String::new();
        let mut long_link = String::new();
        let mut global_pax: Vec<(String, Vec<u8>)> = Vec::new();
        let mut pax: Vec<(String, Vec<u8>)> = Vec::new();
        loop {
            let got = read_full(fd, &mut h, 512);
            if got == 0 {
                return Ok(());
            }
            if got != 512 {
                return Err("the archive ended early".to_string());
            }
            self.tar_bytes += 512;
            if h.iter().all(|b| *b == 0) {
                continue;
            }
            check_sum(&h)?;
            let mut size = number(&h, 124, 12) as u64;
            let kind = h[156];
            if kind == b'x' || kind == b'g' || kind == b'L' || kind == b'K' {
                if size > 16777216 {
                    return Err("a header of the archive is too large".to_string());
                }
                let mut b: Vec<u8> = Vec::new();
                let padded = (size + 511) / 512 * 512;
                if read_full(fd, &mut b, padded as i64) as u64 != padded {
                    return Err("the archive ended early".to_string());
                }
                self.tar_bytes += padded;
                if kind == b'x' {
                    pax = pax_records(&b, size as usize)?;
                }
                if kind == b'g' {
                    for (gk, gv) in pax_records(&b, size as usize)? {
                        global_pax.retain(|x| x.0 != gk);
                        if !gv.is_empty() {
                            global_pax.push((gk, gv));
                        }
                    }
                }
                if kind == b'L' {
                    long_name = text(&b, 0, size as usize);
                }
                if kind == b'K' {
                    long_link = text(&b, 0, size as usize);
                }
                continue;
            }
            let mut name = text(&h, 0, 100);
            let prefix = if text(&h, 257, 6) == "ustar" {
                text(&h, 345, 155)
            } else {
                String::new()
            };
            if !prefix.is_empty() {
                name = format!("{}/{}", prefix, name);
            }
            if !long_name.is_empty() {
                name = long_name;
            }
            let mut target = text(&h, 157, 100);
            if !long_link.is_empty() {
                target = long_link;
            }
            long_name = String::new();
            long_link = String::new();
            let mut n = blank("", FILE, number(&h, 100, 8) & 4095);
            n.uid = number(&h, 108, 8);
            n.gid = number(&h, 116, 8);
            n.mtime = number(&h, 136, 12);
            let mut combined: Vec<(String, Vec<u8>)> = global_pax.clone();
            for kv in &pax {
                combined.push(kv.clone());
            }
            for (k, v) in &combined {
                if k == "path" {
                    name = String::from_utf8_lossy(v).to_string();
                }
                else if k == "linkpath" {
                    target = String::from_utf8_lossy(v).to_string();
                }
                else if k == "size" {
                    size = whole(v)? as u64;
                }
                else if k == "uid" {
                    n.uid = whole(v)?;
                }
                else if k == "gid" {
                    n.gid = whole(v)?;
                }
                else if k == "mtime" {
                    n.mtime = whole(v)?;
                }
                else if k.starts_with("SCHILY.xattr.") {
                    let key = k["SCHILY.xattr.".len()..].to_string();
                    if key.starts_with("user.") || key.starts_with("security.") || (key.starts_with("trusted.") && !key.starts_with("trusted.overlay.")) {
                        n.attributes.retain(|a| a.0 != key);
                        n.attributes.push((key, v.clone()));
                    }
                }
                else if k.starts_with("GNU.sparse.") {
                    return Err(format!("sparse files in an archive are not supported: {}", name));
                }
            }
            pax = Vec::new();
            n.path = clean_path(name.as_str())?;
            let data = kind == 0 || kind == b'0' || kind == b'7';
            let is_dir = kind == b'5' || (kind == 0 && name.ends_with("/"));
            let base = name_of(n.path.as_str());
            if base.starts_with(".wh.") && data {
                skip(fd, size, &mut waste)?;
                self.tar_bytes += (size + 511) / 512 * 512;
                self.white_out(n.path.as_str(), base.as_str(), n.mtime)?;
                continue;
            }
            if is_dir {
                n.kind = DIR;
                skip(fd, size, &mut waste)?;
                self.tar_bytes += (size + 511) / 512 * 512;
            }
            else if data {
                self.take_data(&mut n, fd, size)?;
                self.tar_bytes += (size + 511) / 512 * 512;
                if size % 512 != 0 {
                    let pad = (512 - size % 512) as i64;
                    if read_full(fd, &mut waste, pad) != pad {
                        return Err("the archive ended early".to_string());
                    }
                }
            }
            else if kind == b'1' {
                skip(fd, size, &mut waste)?;
                self.tar_bytes += (size + 511) / 512 * 512;
                let to = clean_path(target.as_str())?;
                let Some(found) = self.names.get(&to) else {
                    return Err(format!("{} is a hard link to {}, which is not in the layer", n.path, to));
                };
                let i = *found;
                if n.path == to {
                    continue;
                }
                if self.nodes[i].kind == DIR {
                    return Err(format!("{} is a hard link to a folder", n.path));
                }
                self.parents(n.path.as_str())?;
                if self.names.contains_key(&n.path) {
                    self.drop_tree(n.path.as_str());
                }
                self.nodes[i].links += 1;
                self.names.insert(n.path.clone(), i);
                self.entries += 1;
                continue;
            }
            else if kind == b'2' {
                n.kind = LINK;
                n.target = target;
                n.mode = 0o777;
            }
            else if kind == b'3' || kind == b'4' {
                n.kind = if kind == b'3' {
                    CHAR_DEVICE
                } else {
                    BLOCK_DEVICE
                };
                let major = number(&h, 329, 8);
                let minor = number(&h, 337, 8);
                n.device = (minor & 255) | (major << 8) | ((minor & 1048320) << 12);
            }
            else if kind == b'6' {
                n.kind = FIFO;
            }
            else {
                return Err(format!("the archive has an entry of the unknown kind {} at {}", kind, name));
            }
            self.add(n)?;
        }
    }

    fn white_out(&mut self, path: &str, base: &str, mtime: i64) -> Result<(), String> {
        let up = parent_of(path);
        if base == ".wh..wh..opq" {
            self.parents(path)?;
            self.entries += 1;
            let Some(found) = self.names.get(&up) else {
                return Ok(());
            };
            let i = *found;
            if !self.nodes[i].attributes.iter().any(|a| a.0 == "trusted.overlay.opaque") {
                self.nodes[i].attributes.push(("trusted.overlay.opaque".to_string(), vec![121u8]));
            }
            return Ok(());
        }
        if base.starts_with(".wh..wh.") {
            return Ok(());
        }
        let hidden = base[4..].to_string();
        if hidden.is_empty() || hidden == "." || hidden == ".." {
            return Err(format!("the archive has a bad whiteout: {}", path));
        }
        let mut n = blank(if up.is_empty() {
            hidden
        } else {
            format!("{}/{}", up, hidden)
        }.as_str(), CHAR_DEVICE, 0);
        n.mtime = mtime;
        n.whiteout = true;
        self.add(n)
    }

    /// Writes the tables and gives the file its name.
    pub fn finish(mut self) -> Result<(), String> {
        let done = self.write_tables();
        if let Err(e) = done {
            self.abandon();
            return Err(e);
        }
        match std::fs::rename(self.tmp.as_str(), self.path.as_str()) {
            Ok(_) => Ok(()),
            Err(e) => {
                self.abandon();
                Err(format!("cannot name {}: {}", self.path, e))
            }
        }
    }

    pub fn abandon(&self) {
        let _ = std::fs::remove_file(self.tmp.as_str());
    }

    fn write_tables(&mut self) -> Result<(), String> {
        // Folders and what they hold: (name, node), in the order of their bytes.
        let mut paths: Vec<String> = self.names.keys().map(|k| k.clone()).collect::<Vec<String>>();
        paths.sort();
        let mut holds: HashMap<usize, Vec<(String, usize)>> = HashMap::new();
        let mut order: Vec<usize> = Vec::new();
        let mut count: i64 = 0;
        for p in &paths {
            let i = *self.names.get(p).unwrap();
            if self.nodes[i].number == 0 {
                count += 1;
                self.nodes[i].number = count;
                order.push(i);
            }
            if !p.is_empty() {
                let up = *self.names.get(&parent_of(p.as_str())).unwrap();
                holds.entry(up).or_insert(Vec::new()).push((name_of(p.as_str()), i));
            }
        }
        let mut ids: Vec<i64> = Vec::new();
        let mut inodes: Vec<u8> = Vec::new();
        let mut listing: Vec<u8> = Vec::new();
        let mut pairs: Vec<u8> = Vec::new();
        let mut sets: Vec<u8> = Vec::new();
        let mut nsets: i64 = 0;
        // A folder lists where its content is, so that is written first: all files (a hard link may be in any folder), then the
        // folders backwards, because sorted paths have each folder before what is in it.
        let mut turn: Vec<usize> = order.iter().filter(|i| self.nodes[**i].kind != DIR).map(|i| *i).collect::<Vec<usize>>();
        let mut k = order.len();
        while k > 0 {
            k -= 1;
            if self.nodes[order[k]].kind == DIR {
                turn.push(order[k]);
            }
        }
        for i in turn {
            let kind = self.nodes[i].kind;
            let mut set: i64 = 4294967295;
            if !self.nodes[i].attributes.is_empty() {
                let (block, off) = meta_place(pairs.len());
                let before = pairs.len();
                for a in &self.nodes[i].attributes {
                    let (class, key) = if a.0.starts_with("user.") {
                        (0, a.0[5..].to_string())
                    } else if a.0.starts_with("trusted.") {
                        (1, a.0[8..].to_string())
                    } else {
                        (2, a.0[9..].to_string())
                    };
                    p16(&mut pairs, class);
                    p16(&mut pairs, key.len() as i64);
                    append(&mut pairs, &key.into_bytes());
                    p32(&mut pairs, a.1.len() as i64);
                    append(&mut pairs, &a.1);
                }
                p64(&mut sets, ((block << 16) | off) as u64);
                p32(&mut sets, self.nodes[i].attributes.len() as i64);
                p32(&mut sets, (pairs.len() - before) as i64);
                set = nsets;
                nsets += 1;
            }
            let mut dir_block: i64 = 0;
            let mut dir_off: i64 = 0;
            let mut dir_size: i64 = 3;
            let mut dir_links: i64 = 2;
            if kind == DIR && holds.contains_key(&i) {
                let mut list = holds.get(&i).unwrap().clone();
                list.sort_by(|a, b| a.0.cmp(&b.0));
                let start = listing.len();
                let (b, o) = meta_place(start);
                dir_block = b;
                dir_off = o;
                let mut j: usize = 0;
                while j < list.len() {
                    let (block, _) = meta_place(self.nodes[list[j].1].place as usize);
                    let base = self.nodes[list[j].1].number;
                    let mut e = j;
                    while e < list.len() && e - j < 256 {
                        let c = list[e].1;
                        let (cb, _) = meta_place(self.nodes[c].place as usize);
                        let diff = self.nodes[c].number - base;
                        if cb != block || diff > 32767 || diff < -32768 {
                            break;
                        }
                        e += 1;
                    }
                    p32(&mut listing, (e - j) as i64 - 1);
                    p32(&mut listing, block);
                    p32(&mut listing, base);
                    while j < e {
                        let c = list[j].1;
                        let (_, off) = meta_place(self.nodes[c].place as usize);
                        if self.nodes[c].kind == DIR {
                            dir_links += 1;
                        }
                        if list[j].0.len() > 255 {
                            return Err(format!("the name is too long: {}", list[j].0));
                        }
                        p16(&mut listing, off);
                        p16(&mut listing, (self.nodes[c].number - base) & 65535);
                        p16(&mut listing, self.nodes[c].kind);
                        p16(&mut listing, list[j].0.len() as i64 - 1);
                        append(&mut listing, &list[j].0.clone().into_bytes());
                        j += 1;
                    }
                }
                dir_size = (listing.len() - start) as i64 + 3;
            }
            let uid = id_index(&mut ids, self.nodes[i].uid);
            let gid = id_index(&mut ids, self.nodes[i].gid);
            self.nodes[i].place = inodes.len() as i64;
            let n = &self.nodes[i];
            p16(&mut inodes, kind + 7);
            p16(&mut inodes, n.mode);
            p16(&mut inodes, uid);
            p16(&mut inodes, gid);
            p32(&mut inodes, if n.mtime < 0 {
                0
            } else {
                n.mtime & 4294967295
            });
            p32(&mut inodes, n.number);
            if kind == DIR {
                let up = if n.path.is_empty() {
                    count + 1
                } else {
                    self.nodes[*self.names.get(&parent_of(n.path.as_str())).unwrap()].number
                };
                p32(&mut inodes, dir_links);
                p32(&mut inodes, dir_size);
                p32(&mut inodes, dir_block);
                p32(&mut inodes, up);
                p16(&mut inodes, 0);
                p16(&mut inodes, dir_off);
                p32(&mut inodes, set);
            } else if kind == FILE {
                p64(&mut inodes, n.at);
                p64(&mut inodes, n.size);
                p64(&mut inodes, 0);
                p32(&mut inodes, n.links);
                p32(&mut inodes, 4294967295);
                p32(&mut inodes, 0);
                p32(&mut inodes, set);
                let mut left = n.size;
                while left > 0 {
                    let b = if left > BLOCK {
                        BLOCK
                    } else {
                        left
                    };
                    p32(&mut inodes, b as i64 + 16777216);
                    left -= b;
                }
            } else {
                p32(&mut inodes, n.links);
                if kind == LINK {
                    let t = n.target.clone().into_bytes();
                    p32(&mut inodes, t.len() as i64);
                    append(&mut inodes, &t);
                }
                if kind == BLOCK_DEVICE || kind == CHAR_DEVICE {
                    p32(&mut inodes, n.device);
                }
                p32(&mut inodes, set);
            }
        }
        let (root_block, root_off) = meta_place(self.nodes[0].place as usize);
        let inode_table = self.at;
        self.put(&meta_blocks(&inodes))?;
        let dir_table = self.at;
        self.put(&meta_blocks(&listing))?;
        let mut id_bytes: Vec<u8> = Vec::new();
        for id in &ids {
            p32(&mut id_bytes, *id);
        }
        let id_table = self.table(&id_bytes)?;
        let mut set_table = NONE;
        if nsets > 0 {
            let first = self.at;
            self.put(&meta_blocks(&pairs))?;
            let base = self.at;
            let blocks = meta_blocks(&sets);
            self.put(&blocks)?;
            set_table = self.at;
            let mut t: Vec<u8> = Vec::new();
            p64(&mut t, first);
            p32(&mut t, nsets);
            p32(&mut t, 0);
            let mut at: usize = 0;
            while at < blocks.len() {
                p64(&mut t, base + at as u64);
                at += META + 2;
            }
            self.put(&t)?;
        }
        let end = self.at;
        if end % 4096 != 0 {
            let pad: Vec<u8> = vec![0u8; (4096 - end % 4096) as usize];
            self.put(&pad)?;
        }
        let mut s: Vec<u8> = Vec::new();
        p32(&mut s, 1936814952);
        p32(&mut s, count);
        p32(&mut s, 0);
        p32(&mut s, BLOCK as i64);
        p32(&mut s, 0);
        p16(&mut s, 1);
        p16(&mut s, 17);
        p16(&mut s, 1 + 2 + 8 + 16 + 256 + 2048);
        p16(&mut s, ids.len() as i64);
        p16(&mut s, 4);
        p16(&mut s, 0);
        p64(&mut s, ((root_block << 16) | root_off) as u64);
        p64(&mut s, end);
        p64(&mut s, id_table);
        p64(&mut s, set_table);
        p64(&mut s, inode_table);
        p64(&mut s, dir_table);
        p64(&mut s, NONE);
        p64(&mut s, NONE);
        if let Err(e) = self.out.seek(SeekFrom::Start(0)) {
            return Err(format!("cannot write the layer: {}", e));
        }
        self.put(&s)
    }

    /// Blocks of a table and the list of where they are; returns where the list is.
    fn table(&mut self, b: &Vec<u8>) -> Result<u64, String> {
        let base = self.at;
        let blocks = meta_blocks(b);
        self.put(&blocks)?;
        let list = self.at;
        let mut t: Vec<u8> = Vec::new();
        let mut at: usize = 0;
        while at < blocks.len() {
            p64(&mut t, base + at as u64);
            at += META + 2;
        }
        self.put(&t)?;
        Ok(list)
    }
}

fn id_index(ids: &mut Vec<i64>, id: i64) -> i64 {
    let mut i: usize = 0;
    while i < ids.len() {
        if ids[i] == id {
            return i as i64;
        } i += 1;
    }
    ids.push(id);
    ids.len() as i64 - 1
}

fn text(b: &Vec<u8>, at: usize, max: usize) -> String {
    let mut out: Vec<u8> = Vec::new();
    let mut i = at;
    while i < at + max && i < b.len() && b[i] != 0 {
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).to_string()
}

/// A number of a tar header: octal digits, or binary when the first bit is set.
fn number(b: &Vec<u8>, at: usize, len: usize) -> i64 {
    let mut v: i64 = 0;
    if b[at] >= 128 {
        if b[at] == 255 {
            return 0;
        }
        let mut i = at + 1;
        while i < at + len {
            if v > 36028797018963967 {
                return 0;
            } v = v * 256 + b[i] as i64;
            i += 1;
        }
        return v;
    }
    let mut i = at;
    while i < at + len && b[i] == 32 {
        i += 1;
    }
    while i < at + len && b[i] >= 48 && b[i] <= 55 {
        v = v * 8 + (b[i] - 48) as i64;
        i += 1;
    }
    v
}

fn check_sum(h: &Vec<u8>) -> Result<(), String> {
    let mut sum: i64 = 0;
    let mut i: usize = 0;
    while i < 512 {
        sum += if i >= 148 && i < 156 {
            32
        } else {
            h[i] as i64
        };
        i += 1;
    }
    if sum == number(h, 148, 8) {
        Ok(())
    } else {
        Err("the archive is damaged or not a tar archive".to_string())
    }
}

fn whole(v: &Vec<u8>) -> Result<i64, String> {
    let t = String::from_utf8_lossy(v).to_string();
    let first = t.split('.').next().unwrap_or(String::new());
    match first.parse::<i64>() {
        Ok(n) => Ok(n), Err(_) => Err(format!("the archive has a bad number: {}", t))
    }
}

fn pax_records(b: &Vec<u8>, size: usize) -> Result<Vec<(String, Vec<u8>)>, String> {
    let mut out: Vec<(String, Vec<u8>)> = Vec::new();
    let mut at: usize = 0;
    while at < size && b[at] != 0 {
        let mut len: usize = 0;
        let mut i = at;
        while i < size && b[i] >= 48 && b[i] <= 57 {
            len = len * 10 + (b[i] - 48) as usize;
            if len > size {
                break;
            } i += 1;
        }
        if len == 0 || at + len > size || i >= size || b[i] != 32 {
            return Err("the archive has a bad extended header".to_string());
        }
        let end = at + len - 1;
        i += 1;
        let mut key: Vec<u8> = Vec::new();
        while i < end && b[i] != 61 {
            key.push(b[i]);
            i += 1;
        }
        i += 1;
        let mut value: Vec<u8> = Vec::new();
        while i < end {
            value.push(b[i]);
            i += 1;
        }
        out.push((String::from_utf8_lossy(&key).to_string(), value));
        at += len;
    }
    Ok(out)
}

fn skip(fd: i64, size: u64, waste: &mut Vec<u8>) -> Result<(), String> {
    let mut left = (size + 511) / 512 * 512;
    while left > 0 {
        let k = if left > 65536 {
            65536
        } else {
            left
        };
        if read_full(fd, waste, k as i64) != k as i64 {
            return Err("the archive ended early".to_string());
        }
        left -= k;
    }
    Ok(())
}

/// Makes `target` from a tar archive that is plain, gzip or zstd. Returns the number of its entries.
pub fn convert(archive: &str, target: &str) -> Result<i64, String> {
    let file = match std::fs::File::open(archive) {
        Ok(f) => f, Err(e) => {
            return Err(format!("cannot open {}: {}", archive, e));
        }
    };
    let mut magic: Vec<u8> = vec![0u8; 4];
    let _ = file.read_at(&mut magic, 0);
    let tool = if magic[0] == 31 && magic[1] == 139 {
        "gzip"
    } else if magic[0] == 40 && magic[1] == 181 && magic[2] == 47 && magic[3] == 253 {
        "zstd"
    } else {
        ""
    };
    let mut layer = Layer::create(target)?;
    if tool.is_empty() {
        if let Err(e) = layer.add_tar(file.as_raw_fd() as i64) {
            layer.abandon();
            return Err(e);
        }
    } else {
        let mut child = match Command::new(tool).arg("-dc").stdin(Stdio::from(file)).stdout(Stdio::piped()).spawn() {
            Ok(c) => c,
            Err(e) => {
                layer.abandon();
                return Err(format!("this layer is packed with {}, which could not be started: {}", tool, e));
            }
        };
        let out = child.stdout.take().unwrap();
        let read = layer.add_tar(out.as_raw_fd() as i64);
        drop(out);
        let ended = child.wait();
        if let Err(e) = read {
            layer.abandon();
            return Err(e);
        }
        let fine = match ended {
            Ok(s) => s.success(), Err(_) => false
        };
        if !fine {
            layer.abandon();
            return Err(format!("{} could not unpack the layer", tool));
        }
    }
    let entries = layer.entries;
    layer.finish()?;
    Ok(entries)
}

#[test]
fn paths_stay_inside() {
    assert_eq!(clean_path("./usr//bin/").unwrap(), "usr/bin".to_string());
    assert_eq!(clean_path("/etc/passwd").unwrap(), "etc/passwd".to_string());
    assert!(clean_path("a/../../etc").is_err());
}

#[test]
fn meta_blocks_have_headers() {
    let b: Vec<u8> = vec![7u8; 8200];
    let m = meta_blocks(&b);
    assert_eq!(m.len(), 8204);
    assert_eq!(m[0], 0);
    assert_eq!(m[1], 160);
    assert_eq!(m[8194], 8);
    assert_eq!(m[8195], 128);
    assert_eq!(meta_place(8193), (8194, 1));
}

#[test]
fn tar_numbers_and_records() {
    let mut h: Vec<u8> = "0000644\0".to_string().into_bytes();
    assert_eq!(number(&h, 0, 8), 420);
    h = vec![128u8, 0, 0, 1, 0];
    assert_eq!(number(&h, 0, 5), 256);
    let r = "12 path=a/b\n10 uid=70\n".to_string().into_bytes();
    let v = pax_records(&r, r.len()).unwrap();
    assert_eq!(v.len(), 2);
    assert_eq!(v[1].0, "uid".to_string());
    assert!(pax_records(&"99 path=a\n".to_string().into_bytes(), 10).is_err());
}

#[test]
fn hardlink_nlink_and_opaque_dedup() {
    let dir = format!("{}/linack-layer-test-{}", std::env::temp_dir().display(), crate::util::random_id());
    std::fs::create_dir_all(dir.as_str()).unwrap();
    let out = format!("{}/out.sqfs", dir);
    let mut l = Layer::create(out.as_str()).unwrap();
    l.add_dir("d", 0o755, 0).unwrap();
    l.white_out("d/.wh..wh..opq", ".wh..wh..opq", 0).unwrap();
    let mut d2 = blank("d", DIR, 0o755);
    d2.attributes.push(("trusted.overlay.opaque".to_string(), vec![121u8]));
    l.add(d2).unwrap();
    let di = *l.names.get("d").unwrap();
    let opq_count = l.nodes[di].attributes.iter().filter(|a| a.0 == "trusted.overlay.opaque").count();
    assert_eq!(opq_count, 1);
    let mut f = blank("d/a", FILE, 0o644);
    l.add(f).unwrap();
    let fi = *l.names.get("d/a").unwrap();
    l.nodes[fi].links += 1;
    l.names.insert("d/b".to_string(), fi);
    assert_eq!(l.nodes[fi].links, 2);
    l.drop_tree("d/b");
    assert_eq!(l.nodes[fi].links, 1);
    l.abandon();
    let _ = std::fs::remove_dir_all(std::path::Path::new(dir.as_str()));
}
