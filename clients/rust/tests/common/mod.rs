//! Shared by the conformance tests: where the Clingy checkout is, which Lua
//! interpreters exist, and a JSON Schema validator for the subset the
//! generated schemas use.
#![allow(dead_code)]

use std::path::PathBuf;
use std::process::{Command, Stdio};

use serde_json::Value;

pub fn root() -> PathBuf {
    PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/../.."))
}

pub fn share() -> String {
    "./.moonstone/env/share/lua/5.4".to_string()
}

/// `lua` and `luajit`, those that are installed (CLINGY_LUA="a b" overrides).
pub fn interpreters() -> Vec<String> {
    let wanted: Vec<String> = match std::env::var("CLINGY_LUA") {
        Ok(list) => list.split_whitespace().map(String::from).collect(),
        Err(_) => vec!["lua".into(), "luajit".into()],
    };
    let found: Vec<String> = wanted
        .into_iter()
        .filter(|i| Command::new(i).arg("-v").stdout(Stdio::null()).stderr(Stdio::null()).status().is_ok())
        .collect();
    assert!(!found.is_empty(), "no Lua interpreter on PATH");
    found
}

/// The conformance fixture app as a command (mode: stdio | unix <path> | run ...).
pub fn fixture(interpreter: &str, mode: &[&str]) -> Command {
    let mut cmd = Command::new(interpreter);
    cmd.current_dir(root()).arg("tests/fixtures/conformance_app.lua").arg(share()).args(mode);
    cmd.stderr(Stdio::null());
    cmd
}

pub fn load_schema(name: &str) -> Value {
    let path = root().join("schemas").join(name);
    serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap()
}

/// Validates `value` against `schema` (rooted at `doc` for $ref). Returns the
/// problems found; empty means valid.
pub fn validate(doc: &Value, schema: &Value, value: &Value, path: &str) -> Vec<String> {
    let mut errors = Vec::new();
    let Some(obj) = schema.as_object() else { return errors };
    if let Some(r) = obj.get("$ref").and_then(Value::as_str) {
        let target = r.trim_start_matches("#/").split('/').fold(doc, |node, key| &node[key]);
        return validate(doc, target, value, path);
    }
    if let Some(c) = obj.get("const") {
        if c != value {
            errors.push(format!("{path}: expected {c}, got {value}"));
        }
    }
    if let Some(e) = obj.get("enum").and_then(Value::as_array) {
        if !e.contains(value) {
            errors.push(format!("{path}: {value} is not one of {e:?}"));
        }
    }
    if let Some(t) = obj.get("type").and_then(Value::as_str) {
        let ok = match t {
            "string" => value.is_string(),
            "integer" => value.is_i64() || value.is_u64(),
            "number" => value.is_number(),
            "boolean" => value.is_boolean(),
            "array" => value.is_array(),
            "object" => value.is_object(),
            "null" => value.is_null(),
            _ => true,
        };
        if !ok {
            errors.push(format!("{path}: expected {t}, got {value}"));
            return errors;
        }
    }
    if let Some(min) = obj.get("minimum").and_then(Value::as_f64) {
        if value.as_f64().is_some_and(|n| n < min) {
            errors.push(format!("{path}: {value} < {min}"));
        }
    }
    if let Some(min) = obj.get("minLength").and_then(Value::as_u64) {
        if value.as_str().is_some_and(|s| (s.chars().count() as u64) < min) {
            errors.push(format!("{path}: shorter than {min}"));
        }
    }
    if let (Some(props), Some(map)) = (obj.get("properties").and_then(Value::as_object), value.as_object()) {
        for (k, sub) in props {
            if let Some(v) = map.get(k) {
                errors.extend(validate(doc, sub, v, &format!("{path}.{k}")));
            }
        }
        if obj.get("additionalProperties") == Some(&Value::Bool(false)) {
            for k in map.keys() {
                if !props.contains_key(k) {
                    errors.push(format!("{path}: unexpected field {k}"));
                }
            }
        }
    }
    if let (Some(req), Some(map)) = (obj.get("required").and_then(Value::as_array), value.as_object()) {
        for k in req.iter().filter_map(Value::as_str) {
            if !map.contains_key(k) {
                errors.push(format!("{path}: missing {k}"));
            }
        }
    }
    if let (Some(items), Some(arr)) = (obj.get("items"), value.as_array()) {
        for (i, v) in arr.iter().enumerate() {
            errors.extend(validate(doc, items, v, &format!("{path}[{i}]")));
        }
    }
    for key in ["oneOf", "anyOf"] {
        if let Some(alts) = obj.get(key).and_then(Value::as_array) {
            let matching = alts.iter().filter(|alt| validate(doc, alt, value, path).is_empty()).count();
            let ok = if key == "oneOf" { matching == 1 } else { matching >= 1 };
            if !ok {
                errors.push(format!("{path}: {matching} alternatives of {key} match {value}"));
            }
        }
    }
    errors
}

/// Validates one output line against the events or session schema.
pub fn validate_line(events: &Value, session: &Value, value: &Value) -> Vec<String> {
    match value["protocol"].as_str() {
        Some("clingy.events.v1") => validate(events, events, value, "$"),
        Some("clingy.session.v1") => validate(session, session, value, "$"),
        other => vec![format!("unknown protocol {other:?}")],
    }
}
