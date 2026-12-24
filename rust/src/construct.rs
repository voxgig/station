//! What station hands an SDK's constructor (design §3.6, the `construct`
//! corpus section). Nothing is written into an SDK's options after this.
//! A port of typescript/src/construct.ts, which is canonical.

use std::collections::{BTreeMap, BTreeSet};

use voxgig_sekreto::voxgig_plugin::value::Value as Json;

use crate::jsonx::{jget, jlist, jobj, js_string, jstr, jtext};

/// The names any sdkgen SDK has used for a credential option.
pub const CREDENTIAL_OPTIONS: [&str; 5] = ["apikey", "token", "username", "password", "secret"];

pub struct Stripped {
    pub options: Json,
    pub calleropts: Json,
    /// Every credential option taken out, whatever its value.
    pub taken: BTreeMap<String, Json>,
}

pub struct Classified {
    pub hoisted: BTreeMap<String, String>,
    pub dropped: Vec<String>,
    pub kept: Vec<String>,
}

/// Where the transport wrap puts the placeholder the SDK did not.
#[derive(Clone, Debug, PartialEq)]
pub struct Place {
    /// The corpus's `in`: `header`, `query` or `cookie`.
    pub at: String,
    pub name: String,
    pub prefix: String,
}

impl Place {
    pub fn to_json(&self) -> Json {
        jobj(vec![
            ("in", jtext(self.at.clone())),
            ("name", jtext(self.name.clone())),
            ("prefix", jtext(self.prefix.clone())),
        ])
    }
}

fn active(auth: Option<&Json>) -> bool {
    matches!(auth.and_then(|a| jget(a, "active")), Some(Json::Bool(true)))
}

fn kind(auth: Option<&Json>) -> String {
    auth.map(|a| jstr(a, "kind")).unwrap_or_default()
}

pub fn credential_options(auth: Option<&Json>) -> Vec<String> {
    match auth {
        Some(found) if active(auth) => jlist(found, "credential")
            .map(|items| items.iter().map(|c| jstr(c, "option")).collect())
            .unwrap_or_default(),
        _ => Vec::new(),
    }
}

/// Auth is switched off where the options' `auth` is null or not active.
pub fn switched_off(opts: &Json) -> bool {
    match jget(opts, "auth") {
        Some(Json::Null) => true,
        Some(own @ Json::Map(_)) => matches!(jget(own, "active"), Some(Json::Bool(false))),
        _ => false,
    }
}

fn keys(name: &str) -> Vec<&str> {
    name.split('.').collect()
}

/// The credential options taken out of `opts`, the options without them,
/// and, for a known API key or bearer token, the placeholder at each.
pub fn strip(auth: Option<&Json>, known: bool, opts: &Json, placeholder: &str) -> Stripped {
    let ids = credential_options(auth);
    let signs = "hmac" == kind(auth);
    let fixed = CREDENTIAL_OPTIONS.iter().map(|name| name.to_string());
    let names: Vec<String> = if known {
        let all: BTreeSet<String> = fixed.chain(ids.iter().cloned()).collect();
        all.into_iter()
            .filter(|name| !(signs && ids.contains(name)))
            .collect()
    } else {
        fixed.collect()
    };

    let mut options = match opts {
        Json::Map(_) => opts.clone(),
        _ => Json::Map(BTreeMap::new()),
    };
    let mut taken = BTreeMap::new();
    for name in &names {
        if let Some(value) = take_out(&mut options, &keys(name)) {
            taken.insert(name.clone(), value);
        }
    }

    let mut calleropts = options.clone();
    let mut callers: Vec<String> = CREDENTIAL_OPTIONS.iter().map(|name| name.to_string()).collect();
    callers.push("key".to_string());
    if known {
        callers.extend(ids.iter().cloned());
    }
    for name in &callers {
        take_out(&mut calleropts, &keys(name));
    }

    let held = kind(auth);
    if known && active(auth) && !switched_off(opts) && ("apikey" == held || "bearer" == held) {
        for id in &ids {
            put_in(&mut options, &keys(id), jtext(placeholder));
        }
    }

    Stripped {
        options,
        calleropts,
        taken,
    }
}

pub fn rung_of(auth: Option<&Json>, switched: bool, resolve: &str) -> &'static str {
    if !active(auth) || "hmac" == kind(auth) || switched {
        return "none";
    }
    if "proxy" == resolve {
        "R2"
    } else {
        "R1"
    }
}

