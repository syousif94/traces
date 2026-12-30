//! The agent: a tool-calling loop over the tool registry, with Claude (Anthropic API) and OpenRouter
//! providers. The harness makes the model verify its work: compile after edits, DRC after placement
//! or routing changes, at most 40 tool calls per turn.
//!
//! The thread is kept in Anthropic Messages form (content blocks, including thinking blocks, passed
//! back unchanged) and converted to Chat Completions for OpenRouter. Threads are saved per project in
//! `.traceworks/threads/` and committed with the board.

use crate::jobs::{self, Background, InFlight, Sse};
use crate::project::Project;
use crate::tools::{self, ToolOutput};
use crate::{CoreError, EngineHost, Result};
use base64::Engine as _;
use serde_json::{Value, json};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

const MAX_TOOL_CALLS: usize = 40;
const SYSTEM: &str = include_str!("../prompt/system.md");
const REFERENCE: &str = include_str!("../prompt/tscircuit-reference.md");
const MODELER: &str = include_str!("../prompt/modeler.md");

#[derive(Debug, Clone, uniffi::Record)]
pub struct ModelConfig {
    /// "anthropic" | "openrouter" (any tool-calling model on OpenRouter; "openai", the old local
    /// provider, is read as "openrouter") | "openai-api" (OpenAI's own API: the same Chat Completions
    /// form on `base_url` https://api.openai.com/v1, without OpenRouter's extras such as web search)
    pub provider: String,
    /// e.g. https://api.anthropic.com or https://openrouter.ai/api/v1; for "openrouter" any
    /// OpenRouter-compatible server, such as Intelligram's `{host}/api/v1` (empty: openrouter.ai).
    pub base_url: String,
    pub model: String,
    pub api_key: String,
    /// Send rendered snapshots to the model (vision-capable models only).
    pub vision: bool,
    /// Anthropic effort: "low" | "medium" | "high" | "xhigh" | "max"
    pub effort: String,
    /// Intelligram only ("openrouter" on the proxy's base URL): send each model call as a background
    /// request, which the server finishes without the app (see [`jobs`](crate::jobs)). Off for a
    /// user's own OpenRouter key and for the Claude API.
    pub background: bool,
    /// The model that writes the summary when a long chat is compacted (see [`compact`]); empty: `model`.
    #[uniffi(default = "")]
    pub compact_model: String,
    /// How many tokens `model` takes in, when its list says; 0: not known.
    #[uniffi(default = 0)]
    pub context_window: u32,
}

/// Receives turn progress as JSON events:
/// `{"type":"text","text"}`, `{"type":"thinking_delta","text"}` (live only, as the model's thinking streams in),
/// `{"type":"thinking","text"}` (the whole of one model call's thinking, after it),
/// `{"type":"tool_start","id","name","args","input"}` (`input`: the full arguments, pretty JSON),
/// `{"type":"tool_end","id","name","chip","ok","result","image"?}` (`result`: the tool's text, cut to 4000
/// characters; `image`: a snapshot as base64 PNG, live only), `{"type":"error","message"}`,
/// `{"type":"usage","provider","model","input","output","cache_read","cache_write","cost"?,"searches"?,
/// "search_cost"?,"sources"?}` (one per model call, before that call's text and tool events; `cost` only when
/// the server reports it; `searches`: web searches the model ran through OpenRouter's tool, `search_cost` their
/// share of `cost`, `sources` the pages found as `[{"title","url"}]`),
/// `{"type":"question","id","text","options"}` (the model asked the user something with `ask_user`: the turn
/// ends there, and the next message is its answer), `{"type":"done","summary","stopped"}`.
#[uniffi::export(with_foreign)]
pub trait AgentListener: Send + Sync {
    fn on_event(&self, event_json: String);
}

pub(crate) struct Thread {
    pub(crate) id: String,
    pub(crate) messages: Vec<Value>,
    /// What the panel shows: user messages, text, tool chips. Replayed when the panel opens.
    pub(crate) ui: Vec<Value>,
    /// The last turn's closing words, cut short: what the manager reads instead of the whole chat.
    pub(crate) summary: String,
    /// What the chat is about, in a few words (the app writes it with the device's own model). Empty:
    /// the chat goes by its first message.
    pub(crate) title: String,
}

#[derive(uniffi::Object)]
pub struct Agent {
    project: Arc<Project>,
    config: Mutex<ModelConfig>,
    /// The model `generate_model` runs on; the agent's own when none is set.
    modeler: Mutex<Option<ModelConfig>>,
    thread: Mutex<Thread>,
    cancel: AtomicBool,
    /// The background request being read right now, so `cancel` can stop it on the server.
    in_flight: InFlight,
    /// A turn (new or resumed) is running: a second one is refused.
    busy: AtomicBool,
    /// The current thread's id (readable while a turn holds `thread`).
    thread_id: Mutex<String>,
    /// Messages the user sent while a turn was running, until the loop takes them.
    queue: Mutex<Vec<String>>,
}

pub(crate) fn now_secs() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// Where a project folder keeps its chats.
pub(crate) fn threads_dir(root: &std::path::Path) -> std::path::PathBuf {
    root.join(".traceworks/threads")
}

fn project_threads(project: &Project) -> std::path::PathBuf {
    threads_dir(std::path::Path::new(&project.root_path()))
}

/// The saved threads in `dir`, most recently changed last: (path, modified seconds).
pub(crate) fn thread_files(dir: &std::path::Path) -> Vec<(std::path::PathBuf, u64)> {
    let Ok(rd) = std::fs::read_dir(dir) else { return vec![] };
    let mut files: Vec<_> = rd
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "json"))
        .map(|p| {
            let m = std::fs::metadata(&p).and_then(|m| m.modified()).ok();
            let secs = m.and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_secs()).unwrap_or(0);
            (p, secs)
        })
        .collect();
    files.sort_by(|a, b| a.1.cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
    files
}

pub(crate) fn load_thread(path: &std::path::Path) -> Option<Thread> {
    let v: Value = serde_json::from_str(&std::fs::read_to_string(path).ok()?).ok()?;
    Some(Thread {
        id: v["id"].as_str()?.to_string(),
        messages: v["messages"].as_array().cloned().unwrap_or_default(),
        ui: v["ui"].as_array().cloned().unwrap_or_default(),
        summary: v["summary"].as_str().unwrap_or("").to_string(),
        title: v["title"].as_str().unwrap_or("").to_string(),
    })
}

pub(crate) fn new_thread() -> Thread {
    Thread { id: format!("{}", now_secs()), messages: vec![], ui: vec![], summary: String::new(), title: String::new() }
}

/// A new thread whose id no saved thread in `dir` has (ids are the second they were made).
pub(crate) fn new_thread_in(dir: &std::path::Path) -> Thread {
    let mut th = new_thread();
    let base = th.id.clone();
    let mut n = 2;
    while dir.join(format!("{}.json", th.id)).exists() {
        th.id = format!("{base}-{n}");
        n += 1;
    }
    th
}

pub(crate) fn save_thread(dir: &std::path::Path, th: &Thread) {
    let _ = std::fs::create_dir_all(dir);
    let v = json!({"id": th.id, "summary": th.summary, "title": th.title, "messages": th.messages, "ui": th.ui});
    let _ = std::fs::write(dir.join(format!("{}.json", th.id)), serde_json::to_string(&v).unwrap_or_default());
}

/// The saved threads in `dir`, newest first: `[{"id", "title", "updated", "summary", "words", "cost"?}]`
/// (`updated`: seconds since 1970; `title`: the first message; `words`: what was said in it, lowercased, for
/// the chat list's search; `cost`: the sum of the costs the server reported).
pub(crate) fn threads_list(dir: &std::path::Path) -> Vec<Value> {
    thread_files(dir)
        .into_iter()
        .rev()
        .filter_map(|(path, updated)| {
            let th = load_thread(&path)?;
            let first = th.ui.iter().find(|e| e["type"] == "user")?["text"].as_str()?.trim().to_string();
            let costs: Vec<f64> = th.ui.iter().filter(|e| e["type"] == "usage").filter_map(|e| e["cost"].as_f64()).collect();
            let said: Vec<&str> = th.ui.iter().filter(|e| e["type"] == "user" || e["type"] == "text").filter_map(|e| e["text"].as_str()).collect();
            let words: String = said.join("\n").to_lowercase().chars().take(20_000).collect();
            let title = if th.title.trim().is_empty() { cut_line(&first, 80) } else { th.title.trim().to_string() };
            let mut v = json!({"id": th.id, "title": title, "updated": updated, "summary": th.summary, "words": words});
            if !costs.is_empty() {
                v["cost"] = json!(costs.iter().sum::<f64>());
            }
            Some(v)
        })
        .collect()
}

/// The board's own `AGENTS.md` (conventions the manager keeps), cut to what a prompt should carry.
pub(crate) fn board_notes(root: &std::path::Path) -> String {
    let text = std::fs::read_to_string(root.join("AGENTS.md")).unwrap_or_default();
    cut(text.trim(), NOTES_MAX)
}

/// What an AGENTS.md may hold: it rides along in prompts.
pub(crate) const NOTES_MAX: usize = 8000;

pub(crate) fn system_prompt(notes: &str) -> String {
    let mut s = format!("{SYSTEM}\n\n# tscircuit reference\n\n{REFERENCE}");
    if !notes.trim().is_empty() {
        s.push_str(&format!("\n\n# This board's notes (AGENTS.md)\n\n{notes}"));
    }
    s
}

pub(crate) fn reference() -> &'static str {
    REFERENCE
}

/// What a loop runs its tool calls through: the board's tools for the built-in agent and for
/// workers, those plus the manager's own for the manager.
pub(crate) trait Harness {
    fn tool_defs(&self) -> Vec<Value>;
    /// Run one tool call. `emit(event, keep)` shows an event under this call while it runs (a
    /// delegated chat's steps); `keep` also saves it in the thread.
    fn call(&mut self, id: &str, name: &str, args: &Value, emit: &mut dyn FnMut(Value, bool)) -> ToolOutput;
    /// Whether a person reads this chat, so the model may ask them something (`ask_user`). Not for
    /// a delegated chat: nobody is there to answer.
    fn asks_user(&self) -> bool {
        false
    }
    /// Messages the user sent while the turn was running, taken off the queue: the loop hands them to
    /// the model before its next call, or carries on with them instead of ending the turn.
    fn follow_ups(&mut self) -> Vec<String> {
        vec![]
    }
}

/// The tool a model asks the user a question with. The loop answers it itself: the question is shown,
/// the turn ends, and the user's next message goes back as the call's result (see [`push_user`]).
pub(crate) const ASK_USER: &str = "ask_user";

fn ask_user_def() -> Value {
    json!({
        "name": ASK_USER,
        "description": "Ask the user a question and wait for their answer. Use it when the request can be read in ways that would \
                        lead to different designs, or when a choice is theirs to make (a part, a size, a trade-off) and a wrong guess \
                        would waste the work. Don't ask what you can find out with your tools or decide sensibly yourself. Ask one \
                        short question, with the likely answers as options when there are some; the user can also answer in their \
                        own words. Your turn ends with the question, and their answer comes back as this call's result.",
        "input_schema": {
            "type": "object",
            "properties": {
                "question": {"type": "string", "description": "The question, in a sentence or two."},
                "options": {"type": "array", "items": {"type": "string"}, "description": "Two to four short answers to pick from."}
            },
            "required": ["question"],
            "additionalProperties": false
        }
    })
}

/// The `ask_user` calls of the last reply that have no answer yet.
pub(crate) fn open_questions(messages: &[Value]) -> Vec<String> {
    let Some(at) = messages.iter().rposition(|m| m["role"] == "assistant") else { return vec![] };
    let blocks = |m: &Value| m["content"].as_array().cloned().unwrap_or_default();
    let answered: Vec<String> = messages[at + 1..]
        .iter()
        .flat_map(blocks)
        .filter(|b| b["type"] == "tool_result")
        .filter_map(|b| b["tool_use_id"].as_str().map(str::to_string))
        .collect();
    blocks(&messages[at])
        .iter()
        .filter(|b| b["type"] == "tool_use" && b["name"] == ASK_USER)
        .filter_map(|b| b["id"].as_str().map(str::to_string))
        .filter(|id| !answered.contains(id))
        .collect()
}

/// Adds the user's message (`text`, as the model gets it) to the thread: as the answer to the question
/// the model asked last, when one is open, else as a new message.
pub(crate) fn push_user(messages: &mut Vec<Value>, text: String) {
    let open = open_questions(messages);
    if open.is_empty() {
        messages.push(json!({"role": "user", "content": [{"type": "text", "text": text}]}));
        return;
    }
    let results: Vec<Value> = open.iter().map(|id| json!({"type": "tool_result", "tool_use_id": id, "is_error": false, "content": [{"type": "text", "text": text}]})).collect();
    // The reply's other tool calls already have their results in the message after it.
    match messages.last_mut().filter(|m| m["role"] == "user").and_then(|m| m["content"].as_array_mut()) {
        Some(content) => content.extend(results),
        None => messages.push(json!({"role": "user", "content": results})),
    }
}

/// The board's tool registry on one project.
pub(crate) struct BoardHarness<'a> {
    pub project: &'a Project,
    pub host: &'a dyn EngineHost,
    /// Names the agent branch if this run makes the first write.
    pub slug_hint: String,
    /// The user reads this chat (not a delegated one), so the model may ask them things.
    pub ask: bool,
    /// Where the user's messages wait while a turn runs (see [`Harness::follow_ups`]).
    pub queue: Option<&'a Mutex<Vec<String>>>,
    /// The model `generate_model` runs on; without one the tool isn't offered.
    pub modeler: Option<Modeler<'a>>,
}

