
use std::cell::RefCell;
use std::collections::BTreeMap;

use voxgig_sekreto::voxgig_plugin::value::Value as Json;
use voxgig_sekreto::{AuthSpec, Options, ProviderSpec, Sekreto};

use crate::attach::base64;
use crate::construct::Place;
use crate::error::StationError;
use crate::jsonx::{jget, jstr};

pub fn placeholder_for(name: &str) -> String {
    format!("[station:{}]", name)
}

/// A Basic credential's one value: the Base64 of the first, a colon and the second.
pub fn basic_composite(first: &str, second: &str) -> String {
    base64(format!("{}:{}", first, second).as_bytes())
}

/// Every UTF-8 byte outside RFC 3986's unreserved set becomes upper-case %XX.
pub fn encode_query_value(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || b"-._~".contains(&byte) {
            out.push(byte as char);
        } else {
            out.push_str(&format!("%{:02X}", byte));
        }
    }
    out
}

fn match_at(text: &[u8], at: usize, end: usize, placeholder: &[u8]) -> Option<usize> {
    let hexval = |byte: u8| (byte as char).to_digit(16);
    let mut i = at;
    for &ch in placeholder {
        if i < end && text[i] == ch {
            i += 1;
            continue;
        }
        if i + 3 <= end && b'%' == text[i] {
            if let (Some(hi), Some(lo)) = (hexval(text[i + 1]), hexval(text[i + 2])) {
                if u32::from(ch) == hi * 16 + lo {
                    i += 3;
                    continue;
                }
            }
        }
        return None;
    }
    Some(i - at)
}

/// The placeholder becomes the value in header values and in the URL
/// query, where an SDK percent-encodes it (any hex case) and the value is
/// encoded in turn. The path and fragment are never touched; the headers
/// are a copy.
pub fn substitute(
    url: &str,
    headers: &BTreeMap<String, String>,
    placeholder: &str,
    value: &str,
) -> (String, BTreeMap<String, String>) {
    let mut out = headers.clone();
    if placeholder.is_empty() {
        return (url.to_string(), out);
    }
    for entry in out.values_mut() {
        if entry.contains(placeholder) {
            *entry = entry.replace(placeholder, value);
        }
    }

    let hash = url.find('#');
    let query = match url.find('?') {
        Some(at) if hash.is_none_or(|hash| at < hash) => at + 1,
        _ => return (url.to_string(), out),
    };
    let end = hash.unwrap_or(url.len());
    let encoded = encode_query_value(value);
    let mut sent = url[..query].to_string();
    let (mut copied, mut at) = (query, query);
    while at < end {
        match match_at(url.as_bytes(), at, end, placeholder.as_bytes()) {
            Some(len) if 0 < len => {
                sent.push_str(&url[copied..at]);
                sent.push_str(&encoded);
                at += len;
                copied = at;
            }
            _ => at += 1,
        }
    }
    sent.push_str(&url[copied..]);
    (sent, out)
}

/// Whether a request already carries the placeholder: in a header value,
/// or in the URL's query as an SDK encodes it.
pub fn holds(url: &str, headers: Option<&BTreeMap<String, String>>, placeholder: &str) -> bool {
    if placeholder.is_empty() {
        return false;
    }
    if headers.is_some_and(|headers| headers.values().any(|v| v.contains(placeholder))) {
        return true;
    }
    let hash = url.find('#');
    let query = match url.find('?') {
        Some(at) if hash.is_none_or(|hash| at < hash) => at + 1,
        _ => return false,
    };
    let end = hash.unwrap_or(url.len());
    (query..end).any(|at| match_at(url.as_bytes(), at, end, placeholder.as_bytes()).is_some_and(|len| 0 < len))
}

#[derive(Clone, Debug, PartialEq)]
pub struct Filled {
    pub url: String,
    pub defurl: Option<String>,
    pub headers: BTreeMap<String, String>,
    /// Whether the query of each URL takes the placeholder.
    pub query: Option<(String, String)>,
}

