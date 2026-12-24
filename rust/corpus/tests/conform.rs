
use std::any::Any;
use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;
use std::panic::AssertUnwindSafe;
use std::path::PathBuf;
use std::rc::Rc;

use voxgig_omni::{make_runner, Json as OJson, Provider, Subject, NULLMARK};

use voxgig_station::attach::{
    after_forward, answer_of, aside, envelope_of, forward_headers, next_backoff, opening, placed,
    probe_request, reprobes, route, verdict, wire_headers, Health, BACKOFF_MIN,
};
use voxgig_station::{
    allow_check, bind, block_of, canonical_serialize, check_features, check_pin, credential_options,
    envtoken, feature_names, feature_sources, instance_options, instance_ref, is_known_code, jget,
    jlist, jmap, jobj, jstr, jtext, merge_features, normalize_config, normalize_descriptor,
    parse_config, placeholder_for, resolve_order, resolve_profile, secret_option, secretname_of,
    validate_config, BindSpec, Binding, Body, Call, ConfigSource, Failure, Json, OpRef, Place,
    Station, StationOptions, Way,
};

// Find the shared spec by walking up from this crate (the station repo
// keeps it at spec/station.json - the omni ports' own convention).
fn specfile() -> String {
    let mut dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    for _step in 0..8 {
        let cand = dir.join("spec").join("station.json");
        if cand.exists() {
            return cand.to_string_lossy().to_string();
        }
        dir = match dir.parent() {
            Some(parent) => parent.to_path_buf(),
            None => break,
        };
    }
    panic!("station: spec not found: station.json");
}

// omni Json -> station Json. Spec nulls arrive as omni's NULLMARK
// sentinel; restore them so subjects see what the spec means (the
// canonical test's denull, applied on the way across).
fn o2s(val: &OJson) -> Json {
    match val {
        OJson::Absent | OJson::Null => Json::Null,
        OJson::Bool(flag) => Json::Bool(*flag),
        OJson::Num(num) => Json::Num(*num),
        OJson::Str(text) if NULLMARK == text => Json::Null,
        OJson::Str(text) => Json::Str(text.clone()),
        OJson::List(items) => Json::List(items.iter().map(o2s).collect()),
        OJson::Map(entries) => {
            let mut out = BTreeMap::new();
            for (key, entry) in entries.iter() {
                out.insert(key.clone(), o2s(entry));
            }
            Json::Map(out)
        }
    }
}

// A denulled entry field, as an OPTIONAL node: absent and null are the
// same thing to a driver that reads `base?.feature`.
fn o2sopt(val: &OJson) -> Option<Json> {
    match o2s(val) {
        Json::Null => None,
        other => Some(other),
    }
}

fn s2o(val: &Json) -> OJson {
    match val {
        Json::Null => OJson::Null,
        Json::Bool(flag) => OJson::Bool(*flag),
        Json::Num(num) => OJson::Num(*num),
        Json::Str(text) => OJson::Str(text.clone()),
        Json::List(items) => OJson::List(items.iter().map(s2o).collect()),
        Json::Map(entries) => {
            let mut out = std::collections::BTreeMap::new();
            for (key, entry) in entries.iter() {
                out.insert(key.clone(), s2o(entry));
            }
            OJson::Map(out)
        }
        // Never reached, as no JSON text gives an Opaque. Nothing a
        // driver returns is a host object, and omni has no spelling for
        // one, so the comparison sees the absent value it would anyway.
        Json::Opaque(_) => OJson::Null,
    }
}

fn runpack() -> voxgig_omni::RunPack {
    let runner = make_runner(specfile().as_str(), Provider::default()).expect("runner");
    runner.runner("station", None).expect("spec")
}

const PENDING: [(&str, &str); 0] = [];

fn text_at(val: &Json, key: &str) -> Option<String> {
    match jget(val, key) {
        Some(Json::Str(text)) => Some(text.clone()),
        _ => None,
    }
}

fn texts_at(val: &Json, key: &str) -> Option<Vec<String>> {
    jlist(val, key).map(|items| {
        items
            .iter()
            .filter_map(|item| match item {
                Json::Str(text) => Some(text.clone()),
                _ => None,
            })
            .collect()
    })
}

fn strings_at(val: &Json, key: &str) -> BTreeMap<String, String> {
    jmap(val, key)
        .into_iter()
        .flatten()
        .filter_map(|(name, entry)| match entry {
            Json::Str(text) => Some((name.clone(), text.clone())),
            _ => None,
        })
        .collect()
}

fn number_at(val: &Json, key: &str) -> i64 {
    match jget(val, key) {
        Some(Json::Num(num)) => *num as i64,
        _ => 0,
    }
}

fn unhex(hex: &str) -> Vec<u8> {
    (0..hex.len() / 2)
        .map(|at| u8::from_str_radix(&hex[2 * at..2 * at + 2], 16).expect("hex"))
        .collect()
}

fn text_map(entries: BTreeMap<String, String>) -> Json {
    Json::Map(entries.into_iter().map(|(name, text)| (name, jtext(text))).collect())
}

fn opref(val: Option<&Json>) -> Option<OpRef> {
    let op = val.filter(|op| matches!(op, Json::Map(_)))?;
    Some(OpRef {
        entity: text_at(op, "entity"),
        name: jstr(op, "name"),
        action: text_at(op, "action"),
    })
}

