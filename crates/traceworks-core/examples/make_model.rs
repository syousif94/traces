//! Builds the OBJ beside each shapes script given: `cargo run -p traceworks-core --example make_model -- models/*.shapes.json`
//! (what the agent's `make_model` tool does; for the models the templates ship).
fn main() {
    for path in std::env::args().skip(1) {
        let script: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(&path).expect("read")).expect("json");
        let built = traceworks_core::model3d::build(&script).unwrap_or_else(|e| panic!("{path}: {e}"));
        let out = path.replace(".shapes.json", ".obj");
        std::fs::write(&out, built.obj).expect("write");
        println!("{out}: {} shapes, {:?} … {:?}", built.shapes, built.min, built.max);
    }
}
