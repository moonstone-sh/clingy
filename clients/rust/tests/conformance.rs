//! The Rust client against a real Clingy session over pipes (and a Unix
//! socket), under every installed Lua interpreter. Run from clients/rust:
//! `cargo test` (the Clingy checkout must be synced: `moon sync`).
mod common;

use std::collections::BTreeSet;
use std::io::{BufRead, BufReader, Write};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use clingy_client::*;
use serde_json::{json, Value};

use common::*;

const TIMEOUT: Duration = Duration::from_secs(20);

fn session(interpreter: &str) -> Session {
    Session::spawn(fixture(interpreter, &["stdio"])).expect("session starts")
}

fn run(session: &Session, argv: &[&str]) -> Outcome {
    session.invoke(argv).unwrap().wait_timeout(TIMEOUT, |_| Value::Null).unwrap()
}

/// Raw lines, validated against the JSON Schema, decoded into typed messages
/// with no unknown type left, and re-encoded into schema-valid JSON.
#[test]
fn every_line_matches_the_schema_and_decodes() {
    let events_schema = load_schema("clingy.events.v1.json");
    let session_schema = load_schema("clingy.session.v1.json");
    for interpreter in interpreters() {
        let mut child = fixture(&interpreter, &["stdio"]).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
        let mut stdin = child.stdin.take().unwrap();
        for (id, argv) in [
            ("e", json!(["everything", "--label=x"])),
            ("f", json!(["fail-with-data"])),
            ("b", json!(["boom"])),
            ("p", json!(["--nope"])),
            ("g", json!(["group", "sub", "leaf", "a"])),
            ("n", json!(["nap"])),
        ] {
            writeln!(stdin, "{}", json!({"type": "invoke", "id": id, "argv": argv})).unwrap();
        }
        writeln!(stdin, "{}", json!({"type": "cancel", "id": "nobody"})).unwrap();
        writeln!(stdin, "{{not json").unwrap();
        writeln!(stdin, "{}", json!({"type": "invoke", "id": "bad"})).unwrap();
        drop(stdin);

        let mut event_types = BTreeSet::new();
        let mut session_types = BTreeSet::new();
        let mut lines = 0;
        for line in BufReader::new(child.stdout.take().unwrap()).lines() {
            let line = line.unwrap();
            lines += 1;
            let value: Value =
                serde_json::from_str(&line).unwrap_or_else(|e| panic!("{interpreter}: not JSON ({e}): {line}"));
            let errors = validate_line(&events_schema, &session_schema, &value);
            assert!(errors.is_empty(), "{interpreter}: {line}\n{errors:#?}");
            let message = Message::from_line(&line).unwrap_or_else(|e| panic!("{interpreter}: {e}: {line}"));
            let reencoded = match &message {
                Message::Event(e) => {
                    assert!(!matches!(e.body, EventBody::Unknown), "unknown event: {line}");
                    event_types.insert(value["type"].as_str().unwrap().to_string());
                    serde_json::to_value(e).unwrap()
                }
                Message::Session(s) => {
                    assert!(!matches!(s.body, SessionBody::Unknown), "unknown session message: {line}");
                    session_types.insert(value["type"].as_str().unwrap().to_string());
                    serde_json::to_value(s).unwrap()
                }
                Message::Unknown(v) => panic!("unknown protocol: {v}"),
            };
            let errors = validate_line(&events_schema, &session_schema, &reencoded);
            assert!(errors.is_empty(), "{interpreter}: re-encoded {reencoded}\n{errors:#?}");
        }
        assert!(child.wait().unwrap().success());
        assert!(lines > 40, "{interpreter}: only {lines} lines");
        let all_events: BTreeSet<String> = EVENT_TYPES.iter().map(|s| s.to_string()).collect();
        assert_eq!(event_types, all_events, "{interpreter}: every event type is exercised");
        let all_session: BTreeSet<String> = SESSION_MESSAGE_TYPES.iter().map(|s| s.to_string()).collect();
        assert_eq!(session_types, all_session.into_iter().filter(|t| t != "prompt").collect(), "{interpreter}");
    }
}