fn main_of(slug: &str) -> Json {
    jobj(vec![
        ("name", jtext(slug)),
        ("slug", jtext(slug)),
        ("version", jtext("1.0.0")),
        ("target", jtext("rust")),
    ])
}

fn station_only() -> Json {
    jobj(vec![("station", jobj(vec![("active", Json::Bool(true))]))])
}

// The station entry of options built through the station, whose
// construction took the given credentials out: the registration that binds
// it hoists them.
fn constructed(station: &Station, credentials: &Json) -> Json {
    let built = station.options(credentials);
    jget(&built, "feature")
        .and_then(|feature| jget(feature, "station"))
        .cloned()
        .expect("a station entry")
}

// One request through a fake SDK's transport, its credentials held by
// position, which construction took out: what the inner transport is
// handed, and what the SDK's own fetchdef and options hold after it.
fn inject_of(vin: &Json) -> Json {
    Station::reset();
    let station = Station::open(StationOptions {
        proxy: Some("off".to_string()),
        ..StationOptions::no_config()
    });
    let plugin = jstr(vin, "plugin");
    let mut config = match jget(vin, "config") {
        Some(Json::Map(entries)) => entries.clone(),
        _ => BTreeMap::new(),
    };
    config.insert("main".to_string(), main_of(&plugin));
    config.insert("entity".to_string(), jobj(vec![]));
    let config = Json::Map(config);

    let (descriptor, _) = normalize_descriptor(&config, &Json::Null);
    let ids = credential_options(jget(&descriptor, "auth"));
    let held = jlist(vin, "held").cloned().unwrap_or_default();
    let credentials = Json::Map(ids.iter().cloned().zip(held).collect());
    let fopts = constructed(&station, &credentials);

    let options = jget(vin, "options").cloned().unwrap_or(Json::Map(BTreeMap::new()));
    let binding = bind(BindSpec {
        client: Rc::new(()),
        config,
        feature_names: vec!["station".to_string()],
        active_features: station_only(),
        feature_opts: fopts,
        options: options.clone(),
    })
    .expect("bound");

    let fetchdef = jget(vin, "fetchdef").cloned().unwrap_or(Json::Null);
    let defurl = text_at(&fetchdef, "url");
    let fullurl = jstr(vin, "url");
    let headers = strings_at(&fetchdef, "headers");
    let call = Call {
        live: "live" == jstr(vin, "mode"),
        fullurl: &fullurl,
        defurl: defurl.as_deref(),
        method: "GET",
        headers: &headers,
        body: Body::None,
        op: None,
    };
    let plan = match binding.send(None, &call) {
        Way::Direct(plan) => plan,
        _ => panic!("a solo station sends directly"),
    };
    let sent = plan.headers.clone().unwrap_or_else(|| headers.clone());
    let out = jobj(vec![
        (
            "sent",
            jobj(vec![
                ("url", jtext(plan.place(&fullurl))),
                ("defurl", defurl.as_deref().map_or(Json::Null, |d| jtext(plan.place(d)))),
                ("headers", text_map(sent)),
            ]),
        ),
        (
            "kept",
            jobj(vec![
                ("headers", jget(&fetchdef, "headers").cloned().unwrap_or(Json::Null)),
                ("options", options),
                ("url", defurl.map_or(Json::Null, jtext)),
            ]),
        ),
    ]);
    station.close();
    out
}

