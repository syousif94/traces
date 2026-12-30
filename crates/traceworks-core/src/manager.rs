//! The manager: the one chat the user talks to across all their boards. It runs the same loop as
//! [`Agent`](crate::agent::Agent) with the board's tools on whichever board is open in the app, plus
//! its own: open or create a board, read the boards' chats, hand a task to a worker chat on another
//! model and get its result back to review, and keep todos, a progress log and its AGENTS.md.
//!
//! Its state lives in one folder outside the boards (`threads/`, `todos.json`, `tasks.json`,
//! `log.md`, `AGENTS.md`). Worker chats are ordinary threads in the board's `.traceworks/threads/`.

use crate::agent::{self, AgentListener, BoardHarness, Busy, Harness, ModelConfig, Thread};
use crate::jobs::{self, Background, InFlight};
use crate::project::Project;
use crate::tools::ToolOutput;
use crate::{CoreError, EngineHost, Result};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

const MANAGER: &str = include_str!("../prompt/manager.md");
const SYSTEM: &str = include_str!("../prompt/system.md");
const NO_BOARD: &str = "No board is open. Call open_board (list_boards names them) or create_board first.";

/// The app, as the manager sees it. Implemented in Swift; calls block the calling (Rust worker)
/// thread while Swift hops to the main actor.
#[uniffi::export(with_foreign)]
pub trait ManagerHost: Send + Sync {
    /// The library: `[{"name", "path", "modified" (seconds since 1970), "open": bool}]`, newest first.
    fn boards_json(&self) -> String;
    /// Show the board called `name` in the app. Returns nothing when it is open, else why not.
    fn open_board(&self, name: String) -> Option<String>;
    /// Make an empty board and open it: `{"name": "<the name it got>"}` or `{"error": "..."}`.
    fn create_board(&self, name: String) -> String;
    /// The board the app is showing, and its engine.
    fn project(&self) -> Option<Arc<Project>>;
    fn engine(&self) -> Option<Arc<dyn EngineHost>>;
    /// The open board's state for a model (selection, DRC, compile errors), or a line saying the
    /// user is on the home screen.
    fn board_context(&self) -> String;
    /// Models a task can be delegated to: `[{"id", "name", "input", "output" ($ per million
    /// tokens, when known), "vision": bool}]`.
    fn models_json(&self) -> String;
    /// The settings for an id from `models_json`; for "" the open board's own model.
    fn model_config(&self, id: String) -> Option<ModelConfig>;
}

#[derive(uniffi::Object)]
pub struct Manager {
    dir: PathBuf,
    config: Mutex<ModelConfig>,
    thread: Mutex<Thread>,
    cancel: AtomicBool,
    /// The background request being read right now (the manager's or a worker's), so `cancel` can
    /// stop it on the server.
    in_flight: InFlight,
    /// A turn (new or resumed) is running: a second one is refused.
    busy: AtomicBool,
    /// The board notes the current thread has already been shown ("thread|board|hash"), so they
    /// are sent once and again only when they change.
    notes_shown: Mutex<String>,
}

#[uniffi::export]
impl Manager {
    /// `dir`: the manager's own folder (Application Support/Traces/manager).
    #[uniffi::constructor]
    pub fn new(dir: String, config: ModelConfig) -> Arc<Self> {
        let dir = PathBuf::from(dir);
        let _ = std::fs::create_dir_all(dir.join("threads"));
        let thread = agent::thread_files(&dir.join("threads")).pop().and_then(|(p, _)| agent::load_thread(&p)).unwrap_or_else(agent::new_thread);
        Arc::new(Manager { dir, config: Mutex::new(config), thread: Mutex::new(thread), cancel: AtomicBool::new(false), in_flight: Mutex::new(None), busy: AtomicBool::new(false), notes_shown: Mutex::new(String::new()) })
    }

    pub fn set_config(&self, config: ModelConfig) {
        *self.config.lock().unwrap() = config;
    }

    /// The panel's history for this thread, as a JSON array of events. A delegated chat's events
    /// carry `"task"`: the id of the `delegate` call they belong under.
    pub fn ui_events_json(&self) -> String {
        serde_json::to_string(&self.thread.lock().unwrap().ui).unwrap_or_else(|_| "[]".into())
    }

    /// A new chat. Todos, the log and the notes carry over: they are not part of the thread.
    pub fn start_new_thread(&self) {
        *self.thread.lock().unwrap() = agent::new_thread_in(&self.dir.join("threads"));
    }

    pub fn threads_json(&self) -> String {
        serde_json::to_string(&agent::threads_list(&self.dir.join("threads"))).unwrap_or_else(|_| "[]".into())
    }

