// SPDX-License-Identifier: Apache-2.0
// What the microVM starts from: Alpine's kernel, its module disk and a small first file system with the guest agent.
// The files belong to one fixed Alpine release, are fetched once over HTTPS and must have the SHA-256 written here.

use std::os::fd::AsRawFd;
use std::sync::atomic::{AtomicBool,Ordering};
use std::process:: {
    Command, Stdio
};
use crate::util:: {
    agent, agent_sha256, append, boot_dir, curl_headers_config, exists, make_dir, partial, size_of, write_fd, write_file
};

const BASE: &str = "https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64";
const KERNEL: &str = "6.12.115-0-virt";

struct Asset {
    name: &'static str, from: &'static str, sum: &'static str
}

fn assets() -> Vec<Asset> {
    vec![
    Asset {
        name: "vmlinuz-virt", from: "netboot-3.21.10/vmlinuz-virt", sum: "9e24e2ae4db247fe7f05034b7b2d351a0c8b1e5cb0f174e58789476493fd0b97"
    },
    Asset {
        name: "initramfs-virt", from: "netboot-3.21.10/initramfs-virt", sum: "a42207383e03b28cc32e7856932885c66276c3d4caf633637a03ca1086f16344"
    },
    Asset {
        name: "modloop-virt", from: "netboot-3.21.10/modloop-virt", sum: "c04ebc74a296fc6b01472c1b0687fcf950b2d01963276a98709a671b62d16a27"
    },
    Asset {
        name: "alpine-minirootfs-3.21.10-aarch64.tar.gz", from: "alpine-minirootfs-3.21.10-aarch64.tar.gz", sum: "fc957a820e80660eec7c1dde2b619385f153f1c04d0eb537449eb6b6c24ba107"
    },
    ]
}

/// Modules in the order in which they load: what is needed to reach the module disk, then what comes from it.
fn first_modules() -> Vec<&'static str> {
    vec!["net/core/failover", "drivers/net/net_failover", "drivers/net/virtio_net", "net/packet/af_packet", "drivers/block/virtio_blk", "drivers/block/loop", "fs/squashfs/squashfs", "fs/overlayfs/overlay", "fs/fuse/fuse", "fs/fuse/virtiofs", "drivers/char/hw_random/rng-core", "drivers/char/hw_random/virtio-rng", "drivers/virtio/virtio_balloon"]
}

fn second_modules() -> Vec<&'static str> {
    vec!["net/vmw_vsock/vsock", "net/vmw_vsock/vmw_vsock_virtio_transport_common", "net/vmw_vsock/vmw_vsock_virtio_transport", "fs/binfmt_misc", "lib/crc16", "fs/mbcache", "fs/jbd2/jbd2", "fs/ext4/ext4",
         "net/netfilter/x_tables", "net/ipv4/netfilter/ip_tables", "net/ipv4/netfilter/iptable_filter",
         "net/netfilter/xt_tcpudp", "net/netfilter/xt_NFQUEUE", "net/netfilter/xt_mark",
         "net/netfilter/nfnetlink", "net/netfilter/nfnetlink_queue",
         "net/ipv4/netfilter/nf_reject_ipv4", "net/ipv4/netfilter/ipt_REJECT"]
}

pub fn kernel() -> String {
    format!("{}/Image", boot_dir())
}

pub fn initrd() -> String {
    format!("{}/initramfs.cpio", boot_dir())
}

pub fn lean()->String {format!("{}/container.cpio",boot_dir())}

pub fn modules() -> String {
    format!("{}/modloop-virt", boot_dir())
}

fn stamp() -> String {
    let mut all = agent_sha256();
    for a in assets() {
        all.push_str(a.sum);
    }
    std::crypto::sha256::str(all.as_str())
}

pub fn ready() -> bool {
    std::fs::read_to_string(format!("{}/stamp", boot_dir())).unwrap_or(String::new()) == stamp() && exists(kernel().as_str()) && exists(initrd().as_str()) && exists(lean().as_str()) && exists(modules().as_str())
}

