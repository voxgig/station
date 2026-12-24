
use std::collections::BTreeMap;
use std::env;
use std::path::{Path, PathBuf};

use voxgig_plugin::config::resolve_options;
use voxgig_sekreto::voxgig_plugin::value::Value as Json;

use crate::descriptor::{check_secret, secretname_at, written_secret, SECRET_ORDINALS};
use crate::error::StationError;
use crate::jsonx::{jget, jmap, jobj, js_string, jstr, jtext};
use crate::shape::check_keys;

pub fn find_config_file(from: Option<&Path>) -> Option<PathBuf> {
    let start = match from {
        Some(dir) => dir.to_path_buf(),
        None => env::current_dir().unwrap_or_else(|_| PathBuf::from(".")),
    };
    let mut dir = start;
    loop {
        let candidate = dir.join("station.json");
        if candidate.exists() {
            return Some(candidate);
        }
        let at_repo_root = dir.join(".git").exists();
        let parent = dir.parent().map(|p| p.to_path_buf());
        match parent {
            Some(parent) if !at_repo_root && parent != dir => dir = parent,
            _ => break,
        }
    }
    let home = env::var("HOME").unwrap_or_default();
    if !home.is_empty() {
        let fallback = Path::new(&home).join(".voxgig").join("station.json");
        if fallback.exists() {
            return Some(fallback);
        }
    }
    None
}

pub fn load_config(from: Option<&Path>) -> Result<Option<Json>, StationError> {
    let file = match find_config_file(from) {
        Some(file) => file,
        None => return Ok(None),
    };
    let bytes = std::fs::read(&file).map_err(|err| {
        StationError::new(
            "station_config_invalid",
            format!("station.json at {} cannot be read: {}", file.display(), err),
        )
    })?;
    // RFC 8259 §8.1: the text is UTF-8. A byte order mark stays in the
    // text, where the JSON parse refuses it.
    let text = String::from_utf8(bytes).map_err(|_| {
        StationError::new(
            "station_config_invalid",
            format!("station.json at {} is not UTF-8", file.display()),
        )
    })?;
    parse_config(&text, Some(&file.display().to_string())).map(Some)
}

/// Decodes station.json text; `file` names it in a refusal. A file that is
/// not JSON is a config error. Decoders disagree about an unpaired surrogate
/// escape, which I-JSON forbids, so the text is scanned before it is decoded.
pub fn parse_config(text: &str, file: Option<&str>) -> Result<Json, StationError> {
    let place = match file {
        Some(file) => format!("station.json at {}", file),
        None => "station.json".to_string(),
    };
    if let Some(literal) = unpaired_surrogate(text) {
        return Err(StationError::new(
            "station_config_invalid",
            format!("{} has an unpaired surrogate escape in {}", place, literal),
        ));
    }
    parse_json(text).map_err(|why| {
        StationError::new(
            "station_config_invalid",
            format!("{} is not valid JSON: {}", place, why),
        )
    })
}

pub(crate) fn parse_json(text: &str) -> Result<Json, String> {
    voxgig_sekreto::voxgig_plugin::value::parse(text)
        .and_then(|parsed| loose(text).map_or(Ok(parsed), Err))
}

// What plugin's reader takes and JSON does not: a raw control character in
// a string, and the numbers f64 alone reads.
fn loose(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut quoted = false;
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'"' => quoted = !quoted,
            b'\\' if quoted => i += 1,
            byte if quoted => {
                if byte < 0x20 {
                    return Some(format!("control character in a string at byte {}", i));
                }
            }
            b'+' | b'-' | b'.' | b'0'..=b'9' => {
                let other = |c: char| !(c.is_ascii_digit() || "+-.eE".contains(c));
                let number = text[i..].split(other).next().unwrap_or("");
                if loose_number(number) {
                    return Some(format!("bad number {:?} at byte {}", number, i));
                }
                i += number.len();
                continue;
            }
            _ => {}
        }
        i += 1;
    }
    None
}

// `+1`, `01`, `.5` and `1.`
fn loose_number(text: &str) -> bool {
    let text = text.strip_prefix('-').unwrap_or(text);
    let whole = text.bytes().take_while(u8::is_ascii_digit).count();
    0 == whole
        || (1 < whole && text.starts_with('0'))
        || text[whole..]
            .strip_prefix('.')
            .map_or(false, |part| !part.starts_with(|c: char| c.is_ascii_digit()))
}

