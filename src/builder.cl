// SPDX-License-Identifier: Apache-2.0
// Builds an image from a Dockerfile. Each RUN and COPY runs in the microVM on top of the layers so far; what it wrote becomes a layer.

use std::collections::HashMap;
use std::os::fd::AsRawFd;
use std::os::unix::fs::PermissionsExt;
use crate::client:: {
    attend, Request, Streams
};
use crate::layer;
use crate::oci;
use crate::oci::Image;
use crate::util;
use crate::vm;
use crate::vm::Session;

#[derive(Clone, Debug, Default)]
pub struct Options {
    pub import:Vec<String>,pub export:Vec<String>,pub ssh:Vec<String>, pub secrets: Vec<String>, pub context: String, pub file: String, pub tags: Vec<String>, pub platform: String, pub target: String, pub args: Vec<String>, pub no_cache: bool, pub pull: bool, pub quiet: bool, pub shape: vm::Shape
}

#[derive(Clone, Debug)]
pub struct Step {
    pub body: Option<String>, pub line: i64, pub word: String, pub flags: Vec<String>, pub rest: String
}

#[derive(Clone, Debug)]
struct Stage {
    name: String, from: String, platform: String, steps: Vec<Step>
}

/// Joins continued lines, drops comments and splits each instruction into its word, its `--flags` and the rest.
pub fn parse(text: &str) -> Result<Vec<Step>, String> {
    let mut out: Vec<Step> = Vec::new();
    let mut escape="\\";
    let mut whole = String::new();
    let mut from: i64 = 0;
    let mut n: i64 = 0;
    let lines: Vec<String> = text.lines().map(|x| x.to_string()).collect();
    while (n as usize) < lines.len() {
        let raw = &lines[n as usize];
        n += 1;
        let line = raw.trim_end().to_string();
        let bare = line.trim_start().to_string();
        if out.is_empty() && whole.is_empty() && bare.starts_with("#") {
            if let Some((key,value))=bare[1..].trim().split_once('=') {
                if key.trim().eq_ignore_ascii_case("escape") { escape=match value.trim() {"`"=>"`", "\\"=>"\\", _=>return Err("invalid escape directive".to_string())}; }
            }
        }
        if bare.starts_with("#") || (bare.is_empty() && whole.is_empty()) {
            continue;
        }
        if whole.is_empty() {
            from = n;
        }
        if line.ends_with(escape) {
            whole.push_str(&line[..(line.len() - 1)]);
            continue;
        }
        whole.push_str(line.as_str());
        let mut step = split_step(whole.trim(), from)?;
        if (step.word == "RUN" || step.word == "COPY") && step.rest.starts_with("<<") {
            let strip = step.rest.starts_with("<<-");
            let tokens = words(step.rest.as_str());
            let marker = tokens[0][if strip { 3 } else { 2 }..].to_string();
            if marker.is_empty() { return Err(format!("line {}: empty here-document delimiter", from)); }
            let mut body = String::new();
            loop {
                if n as usize >= lines.len() { return Err(format!("line {}: missing {}", from, marker)); }
                let raw = &lines[n as usize]; n += 1;
                let part = if strip { raw.trim_start_matches('\t') } else { raw.as_str() };
                if part == marker { break; }
                body.push_str(part); body.push('\n');
            }
            if step.word == "RUN" {
                step.rest = if tokens.len() == 1 { body } else { format!("{}\n{}{}\n", step.rest, body, marker) };
            } else { step.body = Some(body); }
        }
        out.push(step);
        whole = String::new();
    }
    if !whole.trim().is_empty() {
        out.push(split_step(whole.trim(), from)?);
    }
    Ok(out)
}

fn split_step(text: &str, line: i64) -> Result<Step, String> {
    let (word, rest) = match text.split_once(|c: char| c == ' ' || c == '\t') {
        Some((a, b)) => (a.to_string(), b.trim().to_string()), None => (text.to_string(), String::new())
    };
    let word = word.to_uppercase();
    let mut rest = rest;
    let mut flags: Vec<String> = Vec::new();
    while (word == "FROM" || word == "COPY" || word == "ADD" || word == "HEALTHCHECK" || word == "RUN") && rest.starts_with("--") {
        let mut quote=' '; let mut escaped=false; let mut end=0;
        for ch in rest.chars() {
            if escaped { escaped=false; }
            else if ch=='\\' { escaped=true; }
            else if quote!=' ' { if ch==quote {quote=' ';} }
            else if ch=='"' || ch=='\'' { quote=ch; }
            else if ch==' ' || ch=='\t' {break;}
            end+=ch.len_utf8();
        }
        if quote!=' ' || escaped {return Err(format!("line {}: unterminated flag",line));}
        flags.push(words(&rest[..end])[0].clone());
        rest=rest[end..].trim().to_string();
    }
    if rest.is_empty() {
        return Err(format!("line {}: {} needs a value", line, word));
    }
    Ok(Step {
        body: None, line: line, word: word, flags: flags, rest: rest
    })
}

/// Puts variables into a text: `$A`, `${A}`, `${A:-other}` and `${A:+other}`; `\$` is a dollar sign.
pub fn expand(text: &str, vars: &HashMap<String, String>) -> String {
    let c: Vec<char> = text.chars().collect();
    let mut out = String::new();
    let mut i: usize = 0;
    while i < c.len() {
        if c[i] == '\\' && i + 1 < c.len() && c[i + 1] == '$' {
            out.push('$');
            i += 2;
            continue;
        }
        if c[i] != '$' || i + 1 >= c.len() {
            out.push(c[i]);
            i += 1;
            continue;
        }
        let braces = c[i + 1] == '{';
        let mut j = if braces {
            i + 2
        } else {
            i + 1
        };
        let mut name = String::new();
        while j < c.len() && (c[j].is_ascii_alphanumeric() || c[j] == '_') {
            name.push(c[j]);
            j += 1;
        }
        if name.is_empty() {
            out.push('$');
            i += 1;
            continue;
        }
        let value = match vars.get(&name) {
            Some(v) => v.clone(), None => String::new()
        };
        if !braces {
            out.push_str(value.as_str());
            i = j;
            continue;
        }
        let mut other = String::new();
        let mut depth: i64 = 0;
        while j < c.len() && (c[j] != '}' || depth > 0) {
            if c[j] == '{' {
                depth += 1;
            } if c[j] == '}' {
                depth -= 1;
            } other.push(c[j]);
            j += 1;
        }
        if other.starts_with(":-") {
            out.push_str(if value.is_empty() {
                expand(&other[2..], vars)
            } else {
                value
            }.as_str());
        }
        else if other.starts_with(":+") {
            if !value.is_empty() {
                out.push_str(expand(&other[2..], vars).as_str());
            }
        }
        else {
            out.push_str(value.as_str());
        }
        i = j + 1;
    }
    out
}

/// Words as a shell would split them, without the quotes.
pub fn words(text: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut now = String::new();
    let mut any = false;
    let mut quote = ' ';
    let mut slash = false;
    for c in text.chars() {
        if slash {
            if quote != ' ' && c != quote && c != '\\' {
                now.push('\\');
            } now.push(c);
            slash = false;
            any = true;
            continue;
        }
        if c == '\\' && quote != '\'' {
            slash = true;
            continue;
        }
        if quote != ' ' {
            if c == quote {
                quote = ' ';
            } else {
                now.push(c);
            } continue;
        }
        if c == '"' || c == '\'' {
            quote = c;
            any = true;
            continue;
        }
        if c == ' ' || c == '\t' {
            if any {
                out.push(now);
                now = String::new();
                any = false;
            } continue;
        }
        now.push(c);
        any = true;
    }
    if slash {
        now.push('\\');
    }
    if any {
        out.push(now);
    }
    out
}

/// `["a", "b"]`, or None for the shell form.
fn exec_form(rest: &str) -> Option<Vec<String>> {
    if !rest.starts_with("[") {
        return None;
    }
    let v: Result<Vec<String>, serde_json::Error> = serde_json::from_str(rest);
    v.ok()
}

/// Pattern of a `.dockerignore` line against a path: `*` and `?` stay within one part, `**` does not.
pub fn matches(pattern: &str, path: &str) -> bool {
    let p: Vec<String> = pattern.split('/').map(|s| s.to_string()).collect::<Vec<String>>();
    let q: Vec<String> = path.split('/').map(|s| s.to_string()).collect::<Vec<String>>();
    parts_match(&p, 0, &q, 0)
}