/// The placeholder where the SDK placed no credential, by the proxy's
/// rules: a request that holds one keeps what it holds. The headers are a
/// copy.
pub fn fill(
    place: Option<&Place>,
    placeholder: &str,
    url: &str,
    defurl: Option<&str>,
    headers: &BTreeMap<String, String>,
) -> Filled {
    let mut filled = Filled {
        url: url.to_string(),
        defurl: defurl.map(str::to_string),
        headers: headers.clone(),
        query: None,
    };
    let Some(place) = place else {
        return filled;
    };
    if holds(url, Some(headers), placeholder) || defurl.is_some_and(|d| holds(d, None, placeholder)) {
        return filled;
    }

    if "query" == place.at {
        filled.url = fill_query(url, &place.name, placeholder);
        filled.defurl = defurl.map(|d| fill_query(d, &place.name, placeholder));
        filled.query = Some((place.name.clone(), placeholder.to_string()));
        return filled;
    }

    let out = &mut filled.headers;
    if "cookie" == place.at {
        let pair = format!("{}={}", place.name, placeholder);
        let Some(at) = out.keys().find(|h| "cookie" == h.to_lowercase()).cloned() else {
            out.insert("cookie".to_string(), pair);
            return filled;
        };
        let jar = out[&at].clone();
        if jar.split(';').any(|c| c.trim().split('=').next() == Some(place.name.as_str())) {
            return filled;
        }
        out.insert(at, if jar.is_empty() { pair } else { format!("{}; {}", jar, pair) });
        return filled;
    }

    let name = place.name.to_lowercase();
    let same: Vec<String> = out.keys().filter(|h| name == h.to_lowercase()).cloned().collect();
    if same.iter().any(|h| !out[h].is_empty()) {
        return filled;
    }
    for h in &same {
        out.remove(h);
    }
    let value = if place.prefix.is_empty() {
        placeholder.to_string()
    } else {
        format!("{} {}", place.prefix, placeholder)
    };
    out.insert(name, value);
    filled
}

/// A URL holding a parameter of that name, as a form decoder reads it,
/// keeps it.
pub fn fill_query(url: &str, name: &str, placeholder: &str) -> String {
    let end = url.find('#').unwrap_or(url.len());
    let query = url[..end].find('?');
    if let Some(at) = query {
        for pair in url[at + 1..end].split('&') {
            let key = pair.split_once('=').map_or(pair, |(key, _)| key);
            if form_decode(key).as_deref() == Some(name) {
                return url.to_string();
            }
        }
    }
    let sep = match query {
        None => "?",
        Some(at) if at + 1 == end => "",
        Some(_) => "&",
    };
    format!(
        "{}{}{}={}{}",
        &url[..end],
        sep,
        encode_query_value(name),
        encode_query_value(placeholder),
        &url[end..]
    )
}

// A key with a malformed escape names no parameter.
fn form_decode(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => out.push(b' '),
            b'%' => {
                let hex = text.get(i + 1..i + 3).filter(|hex| hex.bytes().all(|b| b.is_ascii_hexdigit()))?;
                out.push(u8::from_str_radix(hex, 16).ok()?);
                i += 2;
            }
            other => out.push(other),
        }
        i += 1;
    }
    String::from_utf8(out).ok()
}

/// Every form of every value is matched against the original text and the
/// union of the matches redacted, so no replacement can hide another form.
fn redact_values(text: &str, values: &[String]) -> String {
    let mut forms: Vec<String> = Vec::new();
    for value in values.iter().filter(|value| !value.is_empty()) {
        forms.push(value.clone());
        forms.push(encode_query_value(value));
    }
    let bytes = text.as_bytes();
    let reach = |at: usize| {
        forms.iter().fold(at, |end, form| {
            if at + form.len() > end && bytes[at..].starts_with(form.as_bytes()) {
                at + form.len()
            } else {
                end
            }
        })
    };

    let mut out = String::with_capacity(text.len());
    let (mut copied, mut at) = (0, 0);
    while at < bytes.len() {
        let mut stop = reach(at);
        if stop == at {
            at += 1;
            continue;
        }
        let mut next = at + 1;
        while next < stop {
            stop = stop.max(reach(next));
            next += 1;
        }
        out.push_str(&text[copied..at]);
        out.push_str("[redacted]");
        (copied, at) = (stop, stop);
    }
    out.push_str(&text[copied..]);
    out
}

pub struct SecretBroker {
    sekreto: RefCell<Sekreto>,
    /// Resident credentials construction took out, by instance and
    /// position (design §3.6).
    overrides: RefCell<BTreeMap<String, Vec<Option<String>>>>,
    /// Resolved values, keyed by SECRET NAME (§5.3).
    cache: RefCell<BTreeMap<String, String>>,
    /// Every value this broker ever held, for the exact-value scrub.
    held: RefCell<Vec<String>>,
}

impl SecretBroker {
    /// A broker over a resolved profile's provider chain (sekreto
    /// ProviderSpec forms, design §5.2). A chain sekreto refuses to build
    /// (a plaintext vault address, an unknown kind) is configuration
    /// error, surfaced as station_secret_error.
    pub fn new(providers: &[Json]) -> Result<SecretBroker, StationError> {
        let specs: Vec<ProviderSpec> = providers.iter().map(providerspec_of).collect();
        let sek = Sekreto::new(Options {
            plugins: voxgig_sekreto_plugins::all(),
            providers: specs,
            nocache: false,
        })
        .map_err(|err| StationError::new("station_secret_error", err.message()))?;
        Ok(SecretBroker {
            sekreto: RefCell::new(sek),
            overrides: RefCell::new(BTreeMap::new()),
            cache: RefCell::new(BTreeMap::new()),
            held: RefCell::new(Vec::new()),
        })
    }

    pub fn hoist(&self, instance: &str, value: &str) {
        self.hoist_at(instance, value, 0);
    }

