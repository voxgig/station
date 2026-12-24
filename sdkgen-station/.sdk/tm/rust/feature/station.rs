
use std::any::Any;
use std::collections::BTreeMap;
use std::io::Read;
use std::rc::Rc;

use voxgig_station as station;
use voxgig_station::Json;

use crate::core::context::Context;
use crate::core::error::ProjectNameError;
use crate::core::helpers::{get_str, getp, jo, json_thunk, setp};
use crate::core::sdk::ProjectNameSDK;
use crate::core::types::{Entity, Feature, FetcherFn, OutVal};
use crate::feature::support::*;
use crate::utility::voxgigstruct as vs;
use crate::utility::voxgigstruct::Value;

pub struct StationFeature {
    pub name: String,
    pub active: bool,
    pub add_opts: Option<Value>,
    binding: Option<Rc<station::Binding>>,
}

impl StationFeature {
    pub fn new() -> StationFeature {
        StationFeature {
            name: "station".to_string(),
            active: true,
            add_opts: None,
            binding: None,
        }
    }
}

impl Feature for StationFeature {
    fn name(&self) -> String {
        self.name.clone()
    }
    fn active(&self) -> bool {
        self.active
    }
    fn add_options(&self) -> Option<Value> {
        self.add_opts.clone()
    }

    fn init(&mut self, ctx: &Rc<Context>, options: &Value) {
        self.active = fopt_bool(options, "active", false);
        if !self.active {
            return;
        }

        let client = match ctx.client.borrow().get() {
            Some(client) => client,
            None => return,
        };
        let utility = ctx.util();

        let names: Vec<String> = client
            .features
            .borrow()
            .iter()
            .map(|f| match f.try_borrow() {
                Ok(feature) => feature.name(),
                Err(_) => self.name.clone(),
            })
            .collect();

        let opts = ctx.options.borrow().clone();
        let config = ctx.config.borrow().clone();

        // The binding writes nothing into the options: station handed the
        // constructor what the SDK should hold, and the transport places the
        // credential (station design 3.6).
        let binding = match station::bind(station::BindSpec {
            client: client.clone() as Rc<dyn Any>,
            config: value_json(&config),
            feature_names: names,
            active_features: value_json(&getp(&opts, "feature")),
            feature_opts: value_json(options),
            options: value_json(&opts),
        }) {
            Some(binding) => binding,
            None => return,
        };
        self.binding = Some(binding.clone());

        // Wrap the transport: clone-and-replace like every transport
        // feature (retry/proxy). Position = init order, already verified.
        let inner: FetcherFn = utility.fetcher.borrow().clone();
        *utility.fetcher.borrow_mut() = Rc::new(move |ctx2, fullurl, fetchdef| {
            station_transport(&binding, &inner, ctx2, fullurl, fetchdef)
        });
    }

    // Hook bridge (station design 3 item 3): operation semantics
    // correlated with the http events via the op context's own id.

    // An operation the allowlist refuses ends before its point is chosen
    // (station design 16).
    fn pre_point(&mut self, ctx: &Rc<Context>) {
        if let Some(binding) = &self.binding {
            binding.op_start(&ctx.id);
            if let Some(err) = binding.refused(&ctx.id, op_ref(ctx).as_ref()) {
                ctx.out_set("point", OutVal::Err(ctx.make_error(&err.code, &err.message())));
            }
        }
    }

    fn pre_done(&mut self, ctx: &Rc<Context>) {
        if let Some(binding) = &self.binding {
            let (entity, opname) = op_identity(ctx);
            binding.op_done(&ctx.id, &entity, &opname, &outcome_of(ctx));
        }
    }

    fn pre_unexpected(&mut self, ctx: &Rc<Context>) {
        if let Some(binding) = &self.binding {
            let (entity, opname) = op_identity(ctx);
            binding.op_done(&ctx.id, &entity, &opname, "unexpected");
        }
    }
}

