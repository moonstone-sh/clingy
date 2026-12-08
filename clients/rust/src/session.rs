//! A clingy.session.v1 client over any pair of byte streams.
//!
//! One reader thread decodes every line and routes it: messages about a
//! request opened with [`Session::invoke`] go to that request's
//! [`RequestHandle`]; everything else (session_ready, session-level
//! diagnostics, session_closed, and requests opened with
//! [`Session::invoke_detached`]) goes to the session's own stream
//! ([`Session::recv`]) or to the sink given in [`Options`].

use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::generated::*;
use crate::{Error, Message};

type Writer = Arc<Mutex<Box<dyn Write + Send>>>;
type Routes = Arc<Mutex<HashMap<String, Sender<Message>>>>;

/// How a session delivers what is not routed to a request handle.
pub struct Options {
    /// Receives every message that is not routed to a [`RequestHandle`], on
    /// the reader thread, instead of [`Session::recv`]. A GUI forwards them to
    /// its own event loop from here.
    pub sink: Option<Box<dyn FnMut(Message) + Send>>,
    /// How long to wait for `session_ready`.
    pub ready_timeout: Duration,
}

impl Default for Options {
    fn default() -> Self {
        Options { sink: None, ready_timeout: Duration::from_secs(30) }
    }
}

/// A running session.
pub struct Session {
    writer: Writer,
    routes: Routes,
    rx: Option<Receiver<Message>>,
    ready: SessionReady,
    next_id: AtomicU64,
    child: Option<Child>,
    reader: Option<JoinHandle<()>>,
    on_close: Option<Box<dyn FnOnce() + Send>>,
}

fn send_line(writer: &Writer, request: &Request) -> Result<(), Error> {
    let mut w = writer.lock().map_err(|_| Error::Closed)?;
    let line = request.to_line();
    w.write_all(line.as_bytes())?;
    w.write_all(b"\n")?;
    w.flush()?;
    Ok(())
}

impl Session {
    /// Starts `cmd` (a command that serves a Clingy session on stdio) with
    /// piped stdin and stdout; its stderr is left as `cmd` configures it.
    pub fn spawn(cmd: Command) -> Result<Session, Error> {
        Self::spawn_with(cmd, Options::default())
    }

    pub fn spawn_with(mut cmd: Command, options: Options) -> Result<Session, Error> {
        let mut child = cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
        let stdin = child.stdin.take().ok_or_else(|| Error::Protocol("no child stdin".into()))?;
        let stdout = child.stdout.take().ok_or_else(|| Error::Protocol("no child stdout".into()))?;
        match Self::from_streams_with(stdout, stdin, options) {
            Ok(mut session) => {
                session.child = Some(child);
                Ok(session)
            }
            Err(err) => {
                let _ = child.kill();
                let _ = child.wait();
                Err(err)
            }
        }
    }

    /// Connects to a session served on a Unix socket
    /// (`require("clingy.session").serve_unix(app, path)`).
    #[cfg(unix)]
    pub fn connect_unix(path: impl AsRef<std::path::Path>) -> Result<Session, Error> {
        Self::connect_unix_with(path, Options::default())
    }

    #[cfg(unix)]
    pub fn connect_unix_with(path: impl AsRef<std::path::Path>, options: Options) -> Result<Session, Error> {
        let stream = std::os::unix::net::UnixStream::connect(path)?;
        let reader = stream.try_clone()?;
        let closer = stream.try_clone()?;
        let mut session = Self::from_streams_with(reader, stream, options)?;
        session.on_close = Some(Box::new(move || {
            let _ = closer.shutdown(std::net::Shutdown::Both);
        }));
        Ok(session)
    }

    /// A session over any byte streams: `reader` carries the session's output,
    /// `writer` its input.
    pub fn from_streams(
        reader: impl Read + Send + 'static,
        writer: impl Write + Send + 'static,
    ) -> Result<Session, Error> {
        Self::from_streams_with(reader, writer, Options::default())
    }

