//! The allowlist, as station enforces it (design §16, the `allow` corpus
//! section): the keys a generated SDK checks against its own `allow.op`.
//! A port of typescript/src/allow.ts, which is canonical.

use std::collections::BTreeSet;

use voxgig_sekreto::voxgig_plugin::value::Value as Json;

use crate::error::StationError;
use crate::jsonx::jget;

/// An operation as the allowlist reads it. An SDK names no entity as ''
/// or, in older ones, '_', which `named` turns into None.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct OpRef {
    pub entity: Option<String>,
    pub name: String,
    pub action: Option<String>,
}

impl OpRef {
    /// The operation a context names, if it names one.
    pub fn named(entity: &str, name: &str, action: &str) -> Option<OpRef> {
        let given = |text: &str| (!text.is_empty() && "_" != text).then(|| text.to_string());
        Some(OpRef {
            entity: given(entity),
            name: given(name)?,
            action: (!action.is_empty()).then(|| action.to_string()),
        })
    }
}

const RAW: [&str; 2] = ["direct", "graphql"];

/// `ok`, `station_op_allow` or `station_method_allow`.
pub fn allow_check(policy: Option<&Json>, op: Option<&OpRef>, method: Option<&str>) -> &'static str {
    let Some(policy @ Json::Map(_)) = policy else {
        return "ok";
    };
    if let (Some(op), Some(Json::List(list))) = (op, jget(policy, "op")) {
        let admitted = entries(list);
        if !op_keys(op).iter().any(|key| admitted.contains(&key.to_uppercase())) {
            return "station_op_allow";
        }
    }
    if let (Some(method), Some(Json::List(list))) = (method, jget(policy, "method")) {
        if !entries(list).contains(&method.to_uppercase()) {
            return "station_method_allow";
        }
    }
    "ok"
}

/// The keys an operation is admitted by, most specific first. Raw
/// access is admitted by its own name alone.
pub fn op_keys(op: &OpRef) -> Vec<String> {
    if op.entity.is_none() && RAW.contains(&op.name.as_str()) {
        return vec![op.name.clone()];
    }
    let mut keys = Vec::new();
    if let Some(entity) = &op.entity {
        let base = format!("{}.{}", entity, op.name);
        if let Some(action) = &op.action {
            keys.push(format!("{}:{}", base, action));
        }
        keys.push(base);
    }
    keys.push(op.name.clone());
    keys.push("*".to_string());
    keys
}

pub fn allow_refusal(code: &str, plugin: &str, op: Option<&OpRef>, method: Option<&str>) -> StationError {
    if "station_op_allow" == code {
        let key = op.map(|op| op_keys(op)[0].clone()).unwrap_or_default();
        StationError::new(
            code,
            format!(
                "operation \"{}\" denied by the allow.op policy of plugin \"{}\"",
                key, plugin
            ),
        )
    } else {
        StationError::new(
            code,
            format!(
                "method \"{}\" denied by the allow.method policy of plugin \"{}\"",
                method.unwrap_or_default().to_uppercase(),
                plugin
            ),
        )
    }
}

fn entries(list: &[Json]) -> BTreeSet<String> {
    list.iter()
        .filter_map(|entry| match entry {
            Json::Str(text) => Some(text.trim().to_uppercase()),
            _ => None,
        })
        .filter(|entry| !entry.is_empty())
        .collect()
}
