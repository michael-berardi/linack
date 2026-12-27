// SPDX-License-Identifier: Apache-2.0
// Images: names, records on the disk, and the client for container registries (OCI and Docker, over HTTPS).

use std::collections::HashMap;
use std::os::fd::AsRawFd;
use std::process:: {
    Command, Stdio
};
use serde_json::Value;
use crate::boot;
use crate::layer;
use crate::util;

const ACCEPT: &str = "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json";

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct Settings {
    pub env: Vec<String>,
    pub cmd: Vec<String>,
    pub entrypoint: Vec<String>,
    pub cwd: String,
    pub user: String,
    pub labels: HashMap<String, String>,
    pub ports: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct Image {
    pub name: String,
    pub platform: String,
    pub digest: String,
    pub layers: Vec<String>,
    pub settings: Settings,
    pub created: u64,
    pub built: bool,
}

#[derive(Clone, Debug)]
pub struct Reference {
    pub registry: String, pub path: String, pub tag: String, pub digest: String
}

impl Reference {
    pub fn parse(text: &str) -> Result<Reference, String> {
        let bad = format!("not an image name: {}", text);
        let mut rest = text.to_string();
        let mut digest = String::new();
        if let Some((a, b)) = text.split_once('@') {
            let hex = b.strip_prefix("sha256:").unwrap_or("").to_string();
            if hex.len() != 64 || !hex.chars().all(|c| c.is_ascii_hexdigit()) {
                return Err(bad);
            }
            digest = b.to_string();
            rest = a.to_string();
        }
        let mut tag = String::new();
        let last = rest.rsplit('/').next().unwrap_or(String::new());
        if let Some((_, t)) = last.split_once(':') {
            tag = t.to_string();
            rest = rest[..(rest.len() - tag.len() - 1)].to_string();
            if tag.is_empty() || tag.len() > 128 || !tag.chars().all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '_' || c == '-') {
                return Err(bad);
            }
        }
        let mut registry = "docker.io".to_string();
        let mut path = rest.clone();
        if let Some((a, b)) = rest.split_once('/') {
            if (a.contains(".") && !a.starts_with(".")) || a.contains(":") || a == "localhost" {
                registry = a.to_string();
                path = b.to_string();
            }
        }
        if registry == "docker.io" && !path.contains("/") {
            path = format!("library/{}", path);
        }
        let fine = |s: &str| !s.is_empty() && s.split('/').all(|p| !p.is_empty() && !p.starts_with(".") && p.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '.' || c == '_' || c == '-'));
        if !fine(path.as_str()) || !registry.chars().all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == ':') {
            return Err(bad);
        }
        if tag.is_empty() && digest.is_empty() {
            tag = "latest".to_string();
        }
        Ok(Reference {
            registry: registry, path: path, tag: tag, digest: digest
        })
    }

    pub fn full(&self) -> String {
        let mut s = format!("{}/{}", self.registry, self.path);
        if !self.tag.is_empty() {
            s = format!("{}:{}", s, self.tag);
        }
        if !self.digest.is_empty() {
            s = format!("{}@{}", s, self.digest);
        }
        s
    }
}

/// The name as a person writes it.
pub fn short(full: &str) -> String {
    let s = full.strip_prefix("docker.io/library/").unwrap_or(full).to_string();
    s.strip_prefix("docker.io/").unwrap_or(s.as_str()).to_string()
}

pub fn native_platform() -> String {
    if std::env::consts::ARCH == "x86_64" {
        "linux/amd64".to_string()
    } else {
        "linux/arm64".to_string()
    }
}

pub fn platform(text: &str) -> Result<String, String> {
    match text {
        "" => Ok("linux/arm64".to_string()),
        "linux/arm64" | "arm64" | "linux/arm64/v8" | "linux/aarch64" | "aarch64" => Ok("linux/arm64".to_string()),
        "linux/amd64" | "amd64" | "linux/x86_64" | "x86_64" => Ok("linux/amd64".to_string()),
        _ => Err(format!("the platform {} is not supported; use linux/arm64 or linux/amd64", text)),
    }
}