/// Fetches one file over HTTPS and refuses it when its SHA-256 is another one.
pub fn fetch(url: &str, headers: &Vec<String>, sum: &str, to: &str) -> Result<(), String> {
    fetch_with(url, headers, sum, to, false, "")
}

/// Fetches one file with optional HTTP loopback allowance and custom CA cert.
pub fn fetch_with(url: &str, headers: &Vec<String>, sum: &str, to: &str, allow_http: bool, cacert: &str) -> Result<(), String> {
    download(url,headers,sum,to,allow_http,cacert,&AtomicBool::new(false))
}

pub fn download(url:&str,headers:&Vec<String>,sum:&str,to:&str,allow_http:bool,cacert:&str,cancel:&AtomicBool)->Result<(),String> {
    let tmp = partial(to);
    let mut c = Command::new("curl");
    let protos = if allow_http { "=http,https" } else { "=https" };
    c.args(["-q", "--globoff", "--fail", "--silent", "--show-error", "--location", "--proto", protos, "--proto-redir", protos, "--tlsv1.2", "--retry", "3", "--connect-timeout", "20", "--speed-limit", "1000", "--speed-time", "60"]);
    if !cacert.is_empty() {
        c.args(["--cacert", cacert]);
    }
    if !headers.is_empty() {
        c.args(["-K", "-"]);
    }
    c.arg("--output").arg(tmp.as_str()).arg("--").arg(url);
    c.stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::piped());
    let mut child=c.spawn().map_err(|e|format!("cannot run curl: {}",e))?;
    if let Some(sin)=child.stdin.take() {
        if !headers.is_empty() {write_fd(sin.as_raw_fd() as i64,&curl_headers_config(headers));}
    }
    // Only the worker which spawned this child may cancel and reap it.
    loop {
        if cancel.load(Ordering::SeqCst) {
            let _=child.kill();let _=child.wait();let _=std::fs::remove_file(tmp.as_str());
            return Err("download cancelled".to_string());
        }
        match child.try_wait() {
            Ok(Some(_))=>break,
            Ok(None)=>std::time::sleep_ms(10),
            Err(e)=>{let _=child.kill();let _=child.wait();let _=std::fs::remove_file(tmp.as_str());return Err(e.to_string());}
        }
    }
    let out=child.wait_with_output();
    let result = match out {
        Ok(o) => if o.status.success() {
            Ok(())
        } else {
            Err(format!("cannot download {}: {}", url, String::from_utf8_lossy(&o.stderr).to_string().trim()))
        },
        Err(e) => Err(format!("cannot run curl: {}", e)),
    };
    let checked = result.and_then(|_| std::crypto::sha256::file(tmp.as_str())).and_then(|got| if got == sum {
        Ok(())
    } else {
        Err(format!("{} has the wrong checksum: expected {}, got {}", url, sum, got))
    });
    if let Err(e) = checked {
        let _ = std::fs::remove_file(tmp.as_str());
        return Err(e);
    }
    match std::fs::rename(tmp.as_str(), to) {
        Ok(_) => Ok(()), Err(e) => {
            let _ = std::fs::remove_file(tmp.as_str());
            Err(format!("cannot write {}: {}", to, e))
        }
    }
}

fn le32(b: &Vec<u8>, at: usize) -> usize {
    b[at] as usize + b[at + 1] as usize * 256 + b[at + 2] as usize * 65536 + b[at + 3] as usize * 16777216
}

