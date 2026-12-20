//! Messages are open: fields a type doesn't declare (an application's own,
//! a newer Clingy's) are kept in `extra` and written back. A diagnostic's
//! `code` and `args` are declared (docs/ERRORS.md).
use clingy_client::*;
use serde_json::json;

#[test]
fn a_diagnostic_carries_its_code_and_args() {
    let value = json!({ "protocol": EVENTS_PROTOCOL, "type": "diagnostic", "invocation_id": "i", "sequence": 2,
        "timestamp": 1, "message": "no world 'x'", "exit_code": 5, "code": "not_found",
        "args": { "kind": "world", "ref": "x" }, "hint": "modman world list" });
    let event: Event = serde_json::from_value(value.clone()).unwrap();
    let EventBody::Diagnostic(d) = &event.body else { panic!("a diagnostic") };
    assert_eq!(d.message, "no world 'x'");
    assert_eq!(d.code.as_deref(), Some("not_found"));
    assert_eq!(d.args.as_ref().unwrap()["ref"], "x");
    assert_eq!(d.extra["hint"], "modman world list");
    assert_eq!(d.extra.len(), 1, "only what nothing declares");
    assert_eq!(serde_json::to_value(&event).unwrap(), value, "written back as received");
}

#[test]
fn unknown_fields_are_kept_on_every_payload() {
    let value = json!({ "protocol": EVENTS_PROTOCOL, "type": "result", "invocation_id": "i", "sequence": 3,
        "timestamp": 1, "data": [1], "dry_run": true, "plan": [{ "action": "write" }] });
    let event: Event = serde_json::from_value(value.clone()).unwrap();
    let EventBody::CommandResult(r) = &event.body else { panic!("a result") };
    assert_eq!(r.extra["dry_run"], true);
    assert_eq!(serde_json::to_value(&event).unwrap(), value);
}

#[test]
fn payloads_build_with_default() {
    let d = Diagnostic { message: "x".into(), code: Some("busy".into()), ..Default::default() };
    assert!(d.extra.is_empty() && d.args.is_none());
    let encoded = serde_json::to_value(&d).unwrap();
    assert_eq!(encoded, json!({ "message": "x", "code": "busy" }), "no extra, no absent fields");
    assert_eq!(LogLevel::default(), LogLevel::Unknown);
}