fn record_path(full: &str, platform: &str) -> String {
    let flat = full.replace("/", "+").replace("@", "+").replace(":", "=");
    format!("{}/{},{}.json", util::image_dir(), flat, platform.replace("linux/", ""))
}

pub fn save(image: &Image) -> Result<(), String> {
    util::make_dir(util::image_dir().as_str())?;
    util::write_file(record_path(image.name.as_str(), image.platform.as_str()).as_str(), serde_json::to_string_pretty(image).unwrap().as_str())
}

fn read_record(path: &str) -> Option<Image> {
    let text = std::fs::read_to_string(path).ok()?;
    serde_json::from_str(text.as_str()).ok()
}

pub fn all() -> Vec<Image> {
    let mut out: Vec<Image> = Vec::new();
    for f in util::files_in(util::image_dir().as_str()) {
        if f.ends_with(".json") {
            if let Some(i) = read_record(format!("{}/{}", util::image_dir(), f).as_str()) {
                out.push(i);
            }
        }
    }
    out
}

/// The image when it is here with all of its layers.
pub fn find(name: &str, platform: &str) -> Result<Option<Image>, String> {
    let r = Reference::parse(name)?;
    let Some(i) = read_record(record_path(r.full().as_str(), platform).as_str()) else {
        return Ok(None);
    };
    for l in &i.layers {
        if !util::exists(util::layer_path(l.as_str()).as_str()) {
            return Ok(None);
        }
    }
    Ok(Some(i))
}

pub fn remove(name: &str) -> Result<i64, String> {
    let full = Reference::parse(name)?.full();
    let mut n: i64 = 0;
    for p in ["linux/arm64", "linux/amd64"] {
        if std::fs::remove_file(record_path(full.as_str(), p).as_str()).is_ok() {
            n += 1;
        }
    }
    if n == 0 {
        return Err(format!("there is no image {}", name));
    }
    Ok(n)
}

struct Registry {
    base: String, path: String, auth: Vec<String>
}

struct Answer {
    status: i64, headers: Vec<(String, String)>, body: String
}

fn ask(url: &str, headers: &Vec<String>) -> Result<Answer, String> {
    let mut c = Command::new("curl");
    c.args(["--silent", "--show-error", "--location", "--include", "--suppress-connect-headers", "--proto", "=https", "--proto-redir", "=https", "--tlsv1.2", "--http1.1", "--retry", "3", "--connect-timeout", "20", "--max-time", "60"]);
    if !headers.is_empty() {
        c.args(["-K", "-"]);
    }
    c.arg(url);
    let out = if headers.is_empty() {
        c.output()
    } else {
        c.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        match c.spawn() {
            Ok(mut child) => {
                if let Some(sin) = child.stdin.take() {
                    let cfg = util::curl_headers_config(headers);
                    let _ = util::write_fd(sin.as_raw_fd() as i64, &cfg);
                    drop(sin);
                }
                child.wait_with_output()
            }
            Err(e) => Err(e),
        }
    };
    let o = match out {
        Ok(o) => o, Err(e) => {
            return Err(format!("cannot run curl: {}", e));
        }
    };
    if !o.status.success() {
        return Err(format!("cannot reach {}: {}", url, String::from_utf8_lossy(&o.stderr).to_string().trim()));
    }
    let mut rest = String::from_utf8_lossy(&o.stdout).to_string();
    let mut status: i64 = 0;
    let mut found: Vec<(String, String)> = Vec::new();
    // One block of headers for each redirect.
    while rest.starts_with("HTTP/") {
        let Some((head, after)) = rest.split_once("\r\n\r\n") else {
            break;
        };
        found = Vec::new();
        status = head.split_whitespace().nth(1).unwrap_or("0".to_string()).parse::<i64>().unwrap_or(0);
        for l in head.lines() {
            if let Some((k, v)) = l.split_once(':') {
                found.push((k.trim().to_lowercase(), v.trim().to_string()));
            }
        }
        rest = after.to_string();
    }
    Ok(Answer {
        status: status, headers: found, body: rest
    })
}

