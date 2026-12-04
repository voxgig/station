//! Descriptor v1 (design §4): a view over the SDK's embedded config,
//! normalized - never a second model. A port of
//! typescript/src/descriptor.ts, which is canonical.

use std::collections::BTreeMap;

use voxgig_sekreto::voxgig_plugin::value::Value as Json;

use crate::jsonx::{jget, jobj, jtext, jtextof};

pub fn envtoken(name: &str) -> String {
    let mut out = String::new();
    let mut gap = false;
    for head in name.chars() {
        let up = head.to_ascii_uppercase();
        if up.is_ascii_uppercase() || up.is_ascii_digit() {
            if gap && !out.is_empty() {
                out.push('_');
            }
            gap = false;
            out.push(up);
        } else {
            gap = true;
        }
    }
    out
}

/// The default sekreto name for a plugin (design §5.1): envtoken(slug)
/// lowercased, plus '.apikey'. sekreto's envkey() then yields exactly the
/// env var the SDK's README documents: gnarly_pets.apikey -> GNARLY_PETS_APIKEY.
pub fn secretname_default(slug: &str) -> String {
    format!("{}.apikey", envtoken(slug).to_lowercase())
}

fn legacy_slug(name: &str) -> String {
    name.to_lowercase()
}

/// A string field the way JS `String(x || '')` reads it: strings verbatim,
/// absent/null/empty -> ''.
fn strdef(val: &Json, key: &str) -> String {
    match jget(val, key) {
        Some(Json::Str(text)) => text.clone(),
        _ => String::new(),
    }
}

fn sentinel(val: &Json, key: &str, dflt: &str) -> String {
    match jget(val, key) {
        Some(Json::Null) | None => dflt.to_string(),
        Some(found) => jtextof(found),
    }
}

/// A path parameter is written `:name`, or `{name}` as sdkgen writes it.
fn param_of(part: &Json) -> Option<&str> {
    match part {
        Json::Str(text) => match text.strip_prefix(':') {
            Some(name) => Some(name),
            None => text.strip_prefix('{').and_then(|rest| rest.strip_suffix('}')),
        },
        _ => None,
    }
}

/// A type is a backticked struct sentinel, or a `$ONE` list of them.
fn kind_of(typ: &Json) -> String {
    match typ {
        Json::Str(text) => match text.strip_prefix("`$").and_then(|rest| rest.strip_suffix('`')) {
            Some(name) => name.to_string(),
            None => text.clone(),
        },
        Json::List(items) => match items.as_slice() {
            [Json::Str(one), Json::List(members)] if "`$ONE`" == one.as_str() => {
                members.iter().map(kind_of).collect::<Vec<_>>().join("|")
            }
            _ => String::new(),
        },
        _ => String::new(),
    }
}