fn parts_match(p: &Vec<String>, i: usize, q: &Vec<String>, j: usize) -> bool {
    if i == p.len() {
        return j == q.len();
    }
    if p[i] == "**" {
        let mut k = j;
        while k <= q.len() {
            if parts_match(p, i + 1, q, k) {
                return true;
            } k += 1;
        }
        return false;
    }
    if j == q.len() {
        return false;
    }
    let a: Vec<char> = p[i].chars().collect();
    let b: Vec<char> = q[j].chars().collect();
    part_match(&a, 0, &b, 0) && parts_match(p, i + 1, q, j + 1)
}

fn part_match(a:&Vec<char>,start:usize,b:&Vec<char>,offset:usize)->bool {
    // Remember just the most recent star, rather than recursing for every
    // possible length. Bracket classes and escapes follow filepath.Match.
    let mut i=start;let mut j=offset;let mut star=0;let mut retry=0;
    while j<b.len() {
        let mut ok=false;
        if i<a.len() {
            if a[i]=='*' {i+=1;star=i;retry=j;continue;}
            if a[i]=='[' {
                let mut k=i+1;let mut hit=false;
                let no=k<a.len() && a[k]=='^';if no {k+=1;}
                while k<a.len() && a[k]!=']' {
                    if k+2<a.len() && a[k+1]=='-' && a[k+2]!=']' {
                        if a[k]<=b[j] && a[k+2]>=b[j] {hit=true;} k+=3;
                    } else {if a[k]==b[j] {hit=true;} k+=1;}
                }
                if k<a.len() && hit!=no {i=k;ok=true;}
            } else if a[i]=='\\' && i+1<a.len() {i+=1;ok=a[i]==b[j];}
            else {ok=a[i]=='?' || a[i]==b[j];}
        }
        if ok {i+=1;j+=1;continue;}
        if star==0 {return false;}
        retry+=1;j=retry;i=star;
    }
    while i<a.len() && a[i]=='*' {i+=1;}
    i==a.len()
}

fn ignored(path: &str, rules: &Vec<String>) -> bool {
    let mut hit = false;
    for r in rules {
        let no = r.starts_with("!");
        let p = if no {
            r[1..].to_string()
        } else {
            r.clone()
        };
        let mut at = path.to_string();
        loop {
            if matches(p.as_str(), at.as_str()) {
                hit = !no;
                break;
            }
            match at.rsplit_once('/') {
                Some((a, _)) => {
                    at = a.to_string();
                } None => {
                    break;
                }
            }
        }
    }
    hit
}

fn ignore_rules(context: &str, file: &str) -> Vec<String> {
    let specific=format!("{}.dockerignore", file);
    let mut text = std::fs::read_to_string(specific.as_str()).unwrap_or(String::new());
    if !util::exists(specific.as_str()) {
        text = std::fs::read_to_string(format!("{}/.dockerignore", context)).unwrap_or(String::new());
    }
    let mut out: Vec<String> = Vec::new();
    for l in text.trim_start_matches("\u{feff}").lines() {
        let t = l.trim().to_string();
        if t.is_empty() || t.starts_with("#") {
            continue;
        }
        let no = t.starts_with("!");
        let p = if no {
            t[1..].to_string()
        } else {
            t
        };
        let p = p.trim().trim_start_matches("./").trim_matches('/').to_string();
        if p=="." {continue;}
        if !p.is_empty() {
            out.push(if no {
                format!("!{}", p)
            } else {
                p
            });
        }
    }
    out
}

struct Entry {
    path: String, kind: i64, mode: i64, size: u64, mtime: i64, target: String
}

fn walk(context: &str, path: &str, rules: &Vec<String>, out: &mut Vec<Entry>) -> Result<(), String> {
    let full = if path.is_empty() {
        context.to_string()
    } else {
        format!("{}/{}", context, path)
    };
    let m = match std::fs::symlink_metadata(full.as_str()) {
        Ok(m) => m, Err(e) => {
            return Err(format!("COPY: {}: {}", path, e));
        }
    };
    let t = m.file_type();
    let mode = (m.permissions().mode() & 4095) as i64;
    let mtime = match m.modified() {
        Ok(x) => match x.duration_since(std::time::UNIX_EPOCH) {
            Ok(d) => d.as_secs() as i64, Err(_) => 0
        }, Err(_) => 0
    };
    let skip = !path.is_empty() && ignored(path, rules);
    if t.is_dir() {
        // A later rule may bring back something inside of an ignored folder.
        if skip && !rules.iter().any(|r| r.starts_with("!")) {
            return Ok(());
        }
        if !skip && !path.is_empty() {
            out.push(Entry {
                path: path.to_string(), kind: 1, mode: mode, size: 0, mtime: mtime, target: String::new()
            });
        }
        for f in util::files_in(full.as_str()) {
            walk(context, if path.is_empty() {
                f
            } else {
                format!("{}/{}", path, f)
            }.as_str(), rules, out)?;
        }
    } else if skip {
        return Ok(());
    }
    else if t.is_symlink() {
        let to = match std::fs::read_link(full.as_str()) {
            Ok(p) => p.display().to_string(), Err(e) => {
                return Err(format!("COPY: {}: {}", path, e));
            }
        };
        out.push(Entry {
            path: path.to_string(), kind: 3, mode: 511, size: 0, mtime: mtime, target: to
        });
    } else if t.is_file() {
        out.push(Entry {
            path: path.to_string(), kind: 2, mode: mode, size: m.len(), mtime: mtime, target: String::new()
        });
    }
    Ok(())
}

pub fn duration_ns(value: &str) -> Result<u64, String> {
    for (suffix, mul) in [("ns", 1.0), ("us", 1000.0), ("ms", 1000000.0), ("s", 1000000000.0), ("m", 60000000000.0), ("h", 3600000000000.0)] {
        if let Some(v) = value.strip_suffix(suffix) {
            let n = v.parse::<f64>().unwrap_or(-1.0);
            if n >= 0.0 { return Ok((n * mul) as u64); }
        }
    }
    Err(format!("invalid duration: {}", value))
}

fn healthcheck(step: &Step) -> Result<Option<oci::Healthcheck>, String> {
    if step.rest.to_uppercase() == "NONE" { return Ok(None); }
    let cmd = step.rest.strip_prefix("CMD ").ok_or("HEALTHCHECK requires CMD or NONE".to_string())?.trim();
    let mut hc = oci::Healthcheck::default();
    if let Some(args) = exec_form(cmd) {
        hc.test.push("CMD".to_string());
        for a in args { hc.test.push(a); }
    } else { hc.test = vec!["CMD-SHELL".to_string(), cmd.to_string()]; }
    for f in &step.flags {
        let (k, v) = f.split_once('=').ok_or(format!("bad HEALTHCHECK option {}", f))?;
        match k {
            "--interval" => hc.interval_ns = duration_ns(v)?,
            "--timeout" => hc.timeout_ns = duration_ns(v)?,
            "--start-period" => hc.start_period_ns = duration_ns(v)?,
            "--retries" => hc.retries = v.parse::<i64>().map_err(|_| "invalid retry count".to_string())?,
            _ => return Err(format!("unknown HEALTHCHECK option: {}", k))
        }
    }
    Ok(Some(hc))
}

struct Build {
    records:HashMap<String,String>, sockets:crate::net::Sockets, agents:HashMap<String,String>,
    shares: Vec<vm::Volume>, secrets: HashMap<String, String>, temp: Vec<String>, o: Options, session: Option<Session>, rules: Vec<String>, done: Vec<(String, Image)>, step: i64, steps: i64, lease: oci::Lease, leased: Vec<String>
}

