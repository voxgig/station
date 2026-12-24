
use std::any::Any;
use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, HashMap};
use std::rc::Rc;

use voxgig_sekreto::voxgig_plugin::value::Value as Json;

use crate::allow::{allow_check, allow_refusal, OpRef};
use crate::attach::{after_forward, aside, carried, envelope_of, placed, Body, ATTACH_WAIT};
use crate::error::StationError;
use crate::events::{HttpEvent, OpEvent, StationEvent};
use crate::jsonx::{jget, jstr, jtext, now_ms};
use crate::proxylink::{Forwarded, ProxyLink, Session};
use crate::secrets::{fill, fill_query, holds, placeholder_for, substitute, Filled};
use crate::station::{policy_allow, policy_hosts, policy_mode, PluginEntry, Station};

thread_local! {
    static CORR_SEQ: Cell<u64> = const { Cell::new(0) };
}

/// The generated adapter's view of one SDK client at feature init time.
/// Everything the binding needs crosses here once, so the library never
/// learns the generated crate's types. Binding writes nothing back.
pub struct BindSpec {
    /// The SDK client, as an opaque identity for the bound-twice and
    /// second-arrival checks. Held for the registry entry's lifetime.
    pub client: Rc<dyn Any>,
    pub config: Json,
    pub feature_names: Vec<String>,
    pub active_features: Json,
    /// The station feature's own options entry (options.feature.station):
    /// the secret override, the instance name station knew before
    /// construction began (§6.1: `instance`, or `as` as a tag), and the
    /// token of what that construction took out of the options (§3.6).
    /// Absent on a bare construction, which binds as the descriptor slug.
    pub feature_opts: Json,
    /// The options the SDK was constructed with.
    pub options: Json,
}

#[derive(Debug)]
pub struct TransportPlan {
    /// Every string header the request goes with, where station changed
    /// any: in place of the SDK's own, in a copy.
    pub headers: Option<BTreeMap<String, String>>,
    pub manual_redirect: bool,
    query: Option<(String, String)>,
    placement: Option<(String, String)>,
    placed: Cell<bool>,
}

impl TransportPlan {
    /// A URL as it is sent: the placeholder in its query where it is
    /// filled there, then the value where it is placed.
    pub fn place(&self, url: &str) -> String {
        let filled = match &self.query {
            Some((name, placeholder)) => fill_query(url, name, placeholder),
            None => url.to_string(),
        };
        match &self.placement {
            Some((placeholder, value)) => {
                let sent = substitute(&filled, &BTreeMap::new(), placeholder, value).0;
                if sent != filled {
                    self.placed.set(true);
                }
                sent
            }
            None => filled,
        }
    }

    /// Whether place() put the credential into any URL, so a transport
    /// error quoting one needs the scrub.
    pub fn placed(&self) -> bool {
        self.placed.get()
    }

    /// Whether the request goes from a copy of the SDK's fetchdef.
    pub fn copies(&self) -> bool {
        self.headers.is_some() || self.manual_redirect || self.query.is_some() || self.placement.is_some()
    }
}

/// A request as the adapter hands it to `send`.
#[derive(Clone, Copy)]
pub struct Call<'a> {
    /// Whether the base transport is the real one: mock modes ride through
    /// untouched, so real credentials never enter in-memory mock stores.
    pub live: bool,
    pub fullurl: &'a str,
    /// The fetchdef's own URL, where it has one.
    pub defurl: Option<&'a str>,
    pub method: &'a str,
    pub headers: &'a BTreeMap<String, String>,
    pub body: Body<'a>,
    /// The operation the request is made for, which the allowlist reads.
    pub op: Option<&'a OpRef>,
}

/// The way one request goes.
pub enum Way {
    /// Send it with the base transport, placed and headed as the
    /// TransportPlan says, then report it with done_ok or done_err.
    Direct(TransportPlan),
    /// The proxy relayed the upstream's answer. Shape it as the SDK's
    /// fetcher shapes one, then report it with done_ok or done_err.
    Relayed(Relayed),
    /// The operation fails; its events are emitted.
    Failed(Failure),
}