/// The model that makes 3D models from drawings for `generate_model`, and what its calls run under.
pub(crate) struct Modeler<'a> {
    pub config: ModelConfig,
    pub cancel: &'a AtomicBool,
    pub in_flight: &'a InFlight,
    pub title: String,
    pub reference: (String, String),
}

pub(crate) const GENERATE_MODEL: &str = "generate_model";

fn generate_model_def() -> Value {
    json!({
        "name": GENERATE_MODEL,
        "description": "Have the model generator (a second model, chosen in Settings) make a part's 3D model from a drawing. It reads the drawing,                         builds the part from shapes and saves models/<name>.obj and models/<name>.shapes.json, as make_model does. Give the drawing                         as `lcsc` or `url` (the part's datasheet; add `pages` with the package-drawing pages when you know them, which makes it                         faster and cheaper) or `file` (a PDF, PNG or JPEG in the project folder). `description` says what the part is and anything                         the drawing does not: the package name, which variant on the page, pin count, orientation of pin 1 against the footprint.                         With no drawing it works from the description alone. For a simple part whose dimensions you already know, make_model                         yourself is quicker. Afterwards put cadModel={{ objUrl: \"models/<name>.obj\" }} on the part and compile.",
        "input_schema": {
            "type": "object",
            "properties": {
                "name": {"type": "string", "description": "File name without extension, e.g. the part's name or package"},
                "description": {"type": "string"},
                "lcsc": {"type": "string", "description": "LCSC id of the part, e.g. C6186"},
                "url": {"type": "string", "description": "A datasheet PDF link"},
                "pages": {"type": "string", "description": "Pages of the PDF with the drawing, e.g. \"12-13\""},
                "file": {"type": "string", "description": "Path of a PDF, PNG or JPEG in the project"}
            },
            "required": ["name", "description"],
            "additionalProperties": false
        }
    })
}

/// The generator's only tool: `make_model`, always under the name it was asked for.
struct ModelerHarness<'a> {
    project: &'a Project,
    host: &'a dyn EngineHost,
    slug_hint: &'a str,
    stem: &'a str,
    made: Option<String>,
}

impl Harness for ModelerHarness<'_> {
    fn tool_defs(&self) -> Vec<Value> {
        board_tool_defs().into_iter().filter(|t| t["name"] == "make_model").collect()
    }
    fn call(&mut self, _id: &str, name: &str, args: &Value, _emit: &mut dyn FnMut(Value, bool)) -> ToolOutput {
        if name != "make_model" {
            return ToolOutput::err(format!("no tool {name} here; use make_model"));
        }
        let mut args = args.clone();
        args["name"] = json!(self.stem);
        let mut out = tools::call(self.project, self.host, name, &args, self.slug_hint);
        if !out.is_error {
            self.made = Some(out.text.clone());
        }
        // The agent that asked compiles; this loop has no compile to be reminded of.
        out.wrote = false;
        out
    }
}

/// The drawing for `generate_model` as a content block: a datasheet's pages, or a file of the project.
fn drawing_block(project: &Project, args: &Value) -> std::result::Result<Option<(Value, bool)>, String> {
    let given = |k: &str| args[k].as_str().map(str::trim).filter(|v| !v.is_empty());
    let b64 = base64::engine::general_purpose::STANDARD;
    let document = |pdf: &[u8], title: &str| json!({"type": "document", "title": title, "source": {"type": "base64", "media_type": "application/pdf", "data": b64.encode(pdf)}});
    if let Some(file) = given("file") {
        let rel = file.trim_start_matches("./");
        if rel.starts_with('/') || rel.split('/').any(|c| c == ".." || c == ".git") {
            return Err(format!("path not allowed: {file}"));
        }
        let bytes = std::fs::read(std::path::Path::new(&project.root_path()).join(rel)).map_err(|e| format!("could not read {file}: {e}"))?;
        if bytes.len() > 20 * 1024 * 1024 {
            return Err(format!("{file} is over 20 MB"));
        }
        if bytes.starts_with(b"%PDF") {
            let (pdf, _) = tools::pick_pages(&bytes, given("pages"))?;
            return Ok(Some((document(&pdf, rel), false)));
        }
        let media = if bytes.starts_with(&[0x89, b'P', b'N', b'G']) {
            "image/png"
        } else if bytes.starts_with(&[0xFF, 0xD8]) {
            "image/jpeg"
        } else {
            return Err(format!("{file} is not a PDF, PNG or JPEG"));
        };
        return Ok(Some((json!({"type": "image", "source": {"type": "base64", "media_type": media, "data": b64.encode(&bytes)}}), true)));
    }
    if given("lcsc").is_some() || given("url").is_some() {
        if !project.settings().network_tools {
            return Err("network tools are switched off for this project, so the datasheet can't be fetched; give `file` instead".into());
        }
        let out = tools::read_datasheet(args).map_err(|e| e.to_string())?;
        return match out.document_pdf {
            Some((pdf, title)) => Ok(Some((document(&pdf, &title), false))),
            None => Err(out.text),
        };
    }
    Ok(None)
}

/// `generate_model`: a short loop on the generator's model, with the drawing in its first message.
fn generate_model(project: &Project, host: &dyn EngineHost, modeler: &Modeler, slug_hint: &str, id: &str, args: &Value, emit: &mut dyn FnMut(Value, bool)) -> ToolOutput {
    let given = |k: &str| args[k].as_str().map(str::trim).filter(|v| !v.is_empty());
    let Some(name) = given("name") else { return ToolOutput::err("`name` required: the model's file name, e.g. the part's name") };
    let stem = match crate::model3d::file_stem(name) {
        Ok(s) => s,
        Err(e) => return ToolOutput::err(e),
    };
    let Some(description) = given("description") else { return ToolOutput::err("`description` required: what the part is") };
    let drawing = match drawing_block(project, args) {
        Ok(d) => d,
        Err(e) => return ToolOutput::err(e),
    };
    let config = &modeler.config;
    if matches!(drawing, Some((_, true))) && !config.vision {
        return ToolOutput::err(format!("the model generator ({}) can't read pictures. Pick one that can in Settings, or give the drawing as a PDF.", config.model));
    }
    let mut text = format!("Make the 3D model \"{stem}\".\n\n{description}");
    text.push_str(if drawing.is_some() { "\n\nThe drawing is attached." } else { "\n\nThere is no drawing: work from the description and the usual dimensions of such a part." });
    let mut content = vec![json!({"type": "text", "text": text})];
    content.extend(drawing.map(|(block, _)| block));
    let mut th = new_thread();
    th.messages.push(json!({"role": "user", "content": content}));
    let mut harness = ModelerHarness { project, host, slug_hint, stem: &stem, made: None };
    let bg = Background { dir: None, title: modeler.title.clone(), reference: modeler.reference.clone(), in_flight: modeler.in_flight };
    let run = run_loop(&mut th, config, MODELER, modeler.cancel, &mut harness, &bg, None, &mut |ev, keep| {
        let mut ev = ev.clone();
        ev["task"] = json!(id);
        emit(ev, keep);
    });
    let said = match &run {
        Ok(out) => out.summary.trim().to_string(),
        Err(e) => format!("The generator ({}) failed: {e}", config.model),
    };
    match harness.made {
        Some(made) => {
            let mut o = ToolOutput::ok(format!("{made}\n\nThe generator ({}) says: {}", config.model, if said.is_empty() { "(nothing)" } else { &said }), "model made");
            o.wrote = true;
            o
        }
        None => ToolOutput::err(format!("No model was made. {}", if said.is_empty() { "The generator stopped without calling make_model." } else { &said })),
    }
}

pub(crate) fn board_tool_defs() -> Vec<Value> {
    tools::registry().into_iter().map(|t| json!({"name": t.name, "description": t.description, "input_schema": t.schema})).collect()
}

impl Harness for BoardHarness<'_> {
    fn tool_defs(&self) -> Vec<Value> {
        let mut defs = board_tool_defs();
        if self.modeler.is_some() {
            defs.push(generate_model_def());
        }
        defs
    }
    fn call(&mut self, id: &str, name: &str, args: &Value, emit: &mut dyn FnMut(Value, bool)) -> ToolOutput {
        if let (GENERATE_MODEL, Some(modeler)) = (name, &self.modeler) {
            return generate_model(self.project, self.host, modeler, &self.slug_hint, id, args, emit);
        }
        tools::call(self.project, self.host, name, args, &self.slug_hint)
    }
    fn follow_ups(&mut self) -> Vec<String> {
        self.queue.map(|q| std::mem::take(&mut *q.lock().unwrap())).unwrap_or_default()
    }
    fn asks_user(&self) -> bool {
        self.ask
    }
}

/// How a loop ended.
pub(crate) struct Outcome {
    pub summary: String,
    pub stopped: bool,
    pub calls: usize,
    /// The last `compile` and `run_drc` results ("0 errors"), when the loop ran them.
    pub compile: Option<String>,
    pub drc: Option<String>,
}

/// A chat that has no title yet and has been answered: `{"id", "request", "reply"}` (its first message
/// and its latest reply, cut short), for the app to write a title from.
pub(crate) fn untitled(th: &Thread) -> Option<String> {
    if !th.title.trim().is_empty() {
        return None;
    }
    let text = |kind: &str, e: &Value| (e["type"] == kind && e.get("task").is_none()).then(|| e["text"].as_str().unwrap_or("").trim().to_string()).filter(|t| !t.is_empty());
    let request = th.ui.iter().find_map(|e| text("user", e))?;
    let reply = th.ui.iter().rev().find_map(|e| text("text", e))?;
    Some(json!({"id": th.id, "request": cut(&request, 1500), "reply": cut(&reply, 1500)}).to_string())
}

/// Gives the chat `id` in `dir` its title: the current one (`current`) or a saved one.
pub(crate) fn name_thread(dir: &std::path::Path, current: &Mutex<Thread>, id: &str, title: &str) {
    let title = cut_line(title.trim(), 80);
    if title.is_empty() {
        return;
    }
    let mut th = current.lock().unwrap();
    if th.id == id {
        th.title = title;
        save_thread(dir, &th);
    } else if let Some(mut saved) = load_thread(&dir.join(format!("{id}.json"))) {
        saved.title = title;
        save_thread(dir, &saved);
    }
}

/// What a thread is called in a notification: its title, else its first message, cut short.
pub(crate) fn thread_title(th: &Thread) -> String {
    if !th.title.trim().is_empty() {
        return cut_line(th.title.trim(), 60);
    }
    th.ui.iter().find(|e| e["type"] == "user").and_then(|e| e["text"].as_str()).map(|t| cut_line(t.trim(), 60)).unwrap_or_default()
}

/// Holds a session's `busy` flag for as long as a turn runs.
pub(crate) struct Busy<'a>(&'a AtomicBool);

impl<'a> Busy<'a> {
    /// Nothing when a turn is already running.
    pub(crate) fn take(flag: &'a AtomicBool) -> Option<Self> {
        flag.compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst).ok().map(|_| Busy(flag))
    }
}

impl Drop for Busy<'_> {
    fn drop(&mut self) {
        self.0.store(false, Ordering::SeqCst);
    }
}

/// Get `th` ready to carry on from its unfinished background step (see [`jobs`](crate::jobs)): the
/// job whose reply the next loop should start from. Nothing when there is nothing to pick up (no
/// record, or the request was stopped, expired or never reached the server); an error when the
/// request failed on the server (shown as the usual error event) or couldn't be checked (the
/// record stays for the next try).
pub(crate) fn resume_step(th: &mut Thread, dir: &std::path::Path, config: &ModelConfig, emit: &mut dyn FnMut(&Value, bool)) -> Result<Option<String>> {
    let Some(pending) = jobs::read_pending(dir, &th.id) else { return Ok(None) };
    if !config.background {
        return Ok(None);
    }
    let job = match jobs::check(&pending, &api_base(config), config.api_key.trim())? {
        jobs::Resume::Drop => {
            jobs::clear_pending(dir, &th.id);
            return Ok(None);
        }
        jobs::Resume::Failed(e) => {
            let ev = json!({"type": "error", "message": e.to_string()});
            emit(&ev, true);
            th.ui.push(ev);
            save_thread(dir, th);
            jobs::clear_pending(dir, &th.id);
            return Err(e);
        }
        jobs::Resume::Attach(job) => job,
    };
    // Back to where that call started: its reply (and the tool calls after it) are rebuilt.
    th.messages.truncate(pending["messages"].as_u64().unwrap_or(u64::MAX).min(th.messages.len() as u64) as usize);
    th.ui.truncate(pending["ui"].as_u64().unwrap_or(u64::MAX).min(th.ui.len() as u64) as usize);
    Ok(Some(job))
}

/// Auto-compaction starts once the next call would send more than this share of the model's context window,
/// counting no window as larger than `LARGEST_WINDOW` (a million-token window is slow and dear to fill) and
/// one that isn't known as that size.
const COMPACT_SHARE: f64 = 0.75;
const LARGEST_WINDOW: u32 = 200_000;

fn compact_limit(window: u32) -> u64 {
    let window = if window == 0 { LARGEST_WINDOW } else { window.min(LARGEST_WINDOW) };
    (window as f64 * COMPACT_SHARE) as u64
}

