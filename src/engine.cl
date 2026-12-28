// SPDX-License-Identifier: Apache-2.0
// Opt-in local Docker HTTP adapter. No TCP listener, service installation
// or separate state store. Staged creates and exec handles live only here.
use crate::{buildkit,client,oci,util,vm};
use std::collections::HashMap;
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixListener;
use std::os::unix::fs::PermissionsExt;
use std::process::Command;
use std::sync::{Arc,Mutex};
use serde_json::{json,Value};

type Store=Arc<Mutex<HashMap<String,Value>>>;

fn decode(s:&str) -> Result<String,String> {
    let b=s.as_bytes(); let mut i=0; let mut out=Vec::new();
    while i<b.len() {
        if b[i]==37 {
            if i+2>=b.len() {return Err("invalid URL".to_string());}
            let mut x=0;
            for v in &b[i+1..i+3] {
                let digit=match *v {48..=57=>*v-48,65..=70=>*v-55,97..=102=>*v-87,_=>return Err("invalid URL".to_string())};
                x=x*16+digit;
            }
            out.push(x); i+=3;
        } else {out.push(if b[i]==43 {32} else {b[i]}); i+=1;}
    }
    String::from_utf8(out).map_err(|_|"invalid URL".to_string())
}

fn write(fd:i64,text:&str) -> bool { util::write_fd(fd,&text.to_string().into_bytes()) }
fn response(fd:i64,status:i64,kind:&str,body:&str) {
    let reason=match status {200=>"OK",201=>"Created",204=>"No Content",304=>"Not Modified",400=>"Bad Request",404=>"Not Found",409=>"Conflict",_=>"Not Implemented"};
    write(fd,format!("HTTP/1.1 {} {}\r\nBuilder-Version: 2\r\nApi-Version: 1.45\r\nOstype: linux\r\nDocker-Experimental: false\r\nContent-Type: {}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",status,reason,kind,body.len(),body).as_str());
}
fn reply(fd:i64,status:i64,obj:Value) {response(fd,status,"application/json",if status==204 || status==304 {String::new()} else {obj.to_string()}.as_str());}
fn reject(fd:i64,status:i64,text:&str) {reply(fd,status,json!({"message":text}));}
fn line(fd:i64) -> Result<String,String> {
    let mut bytes=Vec::new(); let mut buf=Vec::new();
    while bytes.len()<16384 && util::read_some(fd,&mut buf,1)==1 {
        if buf[0]==10 {return Ok(String::from_utf8_lossy(&bytes).to_string().trim_end().to_string());}
        bytes.push(buf[0]);
    }
    Err("incomplete HTTP header".to_string())
}
fn cli(args:&Vec<String>) -> Result<Vec<u8>,String> {
    let exe=std::env::current_exe().map_err(|e|e.to_string())?;
    let out=Command::new(exe).env("LINACK_NO_UPDATE_CHECK","1").args(args).output().map_err(|e|e.to_string())?;
    if !out.status.success() {return Err(String::from_utf8_lossy(&out.stderr).to_string().trim().to_string());}
    Ok(out.stdout)
}
fn text(v:&Value)->&str { v.as_str().unwrap_or("") }
fn yes(v:&Value)->bool {v.as_bool()==Some(true)}
fn append(args:&mut Vec<String>,flag:&str,value:&str) {args.push(flag.to_string());args.push(value.to_string());}
fn add_list(args:&mut Vec<String>,flag:&str,values:&Value) {
    if let Some(items)=values.as_array() { for item in items { if !flag.is_empty() {args.push(flag.to_string());} args.push(text(item).to_string()); } }
}
fn run_args(name:&str,c:&Value)->Result<Vec<String>,String> {
    let h=&c["HostConfig"]; let image=text(&c["Image"]);
    if !util::plain_name(name) || image.is_empty() || image.starts_with("-") || c.to_string().contains("\\u0000") {return Err("invalid name, image or NUL in configuration".to_string());}
    if let Some(opts) = h["SecurityOpt"].as_array() { for o in opts { let s = text(o); if !matches!(s, "seccomp=unconfined"|"seccomp:unconfined"|"apparmor=unconfined"|"apparmor:unconfined"|"label=disable"|"label:disable") { return Err("unsupported isolation options".to_string()); } } }
    if !h["Devices"].as_array().map(|a|a.is_empty()).unwrap_or(true) {return Err("unsupported isolation options".to_string());}
    let mut args=crate::row(&["run","-d","--name",name,"--pull","never"]);
    if yes(&h["Privileged"]) {args.push("--privileged".to_string());}
    add_list(&mut args,"--cap-add",&h["CapAdd"]); add_list(&mut args,"--cap-drop",&h["CapDrop"]);
    if let Some(limits)=h["Ulimits"].as_array() {for l in limits {
        append(&mut args,"--ulimit",format!("{}={}:{}",text(&l["Name"]),l["Soft"],l["Hard"]).as_str());
    }}
    for (key,flag) in [("WorkingDir","-w"),("User","-u"),("Hostname","--hostname")] {
        if !text(&c[key]).is_empty() {append(&mut args,flag,text(&c[key]));}
    }
    if yes(&c["OpenStdin"]) {args.push("-i".to_string());}
    let hc=&c["Healthcheck"];
    if hc["Test"].is_array() {append(&mut args,"--health-test",hc["Test"].to_string().as_str());}
    for (k,opt) in [("Interval","--health-interval"),("Timeout","--health-timeout"),("StartPeriod","--health-start-period"),("Retries","--health-retries")] {
        let value=hc[k].as_i64().unwrap_or(0);
        if value>0 {append(&mut args,opt,format!("{}{}",value,if k=="Retries" {""} else {"ns"}).as_str());}
    }
    if yes(&c["Tty"]) {args.push("-t".to_string());}
    if yes(&h["ReadonlyRootfs"]) {args.push("--read-only".to_string());}
    if yes(&h["Init"]) {args.push("--init".to_string());}
    if let Some(list)=h["Binds"].as_array() {for b in list {
        let source=text(b).split(':').next().unwrap_or("");
        let socket=format!("{}/docker.sock",vm::profile_dir("default"));
        if source=="/var/run/docker.sock" {append(&mut args,"-v",format!("{}{}",socket,&text(b)[source.len()..]).as_str());}
        else if source.ends_with(".sock") && source!=socket.as_str() {return Err("only Linack's own Engine socket can be mounted".to_string());}
        else {append(&mut args,"-v",text(b));}
    }}
    for (key,flag) in [("ExtraHosts","--add-host"),("Dns","--dns")] {add_list(&mut args,flag,&h[key]);}
    if let Some(items)=h["Mounts"].as_array() {for m in items {
        let mut source=text(&m["Source"]).to_string();
        if source=="/var/run/docker.sock" {source=format!("{}/docker.sock",vm::profile_dir("default"));}
        append(&mut args,"--mount",format!("type={},source={},target={}{}",text(&m["Type"]),source,text(&m["Target"]),if yes(&m["ReadOnly"]) {",ro"} else {""}).as_str());
    }}
    if let Some(map)=h["Tmpfs"].as_object() {for (k,v) in map {append(&mut args,"--tmpfs",format!("{}:{}",k,text(v)).as_str());}}
    if let Some(map)=c["Labels"].as_object() {for (k,v) in map {append(&mut args,"--label",format!("{}={}",k,text(v)).as_str());}}
    let mode=text(&h["NetworkMode"]);
    if !mode.is_empty() {append(&mut args,"--network",mode);}
    if let Some(nets)=c["NetworkingConfig"]["EndpointsConfig"].as_object() {
        for (key,net) in nets {
            if key!=mode && !["default","bridge","none"].contains(&key.as_str()) {append(&mut args,"--network",key.as_str());}
            add_list(&mut args,"--network-alias",&net["Aliases"]);
        }
    }
    let limit=h["Memory"].as_i64().unwrap_or(0);
    if limit>0 {append(&mut args,"--memory",format!("{}m",(limit-1)/1048576+1).as_str());}
    let cpus=h["NanoCpus"].as_i64().unwrap_or(0);
    if cpus>0 {append(&mut args,"--cpus",format!("{}",cpus as f64/1000000000.0).as_str());}
    let pids=h["PidsLimit"].as_i64().unwrap_or(0);
    if pids>0 {append(&mut args,"--pids-limit",format!("{}",pids).as_str());}
    let policy=text(&h["RestartPolicy"]["Name"]);
    let max=h["RestartPolicy"]["MaximumRetryCount"].as_i64().unwrap_or(0);
    if max>0 {append(&mut args,"--restart",format!("{}:{}",policy,max).as_str());}
    else if !policy.is_empty() {append(&mut args,"--restart",policy);}
    if yes(&h["PublishAllPorts"]) {
        if let Some(ports)=c["ExposedPorts"].as_object() {for (p,_) in ports {if h["PortBindings"][p.as_str()].is_null() {append(&mut args,"-p",p.as_str());}}}
    }
    if let Some(map)=h["PortBindings"].as_object() {for (key,list) in map {if let Some(bindings)=list.as_array() {for b in bindings {
        let host=text(&b["HostIp"]);
        let ip=if host.contains(":") && !host.starts_with("[") {format!("[{}]",host)} else {host.to_string()}; let port=text(&b["HostPort"]);
        let spec=if port=="" || port=="0" {key.clone()} else {format!("{}:{}:{}",if ip.is_empty(){"127.0.0.1"}else{ip.as_str()},port,key)};
        append(&mut args,"-p",spec.as_str());
    }}}}
    add_list(&mut args,"-e",&c["Env"]);
    let entry=c["Entrypoint"].as_array();
    if let Some(items)=entry {if !items.is_empty() {append(&mut args,"--entrypoint",text(&items[0]));}}
    args.push(image.to_string());
    if let Some(items)=entry {for a in items.iter().skip(1) {args.push(text(a).to_string());}}
    add_list(&mut args,"",&c["Cmd"]); Ok(args)
}
fn inspect(name:&str)->Result<Value,String> {
    let bytes=cli(&crate::row(&["inspect","--",name]))?;
    let list:Value=serde_json::from_str(String::from_utf8_lossy(&bytes).to_string().as_str()).map_err(|e|e.to_string())?;
    Ok(list[0].clone())
}
fn stream(fd:i64,tty:bool,channel:u8,b:&Vec<u8>)->bool {
    let len=b.len();
    if !tty && !util::write_fd(fd,&vec![channel,0,0,0,(len>>24) as u8,(len>>16) as u8,(len>>8) as u8,len as u8]) {return false;}
    util::write_fd(fd,b)
}
fn relay(fd:i64,r:&client::Request,tty:bool,input:bool)->i64 {
    let session=vm::Session{profile:"default".to_string()};
    let Ok(guest)=session.open() else {return 125;};
    let Some((sr,sw))=util::pipe_open() else {util::close_fd(guest);return 125;};
    r.send(guest); let mut code=125;
    let mut reader=None;
    if input {
        reader=Some(std::thread::spawn(move || {
            let mut b=Vec::new();
            loop {
                let n=util::poll_read(fd,sr,&mut b,65536);
                if n==0 {util::send(guest,b'E',&Vec::new());break;}
                if n<0 || !util::send(guest,b'I',&b) {break;}
            }
            0
        }));
    } else {util::send(guest,b'E',&Vec::new());}
    while let Some((k,b))=client::next_frame(guest) {
        if k==b'X' && b.len()==4 {code=b[0] as i64;break;}
        if (k==b'O'||k==b'e'||k==b'M') && !stream(fd,tty,if k==b'O'{1}else{2},&b) {break;}
    }
    util::close_fd(sw);util::no_more(guest);
    if let Some(t)=reader {let _=t.join();}
    util::close_fd(sr);util::close_fd(guest); code
}
fn upgrade(fd:i64) {write(fd,"HTTP/1.1 101 UPGRADED\r\nContent-Type: application/vnd.docker.raw-stream\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n");}
// Only one request per connection. Spool large build contexts to disk;
// keep the tighter JSON limit, even for chunked requests.
fn receive(fd:i64,size:i64,chunked:bool,dest:i64)->Result<Vec<u8>,String> {
    let mut bytes=Vec::new();let mut buf=Vec::new();let mut total:i64=0;
    loop {
        let mut left=size;
        if chunked {
            let h=line(fd)?;let digits=h.split(';').next().unwrap_or("");
            if digits.is_empty() || digits.len()>8 {return Err("invalid chunk size".to_string());}
            left=0;
            for c in digits.as_bytes() {
                let value=match *c {48..=57=>*c-48,65..=70=>*c-55,97..=102=>*c-87,_=>return Err("invalid chunk size".to_string())};
                left=16*left+value as i64;
            }
            if left==0 {break;}
        }
        total+=left;
        if left<0 || total>if dest<0 {1048576} else {1073741824} {return Err("request too large".to_string());}
        while left>0 {
            let n=if left>65536 {65536} else {left};
            if util::read_full(fd,&mut buf,n)!=n {return Err("incomplete request".to_string());}
            if dest<0 {util::append(&mut bytes,&buf);}
            else if !util::write_fd(dest,&buf) {return Err("cannot save upload".to_string());}
            left-=n;
        }
        if !chunked {break;}
        if !line(fd)?.is_empty() {return Err("bad chunk terminator".to_string());}
    }
    Ok(bytes)
}