#[derive(Clone, Debug)]
pub struct Relayed {
    pub status: i64,
    pub status_text: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
    pub started: i64,
    /// What http.bytes records: the declared Content-Length, else the body.
    pub bytes: i64,
}

#[derive(Clone, Debug)]
pub enum Failure {
    /// A catalog code.
    Station(StationError),
    /// The transport failed, as a direct send may.
    Transport(String),
    /// The answer's body was cut short, as a direct read may be.
    Body(String),
}

/// The bound station side the adapter forwards its hooks and transport
/// calls to.
pub struct Binding {
    /// The INSTANCE name (§6.1) - what everything keys on: the
    /// placeholder, the transport wrap, op events, error events. For an
    /// untagged instance it IS the api slug.
    pub name: String,
    pub api: String,
    station: Rc<Station>,
    entry: Rc<PluginEntry>,
    placeholder: String,
    /// Per-op correlation state, keyed by the SDK's op context id:
    /// (corr, start ms). Set at PrePoint, consumed at PreDone /
    /// PreUnexpected; the transport reads it in between.
    corr: RefCell<HashMap<String, (String, i64)>>,
}

pub fn bind(spec: BindSpec) -> Option<Rc<Binding>> {
    let station = Station::current()?;

    // Same construction, second arrival: the first bind won, this one is
    // inert. See Station::bound_entry.
    if station.bound_entry(&spec.client).is_some() {
        return None;
    }

    // Position guard (design §3.3): the wrap must sit immediately outside
    // the base transport - inside retry/cache/ratelimit - or its http
    // events stop being wire truth. Position in the client's feature list
    // IS init order, so verify it and fail loudly.
    let names = &spec.feature_names;
    let self_at = names.iter().position(|n| "station" == n);
    let test_at = names.iter().position(|n| "test" == n);
    let expected = match test_at {
        Some(at) => at + 1,
        None => 0,
    };
    if self_at != Some(expected) {
        panic!(
            "station_wrap_order: station must init immediately after the base \
             transport; feature order is [{}]",
            names.join(", ")
        );
    }

    let (descriptor, warnings) = station.describe(&spec.config);
    let api = jstr(&descriptor, "slug");

    let entry = station.register(
        spec.client.clone(),
        descriptor,
        warnings,
        &spec.feature_opts,
        &spec.options,
    );
    let name = entry.name.clone();
    let placeholder = placeholder_for(&name);

    Some(Rc::new(Binding {
        name,
        api,
        station,
        entry,
        placeholder,
        corr: RefCell::new(HashMap::new()),
    }))
}

impl Binding {

    pub fn op_start(&self, ctx_id: &str) {
        let corr = CORR_SEQ.with(|seq| {
            seq.set(seq.get() + 1);
            format!("c{}", seq.get())
        });
        self.corr
            .borrow_mut()
            .insert(ctx_id.to_string(), (corr, now_ms()));
    }

    pub fn corr_of(&self, ctx_id: &str) -> Option<String> {
        self.corr.borrow().get(ctx_id).map(|(corr, _)| corr.clone())
    }

    /// §16: why the allowlist refuses an entity operation, for the adapter
    /// to hand the SDK at PrePoint, after op_start, so no request is made.
    pub fn refused(&self, ctx_id: &str, op: Option<&OpRef>) -> Option<StationError> {
        self.station.refused(&self.name, op, self.corr_of(ctx_id))
    }

    pub fn op_done(&self, ctx_id: &str, entity: &str, op: &str, outcome: &str) {
        let (corr, start) = match self.corr.borrow_mut().remove(ctx_id) {
            Some(opened) => opened,
            None => return,
        };
        self.station.emit(StationEvent {
            t: now_ms(),
            kind: "op".to_string(),
            plugin: Some(self.name.clone()),
            api: Some(self.api.clone()),
            corr: Some(corr),
            op: Some(OpEvent {
                entity: entity.to_string(),
                op: op.to_string(),
                outcome: outcome.to_string(),
                duration_ms: now_ms() - start,
            }),
            ..Default::default()
        });
    }


