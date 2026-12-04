use anyhow::{ensure, Context, Result};
use rd_platform::peripherals::{read_pad, xusb_report, PadCommand};
use serde_json::json;
use std::{
    io::{self, Write},
    pin::Pin,
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};
use vigem_client::{Client, TargetId, XButtons, XGamepad, XRequestNotification, XTarget};

// ViGEmBus takes a fixed XUSB_REPORT in its submit IOCTL on both native
// ARM64 and AMD64. vigem-client sends this C representation directly.
const _: () = {
    use std::mem::{offset_of, size_of};
    assert!(size_of::<XGamepad>() == 12);
    assert!(offset_of!(XGamepad, buttons) == 0);
    assert!(offset_of!(XGamepad, left_trigger) == 2);
    assert!(offset_of!(XGamepad, right_trigger) == 3);
    assert!(offset_of!(XGamepad, thumb_lx) == 4);
    assert!(offset_of!(XGamepad, thumb_ly) == 6);
    assert!(offset_of!(XGamepad, thumb_rx) == 8);
    assert!(offset_of!(XGamepad, thumb_ry) == 10);
};

struct Pad {
    notification: Pin<Box<XRequestNotification>>,
    target: XTarget,
    motors: (u8, u8),
    last_feedback: Instant,
}

impl Pad {
    fn attach(client: &Client) -> Result<Self> {
        let mut target = XTarget::new(client.try_clone()?, TargetId::XBOX360_WIRED);
        target.plugin()?;
        target.wait_ready()?;
        target.update(&XGamepad::default())?;
        let mut notification = Box::pin(target.request_notification()?);
        notification.as_mut().request();
        Ok(Self {
            notification,
            target,
            motors: (0, 0),
            last_feedback: Instant::now(),
        })
    }

    fn poll_feedback(&mut self, slot: usize, out: &mut impl Write) -> Result<()> {
        let result = self.notification.as_mut().poll(false)?;
        if let Some(m) = result {
            self.motors = (m.large_motor, m.small_motor);
            self.notification.as_mut().request();
        } else if self.motors == (0, 0) || self.last_feedback.elapsed() < Duration::from_millis(100)
        {
            return Ok(());
        }
        self.last_feedback = Instant::now();
        let (left, right) = self.motors;
        let duration = if (left, right) == (0, 0) { 0 } else { 250 };
        writeln!(
            out,
            "{}",
            json!({"event":"rumble","slot":slot,"left":u16::from(left)*257,
            "right":u16::from(right)*257,"duration_ms":duration})
        )?;
        out.flush()?;
        Ok(())
    }
}

impl Drop for Pad {
    fn drop(&mut self) {
        let _ = self.target.update(&XGamepad::default());
        let _ = self.target.unplug();
    }
}

pub fn run() -> Result<()> {
    let probe = std::env::args().nth(1).as_deref() == Some("--probe");
    let client = Client::connect();
    if probe {
        let error = client.as_ref().err().map(ToString::to_string);
        println!(
            "{}",
            json!({"driver":"ViGEmBus","available":client.is_ok(),"install_supported":true,"error":error})
        );
        return Ok(());
    }
    let client = client.context("connect to ViGEmBus")?;
    let (tx, rx) = mpsc::sync_channel(16);
    thread::spawn(move || {
        let mut input = io::stdin().lock();
        loop {
            let command = read_pad(&mut input);
            let finished = !matches!(command, Ok(Some(_)));
            if tx.send(command).is_err() || finished {
                return;
            }
        }
    });
    let mut pads: [Option<Pad>; 4] = Default::default();
    let mut out = io::stdout().lock();
    loop {
        match rx.recv_timeout(Duration::from_millis(4)) {
            Ok(Ok(Some(cmd))) => {
                let slot = cmd.slot()?;
                match cmd {
                    PadCommand::Attach { .. } => {
                        ensure!(pads[slot].is_none(), "slot already attached");
                        pads[slot] = Some(Pad::attach(&client)?);
                    }
                    PadCommand::Report {
                        buttons,
                        dpad,
                        sticks,
                        triggers,
                        ..
                    } => {
                        let state = xusb_report(buttons, dpad, sticks, triggers)?;
                        pads[slot]
                            .as_mut()
                            .context("slot not attached")?
                            .target
                            .update(&XGamepad {
                                buttons: XButtons(state.buttons),
                                left_trigger: state.left_trigger,
                                right_trigger: state.right_trigger,
                                thumb_lx: state.lx,
                                thumb_ly: state.ly,
                                thumb_rx: state.rx,
                                thumb_ry: state.ry,
                            })?;
                    }
                    PadCommand::Detach { .. } => {
                        pads[slot].take();
                    }
                }
                writeln!(out, "{}", json!({"event":"ack","slot":slot}))?;
                out.flush()?;
            }
            Ok(Err(e)) => return Err(e),
            Ok(Ok(None)) | Err(mpsc::RecvTimeoutError::Disconnected) => return Ok(()),
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }
        for (slot, pad) in pads.iter_mut().enumerate() {
            if let Some(pad) = pad {
                pad.poll_feedback(slot, &mut out)?;
            }
        }
    }
}
