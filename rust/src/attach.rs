// The library's half of the wire (docs/design/station-attach.md), ported
// from typescript/src/attach.ts: discovery, the proof and the envelope, as
// pure decisions the corpus runs as they are. ProxyLink holds the sessions.

use std::collections::{BTreeMap, BTreeSet};
use std::io::Read;
use std::path::{Path, PathBuf};

use voxgig_sekreto::voxgig_plugin::value::{parse, Value as Json};
use voxgig_sekreto_plugins::aws::crypto::{hex, hmac};

use crate::error::is_known_code;
use crate::jsonx::{jget, jobj, jtext};
use crate::secrets::{encode_query_value, substitute};

pub const PROTOCOL: &str = "1";
pub const DEFAULT_URL: &str = "http://127.0.0.1:8299";
pub const PROBE_TIMEOUT: u64 = 1000;
pub const ATTACH_WAIT: u64 = 3000;
pub const CALL_TIMEOUT: u64 = 5000;
/// The proxy's own upstream timeout is 30s; a relayed body may run past this.
pub const FORWARD_TIMEOUT: u64 = 35000;
/// The proxy holds a long-poll for 25s by default.
pub const POLL_TIMEOUT: u64 = 35000;
pub const FLUSH_DELAY: u64 = 250;
pub const QUEUE_MAX: usize = 1000;
pub const CLOSE_WAIT: u64 = 1000;
pub const BACKOFF_MIN: u64 = 1000;
pub const BACKOFF_MAX: u64 = 30000;

pub fn token_path() -> Option<PathBuf> {
    let home = std::env::var("HOME")
        .ok()
        .or_else(|| std::env::var("USERPROFILE").ok())
        .unwrap_or_default();
    if home.is_empty() {
        return None;
    }
    Some(
        Path::new(&home)
            .join(".voxgig")
            .join("station")
            .join("token"),
    )
}

/// Read anew at each call: lossy UTF-8, trimmed as javascript trims.
pub fn read_token() -> Option<String> {
    let bytes = std::fs::read(token_path()?).ok()?;
    let token = js_trim(&lossy_text(&bytes));
    if token.is_empty() {
        None
    } else {
        Some(token)
    }
}

pub fn proof(token: &str, nonce: &str) -> String {
    hex(&hmac(token.as_bytes(), nonce.as_bytes()))
}

pub fn new_nonce() -> String {
    let mut bytes = [0u8; 32];
    let urandom =
        std::fs::File::open("/dev/urandom").and_then(|mut file| file.read_exact(&mut bytes));
    if urandom.is_err() {
        // No /dev/urandom: std's randomly keyed hasher, keyed afresh per draw.
        use std::hash::BuildHasher;
        for (at, chunk) in bytes.chunks_mut(8).enumerate() {
            let state = std::collections::hash_map::RandomState::new();
            let word = state.hash_one((at, std::time::SystemTime::now()));
            chunk.copy_from_slice(&word.to_le_bytes());
        }
    }
    hex(&bytes)
}

/// The `[package]` name of the nearest Cargo.toml up from the root, within
/// its repository, else the program's file name.
pub fn app_name(root: &Path) -> String {
    let mut dir = Some(root.to_path_buf());
    while let Some(at) = dir {
        if let Some(name) = package_name(&at.join("Cargo.toml")) {
            return name;
        }
        if at.join(".git").exists() {
            break;
        }
        dir = at.parent().map(Path::to_path_buf);
    }
    std::env::current_exe()
        .ok()
        .and_then(|exe| {
            exe.file_name()
                .map(|name| name.to_string_lossy().to_string())
        })
        .unwrap_or_default()
}

fn package_name(file: &Path) -> Option<String> {
    let text = std::fs::read_to_string(file).ok()?;
    let mut table = String::new();
    for line in text.lines() {
        let line = line.trim();
        if line.starts_with('[') {
            table = line
                .trim_matches(|c| '[' == c || ']' == c)
                .trim()
                .to_string();
            continue;
        }
        if "package" != table {
            continue;
        }
        if let Some((key, value)) = line.split_once('=') {
            let value = value.trim();
            let quoted = value.len() >= 2
                && ((value.starts_with('"') && value[1..].contains('"'))
                    || (value.starts_with('\'') && value[1..].contains('\'')));
            if "name" == key.trim() && quoted {
                let quote = &value[..1];
                let end = 1 + value[1..].find(quote)?;
                return Some(value[1..end].to_string());
            }
        }
    }
    None
}

