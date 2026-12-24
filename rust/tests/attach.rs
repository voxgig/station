// RUN: make test
// RUN-SOME: cargo test --test attach

// The link against a fake proxy that speaks the wire and records what it is
// sent (station-attach.md 8), and the real daemon from proxy/, whose cases
// skip, naming why, when it is not built. HOME and VOXGIG_STATION_URL are
// the process's, so the cases run one at a time, each with a HOME of its own.

use std::any::Any;
use std::cell::RefCell;
use std::collections::BTreeMap;
use std::ffi::OsString;
use std::io::{Read, Write};
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use voxgig_station::attach::{
    app_name, envelope_of, http_base, lossy_text, new_nonce, opening, proof, read_token,
    token_path, FLUSH_DELAY,
};
use voxgig_station::jsonx::js_string;
use voxgig_station::proxylink::{describe, exchange, resolve, Exchanged, ProxyLink, Reason};
use voxgig_station::{
    bind, canonical_serialize, encode_query_value, jget, jobj, jstr, jtext, reset_factories, BindSpec,
    Binding, Body, Call, ConfigSource, Factory, Failure, Json, Relayed, Station, StationOptions,
    Way,
};

const TOKEN: &str = "token-5f3c9a1e2b7d4c68";
const VALUE: &str = "sk_live_attach_1";

const APPROVED: &str = r#"{"state":"approved","resolve":"library","ttlSeconds":300}"#;
const CARRIES: &str =
    r#"{"state":"approved","resolve":"library","ttlSeconds":300,"carries":["body","url"]}"#;
const GRANT: &str =
    r#"{"state":"approved","resolve":"proxy","ttlSeconds":300,"grant":"g1","grantTtlSeconds":900}"#;
const PENDING: &str = r#"{"state":"pending","resolve":"library","ttlSeconds":300}"#;
const VERSIONED: &str = r#"{"state":"approved","resolve":"library","ttlSeconds":300,"version":1}"#;

fn parse(text: &str) -> Json {
    voxgig_sekreto::voxgig_plugin::value::parse(text).expect("json")
}

fn quoted(text: &str) -> String {
    voxgig_station::canonical_serialize(&Json::Str(text.to_string()))
}

// --- the fake: HTTP/1.1 by hand, so a header can repeat, carry a latin1
// byte, or stall after the head ---

#[derive(Clone, Debug)]
struct Seen {
    method: String,
    target: String,
    path: String,
    query: BTreeMap<String, String>,
    headers: BTreeMap<String, String>,
    body: Vec<u8>,
}

impl Seen {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(name).map(|v| v.as_str())
    }

    fn json(&self) -> Json {
        parse(&String::from_utf8_lossy(&self.body))
    }

    fn text(&self) -> String {
        String::from_utf8_lossy(&self.body).to_string()
    }
}

struct Reply {
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

fn reply(status: u16, headers: &[(&str, &str)], body: &str) -> Reply {
    Reply {
        status,
        headers: headers
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect(),
        body: body.as_bytes().to_vec(),
    }
}

// Statuses no answer has: the fake holds the connection unanswered until
// the client closes it, or closes it unanswered.
const HELD: u16 = 0;
const CUT: u16 = 1;

fn held() -> Reply {
    reply(HELD, &[], "")
}

fn cut_off() -> Reply {
    reply(CUT, &[], "")
}

fn json_reply(status: u16, body: &str) -> Reply {
    reply(status, &[("Content-Type", "application/json")], body)
}

fn refusal(status: u16, code: &str, message: &str) -> Reply {
    json_reply(
        status,
        &format!(
            r#"{{"error":{{"code":{},"message":{}}}}}"#,
            quoted(code),
            quoted(message)
        ),
    )
}

fn relay(status: &str, extra: &[(&str, &str)], body: &str) -> Reply {
    let mut headers = vec![("Station-Status", status)];
    headers.extend_from_slice(extra);
    reply(200, &headers, body)
}

type Respond = Arc<dyn Fn(&Seen, usize) -> Reply + Send + Sync>;

#[derive(Clone, Default)]
struct Quirks {
    /// Send the head and the start of the body, then hold the connection.
    stall: Vec<&'static str>,
    /// Declare more bytes than are sent, then close.
    cut_short: Vec<&'static str>,
    chunked: Vec<&'static str>,
    /// Send the start of the body, pause, then the rest.
    slow: Vec<&'static str>,
    /// Never answer, and hold the connection.
    silent: Vec<&'static str>,
    /// Close the connection unanswered.
    hangup: Vec<&'static str>,
    delay: Option<Arc<dyn Fn(&Seen, usize) -> u64 + Send + Sync>>,
    v6: bool,
    port: u16,
}

struct Fake {
    port: u16,
    v6: bool,
    seen: Arc<Mutex<Vec<Seen>>>,
    /// The paths whose connection the client closed before the answer ended.
    cut: Arc<Mutex<Vec<String>>>,
    held: Arc<Mutex<Vec<TcpStream>>>,
    stop: Arc<AtomicBool>,
    acceptor: Option<thread::JoinHandle<()>>,
}

impl Fake {
    fn start(respond: Respond, quirks: Quirks) -> std::io::Result<Fake> {
        let host = if quirks.v6 { "[::1]" } else { "127.0.0.1" };
        let listener = TcpListener::bind(format!("{}:{}", host, quirks.port))?;
        listener.set_nonblocking(true)?;
        let port = listener.local_addr()?.port();
        let seen: Arc<Mutex<Vec<Seen>>> = Arc::new(Mutex::new(Vec::new()));
        let cut: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
        let held: Arc<Mutex<Vec<TcpStream>>> = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let quirks = Arc::new(quirks);
        let (s, c, h, st) = (seen.clone(), cut.clone(), held.clone(), stop.clone());
        let acceptor = thread::spawn(move || {
            while !st.load(Ordering::SeqCst) {
                match listener.accept() {
                    Ok((sock, _)) => {
                        let _ = sock.set_nonblocking(false);
                        if let Ok(kept) = sock.try_clone() {
                            lock(&h).push(kept);
                        }
                        let (s, c, r, q, st) = (
                            s.clone(),
                            c.clone(),
                            respond.clone(),
                            quirks.clone(),
                            st.clone(),
                        );
                        thread::spawn(move || serve(sock, &s, &c, &r, &q, &st));
                    }
                    Err(_) => thread::sleep(Duration::from_millis(5)),
                }
            }
        });
        Ok(Fake {
            port,
            v6: quirks_v6(host),
            seen,
            cut,
            held,
            stop,
            acceptor: Some(acceptor),
        })
    }

    fn url(&self) -> String {
        if self.v6 {
            format!("http://[::1]:{}", self.port)
        } else {
            format!("http://127.0.0.1:{}", self.port)
        }
    }

    fn seen(&self) -> Vec<Seen> {
        lock(&self.seen).clone()
    }

    fn calls(&self, path: &str) -> Vec<Seen> {
        self.seen().into_iter().filter(|s| path == s.path).collect()
    }

    fn cut(&self) -> Vec<String> {
        lock(&self.cut).clone()
    }
}

fn quirks_v6(host: &str) -> bool {
    host.starts_with('[')
}

impl Drop for Fake {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(acceptor) = self.acceptor.take() {
            let _ = acceptor.join();
        }
        for sock in lock(&self.held).drain(..) {
            let _ = sock.shutdown(Shutdown::Both);
        }
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn serve(
    mut sock: TcpStream,
    seen: &Mutex<Vec<Seen>>,
    cut: &Mutex<Vec<String>>,
    respond: &Respond,
    quirks: &Quirks,
    stop: &AtomicBool,
) {
    let _ = sock.set_read_timeout(Some(Duration::from_secs(10)));
    let req = match read_request(&mut sock) {
        Some(req) => req,
        None => return,
    };
    let n = {
        let mut all = lock(seen);
        all.push(req.clone());
        all.iter().filter(|s| s.path == req.path).count()
    };
    let path = req.path.as_str();
    let has = |list: &Vec<&'static str>| list.contains(&path);
    if has(&quirks.hangup) {
        let _ = sock.shutdown(Shutdown::Both);
        return;
    }
    if has(&quirks.silent) {
        if hold(&mut sock, stop) {
            lock(cut).push(req.path.clone());
        }
        return;
    }
    if let Some(delay) = &quirks.delay {
        let ms = delay(&req, n);
        if 0 < ms {
            thread::sleep(Duration::from_millis(ms));
        }
    }
    let out = respond(&req, n);
    if HELD == out.status {
        if hold(&mut sock, stop) {
            lock(cut).push(req.path.clone());
        }
        return;
    }
    if CUT == out.status {
        let _ = sock.shutdown(Shutdown::Both);
        return;
    }
    let stall = has(&quirks.stall);
    let chunked = has(&quirks.chunked);
    let size = if has(&quirks.cut_short) {
        out.body.len() + 64
    } else {
        out.body.len()
    };
    let mut head: Vec<u8> =
        format!("HTTP/1.1 {} {}\r\n", out.status, reason(out.status)).into_bytes();
    for (name, value) in &out.headers {
        head.extend_from_slice(name.as_bytes());
        head.extend_from_slice(b": ");
        head.extend(value.chars().map(|c| c as u32 as u8));
        head.extend_from_slice(b"\r\n");
    }
    if chunked {
        head.extend_from_slice(b"Transfer-Encoding: chunked\r\n");
    } else {
        head.extend_from_slice(format!("Content-Length: {}\r\n", size).as_bytes());
    }
    if !stall {
        head.extend_from_slice(b"Connection: close\r\n");
    }
    head.extend_from_slice(b"\r\n");
    let start = out.body.len().min(4);
    let _ = sock.write_all(&head);
    if stall {
        let _ = sock.write_all(&out.body[..start]);
        if hold(&mut sock, stop) {
            lock(cut).push(req.path.clone());
        }
        return;
    }
    if has(&quirks.slow) {
        let _ = sock.write_all(&out.body[..start]);
        let _ = sock.flush();
        thread::sleep(Duration::from_millis(1200));
        let _ = sock.write_all(&out.body[start..]);
    } else if chunked {
        for piece in out.body.chunks(5) {
            let _ = sock.write_all(format!("{:x};x=y\r\n", piece.len()).as_bytes());
            let _ = sock.write_all(piece);
            let _ = sock.write_all(b"\r\n");
            let _ = sock.flush();
        }
        let _ = sock.write_all(b"0\r\n\r\n");
    } else {
        let _ = sock.write_all(&out.body);
    }
    let _ = sock.flush();
    let _ = sock.shutdown(Shutdown::Both);
}

/// Holds the connection until the client closes it, true, or the fake stops.
fn hold(sock: &mut TcpStream, stop: &AtomicBool) -> bool {
    let _ = sock.set_read_timeout(Some(Duration::from_millis(50)));
    let mut buf = [0u8; 256];
    while !stop.load(Ordering::SeqCst) {
        match sock.read(&mut buf) {
            Ok(0) => return true,
            Ok(_) => {}
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) => {}
            Err(_) => return true,
        }
    }
    false
}

fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        _ => "Status",
    }
}

fn read_request(sock: &mut TcpStream) -> Option<Seen> {
    let mut got: Vec<u8> = Vec::new();
    let mut buf = [0u8; 4096];
    let end = loop {
        if let Some(at) = got.windows(4).position(|w| w == b"\r\n\r\n") {
            break at;
        }
        match sock.read(&mut buf) {
            Ok(0) | Err(_) => return None,
            Ok(n) => got.extend_from_slice(&buf[..n]),
        }
    };
    let head = String::from_utf8_lossy(&got[..end]).to_string();
    let mut lines = head.split("\r\n");
    let first: Vec<&str> = lines.next()?.split(' ').collect();
    let (method, target) = (first.first()?.to_string(), first.get(1)?.to_string());
    let mut headers: BTreeMap<String, String> = BTreeMap::new();
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            let name = name.trim().to_ascii_lowercase();
            let value = value.trim().to_string();
            headers
                .entry(name)
                .and_modify(|v| *v = format!("{}, {}", v, value))
                .or_insert(value);
        }
    }
    let mut body = got[end + 4..].to_vec();
    if let Some(len) = headers
        .get("content-length")
        .and_then(|v| v.parse::<usize>().ok())
    {
        while body.len() < len {
            match sock.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => body.extend_from_slice(&buf[..n]),
            }
        }
        body.truncate(len);
    }
    let (path, query) = match target.split_once('?') {
        Some((path, query)) => (path.to_string(), query.to_string()),
        None => (target.clone(), String::new()),
    };
    let query = query
        .split('&')
        .filter(|pair| !pair.is_empty())
        .map(|pair| match pair.split_once('=') {
            Some((k, v)) => (k.to_string(), v.to_string()),
            None => (pair.to_string(), String::new()),
        })
        .collect();
    Some(Seen {
        method,
        target,
        path,
        query,
        headers,
        body,
    })
}

// --- the proxy the fake plays ---

type Count<T> = Arc<dyn Fn(usize) -> T + Send + Sync>;

/// A long-poll's answer, given its instance, the version it holds from and
/// its count from 1; unplayed, it holds until cut.
type Policy = Arc<dyn Fn(&str, f64, usize) -> Reply + Send + Sync>;

#[derive(Clone)]
struct Plays {
    proof: &'static str,
    binding: Count<String>,
    register: Option<Count<Option<Reply>>>,
    events: Option<Count<u16>>,
    forward: Option<Arc<dyn Fn(&Seen, usize) -> Reply + Send + Sync>>,
    policy: Option<Policy>,
    base: Option<&'static str>,
}

impl Default for Plays {
    fn default() -> Plays {
        Plays {
            proof: "good",
            binding: Arc::new(|_| APPROVED.to_string()),
            register: None,
            events: None,
            forward: None,
            policy: None,
            base: None,
        }
    }
}

fn binding_of(text: &'static str) -> Count<String> {
    Arc::new(move |_| text.to_string())
}