fn station_transport(
    binding: &Rc<station::Binding>,
    inner: &FetcherFn,
    ctx: &Rc<Context>,
    fullurl: &str,
    fetchdef: &Value,
) -> Result<Value, ProjectNameError> {
    let live = match ctx.client.borrow().get() {
        Some(client) => "live" == *client.mode.borrow(),
        None => false,
    };
    let corr = binding.corr_of(&ctx.id);

    let mut headers: BTreeMap<String, String> = BTreeMap::new();
    if let Value::Map(hm) = getp(fetchdef, "headers") {
        for (name, val) in hm.borrow().iter() {
            if let Value::Str(text) = val {
                headers.insert(name.clone(), text.clone());
            }
        }
    }

    let method = get_str(fetchdef, "method")
        .filter(|m| !m.is_empty())
        .unwrap_or_else(|| "GET".to_string());

    // What the fetcher sends: the body's bytes, none when empty; a map is a
    // body that streams.
    let sent = getp(fetchdef, "body");
    let bytes = crate::utility::media::body_bytes(&sent).filter(|b| !b.is_empty());
    let body = match (&sent, &bytes) {
        (Value::Map(_), _) => station::Body::Other,
        (_, Some(bytes)) => station::Body::Bytes(bytes),
        _ => station::Body::None,
    };
    let defurl = match getp(fetchdef, "url") {
        Value::Str(url) => Some(url),
        _ => None,
    };
    let op = op_ref(ctx);
    let call = station::Call {
        live,
        fullurl,
        defurl: defurl.as_deref(),
        method: &method,
        headers: &headers,
        body,
        op: op.as_ref(),
    };

    // The library already emitted a failure's events; it surfaces through
    // the SDK's own error path with the catalog code intact.
    let plan = match binding.send(corr.clone(), &call) {
        station::Way::Direct(plan) => plan,
        station::Way::Relayed(answer) => return relayed(binding, ctx, corr, &method, fullurl, answer),
        station::Way::Failed(station::Failure::Station(err)) => {
            return Err(ProjectNameError::new(&err.code, &err.message()))
        }
        station::Way::Failed(station::Failure::Transport(msg)) => {
            return Err(ProjectNameError::new("fetch_transport", &msg))
        }
        station::Way::Failed(station::Failure::Body(msg)) => {
            return Err(ProjectNameError::new("fetch_body", &msg))
        }
    };

    // Copy-on-inject (station design 5.3): the generated request machinery
    // shares references (ctrl.explain.fetchdef IS this fetchdef), so the
    // placeholder station fills and the real value only ever enter a deep
    // clone, whose string headers are those `plan.headers` lists.
    let senddef = if plan.copies() {
        let cloned = vs::clone(fetchdef);
        if let Some(sent) = &plan.headers {
            let fresh = Value::empty_map();
            if let Value::Map(hm) = getp(&cloned, "headers") {
                for (name, val) in hm.borrow().iter() {
                    let named = sent.keys().any(|key| key.eq_ignore_ascii_case(name));
                    if !named && !matches!(val, Value::Str(_)) {
                        setp(&fresh, name, val.clone());
                    }
                }
            }
            for (name, val) in sent.iter() {
                setp(&fresh, name, Value::str(val.clone()));
            }
            setp(&cloned, "headers", fresh);
        }
        if let Some(defurl) = &defurl {
            setp(&cloned, "url", Value::str(plan.place(defurl)));
        }
        if plan.manual_redirect {
            setp(&cloned, "redirect", Value::str("manual"));
        }
        cloned
    } else {
        fetchdef.clone()
    };

    let sendurl = plan.place(fullurl);
    let started = station::now_ms();
    let mut out = inner(ctx, &sendurl, &senddef);

    match &mut out {
        Err(err) => {
            binding.done_err(corr, &method, fullurl, started, &err.code, &err.msg);
            // A transport error may quote its URL, which carries a query-placed value.
            if plan.placed() {
                err.msg = binding.redact(&err.msg);
            }
        }
        Ok(res) => {
            let status = fres_status(res).unwrap_or(0);
            let bytes = match fres_header(res, "content-length") {
                Some(len) => fparse_int(&len, 0),
                // The test mock answers with a body no response carried.
                None if live => body_length(res),
                None => 0,
            };
            binding.done_ok(corr, &method, fullurl, started, status, bytes);
        }
    }

    out
}