/// A rough token count for messages nobody has counted yet: about four characters a token, a picture as
/// 1,500 and a PDF as 10,000.
fn estimate_tokens(messages: &[Value]) -> u64 {
    fn chars(b: &Value) -> usize {
        match b["type"].as_str().unwrap_or("") {
            "text" => b["text"].as_str().map_or(0, |t| t.len()),
            "thinking" => b["thinking"].as_str().map_or(0, |t| t.len()),
            "tool_use" => b["input"].to_string().len() + 40,
            "tool_result" => match &b["content"] {
                Value::String(t) => t.len(),
                Value::Array(parts) => parts.iter().map(chars).sum(),
                _ => 0,
            },
            "image" => 6000,
            "document" => 40_000,
            _ => 0,
        }
    }
    let total: usize = messages
        .iter()
        .map(|m| match &m["content"] {
            Value::String(t) => t.len(),
            Value::Array(blocks) => blocks.iter().map(chars).sum(),
            _ => 0,
        })
        .sum();
    (total / 4) as u64
}

/// The messages as plain text for the model that summarizes them: who said what, each tool call with its
/// arguments and each result, cut to `cap` characters (pictures and PDFs are only noted).
fn transcript(messages: &[Value], cap: usize) -> String {
    let mut out: Vec<String> = Vec::new();
    for m in messages {
        let who = if m["role"] == "assistant" { "ASSISTANT" } else { "USER" };
        if let Some(t) = m["content"].as_str() {
            out.push(format!("{who}:\n{t}"));
        }
        for b in m["content"].as_array().into_iter().flatten() {
            match b["type"].as_str().unwrap_or("") {
                "text" => {
                    let t = b["text"].as_str().unwrap_or("").trim();
                    if !t.is_empty() {
                        out.push(format!("{who}:\n{t}"));
                    }
                }
                "tool_use" => out.push(format!("ASSISTANT CALLED {}:\n{}", b["name"].as_str().unwrap_or("?"), cut(&b["input"].to_string(), cap / 2))),
                "tool_result" => {
                    let text = match &b["content"] {
                        Value::String(t) => t.clone(),
                        Value::Array(parts) => parts
                            .iter()
                            .map(|c| match c["type"].as_str().unwrap_or("") {
                                "text" => c["text"].as_str().unwrap_or("").to_string(),
                                "image" => "[picture]".to_string(),
                                _ => "[document]".to_string(),
                            })
                            .collect::<Vec<_>>()
                            .join("\n"),
                        _ => String::new(),
                    };
                    out.push(format!("TOOL RESULT{}:\n{}", if b["is_error"] == true { " (error)" } else { "" }, cut(&text, cap)));
                }
                "image" => out.push(format!("{who}: [picture]")),
                "document" => out.push(format!("{who}: [document]")),
                _ => {}
            }
        }
    }
    let whole = out.join("\n\n");
    // Still very long: the results are cut harder rather than sending more than a model takes.
    if whole.len() > 500_000 && cap > 400 {
        return transcript(messages, cap / 4);
    }
    whole
}

/// Auto-compaction: a model (`config.compact_model`, else the chat's own) writes up the thread so far and the
/// summary takes its place, so a chat that has grown close to the model's context window carries on instead
/// of failing. The user's message that the thread ends with, when it does and is short, is kept word for word
/// after the summary. Returns the summary and the call's `usage` event; on an error the thread is untouched.
fn compact(messages: &mut Vec<Value>, config: &ModelConfig, cancel: &AtomicBool) -> Result<(String, Value)> {
    let said_by_user = |m: &Value| {
        m["role"] == "user" && !m["content"].as_array().is_some_and(|c| c.iter().any(|b| b["type"] == "tool_result"))
    };
    let keep = match messages.last() {
        Some(last) if said_by_user(last) && estimate_tokens(std::slice::from_ref(last)) <= compact_limit(config.context_window) / 3 => messages.len() - 1,
        _ => messages.len(),
    };
    let mut cfg = config.clone();
    if !config.compact_model.trim().is_empty() {
        cfg.model = config.compact_model.trim().to_string();
    }
    // A write-up, not design work: no extra effort, and never a background request.
    cfg.effort = String::new();
    cfg.background = false;
    let asked = [json!({"role": "user", "content": [{"type": "text", "text": format!("The transcript to summarize:\n\n{}", transcript(&messages[..keep], 3000))}]})];
    let (content, _, usage) = match cfg.provider.as_str() {
        "openrouter" | "openai" | "openai-api" => openrouter_send(&cfg, COMPACT, &[], &asked, &mut |_| {}, cancel, None)?,
        _ => anthropic_send(&cfg, COMPACT, &[], &asked, &mut |_| {}, cancel)?,
    };
    let summary = content.iter().filter(|b| b["type"] == "text").filter_map(|b| b["text"].as_str()).collect::<Vec<_>>().join("\n");
    let summary = summary.trim();
    if summary.is_empty() {
        return Err(CoreError::Model("the model wrote no summary".into()));
    }
    let note = format!(
        "[The conversation so far was compacted to make room. This summary replaces the earlier messages. Read the files and query the circuit again if you need details it leaves out.{}]\n\n{summary}",
        if keep == messages.len() { " Carry on with the task from where it left off." } else { "" }
    );
    let tail = messages.split_off(keep);
    *messages = vec![json!({"role": "user", "content": [{"type": "text", "text": note}]})];
    messages.extend(tail);
    Ok((summary.to_string(), usage))
}

const COMPACT: &str = "You are compacting a conversation between a person and a circuit board design agent (Traces) that has grown too long to keep whole. \
You get the transcript so far. Write the summary the agent will carry on from: it replaces the transcript, so anything you leave out is forgotten.\n\n\
Cover, in this order:\n\
1. What the person asked for, in their own words where the wording matters, and their most recent request in full.\n\
2. The board as it stands: files, parts by reference and value, nets, placement and routing decisions, the last compile and DRC results.\n\
3. What the agent did, what failed and how it was fixed, and anything the person corrected or said they prefer.\n\
4. What is still to do, and what the agent was in the middle of.\n\n\
Be specific and complete rather than short, but don't repeat file contents or tool output that can be read again from the project. Write only the summary.";

/// An event as the thread keeps it: snapshots go to the panel live but aren't saved.
fn kept(mut ev: Value) -> Value {
    if let Some(o) = ev.as_object_mut() {
        o.remove("image");
    }
    ev
}

/// The tool-calling loop: model calls and tool calls until the model answers without tools, the
/// call limit is reached or `cancel` is set. The caller has already added the user's message to
/// `th`. `emit(event, keep)` receives every event; kept ones are also saved in `th.ui`.
///
/// With `config.background` (Intelligram) each model call is a background request: `bg` names it and
/// says where the thread is saved at the start of every step, with a record of the step in
/// progress beside it. `resume`: start from the stored reply of that job instead of a new call.
#[allow(clippy::too_many_arguments)]
pub(crate) fn run_loop(
    th: &mut Thread,
    config: &ModelConfig,
    system: &str,
    cancel: &AtomicBool,
    harness: &mut dyn Harness,
    bg: &Background,
    resume: Option<String>,
    emit: &mut dyn FnMut(&Value, bool),
) -> Result<Outcome> {
    let mut tool_defs = harness.tool_defs();
    let asks = harness.asks_user();
    if asks {
        tool_defs.push(ask_user_def());
    }
    let background = config.background && matches!(config.provider.as_str(), "openrouter" | "openai");
    let mut resume = resume.filter(|_| background);
    // The thread on disk and the record of the step in progress, when the loop ends.
    let settle = |th: &Thread| {
        if let Some(dir) = bg.dir.filter(|_| background) {
            save_thread(dir, th);
            jobs::clear_pending(dir, &th.id);
        }
    };
    let (mut calls, mut need_compile, mut need_drc, mut reminders) = (0usize, false, false, 0);
    let (mut last_compile, mut last_drc) = (None, None);
    let mut summary = String::new();
    let mut stopped = false;
    macro_rules! say {
        ($ev:expr) => {{
            let ev: Value = $ev;
            emit(&ev, true);
            th.ui.push(kept(ev));
        }};
    }

    // The size of the last call's conversation as the provider counted it, and how many messages it had.
    let mut counted: Option<(usize, u64)> = None;
    // A compaction that failed isn't tried again until the thread has grown past this.
    let mut compact_after = 0usize;

    loop {
        if cancel.load(Ordering::SeqCst) {
            stopped = true;
            break;
        }
        // A long chat: the earlier part gives way to a summary before the next call.
        let tokens = match counted {
            Some((n, t)) if n <= th.messages.len() => t + estimate_tokens(&th.messages[n..]),
            _ => estimate_tokens(&th.messages),
        };
        if resume.is_none() && th.messages.len() > 2 && th.messages.len() >= compact_after && tokens > compact_limit(config.context_window) {
            let id = format!("compact-{}", th.messages.len());
            say!(json!({"type": "tool_start", "id": id, "name": "compact", "args": "", "input": ""}));
            match compact(&mut th.messages, config, cancel) {
                Ok((summary, mut usage)) => {
                    say!(json!({"type": "tool_end", "id": id, "name": "compact", "chip": "summarized", "ok": true, "result": cut(&summary, 4000)}));
                    // The summary's cost belongs on its own row, not on the reply that follows.
                    usage["for"] = json!(id);
                    say!(usage);
                    counted = None;
                }
                Err(_) if cancel.load(Ordering::SeqCst) => {
                    say!(json!({"type": "tool_end", "id": id, "name": "compact", "chip": "stopped", "ok": false, "result": ""}));
                    stopped = true;
                    break;
                }
                Err(e) => {
                    // The whole thread goes to the model as before; tried again once it has grown some more.
                    say!(json!({"type": "tool_end", "id": id, "name": "compact", "chip": "failed", "ok": false, "result": e.to_string()}));
                    compact_after = th.messages.len() + 8;
                }
            }
        }
        let mut thought = String::new();
        // The job may still be running on the server when the call gives up: its record is kept.
        let mut unresolved = false;
        let reply = {
            let mut on_thinking = |piece: &str| {
                thought.push_str(piece);
                emit(&json!({"type": "thinking_delta", "text": piece}), false);
            };
            match config.provider.as_str() {
                "openrouter" | "openai" if background => {
                    let reference = bg.call_reference();
                    let resumed = resume.take();
                    let mut record = json!({"thread": th.id, "ref": reference, "api": api_base(config), "started": now_secs(),
                                            "messages": th.messages.len(), "ui": th.ui.len()});
                    if let (Some(dir), None) = (bg.dir, &resumed) {
                        // Saved as the step starts: after a relaunch the thread is here, up to this call.
                        save_thread(dir, th);
                        jobs::write_pending(dir, &th.id, &record);
                    }
                    let (dir, id) = (bg.dir, th.id.as_str());
                    let mut on_job = |job: &str| {
                        if let Some(dir) = dir {
                            record["job"] = json!(job);
                            jobs::write_pending(dir, id, &record);
                        }
                    };
                    let mut call = jobs::Call { title: &bg.title, reference: &reference, cancel, in_flight: bg.in_flight, on_job: &mut on_job, resume: resumed, unresolved: false };
                    let r = openrouter_send(config, system, &tool_defs, &th.messages, &mut on_thinking, cancel, Some(&mut call));
                    unresolved = call.unresolved;
                    r
                }
                "openrouter" | "openai" | "openai-api" => openrouter_send(config, system, &tool_defs, &th.messages, &mut on_thinking, cancel, None),
                _ => anthropic_send(config, system, &tool_defs, &th.messages, &mut on_thinking, cancel),
            }
        };
        // Stopped while the call was being read (a background request: `cancel` has told the server too).
        if reply.is_err() && cancel.load(Ordering::SeqCst) {
            stopped = true;
            break;
        }
        let reply = match reply {
            Err(e) if unresolved => {
                // Shown now but not kept: the reply is still on the server, and resuming carries on from it.
                emit(&json!({"type": "error", "message": e.to_string()}), false);
                drop_documents(&mut th.messages);
                return Err(e);
            }
            other => other,
        };
        let thought = thought.trim();
        if !thought.is_empty() {
            say!(json!({"type": "thinking", "text": thought}));
        }
        let (content, stop_reason, usage) = match reply {
            Ok(r) => r,
            Err(e) => {
                let mut ev = json!({"type": "error", "message": e.to_string()});
                // HTTP errors carry the status, code and the server's own message, so the panel can
                // act on Intelligram's 401 (signed out), 402 (payment) and 429 (daily limit).
                if let CoreError::Http { status, code, message } = &e {
                    ev["status"] = json!(status);
                    ev["code"] = json!(code);
                    ev["detail"] = json!(message);
                }
                say!(ev);
                drop_documents(&mut th.messages);
                settle(th);
                return Err(e);
            }
        };
        let n = |k: &str| usage[k].as_u64().unwrap_or(0);
        let sent = n("input") + n("cache_read") + n("cache_write") + n("output");
        say!(usage);
        // Tool calls whose arguments arrived cut off or as broken JSON: marked by the provider, not run.
        let mut content = content;
        let mut cut_calls = std::collections::HashSet::new();
        for b in content.iter_mut() {
            if b.get("_cut").is_some() {
                b.as_object_mut().map(|o| o.remove("_cut"));
                cut_calls.insert(b["id"].as_str().unwrap_or("").to_string());
            }
        }
        th.messages.push(json!({"role": "assistant", "content": content.clone()}));
        if sent > 0 {
            counted = Some((th.messages.len(), sent));
        }
        let mut turn_text = String::new();
        for b in &content {
            if b["type"] == "text" {
                let t = b["text"].as_str().unwrap_or("").trim();
                if !t.is_empty() {
                    turn_text.push_str(t);
                    say!(json!({"type": "text", "text": t}));
                }
            }
        }
        let uses: Vec<&Value> = content.iter().filter(|b| b["type"] == "tool_use").collect();
        if uses.is_empty() {
            if stop_reason == "refusal" {
                say!(json!({"type": "error", "message": "The model declined this request."}));
            }
            // The user wrote again while this ran: the turn goes on with that.
            let more = harness.follow_ups();
            if !more.is_empty() {
                for m in &more {
                    say!(json!({"type": "user", "text": m}));
                }
                th.messages.push(json!({"role": "user", "content": [{"type": "text", "text": more.join("\n\n")}]}));
                continue;
            }
            if (need_compile || need_drc) && reminders < 2 && stop_reason != "refusal" {
                reminders += 1;
                let what = if need_compile { "compile (then run_drc if placement or routing changed)" } else { "run_drc" };
                th.messages.push(json!({"role": "user", "content": [{"type": "text", "text": format!("[harness] You changed the design but have not verified it. Call {what} before finishing, then give your summary.")}]}));
                continue;
            }
            summary = turn_text;
            break;
        }
        let mut results = Vec::new();
        let mut asked = false;
        for u in uses {
            let id = u["id"].as_str().unwrap_or("").to_string();
            let name = u["name"].as_str().unwrap_or("").to_string();
            let args = u["input"].clone();
            if calls >= MAX_TOOL_CALLS || cancel.load(Ordering::SeqCst) {
                results.push(json!({"type": "tool_result", "tool_use_id": id, "is_error": true, "content": "not run: tool-call limit for this turn reached"}));
                continue;
            }
            calls += 1;
            if cut_calls.contains(&id) {
                let why = if stop_reason == "max_tokens" { " because the reply reached its output limit" } else { "" };
                let msg = format!("Not run: this {name} call's arguments were cut off{why} or were not valid JSON, so nothing was written. \
                                   Send less per call: write a long file as a short create_file, then add the rest with edit_file.");
                say!(json!({"type": "tool_start", "id": id, "name": name, "args": "", "input": ""}));
                say!(json!({"type": "tool_end", "id": id, "name": name, "chip": "cut off", "ok": false, "result": msg}));
                results.push(json!({"type": "tool_result", "tool_use_id": id, "is_error": true, "content": msg}));
                continue;
            }
            if asks && name == ASK_USER {
                // No result yet: the user's next message is the answer.
                let options: Vec<&str> = args["options"].as_array().into_iter().flatten().filter_map(|o| o.as_str()).filter(|o| !o.trim().is_empty()).collect();
                say!(json!({"type": "question", "id": id, "text": args["question"].as_str().unwrap_or("").trim(), "options": options}));
                asked = true;
                continue;
            }
            let input = cut(&serde_json::to_string_pretty(&args).unwrap_or_default(), 4000);
            say!(json!({"type": "tool_start", "id": id, "name": name, "args": brief_args(&name, &args), "input": input}));
            let out: ToolOutput = {
                let ui = &mut th.ui;
                harness.call(&id, &name, &args, &mut |ev, keep| {
                    emit(&ev, keep);
                    if keep {
                        ui.push(kept(ev));
                    }
                })
            };
            if !out.is_error {
                if out.wrote {
                    need_compile = true;
                }
                if out.placement || name == "autoroute" {
                    need_drc = true;
                }
                if name == "compile" || name == "autoroute" {
                    need_compile = false;
                    last_compile = Some(out.chip.clone());
                }
                if name == "run_drc" {
                    need_drc = false;
                    last_drc = Some(out.chip.clone());
                }
                // Another board: what was owed on the last one is no longer checkable here.
                if name == "open_board" || name == "create_board" {
                    (need_compile, need_drc) = (false, false);
                }
            }
            let mut end = json!({"type": "tool_end", "id": id, "name": name, "chip": out.chip, "ok": !out.is_error, "result": cut(&out.text, 4000)});
            // The picture goes to the panel now but isn't kept in the saved thread (it is committed with the board).
            if let Some(png) = &out.image_png {
                end["image"] = json!(base64::engine::general_purpose::STANDARD.encode(png));
            }
            say!(end);
            let mut blocks = vec![json!({"type": "text", "text": out.text})];
            if let Some(png) = &out.image_png {
                if config.vision {
                    blocks.push(json!({"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": base64::engine::general_purpose::STANDARD.encode(png)}}));
                } else {
                    blocks[0] = json!({"type": "text", "text": "snapshot rendered, but this model has no vision; rely on run_drc and query_circuit"});
                }
            }
            if let Some((pdf, title)) = &out.document_pdf {
                blocks.push(json!({"type": "document", "title": title,
                                   "source": {"type": "base64", "media_type": "application/pdf", "data": base64::engine::general_purpose::STANDARD.encode(pdf)}}));
            }
            results.push(json!({"type": "tool_result", "tool_use_id": id, "is_error": out.is_error, "content": blocks}));
        }
        if !results.is_empty() {
            th.messages.push(json!({"role": "user", "content": results}));
        }
        if asked {
            // The turn waits for the user here.
            summary = turn_text;
            break;
        }
        // What the user wrote while these ran goes to the model with their results.
        let more = if calls >= MAX_TOOL_CALLS || cancel.load(Ordering::SeqCst) { vec![] } else { harness.follow_ups() };
        if !more.is_empty() {
            for m in &more {
                say!(json!({"type": "user", "text": m}));
            }
            let text = format!("[The user sent this while you were working. Take it into account and carry on.]\n\n{}", more.join("\n\n"));
            th.messages.push(json!({"role": "user", "content": [{"type": "text", "text": text}]}));
        }
        if calls >= MAX_TOOL_CALLS {
            let msg = format!("I've used the {MAX_TOOL_CALLS} tool calls allowed in one turn. Reply \"continue\" to let me keep going, or review the diff so far.");
            say!(json!({"type": "text", "text": msg}));
            summary = msg;
            break;
        }
    }
    if stopped {
        say!(json!({"type": "text", "text": "Stopped."}));
    }
    drop_documents(&mut th.messages);
    if !summary.trim().is_empty() {
        th.summary = cut(summary.trim(), 600);
    }
    settle(th);
    Ok(Outcome { summary, stopped, calls, compile: last_compile, drc: last_drc })
}

