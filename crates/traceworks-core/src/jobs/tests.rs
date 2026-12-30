//! Background requests against a local stand-in for Intelligram (nothing here reaches a real host):
//! the headers, the job id, the ack, a connection that drops mid-reply, a POST that gets no
//! answer, picking a step up after a relaunch, and stopping.

use super::*;
use crate::EngineHost;
use crate::agent::{Agent, AgentListener, Busy, Harness, ModelConfig, Thread, new_thread, resume_step, run_loop, save_thread, threads_dir};
use crate::project::Project;
use crate::tools::ToolOutput;
use serde_json::json;
use std::sync::Arc;

enum Reply {
    /// A whole answer: status line, extra headers, body.
    Full(&'static str, Vec<(&'static str, String)>, String),
    /// 200, then the connection breaks after this much of the body.
    Cut(Vec<(&'static str, String)>, String),
    /// 200 and this much of the body, then nothing until the flag is set; then the connection closes.
    Hold(Vec<(&'static str, String)>, String, Arc<AtomicBool>),
    /// The connection closes without an answer.
    Drop,
}

struct Stub {
    /// `{host}/api/v1`
    api: String,
    /// Every request as received, in order.
    log: Arc<Mutex<Vec<String>>>,
}

impl Stub {
    /// How many requests started with `line` ("POST /api/v1/chat/completions").
    fn count(&self, line: &str) -> usize {
        self.log.lock().unwrap().iter().filter(|r| r.starts_with(line)).count()
    }
    fn first(&self, line: &str) -> String {
        self.log.lock().unwrap().iter().find(|r| r.starts_with(line)).cloned().unwrap_or_default().to_ascii_lowercase()
    }
}

/// Answers every request with what `handler(request line, how many requests with that line came before)` says.
fn stub(handler: impl Fn(&str, usize) -> Reply + Send + Sync + 'static) -> Stub {
    use std::io::{Read, Write};
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let log = Arc::new(Mutex::new(Vec::<String>::new()));
    let (seen, handler) = (log.clone(), Arc::new(handler));
    std::thread::spawn(move || {
        for sock in listener.incoming() {
            let Ok(mut sock) = sock else { break };
            let (seen, handler) = (seen.clone(), handler.clone());
            std::thread::spawn(move || {
                let mut req = Vec::new();
                let mut buf = [0u8; 65536];
                loop {
                    let n = sock.read(&mut buf).unwrap_or(0);
                    req.extend_from_slice(&buf[..n]);
                    let text = String::from_utf8_lossy(&req).to_string();
                    if let Some(end) = text.find("\r\n\r\n") {
                        let len = text[..end].lines().find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap_or(0))).unwrap_or(0);
                        if req.len() >= end + 4 + len {
                            break;
                        }
                    }
                    if n == 0 {
                        return;
                    }
                }
                let text = String::from_utf8_lossy(&req).to_string();
                let line = text.lines().next().unwrap_or("").trim_end_matches(" HTTP/1.1").to_string();
                // Told apart by path, not query.
                let route = line.split('?').next().unwrap_or("").to_string();
                let nth = {
                    let mut seen = seen.lock().unwrap();
                    let nth = seen.iter().filter(|r| r.split('?').next().unwrap_or("").lines().next().unwrap_or("").trim_end_matches(" HTTP/1.1") == route).count();
                    seen.push(text.clone());
                    nth
                };
                let head = |status: &str, headers: &[(&'static str, String)], len: usize| {
                    let extra: String = headers.iter().map(|(k, v)| format!("{k}: {v}\r\n")).collect();
                    format!("HTTP/1.1 {status}\r\ncontent-type: text/event-stream\r\n{extra}content-length: {len}\r\nconnection: close\r\n\r\n")
                };
                match handler(&route, nth) {
                    Reply::Full(status, headers, body) => {
                        let _ = sock.write_all(head(status, &headers, body.len()).as_bytes());
                        let _ = sock.write_all(body.as_bytes());
                    }
                    Reply::Cut(headers, body) => {
                        let _ = sock.write_all(head("200 OK", &headers, body.len() + 4096).as_bytes());
                        let _ = sock.write_all(body.as_bytes());
                    }
                    Reply::Hold(headers, body, release) => {
                        let _ = sock.write_all(head("200 OK", &headers, body.len() + 4096).as_bytes());
                        let _ = sock.write_all(body.as_bytes());
                        let _ = sock.flush();
                        while !release.load(Ordering::SeqCst) {
                            std::thread::sleep(Duration::from_millis(5));
                        }
                    }
                    Reply::Drop => {}
                }
            });
        }
    });
    Stub { api: format!("http://{addr}/api/v1"), log }
}

fn ok() -> Reply {
    Reply::Full("200 OK", vec![], "{\"ok\":true}".into())
}

fn job(id: &str) -> Vec<(&'static str, String)> {
    vec![("x-aiproxy-job", id.to_string())]
}

fn replay(id: &str, status: &str) -> Vec<(&'static str, String)> {
    vec![("x-aiproxy-job", id.to_string()), ("x-aiproxy-job-status", status.to_string())]
}

/// A reply that thinks, says "Hello" and calls `read_file`: its first `events` events (all 7 with `[DONE]`).
fn step_one(events: usize) -> String {
    let all = [
        json!({"model": "x/y", "choices": [{"delta": {"reasoning": "Hmm."}}]}).to_string(),
        json!({"choices": [{"delta": {"content": "Hel"}}]}).to_string(),
        json!({"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "c1", "function": {"name": "read_file", "arguments": "{\"path\": "}}]}}]}).to_string(),
        json!({"choices": [{"delta": {"content": "lo"}}]}).to_string(),
        json!({"choices": [{"delta": {"tool_calls": [{"index": 0, "function": {"arguments": "\"index.tsx\"}"}}]}}]}).to_string(),
        json!({"choices": [{"delta": {}, "finish_reason": "tool_calls"}], "usage": {"prompt_tokens": 9, "completion_tokens": 4, "cost": 0.01}}).to_string(),
        "[DONE]".to_string(),
    ];
    all.iter().take(events).map(|e| format!("data: {e}\n\n")).collect()
}