impl Build {
    // Registry caches are regular OCI images with a key -> layer index
    // label. Import is explicit and scoped to this build, not a global scan.
    fn import_cache(&mut self,spec:&str)->Result<(),String> {
        let opts=crate::mount_options(spec);
        let name=opts.get("ref").map(|s|s.as_str()).unwrap_or(spec);
        let image=if spec.starts_with("type=local,") {
            let path=opts.get("source").ok_or("cache needs src".to_string())?;
            let names=oci::load_archive(format!("{}/cache.tar",path).as_str())?;
            if names.len()!=1 {return Err("expected one cache image".to_string());}
            oci::find(names[0].as_str(),self.o.platform.as_str())?.ok_or("cache platform mismatch".to_string())?
        } else {oci::pull(name,self.o.platform.as_str(),self.o.quiet)?};
        let label=image.settings.labels.get("org.linack.cache.v1").ok_or("not a Linack cache".to_string())?;
        let map:HashMap<String,usize>=serde_json::from_str(label.as_str()).map_err(|e|e.to_string())?;
        self.keep_layers(&image.layers);
        for (key,index) in map {
            if key.len()!=64 || !key.chars().all(|c|c.is_ascii_hexdigit()) || index>image.layers.len() {return Err("invalid cache record".to_string());}
            self.records.insert(key,if index==0 {String::new()}else{image.layers[index-1].clone()});
        }
        Ok(())
    }
    fn export_cache(&self,spec:&str)->Result<(),String> {
        let opts=crate::mount_options(spec);
        let local=spec.starts_with("type=local,");
        let name=if local {format!("linack-cache:{}",util::random_id())} else {opts.get("ref").cloned().unwrap_or(spec.to_string())};
        let mut img=Image::default();img.name=oci::Reference::parse(name.as_str())?.full();img.platform=self.o.platform.clone();img.created=util::now();img.built=true;
        let mut keys:Vec<String>=self.records.keys().cloned().collect();keys.sort();
        let mut map=HashMap::new();
        for key in keys {
            let id=&self.records[&key];
            let index=if id.is_empty(){0}else{if !img.layers.contains(id){img.layers.push(id.clone());} img.layers.iter().position(|x|x==id).unwrap()+1};
            map.insert(key,index);
        }
        if img.layers.is_empty(){img.layers.push(empty_layer()?);}
        let data=serde_json::to_string(&map).unwrap();
        img.digest=format!("sha256:{}",std::crypto::sha256::str(format!("{} {:?}",data,img.layers).as_str()));
        img.settings.labels.insert("org.linack.cache.v1".to_string(),data);
        oci::save(&img)?;
        if local {
            let dest=opts.get("target").ok_or("cache needs dest".to_string())?;
            util::make_dir(dest.as_str())?;
            let path=format!("{}/cache.tar",dest);let tmp=util::partial(path.as_str());
            let result=oci::save_archive(&vec![name.clone()],tmp.as_str(),self.o.platform.as_str());
            let _=oci::remove(name.as_str());result?;
            std::fs::rename(tmp,path).map_err(|e|e.to_string())?;
        } else {oci::push(name.as_str(),self.o.platform.as_str(),self.o.quiet)?;}
        Ok(())
    }
    fn keep_layers(&mut self, layers: &Vec<String>) {
        let mut added = false;
        for l in layers {
            if !l.is_empty() && !self.leased.contains(l) {
                self.leased.push(l.clone());
                added = true;
            }
        }
        if added {
            self.lease.update("", &self.leased);
        }
    }

    fn vm(&mut self) -> Result<Session, String> {
        if self.session.is_none() {
            self.session = Some(vm::cold_with_sockets(&self.o.shape, &self.shares,self.sockets.clone())?);
        }
        Ok(self.session.clone().unwrap())
    }

    /// Runs a request on `layers` and stores what it changed; empty when that is nothing.
    fn changed(&mut self, r: &mut Request, layers: &Vec<String>, what: &str) -> Result<String, String> {
        let s = self.vm()?;
        r.add("name", format!("build-{}", util::random_id()).as_str());
        r.add("host", "build");
        r.add("export", "1");
        for l in layers {
            r.add("layer", l.as_str());
        }
        export_layer(&s, r, what, self.o.quiet)
    }

    /// The files of the context that a COPY names: an id of their content, and a layer that holds them.
    fn context_layer(&mut self, sources: &Vec<String>) -> Result<(String, Vec<Entry>), String> {
        let context = self.o.context.clone();
        let mut entries: Vec<Entry> = Vec::new();
        for s in sources {
            let clean = layer::clean_path(s.as_str()).map_err(|_| format!("COPY cannot reach outside of the build folder: {}", s))?;
            let mut found: Vec<String> = Vec::new();
            if clean.contains("*") || clean.contains("?") || clean.contains("[") {
                glob(context.as_str(), "", &clean.split('/').map(|x| x.to_string()).collect::<Vec<String>>(), 0, &mut found);
            } else {
                found.push(clean.clone());
            }
            let before = entries.len();
            for f in &found {
                if let Some((parent, _)) = f.rsplit_once('/') {
                    let real = std::fs::canonicalize(format!("{}/{}",context,parent)).map_err(|e| e.to_string())?.display().to_string();
                    if real != context && !real.starts_with(format!("{}/", context).as_str()) { return Err(format!("COPY outside context: {}",f)); }
                }
                walk(context.as_str(), f.as_str(), &self.rules, &mut entries)?;
            }
            if entries.len() == before && !clean.is_empty() && !util::is_dir(format!("{}/{}", context, clean).as_str()) {
                return Err(format!("COPY: {} is not in the build folder, or .dockerignore leaves it out", s));
            }
            if entries.len() == before && !clean.is_empty() {
                entries.push(Entry {
                    path: clean, kind: 1, mode: 493, size: 0, mtime: 0, target: String::new()
                });
            }
        }
        let mut all = String::new();
        for e in &entries {
            let sum = if e.kind == 2 {
                std::crypto::sha256::file(format!("{}/{}", context, e.path).as_str())?
            } else {
                e.target.clone()
            };
            all.push_str(format!("{}\0{}\0{}\0{}\n", e.path, e.kind, e.mode, sum).as_str());
        }
        Ok((std::crypto::sha256::str(all.as_str()), entries))
    }

    fn pack(&self, id: &str, entries: &Vec<Entry>) -> Result<(), String> {
        let mut l = layer::Layer::create(util::layer_path(id).as_str())?;
        for e in entries {
            let done = if e.kind == 1 {
                l.add_dir(e.path.as_str(), e.mode, e.mtime)
            } else if e.kind == 3 {
                l.add_link(e.path.as_str(), e.target.as_str(), e.mtime)
            } else {
                match std::fs::File::open(format!("{}/{}", self.o.context, e.path).as_str()) {
                    Ok(f) => l.add_file(e.path.as_str(), f.as_raw_fd() as i64, e.size, e.mode, e.mtime), Err(x) => Err(format!("cannot read {}: {}", e.path, x))
                }
            };
            if let Err(x) = done {
                l.abandon();
                return Err(x);
            }
        }
        l.finish()
    }

    // Only an empty root has no destination symlinks, directory metadata
    // or whiteouts to resolve against lower layers.
    fn direct_copy(&mut self, entries:&Vec<Entry>, dst:&str, key:&str) -> Result<Option<String>,String> {
        if entries.len()!=1 {return Ok(None);}
        let file=&entries[0];
        if file.kind!=2 || file.mode & 0o7000!=0 {return Ok(None);}
        let mut path=layer::clean_path(dst)?;
        if dst.ends_with("/") {
            if !path.is_empty() {path.push('/');}
            path.push_str(file.path.rsplit('/').next().unwrap().as_str());
        }
        if path.is_empty() {return Ok(None);}
        let id=std::crypto::sha256::str(format!("direct-v1 {} {}",key,path).as_str());
        self.keep_layers(&vec![id.clone()]);
        if !util::exists(util::layer_path(id.as_str()).as_str()) {
            let src=std::fs::File::open(format!("{}/{}",self.o.context,file.path)).map_err(|e|e.to_string())?;
            let mut l=layer::Layer::create(util::layer_path(id.as_str()).as_str())?;
            if let Err(e)=l.add_file(path.as_str(),src.as_raw_fd() as i64,file.size,file.mode,file.mtime) {
                l.abandon(); return Err(e);
            }
            l.finish()?;
        }
        Ok(Some(id))
    }

    fn cached(&self, key: &str) -> Option<String> {
        if self.o.no_cache {
            return None;
        }
        if let Some(id)=self.records.get(key) {return Some(id.clone());}
        let path = format!("{}/{}", util::build_dir(), key);
        let id = std::fs::read_to_string(path.as_str()).ok()?;
        if id == "empty-v1" {
            let _ = util::touch(path.as_str());
            Some(String::new())
        } else if !id.is_empty() && util::exists(util::layer_path(id.as_str()).as_str()) {
            let _ = util::touch(path.as_str());
            Some(id)
        } else {
            None
        }
    }

    fn temp_layer(&mut self) -> String {
        let name = format!("ctx-{}-{}", std::process::id(), util::random_id());
        self.temp.push(util::layer_path(name.as_str()));
        name
    }

