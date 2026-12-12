//! The agent: a tool-calling loop over the tool registry, with Claude (Anthropic API) and OpenRouter
//! providers. The harness makes the model verify its work: compile after edits, DRC after placement
//! or routing changes, at most 40 tool calls per turn.
//!
//! The thread is kept in Anthropic Messages form (content blocks, including thinking blocks, passed
//! back unchanged) and converted to Chat Completions for OpenRouter. Threads are saved per project in
//! `.traceworks/threads/` and committed with the board.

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

#[derive(Debug, Clone, uniffi::Record)]
pub struct ModelConfig {
    /// "anthropic" | "openrouter" (any tool-calling model on OpenRouter; "openai" is read as "openrouter")
    pub provider: String,
    /// e.g. https://api.anthropic.com or https://openrouter.ai/api/v1; for "openrouter" any
    /// OpenRouter-compatible server, such as AI Proxy's `{host}/api/v1` (empty: openrouter.ai).
    pub base_url: String,
    pub model: String,
    pub api_key: String,
    /// Send rendered snapshots to the model (vision-capable models only).
    pub vision: bool,
    /// Anthropic effort: "low" | "medium" | "high" | "xhigh" | "max"
    pub effort: String,
}

/// Receives turn progress as JSON events:
/// `{"type":"text","text"}`, `{"type":"thinking_delta","text"}` (live only, as the model's thinking streams in),
/// `{"type":"thinking","text"}` (the whole of one model call's thinking, after it),
/// `{"type":"tool_start","id","name","args","input"}` (`input`: the full arguments, pretty JSON),
/// `{"type":"tool_end","id","name","chip","ok","result","image"?}` (`result`: the tool's text, cut to 4000
/// characters; `image`: a snapshot as base64 PNG, live only), `{"type":"error","message"}`,
/// `{"type":"usage","provider","model","input","output","cache_read","cache_write","cost"?}` (one per model
/// call, before that call's text and tool events; `cost` only when the server reports it),
/// `{"type":"done","summary","stopped"}`.
#[uniffi::export(with_foreign)]
pub trait AgentListener: Send + Sync {
    fn on_event(&self, event_json: String);
}

struct Thread {
    id: String,
    messages: Vec<Value>,
    /// What the panel shows: user messages, text, tool chips. Replayed when the panel opens.
    ui: Vec<Value>,
}

#[derive(uniffi::Object)]
pub struct Agent {
    project: Arc<Project>,
    config: Mutex<ModelConfig>,
    thread: Mutex<Thread>,
    cancel: AtomicBool,
}

fn now_secs() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn threads_dir(project: &Project) -> std::path::PathBuf {
    std::path::Path::new(&project.root_path()).join(".traceworks/threads")
}