fn plays(plays: Plays) -> Respond {
    Arc::new(move |req: &Seen, n: usize| {
        let path = match plays.base {
            Some(base) => match req.path.strip_prefix(base) {
                Some(path) => path.to_string(),
                None => return reply(404, &[], ""),
            },
            None => req.path.clone(),
        };
        if "/v1/health" == path {
            let nonce = req.query.get("nonce").cloned().unwrap_or_default();
            let given = match plays.proof {
                "none" => None,
                "latin1" => Some("\u{e9}".repeat(64)),
                "good" => Some(proof(TOKEN, &nonce)),
                _ => Some(proof("not-the-token", &nonce)),
            };
            let mut headers = vec![("Content-Type", "application/json".to_string())];
            if let Some(given) = given {
                headers.push(("Station-Proof", given));
            }
            return Reply {
                status: 200,
                headers: headers
                    .into_iter()
                    .map(|(k, v)| (k.to_string(), v))
                    .collect(),
                body: br#"{"ok":true,"protocol":1}"#.to_vec(),
            };
        }
        if Some(format!("Bearer {}", TOKEN).as_str()) != req.header("authorization")
            || Some("1") != req.header("station-protocol")
        {
            return refusal(401, "station_token_allow", "no");
        }
        if let Some(instance) = path.strip_prefix("/v1/policy/") {
            let version = req
                .query
                .get("version")
                .and_then(|v| v.parse::<f64>().ok())
                .unwrap_or(f64::NAN);
            return match &plays.policy {
                Some(policy) => policy(instance, version, n),
                None => held(),
            };
        }
        match path.as_str() {
            "/v1/register" => {
                if let Some(answer) = plays.register.as_ref().and_then(|register| register(n)) {
                    return answer;
                }
                json_reply(
                    200,
                    &format!(r#"{{"session":"s{}","binding":{}}}"#, n, (plays.binding)(n)),
                )
            }
            "/v1/events" => match plays.events.as_ref().map_or(200, |events| events(n)) {
                200 => {
                    let lines = req.text().lines().filter(|l| !l.is_empty()).count();
                    json_reply(200, &format!(r#"{{"accepted":{}}}"#, lines))
                }
                status => refusal(status, "station_no_session", "gone"),
            },
            "/v1/session" => json_reply(200, r#"{"ok":true,"removed":true}"#),
            "/v1/forward" => match &plays.forward {
                Some(forward) => forward(req, n),
                None => relay(
                    "201",
                    &[
                        ("Station-Up-Content-Type", "application/json"),
                        ("Station-Up-X-Rep", "a"),
                        ("Station-Up-X-Rep", "b"),
                    ],
                    &format!(r#"{{"echo":{}}}"#, quoted(&jstr(&req.json(), "url"))),
                ),
            },
            _ => refusal(404, "station_no_route", &path),
        }
    })
}

fn fake(given: Plays) -> Fake {
    fake_with(given, Quirks::default())
}

fn fake_with(given: Plays, quirks: Quirks) -> Fake {
    Fake::start(plays(given), quirks).expect("the fake listens")
}

// --- what a case opens, closed at its end ---

static SERIAL: Mutex<()> = Mutex::new(());
static DIRS: AtomicUsize = AtomicUsize::new(0);

struct Scope {
    _serial: MutexGuard<'static, ()>,
    saved: Vec<(&'static str, Option<OsString>)>,
    dirs: Vec<PathBuf>,
}

fn scope() -> Scope {
    let serial = lock(&SERIAL);
    Station::reset();
    let saved = ["HOME", "USERPROFILE", "VOXGIG_STATION_URL"]
        .iter()
        .map(|name| (*name, std::env::var_os(name)))
        .collect();
    Scope {
        _serial: serial,
        saved,
        dirs: Vec::new(),
    }
}

impl Drop for Scope {
    fn drop(&mut self) {
        if let Some(station) = Station::current() {
            station.close();
        }
        Station::reset();
        for (name, value) in &self.saved {
            match value {
                Some(value) => std::env::set_var(name, value),
                None => std::env::remove_var(name),
            }
        }
        for dir in &self.dirs {
            let _ = std::fs::remove_dir_all(dir);
        }
    }
}

impl Scope {
    fn temp(&mut self, prefix: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "{}{}-{}",
            prefix,
            std::process::id(),
            DIRS.fetch_add(1, Ordering::SeqCst)
        ));
        std::fs::create_dir_all(&dir).expect("temp dir");
        self.dirs.push(dir.clone());
        dir
    }

    fn with_token(&mut self, token: Option<&str>) -> PathBuf {
        let home = self.temp("station-attach-");
        std::env::set_var("HOME", &home);
        std::env::remove_var("USERPROFILE");
        std::env::remove_var("VOXGIG_STATION_URL");
        if let Some(token) = token {
            put_token(&home, format!("{}\n", token).as_bytes());
        }
        home
    }
}

fn put_token(home: &Path, bytes: &[u8]) {
    let dir = home.join(".voxgig").join("station");
    std::fs::create_dir_all(&dir).expect("token dir");
    std::fs::write(dir.join("token"), bytes).expect("token");
}

fn use_url(url: &str) {
    std::env::set_var("VOXGIG_STATION_URL", url);
}

fn open(proxy: &str, config: Option<Json>) -> Rc<Station> {
    Station::open(StationOptions {
        proxy: Some(proxy.to_string()),
        config: match config {
            Some(config) => ConfigSource::Value(config),
            None => ConfigSource::None,
        },
        ..Default::default()
    })
}

fn via_proxy(sdk: &str) -> Json {
    parse(&format!(
        r#"{{"station":1,"profiles":{{"default":{{"sdk":{}}}}}}}"#,
        sdk
    ))
}

fn r2() -> Json {
    via_proxy(r#"{"acme":{"resolve":"proxy"}}"#)
}

// --- a bound client, as the generated SDK binds one ---

struct Client {
    binding: Rc<Binding>,
    placeholder: String,
    directs: std::cell::RefCell<Vec<Sent>>,
    _client: Rc<dyn Any>,
}

fn acme_config(slug: &str) -> Json {
    parse(&format!(
        r#"{{"main":{{"slug":"{0}","name":"{0}","version":"1.0.0"}},"options":{{"auth":{{"prefix":"Bearer "}},"server":{{}}}},"entity":{{}}}}"#,
        slug
    ))
}

fn bound(key: &str) -> Client {
    bound_as("acme", key)
}

fn bound_as(slug: &str, key: &str) -> Client {
    bound_with(slug, key, jobj(vec![("active", Json::Bool(true))]))
}

/// Bound with the station feature's own options entry, as a generated
/// constructor binds with the one station hands it.
fn bound_with(slug: &str, key: &str, feature_opts: Json) -> Client {
    let client: Rc<dyn Any> = Rc::new(slug.to_string());
    // A resident key reaches the binding as construction took it out.
    let mut fopts = feature_opts;
    if let (false, Json::Map(entries)) = (key.is_empty(), &mut fopts) {
        let station = Station::current().expect("an open station");
        let built = station.options(&jobj(vec![("apikey", jtext(key))]));
        let token = jget(&built, "feature")
            .and_then(|feature| jget(feature, "station"))
            .and_then(|entry| jget(entry, "station"))
            .cloned()
            .expect("a construction token");
        entries.insert("station".to_string(), token);
    }
    let binding = bind(BindSpec {
        client: client.clone(),
        config: acme_config(slug),
        feature_names: vec!["station".to_string()],
        active_features: jobj(vec![("station", jobj(vec![("active", Json::Bool(true))]))]),
        feature_opts: fopts,
        options: jobj(vec![]),
    })
    .expect("bound");
    Client {
        placeholder: voxgig_station::placeholder_for(&binding.name),
        binding,
        directs: std::cell::RefCell::new(Vec::new()),
        _client: client,
    }
}

#[derive(Clone, Debug)]
struct Sent {
    url: String,
}

struct Op<'a> {
    url: &'a str,
    method: &'a str,
    headers: Vec<(&'a str, String)>,
    body: Body<'a>,
}

fn op(url: &str) -> Op<'_> {
    Op {
        url,
        method: "GET",
        headers: Vec::new(),
        body: Body::None,
    }
}

impl Client {
    fn send(&self, url: &str) -> Way {
        self.send_op(op(url))
    }

    // Reports each answer as the adapter does, a direct one as the body
    // "direct" the base transport would read.
    fn send_op(&self, given: Op) -> Way {
        let mut headers = BTreeMap::new();
        headers.insert(
            "authorization".to_string(),
            format!("Bearer {}", self.placeholder),
        );
        for (name, value) in given.headers {
            headers.insert(name.to_string(), value);
        }
        let corr = Some("c1".to_string());
        let way = self.binding.send(
            corr.clone(),
            &Call {
                live: true,
                fullurl: given.url,
                defurl: None,
                method: given.method,
                headers: &headers,
                body: given.body,
                op: None,
            },
        );
        match &way {
            Way::Relayed(answer) => self.binding.done_ok(
                corr,
                given.method,
                given.url,
                answer.started,
                answer.status,
                answer.bytes,
            ),
            Way::Direct(plan) => {
                self.directs.borrow_mut().push(Sent {
                    url: plan.place(given.url),
                });
                self.binding.done_ok(
                    corr,
                    given.method,
                    given.url,
                    voxgig_station::now_ms(),
                    200,
                    6,
                );
            }
            Way::Failed(_) => {}
        }
        way
    }

    fn directs(&self) -> Vec<Sent> {
        self.directs.borrow().clone()
    }
}

fn named(way: &Way) -> String {
    match way {
        Way::Direct(plan) => format!("direct {:?}", plan),
        Way::Relayed(answer) => format!("relayed {:?}", answer),
        Way::Failed(failure) => format!("failed {:?}", failure),
    }
}

fn relayed(way: Way) -> Relayed {
    match way {
        Way::Relayed(answer) => answer,
        other => panic!("expected a relayed answer, got {}", named(&other)),
    }
}

fn failure(way: Way) -> Failure {
    match way {
        Way::Failed(failure) => failure,
        other => panic!("expected a failure, got {}", named(&other)),
    }
}

fn station_error(way: Way) -> (String, String) {
    match failure(way) {
        Failure::Station(err) => (err.code, err.msg),
        other => panic!("expected a catalog error, got {:?}", other),
    }
}

fn direct_headers(way: Way) -> BTreeMap<String, String> {
    match way {
        Way::Direct(plan) => plan.headers.unwrap_or_default(),
        other => panic!("expected a direct send, got {}", named(&other)),
    }
}

fn is_direct(way: &Way) -> bool {
    matches!(way, Way::Direct(_))
}

fn header_of(answer: &Relayed, name: &str) -> Vec<String> {
    answer
        .headers
        .iter()
        .filter(|(k, _)| k == name)
        .map(|(_, v)| v.clone())
        .collect()
}

// --- reading what happened ---

fn warns(st: &Station) -> Vec<String> {
    st.events()
        .into_iter()
        .filter(|ev| "station" == ev.kind)
        .filter_map(|ev| ev.meta.as_ref().map(|meta| jstr(meta, "warn")))
        .filter(|warn| !warn.is_empty() && !warn.starts_with("a resident credential"))
        .collect()
}

fn warns_with(st: &Station, text: &str) -> usize {
    warns(st).iter().filter(|warn| warn.contains(text)).count()
}

fn proxy_of(st: &Station) -> Json {
    jget(&st.status(), "proxy").cloned().unwrap_or(Json::Null)
}

fn attached(st: &Station) -> bool {
    "attached" == jstr(&st.status(), "mode")
}

fn sessions(st: &Station) -> usize {
    match jget(&proxy_of(st), "sessions") {
        Some(Json::List(items)) => items.len(),
        _ => 0,
    }
}

fn sizes(st: &Station) -> Vec<(i64, i64)> {
    st.events()
        .into_iter()
        .filter_map(|ev| ev.http.map(|http| (http.status, http.bytes)))
        .collect()
}

fn posted(fake: &Fake) -> Vec<Json> {
    fake.calls("/v1/events")
        .iter()
        .flat_map(|call| {
            call.text()
                .lines()
                .filter(|l| !l.is_empty())
                .map(parse)
                .collect::<Vec<_>>()
        })
        .collect()
}

fn until(what: &str, check: impl Fn() -> bool) {
    until_ms(what, 3000, check)
}

fn until_ms(what: &str, ms: u64, check: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_millis(ms);
    while !check() {
        assert!(Instant::now() < deadline, "not met in {}ms: {}", ms, what);
        thread::sleep(Duration::from_millis(10));
    }
}

fn pause(ms: u64) {
    thread::sleep(Duration::from_millis(ms));
}

fn states(st: &Station) -> Vec<String> {
    match jget(&proxy_of(st), "sessions") {
        Some(Json::List(items)) => items.iter().map(|x| jstr(x, "state")).collect(),
        _ => Vec::new(),
    }
}

fn ended(fake: &Fake, id: &str) -> bool {
    fake.calls("/v1/session")
        .iter()
        .any(|x| "DELETE" == x.method && Some(id) == x.header("station-session"))
}

fn polls(fake: &Fake) -> Vec<Seen> {
    fake.seen()
        .into_iter()
        .filter(|x| x.path.starts_with("/v1/policy/"))
        .collect()
}

fn at_version(version: f64) -> Reply {
    json_reply(
        200,
        &format!(
            r#"{{"ref":"acme","version":{},"state":"approved"}}"#,
            version
        ),
    )
}

fn wait_for(gate: &AtomicBool) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !gate.load(Ordering::SeqCst) && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(10));
    }
}

// This process's threads of that name, where /proc lists them.
fn threads_named(name: &str) -> Option<usize> {
    let tasks = std::fs::read_dir("/proc/self/task").ok()?;
    Some(
        tasks
            .filter_map(|task| std::fs::read_to_string(task.ok()?.path().join("comm")).ok())
            .filter(|comm| name == comm.trim_end())
            .count(),
    )
}

fn has_sessions(st: &Station) -> bool {
    0 < sessions(st)
}

fn session_ids(calls: &[Seen]) -> Vec<String> {
    calls
        .iter()
        .map(|x| x.header("station-session").unwrap_or("").to_string())
        .collect()
}

/// The paths of the http events posted to /v1/events, in the order posted.
fn posted_paths(fake: &Fake) -> Vec<String> {
    posted(fake)
        .iter()
        .filter(|ev| "http" == jstr(ev, "kind"))
        .map(|ev| {
            jget(ev, "http")
                .map(|http| jstr(http, "path"))
                .unwrap_or_default()
        })
        .collect()
}

fn delay(by: impl Fn(&Seen, usize) -> u64 + Send + Sync + 'static) -> Quirks {
    Quirks {
        delay: Some(Arc::new(by)),
        ..Default::default()
    }
}

fn solo(st: &Station) -> bool {
    "solo" == jstr(&proxy_of(st), "state")
}

fn no_relay() -> Option<Arc<dyn Fn(&Seen, usize) -> Reply + Send + Sync>> {
    Some(Arc::new(|_: &Seen, _: usize| reply(200, &[], "no relay")))
}

// --- the link alone, for what the station's own thread cannot show ---

fn link_to(fake: &Fake) -> Arc<ProxyLink> {
    let (link, cause) = ProxyLink::start(&fake.url(), "app".to_string()).expect("a link");
    assert_eq!(None, cause);
    Arc::new(link)
}

fn acme_session(link: &ProxyLink) {
    assert!(link.attached(3000), "attached");
    link.bind("acme", &parse(r#"{"slug":"acme"}"#), "acme");
    assert!(link.session("acme", 3000).is_some(), "a session");
}

fn http_line(plugin: &str, path: &str) -> String {
    format!(
        r#"{{"http":{{"path":{}}},"kind":"http","plugin":{},"t":1}}"#,
        quoted(path),
        quoted(plugin)
    )
}

// --- the cases ---

#[test]
fn a_proxy_that_proves_the_token_carries_the_operation_as_an_envelope() {
    let mut s = scope();
    let home = s.with_token(Some(TOKEN));
    let app = home.join("app");
    std::fs::create_dir_all(&app).unwrap();
    std::fs::write(
        app.join("Cargo.toml"),
        "[package]\nname = \"attach_app\"\nversion = \"0.1.0\"\n",
    )
    .unwrap();
    let fake = fake(Plays::default());
    let st = Station::open(StationOptions {
        proxy: Some(fake.url()),
        config: ConfigSource::None,
        folder: Some(app),
        ..Default::default()
    });
    until("attached", || attached(&st));
    let c = bound(VALUE);
    let answer = relayed(c.send("http://api.test/notes?q=1"));

    assert_eq!(201, answer.status);
    assert_eq!("Created", answer.status_text);
    assert_eq!(
        vec!["a", "b"],
        header_of(&answer, "x-rep"),
        "a repeated header, both values in order"
    );
    assert_eq!(vec!["application/json"], header_of(&answer, "content-type"));
    assert_eq!(
        br#"{"echo":"http://api.test/notes?q=1"}"#.to_vec(),
        answer.body
    );
    assert_eq!(answer.body.len() as i64, answer.bytes);

    let reg = fake.calls("/v1/register")[0].json();
    assert_eq!("acme", jstr(&reg, "instance"));
    let process = jget(&reg, "process").unwrap();
    assert_eq!("rust", jstr(process, "lang"));
    assert_eq!("attach_app", jstr(process, "app"));
    assert!(matches!(jget(process, "pid"), Some(Json::Num(_))));
    assert_eq!("acme", jstr(jget(&reg, "descriptor").unwrap(), "slug"));

    let probe = &fake.calls("/v1/health")[0];
    let nonce = probe.query.get("nonce").cloned().unwrap_or_default();
    assert!(
        64 == nonce.len() && nonce.bytes().all(|b| b.is_ascii_hexdigit()),
        "a nonce of 32 bytes"
    );
    assert_eq!(None, probe.header("authorization"), "and no token");

    let fwd = &fake.calls("/v1/forward")[0];
    assert_eq!(
        Some(format!("127.0.0.1:{}", fake.port).as_str()),
        fwd.header("host"),
        "the port too, as it is not 80"
    );
    assert_eq!(Some("s1"), fwd.header("station-session"));
    assert_eq!(Some("acme"), fwd.header("station-plugin"));
    assert_eq!(Some("c1"), fwd.header("station-corr"));
    assert_eq!(Some("authorization"), fwd.header("station-redact"));
    assert_eq!(None, fwd.header("station-grant"));
    assert_eq!(None, fwd.header("user-agent"));
    assert_eq!(
        format!(
            r#"{{"body":"","headers":{{"authorization":"Bearer {}"}},"method":"GET","url":"http://api.test/notes?q=1"}}"#,
            VALUE
        ),
        voxgig_station::canonical_serialize(&fwd.json())
    );

    let events = st.events();
    let http = events
        .iter()
        .find_map(|ev| ev.http.clone())
        .expect("an http event");
    assert_eq!(201, http.status);
    assert!(
        !format!("{:?}", events).contains(VALUE),
        "no event carries the value"
    );

    st.close();
    let ended: Vec<(String, String)> = fake
        .calls("/v1/session")
        .iter()
        .map(|x| {
            (
                x.method.clone(),
                x.header("station-session").unwrap_or("").to_string(),
            )
        })
        .collect();
    assert_eq!(vec![("DELETE".to_string(), "s1".to_string())], ended);
    assert!(
        posted(&fake)
            .iter()
            .any(|ev| "http" == jstr(ev, "kind") && "acme" == jstr(ev, "plugin")),
        "the events reached the proxy"
    );
    assert!(
        !fake
            .seen()
            .iter()
            .any(|x| x.text().contains(VALUE) && "/v1/forward" != x.path),
        "only the envelope carries the value, and Station-Redact names it"
    );
    assert!(
        polls(&fake).is_empty(),
        "a binding without a version starts no poll"
    );
}

#[test]
fn without_a_token_file_the_library_is_solo_at_once_warning_at_construction() {
    let mut s = scope();
    s.with_token(None);
    let st = open("auto", None);
    assert_eq!(vec!["proxy absent (not found); running solo"], warns(&st));
    assert_eq!("solo", jstr(&st.status(), "mode"));
    assert_eq!("solo", jstr(&proxy_of(&st), "state"));
    assert_eq!("not found", jstr(&proxy_of(&st), "cause"));
    let c = bound(VALUE);
    assert_eq!(
        Some(&format!("Bearer {}", VALUE)),
        direct_headers(c.send("http://api.test/x")).get("authorization")
    );
    assert_eq!(
        r#"{"dropped":0,"queued":0}"#,
        voxgig_station::canonical_serialize(jget(&proxy_of(&st), "events").unwrap()),
        "a link that never attached keeps no events for a proxy"
    );
}

#[test]
fn a_proxy_that_cannot_prove_the_token_reads_as_absence() {
    for given in ["wrong", "none", "latin1"] {
        let mut s = scope();
        s.with_token(Some(TOKEN));
        let fake = fake(Plays {
            proof: given,
            ..Default::default()
        });
        let st = open(&fake.url(), None);
        until("solo", || "solo" == jstr(&proxy_of(&st), "state"));
        until("the warning", || {
            vec!["proxy absent (proof-of-token failed); running solo"] == warns(&st)
        });
        let c = bound(VALUE);
        let sent = direct_headers(c.send("http://api.test/x"));
        assert_eq!(
            Some(&format!("Bearer {}", VALUE)),
            sent.get("authorization"),
            "{} proof",
            given
        );
        assert!(
            fake.seen().iter().all(|x| "/v1/health" == x.path),
            "nothing but the probe reached it"
        );
        drop(fake);
        drop(s);
    }
}

#[test]
fn an_https_proxy_reads_as_absence_as_rust_attaches_over_http_only() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let st = open("https://127.0.0.1:9", None);
    until("solo", || "solo" == jstr(&proxy_of(&st), "state"));
    until("the warning", || {
        vec!["proxy absent (not found: rust attaches over http only); running solo"] == warns(&st)
    });
}

#[test]
fn require_fails_each_operation_with_station_no_proxy_naming_the_cause() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let url = {
        let fake = fake(Plays::default());
        fake.url()
    };
    use_url(&url);
    let st = open("require", None);
    let c = bound(VALUE);
    let (code, message) = station_error(c.send("http://api.test/x"));
    assert_eq!("station_no_proxy", code);
    assert_eq!(
        r#"proxy: "require" is set and no proxy is attached (not found)"#,
        message
    );
    until("the warning", || {
        vec!["proxy not attached (not found); every operation fails station_no_proxy until it is"]
            == warns(&st)
    });
}

#[test]
fn require_waits_for_the_probe_then_sends_through_the_proxy() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays::default());
    use_url(&fake.url());
    let _st = open("require", None);
    let c = bound(VALUE);
    assert_eq!(201, relayed(c.send("http://api.test/x")).status);
}