// The first closed string literal, quotes included, holding a \u escape
// for a surrogate that is not half of an escaped pair. Read by byte: no
// byte of a multibyte character is a quote or a backslash.
fn unpaired_surrogate(text: &str) -> Option<&str> {
    let bytes = text.as_bytes();
    let mut start: Option<usize> = None;
    let mut unpaired = false;
    let mut i = 0;
    while i < bytes.len() {
        let c = bytes[i];
        match start {
            None => {
                if b'"' == c {
                    start = Some(i);
                    unpaired = false;
                }
            }
            Some(open) => {
                if b'"' == c {
                    if unpaired {
                        return Some(&text[open..=i]);
                    }
                    start = None;
                } else if b'\\' == c {
                    let unit = escaped_unit(bytes, i);
                    if is_high_surrogate(unit) && is_low_surrogate(escaped_unit(bytes, i + 6)) {
                        i += 11;
                    } else if is_high_surrogate(unit) || is_low_surrogate(unit) {
                        unpaired = true;
                        i += 5;
                    } else {
                        i += 1;
                    }
                }
            }
        }
        i += 1;
    }
    None
}

fn escaped_unit(bytes: &[u8], at: usize) -> i32 {
    if at + 6 > bytes.len() || b'\\' != bytes[at] || b'u' != bytes[at + 1] {
        return -1;
    }
    let mut unit = 0;
    for &byte in &bytes[at + 2..at + 6] {
        let digit = match byte {
            b'0'..=b'9' => byte - b'0',
            b'a'..=b'f' => byte - b'a' + 10,
            b'A'..=b'F' => byte - b'A' + 10,
            _ => return -1,
        };
        unit = unit * 16 + i32::from(digit);
    }
    unit
}

fn is_high_surrogate(unit: i32) -> bool {
    (0xD800..=0xDBFF).contains(&unit)
}

fn is_low_surrogate(unit: i32) -> bool {
    (0xDC00..=0xDFFF).contains(&unit)
}

pub fn config_scope(from: Option<&Path>) -> String {
    let file = match find_config_file(from) {
        Some(file) => file,
        None => return "none".to_string(),
    };
    let home = env::var("HOME").unwrap_or_default();
    if !home.is_empty() {
        let user = Path::new(&home).join(".voxgig").join("station.json");
        if file == user {
            return "user".to_string();
        }
    }
    "repo".to_string()
}

/// Profile selection: the open() option, else VOXGIG_STATION_PROFILE,
/// else 'default' (design §3.5 - env vars rank above station.json but
/// below open() opts).
pub fn select_profile(opt_profile: Option<&str>) -> String {
    if let Some(profile) = opt_profile {
        if !profile.is_empty() {
            return profile.to_string();
        }
    }
    if let Ok(profile) = env::var("VOXGIG_STATION_PROFILE") {
        if !profile.is_empty() {
            return profile;
        }
    }
    "default".to_string()
}

/// The resolved view one Station runs with.
#[derive(Clone, Debug)]
pub struct ResolvedProfile {
    pub name: String,
    /// sekreto ProviderSpec forms, a memory store's values as text (§5.2).
    pub providers: Vec<Json>,
    pub api: BTreeMap<String, Json>,
    pub sdk: BTreeMap<String, Json>,
}

pub use crate::shape::{block_defaults, MERGE_SENSITIVE};

pub fn refapi(reference: &str) -> String {
    match reference.find('$') {
        Some(at) => reference[..at].to_string(),
        None => reference.to_string(),
    }
}

/// §3.3: a block merges shallow, one key at a time, and plugin merges
/// maps deeply unless the shape says otherwise. So every map-valued block
/// key replaces, and a test holds this list to the grammar.
pub fn block_shape() -> Json {
    let replace = || jobj(vec![("$MERGE", jtext("replace"))]);
    jobj(vec![
        ("options", replace()),
        ("policy", replace()),
        ("agent", replace()),
        ("feature", replace()),
    ])
}

// Plugin reads the overlay under the profile's name, and the document
// built here holds one.
const OVERLAY: &str = "overlay";