// A fake SDK whose features init in the order given, each wrapping the
// transport the one before it left, then each request as one operation: what
// reached the wire, and the http and op events station saw.
fn order_of(vin: &Json) -> Result<Json, String> {
    type Fetch = Rc<dyn Fn(&str) -> i64>;
    Station::reset();
    let station = Station::open(StationOptions {
        proxy: Some("off".to_string()),
        ..StationOptions::no_config()
    });
    let plugin = jstr(vin, "plugin");
    let names = texts_at(vin, "features").unwrap_or_default();
    let statuses: Vec<i64> = jlist(vin, "statuses")
        .map(|items| {
            items
                .iter()
                .map(|n| match n {
                    Json::Num(x) => *x as i64,
                    _ => 200,
                })
                .collect()
        })
        .unwrap_or_default();
    let live = !names.iter().any(|n| "test" == n);
    let sent = Rc::new(Cell::new(0usize));
    let wire = sent.clone();
    let mut fetcher: Fetch = Rc::new(move |_url: &str| {
        let at = wire.get();
        wire.set(at + 1);
        statuses.get(at).copied().unwrap_or(200)
    });

    let mut binding = None;
    for name in &names {
        let inner = fetcher.clone();
        match name.as_str() {
            "station" => {
                let main = voxgig_station::jobj(vec![
                    ("name", jtext(plugin.as_str())),
                    ("slug", jtext(plugin.as_str())),
                    ("version", jtext("1.0.0")),
                    ("target", jtext("rust")),
                ]);
                let active = voxgig_station::jobj(vec![("active", Json::Bool(true))]);
                let spec = BindSpec {
                    client: Rc::new(()),
                    config: voxgig_station::jobj(vec![("main", main)]),
                    feature_names: names.clone(),
                    active_features: voxgig_station::jobj(vec![("station", active.clone())]),
                    feature_opts: active,
                    options: jobj(vec![]),
                };
                let bound = std::panic::catch_unwind(AssertUnwindSafe(|| bind(spec)))
                    .map_err(|payload| {
                        station.close();
                        match payload.downcast::<String>() {
                            Ok(text) => *text,
                            Err(payload) => payload
                                .downcast::<&str>()
                                .map(|text| text.to_string())
                                .unwrap_or_default(),
                        }
                    })?
                    .expect("bound");
                let wrap = bound.clone();
                binding = Some(bound);
                fetcher = Rc::new(move |url: &str| {
                    let empty = BTreeMap::new();
                    let call = Call {
                        live,
                        fullurl: url,
                        defurl: None,
                        method: "GET",
                        headers: &empty,
                        body: Body::None,
                        op: None,
                    };
                    let corr = wrap.corr_of("op");
                    match wrap.send(corr.clone(), &call) {
                        Way::Direct(_) => {}
                        _ => panic!("a solo station sends directly"),
                    }
                    let started = voxgig_station::now_ms();
                    let status = inner(url);
                    wrap.done_ok(corr, "GET", url, started, status, 0);
                    status
                });
            }
            "test" => fetcher = Rc::new(|_url: &str| 200),
            "retry" => {
                fetcher = Rc::new(move |url: &str| {
                    let mut status = inner(url);
                    for _ in 0..2 {
                        if 503 != status {
                            break;
                        }
                        status = inner(url);
                    }
                    status
                })
            }
            "cache" => {
                let memo: RefCell<BTreeMap<String, i64>> = RefCell::new(BTreeMap::new());
                fetcher = Rc::new(move |url: &str| {
                    let hit = memo.borrow().get(url).copied();
                    hit.unwrap_or_else(|| {
                        let status = inner(url);
                        memo.borrow_mut().insert(url.to_string(), status);
                        status
                    })
                })
            }
            _ => {}
        }
    }

    let binding = binding.expect("a station feature");
    let requests = match jget(vin, "requests") {
        Some(Json::Num(n)) => *n as usize,
        _ => 0,
    };
    for _ in 0..requests {
        binding.op_start("op");
        let status = fetcher("https://api.example.com/v1/notes");
        let outcome = if status < 400 { "ok" } else { "err" };
        binding.op_done("op", "note", "list", outcome);
    }

    let mut events = vec![];
    for ev in station.events() {
        match (&ev.http, &ev.op) {
            (Some(http), _) => events.push(voxgig_station::jobj(vec![
                ("kind", jtext("http")),
                ("status", Json::Num(http.status as f64)),
            ])),
            (_, Some(op)) => events.push(voxgig_station::jobj(vec![
                ("kind", jtext("op")),
                ("outcome", jtext(op.outcome.as_str())),
            ])),
            _ => {}
        }
    }
    let out = voxgig_station::jobj(vec![
        ("sent", Json::Num(sent.get() as f64)),
        ("events", Json::List(events)),
    ]);
    station.close();
    Ok(out)
}

// Held values over a text, or one request through a fake SDK's transport with
// its credential resident or kept in its own options, which fails quoting a
// header where one is named: the failure as the generated adapter surfaces
// it, and the http and error events station recorded.
fn scrub_of(vin: &Json) -> Json {
    Station::reset();
    let station = Station::open(StationOptions {
        proxy: Some("off".to_string()),
        ..StationOptions::no_config()
    });
    if let Some(text) = text_at(vin, "text") {
        for (i, value) in texts_at(vin, "held").unwrap_or_default().iter().enumerate() {
            bind_resident(&station, &format!("held{}", i), value);
        }
        let out = jtext(station.redact(&text));
        station.close();
        return out;
    }

    let binding = match text_at(vin, "apikey") {
        Some(apikey) => bind_resident(&station, &jstr(vin, "plugin"), &apikey),
        None => bind_own(&jstr(vin, "plugin"), jget(vin, "config"), jget(vin, "options")),
    };
    let fetchdef = jget(vin, "fetchdef").cloned().unwrap_or(Json::Null);
    let fullurl = jstr(vin, "url");
    let headers = strings_at(&fetchdef, "headers");
    let given = text_at(&fetchdef, "url");
    let call = Call {
        live: true,
        fullurl: &fullurl,
        defurl: given.as_deref(),
        method: "GET",
        headers: &headers,
        body: Body::None,
        op: None,
    };
    let corr = binding.corr_of("op");
    let plan = match binding.send(corr.clone(), &call) {
        Way::Direct(plan) => plan,
        _ => panic!("a solo station sends directly"),
    };
    let defurl = given.map(|given| plan.place(&given)).unwrap_or_default();
    let sendurl = plan.place(&fullurl);
    let sent = plan.headers.clone().unwrap_or_else(|| headers.clone());

    let answer = jget(vin, "answer").cloned().unwrap_or(Json::Null);
    let started = voxgig_station::now_ms();
    let mut out = vec![];
    if Some(true) == voxgig_station::jbool(&answer, "fail") {
        let mut msg = format!("failed: GET {} ({})", sendurl, defurl);
        if let Some(quote) = text_at(&answer, "quote") {
            msg = format!("{} {}: {}", msg, quote, sent.get(&quote).cloned().unwrap_or_default());
        }
        binding.done_err(corr, "GET", &fullurl, started, "fetch_transport", &msg);
        if plan.placed() {
            msg = binding.redact(&msg);
        }
        out.push(("err", jtext(msg)));
    } else {
        let body = jstr(&answer, "body");
        let status = number_at(&answer, "status");
        binding.done_ok(corr, "GET", &fullurl, started, status, body.len() as i64);
    }

    let every = station.events();
    let every = canonical_serialize(&Json::List(every.iter().map(|ev| ev.to_json()).collect()));
    let events = station
        .events()
        .iter()
        .filter_map(|ev| match (&ev.http, &ev.err) {
            (Some(http), _) => Some(voxgig_station::jobj(vec![
                ("kind", jtext("http")),
                ("status", Json::Num(http.status as f64)),
            ])),
            (_, Some(err)) => Some(voxgig_station::jobj(vec![
                ("kind", jtext("error")),
                ("message", jtext(err.message.clone())),
            ])),
            _ => None,
        })
        .collect();
    out.push(("events", Json::List(events)));
    out.push(("clean", Json::Bool(every == station.redact(&every))));
    station.close();
    voxgig_station::jobj(out)
}

