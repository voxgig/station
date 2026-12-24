
use std::any::Any;
use std::cell::RefCell;
use std::collections::BTreeMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Once;

use voxgig_station::attach::base64;
use voxgig_station::{
    bind, block_shape, camelify, canonical_serialize, check_features, check_package, config_scope,
    config_shape, config_shape_json, encode_query_value, find_config_file, jget, jobj, jstr,
    jtext, normalize_config, normalize_descriptor, placeholder_for, provide, provided,
    reset_factories, resolve_order, resolve_profile, validate_config, BindSpec, Body, Call,
    ConfigSource, EventBuffer, Factory, Failure, Json, OpRef, SecretBroker, Station, StationEvent,
    StationOptions, Way, MERGE_SENSITIVE,
};

fn parse(text: &str) -> Json {
    voxgig_sekreto::voxgig_plugin::value::parse(text).expect("json")
}

// A panic payload's text, whether it was a literal (&str) or formatted
// (String).
fn panic_text(payload: &Box<dyn Any + Send>) -> String {
    if let Some(text) = payload.downcast_ref::<String>() {
        return text.clone();
    }
    if let Some(text) = payload.downcast_ref::<&str>() {
        return text.to_string();
    }
    String::new()
}

// A taskpad-shaped embedded config (the descriptor's input).
fn config() -> Json {
    parse(
        r#"{
          "main": { "name": "Taskpad", "slug": "taskpad", "version": "0.0.1", "target": "rust" },
          "feature": { "test": {} },
          "options": { "base": "http://api.test", "auth": { "prefix": "" }, "entity": { "todo": {} } },
          "entity": { "todo": { "fields": [ { "name": "title", "kind": "String" } ],
            "op": { "list": { "points": [ { "method": "GET", "orig": "/api/todo", "parts": ["api", "todo"] } ] } } } }
        }"#,
    )
}

fn station_config(profile_extra: &str) -> Json {
    parse(&format!(
        r#"{{ "station": 1, "profiles": {{ "default": {{
             "secrets": {{ "providers": [ {{ "kind": "memory",
               "values": {{ "TASKPAD_APIKEY": "sekrit-101" }} }} ] }}{}
           }} }} }}"#,
        profile_extra
    ))
}

// A station opened with the default proxy: "auto" reads the token file under
// HOME, so the suite takes a home of its own, lest it attach to a daemon the
// developer runs.
fn isolate_home() {
    static HOME: Once = Once::new();
    HOME.call_once(|| {
        let home = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("unit-home");
        std::fs::create_dir_all(&home).expect("home");
        std::env::set_var("HOME", &home);
        std::env::remove_var("USERPROFILE");
        std::env::remove_var("VOXGIG_STATION_URL");
    });
}

fn opened(opts: StationOptions) -> Rc<Station> {
    isolate_home();
    Station::open(opts)
}

fn created(opts: StationOptions) -> Rc<Station> {
    isolate_home();
    Station::new(opts)
}

fn open_station(config: Json) -> Rc<Station> {
    opened(StationOptions {
        config: ConfigSource::Value(config),
        ..Default::default()
    })
}

fn spec(client: Rc<dyn Any>, names: &[&str]) -> BindSpec {
    BindSpec {
        client,
        config: config(),
        feature_names: names.iter().map(|n| n.to_string()).collect(),
        active_features: jobj(vec![(
            "station",
            jobj(vec![("active", Json::Bool(true))]),
        )]),
        feature_opts: jobj(vec![("active", Json::Bool(true))]),
        options: jobj(vec![]),
    }
}

fn events_of(station: &Station, kind: &str) -> Vec<StationEvent> {
    station
        .events()
        .into_iter()
        .filter(|ev| kind == ev.kind)
        .collect()
}

// --- events -----------------------------------------------------------------

#[test]
fn events_ring_drops_oldest_and_counts() {
    let buffer = EventBuffer::new(Some(2));
    for at in 0..3 {
        buffer.emit(StationEvent {
            t: at,
            kind: "station".to_string(),
            ..Default::default()
        });
    }
    let events = buffer.events();
    assert_eq!(2, events.len(), "ring capped");
    assert_eq!(1, events[0].t, "oldest dropped");
    assert_eq!((2usize, 1i64), buffer.status(), "drop counted");
}

#[test]
fn events_tap_untap_and_panicking_tap_tolerated() {
    let buffer = EventBuffer::new(None);
    let seen: Rc<RefCell<Vec<String>>> = Rc::new(RefCell::new(Vec::new()));
    let sc = seen.clone();
    let id = buffer.tap(Rc::new(move |ev| sc.borrow_mut().push(ev.kind.clone())));
    let _boom = buffer.tap(Rc::new(|_ev| panic!("tap boom")));

    buffer.emit(StationEvent {
        kind: "op".to_string(),
        ..Default::default()
    });
    assert_eq!(vec!["op".to_string()], *seen.borrow(), "tap saw the event");

    buffer.untap(id);
    buffer.emit(StationEvent {
        kind: "http".to_string(),
        ..Default::default()
    });
    assert_eq!(1, seen.borrow().len(), "untapped");
}

// --- secrets ----------------------------------------------------------------

#[test]
fn broker_miss_is_no_value_error_is_error() {
    // A miss: the chain ran and no store had the name (design §5.2).
    let broker = SecretBroker::new(&[parse(r#"{ "kind": "memory", "values": {} }"#)]).unwrap();
    let miss = broker.value("taskpad", "taskpad.apikey").unwrap_err();
    assert_eq!("station_secret_no_value", miss.code);

    // An error: a store that could not answer - never treated as a miss.
    let broker = SecretBroker::new(&[
        parse(r#"{ "kind": "memory", "values": {} }"#),
        parse(r#"{ "kind": "boru", "command": "/definitely/not/a/command" }"#),
    ])
    .unwrap();
    let err = broker.value("taskpad", "taskpad.apikey").unwrap_err();
    assert_eq!("station_secret_error", err.code);
    assert!(
        err.msg.contains("cannot run"),
        "sekreto's message intact: {}",
        err.msg
    );
}

#[test]
fn a_memory_stores_number_is_its_text_and_a_null_falls_through() {
    let config = parse(
        r#"{ "station": 1, "profiles": { "default": { "secrets": { "providers": [
          { "kind": "memory", "values": { "PAD_APIKEY": 1e-7, "ODD_APIKEY": null } },
          { "kind": "memory", "values": { "PAD_APIKEY": "weaker", "ODD_APIKEY": "odd-key" } }
        ] } } } }"#,
    );
    let profile = resolve_profile(Some(&config), "default").expect("a profile");
    let broker = SecretBroker::new(&profile.providers).unwrap();
    assert_eq!("1e-7", broker.value("pad", "pad.apikey").unwrap());
    assert_eq!("odd-key", broker.value("odd", "odd.apikey").unwrap());
    assert_eq!("k=[redacted]", broker.scrub("k=1e-7"));
}

