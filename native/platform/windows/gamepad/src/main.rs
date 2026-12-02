#[cfg(windows)]
mod windows;

#[cfg(windows)]
fn main() -> anyhow::Result<()> {
    windows::run()
}
#[cfg(not(windows))]
fn main() {
    eprintln!("rd-gamepad-win requires Windows with ViGEmBus.");
    std::process::exit(2);
}