#[test]
fn r2_never_resolves_in_process_the_placeholder_rides_with_the_grant() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(GRANT),
        ..Default::default()
    });
    let st = open(&fake.url(), Some(r2()));
    let c = bound("");
    assert_eq!(201, relayed(c.send("http://api.test/x")).status);
    let fwd = &fake.calls("/v1/forward")[0];
    assert_eq!(Some("g1"), fwd.header("station-grant"));
    assert_eq!(None, fwd.header("station-redact"), "nothing to redact");
    assert_eq!(
        "Bearer [station:acme]",
        jstr(jget(&fwd.json(), "headers").unwrap(), "authorization")
    );
    assert_eq!("R2", st.plugins()[0].rung);
}

#[test]
fn r2_without_a_proxy_fails_closed_and_never_falls_back_to_the_chain() {
    let mut s = scope();
    s.with_token(None);
    let _st = open("auto", Some(r2()));
    let c = bound(VALUE);
    let (code, message) = station_error(c.send("http://api.test/x"));
    assert_eq!("station_no_proxy", code);
    assert_eq!(
        r#"instance "acme" resolves its secret through the proxy (resolve: proxy), and no proxy is attached (not found)"#,
        message
    );
}

#[test]
fn r2_pending_approval_at_the_proxy_fails_closed_naming_the_approval() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(PENDING),
        ..Default::default()
    });
    let _st = open(&fake.url(), Some(r2()));
    let c = bound("");
    let (code, message) = station_error(c.send("http://api.test/x"));
    assert_eq!("station_no_proxy", code);
    assert!(
        message.contains("voxgig-station approve acme"),
        "{}",
        message
    );
    assert!(fake.calls("/v1/forward").is_empty());
}

#[test]
fn a_policy_mode_an_attached_proxy_does_not_serve_fails_closed_naming_it() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays::default());
    let st = open(
        &fake.url(),
        Some(via_proxy(r#"{"acme":{"policy":{"mode":"record"}}}"#)),
    );
    until("attached", || attached(&st));
    let c = bound(VALUE);
    let (code, message) = station_error(c.send("http://api.test/x"));
    assert_eq!("station_no_proxy", code);
    assert_eq!(
        r#"policy mode "record" for plugin "acme" needs a proxy that serves it, and the attached one does not"#,
        message
    );
    assert!(fake.calls("/v1/forward").is_empty());
}

#[test]
fn the_proxys_refusals_map_onto_the_catalog() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let next = Arc::new(Mutex::new("host"));
    let picked = next.clone();
    let fake = fake(Plays {
        forward: Some(Arc::new(move |_, _| match *lock(&picked) {
            "host" => refusal(403, "station_host_allow", "egress denied"),
            "invalid" => refusal(400, "station_forward_invalid", "bad envelope"),
            _ => refusal(
                502,
                "station_upstream",
                &format!("upstream request failed: refused {}", VALUE),
            ),
        })),
        ..Default::default()
    });
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);

    let (code, message) = station_error(c.send("http://api.test/x"));
    assert_eq!(
        ("station_host_allow", "egress denied"),
        (code.as_str(), message.as_str())
    );

    *lock(&next) = "invalid";
    let (code, message) = station_error(c.send("http://api.test/x"));
    assert_eq!("station_protocol", code, "a request the library built");
    assert_eq!(
        "the proxy refused a request this library built: bad envelope",
        message
    );

    *lock(&next) = "upstream";
    match failure(c.send("http://api.test/x")) {
        Failure::Transport(message) => {
            assert!(
                message.contains("upstream request failed: refused"),
                "{}",
                message
            );
            assert!(!message.contains(VALUE), "the value is redacted");
        }
        other => panic!("a transport error, as the fetcher gives one: {:?}", other),
    }
    assert!(attached(&st), "a refusal is not a lost proxy");
}

#[test]
fn an_expired_grant_re_registers_once_and_the_operation_goes_through() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(
            r#"{"state":"approved","resolve":"proxy","ttlSeconds":300,"grant":"g1","grantTtlSeconds":900,"version":1}"#,
        ),
        forward: Some(Arc::new(|_, n| {
            if 1 == n {
                refusal(403, "station_grant_expired", "expired")
            } else {
                relay("200", &[], "ok")
            }
        })),
        ..Default::default()
    });
    let _st = open(&fake.url(), Some(r2()));
    let c = bound("");
    assert_eq!(
        b"ok".to_vec(),
        relayed(c.send("http://api.test/x")).body,
        "sent once more"
    );
    let seen: Vec<String> = fake
        .calls("/v1/forward")
        .iter()
        .map(|x| x.header("station-session").unwrap_or("").to_string())
        .collect();
    assert_eq!(vec!["s1", "s2"], seen);
    until("the old session ended", || ended(&fake, "s1"));
    until("the old poll cut, while the new one holds", || {
        2 == polls(&fake).len() && 1 == fake.cut().len()
    });
    assert_eq!(
        vec!["/v1/policy/acme"],
        fake.cut(),
        "and its poll, while the new one holds"
    );
}

#[test]
fn an_expired_grant_whose_renewal_is_refused_fails_the_operation_with_the_expiry() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(GRANT),
        register: Some(Arc::new(|n| {
            (n > 1).then(|| refusal(403, "station_token_allow", "no"))
        })),
        forward: Some(Arc::new(|_, _| {
            refusal(403, "station_grant_expired", "expired")
        })),
        ..Default::default()
    });
    let _st = open(&fake.url(), Some(r2()));
    let c = bound("");
    assert_eq!(
        "station_grant_expired",
        station_error(c.send("http://api.test/x")).0
    );
    assert_eq!(1, fake.calls("/v1/forward").len(), "not sent again");
}

#[test]
fn a_session_polls_its_policy_from_the_bindings_version_and_registers_again_once_it_moves() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let polled: Arc<Mutex<Vec<(String, f64)>>> = Arc::default();
    let gate = Arc::new(AtomicBool::new(false));
    let (record, opened) = (polled.clone(), gate.clone());
    let fake = fake(Plays {
        binding: Arc::new(|n| {
            format!(
                r#"{{"state":"{}","resolve":"library","ttlSeconds":300,"version":{}}}"#,
                if 1 == n { "pending" } else { "approved" },
                n
            )
        }),
        policy: Some(Arc::new(move |instance, version, n| {
            lock(&record).push((instance.to_string(), version));
            if 1 == n {
                wait_for(&opened);
                at_version(2.0)
            } else {
                held()
            }
        })),
        ..Default::default()
    });
    let st = open(&fake.url(), None);
    let _c = bound(VALUE);
    until("the first poll", || 1 == lock(&polled).len());
    assert_eq!(vec!["pending"], states(&st));
    gate.store(true, Ordering::SeqCst);
    until("the second poll", || 2 == lock(&polled).len());
    assert_eq!(
        vec![("acme".to_string(), 1.0), ("acme".to_string(), 2.0)],
        *lock(&polled)
    );
    assert_eq!(vec!["approved"], states(&st));
    until("the session the old policy bound is ended", || {
        ended(&fake, "s1")
    });
    assert!(fake.cut().is_empty(), "nothing cut");
    let started = Instant::now();
    st.close();
    let took = started.elapsed();
    assert!(took < Duration::from_millis(1000), "close took {:?}", took);
    until_ms("close ended the held poll", 1000, || 1 == fake.cut().len());
    assert_eq!(vec!["/v1/policy/acme"], fake.cut());
}