    pub fn open_thread(&self, id: String) -> Option<String> {
        let th = agent::load_thread(&self.dir.join("threads").join(format!("{id}.json")))?;
        let ui = serde_json::to_string(&th.ui).unwrap_or_else(|_| "[]".into());
        *self.thread.lock().unwrap() = th;
        Some(ui)
    }

    /// The current chat, when it has been answered and has no title yet (see `agent::untitled`).
    pub fn untitled_thread(&self) -> Option<String> {
        agent::untitled(&*self.thread.try_lock().ok()?)
    }

    /// Give the chat `id` a title (blocks while a turn runs).
    pub fn set_thread_title(&self, id: String, title: String) {
        agent::name_thread(&self.dir.join("threads"), &self.thread, &id, &title);
    }

    /// Stop the turn. A background request being read is also stopped on the server.
    pub fn cancel(&self) {
        self.cancel.store(true, Ordering::SeqCst);
        jobs::cancel_in_flight(&self.in_flight);
    }

    /// Whether the current chat has a background step (Intelligram) that was never finished here.
    pub fn pending_step(&self) -> bool {
        if self.busy.load(Ordering::SeqCst) {
            return false;
        }
        let Ok(th) = self.thread.try_lock() else { return false };
        jobs::read_pending(&self.dir.join("threads"), &th.id).is_some()
    }

    /// Carry on the current chat from its unfinished background step (blocking, like `run_turn`).
    /// Does nothing (an empty summary, no events) when a turn is running or there is nothing to pick up.
    pub fn resume_turn(&self, host: Arc<dyn ManagerHost>, listener: Arc<dyn AgentListener>) -> Result<String> {
        let Some(_busy) = Busy::take(&self.busy) else { return Ok(String::new()) };
        self.cancel.store(false, Ordering::SeqCst);
        let config = self.config.lock().unwrap().clone();
        let mut th = self.thread.lock().unwrap();
        let th = &mut *th;
        let Some(job) = agent::resume_step(th, &self.dir.join("threads"), &config, &mut |ev, _| listener.on_event(ev.to_string()))? else { return Ok(String::new()) };
        let hint = agent::thread_title(th);
        self.run(th, &config, Some(job), hint, host, listener)
    }

    /// What the manager keeps between chats, for the app to show:
    /// `{"todos": [{"text", "status", "board"?, "chat"?}], "tasks": [{"chat", "board", "title", "model",
    /// "status", "summary", "updated"}], "log": ["- 2026-12-12 14:03 UTC  ..."], "notes": "<AGENTS.md>"}`.
    pub fn state_json(&self) -> String {
        let log: Vec<String> = self.log_lines(60);
        json!({"todos": self.todos(), "tasks": self.tasks(), "log": log, "notes": self.notes()}).to_string()
    }

    /// The user accepted or discarded the pending change on `board`: logged, and the delegated chats
    /// that were waiting for that review are closed, so the next turn's state says so.
    pub fn change_resolved(&self, board: String, accepted: bool) {
        let how = if accepted { "accepted" } else { "discarded" };
        self.log(&format!("{board}: the user {how} the pending change"));
        for t in self.tasks().iter().filter(|t| t["board"] == board.as_str() && is_open(t)) {
            self.record_task(&board, t["chat"].as_str().unwrap_or(""), json!({"status": how}));
        }
    }

    /// Run one user turn to completion (blocking; call from a background thread). `context` is what
    /// the app is showing: the open board's state, or that the user is on the home screen.
    pub fn run_turn(&self, message: String, context: String, host: Arc<dyn ManagerHost>, listener: Arc<dyn AgentListener>) -> Result<String> {
        let Some(_busy) = Busy::take(&self.busy) else { return Err(CoreError::Invalid("the manager is already working".into())) };
        self.cancel.store(false, Ordering::SeqCst);
        let config = self.config.lock().unwrap().clone();
        let mut th = self.thread.lock().unwrap();
        let th = &mut *th;
        th.ui.push(json!({"type": "user", "text": message}));
        let mut context = format!("{}\n</app_context>\n\n<manager_state>\n{}", context.trim(), self.state_block(&host.boards_json()));
        let mut last = "manager_state";
        if let Some(notes) = host.project().and_then(|p| self.unseen_notes(&th.id, &p)) {
            context.push_str(&format!("\n</manager_state>\n\n<board_notes>\n{notes}"));
            last = "board_notes";
        }
        agent::push_user(&mut th.messages, wrap_user(&message, &context, last));
        self.run(th, &config, None, message, host, listener)
    }
}

/// `<app_context>` first, then whatever `context` opened, closed with `last`.
fn wrap_user(message: &str, context: &str, last: &str) -> String {
    format!("<app_context>\n{context}\n</{last}>\n\n{message}")
}