/// station.md 8.1: an explicit URL, else VOXGIG_STATION_URL, else loopback.
pub fn discover(proxy: &str, env: Option<&str>) -> String {
    if "auto" != proxy && "require" != proxy {
        return proxy.to_string();
    }
    match env {
        Some(url) if !url.is_empty() => url.to_string(),
        _ => DEFAULT_URL.to_string(),
    }
}

/// station-attach.md 1: where the link starts, before any probe answers.
pub fn opening(proxy: &str, env: Option<&str>, token: bool) -> Json {
    if "off" == proxy {
        return jobj(vec![("link", jtext("off"))]);
    }
    let url = discover(proxy, env);
    if http_base(&url).is_none() {
        let cause = format!("not found: \"{}\" is not an http(s) URL", url);
        return jobj(vec![
            ("link", jtext("solo")),
            ("url", jtext(url)),
            ("cause", jtext(cause)),
        ]);
    }
    if token {
        jobj(vec![("link", jtext("probing")), ("url", jtext(url))])
    } else {
        jobj(vec![
            ("link", jtext("solo")),
            ("url", jtext(url)),
            ("cause", jtext("not found")),
        ])
    }
}

/// station-attach.md 1: the probe carries a nonce for the proof, and no token.
pub fn probe_request(token: &str, nonce: &str) -> (String, BTreeMap<String, String>) {
    let path = format!("/v1/health?nonce={}", nonce);
    let headers = wire_headers(token, &path, BTreeMap::new());
    (path, headers)
}

/// What the probe heard: its status, its Station-Proof, and its body.
pub struct Health {
    pub status: i64,
    pub proof: Option<String>,
    pub body: String,
}

/// station-attach.md 1: the link after the probe's answer, or after none.
pub fn verdict(token: &str, nonce: &str, health: Option<&Health>) -> Json {
    let solo = |cause: &str| jobj(vec![("link", jtext("solo")), ("cause", jtext(cause))]);
    let health = match health {
        Some(health) => health,
        None => return solo("not found"),
    };
    let got = health.proof.clone().unwrap_or_default();
    if 401 == health.status || 403 == health.status {
        return solo("auth failed");
    }
    if wire_error(&health.body).is_some_and(|(code, _)| "station_protocol" == code) {
        return solo(&format!("protocol {} not accepted", PROTOCOL));
    }
    let hexed = 64 == got.len()
        && got
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b));
    if !hexed || !same_text(&got, &proof(token, nonce)) {
        return solo("proof-of-token failed");
    }
    jobj(vec![("link", jtext("attached"))])
}

/// station-attach.md 1 and 4: how one operation goes, by the link's state.
pub fn route(proxy: &str, link: &str, rung: &str, live: bool) -> Json {
    let then = |way: &str| jobj(vec![("then", jtext(way))]);
    if "attached" == link {
        return then(if live { "forward" } else { "direct" });
    }
    if "require" != proxy && !(live && "R2" == rung) {
        return then("direct");
    }
    if "probing" == link {
        return then("wait");
    }
    jobj(vec![("raise", jtext("station_no_proxy"))])
}

/// station-attach.md 7: an operation the envelope cannot carry.
pub fn aside(proxy: &str, rung: &str) -> Json {
    if strict(proxy, rung) {
        jobj(vec![("raise", jtext("station_no_proxy"))])
    } else {
        jobj(vec![("then", jtext("direct")), ("warn", Json::Bool(true))])
    }
}

/// station-attach.md 5 and 6: what follows a forward `lost` or `refused`.
pub fn after_forward(proxy: &str, rung: &str, attempt: i64, outcome: &Json) -> Json {
    let strictly = strict(proxy, rung);
    let detach =
        |key: &str, value: &str| jobj(vec![("detach", Json::Bool(true)), (key, jtext(value))]);
    if let Some(lost) = jget(outcome, "lost") {
        if strictly {
            return detach("raise", "station_no_proxy");
        }
        if matches!(jget(lost, "delivered"), Some(Json::Bool(true))) {
            return detach("then", "transport");
        }
        return detach("then", "direct");
    }
    let code = match jget(outcome, "refused") {
        Some(Json::Str(code)) => code.as_str(),
        _ => "",
    };
    if 0 == attempt && ("station_no_session" == code || "station_grant_expired" == code) {
        return jobj(vec![("then", jtext("renew"))]);
    }
    if "station_upstream" == code {
        return jobj(vec![("then", jtext("transport"))]);
    }
    if is_known_code(code) {
        return jobj(vec![("raise", jtext(code))]);
    }
    if "station_forward_invalid" == code || "station_register_invalid" == code {
        return jobj(vec![("raise", jtext("station_protocol"))]);
    }
    if strictly {
        return detach("raise", "station_no_proxy");
    }
    detach("then", "direct")
}