// One request through a fake SDK's transport with no proxy anywhere, the
// instance's block in the station's profile, as the generated feature sends
// it: how many requests reached the wire, the error the SDK gets back, and
// the http and error events.
fn solo_of(vin: &Json) -> Json {
    Station::reset();
    let plugin = jstr(vin, "plugin");
    let block = jget(vin, "block")
        .cloned()
        .unwrap_or_else(|| voxgig_station::jobj(vec![]));
    let sdk = voxgig_station::jobj(vec![(plugin.as_str(), block)]);
    let profiles = voxgig_station::jobj(vec![(
        "default",
        voxgig_station::jobj(vec![("sdk", sdk)]),
    )]);
    let station = Station::open(StationOptions {
        proxy: Some(jstr(vin, "proxy")),
        config: ConfigSource::Value(voxgig_station::jobj(vec![
            ("station", Json::Num(1.0)),
            ("profiles", profiles),
        ])),
        ..Default::default()
    });

    let main = voxgig_station::jobj(vec![
        ("name", jtext(plugin.as_str())),
        ("slug", jtext(plugin.as_str())),
        ("version", jtext("1.0.0")),
        ("target", jtext("rust")),
    ]);
    let mut options = vec![("server", voxgig_station::jobj(vec![]))];
    if Some(true) == voxgig_station::jbool(vin, "auth") {
        options.push((
            "auth",
            voxgig_station::jobj(vec![("prefix", jtext("Bearer"))]),
        ));
    }
    let active = voxgig_station::jobj(vec![("active", Json::Bool(true))]);
    let binding = bind(BindSpec {
        client: Rc::new(()),
        config: voxgig_station::jobj(vec![
            ("main", main),
            ("options", voxgig_station::jobj(options)),
        ]),
        feature_names: vec!["station".to_string()],
        active_features: voxgig_station::jobj(vec![("station", active.clone())]),
        feature_opts: active,
        options: jobj(vec![]),
    })
    .expect("bound");

    let fullurl = jstr(vin, "url");
    let headers = BTreeMap::new();
    let op = opref(jget(vin, "op"));
    let call = Call {
        live: "live" == jstr(vin, "mode"),
        fullurl: &fullurl,
        defurl: None,
        method: "GET",
        headers: &headers,
        body: Body::None,
        op: op.as_ref(),
    };
    let corr = binding.corr_of("op");
    let mut sent = 0;
    let mut out = vec![];
    match binding.send(corr.clone(), &call) {
        Way::Direct(_) => {
            sent += 1;
            binding.done_ok(corr, "GET", &fullurl, voxgig_station::now_ms(), 200, 0);
        }
        Way::Failed(Failure::Station(err)) => out.push(("err", jtext(err.message()))),
        Way::Failed(Failure::Transport(msg)) | Way::Failed(Failure::Body(msg)) => {
            out.push(("err", jtext(msg)))
        }
        Way::Relayed(_) => panic!("a solo station relays nothing"),
    }

    let events = station
        .events()
        .iter()
        .filter_map(|ev| match (&ev.http, &ev.err) {
            (Some(http), _) => Some(voxgig_station::jobj(vec![
                ("kind", jtext("http")),
                ("status", Json::Num(http.status as f64)),
            ])),
            (_, Some(err)) => Some(voxgig_station::jobj(vec![
                ("kind", jtext("error")),
                ("code", jtext(err.code.clone().unwrap_or_default())),
                ("message", jtext(err.message.clone())),
            ])),
            _ => None,
        })
        .collect();
    out.push(("sent", Json::Num(sent as f64)));
    out.push(("events", Json::List(events)));
    station.close();
    voxgig_station::jobj(out)
}