/// The plain kernel that the Virtualization framework starts, out of Alpine's self-unpacking one.
fn unpack_kernel(from: &str, to: &str) -> Result<(), String> {
    let data = match std::fs::read(from) {
        Ok(b) => b, Err(e) => {
            return Err(format!("cannot read {}: {}", from, e));
        }
    };
    if data.len() < 64 {
        return Err("the kernel file is too short".to_string());
    }
    let mut start: usize = 0;
    let mut size = data.len();
    if data[0] == 77 && data[1] == 90 && data[4] == 122 && data[5] == 105 && data[6] == 109 && data[7] == 103 {
        start = le32(&data, 8);
        size = le32(&data, 12);
        if start + size > data.len() || start < 64 {
            return Err("the kernel file is damaged".to_string());
        }
    }
    let packed = partial(to);
    let tmp = partial(to);
    let part = data[start..(start + size)].to_vec();
    if let Err(e) = std::fs::write(packed.as_str(), &part) {
        return Err(format!("cannot write {}: {}", packed, e));
    }
    let result = run_to(Command::new("gzip").arg("-dc").arg(packed.as_str()), tmp.as_str());
    let _ = std::fs::remove_file(packed.as_str());
    if let Err(e) = result {
        let _ = std::fs::remove_file(tmp.as_str());
        return Err(e);
    }
    match std::fs::rename(tmp.as_str(), to) {
        Ok(_) => Ok(()), Err(e) => {
            let _ = std::fs::remove_file(tmp.as_str());
            Err(format!("cannot write {}: {}", to, e))
        }
    }
}

fn run_to(c: &mut Command, out: &str) -> Result<(), String> {
    let f = match std::fs::File::create(out) {
        Ok(f) => f, Err(e) => {
            return Err(format!("cannot create {}: {}", out, e));
        }
    };
    match c.stdout(Stdio::from(f)).status() {
        Ok(s) => if s.success() {
            Ok(())
        } else {
            Err(format!("a tool of the system could not write {}", out))
        },
        Err(e) => Err(format!("cannot run a tool of the system: {}", e)),
    }
}

fn cpio(out: &mut Vec<u8>, name: &str, mode: i64, data: &Vec<u8>) {
    let head = format!("070701{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{:08x}{}\0", 0, mode, 0, 0, 1, 0, data.len(), 0, 0, 0, 0, name.len() + 1, 0, name);
    append(out, &head.into_bytes());
    while out.len() % 4 != 0 {
        out.push(0u8);
    }
    append(out, data);
    while out.len() % 4 != 0 {
        out.push(0u8);
    }
}

fn module_file(m: &str) -> String {
    format!("lib/linack/{}.ko", m.rsplit_once('/').unwrap().1)
}