    /// The direct way alone, for an adapter generated before the proxy's
    /// envelope: an operation the proxy would carry goes directly instead,
    /// with one warning, or fails where that is not allowed.
    pub fn prepare(
        &self,
        corr: Option<String>,
        live: bool,
        fullurl: &str,
        headers: &BTreeMap<String, String>,
    ) -> Result<TransportPlan, StationError> {
        let call = Call {
            live,
            fullurl,
            defurl: None,
            method: "",
            headers,
            body: Body::Other,
            op: None,
        };
        match self.transport(corr, &call, false) {
            Way::Direct(plan) => Ok(plan),
            Way::Failed(Failure::Station(err)) => Err(err),
            Way::Failed(Failure::Transport(message)) | Way::Failed(Failure::Body(message)) => {
                Err(StationError::new("station_no_proxy", message))
            }
            Way::Relayed(_) => Err(StationError::new(
                "station_protocol",
                "a relayed answer reached an adapter that cannot take one",
            )),
        }
    }

    /// The way one request goes: directly, by a TransportPlan, or through
    /// the proxy's envelope (design §8.2, station-attach.md §4).
    pub fn send(&self, corr: Option<String>, call: &Call) -> Way {
        self.transport(corr, call, true)
    }

    fn transport(&self, corr: Option<String>, call: &Call, relays: bool) -> Way {
        let station = &self.station;
        let rung = self.entry.rung.as_str();
        let live = call.live;
        let block = station.block_for(&self.name);

        // §16: the allowlist, in every mode, before every other check.
        if let Some(policy) = policy_allow(&block) {
            let method = if call.method.is_empty() { "GET" } else { call.method };
            let code = allow_check(Some(policy), call.op, Some(method));
            if "ok" != code {
                let err = allow_refusal(code, &self.name, call.op, Some(method));
                station.emit_err(&self.name, corr, &err);
                return Way::Failed(Failure::Station(err));
            }
        }

        // Fail-closed means traffic (§2.1): under `require` every operation
        // waits, bounded, for attachment - the operation path, never the
        // constructor.
        if station.require_proxy() && jget(&station.routed(rung, live), "raise").is_some() {
            return Way::Failed(Failure::Station(station.no_proxy_require(&self.name, corr)));
        }

        // `block` is §16's kill switch; record, replay and mock need a proxy
        // that serves them, so each fails closed here.
        let mode = policy_mode(&block);
        if "live" != mode && live {
            let err = if "block" == mode {
                StationError::new(
                    "station_blocked",
                    format!(
                        "egress denied: plugin \"{}\" is policy mode \"block\", the kill switch (§16)",
                        self.name
                    ),
                )
            } else {
                let attached = station.link().as_ref().is_some_and(|link| link.is_attached());
                StationError::new(
                    "station_no_proxy",
                    format!(
                        "policy mode \"{}\" for plugin \"{}\" needs {}",
                        mode,
                        self.name,
                        if attached {
                            "a proxy that serves it, and the attached one does not"
                        } else {
                            "an attached proxy, and none is attached"
                        }
                    ),
                )
            };
            station.emit_err(&self.name, corr, &err);
            return Way::Failed(Failure::Station(err));
        }

        let hosts: Option<Vec<String>> = policy_hosts(&block);
        let policed = hosts.is_some() && live;
        if let (Some(hosts), true) = (&hosts, live) {
            let host = hostname(call.fullurl);
            if !hosts.contains(&host) {
                let err = StationError::new(
                    "station_host_allow",
                    format!(
                        "egress to \"{}\" denied by the hosts policy of plugin \"{}\"",
                        host, self.name
                    ),
                );
                station.emit_err(&self.name, corr, &err);
                return Way::Failed(Failure::Station(err));
            }
        }

        let next = station.routed(rung, live);
        if jget(&next, "raise").is_some() {
            let err = if station.require_proxy() {
                station.no_proxy_require(&self.name, corr)
            } else {
                station.no_proxy_r2(&self.name, corr)
            };
            return Way::Failed(Failure::Station(err));
        }
        if "forward" == jstr(&next, "then") && station.link().is_some() {
            return self.via_proxy(corr, call, policed, relays);
        }
        self.direct(corr, call, policed)
    }