fn words(text: &str) -> String {
    format!(
        "data: {}\n\ndata: {}\n\ndata: [DONE]\n\n",
        json!({"model": "x/y", "choices": [{"delta": {"content": text}}]}),
        json!({"choices": [{"delta": {}, "finish_reason": "stop"}], "usage": {"prompt_tokens": 5, "completion_tokens": 2, "cost": 0.001}})
    )
}

fn config(api: &str, background: bool) -> ModelConfig {
    ModelConfig { provider: "openrouter".into(), base_url: api.into(), model: "x/y".into(), api_key: "sk-aip-test".into(), vision: false, effort: String::new(), background, compact_model: String::new(), context_window: 0 }
}

/// Every tool answers "fine".
struct Tools(Vec<String>);
impl Harness for Tools {
    fn tool_defs(&self) -> Vec<Value> {
        vec![]
    }
    fn call(&mut self, _id: &str, name: &str, args: &Value, _emit: &mut dyn FnMut(Value, bool)) -> ToolOutput {
        self.0.push(format!("{name} {args}"));
        ToolOutput::ok("fine", "fine")
    }
}

fn asked(text: &str) -> Thread {
    let mut th = new_thread();
    th.ui.push(json!({"type": "user", "text": text}));
    th.messages.push(crate::agent::user_message(text, ""));
    th
}

/// Runs the loop on `th` as a board's chat would, collecting the events.
fn run(th: &mut Thread, cfg: &ModelConfig, dir: &Path, tools: &mut Tools, resume: Option<String>) -> (Result<agent::Outcome>, Vec<Value>) {
    let (cancel, in_flight) = (AtomicBool::new(false), Mutex::new(None));
    let bg = Background { dir: Some(dir), title: title("My board", &agent::thread_title(th)), reference: (format!("board:{}", th.id), ":My board".into()), in_flight: &in_flight };
    let mut events = Vec::new();
    let out = run_loop(th, cfg, "sys", &cancel, tools, &bg, resume, &mut |ev, _| events.push(ev.clone()));
    (out, events)
}