    // The build VM shares the cache root, never the whole home directory.
    // Each instruction gets just its selected subtree, outside its overlay.
    fn mounts(&mut self, step: &Step, vars: &HashMap<String,String>, platform: &str, r: &mut Request, key: &mut String) -> Result<(), String> {
        let mut sources: Vec<String> = Vec::new();
        let mut files = Vec::new();
        for flag in &step.flags {
            let Some(raw) = flag.strip_prefix("--mount=") else { continue; };
            let text = expand(raw, vars);
            key.push_str(format!("\nmount:{}", text).as_str());
            let opts = crate::mount_options(text.as_str());
            let kind = opts.get("type").map(|v| v.as_str()).unwrap_or("bind");
            let id = opts.get("id").cloned().unwrap_or(String::new());
            if kind=="ssh" {
                let key=if id.is_empty(){"default"}else{id.as_str()};
                let path=opts.get("target").cloned().unwrap_or("/run/buildkit/ssh_agent.0".to_string());
                if !path.starts_with("/") || path.contains("|") || layer::clean_path(path.as_str())?.is_empty() {return Err("invalid SSH socket target".to_string());}
                if let Some(agent)=self.agents.get(key) {
                    if self.o.shape.net!="user" {return Err("--ssh requires a user-network build VM".to_string());}
                    let token=crate::net::grant(&self.sockets,agent.as_str());
                    r.add("vol",format!("socket|{}|{}|rw",token,path).as_str());
                    r.add("env",format!("SSH_AUTH_SOCK={}",path).as_str());
                } else if opts.get("required").map(|x|x!="false").unwrap_or(false) {return Err(format!("missing --ssh {}",key));}
                continue;
            }
            let target = opts.get("target").cloned().unwrap_or(if kind == "secret" { format!("/run/secrets/{}", id) } else { String::new() });
            if !target.starts_with("/") || target.contains("|") || layer::clean_path(target.as_str())?.is_empty() { return Err(format!("invalid mount target: {}", target)); }
            match kind {
                "cache" => {
                    let dir = if id.is_empty() { std::crypto::sha256::str(target.as_str()) } else { id };
                    if !util::plain_name(dir.as_str()) { return Err(format!("invalid cache id {}", dir)); }
                    util::make_dir(format!("{}/{}", util::build_cache_dir(), dir).as_str())?;
                    r.add("vol", format!("vols|vol0/{}|{}|{}", dir, target, if opts.contains_key("ro") { "ro" } else { "rw" }).as_str());
                }
                "secret" => {
                    if let Some(path) = self.secrets.get(&id) {
                        if util::size_of(path.as_str()) > 524288 { return Err("build secret exceeds 512 KiB".to_string()); }
                        let data = std::fs::read(path.as_str()).map_err(|_| format!("cannot read secret {}",id))?;
                        r.add("secret", format!("{}|{}",target, util::base64_encode(&data)).as_str());
                    } else if opts.contains_key("required") || id.is_empty() { return Err(format!("missing build secret {}", id)); }
                }
                "tmpfs" => {
                    let size = opts.get("size").map(|v| format!(":size={}", v)).unwrap_or(String::new());
                    r.add("tmpfs", format!("{}{}", target, size).as_str());
                }
                "bind" => {
                    let from = opts.get("from").cloned().unwrap_or(String::new());
                    let path = opts.get("source").cloned().unwrap_or(".".to_string());
                    if path.contains("|") { return Err("invalid bind source".to_string()); }
                    let idx = match sources.iter().position(|x| *x == from) {
                        Some(i) => i,
                        None => { sources.push(from.clone()); sources.len()-1 }
                    };
                    r.add("bind", format!("{}|{}|{}", idx, path, target).as_str());
                    if from.is_empty() { files.push(path); }
                }
                _ => return Err(format!("unknown build mount type {}", kind))
            }
        }
        for from in sources {
            r.add("group", "1");
            if from.is_empty() {
                let (hash, entries) = self.context_layer(&files)?;
                key.push_str(hash.as_str());
                let name = self.temp_layer(); self.pack(name.as_str(), &entries)?;
                r.add("from", name.as_str());
            } else {
                let image = match self.done.iter().find(|x| x.0.to_lowercase() == from.to_lowercase()) {
                    Some((_, im)) => im.clone(), None => oci::need(from.as_str(), platform, false)?
                };
                self.keep_layers(&image.layers);
                for l in image.layers { key.push_str(l.as_str()); r.add("from", l.as_str()); }
            }
        }
        Ok(())
    }

    // Use the same in-VM copy path for archives, remote files and here-docs.
    // No archive contents are ever extracted on the host.
    fn special_source(&mut self, step: &Step, vars: &HashMap<String,String>, src: &str, r: &mut Request) -> Result<Option<(String,String)>, String> {
        let url = step.word == "ADD" && (src.starts_with("https://") || src.starts_with("http://"));
        if step.body.is_none() && !url && step.word != "ADD" { return Ok(None); }
        let id = self.temp_layer();
        let path = util::layer_path(id.as_str());
        let (file, hash) = if let Some(body) = &step.body {
            let text = if step.rest.starts_with("<<'") || step.rest.starts_with("<<\"") || step.rest.starts_with("<<-'") || step.rest.starts_with("<<-\"") { body.clone() } else { expand(body.as_str(), vars) };
            let mut l = layer::Layer::create(path.as_str())?;
            l.add_bytes("inline", &text.clone().into_bytes(), 420, 0)?;
            l.finish()?;
            ("inline".to_string(), std::crypto::sha256::str(text.as_str()))
        } else if url {
            let file = src.split('?').next().unwrap().rsplit('/').next().unwrap();
            if file.is_empty() || file == "." || file == ".." { return Err("URL needs a file name".to_string()); }
            let tmp = format!("{}/run/{}", util::cache_dir(), id);
            self.temp.push(tmp.clone());
            let ok = std::process::Command::new("curl").args(["-q", "-fsSL", "--globoff", "--proto", "=http,https", "--max-time", "300", "-o", tmp.as_str(), "--", src]).status().map_err(|e| e.to_string())?;
            if !ok.success() { return Err("ADD download failed".to_string()); }
            let f = std::fs::File::open(tmp.as_str()).map_err(|e| e.to_string())?;
            let mut l = layer::Layer::create(path.as_str())?;
            l.add_file(file.as_str(), f.as_raw_fd() as i64, util::size_of(tmp.as_str()), 384, 0)?;
            l.finish()?;
            (file, std::crypto::sha256::file(tmp.as_str())?)
        } else {
            let name = layer::clean_path(src)?;
            let archive = format!("{}/{}", self.o.context, name);
            if ignored(name.as_str(), &self.rules) || !std::path::Path::new(archive.as_str()).is_file() { return Ok(None); }
            let real = std::fs::canonicalize(archive.as_str()).map_err(|e| e.to_string())?.display().to_string();
            if !real.starts_with(format!("{}/", self.o.context).as_str()) { return Err("ADD outside context".to_string()); }
            if !layer::archive(archive.as_str()) { return Ok(None); }
            layer::convert(archive.as_str(), path.as_str())?;
            (".".to_string(), std::crypto::sha256::file(archive.as_str())?)
        };
        r.add("from", id.as_str());
        Ok(Some((file, hash)))
    }

