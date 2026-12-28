//! A part's 3D model from a short script of shapes (boxes, cylinders, extruded outlines), written as
//! an OBJ the app and tscircuit both read. Models are in mm, z up, with the origin at the middle of
//! the part's footprint on the board's surface. `make_model` (tools) writes the script as
//! `models/<name>.shapes.json` and the mesh as `models/<name>.obj`.

use serde_json::Value;
use std::f64::consts::PI;

const MAX_SHAPES: usize = 2000;
const MAX_EXTENT: f64 = 150.0;
const SEGMENTS: usize = 24;

type V3 = [f64; 3];

#[derive(Debug)]
pub struct Built {
    pub obj: String,
    pub min: V3,
    pub max: V3,
    pub shapes: usize,
    pub triangles: usize,
}

struct Mesh {
    verts: Vec<V3>,
    /// Triangles per colour, in the order colours first appear.
    groups: Vec<([f64; 3], Vec<[usize; 3]>)>,
}

impl Mesh {
    fn group(&mut self, color: [f64; 3]) -> usize {
        if let Some(i) = self.groups.iter().position(|(c, _)| *c == color) {
            return i;
        }
        self.groups.push((color, Vec::new()));
        self.groups.len() - 1
    }
}

fn color(v: &Value) -> Result<[f64; 3], String> {
    let Some(name) = v.as_str() else { return Ok([0.16, 0.16, 0.17]) };
    let hex = match name.trim().to_lowercase().as_str() {
        "black" | "body" => 0x29292B,
        "grey" | "gray" => 0x8A8D91,
        "silver" | "metal" | "tin" | "pin" => 0xC9CCD1,
        "gold" => 0xD9B45A,
        "copper" => 0xC4764A,
        "white" => 0xECECEC,
        "red" => 0xC0392B,
        "green" => 0x3F9B52,
        "blue" => 0x3B6FC4,
        "yellow" => 0xE0C341,
        "orange" => 0xE08A2E,
        "tan" | "beige" => 0xD8C9A8,
        "brown" => 0x6B4A35,
        other => {
            let h = other.trim_start_matches('#');
            if h.len() != 6 {
                return Err(format!("color \"{name}\": use #rrggbb or one of black, grey, silver, gold, copper, white, red, green, blue, yellow, orange, tan, brown"));
            }
            u32::from_str_radix(h, 16).map_err(|_| format!("color \"{name}\" is not #rrggbb"))?
        }
    };
    Ok([((hex >> 16) & 255) as f64 / 255.0, ((hex >> 8) & 255) as f64 / 255.0, (hex & 255) as f64 / 255.0])
}

fn num(v: &Value, what: &str) -> Result<f64, String> {
    v.as_f64().filter(|n| n.is_finite()).ok_or_else(|| format!("{what} must be a number (mm)"))
}

fn vec3(v: &Value, what: &str) -> Result<V3, String> {
    let a = v.as_array().filter(|a| a.len() == 3).ok_or_else(|| format!("{what} must be [x, y, z] in mm"))?;
    Ok([num(&a[0], what)?, num(&a[1], what)?, num(&a[2], what)?])
}

fn positive(v: &Value, what: &str) -> Result<f64, String> {
    let n = num(v, what)?;
    if n <= 0.0 { Err(format!("{what} must be more than 0")) } else { Ok(n) }
}