/// station-attach.md 6: under auto, a link that never attached stays solo.
pub fn reprobes(proxy: &str, ever: bool) -> bool {
    ever || "require" == proxy
}

pub fn next_backoff(wait: u64) -> u64 {
    (wait * 2).min(BACKOFF_MAX)
}

/// An attached operation's headers, and what Station-Redact and
/// Station-Credential carry; or the gap that keeps it off the wire.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Placed {
    pub headers: BTreeMap<String, String>,
    pub redact: Vec<String>,
    pub credential: Option<String>,
    pub gap: Option<String>,
}

impl Placed {
    pub fn to_json(&self) -> Json {
        if let Some(gap) = &self.gap {
            return jobj(vec![("gap", jtext(gap.clone()))]);
        }
        let headers = self
            .headers
            .iter()
            .map(|(k, v)| (k.clone(), jtext(v.clone())))
            .collect();
        let mut out = vec![
            ("headers", Json::Map(headers)),
            (
                "redact",
                Json::List(self.redact.iter().map(|n| jtext(n.clone())).collect()),
            ),
        ];
        if let Some(credential) = &self.credential {
            out.push(("credential", jtext(credential.clone())));
        }
        jobj(out)
    }
}

/// station-attach.md 4 and 7: an attached operation's headers, and what
/// Station-Redact and Station-Credential carry.
pub fn placed(
    rung: &str,
    url: &str,
    headers: &BTreeMap<String, String>,
    placeholder: &str,
    value: &str,
    carries: Option<&[String]>,
) -> Placed {
    let urls = carried(carries, "url");
    let gap = || Placed {
        gap: Some("url".to_string()),
        ..Default::default()
    };
    if "R1" == rung {
        let (sent_url, sent) = substitute(url, headers, placeholder, value);
        let query = sent_url != url;
        let names = redact_names(
            sent.iter()
                .filter(|(name, text)| headers.get(*name) != Some(*text))
                .map(|(name, _)| name.clone()),
        );
        if query && !urls {
            return gap();
        }
        return Placed {
            headers: sent,
            redact: names,
            credential: if query { Some(value.to_string()) } else { None },
            gap: None,
        };
    }
    if "R2" == rung && !urls && substitute(url, &BTreeMap::new(), placeholder, "\u{0}").0 != url {
        return gap();
    }
    Placed {
        headers: headers.clone(),
        ..Default::default()
    }
}

/// A request body as the envelope sees it.
pub enum Body<'a> {
    None,
    Text(&'a str),
    Bytes(&'a [u8]),
    /// Neither text nor bytes, such as a body that streams.
    Other,
}

/// station-attach.md 4: protocol 1's envelope, None for a body it cannot carry.
pub fn envelope_of(
    url: &str,
    method: &str,
    headers: &Json,
    body: &Body,
    carries: Option<&[String]>,
) -> Option<Json> {
    let sent = envelope_body(body, carried(carries, "body"))?;
    let method = if method.is_empty() {
        "GET".to_string()
    } else {
        method.to_uppercase()
    };
    Some(jobj(vec![
        ("url", jtext(url)),
        ("method", jtext(method)),
        ("headers", envelope_headers(headers)),
        ("body", sent),
    ]))
}

/// station-attach.md 2: does the binding say the proxy carries this?
pub fn carried(carries: Option<&[String]>, what: &str) -> bool {
    carries.is_some_and(|list| list.iter().any(|item| what == item))
}

/// station-attach.md 4: the headers one POST /v1/forward adds.
pub fn forward_headers(
    session: &str,
    instance: &str,
    corr: Option<&str>,
    grant: Option<&str>,
    redact: &[String],
    credential: Option<&str>,
) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    if let Some(corr) = corr.filter(|corr| !corr.is_empty()) {
        out.insert("station-corr".to_string(), corr.to_string());
    }
    if let Some(grant) = grant {
        out.insert("station-grant".to_string(), grant.to_string());
    }
    let names = redact_names(redact.iter().cloned());
    if !names.is_empty() {
        out.insert("station-redact".to_string(), names.join(", "));
    }
    if let Some(credential) = credential {
        out.insert(
            "station-credential".to_string(),
            encode_query_value(credential),
        );
    }
    out.insert("station-session".to_string(), session.to_string());
    out.insert("station-plugin".to_string(), instance.to_string());
    out.insert("content-type".to_string(), "application/json".to_string());
    out
}