#[test]
fn background_headers_job_id_and_ack() {
    let dir = tempfile::tempdir().unwrap();
    let threads = dir.path().join("threads");
    // The record on disk at the moment the ack arrives.
    let at_ack = Arc::new(Mutex::new(None::<Value>));
    let (snap, pending) = (at_ack.clone(), dir.path().join("pending"));
    let s = stub(move |route, _| match route {
        "POST /api/v1/chat/completions" => Reply::Full("200 OK", job("job_1"), words("Hello")),
        "POST /api/v1/jobs/job_1/ack" => {
            let file = std::fs::read_dir(&pending).ok().and_then(|mut d| d.next()).and_then(|e| e.ok()).map(|e| e.path());
            *snap.lock().unwrap() = file.and_then(|p| serde_json::from_str(&std::fs::read_to_string(p).ok()?).ok());
            ok()
        }
        other => panic!("unexpected {other}"),
    });
    let mut th = asked("Add a cap");
    let (out, _) = run(&mut th, &config(&s.api, true), &threads, &mut Tools(vec![]), None);
    assert_eq!(out.unwrap().summary, "Hello");
    let post = s.first("POST /api/v1/chat/completions");
    assert!(post.contains("x-aiproxy-background: 1"), "{post}");
    assert!(post.contains("x-aiproxy-title: my%20board%3a%20add%20a%20cap"), "{post}");
    assert!(post.contains(&format!("x-aiproxy-ref: board:{}:", th.id)) && post.contains(":my board\r\n"), "{post}");
    assert!(post.contains("authorization: bearer sk-aip-test"));
    // The job id was on disk, with where the thread stood, before the reply had been confirmed.
    let rec = at_ack.lock().unwrap().clone().expect("a pending record while the call ran");
    assert_eq!((rec["job"].as_str(), rec["messages"].as_u64(), rec["thread"].as_str()), (Some("job_1"), Some(1), Some(th.id.as_str())));
    assert_eq!(aiproxy_parse_ref(rec["ref"].as_str().unwrap().into()), Some(AiProxyRef { manager: false, thread: th.id.clone(), board: "My board".into() }));
    // Afterwards: confirmed once, the record gone, the thread saved with the reply.
    assert_eq!((s.count("POST /api/v1/chat/completions"), s.count("POST /api/v1/jobs/job_1/ack")), (1, 1));
    assert!(read_pending(&threads, &th.id).is_none());
    assert_eq!(agent::load_thread(&threads.join(format!("{}.json", th.id))).unwrap().messages.len(), 2);

    // A user's own OpenRouter key: the plain request, nothing else.
    let s = stub(|route, _| match route {
        "POST /api/v1/chat/completions" => Reply::Full("200 OK", vec![], words("Hello")),
        other => panic!("unexpected {other}"),
    });
    let mut th = asked("Add a cap");
    let (out, _) = run(&mut th, &config(&s.api, false), &threads, &mut Tools(vec![]), None);
    assert_eq!(out.unwrap().summary, "Hello");
    assert!(!s.first("POST /api/v1/chat/completions").contains("x-aiproxy"));
    assert_eq!(s.log.lock().unwrap().len(), 1);
    assert!(!threads.join(format!("{}.json", th.id)).exists() || read_pending(&threads, &th.id).is_none());
}