// Each block goes as its options. A value that is no map is no block.
fn blocks(src: Option<&BTreeMap<String, Json>>) -> Json {
    let mut out: BTreeMap<String, Json> = BTreeMap::new();
    for (key, block) in src.into_iter().flatten() {
        if let Json::Map(_) = block {
            out.insert(key.clone(), jobj(vec![("options", block.clone())]));
        }
    }
    Json::Map(out)
}

// Plugin's option ladder for one document: each `api` block is a
// definition default and each `sdk` block an instance, in the base and
// then in the overlay.
struct Ladder {
    input: Json,
}

impl Ladder {
    fn new(
        base_api: Option<&BTreeMap<String, Json>>,
        base_sdk: Option<&BTreeMap<String, Json>>,
        over_api: Option<&BTreeMap<String, Json>>,
        over_sdk: Option<&BTreeMap<String, Json>>,
    ) -> Ladder {
        let overlay = jobj(vec![
            ("default", blocks(over_api)),
            ("instance", blocks(over_sdk)),
        ]);
        let doc = jobj(vec![
            ("default", blocks(base_api)),
            ("instance", blocks(base_sdk)),
            ("profile", jobj(vec![(OVERLAY, overlay)])),
        ]);
        Ladder {
            input: jobj(vec![
                ("shape", block_shape()),
                ("doc", doc),
                ("profile", jtext(OVERLAY)),
            ]),
        }
    }

    fn block(&mut self, reference: &str) -> Result<Json, StationError> {
        self.input.set("ref", jtext(reference));
        resolve_options(&self.input)
            .map_err(|err| StationError::new("station_instance_api", err.message))
    }
}

fn merged_keys(maps: &[Option<&BTreeMap<String, Json>>]) -> Vec<String> {
    let mut keys: BTreeMap<String, ()> = BTreeMap::new();
    for m in maps.iter().flatten() {
        for k in m.keys() {
            keys.insert(k.clone(), ());
        }
    }
    keys.into_keys().collect()
}

pub fn resolve_profile(
    config: Option<&Json>,
    profile_name: &str,
) -> Result<ResolvedProfile, StationError> {
    // Plugin raises its own error on a key outside the ref grammar, and a
    // profile resolved without validation must still refuse it as station.
    let faults = config.map(check_keys).unwrap_or_default();
    if !faults.is_empty() {
        return Err(StationError::new("station_instance_api", faults.join("; ")));
    }

    let empty = Json::Map(BTreeMap::new());
    let profiles = config.and_then(|c| jget(c, "profiles")).unwrap_or(&empty);
    let base = jget(profiles, "default").unwrap_or(&empty);
    let overlay = if "default" == profile_name {
        &empty
    } else {
        jget(profiles, profile_name).unwrap_or(&empty)
    };

    let providers: Vec<Json> = jget(overlay, "secrets")
        .and_then(|s| jlist_of(s, "providers"))
        .or_else(|| jget(base, "secrets").and_then(|s| jlist_of(s, "providers")))
        .unwrap_or_else(|| vec![crate::jsonx::jobj(vec![("kind", Json::Str("env".to_string()))])])
        .into_iter()
        .map(text_values)
        .collect();

    let base_api = jmap(base, "api");
    let over_api = jmap(overlay, "api");
    let base_sdk = jmap(base, "sdk");
    let over_sdk = jmap(overlay, "sdk");

    // The api-level defaults in effect for this profile. A report, not an
    // input to the instance merge below.
    let mut api: BTreeMap<String, Json> = BTreeMap::new();
    let mut apiladder = Ladder::new(base_api, None, over_api, None);
    for slug in merged_keys(&[base_api, over_api]) {
        let block = apiladder.block(&slug)?;
        api.insert(slug, block);
    }

    let mut sdk: BTreeMap<String, Json> = BTreeMap::new();
    let mut sdkladder = Ladder::new(base_api, base_sdk, over_api, over_sdk);
    for reference in merged_keys(&[base_sdk, over_sdk]) {
        let merged = sdkladder.block(&reference)?;

        // Defaults are applied ONCE, to the fully merged instance. Had
        // the overlay block carried a synthesized `active` into the
        // merge, a one-key environment override would silently re-enable
        // an integration the base declared inactive.
        let merged = match merged {
            Json::Map(mut entries) => {
                for (k, v) in block_defaults() {
                    entries.entry(k.to_string()).or_insert(v);
                }
                Json::Map(entries)
            }
            other => other,
        };

        sdk.insert(reference, merged);
    }

    checksecrets(&sdk, profile_name)?;

    Ok(ResolvedProfile {
        name: profile_name.to_string(),
        providers,
        api,
        sdk,
    })
}

