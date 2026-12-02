#[cfg(windows)]
mod platform;
fn main() {
    #[cfg(windows)]
    if let Err(e) = platform::run() {
        eprintln!("CAPABILITY_UNAVAILABLE: {e:#}");
        std::process::exit(2);
    }
    #[cfg(not(windows))]
    {
        eprintln!("The Windows native helper requires Windows.");
        std::process::exit(2);
    }
}
