// The link to the proxy (docs/design/station-attach.md): the probe, a
// session per instance with its heartbeat, event batches and the reprobe
// backoff, on threads of its own that never hold the caller. Ports
// typescript/src/attach.ts's ProxyLink. Each exchange is HTTP/1.1 over a
// connection of its own: the link speaks http only.

use std::collections::{BTreeMap, VecDeque};
use std::io::{ErrorKind, Read, Write};
use std::net::{IpAddr, Shutdown, SocketAddr, TcpStream, ToSocketAddrs};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use voxgig_sekreto::voxgig_plugin::value::Value as Json;

use crate::attach::{
    answer_of, lossy_text, new_nonce, next_backoff, opening, probe_request, raw_header,
    read_token, reprobes, verdict, wire_error, wire_headers, Base, Health, BACKOFF_MIN,
    CALL_TIMEOUT, CLOSE_WAIT, FLUSH_DELAY, FORWARD_TIMEOUT, POLL_TIMEOUT, PROBE_TIMEOUT, QUEUE_MAX,
};
use crate::descriptor::canonical_serialize;
use crate::jsonx::{jget, jlist, jobj, js_string, jstr, jtext};
use crate::profile::parse_json;

/// What a registration's answer says the proxy holds for an instance.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct SessionBinding {
    pub state: Option<String>,
    pub resolve: Option<String>,
    pub ttl_seconds: Option<f64>,
    pub carries: Option<Vec<String>>,
    pub grant: Option<String>,
    pub grant_ttl_seconds: Option<f64>,
    /// What the long-poll holds from; an approval or a revocation moves it.
    pub version: Option<f64>,
}

impl SessionBinding {
    fn of(binding: Option<&Json>) -> SessionBinding {
        let text = |key: &str| match binding.and_then(|b| jget(b, key)) {
            Some(Json::Str(text)) => Some(text.clone()),
            _ => None,
        };
        let num = |key: &str| match binding.and_then(|b| jget(b, key)) {
            Some(Json::Num(num)) => Some(*num),
            _ => None,
        };
        SessionBinding {
            state: text("state"),
            resolve: text("resolve"),
            ttl_seconds: num("ttlSeconds"),
            carries: binding.and_then(|b| jlist(b, "carries")).map(|items| {
                items
                    .iter()
                    .filter_map(|item| match item {
                        Json::Str(text) => Some(text.clone()),
                        _ => None,
                    })
                    .collect()
            }),
            grant: text("grant"),
            grant_ttl_seconds: num("grantTtlSeconds"),
            version: num("version"),
        }
    }
}

#[derive(Clone, Debug)]
pub struct Session {
    pub id: String,
    /// The instance this process runs it under.
    pub reference: String,
    /// The declared instance it registered as.
    pub instance: String,
    pub binding: SessionBinding,
    at: Instant,
}

/// How one forward went: relayed, refused, lost on the way, or failed
/// while its relayed answer arrived.
#[derive(Clone, Debug)]
pub enum Forwarded {
    Response {
        status: i64,
        headers: Vec<(String, String)>,
        empty: bool,
        body: Vec<u8>,
    },
    Refused {
        code: String,
        message: String,
    },
    Lost {
        delivered: bool,
        message: String,
    },
    Failed(String),
}