// One instance of a fake SDK, live with auth, constructed through the
// station with a resident credential, which the binding hoists.
fn bind_resident(station: &Station, name: &str, apikey: &str) -> Rc<Binding> {
    let options = jobj(vec![
        ("server", jobj(vec![])),
        ("auth", jobj(vec![("prefix", jtext("Bearer"))])),
    ]);
    let fopts = constructed(station, &jobj(vec![("apikey", jtext(apikey))]));
    bind(BindSpec {
        client: Rc::new(()),
        config: jobj(vec![("main", main_of(name)), ("options", options)]),
        feature_names: vec!["station".to_string()],
        active_features: station_only(),
        feature_opts: fopts.clone(),
        options: jobj(vec![("feature", jobj(vec![("station", fopts)]))]),
    })
    .expect("bound")
}

// One instance of a fake SDK, live, constructed without the station: its
// config's options, needs and schemes as given, else auth with the prefix
// Bearer, and the credential its own options keep.
fn bind_own(name: &str, given: Option<&Json>, options: Option<&Json>) -> Rc<Binding> {
    let mut config = BTreeMap::new();
    config.insert(
        "options".to_string(),
        jobj(vec![
            ("server", jobj(vec![])),
            ("auth", jobj(vec![("prefix", jtext("Bearer"))])),
        ]),
    );
    if let Some(Json::Map(entries)) = given {
        config.extend(entries.clone());
    }
    config.insert("main".to_string(), main_of(name));
    config.insert("entity".to_string(), jobj(vec![]));
    bind(BindSpec {
        client: Rc::new(()),
        config: Json::Map(config),
        feature_names: vec!["station".to_string()],
        active_features: station_only(),
        feature_opts: jobj(vec![("active", Json::Bool(true))]),
        options: options.cloned().unwrap_or_else(|| jobj(vec![])),
    })
    .expect("bound")
}

// One instance of a fake SDK, solo: one request through its transport, or one
// operation through its hooks, as the generated feature calls them. The events
// of that kind, less clock and corr.
fn events_of(vin: &Json) -> Json {
    Station::reset();
    let station = Station::open(StationOptions {
        proxy: Some("off".to_string()),
        ..StationOptions::no_config()
    });
    let plugin = jstr(vin, "plugin");
    let client: Rc<dyn Any> = Rc::new(());
    let main = voxgig_station::jobj(vec![
        ("name", jtext(plugin.as_str())),
        ("slug", jtext(plugin.as_str())),
        ("version", jtext("1.0.0")),
        ("target", jtext("rust")),
    ]);
    let active = voxgig_station::jobj(vec![("active", Json::Bool(true))]);
    let binding = bind(BindSpec {
        client,
        config: voxgig_station::jobj(vec![("main", main)]),
        feature_names: vec!["station".to_string()],
        active_features: voxgig_station::jobj(vec![("station", active.clone())]),
        feature_opts: active,
        options: jobj(vec![]),
    })
    .expect("bound");

    let kind = match jget(vin, "http") {
        Some(http) => {
            binding.done_ok(
                None,
                &jstr(http, "method"),
                &jstr(http, "url"),
                voxgig_station::now_ms(),
                200,
                0,
            );
            "http"
        }
        None => {
            let op = jget(vin, "op").cloned().unwrap_or(Json::Null);
            for stage in texts_at(&op, "stages").unwrap_or_default() {
                match stage.split_once(':') {
                    Some((_, outcome)) => {
                        binding.op_done("op", &jstr(&op, "entity"), &jstr(&op, "name"), outcome)
                    }
                    None if "PrePoint" == stage => binding.op_start("op"),
                    None => binding.op_done(
                        "op",
                        &jstr(&op, "entity"),
                        &jstr(&op, "name"),
                        "unexpected",
                    ),
                }
            }
            "op"
        }
    };

    let mut shown = vec![];
    for ev in station.events().into_iter().filter(|ev| kind == ev.kind) {
        let body = match (&ev.http, &ev.op) {
            (Some(http), _) => voxgig_station::jobj(vec![
                ("method", jtext(http.method.as_str())),
                ("host", jtext(http.host.as_str())),
                ("path", jtext(http.path.as_str())),
                ("status", Json::Num(http.status as f64)),
            ]),
            (_, Some(op)) => voxgig_station::jobj(vec![
                ("entity", jtext(op.entity.as_str())),
                ("op", jtext(op.op.as_str())),
                ("outcome", jtext(op.outcome.as_str())),
            ]),
            _ => Json::Null,
        };
        let text = |val: &Option<String>| val.clone().map(jtext).unwrap_or(Json::Null);
        shown.push(voxgig_station::jobj(vec![
            ("kind", jtext(kind)),
            ("plugin", text(&ev.plugin)),
            ("api", text(&ev.api)),
            (kind, body),
        ]));
    }
    station.close();
    Station::reset();
    Json::List(shown)
}