fn a_poll_answered_at_the_same_version_is_held_again_and_one_failed_waits(
    failed: impl Fn() -> Reply + Send + Sync + 'static,
) {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let polled: Arc<Mutex<Vec<f64>>> = Arc::default();
    let record = polled.clone();
    let fake = fake(Plays {
        binding: binding_of(
            r#"{"state":"approved","resolve":"library","ttlSeconds":300,"version":4}"#,
        ),
        policy: Some(Arc::new(move |_, version, n| {
            lock(&record).push(version);
            match n {
                1 | 2 => at_version(version),
                3 => failed(),
                _ => held(),
            }
        })),
        ..Default::default()
    });
    let st = open(&fake.url(), None);
    let _c = bound(VALUE);
    until("three polls", || 3 == lock(&polled).len());
    pause(400);
    assert_eq!(
        vec![4.0, 4.0, 4.0],
        *lock(&polled),
        "nothing polls again before the heartbeat"
    );
    assert_eq!(
        1,
        fake.calls("/v1/register").len(),
        "an unmoved version registers nothing"
    );
    assert!(attached(&st), "a failed poll is not a lost proxy");
}

#[test]
fn a_poll_answered_at_the_same_version_is_held_again_and_one_refused_waits_for_the_heartbeat() {
    a_poll_answered_at_the_same_version_is_held_again_and_one_failed_waits(|| {
        refusal(500, "station_no_route", "no")
    });
}

#[test]
fn a_poll_answered_at_the_same_version_is_held_again_and_one_cut_short_waits_for_the_heartbeat() {
    a_poll_answered_at_the_same_version_is_held_again_and_one_failed_waits(cut_off);
}

#[test]
fn a_poll_answered_at_the_same_version_is_held_again_and_one_not_json_waits_for_the_heartbeat() {
    for text in [
        r#"{"version":5,"x":NaN}"#,
        r#"{"version":5}/**/"#,
        r#"{"version":5,"x":01}"#,
    ] {
        a_poll_answered_at_the_same_version_is_held_again_and_one_failed_waits(move || {
            json_reply(200, text)
        });
    }
}

#[test]
fn the_heartbeat_starts_a_refused_poll_again() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(
            r#"{"state":"approved","resolve":"library","ttlSeconds":0.6,"version":1}"#,
        ),
        policy: Some(Arc::new(|_, _, _| refusal(500, "station_no_route", "no"))),
        ..Default::default()
    });
    let _st = open(&fake.url(), None);
    let _c = bound(VALUE);
    until_ms("three polls", 2000, || 3 <= polls(&fake).len());
}

#[test]
fn losing_the_proxy_ends_the_held_poll() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(VERSIONED),
        forward: Some(Arc::new(|_, _| refusal(401, "station_token_allow", "no"))),
        ..Default::default()
    });
    let st = open(&fake.url(), None);
    let c = bound(VALUE);
    until("the poll held", || 1 == polls(&fake).len());
    c.send("http://api.test/x");
    assert_eq!("solo", jstr(&st.status(), "mode"));
    until_ms("the held poll ended", 1000, || 1 == fake.cut().len());
    assert_eq!(vec!["/v1/policy/acme"], fake.cut());
}

#[test]
fn a_lost_proxy_degrades_r1_to_direct_when_the_envelope_never_arrived() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays::default());
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    until("a session", || 1 == sessions(&st));
    drop(fake);

    assert!(is_direct(&c.send("http://api.test/x")));
    assert_eq!(1, c.directs().len());
    assert_eq!("solo", jstr(&st.status(), "mode"));
    assert_eq!(0, sessions(&st), "its sessions went with it");
    assert_eq!(
        vec!["proxy absent (lost: ECONNREFUSED); running solo"],
        warns(&st)
    );
}

#[test]
fn a_credential_in_the_url_goes_directly_with_one_warning() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays::default());
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    let url = format!(
        "http://api.test/x?key={}",
        voxgig_station::encode_query_value(&c.placeholder)
    );
    c.send(&url);
    c.send(&url);
    let directs = c.directs();
    assert_eq!(2, directs.len());
    assert_eq!(format!("http://api.test/x?key={}", VALUE), directs[0].url);
    assert!(
        fake.calls("/v1/forward").is_empty(),
        "the proxy never saw it"
    );
    assert_eq!(
        vec![
            r#"the credential of "acme" goes in the URL, where the proxy would capture it (station-attach.md §7); it goes directly instead"#
        ],
        warns(&st)
    );
}

#[test]
fn an_r2_placeholder_in_the_url_fails_closed_naming_the_gap() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(GRANT),
        ..Default::default()
    });
    let _st = open(&fake.url(), Some(r2()));
    let c = bound("");
    let url = format!(
        "http://api.test/x?key={}",
        voxgig_station::encode_query_value(&c.placeholder)
    );
    let (code, message) = station_error(c.send(&url));
    assert_eq!("station_no_proxy", code);
    assert_eq!(
        r#"the credential of "acme" goes in the URL, where the proxy cannot place it (station-attach.md §7)"#,
        message
    );
    assert!(c.directs().is_empty());
    assert!(fake.calls("/v1/forward").is_empty());
}

#[test]
fn a_credential_in_the_url_rides_as_station_credential_to_a_proxy_that_carries_url() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let value = "sk live/1&\u{e9}";
    let fake = fake(Plays {
        binding: binding_of(CARRIES),
        ..Default::default()
    });
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(value);
    let url = format!(
        "http://api.test/x?key={}&q=1",
        voxgig_station::encode_query_value(&c.placeholder)
    );
    assert_eq!(201, relayed(c.send(&url)).status);
    assert!(c.directs().is_empty());

    let fwd = &fake.calls("/v1/forward")[0];
    assert_eq!(
        Some("sk%20live%2F1%26%C3%A9"),
        fwd.header("station-credential"),
        "the value, encoded"
    );
    assert_eq!(Some("authorization"), fwd.header("station-redact"));
    let env = fwd.json();
    assert_eq!(url, jstr(&env, "url"), "the envelope keeps the placeholder");
    assert_eq!(
        format!("Bearer {}", value),
        jstr(jget(&env, "headers").unwrap(), "authorization")
    );
    assert_eq!(0, warns_with(&st, "goes in the URL"));
    let events = format!("{:?}", st.events());
    assert!(!events.contains("sk%20live") && !events.contains(value));
}

#[test]
fn an_r2_placeholder_in_the_url_goes_to_a_proxy_that_carries_url_for_it_to_place() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(
            r#"{"state":"approved","resolve":"proxy","ttlSeconds":300,"grant":"g1","grantTtlSeconds":900,"carries":["body","url"]}"#,
        ),
        ..Default::default()
    });
    let _st = open(&fake.url(), Some(r2()));
    let c = bound("");
    let url = format!(
        "http://api.test/x?key={}",
        voxgig_station::encode_query_value(&c.placeholder)
    );
    assert_eq!(201, relayed(c.send(&url)).status);
    assert!(c.directs().is_empty());
    let fwd = &fake.calls("/v1/forward")[0];
    assert_eq!(Some("g1"), fwd.header("station-grant"));
    assert_eq!(
        None,
        fwd.header("station-credential"),
        "the library holds no value to send"
    );
    assert_eq!(url, jstr(&fwd.json(), "url"));
}

#[test]
fn bytes_go_as_base64_to_a_proxy_that_carries_body_and_utf8_stays_text() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(CARRIES),
        ..Default::default()
    });
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    let bytes = [0u8, 1, 0xfe, 0xff];
    let answer = c.send_op(Op {
        method: "PUT",
        headers: vec![("content-type", "application/octet-stream".to_string())],
        body: Body::Bytes(&bytes),
        ..op("http://api.test/up")
    });
    assert_eq!(201, relayed(answer).status);
    let env = fake.calls("/v1/forward")[0].json();
    assert_eq!("AAH+/w==", jstr(jget(&env, "body").unwrap(), "base64"));
    assert_eq!(
        "application/octet-stream",
        jstr(jget(&env, "headers").unwrap(), "content-type")
    );
    assert_eq!("PUT", jstr(&env, "method"));

    let text = br#"{"a":1}"#;
    assert_eq!(
        201,
        relayed(c.send_op(Op {
            method: "PUT",
            body: Body::Bytes(text),
            ..op("http://api.test/up")
        }))
        .status
    );
    assert_eq!(
        r#"{"a":1}"#,
        jstr(&fake.calls("/v1/forward")[1].json(), "body")
    );
    let headers = jget(&fake.calls("/v1/forward")[1].json(), "headers")
        .cloned()
        .unwrap();
    assert!(
        jget(&headers, "content-type").is_none(),
        "rust adds no type"
    );
    assert!(c.directs().is_empty());
}

#[test]
fn bytes_go_directly_with_one_warning_past_a_proxy_that_does_not_carry_body() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays::default());
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    let bytes = [0xffu8, 0xfe];
    for _ in 0..2 {
        assert!(is_direct(&c.send_op(Op {
            method: "PUT",
            body: Body::Bytes(&bytes),
            ..op("http://api.test/up")
        })));
    }
    assert!(fake.calls("/v1/forward").is_empty());
    assert_eq!(1, warns_with(&st, "is not text"));
}

#[test]
fn a_stream_is_carried_by_no_proxy_and_goes_directly() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(CARRIES),
        ..Default::default()
    });
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    assert!(is_direct(&c.send_op(Op {
        method: "PUT",
        body: Body::Other,
        ..op("http://api.test/up")
    })));
    assert!(fake.calls("/v1/forward").is_empty());
    assert_eq!(1, warns_with(&st, "neither text nor bytes"));
}

#[test]
fn what_a_forward_carries_follows_the_binding_a_renewal_brings() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: Arc::new(|n| if 1 == n { CARRIES } else { APPROVED }.to_string()),
        forward: Some(Arc::new(|_, _| refusal(404, "station_no_session", "gone"))),
        ..Default::default()
    });
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    until("a session", || 1 == sessions(&st));
    let url = format!(
        "http://api.test/x?key={}",
        voxgig_station::encode_query_value(&c.placeholder)
    );
    assert!(is_direct(&c.send(&url)));
    assert_eq!(
        1,
        fake.calls("/v1/forward").len(),
        "the renewed proxy does not carry url, so the second attempt never reaches it"
    );
    assert_eq!(
        format!("http://api.test/x?key={}", VALUE),
        c.directs()[0].url
    );
    assert_eq!(1, warns_with(&st, "goes in the URL"));
}

#[test]
fn a_status_with_no_body_gets_an_empty_one_as_the_fetcher_reads_it() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        forward: Some(Arc::new(|_, n| {
            relay(["204", "205", "304"][n - 1], &[], "x")
        })),
        ..Default::default()
    });
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    for status in [204, 205, 304] {
        let answer = relayed(c.send_op(Op {
            method: "DELETE",
            ..op("http://api.test/x")
        }));
        assert_eq!(status, answer.status);
        assert!(answer.body.is_empty());
    }
    assert_eq!(vec![(204, 0), (205, 0), (304, 0)], sizes(&st));
}

#[test]
fn warm_never_resolves_an_r2_secret_in_process() {
    let mut s = scope();
    s.with_token(None);
    let st = open(
        "auto",
        Some(via_proxy(
            r#"{"acme":{"resolve":"proxy"},"acme$later":{"resolve":"proxy"}}"#,
        )),
    );
    let _c = bound(VALUE);
    let names = ["acme".to_string(), "acme$later".to_string()];
    let warmed = st.warm(Some(&names));
    assert!(
        warmed.warmed.is_empty(),
        "the broker holds the hoisted value, so a local resolution would have warmed it"
    );
    assert_eq!(vec!["acme", "acme$later"], warmed.missed);
}

#[test]
fn warm_reports_an_r2_instance_warm_once_the_proxy_holds_a_grant() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(GRANT),
        ..Default::default()
    });
    let st = open(&fake.url(), Some(r2()));
    let _c = bound("");
    let warmed = st.warm(Some(&["acme".to_string()]));
    assert_eq!(
        (vec!["acme".to_string()], Vec::<String>::new()),
        (warmed.warmed, warmed.missed)
    );
}

#[test]
fn warm_reports_an_r2_instance_missed_while_its_approval_is_pending() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(PENDING),
        ..Default::default()
    });
    let st = open(&fake.url(), Some(r2()));
    let _c = bound("");
    let warmed = st.warm(Some(&["acme".to_string()]));
    assert_eq!(
        (Vec::<String>::new(), vec!["acme".to_string()]),
        (warmed.warmed, warmed.missed)
    );
}

#[test]
fn an_adapter_generated_before_the_envelope_goes_directly_with_one_warning() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays::default());
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    let headers: BTreeMap<String, String> = [(
        "authorization".to_string(),
        format!("Bearer {}", c.placeholder),
    )]
    .into_iter()
    .collect();
    for _ in 0..2 {
        let plan = c
            .binding
            .prepare(None, true, "http://api.test/x", &headers)
            .expect("a plan");
        assert_eq!(
            Some(&format!("Bearer {}", VALUE)),
            plan.headers.unwrap_or_default().get("authorization")
        );
    }
    assert!(fake.calls("/v1/forward").is_empty());
    assert_eq!(
        vec![
            r#"the adapter of "acme" cannot hand its request to the proxy (station-attach.md §7); it goes directly instead"#
        ],
        warns(&st)
    );
}

#[test]
fn an_older_adapter_under_r2_fails_closed() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(GRANT),
        ..Default::default()
    });
    let st = open(&fake.url(), Some(r2()));
    until("attached", || attached(&st));
    let c = bound("");
    let err = c
        .binding
        .prepare(None, true, "http://api.test/x", &BTreeMap::new())
        .expect_err("refused");
    assert_eq!("station_no_proxy", err.code);
    assert!(
        err.msg.contains("cannot hand its request to the proxy"),
        "{}",
        err.msg
    );
    assert!(fake.calls("/v1/forward").is_empty());
}

#[test]
fn an_auto_mode_station_reattaches_once_the_proxy_is_back() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let first = fake(Plays::default());
    let port = first.port;
    let st = open(&first.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    until("a session", || 1 == sessions(&st));
    drop(first);
    c.send("http://api.test/x");
    assert_eq!("solo", jstr(&st.status(), "mode"));

    let back = fake_with(
        Plays::default(),
        Quirks {
            port,
            ..Default::default()
        },
    );
    pause(1100);
    c.send("http://api.test/x");
    until("attached again", || attached(&st));
    until("a session again", || 1 == sessions(&st));
    assert_eq!(201, relayed(c.send("http://api.test/x")).status);
    assert_eq!(
        2,
        c.directs().len(),
        "only the operations before reattaching went direct"
    );
    assert!(!back.calls("/v1/forward").is_empty());
    assert_eq!(
        1,
        back.calls("/v1/register").len(),
        "registered anew with the proxy that came back"
    );
}

#[test]
fn a_failed_reprobe_waits_out_the_next_backoff_before_probing_again() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let first = fake(Plays::default());
    let port = first.port;
    let st = open(&first.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    until("a session", || 1 == sessions(&st));
    drop(first);
    c.send("http://api.test/x");
    assert_eq!("solo", jstr(&st.status(), "mode"));

    let wrong = fake_with(
        Plays {
            proof: "wrong",
            ..Default::default()
        },
        Quirks {
            port,
            ..Default::default()
        },
    );
    let probes = || wrong.calls("/v1/health").len();
    pause(1100);
    c.send("http://api.test/x");
    until("one reprobe", || {
        1 == probes() && "solo" == jstr(&proxy_of(&st), "state")
    });
    for _ in 0..5 {
        c.send("http://api.test/x");
    }
    pause(100);
    assert_eq!(1, probes(), "the next probe waits for the doubled backoff");
    pause(1000);
    c.send("http://api.test/x");
    pause(100);
    assert_eq!(1, probes(), "two seconds, not the one before it");
}