/// The generated lists of types and the schema files agree.
#[test]
fn generated_types_match_the_schema_files() {
    fn consts(doc: &Value) -> BTreeSet<String> {
        doc["$defs"]
            .as_object()
            .unwrap()
            .values()
            .map(|d| d["properties"]["type"]["const"].as_str().unwrap().to_string())
            .collect()
    }
    let set = |list: &[&str]| list.iter().map(|s| s.to_string()).collect::<BTreeSet<_>>();
    assert_eq!(consts(&load_schema("clingy.events.v1.json")), set(EVENT_TYPES));
    assert_eq!(consts(&load_schema("clingy.session.v1.json")), set(SESSION_MESSAGE_TYPES));
    assert_eq!(consts(&load_schema("clingy.session.v1.requests.json")), set(REQUEST_TYPES));
    // Requests the client sends are valid requests.
    let requests = load_schema("clingy.session.v1.requests.json");
    for request in [
        Request::InvokeRequest(InvokeRequest { id: "r1".into(), argv: vec!["a".into()] }),
        Request::PromptResponseRequest(PromptResponseRequest {
            id: "r1".into(),
            prompt_id: "r1:1".into(),
            value: None,
        }),
        Request::CancelRequest(CancelRequest { id: "r1".into() }),
        Request::ShutdownRequest(ShutdownRequest {}),
    ] {
        let value: Value = serde_json::from_str(&request.to_line()).unwrap();
        let errors = validate(&requests, &requests, &value, "$");
        assert!(errors.is_empty(), "{value}: {errors:?}");
    }
}

#[test]
fn session_ready_describes_the_app() {
    for interpreter in interpreters() {
        let s = session(&interpreter);
        let ready = s.ready();
        assert_eq!(ready.app_name.as_deref(), Some("conformance"));
        assert_eq!(ready.version.as_deref(), Some("1.0.0"));
        assert_eq!(ready.transport.as_deref(), Some("stdio"));
        let leaf = ready.commands.iter().find(|c| c.path == ["group", "sub", "leaf"]).expect("nested command listed");
        assert!(leaf.runnable);
        assert_eq!(leaf.declarations[0].key, "word");
        assert_eq!(leaf.declarations[0].choices, Some(vec![json!("a"), json!("b")]));
    }
}

#[test]
fn outcomes_carry_results_and_diagnostics() {
    for interpreter in interpreters() {
        let s = session(&interpreter);

        let ok = run(&s, &["everything", "--label", "hi"]);
        assert_eq!((ok.status, ok.exit_code), (Status::Ok, 0));
        assert_eq!(ok.result(), Some(&json!({"label": "hi", "nested": {"list": [1, 2, 3]}})));
        let output = ok
            .events()
            .find_map(|e| match &e.body {
                EventBody::ProcessOutput(o) => Some(o.data.clone()),
                _ => None,
            })
            .expect("process output");
        assert_eq!(output, "\u{1b}[1mbold\u{1b}[0m\t\u{1}", "control characters survive");
        let start = ok.events().next().unwrap();
        assert_eq!(start.sequence, 1);
        assert!(
            matches!(&start.body, EventBody::InvocationStart(s) if s.command_path.as_deref() == Some(&["everything".to_string()][..]))
        );

        // DRAFT-19: a failed command's returned value is its result.
        let failed = run(&s, &["fail-with-data"]);
        assert_eq!((failed.status, failed.exit_code), (Status::Failed, 3));
        assert_eq!(failed.results, vec![json!({"diff": ["a", "b"]})]);
        assert_eq!(failed.diagnostics, vec!["verification failed".to_string()]);

        let boom = run(&s, &["boom"]);
        assert_eq!(boom.status, Status::Failed);
        assert!(boom.diagnostics.iter().any(|d| d.contains("kaboom")), "{:?}", boom.diagnostics);

        // A usage error still opens and closes the invocation, with a clean message.
        let usage = run(&s, &["--nope"]);
        assert_eq!(usage.exit_code, 1);
        assert_eq!(usage.diagnostics, vec!["Unknown option or flag '--nope' for command 'root'".to_string()]);
        let types: Vec<&str> = usage
            .events()
            .map(|e| match e.body {
                EventBody::InvocationStart(_) => "start",
                EventBody::Diagnostic(_) => "diagnostic",
                EventBody::InvocationFinish(_) => "finish",
                _ => "other",
            })
            .collect();
        assert_eq!(types, ["start", "diagnostic", "finish"]);

        // DRAFT-24: the full path, not only the leaf.
        let nested = run(&s, &["group", "sub", "leaf", "b"]);
        let start = nested.events().next().unwrap();
        match &start.body {
            EventBody::InvocationStart(s) => {
                assert_eq!(s.target_command.as_deref(), Some("leaf"));
                assert_eq!(s.command_path.clone().unwrap(), ["group", "sub", "leaf"]);
            }
            other => panic!("{other:?}"),
        }

        // DRAFT-16: millisecond spans where the runtime has a clock for them.
        let nap = run(&s, &["nap"]);
        let duration = nap
            .events()
            .find_map(|e| match &e.body {
                EventBody::SpanEnd(end) => Some(end.duration_ms),
                _ => None,
            })
            .unwrap();
        if interpreter.contains("jit") {
            assert!((40..2000).contains(&duration), "{interpreter}: nap took {duration} ms");
        } else {
            assert_eq!(duration % 1000, 0, "plain Lua reports whole seconds");
        }
    }
}