// One driver per section this port RUNS, keyed by the corpus section
// name. THE TESTS ARE DERIVED FROM THIS TABLE, never written out by
// hand, so a section listed here cannot silently fail to execute - and
// sections_covered closes the other direction.
fn drivers() -> Vec<(&'static str, Subject)> {
    let secretname: Subject = Rc::new(|args: &[OJson]| {
        let slug = args[0].get("slug").asstr().unwrap_or("").to_string();
        let index = args[0].get("index").asnum().unwrap_or(0.0) as usize;
        let option = secret_option(&slug, o2sopt(&args[0].get("option")).as_ref())
            .map_err(|err| err.to_string())?;
        let secret = o2sopt(&args[0].get("secret"));
        let name = secretname_of(&slug, index, secret.as_ref(), option.as_ref());
        let envkey = voxgig_sekreto_envkey(&name);
        Ok(OJson::map(vec![
            ("envtoken", OJson::Str(envtoken(&slug))),
            ("secretname", OJson::Str(name)),
            ("envkey", OJson::Str(envkey)),
        ]))
    });

    let placeholder: Subject = Rc::new(|args: &[OJson]| {
        Ok(OJson::Str(placeholder_for(args[0].asstr().unwrap_or(""))))
    });

    // Headers cross the seam as strings; anything else rides past it
    // untouched, as it does in the generated adapter.
    let substitute: Subject = Rc::new(|args: &[OJson]| {
        let mut strings = BTreeMap::new();
        let mut headers = BTreeMap::new();
        for (name, entry) in args[0].get("headers").asmap().into_iter().flatten() {
            if let OJson::Str(text) = entry {
                strings.insert(name.clone(), text.clone());
            } else {
                headers.insert(name.clone(), entry.clone());
            }
        }
        let (url, sent) = voxgig_station::substitute(
            args[0].get("url").asstr().unwrap_or(""),
            &strings,
            args[0].get("placeholder").asstr().unwrap_or(""),
            args[0].get("value").asstr().unwrap_or(""),
        );
        headers.extend(
            sent.into_iter()
                .map(|(name, text)| (name, OJson::Str(text))),
        );
        Ok(OJson::map(vec![
            ("url", OJson::Str(url)),
            ("headers", OJson::Map(headers)),
        ]))
    });

    let descriptor: Subject = Rc::new(|args: &[OJson]| {
        let config = o2s(&args[0].get("config"));
        let feature = o2s(&args[0].get("feature"));
        let (desc, _warnings) = normalize_descriptor(&config, &feature);
        Ok(s2o(&desc))
    });

    let descriptorwarnings: Subject = Rc::new(|args: &[OJson]| {
        let config = o2s(&args[0].get("config"));
        let feature = o2s(&args[0].get("feature"));
        let (_desc, warnings) = normalize_descriptor(&config, &feature);
        Ok(OJson::Num(warnings.len() as f64))
    });

    let canonical: Subject =
        Rc::new(|args: &[OJson]| Ok(OJson::Str(canonical_serialize(&o2s(&args[0])))));

    let config: Subject = Rc::new(|args: &[OJson]| {
        let raw = match &args[0] {
            OJson::Str(text) => parse_config(text, None).map_err(|err| err.to_string())?,
            other => o2s(other),
        };
        match validate_config(&normalize_config(&raw)) {
            Ok(normalized) => Ok(s2o(&normalized)),
            Err(err) => Err(err.to_string()),
        }
    });

    let instance: Subject = Rc::new(|args: &[OJson]| {
        let config = o2sopt(&args[0].get("config"));
        let name = args[0]
            .get("profile")
            .asstr()
            .unwrap_or("default")
            .to_string();
        match resolve_profile(config.as_ref(), &name) {
            Err(err) => Err(err.to_string()),
            // A `ref` asks for the options that named instance is
            // constructed with.
            Ok(resolved) if args[0].get("ref").asstr().is_some() => {
                let reference = args[0].get("ref").asstr().unwrap_or("").to_string();
                let opts = o2sopt(&args[0].get("opts"));
                let block = block_of(&resolved, &reference);
                Ok(s2o(&Json::Map(instance_options(&block, opts.as_ref()))))
            }
            Ok(resolved) => {
                let mut api = std::collections::BTreeMap::new();
                for (slug, val) in resolved.api.iter() {
                    api.insert(slug.clone(), s2o(val));
                }
                let mut sdk = std::collections::BTreeMap::new();
                for (reference, val) in resolved.sdk.iter() {
                    sdk.insert(reference.clone(), s2o(val));
                }
                Ok(OJson::map(vec![
                    ("name", OJson::Str(resolved.name)),
                    (
                        "providers",
                        OJson::List(resolved.providers.iter().map(s2o).collect()),
                    ),
                    ("api", OJson::Map(api)),
                    ("sdk", OJson::Map(sdk)),
                ]))
            }
        }
    });

    // §6.1's `as` rule: pure over (api, opts), so it is corpus-shaped
    // rather than driver-shaped even though it decides a registry key.
    let instanceref: Subject = Rc::new(|args: &[OJson]| {
        let api = args[0].get("api").asstr().unwrap_or("").to_string();
        let opts = o2s(&args[0].get("opts"));
        match instance_ref(&api, &opts) {
            Ok(reference) => Ok(OJson::Str(reference)),
            Err(err) => Err(err.to_string()),
        }
    });

    // `check` selects the §8.5 checker, `merged` the resolver, anything
    // else the merge.
    let feature: Subject = Rc::new(|args: &[OJson]| {
        if let Some(check) = o2sopt(&args[0].get("check")) {
            let mut descriptor = BTreeMap::new();
            descriptor.insert("features".to_string(), o2s(&args[0].get("features")));
            let faults = check_features(&check, &Json::Map(descriptor));
            return Ok(OJson::List(
                faults
                    .iter()
                    .map(|fault| {
                        let mut one = vec![
                            ("code", OJson::Str(fault.code.clone())),
                            ("feature", OJson::Str(fault.feature.clone())),
                        ];
                        if let Some(key) = &fault.key {
                            one.push(("key", OJson::Str(key.clone())));
                        }
                        if let OJson::Bool(true) = args[0].get("message") {
                            one.push(("message", OJson::Str(fault.message.clone())));
                        }
                        OJson::map(one)
                    })
                    .collect(),
            ));
        }
        if let Some(merged) = o2sopt(&args[0].get("merged")) {
            let ordered = resolve_order(&merged, &[]).map_err(|err| err.to_string())?;
            check_pin(&ordered).map_err(|err| err.to_string())?;
            return Ok(OJson::List(
                feature_names(&ordered)
                    .into_iter()
                    .map(OJson::Str)
                    .collect(),
            ));
        }
        let base = o2sopt(&args[0].get("base"));
        let overlay = o2sopt(&args[0].get("overlay"));
        let api = args[0].get("api").asstr().unwrap_or("").to_string();
        let reference = args[0].get("ref").asstr().unwrap_or("").to_string();
        let sources = feature_sources(base.as_ref(), overlay.as_ref(), &api, &reference);
        Ok(s2o(&merge_features(&sources)))
    });

    let errors: Subject =
        Rc::new(|args: &[OJson]| Ok(OJson::Bool(is_known_code(args[0].asstr().unwrap_or("")))));

    // The wire's decisions (station-attach.md): one entry shape per
    // decision, each named by its key.
    let degrade: Subject = Rc::new(|args: &[OJson]| {
        let d = o2s(&args[0]);
        let flag = |val: &Json, key: &str| matches!(jget(val, key), Some(Json::Bool(true)));
        let out = if let Some(open) = jget(&d, "open") {
            opening(&jstr(open, "proxy"), text_at(open, "env").as_deref(), flag(open, "token"))
        } else if let Some(probe) = jget(&d, "probe") {
            let (path, headers) = probe_request(&jstr(probe, "token"), &jstr(probe, "nonce"));
            voxgig_station::jobj(vec![
                ("method", jtext("GET")),
                ("path", jtext(path)),
                ("headers", text_map(headers)),
            ])
        } else if let Some(shake) = jget(&d, "handshake") {
            let health = jget(shake, "health").filter(|h| matches!(h, Json::Map(_))).map(|h| Health {
                status: number_at(h, "status"),
                proof: text_at(h, "proof"),
                body: jstr(h, "body"),
            });
            verdict(&jstr(shake, "token"), &jstr(shake, "nonce"), health.as_ref())
        } else if let Some(r) = jget(&d, "route") {
            route(&jstr(r, "proxy"), &jstr(r, "link"), &jstr(r, "rung"), flag(r, "live"))
        } else if let Some(a) = jget(&d, "aside") {
            aside(&jstr(a, "proxy"), &jstr(a, "rung"))
        } else if let Some(a) = jget(&d, "after") {
            after_forward(&jstr(a, "proxy"), &jstr(a, "rung"), number_at(a, "attempt"), a)
        } else if let Some(r) = jget(&d, "reprobe") {
            Json::Bool(reprobes(&jstr(r, "proxy"), flag(r, "ever")))
        } else {
            let mut wait = BACKOFF_MIN;
            let mut waits = Vec::new();
            for _ in 0..number_at(&d, "backoff") {
                waits.push(Json::Num(wait as f64));
                wait = next_backoff(wait);
            }
            Json::List(waits)
        };
        Ok(s2o(&out))
    });

    // A request as the SDK hands it over, or the proxy's answer as raw
    // header pairs. A body of bytes is spelled in hex.
    let envelope: Subject = Rc::new(|args: &[OJson]| {
        let d = o2s(&args[0]);
        if let Some(a) = jget(&d, "answer") {
            let raw: Vec<(String, String)> = jlist(a, "headers")
                .into_iter()
                .flatten()
                .filter_map(|pair| match pair {
                    Json::List(two) if 2 == two.len() => {
                        Some((voxgig_station::jsonx::js_string(&two[0]), voxgig_station::jsonx::js_string(&two[1])))
                    }
                    _ => None,
                })
                .collect();
            return Ok(s2o(&answer_of(&raw, jstr(a, "body").as_bytes())));
        }
        let r = jget(&d, "request").cloned().unwrap_or(Json::Null);
        let bytes;
        let body = match jget(&r, "body") {
            Some(Json::Str(text)) => Body::Text(text),
            Some(hexed @ Json::Map(_)) => {
                bytes = unhex(&jstr(hexed, "hex"));
                Body::Bytes(&bytes)
            }
            _ => Body::None,
        };
        let carries = texts_at(&r, "carries");
        let headers = jget(&r, "headers").cloned().unwrap_or(Json::Map(BTreeMap::new()));
        let out = match envelope_of(&jstr(&r, "url"), &jstr(&r, "method"), &headers, &body, carries.as_deref()) {
            None => voxgig_station::jobj(vec![("gap", jtext("body"))]),
            Some(envelope) => {
                let sent = forward_headers(
                    &jstr(&r, "session"),
                    &jstr(&r, "instance"),
                    text_at(&r, "corr").as_deref(),
                    text_at(&r, "grant").as_deref(),
                    &texts_at(&r, "redact").unwrap_or_default(),
                    text_at(&r, "credential").as_deref(),
                );
                voxgig_station::jobj(vec![
                    ("headers", text_map(wire_headers(&jstr(&r, "token"), "/v1/forward", sent))),
                    ("envelope", envelope),
                ])
            }
        };
        Ok(s2o(&out))
    });

    let construct: Subject = Rc::new(|args: &[OJson]| {
        let spec = o2s(&args[0]);
        Ok(s2o(&voxgig_station::construct(&spec, &placeholder_for(&jstr(&spec, "plugin")))))
    });

    let fill: Subject = Rc::new(|args: &[OJson]| {
        let vin = o2s(&args[0]);
        let place = jget(&vin, "place").filter(|p| matches!(p, Json::Map(_))).map(|p| Place {
            at: jstr(p, "in"),
            name: jstr(p, "name"),
            prefix: jstr(p, "prefix"),
        });
        let defurl = text_at(&vin, "defurl");
        let out = voxgig_station::fill(
            place.as_ref(),
            &jstr(&vin, "placeholder"),
            &jstr(&vin, "url"),
            defurl.as_deref(),
            &strings_at(&vin, "headers"),
        );
        let mut shown = vec![("url", jtext(out.url)), ("headers", text_map(out.headers))];
        if let Some(defurl) = out.defurl {
            shown.push(("defurl", jtext(defurl)));
        }
        Ok(s2o(&jobj(shown)))
    });

    let allow: Subject = Rc::new(|args: &[OJson]| {
        let vin = o2s(&args[0]);
        let op = opref(jget(&vin, "op"));
        let method = text_at(&vin, "method");
        Ok(OJson::Str(allow_check(jget(&vin, "allow"), op.as_ref(), method.as_deref()).to_string()))
    });

    let redact: Subject = Rc::new(|args: &[OJson]| {
        let v = o2s(&args[0]);
        let carries = texts_at(&v, "carries");
        let put = placed(
            &jstr(&v, "rung"),
            &jstr(&v, "url"),
            &strings_at(&v, "headers"),
            &jstr(&v, "placeholder"),
            &jstr(&v, "value"),
            carries.as_deref(),
        );
        Ok(s2o(&put.to_json()))
    });

    vec![
        ("secretname", secretname),
        ("placeholder", placeholder),
        ("substitute", substitute),
        ("descriptor", descriptor),
        ("descriptorwarnings", descriptorwarnings),
        ("canonical", canonical),
        ("config", config),
        ("instance", instance),
        ("instanceref", instanceref),
        ("feature", feature),
        ("errors", errors),
        ("event", Rc::new(|args: &[OJson]| Ok(s2o(&events_of(&o2s(&args[0])))))),
        ("inject", Rc::new(|args: &[OJson]| Ok(s2o(&inject_of(&o2s(&args[0])))))),
        ("order", Rc::new(|args: &[OJson]| order_of(&o2s(&args[0])).map(|out| s2o(&out)))),
        ("scrub", Rc::new(|args: &[OJson]| Ok(s2o(&scrub_of(&o2s(&args[0])))))),
        ("solo", Rc::new(|args: &[OJson]| Ok(s2o(&solo_of(&o2s(&args[0])))))),
        ("degrade", degrade),
        ("envelope", envelope),
        ("redact", redact),
        ("construct", construct),
        ("fill", fill),
        ("allow", allow),
    ]
}

