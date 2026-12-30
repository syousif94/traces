//! A manager turn end to end against two local model servers: the manager (Claude API form) plans,
//! delegates to a worker on another model (Chat Completions form), reviews the diff and writes the
//! board's AGENTS.md. Nothing here reaches a real host.

use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use traceworks_core::EngineHost;
use traceworks_core::agent::{AgentListener, ModelConfig};
use traceworks_core::manager::{Manager, ManagerHost};
use traceworks_core::project::Project;

fn copy_dir(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for e in std::fs::read_dir(from).unwrap().flatten() {
        let p = e.path();
        // A repo left in the template folder (it was opened as a board once) is not part of the template.
        if e.file_name() == ".git" { continue; }
        if p.is_dir() { copy_dir(&p, &to.join(e.file_name())) } else { std::fs::copy(&p, to.join(e.file_name())).map(|_| ()).unwrap() }
    }
}

fn fixture() -> String {
    std::fs::read_to_string(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/devboard.circuit.json")).unwrap()
}

struct FixtureHost;
impl EngineHost for FixtureHost {
    fn compile(&self, _files: String, _autoroute: bool) -> String {
        format!("{{\"circuitJson\": {}, \"errors\": [], \"ms\": 1}}", fixture())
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

/// Answers each request in turn with the next canned event stream; returns the base URL and the
/// requests' bodies as they arrive.
fn serve(replies: Vec<String>) -> (String, Arc<Mutex<Vec<String>>>) {
    use std::io::{Read, Write};
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let seen = Arc::new(Mutex::new(Vec::new()));
    let log = seen.clone();
    std::thread::spawn(move || {
        for body in replies {
            let (mut sock, _) = listener.accept().unwrap();
            let mut req = Vec::new();
            let mut buf = [0u8; 65536];
            loop {
                let n = sock.read(&mut buf).unwrap();
                req.extend_from_slice(&buf[..n]);
                let text = String::from_utf8_lossy(&req).to_string();
                if let Some(end) = text.find("\r\n\r\n") {
                    let len = text[..end].lines().find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap_or(0))).unwrap_or(0);
                    if req.len() >= end + 4 + len {
                        log.lock().unwrap().push(text[end + 4..].to_string());
                        break;
                    }
                }
                if n == 0 {
                    break;
                }
            }
            let head = format!("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: {}\r\nconnection: close\r\n\r\n", body.len());
            sock.write_all(head.as_bytes()).unwrap();
            sock.write_all(body.as_bytes()).unwrap();
        }
    });
    (format!("http://{addr}"), seen)
}

/// A Claude reply as a stream: text blocks and tool calls (`{"tool": name, "input": {...}}`).
fn claude(blocks: &[Value]) -> String {
    let mut s = format!("data: {}\n\n", json!({"type": "message_start", "message": {"model": "claude-fable-5-2", "usage": {"input_tokens": 100, "output_tokens": 1}}}));
    let mut tools = false;
    for (i, b) in blocks.iter().enumerate() {
        let (start, delta) = match b["tool"].as_str() {
            Some(name) => {
                tools = true;
                (json!({"type": "tool_use", "id": format!("m{i}_{name}"), "name": name, "input": {}}), json!({"type": "input_json_delta", "partial_json": b["input"].to_string()}))
            }
            None => (json!({"type": "text", "text": ""}), json!({"type": "text_delta", "text": b["text"]})),
        };
        s.push_str(&format!("data: {}\n\n", json!({"type": "content_block_start", "index": i, "content_block": start})));
        s.push_str(&format!("data: {}\n\n", json!({"type": "content_block_delta", "index": i, "delta": delta})));
        s.push_str(&format!("data: {}\n\n", json!({"type": "content_block_stop", "index": i})));
    }
    s.push_str(&format!("data: {}\n\n", json!({"type": "message_delta", "delta": {"stop_reason": if tools { "tool_use" } else { "end_turn" }}, "usage": {"output_tokens": 20}})));
    s
}

/// A Chat Completions reply as a stream: some text, or one tool call.
fn completion(text: &str, call: Option<(&str, Value)>) -> String {
    let delta = match &call {
        Some((name, args)) => json!({"tool_calls": [{"index": 0, "id": format!("w_{name}"), "function": {"name": name, "arguments": args.to_string()}}]}),
        None => json!({"content": text}),
    };
    format!(
        "data: {}\n\ndata: {}\n\ndata: [DONE]\n\n",
        json!({"model": "cheap/worker", "choices": [{"delta": delta}]}),
        json!({"choices": [{"delta": {}, "finish_reason": if call.is_some() { "tool_calls" } else { "stop" }}], "usage": {"prompt_tokens": 50, "completion_tokens": 5, "cost": 0.002}})
    )
}

struct App {
    project: Mutex<Option<Arc<Project>>>,
    path: String,
    worker_base: String,
}

impl ManagerHost for App {
    fn boards_json(&self) -> String {
        json!([{"name": "esp32-s3-devboard", "path": self.path, "modified": 0, "open": self.project.lock().unwrap().is_some()}]).to_string()
    }
    fn open_board(&self, name: String) -> Option<String> {
        if name != "esp32-s3-devboard" {
            return Some(format!("no board called {name}"));
        }
        let p = Project::open(self.path.clone()).unwrap();
        p.set_circuit_json(fixture());
        *self.project.lock().unwrap() = Some(p);
        None
    }
    fn create_board(&self, _name: String) -> String {
        json!({"error": "not in tests"}).to_string()
    }
    fn project(&self) -> Option<Arc<Project>> {
        self.project.lock().unwrap().clone()
    }
    fn engine(&self) -> Option<Arc<dyn EngineHost>> {
        Some(Arc::new(FixtureHost))
    }
    fn board_context(&self) -> String {
        if self.project.lock().unwrap().is_some() { "project: esp32-s3-devboard (branch main)".into() } else { "home screen: no board is open".into() }
    }
    fn models_json(&self) -> String {
        json!([{"id": "cheap", "name": "Cheap Worker", "input": 0.1, "output": 0.5, "vision": false}]).to_string()
    }
    fn model_config(&self, id: String) -> Option<ModelConfig> {
        (id == "cheap").then(|| ModelConfig { provider: "openrouter".into(), base_url: format!("{}/api/v1", self.worker_base), model: "cheap/worker".into(), api_key: "k".into(), vision: false, effort: String::new(), background: false, compact_model: String::new(), context_window: 0 })
    }
}

struct Events(Mutex<Vec<Value>>);
impl AgentListener for Events {
    fn on_event(&self, event_json: String) {
        self.0.lock().unwrap().push(serde_json::from_str(&event_json).unwrap());
    }
}

#[test]
fn manager_delegates_reviews_and_keeps_state() {
    let dir = tempfile::tempdir().unwrap();
    let board = dir.path().join("esp32-s3-devboard");
    copy_dir(&PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../templates/esp32-s3-devboard"), &board);
    let state = dir.path().join("manager");

    let (worker_base, worker_seen) = serve(vec![
        completion("", Some(("create_file", json!({"path": "scratch.ts", "content": "export const spare = 1\n"})))),
        completion("", Some(("compile", json!({})))),
        completion("Added scratch.ts with one constant. It compiles with no errors.", None),
    ]);
    let (manager_base, manager_seen) = serve(vec![
        // No board open yet: the board tool fails, the manager's own tools work.
        claude(&[json!({"tool": "list_files", "input": {}}), json!({"tool": "open_board", "input": {"board": "esp32-s3-devboard"}})]),
        claude(&[
            json!({"text": "Handing this to a worker."}),
            json!({"tool": "todo_write", "input": {"todos": [{"text": "Add the spare constant", "status": "in_progress", "board": "esp32-s3-devboard"}]}}),
            json!({"tool": "delegate", "input": {"task": "Create scratch.ts exporting a constant `spare = 1`, then compile.", "model": "cheap"}}),
        ]),
        claude(&[
            json!({"tool": "git_diff", "input": {}}),
            json!({"tool": "list_chats", "input": {}}),
            json!({"tool": "update_agents_md", "input": {"scope": "board", "new": "- Spare constants live in scratch.ts."}}),
            json!({"tool": "update_agents_md", "input": {"scope": "manager", "new": "- Prefers small changes."}}),
        ]),
        claude(&[json!({"text": "scratch.ts is ready for your review."})]),
        // Second turn.
        claude(&[json!({"text": "Nothing new."})]),
    ]);

    let app = Arc::new(App { project: Mutex::new(None), path: board.to_string_lossy().into_owned(), worker_base });
    let config = ModelConfig { provider: "anthropic".into(), base_url: manager_base, model: "claude-fable-5-2".into(), api_key: "k".into(), vision: true, effort: "high".into(), background: false, compact_model: String::new(), context_window: 0 };
    let manager = Manager::new(state.to_string_lossy().into_owned(), config);
    let events = Arc::new(Events(Mutex::new(Vec::new())));
    let summary = manager.run_turn("Add a spare constant to the dev board".into(), "home screen: no board is open".into(), app.clone(), events.clone()).unwrap();
    assert_eq!(summary, "scratch.ts is ready for your review.");

    // What the manager was told and what came back to it.
    let seen = manager_seen.lock().unwrap().clone();
    let first: Value = serde_json::from_str(&seen[0]).unwrap();
    let asked = first["messages"][0]["content"][0]["text"].as_str().unwrap();
    assert!(asked.contains("<app_context>\nhome screen") && asked.contains("<manager_state>\ntodos: none") && asked.contains("boards, newest first: esp32-s3-devboard"), "{asked}");
    let names: Vec<&str> = first["tools"].as_array().unwrap().iter().filter_map(|t| t["name"].as_str()).collect();
    for t in ["delegate", "open_board", "todo_write", "update_agents_md", "edit_file", "run_drc"] {
        assert!(names.contains(&t), "missing tool {t}");
    }
    assert!(first["system"][0]["text"].as_str().unwrap().starts_with("You are the manager inside Traces"));
    let second: Value = serde_json::from_str(&seen[1]).unwrap();
    let results = second["messages"][2]["content"].as_array().unwrap();
    assert!(results[0]["content"][0]["text"].as_str().unwrap().contains("No board is open"));
    assert!(results[1]["content"][0]["text"].as_str().unwrap().contains("project: esp32-s3-devboard"));
    let third: Value = serde_json::from_str(&seen[2]).unwrap();
    let delegated = third["messages"][4]["content"][1]["content"][0]["text"].as_str().unwrap();
    assert!(delegated.contains("(cheap/worker): finished"), "{delegated}");
    assert!(delegated.contains("summary: Added scratch.ts with one constant."));
    assert!(delegated.contains("tool calls: 2; last compile: ") && delegated.contains("last DRC: not run"));
    assert!(delegated.contains("pending on agent/") && delegated.contains("scratch.ts (added +1 −0)"), "{delegated}");
    let fourth: Value = serde_json::from_str(&seen[3]).unwrap();
    let review = fourth["messages"][6]["content"].as_array().unwrap();
    assert!(review[0]["content"][0]["text"].as_str().unwrap().contains("+export const spare = 1"));
    let chats = review[1]["content"][0]["text"].as_str().unwrap();
    assert!(chats.contains("delegated to cheap/worker: needs review") && chats.contains("Added scratch.ts"), "{chats}");
    // The manager's system prompt picks its notes up on the next call.
    assert!(!fourth["system"][0]["text"].as_str().unwrap().contains("Prefers small changes"));

    // The worker: the board's prompt and tools, the brief as its only message.
    let worker: Value = serde_json::from_str(&worker_seen.lock().unwrap()[0]).unwrap();
    assert!(worker["messages"][0]["content"].as_str().unwrap().starts_with("You are the design agent inside Traces"));
    assert!(worker["messages"][1]["content"].as_str().unwrap().ends_with("then compile."));
    assert!(worker["tools"].as_array().unwrap().iter().all(|t| t["function"]["name"] != "delegate"));

    // The panel: the worker's steps arrive under the delegate call, costs included.
    let evs = events.0.lock().unwrap().clone();
    let nested: Vec<&Value> = evs.iter().filter(|e| e["task"] == "m2_delegate").collect();
    assert!(nested.iter().any(|e| e["type"] == "tool_end" && e["name"] == "create_file" && e["ok"] == true));
    assert!(nested.iter().any(|e| e["type"] == "usage" && e["cost"] == 0.002));
    assert!(nested.iter().any(|e| e["type"] == "text" && e["text"].as_str().unwrap().starts_with("Added scratch.ts")));
    let end = evs.iter().find(|e| e["type"] == "tool_end" && e["name"] == "delegate").unwrap();
    assert_eq!(end["chip"], "needs review · +1 −0");
    assert_eq!(evs.last().unwrap()["type"], "done");

    // The board: the change waits on its branch, the worker's chat and the notes are saved.
    let project = app.project().unwrap();
    assert!(project.has_pending_change());
    assert!(project.read_file("scratch.ts".into(), false).is_err());
    let threads: Vec<_> = std::fs::read_dir(board.join(".traceworks/threads")).unwrap().flatten().collect();
    assert_eq!(threads.len(), 1);
    let chat: Value = serde_json::from_str(&std::fs::read_to_string(threads[0].path()).unwrap()).unwrap();
    assert!(chat["summary"].as_str().unwrap().starts_with("Added scratch.ts"));
    assert_eq!(std::fs::read_to_string(board.join("AGENTS.md")).unwrap(), "- Spare constants live in scratch.ts.\n");

    // The manager's own state.
    let st: Value = serde_json::from_str(&manager.state_json()).unwrap();
    assert_eq!(st["todos"][0]["status"], "in_progress");
    assert_eq!((st["tasks"][0]["status"].as_str(), st["tasks"][0]["board"].as_str()), (Some("needs review"), Some("esp32-s3-devboard")));
    assert!(st["log"][0].as_str().unwrap().contains("(cheap/worker) needs review: Create scratch.ts"));
    assert_eq!(st["notes"], "- Prefers small changes.\n");
    let ui: Vec<Value> = serde_json::from_str(&manager.ui_events_json()).unwrap();
    assert!(ui.iter().any(|e| e["task"] == "m2_delegate" && e["type"] == "tool_end"));
    assert!(ui.iter().all(|e| e["type"] != "thinking_delta" && e["type"] != "done"));

    // Next turn: the state block carries the todo and the chat; the notes are in the system prompt;
    // the board's notes changed since this chat saw them, so they ride along once.
    manager.run_turn("Anything new?".into(), "project: esp32-s3-devboard (branch agent/x)".into(), app.clone(), events.clone()).unwrap();
    let fifth: Value = serde_json::from_str(&manager_seen.lock().unwrap()[4]).unwrap();
    assert!(fifth["system"][0]["text"].as_str().unwrap().ends_with("- Prefers small changes.\n"));
    let asked = fifth["messages"].as_array().unwrap().last().unwrap()["content"][0]["text"].as_str().unwrap();
    assert!(asked.contains("[~] Add the spare constant (esp32-s3-devboard)"), "{asked}");
    assert!(asked.contains("delegated chats in progress:\n  esp32-s3-devboard chat "));
    assert!(asked.contains("<board_notes>\nesp32-s3-devboard's AGENTS.md:\n- Spare constants live in scratch.ts.\n</board_notes>\n\nAnything new?"), "{asked}");

    // Accepting the change closes the chat that waited for review.
    manager.change_resolved("esp32-s3-devboard".into(), true);
    let st: Value = serde_json::from_str(&manager.state_json()).unwrap();
    assert_eq!(st["tasks"][0]["status"], "accepted");
    assert!(st["log"].as_array().unwrap().last().unwrap().as_str().unwrap().ends_with("esp32-s3-devboard: the user accepted the pending change"));
}
