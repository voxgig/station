
use std::any::Any;
use std::collections::BTreeMap;
use std::io::Read;
use std::rc::Rc;

use voxgig_station as station;
use voxgig_station::Json;

use crate::core::context::Context;
use crate::core::error::ProjectNameError;
use crate::core::helpers::{get_str, getp, getpath, jo, json_thunk, setp};
use crate::core::types::{Entity, Feature, FetcherFn};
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

        let client = match ctx.client.borrow().clone() {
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

        let bound = match station::bind(station::BindSpec {
            client: client.clone() as Rc<dyn Any>,
            config: value_json(&config),
            feature_names: names,
            active_features: value_json(&getp(&opts, "feature")),
            feature_opts: value_json(options),
            options_base: get_str(&opts, "base").unwrap_or_default(),
            config_base: match getpath(&["options", "base"], &config) {
                Value::Str(base) => base,
                _ => String::new(),
            },
            resident_apikey: get_str(&opts, "apikey").unwrap_or_default(),
        }) {
            Some(bound) => bound,
            None => return,
        };

        // Apply the binding's mutation set to the live options map (shared
        // with the client and every context): the profile base (station
        // design 3.5) and the credential placeholder - prepare_auth then
        // emits the placeholder, and the transport swaps in the real value
        // at send time, below every recording feature.
        if let Some(base) = &bound.base {
            setp(&opts, "base", Value::str(base.clone()));
        }
        if let Some(placeholder) = &bound.placeholder {
            setp(&opts, "apikey", Value::str(placeholder.clone()));
        }

        let binding = bound.binding.clone();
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

    fn pre_point(&mut self, ctx: &Rc<Context>) {
        if let Some(binding) = &self.binding {
            binding.op_start(&ctx.id);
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
    let live = match ctx.client.borrow().clone() {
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
    let call = station::Call {
        live,
        fullurl,
        method: &method,
        headers: &headers,
        body,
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
    // real value only ever enters a deep clone.
    let senddef = if plan.headers.is_some() || plan.manual_redirect {
        let cloned = vs::clone(fetchdef);
        if let Some(injected) = &plan.headers {
            if !matches!(getp(&cloned, "headers"), Value::Map(_)) {
                setp(&cloned, "headers", Value::empty_map());
            }
            let hm = getp(&cloned, "headers");
            for (name, val) in injected.iter() {
                setp(&hm, name, Value::str(val.clone()));
            }
        }
        if let Value::Str(defurl) = getp(&cloned, "url") {
            setp(&cloned, "url", Value::str(plan.place(&defurl)));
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