#[test]
fn station_conformance() {
    let pack = runpack();

    for (name, subject) in drivers() {
        // A renamed section must not quietly match nothing.
        let set = pack.set(name);
        assert!(
            !matches!(set, OJson::Absent),
            "corpus section missing: {}",
            name
        );
        if let Err(err) = pack.runset(&set, Some(&subject)) {
            panic!("group {}: {}", name, err);
        }
    }
}

#[test]
fn sections_covered() {
    let text = std::fs::read_to_string(specfile()).expect("spec readable");
    let spec = voxgig_sekreto::voxgig_plugin::value::parse(&text).expect("spec parses");

    // `get` returns a Value, not an Option: plugin's value model answers a
    // missing key with Null rather than None (sekreto 43eb579), so the
    // absent case is the match's fall-through, not an `and_then`.
    let sections = match spec.get("primary").get("station") {
        Json::Map(entries) => entries,
        _ => panic!("station: spec has no primary.station"),
    };
    // BTreeMap keys iterate sorted, which is the order the comparison
    // wants on both sides.
    let present: Vec<String> = sections.keys().cloned().collect();

    let mut covered: Vec<String> = drivers()
        .iter()
        .map(|(name, _)| name.to_string())
        .chain(PENDING.iter().map(|(name, _)| name.to_string()))
        .collect();
    covered.sort();

    assert_eq!(
        present, covered,
        "sections in spec/station.json vs sections run or pinned pending"
    );
}

// The one place station's and sekreto's grammars meet (design §5.1): the
// corpus pins secretname -> envkey through sekreto's OWN envkey, never a
// restatement.
fn voxgig_sekreto_envkey(name: &str) -> String {
    voxgig_sekreto::envkey(name, "").expect("valid secret name")
}