#[test]
fn dropped_connection_reattaches_without_posting_again() {
    let dir = tempfile::tempdir().unwrap();
    let threads = dir.path().join("threads");
    let s = stub(|route, nth| match (route, nth) {
        // The reply breaks after "Hel" and half a tool call…
        ("POST /api/v1/chat/completions", 0) => Reply::Cut(job("job_1"), step_one(3)),
        // …the replay breaks a little later…
        ("GET /api/v1/jobs/job_1/stream", 0) => Reply::Cut(replay("job_1", "running"), step_one(5)),
        // …a server hiccup…
        ("GET /api/v1/jobs/job_1/stream", 1) => Reply::Full("503 Service Unavailable", vec![], "{}".into()),
        // …and then it comes through.
        ("GET /api/v1/jobs/job_1/stream", 2) => Reply::Full("200 OK", replay("job_1", "done"), step_one(7)),
        ("POST /api/v1/chat/completions", 1) => Reply::Full("200 OK", job("job_2"), words("Done.")),
        ("POST /api/v1/jobs/job_1/ack", 0) | ("POST /api/v1/jobs/job_2/ack", 0) => ok(),
        other => panic!("unexpected {other:?}"),
    });
    let mut th = asked("Read the board");
    let mut tools = Tools(vec![]);
    let (out, events) = run(&mut th, &config(&s.api, true), &threads, &mut tools, None);
    assert_eq!(out.unwrap().summary, "Done.");
    // One POST per step, never a second for the reply that broke.
    assert_eq!(s.count("POST /api/v1/chat/completions"), 2);
    assert_eq!(s.count("GET /api/v1/jobs/job_1/stream"), 3);
    assert_eq!((s.count("POST /api/v1/jobs/job_1/ack"), s.count("POST /api/v1/jobs/job_2/ack")), (1, 1));
    // The step was rebuilt from nothing: the text once, one whole tool call, run once.
    let said = th.messages[1]["content"].as_array().unwrap();
    assert_eq!((said.len(), said[0]["text"].as_str()), (2, Some("Hello")));
    assert_eq!((said[1]["id"].as_str(), said[1]["name"].as_str(), &said[1]["input"]), (Some("c1"), Some("read_file"), &json!({"path": "index.tsx"})));
    assert_eq!(tools.0, vec!["read_file {\"path\":\"index.tsx\"}".to_string()]);
    assert_eq!(th.messages.len(), 4);
    // The thinking reached the panel once, though it was read three times.
    let live: String = events.iter().filter(|e| e["type"] == "thinking_delta").filter_map(|e| e["text"].as_str()).collect();
    assert_eq!(live, "Hmm.");
    assert_eq!(events.iter().filter(|e| e["type"] == "text" && e["text"] == "Hello").count(), 1);
    assert_eq!(th.ui.iter().filter(|e| e["type"] == "thinking").count(), 1);
    assert!(read_pending(&threads, &th.id).is_none());
}

#[test]
fn lost_post_is_looked_up_by_ref_before_sending_again() {
    let dir = tempfile::tempdir().unwrap();
    let threads = dir.path().join("threads");
    let s = stub(|route, nth| match (route, nth) {
        // The request arrives, the answer never does.
        ("POST /api/v1/chat/completions", 0) => Reply::Drop,
        ("GET /api/v1/jobs", 0) => Reply::Full("200 OK", vec![], json!({"data": [{"id": "job_7", "status": "running"}]}).to_string()),
        ("GET /api/v1/jobs/job_7/stream", 0) => Reply::Full("200 OK", replay("job_7", "running"), words("Here.")),
        ("POST /api/v1/jobs/job_7/ack", 0) => ok(),
        other => panic!("unexpected {other:?}"),
    });
    let mut th = asked("Hi");
    let (out, _) = run(&mut th, &config(&s.api, true), &threads, &mut Tools(vec![]), None);
    assert_eq!(out.unwrap().summary, "Here.");
    assert_eq!(s.count("POST /api/v1/chat/completions"), 1);
    // Asked with the same ref the POST carried.
    let sent = s.first("POST /api/v1/chat/completions");
    let reference = sent.lines().find_map(|l| l.strip_prefix("x-aiproxy-ref: ")).unwrap().trim().to_string();
    assert!(s.first("GET /api/v1/jobs?ref=").contains(&format!("ref={}", pct(&reference).to_ascii_lowercase())));

    // Never reached the server (an empty list): only then is it sent again.
    let s = stub(|route, nth| match (route, nth) {
        ("POST /api/v1/chat/completions", 0) => Reply::Drop,
        ("GET /api/v1/jobs", 0) => Reply::Full("200 OK", vec![], json!({"data": []}).to_string()),
        ("POST /api/v1/chat/completions", 1) => Reply::Full("200 OK", job("job_8"), words("Here.")),
        ("POST /api/v1/jobs/job_8/ack", 0) => ok(),
        other => panic!("unexpected {other:?}"),
    });
    let mut th = asked("Hi");
    let (out, _) = run(&mut th, &config(&s.api, true), &threads, &mut Tools(vec![]), None);
    assert_eq!(out.unwrap().summary, "Here.");
    assert_eq!(s.count("POST /api/v1/chat/completions"), 2);
}

