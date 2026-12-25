//! Intelligram background requests (intelligram/docs/APP_INTEGRATION.md, "Background requests"): a model
//! call the server finishes without the app. iOS suspends the app, the connection drops, and the
//! reply is still there to read when the app comes back; if the app never confirmed it, the
//! user gets a notification.
//!
//! One call goes like this:
//! - `POST chat/completions` with `X-AIProxy-Background: 1`, a title and a ref unique to the call.
//!   The answer is the usual stream plus `X-AIProxy-Job`. The job id is handed on (and written to
//!   disk by the loop) before any of the body is read.
//! - Read to the end: `POST jobs/{id}/ack`, so nobody is notified.
//! - The connection breaks partway: never POST again (that would run and bill the call twice).
//!   `GET jobs/{id}/stream` replays the reply from its first byte and follows it live; the caller
//!   rebuilds the reply from nothing each time.
//! - The POST itself is lost before any header: `GET jobs?ref=` says whether it reached the server.
//! - Stopped by the user: `DELETE jobs/{id}`.
//!
//! The server only runs the model call. Tools run on the device, so the loop
//! ([`run_loop`](crate::agent::run_loop)) keeps a record of the step in progress next to the
//! saved thread, and a later launch carries on from it ([`check`]).

use crate::agent::{self, StreamEnd, http, http_error, read_sse};
use crate::{CoreError, Result};
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

const JOB: &str = "x-aiproxy-job";
const JOB_STATUS: &str = "x-aiproxy-job-status";
/// How often a lost reply is asked for again before the call gives up (the job stays on the server
/// for a week, and its record on disk). Time spent suspended doesn't count: the thread is frozen.
const ATTACH_TRIES: u32 = 90;

/// The background request a session is reading.
pub(crate) struct JobHandle {
    /// `{host}/api/v1`
    pub api: String,
    pub key: String,
    pub id: String,
}

pub(crate) type InFlight = Mutex<Option<JobHandle>>;

/// What a loop's model calls are sent with when they are background requests.
pub(crate) struct Background<'a> {
    /// Where the thread is saved, when the step in progress should survive a relaunch (not for a
    /// delegated chat: the manager's own step starts it again).
    pub dir: Option<&'a Path>,
    /// The notification's title.
    pub title: String,
    /// What comes back in the notification, around a part unique to each call:
    /// `board:{thread}` + `:{board}`, or `manager:{thread}` + nothing.
    pub reference: (String, String),
    pub in_flight: &'a InFlight,
}

static CALLS: AtomicU64 = AtomicU64::new(0);

impl Background<'_> {
    /// `X-AIProxy-Ref` for one call: `kind:thread:nonce[:board]`, at most 200 characters.
    pub(crate) fn call_reference(&self) -> String {
        let millis = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0);
        let nonce = format!("{millis:x}{:x}", CALLS.fetch_add(1, Ordering::Relaxed) % 16);
        format!("{}:{nonce}{}", self.reference.0, self.reference.1).chars().take(200).collect()
    }
}

/// "esp32-devboard: Add a regulator"
pub(crate) fn title(board: &str, chat: &str) -> String {
    match (board.trim(), chat.trim()) {
        ("", "") => "Traces".into(),
        (b, "") => b.into(),
        ("", c) => c.into(),
        (b, c) => format!("{b}: {c}"),
    }
}

/// What a notification's `aiproxy.ref` points to.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct AiProxyRef {
    /// The manager's chat; otherwise a board's own.
    pub manager: bool,
    /// The thread's id.
    pub thread: String,
    /// The board's name (empty for the manager).
    pub board: String,
}

/// Reads a ref this app sent with a background request (`board:{thread}:{nonce}:{board}` or
/// `manager:{thread}:{nonce}`). Nothing for anything else.
#[uniffi::export]
pub fn aiproxy_parse_ref(reference: String) -> Option<AiProxyRef> {
    let mut parts = reference.splitn(4, ':');
    let (kind, thread, _nonce) = (parts.next()?, parts.next()?, parts.next()?);
    let board = parts.next().unwrap_or("").to_string();
    if thread.is_empty() {
        return None;
    }
    match kind {
        "manager" => Some(AiProxyRef { manager: true, thread: thread.into(), board: String::new() }),
        "board" if !board.is_empty() => Some(AiProxyRef { manager: false, thread: thread.into(), board }),
        _ => None,
    }
}