    fn run_stage(&mut self, stage: &Stage, first_args: &HashMap<String, String>) -> Result<Image, String> {
        let given = self.given();
        let mut image = Image::default();
        image.platform = stage.platform.clone();
        let from_lower = stage.from.to_lowercase();
        if let Some((_, i)) = self.done.iter().find(|d| d.0.to_lowercase() == from_lower) {
            image = i.clone();
        }
        else if from_lower != "scratch" {
            image = if self.o.pull {
                match oci::find(stage.from.as_str(), stage.platform.as_str())? {
                    Some(i) if i.built => i,
                    _ => oci::pull(stage.from.as_str(), stage.platform.as_str(), self.o.quiet)?,
                }
            } else {
                match oci::find(stage.from.as_str(), stage.platform.as_str())? {
                    Some(i) => i,
                    None => oci::pull(stage.from.as_str(), stage.platform.as_str(), self.o.quiet)?,
                }
            };
        }
        self.keep_layers(&image.layers);
        let mut chain = format!("{} {}", image.layers.join(" "), image.platform);
        let mut args: HashMap<String, String> = HashMap::new();
        let mut shell = vec!["/bin/sh".to_string(), "-c".to_string()];
        let mut instructions = Vec::new();
        for trigger in &image.settings.onbuild {
            instructions.push(split_step(trigger.as_str(), 0)?);
            self.steps += 1;
        }
        image.settings.onbuild.clear();
        for s in &stage.steps { instructions.push(s.clone()); }
        for s in &instructions {
            self.step += 1;
            if !self.o.quiet {
                eprintln!("[{}/{}] {} {}", self.step, self.steps, s.word, if s.flags.is_empty() {
                    s.rest.clone()
                } else {
                    format!("{} {}", s.flags.join(" "), s.rest)
                });
            }
            let mut vars = args.clone();
            for e in &image.settings.env {
                if let Some((k, v)) = e.split_once('=') {
                    vars.insert(k.to_string(), v.to_string());
                }
            }
            let bad = |why: &str| format!("line {}: {}", s.line, why);
            match s.word.as_str() {
                "ARG" => for w in words(s.rest.as_str()) {
                    let (k, d) = match w.split_once('=') {
                        Some((a, b)) => (a.to_string(), Some(expand(b, &vars))), None => (w.clone(), first_args.get(&w).map(|x| x.clone()))
                    };
                    if let Some(v) = given.get(&k) {
                        args.insert(k, v.clone());
                    } else if let Some(v) = d {
                        args.insert(k, v);
                    }
                },
                "ENV" => {
                    let w = words(s.rest.as_str());
                    if !w.is_empty() && !w[0].contains("=") {
                        let Some((k, v)) = s.rest.split_once(|c: char| c == ' ' || c == '\t') else {
                            return Err(bad("ENV needs NAME=VALUE"));
                        };
                        let val = expand(v.trim(), &vars);
                        set_env(&mut image.settings.env, k, val.as_str());
                        vars.insert(k.to_string(), val);
                    } else {
                        for x in &w {
                            let Some((k, v)) = x.split_once('=') else {
                                return Err(bad("ENV needs NAME=VALUE"));
                            };
                            let val = expand(v, &vars);
                            set_env(&mut image.settings.env, k, val.as_str());
                            vars.insert(k.to_string(), val);
                        }
                    }
                }
                "LABEL" => {
                    let w = words(s.rest.as_str());
                    if !w.is_empty() && !w[0].contains("=") {
                        if let Some((k, v)) = s.rest.split_once(|c: char| c == ' ' || c == '\t') {
                            image.settings.labels.insert(k.to_string(), expand(v.trim(), &vars));
                        }
                    } else {
                        for x in &w {
                            if let Some((k, v)) = x.split_once('=') {
                                image.settings.labels.insert(k.to_string(), expand(v, &vars));
                            }
                        }
                    }
                },
                "EXPOSE" => for x in words(expand(s.rest.as_str(), &vars).as_str()) {
                    let p = if x.contains("/") {
                        x
                    } else {
                        format!("{}/tcp", x)
                    };
                    if !image.settings.ports.contains(&p) {
                        image.settings.ports.push(p);
                    }
                },
                "USER" => {
                    image.settings.user = expand(s.rest.as_str(), &vars);
                }
                "CMD" => {
                    image.settings.cmd = command(s.rest.as_str(), &shell);
                }
                "ENTRYPOINT" => {
                    image.settings.entrypoint = command(s.rest.as_str(), &shell);
                    image.settings.cmd = Vec::new();
                }
                "SHELL" => {
                    shell = match exec_form(s.rest.as_str()) {
                        Some(v) => v, None => {
                            return Err(bad("SHELL needs the form [\"program\", \"-c\"]"));
                        }
                    };
                }
                "STOPSIGNAL" => {
                    let sig = expand(s.rest.as_str(), &vars);
                    crate::signal_number(sig.as_str())?;
                    image.settings.stop_signal = sig;
                }
                "HEALTHCHECK" => image.settings.healthcheck = healthcheck(s)?,
                "VOLUME" => {
                    for p in exec_form(s.rest.as_str()).unwrap_or(words(s.rest.as_str())) {
                        let path = expand(p.as_str(), &vars);
                        if !path.starts_with("/") { return Err(bad("VOLUME requires absolute paths")); }
                        if !image.settings.volumes.contains(&path) { image.settings.volumes.push(path); }
                    }
                }
                "ONBUILD" => {
                    let trigger = split_step(s.rest.as_str(), s.line)?;
                    if ["ONBUILD", "FROM", "MAINTAINER"].contains(&trigger.word.as_str()) { return Err(bad("invalid ONBUILD trigger")); }
                    image.settings.onbuild.push(s.rest.clone());
                }
                "MAINTAINER" => { image.settings.labels.insert("maintainer".to_string(), s.rest.clone()); }
                "WORKDIR" => {
                    let to = expand(s.rest.as_str(), &vars);
                    image.settings.cwd = if to.starts_with("/") {
                        to
                    } else {
                        format!("{}/{}", image.settings.cwd.trim_end_matches('/'), to)
                    };
                    if !image.layers.is_empty() || stage.from != "scratch" {
                        let mut r = Request::new("run");
                        r.add("internal", "mkdir");
                        r.add("dst", image.settings.cwd.as_str());
                        chain = self.layer_step(&mut r, &mut image, format!("{}\nWORKDIR {}", chain, "").as_str(), "WORKDIR", None)?;
                    }
                }
                "RUN" => {
                    let mut step_net = self.o.shape.net.clone();
                    for f in &s.flags {
                        if f.starts_with("--mount=") {
                            continue;
                        }
                        if let Some(nv) = f.strip_prefix("--network=") {
                            if nv == "none" {
                                step_net = "none".to_string();
                            } else if nv != "default" {
                                return Err(bad(format!("RUN {} is not supported", f).as_str()));
                            }
                            continue;
                        }
                        return Err(bad(format!("RUN {} is not supported", f).as_str()));
                    }
                    if image.layers.is_empty() {
                        return Err(bad("RUN needs an image with a shell; FROM scratch has none"));
                    }
                    let argv = command(s.rest.as_str(), &shell);
                    let mut r = Request::new("run");
                    let mut key = format!("{}\nRUN {:?} {} {}", chain, argv, image.settings.cwd, image.settings.user);
                    self.mounts(s, &vars, stage.platform.as_str(), &mut r, &mut key)?;
                    if step_net == "none" {
                        key = format!("{} net=none", key);
                    }
                    let mut names: Vec<String> = args.keys().map(|k| k.clone()).collect::<Vec<String>>();
                    names.sort();
                    for k in &names {
                        let e = format!("{}={}", k, args.get(k).unwrap());
                        key = format!("{}\n{}", key, e);
                        r.add("env", e.as_str());
                    }
                    for e in &image.settings.env {
                        key = format!("{}\n{}", key, e);
                        r.add("env", e.as_str());
                    }
                    for a in &argv {
                        r.add("arg", a.as_str());
                    }
                    r.add("cwd", image.settings.cwd.as_str());
                    r.add("user", image.settings.user.as_str());
                    r.add("net", step_net.as_str());
                    chain = self.layer_step(&mut r, &mut image, key.as_str(), format!("line {}: RUN", s.line).as_str(), None)?;
                }
                "COPY" | "ADD" => {
                    let mut from = String::new();
                    let mut r = Request::new("run");
                    r.add("internal", "copy");
                    let mut key = format!("{}\nCOPY-v3", chain);
                    let mut excludes=Vec::new();let mut checksum=String::new();let mut link=false;
                    let mut parents=false;
                    for f in &s.flags {
                        let (k, v) = match f.split_once('=') {
                            Some((a, b)) => (a.to_string(), expand(b, &vars)), None => (f.clone(), String::new())
                        };
                        match k.as_str() {
                            "--from" => {
                                from = v;
                            } "--chown" => {
                                r.add("own", v.as_str());
                                key = format!("{} own {}", key, v);
                            } "--chmod" => {
                                if v.is_empty() || !(v.len()<=4 && v.chars().all(|x|x>='0' && x<='7') || v.chars().all(|x|"ugoa+-=rwxXst,".contains(x))) {return Err(bad("invalid --chmod permissions"));}
                                r.add("mode", v.as_str());
                                key = format!("{} mode {}", key, v);
                            } "--link" if matches!(v.as_str(),""|"true"|"false") => {link=v!="false";}
                            "--parents" if s.word=="COPY" && matches!(v.as_str(),""|"true"|"false") => {parents=v!="false";}
                            "--exclude" if !v.is_empty() && !v.starts_with("!") => {excludes.push(v);}
                            "--checksum" if s.word=="ADD" && v.starts_with("sha256:") => {checksum=v;}
                            _ => {
                                return Err(bad(format!("{} {} is not supported", s.word, f).as_str()));
                            }
                        }
                    }
                    let mut list = match exec_form(s.rest.as_str()) {
                        Some(v) => v, None => words(s.rest.as_str())
                    };
                    list = list.iter().map(|x| expand(x.as_str(), &vars)).collect::<Vec<String>>();
                    if list.len() < 2 {
                        return Err(bad("COPY needs a source and a target"));
                    }
                    let mut dst = list.pop().unwrap();
                    if !dst.starts_with("/") {
                        let folder = dst.ends_with("/") || dst == "." || dst == "./";
                        let rel = if dst == "." || dst == "./" {
                            String::new()
                        } else {
                            dst.trim_start_matches("./").trim_matches('/').to_string()
                        };
                        dst = format!("{}/{}{}", image.settings.cwd.trim_end_matches('/'), rel, if folder {
                            "/"
                        } else {
                            ""
                        }).replace("//", "/");
                    }
                    if list.len() > 1 && !dst.ends_with("/") {
                        return Err(bad("COPY of several files needs a folder ending in / as its target"));
                    }
                    if parents && !dst.ends_with("/") {dst.push('/');}
                    r.flag("parents",parents);
                    key=format!("{} link={} parents={} exclude={:?}",key,link,parents,excludes);
                    if !checksum.is_empty() && (list.len()!=1 || !(list[0].starts_with("https://") || list[0].starts_with("http://"))) {return Err(bad("--checksum needs one HTTP(S) URL"));}
                    if !from.is_empty() {for pattern in &excludes {r.add("exclude",pattern.as_str());}}
                    r.add("dst", dst.as_str());
                    let mut packed: Option<(String, Vec<Entry>)> = None;
                    let special = if from.is_empty() && list.len() == 1 { self.special_source(s, &vars, list[0].as_str(), &mut r)? } else { None };
                    if let Some((file, hash)) = special {
                        if !checksum.is_empty() && format!("sha256:{}",hash)!=checksum {return Err(bad("ADD checksum mismatch"));}
                        if !excludes.is_empty() {return Err(bad("--exclude requires a local file or directory"));}
                        key = format!("{} {} {} {}", key, s.word, list[0], hash);
                        list[0] = file;
                    } else if from.is_empty() {
                        let keep=self.rules.len();
                        for pattern in excludes {self.rules.push(pattern);}
                        let (id, entries) = self.context_layer(&list).map_err(|e| format!("line {}: {}", s.line, e))?;
                        self.rules.truncate(keep);
                        key = format!("{} {}", key, id);
                        let name = format!("ctx-{}-{}", std::process::id(), util::random_id());
                        r.add("from", name.as_str());
                        packed = Some((name, entries));
                    } else {
                        let from_l = from.to_lowercase();
                        let source = match self.done.iter().find(|d| d.0.to_lowercase() == from_l) {
                            Some((_, i)) => i.clone(),
                            None => if self.o.pull {
                                match oci::find(from.as_str(), stage.platform.as_str())? {
                                    Some(i) if i.built => i,
                                    _ => oci::pull(from.as_str(), stage.platform.as_str(), self.o.quiet)?,
                                }
                            } else {
                                match oci::find(from.as_str(), stage.platform.as_str())? {
                                    Some(i) => i,
                                    None => oci::pull(from.as_str(), stage.platform.as_str(), self.o.quiet)?,
                                }
                            }
                        };
                        self.keep_layers(&source.layers);
                        for l in &source.layers {
                            r.add("from", l.as_str());
                        }
                        key = format!("{} {}", key, source.layers.join(" "));
                    }
                    for x in &list {
                        r.add("src", x.as_str());
                    }
                    key = format!("{} {:?} {}", key, list, dst);
                    if image.layers.is_empty() && s.flags.is_empty() && list.len()==1 {
                        if let Some((_,entries))=&packed {
                            if let Some(id)=self.direct_copy(entries,dst.as_str(),key.as_str())? {
                                chain=id.clone(); image.layers.push(id); continue;
                            }
                        }
                    }
                    let what=format!("line {}: COPY",s.line);
                    if link {
                        // Linked copies resolve the destination against scratch,
                        // never a symlink in the preceding image.
                        let mut fresh=Image::default();
                        chain=self.layer_step(&mut r,&mut fresh,key.as_str(),what.as_str(),packed)?;
                        for id in fresh.layers {image.layers.push(id);}
                    } else {chain=self.layer_step(&mut r,&mut image,key.as_str(),what.as_str(),packed)?;}
                }
                _ => {
                    return Err(bad(format!("unknown instruction {}", s.word).as_str()));
                }
            }
        }
        Ok(image)
    }

