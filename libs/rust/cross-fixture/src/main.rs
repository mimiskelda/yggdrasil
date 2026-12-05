unsafe extern "C" {
    fn cross_fixture_sum(a: i32, b: i32) -> i32;
}

fn sum(a: i32, b: i32) -> i32 {
    // SAFETY: `cross_fixture_sum` (csrc/sum.c) only adds its arguments.
    unsafe { cross_fixture_sum(a, b) }
}

fn main() {
    println!(
        "{}-{}: 2 + 3 = {}",
        std::env::consts::ARCH,
        std::env::consts::OS,
        sum(2, 3)
    );
}

#[cfg(test)]
mod tests {
    use super::sum;

    #[test]
    fn adds_in_c() {
        assert_eq!(sum(-4, 7), 3);
    }
}
