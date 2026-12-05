use std::panic::{AssertUnwindSafe, catch_unwind};

use serde::Deserialize;

#[derive(Deserialize)]
struct Values(Vec<i64>);

pub const OK: i32 = 0;
pub const INVALID_INPUT: i32 = 1;
pub const PANICKED: i32 = 2;

/// # Safety
///
/// `json` must point to `len` readable bytes and `out` to a writable `i64`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn fixture_sum_json(json: *const u8, len: usize, out: *mut i64) -> i32 {
    guard(|| {
        // SAFETY: the caller guarantees `len` readable bytes at `json`.
        let bytes = unsafe { std::slice::from_raw_parts(json, len) };
        let Ok(Values(values)) = serde_json::from_slice(bytes) else {
            return INVALID_INPUT;
        };
        let Some(sum) = values.into_iter().try_fold(0i64, i64::checked_add) else {
            return INVALID_INPUT;
        };
        // SAFETY: the caller guarantees `out` is writable.
        unsafe { out.write(sum) };
        OK
    })
}

unsafe extern "C" {
    fn fixture_c_twice(x: i64) -> i64;
}

#[unsafe(no_mangle)]
pub extern "C" fn fixture_twice_in_c(x: i64) -> i64 {
    // SAFETY: `fixture_c_twice` is the build script's C function, which reads only its argument.
    unsafe { fixture_c_twice(x) }
}

#[unsafe(no_mangle)]
pub extern "C" fn fixture_panic() -> i32 {
    std::panic::set_hook(Box::new(|_| {}));
    guard(|| panic!("fixture_panic"))
}

fn guard(body: impl FnOnce() -> i32) -> i32 {
    catch_unwind(AssertUnwindSafe(body)).unwrap_or(PANICKED)
}