#[test]
fn prompts_round_trip() {
    for interpreter in interpreters() {
        let s = session(&interpreter);
        let mut asked = Vec::new();
        let outcome = s
            .invoke(&["ask"])
            .unwrap()
            .wait_timeout(TIMEOUT, |p| {
                asked.push((p.prompt_type, p.prompt.clone(), p.default.clone()));
                match p.prompt_type {
                    PromptType::Confirm => json!(true),
                    _ => json!("Ada"),
                }
            })
            .unwrap();
        assert_eq!(outcome.result(), Some(&json!({"sure": true, "name": "Ada"})));
        assert_eq!(asked[0], (PromptType::Confirm, Some("Sure?".into()), Some(json!(false))));
        assert_eq!(asked[1].0, PromptType::Text);

        // Null takes the default.
        let defaults = s.invoke(&["ask"]).unwrap().wait_timeout(TIMEOUT, |_| Value::Null).unwrap();
        assert_eq!(defaults.result(), Some(&json!({"sure": false, "name": "anon"})));
    }
}

#[test]
fn requests_are_multiplexed_by_id() {
    for interpreter in interpreters() {
        let s = session(&interpreter);
        // Both are sent before either finishes: the second is queued.
        let a = s.invoke(&["group", "sub", "leaf", "a"]).unwrap();
        let b = s.invoke(&["group", "sub", "leaf", "b"]).unwrap();
        let (a_id, b_id) = (a.id().to_string(), b.id().to_string());
        let b_out = b.wait_timeout(TIMEOUT, |_| Value::Null).unwrap();
        let a_out = a.wait_timeout(TIMEOUT, |_| Value::Null).unwrap();
        assert_eq!(a_out.result(), Some(&json!({"word": "a"})));
        assert_eq!(b_out.result(), Some(&json!({"word": "b"})));
        assert!(a_out.messages.iter().all(|m| m.request_id() == Some(a_id.as_str())));
        assert!(b_out.messages.iter().all(|m| m.request_id() == Some(b_id.as_str())));

        // What concerns no open handle arrives on the session's own stream.
        s.cancel("nobody").unwrap();
        let message = s.recv_timeout(TIMEOUT).unwrap();
        assert_eq!(message.diagnostic(), Some("no running or queued request with id nobody"));
        assert_eq!(message.request_id(), Some("nobody"));

        // Detached invocations too.
        let id = s.invoke_detached(&["group", "sub", "leaf", "a"]).unwrap();
        let deadline = Instant::now() + TIMEOUT;
        loop {
            let m = s.recv_timeout(deadline - Instant::now()).unwrap();
            assert_eq!(m.request_id(), Some(id.as_str()));
            if matches!(m, Message::Session(SessionMessage { body: SessionBody::RequestFinish(_), .. })) {
                break;
            }
        }
    }
}