fn build_context(fd:i64,opts:&Value,file:&str,work:&str)->Result<(),String> {
    if text(&opts["version"])=="2" || !text(&opts["remote"]).is_empty() {return Err("use DOCKER_BUILDKIT=0 and a local build context".to_string());}
    let dir=format!("{}/context",work);util::make_dir(dir.as_str())?;
    crate::sys("/usr/bin/tar",&["-xf",file,"--no-same-owner","--no-same-permissions","--no-xattrs","-C",dir.as_str()])?;
    let root=std::fs::canonicalize(dir.as_str()).map_err(|e|e.to_string())?.display().to_string();
    let dockerfile=text(&opts["dockerfile"]);
    let path=format!("{}/{}",root,if dockerfile.is_empty(){"Dockerfile"}else{dockerfile});
    let source=std::fs::canonicalize(path.as_str()).map_err(|e|e.to_string())?.display().to_string();
    if !source.starts_with(format!("{}/",root).as_str()) || !std::path::Path::new(source.as_str()).is_file() {return Err("invalid Dockerfile path".to_string());}
    let mut args=crate::row(&["build","-q","-f",source.as_str()]);
    for (key,opt) in [("platform","--platform"),("target","--target"),("networkmode","--network")] {
        if !text(&opts[key]).is_empty() {append(&mut args,opt,text(&opts[key]));}
    }
    add_list(&mut args,"-t",&opts["tags"]);
    for (key,opt) in [("nocache","--no-cache"),("pull","--pull")] {if matches!(text(&opts[key]),"1"|"true"|"True") {args.push(opt.to_string());}}
    if !text(&opts["buildargs"]).is_empty() {
        let values:Value=serde_json::from_str(text(&opts["buildargs"])).map_err(|_|"invalid build arguments".to_string())?;
        if let Some(obj)=values.as_object() {for (k,v) in obj {if !v.is_null(){append(&mut args,"--build-arg",format!("{}={}",k,text(v)).as_str());}}}
    }
    args.push(root);
    let result=cli(&args)?;let id=String::from_utf8_lossy(&result).to_string();
    let body=format!("{}\r\n{}\r\n",json!({"stream":format!("Successfully built {}\n",id.trim())}),json!({"aux":{"ID":id.trim()}}));
    response(fd,200,"application/json",body.as_str());Ok(())
}

