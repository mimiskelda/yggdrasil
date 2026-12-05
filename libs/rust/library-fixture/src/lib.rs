use serde::Serialize;

#[derive(Debug, PartialEq, Serialize)]
pub struct Greeting {
    pub name: String,
    pub text: String,
}

pub fn greet(name: &str) -> Greeting {
    let name = match name.trim() {
        "" => "world",
        trimmed => trimmed,
    };
    Greeting {
        name: name.to_owned(),
        text: format!("Hello, {name}!"),
    }
}

#[cfg(test)]
mod tests {
    use super::greet;

    #[test]
    fn greets_by_trimmed_name() {
        assert_eq!(greet("  Sindri ").text, "Hello, Sindri!");
    }

    #[test]
    fn greets_the_world_for_a_blank_name() {
        assert_eq!(greet(" ").name, "world");
    }
}
