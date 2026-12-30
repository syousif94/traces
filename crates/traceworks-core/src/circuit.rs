//! Circuit JSON helpers for the tools: component lookup, selectors, summaries.

use serde_json::{Value, json};

pub fn elements(cj: &Value) -> &[Value] {
    cj.as_array().map(|a| a.as_slice()).unwrap_or(&[])
}

fn ty(e: &Value) -> &str {
    e["type"].as_str().unwrap_or("")
}

pub fn find_by<'a>(cj: &'a Value, t: &str, key: &str, val: &str) -> Option<&'a Value> {
    elements(cj).iter().find(|e| ty(e) == t && e[key].as_str() == Some(val))
}

pub struct ComponentPos {
    pub x: f64,
    pub y: f64,
    pub rotation: f64,
    pub layer: String,
    /// Centre of the component's pcb_group (what manual edits are relative to), or the origin.
    pub group_x: f64,
    pub group_y: f64,
}

/// A part named as the app names one of several with the same name: `board.part` (`s1.R1`), the
/// board being a `pcb_board`'s `board_name`. None when a part has that whole name itself, or no
/// board is called that.
pub fn board_qualified<'a>(cj: &Value, name: &'a str) -> Option<(&'a str, &'a str)> {
    if find_by(cj, "source_component", "name", name).is_some() {
        return None;
    }
    name.match_indices('.').map(|(i, _)| (&name[..i], &name[i + 1..])).find(|(b, n)| !n.is_empty() && find_by(cj, "pcb_board", "board_name", b).is_some())
}

/// The placed part with this name; `board.part` picks the one on that board.
fn pcb_component<'a>(cj: &'a Value, name: &str) -> Option<&'a Value> {
    if let Some((board, part)) = board_qualified(cj, name) {
        let bid = find_by(cj, "pcb_board", "board_name", board)?["pcb_board_id"].as_str()?;
        return elements(cj).iter().find(|e| {
            ty(e) == "pcb_component"
                && e["pcb_board_id"].as_str() == Some(bid)
                && e["source_component_id"].as_str().and_then(|sid| find_by(cj, "source_component", "source_component_id", sid)).is_some_and(|s| s["name"].as_str() == Some(part))
        });
    }
    let src = find_by(cj, "source_component", "name", name)?;
    find_by(cj, "pcb_component", "source_component_id", src["source_component_id"].as_str()?)
}

pub fn component_position(cj: &Value, name: &str) -> Option<ComponentPos> {
    let pcb = pcb_component(cj, name)?;
    let (mut gx, mut gy) = (0.0, 0.0);
    let group = pcb["pcb_group_id"].as_str().and_then(|gid| find_by(cj, "pcb_group", "pcb_group_id", gid));
    if let Some(g) = group {
        let c = if g["anchor_position"].is_object() { &g["anchor_position"] } else { &g["center"] };
        gx = c["x"].as_f64().unwrap_or(0.0);
        gy = c["y"].as_f64().unwrap_or(0.0);
    } else if let Some(b) = pcb["positioned_relative_to_pcb_board_id"].as_str().or(pcb["pcb_board_id"].as_str()).and_then(|id| find_by(cj, "pcb_board", "pcb_board_id", id)) {
        // A part placed straight on a board that isn't in the middle (one of a panel's boards).
        gx = b["center"]["x"].as_f64().unwrap_or(0.0);
        gy = b["center"]["y"].as_f64().unwrap_or(0.0);
    }
    Some(ComponentPos {
        x: pcb["center"]["x"].as_f64()?,
        y: pcb["center"]["y"].as_f64()?,
        rotation: pcb["rotation"].as_f64().unwrap_or(0.0),
        layer: pcb["layer"].as_str().unwrap_or("top").to_string(),
        group_x: gx,
        group_y: gy,
    })
}

/// Counts the agent sees after a compile.
pub fn summary(cj: &Value) -> Value {
    let els = elements(cj);
    let count = |t: &str| els.iter().filter(|e| ty(e) == t).count();
    let source_traces = count("source_trace");
    let missing = count("pcb_trace_missing_error");
    json!({
        "components": count("source_component"),
        "nets": count("source_net"),
        "source_traces": source_traces,
        "pcb_traces": count("pcb_trace"),
        "vias": count("pcb_via"),
        "routed": source_traces.saturating_sub(missing),
        "unrouted": missing,
    })
}

/// Errors and warnings embedded in the Circuit JSON (`*_error`, `*_warning`).
pub fn issues(cj: &Value) -> Vec<Value> {
    elements(cj)
        .iter()
        .filter(|e| ty(e).ends_with("_error") || ty(e).ends_with("_warning"))
        .map(|e| json!({"type": e["type"], "message": e["message"]}))
        .collect()
}