/// The user's message as the model gets it, under the app's state.
pub(crate) fn user_text(message: &str, context: &str) -> String {
    if context.trim().is_empty() { message.to_string() } else { format!("<app_context>\n{context}\n</app_context>\n\n{message}") }
}

pub(crate) fn user_message(message: &str, context: &str) -> Value {
    json!({"role": "user", "content": [{"type": "text", "text": user_text(message, context)}]})
}

#[uniffi::export]
impl Agent {
    #[uniffi::constructor]
    pub fn new(project: Arc<Project>, config: ModelConfig) -> Arc<Self> {
        let thread = thread_files(&project_threads(&project)).pop().and_then(|(p, _)| load_thread(&p)).unwrap_or_else(new_thread);
        Self::on(project, config, thread)
    }

    /// An agent on one chat of the project: the saved thread `id`, or a new one. Several can run at
    /// once on a project, each on its own chat.
    #[uniffi::constructor]
    pub fn with_thread(project: Arc<Project>, config: ModelConfig, id: Option<String>) -> Arc<Self> {
        let dir = project_threads(&project);
        let thread = id.and_then(|id| load_thread(&dir.join(format!("{id}.json")))).unwrap_or_else(|| new_thread_in(&dir));
        Self::on(project, config, thread)
    }

    /// The current thread's id.
    pub fn thread_id(&self) -> String {
        self.thread_id.lock().unwrap().clone()
    }

    /// A message the user sent while a turn is running: the model gets it with its next call. One
    /// that the turn never took (it ended first, failed or asked something) is still in `take_queued`.
    pub fn queue_message(&self, text: String) {
        self.queue.lock().unwrap().push(text);
    }

    /// The queued messages no turn took, removed from the queue.
    pub fn take_queued(&self) -> Vec<String> {
        std::mem::take(&mut *self.queue.lock().unwrap())
    }

    pub fn set_config(&self, config: ModelConfig) {
        *self.config.lock().unwrap() = config;
    }

    /// The model that makes 3D models from drawings (`generate_model`); nothing: the agent's own.
    pub fn set_modeler(&self, config: Option<ModelConfig>) {
        *self.modeler.lock().unwrap() = config;
    }

    /// The panel's history for this thread, as a JSON array of events.
    pub fn ui_events_json(&self) -> String {
        serde_json::to_string(&self.thread.lock().unwrap().ui).unwrap_or_else(|_| "[]".into())
    }

    pub fn start_new_thread(&self) {
        let th = new_thread_in(&project_threads(&self.project));
        *self.thread_id.lock().unwrap() = th.id.clone();
        *self.thread.lock().unwrap() = th;
    }

    /// The saved threads, newest first, as JSON (see [`threads_list`]).
    pub fn threads_json(&self) -> String {
        serde_json::to_string(&threads_list(&project_threads(&self.project))).unwrap_or_else(|_| "[]".into())
    }

    /// Make a saved thread the current one (later turns continue it). Returns its panel history, or
    /// nothing when there is no such thread.
    pub fn open_thread(&self, id: String) -> Option<String> {
        let th = load_thread(&project_threads(&self.project).join(format!("{id}.json")))?;
        let ui = serde_json::to_string(&th.ui).unwrap_or_else(|_| "[]".into());
        *self.thread_id.lock().unwrap() = th.id.clone();
        *self.thread.lock().unwrap() = th;
        Some(ui)
    }

    /// The current thread, when it has been answered and has no title yet (see [`untitled`]).
    /// Nothing while a turn runs.
    pub fn untitled_thread(&self) -> Option<String> {
        untitled(&*self.thread.try_lock().ok()?)
    }

    /// Give the thread `id` a title (blocks while a turn runs).
    pub fn set_thread_title(&self, id: String, title: String) {
        name_thread(&project_threads(&self.project), &self.thread, &id, &title);
    }

    /// Stop the turn. A background request being read is also stopped on the server (so it stops
    /// costing money), which ends the read.
    pub fn cancel(&self) {
        self.cancel.store(true, Ordering::SeqCst);
        jobs::cancel_in_flight(&self.in_flight);
    }

    /// Run one user turn to completion (blocking; call from a background thread). `context` is the
    /// app state the model should see: open file, selection, DRC summary, last compile errors.
    pub fn run_turn(&self, message: String, context: String, host: Arc<dyn EngineHost>, listener: Arc<dyn AgentListener>) -> Result<String> {
        let Some(_busy) = Busy::take(&self.busy) else { return Err(CoreError::Invalid("the agent is already working".into())) };
        self.cancel.store(false, Ordering::SeqCst);
        let config = self.config.lock().unwrap().clone();
        let mut th = self.thread.lock().unwrap();
        let th = &mut *th;
        th.ui.push(json!({"type": "user", "text": message}));
        push_user(&mut th.messages, user_text(&message, &context));
        // On disk from the start, so the chat list has it while the turn runs.
        save_thread(&project_threads(&self.project), th);
        self.run(th, &config, None, message, host, listener)
    }

    /// Whether the current thread has a background step (Intelligram) that was never finished here:
    /// the app was closed or lost the server while a model call was running. `resume_turn` picks it up.
    pub fn pending_step(&self) -> bool {
        if self.busy.load(Ordering::SeqCst) {
            return false;
        }
        let Ok(th) = self.thread.try_lock() else { return false };
        jobs::read_pending(&project_threads(&self.project), &th.id).is_some()
    }

    /// Carry on the current thread from its unfinished background step (blocking, like `run_turn`):
    /// the stored reply is read from the server, then its tool calls run and the turn goes on. Does
    /// nothing (an empty summary, no events) when a turn is running or there is nothing to pick up.
    pub fn resume_turn(&self, host: Arc<dyn EngineHost>, listener: Arc<dyn AgentListener>) -> Result<String> {
        let Some(_busy) = Busy::take(&self.busy) else { return Ok(String::new()) };
        self.cancel.store(false, Ordering::SeqCst);
        let config = self.config.lock().unwrap().clone();
        let mut th = self.thread.lock().unwrap();
        let th = &mut *th;
        let dir = project_threads(&self.project);
        let Some(job) = resume_step(th, &dir, &config, &mut |ev, _| listener.on_event(ev.to_string()))? else { return Ok(String::new()) };
        let hint = thread_title(th);
        self.run(th, &config, Some(job), hint, host, listener)
    }
}

impl Agent {
    fn on(project: Arc<Project>, config: ModelConfig, thread: Thread) -> Arc<Self> {
        Arc::new(Agent {
            project,
            config: Mutex::new(config),
            modeler: Mutex::new(None),
            thread_id: Mutex::new(thread.id.clone()),
            thread: Mutex::new(thread),
            cancel: AtomicBool::new(false),
            in_flight: Mutex::new(None),
            busy: AtomicBool::new(false),
            queue: Mutex::new(vec![]),
        })
    }