fn archive(fd:i64,method:&str,name:&str,path:&str,file:&str)->Result<(),String> {
    if !util::plain_name(name) || !path.starts_with("/") || path.contains('\0') {return Err("invalid copy path".to_string());}
    let s=vm::Session{profile:"default".to_string()};
    let ask=|action:&str| {
        let mut r=client::Request::new("exec"); r.add("name",name); r.add("dst",path);r.add("internal",action);r
    };
    let stat=crate::simple(&s,&ask("pathstat"),true)?;
    if stat.code!=0 {reject(fd,404,"no such container path");return Ok(());}
    if method=="PUT" {
        let f=std::fs::File::open(file).map_err(|e|e.to_string())?;
        let g=s.open()?; ask("tarin").send(g);
        let sender=std::thread::spawn(move || {
            let mut buf=Vec::new();
            while util::read_some(f.as_raw_fd() as i64,&mut buf,65536)>0 {if !util::send(g,b'I',&buf){break;}}
            util::send(g,b'E',&Vec::new());0
        });
        let end=client::attend(g,&client::Streams{tar:-2,keep:true,..client::Streams::default()});
        util::no_more(g);let _=sender.join();util::close_fd(g);
        if end?.code!=0 {return Err("archive extraction failed".to_string());}
        reply(fd,200,json!({}));return Ok(());
    }
    let desc=String::from_utf8_lossy(&stat.output).to_string();
    let (fields,link)=desc.split_once('\n').unwrap_or((desc.as_str(),""));
    let values:Vec<i64>=fields.split_whitespace().map(|f|f.parse::<i64>().unwrap_or(0)).collect();
    if values.len()!=3 {return Err("invalid path metadata".to_string());}
    let base=path.trim_end_matches('/').rsplit('/').next().unwrap_or("");
    let metadata=json!({"name":base,"mode":values[0],"size":values[1],"mtime":timestamp(values[2]),"linkTarget":link});
    if method=="GET" {
        let output=std::fs::File::create(file).map_err(|e|e.to_string())?;
        let g=s.open()?;ask("tarout").send(g);let result=crate::receive_copy(g,&output,path);util::close_fd(g);result?;
    }
    write(fd,format!("HTTP/1.1 200 OK\r\nX-Docker-Container-Path-Stat: {}\r\nContent-Type: application/x-tar\r\nConnection: close\r\n\r\n",util::base64_encode(&metadata.to_string().into_bytes())).as_str());
    if method=="GET" {
        let f=std::fs::File::open(file).map_err(|e|e.to_string())?;let mut buf=Vec::new();
        while util::read_some(f.as_raw_fd() as i64,&mut buf,65536)>0 {if !util::write_fd(fd,&buf) {break;}}
    }
    Ok(())
}

fn transfer(fd:i64,store:&Store,method:&str,path:&str,opts:&Value,size:i64,chunked:bool,work:&str)->Result<(),String> {
    let file=format!("{}/payload.tar",work);
    if method=="PUT" || method=="POST" {
        let out=std::fs::File::create(file.as_str()).map_err(|e|e.to_string())?;
        receive(fd,size,chunked,out.as_raw_fd() as i64)?;
    }
    if path=="build" {return build_context(fd,opts,file.as_str(),work);}
    if path=="images/load" {
        let loaded = oci::load_archive(file.as_str())?;
        let mut body = String::new();
        for img in &loaded { body.push_str(format!("{}\r\n", json!({"stream": format!("Loaded image: {}\n", img)})).as_str()); }
        response(fd, 200, "application/json", body.as_str());
        return Ok(());
    }
    let name=path.split('/').nth(1).unwrap_or("");
    if method=="PUT" && store.lock().unwrap().get(name).map(|v|!v["args"].is_null()).unwrap_or(false) {
        let dst = text(&opts["path"]);
        if !util::plain_name(name) || !dst.starts_with("/") || dst.contains('\0') { return Err("invalid copy path".to_string()); }
        let saved = format!("{}/run/seed-{}-{}.tar", util::cache_dir(), name, util::random_id());
        util::make_dir(format!("{}/run", util::cache_dir()).as_str())?;
        std::fs::copy(file.as_str(), saved.as_str()).map_err(|e|e.to_string())?;
        let mut db = store.lock().unwrap();
        if let Some(entry) = db.get_mut(name) {
            if !entry["seeds"].is_array() { entry["seeds"] = json!([]); }
            entry["seeds"].as_array_mut().unwrap().push(json!(format!("{}:{}", saved, dst)));
        }
        reply(fd, 200, json!({}));
        return Ok(());
    }
    archive(fd,method,name,text(&opts["path"]),file.as_str())
}

pub fn timestamp(seconds:i64)->String {
    let out=Command::new("/bin/date").args(["-u","-r",format!("{}",seconds).as_str(),"+%Y-%m-%dT%H:%M:%SZ"]).output();
    match out {Ok(v)=>String::from_utf8_lossy(&v.stdout).to_string().trim().to_string(),Err(_)=>String::new()}
}

