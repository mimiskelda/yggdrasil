use std::process::Command;

#[test]
fn prints_the_greeting_for_its_argument() {
    let output = Command::new(env!("CARGO_BIN_EXE_binary-fixture"))
        .arg("Brokkr")
        .output()
        .expect("the binary runs");
    assert!(output.status.success());
    assert_eq!(
        String::from_utf8(output.stdout).unwrap(),
        "{\"name\":\"Brokkr\",\"text\":\"Hello, Brokkr!\"}\n"
    );
}