    /// One step that may add a layer, from the cache when it has run before on the same layers. Returns the key of the state after it.
    fn layer_step(&mut self, r: &mut Request, image: &mut Image, key: &str, what: &str, packed: Option<(String, Vec<Entry>)>) -> Result<String, String> {
        let full = if what == "WORKDIR" {
            format!("{}{}", key, image.settings.cwd)
        } else {
            key.to_string()
        };
        let hash = std::crypto::sha256::str(full.as_str());
        let id = match self.cached(hash.as_str()) {
            Some(id) => {
                if !self.o.quiet {
                    eprintln!("      cached");
                }
                id
            }
            None => {
                let mut layers = image.layers.clone();
                if layers.is_empty() {
                    layers.push(empty_layer()?);
                }
                let mut temporary = String::new();
                if let Some((name, entries)) = packed {
                    self.pack(name.as_str(), &entries)?;
                    temporary = util::layer_path(name.as_str());
                }
                let made = self.changed(r, &layers, what);
                if !temporary.is_empty() {
                    let _ = std::fs::remove_file(temporary.as_str());
                }
                let id = made?;
                util::write_file(format!("{}/{}", util::build_dir(), hash).as_str(), if id.is_empty() { "empty-v1" } else { id.as_str() })?;
                id
            }
        };
        self.records.insert(hash.clone(),id.clone());
        if !id.is_empty() {
            self.keep_layers(&vec![id.clone()]);
            image.layers.push(id);
        }
        Ok(hash)
    }

    fn given(&self) -> HashMap<String, String> {
        let mut m: HashMap<String, String> = HashMap::new();
        for a in &self.o.args {
            match a.split_once('=') {
                Some((k, v)) => {
                    m.insert(k.to_string(), v.to_string());
                } None => {
                    if let Ok(v) = std::env::var(a.as_str()) {
                        m.insert(a.clone(), v);
                    }
                }
            }
        }
        m
    }
}

pub fn set_env(env: &mut Vec<String>, key: &str, value: &str) {
    let pre = format!("{}=", key);
    let line = format!("{}={}", key, value);
    let mut i: usize = 0;
    while i < env.len() {
        if env[i].starts_with(pre.as_str()) {
            env[i] = line;
            return;
        } i += 1;
    }
    env.push(line);
}

fn command(rest: &str, shell: &Vec<String>) -> Vec<String> {
    match exec_form(rest) {
        Some(v) => v, None => {
            let mut v = shell.clone();
            v.push(rest.to_string());
            v
        }
    }
}