impl Manager {
    fn run(&self, th: &mut Thread, config: &ModelConfig, resume: Option<String>, slug_hint: String, host: Arc<dyn ManagerHost>, listener: Arc<dyn AgentListener>) -> Result<String> {
        let system = self.system_prompt();
        let dir = self.dir.join("threads");
        let (title, reference) = (jobs::title("", &agent::thread_title(th)), (format!("manager:{}", th.id), String::new()));
        let bg = Background { dir: Some(&dir), title: title.clone(), reference: reference.clone(), in_flight: &self.in_flight };
        let mut harness = ManagerHarness { mgr: self, host: host.as_ref(), slug_hint, thread_id: th.id.clone(), title, reference };
        let run = agent::run_loop(th, config, &system, &self.cancel, &mut harness, &bg, resume, &mut |ev, _| listener.on_event(ev.to_string()));
        agent::save_thread(&dir, th);
        let out = run?;
        listener.on_event(json!({"type": "done", "summary": out.summary, "stopped": out.stopped}).to_string());
        Ok(out.summary)
    }

    fn system_prompt(&self) -> String {
        let mut s = format!(
            "{MANAGER}\n\n# Working on a board yourself\n\nWhen you change a board yourself, what its workers are told applies to you too:\n\n{SYSTEM}\n\n# tscircuit reference\n\n{}",
            agent::reference()
        );
        let notes = self.notes();
        if !notes.trim().is_empty() {
            s.push_str(&format!("\n\n# Your notes (AGENTS.md, scope \"manager\")\n\n{notes}"));
        }
        s
    }

    fn notes(&self) -> String {
        std::fs::read_to_string(self.dir.join("AGENTS.md")).unwrap_or_default()
    }

    fn read_list(&self, file: &str) -> Vec<Value> {
        std::fs::read_to_string(self.dir.join(file)).ok().and_then(|t| serde_json::from_str::<Vec<Value>>(&t).ok()).unwrap_or_default()
    }

    fn write_list(&self, file: &str, list: &[Value]) {
        let _ = std::fs::create_dir_all(&self.dir);
        let _ = std::fs::write(self.dir.join(file), serde_json::to_string_pretty(list).unwrap_or_default());
    }

    fn todos(&self) -> Vec<Value> {
        self.read_list("todos.json")
    }

    /// Delegated chats, newest first.
    fn tasks(&self) -> Vec<Value> {
        self.read_list("tasks.json")
    }

    /// Add or update the record of a delegated chat.
    fn record_task(&self, board: &str, chat: &str, set: Value) {
        let mut tasks = self.tasks();
        let i = tasks.iter().position(|t| t["board"] == board && t["chat"] == chat);
        let mut t = i.map(|i| tasks.remove(i)).unwrap_or_else(|| json!({"chat": chat, "board": board}));
        for (k, v) in set.as_object().into_iter().flatten() {
            t[k] = v.clone();
        }
        t["updated"] = json!(agent::now_secs());
        tasks.insert(0, t);
        tasks.truncate(100);
        self.write_list("tasks.json", &tasks);
    }

    fn log(&self, note: &str) {
        use std::io::Write;
        let _ = std::fs::create_dir_all(&self.dir);
        let line = format!("- {}  {}\n", stamp(agent::now_secs()), note.split_whitespace().collect::<Vec<_>>().join(" "));
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(self.dir.join("log.md")) {
            let _ = f.write_all(line.as_bytes());
        }
    }

    fn log_lines(&self, last: usize) -> Vec<String> {
        let text = std::fs::read_to_string(self.dir.join("log.md")).unwrap_or_default();
        let lines: Vec<String> = text.lines().filter(|l| !l.trim().is_empty()).map(str::to_string).collect();
        lines[lines.len().saturating_sub(last)..].to_vec()
    }

    /// What every turn starts from: open todos, the delegated chats still in progress, the latest
    /// log lines and the boards. Short on purpose.
    fn state_block(&self, boards_json: &str) -> String {
        let mut out = Vec::new();
        let todos = self.todos();
        let open: Vec<&Value> = todos.iter().filter(|t| t["status"] != "done").collect();
        let done = todos.len() - open.len();
        if todos.is_empty() {
            out.push("todos: none".to_string());
        } else {
            out.push(format!("todos ({} open, {done} done):", open.len()));
            for t in open.iter().take(20) {
                out.push(format!("  {}", todo_line(t)));
            }
        }
        let now = agent::now_secs();
        let live: Vec<Value> = self.tasks().into_iter().filter(|t| is_open(t) && now.saturating_sub(t["updated"].as_u64().unwrap_or(0)) < 7 * 86400).take(6).collect();
        if !live.is_empty() {
            out.push("delegated chats in progress:".into());
            for t in &live {
                out.push(format!(
                    "  {} chat {} ({}, {}, {}): {}",
                    t["board"].as_str().unwrap_or("?"),
                    t["chat"].as_str().unwrap_or("?"),
                    t["model"].as_str().unwrap_or("?"),
                    t["status"].as_str().unwrap_or("?"),
                    ago(now, t["updated"].as_u64().unwrap_or(0)),
                    agent::cut_line(t["summary"].as_str().filter(|s| !s.is_empty()).or(t["title"].as_str()).unwrap_or(""), 300)
                ));
            }
        }
        let log = self.log_lines(6);
        if !log.is_empty() {
            out.push("latest log:".into());
            out.extend(log.iter().map(|l| format!("  {}", agent::cut_line(l, 200))));
        }
        let boards = boards(boards_json);
        if !boards.is_empty() {
            let names: Vec<String> = boards.iter().take(15).map(|b| b["name"].as_str().unwrap_or("").to_string()).collect();
            let more = if boards.len() > 15 { format!(" and {} more", boards.len() - 15) } else { String::new() };
            out.push(format!("boards, newest first: {}{more}", names.join(", ")));
        }
        out.join("\n")
    }