fn filter_values(v:&Value)->Vec<String> {
    let mut values=Vec::new();
    if let Some(map)=v.as_object() {for (key,on) in map {if yes(on){values.push(key.clone());}}}
    if let Some(list)=v.as_array() {for item in list {values.push(text(item).to_string());}}
    values
}
fn matches_labels(filters:&Value,labels:&Value)->bool {
    for k in filter_values(&filters["label"]) {
        if let Some((key,value))=k.split_once('=') {if labels[key].as_str()!=Some(value){return false;}}
        else if labels[k.as_str()].is_null() {return false;}
    }
    true
}
fn selected(filters:&Value,key:&str,value:&str)->bool {
    let list=filter_values(&filters[key]);list.is_empty() || list.iter().any(|x|x==value)
}
fn filters_of(opts:&Value)->Result<Value,String> {
    if text(&opts["filters"]).is_empty() {return Ok(json!({}));}
    let v:Value=serde_json::from_str(text(&opts["filters"])).map_err(|_|"invalid filters".to_string())?;
    if !v.is_object() {return Err("invalid filters".to_string());} Ok(v)
}
pub fn resource_labels(kind:&str,name:&str)->String {format!("{}/engine-labels/{}-{}.json",util::data_dir(),kind,name)}
fn resource_info(kind:&str,name:&str)->Result<Value,String> {
    let path=crate::resource(kind,name,false)?;
    let raw=std::fs::read_to_string(resource_labels(kind,name)).unwrap_or("{}".to_string());
    let labels:Value=serde_json::from_str(raw.as_str()).map_err(|_|"invalid resource labels".to_string())?;
    if kind=="volume" {return Ok(json!({"Name":name,"Driver":"local","Labels":labels,"Mountpoint":path,"Scope":"local"}));}
    let mut members=json!({});
    for c in crate::uses(kind,name)? {let ip=text(&c["IPv4Address"]);if !ip.is_empty() {members[text(&c["Name"])]=json!({"Name":c["Name"],"IPv4Address":format!("{}/32",ip)});}}
    Ok(json!({"Name":name,"Id":std::crypto::sha256::str(path.as_str()),"Driver":"bridge","Labels":labels,"Scope":"local","Containers":members}))
}
fn resources(fd:i64,method:&str,path:&str,body:&Value,opts:&Value)->Result<(),String> {
    let (base,item)=path.split_once('/').unwrap_or((path,""));
    let kind=if base=="volumes" {"volume"} else {"network"};
    let network=kind=="network";
    let names=util::files_in(crate::resource_dir(kind).as_str());
    if method=="POST" && item=="create" {
        let mut name=text(&body["Name"]).to_string();
        if name.is_empty() && !network {name=util::random_id();}
        let driver=text(&body["Driver"]);
        if !driver.is_empty() && driver!=if network {"bridge"} else {"local"} {return Err("unsupported driver".to_string());}
        if yes(&body["Internal"]) || yes(&body["EnableIPv6"]) || body["IPAM"]["Config"].as_array().map(|a|!a.is_empty()).unwrap_or(false) || body["DriverOpts"].as_object().map(|a|!a.is_empty()).unwrap_or(false) {return Err("custom IPAM, internal networks and driver options unsupported".to_string());}
        if network && names.contains(&name) {reject(fd,409,"network already exists");return Ok(());}
        crate::resource(kind,name.as_str(),true)?;
        if !names.contains(&name) {
            util::make_dir(format!("{}/engine-labels",util::data_dir()).as_str())?;
            util::write_file(resource_labels(kind,name.as_str()).as_str(),body["Labels"].to_string().as_str())?;
        }
        let obj=resource_info(kind,name.as_str())?;reply(fd,201,obj);return Ok(());
    }
    let filters=filters_of(opts)?;
    let prune=method=="POST" && item=="prune";
    if prune && filters.as_object().unwrap().iter().any(|(key,_)|key!="label" && key!="all") {return Err("unsupported prune filters".to_string());}
    let mut found=Vec::new();let mut deleted=Vec::new();
    for n in names {
        if !util::plain_name(n.as_str()) || n=="_linack_buildkit_state" {continue;}
        let obj=resource_info(kind,n.as_str())?;
        if !matches_labels(&filters,&obj["Labels"]) || !selected(&filters,"name",n.as_str()) || !selected(&filters,"driver",text(&obj["Driver"])) {continue;}
        if item.is_empty() && method=="GET" {found.push(obj);continue;}
        if prune {
            // Named volumes require the client's explicit all=true opt-in.
            if !network && !filter_values(&filters["all"]).iter().any(|s|s=="true" || s=="1") {continue;}
            if !crate::uses(kind,n.as_str())?.is_empty() {continue;}
        } else if item!=n.as_str() && (!network || item!=text(&obj["Id"])) {continue;}
        if method=="GET" {reply(fd,200,obj);return Ok(());}
        if method=="DELETE" || prune {
            cli(&crate::row(&[kind,"rm",n.as_str()]))?;
            if prune {deleted.push(n);} else {reply(fd,204,Value::Null);return Ok(());}
        }
    }
    if prune {reply(fd,200,if network {json!({"NetworksDeleted":deleted})} else {json!({"VolumesDeleted":deleted})});}
    else if item.is_empty() && method=="GET" {reply(fd,200,if network {Value::Array(found)} else {json!({"Volumes":found})});}
    else if method=="POST" {reject(fd,501,"unsupported resource operation");}
    else {reject(fd,404,"no such resource");}
    Ok(())
}

fn prune(fd:i64,path:&str,opts:&Value,s:&vm::Session)->Result<(),String> {
    let filters=filters_of(opts)?;
    if filters.as_object().unwrap().iter().any(|(k,_)| k!="label" && !(path=="images/prune" && k=="dangling")) {return Err("unsupported prune filters".to_string());}
    if path=="containers/prune" {
        let mut names=Vec::new();
        for c in crate::containers(s)? {
            if c[0]==buildkit::CONTAINER_NAME {continue;}
            if c[1].starts_with("exited") && matches_labels(&filters,&crate::metadata(s,c[0].as_str())?["Config"]["Labels"]) {
                cli(&crate::row(&["rm",c[0].as_str()]))?;names.push(c[0].clone());
            }
        }
        reply(fd,200,json!({"ContainersDeleted":names}));
    } else if path=="images/prune" {
        let mut removed=Vec::new();
        if filter_values(&filters["dangling"]).iter().any(|x|x=="false" || x=="0") {
            if !filters["label"].is_null() {return Err("image prune labels unsupported across platforms".to_string());}
            for image in oci::all() {
                if oci::remove(image.name.as_str()).is_ok() {removed.push(json!({"Untagged":oci::short(image.name.as_str())}));}
            }
        }
        reply(fd,200,json!({"ImagesDeleted":removed,"SpaceReclaimed":oci::collect(false)}));
    } else {
        if !filters["label"].is_null() {return Err("build cache filters unsupported".to_string());}
        reply(fd,200,json!({"SpaceReclaimed":oci::collect(true)}));
    }
    Ok(())
}

pub fn details(s:&vm::Session,name:&str,op:&str)->Result<Value,String> {
    let mut r=client::Request::new(op);r.add("name",name);
    let data=crate::simple(s,&r,true)?.output;
    let raw=String::from_utf8_lossy(&data).to_string();let mut rows=Vec::new();
    if op=="top" {
        for line in raw.lines() {
            let fields:Vec<String>=line.split('\t').map(|f|f.to_string()).collect();
            rows.push(json!(fields));
        }
        return Ok(json!({"Titles":["UID","PID","PPID","CMD"],"Processes":rows}));
    }
    for change in raw.split('\0') {
        if let Some((k,path))=change.split_once(' ') {rows.push(json!({"Path":path,"Kind":match k {"A"=>1,"D"=>2,_=>0}}));}
    }
    Ok(Value::Array(rows))
}