    pub fn hoist_at(&self, instance: &str, value: &str, index: usize) {
        {
            let mut overrides = self.overrides.borrow_mut();
            let held = overrides.entry(instance.to_string()).or_default();
            if held.len() <= index {
                held.resize(index + 1, None);
            }
            held[index] = Some(value.to_string());
        }
        self.hold(value);
    }

    pub fn hoisted(&self, instance: &str) -> bool {
        self.hoisted_at(instance, 0)
    }

    pub fn hoisted_at(&self, instance: &str, index: usize) -> bool {
        self.override_at(instance, index).is_some()
    }

    /// A value the scrub keeps out of events and errors, never placed.
    pub fn hold(&self, value: &str) {
        let mut held = self.held.borrow_mut();
        if !value.is_empty() && !held.iter().any(|have| have == value) {
            held.push(value.to_string());
        }
    }

    pub fn value(&self, instance: &str, name: &str) -> Result<String, StationError> {
        self.value_at(instance, name, 0)
    }

    pub fn value_at(&self, instance: &str, name: &str, index: usize) -> Result<String, StationError> {
        if let Some(over) = self.override_at(instance, index) {
            return Ok(over);
        }
        if let Some(cached) = self.cache.borrow().get(name) {
            return Ok(cached.clone());
        }

        let found = self
            .sekreto
            .borrow_mut()
            .trysecret(name)
            .map_err(|err| StationError::new("station_secret_error", err.message))?;

        match found {
            None => Err(StationError::new(
                "station_secret_no_value",
                format!("no store had \"{}\" for plugin \"{}\"", name, instance),
            )),
            Some(value) => {
                self.cache
                    .borrow_mut()
                    .insert(name.to_string(), value.clone());
                self.hold(&value);
                Ok(value)
            }
        }
    }

    fn override_at(&self, instance: &str, index: usize) -> Option<String> {
        self.overrides
            .borrow()
            .get(instance)
            .and_then(|held| held.get(index).cloned().flatten())
    }

    /// sekreto's redact runs second; run first, it could split an encoded form.
    pub fn scrub(&self, text: &str) -> String {
        let out = redact_values(text, &self.held.borrow());
        self.sekreto.borrow().redact(&out)
    }

    /// Drop caches so the next resolve asks the stores again (rotation
    /// support rides on sekreto's refresh, design §5.3).
    pub fn refresh(&self) {
        self.cache.borrow_mut().clear();
        self.sekreto.borrow_mut().refresh();
    }
}

/// A profile's provider entry (JSON) as sekreto's declarative
/// ProviderSpec. Passed through untouched in spirit (design §11): station
/// neither extends nor validates the fields - every field ProviderSpec
/// has is filled when present, and sekreto's own build errors surface.
fn providerspec_of(val: &Json) -> ProviderSpec {
    let mut spec = ProviderSpec::of(&jstr(val, "kind"));

    spec.name = jstr(val, "name");
    spec.prefix = jstr(val, "prefix");
    spec.file = jstr(val, "file");
    spec.dir = jstr(val, "dir");
    spec.addr = jstr(val, "addr");
    spec.token = jstr(val, "token");
    spec.mount = jstr(val, "mount");
    spec.vaultnamespace = jstr(val, "vaultnamespace");
    spec.command = jstr(val, "command");
    spec.namespace = jstr(val, "namespace");
    spec.home = jstr(val, "home");
    spec.region = jstr(val, "region");
    spec.keyid = jstr(val, "keyid");
    spec.secret = jstr(val, "secret");
    spec.session = jstr(val, "session");
    spec.project = jstr(val, "project");
    spec.vault = jstr(val, "vault");
    spec.tenant = jstr(val, "tenant");
    spec.clientid = jstr(val, "clientid");
    spec.clientsecret = jstr(val, "clientsecret");
    spec.loginaddr = jstr(val, "loginaddr");
    spec.imdsaddr = jstr(val, "imdsaddr");
    spec.metadataaddr = jstr(val, "metadataaddr");
    spec.apiversion = jstr(val, "apiversion");
    spec.config = jstr(val, "config");
    spec.environment = jstr(val, "environment");
    spec.path = jstr(val, "path");

    if let Some(Json::Num(kv)) = jget(val, "kv") {
        spec.kv = *kv as u32;
    }

    if let Some(Json::Map(values)) = jget(val, "values") {
        for (key, entry) in values.iter() {
            if let Json::Str(text) = entry {
                spec.values.insert(key.clone(), text.clone());
            }
        }
    }

    if let Some(auth) = jget(val, "auth") {
        spec.auth = Some(AuthSpec {
            method: jstr(auth, "method"),
            mount: jstr(auth, "mount"),
            role: jstr(auth, "role"),
            jwt: match jget(auth, "jwt") {
                Some(Json::Str(text)) => Some(text.clone()),
                _ => None,
            },
            jwtfile: jstr(auth, "jwtfile"),
            roleid: jstr(auth, "roleid"),
            secretid: jstr(auth, "secretid"),
        });
    }

    spec
}