    /// The board's AGENTS.md if this thread hasn't been shown this version of it.
    fn unseen_notes(&self, thread: &str, project: &Project) -> Option<String> {
        use std::hash::{Hash, Hasher};
        let root = project.root_path();
        let notes = agent::board_notes(Path::new(&root));
        if notes.trim().is_empty() {
            return None;
        }
        let mut h = std::collections::hash_map::DefaultHasher::new();
        notes.hash(&mut h);
        let key = format!("{thread}|{root}|{}", h.finish());
        let mut shown = self.notes_shown.lock().unwrap();
        if *shown == key {
            return None;
        }
        *shown = key;
        Some(format!("{}'s AGENTS.md:\n{notes}", project.name()))
    }
}

/// A delegated chat that still needs something: running, waiting for review, stopped or failed.
fn is_open(task: &Value) -> bool {
    !matches!(task["status"].as_str().unwrap_or(""), "done" | "accepted" | "discarded")
}

fn boards(json: &str) -> Vec<Value> {
    serde_json::from_str::<Vec<Value>>(json).unwrap_or_default()
}

fn todo_line(t: &Value) -> String {
    let mark = match t["status"].as_str().unwrap_or("pending") {
        "in_progress" => "[~]",
        "done" => "[x]",
        "blocked" => "[!]",
        _ => "[ ]",
    };
    let mut s = format!("{mark} {}", t["text"].as_str().unwrap_or(""));
    let tags: Vec<String> = [t["board"].as_str().map(str::to_string), t["chat"].as_str().map(|c| format!("chat {c}"))].into_iter().flatten().collect();
    if !tags.is_empty() {
        s.push_str(&format!(" ({})", tags.join(", ")));
    }
    s
}

fn ago(now: u64, then: u64) -> String {
    let d = now.saturating_sub(then);
    match d {
        0..60 => "just now".into(),
        60..3600 => format!("{}m ago", d / 60),
        3600..86400 => format!("{}h ago", d / 3600),
        _ => format!("{}d ago", d / 86400),
    }
}

/// "2026-12-12 14:03 UTC" for seconds since 1970.
fn stamp(secs: u64) -> String {
    let days = (secs / 86400) as i64;
    // Days to a civil date (Howard Hinnant's algorithm).
    let z = days + 719468;
    let era = z.div_euclid(146097);
    let doe = z.rem_euclid(146097);
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + if m <= 2 { 1 } else { 0 };
    format!("{y:04}-{m:02}-{d:02} {:02}:{:02} UTC", secs % 86400 / 3600, secs % 3600 / 60)
}

fn obj(props: Value, required: &[&str]) -> Value {
    json!({"type": "object", "properties": props, "required": required, "additionalProperties": false})
}