/// station.md 8.1: each call names the protocol; all but the probe, the token.
pub fn wire_headers(
    token: &str,
    path: &str,
    mut headers: BTreeMap<String, String>,
) -> BTreeMap<String, String> {
    headers.insert("station-protocol".to_string(), PROTOCOL.to_string());
    if !path.starts_with("/v1/health") {
        headers.insert("authorization".to_string(), format!("Bearer {}", token));
    }
    headers
}

/// station-attach.md 4 and 5: a forward's answer, from its raw header pairs.
pub fn answer_of(raw: &[(String, String)], body: &[u8]) -> Json {
    let text = match raw_header(raw, "station-status") {
        Some(text) => text,
        None => {
            return match wire_error(&lossy_text(body)) {
                Some((code, message)) => {
                    jobj(vec![("refused", jtext(code)), ("message", jtext(message))])
                }
                None => jobj(vec![("lost", jobj(vec![("delivered", Json::Bool(true))]))]),
            }
        }
    };
    let status = if !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit()) {
        text.parse::<i64>().ok()
    } else {
        None
    };
    match status {
        Some(status) if (200..=599).contains(&status) => {
            let headers = raw
                .iter()
                .filter_map(|(name, value)| {
                    let lower = name.to_ascii_lowercase();
                    lower
                        .strip_prefix("station-up-")
                        .map(|upstream| Json::List(vec![jtext(upstream), jtext(value.clone())]))
                })
                .collect();
            jobj(vec![(
                "response",
                jobj(vec![
                    ("status", Json::Num(status as f64)),
                    ("headers", Json::List(headers)),
                    ("empty", Json::Bool(matches!(status, 204 | 205 | 304))),
                ]),
            )])
        }
        _ => jobj(vec![
            ("refused", jtext("station_upstream")),
            (
                "message",
                jtext(format!("upstream status {} cannot be carried", text)),
            ),
        ]),
    }
}

pub fn raw_header(raw: &[(String, String)], name: &str) -> Option<String> {
    raw.iter()
        .find(|(key, _)| key.eq_ignore_ascii_case(name))
        .map(|(_, value)| value.clone())
}

/// The proxy's own error answer: its code, and its message or "".
pub fn wire_error(body: &str) -> Option<(String, String)> {
    let parsed = parse(body).ok()?;
    let err = jget(&parsed, "error")?;
    let code = match jget(err, "code") {
        Some(Json::Str(code)) => code.clone(),
        _ => return None,
    };
    let message = match jget(err, "message") {
        Some(Json::Str(message)) => message.clone(),
        _ => String::new(),
    };
    Some((code, message))
}

/// An http(s) URL's parts, as the link dials it.
#[derive(Clone, Debug, PartialEq)]
pub struct Base {
    pub scheme: String,
    /// Without brackets, for an IPv6 literal.
    pub host: String,
    pub port: u16,
    pub path: String,
}

pub fn http_base(url: &str) -> Option<Base> {
    let (scheme, rest) = url.split_once("://")?;
    let scheme = scheme.to_ascii_lowercase();
    let default = match scheme.as_str() {
        "http" => 80,
        "https" => 443,
        _ => return None,
    };
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..end];
    let hostport = authority.rsplit_once('@').map_or(authority, |(_, at)| at);
    let (host, port) = if let Some(inner) = hostport.strip_prefix('[') {
        let close = inner.find(']')?;
        let after = &inner[close + 1..];
        let port = match after.strip_prefix(':') {
            Some(port) => Some(port),
            None if after.is_empty() => None,
            None => return None,
        };
        (inner[..close].to_string(), port)
    } else {
        match hostport.rsplit_once(':') {
            Some((host, port)) => (host.to_string(), Some(port)),
            None => (hostport.to_string(), None),
        }
    };
    if host.is_empty() || host.contains(|c: char| c.is_whitespace()) {
        return None;
    }
    let port = match port {
        None | Some("") => default,
        Some(digits) if digits.bytes().all(|b| b.is_ascii_digit()) => digits.parse::<u16>().ok()?,
        Some(_) => return None,
    };
    let tail = &rest[end..];
    let path = tail.split(['?', '#']).next().unwrap_or("").to_string();
    Some(Base {
        scheme,
        host: host.to_ascii_lowercase(),
        port,
        path,
    })
}

/// The proxy reads names in any case; one spelling and order keeps ports alike.
pub fn redact_names(names: impl Iterator<Item = String>) -> Vec<String> {
    names
        .map(|name| name.to_ascii_lowercase())
        .collect::<BTreeSet<String>>()
        .into_iter()
        .collect()
}