/// What became of the values construction took out, once the instance's
/// auth is known, and which credential options the SDK still holds.
pub fn classify(
    auth: Option<&Json>,
    taken: &BTreeMap<String, Json>,
    options: &Json,
    placeholder: &str,
    rung: &str,
) -> Classified {
    let ids = credential_options(auth);
    let mut hoisted = BTreeMap::new();
    let mut dropped = Vec::new();
    for (name, value) in taken {
        let Json::Str(text) = value else { continue };
        if text.is_empty() || placeholder == text {
            continue;
        }
        if "none" != rung && ids.contains(name) {
            hoisted.insert(name.clone(), text.clone());
        } else {
            dropped.push(name.clone());
        }
    }
    let mut kept: Vec<String> = ids
        .iter()
        .filter(|id| {
            matches!(option_value(options, id), Some(Json::Str(text))
                if !text.is_empty() && placeholder != text)
        })
        .cloned()
        .collect();
    kept.sort();
    Classified {
        hoisted,
        dropped,
        kept,
    }
}

pub fn place_of(auth: Option<&Json>, opts: &Json, rung: &str) -> Option<Place> {
    let auth = auth?;
    if "none" == rung {
        return None;
    }
    let own = match jget(opts, "auth") {
        Some(found @ Json::Map(_)) => Some(found),
        _ => None,
    };
    let at = match jget(auth, "in") {
        None | Some(Json::Null) => "header".to_string(),
        Some(found) => js_string(found).to_lowercase(),
    };
    let at = if "query" == at || "cookie" == at {
        at
    } else {
        "header".to_string()
    };
    let own_name = own.map(|o| jstr(o, "name")).unwrap_or_default();
    let name = if !own_name.is_empty() {
        own_name
    } else if !jstr(auth, "name").is_empty() {
        jstr(auth, "name")
    } else {
        "Authorization".to_string()
    };
    let prefix = match own.and_then(|o| jget(o, "prefix")) {
        Some(Json::Str(text)) => text.clone(),
        _ => match jget(auth, "prefix") {
            None | Some(Json::Null) => String::new(),
            Some(found) => js_string(found),
        },
    };
    Some(Place {
        name: if "header" == at { name.to_lowercase() } else { name },
        at,
        prefix,
    })
}

/// The whole construction step, as the corpus states it.
pub fn construct(spec: &Json, placeholder: &str) -> Json {
    let auth = jget(spec, "auth").filter(|a| !matches!(a, Json::Null));
    let known = matches!(jget(spec, "known"), Some(Json::Bool(true)));
    let opts = jget(spec, "opts").cloned().unwrap_or(Json::Null);
    let stripped = strip(auth, known, &opts, placeholder);
    let rung = rung_of(auth, switched_off(&opts), &jstr(spec, "resolve"));
    let found = classify(auth, &stripped.taken, &stripped.options, placeholder, rung);
    let texts = |items: Vec<String>| Json::List(items.into_iter().map(jtext).collect());
    jobj(vec![
        ("calleropts", stripped.calleropts),
        ("dropped", texts(found.dropped)),
        (
            "hoisted",
            Json::Map(found.hoisted.into_iter().map(|(k, v)| (k, jtext(v))).collect()),
        ),
        ("kept", texts(found.kept)),
        (
            "place",
            place_of(auth, &stripped.options, rung).map_or(Json::Bool(false), |p| p.to_json()),
        ),
        ("options", stripped.options),
        ("rung", jtext(rung)),
    ])
}

pub fn option_value<'a>(options: &'a Json, id: &str) -> Option<&'a Json> {
    let mut at = options;
    for key in keys(id) {
        at = jget(at, key)?;
    }
    Some(at)
}

// Takes the value at `keys` out, and a map the taking empties.
fn take_out(node: &mut Json, keys: &[&str]) -> Option<Json> {
    let (key, rest) = keys.split_first()?;
    let Json::Map(map) = node else { return None };
    if rest.is_empty() {
        return map.remove(*key);
    }
    let inner = map.get_mut(*key)?;
    let value = take_out(inner, rest)?;
    if matches!(inner, Json::Map(entries) if entries.is_empty()) {
        map.remove(*key);
    }
    Some(value)
}

fn put_in(node: &mut Json, keys: &[&str], value: Json) {
    let Some((key, rest)) = keys.split_first() else { return };
    if !matches!(node, Json::Map(_)) {
        *node = Json::Map(BTreeMap::new());
    }
    let Json::Map(map) = node else { return };
    if rest.is_empty() {
        map.insert(key.to_string(), value);
        return;
    }
    put_in(map.entry(key.to_string()).or_insert(Json::Null), rest, value);
}