/// Alpine's small root file system, followed by a second archive with the agent as `/init` and its modules. The kernel unpacks both.
fn build_initrd(dir: &str, to: &str) -> Result<(), String> {
    let root = partial(to);
    let made = run_to(Command::new("tar").args(["--format", "newc", "-cf", "-"]).arg(format!("@{}/alpine-minirootfs-3.21.10-aarch64.tar.gz", dir)), root.as_str());
    let mut all = std::fs::read(root.as_str()).unwrap_or(Vec::new());
    let _ = std::fs::remove_file(root.as_str());
    made?;
    while all.len() % 512 != 0 {
        all.push(0u8);
    }
    let none: Vec<u8> = Vec::new();
    // Cold containers and builds need neither Alpine userspace nor its
    // shell. Keep those for explicit VM commands and interactive shells.
    let mut minimal=Vec::new();
    for d in ["dev","proc","sys","run","mnt","tmp","etc","lib"] {cpio(&mut minimal,d,0o40755,&none);}
    let common=all.len();
    let mut first = String::new();
    let mut net = String::new();
    let mut second = String::new();
    for d in ["lib/modules".to_string(), format!("lib/modules/{}", KERNEL), "lib/linack".to_string()] {
        cpio(&mut all, d.as_str(), 0o40755, &none);
    }
    for m in first_modules() {
        let name = format!("lib/modules/{}/kernel/{}.ko", KERNEL, m);
        let data = match Command::new("tar").arg("-xOf").arg(format!("{}/initramfs-virt", dir)).arg(name.as_str()).output() {
            Ok(o) => o.stdout, Err(e) => {
                return Err(format!("cannot run tar: {}", e));
            }
        };
        if data.is_empty() {
            return Err(format!("Alpine's boot files have no module {}", m));
        }
        cpio(&mut all, module_file(m).as_str(), 0o100644, &data);
        if m.starts_with("net/") || m.starts_with("drivers/net/") {
            net.push_str(format!("/{}\n",module_file(m)).as_str());
        } else {first.push_str(format!("/{}\n", module_file(m)).as_str());}
    }
    for m in second_modules() {
        second.push_str(format!("modules/{}/kernel/{}.ko\n", KERNEL, m).as_str());
    }
    cpio(&mut all, "lib/linack/net", 0o100644, &net.into_bytes());
    cpio(&mut all, "lib/linack/first", 0o100644, &first.into_bytes());
    cpio(&mut all, "lib/linack/second", 0o100644, &second.into_bytes());
    cpio(&mut all, "init", 0o100755, &agent());
    cpio(&mut all, "TRAILER!!!", 0, &none);
    while all.len() % 512 != 0 {
        all.push(0u8);
    }
    append(&mut minimal,&all[common..].to_vec());
    let small=lean();let temp=partial(small.as_str());
    std::fs::write(temp.as_str(),&minimal).map_err(|e|e.to_string())?;
    std::fs::rename(temp,small).map_err(|e|e.to_string())?;
    let tmp = partial(to);
    if let Err(e) = std::fs::write(tmp.as_str(), &all) {
        return Err(format!("cannot write {}: {}", to, e));
    }
    match std::fs::rename(tmp.as_str(), to) {
        Ok(_) => Ok(()), Err(e) => {
            let _ = std::fs::remove_file(tmp.as_str());
            Err(format!("cannot write {}: {}", to, e))
        }
    }
}

/// Makes sure that everything is there. Fast when it is.
pub fn prepare(force: bool) -> Result<(), String> {
    if !force && ready() {
        return Ok(());
    }
    let dir = boot_dir();
    make_dir(dir.as_str())?;
    let lock = match std::fs::File::create(format!("{}/prepare.lock", dir)) {
        Ok(f) => f, Err(e) => return Err(format!("cannot lock boot directory: {}", e))
    };
    if let Err(e) = lock.lock() {
        return Err(format!("cannot lock boot directory: {}", e));
    }
    if !force && ready() {
        return Ok(());
    }
    let have_kernel = exists(kernel().as_str()) && !force;
    for a in assets() {
        let to = format!("{}/{}", dir, a.name);
        if a.name == "vmlinuz-virt" && have_kernel {
            continue;
        }
        if size_of(to.as_str()) > 0 && std::crypto::sha256::file(to.as_str()).unwrap_or(String::new()) == a.sum {
            continue;
        }
        eprintln!("linack: downloading {}", a.name);
        fetch(format!("{}/{}", BASE, a.from).as_str(), &Vec::new(), a.sum, to.as_str())?;
    }
    if !have_kernel {
        let packed = format!("{}/vmlinuz-virt", dir);
        unpack_kernel(packed.as_str(), kernel().as_str())?;
        let _ = std::fs::remove_file(packed.as_str());
    }
    build_initrd(dir.as_str(), initrd().as_str())?;
    write_file(format!("{}/stamp", dir).as_str(), stamp().as_str())
}

#[test]
fn cpio_entries_are_aligned() {
    let mut b: Vec<u8> = Vec::new();
    cpio(&mut b, "init", 33261, &"abcde".to_string().into_bytes());
    assert_eq!(b.len(), 124);
    assert_eq!(String::from_utf8_lossy(&b).to_string()[..6].to_string(), "070701".to_string());
}

#[test]
fn boot_files_are_pinned() {
    for a in assets() {
        assert_eq!(a.sum.len(), 64);
        assert!(a.from.contains("3.21.10"));
    }
    assert!(BASE.starts_with("https://"));
}