    pub fn from_streams_with(
        reader: impl Read + Send + 'static,
        writer: impl Write + Send + 'static,
        options: Options,
    ) -> Result<Session, Error> {
        let routes: Routes = Arc::default();
        let (ready_tx, ready_rx) = mpsc::channel::<Result<SessionReady, Error>>();
        let (tx, rx) = mpsc::channel();
        let mut sink = options.sink;
        let use_channel = sink.is_none();
        let thread_routes = routes.clone();
        let reader = std::thread::Builder::new().name("clingy-session-reader".into()).spawn(move || {
            let mut ready_tx = Some(ready_tx);
            let mut deliver = |message: Message| {
                if let Some(sink) = sink.as_mut() {
                    sink(message);
                } else {
                    let _ = tx.send(message);
                }
            };
            for line in BufReader::new(reader).lines() {
                let Ok(line) = line else { break };
                // Only JSON objects are messages; tolerate whatever a wrapper prints.
                let Ok(value @ Value::Object(_)) = serde_json::from_str::<Value>(&line) else { continue };
                let message = match Message::from_value(value.clone()) {
                    Ok(message) => message,
                    // A known type with unexpected fields: hand it over undecoded.
                    Err(_) => Message::Unknown(value),
                };
                if let Some(ready) = ready_tx.take() {
                    match message {
                        Message::Session(SessionMessage { body: SessionBody::SessionReady(r), .. }) => {
                            let _ = ready.send(Ok(r));
                            continue;
                        }
                        other => {
                            let _ = ready.send(Err(Error::Protocol(format!(
                                "the first message was not session_ready: {other:?}"
                            ))));
                            return;
                        }
                    }
                }
                let finished =
                    matches!(&message, Message::Session(SessionMessage { body: SessionBody::RequestFinish(_), .. }));
                let route = message.request_id().and_then(|id| {
                    let mut routes = thread_routes.lock().unwrap();
                    if finished {
                        routes.remove(id)
                    } else {
                        routes.get(id).cloned()
                    }
                });
                match route {
                    Some(route) => {
                        let _ = route.send(message);
                    }
                    None => deliver(message),
                }
            }
            // Closed: open handles see Error::Closed once their senders drop.
            thread_routes.lock().unwrap().clear();
            if let Some(ready) = ready_tx.take() {
                let _ = ready.send(Err(Error::Closed));
            }
        })?;
        let ready = match ready_rx.recv_timeout(options.ready_timeout) {
            Ok(Ok(ready)) => ready,
            Ok(Err(err)) => return Err(err),
            Err(RecvTimeoutError::Timeout) => return Err(Error::Timeout),
            Err(RecvTimeoutError::Disconnected) => return Err(Error::Closed),
        };
        Ok(Session {
            writer: Arc::new(Mutex::new(Box::new(writer))),
            routes,
            rx: use_channel.then_some(rx),
            ready,
            next_id: AtomicU64::new(0),
            child: None,
            reader: Some(reader),
            on_close: None,
        })
    }

    /// The session's greeting: app name, version, transport, command graph.
    pub fn ready(&self) -> &SessionReady {
        &self.ready
    }

    fn new_id(&self) -> String {
        format!("r{}", self.next_id.fetch_add(1, Ordering::Relaxed) + 1)
    }

    /// Runs `argv`; its messages arrive on the returned handle.
    pub fn invoke<S: AsRef<str>>(&self, argv: &[S]) -> Result<RequestHandle, Error> {
        let id = self.new_id();
        let (tx, rx) = mpsc::channel();
        self.routes.lock().unwrap().insert(id.clone(), tx);
        let request = Request::InvokeRequest(InvokeRequest {
            id: id.clone(),
            argv: argv.iter().map(|s| s.as_ref().to_string()).collect(),
        });
        if let Err(err) = send_line(&self.writer, &request) {
            self.routes.lock().unwrap().remove(&id);
            return Err(err);
        }
        Ok(RequestHandle { id, rx, writer: self.writer.clone() })
    }

    /// Runs `argv`; its messages arrive with everything else (on
    /// [`Session::recv`] or the sink), tagged with the returned id.
    pub fn invoke_detached<S: AsRef<str>>(&self, argv: &[S]) -> Result<String, Error> {
        let id = self.new_id();
        let request = Request::InvokeRequest(InvokeRequest {
            id: id.clone(),
            argv: argv.iter().map(|s| s.as_ref().to_string()).collect(),
        });
        send_line(&self.writer, &request)?;
        Ok(id)
    }

    /// Sends any request as is.
    pub fn send(&self, request: &Request) -> Result<(), Error> {
        send_line(&self.writer, request)
    }

    pub fn cancel(&self, request_id: &str) -> Result<(), Error> {
        self.send(&Request::CancelRequest(CancelRequest { id: request_id.to_string() }))
    }

    pub fn answer(&self, request_id: &str, prompt_id: &str, value: Value) -> Result<(), Error> {
        self.send(&Request::PromptResponseRequest(PromptResponseRequest {
            id: request_id.to_string(),
            prompt_id: prompt_id.to_string(),
            value: (!value.is_null()).then_some(value),
        }))
    }

    /// Asks the session to close; `session_closed` follows.
    pub fn shutdown(&self) -> Result<(), Error> {
        self.send(&Request::ShutdownRequest(ShutdownRequest {}))
    }

    fn channel(&self) -> Result<&Receiver<Message>, Error> {
        self.rx.as_ref().ok_or_else(|| Error::Protocol("this session delivers to its sink".into()))
    }

    /// The next message not routed to a request handle; Err(Closed) at the end.
    pub fn recv(&self) -> Result<Message, Error> {
        self.channel()?.recv().map_err(|_| Error::Closed)
    }

    pub fn recv_timeout(&self, timeout: Duration) -> Result<Message, Error> {
        self.channel()?.recv_timeout(timeout).map_err(|e| match e {
            RecvTimeoutError::Timeout => Error::Timeout,
            RecvTimeoutError::Disconnected => Error::Closed,
        })
    }

