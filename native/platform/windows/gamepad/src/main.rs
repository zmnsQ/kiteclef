#[cfg(any(windows, test))]
mod automatic;
#[cfg(windows)]
mod install;
#[cfg(windows)]
mod windows;

#[cfg(windows)]
fn main() -> anyhow::Result<()> {
    let mut args = std::env::args_os().skip(1);
    match args.next().as_deref().and_then(|a| a.to_str()) {
        Some(mode @ ("--install-driver" | "--ensure-driver")) => {
            anyhow::ensure!(args.next().is_none(), "unexpected install argument");
            std::process::exit(install::run(mode == "--ensure-driver"));
        }
        _ => (),
    }
    windows::run()
}
#[cfg(not(windows))]
fn main() {
    eprintln!("rd-gamepad-win requires Windows with ViGEmBus.");
    std::process::exit(2);
}