/// One shape's triangles around its own origin: x and y centred, bottom at z = 0.
fn local(shape: &Value) -> Result<(Vec<V3>, Vec<[usize; 3]>), String> {
    let kind = shape["type"].as_str().unwrap_or("");
    match kind {
        "box" => {
            let s = vec3(&shape["size"], "box size")?;
            if s.iter().any(|d| *d <= 0.0) {
                return Err("box size must be more than 0 on every side".into());
            }
            let (x, y, z) = (s[0] / 2.0, s[1] / 2.0, s[2]);
            let v = vec![[-x, -y, 0.0], [x, -y, 0.0], [x, y, 0.0], [-x, y, 0.0], [-x, -y, z], [x, -y, z], [x, y, z], [-x, y, z]];
            let quads = [[0, 3, 2, 1], [4, 5, 6, 7], [0, 1, 5, 4], [1, 2, 6, 5], [2, 3, 7, 6], [3, 0, 4, 7]];
            Ok((v, quads.iter().flat_map(|q| [[q[0], q[1], q[2]], [q[0], q[2], q[3]]]).collect()))
        }
        "cylinder" => {
            let r = positive(&shape["radius"], "cylinder radius")?;
            let top = if shape["radius_top"].is_null() { r } else { num(&shape["radius_top"], "radius_top")?.max(0.0) };
            let h = positive(&shape["height"], "cylinder height")?;
            let axis = shape["axis"].as_str().unwrap_or("z");
            let mut v = Vec::with_capacity(SEGMENTS * 2 + 2);
            for (rad, z) in [(r, -h / 2.0), (top, h / 2.0)] {
                for i in 0..SEGMENTS {
                    let a = 2.0 * PI * i as f64 / SEGMENTS as f64;
                    v.push([rad * a.cos(), rad * a.sin(), z]);
                }
            }
            v.push([0.0, 0.0, -h / 2.0]);
            v.push([0.0, 0.0, h / 2.0]);
            let (b, t) = (SEGMENTS * 2, SEGMENTS * 2 + 1);
            let mut tris = Vec::new();
            for i in 0..SEGMENTS {
                let j = (i + 1) % SEGMENTS;
                tris.push([b, j, i]);
                tris.push([t, SEGMENTS + i, SEGMENTS + j]);
                tris.push([i, j, SEGMENTS + j]);
                tris.push([i, SEGMENTS + j, SEGMENTS + i]);
            }
            let wide = r.max(top);
            let v = v
                .into_iter()
                .map(|p| match axis {
                    "x" => Ok([p[2], p[0], p[1] + wide]),
                    "y" => Ok([p[1], p[2], p[0] + wide]),
                    "z" => Ok([p[0], p[1], p[2] + h / 2.0]),
                    other => Err(format!("cylinder axis \"{other}\": use x, y or z")),
                })
                .collect::<Result<Vec<_>, _>>()?;
            Ok((v, tris))
        }
        "extrude" => {
            let h = positive(&shape["height"], "extrude height")?;
            let mut pts: Vec<[f64; 2]> = Vec::new();
            for p in shape["points"].as_array().ok_or("extrude points must be [[x, y], …]")? {
                let a = p.as_array().filter(|a| a.len() == 2).ok_or("each extrude point is [x, y]")?;
                pts.push([num(&a[0], "point x")?, num(&a[1], "point y")?]);
            }
            if pts.first() == pts.last() && pts.len() > 1 {
                pts.pop();
            }
            if pts.len() < 3 {
                return Err("extrude needs at least 3 points".into());
            }
            let area: f64 = (0..pts.len()).map(|i| { let (a, b) = (pts[i], pts[(i + 1) % pts.len()]); a[0] * b[1] - b[0] * a[1] }).sum();
            if area.abs() < 1e-9 {
                return Err("extrude points enclose no area".into());
            }
            if area < 0.0 {
                pts.reverse();
            }
            let caps = triangulate(&pts).ok_or("extrude outline crosses itself")?;
            let n = pts.len();
            let mut v: Vec<V3> = pts.iter().map(|p| [p[0], p[1], 0.0]).collect();
            v.extend(pts.iter().map(|p| [p[0], p[1], h]));
            let mut tris = Vec::new();
            for t in &caps {
                tris.push([t[0], t[2], t[1]]);
                tris.push([n + t[0], n + t[1], n + t[2]]);
            }
            for i in 0..n {
                let j = (i + 1) % n;
                tris.push([i, j, n + j]);
                tris.push([i, n + j, n + i]);
            }
            Ok((v, tris))
        }
        "" => Err("each shape needs a type: box, cylinder or extrude".into()),
        other => Err(format!("unknown shape type \"{other}\": use box, cylinder or extrude")),
    }
}

