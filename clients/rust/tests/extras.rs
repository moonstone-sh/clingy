//! Messages are open: fields a type doesn't declare (a command's `code`,
//! `args`, a newer Clingy's) are kept in `extra` and written back.
use clingy_client::*;
use serde_json::json;

#[test]
fn unknown_fields_are_kept() {
    let value = json!({ "protocol": EVENTS_PROTOCOL, "type": "diagnostic", "invocation_id": "i", "sequence": 2,
        "timestamp": 1, "message": "no world 'x'", "exit_code": 5, "code": "not_found",
        "args": { "kind": "world", "ref": "x" } });
    let event: Event = serde_json::from_value(value.clone()).unwrap();
    let EventBody::Diagnostic(d) = &event.body else { panic!("a diagnostic") };
    assert_eq!(d.message, "no world 'x'");
    assert_eq!(d.extra["code"], "not_found");
    assert_eq!(d.extra["args"]["ref"], "x");
    assert!(!d.extra.contains_key("protocol") && !d.extra.contains_key("type"), "only what nothing declares");
    assert_eq!(serde_json::to_value(&event).unwrap(), value, "written back as received");
}