#[test]
fn failed_and_expired_jobs() {
    let dir = tempfile::tempdir().unwrap();
    let threads = dir.path().join("threads");
    // The reply breaks and the job is gone (kept 7 days): the usual error, with the server's words.
    let s = stub(|route, _| match route {
        "POST /api/v1/chat/completions" => Reply::Cut(job("job_1"), step_one(2)),
        "GET /api/v1/jobs/job_1/stream" => Reply::Full("404 Not Found", vec![], json!({"error": {"message": "No such background request.", "code": "job_not_found"}}).to_string()),
        "POST /api/v1/jobs/job_1/ack" => ok(),
        other => panic!("unexpected {other}"),
    });
    let mut th = asked("Hi");
    let (out, events) = run(&mut th, &config(&s.api, true), &threads, &mut Tools(vec![]), None);
    match out {
        Err(CoreError::Http { status: 404, code, .. }) => assert_eq!(code, "job_not_found"),
        other => panic!("expected job_not_found, got {:?}", other.map(|o| o.summary)),
    }
    assert_eq!(s.count("POST /api/v1/chat/completions"), 1);
    assert_eq!(events.iter().filter(|e| e["type"] == "error" && e["status"] == 404).count(), 1);
    assert_eq!(th.ui.last().unwrap()["type"], "error");
    assert!(read_pending(&threads, &th.id).is_none());

    // The job failed partway on the server: its replay ends early and says so.
    let s = stub(|route, _| match route {
        "POST /api/v1/chat/completions" => Reply::Cut(job("job_2"), step_one(2)),
        "GET /api/v1/jobs/job_2/stream" => Reply::Full("200 OK", replay("job_2", "failed"), step_one(2)),
        "GET /api/v1/jobs/job_2" => Reply::Full("200 OK", vec![], json!({"data": {"id": "job_2", "status": "failed", "error": "The connection to the model provider was lost."}}).to_string()),
        "POST /api/v1/jobs/job_2/ack" => ok(),
        other => panic!("unexpected {other}"),
    });
    let mut th = asked("Hi");
    let (out, _) = run(&mut th, &config(&s.api, true), &threads, &mut Tools(vec![]), None);
    assert_eq!(out.err().unwrap().to_string(), "model: The connection to the model provider was lost.");
    assert_eq!(s.count("POST /api/v1/chat/completions"), 1);
    assert_eq!(th.messages.len(), 1);
}

struct FixtureHost;
impl EngineHost for FixtureHost {
    fn compile(&self, _files: String, _autoroute: bool) -> String {
        "{\"circuitJson\": [], \"errors\": [], \"ms\": 1}".into()
    }
    fn run_drc(&self, _cj: String) -> String {
        "{\"violations\": []}".into()
    }
    fn render_snapshot(&self, _view: String, _hl: Vec<String>) -> Vec<u8> {
        vec![]
    }
    fn export_fab(&self, _f: Vec<String>) -> String {
        "{\"error\": \"not in tests\"}".into()
    }
}