fn stats(fd:i64,s:&vm::Session,name:&str,opts:&Value)->Result<(),String> {
    let state=vm::state("default").ok_or("VM stopped".to_string())?;
    let mut prev=json!({});let mut sent=false;
    let since=std::time::Instant::now();
    loop {
        let mut r=client::Request::new("stats");r.add("name",name);
        if !crate::containers(s)?.iter().any(|c|c[0]==name && c[1]=="running") {
            if !sent {reject(fd,404,"container not running");}break;
        }
        let data=String::from_utf8_lossy(&crate::simple(s,&r,true)?.output).to_string();
        let v:Vec<i64>=data.split_whitespace().map(|n|n.parse::<i64>().unwrap_or(0)).collect();
        if v.len()!=3 {return Err("missing guest stats".to_string());}
        let cpu=json!({"cpu_usage":{"total_usage":v[0]*1000},"online_cpus":state.shape.cpus,"system_cpu_usage":since.elapsed().as_nanos() as i64*state.shape.cpus});
        if !prev["cpu_usage"].is_null() || matches!(text(&opts["one-shot"]),"1"|"true"|"True") {
            let obj=json!({"name":name,"id":name,"read":timestamp(util::now() as i64),"cpu_stats":cpu,"precpu_stats":prev,"memory_stats":{"usage":v[1],"limit":state.shape.memory*1048576},"pids_stats":{"current":v[2]}});
            if !sent {write(fd,"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n");sent=true;}
            if !write(fd,format!("{}\n",obj).as_str()) || matches!(text(&opts["stream"]),"false"|"0") {break;}
        }
        prev=cpu;std::time::sleep_ms(if sent {1000} else {200});
    }
    Ok(())
}

// Bounded, adapter-local event history. Publish after successful mutations.
fn event(store:&Store,name:&str,action:&str,config:&Value) {
    let mut db=store.lock().unwrap();
    let mut attrs=if config["Labels"].is_object(){config["Labels"].clone()}else{json!({})};
    attrs["name"]=json!(name);attrs["image"]=json!(text(&config["Image"]));
    let mut history=db.remove(".events").unwrap_or(json!({"seq":0,"items":[]}));
    let seq=history["seq"].as_u64().unwrap_or(0)+1;
    history["seq"]=json!(seq);
    let items=history["items"].as_array_mut().unwrap();
    if items.len()>=256 {items.remove(0);}
    items.push(json!({"seq":seq,"time":util::now(),"timeNano":util::now()*1000000000,"Type":"container","Action":action,"status":action,"id":name,"scope":"local","Actor":{"ID":name,"Attributes":attrs}}));
    db.insert(".events".to_string(),history);
}
fn events(fd:i64,store:&Store,opts:&Value)->Result<(),String> {
    let filters=filters_of(opts)?;
    let since=text(&opts["since"]).split('.').next().unwrap_or("").parse::<u64>().unwrap_or(0);
    let until=text(&opts["until"]).split('.').next().unwrap_or("").parse::<u64>().unwrap_or(0);
    let mut cursor=if since>0 {0} else {store.lock().unwrap().get(".events").and_then(|v|v["seq"].as_u64()).unwrap_or(0)};
    write(fd,"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n");
    loop {
        let history={let db=store.lock().unwrap();db.get(".events").filter(|v|v["seq"].as_u64().unwrap_or(0)>cursor).cloned()};
        if let Some(h)=history {
            if let Some(items)=h["items"].as_array() {for item in items {
                let seq=item["seq"].as_u64().unwrap_or(0); if seq<=cursor {continue;}
                cursor=seq;
                let time=item["time"].as_u64().unwrap_or(0);
                if time<since || (until>0 && time>until) || !matches_labels(&filters,&item["Actor"]["Attributes"]) || !selected(&filters,"type","container") || !selected(&filters,"container",text(&item["id"])) || !selected(&filters,"event",text(&item["Action"])) {continue;}
                if !write(fd,format!("{}\n",item).as_str()) {return Ok(());}
            }}
        }
        if (until>0 && util::now()>=until) || util::poll_event(-1,fd,100)!=0 {break;}
    }
    Ok(())
}

fn registry_auth(headers:&Vec<(String,String)>)->Option<(String,String)> {
    let raw = headers.iter().find(|h| h.0.eq_ignore_ascii_case("x-registry-auth")).map(|h| h.1.as_str())?;
    let decoded = util::base64_decode_any(raw)?;
    let v: Value = serde_json::from_str(String::from_utf8_lossy(&decoded).to_string().as_str()).ok()?;
    let user = v["username"].as_str().unwrap_or("").to_string();
    let pass = v["password"].as_str().unwrap_or("").to_string();
    if user.is_empty() && pass.is_empty() { return None; }
    Some((user, pass))
}

