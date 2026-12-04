fn main() {
    let manifest = "../../../../apps/client/pubspec.yaml";
    println!("cargo:rerun-if-changed={manifest}");
    let contents = std::fs::read_to_string(manifest).expect("read desktop pubspec");
    let version = contents
        .lines()
        .find_map(|line| line.strip_prefix("version: "))
        .expect("desktop version")
        .trim();
    assert!(
        !version.is_empty()
            && version
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b".+-".contains(&b))
    );
    println!("cargo:rustc-env=KITE_DESKTOP_VERSION={version}");
}