/// Normalize a generated SDK's embedded config into descriptor v1
/// (design §4). The config is the one every SDK carries (main / feature /
/// options / entity); the descriptor is a VIEW over it. `active_features`
/// is the client's options.feature map. Returns the descriptor plus any
/// legacy warnings.
pub fn normalize_descriptor(config: &Json, active_features: &Json) -> (Json, Vec<String>) {
    let mut warnings: Vec<String> = Vec::new();

    let empty = Json::Map(BTreeMap::new());
    let main = jget(config, "main").unwrap_or(&empty);
    let options = jget(config, "options").unwrap_or(&empty);

    let name = strdef(main, "name");
    let mut slug = strdef(main, "slug");
    if slug.is_empty() {
        slug = legacy_slug(&name);
        warnings.push(format!(
            "descriptor: legacy config has no main.slug; derived \"{}\" from \
             the camel name - hyphens in the original name are lost",
            slug
        ));
    }

    let version = sentinel(main, "version", "0.0.0");
    let target = sentinel(main, "target", "unknown");

    let mut server: Vec<Json> = Vec::new();
    if let Some(Json::Map(svr)) = jget(options, "server") {
        for (key, val) in svr.iter() {
            server.push(jobj(vec![
                ("name", jtext(key.clone())),
                ("value", jtext(jtextof(val))),
            ]));
        }
    }

    let auth_cfg = jget(options, "auth");
    let auth_active = matches!(auth_cfg, Some(found) if !matches!(found, Json::Null));
    let auth_prefix = match auth_cfg {
        Some(found) if auth_active => strdef(found, "prefix"),
        _ => String::new(),
    };
    let mut auth_entries = vec![
        ("active", Json::Bool(auth_active)),
        ("prefix", jtext(auth_prefix)),
        ("secretname", jtext(secretname_default(&slug))),
    ];
    // sdkgen writes these only where they differ from a header named Authorization.
    if let Some(found) = auth_cfg.filter(|_| auth_active) {
        for key in ["name", "in"] {
            let text = strdef(found, key);
            if !text.is_empty() {
                auth_entries.push((key, jtext(text)));
            }
        }
    }
    let auth = jobj(auth_entries);

    let mut entities = BTreeMap::new();
    if let Some(Json::Map(entdefs)) = jget(config, "entity") {
        for (ename, edef) in entdefs.iter() {
            let mut fields = BTreeMap::new();
            if let Some(Json::List(flist)) = jget(edef, "fields") {
                for field in flist {
                    let fname = strdef(field, "name");
                    if fname.is_empty() {
                        continue;
                    }
                    let mut kind = strdef(field, "kind");
                    if kind.is_empty() {
                        kind = jget(field, "type").map(kind_of).unwrap_or_default();
                    }
                    let mut entry = vec![("kind", jtext(kind))];
                    if matches!(jget(field, "req"), Some(Json::Bool(true))) {
                        entry.push(("req", Json::Bool(true)));
                    }
                    fields.insert(fname, jobj(entry));
                }
            }

            let mut ops = BTreeMap::new();
            if let Some(Json::Map(opdefs)) = jget(edef, "op") {
                for (opname, opdef) in opdefs.iter() {
                    let mut points: Vec<Json> = Vec::new();
                    if let Some(Json::List(plist)) = jget(opdef, "points") {
                        for pdef in plist {
                            if matches!(pdef, Json::Null) {
                                continue;
                            }
                            let mut path = strdef(pdef, "orig");
                            if path.is_empty() {
                                path = strdef(pdef, "path");
                            }
                            let mut params: Vec<Json> = Vec::new();
                            if let Some(Json::List(parts)) = jget(pdef, "parts") {
                                for part in parts {
                                    if let Some(name) = param_of(part) {
                                        params.push(jtext(name));
                                    }
                                }
                            }
                            let mut point = vec![
                                ("method", jtext(strdef(pdef, "method"))),
                                ("path", jtext(path)),
                                ("params", Json::List(params)),
                            ];
                            match jget(pdef, "select") {
                                Some(Json::Null) | None => {}
                                Some(select) => point.push(("select", select.clone())),
                            }
                            points.push(jobj(point));
                        }
                    }
                    ops.insert(opname.clone(), jobj(vec![("points", Json::List(points))]));
                }
            }

            let mut entity = BTreeMap::new();
            entity.insert("fields".to_string(), Json::Map(fields));
            entity.insert("ops".to_string(), Json::Map(ops));
            entities.insert(ename.clone(), Json::Map(entity));
        }
    }

    // §7.4: each row carries the feature's declared schema (`options`,
    // `optspec`, `strict`) and its `transport` role, never an inferred one.
    let mut features: Vec<Json> = Vec::new();
    if let Some(Json::Map(fdefs)) = jget(config, "feature") {
        for (fname, fdef) in fdefs.iter() {
            let active = matches!(
                jget(active_features, fname).and_then(|f| jget(f, "active")),
                Some(Json::Bool(true))
            );
            let mut row = vec![
                ("name", jtext(fname.clone())),
                ("active", Json::Bool(active)),
            ];
            if let Some(fopts @ Json::Map(_)) = jget(fdef, "options") {
                row.push(("options", fopts.clone()));
            }
            if let Some(optspec @ Json::Map(_)) = jget(fdef, "optspec") {
                row.push(("optspec", optspec.clone()));
            }
            if let Some(strict @ Json::Bool(_)) = jget(fdef, "strict") {
                row.push(("strict", strict.clone()));
            }
            match jget(fdef, "transport") {
                Some(Json::Null) | None => {}
                Some(found) => {
                    let text = jtextof(found);
                    if !text.is_empty() {
                        row.push(("transport", jtext(text)));
                    }
                }
            }
            features.push(jobj(row));
        }
    }

    let descriptor = jobj(vec![
        ("station", Json::Num(1.0)),
        ("name", jtext(name)),
        ("slug", jtext(slug.clone())),
        ("envtoken", jtext(envtoken(&slug))),
        ("version", jtext(version)),
        ("target", jtext(target)),
        ("base", jtext(strdef(options, "base"))),
        ("server", Json::List(server)),
        ("auth", auth),
        ("entities", Json::Map(entities)),
        ("features", Json::List(features)),
    ]);

    (descriptor, warnings)
}

/// bytewise, no insignificant whitespace, minimal JSON escaping. The
/// proxy dedupes registrations by a hash of this, so every language must
/// produce identical bytes - the `canonical-serialize` corpus section
/// carries the adversarial cases. `BTreeMap` already iterates keys in
pub fn canonical_serialize(val: &Json) -> String {
    match val {
        Json::Null => "null".to_string(),
        Json::Bool(flag) => flag.to_string(),
        Json::Num(num) => canon_num(*num),
        Json::Str(text) => canon_quote(text),
        Json::List(items) => {
            let parts: Vec<String> = items.iter().map(canonical_serialize).collect();
            format!("[{}]", parts.join(","))
        }
        // the way plugin's own json() renders it, so the function is total.
        Json::Opaque(_) => canon_quote("(opaque)"),
        Json::Map(entries) => {
            let parts: Vec<String> = entries
                .iter()
                .map(|(key, entry)| format!("{}:{}", canon_quote(key), canonical_serialize(entry)))
                .collect();
            format!("{{{}}}", parts.join(","))
        }
    }
}

/// Numbers the way JSON.stringify writes them: integers with no trailing
/// `.0` (covering the full f64-exact range), everything else shortest
fn canon_num(num: f64) -> String {
    if num.is_finite() && num == num.trunc() && num.abs() < 9.0e18 {
        return format!("{}", num as i64);
    }
    format!("{}", num)
}

/// Minimal JSON escaping, byte-for-byte what JSON.stringify emits: quote,
/// backslash, the short escapes, `\u00xx` for remaining controls, and
fn canon_quote(text: &str) -> String {
    let mut out = String::from("\"");
    for head in text.chars() {
        match head {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{8}' => out.push_str("\\b"),
            '\u{c}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            _ if (head as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", head as u32)),
            _ => out.push(head),
        }
    }
    out.push('"');
    out
}
