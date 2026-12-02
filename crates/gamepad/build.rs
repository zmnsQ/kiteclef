fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo:rerun-if-changed=src/apple.m");
        cc::Build::new()
            .file("src/apple.m")
            .flag("-fobjc-arc")
            .compile("rd_game_controller");
        for framework in ["Foundation", "GameController", "CoreHaptics"] {
            println!("cargo:rustc-link-lib=framework={framework}");
        }
    }
}