fn route(fd:i64,store:Store,bk:Arc<buildkit::Buildkit>)->Result<(),String> {
    let first=line(fd)?; let mut parts=first.split_whitespace();
    let method=parts.next().unwrap_or(""); let raw=parts.next().unwrap_or("");
    let (path,query)=raw.split_once('?').unwrap_or((raw,"")); let mut opts=json!({});
    let mut tags=Vec::new();
    for part in query.split('&') {if let Some((k,v))=part.split_once('=') {
        if k=="t" {tags.push(decode(v)?);}
        opts[k]=json!(decode(v)?);
    }}
    opts["tags"]=json!(tags);
    let path=path.trim_start_matches('/');
    let path=if path.starts_with("v1.") {path.split_once('/').map(|p|p.1).unwrap_or("")} else {path};
    let mut size=0; let mut count=0; let mut chunked=false; let mut expect=false;
    let mut req_headers: Vec<(String, String)> = Vec::new();
    loop {
        let h=line(fd)?; if h.is_empty(){break;} count+=1;
        if count>100 {return Err("too many headers".to_string());}
        if let Some((k,v))=h.split_once(':') {
            req_headers.push((k.trim().to_string(), v.trim().to_string()));
            if k.eq_ignore_ascii_case("content-length") {size=v.trim().parse::<i64>().unwrap_or(-1);}
            if k.eq_ignore_ascii_case("transfer-encoding") {
                if !v.trim().eq_ignore_ascii_case("chunked") {return Err("unsupported encoding".to_string());}
                chunked=true;
            }
            if k.eq_ignore_ascii_case("expect") {expect=true;}
        }
    }
    if method=="POST" && path=="session" { return buildkit::handle_session(fd, &req_headers, &bk); }
    if method=="POST" && path=="grpc" { return buildkit::handle_grpc(fd, &bk); }
    if size<0 || (size!=0 && chunked) {return Err("invalid body size".to_string());}
    if expect {write(fd,"HTTP/1.1 100 Continue\r\n\r\n");}
    if ((path=="build" || path=="images/load") && method=="POST") || (path.starts_with("containers/") && path.ends_with("/archive") && matches!(method,"GET"|"HEAD"|"PUT")) {
        let work=format!("{}/run/http-{}-{}",util::cache_dir(),std::process::id(),util::random_id());
        util::make_dir(work.as_str())?;
        let result=transfer(fd,&store,method,path,&opts,size,chunked,work.as_str());
        let _=std::fs::remove_dir_all(std::path::Path::new(work.as_str()));return result;
    }
    let bytes=receive(fd,size,chunked,-1)?;
    let body:Value=if !bytes.is_empty() {serde_json::from_str(String::from_utf8_lossy(&bytes).to_string().as_str()).map_err(|_|"invalid JSON".to_string())?} else {json!({})};
    let get=method=="GET"; let post=method=="POST";
    let session=vm::Session{profile:"default".to_string()};
    if path=="_ping" {response(fd,200,"text/plain",if method=="HEAD" {""}else{"OK"});return Ok(());}
    if post && path=="auth" {
        let server = text(&body["serveraddress"]);
        let target = if server.is_empty() { "registry-1.docker.io" } else { server };
        match oci::verify_login(target, text(&body["username"]), text(&body["password"])) {
            Ok(_) => reply(fd, 200, json!({"Status": "Login Succeeded", "IdentityToken": ""})),
            Err(e) => reject(fd, 401, e.as_str()),
        }
        return Ok(());
    }
    if path=="version" && get {reply(fd,200,json!({"Version":crate::update::VERSION,"ApiVersion":"1.45","MinAPIVersion":"1.41","Os":"linux","Arch":"arm64","Platform":{"Name":"Linack"}}));return Ok(());}
    if path=="info" && get {
        let shape=vm::default_shape(); let p=vm::state("default").map(|p|p.shape).unwrap_or(shape);
        reply(fd,200,json!({"Name":"linack","OSType":"linux","OperatingSystem":"Linux","Architecture":"aarch64","NCPU":p.cpus,"MemTotal":p.memory*1048576,"Driver":"overlay2","DriverStatus":[["driver-type","io.containerd.snapshotter.v1"]],"ServerVersion":crate::update::VERSION,"Containers":crate::containers(&session)?.len(),"Images":oci::all().len(),"DockerRootDir":"/run","Warnings":[]}));return Ok(());
    }
    if get && path=="events" {return events(fd,&store,&opts);}
    if matches!(path.split('/').next().unwrap_or(""),"networks"|"volumes") {return resources(fd,method,path,&body,&opts);}
    if post && matches!(path,"containers/prune"|"images/prune"|"build/prune") {return prune(fd,path,&opts,&session);}
    if let Some(rest)=path.strip_prefix("images/") {
        if method=="DELETE" {
            let image=decode(rest)?;oci::remove(image.as_str())?;oci::collect(false);
            reply(fd,200,json!([{"Untagged":image}]));return Ok(());
        }
        if post && rest.ends_with("/tag") {
            let src=decode(&rest[..rest.len()-4])?;let repo=text(&opts["repo"]);let tag=text(&opts["tag"]);
            let target=if tag.is_empty(){repo.to_string()}else{format!("{}:{}",repo,tag)};
            oci::tag(src.as_str(),target.as_str(),"")?;reply(fd,201,json!({}));return Ok(());
        }
        if post && rest.ends_with("/push") && rest.len()>5 {
            let repo=decode(&rest[..rest.len()-5])?;let tag=text(&opts["tag"]);
            let target=if tag.is_empty(){repo.clone()}else{format!("{}:{}",repo,tag)};
            let display_tag=if tag.is_empty(){"latest"}else{tag};
            let plat=text(&opts["platform"]);
            let arch=if plat.is_empty(){String::new()}else{oci::platform(plat)?};
            if oci::find_any(target.as_str(),arch.as_str())?.is_none() {
                reject(fd,404,format!("An image does not exist locally with the tag: {}",repo).as_str());
                return Ok(());
            }
            let creds=registry_auth(&req_headers);
            match oci::push_with_creds(target.as_str(),plat,true,creds) {
                Ok((digest,size)) => {
                    let out=format!("{}\r\n{}\r\n{}\r\n",
                        json!({"status":format!("The push refers to repository [{}]",repo)}),
                        json!({"status":format!("{}: digest: {} size: {}",display_tag,digest,size)}),
                        json!({"aux":{"Tag":display_tag,"Digest":digest,"Size":size}})
                    );
                    response(fd,200,"application/json",out.as_str());
                }
                Err(e) => {
                    let out=format!("{}\r\n",json!({"errorDetail":{"message":e},"error":e}));
                    response(fd,200,"application/json",out.as_str());
                }
            }
            return Ok(());
        }
    }
    if get && path.starts_with("images/") && path.ends_with("/history") && path.len()>15 {
        let name=decode(&path[7..path.len()-8])?;
        if let Some(image)=oci::find_any(name.as_str(),"")? {reply(fd,200,Value::Array(oci::history(&image)));}
        else {reject(fd,404,"No such image");}return Ok(());
    }
    if get && path=="images/json" {
        let filters=filters_of(&opts)?;let refs=filter_values(&filters["reference"]);let mut list=Vec::new();
        for image in oci::all() {
            let name=oci::short(image.name.as_str());
            if !refs.is_empty() && !refs.iter().any(|p|crate::builder::matches(p.as_str(),name.as_str()) || name.starts_with(format!("{}:",p).as_str())) {continue;}
            let obj=oci::inspect_json(&image);
            if matches_labels(&filters,&obj["Config"]["Labels"]) {list.push(obj);}
        }
        reply(fd,200,Value::Array(list));return Ok(());
    }
    if get && path.starts_with("images/") && path.ends_with("/json") && path.len()>12 {
        let name=decode(&path[7..path.len()-5])?;
        if let Some(image)=oci::find_any(name.as_str(),"")? {
            let mut obj=oci::inspect_json(&image); obj["Created"]=json!(timestamp(image.created as i64));reply(fd,200,obj);
        } else {reject(fd,404,"No such image");} return Ok(());
    }
    if post && path=="images/create" {
        let mut name=text(&opts["fromImage"]).to_string(); let tag=text(&opts["tag"]);
        if !tag.is_empty() {name=format!("{}{}{}",name,if tag.starts_with("sha256:") {"@"} else {":"},tag);}
        let image=oci::pull_with_creds(name.as_str(),oci::platform(text(&opts["platform"]))?.as_str(),true,registry_auth(&req_headers))?;
        response(fd,200,"application/json",format!("{}\r\n",json!({"status":"Downloaded","id":image.digest})).as_str()); return Ok(());
    }
    if post && path=="commit" {
        let name=text(&opts["container"]);let repo=text(&opts["repo"]);let tag=text(&opts["tag"]);
        if !util::plain_name(name) || repo.is_empty() || !text(&opts["changes"]).is_empty() {return Err("commit needs a container and repository without --change".to_string());}
        let target=if tag.is_empty(){repo.to_string()}else{format!("{}:{}",repo,tag)};
        let pause=!matches!(text(&opts["pause"]),"false"|"0") && crate::containers(&session)?.iter().any(|c|c[0]==name && c[1]=="running");
        if pause {cli(&crate::row(&["pause",name]))?;}
        let result=cli(&crate::row(&["commit","--",name,target.as_str()]));
        if pause {cli(&crate::row(&["unpause",name]))?;}
        let id=String::from_utf8_lossy(&result?).to_string();reply(fd,201,json!({"Id":id.trim()}));return Ok(());
    }
    if post && path=="containers/create" {
        let mut name=text(&opts["name"]).to_string();if name.is_empty(){name=util::random_id();}
        let mut args=run_args(name.as_str(),&body)?;
        let arch=oci::platform(text(&opts["platform"]))?;
        args.insert(1,format!("--platform={}",arch));
        if oci::find(text(&body["Image"]),arch.as_str())?.is_none(){reject(fd,404,"No such image");return Ok(());}
        let mut db=store.lock().unwrap();
        if db.contains_key(&name) || crate::containers(&session)?.iter().any(|c|c[0]==name) {reject(fd,409,"name in use");return Ok(());}
        if db.len()>=512 {return Err("too many staged requests".to_string());}
        db.insert(name.clone(),json!({"args":args,"config":body,"state":"created","created":util::now()}));
        drop(db);event(&store,name.as_str(),"create",&body);
        reply(fd,201,json!({"Id":name,"Warnings":[]}));return Ok(());
    }
    if get && path=="containers/json" {
        let mut list=Vec::new(); let all=["1","true","True"].contains(&text(&opts["all"]));
        let filters=filters_of(&opts)?;
        if all && selected(&filters,"status","created") {
            let db=store.lock().unwrap();
            for (name,v) in db.iter() {
                let cfg=&v["config"];
                if cfg.is_object() && matches_labels(&filters,&cfg["Labels"]) && selected(&filters,"name",name.as_str()) {
                    list.push(json!({"Id":name,"Names":[format!("/{}",name)],"Image":cfg["Image"],"Created":v["created"],"State":"created","Status":"Created","Labels":cfg["Labels"]}));
                }
            }
        }
        for row in crate::containers(&session)? {
            if row[0]==buildkit::CONTAINER_NAME {continue;}
            if !all && row[1]!="running" {continue;}
            let name=row[0].as_str(); let Ok(v)=crate::metadata(&session,name) else {continue;};
            let labels=&v["Config"]["Labels"];
            if !matches_labels(&filters,labels) || !selected(&filters,"status",if row[1]=="running" {"running"} else {"exited"}) {continue;}
            if let Some(names)=filters["name"].as_array() {if !names.iter().any(|k|name.contains(text(k))) {continue;}}
            let mut ports=Vec::new();
            if let Some(map)=v["NetworkSettings"]["Ports"].as_object() {
                for (key,values) in map {if let Some((num,proto))=key.split_once('/') {if let Some(items)=values.as_array() {for b in items {
                    ports.push(json!({"PrivatePort":num.parse::<i64>().unwrap_or(0),"Type":proto,"PublicPort":text(&b["HostPort"]).parse::<i64>().unwrap_or(0),"IP":b["HostIp"]}));
                }}}}
            }
            let running=row[1]=="running";
            list.push(json!({"Id":name,"Names":[format!("/{}",name)],"Image":row[3],"ImageID":v["Image"],"Command":row[4],"Created":v["Created"],"State":if running{"running"}else{"exited"},"Status":if running{"Up"}else{"Exited"},"Labels":labels,"Ports":ports,"Mounts":v["Mounts"]}));
        }
        reply(fd,200,Value::Array(list));return Ok(());
    }
    let list:Vec<String>=path.split('/').map(|s|s.to_string()).collect();
    if list.len()<2 || list.len()>3 || !["containers","exec"].contains(&list[0].as_str()) {reject(fd,501,"unsupported Engine API route");return Ok(());}
    let name=list[1].as_str(); if !util::plain_name(name) {return Err("invalid identifier".to_string());}
    let action=if list.len()==3 {list[2].as_str()} else {""};
    let staged=store.lock().unwrap().get(name).cloned().unwrap_or(Value::Null);
    if list[0]=="containers" && get && matches!(action,"top"|"changes"|"export") {
        if !crate::containers(&session)?.iter().any(|c|c[0]==name) {reject(fd,404,"no such container");return Ok(());}
        if action=="export" {
            write(fd,"HTTP/1.1 200 OK\r\nContent-Type: application/x-tar\r\nConnection: close\r\n\r\n");
            if let Err(e)=crate::export_fs(&session,name,fd) {eprintln!("export: {}",e);}
        } else {reply(fd,200,details(&session,name,if action=="top" {"top"}else{"diff"})?);}
        return Ok(());
    }
    if list[0]=="containers" && action=="stats" && get {return stats(fd,&session,name,&opts);}
    if action=="resize" && post {
        let mut r=client::Request::new("resize");r.add(if list[0]=="exec" {"execid"} else {"name"},name);
        for (k,field) in [("h","rows"),("w","cols")] {
            if text(&opts[k]).parse::<u16>().is_err() {return Err("invalid terminal size".to_string());}
            r.add(field,text(&opts[k]));
        }
        // The CLI can race exec or container startup with initial resize.
        for _ in 0..40 {if crate::simple(&session,&r,true).is_ok() {reply(fd,200,json!({}));return Ok(());} std::time::sleep_ms(10);}
        return Err("no active terminal".to_string());
    }
    if list[0]=="exec" {
        if staged["exec"].is_null() {reject(fd,404,"no such exec");return Ok(());}
        if action=="json" && get {reply(fd,200,staged);return Ok(());}
        if action=="start" && post {
            let c=&staged["exec"]; let mut r=client::Request::new("exec"); r.add("name",text(&staged["ContainerID"]));
            for (key,field) in [("User","user"),("WorkingDir","cwd")] {if !text(&c[key]).is_empty(){r.add(field,text(&c[key]));}}
            for (key,field) in [("Cmd","arg"),("Env","env")] {if let Some(items)=c[key].as_array(){for item in items {r.add(field,text(item));}}}
            if yes(&body["Detach"]) {return Err("detached exec unsupported".to_string());}
            let tty=yes(&c["Tty"]);r.flag("tty",tty);if tty {r.add("execid",name);}
            upgrade(fd); let code=relay(fd,&r,tty,yes(&c["AttachStdin"]));
            let mut done=staged.clone(); done["ExitCode"]=json!(code);done["Running"]=json!(false);
            store.lock().unwrap().insert(name.to_string(),done);return Ok(());
        }
    } else if action=="start" && post && !staged["args"].is_null() {
        let mut args:Vec<String>=serde_json::from_value(staged["args"].clone()).map_err(|e|e.to_string())?;
        let mut seed_files: Vec<String> = Vec::new();
        if let Some(seeds) = staged["seeds"].as_array() {
            for s in seeds {
                let spec = text(s);
                if let Some((f, _)) = spec.rsplit_once(':') { seed_files.push(f.to_string()); }
                args.insert(2, "--seed".to_string());
                args.insert(3, spec.to_string());
            }
        }
        let res = cli(&args);
        for f in &seed_files { let _ = std::fs::remove_file(f.as_str()); }
        res?;store.lock().unwrap().remove(name);
        event(&store,name,"start",&staged["config"]);
        {
            let db=store.clone();let cfg=staged["config"].clone();
            let n=name.to_string();
            let _clean=std::thread::spawn(move || {
                let mut r=client::Request::new("wait");r.add("name",n.as_str());
                if crate::simple(&session,&r,true).is_ok() {
                    event(&db,n.as_str(),"die",&cfg);
                    if !yes(&cfg["HostConfig"]["AutoRemove"]) {return;}
                    // Allow the simultaneous attach and wait streams to open.
                    std::time::sleep_ms(300); let _=cli(&crate::row(&["rm",n.as_str()]));
                }
            });
        }
        reply(fd,204,Value::Null);return Ok(());
    } else if action=="attach" && post {
        upgrade(fd);
        for _ in 0..600 {if !store.lock().unwrap().contains_key(name){break;} std::time::sleep_ms(25);}
        let created=!staged["config"].is_null();
        let cfg=if created {staged["config"].clone()} else {crate::metadata(&session,name)?["Config"].clone()};
        let tty=yes(&cfg["Tty"]); let input=yes(&cfg["OpenStdin"]) && matches!(text(&opts["stdin"]),"1"|"true"|"True");
        let mut r=client::Request::new("logs");r.add("name",name);r.add("follow","1");r.flag("tty",tty);r.flag("input",input);
        if !created && !matches!(text(&opts["logs"]),"1"|"true"|"True") {r.add("tail","0");}
        relay(fd,&r,tty,input);return Ok(());
    } else if action=="wait" && post {
        // Docker waits for the headers here before it sends start.
        write(fd,"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n");
        for _ in 0..1200 {if !store.lock().unwrap().contains_key(name){break;} std::time::sleep_ms(25);}
        let mut r=client::Request::new("wait");r.add("name",name);
        let code=crate::simple(&session,&r,true).map(|e|e.code).unwrap_or(125);
        write(fd,json!({"StatusCode":code}).to_string().as_str());return Ok(());
    } else if action=="json" && get {
        let mut v=if !staged["args"].is_null() {json!({"NetworkSettings":{"Networks":staged["config"]["NetworkingConfig"]["EndpointsConfig"],"Ports":{}},"Config":staged["config"],"HostConfig":staged["config"]["HostConfig"],"State":{"Status":"created","Running":false}})} else {
            match inspect(name) { Ok(v) if v["State"].is_object()=>v, _=>{reject(fd,404,"No such container");return Ok(());} }
        };
        v["Id"]=json!(name);v["Name"]=json!(format!("/{}",name));v["Created"]=json!(timestamp(v["Created"].as_i64().unwrap_or(staged["created"].as_i64().unwrap_or(0))));reply(fd,200,v);return Ok(());
    } else if action=="exec" && post {
        if body.to_string().contains("\\u0000") {return Err("invalid exec".to_string());}
        let id=util::random_id(); let mut db=store.lock().unwrap();
        if db.len()>=512 {db.retain(|_,item|item["Running"].as_bool()!=Some(false));}
        if db.len()>=512 {return Err("too many staged requests".to_string());}
        db.insert(id.clone(),json!({"ID":id,"ContainerID":name,"exec":body,"Running":true}));
        reply(fd,201,json!({"Id":id}));return Ok(());
    } else if action=="logs" && get {
        let mut r=client::Request::new("logs");r.add("name",name);
        r.flag("timestamps",matches!(text(&opts["timestamps"]),"true"|"True"|"1"));
        if let Ok(t)=text(&opts["since"]).split('.').next().unwrap_or("").parse::<i64>() {r.add("since",timestamp(t).as_str());}
        if matches!(text(&opts["follow"]),"true"|"True"|"1") {r.add("follow","1");}
        if let Ok(n)=text(&opts["tail"]).parse::<u64>() {r.add("tail",format!("{}",n).as_str());}
        let v=crate::metadata(&session,name)?; let tty=yes(&v["Config"]["Tty"]);
        write(fd,"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/vnd.docker.raw-stream\r\n\r\n");relay(fd,&r,tty,false);return Ok(());
    } else if method=="DELETE" && list.len()==2 {
        let mut config=staged["config"].clone();
        if config.is_object() {store.lock().unwrap().remove(name);} else {
            let Ok(v)=crate::metadata(&session,name) else {reject(fd,404,"no such container");return Ok(());};config=v["Config"].clone();
            let mut args=crate::row(&["rm"]); if matches!(text(&opts["force"]),"true"|"True"|"1"){args.push("-f".to_string());}
            args.push(name.to_string());cli(&args)?;
        }
        event(&store,name,"destroy",&config);
        reply(fd,204,Value::Null);return Ok(());
    } else if post && action=="stop" && (!staged["args"].is_null() || crate::containers(&session)?.iter().any(|c|c[0]==name && c[1].starts_with("exited"))) {
        reply(fd,304,Value::Null);return Ok(());
    } else if post && ["start","stop","restart","kill","pause","unpause"].contains(&action) {
        if !crate::containers(&session)?.iter().any(|c|c[0]==name) {reject(fd,404,"no such container");return Ok(());}
        let mut args=crate::row(&["_container",action,name]);
        if !text(&opts["t"]).is_empty(){append(&mut args,"-t",text(&opts["t"]));}
        if !text(&opts["signal"]).is_empty(){append(&mut args,"-s",text(&opts["signal"]));}
        let cfg=crate::metadata(&session,name)?;
        cli(&args)?;event(&store,name,action,&cfg["Config"]);reply(fd,204,Value::Null);return Ok(());
    }
    reject(fd,501,"unsupported Engine API route"); Ok(())
}