    fn run(&self, th: &mut Thread, config: &ModelConfig, resume: Option<String>, slug_hint: String, host: Arc<dyn EngineHost>, listener: Arc<dyn AgentListener>) -> Result<String> {
        let root = self.project.root_path();
        let dir = project_threads(&self.project);
        let system = system_prompt(&board_notes(std::path::Path::new(&root)));
        let name = self.project.name();
        let bg = Background {
            dir: Some(&dir),
            title: jobs::title(&name, &thread_title(th)),
            reference: (format!("board:{}", th.id), format!(":{name}")),
            in_flight: &self.in_flight,
        };
        let modeler = Modeler {
            config: self.modeler.lock().unwrap().clone().unwrap_or_else(|| config.clone()),
            cancel: &self.cancel,
            in_flight: &self.in_flight,
            title: bg.title.clone(),
            reference: bg.reference.clone(),
        };
        let mut harness = BoardHarness { project: &self.project, host: host.as_ref(), slug_hint, ask: true, modeler: Some(modeler), queue: Some(&self.queue) };
        let run = run_loop(th, config, &system, &self.cancel, &mut harness, &bg, resume, &mut |ev, _| listener.on_event(ev.to_string()));
        save_thread(&dir, th);
        let out = run?;
        listener.on_event(json!({"type": "done", "summary": out.summary, "stopped": out.stopped}).to_string());
        Ok(out.summary)
    }
}

/// Datasheets are read within the turn that fetched them; afterwards each becomes a note, so later
/// turns (and the saved thread) don't carry the PDF.
pub(crate) fn drop_documents(messages: &mut [Value]) {
    for m in messages.iter_mut() {
        for b in m["content"].as_array_mut().into_iter().flatten() {
            for c in b["content"].as_array_mut().into_iter().flatten() {
                if c["type"] == "document" {
                    let title = c["title"].as_str().unwrap_or("datasheet").to_string();
                    *c = json!({"type": "text", "text": format!("[{title} was attached here in an earlier turn; call read_datasheet again to read it]")});
                }
            }
        }
    }
}

/// The first line of `text`, at most `max` characters (with an ellipsis when cut).
pub(crate) fn cut_line(text: &str, max: usize) -> String {
    let line = text.lines().next().unwrap_or("").trim();
    if line.chars().count() <= max && !text.trim().contains('\n') {
        return line.to_string();
    }
    format!("{}…", line.chars().take(max).collect::<String>().trim_end())
}

/// At most `max` characters of `text`, with a note of how much was left out.
pub(crate) fn cut(text: &str, max: usize) -> String {
    let n = text.chars().count();
    if n <= max {
        return text.to_string();
    }
    format!("{}\n…({} more characters)", text.chars().take(max).collect::<String>(), n - max)
}

/// Short argument text for the chip ("usb.tsx", "U3", "\"usb esd sot23-6\"").
pub(crate) fn brief_args(name: &str, args: &Value) -> String {
    let pick = |k: &str| args[k].as_str().map(str::to_string);
    match name {
        "read_file" | "edit_file" | "create_file" | "delete_file" => pick("path").unwrap_or_default(),
        "read_datasheet" => pick("lcsc").or_else(|| pick("url")).unwrap_or_default(),
        "search_parts" | "search_registry" => pick("query").map(|q| format!("\"{q}\"")).unwrap_or_default(),
        "query_circuit" => pick("selector").unwrap_or_default(),
        "set_placement" => pick("component").unwrap_or_default(),
        "make_model" | "generate_model" => pick("name").unwrap_or_default(),
        "render_snapshot" => pick("view").unwrap_or_default(),
        "autoroute" => args["nets"].as_array().map(|a| a.iter().filter_map(|v| v.as_str()).collect::<Vec<_>>().join(" ")).unwrap_or_default(),
        "open_board" | "list_chats" => pick("board").unwrap_or_default(),
        "create_board" => pick("name").unwrap_or_default(),
        "read_chat" => pick("chat").unwrap_or_default(),
        "delegate" => {
            let to = pick("model").map(|m| format!("{m}: ")).unwrap_or_default();
            format!("{to}{}", cut_line(&pick("task").unwrap_or_default(), 60))
        }
        "log_progress" => cut_line(&pick("note").unwrap_or_default(), 60),
        "update_agents_md" => pick("scope").unwrap_or_default(),
        _ => String::new(),
    }
}

/// How reading a stream ended early.
pub(crate) enum StreamEnd {
    /// The connection broke.
    Transport(String),
    /// An event was an error (the model's own, or the caller's).
    Event(CoreError),
}

/// Read server-sent events, handing each `data:` line's JSON to `on_event`. True when the stream
/// said it was finished (`[DONE]`), false when it just ended.
pub(crate) fn read_sse(reader: impl std::io::Read, on_event: &mut dyn FnMut(Value) -> Result<()>) -> std::result::Result<bool, StreamEnd> {
    use std::io::BufRead;
    for line in std::io::BufReader::new(reader).lines() {
        let line = line.map_err(|e| StreamEnd::Transport(e.to_string()))?;
        let Some(data) = line.strip_prefix("data:") else { continue };
        let data = data.trim();
        if data == "[DONE]" {
            return Ok(true);
        }
        if let Ok(v) = serde_json::from_str::<Value>(data) {
            on_event(v).map_err(StreamEnd::Event)?;
        }
    }
    Ok(false)
}

/// An error status as a [`CoreError::Http`], and whether sending again might work.
pub(crate) fn http_error(code: u16, r: ureq::Response) -> (CoreError, bool) {
    let text = r.into_string().unwrap_or_default();
    let err = serde_json::from_str::<Value>(&text).ok().map(|v| v["error"].clone()).unwrap_or(Value::Null);
    let kind = match &err["code"] {
        Value::String(s) => s.clone(),
        Value::Null => String::new(),
        other => other.to_string(),
    };
    // A daily spending limit (Intelligram) won't lift in a few seconds; rate limits and 5xx might.
    let retry = (code == 429 && kind != "daily_limit") || code >= 500;
    let message = err["message"].as_str().map(str::to_string).unwrap_or(text);
    (CoreError::Http { status: code, code: kind, message }, retry)
}

pub(crate) fn http() -> ureq::Agent {
    ureq::AgentBuilder::new().timeout_connect(Duration::from_secs(15)).timeout(Duration::from_secs(600)).user_agent("traceworks/0.1").build()
}

/// What the thread making a streamed request hands back to [`post_stream`].
enum Wire {
    Line(String),
    Failed(CoreError),
    End,
}

/// POST JSON and read the server-sent events back, handing each `data:` line's JSON to `on_event`.
/// Retries on 429 / 5xx / 529 / transport errors until the stream starts; a stream that breaks partway is an error.
///
/// The request runs on a thread of its own, so `cancel` ends the call at once (a "stopped" error)
/// even while the server is silent: a model that thinks without sending anything, or a slow start.
fn post_stream(url: &str, headers: &[(&str, String)], body: &Value, cancel: &AtomicBool, on_event: &mut dyn FnMut(Value) -> Result<()>) -> Result<()> {
    use std::sync::mpsc::RecvTimeoutError;
    let (tx, rx) = std::sync::mpsc::channel();
    // Set when this call has returned: the thread then gives up at its next step.
    let gone = Arc::new(AtomicBool::new(false));
    {
        let (url, body, gone) = (url.to_string(), body.clone(), gone.clone());
        let headers: Vec<(String, String)> = headers.iter().map(|(k, v)| (k.to_string(), v.clone())).collect();
        std::thread::spawn(move || {
            let end = stream_lines(&url, &headers, &body, &gone, &tx).err().map(Wire::Failed).unwrap_or(Wire::End);
            let _ = tx.send(end);
        });
    }
    let out = loop {
        if cancel.load(Ordering::SeqCst) {
            break Err(CoreError::Model("stopped".into()));
        }
        match rx.recv_timeout(Duration::from_millis(100)) {
            Ok(Wire::Line(line)) => {
                let Some(data) = line.strip_prefix("data:") else { continue };
                let data = data.trim();
                if data == "[DONE]" {
                    break Ok(());
                }
                if let Ok(v) = serde_json::from_str::<Value>(data) {
                    if let Err(e) = on_event(v) {
                        break Err(e);
                    }
                }
            }
            Ok(Wire::Failed(e)) => break Err(e),
            Ok(Wire::End) | Err(RecvTimeoutError::Disconnected) => break Ok(()),
            Err(RecvTimeoutError::Timeout) => {}
        }
    };
    gone.store(true, Ordering::SeqCst);
    out
}