/// The manager's own tools, beside the board's.
fn manager_tool_defs() -> Vec<Value> {
    let def = |name: &str, description: &str, schema: Value| json!({"name": name, "description": description, "input_schema": schema});
    let s = || json!({"type": "string"});
    vec![
        def("list_boards", "The user's boards, newest first, with when each last changed and which one is open.", obj(json!({}), &[])),
        def("open_board", "Show a board in the app; the board tools then act on it. Returns its state and its AGENTS.md.", obj(json!({"board": {"type": "string", "description": "A name from list_boards"}}), &["board"])),
        def("create_board", "Make a new, empty board and open it.", obj(json!({"name": {"type": "string", "description": "Short folder name, e.g. usb-c-breakout"}}), &["name"])),
        def("list_models", "The models a task can be delegated to, with prices per million tokens.", obj(json!({}), &[])),
        def(
            "list_chats",
            "A board's chats (the open board's unless `board` is given), newest first: id, title, age, a short summary, and for chats you delegated the model and status.",
            obj(json!({"board": s()}), &[]),
        ),
        def(
            "read_chat",
            "A chat's transcript in brief: what was asked, what the agent said, each tool call and its result in a line. Long chats keep their start and their end.",
            obj(json!({"chat": {"type": "string", "description": "An id from list_chats"}, "board": s(), "max_chars": {"type": "integer", "description": "Default 6000"}}), &["chat"]),
        ),
        def(
            "delegate",
            "Hand a task on the open board to a worker chat and wait for it. The worker has the board tools and the board's AGENTS.md, not this conversation, so the brief must stand alone. \
             Returns its summary, tool-call count, last compile and DRC results and the files it changed. Review the result before reporting it. Pass `chat` to send a follow-up to an earlier chat.",
            obj(json!({"task": s(), "model": {"type": "string", "description": "An id from list_models; omit for the board's own model"}, "chat": {"type": "string", "description": "Continue this chat"}}), &["task"]),
        ),
        def(
            "todo_write",
            "Replace your todo list (kept across chats and boards). Send every item each time.",
            obj(
                json!({"todos": {"type": "array", "items": obj(
                    json!({"text": s(), "status": {"type": "string", "enum": ["pending", "in_progress", "done", "blocked"]}, "board": s(), "chat": s()}),
                    &["text", "status"]
                )}}),
                &["todos"],
            ),
        ),
        def("log_progress", "Add one line to your progress log.", obj(json!({"note": s()}), &["note"])),
        def(
            "update_agents_md",
            "Edit an AGENTS.md: scope \"manager\" is your own notes, \"board\" the open board's. With `old`, that exact text (it must occur once) is replaced by `new`; without it `new` is added at the end. An empty `new` deletes `old`.",
            obj(json!({"scope": {"type": "string", "enum": ["manager", "board"]}, "old": s(), "new": s()}), &["scope", "new"]),
        ),
    ]
}

fn is_manager_tool(name: &str) -> bool {
    matches!(name, "list_boards" | "open_board" | "create_board" | "list_models" | "list_chats" | "read_chat" | "delegate" | "todo_write" | "log_progress" | "update_agents_md")
}

struct ManagerHarness<'a> {
    mgr: &'a Manager,
    host: &'a dyn ManagerHost,
    slug_hint: String,
    thread_id: String,
    /// The manager chat's notification title and ref: a worker's background requests carry them
    /// too, so its notification opens this chat.
    title: String,
    reference: (String, String),
}

impl Harness for ManagerHarness<'_> {
    fn tool_defs(&self) -> Vec<Value> {
        let mut defs = manager_tool_defs();
        defs.extend(agent::board_tool_defs());
        defs
    }

    fn asks_user(&self) -> bool {
        true
    }

    fn call(&mut self, id: &str, name: &str, args: &Value, emit: &mut dyn FnMut(Value, bool)) -> ToolOutput {
        if !is_manager_tool(name) {
            let (Some(project), Some(engine)) = (self.host.project(), self.host.engine()) else { return ToolOutput::err(NO_BOARD) };
            return crate::tools::call(&project, engine.as_ref(), name, args, &self.slug_hint);
        }
        match self.own(id, name, args, emit) {
            Ok(o) => o,
            Err(e) => ToolOutput::err(e),
        }
    }
}

type Tool = std::result::Result<ToolOutput, String>;

