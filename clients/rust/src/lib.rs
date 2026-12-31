//! Typed client for Clingy's wire protocols.
//!
//! * [`generated`] has a serde type for every `clingy.events.v1` event, every
//!   `clingy.session.v1` message and request. It is generated from the Valua
//!   declarations in `src/clingy/protocol.lua` (`moon run scripts/protocol.lua`), the same
//!   source as the JSON Schema files in `schemas/`.
//! * [`Message`] decodes any line a Clingy process writes.
//! * [`Session`] drives a session: a child process over pipes
//!   ([`Session::spawn`]), a Unix socket ([`Session::connect_unix`]) or any
//!   pair of streams ([`Session::from_streams`]).
//!
//! ```no_run
//! use clingy_client::{Session, Status};
//! use std::process::Command;
//!
//! let mut cmd = Command::new("luajit");
//! cmd.args(["src/main.lua", "serve"]);
//! let session = Session::spawn(cmd)?;
//! let outcome = session.invoke(&["instance", "list"])?.wait(|_prompt| serde_json::Value::Null)?;
//! assert_eq!(outcome.status, Status::Ok);
//! println!("{:?}", outcome.result());
//! # Ok::<(), clingy_client::Error>(())
//! ```

#[rustfmt::skip]
pub mod generated;
mod session;

pub use generated::*;
pub use session::{Options, Outcome, RequestHandle, Session};

use serde_json::Value;
use std::fmt;

/// Any line a Clingy process writes: an event (one-shot `--json` runs and
/// sessions), a session message, or something this version does not know.
#[derive(Debug, Clone, PartialEq)]
pub enum Message {
    Event(Event),
    Session(SessionMessage),
    /// A JSON object with another (or no) `protocol`: skip it.
    Unknown(Value),
}

impl Message {
    /// Decodes one JSON object. Unknown protocols become [`Message::Unknown`];
    /// unknown `type`s of a known protocol become `EventBody::Unknown` /
    /// `SessionBody::Unknown`. A known type with wrong fields is an error.
    pub fn from_value(value: Value) -> Result<Self, Error> {
        match value.get("protocol").and_then(Value::as_str) {
            Some(EVENTS_PROTOCOL) => Ok(Message::Event(serde_json::from_value(value)?)),
            Some(SESSION_PROTOCOL) => Ok(Message::Session(serde_json::from_value(value)?)),
            _ => Ok(Message::Unknown(value)),
        }
    }

    /// Decodes one line of output.
    pub fn from_line(line: &str) -> Result<Self, Error> {
        Self::from_value(serde_json::from_str(line)?)
    }

    /// The session request this message is about, if any.
    pub fn request_id(&self) -> Option<&str> {
        match self {
            Message::Event(e) => e.request_id.as_deref(),
            Message::Session(s) => match &s.body {
                SessionBody::Prompt(p) => Some(&p.request_id),
                SessionBody::RequestFinish(f) => Some(&f.request_id),
                SessionBody::SessionDiagnostic(d) => d.request_id.as_deref(),
                _ => None,
            },
            Message::Unknown(v) => v.get("request_id").and_then(Value::as_str),
        }
    }

    /// The human-readable text of a failure: an events.v1 `diagnostic` or a
    /// session `diagnostic`. Both kinds explain why a request did not do what
    /// was asked; a client that shows errors should read this, not one type.
    pub fn diagnostic(&self) -> Option<&str> {
        match self {
            Message::Event(Event { body: EventBody::Diagnostic(d), .. }) => Some(&d.message),
            Message::Session(SessionMessage { body: SessionBody::SessionDiagnostic(d), .. }) => Some(&d.message),
            _ => None,
        }
    }
}

impl Request {
    /// The request as one line (without the newline).
    pub fn to_line(&self) -> String {
        serde_json::to_string(self).expect("requests always serialize")
    }
}

/// Errors of the client.
#[derive(Debug)]
pub enum Error {
    Io(std::io::Error),
    Json(serde_json::Error),
    /// The session broke the protocol (e.g. its first line was not session_ready).
    Protocol(String),
    /// The session closed before the answer arrived.
    Closed,
    /// Nothing arrived in time.
    Timeout,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Io(e) => write!(f, "clingy session I/O: {e}"),
            Error::Json(e) => write!(f, "clingy protocol JSON: {e}"),
            Error::Protocol(m) => write!(f, "clingy protocol: {m}"),
            Error::Closed => write!(f, "clingy session closed"),
            Error::Timeout => write!(f, "clingy session timed out"),
        }
    }
}

impl std::error::Error for Error {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Error::Io(e) => Some(e),
            Error::Json(e) => Some(e),
            _ => None,
        }
    }
}

impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Error::Io(e)
    }
}

impl From<serde_json::Error> for Error {
    fn from(e: serde_json::Error) -> Self {
        Error::Json(e)
    }
}