/// Whether a board folder has a chat with an unfinished background step (to reopen it at launch).
#[uniffi::export]
pub fn aiproxy_pending_in(project_path: String) -> bool {
    std::fs::read_dir(pending_dir(&agent::threads_dir(Path::new(&project_path)))).map(|rd| rd.flatten().any(|e| e.path().extension().is_some_and(|x| x == "json"))).unwrap_or(false)
}

// MARK: the record of the step in progress

/// Beside `threads/`, so it is neither listed as a chat nor committed with the board.
fn pending_dir(threads: &Path) -> PathBuf {
    threads.parent().unwrap_or(threads).join("pending")
}

fn pending_path(threads: &Path, thread: &str) -> PathBuf {
    pending_dir(threads).join(format!("{thread}.json"))
}

/// `{"thread", "ref", "api", "started", "messages", "ui", "job"?}`: the call a thread is waiting for.
/// `messages` and `ui` are how long the thread was when the call was sent; `job` is there from the
/// moment the server named it.
pub(crate) fn write_pending(threads: &Path, thread: &str, record: &Value) {
    let _ = std::fs::create_dir_all(pending_dir(threads));
    let _ = std::fs::write(pending_path(threads, thread), record.to_string());
}

pub(crate) fn read_pending(threads: &Path, thread: &str) -> Option<Value> {
    serde_json::from_str(&std::fs::read_to_string(pending_path(threads, thread)).ok()?).ok()
}

pub(crate) fn clear_pending(threads: &Path, thread: &str) {
    let _ = std::fs::remove_file(pending_path(threads, thread));
}

// MARK: one call

/// What the reader of a background call is told.
pub(crate) enum Sse {
    /// The reply starts (again) from its first byte: forget what was built so far.
    Restart,
    Chunk(Value),
}

pub(crate) struct Call<'a> {
    pub title: &'a str,
    /// Unique to this call ([`Background::call_reference`]).
    pub reference: &'a str,
    pub cancel: &'a AtomicBool,
    pub in_flight: &'a InFlight,
    /// The server named the job: called before any of the reply is read.
    pub on_job: &'a mut dyn FnMut(&str),
    /// Read this job's reply instead of sending the call.
    pub resume: Option<String>,
    /// Set when the call gave up while its job may still be running: keep its record.
    pub unresolved: bool,
}

fn stopped() -> CoreError {
    CoreError::Model("stopped".into())
}