/// The value of `key="value"` in a header.
fn quoted(header: &str, key: &str) -> String {
    let Some((_, b)) = header.split_once(format!("{}=\"", key).as_str()) else {
        return String::new();
    };
    b.split('"').next().unwrap_or(String::new())
}

fn connect(r: &Reference) -> Result<Registry, String> {
    let host = if r.registry == "docker.io" {
        "registry-1.docker.io".to_string()
    } else {
        r.registry.clone()
    };
    let base = format!("https://{}/v2", host);
    let hello = ask(format!("{}/", base).as_str(), &Vec::new())?;
    let mut auth: Vec<String> = Vec::new();
    if hello.status == 401 {
        let challenge = hello.headers.iter().find(|h| h.0 == "www-authenticate").map(|h| h.1.clone()).unwrap_or(String::new());
        let realm = quoted(challenge.as_str(), "realm");
        if !realm.starts_with("https://") {
            return Err(format!("{} asks for a login of a kind that Linack does not have", r.registry));
        }
        let sep = if realm.contains("?") { "&" } else { "?" };
        let t = ask(format!("{}{}service={}&scope=repository:{}:pull", realm, sep, quoted(challenge.as_str(), "service").replace(" ", "%20"), r.path).as_str(), &Vec::new())?;
        let v: Value = serde_json::from_str(t.body.as_str()).unwrap_or(Value::Null);
        let token = v["token"].as_str().unwrap_or(v["access_token"].as_str().unwrap_or("")).to_string();
        if token.is_empty() {
            return Err(format!("{} gives no access to {} without a login", r.registry, r.path));
        }
        auth.push(format!("Authorization: Bearer {}", token));
    }
    Ok(Registry {
        base: base, path: r.path.clone(), auth: auth
    })
}

impl Registry {
    fn manifest(&self, what: &str) -> Result<(String, String), String> {
        let mut h = self.auth.clone();
        h.push(ACCEPT.to_string());
        let a = ask(format!("{}/{}/manifests/{}", self.base, self.path, what).as_str(), &h)?;
        if a.status == 200 {
            let sum = format!("sha256:{}", std::crypto::sha256::str(a.body.as_str()));
            if what.starts_with("sha256:") && what != sum {
                return Err(format!("the registry sent another manifest than {}", what));
            }
            return Ok((a.body, sum));
        }
        Err(match a.status {
            401 | 403 | 404 => format!("the registry has no public image {}:{}", self.path, what),
            429 => "the registry has counted too many downloads from this network; try again later".to_string(),
            n => format!("the registry answered {} for {}:{}", n, self.path, what),
        })
    }

    fn blob(&self, digest: &str, to: &str) -> Result<(), String> {
        boot::fetch(format!("{}/{}/blobs/{}", self.base, self.path, digest).as_str(), &self.auth, hex(digest)?.as_str(), to)
    }
}

fn hex(digest: &str) -> Result<String, String> {
    let h = digest.strip_prefix("sha256:").unwrap_or("").to_string();
    if h.len() == 64 && h.chars().all(|c| c.is_ascii_hexdigit()) {
        Ok(h)
    } else {
        Err(format!("not a SHA-256 digest: {}", digest))
    }
}