/// The request of [`post_stream`], on its own thread: each line of the reply goes to `tx`.
fn stream_lines(url: &str, headers: &[(String, String)], body: &Value, gone: &AtomicBool, tx: &std::sync::mpsc::Sender<Wire>) -> Result<()> {
    use std::io::BufRead;
    let mut delay = Duration::from_secs(2);
    for attempt in 0..4 {
        let mut req = http().post(url).set("content-type", "application/json").set("accept", "text/event-stream");
        for (k, v) in headers {
            req = req.set(k, v);
        }
        match req.send_json(body.clone()) {
            Ok(r) => {
                for line in std::io::BufReader::new(r.into_reader()).lines() {
                    let line = line.map_err(|e| CoreError::Network(format!("the stream broke: {e}")))?;
                    // Nobody is reading any more: dropping the reply closes the connection.
                    if gone.load(Ordering::SeqCst) || tx.send(Wire::Line(line)).is_err() {
                        break;
                    }
                }
                return Ok(());
            }
            Err(ureq::Error::Status(code, r)) => {
                let (err, retry) = http_error(code, r);
                if !retry || attempt == 3 {
                    return Err(err);
                }
            }
            Err(e) => {
                if attempt == 3 {
                    return Err(CoreError::Network(e.to_string()));
                }
            }
        }
        let until = std::time::Instant::now() + delay;
        while std::time::Instant::now() < until {
            if gone.load(Ordering::SeqCst) {
                return Ok(());
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        delay *= 2;
    }
    unreachable!()
}

/// Claude models that take adaptive thinking (every current one; not Haiku 4.5 or older models).
fn adaptive_thinking(model: &str) -> bool {
    model.starts_with("claude-") && !["-3", "-4-0", "-4-1", "-4-5", "-4-2"].iter().any(|old| model.contains(old))
}

/// Models that accept server-side refusal fallbacks (`fallbacks: "default"`).
fn supports_fallbacks(model: &str) -> bool {
    ["claude-fable-5-2", "claude-fable-5-1", "claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5"].contains(&model)
}

/// A model call's reply: content blocks, stop reason and a `usage` event.
type Reply = (Vec<Value>, String, Value);

fn usage_event(provider: &str, model: &str, input: u64, output: u64, cache_read: u64, cache_write: u64, cost: Option<f64>) -> Value {
    let mut ev = json!({"type": "usage", "provider": provider, "model": model, "input": input, "output": output,
                        "cache_read": cache_read, "cache_write": cache_write});
    if let Some(c) = cost {
        ev["cost"] = json!(c);
    }
    ev
}

fn anthropic_send(cfg: &ModelConfig, system: &str, tools: &[Value], messages: &[Value], on_thinking: &mut dyn FnMut(&str), cancel: &AtomicBool) -> Result<Reply> {
    if cfg.api_key.trim().is_empty() {
        return Err(CoreError::Model("add your Anthropic API key in Settings".into()));
    }
    let base = if cfg.base_url.trim().is_empty() { "https://api.anthropic.com" } else { cfg.base_url.trim_end_matches('/') };
    let mut body = json!({
        "model": cfg.model,
        // Room for a long file in one tool call (current models write up to 64k).
        "max_tokens": if adaptive_thinking(&cfg.model) { 64000 } else { 32000 },
        "stream": true,
        // Stable prefix (tools + system) first; automatic caching covers the growing history.
        "cache_control": {"type": "ephemeral"},
        "system": [{"type": "text", "text": system, "cache_control": {"type": "ephemeral"}}],
        "tools": tools,
        "messages": messages,
    });
    // Thinking is hidden by default on current models: ask for a readable summary for the panel.
    if adaptive_thinking(&cfg.model) {
        body["thinking"] = json!({"type": "adaptive", "display": "summarized"});
    }
    if !cfg.effort.is_empty() {
        body["output_config"] = json!({"effort": cfg.effort});
    }
    let mut headers = vec![("x-api-key", cfg.api_key.trim().to_string()), ("anthropic-version", "2023-06-01".to_string())];
    if supports_fallbacks(&cfg.model) {
        body["fallbacks"] = json!("default");
        headers.push(("anthropic-beta", "server-side-fallback-2026-07-01".into()));
    }
    // Rebuild the message from the stream: content blocks by index (signatures included, so thinking
    // blocks go back unchanged), then the stop reason and usage.
    let mut blocks: Vec<Value> = Vec::new();
    let mut tool_json: std::collections::HashMap<usize, String> = Default::default();
    let mut message = json!({});
    let mut usage = json!({});
    let mut thought = false;
    post_stream(&format!("{base}/v1/messages"), &headers, &body, cancel, &mut |ev| {
        let i = ev["index"].as_u64().unwrap_or(0) as usize;
        match ev["type"].as_str().unwrap_or("") {
            "message_start" => {
                message = ev["message"].clone();
                usage = message["usage"].clone();
            }
            "content_block_start" => {
                while blocks.len() <= i {
                    blocks.push(Value::Null);
                }
                blocks[i] = ev["content_block"].clone();
            }
            "content_block_delta" => {
                let Some(block) = blocks.get_mut(i) else { return Ok(()) };
                let d = &ev["delta"];
                fn append(block: &mut Value, key: &str, piece: &str) {
                    let old = block[key].as_str().unwrap_or("").to_string();
                    block[key] = json!(old + piece);
                }
                match d["type"].as_str().unwrap_or("") {
                    "text_delta" => append(block, "text", d["text"].as_str().unwrap_or("")),
                    "thinking_delta" => {
                        let piece = d["thinking"].as_str().unwrap_or("");
                        if !piece.is_empty() {
                            // A new thinking block (between tool calls) starts a new paragraph.
                            if thought && block["thinking"].as_str().unwrap_or("").is_empty() {
                                on_thinking("\n\n");
                            }
                            thought = true;
                            on_thinking(piece);
                        }
                        append(block, "thinking", piece);
                    }
                    "signature_delta" => append(block, "signature", d["signature"].as_str().unwrap_or("")),
                    "input_json_delta" => tool_json.entry(i).or_default().push_str(d["partial_json"].as_str().unwrap_or("")),
                    _ => {}
                }
            }
            "content_block_stop" => {
                if let (Some(json), Some(block)) = (tool_json.remove(&i), blocks.get_mut(i)) {
                    set_tool_input(block, &json);
                }
            }
            "message_delta" => {
                if let Some(d) = ev["delta"].as_object() {
                    for (k, v) in d {
                        message[k] = v.clone();
                    }
                }
                if let Some(u) = ev["usage"].as_object() {
                    for (k, v) in u {
                        if !v.is_null() {
                            usage[k] = v.clone();
                        }
                    }
                }
            }
            "error" => return Err(CoreError::Model(ev["error"]["message"].as_str().unwrap_or("the stream failed").to_string())),
            _ => {}
        }
        Ok(())
    })?;
    // Tool calls still open when the stream ended (the output limit) are cut off.
    for (i, json) in tool_json {
        if let Some(block) = blocks.get_mut(i) {
            set_tool_input(block, &json);
            block["_cut"] = json!(true);
        }
    }
    let content: Vec<Value> = blocks.into_iter().filter(|b| !b.is_null()).collect();
    let Some(stop) = message["stop_reason"].as_str().map(str::to_string) else {
        return Err(CoreError::Network("the reply stopped partway; say \"continue\" to try again".into()));
    };
    // Priced by the model that answered: a refusal fallback can switch models.
    let n = |k: &str| usage[k].as_u64().unwrap_or(0);
    let usage = usage_event("anthropic", message["model"].as_str().unwrap_or(&cfg.model), n("input_tokens"), n("output_tokens"),
                            n("cache_read_input_tokens"), n("cache_creation_input_tokens"), None);
    Ok((content, stop, usage))
}

/// A tool call's arguments from their streamed JSON. Broken JSON (usually cut off by the output
/// limit) leaves `{}` and marks the block `_cut`, so the harness reports it rather than running it.
fn set_tool_input(block: &mut Value, json: &str) {
    if json.trim().is_empty() {
        block["input"] = json!({});
        return;
    }
    match serde_json::from_str::<Value>(json) {
        Ok(v) if v.is_object() => block["input"] = v,
        _ => {
            block["input"] = json!({});
            block["_cut"] = json!(true);
        }
    }
}

/// Convert the Anthropic-form thread to Chat Completions messages.
fn to_openai(system: &str, messages: &[Value]) -> Vec<Value> {
    let mut out = vec![json!({"role": "system", "content": system})];
    for m in messages {
        let role = m["role"].as_str().unwrap_or("user");
        let blocks = m["content"].as_array().cloned().unwrap_or_default();
        if role == "assistant" {
            let text: Vec<&str> = blocks.iter().filter(|b| b["type"] == "text").filter_map(|b| b["text"].as_str()).collect();
            let calls: Vec<Value> = blocks
                .iter()
                .filter(|b| b["type"] == "tool_use")
                .map(|b| json!({"id": b["id"], "type": "function", "function": {"name": b["name"], "arguments": b["input"].to_string()}}))
                .collect();
            let mut msg = json!({"role": "assistant", "content": text.join("\n")});
            if !calls.is_empty() {
                msg["tool_calls"] = json!(calls);
            }
            out.push(msg);
        } else {
            // Tool messages carry text only: a datasheet follows them as a file in a user message.
            let mut files = Vec::new();
            for b in &blocks {
                match b["type"].as_str() {
                    Some("tool_result") => {
                        let text: Vec<String> = match &b["content"] {
                            Value::String(s) => vec![s.clone()],
                            Value::Array(a) => a.iter().filter_map(|c| c["text"].as_str().map(str::to_string)).collect(),
                            _ => vec![],
                        };
                        out.push(json!({"role": "tool", "tool_call_id": b["tool_use_id"], "content": text.join("\n")}));
                        for d in b["content"].as_array().into_iter().flatten().filter(|c| c["type"] == "document") {
                            let name = format!("{}.pdf", d["title"].as_str().unwrap_or("datasheet"));
                            let data = format!("data:application/pdf;base64,{}", d["source"]["data"].as_str().unwrap_or(""));
                            files.push(json!({"type": "file", "file": {"filename": name, "file_data": data}}));
                        }
                    }
                    Some("text") => out.push(json!({"role": "user", "content": b["text"]})),
                    // A picture or PDF given with the message itself (a drawing for the model generator).
                    Some("image") => {
                        let url = format!("data:{};base64,{}", b["source"]["media_type"].as_str().unwrap_or("image/png"), b["source"]["data"].as_str().unwrap_or(""));
                        out.push(json!({"role": "user", "content": [{"type": "image_url", "image_url": {"url": url}}]}));
                    }
                    Some("document") => {
                        let name = format!("{}.pdf", b["title"].as_str().unwrap_or("drawing"));
                        let data = format!("data:application/pdf;base64,{}", b["source"]["data"].as_str().unwrap_or(""));
                        out.push(json!({"role": "user", "content": [{"type": "file", "file": {"filename": name, "file_data": data}}]}));
                    }
                    _ => {}
                }
            }
            if !files.is_empty() {
                let mut parts = vec![json!({"type": "text", "text": "The datasheet you asked for:"})];
                parts.extend(files);
                out.push(json!({"role": "user", "content": parts}));
            }
        }
    }
    out
}

const OPENROUTER: &str = "https://openrouter.ai/api/v1";
/// Exa's list price per search (up to 10 results), the engine asked for: used when a reply counts its
/// searches without pricing them. (Same figure as `Usage.searchPrice` in Nurby.)
const SEARCH_PRICE: f64 = 0.007;
/// Intelligram's free test model: it calls no tools.
const ECHO_MODEL: &str = "aiproxy/echo";

/// The server a config's OpenRouter-form calls go to, ending in `/v1`: `chat/completions` (and AI
/// Proxy's `jobs`) hang off it.
pub(crate) fn api_base(cfg: &ModelConfig) -> String {
    let base = if cfg.base_url.trim().is_empty() { OPENROUTER } else { cfg.base_url.trim().trim_end_matches('/') };
    if base.ends_with("/v1") { base.to_string() } else { format!("{base}/v1") }
}

/// One Chat Completions reply as it streams in.
struct ChatReply {
    text: String,
    /// Tool calls arrive in pieces keyed by index: the id and name first, then the arguments.
    calls: std::collections::BTreeMap<u64, (String, String, String)>,
    usage: Value,
    served: String,
    finish: String,
    /// Pages a web search turned up (`url_citation` annotations), each once: `{"title", "url"}`.
    sources: Vec<Value>,
}

impl ChatReply {
    fn new(model: &str) -> Self {
        ChatReply { text: String::new(), calls: Default::default(), usage: Value::Null, served: model.to_string(), finish: String::new(), sources: Vec::new() }
    }

    fn push(&mut self, chunk: Value, on_thinking: &mut dyn FnMut(&str)) -> Result<()> {
        if let Some(msg) = chunk["error"]["message"].as_str() {
            return Err(CoreError::Model(msg.to_string()));
        }
        if chunk["usage"].is_object() {
            self.usage = chunk["usage"].clone();
        }
        if let Some(m) = chunk["model"].as_str() {
            self.served = m.to_string();
        }
        if let Some(f) = chunk["choices"][0]["finish_reason"].as_str() {
            self.finish = f.to_string();
        }
        let delta = &chunk["choices"][0]["delta"];
        if let Some(r) = delta["reasoning"].as_str().filter(|r| !r.is_empty()) {
            on_thinking(r);
        } else {
            // The same thinking in its detailed form, for a reply that has no plain `reasoning`:
            // a summary (OpenAI models) or the text itself. Encrypted pieces have neither.
            for d in delta["reasoning_details"].as_array().into_iter().flatten() {
                if let Some(r) = d["summary"].as_str().or(d["text"].as_str()).filter(|r| !r.is_empty()) {
                    on_thinking(r);
                }
            }
        }
        if let Some(c) = delta["content"].as_str() {
            self.text.push_str(c);
        }
        for a in delta["annotations"].as_array().into_iter().flatten() {
            let c = &a["url_citation"];
            if let Some(url) = c["url"].as_str().filter(|u| !self.sources.iter().any(|s| s["url"] == *u)) {
                self.sources.push(json!({"title": c["title"].as_str().unwrap_or(url), "url": url}));
            }
        }
        for piece in delta["tool_calls"].as_array().into_iter().flatten() {
            let i = piece["index"].as_u64().unwrap_or(self.calls.len() as u64);
            let call = self.calls.entry(i).or_default();
            if let Some(id) = piece["id"].as_str() {
                call.0 = id.to_string();
            }
            call.1.push_str(piece["function"]["name"].as_str().unwrap_or(""));
            call.2.push_str(piece["function"]["arguments"].as_str().unwrap_or(""));
        }
        Ok(())
    }
}

/// An OpenAI model on OpenRouter ("openai/gpt-6-astra", or an alias such as "~openai/gpt-astra-latest").
fn openai_model(model: &str) -> bool {
    model.trim_start_matches('~').starts_with("openai/")
}

/// `call`: send it as an Intelligram background request (or pick one up), see [`jobs`](crate::jobs).
fn openrouter_send(cfg: &ModelConfig, system: &str, tools: &[Value], messages: &[Value], on_thinking: &mut dyn FnMut(&str), cancel: &AtomicBool, call: Option<&mut jobs::Call>) -> Result<Reply> {
    let base = api_base(cfg);
    // OpenAI's own API: it refuses OpenRouter's extra fields and has no web search tool to offer.
    let plain = cfg.provider == "openai-api";
    if cfg.api_key.trim().is_empty() {
        let what = if plain { "add your OpenAI API key" } else if base == OPENROUTER { "add your OpenRouter API key" } else { "sign in to Traces AI" };
        return Err(CoreError::Model(format!("{what} in Settings")));
    }
    if cfg.model.trim().is_empty() {
        return Err(CoreError::Model("choose a model in Settings".into()));
    }
    let url = format!("{base}/chat/completions");
    let mut tools: Vec<Value> = tools
        .iter()
        .map(|t| json!({"type": "function", "function": {"name": t["name"], "description": t["description"], "parameters": t["input_schema"]}}))
        .collect();
    // (Not for the write-up of a long chat: see `compact`.)
    if !plain && cfg.model != ECHO_MODEL && system != COMPACT {
        // OpenRouter's server tool (Intelligram passes it on): the model decides when to search and
        // OpenRouter runs it. Exa, so each search has one known price.
        tools.push(json!({"type": "openrouter:web_search", "parameters": {"engine": "exa", "max_results": 5}}));
    }
    let mut body = json!({"model": cfg.model, "messages": to_openai(system, messages), "stream": true});
    if !tools.is_empty() {
        body["tools"] = json!(tools);
    }
    if plain {
        body["max_completion_tokens"] = json!(16000);
        body["stream_options"] = json!({"include_usage": true});
    } else {
        body["max_tokens"] = json!(16000);
        // Makes OpenRouter report what the call cost (in the last chunk).
        body["usage"] = json!({"include": true});
        if openai_model(&cfg.model) {
            // OpenAI's models keep their reasoning to themselves and send a summary of it only when asked.
            body["reasoning"] = json!({"summary": "auto"});
        }
    }
    let headers = vec![("authorization", format!("Bearer {}", cfg.api_key.trim())), ("x-title", "Traces".to_string())];
    let mut reply = ChatReply::new(&cfg.model);
    match call {
        None => post_stream(&url, &headers, &body, cancel, &mut |chunk| reply.push(chunk, on_thinking))?,
        Some(call) => {
            // A reply read again from its start (the connection dropped) is rebuilt from nothing; the
            // thinking already shown isn't shown twice (the replay is the same bytes).
            let (mut shown, mut seen) = (0usize, 0usize);
            jobs::send(&url, &headers, &body, cfg.api_key.trim(), call, &mut |ev| match ev {
                Sse::Restart => {
                    reply = ChatReply::new(&cfg.model);
                    seen = 0;
                    Ok(())
                }
                Sse::Chunk(chunk) => reply.push(chunk, &mut |piece| {
                    let n = piece.chars().count();
                    if seen + n > shown {
                        let fresh: String = piece.chars().skip(shown.saturating_sub(seen)).collect();
                        on_thinking(&fresh);
                        shown = seen + n;
                    }
                    seen += n;
                }),
            })?
        }
    }
    let ChatReply { text, calls, usage: u, served, finish, sources } = reply;
    let mut content = Vec::new();
    if !text.trim().is_empty() {
        content.push(json!({"type": "text", "text": text}));
    }
    for (i, (id, name, args)) in calls {
        let id = if id.is_empty() { format!("call_{}_{i}", now_secs()) } else { id };
        let mut block = json!({"type": "tool_use", "id": id, "name": name});
        set_tool_input(&mut block, &args);
        content.push(block);
    }
    if content.is_empty() && u.is_null() {
        return Err(CoreError::Model(format!("{} returned no answer", if plain { "OpenAI" } else { "OpenRouter" })));
    }
    let stop = if finish == "length" {
        "max_tokens"
    } else if content.iter().any(|b| b["type"] == "tool_use") {
        "tool_use"
    } else {
        "end_turn"
    };
    let prompt = u["prompt_tokens"].as_u64().unwrap_or(0);
    let read = u["prompt_tokens_details"]["cached_tokens"].as_u64().unwrap_or(0);
    let write = u["prompt_tokens_details"]["cache_write_tokens"].as_u64().unwrap_or(0);
    let mut usage = usage_event(if plain { "openai" } else { "openrouter" }, &served, prompt.saturating_sub(read + write),
                                u["completion_tokens"].as_u64().unwrap_or(0), read, write, u["cost"].as_f64());
    // Searches the model ran through the web search tool; `cost` already includes them.
    let searches = u["server_tool_use_details"]["web_search_requests"].as_u64().unwrap_or(0);
    if searches > 0 {
        let details = &u["cost_details"];
        let priced = details["server_tool_cost"].as_f64().or(details["web_search_cost"].as_f64());
        usage["searches"] = json!(searches);
        usage["search_cost"] = json!(priced.unwrap_or(searches as f64 * SEARCH_PRICE));
        usage["sources"] = json!(sources);
    }
    Ok((content, stop.to_string(), usage))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn openai_conversion() {
        let msgs = vec![
            json!({"role": "user", "content": [{"type": "text", "text": "hi"}]}),
            json!({"role": "assistant", "content": [{"type": "thinking", "thinking": ""}, {"type": "text", "text": "ok"}, {"type": "tool_use", "id": "t1", "name": "compile", "input": {}}]}),
            json!({"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": [{"type": "text", "text": "0 errors"}]}]}),
        ];
        let o = to_openai("sys", &msgs);
        assert_eq!(o.len(), 4);
        assert_eq!(o[2]["tool_calls"][0]["function"]["name"], "compile");
        assert_eq!(o[3]["role"], "tool");
    }

    /// Serves one canned SSE reply on a local port and returns its base URL.
    fn sse_server(events: &'static str) -> String {
        serve_once("200 OK", "text/event-stream", events).0
    }

    /// Answers one request with `status` and `body`; returns the base URL and the request as received.
    fn serve_once(status: &'static str, content_type: &'static str, body: &'static str) -> (String, std::sync::mpsc::Receiver<String>) {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let (mut sock, _) = listener.accept().unwrap();
            // Read the whole request (headers, then the body's content-length) before answering.
            let mut req = Vec::new();
            let mut buf = [0u8; 8192];
            loop {
                let n = sock.read(&mut buf).unwrap();
                req.extend_from_slice(&buf[..n]);
                let text = String::from_utf8_lossy(&req).to_string();
                if let Some(end) = text.find("\r\n\r\n") {
                    let len = text[..end].lines().find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap_or(0))).unwrap_or(0);
                    if req.len() >= end + 4 + len { break; }
                }
                if n == 0 { break; }
            }
            let _ = tx.send(String::from_utf8_lossy(&req).to_string());
            let head = format!("HTTP/1.1 {status}\r\ncontent-type: {content_type}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n", body.len());
            sock.write_all(head.as_bytes()).unwrap();
            sock.write_all(body.as_bytes()).unwrap();
        });
        (format!("http://{addr}"), rx)
    }

    /// `generate_model`: the generator's model gets the drawing, calls make_model, and the files land
    /// on the agent branch under the name that was asked for.
    #[test]
    fn generate_model_runs_the_generator() {
        use std::io::{Read, Write};
        let replies = [
            concat!(
                "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"m1\",\"function\":{\"name\":\"make_model\",\"arguments\":\"{\\\"name\\\":\\\"other\\\",\\\"shapes\\\":[{\\\"type\\\":\\\"box\\\",\\\"size\\\":[5,4,1.5]}]}\"}}]}}]}\n\n",
                "data: [DONE]\n\n"
            ),
            "data: {\"choices\":[{\"delta\":{\"content\":\"A 5 x 4 x 1.5 mm body.\"}}]}\n\ndata: [DONE]\n\n",
        ];
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            for body in replies {
                let (mut sock, _) = listener.accept().unwrap();
                let mut req = Vec::new();
                let mut buf = [0u8; 8192];
                loop {
                    let n = sock.read(&mut buf).unwrap();
                    req.extend_from_slice(&buf[..n]);
                    let text = String::from_utf8_lossy(&req).to_string();
                    if let Some(end) = text.find("\r\n\r\n") {
                        let len = text[..end].lines().find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap_or(0))).unwrap_or(0);
                        if req.len() >= end + 4 + len { break; }
                    }
                    if n == 0 { break; }
                }
                let _ = tx.send(String::from_utf8_lossy(&req).to_string());
                let head = format!("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: {}\r\nconnection: close\r\n\r\n", body.len());
                sock.write_all(head.as_bytes()).unwrap();
                sock.write_all(body.as_bytes()).unwrap();
            }
        });
        struct NoEngine;
        impl EngineHost for NoEngine {
            fn compile(&self, _f: String, _a: bool) -> String { "{}".into() }
            fn run_drc(&self, _c: String) -> String { "{}".into() }
            fn render_snapshot(&self, _v: String, _h: Vec<String>) -> Vec<u8> { vec![] }
            fn export_fab(&self, _f: Vec<String>) -> String { "{}".into() }
        }
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("index.tsx"), "export default () => <board width=\"10mm\" height=\"10mm\" />\n").unwrap();
        std::fs::write(dir.path().join("drawing.png"), [0x89, b'P', b'N', b'G', 1, 2, 3]).unwrap();
        let project = Project::open(dir.path().to_string_lossy().into_owned()).unwrap();
        let (cancel, in_flight) = (AtomicBool::new(false), Mutex::new(None));
        let modeler = Modeler { config: config("openrouter", base, "x/y"), cancel: &cancel, in_flight: &in_flight, title: String::new(), reference: (String::new(), String::new()) };
        let mut harness = BoardHarness { project: &project, host: &NoEngine, slug_hint: "model".into(), ask: false, modeler: Some(modeler), queue: None };
        assert!(harness.tool_defs().iter().any(|t| t["name"] == GENERATE_MODEL));
        let mut events = Vec::new();
        let out = harness.call("g1", GENERATE_MODEL, &json!({"name": "J1", "description": "A 5 x 4 mm part", "file": "drawing.png"}), &mut |ev, _| events.push(ev));
        assert!(!out.is_error, "{}", out.text);
        assert!(out.wrote);
        assert!(out.text.contains("models/J1.obj") && out.text.contains("A 5 x 4 x 1.5 mm body."), "{}", out.text);
        assert!(project.read_file("models/J1.obj".into(), true).unwrap().contains("f 1 "));
        assert!(project.read_file("models/J1.shapes.json".into(), true).unwrap().contains("\"box\""));
        assert!(project.read_file("models/other.obj".into(), true).is_err());
        // The generator's steps show under the call, and the model compiles nothing by itself.
        assert!(events.iter().all(|e| e["task"] == "g1"));
        assert!(!project.file_map_json(true).contains("models/J1.obj"));
        let first = rx.recv().unwrap();
        assert!(first.contains("data:image/png;base64,") && first.contains("make_model") && !first.contains("edit_file"));
    }

    fn config(provider: &str, base: String, model: &str) -> ModelConfig {
        ModelConfig { provider: provider.into(), base_url: base, model: model.into(), api_key: "k".into(), vision: true, effort: String::new(), background: false, compact_model: String::new(), context_window: 0 }
    }

    #[test]
    fn a_long_chat_is_summarized_before_the_next_call() {
        const SUMMARY: &str = concat!(
            "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-haiku-5-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}\n\n",
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"They want a USB port; J1 is placed.\"}}\n\n",
            "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":9}}\n\n",
            "data: {\"type\":\"message_stop\"}\n\n",
        );
        const DONE: &str = concat!(
            "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}\n\n",
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Done.\"}}\n\n",
            "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n",
            "data: {\"type\":\"message_stop\"}\n\n",
        );
        let (base, seen) = serve_each(vec![SUMMARY, DONE]);
        let mut th = new_thread();
        push_user(&mut th.messages, "add a usb port to the board".into());
        th.messages.push(json!({"role": "assistant", "content": [{"type": "text", "text": "I placed J1 on the left edge."}]}));
        push_user(&mut th.messages, "now add ESD".into());
        let in_flight: InFlight = Mutex::new(None);
        let bg = Background { dir: None, title: String::new(), reference: (String::new(), String::new()), in_flight: &in_flight };
        // A window this small is "nearly full" already.
        let cfg = ModelConfig { compact_model: "claude-haiku-5-5".into(), context_window: 8, ..config("anthropic", base, "claude-opus-5-5") };
        let mut events = Vec::new();
        let out = run_loop(&mut th, &cfg, "sys", &AtomicBool::new(false), &mut Asking, &bg, None, &mut |ev, _| events.push(ev.clone())).unwrap();
        assert_eq!(out.summary, "Done.");
        // The summary is written by the compaction model from the earlier messages, as text.
        let first = seen.recv().unwrap();
        assert!(first.contains("\"model\":\"claude-haiku-5-5\"") && first.contains("USER:\\nadd a usb port") && first.contains("ASSISTANT:\\nI placed J1"));
        assert!(!first.contains("now add ESD"));
        // The turn's own call gets the summary and the message it was answering.
        let second = seen.recv().unwrap();
        assert!(second.contains("\"model\":\"claude-opus-5-5\"") && second.contains("compacted to make room") && second.contains("J1 is placed") && second.contains("now add ESD"));
        assert!(!second.contains("I placed J1 on the left edge"));
        let roles: Vec<&str> = th.messages.iter().map(|m| m["role"].as_str().unwrap()).collect();
        assert_eq!(roles, ["user", "user", "assistant"]);
        assert!(events.iter().any(|e| e["type"] == "tool_end" && e["name"] == "compact" && e["ok"] == true));
        assert_eq!(events.iter().filter(|e| e["type"] == "usage").count(), 2);
    }

    /// A harness with one tool, which must not be reached by `ask_user`.
    struct Asking;
    impl Harness for Asking {
        fn tool_defs(&self) -> Vec<Value> {
            vec![]
        }
        fn call(&mut self, _id: &str, name: &str, _args: &Value, _emit: &mut dyn FnMut(Value, bool)) -> ToolOutput {
            ToolOutput::ok(format!("ran {name}"), "done")
        }
        fn asks_user(&self) -> bool {
            true
        }
    }

    #[test]
    fn a_question_ends_the_turn_and_the_next_message_answers_it() {
        let (base, seen) = serve_once("200 OK", "text/event-stream", concat!(
            "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}\n\n",
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"compile\",\"input\":{}}}\n\n",
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}\n\n",
            "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
            "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"q1\",\"name\":\"ask_user\",\"input\":{}}}\n\n",
            "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"question\\\":\\\"USB-C or micro?\\\",\\\"options\\\":[\\\"USB-C\\\",\\\"Micro\\\"]}\"}}\n\n",
            "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n",
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":9}}\n\n",
            "data: {\"type\":\"message_stop\"}\n\n",
        ));
        let mut th = new_thread();
        push_user(&mut th.messages, "add a usb port".into());
        let in_flight: InFlight = Mutex::new(None);
        let bg = Background { dir: None, title: String::new(), reference: (String::new(), String::new()), in_flight: &in_flight };
        let mut events = Vec::new();
        let out = run_loop(&mut th, &config("anthropic", base, "claude-opus-5-5"), "sys", &AtomicBool::new(false), &mut Asking, &bg, None, &mut |ev, _| events.push(ev.clone())).unwrap();
        // The model was offered the tool, and the loop stopped at the question.
        assert!(seen.recv().unwrap().contains("\"name\":\"ask_user\""));
        assert_eq!(out.calls, 2);
        let question = events.iter().find(|e| e["type"] == "question").unwrap();
        assert_eq!((question["text"].as_str(), question["options"].clone()), (Some("USB-C or micro?"), json!(["USB-C", "Micro"])));
        assert!(th.ui.iter().any(|e| e["type"] == "question"));
        assert_eq!(open_questions(&th.messages), vec!["q1".to_string()]);
        // The answer joins the other call's result, so every tool call of the reply has one.
        push_user(&mut th.messages, "USB-C".into());
        assert!(open_questions(&th.messages).is_empty());
        assert_eq!(th.messages.len(), 3);
        let results = th.messages[2]["content"].as_array().unwrap();
        assert_eq!(results.iter().map(|r| r["tool_use_id"].as_str().unwrap()).collect::<Vec<_>>(), ["t1", "q1"]);
        assert_eq!(results[1]["content"][0]["text"], "USB-C");
        // A title the app wrote names the chat in the list and in notifications.
        let dir = std::env::temp_dir().join(format!("traces-title-{}", std::process::id()));
        th.ui.push(json!({"type": "user", "text": "add a usb port"}));
        assert!(untitled(&th).is_none());   // not answered yet
        th.ui.push(json!({"type": "text", "text": "Added J1."}));
        assert_eq!(serde_json::from_str::<Value>(&untitled(&th).unwrap()).unwrap()["reply"], "Added J1.");
        let (id, current) = (th.id.clone(), Mutex::new(th));
        name_thread(&dir, &current, &id, "USB-C port\n");
        let mut th = current.into_inner().unwrap();
        assert!(untitled(&th).is_none());
        assert_eq!((threads_list(&dir)[0]["title"].as_str(), thread_title(&th).as_str()), (Some("USB-C port"), "USB-C port"));
        let _ = std::fs::remove_dir_all(&dir);
        // With nothing asked, a message is a message.
        push_user(&mut th.messages, "thanks".into());
        assert_eq!(th.messages[3]["content"][0]["type"], "text");
    }

    /// Answers one request per body, in order, and hands back what each request said.
    fn serve_each(bodies: Vec<&'static str>) -> (String, std::sync::mpsc::Receiver<String>) {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            for body in bodies {
                let (mut sock, _) = listener.accept().unwrap();
                let mut req = Vec::new();
                let mut buf = [0u8; 8192];
                loop {
                    let n = sock.read(&mut buf).unwrap();
                    req.extend_from_slice(&buf[..n]);
                    let text = String::from_utf8_lossy(&req).to_string();
                    if let Some(end) = text.find("\r\n\r\n") {
                        let len = text[..end].lines().find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap_or(0))).unwrap_or(0);
                        if req.len() >= end + 4 + len { break; }
                    }
                    if n == 0 { break; }
                }
                let _ = tx.send(String::from_utf8_lossy(&req).to_string());
                let head = format!("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: {}\r\nconnection: close\r\n\r\n", body.len());
                sock.write_all(head.as_bytes()).unwrap();
                sock.write_all(body.as_bytes()).unwrap();
            }
        });
        (format!("http://{addr}"), rx)
    }

    /// A harness whose user writes again while its tool runs, and once more as the turn would end.
    struct Chatty(Vec<Vec<String>>);
    impl Harness for Chatty {
        fn tool_defs(&self) -> Vec<Value> {
            vec![]
        }
        fn call(&mut self, _id: &str, name: &str, _args: &Value, _emit: &mut dyn FnMut(Value, bool)) -> ToolOutput {
            ToolOutput::ok(format!("ran {name}"), "done")
        }
        fn follow_ups(&mut self) -> Vec<String> {
            if self.0.is_empty() { vec![] } else { self.0.remove(0) }
        }
    }

    #[test]
    fn messages_sent_during_a_turn_reach_the_model_and_keep_it_going() {
        const TOOL: &str = concat!(
            "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}\n\n",
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"query_circuit\",\"input\":{}}}\n\n",
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}\n\n",
            "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":9}}\n\n",
            "data: {\"type\":\"message_stop\"}\n\n",
        );
        const TEXT: &str = concat!(
            "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}\n\n",
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Done.\"}}\n\n",
            "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n",
            "data: {\"type\":\"message_stop\"}\n\n",
        );
        let (base, seen) = serve_each(vec![TOOL, TEXT, TEXT]);
        let mut th = new_thread();
        push_user(&mut th.messages, "look at the board".into());
        let in_flight: InFlight = Mutex::new(None);
        let bg = Background { dir: None, title: String::new(), reference: (String::new(), String::new()), in_flight: &in_flight };
        // One message arrives while the tool runs, the next as the model finishes.
        let mut harness = Chatty(vec![vec!["make it blue".into()], vec!["and smaller".into()]]);
        let mut events = Vec::new();
        let out = run_loop(&mut th, &config("anthropic", base, "claude-opus-5-5"), "sys", &AtomicBool::new(false), &mut harness, &bg, None, &mut |ev, _| events.push(ev.clone())).unwrap();
        assert_eq!(out.summary, "Done.");
        let first = seen.recv().unwrap();
        assert!(!first.contains("make it blue"));
        // The second call carries the tool's result and the first follow-up; the third, the second one.
        let second = seen.recv().unwrap();
        assert!(second.contains("ran query_circuit") && second.contains("make it blue") && !second.contains("and smaller"));
        assert!(seen.recv().unwrap().contains("and smaller"));
        let said: Vec<&str> = th.ui.iter().filter(|e| e["type"] == "user").filter_map(|e| e["text"].as_str()).collect();
        assert_eq!(said, ["make it blue", "and smaller"]);
        assert_eq!(events.iter().filter(|e| e["type"] == "user").count(), 2);
    }

    #[test]
    fn anthropic_stream_rebuilds_blocks() {
        let base = sse_server(concat!(
            "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}\n\n",
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}\n\n",
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Check the \"}}\n\n",
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"board.\"}}\n\n",
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig\"}}\n\n",
            "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
            "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
            "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"Compiling.\"}}\n\n",
            "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n",
            "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"compile\",\"input\":{}}}\n\n",
            "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"full\\\": \"}}\n\n",
            "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"true}\"}}\n\n",
            "data: {\"type\":\"content_block_stop\",\"index\":2}\n\n",
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":42}}\n\n",
            "data: {\"type\":\"message_stop\"}\n\n",
        ));
        let mut thought = String::new();
        let (content, stop, usage) =
            anthropic_send(&config("anthropic", base, "claude-opus-5-5"), "sys", &[], &[], &mut |p| thought.push_str(p), &AtomicBool::new(false)).unwrap();
        assert_eq!(thought, "Check the board.");
        assert_eq!(stop, "tool_use");
        assert_eq!(content[0], json!({"type": "thinking", "thinking": "Check the board.", "signature": "sig"}));
        assert_eq!(content[1]["text"], "Compiling.");
        assert_eq!(content[2]["input"], json!({"full": true}));
        assert_eq!((usage["input"].as_u64(), usage["output"].as_u64()), (Some(10), Some(42)));
    }

    #[test]
    fn openai_models_are_asked_for_reasoning_summaries() {
        const SUMMARY: &str = concat!(
            "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.summary\",\"summary\":\"Sizing \"}]}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"reasoning\":\"the resistor.\",\"reasoning_details\":[{\"type\":\"reasoning.summary\",\"summary\":\"the resistor.\"}]}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"abc\"}]}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"150 ohms.\"}}]}\n\n",
            "data: [DONE]\n\n",
        );
        let (base, seen) = serve_once("200 OK", "text/event-stream", SUMMARY);
        let mut thought = String::new();
        openrouter_send(&config("openrouter", format!("{base}/api/v1"), "~openai/gpt-astra-latest"), "sys", &[], &[], &mut |p| thought.push_str(p), &AtomicBool::new(false), None).unwrap();
        assert!(seen.recv().unwrap().contains("\"reasoning\":{\"summary\":\"auto\"}"));
        // A piece that comes both ways is shown once; an encrypted piece is nothing to show.
        assert_eq!(thought, "Sizing the resistor.");

        let (base, seen) = serve_once("200 OK", "text/event-stream", SUMMARY);
        openrouter_send(&config("openrouter", format!("{base}/api/v1"), "anthropic/claude-x"), "sys", &[], &[], &mut |_| {}, &AtomicBool::new(false), None).unwrap();
        assert!(!seen.recv().unwrap().contains("\"reasoning\""));
    }

    #[test]
    fn stop_ends_a_silent_stream() {
        use std::io::{Read, Write};
        // A server that starts a stream and then says nothing, like a model thinking to itself.
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        std::thread::spawn(move || {
            let (mut sock, _) = listener.accept().unwrap();
            let _ = sock.read(&mut [0u8; 8192]);
            sock.write_all(b"HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n: waiting\n\n").unwrap();
            std::thread::sleep(Duration::from_secs(20));
        });
        let cancel = Arc::new(AtomicBool::new(false));
        let stop = cancel.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(300));
            stop.store(true, Ordering::SeqCst);
        });
        let started = std::time::Instant::now();
        let out = openrouter_send(&config("openrouter", format!("{base}/api/v1"), "x/y"), "sys", &[], &[], &mut |_| {}, &cancel, None);
        assert!(matches!(out, Err(CoreError::Model(m)) if m == "stopped"));
        assert!(started.elapsed() < Duration::from_secs(3), "{:?}", started.elapsed());
    }

    #[test]
    fn openrouter_stream_joins_tool_calls() {
        let base = sse_server(concat!(
            ": OPENROUTER PROCESSING\n\n",
            "data: {\"model\":\"x/y\",\"choices\":[{\"delta\":{\"reasoning\":\"Hmm.\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"On it.\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"run_drc\",\"arguments\":\"\"}}]}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{}\"}}]}}]}\n\n",
            "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":3,\"cost\":0.01}}\n\n",
            "data: [DONE]\n\n",
        ));
        let mut thought = String::new();
        let (content, stop, usage) =
            openrouter_send(&config("openrouter", base, "x/y"), "sys", &[], &[], &mut |p| thought.push_str(p), &AtomicBool::new(false), None).unwrap();
        assert_eq!(thought, "Hmm.");
        assert_eq!(stop, "tool_use");
        assert_eq!(content[0]["text"], "On it.");
        assert_eq!(content[1], json!({"type": "tool_use", "id": "c1", "name": "run_drc", "input": {}}));
        assert_eq!(usage["cost"].as_f64(), Some(0.01));
    }

    /// A reply that searched the web: the searches, their cost and the pages come with its usage.
    #[test]
    fn openrouter_reports_web_searches() {
        let base = sse_server(concat!(
            "data: {\"choices\":[{\"delta\":{\"content\":\"Found it.\",\"annotations\":[{\"type\":\"url_citation\",\"url_citation\":{\"url\":\"https://a.example/x\",\"title\":\"A\"}}]}}]}\n\n",
            "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":3,\"cost\":0.02,\"server_tool_use_details\":{\"web_search_requests\":2}}}\n\n",
            "data: [DONE]\n\n",
        ));
        let (_, _, usage) = openrouter_send(&config("openrouter", base, "x/y"), "sys", &[], &[], &mut |_| {}, &AtomicBool::new(false), None).unwrap();
        assert_eq!((usage["searches"].as_u64(), usage["search_cost"].as_f64(), usage["cost"].as_f64()), (Some(2), Some(0.014), Some(0.02)));
        assert_eq!(usage["sources"], json!([{"title": "A", "url": "https://a.example/x"}]));
    }

    /// OpenAI's own API gets its own request: no OpenRouter fields, no web search tool; OpenRouter gets the tool.
    #[test]
    fn openai_request_is_plain() {
        const REPLY: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\ndata: [DONE]\n\n";
        let (base, seen) = serve_once("200 OK", "text/event-stream", REPLY);
        let (_, _, usage) = openrouter_send(&config("openai-api", format!("{base}/v1"), "gpt-x"), "sys", &[], &[], &mut |_| {}, &AtomicBool::new(false), None).unwrap();
        let req = seen.recv().unwrap();
        assert!(req.contains("\"stream_options\"") && req.contains("\"max_completion_tokens\""), "{req}");
        assert!(!req.contains("web_search") && !req.contains("\"usage\""), "{req}");
        assert_eq!((usage["provider"].as_str(), usage["cost"].as_f64()), (Some("openai"), None));

        let (base, seen) = serve_once("200 OK", "text/event-stream", REPLY);
        openrouter_send(&config("openrouter", format!("{base}/api/v1"), "x/y"), "sys", &[], &[], &mut |_| {}, &AtomicBool::new(false), None).unwrap();
        assert!(seen.recv().unwrap().contains("openrouter:web_search"));
    }

    /// Intelligram is the OpenRouter provider on another base URL: requests go to `{base}/chat/completions`
    /// there, with the proxy key as the bearer token.
    #[test]
    fn openrouter_uses_configured_base_url() {
        let (host, req) = serve_once("200 OK", "text/event-stream", concat!(
            "data: {\"model\":\"aiproxy/echo\",\"choices\":[{\"delta\":{\"content\":\"hello\"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1,\"cost\":0.001}}\n\n",
            "data: [DONE]\n\n",
        ));
        let mut cfg = config("openrouter", format!("{host}/api/v1/"), "aiproxy/echo");
        cfg.api_key = "sk-aip-test".into();
        let (content, stop, usage) = openrouter_send(&cfg, "sys", &[], &[], &mut |_| {}, &AtomicBool::new(false), None).unwrap();
        let req = req.recv().unwrap();
        assert!(req.starts_with("POST /api/v1/chat/completions HTTP/1.1"), "{req}");
        assert!(req.to_ascii_lowercase().contains("authorization: bearer sk-aip-test"));
        assert_eq!((content[0]["text"].as_str(), stop.as_str()), (Some("hello"), "end_turn"));
        assert_eq!((usage["model"].as_str(), usage["cost"].as_f64()), (Some("aiproxy/echo"), Some(0.001)));
        // No key: the message says where to get one.
        cfg.api_key.clear();
        let e = openrouter_send(&cfg, "sys", &[], &[], &mut |_| {}, &AtomicBool::new(false), None).unwrap_err();
        assert!(e.to_string().contains("sign in to Traces AI"));
    }

    /// 402 and 429 `daily_limit` come back at once with their status and code (no retries).
    #[test]
    fn http_errors_keep_status_and_code() {
        for (status, body, want) in [
            ("402 Payment Required", r#"{"error":{"message":"Add a card","code":"payment_required"}}"#, (402, "payment_required", "Add a card")),
            ("429 Too Many Requests", r#"{"error":{"message":"Daily limit reached","code":"daily_limit"}}"#, (429, "daily_limit", "Daily limit reached")),
            ("401 Unauthorized", r#"{"error":{"message":"Invalid key","code":401}}"#, (401, "401", "Invalid key")),
        ] {
            let (base, _req) = serve_once(status, "application/json", body);
            let started = std::time::Instant::now();
            match openrouter_send(&config("openrouter", format!("{base}/api/v1"), "x/y"), "sys", &[], &[], &mut |_| {}, &AtomicBool::new(false), None) {
                Err(CoreError::Http { status, code, message }) => assert_eq!((status, code.as_str(), message.as_str()), want),
                other => panic!("expected an HTTP error, got {other:?}"),
            }
            assert!(started.elapsed() < Duration::from_secs(1), "retried {status}");
        }
    }
}