/// Convert guest tar frames directly to a content-addressed layer.
pub fn export_layer(s: &Session, r: &Request, what: &str, quiet: bool) -> Result<String,String> {
    let Some((pipe_r, pipe_w)) = util::pipe_open() else {
        return Err("cannot open a pipe for layer export".to_string());
    };
    let tmp_sqfs = util::partial(format!("{}/build-{}.sqfs", util::store_dir(), std::process::id()).as_str());
    let target_sqfs = tmp_sqfs.clone();
    let pack_thread = std::thread::spawn(move || -> Result<(i64, u64), String> {
        let mut l = match layer::Layer::create(target_sqfs.as_str()) {
            Ok(l) => l,
            Err(e) => { util::close_fd(pipe_r); return Err(e); }
        };
        let read = l.add_tar(pipe_r);
        util::close_fd(pipe_r);
        if let Err(e) = read {
            l.abandon();
            return Err(e);
        }
        let entries = l.entries;
        let bytes = l.tar_bytes;
        if bytes < 1024 || bytes % 512 != 0 {
            l.abandon();
            return Err(format!("incomplete build layer ({} bytes)", bytes));
        }
        if entries == 0 {
            l.abandon();
            return Ok((0, bytes));
        }
        l.finish()?;
        Ok((entries, bytes))
    });
    let fd = match s.open() {
        Ok(fd) => fd,
        Err(e) => {
            util::close_fd(pipe_w);
            let _ = pack_thread.join();
            let _ = std::fs::remove_file(tmp_sqfs.as_str());
            return Err(e);
        }
    };
    r.send(fd);
    let ended = attend(fd, &Streams {
        input: false, tty: false, tar: pipe_w, keep: quiet, signals: false
    });
    util::close_fd(pipe_w);
    util::close_fd(fd);
    let packed = pack_thread.join().unwrap_or(Err("layer export thread stopped".to_string()));
    let result = match ended {
        Err(e) => Err(e),
        Ok(x) => if x.code != 0 {
            Err(format!("{} failed with exit code {}", what, x.code))
        } else {
            match packed {
                Err(e) => Err(e),
                Ok((entries, _)) => if entries == 0 {
                    Ok(String::new())
                } else {
                    match std::crypto::sha256::file(tmp_sqfs.as_str()) {
                        Err(e) => Err(e),
                        Ok(id) => {
                            let to = util::layer_path(id.as_str());
                            if util::exists(to.as_str()) {
                                Ok(id)
                            } else {
                                match std::fs::rename(tmp_sqfs.as_str(), to.as_str()) {
                                    Ok(_) => Ok(id),
                                    Err(e) => Err(format!("cannot store layer {}: {}", id, e)),
                                }
                            }
                        }
                    }
                }
            }
        },
    };
    let _ = std::fs::remove_file(tmp_sqfs.as_str());
    result
}

fn empty_layer() -> Result<String, String> {
    let id = "scratch".to_string();
    if !util::exists(util::layer_path(id.as_str()).as_str()) {
        layer::Layer::create(util::layer_path(id.as_str()).as_str())?.finish()?;
    }
    Ok(id)
}

fn store(tar: &str) -> Result<String, String> {
    let size = std::fs::metadata(tar).map_err(|e| format!("cannot read exported build layer {}: {}", tar, e))?.len();
    if size < 1024 || size % 512 != 0 {
        return Err(format!("incomplete build layer {} ({} bytes)", tar, size));
    }
    if size == 1024 {
        return Ok(String::new());
    }
    let id = std::crypto::sha256::file(tar)?;
    let to = util::layer_path(id.as_str());
    if !util::exists(to.as_str()) {
        layer::convert(tar, to.as_str())?;
    }
    Ok(id)
}

fn glob(context: &str, at: &str, parts: &Vec<String>, i: usize, out: &mut Vec<String>) {
    if i == parts.len() {
        out.push(at.to_string());
        return;
    }
    for f in util::files_in(if at.is_empty() {
        context.to_string()
    } else {
        format!("{}/{}", context, at)
    }.as_str()) {
        if matches(parts[i].as_str(), f.as_str()) && (i + 1 == parts.len() || util::is_dir(format!("{}/{}/{}", context, at, f).as_str())) {
            glob(context, if at.is_empty() {
                f
            } else {
                format!("{}/{}", at, f)
            }.as_str(), parts, i + 1, out);
        }
    }
}

