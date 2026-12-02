fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo:rerun-if-changed=native/macos/backend.m");
        println!("cargo:rerun-if-changed=native/macos/backend.h");
        println!("cargo:rerun-if-changed=native/client/windows.m");
        cc::Build::new()
            .file("native/macos/backend.m")
            .file("native/client/windows.m")
            .flag("-fobjc-arc")
            .flag("-fblocks")
            .compile("rd_seamless_mac");
        for framework in [
            "Cocoa",
            "ApplicationServices",
            "CoreGraphics",
            "CoreMedia",
            "CoreVideo",
            "ScreenCaptureKit",
        ] {
            println!("cargo:rustc-link-lib=framework={framework}");
        }
    }
}