pub fn serve()->Result<i32,String> {
    util::quiet_pipes();
    let root=vm::profile_dir("default"); util::make_dir(root.as_str())?;
    let lock=std::fs::File::create(format!("{}/engine.lock",root)).map_err(|e|e.to_string())?;
    lock.try_lock().map_err(|_|"engine adapter already running".to_string())?;
    let path=format!("{}/docker.sock",root); let _=std::fs::remove_file(path.as_str());
    let listener=UnixListener::bind(path.as_str()).map_err(|e|e.to_string())?;
    std::fs::set_permissions(path.as_str(),std::fs::Permissions::from_mode(0o600)).map_err(|e|e.to_string())?;
    let held=vm::start_and_hold("default",&vm::default_shape())?;
    eprintln!("export DOCKER_HOST=unix://{}",path);
    let state:Store=Arc::new(Mutex::new(HashMap::new()));
    let bk=buildkit::Buildkit::new();
    let signals=util::sig_watch(false);
    if signals<0 {return Err("cannot watch Engine shutdown signals".to_string());}
    loop {
        match util::poll_event(signals,listener.as_raw_fd() as i64,-1) {
            -2=>{}, 0=>continue, _=>break,
        }
        let Ok((s,_))=listener.accept() else {break;};
        let db=state.clone();
        let bk_ref=bk.clone();
        let _worker=std::thread::spawn(move || {
            let fd=s.as_raw_fd() as i64;
            if let Err(e)=route(fd,db,bk_ref) {reject(fd,400,e.as_str());}
        });
    }
    drop(listener);
    let _=std::fs::remove_file(path.as_str());
    bk.shutdown();
    util::close_fd(held);
    util::sig_unwatch();
    Ok(0)
}

#[test]
fn engine_args() {
    assert_eq!(decode("alpine%3A3%2Ftest").unwrap(),"alpine:3/test".to_string());
    assert!(decode("%gg").is_err());
    let args=run_args("worker",&json!({"Image":"app","Cmd":["a b"],"HostConfig":{"PortBindings":{"80/tcp":[{"HostPort":""}]}}})).unwrap();
    assert!(args.contains(&"80/tcp".to_string()) && args.contains(&"a b".to_string()));
    let payload = json!({"username":"alice","password":"s+e/c=r"}).to_string();
    let std_b64 = util::base64_encode(&payload.clone().into_bytes());
    let url_b64 = std_b64.replace('+', "-").replace('/', "_").trim_end_matches('=').to_string();
    let h1 = vec![("X-Registry-Auth".to_string(), std_b64)];
    let h2 = vec![("x-registry-auth".to_string(), url_b64)];
    assert_eq!(registry_auth(&h1), Some(("alice".to_string(), "s+e/c=r".to_string())));
    assert_eq!(registry_auth(&h2), Some(("alice".to_string(), "s+e/c=r".to_string())));
}