impl ManagerHarness<'_> {
    fn own(&mut self, id: &str, name: &str, args: &Value, emit: &mut dyn FnMut(Value, bool)) -> Tool {
        let text = |k: &str| args[k].as_str().map(str::trim).filter(|s| !s.is_empty());
        let mgr = self.mgr;
        Ok(match name {
            "list_boards" => {
                let list = boards(&self.host.boards_json());
                let now = agent::now_secs();
                let lines: Vec<String> = list
                    .iter()
                    .map(|b| format!("{}\tchanged {}{}", b["name"].as_str().unwrap_or(""), ago(now, b["modified"].as_u64().unwrap_or(0)), if b["open"] == true { "\t(open)" } else { "" }))
                    .collect();
                ToolOutput::ok(if lines.is_empty() { "no boards yet".into() } else { lines.join("\n") }, format!("{} boards", list.len()))
            }
            "open_board" => {
                let board = text("board").ok_or("board required")?;
                if let Some(why) = self.host.open_board(board.to_string()) {
                    return Err(why);
                }
                ToolOutput::ok(self.opened(), board)
            }
            "create_board" => {
                let made: Value = serde_json::from_str(&self.host.create_board(text("name").ok_or("name required")?.to_string())).unwrap_or(Value::Null);
                if let Some(e) = made["error"].as_str() {
                    return Err(e.to_string());
                }
                let made = made["name"].as_str().ok_or("the app didn't make the board")?.to_string();
                mgr.log(&format!("created board {made}"));
                ToolOutput::ok(format!("Created {made}.\n{}", self.opened()), made)
            }
            "list_models" => {
                let list: Vec<Value> = serde_json::from_str(&self.host.models_json()).unwrap_or_default();
                let price = |v: &Value| v.as_f64().map(|p| format!("${p}")).unwrap_or_else(|| "?".into());
                let lines: Vec<String> = list
                    .iter()
                    .map(|m| {
                        format!(
                            "{}\t{}\t{} in / {} out per M tokens{}",
                            m["id"].as_str().unwrap_or(""),
                            m["name"].as_str().unwrap_or(""),
                            price(&m["input"]),
                            price(&m["output"]),
                            if m["vision"] == false { "\tno vision" } else { "" }
                        )
                    })
                    .collect();
                ToolOutput::ok(if lines.is_empty() { "no other models are set up; delegate without `model` uses the board's own".into() } else { lines.join("\n") }, format!("{} models", list.len()))
            }
            "list_chats" => {
                let (board, root) = self.board_root(text("board"))?;
                let list = agent::threads_list(&agent::threads_dir(&root));
                let tasks = mgr.tasks();
                let now = agent::now_secs();
                let mut lines = Vec::new();
                for c in list.iter().take(30) {
                    let id = c["id"].as_str().unwrap_or("");
                    let mut line = format!("{id}\t{}\t\"{}\"", ago(now, c["updated"].as_u64().unwrap_or(0)), c["title"].as_str().unwrap_or(""));
                    if let Some(t) = tasks.iter().find(|t| t["board"] == board.as_str() && t["chat"] == id) {
                        line.push_str(&format!("\tdelegated to {}: {}", t["model"].as_str().unwrap_or("?"), t["status"].as_str().unwrap_or("?")));
                    }
                    if let Some(cost) = c["cost"].as_f64() {
                        line.push_str(&format!("\t${cost:.2}"));
                    }
                    let summary = c["summary"].as_str().unwrap_or("");
                    if !summary.is_empty() {
                        line.push_str(&format!("\n    {}", agent::cut_line(summary, 200)));
                    }
                    lines.push(line);
                }
                if list.len() > 30 {
                    lines.push(format!("…and {} older chats", list.len() - 30));
                }
                ToolOutput::ok(if lines.is_empty() { format!("{board} has no chats") } else { lines.join("\n") }, format!("{} chats", list.len()))
            }
            "read_chat" => {
                let chat = text("chat").ok_or("chat required")?;
                let (board, root) = self.board_root(text("board"))?;
                let th = agent::load_thread(&agent::threads_dir(&root).join(format!("{chat}.json"))).ok_or(format!("{board} has no chat {chat}; list_chats shows the ids"))?;
                let max = args["max_chars"].as_u64().unwrap_or(6000).clamp(500, 20000) as usize;
                ToolOutput::ok(transcript(&th.ui, max), format!("{} events", th.ui.len()))
            }
            "delegate" => self.delegate(id, args, emit)?,
            "todo_write" => {
                let todos = args["todos"].as_array().ok_or("todos required")?;
                let mut clean = Vec::new();
                for t in todos {
                    let text = t["text"].as_str().map(str::trim).filter(|s| !s.is_empty()).ok_or("every todo needs text")?;
                    let status = t["status"].as_str().unwrap_or("pending");
                    if !["pending", "in_progress", "done", "blocked"].contains(&status) {
                        return Err(format!("status {status}: use pending, in_progress, done or blocked"));
                    }
                    let mut item = json!({"text": text, "status": status});
                    for k in ["board", "chat"] {
                        if let Some(v) = t[k].as_str().filter(|s| !s.is_empty()) {
                            item[k] = json!(v);
                        }
                    }
                    clean.push(item);
                }
                // A finished item closes the chat it names.
                for t in clean.iter().filter(|t| t["status"] == "done") {
                    if let Some(chat) = t["chat"].as_str() {
                        for task in mgr.tasks().iter().filter(|x| x["chat"] == chat && is_open(x) && (t["board"].is_null() || x["board"] == t["board"])) {
                            mgr.record_task(task["board"].as_str().unwrap_or(""), chat, json!({"status": "done"}));
                        }
                    }
                }
                mgr.write_list("todos.json", &clean);
                let open = clean.iter().filter(|t| t["status"] != "done").count();
                ToolOutput::ok(clean.iter().map(todo_line).collect::<Vec<_>>().join("\n"), format!("{open} open, {} done", clean.len() - open))
            }
            "log_progress" => {
                mgr.log(text("note").ok_or("note required")?);
                ToolOutput::ok("logged", "logged")
            }
            "update_agents_md" => {
                let path = match args["scope"].as_str() {
                    Some("manager") => mgr.dir.join("AGENTS.md"),
                    Some("board") => Path::new(&self.host.project().ok_or(NO_BOARD)?.root_path()).join("AGENTS.md"),
                    _ => return Err("scope: \"manager\" or \"board\"".into()),
                };
                let old_text = std::fs::read_to_string(&path).unwrap_or_default();
                let new = args["new"].as_str().unwrap_or("");
                let updated = match args["old"].as_str().filter(|o| !o.is_empty()) {
                    Some(old) => match old_text.matches(old).count() {
                        1 => old_text.replacen(old, new, 1),
                        0 => return Err(format!("`old` isn't in the file. It reads:\n{old_text}")),
                        n => return Err(format!("`old` occurs {n} times; give more of the text around it")),
                    },
                    None if new.trim().is_empty() => return Err("nothing to add".into()),
                    None => format!("{}\n{}\n", old_text.trim_end(), new.trim_end()).trim_start().to_string(),
                };
                let size = updated.chars().count();
                if size > agent::NOTES_MAX {
                    return Err(format!("that makes the file {size} characters; it may hold {}. Shorten or replace older lines first.", agent::NOTES_MAX));
                }
                std::fs::write(&path, &updated).map_err(|e| e.to_string())?;
                ToolOutput::ok(format!("saved ({size} of {} characters)", agent::NOTES_MAX), format!("{} lines", updated.lines().count()))
            }
            _ => return Err(format!("unknown tool {name}")),
        })
    }

    /// What `open_board` answers with: the board's state, and its notes if this chat hasn't seen them.
    fn opened(&self) -> String {
        let mut out = self.host.board_context();
        if let Some(notes) = self.host.project().and_then(|p| self.mgr.unseen_notes(&self.thread_id, &p)) {
            out.push_str(&format!("\n\n{notes}"));
        }
        out
    }

    /// A board's name and folder: the one called `name`, or the open one.
    fn board_root(&self, name: Option<&str>) -> std::result::Result<(String, PathBuf), String> {
        match name {
            Some(name) => {
                let list = boards(&self.host.boards_json());
                let b = list.iter().find(|b| b["name"].as_str().is_some_and(|n| n.eq_ignore_ascii_case(name))).ok_or(format!("no board called {name}; list_boards names them"))?;
                Ok((b["name"].as_str().unwrap_or(name).to_string(), PathBuf::from(b["path"].as_str().unwrap_or(""))))
            }
            None => {
                let p = self.host.project().ok_or(NO_BOARD)?;
                Ok((p.name(), PathBuf::from(p.root_path())))
            }
        }
    }

    /// Run a worker chat on the open board with its own model, showing its steps under this call.
    fn delegate(&mut self, id: &str, args: &Value, emit: &mut dyn FnMut(Value, bool)) -> Tool {
        let mgr = self.mgr;
        let task = args["task"].as_str().map(str::trim).filter(|s| !s.is_empty()).ok_or("task required")?;
        let (Some(project), Some(engine)) = (self.host.project(), self.host.engine()) else { return Err(NO_BOARD.into()) };
        let model_id = args["model"].as_str().unwrap_or("").trim();
        let config = self.host.model_config(model_id.to_string()).ok_or_else(|| {
            if model_id.is_empty() { "the board's own model isn't set up; pass a `model` from list_models".to_string() } else { format!("no model {model_id}; list_models shows the ids") }
        })?;
        let board = project.name();
        let root = PathBuf::from(project.root_path());
        let dir = agent::threads_dir(&root);
        let mut th = match args["chat"].as_str().filter(|c| !c.is_empty()) {
            Some(chat) => agent::load_thread(&dir.join(format!("{chat}.json"))).ok_or(format!("{board} has no chat {chat}; list_chats shows the ids"))?,
            None => agent::new_thread_in(&dir),
        };
        let chat = th.id.clone();
        let title = agent::cut_line(task, 80);
        if th.ui.is_empty() {
            mgr.record_task(&board, &chat, json!({"title": title, "model": config.model, "status": "running", "summary": ""}));
        } else {
            mgr.record_task(&board, &chat, json!({"model": config.model, "status": "running"}));
        }
        th.ui.push(json!({"type": "user", "text": task}));
        th.messages.push(agent::user_message(task, &self.host.board_context()));
        // Saved before it runs, so the chat exists if the app quits partway.
        agent::save_thread(&dir, &th);
        let system = agent::system_prompt(&agent::board_notes(&root));
        let mut harness = BoardHarness { project: &project, host: engine.as_ref(), slug_hint: task.to_string(), ask: false, modeler: None, queue: None };
        // A worker's step isn't kept for a relaunch: the manager's own step is, and starts it again.
        let bg = Background { dir: None, title: self.title.clone(), reference: self.reference.clone(), in_flight: &mgr.in_flight };
        let run = agent::run_loop(&mut th, &config, &system, &mgr.cancel, &mut harness, &bg, None, &mut |ev, keep| {
            let mut ev = ev.clone();
            ev["task"] = json!(id);
            emit(ev, keep);
        });
        agent::save_thread(&dir, &th);
        let out = match run {
            Ok(out) => out,
            Err(e) => {
                mgr.record_task(&board, &chat, json!({"status": "failed", "summary": agent::cut_line(&e.to_string(), 300)}));
                mgr.log(&format!("{board}: chat {chat} ({}) failed: {}", config.model, agent::cut_line(&e.to_string(), 120)));
                return Err(format!("chat {chat} on {board} ({}) failed: {e}\nWhat it changed before that, if anything, is still on the agent branch (git_diff).", config.model));
            }
        };
        let status = if out.stopped { "stopped" } else { "needs review" };
        mgr.record_task(&board, &chat, json!({"status": status, "summary": th.summary}));
        mgr.log(&format!("{board}: chat {chat} ({}) {status}: {title}", config.model));
        let mut lines = vec![format!("chat {chat} on {board} ({}): {}", config.model, if out.stopped { "stopped by the user" } else { "finished" })];
        lines.push(format!("summary: {}", if out.summary.trim().is_empty() { "(none)" } else { out.summary.trim() }));
        lines.push(format!(
            "tool calls: {}; last compile: {}; last DRC: {}",
            out.calls,
            out.compile.as_deref().unwrap_or("not run"),
            out.drc.as_deref().unwrap_or("not run")
        ));
        let mut chip = status.to_string();
        match project.pending_change() {
            Some(c) => {
                let files: Vec<String> = c.files.iter().map(|f| format!("{} ({} +{} −{})", f.path, f.status, f.added, f.removed)).collect();
                lines.push(format!("pending on {} (+{} −{}): {}", c.branch, c.added, c.removed, files.join(", ")));
                chip = format!("{status} · +{} −{}", c.added, c.removed);
            }
            None => lines.push("no pending change on the board".into()),
        }
        if !out.stopped {
            lines.push(format!("Review it before you report it. To send corrections: delegate with chat \"{chat}\"."));
        }
        Ok(ToolOutput::ok(lines.join("\n"), chip))
    }
}