    fn direct(&self, corr: Option<String>, call: &Call, policed: bool) -> Way {
        if call.live && "R2" == self.entry.rung {
            return Way::Failed(Failure::Station(self.station.no_proxy_r2(&self.name, corr)));
        }

        // Injection: at the last boundary, below every recording feature,
        // and never into mock transports (§3.3).
        let filled = self.filled(call);
        let mut headers = filled.headers.clone();
        let mut placement: Option<(String, String)> = None;
        if call.live && "R1" == self.entry.rung && self.carries(&filled) {
            let value = match self.credential(corr.clone()) {
                Ok(value) => value,
                Err(err) => return Way::Failed(Failure::Station(err)),
            };
            headers = substitute("", &headers, &self.placeholder, &value).1;
            placement = Some((self.placeholder.clone(), value));
        }

        Way::Direct(TransportPlan {
            headers: (&headers != call.headers).then_some(headers),
            manual_redirect: policed,
            query: filled.query,
            placement,
            placed: Cell::new(false),
        })
    }

    // §5.3: the placeholder where the SDK placed no credential.
    fn filled(&self, call: &Call) -> Filled {
        let place = if "none" == self.entry.rung { None } else { self.entry.place.as_ref() };
        fill(place, &self.placeholder, call.fullurl, call.defurl, call.headers)
    }

    // A request whose SDK placed its own credential needs no value (§3.6).
    fn carries(&self, filled: &Filled) -> bool {
        holds(&filled.url, Some(&filled.headers), &self.placeholder)
            || filled.defurl.as_deref().is_some_and(|defurl| holds(defurl, None, &self.placeholder))
    }

    fn credential(&self, corr: Option<String>) -> Result<String, StationError> {
        self.station
            .credential_of(&self.entry)
            .inspect_err(|err| self.station.emit_err(&self.name, corr, err))
    }

    // A gap the wire cannot carry goes direct with a warning, or refuses
    // where that would leak.
    fn sideways(&self, corr: Option<String>, call: &Call, policed: bool, why: &str) -> Way {
        if jget(&aside(self.station.proxy_mode(), &self.entry.rung), "raise").is_some() {
            let err = StationError::new("station_no_proxy", why);
            self.station.emit_err(&self.name, corr, &err);
            return Way::Failed(Failure::Station(err));
        }
        self.station.warn_once(&self.name, &format!("{}; it goes directly instead", why));
        self.direct(corr, call, policed)
    }

