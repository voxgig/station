
use std::collections::BTreeMap;
use std::time::{SystemTime, UNIX_EPOCH};

use voxgig_sekreto::voxgig_plugin::value::Value as Json;

/// What String(value) gives in JavaScript, for a value JSON can hold.
pub fn js_string(value: &Json) -> String {
    match value {
        Json::Str(text) => text.clone(),
        Json::Num(num) => js_number(*num),
        Json::Bool(flag) => flag.to_string(),
        Json::Null => "null".to_string(),
        Json::List(items) => {
            let texts: Vec<String> = items
                .iter()
                .map(|item| match item {
                    Json::Null => String::new(),
                    other => js_string(other),
                })
                .collect();
            texts.join(",")
        }
        Json::Map(_) | Json::Opaque(_) => "[object Object]".to_string(),
    }
}

/// ECMAScript's Number::toString of the double.
pub fn js_number(value: f64) -> String {
    if value.is_nan() {
        return "NaN".to_string();
    }
    if 0.0 == value {
        return "0".to_string();
    }
    if value.is_infinite() {
        return if 0.0 < value { "Infinity" } else { "-Infinity" }.to_string();
    }
    if value < 0.0 {
        return format!("-{}", js_number(-value));
    }
    let (digits, n) = shortest_digits(value);
    let k = digits.len() as i64;
    if k <= n && n <= 21 {
        format!("{}{}", digits, "0".repeat((n - k) as usize))
    } else if 0 < n && n <= 21 {
        format!("{}.{}", &digits[..n as usize], &digits[n as usize..])
    } else if -6 < n && n <= 0 {
        format!("0.{}{}", "0".repeat((-n) as usize), digits)
    } else {
        let mantissa = if 1 == k {
            digits
        } else {
            format!("{}.{}", &digits[..1], &digits[1..])
        };
        format!(
            "{}e{}{}",
            mantissa,
            if n - 1 < 0 { "-" } else { "+" },
            (n - 1).abs()
        )
    }
}

// The digits and the point of 0.digits x 10^point. Of equally near shortest
// decimals `{:e}` can take the odd, where ECMAScript takes the even, as
// `{:.*e}` rounds. At a power of two the gap below is half the gap above, so
// the next decimal up can have the fewest digits.

fn shortest_digits(size: f64) -> (String, i64) {
    let mut places = 0;
    loop {
        let sci = format!("{:.*e}", places, size);
        let (mantissa, exponent) = sci.split_once('e').unwrap_or((&sci, "0"));
        let digits: String = mantissa.chars().filter(|c| '.' != *c).collect();
        let point = exponent.parse::<i64>().unwrap_or(0) + 1;
        let read = sci.parse::<f64>().unwrap_or(f64::NAN);
        if size == read {
            return (digits.trim_end_matches('0').to_string(), point);
        }
        if read < size {
            let up = (digits.parse::<u64>().unwrap_or(0) + 1).to_string();
            let up_point = if up.len() > digits.len() { point + 1 } else { point };
            if Ok(size) == format!("0.{}e{}", up, up_point).parse::<f64>() {
                return (up.trim_end_matches('0').to_string(), up_point);
            }
        }
        places += 1;
    }
}


pub fn jget<'a>(val: &'a Json, key: &str) -> Option<&'a Json> {
    match val {
        Json::Map(entries) => entries.get(key),
        _ => None,
    }
}

pub fn jstr(val: &Json, key: &str) -> String {
    match jget(val, key) {
        Some(Json::Str(text)) => text.clone(),
        _ => String::new(),
    }
}

pub fn jbool(val: &Json, key: &str) -> Option<bool> {
    match jget(val, key) {
        Some(Json::Bool(flag)) => Some(*flag),
        _ => None,
    }
}

/// A map entry's entries (None when absent or not a map).
pub fn jmap<'a>(val: &'a Json, key: &str) -> Option<&'a BTreeMap<String, Json>> {
    match jget(val, key) {
        Some(Json::Map(entries)) => Some(entries),
        _ => None,
    }
}

/// A list entry's items (None when absent or not a list).
pub fn jlist<'a>(val: &'a Json, key: &str) -> Option<&'a Vec<Json>> {
    match jget(val, key) {
        Some(Json::List(items)) => Some(items),
        _ => None,
    }
}

pub fn jobj(entries: Vec<(&str, Json)>) -> Json {
    let mut out = BTreeMap::new();
    for (key, val) in entries {
        out.insert(key.to_string(), val);
    }
    Json::Map(out)
}

pub fn jtext(text: impl Into<String>) -> Json {
    Json::Str(text.into())
}

/// Wall-clock milliseconds since the epoch (the `t` of every event).
pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}
