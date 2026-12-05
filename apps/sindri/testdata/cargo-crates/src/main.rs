use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize)]
struct Crate {
    name: String,
    offline: bool,
}

fn main() {
    let json = serde_json::to_string(&Crate { name: "serde".into(), offline: true }).unwrap();
    let back: Crate = serde_json::from_str(&json).unwrap();
    assert!(back.offline);
    println!("{} {json}", back.name);
}