fn body_length(res: &Value) -> i64 {
    match getp(res, "body") {
        Value::Str(text) => text.len() as i64,
        other => crate::utility::media::body_bytes(&other).map_or(0, |b| b.len() as i64),
    }
}

// The proxy's answer as the fetcher shapes one it reads whole. A file it
// would hand on unread, the SDK reads from these bytes as well.
fn relayed(
    binding: &Rc<station::Binding>,
    ctx: &Rc<Context>,
    corr: Option<String>,
    method: &str,
    fullurl: &str,
    answer: station::Relayed,
) -> Result<Value, ProjectNameError> {
    let headers = Value::empty_map();
    for (name, value) in &answer.headers {
        let name = name.to_lowercase();
        if getp(&headers, &name).is_noval() {
            setp(&headers, &name, Value::str(value.clone()));
        }
    }
    let encoding = get_str(&headers, "content-encoding")
        .map(|v| v.trim().to_ascii_lowercase())
        .unwrap_or_default();
    let gzip = "gzip" == encoding || "x-gzip" == encoding;

    let point = ctx.point.borrow().clone();
    let shaped = if crate::utility::media::is_raw_response(&point) {
        let file = getp(&getp(&point, "response"), "binary") == Value::Bool(true);
        let declared = get_str(&headers, "content-length").and_then(|v| v.trim().parse::<usize>().ok());
        relayed_raw(ctx, &answer.body, gzip, file, declared)
    } else {
        relayed_text(&answer.body, &encoding, gzip)
    };

    match shaped {
        Ok((body, parsed)) => {
            binding.done_ok(corr, method, fullurl, answer.started, answer.status, answer.bytes);
            let unreadable = parsed.is_err();
            Ok(jo(vec![
                ("status", Value::Num(answer.status as f64)),
                ("statusText", Value::str(answer.status_text)),
                ("headers", headers),
                ("json", json_thunk(parsed.unwrap_or(Value::Noval))),
                ("body", body),
                ("unreadable", Value::Bool(unreadable)),
            ]))
        }
        Err(msg) => {
            binding.done_err(corr, method, fullurl, answer.started, "fetch_body", &msg);
            Err(ProjectNameError::new("fetch_body", &msg))
        }
    }
}

type Shaped = Result<(Value, Result<Value, String>), String>;

// Read no further than one byte past maxBuffer, and not at all past a declared
// length already beyond it, unless the body is a file.
fn relayed_raw(ctx: &Rc<Context>, body: &[u8], gzip: bool, file: bool, declared: Option<usize>) -> Shaped {
    let max = crate::utility::binary::max_buffer(ctx);
    let mut bytes: Vec<u8> = Vec::new();
    if file || declared.map_or(true, |n| n <= max) {
        let reader: Box<dyn Read + '_> = if gzip {
            Box::new(flate2::read::GzDecoder::new(body))
        } else {
            Box::new(body)
        };
        let bound = if file { u64::MAX } else { max as u64 + 1 };
        reader.take(bound).read_to_end(&mut bytes).map_err(|e| format!("{}", e))?;
    }
    Ok(match String::from_utf8(bytes) {
        Ok(text) => {
            let parsed = parsed_text(&text);
            (Value::str(text), parsed)
        }
        Err(e) => (crate::utility::media::bytes_value(e.as_bytes()), Ok(Value::Noval)),
    })
}