/// `.U3` → the component (source + pcb + ports); `net.USB_DP` → the net and what it connects;
/// `pcb_trace` (a bare type) → every element of that type; `*` → summary + component table.
pub fn query(cj: &Value, selector: &str) -> Value {
    let els = elements(cj);
    let sel = selector.trim();
    if sel == "*" || sel.is_empty() {
        let comps: Vec<Value> = els
            .iter()
            .filter(|e| ty(e) == "source_component")
            .map(|s| {
                let name = s["name"].as_str().unwrap_or("");
                let pos = component_position(cj, name);
                json!({
                    "name": name,
                    "ftype": s["ftype"],
                    "mpn": s["manufacturer_part_number"],
                    "value": s["display_value"].as_str().or(s["resistance"].as_str()),
                    "x": pos.as_ref().map(|p| round(p.x)),
                    "y": pos.as_ref().map(|p| round(p.y)),
                    "rotation": pos.as_ref().map(|p| p.rotation),
                    "layer": pos.as_ref().map(|p| p.layer.clone()),
                    "board": board_name_of(cj, s),
                })
            })
            .collect();
        let board = els.iter().find(|e| ty(e) == "pcb_board").cloned().unwrap_or(Value::Null);
        let mut out = json!({"summary": summary(cj), "board": {"width": board["width"], "height": board["height"], "center": board["center"]}, "components": comps});
        // Several boards (a panel, a board mounted on another): the engine names each one.
        let boards: Vec<Value> = els
            .iter()
            .filter(|e| ty(e) == "pcb_board")
            .map(|b| {
                let carrier = b["carrier_pcb_board_id"].as_str().and_then(|id| find_by(cj, "pcb_board", "pcb_board_id", id)).map(|c| c["board_name"].clone());
                json!({
                    "name": b["board_name"], "width": b["width"], "height": b["height"], "center": b["center"],
                    "mounted_on": carrier, "board_to_board_distance": b["board_to_board_distance"], "mount_orientation": b["mount_orientation"],
                })
            })
            .collect();
        if boards.len() > 1 {
            out["boards"] = Value::Array(boards);
        }
        return out;
    }
    if let Some(name) = sel.strip_prefix('.') {
        let name = name.split_whitespace().next().unwrap_or(name);
        let Some(src) = find_by(cj, "source_component", "name", name) else {
            return json!({"error": format!("no component named {name}")});
        };
        let sid = src["source_component_id"].as_str().unwrap_or("");
        let pcb = find_by(cj, "pcb_component", "source_component_id", sid).cloned();
        let ports: Vec<Value> = els
            .iter()
            .filter(|e| ty(e) == "source_port" && e["source_component_id"].as_str() == Some(sid))
            .map(|p| {
                let spid = p["source_port_id"].as_str().unwrap_or("");
                let pp = find_by(cj, "pcb_port", "source_port_id", spid);
                let nets: Vec<Value> = els
                    .iter()
                    .filter(|t| {
                        ty(t) == "source_trace"
                            && t["connected_source_port_ids"].as_array().is_some_and(|a| a.iter().any(|v| v == spid))
                    })
                    .map(|t| t["display_name"].clone())
                    .collect();
                json!({"name": p["name"], "pin_number": p["pin_number"], "x": pp.map(|p| p["x"].clone()), "y": pp.map(|p| p["y"].clone()), "traces": nets})
            })
            .collect();
        return json!({"source": src, "pcb": pcb, "ports": ports});
    }
    if let Some(net) = sel.strip_prefix("net.") {
        let Some(n) = find_by(cj, "source_net", "name", net) else {
            return json!({"error": format!("no net named {net}")});
        };
        let nid = n["source_net_id"].as_str().unwrap_or("");
        let traces: Vec<Value> = els
            .iter()
            .filter(|t| {
                ty(t) == "source_trace" && t["connected_source_net_ids"].as_array().is_some_and(|a| a.iter().any(|v| v == nid))
            })
            .map(|t| t["display_name"].clone())
            .collect();
        let pcb_traces = els
            .iter()
            .filter(|t| ty(t) == "pcb_trace" && t["connection_name"].as_str() == Some(nid))
            .count();
        return json!({"net": n, "traces": traces, "pcb_trace_segments": pcb_traces});
    }
    let matches: Vec<&Value> = els.iter().filter(|e| ty(e) == sel).take(60).collect();
    json!({"type": sel, "count": els.iter().filter(|e| ty(e) == sel).count(), "elements": matches})
}

/// The name of the board a part is on, when the circuit has several (the engine links them).
fn board_name_of(cj: &Value, source_component: &Value) -> Value {
    let sid = source_component["source_component_id"].as_str().unwrap_or("");
    find_by(cj, "pcb_component", "source_component_id", sid)
        .and_then(|p| p["pcb_board_id"].as_str())
        .and_then(|id| find_by(cj, "pcb_board", "pcb_board_id", id))
        .map(|b| b["board_name"].clone())
        .unwrap_or(Value::Null)
}

fn round(v: f64) -> f64 {
    (v * 1000.0).round() / 1000.0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parts_with_one_name_on_two_boards() {
        let cj = json!([
            {"type": "pcb_board", "pcb_board_id": "b0", "board_name": "main", "center": {"x": -16.5, "y": -8.0}},
            {"type": "pcb_board", "pcb_board_id": "b1", "board_name": "s1", "center": {"x": 20.0, "y": 5.0}},
            {"type": "source_component", "source_component_id": "s0", "name": "R1"},
            {"type": "source_component", "source_component_id": "s1", "name": "R1"},
            {"type": "source_component", "source_component_id": "s2", "name": "U1.A"},
            {"type": "pcb_component", "source_component_id": "s0", "pcb_board_id": "b0", "center": {"x": -21.5, "y": -8.0}},
            {"type": "pcb_component", "source_component_id": "s1", "pcb_board_id": "b1", "center": {"x": 20.0, "y": 5.0}},
        ]);
        assert_eq!(board_qualified(&cj, "s1.R1"), Some(("s1", "R1")));
        assert_eq!(board_qualified(&cj, "R1"), None);
        assert_eq!(board_qualified(&cj, "U1.A"), None);
        assert_eq!(board_qualified(&cj, "nope.R1"), None);
        let p = component_position(&cj, "s1.R1").unwrap();
        assert_eq!((p.x, p.y, p.group_x, p.group_y), (20.0, 5.0, 20.0, 5.0));
        let p = component_position(&cj, "main.R1").unwrap();
        assert_eq!((p.x, p.group_x, p.group_y), (-21.5, -16.5, -8.0));
        // The bare name is still the first one.
        assert_eq!(component_position(&cj, "R1").unwrap().x, -21.5);
    }
}