/// The manifest for one platform out of a list of them.
pub fn choose(index: &Value, platform: &str) -> Option<String> {
    let arch = platform.replace("linux/", "");
    let mut fallback: Option<String> = None;
    for m in index["manifests"].as_array()? {
        if m["platform"]["os"].as_str() == Some("linux") && m["platform"]["architecture"].as_str() == Some(arch.as_str()) {
            let var = m["platform"]["variant"].as_str().unwrap_or("");
            if arch == "arm64" && !var.is_empty() && var != "v8" {
                continue;
            }
            if arch == "amd64" && !var.is_empty() && var != "v1" {
                continue;
            }
            let d = m["digest"].as_str().map(|s| s.to_string());
            if var == "v8" || var.is_empty() {
                return d;
            }
            if fallback.is_none() {
                fallback = d;
            }
        }
    }
    fallback
}

fn texts(v: &Value) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    if let Some(a) = v.as_array() {
        for x in a {
            if let Some(s) = x.as_str() {
                out.push(s.to_string());
            }
        }
    }
    out
}

pub fn settings_of(config: &Value) -> Settings {
    let c = &config["config"];
    let mut s = Settings {
        env: texts(&c["Env"]), cmd: texts(&c["Cmd"]), entrypoint: texts(&c["Entrypoint"]), cwd: c["WorkingDir"].as_str().unwrap_or("").to_string(), user: c["User"].as_str().unwrap_or("").to_string(), labels: HashMap::new(), ports: Vec::new()
    };
    if let Some(o) = c["Labels"].as_object() {
        for (k, v) in o {
            s.labels.insert(k.clone(), v.as_str().unwrap_or("").to_string());
        }
    }
    if let Some(o) = c["ExposedPorts"].as_object() {
        for (k, _) in o {
            s.ports.push(k.clone());
        }
    }
    s
}

fn fetch_layer(base: String, path: String, auth: Vec<String>, digest: String) -> Result<(), String> {
    let id = hex(digest.as_str())?;
    let done = util::layer_path(id.as_str());
    if util::exists(done.as_str()) {
        return Ok(());
    }
    let r = Registry {
        base: base, path: path, auth: auth
    };
    let packed = format!("{}/{}", util::blob_dir(), id);
    r.blob(digest.as_str(), packed.as_str())?;
    let made = layer::convert(packed.as_str(), done.as_str());
    // The converted layer is what is used from now on.
    let _ = std::fs::remove_file(packed.as_str());
    made?;
    Ok(())
}