struct Events(Mutex<Vec<Value>>);
impl AgentListener for Events {
    fn on_event(&self, event_json: String) {
        self.0.lock().unwrap().push(serde_json::from_str(&event_json).unwrap());
    }
}
impl Events {
    fn of(&self, kind: &str) -> Vec<Value> {
        self.0.lock().unwrap().iter().filter(|e| e["type"] == kind).cloned().collect()
    }
}

fn board() -> (tempfile::TempDir, Arc<Project>) {
    fn copy_dir(from: &Path, to: &Path) {
        std::fs::create_dir_all(to).unwrap();
        for e in std::fs::read_dir(from).unwrap().flatten() {
            let p = e.path();
            // A repo left in the template folder (it was opened as a board once) is not part of the template.
            if e.file_name() == ".git" { continue; }
            if p.is_dir() { copy_dir(&p, &to.join(e.file_name())) } else { std::fs::copy(&p, to.join(e.file_name())).map(|_| ()).unwrap() }
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let dest = dir.path().join("esp32-s3-devboard");
    copy_dir(&PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../templates/esp32-s3-devboard"), &dest);
    let p = Project::open(dest.to_string_lossy().into_owned()).unwrap();
    (dir, p)
}

/// The app goes away while a call runs (here: the server can't be reached again), is started
/// afresh, and carries on from the stored reply: tools, then the next step.
#[test]
fn resumes_a_pending_step_after_a_relaunch() {
    let (_tmp, project) = board();
    let root = project.root_path();
    let back = Arc::new(AtomicBool::new(false));
    let online = back.clone();
    let s = stub(move |route, nth| match (route, nth) {
        ("POST /api/v1/chat/completions", 0) => Reply::Cut(job("job_1"), step_one(3)),
        ("GET /api/v1/jobs/job_1/stream", _) if !online.load(Ordering::SeqCst) => Reply::Drop,
        ("GET /api/v1/jobs/job_1", _) => Reply::Full("200 OK", vec![], json!({"data": {"id": "job_1", "status": "done"}}).to_string()),
        ("GET /api/v1/jobs/job_1/stream", _) => Reply::Full("200 OK", replay("job_1", "done"), step_one(7)),
        ("POST /api/v1/jobs/job_1/ack", 0) => ok(),
        ("POST /api/v1/chat/completions", 1) => Reply::Full("200 OK", job("job_2"), words("It has a USB-C port.")),
        ("POST /api/v1/jobs/job_2/ack", 0) => ok(),
        other => panic!("unexpected {other:?}"),
    });
    let cfg = config(&s.api, true);

    // Before: the reply breaks and can't be fetched again. The turn ends with an error that isn't
    // kept, and the step stays on record.
    let agent = Agent::new(project.clone(), cfg.clone());
    let events = Arc::new(Events(Mutex::new(vec![])));
    let e = agent.run_turn("What is on this board?".into(), String::new(), Arc::new(FixtureHost), events.clone()).unwrap_err();
    assert!(e.to_string().contains("lost the connection to Traces AI"), "{e}");
    assert_eq!(events.of("error").len(), 1);
    assert_eq!(s.count("GET /api/v1/jobs/job_1/stream"), ATTACH_TRIES as usize);
    assert!(agent.pending_step());
    assert!(aiproxy_pending_in(root.clone()));
    drop(agent);

    // After: a new process finds the thread and its record.
    back.store(true, Ordering::SeqCst);
    let agent = Agent::new(project.clone(), cfg.clone());
    assert!(agent.pending_step());
    let ui: Vec<Value> = serde_json::from_str(&agent.ui_events_json()).unwrap();
    assert_eq!(ui, vec![json!({"type": "user", "text": "What is on this board?"})]);
    let events = Arc::new(Events(Mutex::new(vec![])));
    let summary = agent.resume_turn(Arc::new(FixtureHost), events.clone()).unwrap();
    assert_eq!(summary, "It has a USB-C port.");
    // The first call was never sent again; its reply came from the job, was confirmed, and the loop went on.
    assert_eq!(s.count("POST /api/v1/chat/completions"), 2);
    assert_eq!((s.count("POST /api/v1/jobs/job_1/ack"), s.count("POST /api/v1/jobs/job_2/ack")), (1, 1));
    let tools = events.of("tool_end");
    assert_eq!((tools.len(), tools[0]["name"].as_str(), tools[0]["ok"].as_bool()), (1, Some("read_file"), Some(true)));
    assert_eq!(events.of("text").iter().map(|e| e["text"].as_str().unwrap().to_string()).collect::<Vec<_>>(), vec!["Hello", "It has a USB-C port."]);
    assert_eq!(events.of("done").len(), 1);
    let th = agent::thread_files(&threads_dir(Path::new(&root))).pop().and_then(|(p, _)| agent::load_thread(&p)).unwrap();
    assert_eq!(th.messages.len(), 4);
    assert_eq!(th.messages[1]["content"][1]["input"], json!({"path": "index.tsx"}));
    // Nothing left to pick up: a second resume does nothing.
    assert!(!agent.pending_step() && !aiproxy_pending_in(root));
    let before = s.log.lock().unwrap().len();
    assert_eq!(agent.resume_turn(Arc::new(FixtureHost), events.clone()).unwrap(), "");
    assert_eq!((s.log.lock().unwrap().len(), events.of("done").len()), (before, 1));
}

#[test]
fn resume_checks_the_job_first() {
    let dir = tempfile::tempdir().unwrap();
    let threads = dir.path().join("threads");
    let s = stub(|route, _| match route {
        "GET /api/v1/jobs/job_failed" => Reply::Full("200 OK", vec![], json!({"data": {"status": "failed", "error": "The model provider answered 500."}}).to_string()),
        "GET /api/v1/jobs/job_stopped" => Reply::Full("200 OK", vec![], json!({"data": {"status": "cancelled"}}).to_string()),
        "GET /api/v1/jobs/job_old" => Reply::Full("404 Not Found", vec![], json!({"error": {"message": "No such background request.", "code": "job_not_found"}}).to_string()),
        // A call that never reached the server.
        "GET /api/v1/jobs" => Reply::Full("200 OK", vec![], json!({"data": []}).to_string()),
        other => panic!("unexpected {other}"),
    });
    let cfg = config(&s.api, true);
    let record = |th: &Thread, job: Option<&str>| {
        let mut r = json!({"thread": th.id, "ref": format!("board:{}:1:My board", th.id), "api": s.api, "messages": 1, "ui": 1});
        if let Some(j) = job {
            r["job"] = json!(j);
        }
        save_thread(&threads, th);
        write_pending(&threads, &th.id, &r);
    };

    // Failed: the usual error event, kept; the record goes.
    let mut th = asked("Hi");
    record(&th, Some("job_failed"));
    let mut events = vec![];
    let e = resume_step(&mut th, &threads, &cfg, &mut |ev, _| events.push(ev.clone())).err().unwrap();
    assert_eq!(e.to_string(), "model: The model provider answered 500.");
    assert_eq!((events.len(), th.ui.last().unwrap()["type"].as_str()), (1, Some("error")));
    assert!(read_pending(&threads, &th.id).is_none());

    // Stopped, expired, or never sent: dropped without a word.
    for job in [Some("job_stopped"), Some("job_old"), None] {
        let mut th = asked("Hi");
        record(&th, job);
        let mut events = vec![];
        assert!(resume_step(&mut th, &threads, &cfg, &mut |ev, _| events.push(ev.clone())).unwrap().is_none());
        assert!(events.is_empty() && th.ui.len() == 1);
        assert!(read_pending(&threads, &th.id).is_none());
    }

    // Another provider, or signed in to the other server: left alone for later.
    let mut th = asked("Hi");
    record(&th, Some("job_failed"));
    assert!(resume_step(&mut th, &threads, &config(&s.api, false), &mut |_, _| {}).unwrap().is_none());
    assert!(resume_step(&mut th, &threads, &config("http://127.0.0.1:1/api/v1", true), &mut |_, _| {}).is_err());
    assert!(read_pending(&threads, &th.id).is_some());

    // One turn at a time.
    let flag = AtomicBool::new(false);
    let first = Busy::take(&flag);
    assert!(first.is_some() && Busy::take(&flag).is_none());
    drop(first);
    assert!(Busy::take(&flag).is_some());
}

#[test]
fn cancel_deletes_the_job_and_ends_the_read() {
    let (_tmp, project) = board();
    let root = project.root_path();
    let release = Arc::new(AtomicBool::new(false));
    let (hold, deleted) = (release.clone(), release.clone());
    let s = stub(move |route, _| match route {
        // The reply starts and then just sits there.
        "POST /api/v1/chat/completions" => Reply::Hold(job("job_1"), step_one(2), hold.clone()),
        // Stopping it on the server ends the stream.
        "DELETE /api/v1/jobs/job_1" => {
            deleted.store(true, Ordering::SeqCst);
            ok()
        }
        other => panic!("unexpected {other}"),
    });
    let agent = Agent::new(project, config(&s.api, true));
    let events = Arc::new(Events(Mutex::new(vec![])));
    let (a, ev) = (agent.clone(), events.clone());
    let turn = std::thread::spawn(move || a.run_turn("Hi".into(), String::new(), Arc::new(FixtureHost), ev));
    // Wait until the reply is being read.
    let started = std::time::Instant::now();
    while events.of("thinking_delta").is_empty() {
        assert!(started.elapsed() < Duration::from_secs(10), "the call never started");
        std::thread::sleep(Duration::from_millis(5));
    }
    let stopped_at = std::time::Instant::now();
    agent.cancel();
    assert_eq!(turn.join().unwrap().unwrap(), "");
    assert!(stopped_at.elapsed() < Duration::from_secs(5), "the read didn't stop promptly");
    assert_eq!(s.count("DELETE /api/v1/jobs/job_1"), 1);
    assert!(s.first("DELETE /api/v1/jobs/job_1").contains("authorization: bearer sk-aip-test"));
    // Stopped, not failed; not sent again, not fetched again, nothing left to resume.
    assert_eq!(events.of("done")[0]["stopped"], true);
    assert!(events.of("error").is_empty());
    assert_eq!((s.count("POST /api/v1/chat/completions"), s.count("GET /api/v1/jobs/job_1/stream")), (1, 0));
    assert!(!agent.pending_step() && !aiproxy_pending_in(root));
}

#[test]
fn refs_titles_and_encoding() {
    assert_eq!(aiproxy_parse_ref("board:1797084180:19a3f0:USB-C: breakout".into()), Some(AiProxyRef { manager: false, thread: "1797084180".into(), board: "USB-C: breakout".into() }));
    assert_eq!(aiproxy_parse_ref("manager:1797084180-2:19a3f0".into()), Some(AiProxyRef { manager: true, thread: "1797084180-2".into(), board: String::new() }));
    for bad in ["", "board:1:2", "chat:1:2:x", "manager", "manager::1"] {
        assert_eq!(aiproxy_parse_ref(bad.into()), None, "{bad}");
    }
    let in_flight = Mutex::new(None);
    let bg = Background { dir: None, title: String::new(), reference: ("board:1".into(), format!(":{}", "é".repeat(300))), in_flight: &in_flight };
    let (a, b) = (bg.call_reference(), bg.call_reference());
    assert!(a != b && a.chars().count() == 200 && a.starts_with("board:1:"));
    assert_eq!(pct("Café: 5 V/3.3 V"), "Caf%C3%A9%3A%205%20V%2F3.3%20V");
    assert_eq!((title("usb", "Add a cap"), title("", "Add a cap"), title("usb", ""), title("", "")), ("usb: Add a cap".into(), "Add a cap".into(), "usb".into(), "Traces".to_string()));
}