fn checksecrets(
    sdk: &BTreeMap<String, Json>,
    profile_name: &str,
) -> Result<(), StationError> {
    for (reference, val) in sdk.iter() {
        if let Some(secret) = jget(val, "secret").filter(|secret| !matches!(secret, Json::Null)) {
            check_secret(
                secret,
                &format!("profile \"{}\" sdk \"{}\": ", profile_name, reference),
            )?;
        }
    }

    // Every first name before any second, so a collision of first names
    // reads the same whatever the second names hold.
    let mut seen: BTreeMap<String, (&str, usize, bool)> = BTreeMap::new();
    for index in 0..SECRET_ORDINALS.len() {
        for (reference, val) in sdk.iter() {
            let written = written_secret(jget(val, "secret"), index);
            let derived = written.is_none();
            let name = written.unwrap_or_else(|| secretname_at(reference, index));

            match seen.get(&name) {
                Some(&(prior, prior_index, prior_derived)) if derived || prior_derived => {
                    let why = if prior == reference.as_str() {
                        format!(
                            "profile \"{}\": instance \"{}\" resolves both its credentials \
                             to secret name \"{}\", so they would be one value; name the \
                             second explicitly too, as a list (§5.1)",
                            profile_name, reference, name
                        )
                    } else {
                        format!(
                            "profile \"{}\": instances {} and {} both resolve to secret \
                             name \"{}\", so they would share one credential; name it \
                             explicitly on each, or at the api level to share it \
                             deliberately (§5.1)",
                            profile_name,
                            credential_of(prior, prior_index),
                            credential_of(reference, index),
                            name
                        )
                    };
                    return Err(StationError::new("station_secret_collision", why));
                }
                Some(_) => {}
                None => {
                    seen.insert(name, (reference.as_str(), index, derived));
                }
            }
        }
    }
    Ok(())
}

fn credential_of(reference: &str, index: usize) -> String {
    let second = if 0 == index { "" } else { " (second credential)" };
    format!("\"{}\"{}", reference, second)
}

fn jlist_of(val: &Json, key: &str) -> Option<Vec<Json>> {
    match jget(val, key) {
        Some(Json::List(items)) => Some(items.clone()),
        _ => None,
    }
}

/// A provider with a memory store's values as text, the one thing sekreto's
/// store takes. A null is no value, and stays one.
fn text_values(mut provider: Json) -> Json {
    if let Json::Map(spec) = &mut provider {
        if let Some(Json::Map(held)) = spec.get_mut("values") {
            for value in held.values_mut().filter(|v| !matches!(v, Json::Null)) {
                *value = Json::Str(js_string(value));
            }
        }
    }
    provider
}

/// The block that governs an instance: its own, else its api's.
pub fn block_of(profile: &ResolvedProfile, reference: &str) -> Json {
    profile
        .sdk
        .get(reference)
        .or_else(|| profile.api.get(&refapi(reference)))
        .cloned()
        .unwrap_or_else(|| Json::Map(BTreeMap::new()))
}

/// §3.5 for a named instance: the block's `options`, then its `base`
/// (steps 3-6), under the caller's options (step 9), per top-level key.
pub fn instance_options(block: &Json, opts: Option<&Json>) -> BTreeMap<String, Json> {
    let mut out: BTreeMap<String, Json> = match jget(block, "options") {
        Some(Json::Map(entries)) => entries.clone(),
        _ => BTreeMap::new(),
    };
    let base = jstr(block, "base");
    if !base.is_empty() {
        out.insert("base".to_string(), jtext(base));
    }
    if let Some(Json::Map(extra)) = opts {
        for (key, val) in extra.iter() {
            out.insert(key.clone(), val.clone());
        }
    }
    out
}