    /// Shuts the session down and waits for the child (if any) to exit.
    pub fn close(mut self) -> Result<Option<std::process::ExitStatus>, Error> {
        self.close_inner()
    }

    fn close_inner(&mut self) -> Result<Option<std::process::ExitStatus>, Error> {
        let _ = self.shutdown();
        // Dropping the writer closes the child's stdin: EOF also ends a session.
        if let Ok(mut w) = self.writer.lock() {
            *w = Box::new(std::io::sink());
        }
        let status = match self.child.take() {
            Some(mut child) => Some(child.wait()?),
            None => None,
        };
        if let Some(close) = self.on_close.take() {
            close();
        }
        if let Some(reader) = self.reader.take() {
            let _ = reader.join();
        }
        Ok(status)
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        let _ = self.close_inner();
    }
}

/// One invocation's messages, from its first event to its `request_finish`.
pub struct RequestHandle {
    id: String,
    rx: Receiver<Message>,
    writer: Writer,
}

/// What an invocation did, collected by [`RequestHandle::wait`].
#[derive(Debug, Clone, PartialEq)]
pub struct Outcome {
    pub request_id: String,
    pub status: Status,
    pub exit_code: i64,
    /// Every message of the request, in order (events, prompts, the finish).
    pub messages: Vec<Message>,
    /// `data` of every `result` event, in order.
    pub results: Vec<Value>,
    /// Every failure text: events.v1 `diagnostic` events and session
    /// `diagnostic` messages about this request.
    pub diagnostics: Vec<String>,
}

impl Outcome {
    /// The last result's data: what the command returned.
    pub fn result(&self) -> Option<&Value> {
        self.results.last()
    }

    /// The events.v1 events of the invocation.
    pub fn events(&self) -> impl Iterator<Item = &Event> {
        self.messages.iter().filter_map(|m| match m {
            Message::Event(e) => Some(e),
            _ => None,
        })
    }
}

impl RequestHandle {
    pub fn id(&self) -> &str {
        &self.id
    }

    /// The next message of this request; Err(Closed) after its request_finish
    /// or when the session ends.
    pub fn recv(&self) -> Result<Message, Error> {
        self.rx.recv().map_err(|_| Error::Closed)
    }

    pub fn recv_timeout(&self, timeout: Duration) -> Result<Message, Error> {
        self.rx.recv_timeout(timeout).map_err(|e| match e {
            RecvTimeoutError::Timeout => Error::Timeout,
            RecvTimeoutError::Disconnected => Error::Closed,
        })
    }

    pub fn cancel(&self) -> Result<(), Error> {
        send_line(&self.writer, &Request::CancelRequest(CancelRequest { id: self.id.clone() }))
    }

    /// Answers one of this request's prompts; `Value::Null` takes the default.
    pub fn answer(&self, prompt_id: &str, value: Value) -> Result<(), Error> {
        send_line(
            &self.writer,
            &Request::PromptResponseRequest(PromptResponseRequest {
                id: self.id.clone(),
                prompt_id: prompt_id.to_string(),
                value: (!value.is_null()).then_some(value),
            }),
        )
    }

    /// Collects messages until `request_finish`, answering prompts with
    /// `on_prompt` (return `Value::Null` for the default).
    pub fn wait(self, on_prompt: impl FnMut(&Prompt) -> Value) -> Result<Outcome, Error> {
        self.wait_until(None, on_prompt)
    }

    /// As [`RequestHandle::wait`], failing with Err(Timeout) after `timeout`.
    pub fn wait_timeout(self, timeout: Duration, on_prompt: impl FnMut(&Prompt) -> Value) -> Result<Outcome, Error> {
        self.wait_until(Some(Instant::now() + timeout), on_prompt)
    }

    fn wait_until(
        self,
        deadline: Option<Instant>,
        mut on_prompt: impl FnMut(&Prompt) -> Value,
    ) -> Result<Outcome, Error> {
        let mut outcome = Outcome {
            request_id: self.id.clone(),
            status: Status::Unknown,
            exit_code: -1,
            messages: Vec::new(),
            results: Vec::new(),
            diagnostics: Vec::new(),
        };
        loop {
            let message = match deadline {
                None => self.recv()?,
                Some(deadline) => self.recv_timeout(deadline.saturating_duration_since(Instant::now()))?,
            };
            if let Some(text) = message.diagnostic() {
                outcome.diagnostics.push(text.to_string());
            }
            let mut done = false;
            match &message {
                Message::Event(Event { body: EventBody::CommandResult(r), .. }) => {
                    outcome.results.push(r.data.clone().unwrap_or(Value::Null));
                }
                Message::Session(SessionMessage { body: SessionBody::Prompt(p), .. }) => {
                    let answer = on_prompt(p);
                    self.answer(&p.prompt_id, answer)?;
                }
                Message::Session(SessionMessage { body: SessionBody::RequestFinish(f), .. }) => {
                    outcome.status = f.status;
                    outcome.exit_code = f.exit_code;
                    done = true;
                }
                _ => {}
            }
            outcome.messages.push(message);
            if done {
                return Ok(outcome);
            }
        }
    }
}