#[test]
fn cancel_interrupts_a_running_command_on_luajit() {
    for interpreter in interpreters() {
        let s = session(&interpreter);
        let handle = s.invoke(&["slow"]).unwrap();
        // Wait for the first tick, then cancel.
        loop {
            match handle.recv_timeout(TIMEOUT).unwrap() {
                Message::Event(Event { body: EventBody::Log(_), .. }) => break,
                _ => continue,
            }
        }
        let started = Instant::now();
        handle.cancel().unwrap();
        let outcome = handle.wait_timeout(TIMEOUT, |_| Value::Null).unwrap();
        if interpreter.contains("jit") {
            assert_eq!((outcome.status, outcome.exit_code), (Status::Interrupted, 130));
            assert!(started.elapsed() < Duration::from_secs(1));
        } else {
            // Plain Lua cannot poll stdin: the command runs to the end.
            assert_eq!(outcome.status, Status::Ok);
        }
    }
}

#[test]
fn sink_receives_session_level_messages() {
    for interpreter in interpreters() {
        let seen = Arc::new(Mutex::new(Vec::new()));
        let sink_seen = seen.clone();
        let s = Session::spawn_with(
            fixture(&interpreter, &["stdio"]),
            Options { sink: Some(Box::new(move |m| sink_seen.lock().unwrap().push(m))), ..Options::default() },
        )
        .unwrap();
        let id = s.invoke_detached(&["group", "sub", "leaf", "a"]).unwrap();
        s.close().unwrap();
        let seen = seen.lock().unwrap();
        assert!(seen.iter().any(|m| m.request_id() == Some(id.as_str())));
        assert!(matches!(
            seen.last(),
            Some(Message::Session(SessionMessage { body: SessionBody::SessionClosed(_), .. }))
        ));
    }
}

#[test]
fn one_shot_json_runs_decode_too() {
    for interpreter in interpreters() {
        let output = fixture(&interpreter, &["run", "fail-with-data"]).output().unwrap();
        assert_eq!(output.status.code(), Some(3));
        let messages: Vec<Message> =
            String::from_utf8(output.stdout).unwrap().lines().map(|l| Message::from_line(l).unwrap()).collect();
        assert!(messages.iter().all(|m| matches!(m, Message::Event(e) if e.request_id.is_none())));
        assert!(messages.iter().any(|m| m.diagnostic() == Some("verification failed")));
    }
}

#[cfg(unix)]
#[test]
fn unix_socket_transport_on_luajit() {
    let interpreters = interpreters();
    let Some(luajit) = interpreters.iter().find(|i| i.contains("jit")) else {
        eprintln!("skipped: no luajit");
        return;
    };
    let dir = std::env::temp_dir().join(format!("clingy-client-rs-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("s.sock");
    let path_text = path.to_str().unwrap().to_string();
    let mut server = fixture(luajit, &["unix", &path_text, "2"]).spawn().unwrap();
    let deadline = Instant::now() + TIMEOUT;
    while !path.exists() {
        assert!(Instant::now() < deadline, "socket never appeared");
        std::thread::sleep(Duration::from_millis(20));
    }
    // Two clients, one after the other; each is a session of its own.
    for word in ["a", "b"] {
        let s = Session::connect_unix(&path).unwrap();
        assert_eq!(s.ready().transport.as_deref(), Some("unix"));
        let outcome = run(&s, &["group", "sub", "leaf", word]);
        assert_eq!(outcome.result(), Some(&json!({ "word": word })));
        s.close().unwrap();
    }
    assert!(server.wait().unwrap().success());
    assert!(!path.exists(), "the server removes its socket");
    let _ = std::fs::remove_dir_all(&dir);
}