impl Forwarded {
    /// The outcome `after_forward` reads.
    pub fn outcome(&self) -> Json {
        match self {
            Forwarded::Lost { delivered, .. } => jobj(vec![(
                "lost",
                jobj(vec![("delivered", Json::Bool(*delivered))]),
            )]),
            Forwarded::Refused { code, .. } => jobj(vec![("refused", jtext(code.clone()))]),
            _ => jobj(vec![]),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum State {
    Probing,
    Attached,
    Solo,
    Closed,
}

impl State {
    fn name(self) -> &'static str {
        match self {
            State::Probing => "probing",
            State::Attached => "attached",
            State::Solo => "solo",
            State::Closed => "closed",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Phase {
    Flush,
    End,
    Done,
}

struct Closing {
    phase: Phase,
    pending: usize,
}

struct Known {
    /// Canonical JSON, as the link's threads cannot share a value.
    descriptor: String,
    instance: String,
}

struct Reg {
    reference: String,
    started: bool,
}

// A stop shuts the poll's socket, which ends the read under way.
#[derive(Default)]
struct PolicyPoll {
    stopped: bool,
    sock: Option<TcpStream>,
}

type Poll = Arc<Mutex<PolicyPoll>>;

fn held(poll: &Poll) -> MutexGuard<'_, PolicyPoll> {
    poll.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn stop(poll: &Poll) {
    let mut hold = held(poll);
    hold.stopped = true;
    if let Some(sock) = hold.sock.take() {
        let _ = sock.shutdown(Shutdown::Both);
    }
}

struct Core {
    mode: String,
    url: String,
    base: Option<Base>,
    token: Option<String>,
    state: State,
    cause: String,
    probe: u64,
    ever: bool,
    next_probe: Instant,
    backoff: u64,
    known: BTreeMap<String, Known>,
    sessions: BTreeMap<String, Session>,
    /// By session id.
    polls: BTreeMap<String, Poll>,
    registering: BTreeMap<String, u64>,
    regs: BTreeMap<u64, Reg>,
    queue: VecDeque<(String, Option<String>)>,
    drops: u64,
    flushing: usize,
    again: bool,
    flush_at: Option<Instant>,
    beat_at: Option<Instant>,
    beat_every: u64,
    closing: bool,
    close: Option<Closing>,
    warnings: Vec<String>,
    app: String,
    seq: u64,
    dropped: bool,
}

struct Shared {
    core: Mutex<Core>,
    wake: Condvar,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, Core> {
        self.core
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

/// The station's handle on its link. Dropping it lets the link's threads go.
pub struct ProxyLink {
    shared: Arc<Shared>,
}

impl ProxyLink {
    /// None for `off`; else the link, already solo where the opening says
    /// so, and the opening's cause for the caller to warn of.
    pub fn start(proxy: &str, app: String) -> Option<(ProxyLink, Option<String>)> {
        let token = read_token();
        let env = std::env::var("VOXGIG_STATION_URL").ok();
        let open = opening(proxy, env.as_deref(), token.is_some());
        if "off" == jstr(&open, "link") {
            return None;
        }
        let url = jstr(&open, "url");
        let mut core = Core {
            mode: if "require" == proxy {
                "require"
            } else {
                "auto"
            }
            .to_string(),
            base: crate::attach::http_base(&url),
            url,
            token,
            state: State::Probing,
            cause: String::new(),
            probe: 0,
            ever: false,
            next_probe: Instant::now(),
            backoff: BACKOFF_MIN,
            known: BTreeMap::new(),
            sessions: BTreeMap::new(),
            polls: BTreeMap::new(),
            registering: BTreeMap::new(),
            regs: BTreeMap::new(),
            queue: VecDeque::new(),
            drops: 0,
            flushing: 0,
            again: false,
            flush_at: None,
            beat_at: None,
            beat_every: 0,
            closing: false,
            close: None,
            warnings: Vec::new(),
            app,
            seq: 0,
            dropped: false,
        };
        let opened = "solo" == jstr(&open, "link");
        let cause = if opened {
            let cause = jstr(&open, "cause");
            solo(&mut core, &cause);
            // The opening's own warning is the caller's to emit.
            core.warnings.clear();
            Some(cause)
        } else {
            None
        };
        let shared = Arc::new(Shared {
            core: Mutex::new(core),
            wake: Condvar::new(),
        });
        if !opened {
            start_probe(&mut shared.lock(), &shared);
        }
        let worker = shared.clone();
        let _ = thread::Builder::new()
            .name("station-timers".to_string())
            .spawn(move || timers(&worker));
        Some((ProxyLink { shared }, cause))
    }

    /// The state `route` reads; a probe that outlived its wait counts as
    /// failed once settled. A lost proxy is probed again first, with backoff.
    pub fn link_state(&self, settled: bool) -> String {
        let mut core = self.shared.lock();
        maybe_reprobe(&mut core, &self.shared);
        match core.state {
            State::Closed => "solo",
            State::Probing if settled => "solo",
            state => state.name(),
        }
        .to_string()
    }

    pub fn is_attached(&self) -> bool {
        "attached" == self.link_state(false)
    }

    /// Attached within the wait? A probe that already failed answers at once.
    pub fn attached(&self, wait: u64) -> bool {
        let until = Instant::now() + Duration::from_millis(wait);
        let mut core = self.shared.lock();
        maybe_reprobe(&mut core, &self.shared);
        loop {
            match core.state {
                State::Attached => return true,
                State::Probing => {}
                _ => return false,
            }
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return false;
            }
            core = self
                .shared
                .wake
                .wait_timeout(core, left)
                .unwrap_or_else(|p| p.into_inner())
                .0;
        }
    }

    pub fn bind(&self, reference: &str, descriptor: &Json, instance: &str) {
        let descriptor = canonical_serialize(descriptor);
        let mut core = self.shared.lock();
        core.known.insert(
            reference.to_string(),
            Known {
                descriptor,
                instance: instance.to_string(),
            },
        );
        if State::Attached == core.state {
            ensure_registering(&mut core, &self.shared, reference);
        }
    }

    pub fn session(&self, reference: &str, wait: u64) -> Option<Session> {
        await_session(self.shared.lock(), &self.shared, reference, wait)
    }

    /// A fresh session and grant (design station.md 3.4: a grant renews only
    /// by re-registering).
    pub fn renew(&self, reference: &str) -> Option<Session> {
        let mut core = self.shared.lock();
        drop_session(&mut core, &self.shared, reference);
        await_session(core, &self.shared, reference, crate::attach::ATTACH_WAIT)
    }

    pub fn ageing(session: &Session) -> bool {
        match session.binding.grant_ttl_seconds {
            Some(ttl) if 0.0 < ttl => {
                session.at.elapsed().as_millis() as f64 > ttl * 1000.0 * 2.0 / 3.0
            }
            _ => false,
        }
    }

    /// Lost after attaching (station.md 14): solo now, and probe again with
    /// backoff.
    pub fn lose(&self, cause: &str) {
        let mut core = self.shared.lock();
        lose_link(&mut core, cause);
        self.shared.wake.notify_all();
    }

    pub fn queue_event(&self, line: String, reference: Option<String>) {
        let mut core = self.shared.lock();
        queue(&mut core, line, reference);
        self.shared.wake.notify_all();
    }

    /// The causes the link fell solo for since the last ask, for the
    /// station to warn of on its own thread.
    pub fn take_warnings(&self) -> Vec<String> {
        std::mem::take(&mut self.shared.lock().warnings)
    }

    pub fn status(&self) -> Json {
        status_of(&self.shared.lock())
    }

    pub fn cause(&self) -> String {
        self.shared.lock().cause.clone()
    }

    /// Flushes, then ends every session, within its bound; the final status.
    pub fn close(&self) -> Json {
        let until = Instant::now() + Duration::from_millis(CLOSE_WAIT);
        let mut core = self.shared.lock();
        let was = core.state;
        core.closing = true;
        stop_timers(&mut core);
        unfollow_all(&mut core);
        if State::Attached == was {
            core.close = Some(Closing {
                phase: Phase::Flush,
                pending: 0,
            });
            flush(&mut core, &self.shared);
            check_close(&mut core, &self.shared);
            while !matches!(
                &core.close,
                Some(Closing {
                    phase: Phase::Done,
                    ..
                })
            ) {
                let left = until.saturating_duration_since(Instant::now());
                if left.is_zero() {
                    break;
                }
                core = self
                    .shared
                    .wake
                    .wait_timeout(core, left)
                    .unwrap_or_else(|p| p.into_inner())
                    .0;
            }
            core.close = None;
        }
        core.state = State::Closed;
        core.sessions.clear();
        self.shared.wake.notify_all();
        status_of(&core)
    }

    /// One operation through POST /v1/forward, on the caller's thread.
    pub fn forward(
        &self,
        session: &Session,
        corr: Option<&str>,
        envelope: &Json,
        grant: Option<&str>,
        redact: &[String],
        credential: Option<&str>,
    ) -> Forwarded {
        let endpoint = {
            let core = self.shared.lock();
            match (&core.base, &core.token) {
                (Some(base), Some(token)) if State::Closed != core.state => {
                    Some((base.clone(), token.clone()))
                }
                _ => None,
            }
        };
        let (base, token) = match endpoint {
            Some(endpoint) => endpoint,
            None => {
                return Forwarded::Lost {
                    delivered: false,
                    message: "the link is closed".to_string(),
                }
            }
        };
        let headers = wire_headers(
            &token,
            "/v1/forward",
            crate::attach::forward_headers(
                &session.id,
                &session.instance,
                corr,
                grant,
                redact,
                credential,
            ),
        );
        let body = canonical_serialize(envelope);
        let sent = exchange(
            &base,
            "POST",
            "/v1/forward",
            &headers,
            Some(body.as_bytes()),
            FORWARD_TIMEOUT,
            true,
        );
        forwarded(sent)
    }
}

impl Drop for ProxyLink {
    fn drop(&mut self) {
        let mut core = self.shared.lock();
        core.dropped = true;
        stop_timers(&mut core);
        unfollow_all(&mut core);
        self.shared.wake.notify_all();
    }
}

fn forwarded(sent: Exchanged) -> Forwarded {
    match sent {
        Exchanged::Answer { status, raw, body } => {
            let answer = answer_of(&raw, &body);
            if let Some(response) = jget(&answer, "response") {
                let headers = match jget(response, "headers") {
                    Some(Json::List(pairs)) => pairs
                        .iter()
                        .filter_map(|pair| match pair {
                            Json::List(two) if 2 == two.len() => match (&two[0], &two[1]) {
                                (Json::Str(name), Json::Str(value)) => {
                                    Some((name.clone(), value.clone()))
                                }
                                _ => None,
                            },
                            _ => None,
                        })
                        .collect(),
                    _ => Vec::new(),
                };
                return Forwarded::Response {
                    status: match jget(response, "status") {
                        Some(Json::Num(num)) => *num as i64,
                        _ => 0,
                    },
                    headers,
                    empty: matches!(jget(response, "empty"), Some(Json::Bool(true))),
                    body,
                };
            }
            if let Some(Json::Str(code)) = jget(&answer, "refused") {
                return Forwarded::Refused {
                    code: code.clone(),
                    message: jstr(&answer, "message"),
                };
            }
            Forwarded::Lost {
                delivered: true,
                message: format!("proxy answered {} without an upstream status", status),
            }
        }
        Exchanged::Failed(why) => Forwarded::Failed(why),
        Exchanged::Error { reason, delivered } => Forwarded::Lost {
            delivered,
            message: describe(&reason),
        },
    }
}

fn spawn(shared: &Arc<Shared>, work: impl FnOnce(&Arc<Shared>) + Send + 'static) {
    let shared = shared.clone();
    let _ = thread::Builder::new()
        .name("station-link".to_string())
        .spawn(move || work(&shared));
}

// The flush and heartbeat timers, until the station closes or lets go.
fn timers(shared: &Arc<Shared>) {
    let mut core = shared.lock();
    loop {
        if core.dropped || State::Closed == core.state {
            return;
        }
        let now = Instant::now();
        if core.flush_at.is_some_and(|at| at <= now) {
            core.flush_at = None;
            flush(&mut core, shared);
            continue;
        }
        if core.beat_at.is_some_and(|at| at <= now) {
            beat(&mut core, shared);
            continue;
        }
        let next = [core.flush_at, core.beat_at].into_iter().flatten().min();
        core = match next {
            Some(at) => {
                shared
                    .wake
                    .wait_timeout(core, at - now)
                    .unwrap_or_else(|p| p.into_inner())
                    .0
            }
            None => shared.wake.wait(core).unwrap_or_else(|p| p.into_inner()),
        };
    }
}

// --- sessions ---

fn await_session(
    mut core: MutexGuard<'_, Core>,
    shared: &Arc<Shared>,
    reference: &str,
    wait: u64,
) -> Option<Session> {
    if let Some(session) = core.sessions.get(reference) {
        return Some(session.clone());
    }
    ensure_registering(&mut core, shared, reference);
    let tag = *core.registering.get(reference)?;
    let until = Instant::now() + Duration::from_millis(wait);
    loop {
        if let Some(session) = core.sessions.get(reference) {
            return Some(session.clone());
        }
        if core.registering.get(reference) != Some(&tag) {
            return None;
        }
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return None;
        }
        core = shared
            .wake
            .wait_timeout(core, left)
            .unwrap_or_else(|p| p.into_inner())
            .0;
    }
}

// An instance bound before the probe answers registers when it does.
fn ensure_registering(core: &mut Core, shared: &Arc<Shared>, reference: &str) {
    if core.registering.contains_key(reference) || !core.known.contains_key(reference) {
        return;
    }
    match core.state {
        State::Attached => register(core, shared, reference, None),
        State::Probing => {
            core.seq += 1;
            let tag = core.seq;
            core.regs.insert(
                tag,
                Reg {
                    reference: reference.to_string(),
                    started: false,
                },
            );
            core.registering.insert(reference.to_string(), tag);
        }
        _ => {}
    }
}

fn register(core: &mut Core, shared: &Arc<Shared>, reference: &str, tag: Option<u64>) {
    let tag = tag.unwrap_or_else(|| {
        core.seq += 1;
        core.seq
    });
    let known = match core.known.get(reference) {
        Some(known) => known,
        None => return,
    };
    let body = canonical_serialize(&jobj(vec![
        ("descriptor", parse_json(&known.descriptor).unwrap_or(Json::Null)),
        (
            "process",
            jobj(vec![
                ("pid", Json::Num(f64::from(std::process::id()))),
                ("lang", jtext("rust")),
                ("app", jtext(core.app.clone())),
            ]),
        ),
        ("instance", jtext(known.instance.clone())),
    ]));
    let instance = known.instance.clone();
    let reference = reference.to_string();
    core.regs.insert(
        tag,
        Reg {
            reference: reference.clone(),
            started: true,
        },
    );
    core.registering.insert(reference.clone(), tag);
    let (base, token) = (core.base.clone(), core.token.clone().unwrap_or_default());
    spawn(shared, move |shared| {
        let result = registration(base.as_ref(), &token, &reference, &instance, body);
        let mut core = shared.lock();
        registered(&mut core, shared, tag, result);
        shared.wake.notify_all();
    });
}

fn registration(
    base: Option<&Base>,
    token: &str,
    reference: &str,
    instance: &str,
    body: String,
) -> Result<Session, String> {
    let base = base.ok_or_else(|| "lost: not an http(s) URL".to_string())?;
    let mut headers = BTreeMap::new();
    headers.insert("content-type".to_string(), "application/json".to_string());
    let headers = wire_headers(token, "/v1/register", headers);
    match exchange(
        base,
        "POST",
        "/v1/register",
        &headers,
        Some(body.as_bytes()),
        CALL_TIMEOUT,
        false,
    ) {
        Exchanged::Answer { status, body, .. } => {
            let text = lossy_text(&body);
            let answer = parse_json(&text).ok();
            match answer.as_ref().and_then(|answer| jget(answer, "session")) {
                Some(Json::Str(id)) if 200 == status => Ok(Session {
                    id: id.clone(),
                    reference: reference.to_string(),
                    instance: instance.to_string(),
                    binding: SessionBinding::of(answer.as_ref().and_then(|answer| {
                        match jget(answer, "binding") {
                            Some(binding @ Json::Map(_)) => Some(binding),
                            _ => None,
                        }
                    })),
                    at: Instant::now(),
                }),
                _ => {
                    let code = wire_error(&text)
                        .map(|(code, _)| code)
                        .unwrap_or_else(|| format!("status {}", status));
                    Err(format!("register refused: {}", code))
                }
            }
        }
        Exchanged::Error { reason, .. } => Err(format!("lost: {}", describe(&reason))),
        Exchanged::Failed(why) => Err(format!("lost: {}", why)),
    }
}

fn registered(core: &mut Core, shared: &Arc<Shared>, tag: u64, result: Result<Session, String>) {
    let reg = core.regs.remove(&tag);
    let current = reg
        .as_ref()
        .is_some_and(|reg| core.registering.get(&reg.reference) == Some(&tag));
    if current {
        if let Some(reg) = &reg {
            core.registering.remove(&reg.reference);
        }
    }
    match result {
        Ok(session) if current && State::Attached == core.state && !core.closing => {
            let reference = session.reference.clone();
            core.sessions.insert(reference.clone(), session);
            start_beat(core);
            schedule_flush(core);
            follow(core, shared, &reference);
        }
        Ok(session) if State::Attached == core.state && core.closing => {
            let own = take_own(core, &session.reference);
            end_session(core, shared, &session.id, true, own);
        }
        Ok(session) => end_session(core, shared, &session.id, true, Vec::new()),
        Err(cause) => {
            if current {
                lose_link(core, &cause);
            }
        }
    }
    check_close(core, shared);
}

fn drop_session(core: &mut Core, shared: &Arc<Shared>, reference: &str) {
    if let Some(old) = core.sessions.remove(reference) {
        unfollow(core, &old.id);
        end_session(core, shared, &old.id, false, Vec::new());
    }
}

// Held open while the session lives: a version that moves registers the
// instance again, and a poll that fails waits for the next heartbeat.
fn follow(core: &mut Core, shared: &Arc<Shared>, reference: &str) {
    if core.closing || core.dropped || State::Attached != core.state {
        return;
    }
    let (id, instance, version) = match core.sessions.get(reference) {
        Some(s) if !core.polls.contains_key(&s.id) => match s.binding.version {
            Some(version) => (s.id.clone(), s.instance.clone(), version),
            None => return,
        },
        _ => return,
    };
    let poll = Poll::default();
    core.polls.insert(id.clone(), poll.clone());
    let path = format!(
        "/v1/policy/{}?version={}",
        crate::secrets::encode_query_value(&instance),
        js_string(&Json::Num(version))
    );
    let token = core.token.clone().unwrap_or_default();
    let headers = wire_headers(&token, &path, BTreeMap::new());
    let base = core.base.clone();
    let reference = reference.to_string();
    spawn(shared, move |shared| {
        let answered = base.and_then(|base| policy_version(polled(&base, &path, &headers, &poll)));
        let mut core = shared.lock();
        if matches!(core.polls.get(&id), Some(held) if Arc::ptr_eq(held, &poll)) {
            core.polls.remove(&id);
        }
        let current = core.sessions.get(&reference).is_some_and(|s| s.id == id);
        match answered {
            Some(answered) if current && !core.closing => {
                if answered != version {
                    drop_session(&mut core, shared, &reference);
                    ensure_registering(&mut core, shared, &reference);
                } else {
                    follow(&mut core, shared, &reference);
                }
            }
            _ => {}
        }
        shared.wake.notify_all();
    });
}

fn policy_version(sent: Exchanged) -> Option<f64> {
    let body = match sent {
        Exchanged::Answer {
            status: 200, body, ..
        } => body,
        _ => return None,
    };
    match jget(&parse_json(&lossy_text(&body)).ok()?, "version") {
        Some(Json::Num(version)) => Some(*version),
        _ => None,
    }
}

fn unfollow(core: &mut Core, id: &str) {
    if let Some(poll) = core.polls.remove(id) {
        stop(&poll);
    }
}

fn unfollow_all(core: &mut Core) {
    for (_, poll) in std::mem::take(&mut core.polls) {
        stop(&poll);
    }
}

// What waited for the session goes under it before it ends.
fn end_session(core: &mut Core, shared: &Arc<Shared>, id: &str, closing: bool, own: Vec<String>) {
    let counted = closing && core.close.is_some();
    if counted {
        if let Some(close) = core.close.as_mut() {
            close.pending += 1;
        }
    }
    let (base, token) = (core.base.clone(), core.token.clone().unwrap_or_default());
    let count = own.len() as u64;
    let events = (!own.is_empty()).then(|| events_request(&token, id, &own));
    let session = id.to_string();
    let mut headers = BTreeMap::new();
    headers.insert("station-session".to_string(), id.to_string());
    let headers = wire_headers(&token, "/v1/session", headers);
    spawn(shared, move |shared| {
        if let Some(base) = base {
            if let Some((events, body)) = events {
                let status = match exchange(
                    &base,
                    "POST",
                    "/v1/events",
                    &events,
                    Some(body.as_bytes()),
                    CALL_TIMEOUT,
                    false,
                ) {
                    Exchanged::Answer { status, .. } => status,
                    _ => 0,
                };
                posted(&mut shared.lock(), shared, &session, count, status);
            }
            exchange(
                &base,
                "DELETE",
                "/v1/session",
                &headers,
                None,
                CLOSE_WAIT,
                false,
            );
        }
        let mut core = shared.lock();
        if counted {
            if let Some(close) = core.close.as_mut() {
                close.pending = close.pending.saturating_sub(1);
            }
        }
        check_close(&mut core, shared);
        shared.wake.notify_all();
    });
}

// --- the probe and the link's state ---

fn start_probe(core: &mut Core, shared: &Arc<Shared>) {
    core.seq += 1;
    let tag = core.seq;
    core.state = State::Probing;
    core.probe = tag;
    let (base, token) = (core.base.clone(), core.token.clone().unwrap_or_default());
    spawn(shared, move |shared| {
        // Nothing the far end sends may raise here: nobody awaits it under auto.
        let result = catch_unwind(AssertUnwindSafe(|| probe(base.as_ref(), &token)))
            .unwrap_or_else(|_| jobj(vec![("link", jtext("solo")), ("cause", jtext("not found"))]));
        let mut core = shared.lock();
        probed(&mut core, shared, tag, &result);
        shared.wake.notify_all();
    });
}

fn probe(base: Option<&Base>, token: &str) -> Json {
    let nonce = new_nonce();
    let base = match base {
        Some(base) => base,
        None => return verdict(token, &nonce, None),
    };
    let (path, headers) = probe_request(token, &nonce);
    match exchange(base, "GET", &path, &headers, None, PROBE_TIMEOUT, false) {
        Exchanged::Answer { status, raw, body } => verdict(
            token,
            &nonce,
            Some(&Health {
                status,
                proof: raw_header(&raw, "station-proof"),
                body: lossy_text(&body),
            }),
        ),
        Exchanged::Error { reason, delivered } => {
            let none = jstr(&verdict(token, &nonce, None), "cause");
            let cause = if delivered {
                format!("{}: {}", none, describe(&reason))
            } else {
                none
            };
            jobj(vec![("link", jtext("solo")), ("cause", jtext(cause))])
        }
        Exchanged::Failed(why) => jobj(vec![
            ("link", jtext("solo")),
            ("cause", jtext(format!("not found: {}", why))),
        ]),
    }
}

fn probed(core: &mut Core, shared: &Arc<Shared>, tag: u64, result: &Json) {
    if core.probe != tag {
        return;
    }
    core.probe = 0;
    if "attached" == jstr(result, "link") {
        if State::Closed != core.state && !core.closing {
            attach(core, shared);
        }
    } else if let Some(Json::Str(cause)) = jget(result, "cause") {
        failed(core, cause);
    }
}

fn attach(core: &mut Core, shared: &Arc<Shared>) {
    core.state = State::Attached;
    core.cause = String::new();
    core.ever = true;
    core.backoff = BACKOFF_MIN;
    let references: Vec<String> = core.known.keys().cloned().collect();
    for reference in references {
        match core.registering.get(&reference).copied() {
            None => register(core, shared, &reference, None),
            Some(tag) => {
                if core.regs.get(&tag).is_some_and(|reg| !reg.started) {
                    register(core, shared, &reference, Some(tag));
                }
            }
        }
    }
    start_beat(core);
    schedule_flush(core);
}

// Registrations waiting on the probe answer with no session.
fn failed(core: &mut Core, cause: &str) {
    if State::Closed != core.state {
        solo(core, cause);
    }
    let waiting: Vec<u64> = core
        .regs
        .iter()
        .filter(|(_, reg)| !reg.started)
        .map(|(tag, _)| *tag)
        .collect();
    for tag in waiting {
        core.regs.remove(&tag);
        core.registering.retain(|_, held| *held != tag);
    }
}

fn lose_link(core: &mut Core, cause: &str) {
    if State::Attached == core.state {
        unfollow_all(core);
        core.sessions.clear();
        core.registering.clear();
        solo(core, cause);
    }
}

fn solo(core: &mut Core, cause: &str) {
    stop_timers(core);
    core.state = State::Solo;
    core.cause = cause.to_string();
    if reprobes(&core.mode, core.ever) {
        core.next_probe = Instant::now() + Duration::from_millis(core.backoff);
        core.backoff = next_backoff(core.backoff);
    }
    core.warnings.push(cause.to_string());
}

fn maybe_reprobe(core: &mut Core, shared: &Arc<Shared>) {
    if State::Solo != core.state || core.base.is_none() || !reprobes(&core.mode, core.ever) {
        return;
    }
    if Instant::now() < core.next_probe {
        return;
    }
    // A proxy started since the last probe may have written the token, or a
    // new one.
    match read_token() {
        None => {
            core.token = None;
            failed(core, "not found");
        }
        Some(token) => {
            core.token = Some(token);
            start_probe(core, shared);
        }
    }
}

// --- events ---

fn queue(core: &mut Core, line: String, reference: Option<String>) {
    if State::Closed == core.state
        || (State::Solo == core.state && !reprobes(&core.mode, core.ever))
    {
        return;
    }
    core.queue.push_back((line, reference));
    while core.queue.len() > QUEUE_MAX {
        core.queue.pop_front();
        core.drops += 1;
    }
    schedule_flush(core);
}

fn schedule_flush(core: &mut Core) {
    if core.closing
        || core.flush_at.is_some()
        || State::Attached != core.state
        || core.queue.is_empty()
    {
        return;
    }
    core.flush_at = Some(Instant::now() + Duration::from_millis(FLUSH_DELAY));
}

// What was queued behind a batch in flight goes once that batch settles.
fn flush(core: &mut Core, shared: &Arc<Shared>) {
    if 0 < core.flushing {
        core.again = true;
    } else {
        send_queued(core, shared);
    }
}

fn send_queued(core: &mut Core, shared: &Arc<Shared>) {
    if State::Attached != core.state || core.sessions.is_empty() {
        return;
    }
    let any = core
        .sessions
        .values()
        .next()
        .map(|s| s.id.clone())
        .unwrap_or_default();
    let mut batches: Vec<(String, Vec<String>)> = Vec::new();
    let mut keep = VecDeque::new();
    for (line, reference) in core.queue.drain(..) {
        let id = match &reference {
            None => Some(any.clone()),
            Some(reference) => match core.sessions.get(reference) {
                Some(session) => Some(session.id.clone()),
                None if core.known.contains_key(reference) => None,
                None => Some(any.clone()),
            },
        };
        match id {
            None => keep.push_back((line, reference)),
            Some(id) => match batches.iter_mut().find(|(have, _)| *have == id) {
                Some((_, lines)) => lines.push(line),
                None => batches.push((id, vec![line])),
            },
        }
    }
    core.queue = keep;
    core.flushing += batches.len();
    for (id, lines) in batches {
        post(core, shared, id, lines, false);
    }
}

fn events_request(token: &str, id: &str, lines: &[String]) -> (BTreeMap<String, String>, String) {
    let mut headers = BTreeMap::new();
    headers.insert("station-session".to_string(), id.to_string());
    headers.insert(
        "content-type".to_string(),
        "application/x-ndjson".to_string(),
    );
    let body = if lines.is_empty() {
        String::new()
    } else {
        lines.join("\n") + "\n"
    };
    (wire_headers(token, "/v1/events", headers), body)
}

// The events that waited for this instance's session, which a close ends at once.
fn take_own(core: &mut Core, reference: &str) -> Vec<String> {
    let (own, keep): (VecDeque<_>, VecDeque<_>) = core
        .queue
        .drain(..)
        .partition(|(_, of)| of.as_deref() == Some(reference));
    core.queue = keep;
    own.into_iter().map(|(line, _)| line).collect()
}

fn post(core: &Core, shared: &Arc<Shared>, id: String, lines: Vec<String>, beat: bool) {
    let (base, token) = (core.base.clone(), core.token.clone().unwrap_or_default());
    let count = lines.len() as u64;
    let (headers, body) = events_request(&token, &id, &lines);
    spawn(shared, move |shared| {
        let status = match base.map(|base| {
            exchange(
                &base,
                "POST",
                "/v1/events",
                &headers,
                Some(body.as_bytes()),
                CALL_TIMEOUT,
                false,
            )
        }) {
            Some(Exchanged::Answer { status, .. }) => status,
            _ => 0,
        };
        let mut core = shared.lock();
        posted(&mut core, shared, &id, if beat { 0 } else { count }, status);
        if !beat {
            core.flushing = core.flushing.saturating_sub(1);
            if 0 == core.flushing && core.again {
                core.again = false;
                flush(&mut core, shared);
            }
            check_close(&mut core, shared);
        }
        shared.wake.notify_all();
    });
}

// A 404 to a batch means the proxy has dropped that session.
fn posted(core: &mut Core, shared: &Arc<Shared>, id: &str, count: u64, status: i64) {
    if 200 != status {
        core.drops += count;
    }
    if 404 == status {
        let gone: Vec<String> = core
            .sessions
            .iter()
            .filter(|(_, session)| session.id == id)
            .map(|(reference, _)| reference.clone())
            .collect();
        for reference in gone {
            if let Some(old) = core.sessions.remove(&reference) {
                unfollow(core, &old.id);
            }
            ensure_registering(core, shared, &reference);
        }
    }
}

fn beat(core: &mut Core, shared: &Arc<Shared>) {
    if State::Attached != core.state || core.closing {
        core.beat_at = None;
        return;
    }
    core.beat_at = Some(Instant::now() + Duration::from_millis(core.beat_every));
    let references: Vec<String> = core.sessions.keys().cloned().collect();
    for reference in references {
        follow(core, shared, &reference);
    }
    flush(core, shared);
    let ids: Vec<String> = core
        .sessions
        .values()
        .map(|session| session.id.clone())
        .collect();
    for id in ids {
        post(core, shared, id, Vec::new(), true);
    }
}

// Every third of the shortest session TTL, so none lapses while idle.
fn start_beat(core: &mut Core) {
    let every = core.sessions.values().fold(60_000u64, |every, session| {
        match session.binding.ttl_seconds {
            Some(ttl) if 0.0 < ttl => every.min(1u64.max((ttl * 1000.0 / 3.0) as u64)),
            _ => every,
        }
    });
    if State::Attached != core.state || (core.beat_at.is_some() && every >= core.beat_every) {
        return;
    }
    core.beat_every = every;
    core.beat_at = Some(Instant::now() + Duration::from_millis(every));
}

fn stop_timers(core: &mut Core) {
    core.flush_at = None;
    core.beat_at = None;
}

// --- close ---

// A registration still in flight ends its own session.
fn check_close(core: &mut Core, shared: &Arc<Shared>) {
    if matches!(
        &core.close,
        Some(Closing {
            phase: Phase::Flush,
            ..
        })
    ) && 0 == core.flushing
        && !core.again
    {
        let ids: Vec<String> = core
            .sessions
            .values()
            .map(|session| session.id.clone())
            .collect();
        for id in ids {
            end_session(core, shared, &id, true, Vec::new());
        }
        core.sessions.clear();
        if let Some(close) = core.close.as_mut() {
            close.phase = Phase::End;
        }
    }
    if let Some(close) = core.close.as_mut() {
        if Phase::End == close.phase && 0 == close.pending && core.regs.is_empty() {
            close.phase = Phase::Done;
        }
    }
}

fn status_of(core: &Core) -> Json {
    let sessions = core
        .sessions
        .values()
        .map(|session| {
            jobj(vec![
                ("instance", jtext(session.reference.clone())),
                (
                    "state",
                    session.binding.state.clone().map_or(Json::Null, jtext),
                ),
                (
                    "resolve",
                    jtext(
                        session
                            .binding
                            .resolve
                            .clone()
                            .unwrap_or_else(|| "library".to_string()),
                    ),
                ),
            ])
        })
        .collect();
    let mut out = vec![
        ("url", jtext(core.url.clone())),
        ("state", jtext(core.state.name())),
        ("sessions", Json::List(sessions)),
        (
            "events",
            jobj(vec![
                ("queued", Json::Num(core.queue.len() as f64)),
                ("dropped", Json::Num(core.drops as f64)),
            ]),
        ),
    ];
    if !core.cause.is_empty() {
        out.push(("cause", jtext(core.cause.clone())));
    }
    jobj(out)
}

// --- one exchange: HTTP/1.1 over a connection of its own ---

#[derive(Debug)]
pub enum Reason {
    Timeout,
    NotFound,
    Reset,
    CutShort,
    BadAnswer,
    Https,
    Os(String),
}

/// As node describes a failed request.
pub fn describe(reason: &Reason) -> String {
    match reason {
        Reason::Timeout => "timed out".to_string(),
        Reason::NotFound => "ENOTFOUND".to_string(),
        Reason::Reset => "ECONNRESET".to_string(),
        Reason::CutShort => "answer cut short".to_string(),
        Reason::BadAnswer => "not an HTTP answer".to_string(),
        Reason::Https => "rust attaches over http only".to_string(),
        Reason::Os(code) => code.clone(),
    }
}

// Refused before a byte left the process, so a direct send cannot repeat it.
fn undelivered(reason: &Reason) -> bool {
    match reason {
        Reason::NotFound => true,
        Reason::Os(code) => matches!(
            code.as_str(),
            "ECONNREFUSED" | "EHOSTUNREACH" | "ENETUNREACH" | "EADDRNOTAVAIL"
        ),
        _ => false,
    }
}

fn reason_of(err: &std::io::Error) -> Reason {
    match err.kind() {
        ErrorKind::TimedOut | ErrorKind::WouldBlock => Reason::Timeout,
        ErrorKind::ConnectionRefused => Reason::Os("ECONNREFUSED".to_string()),
        ErrorKind::ConnectionReset => Reason::Reset,
        ErrorKind::ConnectionAborted => Reason::Os("ECONNABORTED".to_string()),
        ErrorKind::BrokenPipe => Reason::Os("EPIPE".to_string()),
        ErrorKind::AddrNotAvailable => Reason::Os("EADDRNOTAVAIL".to_string()),
        ErrorKind::HostUnreachable => Reason::Os("EHOSTUNREACH".to_string()),
        ErrorKind::NetworkUnreachable => Reason::Os("ENETUNREACH".to_string()),
        ErrorKind::UnexpectedEof => Reason::CutShort,
        _ => Reason::Os(err.to_string()),
    }
}

/// An answer, an error and whether the request may have left, or a relayed
/// answer that failed as it arrived.
pub enum Exchanged {
    Answer {
        status: i64,
        raw: Vec<(String, String)>,
        body: Vec<u8>,
    },
    Error {
        reason: Reason,
        delivered: bool,
    },
    Failed(String),
}

/// The deadline runs to the answer's last byte, except a relayed answer's,
/// which it covers to the end of its headers.
pub fn exchange(
    base: &Base,
    method: &str,
    path: &str,
    headers: &BTreeMap<String, String>,
    body: Option<&[u8]>,
    deadline: u64,
    relayed: bool,
) -> Exchanged {
    let until = Instant::now() + Duration::from_millis(deadline);
    let sock = match dial(base, until) {
        Ok(sock) => sock,
        Err(failed) => return failed,
    };
    let request = request_bytes(base, method, path, headers, body);
    converse(sock, &request, method, until, relayed)
}

// The long-poll, whose socket a stop may shut while it is held.
fn polled(base: &Base, path: &str, headers: &BTreeMap<String, String>, poll: &Poll) -> Exchanged {
    let until = Instant::now() + Duration::from_millis(POLL_TIMEOUT);
    let sock = match dial(base, until) {
        Ok(sock) => sock,
        Err(failed) => return failed,
    };
    {
        let mut hold = held(poll);
        if hold.stopped {
            return Exchanged::Failed("stopped".to_string());
        }
        hold.sock = sock.try_clone().ok();
    }
    let request = request_bytes(base, "GET", path, headers, None);
    let sent = converse(sock, &request, "GET", until, false);
    held(poll).sock = None;
    sent
}

fn dial(base: &Base, until: Instant) -> Result<TcpStream, Exchanged> {
    if "https" == base.scheme {
        return Err(Exchanged::Error {
            reason: Reason::Https,
            delivered: true,
        });
    }
    connect(base, until).map_err(|reason| {
        let delivered = !undelivered(&reason);
        Exchanged::Error { reason, delivered }
    })
}

fn converse(
    mut sock: TcpStream,
    request: &[u8],
    method: &str,
    until: Instant,
    relayed: bool,
) -> Exchanged {
    if let Err(reason) = send_all(&mut sock, request, until) {
        return Exchanged::Error {
            reason,
            delivered: true,
        };
    }
    read_answer(&mut sock, method, until, relayed)
}

fn left_of(until: Instant) -> Result<Duration, Reason> {
    let left = until.saturating_duration_since(Instant::now());
    if left.is_zero() {
        Err(Reason::Timeout)
    } else {
        Ok(left)
    }
}

pub type Lookup = fn(&str, u16) -> std::io::Result<Vec<SocketAddr>>;

pub fn system_lookup(host: &str, port: u16) -> std::io::Result<Vec<SocketAddr>> {
    (host, port).to_socket_addrs().map(|found| found.collect())
}

/// The system resolver takes no deadline, so a name is looked up on a
/// thread of its own, waited for only as long as the time left.
pub fn resolve(
    host: &str,
    port: u16,
    until: Instant,
    lookup: Lookup,
) -> Result<Vec<SocketAddr>, Reason> {
    if let Ok(ip) = host.parse::<IpAddr>() {
        return Ok(vec![SocketAddr::new(ip, port)]);
    }
    let (tx, rx) = mpsc::channel();
    let name = host.to_string();
    let looking = thread::Builder::new()
        .name("station-resolve".to_string())
        .spawn(move || {
            let _ = tx.send(lookup(&name, port));
        });
    if looking.is_err() {
        return Err(Reason::NotFound);
    }
    match rx.recv_timeout(left_of(until)?) {
        Ok(Ok(addrs)) => Ok(addrs),
        Err(RecvTimeoutError::Timeout) => Err(Reason::Timeout),
        _ => Err(Reason::NotFound),
    }
}

fn connect(base: &Base, until: Instant) -> Result<TcpStream, Reason> {
    let addrs = resolve(&base.host, base.port, until, system_lookup)?;
    let mut last = Reason::NotFound;
    for addr in addrs {
        match TcpStream::connect_timeout(&addr, left_of(until)?) {
            Ok(sock) => {
                let _ = sock.set_nodelay(true);
                return Ok(sock);
            }
            Err(err) => last = reason_of(&err),
        }
    }
    Err(last)
}

fn request_bytes(
    base: &Base,
    method: &str,
    path: &str,
    headers: &BTreeMap<String, String>,
    body: Option<&[u8]>,
) -> Vec<u8> {
    let prefix = base.path.trim_end_matches('/');
    let mut host = if base.host.contains(':') {
        format!("[{}]", base.host)
    } else {
        base.host.clone()
    };
    if 80 != base.port {
        host = format!("{}:{}", host, base.port);
    }
    let mut head = format!(
        "{} {}{} HTTP/1.1\r\nhost: {}\r\nconnection: close\r\n",
        method, prefix, path, host
    );
    for (name, value) in headers {
        head.push_str(&format!("{}: {}\r\n", name, value));
    }
    if let Some(body) = body {
        head.push_str(&format!("content-length: {}\r\n", body.len()));
    }
    head.push_str("\r\n");
    let mut out = head.into_bytes();
    out.extend_from_slice(body.unwrap_or_default());
    out
}

fn send_all(sock: &mut TcpStream, mut bytes: &[u8], until: Instant) -> Result<(), Reason> {
    while !bytes.is_empty() {
        let _ = sock.set_write_timeout(Some(left_of(until)?));
        match sock.write(bytes) {
            Ok(0) => return Err(Reason::Reset),
            Ok(n) => bytes = &bytes[n..],
            Err(err) if ErrorKind::Interrupted == err.kind() => {}
            Err(err) => return Err(reason_of(&err)),
        }
    }
    Ok(())
}

fn read_answer(sock: &mut TcpStream, method: &str, until: Instant, relayed: bool) -> Exchanged {
    let mut got: Vec<u8> = Vec::new();
    let end = loop {
        if let Some(at) = find(&got, b"\r\n\r\n") {
            break at;
        }
        match recv(sock, Some(until)) {
            Ok(Some(more)) => got.extend_from_slice(&more),
            Ok(None) => {
                return Exchanged::Error {
                    reason: if got.is_empty() {
                        Reason::Reset
                    } else {
                        Reason::CutShort
                    },
                    delivered: true,
                }
            }
            Err(reason) => {
                return Exchanged::Error {
                    reason,
                    delivered: true,
                }
            }
        }
    };
    let (status, raw) = match parse_head(&got[..end]) {
        Some(head) => head,
        None => {
            return Exchanged::Error {
                reason: Reason::BadAnswer,
                delivered: true,
            }
        }
    };
    let rest = got[end + 4..].to_vec();
    // A relayed body is read past the deadline, as the canonical streams it.
    let relays = relayed && raw_header(&raw, "station-status").is_some();
    let body_until = if relays { None } else { Some(until) };
    match read_body(sock, method, status, &raw, rest, body_until) {
        Ok(body) => Exchanged::Answer { status, raw, body },
        Err(_) if relays => Exchanged::Failed("answer cut short".to_string()),
        Err(reason) => Exchanged::Error {
            reason,
            delivered: true,
        },
    }
}

fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len())
        .position(|window| window == needle)
}

fn parse_head(head: &[u8]) -> Option<(i64, Vec<(String, String)>)> {
    // Header bytes read as latin1, as javascript reads them.
    let text: String = head.iter().map(|byte| char::from(*byte)).collect();
    let mut lines = text.split("\r\n");
    let line = lines.next()?;
    let rest = line.strip_prefix("HTTP/1.")?;
    let code = rest
        .strip_prefix('0')
        .or_else(|| rest.strip_prefix('1'))?
        .strip_prefix(' ')?;
    if code.len() < 3 || !code[..3].bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let status = code[..3].parse::<i64>().ok()?;
    let ows = |part: &str| part.trim_matches(|c| ' ' == c || '\t' == c).to_string();
    let raw = lines
        .filter_map(|field| {
            field
                .split_once(':')
                .map(|(name, value)| (ows(name), ows(value)))
        })
        .collect();
    Some((status, raw))
}

fn read_body(
    sock: &mut TcpStream,
    method: &str,
    status: i64,
    raw: &[(String, String)],
    got: Vec<u8>,
    until: Option<Instant>,
) -> Result<Vec<u8>, Reason> {
    if "HEAD" == method || 204 == status || 304 == status || status < 200 {
        return Ok(Vec::new());
    }
    let chunked = raw_header(raw, "transfer-encoding")
        .is_some_and(|value| value.to_ascii_lowercase().contains("chunked"));
    if chunked {
        return read_chunked(sock, got, until);
    }
    if let Some(length) = raw_header(raw, "content-length") {
        let n = length
            .trim()
            .parse::<usize>()
            .map_err(|_| Reason::BadAnswer)?;
        let mut buf = fill(sock, got, n, until)?;
        buf.truncate(n);
        return Ok(buf);
    }
    read_to_close(sock, got, until)
}

// At least n bytes, and whatever came with them.
fn fill(
    sock: &mut TcpStream,
    mut got: Vec<u8>,
    n: usize,
    until: Option<Instant>,
) -> Result<Vec<u8>, Reason> {
    while got.len() < n {
        match recv(sock, until)? {
            Some(more) => got.extend_from_slice(&more),
            None => return Err(Reason::CutShort),
        }
    }
    Ok(got)
}

fn read_to_close(
    sock: &mut TcpStream,
    mut got: Vec<u8>,
    until: Option<Instant>,
) -> Result<Vec<u8>, Reason> {
    while let Some(more) = recv(sock, until)? {
        got.extend_from_slice(&more);
    }
    Ok(got)
}

fn read_chunked(
    sock: &mut TcpStream,
    mut got: Vec<u8>,
    until: Option<Instant>,
) -> Result<Vec<u8>, Reason> {
    let mut body = Vec::new();
    loop {
        let at = match find(&got, b"\r\n") {
            Some(at) => at,
            None => {
                match recv(sock, until)? {
                    Some(more) => got.extend_from_slice(&more),
                    None => return Err(Reason::CutShort),
                }
                continue;
            }
        };
        let line = String::from_utf8_lossy(&got[..at]).to_string();
        let size = line.split(';').next().unwrap_or("").trim().to_string();
        let n = usize::from_str_radix(&size, 16).map_err(|_| Reason::BadAnswer)?;
        if 0 == n {
            return Ok(body);
        }
        let rest = got[at + 2..].to_vec();
        let buf = fill(sock, rest, n + 2, until)?;
        body.extend_from_slice(&buf[..n]);
        got = buf[n + 2..].to_vec();
    }
}

// The next bytes, None at the far end's close.
fn recv(sock: &mut TcpStream, until: Option<Instant>) -> Result<Option<Vec<u8>>, Reason> {
    let mut buf = [0u8; 16384];
    loop {
        let wait = match until {
            Some(until) => Some(left_of(until)?),
            None => None,
        };
        let _ = sock.set_read_timeout(wait);
        match sock.read(&mut buf) {
            Ok(0) => return Ok(None),
            Ok(n) => return Ok(Some(buf[..n].to_vec())),
            Err(err) if ErrorKind::Interrupted == err.kind() => {}
            Err(err) if matches!(err.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {
                if let Some(until) = until {
                    left_of(until)?;
                }
            }
            Err(err) => return Err(reason_of(&err)),
        }
    }
}