// R2 and `require` never send around the proxy.
fn strict(proxy: &str, rung: &str) -> bool {
    "require" == proxy || "R2" == rung
}

// Text travels as a JSON string, and so do bytes that are UTF-8, byte order
// mark included; other bytes only as base64.
fn envelope_body(body: &Body, carried: bool) -> Option<Json> {
    match body {
        Body::None => Some(jtext("")),
        Body::Text(text) => Some(jtext(*text)),
        Body::Bytes(bytes) => match std::str::from_utf8(bytes) {
            Ok(text) => Some(jtext(text)),
            Err(_) if carried => Some(jobj(vec![("base64", jtext(base64(bytes)))])),
            Err(_) => None,
        },
        Body::Other => None,
    }
}

// The proxy's client negotiates compression and hands back plain bytes.
fn envelope_headers(headers: &Json) -> Json {
    let mut out = BTreeMap::new();
    if let Json::Map(entries) = headers {
        for (name, value) in entries {
            if matches!(value, Json::Null) || name.eq_ignore_ascii_case("accept-encoding") {
                continue;
            }
            let sent = match value {
                Json::List(items) => {
                    Json::List(items.iter().map(|item| jtext(js_string(item))).collect())
                }
                other => jtext(js_string(other)),
            };
            out.insert(name.clone(), sent);
        }
    }
    Json::Map(out)
}

/// What String(value) gives in the canonical, for the values a header holds.
pub fn js_string(value: &Json) -> String {
    match value {
        Json::Str(text) => text.clone(),
        Json::Num(num) => js_number(*num),
        Json::Bool(flag) => flag.to_string(),
        Json::Null => "null".to_string(),
        Json::List(items) => items.iter().map(js_string).collect::<Vec<_>>().join(","),
        Json::Map(_) | Json::Opaque(_) => "[object Object]".to_string(),
    }
}

// ECMAScript's Number::toString, from the shortest digits that round-trip.
fn js_number(value: f64) -> String {
    if value.is_nan() {
        return "NaN".to_string();
    }
    if 0.0 == value {
        return "0".to_string();
    }
    if value.is_infinite() {
        return if 0.0 < value { "Infinity" } else { "-Infinity" }.to_string();
    }
    if value < 0.0 {
        return format!("-{}", js_number(-value));
    }
    let sci = format!("{:e}", value);
    let (mantissa, exponent) = sci.split_once('e').unwrap_or((&sci, "0"));
    let digits: String = mantissa.chars().filter(|c| '.' != *c).collect();
    let k = digits.len() as i64;
    let n = exponent.parse::<i64>().unwrap_or(0) + 1;
    if k <= n && n <= 21 {
        format!("{}{}", digits, "0".repeat((n - k) as usize))
    } else if 0 < n && n <= 21 {
        format!("{}.{}", &digits[..n as usize], &digits[n as usize..])
    } else if -6 < n && n <= 0 {
        format!("0.{}{}", "0".repeat((-n) as usize), digits)
    } else {
        let mantissa = if 1 == k {
            digits
        } else {
            format!("{}.{}", &digits[..1], &digits[1..])
        };
        format!(
            "{}e{}{}",
            mantissa,
            if n - 1 < 0 { "-" } else { "+" },
            (n - 1).abs()
        )
    }
}

/// Each byte that does not decode becomes U+FFFD, as the SDK's fetcher reads.
pub fn lossy_text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

// JavaScript's trim, which strips U+FEFF but keeps U+0085, where Rust's
// does the opposite of each.
pub fn js_trim(text: &str) -> String {
    let blank = |c: char| {
        matches!(
            c,
            '\u{9}'..='\u{D}'
                | ' '
                | '\u{A0}'
                | '\u{1680}'
                | '\u{2000}'..='\u{200A}'
                | '\u{2028}'
                | '\u{2029}'
                | '\u{202F}'
                | '\u{205F}'
                | '\u{3000}'
                | '\u{FEFF}'
        )
    };
    text.trim_matches(blank).to_string()
}

fn same_text(a: &str, b: &str) -> bool {
    if a.len() != b.len() {
        return false;
    }
    0 == a
        .bytes()
        .zip(b.bytes())
        .fold(0u8, |acc, (x, y)| acc | (x ^ y))
}

pub fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let n = (u32::from(chunk[0]) << 16)
            | (u32::from(*chunk.get(1).unwrap_or(&0)) << 8)
            | u32::from(*chunk.get(2).unwrap_or(&0));
        for at in 0..4 {
            if at <= chunk.len() {
                out.push(ALPHABET[(n >> (18 - 6 * at) & 63) as usize] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}
