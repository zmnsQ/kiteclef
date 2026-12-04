fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    // The Windows RPC login path is a deeply nested async future polled from
    // the runtime's main thread. The default 1 MiB PE stack can overflow in
    // debug builds (0xC00000FD) before login returns. Reserve 4 MiB for the
    // actual host executable in both debug and release configurations.
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows")
        && std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc")
    {
        println!("cargo:rustc-link-arg-bin=rd-host=/STACK:4194304");
    }
}