    fn via_proxy(&self, corr: Option<String>, call: &Call, policed: bool, relays: bool) -> Way {
        let station = &self.station;
        let name = self.name.as_str();
        let rung = self.entry.rung.as_str();
        let r2 = "R2" == rung;
        let filled = self.filled(call);
        let sent = Call {
            fullurl: &filled.url,
            defurl: filled.defurl.as_deref(),
            headers: &filled.headers,
            ..*call
        };

        if !relays {
            let why = format!(
                "the adapter of \"{}\" cannot hand its request to the proxy (station-attach.md §7)",
                name
            );
            return self.sideways(corr, call, policed, &why);
        }
        let found = station.link().as_ref().and_then(|link| link.session(name, ATTACH_WAIT));
        let mut session = match found {
            Some(session) => session,
            None => {
                let why = format!(
                    "instance \"{}\" is not registered with the proxy{}",
                    name,
                    station.cause_of()
                );
                return self.sideways(corr, call, policed, &why);
            }
        };

        let value = if "R1" == rung && self.carries(&filled) {
            match self.credential(corr.clone()) {
                Ok(value) => value,
                Err(err) => return Way::Failed(Failure::Station(err)),
            }
        } else {
            String::new()
        };

        // A grant comes only with a registration, so an approval given since
        // the last one shows up only on the next.
        if r2 && session.binding.grant.is_none() {
            if let Some(fresh) = self.renewed() {
                session = fresh;
            }
        }

        let started = now_ms();
        let mut attempt = 0;
        loop {
            if r2 && ProxyLink::ageing(&session) {
                if let Some(fresh) = self.renewed() {
                    session = fresh;
                }
            }

            // What a forward can carry is the binding's to say, and a renewal
            // may change it.
            let carries = session.binding.carries.clone();
            let put = placed(rung, sent.fullurl, sent.headers, &self.placeholder, &value, carries.as_deref());
            if put.gap.is_some() {
                let why = format!(
                    "the credential of \"{}\" goes in the URL, where the proxy {} (station-attach.md §7)",
                    name,
                    if r2 { "cannot place it" } else { "would capture it" }
                );
                return self.sideways(corr, call, policed, &why);
            }
            let headers = Json::Map(put.headers.iter().map(|(k, v)| (k.clone(), jtext(v.clone()))).collect());
            let envelope = match envelope_of(sent.fullurl, sent.method, &headers, &sent.body, carries.as_deref()) {
                Some(envelope) => envelope,
                None => {
                    let why = format!(
                        "the request body of \"{}\" is {}, which the proxy cannot carry (station-attach.md §7)",
                        name,
                        if carried(carries.as_deref(), "body") {
                            "neither text nor bytes"
                        } else {
                            "not text"
                        }
                    );
                    return self.sideways(corr, call, policed, &why);
                }
            };
            let secret = !put.redact.is_empty() || put.credential.is_some();

            if r2 && session.binding.grant.is_none() {
                let state = session.binding.state.clone().unwrap_or_default();
                let approve = if "pending" == state {
                    format!("; approve it with `voxgig-station approve {}`", name)
                } else {
                    String::new()
                };
                let err = StationError::new(
                    "station_no_proxy",
                    format!(
                        "the proxy holds no grant for \"{}\": it reports state \"{}\" and resolve \"{}\"{}",
                        name,
                        state,
                        session.binding.resolve.clone().unwrap_or_else(|| "library".to_string()),
                        approve
                    ),
                );
                station.emit_err(name, corr, &err);
                return Way::Failed(Failure::Station(err));
            }

            let grant = if r2 { session.binding.grant.clone() } else { None };
            let out = match station.link().as_ref() {
                Some(link) => link.forward(
                    &session,
                    corr.as_deref(),
                    &envelope,
                    grant.as_deref(),
                    &put.redact,
                    put.credential.as_deref(),
                ),
                None => Forwarded::Lost {
                    delivered: false,
                    message: "the link is closed".to_string(),
                },
            };

            let (code, message) = match out {
                Forwarded::Response {
                    status,
                    headers,
                    empty,
                    body,
                } => {
                    let body = if empty { Vec::new() } else { body };
                    let declared = headers
                        .iter()
                        .find(|(name, _)| name.eq_ignore_ascii_case("content-length"))
                        .map(|(_, value)| value.trim().parse::<i64>().unwrap_or(0));
                    return Way::Relayed(Relayed {
                        status,
                        status_text: reason_phrase(status).to_string(),
                        bytes: declared.unwrap_or(body.len() as i64),
                        headers,
                        body,
                        started,
                    });
                }
                // The upstream answered, and its body was cut short, as a
                // direct read may be.
                Forwarded::Failed(why) => {
                    self.emit_http(corr.clone(), call.method, call.fullurl, started, 0, 0);
                    station.emit_failure(name, corr, None, &why);
                    return Way::Failed(Failure::Body(self.scrubbed(&why, secret)));
                }
                Forwarded::Lost { delivered, message } => (None, (delivered, message)),
                Forwarded::Refused { code, message } => (Some(code), (true, message)),
            };
            let (delivered, message) = message;
            let outcome = match &code {
                None => Forwarded::Lost {
                    delivered,
                    message: message.clone(),
                }
                .outcome(),
                Some(code) => Forwarded::Refused {
                    code: code.clone(),
                    message: message.clone(),
                }
                .outcome(),
            };

            let mut next = after_forward(station.proxy_mode(), rung, attempt, &outcome);
            if "renew" == jstr(&next, "then") {
                if let Some(fresh) = self.renewed() {
                    session = fresh;
                    attempt += 1;
                    continue;
                }
                next = after_forward(station.proxy_mode(), rung, attempt + 1, &outcome);
            }
            if matches!(jget(&next, "detach"), Some(Json::Bool(true))) {
                let cause = match &code {
                    None => format!("lost: {}", message),
                    Some(code) => format!("refused: {}", code),
                };
                if let Some(link) = station.link().as_ref() {
                    link.lose(&cause);
                }
                station.settle_link();
            }
            if "direct" == jstr(&next, "then") {
                return self.direct(corr, call, policed);
            }
            let raise = jstr(&next, "raise");

            let code = match code {
                None => {
                    self.emit_http(corr.clone(), call.method, call.fullurl, started, 0, 0);
                    if !raise.is_empty() {
                        let err = StationError::new(
                            "station_no_proxy",
                            format!("the proxy was lost during the operation ({})", message),
                        );
                        station.emit_err(name, corr, &err);
                        return Way::Failed(Failure::Station(err));
                    }
                    let text = format!("proxy lost during the operation: {}", message);
                    station.emit_failure(name, corr, None, &text);
                    return Way::Failed(Failure::Transport(self.scrubbed(&text, secret)));
                }
                Some(code) => code,
            };

            let message = station.redact(&message);
            if raise.is_empty() {
                self.emit_http(corr.clone(), call.method, call.fullurl, started, 0, 0);
                station.emit_failure(name, corr, None, &message);
                return Way::Failed(Failure::Transport(message));
            }
            let text = if matches!(jget(&next, "detach"), Some(Json::Bool(true))) {
                format!("the proxy refused the operation ({}: {})", code, message)
            } else if raise == code {
                message
            } else {
                format!("the proxy refused a request this library built: {}", message)
            };
            let err = StationError::new(&raise, text);
            station.emit_err(name, corr, &err);
            return Way::Failed(Failure::Station(err));
        }
    }