/// The saved threads, most recently changed last: (path, modified seconds).
fn thread_files(project: &Project) -> Vec<(std::path::PathBuf, u64)> {
    let Ok(rd) = std::fs::read_dir(threads_dir(project)) else { return vec![] };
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

fn load_thread(path: &std::path::Path) -> Option<Thread> {
    let v: Value = serde_json::from_str(&std::fs::read_to_string(path).ok()?).ok()?;
    Some(Thread {
        id: v["id"].as_str()?.to_string(),
        messages: v["messages"].as_array().cloned().unwrap_or_default(),
        ui: v["ui"].as_array().cloned().unwrap_or_default(),
    })
}

fn load_latest_thread(project: &Project) -> Option<Thread> {
    load_thread(&thread_files(project).pop()?.0)
}

fn new_thread() -> Thread {
    Thread { id: format!("{}", now_secs()), messages: vec![], ui: vec![] }
}

fn system_prompt() -> String {
    format!("{SYSTEM}\n\n# tscircuit reference\n\n{REFERENCE}")
}

#[uniffi::export]
impl Agent {
    #[uniffi::constructor]
    pub fn new(project: Arc<Project>, config: ModelConfig) -> Arc<Self> {
        let thread = load_latest_thread(&project).unwrap_or_else(new_thread);
        Arc::new(Agent { project, config: Mutex::new(config), thread: Mutex::new(thread), cancel: AtomicBool::new(false) })
    }

    pub fn set_config(&self, config: ModelConfig) {
        *self.config.lock().unwrap() = config;
    }

    /// The panel's history for this thread, as a JSON array of events.
    pub fn ui_events_json(&self) -> String {
        serde_json::to_string(&self.thread.lock().unwrap().ui).unwrap_or_else(|_| "[]".into())
    }

    pub fn start_new_thread(&self) {
        *self.thread.lock().unwrap() = new_thread();
    }

    /// The saved threads, newest first, as JSON: `[{"id", "title", "updated", "cost"?}]` (`updated`:
    /// seconds since 1970; `title`: the first message; `cost`: the sum of the costs the server reported).
    pub fn threads_json(&self) -> String {
        let list: Vec<Value> = thread_files(&self.project)
            .into_iter()
            .rev()
            .filter_map(|(path, updated)| {
                let th = load_thread(&path)?;
                let first = th.ui.iter().find(|e| e["type"] == "user")?["text"].as_str()?.trim().to_string();
                let costs: Vec<f64> = th.ui.iter().filter(|e| e["type"] == "usage").filter_map(|e| e["cost"].as_f64()).collect();
                let mut v = json!({"id": th.id, "title": cut_line(&first, 80), "updated": updated});
                if !costs.is_empty() {
                    v["cost"] = json!(costs.iter().sum::<f64>());
                }
                Some(v)
            })
            .collect();
        serde_json::to_string(&list).unwrap_or_else(|_| "[]".into())
    }

    /// Make a saved thread the current one (later turns continue it). Returns its panel history, or
    /// nothing when there is no such thread.
    pub fn open_thread(&self, id: String) -> Option<String> {
        let path = threads_dir(&self.project).join(format!("{id}.json"));
        let th = load_thread(&path)?;
        let ui = serde_json::to_string(&th.ui).unwrap_or_else(|_| "[]".into());
        *self.thread.lock().unwrap() = th;
        Some(ui)
    }

    pub fn cancel(&self) {
        self.cancel.store(true, Ordering::SeqCst);
    }

    /// Run one user turn to completion (blocking; call from a background thread). `context` is the
    /// app state the model should see: open file, selection, DRC summary, last compile errors.
    pub fn run_turn(&self, message: String, context: String, host: Arc<dyn EngineHost>, listener: Arc<dyn AgentListener>) -> Result<String> {
        self.cancel.store(false, Ordering::SeqCst);
        let config = self.config.lock().unwrap().clone();
        let emit = |ev: Value, ui: &mut Vec<Value>| {
            listener.on_event(ev.to_string());
            if ev["type"] != "done" {
                ui.push(ev);
            }
        };
        let mut th = self.thread.lock().unwrap();
        let th = &mut *th;
        let user_ev = json!({"type": "user", "text": message});
        th.ui.push(user_ev);
        let text = if context.trim().is_empty() { message.clone() } else { format!("<app_context>\n{context}\n</app_context>\n\n{message}") };
        th.messages.push(json!({"role": "user", "content": [{"type": "text", "text": text}]}));

        let tool_defs: Vec<Value> = tools::registry()
            .into_iter()
            .map(|t| json!({"name": t.name, "description": t.description, "input_schema": t.schema}))
            .collect();
        let system = system_prompt();
        let (mut calls, mut need_compile, mut need_drc, mut reminders) = (0usize, false, false, 0);
        let mut summary = String::new();
        let mut stopped = false;

        loop {
            if self.cancel.load(Ordering::SeqCst) {
                stopped = true;
                break;
            }
            let mut thought = String::new();
            let mut on_thinking = |piece: &str| {
                thought.push_str(piece);
                listener.on_event(json!({"type": "thinking_delta", "text": piece}).to_string());
            };
            let reply = match config.provider.as_str() {
                "openrouter" | "openai" => openrouter_send(&config, &system, &tool_defs, &th.messages, &mut on_thinking),
                _ => anthropic_send(&config, &system, &tool_defs, &th.messages, &mut on_thinking),
            };
            let thought = thought.trim();
            if !thought.is_empty() {
                emit(json!({"type": "thinking", "text": thought}), &mut th.ui);
            }
            let (content, stop_reason, usage) = match reply {
                Ok(r) => r,
                Err(e) => {
                    let mut ev = json!({"type": "error", "message": e.to_string()});
                    // HTTP errors carry the status, code and the server's own message, so the panel can
                    // act on AI Proxy's 401 (signed out), 402 (payment) and 429 (daily limit).
                    if let CoreError::Http { status, code, message } = &e {
                        ev["status"] = json!(status);
                        ev["code"] = json!(code);
                        ev["detail"] = json!(message);
                    }
                    emit(ev, &mut th.ui);
                    drop_documents(&mut th.messages);
                    self.save(th);
                    return Err(e);
                }
            };
            emit(usage, &mut th.ui);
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
            let mut turn_text = String::new();
            for b in &content {
                if b["type"] == "text" {
                    let t = b["text"].as_str().unwrap_or("").trim();
                    if !t.is_empty() {
                        turn_text.push_str(t);
                        emit(json!({"type": "text", "text": t}), &mut th.ui);
                    }
                }
            }
            let uses: Vec<&Value> = content.iter().filter(|b| b["type"] == "tool_use").collect();
            if uses.is_empty() {
                if stop_reason == "refusal" {
                    emit(json!({"type": "error", "message": "The model declined this request."}), &mut th.ui);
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
            let slug_hint = message.clone();
            for u in uses {
                let id = u["id"].as_str().unwrap_or("").to_string();
                let name = u["name"].as_str().unwrap_or("").to_string();
                let args = u["input"].clone();
                if calls >= MAX_TOOL_CALLS || self.cancel.load(Ordering::SeqCst) {
                    results.push(json!({"type": "tool_result", "tool_use_id": id, "is_error": true, "content": "not run: tool-call limit for this turn reached"}));
                    continue;
                }
                calls += 1;
                if cut_calls.contains(&id) {
                    let why = if stop_reason == "max_tokens" { " because the reply reached its output limit" } else { "" };
                    let msg = format!("Not run: this {name} call's arguments were cut off{why} or were not valid JSON, so nothing was written. \
                                       Send less per call: write a long file as a short create_file, then add the rest with edit_file.");
                    emit(json!({"type": "tool_start", "id": id, "name": name, "args": "", "input": ""}), &mut th.ui);
                    emit(json!({"type": "tool_end", "id": id, "name": name, "chip": "cut off", "ok": false, "result": msg}), &mut th.ui);
                    results.push(json!({"type": "tool_result", "tool_use_id": id, "is_error": true, "content": msg}));
                    continue;
                }
                let input = cut(&serde_json::to_string_pretty(&args).unwrap_or_default(), 4000);
                emit(json!({"type": "tool_start", "id": id, "name": name, "args": brief_args(&name, &args), "input": input}), &mut th.ui);
                let out: ToolOutput = tools::call(&self.project, host.as_ref(), &name, &args, &slug_hint);
                if !out.is_error {
                    if out.wrote {
                        need_compile = true;
                    }
                    if out.placement || name == "autoroute" {
                        need_drc = true;
                    }
                    if name == "compile" || name == "autoroute" {
                        need_compile = false;
                    }
                    if name == "run_drc" {
                        need_drc = false;
                    }
                }
                let end = json!({"type": "tool_end", "id": id, "name": name, "chip": out.chip, "ok": !out.is_error, "result": cut(&out.text, 4000)});
                // The picture goes to the panel now but isn't kept in the saved thread (it is committed with the board).
                let mut live = end.clone();
                if let Some(png) = &out.image_png {
                    live["image"] = json!(base64::engine::general_purpose::STANDARD.encode(png));
                }
                listener.on_event(live.to_string());
                th.ui.push(end);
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
            th.messages.push(json!({"role": "user", "content": results}));
            if calls >= MAX_TOOL_CALLS {
                let msg = format!("I've used the {MAX_TOOL_CALLS} tool calls allowed in one turn. Reply \"continue\" to let me keep going, or review the diff so far.");
                emit(json!({"type": "text", "text": msg}), &mut th.ui);
                summary = msg;
                break;
            }
        }
        if stopped {
            emit(json!({"type": "text", "text": "Stopped."}), &mut th.ui);
        }
        listener.on_event(json!({"type": "done", "summary": summary, "stopped": stopped}).to_string());
        drop_documents(&mut th.messages);
        self.save(th);
        Ok(summary)
    }
}

impl Agent {
    fn save(&self, th: &Thread) {
        let dir = threads_dir(&self.project);
        let _ = std::fs::create_dir_all(&dir);
        let v = json!({"id": th.id, "messages": th.messages, "ui": th.ui});
        let _ = std::fs::write(dir.join(format!("{}.json", th.id)), serde_json::to_string(&v).unwrap_or_default());
    }
}

/// Datasheets are read within the turn that fetched them; afterwards each becomes a note, so later
/// turns (and the saved thread) don't carry the PDF.
fn drop_documents(messages: &mut [Value]) {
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
fn cut_line(text: &str, max: usize) -> String {
    let line = text.lines().next().unwrap_or("").trim();
    if line.chars().count() <= max && !text.trim().contains('\n') {
        return line.to_string();
    }
    format!("{}…", line.chars().take(max).collect::<String>().trim_end())
}

/// At most `max` characters of `text`, with a note of how much was left out.
fn cut(text: &str, max: usize) -> String {
    let n = text.chars().count();
    if n <= max {
        return text.to_string();
    }
    format!("{}\n…({} more characters)", text.chars().take(max).collect::<String>(), n - max)
}

/// Short argument text for the chip ("usb.tsx", "U3", "\"usb esd sot23-6\"").
fn brief_args(name: &str, args: &Value) -> String {
    let pick = |k: &str| args[k].as_str().map(str::to_string);
    match name {
        "read_file" | "edit_file" | "create_file" | "delete_file" => pick("path").unwrap_or_default(),
        "read_datasheet" => pick("lcsc").or_else(|| pick("url")).unwrap_or_default(),
        "search_parts" | "search_registry" => pick("query").map(|q| format!("\"{q}\"")).unwrap_or_default(),
        "query_circuit" => pick("selector").unwrap_or_default(),
        "set_placement" => pick("component").unwrap_or_default(),
        "render_snapshot" => pick("view").unwrap_or_default(),
        "autoroute" => args["nets"].as_array().map(|a| a.iter().filter_map(|v| v.as_str()).collect::<Vec<_>>().join(" ")).unwrap_or_default(),
        _ => String::new(),
    }
}

fn http() -> ureq::Agent {
    ureq::AgentBuilder::new().timeout_connect(Duration::from_secs(15)).timeout(Duration::from_secs(600)).user_agent("traceworks/0.1").build()
}

/// POST JSON and read the server-sent events back, handing each `data:` line's JSON to `on_event`.
/// Retries on 429 / 5xx / 529 / transport errors until the stream starts; a stream that breaks partway is an error.
fn post_stream(url: &str, headers: &[(&str, String)], body: &Value, on_event: &mut dyn FnMut(Value) -> Result<()>) -> Result<()> {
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
                    let Some(data) = line.strip_prefix("data:") else { continue };
                    let data = data.trim();
                    if data == "[DONE]" {
                        break;
                    }
                    if let Ok(v) = serde_json::from_str::<Value>(data) {
                        on_event(v)?;
                    }
                }
                return Ok(());
            }
            Err(ureq::Error::Status(code, r)) => {
                let text = r.into_string().unwrap_or_default();
                let err = serde_json::from_str::<Value>(&text).ok().map(|v| v["error"].clone()).unwrap_or(Value::Null);
                let kind = match &err["code"] {
                    Value::String(s) => s.clone(),
                    Value::Null => String::new(),
                    other => other.to_string(),
                };
                // A daily spending limit (AI Proxy) won't lift in a few seconds; rate limits and 5xx might.
                let retry = (code == 429 && kind != "daily_limit") || code >= 500;
                if !retry || attempt == 3 {
                    let message = err["message"].as_str().map(str::to_string).unwrap_or(text);
                    return Err(CoreError::Http { status: code, code: kind, message });
                }
            }
            Err(e) => {
                if attempt == 3 {
                    return Err(CoreError::Network(e.to_string()));
                }
            }
        }
        std::thread::sleep(delay);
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

fn anthropic_send(cfg: &ModelConfig, system: &str, tools: &[Value], messages: &[Value], on_thinking: &mut dyn FnMut(&str)) -> Result<Reply> {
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
    post_stream(&format!("{base}/v1/messages"), &headers, &body, &mut |ev| {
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

fn openrouter_send(cfg: &ModelConfig, system: &str, tools: &[Value], messages: &[Value], on_thinking: &mut dyn FnMut(&str)) -> Result<Reply> {
    let base = if cfg.base_url.trim().is_empty() { OPENROUTER } else { cfg.base_url.trim().trim_end_matches('/') };
    if cfg.api_key.trim().is_empty() {
        let what = if base == OPENROUTER { "add your OpenRouter API key" } else { "sign in to AI Proxy" };
        return Err(CoreError::Model(format!("{what} in Settings")));
    }
    if cfg.model.trim().is_empty() {
        return Err(CoreError::Model("choose a model in Settings".into()));
    }
    let url = if base.ends_with("/v1") { format!("{base}/chat/completions") } else { format!("{base}/v1/chat/completions") };
    let tools: Vec<Value> = tools
        .iter()
        .map(|t| json!({"type": "function", "function": {"name": t["name"], "description": t["description"], "parameters": t["input_schema"]}}))
        .collect();
    let mut body = json!({"model": cfg.model, "messages": to_openai(system, messages), "tools": tools, "max_tokens": 16000, "stream": true});
    // Makes OpenRouter report what the call cost (in the last chunk).
    body["usage"] = json!({"include": true});
    let headers = vec![("authorization", format!("Bearer {}", cfg.api_key.trim())), ("x-title", "Traces".to_string())];
    let mut text = String::new();
    // Tool calls arrive in pieces keyed by index: the id and name first, then the arguments.
    let mut calls: std::collections::BTreeMap<u64, (String, String, String)> = Default::default();
    let mut u = Value::Null;
    let mut served = cfg.model.clone();
    let mut finish = String::new();
    post_stream(&url, &headers, &body, &mut |chunk| {
        if let Some(msg) = chunk["error"]["message"].as_str() {
            return Err(CoreError::Model(msg.to_string()));
        }
        if chunk["usage"].is_object() {
            u = chunk["usage"].clone();
        }
        if let Some(m) = chunk["model"].as_str() {
            served = m.to_string();
        }
        if let Some(f) = chunk["choices"][0]["finish_reason"].as_str() {
            finish = f.to_string();
        }
        let delta = &chunk["choices"][0]["delta"];
        if let Some(r) = delta["reasoning"].as_str().filter(|r| !r.is_empty()) {
            on_thinking(r);
        }
        if let Some(c) = delta["content"].as_str() {
            text.push_str(c);
        }
        for piece in delta["tool_calls"].as_array().into_iter().flatten() {
            let i = piece["index"].as_u64().unwrap_or(calls.len() as u64);
            let call = calls.entry(i).or_default();
            if let Some(id) = piece["id"].as_str() {
                call.0 = id.to_string();
            }
            call.1.push_str(piece["function"]["name"].as_str().unwrap_or(""));
            call.2.push_str(piece["function"]["arguments"].as_str().unwrap_or(""));
        }
        Ok(())
    })?;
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
        return Err(CoreError::Model("OpenRouter returned no answer".into()));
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
    let usage = usage_event("openrouter", &served, prompt.saturating_sub(read + write),
                            u["completion_tokens"].as_u64().unwrap_or(0), read, write, u["cost"].as_f64());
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

    fn config(provider: &str, base: String, model: &str) -> ModelConfig {
        ModelConfig { provider: provider.into(), base_url: base, model: model.into(), api_key: "k".into(), vision: true, effort: String::new() }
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
            anthropic_send(&config("anthropic", base, "claude-opus-5-5"), "sys", &[], &[], &mut |p| thought.push_str(p)).unwrap();
        assert_eq!(thought, "Check the board.");
        assert_eq!(stop, "tool_use");
        assert_eq!(content[0], json!({"type": "thinking", "thinking": "Check the board.", "signature": "sig"}));
        assert_eq!(content[1]["text"], "Compiling.");
        assert_eq!(content[2]["input"], json!({"full": true}));
        assert_eq!((usage["input"].as_u64(), usage["output"].as_u64()), (Some(10), Some(42)));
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
            openrouter_send(&config("openrouter", base, "x/y"), "sys", &[], &[], &mut |p| thought.push_str(p)).unwrap();
        assert_eq!(thought, "Hmm.");
        assert_eq!(stop, "tool_use");
        assert_eq!(content[0]["text"], "On it.");
        assert_eq!(content[1], json!({"type": "tool_use", "id": "c1", "name": "run_drc", "input": {}}));
        assert_eq!(usage["cost"].as_f64(), Some(0.01));
    }

    /// AI Proxy is the OpenRouter provider on another base URL: requests go to `{base}/chat/completions`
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
        let (content, stop, usage) = openrouter_send(&cfg, "sys", &[], &[], &mut |_| {}).unwrap();
        let req = req.recv().unwrap();
        assert!(req.starts_with("POST /api/v1/chat/completions HTTP/1.1"), "{req}");
        assert!(req.to_ascii_lowercase().contains("authorization: bearer sk-aip-test"));
        assert_eq!((content[0]["text"].as_str(), stop.as_str()), (Some("hello"), "end_turn"));
        assert_eq!((usage["model"].as_str(), usage["cost"].as_f64()), (Some("aiproxy/echo"), Some(0.001)));
        // No key: the message says where to get one.
        cfg.api_key.clear();
        let e = openrouter_send(&cfg, "sys", &[], &[], &mut |_| {}).unwrap_err();
        assert!(e.to_string().contains("sign in to AI Proxy"));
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
            match openrouter_send(&config("openrouter", format!("{base}/api/v1"), "x/y"), "sys", &[], &[], &mut |_| {}) {
                Err(CoreError::Http { status, code, message }) => assert_eq!((status, code.as_str(), message.as_str()), want),
                other => panic!("expected an HTTP error, got {other:?}"),
            }
            assert!(started.elapsed() < Duration::from_secs(1), "retried {status}");
        }
    }
}