#[test]
fn attaching_resets_the_reprobe_backoff() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let wrong = fake(Plays {
        proof: "wrong",
        ..Default::default()
    });
    let port = wrong.port;
    use_url(&wrong.url());
    let st = open("require", None);
    let c = bound(VALUE);
    until("solo", || "solo" == jstr(&proxy_of(&st), "state"));
    drop(wrong);

    let good = fake_with(
        Plays::default(),
        Quirks {
            port,
            ..Default::default()
        },
    );
    pause(1100);
    assert_eq!(
        201,
        relayed(c.send("http://api.test/x")).status,
        "attached at the first reprobe"
    );
    drop(good);
    assert_eq!(
        "station_no_proxy",
        station_error(c.send("http://api.test/x")).0
    );

    let _again = fake_with(
        Plays::default(),
        Quirks {
            port,
            ..Default::default()
        },
    );
    pause(1100);
    assert_eq!(
        201,
        relayed(c.send("http://api.test/x")).status,
        "a second after the loss, not the two it had grown to"
    );
}

#[test]
fn require_reads_the_token_file_again_before_each_reprobe() {
    let mut s = scope();
    let home = s.with_token(None);
    let fake = fake(Plays::default());
    use_url(&fake.url());
    let _st = open("require", None);
    let c = bound(VALUE);
    assert_eq!(
        "station_no_proxy",
        station_error(c.send("http://api.test/x")).0,
        "no token yet"
    );
    put_token(&home, format!("{}\n", TOKEN).as_bytes());
    pause(1100);
    assert_eq!(201, relayed(c.send("http://api.test/x")).status);
    assert!(c.directs().is_empty());
}

#[test]
fn heartbeats_keep_an_idle_session_inside_a_short_ttl() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(r#"{"state":"approved","resolve":"library","ttlSeconds":0.3}"#),
        ..Default::default()
    });
    let st = open(&fake.url(), None);
    let _c = bound(VALUE);
    until("a session", || 1 == sessions(&st));
    let beats = || {
        fake.calls("/v1/events")
            .iter()
            .filter(|x| x.body.is_empty() && Some("s1") == x.header("station-session"))
            .count()
    };
    until_ms("two beats", 2000, || 2 <= beats());
    // A third of the TTL apart: one a TTL would take 1.2s for four more.
    until_ms("six beats", 1000, || 6 <= beats());
}

#[test]
fn the_links_threads_end_once_the_station_lets_go_of_it() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(r#"{"state":"approved","resolve":"library","ttlSeconds":0.3}"#),
        ..Default::default()
    });
    let before = threads_named("station-timers");
    let link = link_to(&fake);
    acme_session(&link);
    let beats = || {
        fake.calls("/v1/events")
            .iter()
            .filter(|x| x.body.is_empty())
            .count()
    };
    until("a beat", || 1 <= beats());
    drop(link);
    pause(150);
    let after = beats();
    pause(500);
    assert_eq!(after, beats(), "no beat once the link is let go");
    match before {
        Some(before) => until("the timers thread ends", || {
            threads_named("station-timers").is_some_and(|now| now <= before)
        }),
        None => eprintln!("skipped: no /proc/self/task to count the link's threads"),
    }
}

#[test]
fn a_closed_link_ends_its_held_poll() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(VERSIONED),
        ..Default::default()
    });
    let link = link_to(&fake);
    acme_session(&link);
    until("the poll held", || 1 == polls(&fake).len());
    link.close();
    until_ms("close ended the held poll", 1000, || 1 == fake.cut().len());
    assert_eq!(vec!["/v1/policy/acme"], fake.cut());
}

#[test]
fn a_link_let_go_ends_its_held_poll() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(VERSIONED),
        ..Default::default()
    });
    let link = link_to(&fake);
    acme_session(&link);
    until("the poll held", || 1 == polls(&fake).len());
    drop(link);
    until_ms("the held poll ended", 1000, || 1 == fake.cut().len());
    assert_eq!(vec!["/v1/policy/acme"], fake.cut());
}

#[test]
fn a_session_awaited_while_the_probe_fails_is_answered_with_none_when_it_does() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays {
            proof: "wrong",
            ..Default::default()
        },
        delay(|x, _| if "/v1/health" == x.path { 500 } else { 0 }),
    );
    let link = link_to(&fake);
    link.bind("acme", &parse("{}"), "acme");
    let started = Instant::now();
    assert!(link.session("acme", 5000).is_none());
    let took = started.elapsed().as_millis();
    assert!(
        took < 2000,
        "answered as the probe failed, not at the wait's end: {}ms",
        took
    );
}

#[test]
fn a_create_clone_registers_as_the_instance_the_proxy_declares() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(GRANT),
        ..Default::default()
    });
    reset_factories();
    let made: Rc<RefCell<Option<Client>>> = Rc::new(RefCell::new(None));
    let keep = made.clone();
    Station::provide(
        "acme",
        Factory {
            construct: Rc::new(move |options: &Json| {
                let entry = match jget(options, "feature") {
                    Some(Json::List(items)) => items
                        .iter()
                        .find(|item| "station" == jstr(item, "name"))
                        .cloned(),
                    _ => None,
                };
                let client = bound_with("acme", "", entry.expect("the station entry"));
                let handle = client._client.clone();
                *keep.borrow_mut() = Some(client);
                handle
            }),
            config: acme_config("acme"),
        },
    )
    .expect("provided");
    let st = open(
        &fake.url(),
        Some(via_proxy(r#"{"acme$prod":{"resolve":"proxy"}}"#)),
    );
    st.create("acme$prod", None).expect("created");
    let c = made.borrow_mut().take().expect("constructed");
    assert_eq!(201, relayed(c.send("http://api.test/x")).status);
    assert_eq!(
        "acme$prod",
        jstr(&fake.calls("/v1/register")[0].json(), "instance")
    );
    assert_eq!(
        Some("acme$prod"),
        fake.calls("/v1/forward")[0].header("station-plugin")
    );
    let names: Vec<String> = st.plugins().iter().map(|p| p.name.clone()).collect();
    assert_eq!(vec!["acme$1"], names);
}

#[test]
fn a_probe_whose_answer_stalls_after_its_head_fails_at_its_deadline() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays::default(),
        Quirks {
            stall: vec!["/v1/health"],
            ..Default::default()
        },
    );
    let st = open(&fake.url(), None);
    until("solo", || solo(&st));
    until("the warning", || {
        vec!["proxy absent (not found: timed out); running solo"] == warns(&st)
    });
    until("the probe given up", || {
        fake.cut().contains(&"/v1/health".to_string())
    });
}

#[test]
fn a_registration_whose_answer_stalls_detaches_at_its_deadline() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays::default(),
        Quirks {
            stall: vec!["/v1/register"],
            ..Default::default()
        },
    );
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    assert!(
        is_direct(&c.send("http://api.test/x")),
        "an operation waits for its session no longer"
    );
    assert_eq!(
        r#"instance "acme" is not registered with the proxy; it goes directly instead"#,
        warns(&st)[0]
    );
    until_ms("solo", 7000, || solo(&st));
    until("the warning", || {
        warns(&st).contains(&"proxy absent (lost: timed out); running solo".to_string())
    });
    until("the registration given up", || {
        fake.cut().contains(&"/v1/register".to_string())
    });
}

#[test]
fn an_ipv6_literal_reaches_the_proxy() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let quirks = Quirks {
        v6: true,
        ..Default::default()
    };
    let fake = match Fake::start(plays(Plays::default()), quirks) {
        Ok(fake) => fake,
        Err(err) => {
            eprintln!("skipped: ::1 cannot be listened on here ({})", err);
            return;
        }
    };
    let st = open(&format!("http://[::1]:{}", fake.port), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    assert_eq!(201, relayed(c.send("http://api.test/x")).status);
    assert_eq!(
        Some(format!("[::1]:{}", fake.port).as_str()),
        fake.calls("/v1/forward")[0].header("host")
    );
}

#[test]
fn a_proxy_urls_path_goes_before_every_requests() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        base: Some("/station"),
        ..Default::default()
    });
    let st = open(&format!("{}/station/", fake.url()), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    assert_eq!(201, relayed(c.send("http://api.test/x")).status);
    let paths: Vec<String> = fake.seen().iter().map(|x| x.path.clone()).collect();
    assert!(
        paths.iter().all(|path| path.starts_with("/station/v1/")),
        "{:?}",
        paths
    );
}

#[test]
fn an_approval_given_after_registering_takes_effect_at_the_next_operation() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: Arc::new(|n| {
            if 1 == n {
                PENDING.to_string()
            } else {
                GRANT.replace("\"g1\"", "\"g2\"")
            }
        }),
        ..Default::default()
    });
    let st = open(&fake.url(), Some(r2()));
    let c = bound("");
    until("a session", || has_sessions(&st));
    assert_eq!(201, relayed(c.send("http://api.test/x")).status);
    assert_eq!(
        Some("g2"),
        fake.calls("/v1/forward")[0].header("station-grant")
    );
}

#[test]
fn events_reach_the_proxy_in_a_batch_while_the_station_is_open() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays::default());
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    assert_eq!(201, relayed(c.send("http://api.test/x")).status);
    let batches = || -> Vec<Seen> {
        fake.calls("/v1/events")
            .into_iter()
            .filter(|x| {
                x.text()
                    .lines()
                    .filter(|l| !l.is_empty())
                    .any(|l| "acme" == jstr(&parse(l), "plugin"))
            })
            .collect()
    };
    until("a batch", || !batches().is_empty());
    assert_eq!(Some("s1"), batches()[0].header("station-session"));
    assert!(attached(&st));
}

/// The sessions the lines of one plugin were posted under, each once.
fn posted_under(fake: &Fake, plugin: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for x in fake.calls("/v1/events") {
        let id = x.header("station-session").unwrap_or("").to_string();
        let ours = x
            .text()
            .lines()
            .filter(|l| !l.is_empty())
            .any(|l| plugin == jstr(&parse(l), "plugin"));
        if ours && !out.contains(&id) {
            out.push(id);
        }
    }
    out
}

#[test]
fn an_instances_events_go_under_its_own_session() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays::default());
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let acme = bound(VALUE);
    until("acme's session", || 1 == sessions(&st));
    let beta = bound_as("beta", VALUE);
    until("beta's session", || 2 == sessions(&st));
    acme.send("http://api.test/a");
    beta.send("http://api.test/b");
    until("both posted", || {
        !posted_under(&fake, "acme").is_empty() && !posted_under(&fake, "beta").is_empty()
    });
    assert_eq!(vec!["s1"], posted_under(&fake, "acme"));
    assert_eq!(vec!["s2"], posted_under(&fake, "beta"));
}

#[test]
fn an_instances_events_wait_for_its_own_session_while_it_registers() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays::default(),
        delay(|x, n| {
            if "/v1/register" == x.path && 2 == n {
                1000
            } else {
                0
            }
        }),
    );
    let link = link_to(&fake);
    acme_session(&link);
    link.bind("beta", &parse(r#"{"slug":"beta"}"#), "beta");
    until("beta registering", || 2 == fake.calls("/v1/register").len());
    link.queue_event(http_line("beta", "/held"), Some("beta".to_string()));
    until("posted", || !posted_under(&fake, "beta").is_empty());
    assert_eq!(vec!["s2"], posted_under(&fake, "beta"));
}

#[test]
fn a_batch_the_proxy_answers_404_registers_its_session_again() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        events: Some(Arc::new(|n| if 1 == n { 404 } else { 200 })),
        ..Default::default()
    });
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    assert_eq!(201, relayed(c.send("http://api.test/x")).status);
    until("registered again", || 2 == fake.calls("/v1/register").len());
    until("a session", || has_sessions(&st));
    let dropped = jget(&proxy_of(&st), "events")
        .and_then(|events| jget(events, "dropped"))
        .cloned();
    assert!(
        matches!(dropped, Some(Json::Num(n)) if 0.0 < n),
        "its batch is dropped: {:?}",
        dropped
    );
    assert_eq!(
        201,
        relayed(c.send("http://api.test/x")).status,
        "the next operation goes through"
    );
    assert_eq!(vec!["s1", "s2"], session_ids(&fake.calls("/v1/forward")));
    assert!(c.directs().is_empty());
    assert!(attached(&st));
}

#[test]
fn a_grant_two_thirds_through_its_life_is_renewed_before_the_next_forward() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: Arc::new(|n| {
            format!(
                r#"{{"state":"approved","resolve":"proxy","ttlSeconds":300,"grant":"g{}","grantTtlSeconds":1.5}}"#,
                n
            )
        }),
        ..Default::default()
    });
    let _st = open(&fake.url(), Some(r2()));
    let c = bound("");
    relayed(c.send("http://api.test/x"));
    pause(1100);
    relayed(c.send("http://api.test/y"));
    let forwards = fake.calls("/v1/forward");
    assert_eq!(
        vec!["s1", "s2"],
        session_ids(&forwards),
        "the second forward goes under a new session"
    );
    let grants: Vec<&str> = forwards
        .iter()
        .map(|x| x.header("station-grant").unwrap_or(""))
        .collect();
    assert_eq!(vec!["g1", "g2"], grants);
    assert_eq!(2, fake.calls("/v1/register").len());
}

#[test]
fn an_answer_cut_short_fails_as_a_direct_read_would() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays::default(),
        Quirks {
            cut_short: vec!["/v1/forward"],
            ..Default::default()
        },
    );
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    until("a session", || has_sessions(&st));
    match failure(c.send("http://api.test/x")) {
        Failure::Body(message) => assert_eq!("answer cut short", message),
        other => panic!("expected a body failure, got {:?}", other),
    }
    assert!(attached(&st), "the upstream answered");
    assert!(c.directs().is_empty());
    assert_eq!(vec![(0, 0)], sizes(&st));
}

#[test]
fn status_names_the_proxy_and_its_sessions_and_close_ends_them() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        binding: binding_of(r#"{"state":"approved","ttlSeconds":300}"#),
        ..Default::default()
    });
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let _c = bound(VALUE);
    until("a session", || has_sessions(&st));
    let proxy = proxy_of(&st);
    assert_eq!(fake.url(), jstr(&proxy, "url"));
    assert_eq!("attached", jstr(&proxy, "state"));
    assert_eq!(
        r#"[{"instance":"acme","resolve":"library","state":"approved"}]"#,
        voxgig_station::canonical_serialize(jget(&proxy, "sessions").expect("sessions")),
        "library where the binding names no resolve"
    );
    st.close();
    assert_eq!("closed", jstr(&proxy_of(&st), "state"));
    assert_eq!(1, fake.calls("/v1/session").len());
}