/// Percent-encoded UTF-8, for header values and query strings.
fn pct(s: &str) -> String {
    s.bytes().map(|b| if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect()
}

/// Sleeps before try `attempt` + 1, waking early when the turn is stopped.
fn pause(attempt: u32, cancel: &AtomicBool) {
    let total = if cfg!(test) { Duration::from_millis(20) } else { Duration::from_secs(1 << attempt.min(4)).min(Duration::from_secs(15)) };
    let slice = Duration::from_millis(200);
    let mut left = total;
    while !left.is_zero() && !cancel.load(Ordering::SeqCst) {
        let d = left.min(slice);
        std::thread::sleep(d);
        left -= d;
    }
}

/// One model call as a background request: sent (or, with `call.resume`, picked up), read to its
/// end through any number of lost connections, and confirmed. `on` gets the reply's events.
pub(crate) fn send(url: &str, headers: &[(&str, String)], body: &Value, key: &str, call: &mut Call, on: &mut dyn FnMut(Sse) -> Result<()>) -> Result<()> {
    let api = url.trim_end_matches("/chat/completions").to_string();
    let job = match call.resume.take() {
        Some(id) => id,
        None => match post(url, headers, body, &api, key, call, on)? {
            Some(id) => id,
            None => return Ok(()),
        },
    };
    *call.in_flight.lock().unwrap() = Some(JobHandle { api: api.clone(), key: key.to_string(), id: job.clone() });
    let read = attach(&api, key, &job, call, on);
    *call.in_flight.lock().unwrap() = None;
    // Read, or failed for good: either way seen here, so nobody is notified.
    if read.is_ok() || !(call.unresolved || call.cancel.load(Ordering::SeqCst)) {
        ack(&api, key, &job);
    }
    read
}

/// Sends the call. Nothing back: the whole reply was read (and confirmed, if it was a job). A job
/// id back: the reply has to be read from the job (the connection broke, or the POST was lost but
/// had reached the server).
fn post(url: &str, headers: &[(&str, String)], body: &Value, api: &str, key: &str, call: &mut Call, on: &mut dyn FnMut(Sse) -> Result<()>) -> Result<Option<String>> {
    let mut delay = if cfg!(test) { Duration::from_millis(20) } else { Duration::from_secs(2) };
    // A POST that got no answer may still have reached the server: look before sending again.
    let mut lost = false;
    for attempt in 0..4 {
        if call.cancel.load(Ordering::SeqCst) {
            return Err(stopped());
        }
        if lost {
            match find(api, key, call.reference) {
                Ok(Some(id)) => {
                    (call.on_job)(&id);
                    return Ok(Some(id));
                }
                Ok(None) => lost = false,
                Err(e) => {
                    if attempt == 3 {
                        call.unresolved = true;
                        return Err(e);
                    }
                    std::thread::sleep(delay);
                    delay *= 2;
                    continue;
                }
            }
        }
        let mut req = http().post(url).set("content-type", "application/json").set("accept", "text/event-stream");
        for (k, v) in headers {
            req = req.set(k, v);
        }
        req = req.set("x-aiproxy-background", "1").set("x-aiproxy-ref", call.reference);
        if !call.title.is_empty() {
            req = req.set("x-aiproxy-title", &pct(call.title));
        }
        match req.send_json(body.clone()) {
            Ok(r) => {
                let Some(job) = r.header(JOB).map(str::to_string) else {
                    // Not a background request after all (a server that doesn't know them): as any other call.
                    return match read_sse(r.into_reader(), &mut |v| on(Sse::Chunk(v))) {
                        Ok(_) => Ok(None),
                        Err(StreamEnd::Transport(e)) => Err(CoreError::Network(format!("the stream broke: {e}"))),
                        Err(StreamEnd::Event(e)) => Err(e),
                    };
                };
                (call.on_job)(&job);
                *call.in_flight.lock().unwrap() = Some(JobHandle { api: api.to_string(), key: key.to_string(), id: job.clone() });
                if call.cancel.load(Ordering::SeqCst) {
                    // Stopped between sending and the answer: `cancel` didn't know the job yet.
                    cancel_in_flight(call.in_flight);
                    return Err(stopped());
                }
                let read = read_sse(r.into_reader(), &mut |v| on(Sse::Chunk(v)));
                return match read {
                    Ok(true) => {
                        *call.in_flight.lock().unwrap() = None;
                        ack(api, key, &job);
                        Ok(None)
                    }
                    // Ended without saying so, or broke: the job has the rest.
                    Ok(false) | Err(StreamEnd::Transport(_)) => Ok(Some(job)),
                    Err(StreamEnd::Event(e)) => {
                        // The model's own error, already seen here: nothing to announce.
                        *call.in_flight.lock().unwrap() = None;
                        ack(api, key, &job);
                        Err(e)
                    }
                };
            }
            Err(ureq::Error::Status(code, r)) => {
                // A job that failed at once (the provider refused it): seen here, so nothing to announce.
                if let Some(job) = r.header(JOB).map(str::to_string) {
                    ack(api, key, &job);
                }
                let (err, retry) = http_error(code, r);
                if !retry || attempt == 3 {
                    return Err(err);
                }
            }
            Err(e) => {
                if attempt == 3 {
                    call.unresolved = true;
                    return Err(CoreError::Network(e.to_string()));
                }
                lost = true;
            }
        }
        std::thread::sleep(delay);
        delay *= 2;
    }
    unreachable!()
}

/// Reads a job's reply from its first byte (`GET jobs/{id}/stream`), again and again until it has
/// been read to its end. Never sends the call again.
fn attach(api: &str, key: &str, job: &str, call: &mut Call, on: &mut dyn FnMut(Sse) -> Result<()>) -> Result<()> {
    let url = format!("{api}/jobs/{job}/stream");
    for attempt in 0..ATTACH_TRIES {
        if call.cancel.load(Ordering::SeqCst) {
            return Err(stopped());
        }
        on(Sse::Restart)?;
        match http().get(&url).set("authorization", &format!("Bearer {key}")).set("accept", "text/event-stream").call() {
            Ok(r) => {
                let status = r.header(JOB_STATUS).unwrap_or("").to_string();
                match read_sse(r.into_reader(), &mut |v| on(Sse::Chunk(v))) {
                    Ok(true) => return Ok(()),
                    Ok(false) => match status.as_str() {
                        // Followed live to a quiet end: read it again to see how it finished.
                        "running" => {}
                        "failed" | "cancelled" => return Err(failure(api, key, job, &status)),
                        _ => return Ok(()),
                    },
                    Err(StreamEnd::Event(e)) => return Err(e),
                    Err(StreamEnd::Transport(_)) => {}
                }
            }
            Err(ureq::Error::Status(code, r)) => {
                // With the job's header it is the stored reply itself (the provider's error status).
                let stored = r.header(JOB).is_some();
                let (err, retry) = http_error(code, r);
                if stored || !retry {
                    return Err(err);
                }
            }
            Err(_) => {}
        }
        pause(attempt, call.cancel);
    }
    call.unresolved = true;
    Err(CoreError::Network("lost the connection to Traces AI. The reply is kept there: open this chat again to carry on".into()))
}

/// Why a job that didn't finish stopped, in the server's words.
fn failure(api: &str, key: &str, job: &str, status: &str) -> CoreError {
    if status == "cancelled" {
        return stopped();
    }
    let said = self::status(api, key, job).ok().and_then(|d| d["error"].as_str().map(str::to_string)).filter(|e| !e.is_empty());
    CoreError::Model(said.unwrap_or_else(|| "the request didn't finish".into()))
}

fn get(url: &str, key: &str) -> Result<Value> {
    match http().get(url).set("authorization", &format!("Bearer {key}")).timeout(Duration::from_secs(20)).call() {
        Ok(r) => r.into_json::<Value>().map_err(|e| CoreError::Network(e.to_string())),
        Err(ureq::Error::Status(code, r)) => Err(http_error(code, r).0),
        Err(e) => Err(CoreError::Network(e.to_string())),
    }
}

/// `GET jobs/{id}`: `{"status": "running" | "done" | "failed" | "cancelled", "error", …}`.
fn status(api: &str, key: &str, job: &str) -> Result<Value> {
    Ok(get(&format!("{api}/jobs/{job}"), key)?["data"].take())
}

/// The job a call with this ref started, if it reached the server.
fn find(api: &str, key: &str, reference: &str) -> Result<Option<String>> {
    Ok(get(&format!("{api}/jobs?ref={}", pct(reference)), key)?["data"][0]["id"].as_str().map(str::to_string))
}

/// `POST jobs/{id}/ack`: the app has the reply, so the user isn't notified. Best effort.
fn ack(api: &str, key: &str, job: &str) {
    for _ in 0..2 {
        if http().post(&format!("{api}/jobs/{job}/ack")).set("authorization", &format!("Bearer {key}")).timeout(Duration::from_secs(10)).call().is_ok() {
            return;
        }
    }
}

/// `DELETE jobs/{id}` for the call being read, off this thread (the caller is the app's main
/// thread). The server stops the model call, which also ends the read.
pub(crate) fn cancel_in_flight(in_flight: &InFlight) {
    let Some(h) = in_flight.lock().unwrap().take() else { return };
    std::thread::spawn(move || {
        for _ in 0..2 {
            if http().delete(&format!("{}/jobs/{}", h.api, h.id)).set("authorization", &format!("Bearer {}", h.key)).timeout(Duration::from_secs(10)).call().is_ok() {
                return;
            }
        }
    });
}

// MARK: picking a step up later

pub(crate) enum Resume {
    /// Read this job's reply and carry on.
    Attach(String),
    /// It failed on the server.
    Failed(CoreError),
    /// Stopped, expired, or never reached the server: forget it.
    Drop,
}

/// What became of the call a pending record describes. An error means it couldn't be checked now
/// (offline, signed in to another server): the record stays.
pub(crate) fn check(pending: &Value, api: &str, key: &str) -> Result<Resume> {
    if pending["api"].as_str() != Some(api) {
        return Err(CoreError::Invalid("this chat is waiting for a reply on another Traces AI server".into()));
    }
    if key.is_empty() {
        return Err(CoreError::Model("sign in to Traces AI in Settings".into()));
    }
    let job = match pending["job"].as_str() {
        Some(id) => id.to_string(),
        // Closed before the server answered: the ref says whether the call got there.
        None => match find(api, key, pending["ref"].as_str().unwrap_or(""))? {
            Some(id) => id,
            None => return Ok(Resume::Drop),
        },
    };
    let data = match status(api, key, &job) {
        Ok(d) => d,
        Err(CoreError::Http { status: 404, .. }) => return Ok(Resume::Drop),
        Err(e) => return Err(e),
    };
    Ok(match data["status"].as_str().unwrap_or("") {
        "cancelled" => Resume::Drop,
        "failed" => Resume::Failed(CoreError::Model(data["error"].as_str().filter(|e| !e.is_empty()).unwrap_or("the request didn't finish").to_string())),
        _ => Resume::Attach(job),
    })
}

#[cfg(test)]
mod tests;