pub fn build(o: &Options) -> Result<Image, String> {
    let text = match std::fs::read_to_string(o.file.as_str()) {
        Ok(t) => t, Err(e) => {
            return Err(format!("cannot read {}: {}", o.file, e));
        }
    };
    let context = match std::fs::canonicalize(o.context.as_str()) {
        Ok(p) => p.display().to_string(), Err(e) => {
            return Err(format!("cannot open {}: {}", o.context, e));
        }
    };
    for d in [util::build_dir(), util::store_dir(), format!("{}/run", util::cache_dir())] {
        util::make_dir(d.as_str())?;
    }
    util::quiet_pipes();
    oci::sweep();
    let mut tag_names: Vec<String> = Vec::new();
    if o.tags.is_empty() {
        tag_names.push(oci::Reference::parse("linack-build:latest")?.full());
    } else {
        for t in &o.tags {
            let full = oci::Reference::parse(t.as_str())?.full();
            if !tag_names.contains(&full) {
                tag_names.push(full);
            }
        }
    }
    util::make_dir(util::build_cache_dir().as_str())?;
    let shares = vec![vm::Volume { path: util::build_cache_dir(), ..vm::Volume::default() }];
    let mut secrets = HashMap::new();
    for secret in &o.secrets {
        let opts = crate::mount_options(secret.as_str());
        let id = opts.get("id").ok_or("--secret needs id".to_string())?;
        let src = opts.get("source").ok_or("--secret needs src".to_string())?;
        let path = std::fs::canonicalize(src.as_str()).map_err(|_| format!("secret {} not found", id))?.display().to_string();
        if !std::path::Path::new(path.as_str()).is_file() || path.contains("|") { return Err(format!("invalid secret file for {}", id)); }
        if !util::plain_name(id.as_str()) { return Err("invalid secret id".to_string()); }
        secrets.insert(id.clone(),path);
    }
    let mut agents=HashMap::new();
    for spec in &o.ssh {
        let path=std::env::var("SSH_AUTH_SOCK").unwrap_or(String::new());
        let (id,agent)=spec.split_once('=').unwrap_or((spec.as_str(),path.as_str()));
        if !util::plain_name(id) || !agent.starts_with("/") || std::os::unix::net::UnixStream::connect(agent).is_err() {
            return Err("--ssh needs ID and a listening SSH agent socket (ID=/path or SSH_AUTH_SOCK)".to_string());
        }
        agents.insert(id.to_string(),agent.to_string());
    }
    let mut b = Build {
        records:HashMap::new(),agents:agents,sockets:crate::net::Sockets::default(),
        shares: shares, secrets: secrets, temp: Vec::new(),
        o: o.clone(), session: None, rules: ignore_rules(context.as_str(), o.file.as_str()), done: Vec::new(), step: 0, steps: 0, lease: oci::Lease::acquire("", &Vec::new()), leased: Vec::new()
    };
    b.o.context = context;
    let given = b.given();
    let mut first: HashMap<String, String> = HashMap::new();
    let target_arch = o.platform.replace("linux/", "");
    let build_plat = oci::native_platform();
    let build_arch = build_plat.replace("linux/", "");
    for (k, v) in [
        ("TARGETPLATFORM", o.platform.clone()),
        ("TARGETOS", "linux".to_string()),
        ("TARGETARCH", target_arch.clone()),
        ("TARGETVARIANT", if target_arch == "arm64" { "v8".to_string() } else { String::new() }),
        ("BUILDPLATFORM", build_plat),
        ("BUILDOS", "linux".to_string()),
        ("BUILDARCH", build_arch.clone()),
        ("BUILDVARIANT", if build_arch == "arm64" { "v8".to_string() } else { String::new() }),
    ] {
        first.insert(k.to_string(), v);
    }
    let mut stages: Vec<Stage> = Vec::new();
    for s in parse(text.as_str())? {
        if s.word == "FROM" {
            let w = words(expand(s.rest.as_str(), &first).as_str());
            let mut p = o.platform.clone();
            for f in &s.flags {
                if let Some(v) = f.strip_prefix("--platform=") {
                    p = oci::platform(expand(v, &first).as_str())?;
                }
            }
            let alias = if w.len() == 3 && w[1].to_uppercase() == "AS" {
                w[2].clone()
            } else if w.len() == 1 {
                format!("{}", stages.len())
            } else {
                return Err(format!("line {}: FROM needs an image, or an image AS a name", s.line));
            };
            stages.push(Stage {
                name: alias, from: w[0].clone(), platform: p, steps: Vec::new()
            });
        } else if stages.is_empty() {
            if s.word != "ARG" {
                return Err(format!("line {}: the file must begin with FROM", s.line));
            }
            for w in words(s.rest.as_str()) {
                let (k, v) = match w.split_once('=') {
                    Some((x, y)) => (x.to_string(), expand(y, &first)), None => (w.clone(), String::new())
                };
                let v = match given.get(&k) {
                    Some(g) => g.clone(), None => v
                };
                first.insert(k, v);
            }
        } else {
            let n = stages.len() - 1;
            stages[n].steps.push(s);
        }
    }
    if stages.is_empty() {
        return Err(format!("{} has no FROM", o.file));
    }
    let mut goal = stages.len() - 1;
    if !o.target.is_empty() {
        let tgt = o.target.to_lowercase();
        goal = match stages.iter().position(|s| s.name.to_lowercase() == tgt) {
            Some(i) => i, None => {
                return Err(format!("there is no stage {}", o.target));
            }
        };
    }
    // Only the stages that the goal needs.
    let mut needed: Vec<bool> = vec![false; stages.len()];
    let mut deps:Vec<Vec<usize>>=vec![Vec::new();stages.len()];
    needed[goal] = true;
    let mut i = goal + 1;
    while i > 0 {
        i -= 1;
        if !needed[i] {
            continue;
        }
        b.steps += stages[i].steps.len() as i64;
        let mut wants = vec![stages[i].from.to_lowercase()];
        let mut vars=first.clone();
        for s in &stages[i].steps {
            if s.word=="ARG" || s.word=="ENV" {
                for arg in words(s.rest.as_str()) {
                    let (name,value)=arg.split_once('=').unwrap_or((arg.as_str(),""));
                    let val=expand(value,&vars);
                    if s.word=="ARG" && given.contains_key(name) {vars.insert(name.to_string(),given[name].clone());}
                    else if arg.contains("=") {vars.insert(name.to_string(),val);}
                }
            }
            for f in &s.flags {
                if let Some(v) = f.strip_prefix("--mount=") {
                    if let Some(name) = crate::mount_options(v).get("from") { wants.push(expand(name.as_str(), &vars).to_lowercase()); }
                }
                if let Some(v) = f.strip_prefix("--from=") {
                    wants.push(expand(v, &vars).to_lowercase());
                }
            }
        }
        let mut j: usize = 0;
        while j < i {
            if wants.contains(&stages[j].name.to_lowercase()) || wants.contains(&format!("{}", j)) {
                needed[j] = true;deps[i].push(j);
            } j += 1;
        }
    }
    for spec in &o.import {b.import_cache(spec.as_str())?;}
    let mut result: Result<Image, String> = Err("nothing to build".to_string());
    let mut finished=vec![false;stages.len()];
    // A bounded ready set shares one VM. Workers own leases and temporary
    // files until the coordinator has pinned their outputs. Join even on error.
    while !finished[goal] {
        let mut ready=Vec::new();
        for n in 0..=goal {
            if needed[n] && !finished[n] && deps[n].iter().all(|d|finished[*d]) {
                ready.push(n);if ready.len()==3 {break;}
            }
        }
        if ready.is_empty() {result=Err("cyclic stage dependencies".to_string());break;}
        if ready.len()==1 {
            let n=ready[0];result=b.run_stage(&stages[n],&first);
            if let Ok(im)=&result {
                b.done.push((stages[n].name.clone(),im.clone()));b.done.push((format!("{}",n),im.clone()));
                finished[n]=true;
            } else {break;}
            continue;
        }
        let session=b.vm()?;let mut jobs=Vec::new();
        for n in ready {
            let stage=stages[n].clone();let args=first.clone();
            let mut worker=Build{records:b.records.clone(),sockets:b.sockets.clone(),agents:b.agents.clone(),shares:b.shares.clone(),secrets:b.secrets.clone(),temp:Vec::new(),o:b.o.clone(),session:Some(session.clone()),rules:b.rules.clone(),done:b.done.clone(),step:b.step,steps:b.steps,lease:oci::Lease::acquire("",&Vec::new()),leased:Vec::new()};
            b.step+=stage.steps.len() as i64;
            jobs.push(std::thread::spawn(move || {
                let res=worker.run_stage(&stage,&args);
                for tmp in &worker.temp {let _=std::fs::remove_file(tmp.as_str());}
                (n,res,worker.lease,worker.records,worker.leased)
            }));
        }
        let mut failure=None;
        for job in jobs {
            match job.join() {
                Err(_)=>failure=Some("stage worker stopped".to_string()),
                Ok((n,res,lease,records,layers))=>{
                    b.keep_layers(&layers);lease.release();
                    for (key,value) in records {b.records.insert(key,value);}
                    match res {
                        Ok(im)=>{b.done.push((stages[n].name.clone(),im.clone()));b.done.push((format!("{}",n),im));finished[n]=true;}
                        Err(e)=>failure=Some(e)
                    }
                }
            }
        }
        if let Some(e)=failure {result=Err(e);break;}
    }
    if let Some(s) = &b.session {
        s.end();
    }
    for tmp in &b.temp { let _ = std::fs::remove_file(tmp.as_str()); }
    let mut image = match result {
        Ok(im) => im,
        Err(e) => {
            b.lease.release();
            oci::collect(false);
            return Err(e);
        }
    };
    if image.layers.is_empty() {
        image.layers.push(empty_layer()?);
    }
    image.built = true;
    image.created = util::now();
    image.digest = format!("sha256:{}", std::crypto::sha256::str(format!("{} {}", image.layers.join(" "), serde_json::to_string(&image.settings).unwrap()).as_str()));
    for t in &tag_names {
        image.name = t.clone();
        oci::save(&image)?;
    }
    image.name = tag_names[0].clone();
    for spec in &o.export {b.export_cache(spec.as_str())?;}
    b.lease.release();
    oci::collect(false);
    oci::maybe_auto_prune(Some(image.name.as_str()));
    Ok(image)
}

#[test]
fn dockerfile_lines() {
    let s = parse("# c\nFROM alpine AS a\nRUN a \\\n  # note\n  && b\n\nCOPY --from=a --chown=1:1 /x /y\n").unwrap();
    assert_eq!(s.len(), 3);
    assert_eq!(s[1].word, "RUN".to_string());
    assert!(s[1].rest.contains("&& b") && !s[1].rest.contains("note"));
    assert_eq!(s[2].flags.len(), 2);
    assert_eq!(s[2].rest, "/x /y".to_string());
    assert!(parse("RUN <<EOF\n").is_err());
    let flags=parse("# escape=`\nRUN --mount=type=tmpfs,target=\"/two words\"\techo spl`\nit").unwrap();
    assert_eq!(flags[0].rest,"echo split".to_string());
    assert_eq!(flags[0].flags[0],"--mount=type=tmpfs,target=/two words".to_string());
    let docs = parse("RUN <<-END\n\t# keep\n\techo hi\n\tEND\nCOPY <<'END' /x\n$X\nEND").unwrap();
    assert_eq!(docs[0].rest, "# keep\necho hi\n".to_string());
    assert_eq!(docs[1].body, Some("$X\n".to_string()));
    assert_eq!(duration_ns("500ms").unwrap(),500000000);
}

#[test]
fn variables_and_words() {
    let mut v: HashMap<String, String> = HashMap::new();
    v.insert("A".to_string(), "1".to_string());
    assert_eq!(expand("$A ${A}b ${B:-x} ${A:+y} \\$A $", &v), "1 1b x y $A $".to_string());
    assert_eq!(words("a \"b c\" 'd' e\\ f"), vec!["a".to_string(), "b c".to_string(), "d".to_string(), "e f".to_string()]);
    assert_eq!(exec_form("[\"a\", \"b\"]").unwrap().len(), 2);
    assert!(exec_form("echo [a]").is_none());
}

#[test]
fn ignore_patterns() {
    assert!(matches("[a-z][0-9].log","x3.log"));
    assert!(!matches("[^a-z]*","x3.log"));
    assert!(matches("*.log", "a.log"));
    assert!(!matches("*.log", "x/a.log"));
    assert!(matches("**/*.log", "x/y/a.log"));
    assert!(matches("**/*.log", "a.log"));
    let rules = vec!["node_modules".to_string(), "*.md".to_string(), "!README.md".to_string()];
    assert!(ignored("node_modules/a/b", &rules));
    assert!(ignored("x.md", &rules));
    assert!(!ignored("README.md", &rules));
}

#[test]
fn a_missing_export_is_not_an_empty_layer() {
    let path = format!("{}/{}.tar", std::env::temp_dir().display(), util::random_id());
    assert!(store(path.as_str()).is_err());
    std::fs::write(path.as_str(), vec![0u8; 512]).unwrap();
    assert!(store(path.as_str()).is_err());
    std::fs::write(path.as_str(), vec![0u8; 1024]).unwrap();
    assert_eq!(store(path.as_str()).unwrap(), "");
    std::fs::remove_file(path.as_str()).unwrap();
}
