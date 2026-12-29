// SPDX-License-Identifier: Apache-2.0
// Images: names, records on the disk, private registry auth, pull/push/tag/save/load/inspect.

use std::collections::HashMap;
use std::sync::{Arc,Mutex};
use std::sync::atomic::{AtomicBool,Ordering};
use std::os::fd::AsRawFd;
use std::process:: {
    Command, Stdio
};
use serde_json:: {
    json, Value
};
use crate::boot;
use crate::client;
use crate::layer;
use crate::util;
use crate::vm;

pub const DEFAULT_MAX_CACHE_BYTES: u64 = 4294967296;
const AUTO_PRUNE_INTERVAL_SECS: u64 = 60;

const ACCEPT: &str = "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json";

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct Healthcheck {
    pub test: Vec<String>,
    pub interval_ns: u64,
    pub timeout_ns: u64,
    pub start_period_ns: u64,
    pub retries: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct Settings {
    pub history:Vec<Value>,
    pub env: Vec<String>,
    pub cmd: Vec<String>,
    pub entrypoint: Vec<String>,
    pub cwd: String,
    pub user: String,
    pub labels: HashMap<String, String>,
    pub ports: Vec<String>,
    pub stop_signal: String,
    pub healthcheck: Option<Healthcheck>,
    pub volumes: Vec<String>,
    pub onbuild: Vec<String>,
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
    pub repo_digests: Vec<String>,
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

fn repo_name(r: &Reference) -> String {
    short(format!("{}/{}", r.registry, r.path).as_str())
}

fn add_repo_digest(img: &mut Image, r: &Reference, digest: &str) {
    if digest.is_empty() { return; }
    let entry = format!("{}@{}", repo_name(r), digest);
    if !img.repo_digests.contains(&entry) {
        img.repo_digests.push(entry);
    }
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

/// Updates an image manifest's modification time so LRU eviction knows it was recently used.
pub fn touch(full: &str, platform: &str) {
    let p = record_path(full, platform);
    if util::exists(p.as_str()) {
        let _ = util::touch(p.as_str());
    }
}

pub fn touch_by_name(name: &str) {
    let Ok(r) = Reference::parse(name) else {
        return;
    };
    let full = r.full();
    for p in ["linux/arm64", "linux/amd64"] {
        touch(full.as_str(), p);
    }
}

/// Configured automatic cache byte cap (`LINACK_MAX_CACHE_BYTES`, default 4 GiB, 0 disables).
pub fn max_cache_bytes() -> u64 {
    let raw = std::env::var("LINACK_MAX_CACHE_BYTES").unwrap_or(String::new());
    let t = raw.trim();
    if t.is_empty() {
        return DEFAULT_MAX_CACHE_BYTES;
    }
    match util::parse_bytes(t) {
        Ok(n) => n,
        Err(_) => DEFAULT_MAX_CACHE_BYTES,
    }
}

fn format_use(image: &str, platform: &str, layers: &Vec<String>) -> String {
    let mut out = String::new();
    if !image.is_empty() {
        out.push_str(format!("image={}\n", image).as_str());
    }
    if !platform.is_empty() {
        out.push_str(format!("platform={}\n", platform).as_str());
    }
    for l in layers {
        if !l.is_empty() {
            out.push_str(format!("layer={}\n", l).as_str());
        }
    }
    out
}

/// A process-scoped lease protecting in-flight run/build/pull layers from concurrent GC.
pub struct Lease {
    path: String,
}

impl Lease {
    pub fn acquire(image: &str, layers: &Vec<String>) -> Lease {
        let run_dir = format!("{}/run", util::cache_dir());
        let _ = util::make_dir(run_dir.as_str());
        let path = format!("{}/use-{}-{}.use", run_dir, std::process::id(), util::random_id());
        let _ = util::write_file(path.as_str(), format_use(image, "", layers).as_str());
        Lease { path: path }
    }

    pub fn update(&self, image: &str, layers: &Vec<String>) {
        if !self.path.is_empty() {
            let _ = util::write_file(self.path.as_str(), format_use(image, "", layers).as_str());
        }
    }

    pub fn release(&self) {
        if !self.path.is_empty() {
            let _ = std::fs::remove_file(self.path.as_str());
        }
    }
}

fn container_use_path(profile: &str, container: &str) -> String {
    format!("{}/container-{}.use", vm::profile_dir(profile), container)
}

pub fn record_container_use(profile: &str, container: &str, image: &Image) {
    if !util::plain_name(profile) || !util::plain_name(container) {
        return;
    }
    let dir = vm::profile_dir(profile);
    let _ = util::make_dir(dir.as_str());
    let _ = util::write_file(container_use_path(profile, container).as_str(), format_use(image.name.as_str(), image.platform.as_str(), &image.layers).as_str());
}

pub fn clear_container_use(profile: &str, container: &str) {
    if !util::plain_name(profile) || !util::plain_name(container) {
        return;
    }
    let _ = std::fs::remove_file(container_use_path(profile, container).as_str());
}

pub fn clear_profile_uses(profile: &str) {
    if !util::plain_name(profile) {
        return;
    }
    let dir = vm::profile_dir(profile);
    for f in util::files_in(dir.as_str()) {
        if f.starts_with("container-") && f.ends_with(".use") {
            let _ = std::fs::remove_file(format!("{}/{}", dir, f).as_str());
        }
    }
}

pub fn touch_container_image(profile: &str, container: &str) -> bool {
    if !util::plain_name(profile) || !util::plain_name(container) {
        return false;
    }
    let Ok(text) = std::fs::read_to_string(container_use_path(profile, container).as_str()) else {
        return false;
    };
    let mut img = String::new();
    let mut plat = String::new();
    for l in text.lines() {
        if let Some(v) = l.strip_prefix("image=") {
            img = v.to_string();
        } else if let Some(v) = l.strip_prefix("platform=") {
            plat = v.to_string();
        }
    }
    if img.is_empty() {
        return false;
    }
    if !plat.is_empty() {
        touch(img.as_str(), plat.as_str());
    } else {
        touch_by_name(img.as_str());
    }
    true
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

/// Finds an image in the requested platform, or falls back to any available local platform.
pub fn find_any(name: &str, want_platform: &str) -> Result<Option<Image>, String> {
    if !want_platform.is_empty() {
        return find(name, want_platform);
    }
    let nat = native_platform();
    if let Some(i) = find(name, nat.as_str())? {
        return Ok(Some(i));
    }
    let other = if nat == "linux/arm64" { "linux/amd64" } else { "linux/arm64" };
    find(name, other)
}

pub fn tag(src: &str, dst: &str, want_platform: &str) -> Result<Image, String> {
    let Some(mut img) = find_any(src, want_platform)? else {
        return Err(format!("there is no image {}", src));
    };
    let dst_ref = Reference::parse(dst)?;
    img.name = dst_ref.full();
    save(&img)?;
    Ok(img)
}

pub fn remove(name: &str) -> Result<i64, String> {
    let full = Reference::parse(name)?.full();
    let protected=active_protected();
    if protected.uncertain || protected.images.contains(&full) { return Err(format!("image {} is in use",name)); }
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

// ---- Registry credentials (~/.config/linack/auth.json + ~/.docker/config.json) ----

pub fn normalize_server(server: &str) -> String {
    let mut s = server.trim().to_string();
    if let Some(rest) = s.strip_prefix("https://") {
        s = rest.to_string();
    } else if let Some(rest) = s.strip_prefix("http://") {
        s = rest.to_string();
    }
    if let Some((host, _)) = s.split_once('/') {
        s = host.to_string();
    }
    if s.is_empty() || s == "docker.io" || s == "index.docker.io" || s == "registry-1.docker.io" {
        return "registry-1.docker.io".to_string();
    }
    s
}

fn server_aliases(host: &str) -> Vec<String> {
    let h = normalize_server(host);
    if h == "registry-1.docker.io" {
        vec![
            "registry-1.docker.io".to_string(),
            "https://index.docker.io/v1/".to_string(),
            "index.docker.io".to_string(),
            "docker.io".to_string(),
            "https://registry-1.docker.io/v2/".to_string(),
        ]
    } else {
        vec![
            h.clone(),
            format!("https://{}", h),
            format!("https://{}/v1/", h),
            format!("https://{}/v2/", h),
            format!("http://{}", h),
        ]
    }
}

fn decode_basic_auth(b64: &str) -> Option<(String, String)> {
    let raw = util::base64_decode(b64)?;
    let s = String::from_utf8_lossy(&raw).to_string();
    let (u, p) = s.split_once(':')?;
    Some((u.to_string(), p.to_string()))
}

fn run_cred_helper(helper: &str, server: &str) -> Option<(String, String)> {
    if !helper.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_') {
        return None;
    }
    let bin = format!("docker-credential-{}", helper);
    let mut c = Command::new(bin.as_str());
    c.arg("get").stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
    let mut child = c.spawn().ok()?;
    if let Some(sin) = child.stdin.take() {
        let _ = util::write_fd(sin.as_raw_fd() as i64, &server.to_string().into_bytes());
        drop(sin);
    }
    let out = child.wait_with_output().ok()?;
    if !out.status.success() {
        return None;
    }
    let v: Value = serde_json::from_str(String::from_utf8_lossy(&out.stdout).to_string().as_str()).ok()?;
    let user = v["Username"].as_str().unwrap_or("").to_string();
    let secret = v["Secret"].as_str().unwrap_or("").to_string();
    if user.is_empty() && secret.is_empty() {
        return None;
    }
    Some((user, secret))
}

fn read_auth_from_file(path: &str, host: &str) -> Option<(String, String)> {
    let text = std::fs::read_to_string(path).ok()?;
    let v: Value = serde_json::from_str(text.as_str()).ok()?;
    let aliases = server_aliases(host);
    // 1. Check credHelpers
    if let Some(helpers) = v["credHelpers"].as_object() {
        for a in &aliases {
            if let Some(h) = helpers.get(a).and_then(|x| x.as_str()) {
                if !h.is_empty() {
                    if let Some(c) = run_cred_helper(h, a.as_str()) {
                        return Some(c);
                    }
                }
            }
        }
    }
    // 2. Check auths map directly
    if let Some(auths) = v["auths"].as_object() {
        for a in &aliases {
            if let Some(entry) = auths.get(a) {
                if let Some(b64) = entry["auth"].as_str() {
                    if !b64.is_empty() {
                        if let Some(c) = decode_basic_auth(b64) {
                            return Some(c);
                        }
                    }
                }
            }
        }
    }
    // 3. Check credsStore
    if let Some(store) = v["credsStore"].as_str() {
        if !store.is_empty() {
            for a in &aliases {
                if let Some(c) = run_cred_helper(store, a.as_str()) {
                    return Some(c);
                }
            }
        }
    }
    None
}

pub fn lookup_credentials(host: &str) -> Option<(String, String)> {
    if let Some(c) = read_auth_from_file(util::auth_path().as_str(), host) {
        return Some(c);
    }
    let docker_cfg = std::env::var("DOCKER_CONFIG").unwrap_or(format!("{}/.docker", util::home()));
    read_auth_from_file(format!("{}/config.json", docker_cfg).as_str(), host)
}

fn save_credentials(server: &str, user: &str, pass: &str) -> Result<(), String> {
    let host = normalize_server(server);
    util::make_dir(util::config_dir().as_str())?;
    let path = util::auth_path();
    let mut root: Value = std::fs::read_to_string(path.as_str())
        .ok()
        .and_then(|t| serde_json::from_str(t.as_str()).ok())
        .unwrap_or(json!({"auths": {}}));
    if !root["auths"].is_object() {
        root["auths"] = json!({});
    }
    let b64 = util::base64_encode(&format!("{}:{}", user, pass).into_bytes());
    root["auths"][host.as_str()] = json!({"auth": b64});
    util::write_secret_file(path.as_str(), serde_json::to_string_pretty(&root).unwrap().as_str())
}

pub fn logout(server: &str) -> Result<bool, String> {
    let host = normalize_server(server);
    let path = util::auth_path();
    let Ok(text) = std::fs::read_to_string(path.as_str()) else {
        return Ok(false);
    };
    let mut root: Value = serde_json::from_str(text.as_str()).unwrap_or(json!({"auths": {}}));
    let mut removed = false;
    if let Some(obj) = root["auths"].as_object_mut() {
        for a in server_aliases(host.as_str()) {
            if obj.remove(a.as_str()).is_some() {
                removed = true;
            }
        }
    }
    if removed {
        util::write_secret_file(path.as_str(), serde_json::to_string_pretty(&root).unwrap().as_str())?;
    }
    Ok(removed)
}

pub fn verify_login(server: &str, user: &str, pass: &str) -> Result<String, String> {
    let host = normalize_server(server);
    if !host.chars().all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == ':') || host.starts_with('.') {
        return Err("invalid registry name".to_string());
    }
    let allow_http = util::is_loopback_host(host.as_str());
    let cacert = util::ca_cert_for_host(host.as_str());
    let b64 = util::base64_encode(&format!("{}:{}", user, pass).into_bytes());
    let basic = vec![format!("Authorization: Basic {}", b64)];

    let mut base = format!("https://{}/v2", host);
    let hello = match ask_http("GET", format!("{}/", base).as_str(), &Vec::new(), "", false, cacert.as_str()) {
        Ok(a) => a,
        Err(e) => {
            if allow_http {
                base = format!("http://{}/v2", host);
                ask_http("GET", format!("{}/", base).as_str(), &Vec::new(), "", true, cacert.as_str())?
            } else {
                return Err(e);
            }
        }
    };
    let use_http = base.starts_with("http://");
    if hello.status == 401 {
        let challenge = header_of(&hello.headers, "www-authenticate");
        if challenge.to_lowercase().starts_with("bearer") {
            let realm = quoted(challenge.as_str(), "realm");
            let service = quoted(challenge.as_str(), "service");
            if realm.is_empty() {
                return Err(format!("{} sent an invalid Bearer challenge", host));
            }
            let sep = if realm.contains("?") { "&" } else { "?" };
            let url = if service.is_empty() {
                realm
            } else {
                format!("{}{}service={}", realm, sep, service.replace(" ", "%20"))
            };
            let t = ask_http("GET", url.as_str(), &basic, "", use_http || allow_http, cacert.as_str())?;
            if t.status != 200 {
                return Err(format!("login to {} failed (HTTP {})", host, t.status));
            }
            let v: Value = serde_json::from_str(t.body.as_str()).unwrap_or(Value::Null);
            let tok = v["token"].as_str().unwrap_or(v["access_token"].as_str().unwrap_or(""));
            if tok.is_empty() {
                return Err(format!("login to {} failed: no token returned", host));
            }
            let bearer = vec![format!("Authorization: Bearer {}", tok)];
            let check = ask_http("GET", format!("{}/", base).as_str(), &bearer, "", use_http, cacert.as_str())?;
            if check.status != 200 { return Err(format!("login to {} failed (HTTP {})",host,check.status)); }
        } else {
            let check = ask_http("GET", format!("{}/", base).as_str(), &basic, "", use_http, cacert.as_str())?;
            if check.status != 200 {
                return Err(format!("login to {} failed (HTTP {})", host, check.status));
            }
        }
    } else if hello.status != 200 {
        return Err(format!("registry {} returned HTTP {}", host, hello.status));
    }
    Ok(host)
}

pub fn login(server: &str, user: &str, pass: &str) -> Result<String, String> {
    let host = verify_login(server, user, pass)?;
    save_credentials(host.as_str(), user, pass)?;
    Ok(host)
}

// ---- HTTP client ----

#[derive(Clone)]
struct Registry {
    base: String, path: String, auth: Vec<String>, allow_http: bool, cacert: String
}

struct Answer {
    status: i64, headers: Vec<(String, String)>, body: String
}

fn header_of(headers: &Vec<(String, String)>, key: &str) -> String {
    let k = key.to_lowercase();
    headers.iter().find(|h| h.0 == k).map(|h| h.1.clone()).unwrap_or(String::new())
}

fn ask_http(method: &str, url: &str, headers: &Vec<String>, upload_file: &str, allow_http: bool, cacert: &str) -> Result<Answer, String> {
    if !url.starts_with("https://") && !(allow_http && url.starts_with("http://") && util::is_loopback_host(normalize_server(url).as_str())) {
        return Err("registry requires a secure URL".to_string());
    }
    let mut c = Command::new("curl");
    let protos = if allow_http { "=http,https" } else { "=https" };
    c.args(["-q", "--globoff", "--silent", "--show-error", "--location", "--include", "--suppress-connect-headers", "--proto", protos, "--proto-redir", protos, "--tlsv1.2", "--http1.1", "--retry", "3", "--connect-timeout", "20", "--max-time", "300"]);
    if !cacert.is_empty() {
        c.args(["--cacert", cacert]);
    }
    if method == "HEAD" {
        c.arg("--head");
    } else if method != "GET" {
        c.args(["-X", method]);
    }
    if !upload_file.is_empty() {
        c.args(["--upload-file", upload_file]);
    }
    if !headers.is_empty() {
        c.args(["-K", "-"]);
    }
    c.arg("--").arg(url);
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
        return Err(format!("cannot reach {}: {}", url.split('?').next().unwrap(), String::from_utf8_lossy(&o.stderr).to_string().trim()));
    }
    let mut rest = String::from_utf8_lossy(&o.stdout).to_string();
    let mut status: i64 = 0;
    let mut found: Vec<(String, String)> = Vec::new();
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
        if status>=200 && (status<300 || status>=400) { break; }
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

fn connect_for(r: &Reference, actions: &str) -> Result<Registry, String> {
    connect_for_creds(r, actions, None)
}

fn connect_for_creds(r: &Reference, actions: &str, explicit: Option<(String, String)>) -> Result<Registry, String> {
    let host = if r.registry == "docker.io" {
        "registry-1.docker.io".to_string()
    } else {
        r.registry.clone()
    };
    let allow_http = util::is_loopback_host(host.as_str());
    let cacert = util::ca_cert_for_host(host.as_str());
    let mut base = format!("https://{}/v2", host);
    let hello = match ask_http("GET", format!("{}/", base).as_str(), &Vec::new(), "", false, cacert.as_str()) {
        Ok(a) => a,
        Err(e) => {
            if allow_http {
                base = format!("http://{}/v2", host);
                ask_http("GET", format!("{}/", base).as_str(), &Vec::new(), "", true, cacert.as_str())?
            } else {
                return Err(e);
            }
        }
    };
    let use_http = base.starts_with("http://");
    let mut auth: Vec<String> = Vec::new();
    let creds = explicit.or_else(|| lookup_credentials(host.as_str()));
    if hello.status == 401 {
        let challenge = header_of(&hello.headers, "www-authenticate");
        let lower = challenge.to_lowercase();
        if lower.starts_with("bearer") {
            let realm = quoted(challenge.as_str(), "realm");
            if !realm.starts_with("https://") && !(allow_http && realm.starts_with("http://")) {
                return Err(format!("{} asks for a login of a kind that Linack does not have", r.registry));
            }
            let sep = if realm.contains("?") { "&" } else { "?" };
            let svc = quoted(challenge.as_str(), "service").replace(" ", "%20");
            let url = format!("{}{}service={}&scope=repository:{}:{}", realm, sep, svc, r.path, actions);
            let mut req_headers: Vec<String> = Vec::new();
            if let Some((u, p)) = &creds {
                let b64 = util::base64_encode(&format!("{}:{}", u, p).into_bytes());
                req_headers.push(format!("Authorization: Basic {}", b64));
            }
            let t = ask_http("GET", url.as_str(), &req_headers, "", use_http || allow_http, cacert.as_str())?;
            let v: Value = serde_json::from_str(t.body.as_str()).unwrap_or(Value::Null);
            let token = v["token"].as_str().unwrap_or(v["access_token"].as_str().unwrap_or("")).to_string();
            if token.is_empty() {
                return Err(format!("{} gives no access to {}; run: linack login {}", r.registry, r.path, host));
            }
            auth.push(format!("Authorization: Bearer {}", token));
        } else if lower.starts_with("basic") {
            let Some((u, p)) = &creds else {
                return Err(format!("{} requires login; run: linack login {}", r.registry, host));
            };
            let b64 = util::base64_encode(&format!("{}:{}", u, p).into_bytes());
            auth.push(format!("Authorization: Basic {}", b64));
        } else {
            return Err(format!("{} asks for a login of a kind that Linack does not have", r.registry));
        }
    } else if let Some((u, p)) = &creds {
        let b64 = util::base64_encode(&format!("{}:{}", u, p).into_bytes());
        auth.push(format!("Authorization: Basic {}", b64));
    }
    Ok(Registry {
        base: base, path: r.path.clone(), auth: auth, allow_http: use_http, cacert: cacert
    })
}

impl Registry {
    fn manifest(&self, what: &str) -> Result<(String, String), String> {
        let mut h = self.auth.clone();
        h.push(ACCEPT.to_string());
        let a = ask_http("GET", format!("{}/{}/manifests/{}", self.base, self.path, what).as_str(), &h, "", self.allow_http, self.cacert.as_str())?;
        if a.status == 200 {
            let sum = format!("sha256:{}", std::crypto::sha256::str(a.body.as_str()));
            if what.starts_with("sha256:") && what != sum {
                return Err(format!("the registry sent another manifest than {}", what));
            }
            return Ok((a.body, sum));
        }
        Err(match a.status {
            401 | 403 => format!("unauthorized for {}:{}; run: linack login", self.path, what),
            404 => format!("the registry has no image {}:{}", self.path, what),
            429 => "the registry has counted too many downloads from this network; try again later".to_string(),
            n => format!("the registry answered {} for {}:{}", n, self.path, what),
        })
    }


    fn has_blob(&self, digest: &str) -> Result<bool, String> {
        let a = ask_http("HEAD", format!("{}/{}/blobs/{}", self.base, self.path, digest).as_str(), &self.auth, "", self.allow_http, self.cacert.as_str())?;
        match a.status {
            200 => Ok(true), 404 | 405 => Ok(false),
            n => Err(format!("cannot check blob {} (HTTP {})",digest,n))
        }
    }

    fn upload_blob(&self, digest: &str, file_path: &str) -> Result<(), String> {
        if self.has_blob(digest)? {
            return Ok(());
        }
        let start = ask_http("POST", format!("{}/{}/blobs/uploads/", self.base, self.path).as_str(), &self.auth, "", self.allow_http, self.cacert.as_str())?;
        if start.status != 202 && start.status != 201 {
            return Err(format!("registry refused blob upload start (HTTP {})", start.status));
        }
        let mut loc = header_of(&start.headers, "location");
        if loc.is_empty() {
            return Err("registry did not return an upload Location header".to_string());
        }
        if loc.starts_with("/") {
            // Resolve relative to scheme://host
            let origin = match self.base.strip_suffix("/v2") {
                Some(o) => o.to_string(),
                None => self.base.clone(),
            };
            loc = format!("{}{}", origin, loc);
        }
        if !loc.contains("://") {
            loc = format!("{}/{}/blobs/uploads/{}", self.base, self.path, loc);
        }
        let sep = if loc.contains("?") { "&" } else { "?" };
        let put_url = format!("{}{}digest={}", loc, sep, digest);
        let origin = self.base.strip_suffix("/v2").unwrap_or(self.base.as_str());
        // A storage service may receive a presigned upload URL, not registry credentials.
        let mut h = if loc.starts_with(format!("{}/",origin).as_str()) { self.auth.clone() } else { Vec::new() };
        h.push("Content-Type: application/octet-stream".to_string());
        let done = ask_http("PUT", put_url.as_str(), &h, file_path, self.allow_http, self.cacert.as_str())?;
        if done.status != 201 && done.status != 200 {
            return Err(format!("registry refused blob upload {} (HTTP {}): {}", digest, done.status, done.body.trim()));
        }
        Ok(())
    }

    fn put_manifest(&self, reference: &str, body_file: &str, media_type: &str) -> Result<String, String> {
        let mut h = self.auth.clone();
        h.push(format!("Content-Type: {}", media_type));
        let done = ask_http("PUT", format!("{}/{}/manifests/{}", self.base, self.path, reference).as_str(), &h, body_file, self.allow_http, self.cacert.as_str())?;
        if done.status != 201 && done.status != 200 {
            return Err(format!("registry refused manifest push (HTTP {}): {}", done.status, done.body.trim()));
        }
        let d = header_of(&done.headers, "docker-content-digest");
        Ok(d)
    }
}

pub fn hex(digest: &str) -> Result<String, String> {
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
        history:config["history"].as_array().cloned().unwrap_or(Vec::new()),
        env: texts(&c["Env"]),
        cmd: texts(&c["Cmd"]),
        entrypoint: texts(&c["Entrypoint"]),
        cwd: c["WorkingDir"].as_str().unwrap_or("").to_string(),
        user: c["User"].as_str().unwrap_or("").to_string(),
        labels: HashMap::new(),
        ports: Vec::new(),
        stop_signal: c["StopSignal"].as_str().unwrap_or("").to_string(),
        healthcheck: None,
        volumes: Vec::new(),
        onbuild: texts(&c["OnBuild"]),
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
    if let Some(o) = c["Volumes"].as_object() {
        for (k, _) in o {
            s.volumes.push(k.clone());
        }
    }
    let hc = &c["Healthcheck"];
    if hc.is_object() {
        let test = texts(&hc["Test"]);
        if !test.is_empty() && test[0] != "NONE" {
            s.healthcheck = Some(Healthcheck {
                test: test,
                interval_ns: hc["Interval"].as_u64().unwrap_or(0),
                timeout_ns: hc["Timeout"].as_u64().unwrap_or(0),
                start_period_ns: hc["StartPeriod"].as_u64().unwrap_or(0),
                retries: hc["Retries"].as_i64().unwrap_or(0),
            });
        }
    }
    s
}

pub fn config_json_of(image: &Image, diff_ids: &Vec<String>) -> Value {
    let arch = image.platform.replace("linux/", "");
    let mut exposed = serde_json::Map::new();
    for p in &image.settings.ports {
        exposed.insert(p.clone(), json!({}));
    }
    let mut vols = serde_json::Map::new();
    for v in &image.settings.volumes {
        vols.insert(v.clone(), json!({}));
    }
    let mut cfg = json!({
        "Env": image.settings.env,
        "Cmd": image.settings.cmd,
        "Entrypoint": image.settings.entrypoint,
        "WorkingDir": image.settings.cwd,
        "User": image.settings.user,
        "Labels": image.settings.labels,
        "ExposedPorts": Value::Object(exposed),
        "Volumes": Value::Object(vols),
    });
    if !image.settings.stop_signal.is_empty() {
        cfg["StopSignal"] = json!(image.settings.stop_signal);
    }
    if !image.settings.onbuild.is_empty() {
        cfg["OnBuild"] = json!(image.settings.onbuild);
    }
    if let Some(hc) = &image.settings.healthcheck {
        let mut h = json!({"Test": hc.test});
        if hc.interval_ns > 0 { h["Interval"] = json!(hc.interval_ns); }
        if hc.timeout_ns > 0 { h["Timeout"] = json!(hc.timeout_ns); }
        if hc.start_period_ns > 0 { h["StartPeriod"] = json!(hc.start_period_ns); }
        if hc.retries > 0 { h["Retries"] = json!(hc.retries); }
        cfg["Healthcheck"] = h;
    }
    json!({
        "history":image.settings.history,
        "architecture": arch,
        "os": "linux",
        "config": cfg,
        "rootfs": {
            "type": "layers",
            "diff_ids": diff_ids
        }
    })
}

fn history_time(stamp:&str)->Option<u64> {
    if !stamp.is_ascii() || stamp.len()<20 || !stamp.ends_with("Z") {return None;}
    let year=stamp[..4].parse::<u64>().ok()?;let month=stamp[5..7].parse::<usize>().ok()?;let day=stamp[8..10].parse::<u64>().ok()?;
    if year<1970 || month<1 || month>12 || day<1 || day>31 {return None;}
    let mut days=0u64;
    for y in 1970..=year {
        let feb=if y%4==0 && (y%100!=0 || y%400==0){29}else{28};
        if y!=year {days+=337+feb;continue;}
        for n in [31,feb,31,30,31,30,31,31,30,31,30,31].iter().take(month-1){days+=*n;}
    }
    Some((days+day-1)*86400+stamp[11..13].parse::<u64>().ok()?*3600+stamp[14..16].parse::<u64>().ok()?*60+stamp[17..19].parse::<u64>().ok()?)
}

pub fn history(image:&Image)->Vec<Value> {
    let mut rows=Vec::new();let mut layers=image.layers.iter().rev();
    for entry in image.settings.history.iter().rev() {
        let size=if entry["empty_layer"].as_bool()==Some(true) {0} else {layers.next().map(|l|util::size_of(util::layer_path(l.as_str()).as_str())).unwrap_or(0)};
        let id=if rows.is_empty(){image.digest.as_str()}else{"<missing>"};
        let created=entry["created"].as_str().and_then(|t|history_time(t)).unwrap_or(image.created);
        rows.push(json!({"Id":id,"Created":created,"CreatedBy":entry["created_by"].as_str().unwrap_or(""),"Size":size,"Comment":entry["comment"].as_str().unwrap_or("")}));
    }
    rows
}

pub fn inspect_json(image: &Image) -> Value {
    let mut size: u64 = 0;
    let mut layer_digests: Vec<String> = Vec::new();
    for l in &image.layers {
        size += util::size_of(util::layer_path(l.as_str()).as_str());
        layer_digests.push(format!("sha256:{}", l));
    }
    let cfg = config_json_of(image, &layer_digests);
    json!({
        "Id": image.digest,
        "Name": short(image.name.as_str()),
        "Layers": layer_digests,
        "RepoTags": [short(image.name.as_str())],
        "RepoDigests": image.repo_digests,
        "Created": image.created,
        "Architecture": image.platform.replace("linux/", ""),
        "Os": "linux",
        "Size": size,
        "Config": cfg["config"],
        "RootFS": {
            "Type": "layers",
            "Layers": layer_digests
        }
    })
}

fn fetch_layer(base: String, path: String, auth: Vec<String>, allow_http: bool, cacert: String, digest: String,cancel:&AtomicBool) -> Result<(), String> {
    let id = hex(digest.as_str())?;
    let done = util::layer_path(id.as_str());
    if util::exists(done.as_str()) {
        return Ok(());
    }
    let r = Registry {
        base: base, path: path, auth: auth, allow_http: allow_http, cacert: cacert
    };
    let packed = util::partial(format!("{}/{}", util::blob_dir(), id).as_str());
    boot::download(format!("{}/{}/blobs/{}",r.base,r.path,digest).as_str(),&r.auth,id.as_str(),packed.as_str(),r.allow_http,r.cacert.as_str(),cancel)?;
    let made = layer::convert(packed.as_str(), done.as_str());
    let _ = std::fs::remove_file(packed.as_str());
    made?;
    Ok(())
}

pub fn pull(name: &str, platform: &str, quiet: bool) -> Result<Image, String> {
    pull_with_creds(name, platform, quiet, None)
}

pub fn pull_with_creds(name: &str, platform: &str, quiet: bool, creds: Option<(String, String)>) -> Result<Image, String> {
    let result=pull_once(name,platform,quiet,creds.clone());
    if rejected(&result) { return pull_once(name,platform,quiet,creds); }
    result
}

// Re-negotiate a short-lived registry token once. Completed blobs are
// content addressed, so retries do not re-transfer successful layers.
fn rejected(result:&Result<Image,String>) -> bool {
    match result { Err(e)=>e.contains("401") || e.starts_with("unauthorized"), Ok(_)=>false }
}

// Fetch the (usually very small) config concurrently with data layers. A
// separate validation result is required before publishing an image record.
fn fetch_config(reg: &Registry, digest: &str, name: &str, platform: &str, cancel: &AtomicBool) -> Result<Value, String> {
    let id = hex(digest)?;
    let config_path = util::partial(format!("{}/{}", util::blob_dir(), id).as_str());
    boot::download(format!("{}/{}/blobs/{}",reg.base,reg.path,digest).as_str(),&reg.auth,id.as_str(),config_path.as_str(),reg.allow_http,reg.cacert.as_str(),cancel)?;
    let config_text = std::fs::read_to_string(config_path.as_str());
    let _ = std::fs::remove_file(config_path.as_str());
    let config: Value = serde_json::from_str(config_text.map_err(|e|e.to_string())?.as_str()).map_err(|_| "invalid image configuration".to_string())?;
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
    Ok(config)
}

fn pull_once(name:&str, platform:&str, quiet:bool, creds: Option<(String, String)>) -> Result<Image,String> {
    let r = Reference::parse(name)?;
    util::make_dir(util::blob_dir().as_str())?;
    util::make_dir(util::store_dir().as_str())?;
    sweep();
    if !quiet {
        eprintln!("linack: pulling {} for {}", short(r.full().as_str()), platform);
    }
    let reg = connect_for_creds(&r, "pull", creds)?;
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
    let mut digests: Vec<(String, String)> = Vec::new();
    let mut ids: Vec<String> = Vec::new();
    if let Some(list) = m["layers"].as_array() {
        for l in list {
            let digest = l["digest"].as_str().unwrap_or("").to_string();
            let id = hex(digest.as_str())?;
            if !ids.contains(&id) { digests.push((digest, id.clone())); ids.push(id); }
        }
    }
    if ids.is_empty() { return Err("image has no filesystem layers".to_string()); }
    hex(config_digest.as_str())?;
    let cancel=Arc::new(AtomicBool::new(false));
    let registry=reg.clone();
    let (image_name,plat,stop)=(name.to_string(),platform.to_string(),cancel.clone());
    let config_job=std::thread::spawn(move || {
        let result=fetch_config(&registry,config_digest.as_str(),image_name.as_str(),plat.as_str(),&stop);
        if result.is_err() { stop.store(true,Ordering::SeqCst); }
        result
    });
    let lease = Lease::acquire(r.full().as_str(), &ids);
    let count=digests.len().min(3);digests.reverse();
    let queue=Arc::new(Mutex::new(digests));
    let mut jobs=Vec::new();
    for _ in 0..count {
        let queue=queue.clone();let cancel=cancel.clone();
        let (b,p,a,ah,ca)=(reg.base.clone(),reg.path.clone(),reg.auth.clone(),reg.allow_http,reg.cacert.clone());
        jobs.push(std::thread::spawn(move || {
            while !cancel.load(Ordering::SeqCst) {
                let entry=queue.lock().unwrap().pop();let Some((digest,_))=entry else {break;};
                if let Err(e)=fetch_layer(b.clone(),p.clone(),a.clone(),ah,ca.clone(),digest,&cancel) {
                    if !cancel.swap(true,Ordering::SeqCst) {return e;}
                    break;
                }
            }
            String::new()
        }));
    }
    let mut failed=String::new();
    for j in jobs {
        let e=j.join().unwrap_or("a download stopped".to_string());
        if !e.is_empty() {failed=e;}
    }
    let result=config_job.join().unwrap_or(Err("config download stopped".to_string()));
    if !failed.is_empty() {
        lease.release();
        return Err(failed);
    }
    let config=match result { Ok(c)=>c, Err(e)=>{ lease.release(); return Err(e); } };
    let rd = format!("{}@{}", repo_name(&r), top);
    let image = Image {
        name: r.full(), platform: platform.to_string(), digest: top, layers: ids, settings: settings_of(&config), created: util::now(), built: false, repo_digests: vec![rd]
    };
    let saved = save(&image);
    lease.release();
    saved?;
    collect(false);
    maybe_auto_prune(Some(image.name.as_str()));
    Ok(image)
}

fn gzip_file(src: &str, dst: &str) -> Result<(), String> {
    let out = match std::fs::File::create(dst) {
        Ok(f) => f,
        Err(e) => return Err(format!("cannot create {}: {}", dst, e)),
    };
    match Command::new("gzip").args(["-nc", src]).stdout(Stdio::from(out)).status() {
        Ok(s) if s.success() => Ok(()),
        Ok(_) => Err(format!("gzip failed on {}", src)),
        Err(e) => Err(format!("cannot run gzip: {}", e)),
    }
}

pub fn push(name: &str, want_platform: &str, quiet: bool) -> Result<String, String> {
    if want_platform.contains(",") {return push_index(name,&crate::platforms(want_platform)?,quiet);}
    let (digest, _) = push_with_creds(name, want_platform, quiet, None)?;
    Ok(digest)
}

pub fn push_with_creds(name: &str, want_platform: &str, quiet: bool, creds: Option<(String, String)>) -> Result<(String, u64), String> {
    let r = Reference::parse(name)?;
    let arch=if want_platform.is_empty(){String::new()}else{platform(want_platform)?};
    let Some(mut img) = find_any(name, arch.as_str())? else {
        return Err(format!("there is no local image {}", name));
    };
    if !quiet {
        eprintln!("linack: pushing {} ({})", short(r.full().as_str()), img.platform);
    }
    let reg = connect_for_creds(&r, "pull,push", creds.clone())?;
    let work = format!("{}/run/push-{}-{}", util::cache_dir(), std::process::id(), util::random_id());
    util::make_dir(work.as_str())?;
    let lease=Lease::acquire(img.name.as_str(),&img.layers);
    let mut res = push_inner(&reg, &r, &img, work.as_str(), quiet);
    if res.as_ref().err().map(|e|e.contains("HTTP 401")).unwrap_or(false) {
        res=connect_for_creds(&r,"pull,push",creds).and_then(|fresh|push_inner(&fresh,&r,&img,work.as_str(),quiet));
    }
    lease.release();
    let _ = std::fs::remove_dir_all(std::path::Path::new(work.as_str()));
    let (digest, size) = res?;
    add_repo_digest(&mut img, &r, digest.as_str());
    let _ = save(&img);
    Ok((digest, size))
}

// Upload by digest first. The tag is changed only after all architectures
// and the index itself are ready, never to a partial per-arch manifest.
pub fn push_index(name:&str,platforms:&Vec<String>,quiet:bool)->Result<String,String> {
    let r=Reference::parse(name)?;
    if !r.digest.is_empty() {return Err("push needs a tag, not a digest".to_string());}
    let mut images=Vec::new();let mut leases=Vec::new();
    for arch in platforms {
        let img=find(name,arch.as_str())?.ok_or(format!("no {} image for {}",arch,name))?;
        images.push(img);
    }
    let reg=connect_for(&r,"pull,push")?;
    let work=format!("{}/run/push-{}-{}",util::cache_dir(),std::process::id(),util::random_id());
    util::make_dir(work.as_str())?;
    for img in &images {leases.push(Lease::acquire(img.name.as_str(),&img.layers));}
    let result=upload_index(&reg,&r,&images,work.as_str(),quiet);
    for lease in leases {lease.release();}
    let _=std::fs::remove_dir_all(std::path::Path::new(work.as_str())); result
}

fn upload_index(reg:&Registry,r:&Reference,images:&Vec<Image>,work:&str,quiet:bool)->Result<String,String> {
    let mut manifests=Vec::new();
    for img in images {
        let body=manifest_body(reg,img,work,quiet)?;
        let digest=format!("sha256:{}",std::crypto::sha256::str(body.as_str()));
        let media="application/vnd.oci.image.manifest.v1+json";
        let actual=reg.put_manifest(digest.as_str(),format!("{}/manifest.json",work).as_str(),media)?;
        if !actual.is_empty() && actual!=digest {return Err("registry returned a different digest".to_string());}
        manifests.push(json!({"mediaType":media,"digest":digest,"size":body.len(),"platform":{"os":"linux","architecture":img.platform.replace("linux/","")}}));
    }
    let media="application/vnd.oci.image.index.v1+json";
    let body=json!({"schemaVersion":2,"mediaType":media,"manifests":manifests}).to_string();
    let path=format!("{}/index.json",work);util::write_file(path.as_str(),body.as_str())?;
    let digest=reg.put_manifest(r.tag.as_str(),path.as_str(),media)?;
    if digest.is_empty() {return Ok(format!("sha256:{}",std::crypto::sha256::str(body.as_str())));}
    Ok(digest)
}

fn manifest_body(reg: &Registry, img: &Image, work: &str, quiet: bool) -> Result<String, String> {
    let mut diff_ids: Vec<String> = Vec::new();
    let mut layer_descs: Vec<Value> = Vec::new();
    for (idx, l) in img.layers.iter().enumerate() {
        let sqfs = util::layer_path(l.as_str());
        let tar = format!("{}/layer-{}.tar", work, idx);
        let gz = format!("{}/layer-{}.tar.gz", work, idx);
        layer::to_tar(sqfs.as_str(), tar.as_str())?;
        let diff_hex = std::crypto::sha256::file(tar.as_str())?;
        diff_ids.push(format!("sha256:{}", diff_hex));
        gzip_file(tar.as_str(), gz.as_str())?;
        let _ = std::fs::remove_file(tar.as_str());
        let gz_hex = std::crypto::sha256::file(gz.as_str())?;
        let gz_digest = format!("sha256:{}", gz_hex);
        let gz_size = util::size_of(gz.as_str());
        if !quiet {
            eprintln!("linack:   layer {}/{} ({})", idx + 1, img.layers.len(), util::human(gz_size));
        }
        reg.upload_blob(gz_digest.as_str(), gz.as_str())?;
        let _ = std::fs::remove_file(gz.as_str());
        layer_descs.push(json!({
            "mediaType": "application/vnd.oci.image.layer.v1.tar+gzip",
            "digest": gz_digest,
            "size": gz_size
        }));
    }
    let cfg = config_json_of(img, &diff_ids);
    let cfg_str = serde_json::to_string(&cfg).unwrap();
    let cfg_path = format!("{}/config.json", work);
    util::write_file(cfg_path.as_str(), cfg_str.as_str())?;
    let cfg_digest = format!("sha256:{}", std::crypto::sha256::str(cfg_str.as_str()));
    let cfg_size = cfg_str.len() as u64;
    reg.upload_blob(cfg_digest.as_str(), cfg_path.as_str())?;

    let manifest = json!({
        "schemaVersion": 2,
        "mediaType": "application/vnd.oci.image.manifest.v1+json",
        "config": {
            "mediaType": "application/vnd.oci.image.config.v1+json",
            "digest": cfg_digest,
            "size": cfg_size
        },
        "layers": layer_descs
    });
    let man_str = serde_json::to_string(&manifest).unwrap();
    let man_path = format!("{}/manifest.json", work);
    util::write_file(man_path.as_str(), man_str.as_str())?;
    Ok(man_str)
}

fn push_inner(reg: &Registry, r: &Reference, img: &Image, work: &str, quiet: bool) -> Result<(String, u64), String> {
    let man_str=manifest_body(reg,img,work,quiet)?;
    let man_size = man_str.len() as u64;
    let man_path=format!("{}/manifest.json",work);
    let tag_ref = if r.tag.is_empty() { "latest" } else { r.tag.as_str() };
    let server_digest = reg.put_manifest(tag_ref, man_path.as_str(), "application/vnd.oci.image.manifest.v1+json")?;
    let final_digest = if server_digest.is_empty() {
        format!("sha256:{}", std::crypto::sha256::str(man_str.as_str()))
    } else {
        server_digest
    };
    Ok((final_digest, man_size))
}

/// Exports one or more local images to a Docker/OCI tar archive (or stdout if `out_path` is empty / "-").
pub fn save_archive(names: &Vec<String>, out_path: &str, want_platform: &str) -> Result<(), String> {
    if names.is_empty() {
        return Err("save needs at least one image name".to_string());
    }
    let work = format!("{}/run/save-{}-{}", util::cache_dir(), std::process::id(), util::random_id());
    util::make_dir(format!("{}/blobs/sha256", work).as_str())?;
    let mut leases=Vec::new();
    for name in names {
        if let Ok(Some(i))=find_any(name.as_str(),want_platform) { leases.push(Lease::acquire(i.name.as_str(),&i.layers)); }
    }
    let res = save_archive_inner(names, out_path, want_platform, work.as_str());
    for l in leases {l.release();}
    let _ = std::fs::remove_dir_all(std::path::Path::new(work.as_str()));
    res
}

fn save_archive_inner(names: &Vec<String>, out_path: &str, want_platform: &str, work: &str) -> Result<(), String> {
    let mut manifests: Vec<Value> = Vec::new();
    let mut descriptors: Vec<Value> = Vec::new();
    let mut exported_layers: HashMap<String, String> = HashMap::new();
    for name in names {
        let Some(img) = find_any(name.as_str(), want_platform)? else {
            return Err(format!("there is no image {}", name));
        };
        let mut diff_ids: Vec<String> = Vec::new();
        let mut layer_paths: Vec<String> = Vec::new();
        let mut blobs: Vec<Value> = Vec::new();
        for l in &img.layers {
            let rel = if let Some(existing) = exported_layers.get(l) {
                existing.clone()
            } else {
                let tmp_tar = format!("{}/tmp-{}.tar", work, l);
                layer::to_tar(util::layer_path(l.as_str()).as_str(), tmp_tar.as_str())?;
                let dhex = std::crypto::sha256::file(tmp_tar.as_str())?;
                let rel_path = format!("blobs/sha256/{}", dhex);
                let dst = format!("{}/{}", work, rel_path);
                std::fs::rename(tmp_tar.as_str(), dst.as_str()).map_err(|e| e.to_string())?;
                exported_layers.insert(l.clone(), rel_path.clone());
                rel_path
            };
            let dhex = rel.strip_prefix("blobs/sha256/").unwrap_or("");
            blobs.push(json!({"mediaType":"application/vnd.oci.image.layer.v1.tar", "digest": format!("sha256:{}",dhex), "size":util::size_of(format!("{}/{}",work,rel).as_str())}));
            diff_ids.push(format!("sha256:{}", dhex));
            layer_paths.push(rel);
        }
        let cfg = config_json_of(&img, &diff_ids);
        let cfg_str = serde_json::to_string(&cfg).unwrap();
        let cfg_hex = std::crypto::sha256::str(cfg_str.as_str());
        let cfg_name = format!("blobs/sha256/{}", cfg_hex);
        let manifest = json!({"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json",
            "config":{"mediaType":"application/vnd.oci.image.config.v1+json", "digest":format!("sha256:{}",cfg_hex), "size":cfg_str.len()}, "layers":blobs}).to_string();
        let digest = std::crypto::sha256::str(manifest.as_str());
        util::write_file(format!("{}/blobs/sha256/{}",work,digest).as_str(),manifest.as_str())?;
        descriptors.push(json!({"mediaType":"application/vnd.oci.image.manifest.v1+json", "digest":format!("sha256:{}",digest), "size":manifest.len(),
            "platform":{"os":"linux","architecture":img.platform.replace("linux/", "")}, "annotations":{"org.opencontainers.image.ref.name":short(img.name.as_str())}}));
        util::write_file(format!("{}/{}", work, cfg_name).as_str(), cfg_str.as_str())?;
        manifests.push(json!({
            "Config": cfg_name,
            "RepoTags": [short(img.name.as_str())],
            "Layers": layer_paths
        }));
    }
    util::write_file(format!("{}/manifest.json", work).as_str(), serde_json::to_string_pretty(&Value::Array(manifests)).unwrap().as_str())?;
    util::write_file(format!("{}/oci-layout",work).as_str(),json!({"imageLayoutVersion":"1.0.0"}).to_string().as_str())?;
    util::write_file(format!("{}/index.json",work).as_str(),json!({"schemaVersion":2,"manifests":descriptors}).to_string().as_str())?;
    let to_stdout = out_path.is_empty() || out_path == "-";
    let mut c = Command::new("tar");
    c.env("COPYFILE_DISABLE", "1");
    if to_stdout {
        c.args(["-cf", "-", "-C", work, "."]);
    } else {
        c.args(["-cf", out_path, "-C", work, "."]);
    }
    match c.status() {
        Ok(s) if s.success() => Ok(()),
        Ok(_) => Err("tar failed while saving image archive".to_string()),
        Err(e) => Err(format!("cannot run tar: {}", e)),
    }
}

/// Imports images from a Docker (`manifest.json`) or OCI (`index.json`) tar archive (or stdin if empty / "-").
pub fn load_archive(in_path: &str) -> Result<Vec<String>, String> {
    util::make_dir(util::store_dir().as_str())?;
    util::make_dir(util::image_dir().as_str())?;
    let work = format!("{}/run/load-{}-{}", util::cache_dir(), std::process::id(), util::random_id());
    util::make_dir(work.as_str())?;
    let lock=std::fs::File::create(format!("{}/gc.lock",util::cache_dir())).map_err(|e|e.to_string())?;
    lock.lock().map_err(|e|e.to_string())?;
    let res = load_archive_inner(in_path, work.as_str());
    let _ = std::fs::remove_dir_all(std::path::Path::new(work.as_str()));
    res
}

fn blob_path(work: &str, id: &str) -> Result<String,String> {
    let path = layer::member(work, format!("blobs/sha256/{}",id).as_str())?;
    if std::crypto::sha256::file(path.as_str())? != id { return Err(format!("corrupt archive blob {}",id)); }
    Ok(path)
}

fn load_archive_inner(in_path: &str, work: &str) -> Result<Vec<String>, String> {
    layer::unpack_images(in_path, work)?;
    let mut loaded: Vec<String> = Vec::new();
    let docker_man = layer::member(work, "manifest.json")?;
    if util::exists(docker_man.as_str()) {
        let text = std::fs::read_to_string(docker_man.as_str()).map_err(|e| format!("cannot read manifest.json: {}", e))?;
        let arr: Value = serde_json::from_str(text.as_str()).map_err(|_| "manifest.json is not valid JSON".to_string())?;
        let Some(entries) = arr.as_array() else {
            return Err("manifest.json must be an array".to_string());
        };
        for item in entries {
            let cfg_rel = item["Config"].as_str().unwrap_or("");
            let cfg_text = std::fs::read_to_string(layer::member(work, cfg_rel)?).map_err(|e| format!("missing config: {}",e))?;
            let cfg_val: Value = serde_json::from_str(cfg_text.as_str()).map_err(|_| "invalid image config".to_string())?;
            let arch = cfg_val["architecture"].as_str().unwrap_or("arm64");
            let plat = platform(arch)?;
            let mut layer_ids: Vec<String> = Vec::new();
            if let Some(layers) = item["Layers"].as_array() {
                for l in layers {
                    let Some(lrel) = l.as_str() else { continue; };
                    let lpath = layer::member(work, lrel)?;
                    let id = std::crypto::sha256::file(lpath.as_str())?;
                    if let Some(want) = lrel.strip_prefix("blobs/sha256/") {
                        if want.len() == 64 && id != want { return Err("corrupt layer in archive".to_string()); }
                    }
                    let target = util::layer_path(id.as_str());
                    if !util::exists(target.as_str()) {
                        layer::convert(lpath.as_str(), target.as_str())?;
                    }
                    layer_ids.push(id);
                }
            }
            if layer_ids.is_empty() { return Err("image archive has no filesystem layers".to_string()); }
            let settings = settings_of(&cfg_val);
            let digest = format!("sha256:{}", std::crypto::sha256::str(cfg_text.as_str()));
            let mut tags = texts(&item["RepoTags"]);
            if tags.is_empty() {
                tags.push(format!("loaded:{}", &digest[7..19]));
            }
            for t in tags {
                let r = Reference::parse(t.as_str())?;
                let img = Image {
                    name: r.full(),
                    platform: plat.clone(),
                    digest: digest.clone(),
                    layers: layer_ids.clone(),
                    settings: settings.clone(),
                    created: util::now(),
                    built: true,
                    repo_digests: Vec::new(),
                };
                save(&img)?;
                loaded.push(short(img.name.as_str()));
            }
        }
        return Ok(loaded);
    }
    let oci_idx = layer::member(work, "index.json")?;
    if util::exists(oci_idx.as_str()) {
        let text = std::fs::read_to_string(oci_idx.as_str()).map_err(|e| format!("cannot read index.json: {}", e))?;
        let idx: Value = serde_json::from_str(text.as_str()).map_err(|_| "index.json is not valid JSON".to_string())?;
        let Some(mans) = idx["manifests"].as_array() else {
            return Err("index.json has no manifests".to_string());
        };
        let mut queue: Vec<(Value, String)> = Vec::new();
        for desc in mans {
            let t = desc["annotations"]["io.containerd.image.name"].as_str().or(desc["annotations"]["org.opencontainers.image.ref.name"].as_str()).unwrap_or("").to_string();
            queue.push((desc.clone(), t));
        }
        let mut qi: usize = 0;
        while qi < queue.len() {
            let (desc, inherited_tag) = queue[qi].clone();
            qi += 1;
            if desc["annotations"]["vnd.docker.reference.type"].as_str() == Some("attestation-manifest") || desc["platform"]["os"].as_str() == Some("unknown") { continue; }
            let mdig = desc["digest"].as_str().unwrap_or("");
            let mhex = hex(mdig)?;
            let mtext = std::fs::read_to_string(blob_path(work, mhex.as_str())?).map_err(|e| format!("missing manifest blob: {}", e))?;
            let mval: Value = serde_json::from_str(mtext.as_str()).map_err(|_| "invalid OCI manifest blob".to_string())?;
            if let Some(sub) = mval["manifests"].as_array() {
                for sdesc in sub {
                    let st = sdesc["annotations"]["io.containerd.image.name"].as_str().or(sdesc["annotations"]["org.opencontainers.image.ref.name"].as_str()).unwrap_or("");
                    let tag = if !st.is_empty() { st.to_string() } else { inherited_tag.clone() };
                    queue.push((sdesc.clone(), tag));
                }
                continue;
            }
            let cdig = mval["config"]["digest"].as_str().unwrap_or("");
            let chex = hex(cdig)?;
            let ctext = std::fs::read_to_string(blob_path(work, chex.as_str())?).map_err(|e| e.to_string())?;
            let cval: Value = serde_json::from_str(ctext.as_str()).map_err(|_| "invalid OCI config".to_string())?;
            let arch = cval["architecture"].as_str().unwrap_or("arm64");
            let plat = platform(arch)?;
            let mut layer_ids: Vec<String> = Vec::new();
            if let Some(layers) = mval["layers"].as_array() {
                for l in layers {
                    let ldig = l["digest"].as_str().unwrap_or("");
                    let lhex = hex(ldig)?;
                    let lpath = blob_path(work, lhex.as_str())?;
                    let target = util::layer_path(lhex.as_str());
                    if !util::exists(target.as_str()) {
                        layer::convert(lpath.as_str(), target.as_str())?;
                    }
                    layer_ids.push(lhex);
                }
            }
            if layer_ids.is_empty() { return Err("OCI archive has no filesystem layers".to_string()); }
            let tag_name = if !inherited_tag.is_empty() { inherited_tag.as_str() } else { desc["annotations"]["io.containerd.image.name"].as_str().or(desc["annotations"]["org.opencontainers.image.ref.name"].as_str()).unwrap_or("") };
            let ref_str = if tag_name.is_empty() { format!("loaded:{}", &mhex[..12]) } else { tag_name.to_string() };
            let r = Reference::parse(ref_str.as_str())?;
            let img = Image {
                name: r.full(),
                platform: plat,
                digest: mdig.to_string(),
                layers: layer_ids,
                settings: settings_of(&cval),
                created: util::now(),
                built: true,
                repo_digests: Vec::new(),
            };
            save(&img)?;
            loaded.push(short(img.name.as_str()));
        }
        return Ok(loaded);
    }
    Err("archive has neither manifest.json nor index.json".to_string())
}

/// The image from the disk, or from its registry when it is not here.
pub fn need(name: &str, platform: &str, always: bool) -> Result<Image, String> {
    if let Some(i) = find(name, platform)? {
        if !always || i.built {
            touch(i.name.as_str(), i.platform.as_str());
            return Ok(i);
        }
    }
    pull(name, platform, false)
}

/// Removes what stopped or crashed runs left behind. Files that changed in the last ten minutes may belong to a running one.
pub fn sweep() -> u64 {
    sweep_in(util::cache_dir().as_str())
}

fn sweep_in(cache_dir: &str) -> u64 {
    let mut free: u64 = 0;
    let root = cache_dir.trim_end_matches('/');
    let dirs = [
        format!("{}/oci/rootfs", root),
        format!("{}/oci/blobs/sha256", root),
        format!("{}/images", root),
        format!("{}/build", root),
        format!("{}/boot", root),
        format!("{}/run", root),
    ];
    for d in dirs {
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

fn live_pid_file(name: &str) -> bool {
    if let Some(part) = name.split('-').nth(1) {
        if let Ok(pid) = part.parse::<i64>() {
            if pid > 1 && pid <= 2147483647 && util::alive(pid) {
                return true;
            }
        }
    }
    false
}

fn left_over(name: &str) -> bool {
    // The export and active leases stay untouched while their owner process is alive.
    if name.starts_with("build-") || name.starts_with("ctx-") || name.starts_with("use-") || name.starts_with("cp-") || name.starts_with("save-") || name.starts_with("load-") || name.starts_with("push-") || name.starts_with("bkreg-") {
        if live_pid_file(name) { return false; }
    }
    name.ends_with(".tmp") || name.ends_with(".swap") || name.ends_with(".log") || name.ends_with(".tar") || name.starts_with("ctx-") || name.starts_with("use-") || name.starts_with("cp-") || name.starts_with("save-") || name.starts_with("load-") || name.starts_with("push-") || name.starts_with("bkreg-")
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

#[derive(Clone, Debug, Default)]
pub struct Protected {
    pub images: Vec<String>,
    pub layers: Vec<String>,
    pub uncertain: bool,
}

#[derive(Clone, Debug, Default)]
pub struct GcOptions {
    pub all: bool,
    pub older_than: Option<u64>,
    pub max_size: Option<u64>,
}

fn parse_use_file(path: &str, out: &mut Protected) {
    let Ok(text) = std::fs::read_to_string(path) else {
        return;
    };
    for line in text.lines() {
        if let Some(v) = line.strip_prefix("image=") {
            if !v.is_empty() {
                out.images.push(v.to_string());
            }
        } else if let Some(v) = line.strip_prefix("layer=") {
            if !v.is_empty() {
                out.layers.push(v.to_string());
            }
        }
    }
}

fn read_live_uses(cache_dir: &str, out: &mut Protected) {
    let run_dir = format!("{}/run", cache_dir.trim_end_matches('/'));
    for f in util::files_in(run_dir.as_str()) {
        if !f.starts_with("use-") || !f.ends_with(".use") {
            continue;
        }
        let path = format!("{}/{}", run_dir, f);
        if live_pid_file(f.as_str()) {
            parse_use_file(path.as_str(), out);
        } else {
            let _ = std::fs::remove_file(path.as_str());
        }
    }
}

fn list_warm_containers(profile: &str) -> Result<Vec<(String, String)>, String> {
    let s = vm::Session {
        profile: profile.to_string()
    };
    let fd = s.open()?;
    let r = client::Request::new("list");
    r.send(fd);
    let ended = client::attend(fd, &client::Streams {
        input: false, tty: false, tar: -1, keep: true, signals: false, timeout_ms: util::rpc_timeout_ms()
    });
    util::close_fd(fd);
    let e = ended?;
    let mut out: Vec<(String, String)> = Vec::new();
    for l in String::from_utf8_lossy(&e.output).to_string().lines() {
        let p: Vec<String> = l.split('\t').map(|x| x.to_string()).collect::<Vec<String>>();
        if p.len() >= 4 {
            out.push((p[0].clone(), p[3].clone()));
        }
    }
    Ok(out)
}

/// Collects every image and layer currently used by live processes or running warm microVMs.
pub fn active_protected() -> Protected {
    let mut out = Protected::default();
    read_live_uses(util::cache_dir().as_str(), &mut out);
    for p in vm::profiles() {
        if vm::running(p.as_str()).is_some() {
            match list_warm_containers(p.as_str()) {
                Ok(rows) => {
                    let mut alive_names: Vec<String> = Vec::new();
                    for (cname, img) in rows {
                        alive_names.push(cname.clone());
                        if !img.is_empty() {
                            out.images.push(img.clone());
                            if let Ok(r) = Reference::parse(img.as_str()) {
                                out.images.push(r.full());
                            }
                        }
                        let u = container_use_path(p.as_str(), cname.as_str());
                        if util::exists(u.as_str()) {
                            parse_use_file(u.as_str(), &mut out);
                        }
                    }
                    // Remove stale lease files for containers that already exited and disappeared.
                    let pdir = vm::profile_dir(p.as_str());
                    for f in util::files_in(pdir.as_str()) {
                        if let Some(rest) = f.strip_prefix("container-") {
                            if let Some(cname) = rest.strip_suffix(".use") {
                                if !alive_names.contains(&cname.to_string()) {
                                    let _ = std::fs::remove_file(format!("{}/{}", pdir, f).as_str());
                                }
                            }
                        }
                    }
                }
                Err(_) => {
                    out.uncertain = true;
                }
            }
        } else {
            let dir=vm::profile_dir(p.as_str());
            if util::exists(format!("{}/containers.ext",dir).as_str()) {
                for f in util::files_in(dir.as_str()) {
                    if f.starts_with("container-") && f.ends_with(".use") && util::exists(format!("{}/{}.json",dir,f.trim_end_matches(".use")).as_str()) {
                        parse_use_file(format!("{}/{}",dir,f).as_str(),&mut out);
                    }
                }
            } else {clear_profile_uses(p.as_str());}
        }
    }
    out
}

struct ImageEntry {
    path: String,
    filename: String,
    mtime: u64,
    image: Image,
    protected: bool,
    removed: bool,
}

struct BuildEntry {
    path: String,
    filename: String,
    mtime: u64,
    layer_id: String,
    removed: bool,
}

fn release_layer(id: &str, refcount: &mut HashMap<String, usize>, prot_layers: &HashMap<String, bool>, store_dir: &str, free: &mut u64, total_bytes: &mut u64) {
    if id.is_empty() || id == "empty-v1" {
        return;
    }
    let left = match refcount.get(id).copied() {
        Some(n) if n > 1 => {
            refcount.insert(id.to_string(), n - 1);
            n - 1
        }
        _ => {
            refcount.remove(id);
            0
        }
    };
    if left == 0 && !prot_layers.contains_key(id) {
        let p = format!("{}/{}.sqfs", store_dir, id);
        if util::exists(p.as_str()) {
            let sz = util::size_of(p.as_str());
            let _ = std::fs::remove_file(p.as_str());
            *free += sz;
            *total_bytes = (*total_bytes).saturating_sub(sz);
        }
    }
}

/// Evicts unreferenced layers first, then oldest-unused build-cache entries, and finally oldest-unused non-running images.
pub fn collect_in(cache_dir: &str, opts: &GcOptions, base_protected: &Protected) -> u64 {
    let root = cache_dir.trim_end_matches('/');
    if util::is_dir(root) {
        let _ = util::ensure_cache_dir_at(root);
    }
    let Ok(lock)=std::fs::File::create(format!("{}/gc.lock",root)) else {return 0;};
    if lock.lock().is_err() {return 0;}
    let mut free = sweep_in(root);
    let blobs = format!("{}/oci/blobs/sha256", root);
    for f in util::files_in(blobs.as_str()) {
        let path = format!("{}/{}", blobs, f);
        if !left_over(f.as_str()) && quiet_for(path.as_str(), 60) {
            free += util::size_of(path.as_str());
            let _ = std::fs::remove_file(path.as_str());
        }
    }
    let mut protected = base_protected.clone();
    read_live_uses(root, &mut protected);
    if protected.uncertain {
        return free;
    }
    if opts.all && !util::files_in(format!("{}/run",root).as_str()).iter().any(|f| f.starts_with("use-") && live_pid_file(f.as_str())) {
        let bc = format!("{}/build-cache", root);
        if util::is_dir(bc.as_str()) {
            free += util::disk_use(bc.as_str());
            let _ = std::fs::remove_dir_all(std::path::Path::new(bc.as_str()));
        }
    }
    let img_dir = format!("{}/images", root);
    let bld_dir = format!("{}/build", root);
    let str_dir = format!("{}/oci/rootfs", root);

    let mut prot_layers: HashMap<String, bool> = HashMap::new();
    for l in &protected.layers {
        prot_layers.insert(l.clone(), true);
    }
    let mut refcount: HashMap<String, usize> = HashMap::new();

    let mut images: Vec<ImageEntry> = Vec::new();
    for f in util::files_in(img_dir.as_str()) {
        if !f.ends_with(".json") {
            continue;
        }
        let p = format!("{}/{}", img_dir, f);
        let Some(img) = read_record(p.as_str()) else {
            continue;
        };
        let img_short = short(img.name.as_str());
        let is_prot = protected.images.contains(&img.name) || protected.images.contains(&img_short);
        for l in &img.layers {
            let c = refcount.get(l).copied().unwrap_or(0);
            refcount.insert(l.clone(), c + 1);
            if is_prot {
                prot_layers.insert(l.clone(), true);
            }
        }
        images.push(ImageEntry {
            mtime: util::mtime(p.as_str()).unwrap_or(img.created),
            path: p,
            filename: f,
            image: img,
            protected: is_prot,
            removed: false,
        });
    }

    let mut builds: Vec<BuildEntry> = Vec::new();
    for f in util::files_in(bld_dir.as_str()) {
        let p = format!("{}/{}", bld_dir, f);
        if opts.all {
            let _ = std::fs::remove_file(p.as_str());
        } else {
            let id = std::fs::read_to_string(p.as_str()).unwrap_or(String::new()).trim().to_string();
            if !id.is_empty() && id != "empty-v1" {
                let c = refcount.get(&id).copied().unwrap_or(0);
                refcount.insert(id.clone(), c + 1);
            }
            builds.push(BuildEntry {
                mtime: util::mtime(p.as_str()).unwrap_or(0),
                path: p,
                filename: f,
                layer_id: id,
                removed: false,
            });
        }
    }

    // Phase 1: always evict unreferenced layers first.
    let mut total_bytes: u64 = 0;
    for f in util::files_in(str_dir.as_str()) {
        if !f.ends_with(".sqfs") || f.starts_with("ctx-") || left_over(f.as_str()) {
            continue;
        }
        let p = format!("{}/{}", str_dir, f);
        let id = f.strip_suffix(".sqfs").unwrap_or(f.as_str()).to_string();
        let sz = util::size_of(p.as_str());
        if refcount.get(&id).copied().unwrap_or(0) == 0 && !prot_layers.contains_key(&id) {
            free += sz;
            let _ = std::fs::remove_file(p.as_str());
        } else {
            total_bytes += sz;
        }
    }

    // Phase 2: --older-than evicts stale build-cache entries first, then stale non-running images.
    if let Some(max_age) = opts.older_than {
        let now = util::now();
        for b in &mut builds {
            if !b.removed && now.saturating_sub(b.mtime) >= max_age {
                let _ = std::fs::remove_file(b.path.as_str());
                release_layer(b.layer_id.as_str(), &mut refcount, &prot_layers, str_dir.as_str(), &mut free, &mut total_bytes);
                b.removed = true;
            }
        }
        for im in &mut images {
            if !im.removed && !im.protected && now.saturating_sub(im.mtime) >= max_age {
                let _ = std::fs::remove_file(im.path.as_str());
                for l in &im.image.layers {
                    release_layer(l.as_str(), &mut refcount, &prot_layers, str_dir.as_str(), &mut free, &mut total_bytes);
                }
                im.removed = true;
            }
        }
    }

    // Phase 3: --max-size (or auto-prune) evicts oldest-unused build-cache entries first, then oldest-unused non-running images.
    if let Some(cap) = opts.max_size {
        if total_bytes > cap {
            builds.sort_by(|a, b| a.mtime.cmp(&b.mtime));
            for b in &mut builds {
                if total_bytes <= cap {
                    break;
                }
                if b.removed {
                    continue;
                }
                let _ = std::fs::remove_file(b.path.as_str());
                release_layer(b.layer_id.as_str(), &mut refcount, &prot_layers, str_dir.as_str(), &mut free, &mut total_bytes);
                b.removed = true;
            }
        }
        if total_bytes > cap {
            images.sort_by(|a, b| a.mtime.cmp(&b.mtime));
            for im in &mut images {
                if total_bytes <= cap {
                    break;
                }
                if im.removed || im.protected {
                    continue;
                }
                let _ = std::fs::remove_file(im.path.as_str());
                for l in &im.image.layers {
                    release_layer(l.as_str(), &mut refcount, &prot_layers, str_dir.as_str(), &mut free, &mut total_bytes);
                }
                im.removed = true;
            }
        }
    }

    free
}

pub fn collect_with(opts: &GcOptions) -> Result<u64, String> {
    let p = active_protected();
    if p.uncertain {
        return Err("a warm microVM is running and did not answer; stop it first: linack stop --all".to_string());
    }
    Ok(collect_in(util::cache_dir().as_str(), opts, &p))
}

/// Deletes layers that no image uses, with `everything` the build cache, too. Returns the space that became free.
pub fn collect(everything: bool) -> u64 {
    let p = active_protected();
    collect_in(util::cache_dir().as_str(), &GcOptions {
        all: everything, older_than: None, max_size: None
    }, &p)
}

pub fn maybe_auto_prune_in(cache_dir: &str, cap: u64, keep_image: Option<&str>, base_protected: &Protected, now: u64) -> u64 {
    if cap == 0 {
        return 0;
    }
    let root = cache_dir.trim_end_matches('/');
    let run_dir = format!("{}/run", root);
    let stamp = format!("{}/last-prune", run_dir);
    if let Some(ts) = util::mtime(stamp.as_str()) {
        if now.saturating_sub(ts) < AUTO_PRUNE_INTERVAL_SECS {
            return 0;
        }
    }
    if util::is_dir(root) {
        let _ = util::ensure_cache_dir_at(root);
    }
    let _ = util::make_dir(run_dir.as_str());
    let _ = util::write_file(stamp.as_str(), format!("{}\n", now).as_str());
    let _ = util::set_mtime(stamp.as_str(), now);
    let mut prot = base_protected.clone();
    if let Some(img) = keep_image {
        if !img.is_empty() {
            prot.images.push(img.to_string());
        }
    }
    collect_in(root, &GcOptions {
        all: false, older_than: None, max_size: Some(cap)
    }, &prot)
}

/// Throttled automatic cache size-cap enforcement (LINACK_MAX_CACHE_BYTES, default 4 GiB, 0 disables).
pub fn maybe_auto_prune(keep_image: Option<&str>) -> u64 {
    let cap = max_cache_bytes();
    if cap == 0 {
        return 0;
    }
    let stamp = format!("{}/run/last-prune", util::cache_dir());
    let now = util::now();
    if let Some(ts) = util::mtime(stamp.as_str()) {
        if now.saturating_sub(ts) < AUTO_PRUNE_INTERVAL_SECS {
            return 0;
        }
    }
    let p = active_protected();
    maybe_auto_prune_in(util::cache_dir().as_str(), cap, keep_image, &p, now)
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
fn login_header_and_auth() {
    let h = "Bearer realm=\"https://auth.example/token\",service=\"reg\"";
    assert_eq!(quoted(h, "realm"), "https://auth.example/token".to_string());
    assert_eq!(quoted(h, "scope"), String::new());
    assert_eq!(normalize_server("docker.io"), "registry-1.docker.io".to_string());
    assert_eq!(normalize_server("https://ghcr.io/v2/"), "ghcr.io".to_string());
    let b64 = util::base64_encode(&"user:secret".to_string().into_bytes());
    assert_eq!(decode_basic_auth(b64.as_str()), Some(("user".to_string(), "secret".to_string())));
    assert!(util::is_loopback_host("localhost:5000"));
    assert!(!util::is_loopback_host("localhost:5000@example.org"));
}

#[test]
fn gc_evicts_orphans_then_build_cache_then_oldest_images() {
    let dir = format!("{}/linack-gc-{}", std::env::temp_dir().display(), util::random_id());
    let root = dir.as_str();
    let str_dir = format!("{}/oci/rootfs", root);
    let img_dir = format!("{}/images", root);
    let bld_dir = format!("{}/build", root);
    std::fs::create_dir_all(str_dir.as_str()).unwrap();
    std::fs::create_dir_all(img_dir.as_str()).unwrap();
    std::fs::create_dir_all(bld_dir.as_str()).unwrap();

    let make_layer = |id: &str, bytes: usize| {
        let p = format!("{}/{}.sqfs", str_dir, id);
        let data: Vec<u8> = vec![0u8; bytes];
        std::fs::write(p.as_str(), &data).unwrap();
        p
    };
    let make_image = |name: &str, layers: Vec<String>, mtime_secs: u64| {
        let im = Image {
            name: name.to_string(), platform: "linux/arm64".to_string(), digest: "sha256:0000".to_string(), layers: layers, settings: Settings::default(), created: mtime_secs, built: false, repo_digests: Vec::new()
        };
        let flat = name.replace("/", "+").replace("@", "+").replace(":", "=");
        let p = format!("{}/{},arm64.json", img_dir, flat);
        util::write_file(p.as_str(), serde_json::to_string_pretty(&im).unwrap().as_str()).unwrap();
        assert!(util::set_mtime(p.as_str(), mtime_secs));
        p
    };

    let now = util::now();
    // Orphan layer (1000 B), build cache layers (1000 B old, 1000 B new), two images sharing base (1000 B) + unique (1000 B each)
    let orphan = make_layer("orphan1", 1000);
    let b_old = make_layer("build_old", 1000);
    let b_new = make_layer("build_new", 1000);
    let shared = make_layer("shared_base", 1000);
    let img1_u = make_layer("img1_unique", 1000);
    let img2_u = make_layer("img2_unique", 1000);

    let b1_path = format!("{}/k_old", bld_dir);
    let b2_path = format!("{}/k_new", bld_dir);
    util::write_file(b1_path.as_str(), "build_old").unwrap();
    util::write_file(b2_path.as_str(), "build_new").unwrap();
    assert!(util::set_mtime(b1_path.as_str(), now - 7200));
    assert!(util::set_mtime(b2_path.as_str(), now - 600));

    let im1_path = make_image("docker.io/library/oldimg:1", vec!["shared_base".to_string(), "img1_unique".to_string()], now - 3600);
    let im2_path = make_image("docker.io/library/newimg:1", vec!["shared_base".to_string(), "img2_unique".to_string()], now - 60);

    // 1. Plain orphan collect frees ONLY orphan1 (1000 B) and emits CACHEDIR.TAG
    let freed1 = collect_in(root, &GcOptions::default(), &Protected::default());
    assert_eq!(freed1, 1000);
    assert!(!util::exists(orphan.as_str()));
    assert!(util::exists(b_old.as_str()));
    assert!(util::exists(format!("{}/CACHEDIR.TAG", root).as_str()));

    // 2. --max-size 4000 (currently 5000 B): evicts ONLY oldest build-cache entry (build_old)
    let freed2 = collect_in(root, &GcOptions { all: false, older_than: None, max_size: Some(4000) }, &Protected::default());
    assert_eq!(freed2, 1000);
    assert!(!util::exists(b_old.as_str()));
    assert!(util::exists(b_new.as_str()));
    assert!(util::exists(im1_path.as_str()));

    // 3. --max-size 2500 (currently 4000 B): evicts remaining build_new (1000 B) AND oldest image oldimg (1000 B unique), keeping shared_base + newimg (2000 B)
    let freed3 = collect_in(root, &GcOptions { all: false, older_than: None, max_size: Some(2500) }, &Protected::default());
    assert_eq!(freed3, 2000);
    assert!(!util::exists(b_new.as_str()));
    assert!(!util::exists(im1_path.as_str()));
    assert!(!util::exists(img1_u.as_str()));
    assert!(util::exists(shared.as_str()));
    assert!(util::exists(img2_u.as_str()));
    assert!(util::exists(im2_path.as_str()));

    let _ = std::fs::remove_dir_all(std::path::Path::new(root));
}

#[test]
fn gc_older_than_and_running_container_protection() {
    let dir = format!("{}/linack-prot-{}", std::env::temp_dir().display(), util::random_id());
    let root = dir.as_str();
    let str_dir = format!("{}/oci/rootfs", root);
    let img_dir = format!("{}/images", root);
    let bld_dir = format!("{}/build", root);
    let run_dir = format!("{}/run", root);
    std::fs::create_dir_all(str_dir.as_str()).unwrap();
    std::fs::create_dir_all(img_dir.as_str()).unwrap();
    std::fs::create_dir_all(bld_dir.as_str()).unwrap();
    std::fs::create_dir_all(run_dir.as_str()).unwrap();

    let make_layer = |id: &str, bytes: usize| {
        let p = format!("{}/{}.sqfs", str_dir, id);
        let data: Vec<u8> = vec![0u8; bytes];
        std::fs::write(p.as_str(), &data).unwrap();
        p
    };
    let make_image = |name: &str, layers: Vec<String>, mtime_secs: u64| {
        let im = Image {
            name: name.to_string(), platform: "linux/arm64".to_string(), digest: "sha256:0000".to_string(), layers: layers, settings: Settings::default(), created: mtime_secs, built: false, repo_digests: Vec::new()
        };
        let flat = name.replace("/", "+").replace("@", "+").replace(":", "=");
        let p = format!("{}/{},arm64.json", img_dir, flat);
        util::write_file(p.as_str(), serde_json::to_string_pretty(&im).unwrap().as_str()).unwrap();
        assert!(util::set_mtime(p.as_str(), mtime_secs));
        p
    };

    let now = util::now();
    let l_run = make_layer("running_l", 2000);
    let l_lease = make_layer("leased_l", 2000);
    let l_stale = make_layer("stale_l", 2000);
    let l_fresh = make_layer("fresh_l", 2000);
    let l_bc_old = make_layer("bc_old", 1500);

    let im_run = make_image("docker.io/library/running:1", vec!["running_l".to_string()], now - 10 * 86400);
    let im_stale = make_image("docker.io/library/stale:1", vec!["stale_l".to_string()], now - 10 * 86400);
    let im_fresh = make_image("docker.io/library/fresh:1", vec!["fresh_l".to_string()], now - 60);

    let bc = format!("{}/oldkey", bld_dir);
    util::write_file(bc.as_str(), "bc_old").unwrap();
    assert!(util::set_mtime(bc.as_str(), now - 10 * 86400));

    // Active live-PID lease protecting leased_l even without an image manifest
    let use_live = format!("{}/use-{}-live.use", run_dir, std::process::id());
    util::write_file(use_live.as_str(), "layer=leased_l\n").unwrap();

    // Running container uses running:1
    let prot = Protected {
        images: vec!["running:1".to_string()],
        layers: Vec::new(),
        uncertain: false,
    };

    // --older-than 7d: evicts stale:1 and bc_old, keeps fresh:1, running:1, and leased_l
    let freed = collect_in(root, &GcOptions { all: false, older_than: Some(7 * 86400), max_size: None }, &prot);
    assert_eq!(freed, 3500);
    assert!(!util::exists(im_stale.as_str()));
    assert!(!util::exists(l_stale.as_str()));
    assert!(!util::exists(l_bc_old.as_str()));
    assert!(util::exists(im_fresh.as_str()));
    assert!(util::exists(l_fresh.as_str()));
    assert!(util::exists(im_run.as_str()));
    assert!(util::exists(l_run.as_str()));
    assert!(util::exists(l_lease.as_str()));

    // Even --max-size 0 NEVER deletes running:1 or leased_l
    let freed2 = collect_in(root, &GcOptions { all: false, older_than: None, max_size: Some(0) }, &prot);
    assert_eq!(freed2, 2000);
    assert!(!util::exists(im_fresh.as_str()));
    assert!(util::exists(im_run.as_str()));
    assert!(util::exists(l_run.as_str()));
    assert!(util::exists(l_lease.as_str()));

    let _ = std::fs::remove_dir_all(std::path::Path::new(root));
}

#[test]
fn auto_prune_enforces_cap_throttles_and_respects_zero_disable() {
    let dir = format!("{}/linack-auto-{}", std::env::temp_dir().display(), util::random_id());
    let root = dir.as_str();
    let str_dir = format!("{}/oci/rootfs", root);
    let img_dir = format!("{}/images", root);
    std::fs::create_dir_all(str_dir.as_str()).unwrap();
    std::fs::create_dir_all(img_dir.as_str()).unwrap();

    let make_layer = |id: &str, bytes: usize| {
        let p = format!("{}/{}.sqfs", str_dir, id);
        let data: Vec<u8> = vec![0u8; bytes];
        std::fs::write(p.as_str(), &data).unwrap();
        p
    };
    let make_image = |name: &str, layers: Vec<String>, mtime_secs: u64| {
        let im = Image {
            name: name.to_string(), platform: "linux/arm64".to_string(), digest: "sha256:0000".to_string(), layers: layers, settings: Settings::default(), created: mtime_secs, built: false, repo_digests: Vec::new()
        };
        let flat = name.replace("/", "+").replace("@", "+").replace(":", "=");
        let p = format!("{}/{},arm64.json", img_dir, flat);
        util::write_file(p.as_str(), serde_json::to_string_pretty(&im).unwrap().as_str()).unwrap();
        assert!(util::set_mtime(p.as_str(), mtime_secs));
        p
    };

    let now = util::now();
    let l1 = make_layer("a1", 3000);
    let l2 = make_layer("a2", 3000);
    let _im1 = make_image("docker.io/library/one:1", vec!["a1".to_string()], now - 500);
    let _im2 = make_image("docker.io/library/two:1", vec!["a2".to_string()], now - 10);

    // cap == 0 disables auto-prune
    assert_eq!(maybe_auto_prune_in(root, 0, Some("docker.io/library/two:1"), &Protected::default(), now), 0);
    assert!(util::exists(l1.as_str()) && util::exists(l2.as_str()));

    // cap == 3500 evicts oldest image one:1 while keeping just-created two:1
    let freed = maybe_auto_prune_in(root, 3500, Some("docker.io/library/two:1"), &Protected::default(), now);
    assert_eq!(freed, 3000);
    assert!(!util::exists(l1.as_str()));
    assert!(util::exists(l2.as_str()));

    // Adding another orphan immediately after is throttled within 60s
    let l3 = make_layer("a3", 4000);
    let _im3 = make_image("docker.io/library/three:1", vec!["a3".to_string()], now - 100);
    assert_eq!(maybe_auto_prune_in(root, 3500, Some("docker.io/library/two:1"), &Protected::default(), now + 10), 0);
    assert!(util::exists(l3.as_str()));

    // After 60s throttle expires, auto-prune runs again
    let freed2 = maybe_auto_prune_in(root, 3500, Some("docker.io/library/two:1"), &Protected::default(), now + 65);
    assert_eq!(freed2, 4000);
    assert!(!util::exists(l3.as_str()));
    assert!(util::exists(l2.as_str()));

    let _ = std::fs::remove_dir_all(std::path::Path::new(root));
}