#[test]
fn close_sends_the_events_queued_behind_a_batch_in_flight() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays::default(),
        delay(|x, _| {
            if "/v1/events" == x.path && x.text().contains("/one") {
                400
            } else {
                0
            }
        }),
    );
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    until("a session", || has_sessions(&st));
    c.send("http://api.test/one");
    until("/one posted", || {
        posted_paths(&fake).contains(&"/one".to_string())
    });
    c.send("http://api.test/two");
    st.close();
    assert_eq!(vec!["/one", "/two"], posted_paths(&fake));
}

#[test]
fn a_batch_queued_behind_one_in_flight_waits_for_it_to_settle() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays::default(),
        delay(|x, _| {
            if "/v1/events" == x.path && x.text().contains("/one") {
                1000
            } else {
                0
            }
        }),
    );
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    until("a session", || has_sessions(&st));
    c.send("http://api.test/one");
    until("/one posted", || {
        posted_paths(&fake).contains(&"/one".to_string())
    });
    c.send("http://api.test/two");
    pause(500);
    assert_eq!(
        vec!["/one"],
        posted_paths(&fake),
        "one batch in flight at a time"
    );
    until("/two posted", || {
        vec!["/one", "/two"] == posted_paths(&fake)
    });
}

#[test]
fn a_session_that_registers_while_the_link_closes_is_ended() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays::default(),
        delay(|x, n| {
            if "/v1/register" == x.path && 2 == n {
                200
            } else {
                0
            }
        }),
    );
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let _acme = bound(VALUE);
    until("a session", || has_sessions(&st));
    let _beta = bound_as("beta", VALUE);
    until("beta registering", || 2 == fake.calls("/v1/register").len());
    st.close();
    let mut ended: Vec<String> = fake
        .calls("/v1/session")
        .iter()
        .map(|x| format!("{} {}", x.method, x.header("station-session").unwrap_or("")))
        .collect();
    ended.sort();
    assert_eq!(vec!["DELETE s1", "DELETE s2"], ended);
}

#[test]
fn a_registration_that_settles_while_the_link_closes_posts_its_events_then_ends() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays::default(),
        delay(|x, n| {
            if "/v1/register" == x.path && 2 == n {
                300
            } else {
                0
            }
        }),
    );
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let _acme = bound(VALUE);
    until("a session", || has_sessions(&st));
    let _beta = bound_as("beta", VALUE);
    until("beta registering", || 2 == fake.calls("/v1/register").len());
    let started = Instant::now();
    st.close();
    assert!(
        started.elapsed() < Duration::from_millis(1000),
        "close took {:?}",
        started.elapsed()
    );
    let seen = fake.seen();
    let under: Vec<usize> = (0..seen.len())
        .filter(|&i| Some("s2") == seen[i].header("station-session"))
        .collect();
    let posted = under
        .iter()
        .copied()
        .find(|&i| "/v1/events" == seen[i].path);
    let ended = under
        .iter()
        .copied()
        .find(|&i| "/v1/session" == seen[i].path);
    assert!(
        matches!((posted, ended), (Some(at), Some(end)) if at < end),
        "posted at {:?}, ended at {:?}",
        posted,
        ended
    );
    let queued: Vec<String> = st
        .events()
        .into_iter()
        .filter(|ev| Some("beta") == ev.plugin.as_deref())
        .map(|ev| format!("{} beta", ev.kind))
        .collect();
    assert!(
        queued.contains(&"construct beta".to_string()),
        "{:?}",
        queued
    );
    let got: Vec<String> = seen[posted.unwrap_or_default()]
        .text()
        .lines()
        .filter(|l| !l.is_empty())
        .map(parse)
        .map(|ev| format!("{} {}", jstr(&ev, "kind"), jstr(&ev, "plugin")))
        .collect();
    assert_eq!(queued, got);
}

#[test]
fn a_session_that_registers_after_closes_bound_is_ended_all_the_same() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays::default(),
        delay(|x, n| {
            if "/v1/register" == x.path && 2 == n {
                1600
            } else {
                0
            }
        }),
    );
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let _acme = bound(VALUE);
    until("a session", || has_sessions(&st));
    let _beta = bound_as("beta", VALUE);
    until("beta registering", || 2 == fake.calls("/v1/register").len());
    st.close();
    let ended = || {
        let mut ids: Vec<String> = fake
            .calls("/v1/session")
            .iter()
            .map(|x| x.header("station-session").unwrap_or("").to_string())
            .collect();
        ids.sort();
        ids
    };
    assert_eq!(vec!["s1"], ended(), "the late one still registering");
    until("the late session ended", || vec!["s1", "s2"] == ended());
}

#[test]
fn an_event_queued_while_the_link_closes_starts_no_flush() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays::default(),
        delay(|x, _| if "/v1/session" == x.path { 600 } else { 0 }),
    );
    let link = link_to(&fake);
    acme_session(&link);
    let closing = {
        let link = link.clone();
        thread::spawn(move || {
            link.close();
        })
    };
    until("the session ending", || {
        !fake.calls("/v1/session").is_empty()
    });
    link.queue_event(http_line("acme", "/late"), Some("acme".to_string()));
    closing.join().expect("closed");
    pause(FLUSH_DELAY * 2);
    assert!(!posted_paths(&fake).contains(&"/late".to_string()));
}

#[test]
fn an_event_queued_while_closes_batch_is_in_flight_is_not_sent() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays::default(),
        delay(|x, _| {
            if "/v1/events" == x.path && x.text().contains("/one") {
                800
            } else {
                0
            }
        }),
    );
    let link = link_to(&fake);
    acme_session(&link);
    link.queue_event(http_line("acme", "/one"), Some("acme".to_string()));
    let closing = {
        let link = link.clone();
        thread::spawn(move || {
            link.close();
        })
    };
    until("/one posted", || {
        posted_paths(&fake).contains(&"/one".to_string())
    });
    link.queue_event(http_line("acme", "/late"), Some("acme".to_string()));
    closing.join().expect("closed");
    pause(FLUSH_DELAY * 2);
    assert_eq!(vec!["/one"], posted_paths(&fake));
}

#[test]
fn a_proxy_answer_with_no_upstream_status_is_a_lost_proxy() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        forward: no_relay(),
        ..Default::default()
    });
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    until("a session", || has_sessions(&st));
    match failure(c.send("http://api.test/x")) {
        Failure::Transport(message) => assert_eq!(
            "proxy lost during the operation: proxy answered 200 without an upstream status",
            message
        ),
        other => panic!("expected a transport failure, got {:?}", other),
    }
    assert!(c.directs().is_empty(), "delivered, so never sent again");
    assert_eq!(
        vec!["proxy absent (lost: proxy answered 200 without an upstream status); running solo"],
        warns(&st)
    );
}

#[test]
fn a_forward_closed_unanswered_is_lost_to_a_reset_as_node_names_it() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays::default(),
        Quirks {
            hangup: vec!["/v1/forward"],
            ..Default::default()
        },
    );
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    until("a session", || has_sessions(&st));
    match failure(c.send("http://api.test/x")) {
        Failure::Transport(message) => {
            assert_eq!("proxy lost during the operation: ECONNRESET", message)
        }
        other => panic!("expected a transport failure, got {:?}", other),
    }
    assert!(c.directs().is_empty(), "delivered, so never sent again");
    assert_eq!(
        vec!["proxy absent (lost: ECONNRESET); running solo"],
        warns(&st)
    );
}

#[test]
fn under_require_a_proxy_lost_during_the_operation_fails_it() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays {
        forward: no_relay(),
        ..Default::default()
    });
    use_url(&fake.url());
    let st = open("require", None);
    let c = bound(VALUE);
    let (code, message) = station_error(c.send("http://api.test/x"));
    assert_eq!("station_no_proxy", code);
    assert_eq!(
        "the proxy was lost during the operation (proxy answered 200 without an upstream status)",
        message
    );
    assert!(c.directs().is_empty());
    assert!(solo(&st));
}

#[test]
fn a_probe_that_gets_no_answer_at_all_fails_at_its_deadline() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake_with(
        Plays::default(),
        Quirks {
            silent: vec!["/v1/health"],
            ..Default::default()
        },
    );
    let st = open(&fake.url(), None);
    until("solo", || solo(&st));
    until("the warning", || {
        vec!["proxy absent (not found: timed out); running solo"] == warns(&st)
    });
    until("the probe given up", || {
        fake.cut().contains(&"/v1/health".to_string())
    });
}

#[test]
fn a_registration_the_proxy_refuses_detaches_naming_why() {
    for (which, why) in [
        (0, "station_register_invalid"),
        (1, "status 500"),
        (2, "status 201"),
        // JSON to some library, and to JSON.parse none.
        (3, "status 200"),
        (4, "status 200"),
        (5, "status 200"),
    ] {
        let mut s = scope();
        s.with_token(Some(TOKEN));
        let fake = fake(Plays {
            register: Some(Arc::new(move |_| {
                Some(match which {
                    0 => refusal(400, "station_register_invalid", "bad descriptor"),
                    1 => reply(500, &[], "down"),
                    2 => json_reply(201, r#"{"session":"s-201"}"#),
                    3 => json_reply(200, r#"{"session":"s1","binding":{},"x":NaN}"#),
                    4 => json_reply(200, r#"{"session":"s1","binding":{}}/**/"#),
                    _ => json_reply(200, r#"{"session":"s1","binding":{},"x":01}"#),
                })
            })),
            ..Default::default()
        });
        let st = open(&fake.url(), None);
        until("attached", || attached(&st));
        let _c = bound(VALUE);
        until("solo", || solo(&st));
        let warned = format!("proxy absent (register refused: {}); running solo", why);
        until(&warned, || vec![warned.clone()] == warns(&st));
    }
}

#[test]
fn the_event_queue_keeps_the_newest_thousand_and_counts_what_it_drops() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = fake(Plays::default());
    let link = link_to(&fake);
    assert!(link.attached(3000));
    for i in 0..1100 {
        link.queue_event(
            format!(
                r#"{{"kind":"station","meta":{{"note":"n{}"}},"t":{}}}"#,
                i, i
            ),
            None,
        );
    }
    assert_eq!(
        r#"{"dropped":100,"queued":1000}"#,
        voxgig_station::canonical_serialize(jget(&link.status(), "events").expect("events")),
        "held for a session"
    );
    acme_session(&link);
    let notes = || -> Vec<String> {
        posted(&fake)
            .iter()
            .filter_map(|ev| jget(ev, "meta").map(|meta| jstr(meta, "note")))
            .collect()
    };
    until("the newest posted", || {
        notes().contains(&"n1099".to_string())
    });
    assert!(
        !notes().contains(&"n0".to_string()),
        "the oldest went first"
    );
    assert_eq!("n100", notes()[0]);
}

// --- what a relayed answer carries ---

fn relaying(forward: impl Fn(usize) -> Reply + Send + Sync + 'static, quirks: Quirks) -> Fake {
    fake_with(
        Plays {
            forward: Some(Arc::new(move |_: &Seen, n: usize| forward(n))),
            ..Default::default()
        },
        quirks,
    )
}

fn attached_client(fake: &Fake) -> (Rc<Station>, Client) {
    let st = open(&fake.url(), None);
    until("attached", || attached(&st));
    let c = bound(VALUE);
    until("a session", || has_sessions(&st));
    (st, c)
}

#[test]
fn bytes_through_the_proxy_are_what_was_read_unless_the_upstream_declared_them() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = relaying(
        |n| match n {
            1 => relay("200", &[], r#"{"a":"café"}"#),
            2 => relay("200", &[("Station-Up-Content-Length", "99")], "short"),
            3 => relay("200", &[("Station-Up-Content-Length", "7x")], "seven"),
            _ => Reply {
                status: 200,
                headers: vec![("Station-Status".to_string(), "200".to_string())],
                body: vec![0xFF, 0xFE],
            },
        },
        Quirks::default(),
    );
    let (st, c) = attached_client(&fake);
    relayed(c.send("http://api.test/x"));
    relayed(c.send("http://api.test/x"));
    relayed(c.send("http://api.test/x"));
    let last = relayed(c.send("http://api.test/x"));
    assert_eq!(
        vec![(200, 13), (200, 99), (200, 0), (200, 2)],
        sizes(&st),
        "read, then declared, then 7x, which the SDK's fparse_int reads as 0, then bytes"
    );
    assert_eq!(
        vec![0xFF, 0xFE],
        last.body,
        "the bytes as they came, for the adapter to read"
    );
}

#[test]
fn a_relayed_headers_bytes_are_read_as_latin1_as_the_fetcher_reads_them() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = relaying(
        |_| relay("200", &[("Station-Up-X-Name", "caf\u{e9}")], ""),
        Quirks::default(),
    );
    let (_st, c) = attached_client(&fake);
    assert_eq!(
        vec!["café"],
        header_of(&relayed(c.send("http://api.test/x")), "x-name")
    );
}

#[test]
fn a_relayed_body_sent_in_chunks_arrives_whole() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let text = r#"{"a":"chunked","b":[1,2,3]}"#;
    let fake = relaying(
        move |_| relay("200", &[], text),
        Quirks {
            chunked: vec!["/v1/forward"],
            ..Default::default()
        },
    );
    let (st, c) = attached_client(&fake);
    assert_eq!(
        text.as_bytes(),
        relayed(c.send("http://api.test/x")).body.as_slice()
    );
    assert_eq!(vec![(200, text.len() as i64)], sizes(&st));
}

#[test]
fn a_relayed_body_that_pauses_arrives_whole() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = relaying(
        |_| relay("200", &[], "sent in two parts"),
        Quirks {
            slow: vec!["/v1/forward"],
            ..Default::default()
        },
    );
    let (_st, c) = attached_client(&fake);
    assert_eq!(
        b"sent in two parts".to_vec(),
        relayed(c.send("http://api.test/x")).body
    );
}