    fn renewed(&self) -> Option<Session> {
        let fresh = self.station.link().as_ref().and_then(|link| link.renew(&self.name));
        self.station.settle_link();
        fresh
    }

    // A failure may quote its URL, which carries a query-placed value.
    fn scrubbed(&self, text: &str, secret: bool) -> String {
        if secret {
            self.station.redact(text)
        } else {
            text.to_string()
        }
    }

    pub fn done_ok(
        &self,
        corr: Option<String>,
        method: &str,
        fullurl: &str,
        started: i64,
        status: i64,
        bytes: i64,
    ) {
        self.emit_http(corr, method, fullurl, started, status, bytes);
    }

    pub fn done_err(
        &self,
        corr: Option<String>,
        method: &str,
        fullurl: &str,
        started: i64,
        code: &str,
        msg: &str,
    ) {
        self.emit_http(corr.clone(), method, fullurl, started, 0, 0);
        self.station.emit_failure(&self.name, corr, Some(code), msg);
    }

    pub fn redact(&self, text: &str) -> String {
        self.station.redact(text)
    }

    fn emit_http(
        &self,
        corr: Option<String>,
        method: &str,
        fullurl: &str,
        started: i64,
        status: i64,
        bytes: i64,
    ) {
        let (host, path) = host_and_path(fullurl);
        self.station.emit(StationEvent {
            t: started,
            kind: "http".to_string(),
            plugin: Some(self.name.clone()),
            api: Some(self.api.clone()),
            corr,
            http: Some(HttpEvent {
                method: if method.is_empty() {
                    "GET".to_string()
                } else {
                    method.to_string()
                },
                host,
                path,
                status,
                duration_ms: now_ms() - started,
                bytes,
            }),
            ..Default::default()
        });
    }
}