/// Ear clipping of a counter-clockwise outline.
fn triangulate(pts: &[[f64; 2]]) -> Option<Vec<[usize; 3]>> {
    let cross = |a: [f64; 2], b: [f64; 2], c: [f64; 2]| (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
    let mut idx: Vec<usize> = (0..pts.len()).collect();
    let mut out = Vec::new();
    while idx.len() > 3 {
        let n = idx.len();
        let ear = (0..n).find(|&i| {
            let (a, b, c) = (pts[idx[(i + n - 1) % n]], pts[idx[i]], pts[idx[(i + 1) % n]]);
            if cross(a, b, c) <= 1e-12 {
                return false;
            }
            !idx.iter().any(|&k| {
                let p = pts[k];
                p != a && p != b && p != c && cross(a, b, p) >= 0.0 && cross(b, c, p) >= 0.0 && cross(c, a, p) >= 0.0
            })
        })?;
        out.push([idx[(ear + n - 1) % n], idx[ear], idx[(ear + 1) % n]]);
        idx.remove(ear);
    }
    out.push([idx[0], idx[1], idx[2]]);
    Some(out)
}

/// The copies a shape's `repeat` asks for, as offsets: `{count, step}` or a list of them (a grid).
fn repeats(v: &Value) -> Result<Vec<V3>, String> {
    let list: Vec<&Value> = match v {
        Value::Null => return Ok(vec![[0.0; 3]]),
        Value::Array(a) => a.iter().collect(),
        one => vec![one],
    };
    let mut out = vec![[0.0; 3]];
    for r in list {
        let count = r["count"].as_u64().filter(|c| *c >= 1).ok_or("repeat needs count (1 or more) and step [dx, dy, dz]")? as usize;
        let step = vec3(&r["step"], "repeat step")?;
        if out.len() * count > MAX_SHAPES {
            return Err(format!("repeat makes more than {MAX_SHAPES} shapes"));
        }
        out = out.iter().flat_map(|o| (0..count).map(move |i| [o[0] + step[0] * i as f64, o[1] + step[1] * i as f64, o[2] + step[2] * i as f64])).collect();
    }
    Ok(out)
}

/// Build the mesh a script describes: `{"shapes": [...]}` or the list itself.
pub fn build(script: &Value) -> Result<Built, String> {
    let shapes = script.get("shapes").unwrap_or(script).as_array().ok_or("give `shapes`: a list of shapes")?;
    if shapes.is_empty() {
        return Err("`shapes` is empty".into());
    }
    let mut mesh = Mesh { verts: Vec::new(), groups: Vec::new() };
    let mut count = 0;
    for (i, shape) in shapes.iter().enumerate() {
        let fail = |e: String| format!("shape {} ({}): {e}", i + 1, shape["type"].as_str().unwrap_or("?"));
        let (verts, tris) = local(shape).map_err(fail)?;
        let at = if shape["at"].is_null() { [0.0; 3] } else { vec3(&shape["at"], "at").map_err(fail)? };
        let turn = if shape["rotate"].is_null() { 0.0 } else { num(&shape["rotate"], "rotate (degrees about z)").map_err(fail)? }.to_radians();
        let (sin, cos) = turn.sin_cos();
        let group = mesh.group(color(&shape["color"]).map_err(fail)?);
        for offset in repeats(&shape["repeat"]).map_err(fail)? {
            count += 1;
            if count > MAX_SHAPES {
                return Err(format!("more than {MAX_SHAPES} shapes"));
            }
            let base = mesh.verts.len();
            mesh.verts.extend(verts.iter().map(|p| [p[0] * cos - p[1] * sin + at[0] + offset[0], p[0] * sin + p[1] * cos + at[1] + offset[1], p[2] + at[2] + offset[2]]));
            mesh.groups[group].1.extend(tris.iter().map(|t| [t[0] + base, t[1] + base, t[2] + base]));
        }
    }
    let (mut min, mut max) = ([f64::MAX; 3], [f64::MIN; 3]);
    for v in &mesh.verts {
        for k in 0..3 {
            min[k] = min[k].min(v[k]);
            max[k] = max[k].max(v[k]);
        }
    }
    if min.iter().chain(max.iter()).any(|c| c.abs() > MAX_EXTENT) {
        return Err(format!("the model reaches past {MAX_EXTENT} mm from its origin; dimensions are in mm"));
    }
    // Colours inline, the way the library's own models carry them (the app's reader takes both).
    let mut obj = String::from("# Made by Traces from a shapes script; edit the .shapes.json beside it, not this file.\n");
    for (i, (c, _)) in mesh.groups.iter().enumerate() {
        obj.push_str(&format!("newmtl c{i}\nKd {:.4} {:.4} {:.4}\nendmtl\n", c[0], c[1], c[2]));
    }
    for v in &mesh.verts {
        obj.push_str(&format!("v {:.4} {:.4} {:.4}\n", v[0], v[1], v[2]));
    }
    let mut triangles = 0;
    for (i, (_, tris)) in mesh.groups.iter().enumerate() {
        obj.push_str(&format!("usemtl c{i}\n"));
        for t in tris {
            obj.push_str(&format!("f {} {} {}\n", t[0] + 1, t[1] + 1, t[2] + 1));
        }
        triangles += tris.len();
    }
    Ok(Built { obj, min, max, shapes: count, triangles })
}

/// The file name a model goes by: letters, digits, `-` and `_`.
pub fn file_stem(name: &str) -> Result<String, String> {
    let stem = name.trim().trim_end_matches(".obj").trim_end_matches(".shapes.json");
    let stem = stem.rsplit('/').next().unwrap_or(stem);
    if stem.is_empty() || !stem.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_') {
        return Err(format!("model name \"{name}\": use letters, digits, - and _ (e.g. the part's name)"));
    }
    Ok(stem.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// Signed volume: positive when every face winds outwards.
    fn volume(obj: &str) -> f64 {
        let v: Vec<V3> = obj.lines().filter(|l| l.starts_with("v ")).map(|l| { let p: Vec<f64> = l.split(' ').skip(1).map(|n| n.parse().unwrap()).collect(); [p[0], p[1], p[2]] }).collect();
        obj.lines()
            .filter(|l| l.starts_with("f "))
            .map(|l| {
                let i: Vec<usize> = l.split(' ').skip(1).map(|n| n.parse::<usize>().unwrap() - 1).collect();
                let (a, b, c) = (v[i[0]], v[i[1]], v[i[2]]);
                (a[0] * (b[1] * c[2] - b[2] * c[1]) - a[1] * (b[0] * c[2] - b[2] * c[0]) + a[2] * (b[0] * c[1] - b[1] * c[0])) / 6.0
            })
            .sum()
    }

    #[test]
    fn shapes_have_their_volume_and_face_outwards() {
        let b = build(&json!({"shapes": [{"type": "box", "size": [4, 2, 1.5], "at": [1, 0, 0.2]}]})).unwrap();
        assert!((volume(&b.obj) - 12.0).abs() < 1e-6);
        assert_eq!((b.min, b.max), ([-1.0, -1.0, 0.2], [3.0, 1.0, 1.7]));
        for axis in ["x", "y", "z"] {
            let c = build(&json!([{"type": "cylinder", "radius": 1, "height": 5, "axis": axis}])).unwrap();
            assert!((volume(&c.obj) - PI * 5.0).abs() < 0.2, "{axis}");
            assert!(c.min[2].abs() < 1e-9, "{axis} sits on the board");
        }
        // An L, given clockwise.
        let e = build(&json!([{"type": "extrude", "height": 2, "points": [[0, 0], [0, 3], [1, 3], [1, 1], [3, 1], [3, 0]]}])).unwrap();
        assert!((volume(&e.obj) - 10.0).abs() < 1e-6);
    }

    #[test]
    fn repeats_rotation_and_colours() {
        let b = build(&json!({"shapes": [
            {"type": "box", "size": [0.4, 1, 0.2], "at": [-3, 2, 0], "color": "silver", "repeat": [{"count": 4, "step": [2, 0, 0]}, {"count": 2, "step": [0, -4, 0]}]},
            {"type": "box", "size": [4, 1, 1], "rotate": 90, "color": "#102030"}
        ]})).unwrap();
        assert_eq!(b.shapes, 9);
        assert_eq!(b.triangles, 9 * 12);
        assert_eq!(b.obj.matches("newmtl").count(), 2);
        assert!((b.max[1] - 2.5).abs() < 1e-9 && (b.min[1] + 2.5).abs() < 1e-9);
        assert!(b.obj.contains("Kd 0.0627 0.1255 0.1882"));
    }

    #[test]
    fn mistakes_are_named() {
        assert!(build(&json!({"shapes": [{"type": "ball"}]})).unwrap_err().contains("shape 1"));
        assert!(build(&json!({"shapes": [{"type": "box", "size": [1, 0, 1]}]})).unwrap_err().contains("more than 0"));
        assert!(build(&json!({"shapes": [{"type": "box", "size": [1000, 1, 1]}]})).unwrap_err().contains("mm"));
        assert!(file_stem("a b").is_err());
        assert_eq!(file_stem("models/J1.obj").unwrap(), "J1");
    }
}