#[test]
fn an_upstreams_error_answer_is_relayed_as_an_answer() {
    let mut s = scope();
    s.with_token(Some(TOKEN));
    let fake = relaying(
        |_| relay("404", &[], r#"{"error":"no such note"}"#),
        Quirks::default(),
    );
    let (st, c) = attached_client(&fake);
    let answer = relayed(c.send("http://api.test/x"));
    assert_eq!(404, answer.status);
    assert_eq!("Not Found", answer.status_text);
    assert_eq!(br#"{"error":"no such note"}"#.to_vec(), answer.body);
    assert!(attached(&st));
}

// --- the link's parts alone ---

#[test]
fn the_proof_is_hmac_sha256_of_the_nonce_keyed_by_the_token_in_hex() {
    assert_eq!(
        "54cca52dcfe7a3e5d997c6c5e7641d793e4899ecf732afcd991b7a1ce8767ea9",
        proof("tok-1", "0123456789abcdef")
    );
    assert_eq!(
        "d5f235e5b14c8291a022e0b480a8db119da5ff14a4c172c3d383513e1db72d0e",
        proof("té", "né"),
        "as UTF-8"
    );
    assert_eq!(
        "5903eedefe0bba3f15b658715e41d71f1848739bddf19e497e968df5723dcd56",
        proof(&"k".repeat(100), "long key"),
        "a key past the block"
    );
    assert_eq!(
        "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
        proof("Jefe", "what do ya want for nothing?")
    );
    let nonces = [new_nonce(), new_nonce()];
    for nonce in &nonces {
        assert!(
            64 == nonce.len()
                && nonce
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)),
            "a nonce is 32 bytes in hex: {}",
            nonce
        );
    }
    assert_ne!(nonces[0], nonces[1], "and fresh each time");
}

