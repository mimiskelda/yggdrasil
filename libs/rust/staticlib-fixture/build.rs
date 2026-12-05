fn main() {
    println!("cargo::rerun-if-changed=csrc/twice.c");
    let mut build = cc::Build::new();
    build.file("csrc/twice.c").compile("twice");
    let archive = std::path::Path::new(&std::env::var("OUT_DIR").expect("cargo sets OUT_DIR"))
        .join("libtwice.a");
    let status = build
        .get_ranlib()
        .arg(&archive)
        .status()
        .expect("ranlib runs");
    assert!(status.success(), "ranlib failed on {}", archive.display());
}
