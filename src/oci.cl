// SPDX-License-Identifier: Apache-2.0
// Images: names, records on the disk, private registry auth, pull/push/tag/save/load/inspect.

use std::collections::HashMap;
use std::os::fd::AsRawFd;
use std::process:: {
    Command, Stdio
};
use serde_json:: {
    json, Value
};
use crate::boot;
use crate::layer;
use crate::util;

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

pub fn login(server: &str, user: &str, pass: &str) -> Result<String, String> {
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
    save_credentials(host.as_str(), user, pass)?;
    Ok(host)
}

// ---- HTTP client ----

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
    let creds = lookup_credentials(host.as_str());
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

    fn blob(&self, digest: &str, to: &str) -> Result<(), String> {
        boot::fetch_with(format!("{}/{}/blobs/{}", self.base, self.path, digest).as_str(), &self.auth, hex(digest)?.as_str(), to, self.allow_http, self.cacert.as_str())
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
        "architecture": arch,
        "os": "linux",
        "config": cfg,
        "rootfs": {
            "type": "layers",
            "diff_ids": diff_ids
        }
    })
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

fn fetch_layer(base: String, path: String, auth: Vec<String>, allow_http: bool, cacert: String, digest: String) -> Result<(), String> {
    let id = hex(digest.as_str())?;
    let done = util::layer_path(id.as_str());
    if util::exists(done.as_str()) {
        return Ok(());
    }
    let r = Registry {
        base: base, path: path, auth: auth, allow_http: allow_http, cacert: cacert
    };
    let packed = util::partial(format!("{}/{}", util::blob_dir(), id).as_str());
    r.blob(digest.as_str(), packed.as_str())?;
    let made = layer::convert(packed.as_str(), done.as_str());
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
    let reg = connect_for(&r, "pull")?;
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
    let mut ids: Vec<String> = Vec::new();
    let mut jobs: Vec<std::thread::JoinHandle<Result<(), String>>> = Vec::new();
    let mut failed = String::new();
    if let Some(list) = m["layers"].as_array() {
        for l in list {
            let digest = l["digest"].as_str().unwrap_or("").to_string();
            let id = hex(digest.as_str())?;
            if !ids.contains(&id) {
                let (b, p, a, ah, ca) = (reg.base.clone(), reg.path.clone(), reg.auth.clone(), reg.allow_http, reg.cacert.clone());
                if jobs.len() >= 4 {
                    let j = jobs.remove(0);
                    if let Err(e) = j.join().unwrap_or(Err("a download stopped".to_string())) {
                        failed = e;
                    }
                }
                jobs.push(std::thread::spawn(move || fetch_layer(b, p, a, ah, ca, digest)));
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
    if ids.is_empty() { return Err("image has no filesystem layers".to_string()); }
    let image = Image {
        name: r.full(), platform: platform.to_string(), digest: top, layers: ids, settings: settings_of(&config), created: util::now(), built: false
    };
    save(&image)?;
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
    let r = Reference::parse(name)?;
    let Some(img) = find_any(name, want_platform)? else {
        return Err(format!("there is no local image {}", name));
    };
    if !quiet {
        eprintln!("linack: pushing {} ({})", short(r.full().as_str()), img.platform);
    }
    let reg = connect_for(&r, "pull,push")?;
    let work = format!("{}/run/push-{}", util::cache_dir(), util::random_id());
    util::make_dir(work.as_str())?;
    let res = push_inner(&reg, &r, &img, work.as_str(), quiet);
    let _ = std::fs::remove_dir_all(std::path::Path::new(work.as_str()));
    res
}

fn push_inner(reg: &Registry, r: &Reference, img: &Image, work: &str, quiet: bool) -> Result<String, String> {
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
    let tag_ref = if r.tag.is_empty() { "latest" } else { r.tag.as_str() };
    let server_digest = reg.put_manifest(tag_ref, man_path.as_str(), "application/vnd.oci.image.manifest.v1+json")?;
    let final_digest = if server_digest.is_empty() {
        format!("sha256:{}", std::crypto::sha256::str(man_str.as_str()))
    } else {
        server_digest
    };
    Ok(final_digest)
}

/// Exports one or more local images to a Docker/OCI tar archive (or stdout if `out_path` is empty / "-").
pub fn save_archive(names: &Vec<String>, out_path: &str, want_platform: &str) -> Result<(), String> {
    if names.is_empty() {
        return Err("save needs at least one image name".to_string());
    }
    let work = format!("{}/run/save-{}", util::cache_dir(), util::random_id());
    util::make_dir(format!("{}/blobs/sha256", work).as_str())?;
    let res = save_archive_inner(names, out_path, want_platform, work.as_str());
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
    let work = format!("{}/run/load-{}", util::cache_dir(), util::random_id());
    util::make_dir(work.as_str())?;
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
        for desc in mans {
            let mdig = desc["digest"].as_str().unwrap_or("");
            let mhex = hex(mdig)?;
            let mtext = std::fs::read_to_string(blob_path(work, mhex.as_str())?).map_err(|e| format!("missing manifest blob: {}", e))?;
            let mval: Value = serde_json::from_str(mtext.as_str()).map_err(|_| "invalid OCI manifest blob".to_string())?;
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
            let tag_name = desc["annotations"]["org.opencontainers.image.ref.name"].as_str().unwrap_or("");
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
    if name.starts_with("build-") || name.starts_with("ctx-") {
        if let Some(part) = name.split('-').nth(1) {
            if let Ok(pid) = part.parse::<i64>() {
                if pid > 1 && pid <= 2147483647 && util::alive(pid) { return false; }
            }
        }
    }
    name.ends_with(".tmp") || name.ends_with(".swap") || name.ends_with(".log") || name.ends_with(".tar") || name.starts_with("ctx-") || name.starts_with("cp-") || name.starts_with("save-") || name.starts_with("load-") || name.starts_with("push-")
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
    if everything {
        let bc = util::build_cache_dir();
        if util::is_dir(bc.as_str()) {
            free += util::disk_use(bc.as_str());
            let _ = std::fs::remove_dir_all(std::path::Path::new(bc.as_str()));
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
