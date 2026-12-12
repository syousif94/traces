//! Tool calls for the Mac app's local HTTP agent API (`AgentAPI.swift`): the same tool registry as
//! the built-in agent, scoped to the open project, with the same branch-and-review rules (writes
//! land on the agent branch).

use crate::project::Project;
use crate::{EngineHost, tools};
use base64::Engine as _;
use serde_json::{Value, json};
use std::sync::Arc;

/// Run one tool with JSON arguments. Returns `{text, is_error, chip, image_png?, document_pdf?}`
/// as JSON (images and PDFs base64).
#[uniffi::export]
pub fn call_tool(project: Arc<Project>, host: Arc<dyn EngineHost>, name: String, args_json: String) -> String {
    let args: Value = if args_json.trim().is_empty() {
        json!({})
    } else {
        match serde_json::from_str(&args_json) {
            Ok(Value::Null) => json!({}),
            Ok(v) => v,
            Err(e) => return json!({"text": format!("arguments are not JSON: {e}"), "is_error": true, "chip": "error"}).to_string(),
        }
    };
    let out = tools::call(&project, host.as_ref(), &name, &args, &format!("api {name}"));
    let b64 = base64::engine::general_purpose::STANDARD;
    let mut v = json!({"text": out.text, "is_error": out.is_error, "chip": out.chip});
    if let Some(png) = out.image_png {
        v["image_png"] = json!(b64.encode(png));
    }
    if let Some((pdf, title)) = out.document_pdf {
        v["document_pdf"] = json!({"title": title, "data": b64.encode(pdf)});
    }
    v.to_string()
}