pub fn pull(name: &str, platform: &str, quiet: bool) -> Result<Image, String> {
    let r = Reference::parse(name)?;
    util::make_dir(util::blob_dir().as_str())?;
    util::make_dir(util::store_dir().as_str())?;
    sweep();
    if !quiet {
        eprintln!("linack: pulling {} for {}", short(r.full().as_str()), platform);
    }
    let reg = connect(&r)?;
    let (mut body, top) = reg.manifest(if r.digest.is_empty() {
        r.tag.as_str()
    } else {
        r.digest.as_str()
    })?;
    let mut m: Value = match serde_json::from_str(body.as_str()) {
        Ok(v) => v, Err(_) => {
            return Err("the registry sent a manifest that is not JSON".to_string());
        }
    };
    if m["manifests"].is_array() {
        let Some(d) = choose(&m, platform) else {
            return Err(format!("{} does not exist for {}", name, platform));
        };
        let (b, _) = reg.manifest(d.as_str())?;
        body = b;
        m = serde_json::from_str(body.as_str()).unwrap_or(Value::Null);
    }
    let Some(config_digest) = m["config"]["digest"].as_str().map(|s| s.to_string()) else {
        return Err("the registry sent a manifest of an old kind that is not supported".to_string());
    };
    let config_path = util::partial(format!("{}/{}", util::blob_dir(), hex(config_digest.as_str())?).as_str());
    reg.blob(config_digest.as_str(), config_path.as_str())?;
    let config: Value = serde_json::from_str(std::fs::read_to_string(config_path.as_str()).unwrap_or(String::new()).as_str()).unwrap_or(Value::Null);
    let _ = std::fs::remove_file(config_path.as_str());
    let os = config["os"].as_str().unwrap_or("").to_string();
    if !os.is_empty() && os != "linux" {
        return Err(format!("{} is for {}, not for linux", name, os));
    }
    let arch = config["architecture"].as_str().unwrap_or("").to_string();
    if !arch.is_empty() && format!("linux/{}", arch) != platform {
        return Err(format!("{} is for {}, not for {}", name, arch, platform));
    }
    let variant = config["variant"].as_str().unwrap_or("").to_string();
    if arch == "arm64" && !variant.is_empty() && variant != "v8" {
        return Err(format!("{} is for {}/{}, not for {}", name, arch, variant, platform));
    }
    let mut ids: Vec<String> = Vec::new();
    let mut jobs: Vec<std::thread::JoinHandle<Result<(), String>>> = Vec::new();
    let mut failed = String::new();
    if let Some(list) = m["layers"].as_array() {
        for l in list {
            let digest = l["digest"].as_str().unwrap_or("").to_string();
            let id = hex(digest.as_str())?;
            if !ids.contains(&id) {
                let (b, p, a) = (reg.base.clone(), reg.path.clone(), reg.auth.clone());
                if jobs.len() >= 4 {
                    let j = jobs.remove(0);
                    if let Err(e) = j.join().unwrap_or(Err("a download stopped".to_string())) {
                        failed = e;
                    }
                }
                jobs.push(std::thread::spawn(move || fetch_layer(b, p, a, digest)));
                ids.push(id);
            }
        }
    }
    for j in jobs {
        if let Err(e) = j.join().unwrap_or(Err("a download stopped".to_string())) {
            failed = e;
        }
    }
    if !failed.is_empty() {
        return Err(failed);
    }
    let image = Image {
        name: r.full(), platform: platform.to_string(), digest: top, layers: ids, settings: settings_of(&config), created: util::now(), built: false
    };
    save(&image)?;
    Ok(image)
}

/// The image from the disk, or from its registry when it is not here.
pub fn need(name: &str, platform: &str, always: bool) -> Result<Image, String> {
    if let Some(i) = find(name, platform)? {
        if !always || i.built {
            return Ok(i);
        }
    }
    pull(name, platform, false)
}

/// Removes what stopped or crashed runs left behind. Files that changed in the last ten minutes may belong to a running one.
pub fn sweep() -> u64 {
    let mut free: u64 = 0;
    let run = format!("{}/run", util::cache_dir());
    for d in [util::store_dir(), util::blob_dir(), util::image_dir(), util::build_dir(), util::boot_dir(), run] {
        for f in util::files_in(d.as_str()) {
            let path = format!("{}/{}", d, f);
            if !left_over(f.as_str()) || !quiet_for(path.as_str(), 600) {
                continue;
            }
            free += util::size_of(path.as_str());
            if util::is_dir(path.as_str()) {
                let _ = std::fs::remove_dir_all(std::path::Path::new(path.as_str()));
            } else {
                let _ = std::fs::remove_file(path.as_str());
            }
        }
    }
    free
}

fn left_over(name: &str) -> bool {
    // The export stays untouched for the entire RUN. Age alone does not mean the builder died.
    if name.starts_with("build-") || name.starts_with("ctx-") {
        if let Some(part) = name.split('-').nth(1) {
            if let Ok(pid) = part.parse::<i64>() {
                if pid > 1 && pid <= 2147483647 && util::alive(pid) { return false; }
            }
        }
    }
    name.ends_with(".tmp") || name.ends_with(".swap") || name.ends_with(".log") || name.ends_with(".tar") || name.starts_with("ctx-") || name.starts_with("cp-")
}

fn quiet_for(path: &str, seconds: u64) -> bool {
    let Ok(m) = std::fs::metadata(path) else {
        return false;
    };
    let Ok(t) = m.modified() else {
        return false;
    };
    let Ok(d) = t.elapsed() else {
        return false;
    };
    d.as_secs() >= seconds
}

