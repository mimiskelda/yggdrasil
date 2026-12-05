fn main() {
    println!("cargo::rerun-if-changed=csrc/sum.c");
    cc::Build::new().file("csrc/sum.c").compile("sum");
}