#[test]
fn an_empty_chain_asks_no_store() {
    std::env::set_var("EMPTY_CHAIN_APIKEY", "from-env");
    let config =
        parse(r#"{ "station": 1, "profiles": { "default": { "secrets": { "providers": [] } } } }"#);
    let profile = resolve_profile(Some(&config), "default").expect("a profile");
    let broker = SecretBroker::new(&profile.providers).unwrap();
    let err = broker.value("pad", "empty_chain.apikey").unwrap_err();
    assert_eq!("station_secret_no_value", err.code);
}

#[cfg(unix)]
#[test]
fn a_store_that_cannot_be_read_fails_the_lookup_and_an_absent_one_is_a_miss() {
    use std::os::unix::fs::{symlink, PermissionsExt};

    let dir = std::env::temp_dir().join(format!("station-unread-{}", std::process::id()));
    for at in ["folder/PAD_APIKEY", "folder/.env", "locked/deep"] {
        std::fs::create_dir_all(dir.join(at)).unwrap();
    }
    symlink(dir.join("loop"), dir.join("loop")).unwrap();
    std::fs::write(dir.join("plain"), "").unwrap();
    let mode = |to| std::fs::set_permissions(dir.join("locked"), PermissionsExt::from_mode(to)).unwrap();
    mode(0);

    let mut unread = vec!["loop", "loop/deep", "folder"];
    if !dir.join("locked/deep").exists() {
        unread.extend(["locked", "locked/deep"]); // root enters any folder
    }
    for at in unread.iter().copied().chain(["absent/deep", "plain", "plain/deep"]) {
        let path = dir.join(at).display().to_string();
        for store in [
            format!(r#"{{ "kind": "file", "dir": "{path}" }}"#),
            format!(r#"{{ "kind": "dotenv", "file": "{path}/.env" }}"#),
            format!(r#"{{ "kind": "dotenv", "file": "{path}" }}"#),
        ] {
            let weaker = r#"{ "kind": "memory", "values": { "PAD_APIKEY": "weaker" } }"#;
            let broker = SecretBroker::new(&[parse(&store), parse(weaker)]).unwrap();
            let got = broker.value("pad", "pad.apikey").unwrap_or_else(|err| {
                assert!(err.msg.contains("provider cannot read"), "{}", err.msg);
                err.code.to_string()
            });
            let want = if unread.contains(&at) { "station_secret_error" } else { "weaker" };
            assert_eq!(want, got, "{store}");
        }
    }

    mode(0o700);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn broker_scrub_has_no_length_floor() {
    let broker = SecretBroker::new(&[parse(r#"{ "kind": "memory", "values": {} }"#)]).unwrap();
    broker.hoist("taskpad", "abc");
    assert_eq!("key=[redacted]!", broker.scrub("key=abc!"));
}

#[test]
fn broker_scrub_finds_the_query_encoded_form() {
    let broker = SecretBroker::new(&[parse(r#"{ "kind": "memory", "values": {} }"#)]).unwrap();
    broker.hoist("taskpad", "a b/c");
    assert_eq!(
        "?k=[redacted] [redacted]",
        broker.scrub(&format!("?k={} a b/c", encode_query_value("a b/c")))
    );
}

#[test]
fn broker_scrub_finds_a_held_value_inside_another_values_encoded_form() {
    for held in [["%", "secret!"], ["secret!", "%"]] {
        let broker = SecretBroker::new(&[parse(r#"{ "kind": "memory", "values": {} }"#)]).unwrap();
        for (i, value) in held.iter().enumerate() {
            broker.hoist(&format!("k{}", i), value);
        }
        assert_eq!(
            "token=[redacted]",
            broker.scrub("token=secret%21"),
            "{:?}",
            held
        );
    }
}

#[test]
fn broker_scrub_redacts_overlapping_forms_as_one_span() {
    let broker = SecretBroker::new(&[parse(r#"{ "kind": "memory", "values": {} }"#)]).unwrap();
    broker.hoist("a", "ab!");
    broker.hoist("b", "!c");
    assert_eq!("x=[redacted]&y=[redacted]", broker.scrub("x=ab%21c&y=!c"));
}

#[test]
fn broker_scrub_is_not_hidden_by_sekretos_own_redact() {
    let broker = SecretBroker::new(&[parse(
        r#"{ "kind": "memory", "values": { "SCRUB_APIKEY": "abcd" } }"#,
    )])
    .unwrap();
    assert_eq!("abcd", broker.value("scrub", "scrub.apikey").unwrap());
    broker.hoist("other", "abcd!x");
    assert_eq!("k=[redacted]", broker.scrub("k=abcd%21x"));
}

// --- profile lookup ---------------------------------------------------------

#[test]
fn config_file_lookup_walks_up_to_the_repo_root() {
    let root = std::env::temp_dir().join(format!("station-unit-{}", std::process::id()));
    let sub = root.join("a").join("b");
    std::fs::create_dir_all(&sub).unwrap();
    // A .git marker makes `root` the repo root: the walk must stop there.
    std::fs::create_dir_all(root.join(".git")).unwrap();

    assert_eq!(None, find_config_file(Some(&sub)).filter(|p| p.starts_with(&root)));

    std::fs::write(root.join("station.json"), "{ \"station\": 1 }").unwrap();
    let found = find_config_file(Some(&sub)).expect("found");
    assert_eq!(root.join("station.json"), found);

    std::fs::remove_dir_all(&root).ok();
}

// --- bind() -----------------------------------------------------------------

#[test]
fn bind_without_open_station_is_inert() {
    Station::reset();
    let client: Rc<dyn Any> = Rc::new(());
    assert!(bind(spec(client, &["test", "station"])).is_none());
}

#[test]
fn bind_registers_plants_placeholder_and_dedupes() {
    let station = open_station(station_config(""));
    let client: Rc<dyn Any> = Rc::new(());

    let bound = bind(spec(client.clone(), &["test", "station"])).expect("bound");
    assert_eq!("taskpad", bound.name);

    let construct = events_of(&station, "construct");
    assert_eq!(1, construct.len(), "one construct event");
    assert_eq!(Some("taskpad".to_string()), construct[0].plugin);

    // Same construction, second arrival: inert, not an error.
    assert!(bind(spec(client, &["test", "station"])).is_none());

    // A genuinely second client of the same SDK class: bound twice.
    let other: Rc<dyn Any> = Rc::new(());
    let panicked =
        catch_unwind(AssertUnwindSafe(|| bind(spec(other, &["test", "station"])).map(|_| ())))
            .unwrap_err();
    let text = panic_text(&panicked);
    assert!(
        text.contains("station_bound_twice"),
        "bound-twice code in panic: {}",
        text
    );
    station.close();
    Station::reset();
}

#[test]
fn bind_hoists_a_resident_credential() {
    let station = open_station(station_config(""));
    let client: Rc<dyn Any> = Rc::new(());

    // Construction takes the key out; the registration that names the
    // instance hoists it.
    let built = station.options_for("taskpad", &parse(r#"{ "apikey": "resident-key" }"#));
    assert!(jget(&built, "apikey").is_none(), "the SDK is not handed the key");
    let mut with_resident = spec(client, &["test", "station"]);
    with_resident.feature_opts = feature_entry(jget(&built, "feature"), "station").expect("entry");
    with_resident.options = built;
    let bound = bind(with_resident).expect("bound");

    let warns: Vec<StationEvent> = events_of(&station, "station")
        .into_iter()
        .filter(|ev| {
            format!("{:?}", ev.meta).contains("hoisted")
        })
        .collect();
    assert_eq!(1, warns.len(), "one hoist warning");

    // The hoisted value now scrubs, and injection uses it.
    assert_eq!("[redacted]", station.redact("resident-key"));

    let headers: BTreeMap<String, String> = BTreeMap::from([(
        "authorization".to_string(),
        placeholder_for("taskpad"),
    )]);
    let plan = bound
        .prepare(None, true, "http://api.test/api/todo", &headers)
        .expect("plan");
    assert_eq!(
        Some("resident-key".to_string()),
        plan.headers.and_then(|h| h.get("authorization").cloned()),
        "hoisted value injected"
    );
    station.close();
    Station::reset();
}

#[test]
fn a_construction_record_is_claimed_by_its_own_token_alone() {
    let station = open_station(station_config(""));

    let built = station.options_for("taskpad", &parse(r#"{ "apikey": "resident-key" }"#));
    let entry = feature_entry(jget(&built, "feature"), "station").expect("entry");
    let token = jstr(&entry, "station");
    let (counted, _) = token.rsplit_once('-').expect("a keyed token");

    // A second construction that names the record by its count alone.
    let mut forged = spec(Rc::new(()), &["test", "station"]);
    forged.feature_opts = jobj(vec![
        ("active", Json::Bool(true)),
        ("station", jtext(counted)),
        ("instance", jtext("taskpad")),
    ]);
    bind(forged).expect("bound");
    assert_eq!("resident-key", station.redact("resident-key"), "nothing was hoisted");
    station.close();
    Station::reset();
}

// --- prepare() --------------------------------------------------------------

#[test]
fn prepare_injects_only_when_live() {
    let station = open_station(station_config(""));
    let client: Rc<dyn Any> = Rc::new(());
    let bound = bind(spec(client, &["test", "station"])).expect("bound");

    let headers: BTreeMap<String, String> = BTreeMap::from([
        ("authorization".to_string(), placeholder_for("taskpad")),
        ("x-plain".to_string(), "keep".to_string()),
    ]);

    // Live: the placeholder is swapped for the broker's value, other
    // headers ride through, the input map is untouched.
    let plan = bound
        .prepare(Some("c1".to_string()), true, "http://api.test/api/todo", &headers)
        .expect("plan");
    let injected = plan.headers.expect("injected header set");
    assert_eq!(Some(&"sekrit-101".to_string()), injected.get("authorization"));
    assert_eq!(Some(&"keep".to_string()), injected.get("x-plain"));
    assert_eq!(placeholder_for("taskpad"), headers["authorization"], "input untouched");
    assert!(!plan.manual_redirect, "no hosts policy, no redirect pin");

    // Mock (test) transport: never inject - real credentials must not
    // enter in-memory mock stores (design §3.3).
    let plan = bound
        .prepare(None, false, "http://api.test/api/todo", &headers)
        .expect("plan");
    assert!(plan.headers.is_none(), "no injection into mocks");
    station.close();
    Station::reset();
}

#[test]
fn prepare_places_a_query_credential_and_the_scrub_finds_it() {
    let station = open_station(parse(
        r#"{ "station": 1, "profiles": { "default": {
             "secrets": { "providers": [ { "kind": "memory",
               "values": { "TASKPAD_APIKEY": "tok!en 1" } } ] } } } }"#,
    ));
    let client: Rc<dyn Any> = Rc::new(());
    let bound = bind(spec(client, &["test", "station"])).expect("bound");

    // The URL an SDK generated from an `in: query` security scheme sends.
    let placed = "http://api.test/api/todo?fields=id%2Ctitle&token=%5Bstation%3Ataskpad%5D";
    let plan = bound
        .prepare(None, true, placed, &BTreeMap::new())
        .expect("plan");
    let sent = plan.place(placed);
    assert_eq!(
        "http://api.test/api/todo?fields=id%2Ctitle&token=tok%21en%201",
        sent
    );
    assert_eq!(
        "failed: GET http://api.test/api/todo?fields=id%2Ctitle&token=[redacted]",
        bound.redact(&format!("failed: GET {}", sent)),
        "a transport error quoting the sent URL"
    );

    let mock = bound
        .prepare(None, false, placed, &BTreeMap::new())
        .expect("plan");
    assert_eq!(placed, mock.place(placed), "nothing placed into mocks");

    let events = format!("{:?}", station.events());
    assert!(!events.contains("tok%21en%201") && !events.contains("tok!en 1"));
    station.close();
    Station::reset();
}

#[test]
fn prepare_reports_a_placement_in_either_url() {
    let station = open_station(parse(
        r#"{ "station": 1, "profiles": { "default": {
             "secrets": { "providers": [ { "kind": "memory",
               "values": { "TASKPAD_APIKEY": "tok!en 1" } } ] } } } }"#,
    ));
    let client: Rc<dyn Any> = Rc::new(());
    let bound = bind(spec(client, &["test", "station"])).expect("bound");

    let fullurl = "http://api.test/api/todo";
    let plan = bound
        .prepare(None, true, fullurl, &BTreeMap::new())
        .expect("plan");
    assert_eq!(fullurl, plan.place(fullurl));
    assert!(!plan.placed(), "an unchanged url places nothing");
    plan.place("http://api.test/api/todo?token=%5Bstation%3Ataskpad%5D");
    assert!(
        plan.placed(),
        "the fetchdef's own url carries the credential"
    );

    station.close();
    Station::reset();
}

#[test]
fn prepare_missing_secret_fails_the_op_path() {
    let station = open_station(parse(
        r#"{ "station": 1, "profiles": { "default": {
             "secrets": { "providers": [ { "kind": "memory", "values": {} } ] } } } }"#,
    ));
    let client: Rc<dyn Any> = Rc::new(());
    let bound = bind(spec(client, &["test", "station"])).expect("bound");

    let headers = BTreeMap::new();
    let err = bound
        .prepare(Some("c9".to_string()), true, "http://api.test/api/todo", &headers)
        .unwrap_err();
    assert_eq!("station_secret_no_value", err.code);

    let errs = events_of(&station, "error");
    assert_eq!(1, errs.len(), "one error event");
    assert_eq!(
        Some("station_secret_no_value".to_string()),
        errs[0].err.as_ref().and_then(|e| e.code.clone())
    );
    assert_eq!(Some("c9".to_string()), errs[0].corr, "correlated");
    station.close();
    Station::reset();
}

#[test]
fn prepare_enforces_hosts_policy_and_pins_redirects() {
    let station = open_station(station_config(
        r#", "sdk": { "taskpad": { "policy": { "hosts": ["api.test"] } } }"#,
    ));
    let client: Rc<dyn Any> = Rc::new(());
    let bound = bind(spec(client, &["test", "station"])).expect("bound");
    let headers = BTreeMap::new();

    // On-list: allowed, and redirects come back manual (§8.2 at the seam).
    let plan = bound
        .prepare(None, true, "http://api.test:8080/api/todo", &headers)
        .expect("plan");
    assert!(plan.manual_redirect, "hosts policy pins redirects manual");

    // Off-list: denied before any send.
    let err = bound
        .prepare(None, true, "http://evil.example/api/todo", &headers)
        .unwrap_err();
    assert_eq!("station_host_allow", err.code);

    // The listed host as the userinfo's user name is not the host.
    let err = bound
        .prepare(None, true, "http://api.test:x@evil.example/api/todo", &headers)
        .unwrap_err();
    assert_eq!("station_host_allow", err.code);
    assert!(bound
        .prepare(None, true, "http://u:p@ss@api.test/api/todo", &headers)
        .is_ok());

    // Mock traffic is not policed (live only, like the canonical port).
    assert!(bound
        .prepare(None, false, "http://evil.example/x", &headers)
        .is_ok());
    station.close();
    Station::reset();
}

fn mode_prepare(policy: &str, live: bool) -> (Option<String>, Vec<String>) {
    let station = open_station(station_config(&format!(
        r#", "sdk": {{ "taskpad": {{ "policy": {} }} }}"#,
        policy
    )));
    let client: Rc<dyn Any> = Rc::new(());
    let bound = bind(spec(client, &["test", "station"])).expect("bound");
    let got = bound
        .prepare(None, live, "http://api.test/api/todo", &BTreeMap::new())
        .err()
        .map(|err| {
            if "station_blocked" == err.code {
                assert!(err.msg.contains(r#"mode "block""#), "{}", err.msg);
            }
            err.code
        });
    let codes = events_of(&station, "error")
        .iter()
        .filter_map(|ev| ev.err.as_ref().and_then(|e| e.code.clone()))
        .collect();
    station.close();
    Station::reset();
    (got, codes)
}

#[test]
fn policy_mode_block_refuses_with_its_own_code() {
    for policy in [r#"{ "mode": "block" }"#, r#"{ "mode": "block", "hosts": ["api.test"] }"#] {
        let (got, codes) = mode_prepare(policy, true);
        assert_eq!(Some("station_blocked".to_string()), got, "{}", policy);
        assert_eq!(vec!["station_blocked".to_string()], codes, "{}", policy);
    }
}

#[test]
fn policy_modes_that_need_a_proxy_fail_station_no_proxy() {
    for mode in ["record", "replay", "mock"] {
        let (got, _codes) = mode_prepare(&format!(r#"{{ "mode": "{}" }}"#, mode), true);
        assert_eq!(Some("station_no_proxy".to_string()), got, "{}", mode);
    }
}

#[test]
fn policy_mode_live_or_absent_passes_and_only_live_is_gated() {
    for (policy, live) in [
        (r#"{ "mode": "live" }"#, true),
        (r#"{ "hosts": ["api.test"] }"#, true),
        (r#"{ "mode": "block" }"#, false),
    ] {
        let (got, _codes) = mode_prepare(policy, live);
        assert_eq!(None, got, "{} live={}", policy, live);
    }
}

// An IPv6 host keeps its brackets, and neither a port nor the userinfo, a
// raw `@` in its password among it, reaches the host.
#[test]
fn hosts_policy_compares_the_hostname_url_hostname_reads() {
    let cases = [
        ("[::1]", "http://[::1]:8080/x", true),
        ("[::1]", "http://[::2]:8080/x", false),
        ("api.test", "https://api.test:443/x", true),
        ("api.test", "https://evil.test:443/x", false),
        ("api.test", "https://u:p@ss@api.test/x", true),
        ("api.test", "https://api.test:x@evil.test/x", false),
        ("api.test", "https://API.TEST/x", true),
        ("api.test", "https://EVIL.TEST/x", false),
    ];
    for (host, url, allowed) in cases {
        let station = open_station(station_config(&format!(
            r#", "sdk": {{ "taskpad": {{ "policy": {{ "hosts": ["{}"] }} }} }}"#,
            host
        )));
        let client: Rc<dyn Any> = Rc::new(());
        let bound = bind(spec(client, &["test", "station"])).expect("bound");
        let got = bound
            .prepare(None, true, url, &BTreeMap::new())
            .err()
            .map(|err| err.code);
        let want = if allowed { None } else { Some("station_host_allow".to_string()) };
        assert_eq!(want, got, "{} against {}", host, url);
        station.close();
        Station::reset();
    }
}

#[test]
fn prepare_fails_closed_under_require() {
    Station::reset();
    let station = opened(StationOptions {
        proxy: Some("require".to_string()),
        config: ConfigSource::Value(station_config("")),
        ..Default::default()
    });
    let client: Rc<dyn Any> = Rc::new(());
    let bound = bind(spec(client, &["test", "station"])).expect("bound");

    let err = bound
        .prepare(None, true, "http://api.test/api/todo", &BTreeMap::new())
        .unwrap_err();
    assert_eq!("station_no_proxy", err.code);
    station.close();
    Station::reset();
}

// --- secret-name precedence -------------------------------------------------

#[test]
fn feature_secret_option_beats_profile_beats_default() {
    let station = open_station(parse(
        r#"{ "station": 1, "profiles": { "default": {
             "secrets": { "providers": [ { "kind": "memory", "values": {
               "TASKPAD_APIKEY": "from-default",
               "PROFILE_NAMED": "from-profile",
               "CODE_NAMED": "from-code" } } ] },
             "sdk": { "taskpad": { "secret": "profile.named" } } } } }"#,
    ));
    let client: Rc<dyn Any> = Rc::new(());

    let mut with_code = spec(client, &["test", "station"]);
    with_code.feature_opts = jobj(vec![
        ("active", Json::Bool(true)),
        ("secret", jtext("code.named")),
    ]);
    let bound = bind(with_code).expect("bound");

    let headers: BTreeMap<String, String> = BTreeMap::from([(
        "authorization".to_string(),
        placeholder_for("taskpad"),
    )]);
    let plan = bound
        .prepare(None, true, "http://api.test/x", &headers)
        .expect("plan");
    assert_eq!(
        Some("from-code".to_string()),
        plan.headers.and_then(|h| h.get("authorization").cloned()),
        "the in-code secret option wins"
    );
    station.close();
    Station::reset();
}

// A Basic API, whose credentials are placed as one composite.
fn lob_config() -> Json {
    parse(
        r#"{
          "main": { "name": "Lob", "slug": "lob", "version": "0.0.1", "target": "rust" },
          "feature": { "test": {} },
          "needs": ["username", "password"],
          "schemes": [ { "kind": "basic", "name": "BasicAuth", "needs": ["username", "password"],
            "auth": { "prefix": "Basic" } } ],
          "options": { "base": "http://api.test", "auth": { "prefix": "Basic" }, "entity": { "todo": {} } },
          "entity": { "todo": { "fields": [ { "name": "title", "kind": "String" } ],
            "op": { "list": { "points": [ { "method": "GET", "orig": "/api/todo", "parts": ["api", "todo"] } ] } } } }
        }"#,
    )
}

fn lob_spec(option: Option<Json>) -> BindSpec {
    let mut lob = spec(Rc::new(()), &["test", "station"]);
    lob.config = lob_config();
    if let Some(option) = option {
        lob.feature_opts = jobj(vec![("active", Json::Bool(true)), ("secret", option)]);
    }
    lob
}

#[test]
fn basic_names_both_credentials_by_position_and_the_option_replaces_them_whole() {
    let sent = |secret: &str, option: Option<Json>| {
        Station::reset();
        let station = open_station(parse(&format!(
            r#"{{ "station": 1, "profiles": {{ "default": {{
                 "secrets": {{ "providers": [ {{ "kind": "memory", "values": {{
                   "LOB_USER": "alice", "LOB_PASS": "open sesame", "LOB_ADMIN": "root",
                   "LOB_SECRET": "derived" }} }} ] }},
                 "sdk": {{ "lob": {{ "secret": {} }} }} }} }} }}"#,
            secret
        )));
        let bound = bind(lob_spec(option)).expect("bound");
        let headers = BTreeMap::from([(
            "authorization".to_string(),
            format!("Basic {}", placeholder_for("lob")),
        )]);
        let plan = bound
            .prepare(None, true, "http://api.test/api/todo", &headers)
            .expect("plan");
        let first = station.plugins()[0].secretname.clone();
        station.close();
        Station::reset();
        (first, plan.headers.and_then(|h| h.get("authorization").cloned()))
    };
    let basic = |first: &str, pair: &str| {
        (first.to_string(), Some(format!("Basic {}", base64(pair.as_bytes()))))
    };
    let names = |given: &[&str]| Json::List(given.iter().map(|name| jtext(*name)).collect());

    assert_eq!(basic("lob.user", "alice:open sesame"), sent(r#"["lob.user", "lob.pass"]"#, None));
    assert_eq!(basic("lob.user", "alice:derived"), sent(r#"["lob.user"]"#, None));
    assert_eq!(basic("lob.user", "alice:derived"), sent(r#""lob.user""#, None));
    assert_eq!(
        basic("lob.admin", "root:derived"),
        sent(r#"["lob.user", "lob.pass"]"#, Some(jtext("lob.admin")))
    );
    assert_eq!(
        basic("lob.user", "alice:open sesame"),
        sent(r#"["lob.user", "lob.pass"]"#, Some(jtext("")))
    );
    assert_eq!(
        basic("lob.admin", "root:open sesame"),
        sent(r#""lob.user""#, Some(names(&["lob.admin", "lob.pass"])))
    );
}

#[test]
fn a_station_secret_option_that_is_not_a_name_or_a_list_of_names_fails_construction() {
    let place = "instance \"lob\" feature \"station\" option \"secret\": ";
    for (option, message) in [
        (Json::Num(3.0), format!("station_secret_name: {}secret name rejected by sekreto: 3", place)),
        (
            Json::List(vec![jtext("lob.user"), Json::Num(7.0)]),
            format!("station_secret_name: {}second secret name rejected by sekreto: 7", place),
        ),
        (
            Json::List(vec![jtext("a.b"), jtext("c.d"), jtext("e.f")]),
            format!("station_config_invalid: {}secret lists 3 secret names", place),
        ),
    ] {
        Station::reset();
        let station = open_station(parse(r#"{ "station": 1 }"#));
        let panicked = catch_unwind(AssertUnwindSafe(|| bind(lob_spec(Some(option))).map(|_| ())))
            .expect_err("refused");
        let text = panic_text(&panicked);
        assert!(text.starts_with(&message), "{}", text);
        station.close();
        Station::reset();
    }
}

// --- ambient / lifecycle ----------------------------------------------------

#[test]
fn open_is_idempotent_and_conflicts_loudly() {
    Station::reset();
    let first = opened(StationOptions::no_config());
    let again = opened(StationOptions::no_config());
    assert!(Rc::ptr_eq(&first, &again), "same ambient instance");

    let panicked = catch_unwind(AssertUnwindSafe(|| {
        opened(StationOptions {
            profile: Some("prod".to_string()),
            config: ConfigSource::None,
            ..Default::default()
        });
    }))
    .unwrap_err();
    let text = panic_text(&panicked);
    assert!(
        text.contains("station_open_conflict"),
        "conflict code in panic: {}",
        text
    );
    first.close();
    assert!(Station::current().is_none(), "close drops the ambient");
}

#[test]
fn close_warns_of_a_declared_instance_never_built() {
    let station = open_station(station_config(
        r#", "sdk": { "typod-slug": { "base": "http://x" } }"#,
    ));
    station.close();
    let warns: Vec<String> = events_of(&station, "station")
        .iter()
        .filter_map(|ev| ev.meta.as_ref().map(|meta| jstr(meta, "warn")))
        .filter(|warn| !warn.is_empty())
        .collect();
    assert!(
        warns.contains(&"declared instance \"typod-slug\" was never built".to_string()),
        "typo'd instance warned at close: {:?}",
        warns
    );
    Station::reset();
}

// --- op events --------------------------------------------------------------

#[test]
fn op_events_correlate_with_http_events() {
    let station = open_station(station_config(""));
    let client: Rc<dyn Any> = Rc::new(());
    let bound = bind(spec(client, &["test", "station"])).expect("bound");
    let binding = &bound;

    binding.op_start("CTX1");
    let corr = binding.corr_of("CTX1").expect("corr opened");

    let started = voxgig_station::now_ms();
    binding.done_ok(Some(corr.clone()), "GET", "http://api.test/api/todo", started, 200, 42);
    binding.op_done("CTX1", "todo", "list", "ok");

    let http = events_of(&station, "http");
    let op = events_of(&station, "op");
    assert_eq!(1, http.len());
    assert_eq!(1, op.len());
    assert_eq!(http[0].corr, op[0].corr, "correlated");
    assert_eq!(200, http[0].http.as_ref().unwrap().status);
    assert_eq!("api.test", http[0].http.as_ref().unwrap().host);
    assert_eq!("/api/todo", http[0].http.as_ref().unwrap().path);
    assert_eq!("todo", op[0].op.as_ref().unwrap().entity);
    assert_eq!("list", op[0].op.as_ref().unwrap().op);
    assert_eq!("ok", op[0].op.as_ref().unwrap().outcome);
    assert!(binding.corr_of("CTX1").is_none(), "corr state consumed");
    station.close();
    Station::reset();
}

#[test]
fn http_event_userinfo_runs_to_the_last_at() {
    let cases = [("https://u:p@ss@h/x", "h", "/x")];
    let station = open_station(station_config(""));
    let client: Rc<dyn Any> = Rc::new(());
    let bound = bind(spec(client, &["test", "station"])).expect("bound");
    for (url, _, _) in cases {
        bound
            .done_ok(None, "GET", url, voxgig_station::now_ms(), 200, 0);
    }

    let got: Vec<(String, String)> = events_of(&station, "http")
        .iter()
        .map(|ev| {
            let http = ev.http.as_ref().unwrap();
            (http.host.clone(), http.path.clone())
        })
        .collect();
    let want: Vec<(String, String)> = cases
        .iter()
        .map(|(_, host, path)| (host.to_string(), path.to_string()))
        .collect();
    assert_eq!(want, got);
    station.close();
    Station::reset();
}

#[test]
fn http_event_keeps_no_userinfo_of_a_url_reported_whole() {
    let station = open_station(station_config(""));
    let client: Rc<dyn Any> = Rc::new(());
    let bound = bind(spec(client, &["test", "station"])).expect("bound");
    for url in ["https://u:s3cret@h x/y", "https://u:p@h:99999/x"] {
        bound
            .done_ok(None, "GET", url, voxgig_station::now_ms(), 200, 0);
    }
    for ev in events_of(&station, "http") {
        let http = ev.http.as_ref().unwrap();
        let shown = format!("{} {}", http.host, http.path);
        assert!(!shown.contains("s3cret") && !shown.contains("u:p@"), "{}", shown);
    }
    station.close();
    Station::reset();
}

// --- the shape artifact (design §4.3) ---------------------------------------

// spec/config-shape.json walked up from this crate, the way the corpus
// suite finds spec/station.json.
fn shapefile() -> PathBuf {
    let mut dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    for _step in 0..8 {
        let cand = dir.join("spec").join("config-shape.json");
        if cand.exists() {
            return cand;
        }
        dir = match dir.parent() {
            Some(parent) => parent.to_path_buf(),
            None => break,
        };
    }
    panic!("station: spec not found: config-shape.json");
}

// THE DRIFT GUARD. The shape is DATA, and spec/config-shape.json is the
// copy every port reads - but this crate is published and compiled, so it
// embeds a mirror (src/config-shape.json, written by `make sync-shape`).
// The mirror and the spec must be the same value, or this port is
// validating against a grammar the corpus does not describe.
#[test]
fn config_shape_mirror_matches_the_spec() {
    let text = std::fs::read_to_string(shapefile()).expect("spec shape readable");
    let spec = parse(&text);
    assert_eq!(
        canonical_serialize(&spec),
        canonical_serialize(&config_shape_json()),
        "src/config-shape.json has drifted from spec/config-shape.json - run `make sync-shape`"
    );
}

#[test]
fn config_shape_holds_its_invariants() {
    let shape = config_shape_json();
    let profile = jget(&shape, "profiles")
        .and_then(|p| jget(p, "`$CHILD`"))
        .expect("profiles.$CHILD");

    let api = jget(profile, "api").and_then(|a| jget(a, "`$CHILD`")).expect("api block");
    let sdk = jget(profile, "sdk").and_then(|s| jget(s, "`$CHILD`")).expect("sdk block");
    assert_eq!(
        canonical_serialize(api),
        canonical_serialize(sdk),
        "the api and sdk block specs must be identical"
    );

    // MERGE_SENSITIVE names exactly the block defaults that must not be
    // synthesized before the profile merge, and every one of them has a
    // default to be sensitive about.
    assert_eq!(["active"], MERGE_SENSITIVE);
    let defaults = voxgig_station::block_defaults();
    for key in MERGE_SENSITIVE {
        assert!(
            defaults.iter().any(|(name, _)| *name == key),
            "merge-sensitive key {} has no default",
            key
        );
    }
    // And the other direction: every default that is not a CONTAINER is
    // merge-sensitive. A container merges as empty whether or not it was
    // materialized early; a scalar overwrites.
    for (name, val) in defaults.iter() {
        let container = matches!(val, Json::Map(_) | Json::List(_));
        assert!(
            container || MERGE_SENSITIVE.contains(name),
            "scalar block default {} is not listed in MERGE_SENSITIVE",
            name
        );
    }

    let mut open: Vec<String> = Vec::new();
    findopen(&shape, "", &mut open);
    assert_eq!(
        vec![
            "profiles.`$CHILD`.api.`$CHILD`.feature.`$CHILD`".to_string(),
            "profiles.`$CHILD`.feature.`$CHILD`".to_string(),
            "profiles.`$CHILD`.sdk.`$CHILD`.feature.`$CHILD`".to_string(),
        ],
        open
    );
}

fn findopen(node: &Json, path: &str, out: &mut Vec<String>) {
    match node {
        Json::Map(entries) => {
            if matches!(entries.get("`$OPEN`"), Some(Json::Bool(true))) {
                out.push(path.to_string());
            }
            for (key, val) in entries.iter() {
                let kpath = if path.is_empty() {
                    key.clone()
                } else {
                    format!("{}.{}", path, key)
                };
                findopen(val, &kpath, out);
            }
        }
        Json::List(items) => {
            for (at, item) in items.iter().enumerate() {
                findopen(item, &format!("{}.{}", path, at), out);
            }
        }
        _ => {}
    }
}

// Every validate gets a FRESH DEEP COPY: struct's validate consumes the
// spec it walks, so the second call would otherwise validate against a
// spec the first had already eaten.
#[test]
fn config_shape_is_fresh_on_every_call() {
    let library = parse(r#"{ "station": 1, "profiles": { "default": {
        "sdk": { "solar": { "resolve": "library" } } } } }"#);
    let proxied = parse(r#"{ "station": 1, "profiles": { "default": {
        "sdk": { "solar": { "resolve": "proxy" } } } } }"#);

    assert!(validate_config(&normalize_config(&library)).is_ok(), "first branch");
    assert!(validate_config(&normalize_config(&proxied)).is_ok(), "second branch");
    assert!(validate_config(&normalize_config(&library)).is_ok(), "first branch again");

    // And the shape a caller gets is a value it owns: mutating one has
    // no bearing on the next.
    let _first = config_shape();
    let _second = config_shape();
}

// --- normalize/validate (design §4.2) ---------------------------------------

#[test]
fn normalize_config_leaves_its_input_alone() {
    let raw = parse(r#"{ "station": 1, "profiles": { "default": { "sdk": { "solar": {} } } } }"#);
    let before = canonical_serialize(&raw);
    let out = normalize_config(&raw);
    assert_eq!(before, canonical_serialize(&raw), "the input is untouched");
    assert_ne!(before, canonical_serialize(&out), "the copy carries defaults");
    // A non-map is returned unchanged, for validate to reject by path.
    assert_eq!("7", canonical_serialize(&normalize_config(&Json::Num(7.0))));
}

#[test]
fn validate_config_reports_every_error_at_once() {
    let raw = parse(r#"{ "station": 1, "profiles": { "default": { "sdk": {
        "a": { "bass": 1 }, "b": { "tuba": 2 }, "c": { "oboe": 3 } } } } }"#);
    let err = validate_config(&normalize_config(&raw)).unwrap_err();
    assert_eq!("station_config_invalid", err.code);
    for want in ["sdk.a: bass", "sdk.b: tuba", "sdk.c: oboe"] {
        assert!(err.msg.contains(want), "every error at once: {}", err.msg);
    }
}

// --- the loader that is not here (design §6.3, §5.4) ------------------------

#[test]
fn check_package_takes_only_module_names() {
    assert_eq!("@acme/sdk", check_package("acme", "@acme/sdk").unwrap());
    for bad in [
        "",
        "./local",
        "/abs/path",
        "~/home",
        "https://example.com/sdk",
        "win\\path",
        // The SEGMENT check, which the prefix checks do not imply: this
        // starts with neither `.` nor `/` and would resolve OUT of the
        // named dependency.
        "pkg/../../escape",
    ] {
        let err = check_package("acme", bad).unwrap_err();
        assert_eq!("station_sdk_load", err.code, "rejected: {:?}", bad);
    }
}

#[test]
fn camelify_splits_on_non_alphanumerics() {
    assert_eq!("StripeEu", camelify("stripe-eu"));
    assert_eq!("VoxgigSolardemo", camelify("voxgig_solardemo"));
    assert_eq!("Pad", camelify("pad"));
}

// --- the factory table (design §6.2) ----------------------------------------

// One entry of options.feature, read as a generated SDK reads it: from
// sdkgen's ordered list by name, or from a map by key.
fn feature_entry(feature: Option<&Json>, name: &str) -> Option<Json> {
    match feature {
        Some(Json::List(items)) => items
            .iter()
            .find(|item| matches!(jget(item, "name"), Some(Json::Str(found)) if name == found))
            .cloned(),
        Some(other) => jget(other, name).cloned(),
        None => None,
    }
}

fn feature_list_names(client: &Rc<dyn Any>) -> Vec<String> {
    let options = client.downcast_ref::<RefCell<Json>>().expect("the fake's options").borrow();
    match jget(&options, "feature") {
        Some(Json::List(items)) => items.iter().map(|item| jstr(item, "name")).collect(),
        _ => panic!("the constructor was not handed the list form"),
    }
}

// A generated crate's constructor, as station calls it. It stands in for
// the generated adapter: it BINDS, with the station feature options
// station built - which is where the instance name rides (§7.5).
fn fake_factory() -> Factory {
    Factory {
        construct: Rc::new(|options: &Json| {
            let client: Rc<dyn Any> = Rc::new(RefCell::new(options.clone()));
            let fopts = feature_entry(jget(options, "feature"), "station").unwrap_or(Json::Null);
            let mut bspec = spec(client.clone(), &["test", "station"]);
            bspec.feature_opts = fopts;
            bspec.options = options.clone();
            bind(bspec);
            client
        }),
        config: config(),
    }
}

#[test]
fn provide_is_idempotent_and_conflicts_loudly() {
    reset_factories();
    let factory = fake_factory();
    let first = provide("taskpad", factory.clone()).expect("provided");
    let again = provide("taskpad", factory).expect("same pair is a no-op");
    assert!(Rc::ptr_eq(&first, &again), "one entry, not two");
    assert_eq!(vec!["taskpad".to_string()], provided());

    // The descriptor is normalized AT PROVIDE TIME, so check() can read
    // the feature schema with nothing constructed.
    assert_eq!("taskpad", jstr(&first.descriptor, "slug"));

    let err = match provide("taskpad", fake_factory()) {
        Err(err) => err,
        Ok(_) => panic!("a different factory must conflict"),
    };
    assert_eq!("station_factory_conflict", err.code);
    reset_factories();
}

#[test]
fn the_declared_order_reaches_the_constructor_as_init_order() {
    Station::reset();
    reset_factories();
    let mut factory = fake_factory();
    factory.config = parse(&canonical_serialize(&config()).replace(
        r#""feature":{"test":{}}"#,
        r#""feature":{"ratelimit":{},"retry":{},"test":{}}"#,
    ));
    provide("taskpad", factory).expect("provided");
    let station = open_station(station_config(
        r#", "sdk": { "taskpad": { "feature": { "retry": { "retries": 2 },
             "ratelimit": { "order": { "before": "retry" } } } } }"#,
    ));

    // ratelimit outside retry, so retry initialises first; a map would
    // have been sorted by name by the generated constructor.
    let built = station.sdk("taskpad").expect("built");
    assert_eq!(feature_list_names(&built), ["station", "retry", "ratelimit"]);

    let tuned = station
        .create("taskpad", Some(&parse(r#"{ "feature": { "retry": { "retries": 5 }, "test": {} } }"#)))
        .expect("created");
    assert_eq!(feature_list_names(&tuned), ["test", "station", "retry", "ratelimit"]);
    let options = tuned.downcast_ref::<RefCell<Json>>().expect("options").borrow().clone();
    let retry = feature_entry(jget(&options, "feature"), "retry").expect("retry");
    assert!(matches!(jget(&retry, "retries"), Some(Json::Num(n)) if 5.0 == *n));
    assert!(matches!(jget(&retry, "active"), Some(Json::Bool(true))));

    let listed = station
        .create("taskpad", Some(&parse(r#"{ "feature": [{ "name": "retry", "retries": 7 }] }"#)))
        .expect("created");
    let options = listed.downcast_ref::<RefCell<Json>>().expect("options").borrow().clone();
    let retry = feature_entry(jget(&options, "feature"), "retry").expect("retry");
    assert!(matches!(jget(&retry, "retries"), Some(Json::Num(n)) if 7.0 == *n));
    Station::reset();
    reset_factories();
}

#[test]
fn close_warns_of_what_no_instance_used() {
    Station::reset();
    reset_factories();
    provide("taskpad", fake_factory()).expect("provided");
    let station = open_station(station_config(
        r#", "api": { "taskpad": { "base": "http://s" }, "tsakpad": { "base": "http://t" },
               "pets": {}, "billing": {} },
             "sdk": { "taskpad$eu": {}, "taskpad$us": {}, "taskpad$ca": {},
               "pets$off": { "active": false } }"#,
    ));
    station.sdk("taskpad$eu").expect("built");
    station.create("taskpad$ca", None).expect("created");
    let mut billing = spec(Rc::new(()), &["test", "station"]);
    billing.config = parse(&billing.config.json().replace("taskpad", "billing"));
    bind(billing);

    let before = station.events().len();
    station.close();
    let warns: Vec<String> = station.events()[before..]
        .iter()
        .filter(|ev| "station" == ev.kind)
        .filter_map(|ev| ev.meta.as_ref().map(|meta| jstr(meta, "warn")))
        .filter(|warn| !warn.is_empty())
        .collect();
    assert_eq!(
        vec![
            "declared instance \"taskpad$us\" was never built".to_string(),
            "api block \"tsakpad\" is referenced by no instance".to_string(),
        ],
        warns
    );
    Station::reset();
}

#[test]
fn sdk_caches_create_autotags_and_the_alias_carries_the_block() {
    Station::reset();
    reset_factories();
    provide("taskpad", fake_factory()).expect("provided");
    let station = open_station(station_config(
        r#", "sdk": { "taskpad": { "base": "http://declared", "secret": "declared.name",
             "policy": { "hosts": ["api.test"] } } }"#,
    ));

    let one = station.sdk("taskpad").expect("built");
    let two = station.sdk("taskpad").expect("cached");
    assert!(Rc::ptr_eq(&one, &two), "sdk() caches by name");

    // The construction bound: the registry is keyed by the INSTANCE.
    let live: Vec<String> = station.plugins().iter().map(|p| p.name.clone()).collect();
    assert_eq!(vec!["taskpad".to_string()], live);
    assert_eq!(
        "declared.name",
        station.plugins()[0].secretname,
        "the profile's secret name is stored on the entry"
    );

    // create() is UNCACHED and takes the lowest free integer tag.
    let extra = station.create("taskpad", None).expect("created");
    assert!(!Rc::ptr_eq(&one, &extra), "create() is uncached");
    let mut live: Vec<String> = station.plugins().iter().map(|p| p.name.clone()).collect();
    live.sort();
    assert_eq!(
        vec!["taskpad".to_string(), "taskpad$1".to_string()],
        live,
        "plugins() is exhaustive - an auto-tagged entry is an ordinary one"
    );

    // THE ALIAS CARRIES THE BLOCK, not just the secret: the auto-tagged
    // client keeps its declared instance's hosts allowlist and base.
    assert_eq!("taskpad", station.declared_ref("taskpad$1"));
    assert_eq!(
        "http://declared",
        jstr(&station.block_for("taskpad$1"), "base")
    );
    assert_eq!(
        "declared.name",
        station
            .plugins()
            .iter()
            .find(|p| "taskpad$1" == p.name)
            .expect("tagged entry")
            .secretname,
        "the derived name follows the DECLARED ref, not the assigned tag"
    );

    station.close();
    Station::reset();
    reset_factories();
}

#[test]
fn build_refuses_unknown_inactive_and_factoryless_instances() {
    Station::reset();
    reset_factories();
    let station = open_station(station_config(
        r#", "sdk": { "taskpad": {}, "off": { "active": false } }"#,
    ));

    let err = station.sdk("nope").unwrap_err();
    assert_eq!("station_no_instance", err.code);
    assert!(err.msg.contains("declared: [off, taskpad]"), "{}", err.msg);

    let err = station.sdk("off").unwrap_err();
    assert_eq!("station_instance_inactive", err.code);

    // No factory: the message names the remedy THIS port offers, and
    // says plainly that `package` is not honoured here (§5.4 item 3).
    let err = station.sdk("taskpad").unwrap_err();
    assert_eq!("station_no_factory", err.code);
    assert!(err.msg.contains("Station::provide"), "{}", err.msg);
    assert!(err.msg.contains("`package` is not honoured"), "{}", err.msg);

    station.close();
    Station::reset();
}

// §5.4 item 2: `package` stays in the grammar and is ignored HERE, with
// one warning event per api at open.
#[test]
fn a_configured_package_warns_once_at_open() {
    Station::reset();
    let station = open_station(station_config(
        r#", "api": { "taskpad": { "package": "@acme/taskpad-sdk" } },
            "sdk": { "taskpad": {}, "taskpad$eu": {} }"#,
    ));
    let warns: Vec<StationEvent> = station
        .events()
        .into_iter()
        .filter(|ev| format!("{:?}", ev.meta).contains("`package` is not honoured"))
        .collect();
    assert_eq!(1, warns.len(), "one event per api, at open, once");
    assert_eq!(Some("taskpad".to_string()), warns[0].api);
    station.close();
    Station::reset();
}

// --- features_of (design §8.7) ----------------------------------------------

#[test]
fn features_of_merges_levels_and_records_provenance() {
    Station::reset();
    let station = created(StationOptions {
        config: ConfigSource::Value(parse(
            r#"{ "station": 1, "profiles": { "default": {
                 "feature": { "retry": { "max": 1, "wait": 100 } },
                 "api": { "taskpad": { "feature": { "retry": { "max": 2 } } } },
                 "sdk": { "taskpad$test": { "feature": { "retry": { "max": 3 } } } } } } }"#,
        )),
        ..Default::default()
    });

    let set = station.features_of("taskpad$test").expect("resolved");
    let retry = jget(&set.merged, "retry").expect("retry");
    assert_eq!("3", canonical_serialize(jget(retry, "max").unwrap()));
    assert_eq!("100", canonical_serialize(jget(retry, "wait").unwrap()));
    assert_eq!("default.sdk", set.from["retry"]["max"], "last writer wins");
    assert_eq!("default.feature", set.from["retry"]["wait"]);

    // The implicit `station` row is for ORDERING ONLY: it is in the
    // reported order and never in the merge.
    assert_eq!(vec!["retry".to_string(), "station".to_string()], set.ordered);
    assert!(jget(&set.merged, "station").is_none(), "station is not merged");
    Station::reset();
}

#[test]
fn features_of_composes_the_policy_budget_into_ratelimit() {
    Station::reset();
    let station = created(StationOptions {
        config: ConfigSource::Value(parse(
            r#"{ "station": 1, "profiles": { "default": { "sdk": { "taskpad": {
                 "feature": { "ratelimit": { "spread": true } },
                 "policy": { "budget": { "rps": 5, "concurrency": 2 } } } } } } }"#,
        )),
        ..Default::default()
    });

    let set = station.features_of("taskpad").expect("resolved");
    let rl = jget(&set.merged, "ratelimit").expect("ratelimit");
    assert_eq!("true", canonical_serialize(jget(rl, "active").unwrap()));
    assert_eq!("5", canonical_serialize(jget(rl, "rate").unwrap()));
    assert_eq!("2", canonical_serialize(jget(rl, "burst").unwrap()));
    assert_eq!(
        "true",
        canonical_serialize(jget(rl, "spread").unwrap()),
        "other tuning keys survive beside the policy"
    );
    assert_eq!("policy.budget", set.from["ratelimit"]["rate"]);
    assert_eq!("policy.budget", set.from["ratelimit"]["burst"]);
    Station::reset();
}

// --- §8.5, the descriptor-derived checker -----------------------------------

#[test]
fn check_features_catches_unknown_features_and_options() {
    let sdkconfig = parse(
        r#"{ "main": { "name": "Pad", "slug": "pad" },
             "feature": { "retry": { "options": { "max": 1, "spread": true },
                                     "strict": true } } }"#,
    );
    let (descriptor, _warnings) = normalize_descriptor(&sdkconfig, &Json::Null);

    // The descriptor now CARRIES the option schema (§8.5).
    let features = jget(&descriptor, "features").expect("features");
    let row = match features {
        Json::List(items) => items[0].clone(),
        _ => panic!("features is a list"),
    };
    assert!(jget(&row, "options").is_some(), "options carried");

    let merged = parse(
        r#"{ "nope": {}, "retry": { "active": true, "max": "three", "retires": 5 } }"#,
    );
    let faults = check_features(&merged, &descriptor);
    let codes: Vec<String> = faults.iter().map(|f| f.code.clone()).collect();
    assert_eq!(
        vec![
            "station_feature_unknown".to_string(),
            "station_feature_option".to_string(),
            "station_feature_option".to_string()
        ],
        codes,
        "sorted by feature, then by option key"
    );
    assert!(faults[0].message.contains("it declares [retry]"), "{}", faults[0].message);
    assert!(
        faults[1].message.contains("expects number, but found string"),
        "{}",
        faults[1].message
    );
    assert!(
        faults[2].message.contains("declares no option \"retires\""),
        "{}",
        faults[2].message
    );
    // `active` and `order` are reserved: never options, never faults.
    assert!(faults.iter().all(|f| f.key.as_deref() != Some("active")));
}

#[test]
fn check_features_reads_optspec_and_strict() {
    let sdkconfig = parse(
        r#"{ "main": { "name": "Joplin", "slug": "joplin" },
             "feature": {
               "test": { "options": { "active": false },
                         "optspec": { "entity": "`$MAP`", "net": "`$MAP`" },
                         "strict": false, "transport": "base" },
               "retry": { "options": { "retries": 2 } } } }"#,
    );
    let (descriptor, _warnings) = normalize_descriptor(&sdkconfig, &Json::Null);

    let accepted = parse(
        r#"{ "test": { "active": true, "entity": { "note": {} }, "net": { "offline": true } },
             "retry": { "retires": 5 } }"#,
    );
    assert!(
        check_features(&accepted, &descriptor).is_empty(),
        "optspec keys are declared, and a feature with no strict is open"
    );

    let faults = check_features(&parse(r#"{ "test": { "net": "offline" } }"#), &descriptor);
    assert_eq!(1, faults.len());
    assert!(
        faults[0].message.contains("expects map, but found string"),
        "{}",
        faults[0].message
    );
}

#[test]
fn options_for_hands_a_named_instance_its_declared_options() {
    Station::reset();
    let station = open_station(station_config(
        r#", "sdk": { "notes": { "base": "http://127.0.0.1:9",
             "options": { "headers": { "x-api-version": "2022-06-28" }, "prefix": "/v1" } } }"#,
    ));

    let named = station.options_for("notes", &parse(r#"{ "suffix": ".json" }"#));
    let mut plain = match named {
        Json::Map(entries) => entries,
        _ => panic!("options are a map"),
    };
    plain.remove("feature");
    assert_eq!(
        canonical_serialize(&Json::Map(plain)),
        r#"{"base":"http://127.0.0.1:9","headers":{"x-api-version":"2022-06-28"},"prefix":"/v1","suffix":".json"}"#
    );

    let unnamed = station.options(&parse(r#"{ "suffix": ".json" }"#));
    assert!(jget(&unnamed, "headers").is_none(), "an unnamed call is untouched");
    Station::reset();
}

#[test]
fn options_keeps_the_list_form_with_station_in_its_pinned_place() {
    Station::reset();
    let station = open_station(station_config(
        r#", "sdk": { "taskpad$eu": { "options": { "prefix": "/eu" } } }"#,
    ));
    let entry = |built: &Json, i: usize| -> Json {
        match jget(built, "feature") {
            Some(Json::List(items)) => items[i].clone(),
            _ => panic!("the list form was not kept"),
        }
    };
    let names = |built: &Json| -> Vec<String> {
        match jget(built, "feature") {
            Some(Json::List(items)) => (0..items.len())
                .map(|i| match jget(&entry(built, i), "name") {
                    Some(Json::Str(name)) => name.clone(),
                    _ => "?".to_string(),
                })
                .collect(),
            _ => panic!("the list form was not kept"),
        }
    };

    let bare = station.options(&parse(r#"{ "feature": [{ "name": "retry", "active": true }] }"#));
    assert_eq!(names(&bare), ["station", "retry"]);
    assert!(matches!(jget(&entry(&bare, 0), "active"), Some(Json::Bool(true))));

    let tested = station.options(&parse(
        r#"{ "feature": [{ "name": "test", "active": true }, { "name": "retry", "active": true }] }"#,
    ));
    assert_eq!(names(&tested), ["test", "station", "retry"]);

    let moved = station.options(&parse(
        r#"{ "feature": [{ "name": "retry", "active": true },
             { "name": "station", "instance": "taskpad$eu" }, { "name": "test", "active": true }] }"#,
    ));
    assert_eq!(names(&moved), ["retry", "test", "station"]);
    assert!(
        matches!(jget(&entry(&moved, 2), "instance"), Some(Json::Str(found)) if "taskpad$eu" == found),
        "the caller's station entry is kept"
    );
    assert!(
        matches!(jget(&moved, "prefix"), Some(Json::Str(found)) if "/eu" == found),
        "the instance is read from the list"
    );
    Station::reset();
}

#[test]
fn options_names_the_instance_from_a_top_level_instance_or_as() {
    for named in [r#""instance": "taskpad$eu""#, r#""as": "taskpad$eu""#] {
        Station::reset();
        let station = open_station(station_config(
            r#", "sdk": { "taskpad": { "options": { "headers": { "x-api-version": "1" } } },
                 "taskpad$eu": { "options": { "prefix": "/eu" } } }"#,
        ));
        let built = station.options(&parse(&format!(r#"{{ {}, "suffix": ".json" }}"#, named)));
        let mut sdkopts = match &built {
            Json::Map(entries) => entries.clone(),
            _ => panic!("options are a map"),
        };
        sdkopts.remove("feature");
        assert_eq!(
            canonical_serialize(&Json::Map(sdkopts)),
            r#"{"prefix":"/eu","suffix":".json"}"#,
            "{}",
            named
        );

        let mut bound = spec(Rc::new(0u8), &["test", "station"]);
        bound.feature_opts = jget(&built, "feature")
            .and_then(|feature| jget(feature, "station"))
            .cloned()
            .expect("the station entry");
        bind(bound).expect("bound");
        let names: Vec<String> = station.plugins().iter().map(|p| p.name.clone()).collect();
        assert_eq!(vec!["taskpad$eu".to_string()], names, "{}", named);
    }
    Station::reset();
}

#[test]
fn build_runs_the_feature_check() {
    Station::reset();
    reset_factories();
    provide("taskpad", fake_factory()).expect("provided");
    let station = open_station(station_config(
        r#", "sdk": { "taskpad": { "feature": { "nosuch": { "active": true } } } }"#,
    ));
    let err = station.sdk("taskpad").unwrap_err();
    assert_eq!("station_feature_unknown", err.code);
    assert!(err.msg.contains("no feature \"nosuch\""), "{}", err.msg);
    station.close();
    Station::reset();
    reset_factories();
}

// A factory whose SDK declares a strict retry beside test, and no station
// feature, counting what it constructs.
fn strict_factory(built: Rc<RefCell<usize>>) -> Factory {
    let mut factory = fake_factory();
    let inner = factory.construct.clone();
    factory.construct = Rc::new(move |options: &Json| {
        *built.borrow_mut() += 1;
        inner(options)
    });
    factory.config = parse(&canonical_serialize(&config()).replace(
        r#""feature":{"test":{}}"#,
        r#""feature":{"retry":{"options":{"max":3,"wait":100},"strict":true},"test":{}}"#,
    ));
    factory
}

#[test]
fn create_holds_the_calls_own_order_against_stations_pin() {
    Station::reset();
    reset_factories();
    let built = Rc::new(RefCell::new(0usize));
    let count = built.clone();
    let mut factory = fake_factory();
    let inner = factory.construct.clone();
    factory.construct = Rc::new(move |options: &Json| {
        *count.borrow_mut() += 1;
        inner(options)
    });
    factory.config = parse(&canonical_serialize(&config()).replace(
        r#""feature":{"test":{}}"#,
        r#""feature":{"ratelimit":{},"retry":{},"test":{}}"#,
    ));
    provide("taskpad", factory).expect("provided");
    let station = open_station(station_config(r#", "sdk": { "taskpad": {} }"#));

    for feature in [
        r#"{ "retry": { "order": { "after": "station" } } }"#,
        r#"[{ "name": "ratelimit", "order": { "band": 150 } }]"#,
    ] {
        let err = station
            .create(
                "taskpad",
                Some(&parse(&format!(r#"{{ "feature": {} }}"#, feature))),
            )
            .unwrap_err();
        assert_eq!("station_feature_order", err.code, "{}", feature);
    }
    assert_eq!(0, *built.borrow(), "nothing was constructed");

    let kept = station
        .create(
            "taskpad",
            Some(&parse(
                r#"{ "feature": [{ "name": "retry", "active": true },
                     { "name": "ratelimit", "order": { "before": "station" } }] }"#,
            )),
        )
        .expect("created");
    assert_eq!(feature_list_names(&kept), ["station", "ratelimit", "retry"]);
    station.close();
    Station::reset();
    reset_factories();
}

#[test]
fn create_checks_the_calls_own_features_before_constructing() {
    Station::reset();
    reset_factories();
    let built = Rc::new(RefCell::new(0usize));
    provide("taskpad", strict_factory(built.clone())).expect("provided");
    let station = open_station(station_config(r#", "sdk": { "taskpad$t": {} }"#));

    let err = station
        .create("taskpad$t", Some(&parse(r#"{ "feature": { "ratelimt": { "active": true } } }"#)))
        .unwrap_err();
    assert_eq!("station_feature_unknown", err.code);
    assert!(err.msg.contains("no feature \"ratelimt\""), "{}", err.msg);

    let err = station
        .create("taskpad$t", Some(&parse(r#"{ "feature": [{ "name": "retry", "retires": 5 }] }"#)))
        .unwrap_err();
    assert_eq!("station_feature_option", err.code);
    assert_eq!(0, *built.borrow(), "nothing was constructed");

    // Station's own entry stays outside the check: this SDK declares no
    // station feature, and the call's entry still reaches the constructor.
    let client = station
        .create(
            "taskpad$t",
            Some(&parse(r#"{ "feature": { "station": { "active": true }, "retry": { "max": 2 } } }"#)),
        )
        .expect("created");
    assert_eq!(1, *built.borrow());
    let options = client.downcast_ref::<RefCell<Json>>().expect("options").borrow().clone();
    let retry = feature_entry(jget(&options, "feature"), "retry").expect("retry");
    assert!(matches!(jget(&retry, "max"), Some(Json::Num(n)) if 2.0 == *n));
    station.close();
    Station::reset();
    reset_factories();
}

#[test]
fn features_of_answers_an_auto_tagged_client_from_its_declaration() {
    Station::reset();
    reset_factories();
    provide("taskpad", strict_factory(Rc::new(RefCell::new(0usize)))).expect("provided");
    let station = open_station(station_config(
        r#", "api": { "taskpad": { "feature": { "retry": { "active": true, "max": 1 } } } },
             "sdk": { "taskpad$eu": { "feature": { "retry": { "max": 4 } } } }"#,
    ));

    let client = station.create("taskpad$eu", None).expect("created");
    assert_eq!("taskpad$eu", station.declared_ref("taskpad$1"));
    let options = client.downcast_ref::<RefCell<Json>>().expect("options").borrow().clone();
    let retry = feature_entry(jget(&options, "feature"), "retry").expect("retry");
    assert!(matches!(jget(&retry, "max"), Some(Json::Num(n)) if 4.0 == *n));

    let set = station.features_of("taskpad$1").expect("resolved");
    let retry = jget(&set.merged, "retry").expect("retry");
    assert_eq!("4", canonical_serialize(jget(retry, "max").unwrap()));
    assert_eq!("default.sdk", set.from["retry"]["max"]);
    assert_eq!("default.api", set.from["retry"]["active"]);
    station.close();
    Station::reset();
    reset_factories();
}

// --- instances(), check(), warm() -------------------------------------------

#[test]
fn instances_reports_declared_and_check_constructs_the_active() {
    Station::reset();
    reset_factories();
    provide("taskpad", fake_factory()).expect("provided");
    let station = open_station(station_config(
        r#", "sdk": { "taskpad": {}, "taskpad$off": { "active": false } }"#,
    ));

    let rows = station.instances();
    assert_eq!(2, rows.len(), "one row per DECLARED instance");
    assert_eq!("taskpad", rows[0].name);
    assert!(rows[0].active && !rows[0].live, "declared, not yet live");
    assert!(!rows[1].active, "`active: false` is visible, not hidden");

    let result = station.check();
    assert_eq!(vec!["taskpad".to_string()], result.ok);
    assert!(result.failed.is_empty(), "{:?}", result.failed);
    assert!(station.instances()[0].live, "check() constructed it");

    station.close();
    Station::reset();
    reset_factories();
}

#[test]
fn check_turns_a_deferred_failure_into_one_report() {
    Station::reset();
    reset_factories();
    let station = open_station(station_config(r#", "sdk": { "taskpad": {} }"#));
    let result = station.check();
    assert!(result.ok.is_empty());
    assert_eq!(1, result.failed.len());
    assert_eq!("taskpad", result.failed[0].name);
    assert_eq!("station_no_factory", result.failed[0].code);
    station.close();
    Station::reset();
}

#[test]
fn warm_resolves_declared_names_and_misses_the_rest() {
    Station::reset();
    let station = open_station(parse(
        r#"{ "station": 1, "profiles": { "default": {
             "secrets": { "providers": [ { "kind": "memory", "values": {
               "SHARED_APIKEY": "one-value" } } ] },
             "api": { "taskpad": { "secret": "shared.apikey" } },
             "sdk": { "taskpad": {}, "taskpad$eu": {},
                      "taskpad$off": { "active": false } } } } }"#,
    ));

    let warm = station.warm(None);
    assert_eq!(
        vec!["taskpad".to_string(), "taskpad$eu".to_string()],
        warm.warmed
    );
    assert!(warm.missed.is_empty(), "{:?}", warm.missed);

    // An explicit name is an explicit request - inactive included.
    let warm = station.warm(Some(&["taskpad$off".to_string()]));
    assert_eq!(vec!["taskpad$off".to_string()], warm.warmed);

    // A NAME NOBODY DECLARED IS A MISS, not a lookup: no derived name,
    // no provider call, no `warmed` off a shared api-level credential.
    let warm = station.warm(Some(&["taskpad$prodd".to_string()]));
    assert!(warm.warmed.is_empty());
    assert_eq!(vec!["taskpad$prodd".to_string()], warm.missed);

    station.close();
    Station::reset();
}


#[test]
fn warm_asks_for_the_first_name_a_list_of_secret_names_writes() {
    let warm = |values: &str| {
        Station::reset();
        let station = open_station(parse(&format!(
            r#"{{ "station": 1, "profiles": {{ "default": {{
                 "secrets": {{ "providers": [ {{ "kind": "memory", "values": {{ {} }} }} ] }},
                 "api": {{ "taskpad": {{ "secret": ["shared.key", "shared.pass"] }} }},
                 "sdk": {{ "taskpad$a": {{}}, "taskpad$b": {{ "secret": [] }} }} }} }} }}"#,
            values
        )));
        let out = station.warm(None);
        station.close();
        Station::reset();
        (out.warmed, out.missed)
    };
    let a = vec!["taskpad$a".to_string()];
    let b = vec!["taskpad$b".to_string()];

    assert_eq!((a.clone(), b.clone()), warm(r#""SHARED_KEY": "k""#));
    assert_eq!(
        (vec![], vec!["taskpad$a".to_string(), "taskpad$b".to_string()]),
        warm(r#""SHARED_PASS": "p""#)
    );
    assert_eq!(
        (vec!["taskpad$a".to_string(), "taskpad$b".to_string()], vec![]),
        warm(r#""SHARED_KEY": "k", "TASKPAD_B_APIKEY": "b""#)
    );
}

#[test]
fn warm_answers_a_hoisted_credential_for_its_own_instance_alone() {
    let warm = |values: &str, names: &[&str]| {
        Station::reset();
        let station = open_station(parse(&format!(
            r#"{{ "station": 1, "profiles": {{ "default": {{
                 "secrets": {{ "providers": [ {{ "kind": "memory", "values": {{ {} }} }} ] }},
                 "api": {{ "taskpad": {{ "secret": "shared.key" }} }},
                 "sdk": {{ "taskpad$a": {{}}, "taskpad$b": {{}} }} }} }} }}"#,
            values
        )));
        let built = station.options(&parse(r#"{ "as": "a", "apikey": "sk-resident-a" }"#));
        let mut resident = spec(Rc::new(()), &["test", "station"]);
        resident.feature_opts = feature_entry(jget(&built, "feature"), "station").expect("entry");
        resident.options = built;
        bind(resident).expect("bound");
        let names: Vec<String> = names.iter().map(|n| n.to_string()).collect();
        let out = station.warm(Some(&names));
        station.close();
        Station::reset();
        (out.warmed, out.missed)
    };
    let a = vec!["taskpad$a".to_string()];
    let b = vec!["taskpad$b".to_string()];

    assert_eq!(
        (a.clone(), b.clone()),
        warm("", &["taskpad$a", "taskpad$b"])
    );
    assert_eq!(
        (a.clone(), b.clone()),
        warm("", &["taskpad$b", "taskpad$a"])
    );
    assert_eq!(
        (
            vec!["taskpad$a".to_string(), "taskpad$b".to_string()],
            vec![]
        ),
        warm(r#""SHARED_KEY": "sk-shared""#, &["taskpad$a", "taskpad$b"])
    );
}

#[test]
fn repo_scoped_reads_the_explicit_option_first() {
    Station::reset();
    // An in-code config is repo-scoped by construction...
    let station = created(StationOptions {
        config: ConfigSource::Value(parse(r#"{ "station": 1 }"#)),
        ..Default::default()
    });
    assert!(station.repo_scoped());

    // ...and the EXPLICIT option still wins, which is the precedence bug
    // this order exists to avoid.
    let station = created(StationOptions {
        config: ConfigSource::Value(parse(r#"{ "station": 1 }"#)),
        repo_scoped: Some(false),
        ..Default::default()
    });
    assert!(!station.repo_scoped());

    // With no file anywhere, the scope is 'none' - which is not 'user',
    // so a config that does not exist does not narrow anything.
    let empty = std::env::temp_dir().join(format!("station-scope-{}", std::process::id()));
    std::fs::create_dir_all(&empty).unwrap();
    std::fs::create_dir_all(empty.join(".git")).unwrap();
    assert_eq!("none", config_scope(Some(&empty)));
    std::fs::write(empty.join("station.json"), "{ \"station\": 1 }").unwrap();
    assert_eq!("repo", config_scope(Some(&empty)));
    std::fs::remove_dir_all(&empty).ok();
    Station::reset();
}

// JSON.parse's answers, each text it takes beside JSON.stringify's text of
// what it read.
#[test]
fn a_text_is_json_if_json_parse_takes_it() {
    for (text, out) in [
        ("0", "0"),
        ("-0", "0"),
        ("-1.50", "-1.5"),
        ("1E5", "100000"),
        ("1e+05", "100000"),
        ("0.5e-0", "0.5"),
        ("0e0", "0"),
        ("1e400", "null"),
        ("-1.5e-400", "0"),
        ("9007199254740993.0", "9007199254740992"),
        ("0.1", "0.1"),
        ("1234.5678e-2", "12.345678"),
        ("1.5e99999999999999999999", "null"),
        ("1.25e-99999999999999999999", "0"),
        ("0.0e99999999999999999999", "0"),
        ("\t\r\n null \n", "null"),
        ("[ ]", "[]"),
        ("{\r\n}", "{}"),
        (r#""/* 1 // 2""#, r#""/* 1 // 2""#),
        (r#""\"\\\/\b\f\n\r\t\u00E9""#, r#""\"\\/\b\f\n\r\té""#),
        ("\"\x7f\u{2028}\u{ffff}\"", "\"\x7f\u{2028}\u{ffff}\""),
        (r#""a\u0000b""#, r#""a\u0000b""#),
        (r#"{"a":1,"b":2,"a":3}"#, r#"{"a":3,"b":2}"#),
    ] {
        let read = voxgig_station::parse_config(text, None).expect(text);
        assert_eq!(out, canonical_serialize(&read), "{:?}", text);
    }

    for text in [
        "+1", "01", "-01", "00", "1.", ".5", "-.5", "1.e5", "1e", "1e+", "1e+-5", "1e5.5", "-",
        "--1", "1-2", "1.2.3", "0x10", "1_000", "1,5", "NaN", "Infinity", "-Infinity", "nul",
        "nulls", "True", "\"a\tb\"", "\"a\nb\"", "\"a\r\nb\"", "\"\0\"", "\"\x1f\"", r#""\v""#,
        r#""\x41""#, r#""\'""#, r#""\0""#, r#""\u12""#, r#""\u12G4""#, r#""\u+123""#, r#""\u 123""#,
        r#""a"#, r#""\""#, "'a'", "[1,]", "[,1]", "[1 2]", "[1", "[1}", r#"{"a":1,}"#, "{,}",
        r#"{"a":}"#, r#"{"a"}"#, r#"{"a" 1}"#, "{a:1}", "{1:2}", "1 // c", "/* c */1", "1 1",
        "\u{a0}1", "\x0b1", "\u{feff}1", "1\0", "", " ",
    ] {
        match voxgig_station::parse_config(text, None) {
            Err(err) => assert_eq!("station_config_invalid", err.code, "{:?}", text),
            Ok(read) => panic!("took {:?} as {}", text, canonical_serialize(&read)),
        }
    }
}

// A station.json that will not parse names the FILE, rather than letting
// a parser error escape open().
#[test]
fn a_malformed_config_file_names_itself() {
    let dir = std::env::temp_dir().join(format!("station-bad-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::create_dir_all(dir.join(".git")).unwrap();
    std::fs::write(dir.join("station.json"), "{ nope").unwrap();

    let err = voxgig_station::load_config(Some(&dir)).unwrap_err();
    assert_eq!("station_config_invalid", err.code);
    assert!(err.msg.contains("station.json"), "{}", err.msg);
    assert!(err.msg.contains("not valid JSON"), "{}", err.msg);

    std::fs::remove_dir_all(&dir).ok();
}

#[test]
fn an_unpaired_surrogate_escape_is_refused() {
    let dir = std::env::temp_dir().join(format!("station-surrogate-{}", std::process::id()));
    std::fs::create_dir_all(dir.join(".git")).unwrap();
    let file = dir.join("station.json");
    std::fs::write(&file, r#"{ "station": 1, "profiles": { "x\ud800": {} } }"#).unwrap();

    let err = voxgig_station::load_config(Some(&dir)).unwrap_err();
    assert_eq!("station_config_invalid", err.code);
    assert_eq!(
        format!(
            r#"station.json at {} has an unpaired surrogate escape in "x\ud800""#,
            file.display()
        ),
        err.msg
    );

    std::fs::remove_dir_all(&dir).ok();
}

// The corpus is JSON text, so it cannot carry these bytes.
#[test]
fn station_json_is_read_as_utf8_and_refused_when_it_is_not() {
    let dir = std::env::temp_dir().join(format!("station-utf8-{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("temp dir");
    let file = dir.join("station.json");
    let doc = |note: &[u8]| -> Vec<u8> {
        let mut out = br#"{ "station": 1, "profiles": { "default": { "sdk": { "joplin": { "options": { "note": ""#.to_vec();
        out.extend_from_slice(note);
        out.extend_from_slice(br#"" } } } } } }"#);
        out
    };

    std::fs::write(&file, doc("\u{e9}\u{1F600}".as_bytes())).expect("write");
    let config = voxgig_station::load_config(Some(&dir)).expect("loaded").expect("found");
    let note = jget(&config, "profiles")
        .and_then(|p| jget(p, "default"))
        .and_then(|p| jget(p, "sdk"))
        .and_then(|p| jget(p, "joplin"))
        .and_then(|p| jget(p, "options"))
        .and_then(|p| jget(p, "note"));
    assert!(matches!(note, Some(Json::Str(found)) if "\u{e9}\u{1F600}" == found));

    let not_utf8: [(&str, &[u8]); 5] = [
        ("stray", &[0xe9]),
        ("overlong", &[0xc0, 0xaf]),
        ("surrogate", &[0xed, 0xa0, 0x80]),
        ("outofrange", &[0xf4, 0x90, 0x80, 0x80]),
        ("truncated", &[0xf0, 0x9f, 0x98]),
    ];
    for (shape, bytes) in not_utf8 {
        std::fs::write(&file, doc(bytes)).expect("write");
        let err = voxgig_station::load_config(Some(&dir)).expect_err(shape);
        assert_eq!("station_config_invalid", err.code, "{}", shape);
        assert_eq!(format!("station.json at {} is not UTF-8", file.display()), err.msg, "{}", shape);
    }

    let mut bom = vec![0xef, 0xbb, 0xbf];
    bom.extend(doc(b"ok"));
    std::fs::write(&file, bom).expect("write");
    let err = voxgig_station::load_config(Some(&dir)).expect_err("refused");
    assert!(err.msg.contains(" is not valid JSON: "), "{}", err.msg);
    let _ = std::fs::remove_dir_all(&dir);
}

// --- the fleet view (design §8.7) -------------------------------------------

#[test]
fn features_view_narrows_rows_to_the_named_feature() {
    Station::reset();
    let station = created(StationOptions {
        config: ConfigSource::Value(parse(
            r#"{ "station": 1, "profiles": { "default": { "sdk": {
                 "pad": { "feature": { "debug": { "level": 2 }, "retry": {} } },
                 "pad$eu": { "feature": { "retry": {} } },
                 "other": { "feature": { "debug": { "level": 9 } } } } } } }"#,
        )),
        ..Default::default()
    });

    // No filter: one row per declared instance.
    assert_eq!(3, station.features(None).expect("all").len());

    // The string shorthand is loose - "this instance or this api".
    let rows = station
        .features(Some(&voxgig_station::loose_filter("pad")))
        .expect("loose");
    let names: Vec<String> = rows.iter().map(|r| r.instance.clone()).collect();
    assert_eq!(vec!["pad".to_string(), "pad$eu".to_string()], names);

    // A `feature` filter narrows the ROWS, and each row's contents:
    // "where is debug on, and with what".
    let rows = station
        .features(Some(&voxgig_station::FeatureFilter {
            feature: Some("debug".to_string()),
            ..Default::default()
        }))
        .expect("by feature");
    let names: Vec<String> = rows.iter().map(|r| r.instance.clone()).collect();
    assert_eq!(vec!["other".to_string(), "pad".to_string()], names);
    assert_eq!(vec!["debug".to_string()], rows[1].ordered);
    assert!(
        jget(&rows[1].merged, "retry").is_none(),
        "the row is narrowed to the named feature"
    );
    assert_eq!("default.sdk", rows[1].from["debug"]["level"]);
    Station::reset();
}


#[test]
fn binding_refuses_what_the_allowlist_denies() {
    Station::reset();
    let station = open_station(station_config(
        r#", "sdk": { "taskpad": { "policy": { "allow": {
             "op": ["list", "load"], "method": ["GET"] } } } }"#,
    ));
    let client: Rc<dyn Any> = Rc::new(());
    let bound = bind(spec(client, &["test", "station"])).expect("bound");
    let op = |entity: Option<&str>, name: &str| OpRef {
        entity: entity.map(str::to_string),
        name: name.to_string(),
        action: None,
    };

    // At PrePoint, an entity operation alone: raw access waits for its request.
    bound.op_start("CTX1");
    let err = bound.refused("CTX1", Some(&op(Some("todo"), "create"))).expect("refused");
    assert_eq!("station_op_allow", err.code);
    assert_eq!(
        "station_op_allow: operation \"todo.create\" denied by the allow.op policy of plugin \"taskpad\"",
        err.message()
    );
    assert!(bound.refused("CTX1", Some(&op(Some("todo"), "list"))).is_none());
    assert!(bound.refused("CTX1", Some(&op(None, "direct"))).is_none());
    let errs = events_of(&station, "error");
    assert_eq!(1, errs.len(), "one error event");
    assert_eq!(bound.corr_of("CTX1"), errs[0].corr, "correlated");

    // At the transport, every request, in every mode.
    let headers = BTreeMap::new();
    let raw = op(None, "direct");
    for (live, method, want) in [
        (true, "POST", "station_op_allow"),
        (false, "POST", "station_op_allow"),
    ] {
        let call = Call {
            live,
            fullurl: "http://api.test/api/todo",
            defurl: None,
            method,
            headers: &headers,
            body: Body::None,
            op: Some(&raw),
        };
        match bound.send(None, &call) {
            Way::Failed(Failure::Station(err)) => assert_eq!(want, err.code),
            _ => panic!("refused"),
        }
    }
    let call = Call {
        live: false,
        fullurl: "http://api.test/api/todo",
        defurl: None,
        method: "DELETE",
        headers: &headers,
        body: Body::None,
        op: None,
    };
    match bound.send(None, &call) {
        Way::Failed(Failure::Station(err)) => assert_eq!("station_method_allow", err.code),
        _ => panic!("refused"),
    }

    station.close();
    Station::reset();
}

// A tagged instance reads ITS OWN block, not the wider api-level one -
// the §6.4 rule that kept a declared allowlist from being lost.
#[test]
fn block_for_prefers_the_declared_instance_over_the_api() {
    Station::reset();
    let station = created(StationOptions {
        config: ConfigSource::Value(parse(
            r#"{ "station": 1, "profiles": { "default": {
                 "api": { "pad": { "base": "http://api", "policy": { "hosts": ["wide.test"] } } },
                 "sdk": { "pad$eu": { "policy": { "hosts": ["eu.test"] } } } } } }"#,
        )),
        ..Default::default()
    });

    // Declared: its own block, with the api defaults merged under it.
    let block = station.block_for("pad$eu");
    assert_eq!("http://api", jstr(&block, "base"));
    assert_eq!(
        "[\"eu.test\"]",
        canonical_serialize(jget(jget(&block, "policy").unwrap(), "hosts").unwrap())
    );

    // Never declared - an imperative instance still gets the api block.
    let block = station.block_for("pad$adhoc");
    assert_eq!("http://api", jstr(&block, "base"));
    assert_eq!(
        "[\"wide.test\"]",
        canonical_serialize(jget(jget(&block, "policy").unwrap(), "hosts").unwrap())
    );
    Station::reset();
}

fn declared(names: &[&str]) -> Vec<String> {
    names.iter().map(|name| name.to_string()).collect()
}

fn ordered_names(merged: &str, names: &[&str]) -> Vec<String> {
    resolve_order(&parse(merged), &declared(names))
        .expect("an order")
        .into_iter()
        .map(|row| row.name)
        .collect()
}

#[test]
fn plugin_a_name_outside_the_ref_grammar_orders_like_any_other() {
    assert_eq!(
        ordered_names(
            r#"{ "two words": { "order": { "after": "Cache!" } }, "Cache!": {},
                 "retry": { "order": { "before": "two words" } } }"#,
            &["two words", "Cache!", "retry"],
        ),
        ["Cache!", "retry", "two words"]
    );

    // A constraint names one feature, and not every ref that shares its name.
    assert_eq!(
        ordered_names(
            r#"{ "cache$eu": {}, "log": { "order": { "before": "cache" } }, "cache": {} }"#,
            &["cache$eu", "log", "cache"],
        ),
        ["cache$eu", "log", "cache"]
    );

    let err = resolve_order(
        &parse(r#"{ "x y": { "order": { "after": "z!" } }, "z!": { "order": { "after": "x y" } } }"#),
        &declared(&["x y", "z!"]),
    )
    .expect_err("a cycle");
    assert_eq!("station_feature_order", err.code);
    assert_eq!(
        "feature ordering constraints form a cycle among [x y, z!]",
        err.msg
    );
}

#[test]
fn plugin_a_band_orders_by_its_value_and_keeps_it() {
    let mut merged = parse(
        r#"{ "test": {}, "station": {}, "log": {}, "trace": { "order": { "band": 0 } },
             "retry": { "order": { "band": 0.5 } }, "cache": { "order": { "band": -3 } },
             "flat": { "order": { "band": 0.0 } }, "soon": { "order": { "band": 0.3 } },
             "far": { "order": { "band": 1e12 } } }"#,
    );
    let band = |num: f64| jobj(vec![("order", jobj(vec![("band", Json::Num(num))]))]);
    merged.set("late", band(0.1 + 0.2));
    merged.set("minus", band(-0.0));

    let rows = resolve_order(
        &merged,
        &declared(&[
            "far", "test", "station", "retry", "late", "soon", "trace", "minus", "flat", "log",
            "cache",
        ]),
    )
    .expect("an order");
    let got: Vec<(&str, f64)> = rows.iter().map(|row| (row.name.as_str(), row.band)).collect();
    assert_eq!(
        got,
        [
            ("cache", -3.0),
            ("trace", 0.0),
            ("minus", 0.0),
            ("flat", 0.0),
            ("log", 0.0),
            ("soon", 0.3),
            ("late", 0.1 + 0.2),
            ("retry", 0.5),
            ("station", 100.0),
            ("test", 200.0),
            ("far", 1e12),
        ]
    );
    assert!(rows[2].band.is_sign_negative(), "minus keeps its own zero");
    assert!(rows[5].band < rows[6].band, "0.3 is below 0.1 + 0.2");
}

#[test]
fn plugin_a_feature_freed_late_takes_its_declared_place() {
    // `first` waits for `early`, then goes ahead of `second`, declared after it.
    assert_eq!(
        ordered_names(
            r#"{ "first": { "order": { "after": "early" } }, "second": {},
                 "early": { "order": { "band": -1 } } }"#,
            &["first", "second", "early"],
        ),
        ["early", "first", "second"]
    );

    let names: Vec<String> = (0..12).map(|i| format!("n{}", i)).collect();
    let merged = Json::Map(
        names
            .iter()
            .map(|name| (name.clone(), Json::Map(BTreeMap::new())))
            .collect(),
    );
    let rows = resolve_order(&merged, &names).expect("an order");
    assert_eq!(names, rows.into_iter().map(|row| row.name).collect::<Vec<_>>());
}

struct Greeter {
    name: &'static str,
}

impl Greeter {
    fn hello(&self) -> String {
        format!("hi {}", self.name)
    }
}

#[test]
fn plugin_a_code_supplied_block_hands_the_sdk_its_values_as_given() {
    Station::reset();
    reset_factories();
    provide("taskpad", fake_factory()).expect("provided");

    let agent: Rc<dyn Any> = Rc::new(Greeter { name: "live" });
    let base: Rc<dyn Any> = Rc::new(Greeter { name: "base" });
    let count: Rc<dyn Any> = Rc::new(RefCell::new(0usize));
    let options = |entries: Vec<(&str, Json)>| jobj(vec![("options", jobj(entries))]);
    let config = jobj(vec![
        ("station", Json::Num(1.0)),
        (
            "profiles",
            jobj(vec![
                (
                    "default",
                    jobj(vec![(
                        "api",
                        jobj(vec![("taskpad", options(vec![("agent", Json::Opaque(base))]))]),
                    )]),
                ),
                (
                    "live",
                    jobj(vec![(
                        "sdk",
                        jobj(vec![(
                            "taskpad",
                            options(vec![
                                ("agent", Json::Opaque(agent.clone())),
                                ("count", Json::Opaque(count.clone())),
                                ("nested", jobj(vec![("agent", Json::Opaque(agent.clone()))])),
                            ]),
                        )]),
                    )]),
                ),
            ]),
        ),
    ]);

    let station = created(StationOptions {
        config: ConfigSource::Value(config),
        profile: Some("live".to_string()),
        ..Default::default()
    });
    let client = station.sdk("taskpad").expect("built");
    let got = client.downcast_ref::<RefCell<Json>>().expect("options").borrow().clone();

    let handed = |val: Option<&Json>| match val {
        Some(Json::Opaque(found)) => found.clone(),
        other => panic!("not the object given: {:?}", other),
    };
    let got_agent = handed(jget(&got, "agent"));
    assert!(Rc::ptr_eq(&agent, &got_agent), "the overlay's agent, itself");
    assert_eq!(
        "hi live",
        got_agent.downcast_ref::<Greeter>().expect("a greeter").hello()
    );
    assert!(Rc::ptr_eq(
        &agent,
        &handed(jget(&got, "nested").and_then(|nested| jget(nested, "agent")))
    ));

    let got_count = handed(jget(&got, "count"));
    *got_count.downcast_ref::<RefCell<usize>>().expect("a counter").borrow_mut() += 1;
    assert_eq!(1, *count.downcast_ref::<RefCell<usize>>().expect("a counter").borrow());

    Station::reset();
    reset_factories();
}

#[test]
fn plugin_a_profile_resolved_without_validation_refuses_a_key_no_ref_can_be() {
    for (kind, key) in [("sdk", "bad key"), ("api", "a b")] {
        let config = parse(&format!(
            r#"{{ "station": 1, "profiles": {{ "default": {{ "{}": {{ "{}": {{}} }} }} }} }}"#,
            kind, key
        ));
        let err = resolve_profile(Some(&config), "default").expect_err("a refusal");
        assert_eq!("station_instance_api", err.code);
        let want = format!("profile \"default\" {} \"{}\"", kind, key);
        assert!(err.msg.starts_with(&want), "{}", err.msg);
    }
}

// Whether a shape node admits a map: `$MAP`, a literal map, or a `$NOF`
// with such an alternative.
fn mapish(node: &Json) -> bool {
    match node {
        Json::Str(text) => "`$MAP`" == text,
        Json::Map(_) => true,
        Json::List(items) => {
            matches!(items.first(), Some(Json::Str(head)) if "`$NOF`" == head)
                && items.iter().skip(2).any(mapish)
        }
        _ => false,
    }
}

#[test]
fn plugin_every_map_valued_block_key_replaces_and_only_those() {
    let shape = parse(&std::fs::read_to_string(shapefile()).expect("spec shape readable"));
    let block = ["profiles", "`$CHILD`", "sdk", "`$CHILD`"]
        .iter()
        .fold(&shape, |node, key| jget(node, key).expect("a shape node"));
    let want: Vec<String> = match block {
        Json::Map(entries) => entries
            .iter()
            .filter(|(_, node)| mapish(node))
            .map(|(key, _)| key.clone())
            .collect(),
        _ => panic!("the block shape is a map"),
    };

    // Plugin merges a map deeply unless the shape says otherwise, so a
    // map-valued key missing here would widen an overlay silently.
    let got = match block_shape() {
        Json::Map(entries) => entries,
        _ => panic!("the shape is a map"),
    };
    assert_eq!(want, got.keys().cloned().collect::<Vec<_>>());
    for (key, directive) in got.iter() {
        assert_eq!(r#"{"$MERGE":"replace"}"#, canonical_serialize(directive), "{}", key);
    }
}

// Each text is node's JSON.stringify of the number, or its String().
#[test]
fn canonical_a_number_is_written_as_the_canonical_writes_it() {
    let cases = [
        (9223372036854775807.0, "9223372036854776000"),
        (-9223372036854775808.0, "-9223372036854776000"),
        (9007199254740991.0, "9007199254740991"),
        (4611686018427387904.0, "4611686018427388000"),
        (18446744073709551615.0, "18446744073709552000"),
        (1e19, "10000000000000000000"),
        (1e20, "100000000000000000000"),
        (1e21, "1e+21"),
        (9.5e21, "9.5e+21"),
        (1.5e300, "1.5e+300"),
        (f64::MAX, "1.7976931348623157e+308"),
        (5e-324, "5e-324"),
        (2f64.powi(-44), "5.684341886080802e-14"),
        (2f64.powi(-25), "2.9802322387695312e-8"),
        (82575135323620.125, "82575135323620.12"),
        (1e-7, "1e-7"),
        (-2.5e-10, "-2.5e-10"),
        (0.000001, "0.000001"),
        (0.1 + 0.2, "0.30000000000000004"),
        (123456.789, "123456.789"),
        (-123.456, "-123.456"),
        (1.5, "1.5"),
        (100.0, "100"),
        (0.0, "0"),
        (-0.0, "0"),
        (f64::INFINITY, "null"),
        (f64::NEG_INFINITY, "null"),
        (f64::NAN, "null"),
        (((1u64 << 53) + 1) as f64, "9007199254740992"),
        (i64::MAX as f64, "9223372036854776000"),
    ];
    for (num, text) in cases {
        assert_eq!(text, canonical_serialize(&Json::Num(num)), "{}", text);
    }

    let doc = voxgig_station::profile::parse_config(
        r#"{ "least": 5e-324, "limit": 9223372036854775807, "over": 1e400,
             "past": 18446744073709551615, "huge": 99999999999999999999999 }"#,
        None,
    )
    .expect("a document");
    assert_eq!(
        r#"{"huge":1e+23,"least":5e-324,"limit":9223372036854776000,"over":null,"past":18446744073709552000}"#,
        canonical_serialize(&doc)
    );

    // A header's number and the link's version.
    let strings = [
        (f64::INFINITY, "Infinity"),
        (f64::NEG_INFINITY, "-Infinity"),
        (f64::NAN, "NaN"),
        (2f64.powi(63), "9223372036854776000"),
        (0.1 + 0.2, "0.30000000000000004"),
        (1234567.5, "1234567.5"),
        (1e21, "1e+21"),
        (100.0, "100"),
        (2f64.powi(-25), "2.9802322387695312e-8"),
        (82575135323620.125, "82575135323620.12"),
    ];
    for (num, text) in strings {
        assert_eq!(text, voxgig_station::jsonx::js_string(&Json::Num(num)), "header {}", text);
    }

    let (descriptor, _warnings) = normalize_descriptor(
        &parse(
            r#"{ "main": { "name": "Pad", "slug": "pad", "version": 100.0, "target": 1e21 },
                 "options": { "server": { "port": 9223372036854775808 } } }"#,
        ),
        &Json::Null,
    );
    let server = match jget(&descriptor, "server") {
        Some(Json::List(items)) => items[0].clone(),
        _ => panic!("a server list"),
    };
    assert_eq!(
        ["100", "1e+21", "9223372036854776000"],
        [jstr(&descriptor, "version"), jstr(&descriptor, "target"), jstr(&server, "value")]
    );
}