/// Deletes layers that no image uses, with `everything` the build cache, too. Returns the space that became free.
pub fn collect(everything: bool) -> u64 {
    let mut free = sweep();
    let mut used: Vec<String> = Vec::new();
    for i in all() {
        for l in &i.layers {
            used.push(l.clone());
        }
    }
    for f in util::files_in(util::build_dir().as_str()) {
        let path = format!("{}/{}", util::build_dir(), f);
        if everything {
            let _ = std::fs::remove_file(path.as_str());
        } else {
            used.push(std::fs::read_to_string(path.as_str()).unwrap_or(String::new()));
        }
    }
    for f in util::files_in(util::store_dir().as_str()) {
        let path = format!("{}/{}", util::store_dir(), f);
        if f.starts_with("ctx-") || left_over(f.as_str()) || used.contains(&f.replace(".sqfs", "")) {
            continue;
        }
        free += util::size_of(path.as_str());
        let _ = std::fs::remove_file(path.as_str());
    }
    for f in util::files_in(util::blob_dir().as_str()) {
        let path = format!("{}/{}", util::blob_dir(), f);
        if left_over(f.as_str()) || !quiet_for(path.as_str(), 60) {
            continue;
        }
        free += util::size_of(path.as_str());
        let _ = std::fs::remove_file(path.as_str());
    }
    free
}

#[test]
fn only_left_over_files_are_swept() {
    assert!(left_over("abc.sqfs.0123.tmp") && left_over("0123.tar") && left_over("ctx-1.sqfs"));
    assert!(!left_over("abc.sqfs") && !left_over("Image") && !left_over("scratch.sqfs"));
    assert!(!quiet_for("/no/such/file", 0));
    assert!(!left_over(format!("build-{}-x.tar", std::process::id()).as_str()));
    assert!(!left_over(format!("ctx-{}-x.sqfs", std::process::id()).as_str()));
    assert!(left_over("build-0-x.tar"));
}

#[test]
fn image_names() {
    assert_eq!(Reference::parse("alpine:3.20").unwrap().full(), "docker.io/library/alpine:3.20".to_string());
    assert_eq!(Reference::parse("alpine").unwrap().full(), "docker.io/library/alpine:latest".to_string());
    assert_eq!(Reference::parse("ghcr.io/a/b:1").unwrap().full(), "ghcr.io/a/b:1".to_string());
    assert_eq!(Reference::parse("localhost:5000/x").unwrap().full(), "localhost:5000/x:latest".to_string());
    assert_eq!(short("docker.io/library/alpine:3.20"), "alpine:3.20".to_string());
    assert!(Reference::parse("../etc").is_err());
    assert!(Reference::parse("Alpine").is_err());
    assert!(Reference::parse("a@sha256:12").is_err());
    assert!(Reference::parse("a:b;c").is_err());
}

#[test]
fn platforms_and_lists() {
    assert_eq!(platform("amd64").unwrap(), "linux/amd64".to_string());
    assert!(platform("linux/s390x").is_err());
    let v: Value = serde_json::from_str("{\"manifests\":[{\"digest\":\"d1\",\"platform\":{\"os\":\"linux\",\"architecture\":\"amd64\"}},{\"digest\":\"d2\",\"platform\":{\"os\":\"linux\",\"architecture\":\"arm64\"}}]}").unwrap();
    assert_eq!(choose(&v, "linux/arm64"), Some("d2".to_string()));
    assert_eq!(choose(&v, "linux/riscv64"), None);
}

#[test]
fn login_header() {
    let h = "Bearer realm=\"https://auth.example/token\",service=\"reg\"";
    assert_eq!(quoted(h, "realm"), "https://auth.example/token".to_string());
    assert_eq!(quoted(h, "scope"), String::new());
}