/// A chat's panel events as a short transcript, at most about `max` characters: the start and the end.
fn transcript(ui: &[Value], max: usize) -> String {
    let mut lines = Vec::new();
    let mut calls: std::collections::HashMap<&str, &str> = Default::default();
    for ev in ui {
        let text = ev["text"].as_str().unwrap_or("").trim();
        match ev["type"].as_str().unwrap_or("") {
            "user" => lines.push(format!("USER: {text}")),
            "text" => lines.push(format!("AGENT: {text}")),
            "error" => lines.push(format!("ERROR: {}", ev["message"].as_str().unwrap_or(""))),
            "tool_start" => {
                calls.insert(ev["id"].as_str().unwrap_or(""), ev["args"].as_str().unwrap_or(""));
            }
            "tool_end" => {
                let args = calls.get(ev["id"].as_str().unwrap_or("")).copied().unwrap_or("");
                lines.push(format!("  {} {args} → {}{}", ev["name"].as_str().unwrap_or(""), ev["chip"].as_str().unwrap_or(""), if ev["ok"] == false { " (failed)" } else { "" }));
            }
            _ => {}
        }
    }
    let all = lines.join("\n");
    let n = all.chars().count();
    if n <= max {
        return all;
    }
    let head = max / 5;
    let tail = max - head;
    let start: String = all.chars().take(head).collect();
    let end: String = all.chars().skip(n - tail).collect();
    format!("{start}\n…({} characters left out)…\n{end}", n - max)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stamps() {
        assert_eq!(stamp(0), "1970-01-01 00:00 UTC");
        assert_eq!(stamp(1_797_084_180), "2026-12-12 14:03 UTC");
        assert_eq!(stamp(951_782_400), "2000-02-29 00:00 UTC");
    }

    #[test]
    fn transcript_keeps_both_ends() {
        let mut ui = vec![json!({"type": "user", "text": "Add a regulator"})];
        for i in 0..200 {
            ui.push(json!({"type": "tool_start", "id": format!("t{i}"), "name": "read_file", "args": "index.tsx"}));
            ui.push(json!({"type": "tool_end", "id": format!("t{i}"), "name": "read_file", "chip": "40 lines", "ok": true}));
        }
        ui.push(json!({"type": "text", "text": "Done: U2 added."}));
        let t = transcript(&ui, 600);
        assert!(t.starts_with("USER: Add a regulator"));
        assert!(t.ends_with("AGENT: Done: U2 added."));
        assert!(t.contains("characters left out"));
        assert!(t.chars().count() < 700);
        assert!(transcript(&ui[..3], 600).contains("read_file index.tsx → 40 lines"));
    }
}