// Decoded by its encoding and read as text, within ureq's into_string bound.
fn relayed_text(body: &[u8], encoding: &str, gzip: bool) -> Shaped {
    const LIMIT: usize = 10 * 1_024 * 1_024;
    let bound = (LIMIT + 1) as u64;
    let mut out: Vec<u8> = Vec::new();
    if "deflate" == encoding {
        let fail = |e: std::io::Error| format!("response body is not valid deflate data: {}", e);
        let raw = &body[..body.len().min(LIMIT + 1)];
        let zlib = raw.len() > 1 && raw[0] & 0x0f == 8 && ((u16::from(raw[0]) << 8) | u16::from(raw[1])) % 31 == 0;
        if zlib {
            flate2::read::ZlibDecoder::new(raw).take(bound).read_to_end(&mut out).map_err(fail)?;
        } else {
            flate2::read::DeflateDecoder::new(raw).take(bound).read_to_end(&mut out).map_err(fail)?;
        }
    } else if gzip {
        flate2::read::GzDecoder::new(body)
            .take(bound)
            .read_to_end(&mut out)
            .map_err(|e| format!("response body is not valid gzip data: {}", e))?;
    } else {
        out.extend_from_slice(&body[..body.len().min(LIMIT + 1)]);
    }
    if out.len() > LIMIT {
        return Err("response too big for into_string".to_string());
    }
    let text = String::from_utf8_lossy(&out).to_string();
    let parsed = parsed_text(&text);
    Ok((Value::str(text), parsed))
}

fn parsed_text(text: &str) -> Result<Value, String> {
    if text.trim().is_empty() {
        Ok(Value::Noval)
    } else {
        crate::utility::jsonparse::json_parse(text)
    }
}

// The op identity from the SDK context - the one extraction the type
// boundary keeps out of the library ("_" is this SDK's unset marker).
fn op_identity(ctx: &Rc<Context>) -> (String, String) {
    let (mut entity, opname) = {
        let op = ctx.op.borrow();
        (
            if "_" == op.entity { String::new() } else { op.entity.clone() },
            if "_" == op.name { String::new() } else { op.name.clone() },
        )
    };
    if entity.is_empty() {
        if let Some(name) = ctx.entity.borrow().as_ref().and_then(|ent| ent.entity_name()) {
            entity = name;
        }
    }
    (entity, opname)
}

// The operation as the allowlist reads it: an action rides the op's input as
// `$action`.
fn op_ref(ctx: &Rc<Context>) -> Option<station::OpRef> {
    let op = ctx.op.borrow();
    let input = if "data" == op.input { &ctx.reqdata } else { &ctx.reqmatch };
    let action = get_str(&input.borrow(), "$action").unwrap_or_default();
    station::OpRef::named(&op.entity, &op.name, &action)
}

// The context holds its client as an Option before sdkgen 4.80, and as a
// ClientRef, whose own get() is called in its place, since.
#[allow(dead_code)]
trait HeldClient {
    fn get(&self) -> Option<Rc<ProjectNameSDK>>;
}

impl HeldClient for Option<Rc<ProjectNameSDK>> {
    fn get(&self) -> Option<Rc<ProjectNameSDK>> {
        self.clone()
    }
}

// The context holds its entity as an Rc before sdkgen 4.73, and as a Weak
// since.
trait EntityName {
    fn entity_name(&self) -> Option<String>;
}

impl EntityName for Rc<dyn Entity> {
    fn entity_name(&self) -> Option<String> {
        Some(self.get_name())
    }
}

impl EntityName for std::rc::Weak<dyn Entity> {
    fn entity_name(&self) -> Option<String> {
        self.upgrade().map(|ent| ent.get_name())
    }
}

fn outcome_of(ctx: &Rc<Context>) -> String {
    match ctx.result.borrow().clone() {
        None => "unknown".to_string(),
        Some(result) => {
            let result = result.borrow();
            if result.err.is_some() || !result.ok {
                "err".to_string()
            } else {
                "ok".to_string()
            }
        }
    }
}

// The SDK's Value tree as the station library's Json (functions dropped,
// absent-markers as null) - the embedded config and options cross the
// seam once, at init.
fn value_json(val: &Value) -> Json {
    match val {
        Value::Bool(flag) => Json::Bool(*flag),
        Value::Num(num) => Json::Num(*num),
        Value::Str(text) => Json::Str(text.clone()),
        Value::List(items) => Json::List(items.borrow().iter().map(value_json).collect()),
        Value::Map(entries) => {
            let mut out = BTreeMap::new();
            for (key, entry) in entries.borrow().iter() {
                if !matches!(entry, Value::Func(_)) {
                    out.insert(key.clone(), value_json(entry));
                }
            }
            Json::Map(out)
        }
        _ => Json::Null,
    }
}
