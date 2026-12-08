mod audio;
mod capture;
mod display;
mod encoder;
mod input;
mod peripherals;
mod pnp;
mod vdd;
use anyhow::{Context, Result};
use serde_json::json;
use windows::Win32::System::WinRT::{RoInitialize, RO_INIT_MULTITHREADED};
pub fn run() -> Result<()> {
    unsafe {
        RoInitialize(RO_INIT_MULTITHREADED)?;
    }
    let args: Vec<_> = std::env::args().skip(1).collect();
    let codec = encoder::Codec::from_args(&args)?;
    let has = |s: &str| args.iter().any(|x| x == s);
    let opt = |s: &str| args.windows(2).find(|x| x[0] == s).map(|x| x[1].as_str());
    if has("--watch-stdin") && !has("--guard-vdd") && !has("--watch-vdd-recovery") {
        // Capture and WASAPI may wait forever on a static or silent desktop.
        // The node owns the only writer. EOF also closes the encoder's input.
        std::thread::spawn(|| {
            let _ = std::io::copy(&mut std::io::stdin().lock(), &mut std::io::sink());
            std::process::exit(0);
        });
    }
    if has("--watch-vdd-recovery") {
        return vdd::watch_recovery(opt("--operation").context("VDD operation missing")?);
    } else if has("--guard-vdd") {
        let result = vdd::transaction(
            has("--add"),
            has("--lease"),
            (
                opt("--width").context("width")?.parse()?,
                opt("--height").context("height")?.parse()?,
                opt("--fps").context("fps")?.parse()?,
            ),
        );
        if let Err(e) = result {
            use std::io::Write;
            let _ = writeln!(std::io::stdout(), "{}", json!({"error":format!("{e:#}")}));
            return Err(e);
        }
    } else if has("--guard-topology") {
        if let Err(error) = vdd::guardian() {
            println!("{}", json!({"error":format!("{error:#}")}));
            return Err(error);
        }
    } else if has("--preflight") {
        let mode = if has("--width") || has("--height") || has("--fps") {
            Some((
                opt("--width").context("missing width")?.parse()?,
                opt("--height").context("missing height")?.parse()?,
                opt("--fps").unwrap_or("60").parse()?,
            ))
        } else if has("--codec") {
            Some((1920, 1080, 60))
        } else {
            None
        };
        println!(
            "{}",
            encoder::preflight_with_bitrate(
                opt("--display"),
                mode,
                opt("--bitrate").map(str::parse).transpose()?,
                codec
            )?
        );
    } else if has("--capture-probe") {
        let mut capture = capture::Capture::automatic(opt("--display"))?;
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
        loop {
            if let Some((width, height, pixels)) = capture.frame()? {
                println!(
                    "{}",
                    json!({"width":width, "height":height, "bgra_bytes":pixels.len()})
                );
                break;
            }
            anyhow::ensure!(
                std::time::Instant::now() < deadline,
                "no display frame within three seconds"
            );
        }
    } else if has("--permissions") {
        let input = input::interactive().is_ok();
        let screen = input && capture::Capture::automatic(None).is_ok();
        let virtual_ids: Vec<_> = vdd::list()
            .ok()
            .into_iter()
            .flat_map(|list| {
                list["displays"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|display| display["display_id"].as_str().map(str::to_owned))
                    .collect::<Vec<_>>()
            })
            .collect();
        println!(
            "{}",
            json!({"input":input,"screen":screen,"windows":true,
            "mute": audio::mute_available().unwrap_or(false), "privacy":screen && !virtual_ids.is_empty(), "privacy_displays":virtual_ids})
        );
    } else if has("--probe") {
        println!("{}", encoder::capabilities()?);
    } else if has("--displays") {
        println!(
            "{}",
            json!({"displays":display::outputs()?.into_iter().map(|o|o.info).collect::<Vec<_>>()})
        );
    } else if has("--audio-devices") {
        println!("{}", audio::devices()?);
    } else if has("--audio") || has("--microphone") {
        audio::capture(has("--microphone"))?
    } else if has("--prepare-usb-export") {
        println!("{}", peripherals::prepare_usb_export()?);
    } else if has("--usbip-state") {
        println!("{}", peripherals::usbip_state()?);
    } else if has("--mute") {
        audio::mute()?
    } else if has("--input") {
        input::run()?
    } else if has("--privacy") {
        vdd::privacy(opt("--display"))?
    } else if has("--virtual-list") {
        println!("{}", vdd::list()?)
    } else if has("--virtual-create") || has("--virtual-remove") {
        anyhow::ensure!(!has("--virtual-create") || has("--persistent"),
            "use --guard-vdd --add --lease for a session display or --persistent for an explicitly persistent display");
        println!(
            "{}",
            vdd::configure(
                has("--virtual-create"),
                opt("--width"),
                opt("--height"),
                opt("--fps")
            )?
        );
    } else {
        encoder::stream(
            opt("--display"),
            opt("--width").unwrap_or("1920").parse()?,
            opt("--height").unwrap_or("1080").parse()?,
            opt("--fps").unwrap_or("60").parse()?,
            opt("--bitrate")
                .unwrap_or("12000000")
                .parse()
                .context("invalid bitrate")?,
            codec,
        )?;
    }
    Ok(())
}

#[cfg(test)]
mod desktop_tests;