#[test]
fn where_the_link_starts_and_what_counts_as_a_base() {
    let opened = |proxy: &str, env: Option<&str>, token: bool| {
        canonical_serialize(&opening(proxy, env, token))
    };
    assert_eq!(
        r#"{"link":"off"}"#,
        opened("off", Some("http://ignored"), true)
    );
    assert_eq!(
        r#"{"cause":"not found","link":"solo","url":"http://127.0.0.1:8299"}"#,
        opened("auto", None, false)
    );
    assert_eq!(
        r#"{"link":"probing","url":"http://127.0.0.1:9"}"#,
        opened("auto", Some("http://127.0.0.1:9"), true)
    );
    assert_eq!(
        r#"{"link":"probing","url":"http://127.0.0.1:8299"}"#,
        opened("require", Some(""), true)
    );
    assert_eq!(
        r#"{"link":"probing","url":"http://h:1"}"#,
        opened("http://h:1", Some("http://ignored"), true)
    );
    for good in ["https://h", "http://[::1]:9/p/", "http://h:65535"] {
        assert_eq!(
            format!(r#"{{"link":"probing","url":{}}}"#, quoted(good)),
            opened(good, None, true),
            "{}",
            good
        );
    }
    for bad in [
        "http://",
        "http:foo",
        "ftp://h",
        "http://:8299",
        "http://user@:8299",
        "h:1",
    ] {
        assert_eq!(
            format!(
                r#"{{"cause":{},"link":"solo","url":{}}}"#,
                quoted(&format!(r#"not found: "{}" is not an http(s) URL"#, bad)),
                quoted(bad)
            ),
            opened(bad, None, true),
            "{}",
            bad
        );
    }
    assert_eq!(80, http_base("http://h").expect("a base").port);
    assert_eq!(443, http_base("https://h").expect("a base").port);
    assert_eq!("::1", http_base("http://[::1]:9/p/").expect("a base").host);
    assert_eq!("/p/", http_base("http://[::1]:9/p/").expect("a base").path);
}

#[test]
fn the_token_file_is_read_at_each_call_trimmed_as_javascript_trims_malformed_bytes_replaced() {
    let mut s = scope();
    let home = s.with_token(None);
    assert_eq!(None, read_token());
    let cases: [(&[u8], Option<&str>, &str); 7] = [
        (b"  tok  ", Some("tok"), "trimmed"),
        (
            " tok\u{feff}".as_bytes(),
            Some("tok"),
            "trimmed as javascript trims",
        ),
        (
            "tok\u{85}".as_bytes(),
            Some("tok\u{85}"),
            "javascript keeps U+0085",
        ),
        (
            &[0xFF, 0x74],
            Some("\u{fffd}t"),
            "a byte that does not decode replaced",
        ),
        (b" \n\t", None, "blank"),
        (b"a", Some("a"), "read"),
        (b"b", Some("b"), "read again, not kept"),
    ];
    for (bytes, want, why) in cases {
        put_token(&home, bytes);
        assert_eq!(want.map(str::to_string), read_token(), "{}", why);
    }
    assert_eq!(
        Some(home.join(".voxgig").join("station").join("token")),
        token_path()
    );
    std::env::remove_var("HOME");
    std::env::set_var("USERPROFILE", &home);
    assert_eq!(
        Some("b".to_string()),
        read_token(),
        "USERPROFILE where HOME is unset"
    );
    std::env::remove_var("USERPROFILE");
    assert_eq!(None, read_token(), "no home at all");
}

#[test]
fn the_app_name_is_the_nearest_cargo_package_within_the_repository_else_the_program() {
    let mut s = scope();
    let top = s.temp("station-app-");
    let put = |rel: &str, bytes: &[u8]| {
        let file = top.join(rel);
        std::fs::create_dir_all(file.parent().expect("a parent")).expect("dir");
        std::fs::write(file, bytes).expect("written");
    };
    std::fs::create_dir_all(top.join("repo/.git")).unwrap();
    put(
        "repo/Cargo.toml",
        b"[package]\nname = \"outer\"\nversion = \"1.0.0\"\n",
    );
    put("repo/a/Cargo.toml", b"[workspace]\nmembers = [\"b\"]\n");
    put("repo/a/b/Cargo.toml", &[0xFF, 0xFE, 0x00]);
    std::fs::create_dir_all(top.join("repo/a/b/c")).unwrap();
    put(
        "repo/inner/Cargo.toml",
        b"[package]\nversion = \"1.0.0\"\nname = 'inner'\n",
    );
    put(
        "repo/spaced/Cargo.toml",
        b"[ package ]\nname=\"spaced\" # the crate\n",
    );
    put(
        "repo/deps/Cargo.toml",
        b"[dependencies]\nname = \"thing\"\n[package.metadata]\nname = \"meta\"\n",
    );
    std::fs::create_dir_all(top.join("bare/.git")).unwrap();
    std::fs::create_dir_all(top.join("bare/src")).unwrap();
    put(
        "Cargo.toml",
        b"[package]\nname = \"beyond_the_repository\"\n",
    );
    let program = std::env::current_exe()
        .expect("this program")
        .file_name()
        .expect("a name")
        .to_string_lossy()
        .to_string();
    for (dir, want) in [
        ("repo/inner", "inner"),
        ("repo/a/b/c", "outer"),
        ("repo/spaced", "spaced"),
        ("repo/deps", "outer"),
        ("bare/src", program.as_str()),
    ] {
        assert_eq!(want, app_name(&top.join(dir)), "{}", dir);
    }
}

#[test]
fn a_connection_error_is_described_as_node_describes_it() {
    let port = {
        let closed = TcpListener::bind("127.0.0.1:0").expect("a port");
        closed.local_addr().expect("its address").port()
    };
    let base = http_base(&format!("http://127.0.0.1:{}", port)).expect("a base");
    match exchange(
        &base,
        "GET",
        "/v1/health",
        &BTreeMap::new(),
        None,
        1000,
        false,
    ) {
        Exchanged::Error { reason, delivered } => {
            assert_eq!("ECONNREFUSED", describe(&reason));
            assert!(!delivered, "refused before a byte left");
        }
        _ => panic!("expected a refused connection"),
    }
    for (reason, want) in [
        (Reason::Timeout, "timed out"),
        (Reason::NotFound, "ENOTFOUND"),
        (Reason::Reset, "ECONNRESET"),
        (Reason::CutShort, "answer cut short"),
        (Reason::BadAnswer, "not an HTTP answer"),
        (Reason::Https, "rust attaches over http only"),
        (Reason::Os("EHOSTUNREACH".to_string()), "EHOSTUNREACH"),
    ] {
        assert_eq!(want, describe(&reason));
    }
}

#[test]
fn a_request_the_far_end_stops_taking_ends_at_its_deadline() {
    let listener = TcpListener::bind("127.0.0.1:0").expect("a port");
    let port = listener.local_addr().expect("its address").port();
    let base = http_base(&format!("http://127.0.0.1:{}", port)).expect("a base");
    let (tx, rx) = std::sync::mpsc::channel();
    thread::spawn(move || {
        let body = vec![b'x'; 16 * 1024 * 1024];
        let outcome = match exchange(
            &base,
            "POST",
            "/v1/forward",
            &BTreeMap::new(),
            Some(&body),
            300,
            false,
        ) {
            Exchanged::Error { reason, delivered } => Some((describe(&reason), delivered)),
            _ => None,
        };
        let _ = tx.send(outcome);
    });
    let outcome = rx
        .recv_timeout(Duration::from_secs(2))
        .expect("ended at its deadline");
    assert_eq!(Some(("timed out".to_string(), true)), outcome);
    drop(listener);
}

fn stalls(_host: &str, _port: u16) -> std::io::Result<Vec<SocketAddr>> {
    thread::sleep(Duration::from_secs(5));
    Ok(Vec::new())
}

fn finds(_host: &str, port: u16) -> std::io::Result<Vec<SocketAddr>> {
    Ok(vec![SocketAddr::from(([127, 0, 0, 1], port))])
}

fn refuses(_host: &str, _port: u16) -> std::io::Result<Vec<SocketAddr>> {
    panic!("an address needs no lookup")
}

#[test]
fn a_lookup_that_stalls_ends_at_its_deadline() {
    let (tx, rx) = std::sync::mpsc::channel();
    thread::spawn(move || {
        let until = Instant::now() + Duration::from_millis(300);
        let found = resolve("proxy.example", 8080, until, stalls);
        let _ = tx.send(found.map_err(|reason| describe(&reason)));
    });
    let outcome = rx
        .recv_timeout(Duration::from_secs(2))
        .expect("ended at its deadline");
    assert_eq!(Err("timed out".to_string()), outcome);

    let until = Instant::now() + Duration::from_millis(300);
    let found = resolve("proxy.example", 8080, until, finds).map_err(|r| describe(&r));
    assert_eq!(Ok(vec![SocketAddr::from(([127, 0, 0, 1], 8080))]), found);
    for (host, addr) in [
        ("127.0.0.1", SocketAddr::from(([127, 0, 0, 1], 8080))),
        ("::1", SocketAddr::from(([0, 0, 0, 0, 0, 0, 0, 1], 8080))),
    ] {
        let found = resolve(host, 8080, until, refuses).map_err(|r| describe(&r));
        assert_eq!(Ok(vec![addr]), found);
    }
}

// One connection, answered with these bytes and closed: cleanly once the
// request is read whole, by a reset while some of it lies unread.
fn answer_once(answer: &'static [u8], read_whole: bool) -> (u16, thread::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("a port");
    let port = listener.local_addr().expect("its address").port();
    let served = thread::spawn(move || {
        let (mut sock, _) = listener.accept().expect("a connection");
        if !read_whole {
            sock.read_exact(&mut [0u8; 1])
                .expect("a byte of the request");
            return;
        }
        let mut got = Vec::new();
        let mut buf = [0u8; 4096];
        while !got.windows(4).any(|w| b"\r\n\r\n" == w) {
            let n = sock.read(&mut buf).expect("the request");
            assert!(0 < n, "the request ended early");
            got.extend_from_slice(&buf[..n]);
        }
        sock.write_all(answer).expect("the answer");
    });
    (port, served)
}

#[test]
fn a_connection_that_ends_before_its_head_is_described_by_what_came() {
    for (answer, read_whole, want) in [
        (&b""[..], false, "ECONNRESET"),
        (&b""[..], true, "ECONNRESET"),
        (&b"HTTP/1.1 200 OK\r\nX-A: 1"[..], true, "answer cut short"),
    ] {
        let (port, served) = answer_once(answer, read_whole);
        let base = http_base(&format!("http://127.0.0.1:{}", port)).expect("a base");
        match exchange(
            &base,
            "GET",
            "/v1/health",
            &BTreeMap::new(),
            None,
            2000,
            false,
        ) {
            Exchanged::Error { reason, delivered } => {
                assert_eq!(want, describe(&reason), "{:?}", answer);
                assert!(delivered, "the request left");
            }
            _ => panic!("expected an error for {:?}", answer),
        }
        served.join().expect("served");
    }
}

#[test]
fn text_is_read_as_the_fetcher_reads_it_and_numbers_print_as_javascript_prints_them() {
    assert_eq!(
        "\u{feff}a",
        lossy_text(&[0xEF, 0xBB, 0xBF, 0x61]),
        "the mark kept"
    );
    assert_eq!(
        "a\u{fffd}",
        lossy_text(&[0x61, 0xFF]),
        "a malformed byte replaced"
    );
    assert_eq!(
        "\u{fffd}a",
        lossy_text(&[0xEF, 0xBB, 0x61]),
        "a cut sequence replaced once, as from_utf8_lossy does"
    );
    for (value, want) in [
        (Json::Num(1.0), "1"),
        (Json::Num(-0.0), "0"),
        (Json::Num(1.5), "1.5"),
        (Json::Num(1.0e20), "100000000000000000000"),
        (
            Json::Num(73_786_976_294_838_206_464.0),
            "73786976294838210000",
        ),
        (Json::Num(1.0e21), "1e+21"),
        (Json::Num(1.0e-7), "1e-7"),
        (Json::Num(0.000001), "0.000001"),
        (Json::Num(-2.5e-10), "-2.5e-10"),
        (Json::Num(7.0), "7"),
        (Json::Bool(true), "true"),
        (Json::Str("x".to_string()), "x"),
    ] {
        assert_eq!(want, js_string(&value), "{:?}", value);
    }
    let headers = parse(r#"{"x-d":2.0,"x-l":[1.0,"a"],"x-i":3}"#);
    let envelope =
        envelope_of("http://h/", "get", &headers, &Body::None, None).expect("an envelope");
    assert_eq!(
        r#"{"x-d":"2","x-i":"3","x-l":["1","a"]}"#,
        canonical_serialize(jget(&envelope, "headers").expect("headers"))
    );
}

// --- the real daemon, built by make -C proxy build ---

const DAEMON_VALUE: &str = "sk_live_daemon_7";

fn daemon_bin() -> Option<PathBuf> {
    let bin = std::env::var_os("STATION_PROXY_BIN")
        .map(PathBuf::from)
        .unwrap_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")).join("../proxy/voxgig-station"));
    if bin.exists() {
        Some(bin)
    } else {
        eprintln!(
            "skipped: no daemon at {} (make -C proxy build)",
            bin.display()
        );
        None
    }
}

struct Daemon {
    child: std::process::Child,
    lines: std::sync::mpsc::Receiver<String>,
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn start_daemon(bin: &Path, args: &[&str], home: &Path) -> Daemon {
    let mut child = std::process::Command::new(bin)
        .args(args)
        .env("HOME", home)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .expect("the daemon starts");
    let out = child.stdout.take().expect("its output");
    let (tx, lines) = std::sync::mpsc::channel();
    thread::spawn(move || {
        use std::io::BufRead;
        for line in std::io::BufReader::new(out).lines().map_while(Result::ok) {
            let _ = tx.send(line);
        }
    });
    Daemon { child, lines }
}

fn wire(url: &str, token: &str, path: &str, method: &str, body: Option<&str>) -> Json {
    let mut headers = BTreeMap::new();
    headers.insert("authorization".to_string(), format!("Bearer {}", token));
    headers.insert("station-protocol".to_string(), "1".to_string());
    if body.is_some() {
        headers.insert("content-type".to_string(), "application/json".to_string());
    }
    let base = http_base(url).expect("a base");
    match exchange(
        &base,
        method,
        path,
        &headers,
        body.map(str::as_bytes),
        5000,
        false,
    ) {
        Exchanged::Answer { body, .. } => parse(&String::from_utf8_lossy(&body)),
        _ => panic!("the daemon did not answer {} {}", method, path),
    }
}

fn health(url: &str) -> i64 {
    let base = http_base(url).expect("a base");
    match exchange(
        &base,
        "GET",
        "/v1/health",
        &BTreeMap::new(),
        None,
        1000,
        false,
    ) {
        Exchanged::Answer { status, .. } => status,
        _ => 0,
    }
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .expect("a port")
        .local_addr()
        .expect("its address")
        .port()
}

struct Running {
    url: String,
    token: String,
    _daemon: Daemon,
}

impl Running {
    fn wire(&self, path: &str) -> Json {
        wire(&self.url, &self.token, path, "GET", None)
    }
}

/// A daemon whose config declares `sdk`, in front of the API `api` plays.
fn with_daemon(s: &mut Scope, bin: &Path, sdk: &str) -> Running {
    let home = s.with_token(None);
    let config = home.join("station.json");
    std::fs::write(
        &config,
        format!(
            r#"{{"station":1,"profiles":{{"default":{{"sdk":{}}}}}}}"#,
            sdk
        ),
    )
    .unwrap();
    let port = free_port();
    let url = format!("http://127.0.0.1:{}", port);
    let listen = format!("127.0.0.1:{}", port);
    let daemon = start_daemon(
        bin,
        &[
            "run",
            "--listen",
            &listen,
            "--config",
            &config.to_string_lossy(),
        ],
        &home,
    );
    let token_file = home.join(".voxgig/station/token");
    until_ms("the daemon up", 10000, || {
        token_file.exists() && 200 == health(&url)
    });
    let token = std::fs::read_to_string(&token_file)
        .unwrap()
        .trim()
        .to_string();
    Running {
        url,
        token,
        _daemon: daemon,
    }
}

fn upstream(answer: impl Fn(&Seen) -> Reply + Send + Sync + 'static) -> Fake {
    Fake::start(
        Arc::new(move |req: &Seen, _: usize| answer(req)),
        Quirks::default(),
    )
    .expect("the API listens")
}

#[test]
fn the_real_daemon_forwards_captures_without_the_credential_and_ends_the_session() {
    let bin = match daemon_bin() {
        Some(bin) => bin,
        None => return,
    };
    let mut s = scope();
    let api = upstream(|req| {
        reply(
            200,
            &[
                ("Content-Type", "text/plain"),
                ("X-Rep", "a"),
                ("X-Rep", "b"),
            ],
            &format!("you sent {}", req.header("authorization").unwrap_or("")),
        )
    });
    let d = with_daemon(&mut s, &bin, r#"{"acme":{"capture":"full"}}"#);
    let st = open(&d.url, None);
    until_ms("attached", 5000, || attached(&st));
    let c = bound(DAEMON_VALUE);
    let answer = relayed(c.send(&format!("{}/echo", api.url())));
    assert_eq!(200, answer.status);
    assert_eq!(
        vec!["a", "b"],
        header_of(&answer, "x-rep"),
        "a repeated header, both values"
    );
    assert_eq!(
        format!("you sent Bearer {}", DAEMON_VALUE).into_bytes(),
        answer.body,
        "the API got the real value"
    );

    let traffic = d.wire("/v1/traffic?plugin=acme");
    let captures = match jget(&traffic, "captures") {
        Some(Json::List(items)) => items.clone(),
        other => panic!("no captures: {:?}", other),
    };
    assert_eq!(1, captures.len());
    let cap = &captures[0];
    assert_eq!("c1", jstr(cap, "corr"));
    assert!(matches!(jget(cap, "status"), Some(Json::Num(n)) if 200.0 == *n));
    assert_eq!(
        "full",
        jstr(cap, "depth"),
        "Station-Redact let the daemon keep the bodies"
    );
    assert!(
        !canonical_serialize(cap).contains(DAEMON_VALUE),
        "the capture never holds the value"
    );
    assert!(
        canonical_serialize(&d.wire("/v1/status")).contains("acme"),
        "the session is live in the daemon's status"
    );

    st.close();
    let left = jget(&d.wire("/v1/status"), "sessions")
        .cloned()
        .unwrap_or(Json::Null);
    assert!(
        !canonical_serialize(&left).contains("acme"),
        "close() ended the session"
    );
}

#[test]
fn the_real_daemon_places_a_credential_in_the_query_and_carries_bytes_capturing_neither() {
    let bin = match daemon_bin() {
        Some(bin) => bin,
        None => return,
    };
    let mut s = scope();
    let api = upstream(|req| {
        reply(
            200,
            &[("Content-Type", "text/plain")],
            &format!("you sent {}", req.target),
        )
    });
    let d = with_daemon(&mut s, &bin, r#"{"acme":{"capture":"full"}}"#);
    let st = open(&d.url, None);
    until_ms("attached", 5000, || attached(&st));
    let c = bound(DAEMON_VALUE);
    let target = format!(
        "{}/up?key={}",
        api.url(),
        encode_query_value(&c.placeholder)
    );
    let bytes = [0u8, 0xFF, 0xFE, 1];
    let answer = relayed(c.send_op(Op {
        url: &target,
        method: "PUT",
        headers: vec![("content-type", "application/octet-stream".to_string())],
        body: Body::Bytes(&bytes),
    }));
    assert_eq!(200, answer.status);
    assert_eq!(
        format!("you sent /up?key={}", DAEMON_VALUE).into_bytes(),
        answer.body,
        "the value in its query"
    );
    assert_eq!(
        bytes.to_vec(),
        api.seen()[0].body,
        "and the bytes as the SDK sent them"
    );

    let traffic = d.wire("/v1/traffic?plugin=acme");
    let cap = match jget(&traffic, "captures") {
        Some(Json::List(items)) => items[0].clone(),
        other => panic!("no captures: {:?}", other),
    };
    assert_eq!(
        target,
        jstr(&cap, "reqUrl"),
        "the capture keeps the placeholder"
    );
    assert!(matches!(jget(&cap, "reqBinary"), Some(Json::Bool(true))));
    assert!(matches!(jget(&cap, "reqBodyBytes"), Some(Json::Num(n)) if 4.0 == *n));
    assert!(
        jget(&cap, "reqBody").is_none(),
        "bytes are recorded by their size alone"
    );
    assert!(matches!(jget(&cap, "replayable"), Some(Json::Bool(false))));
    assert_eq!(
        "you sent /up?key=[redacted]",
        jstr(&cap, "resBody"),
        "the echo, redacted"
    );
    assert!(!canonical_serialize(&cap).contains(DAEMON_VALUE));
}

#[test]
fn the_real_daemon_cuts_short_a_body_the_api_cuts_short_and_the_station_stays_attached() {
    let bin = match daemon_bin() {
        Some(bin) => bin,
        None => return,
    };
    let mut s = scope();
    let api = Fake::start(
        Arc::new(|req: &Seen, _: usize| match req.target.as_str() {
            "/short" => json_reply(200, r#"{"partial":"seven"#),
            "/gzip" => reply(200, &[("Content-Encoding", "gzip")], "this is not gzip"),
            _ => reply(200, &[], "whole"),
        }),
        Quirks {
            cut_short: vec!["/short"],
            ..Default::default()
        },
    )
    .expect("the API listens");
    let d = with_daemon(&mut s, &bin, r#"{"acme":{}}"#);
    let st = open(&d.url, None);
    until_ms("attached", 5000, || attached(&st));
    let c = bound(DAEMON_VALUE);
    for path in ["/short", "/gzip"] {
        match c.send(&format!("{}{}", api.url(), path)) {
            Way::Failed(Failure::Body(_)) => {}
            other => panic!(
                "the read of {} through the proxy fails too, not {}",
                path,
                named(&other)
            ),
        }
    }
    assert!(attached(&st), "a body that failed is not a lost proxy");
    assert_eq!(
        b"whole".to_vec(),
        relayed(c.send(&format!("{}/whole", api.url()))).body
    );
    let failed = match jget(&d.wire("/v1/traffic?plugin=acme"), "captures") {
        Some(Json::List(items)) => items
            .iter()
            .filter(|cap| jstr(cap, "reason").contains("upstream body failed"))
            .count(),
        other => panic!("no captures: {:?}", other),
    };
    assert_eq!(2, failed, "the daemon recorded both failures");
}

struct Kit {
    url: String,
    token: String,
    _daemon: Daemon,
}

impl Kit {
    fn call(&self, path: &str, method: &str, body: Option<&str>) -> Json {
        wire(&self.url, &self.token, path, method, body)
    }

    fn session_ids(&self) -> Vec<String> {
        match jget(&self.call("/v1/status", "GET", None), "sessions") {
            Some(Json::List(items)) => items.iter().map(|x| jstr(x, "session")).collect(),
            _ => Vec::new(),
        }
    }
}

/// The daemon's testkit, whose transcript answers each of `names` in turn to
/// GET https://api.acme.test/item, with the credential its memory provider holds.
fn with_testkit(s: &mut Scope, bin: &Path, names: &[&str]) -> Kit {
    let home = s.with_token(None);
    let config = home.join("station.json");
    let transcript = home.join("transcript.json");
    std::fs::write(
        &config,
        format!(
            r#"{{"station":1,"profiles":{{"default":{{"secrets":{{"providers":[{{"kind":"memory","values":{{"ACME_APIKEY":{}}}}}]}},"sdk":{{"acme":{{"resolve":"proxy","capture":"full","policy":{{"hosts":["api.acme.test"]}}}}}}}}}}}}"#,
            quoted(DAEMON_VALUE)
        ),
    )
    .unwrap();
    let exchanges: Vec<String> = names
        .iter()
        .map(|name| {
            format!(
                r#"{{"name":{0},"request":{{"method":"GET","url":"https://api.acme.test/item","headers":{{"authorization":{1}}}}},"response":{{"headers":{{"content-type":"text/plain"}},"body":{0}}}}}"#,
                quoted(name),
                quoted(&format!("Bearer {}", DAEMON_VALUE))
            )
        })
        .collect();
    std::fs::write(
        &transcript,
        format!(
            r#"{{"transcript":1,"exchanges":[{}]}}"#,
            exchanges.join(",")
        ),
    )
    .unwrap();
    let daemon = start_daemon(
        bin,
        &[
            "testkit",
            "--config",
            &config.to_string_lossy(),
            "--transcript",
            &transcript.to_string_lossy(),
            "--session-ttl",
            "1h",
        ],
        &home,
    );
    let info = loop {
        let line = daemon
            .lines
            .recv_timeout(Duration::from_secs(10))
            .expect("the testkit describes itself");
        if line.starts_with('{') {
            break parse(&line);
        }
    };
    let url = jstr(&info, "url");
    let token = std::fs::read_to_string(jstr(&info, "tokenFile"))
        .unwrap()
        .trim()
        .to_string();
    Kit {
        url,
        token,
        _daemon: daemon,
    }
}

#[test]
fn a_grant_the_testkit_clock_expires_renews_by_re_registering_and_the_operation_goes_once_more() {
    let bin = match daemon_bin() {
        Some(bin) => bin,
        None => return,
    };
    let mut s = scope();
    let kit = with_testkit(&mut s, &bin, &["first", "second"]);

    kit.call("/v1/approve/acme", "POST", None);
    let st = open(&kit.url, Some(r2()));
    until_ms("attached", 5000, || attached(&st));
    let c = bound("");
    assert!(
        !c.placeholder.contains(DAEMON_VALUE),
        "the application never holds the value"
    );
    assert_eq!(
        b"first".to_vec(),
        relayed(c.send("https://api.acme.test/item")).body
    );
    let before = kit.session_ids();
    assert_eq!(
        "2026-01-01T00:16:00Z",
        jstr(
            &kit.call("/v1/testkit/clock", "POST", Some(r#"{"advance":"16m"}"#)),
            "clock"
        )
    );
    assert_eq!(
        b"second".to_vec(),
        relayed(c.send("https://api.acme.test/item")).body,
        "renewed, and sent once more"
    );
    let after = kit.session_ids();
    assert!(
        after.iter().any(|id| !before.contains(id)),
        "renewal registered a new session"
    );
    let state = kit.call("/v1/testkit", "GET", None);
    let used: Vec<bool> = match jget(&state, "exchanges") {
        Some(Json::List(items)) => items
            .iter()
            .map(|x| matches!(jget(x, "used"), Some(Json::Bool(true))))
            .collect(),
        _ => Vec::new(),
    };
    assert_eq!(vec![true, true], used);
    assert!(matches!(jget(&state, "unmatched"), Some(Json::Num(n)) if 0.0 == *n));
    let traffic = kit.call("/v1/traffic?plugin=acme", "GET", None);
    assert!(matches!(jget(&traffic, "captures"), Some(Json::List(items)) if 2 == items.len()));
    assert!(!canonical_serialize(&traffic).contains(DAEMON_VALUE));
    st.close();
    drop(kit);
}

#[test]
fn an_approval_and_a_revocation_reach_a_running_station_through_its_policy_poll() {
    let bin = match daemon_bin() {
        Some(bin) => bin,
        None => return,
    };
    let mut s = scope();
    let kit = with_testkit(&mut s, &bin, &["item"]);
    let st = open(&kit.url, Some(r2()));
    until_ms("attached", 5000, || attached(&st));
    let c = bound("");
    until_ms("pending", 5000, || vec!["pending"] == states(&st));
    let pending = kit.session_ids();

    kit.call("/v1/approve/acme", "POST", None);
    until_ms("approved", 5000, || vec!["approved"] == states(&st));
    until_ms(
        "the session the pending policy bound is ended",
        5000,
        || 1 == kit.session_ids().len(),
    );
    let approved = kit.session_ids();
    assert!(
        !pending.contains(&approved[0]),
        "the approval registered the instance again, before any call"
    );

    assert_eq!(
        b"item".to_vec(),
        relayed(c.send("https://api.acme.test/item")).body
    );
    assert_eq!(
        approved,
        kit.session_ids(),
        "the call went with the grant that registration brought"
    );

    kit.call("/v1/grants/acme", "DELETE", None);
    until_ms("registered again", 5000, || {
        let now = kit.session_ids();
        1 == now.len() && !approved.contains(&now[0])
    });
    assert_eq!(
        vec!["approved"],
        states(&st),
        "a revocation ends the grant, and the instance registers again under its approval"
    );
    st.close();
}