pub fn hostname(url: &str) -> String {
    let (host, _path) = host_and_path(url);
    if host.starts_with('[') {
        return match host.find(']') {
            Some(end) => host[..=end].to_string(),
            None => String::new(),
        };
    }
    host.split(':').next().unwrap_or("").to_string()
}

fn host_and_path(url: &str) -> (String, String) {
    let (scheme, rest) = match url.find("://") {
        Some(at) => (&url[..at], &url[at + 3..]),
        None => return (String::new(), url.to_string()),
    };
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let host = url_host(scheme, &rest[..end]);
    let tail = &rest[end..];
    let path = match tail.chars().next() {
        Some('/') => tail.split(['?', '#']).next().unwrap_or("/").to_string(),
        _ => "/".to_string(),
    };
    (host, path)
}

// The host follows the last '@', so a raw '@' in a password stays out of it.
fn url_host(scheme: &str, authority: &str) -> String {
    let hostport = authority.rsplit_once('@').map_or(authority, |(_, h)| h);
    let (host, port) = match hostport.rfind(':') {
        Some(colon) if !hostport[colon..].contains(']') => {
            (&hostport[..colon], &hostport[colon + 1..])
        }
        _ => (hostport, ""),
    };
    let host = host.to_ascii_lowercase();
    let port = port.parse::<u32>().map_or(port.to_string(), |n| n.to_string());
    let default = match scheme.to_ascii_lowercase().as_str() {
        "http" => "80",
        "https" => "443",
        _ => "",
    };
    if port.is_empty() || default == port {
        host
    } else {
        format!("{}:{}", host, port)
    }
}

/// The reason phrase a status carries, as Go's http.StatusText gives it.
pub fn reason_phrase(status: i64) -> &'static str {
    match status {
        100 => "Continue",
        101 => "Switching Protocols",
        102 => "Processing",
        103 => "Early Hints",
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        203 => "Non-Authoritative Information",
        204 => "No Content",
        205 => "Reset Content",
        206 => "Partial Content",
        207 => "Multi-Status",
        208 => "Already Reported",
        226 => "IM Used",
        300 => "Multiple Choices",
        301 => "Moved Permanently",
        302 => "Found",
        303 => "See Other",
        304 => "Not Modified",
        305 => "Use Proxy",
        307 => "Temporary Redirect",
        308 => "Permanent Redirect",
        400 => "Bad Request",
        401 => "Unauthorized",
        402 => "Payment Required",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        406 => "Not Acceptable",
        407 => "Proxy Authentication Required",
        408 => "Request Timeout",
        409 => "Conflict",
        410 => "Gone",
        411 => "Length Required",
        412 => "Precondition Failed",
        413 => "Request Entity Too Large",
        414 => "Request URI Too Long",
        415 => "Unsupported Media Type",
        416 => "Requested Range Not Satisfiable",
        417 => "Expectation Failed",
        418 => "I'm a teapot",
        421 => "Misdirected Request",
        422 => "Unprocessable Entity",
        423 => "Locked",
        424 => "Failed Dependency",
        425 => "Too Early",
        426 => "Upgrade Required",
        428 => "Precondition Required",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        451 => "Unavailable For Legal Reasons",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        505 => "HTTP Version Not Supported",
        506 => "Variant Also Negotiates",
        507 => "Insufficient Storage",
        508 => "Loop Detected",
        510 => "Not Extended",
        511 => "Network Authentication Required",
        _ => "",
    }
}
