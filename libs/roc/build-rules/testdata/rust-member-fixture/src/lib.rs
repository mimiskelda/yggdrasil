use library_fixture::greet;

#[unsafe(no_mangle)]
pub extern "C" fn member_fixture_greeting_len() -> usize {
    greeting_len("member")
}

fn greeting_len(name: &str) -> usize {
    let text = greet(name).text;
    memchr::memchr(0, text.as_bytes()).unwrap_or(text.len())
}

#[cfg(test)]
mod tests {
    use super::greeting_len;

    #[test]
    fn measures_the_greeting_of_a_libs_rust_crate() {
        assert_eq!(greeting_len(" Sindri "), 14);
    }
}
