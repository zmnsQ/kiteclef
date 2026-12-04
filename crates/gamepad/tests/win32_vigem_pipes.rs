#[cfg(windows)]
use rd_gamepad::{button, dpad, Motors, PadSink, PadState, SLOTS};

#[cfg(windows)]
mod windows {
    // Use the same private process owner as the library so the test can wait
    // for the child and check its actual exit status without exposing its handle.
    include!("../src/vigem.rs");

    const TEST: &str =
        "vigem::windows_tests::win32_process_pipes_interleave_acknowledgments_and_feedback";
    const CHILD: &str = "--vigem-test-peer";

    fn peer() -> io::Result<()> {
        let input = io::stdin();
        let mut lines = input.lock().lines();
        let output = io::stdout();
        let mut out = output.lock();
        let start = Instant::now();
        for expected in [
            json!({"op":"attach","slot":2}),
            json!({"op":"report","slot":2,"buttons":4096,"dpad":0,"sticks":[0,0,-317,0],"triggers":[0,0]}),
            json!({"op":"detach","slot":2}),
        ] {
            let op = &expected["op"];
            let line = lines.next().transpose()?.ok_or_else(|| {
                io::Error::new(io::ErrorKind::UnexpectedEof, format!("EOF awaiting {op}"))
            })?;
            let request: Value = serde_json::from_str(&line)?;
            assert_eq!(request, expected, "unexpected {op} request");
            if op == "report" {
                writeln!(
                    out,
                    "{}",
                    json!({"event":"rumble","slot":2,"left":32000,"right":123,"duration_ms":5000})
                )?;
                out.flush()?;
                eprintln!("peer flushed rumble at {:?}", start.elapsed());
            }
            writeln!(out, "{}", json!({"event":"ack","slot":2}))?;
            out.flush()?;
            eprintln!("peer flushed {op} ACK at {:?}", start.elapsed());
        }
        Ok(())
    }

    fn exercise() -> io::Result<()> {
        let start = Instant::now();
        let mut child = Command::new(std::env::current_exe()?);
        child.arg(CHILD);
        let mut sink = ViGEmSink::spawn(child, Duration::from_secs(5))?;
        let state = PadState {
            buttons: crate::button::SOUTH,
            sticks: [0, 0, -317, 0],
            ..PadState::default()
        };
        sink.submit(2, Some(state))?;
        let rumble_line = sink.rumble.lock().unwrap()[2]
            .expect("report must return rumble before the ACK")
            .line;
        assert_eq!(sink.attached_after[2], 1, "attach ACK must be first");
        assert_eq!(rumble_line, 2, "rumble must precede the report ACK");
        let feedback = sink.feedback()?;
        let [(slot, motors)] = feedback.as_slice() else {
            panic!("expected one rumble before report ACK, got {feedback:?}")
        };
        assert_eq!((*slot, motors.left, motors.right), (2, 32000, 123));
        assert!((1..=5000).contains(&motors.duration_ms));
        eprintln!("feedback verified at {:?}", start.elapsed());
        sink.submit(2, None)?;
        let closing = Instant::now();
        sink.close();
        let status = sink.child.wait()?;
        eprintln!(
            "child exit {status} in {:?} after detach",
            closing.elapsed()
        );
        assert!(status.success(), "native test peer failed: {status}");
        Ok(())
    }

    pub(super) fn run() -> io::Result<()> {
        let args: Vec<_> = std::env::args_os().skip(1).collect();
        if args.first().is_some_and(|s| s == CHILD) {
            return peer();
        }
        if args.iter().any(|s| s == "--list") {
            println!("{TEST}: test");
            return Ok(());
        }
        let exact = args.iter().any(|s| s == "--exact");
        if (exact && !args.iter().any(|s| s == TEST))
            || args.iter().any(|s| s == "--ignored")
            || args
                .windows(2)
                .any(|s| s[0] == "--skip" && TEST.contains(&*s[1].to_string_lossy()))
            || args.first().is_some_and(|s| {
                let filter = s.to_string_lossy();
                !filter.starts_with('-') && !TEST.contains(&*filter)
            })
        {
            return Ok(());
        }
        eprintln!("running {TEST}");
        // The public entry point rejects relative executable paths.
        assert!(ViGEmSink::open(Path::new("relative.exe")).is_err());
        exercise()?;
        eprintln!("test {TEST} ... ok");
        Ok(())
    }
}

fn main() -> std::io::Result<()> {
    #[cfg(windows)]
    windows::run()?;
    Ok(())
}
