use library_fixture::greet;

#[cfg(target_os = "macos")]
#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {}

#[cfg(target_os = "macos")]
#[link(name = "Security", kind = "framework")]
unsafe extern "C" {}

#[cfg(target_os = "macos")]
#[link(name = "iconv")]
unsafe extern "C" {}

fn render(name: &str) -> String {
    serde_json::to_string(&greet(name)).expect("a greeting serializes")
}

fn main() {
    let name = std::env::args().nth(1).unwrap_or_default();
    println!("{}", render(&name));
}

#[cfg(test)]
mod tests {
    use super::render;

    #[test]
    fn renders_the_greeting_as_json() {
        assert_eq!(
            render("Sindri"),
            r#"{"name":"Sindri","text":"Hello, Sindri!"}"#
        );
    }

    #[cfg(target_os = "macos")]
    unsafe extern "C" {
        fn CFAbsoluteTimeGetCurrent() -> f64;
        static kSecRandomDefault: *const std::ffi::c_void;
        fn SecRandomCopyBytes(rnd: *const std::ffi::c_void, count: usize, bytes: *mut u8) -> i32;
        fn iconv_open(to: *const std::ffi::c_char, from: *const std::ffi::c_char) -> isize;
        fn iconv_close(cd: isize) -> i32;
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn calls_apple_frameworks_and_the_sdk_iconv() {
        let mut bytes = [0u8; 16];
        // SAFETY: the buffer is valid for `bytes.len()` writes and the SDK declares these signatures.
        let (now, random, converter) = unsafe {
            let now = CFAbsoluteTimeGetCurrent();
            let random = SecRandomCopyBytes(kSecRandomDefault, bytes.len(), bytes.as_mut_ptr());
            let converter = iconv_open(c"UTF-8".as_ptr(), c"UTF-16LE".as_ptr());
            (now, random, converter)
        };
        assert!(now > 0.0);
        assert_eq!(random, 0);
        assert_ne!(converter, -1);
        // SAFETY: `converter` is an open descriptor from `iconv_open`.
        assert_eq!(unsafe { iconv_close(converter) }, 0);
    }
}
