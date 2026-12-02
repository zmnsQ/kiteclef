use rd_mic::*;
use std::f64::consts::TAU;

fn tone(frame: usize, amplitude: f64) -> Pcm {
    std::array::from_fn(|i| {
        (amplitude * (TAU * 440. * (frame * SAMPLES + i) as f64 / f64::from(RATE)).sin()).round()
            as i16
    })
}
#[test]
fn opus_voice_udp_loopback_and_bitrate() {
    let (mut tx, mut rx) = (Sender::new().unwrap(), Receiver::new().unwrap());
    let uplink = std::net::UdpSocket::bind(("127.0.0.1", 0)).unwrap();
    let downlink = std::net::UdpSocket::bind(("127.0.0.1", 0)).unwrap();
    downlink
        .set_read_timeout(Some(std::time::Duration::from_secs(2)))
        .unwrap();
    uplink.connect(downlink.local_addr().unwrap()).unwrap();
    downlink.connect(uplink.local_addr().unwrap()).unwrap();
    let mut decoded = Vec::new();
    let mut size = 0;
    for n in 0..25 {
        let packet = tx.encode(&tone(n, 12_000.)).unwrap();
        assert!((0.25..0.27).contains(&packet.levels.rms));
        assert!((0.36..0.37).contains(&packet.levels.peak));
        size += packet.packet.len();
        uplink.send(&packet.packet).unwrap();
        let mut wire = [0; MAX_OPUS + 5];
        let bytes = downlink.recv(&mut wire).unwrap();
        decoded.extend(rx.decode(&wire[..bytes]).unwrap().unwrap());
    }
    assert!(size < decoded.len() / 3);
    // Measure waveform fidelity independent of encoder look-ahead and phase.
    let seg = &decoded[4 * SAMPLES..];
    let energy = seg.iter().map(|&s| f64::from(s).powi(2)).sum::<f64>();
    let mut re = 0.;
    let mut im = 0.;
    for (i, &s) in seg.iter().enumerate() {
        let phase = TAU * 440. * i as f64 / f64::from(RATE);
        re += f64::from(s) * phase.cos();
        im += f64::from(s) * phase.sin();
    }
    let tone_fraction = 2. * (re * re + im * im) / (energy * seg.len() as f64);
    assert!(tone_fraction > 0.90, "tone fraction {tone_fraction}");
}

#[test]
fn mute_eliminates_codec_tail_and_unmute_restores_audio() {
    let mut tx = Sender::new().unwrap();
    let mut rx = Receiver::new().unwrap();
    rx.decode(&tx.encode(&tone(0, 10000.)).unwrap().packet)
        .unwrap();
    tx.set_controls(Controls {
        muted: true,
        ..Controls::default()
    })
    .unwrap();
    let mute = tx.encode(&tone(1, 10000.)).unwrap();
    assert_eq!(mute.packet.len(), 5);
    assert_eq!(mute.levels, Levels::default());
    assert_eq!(rx.decode(&mute.packet).unwrap().unwrap(), [0; SAMPLES]);
    tx.set_controls(Controls::default()).unwrap();
    let back = rx
        .decode(&tx.encode(&tone(2, 10000.)).unwrap().packet)
        .unwrap()
        .unwrap();
    assert!(Levels::from_pcm(&back).peak > 0.1);
}
#[test]
fn gain_saturation_noise_floor_and_invalid_controls() {
    let mut tx = Sender::new().unwrap();
    let loud = [i16::MAX; SAMPLES];
    tx.set_controls(Controls {
        gain_db: 24.,
        ..Controls::default()
    })
    .unwrap();
    assert!(tx.encode(&loud).unwrap().levels.rms > 0.99);
    tx.set_controls(Controls {
        gain_db: -6.,
        ..Controls::default()
    })
    .unwrap();
    assert!((0.49..0.51).contains(&tx.encode(&loud).unwrap().levels.rms));
    for d in [f32::NAN, f32::INFINITY, 25., -61.] {
        assert!(tx
            .set_controls(Controls {
                gain_db: d,
                ..Controls::default()
            })
            .is_err());
        assert_eq!(tx.controls().gain_db, -6.);
    }
    tx.set_controls(Controls {
        noise_reduction: true,
        ..Controls::default()
    })
    .unwrap();
    let quiet = tone(0, 25.);
    assert!(tx.encode(&quiet).unwrap().levels.rms < Levels::from_pcm(&quiet).rms * 0.05);
    assert!(tx.encode(&tone(1, 12000.)).unwrap().levels.peak > 0.2);
    assert_eq!(Levels::from_pcm(&[i16::MIN]).peak, 1.);
}
#[test]
fn bounded_packets_deduplication_loss_and_wrapping() {
    let mut tx = Sender::new().unwrap();
    let mut rx = Receiver::new().unwrap();
    for wire in [
        vec![],
        vec![0x10; 5],
        vec![0x12; 5],
        vec![0x11; 6],
        vec![0x10; MAX_OPUS + 6],
    ] {
        assert!(rx.decode(&wire).is_err());
    }
    let mut p = tx.encode(&tone(0, 10000.)).unwrap().packet;
    for seq in [u32::MAX - 1, 0, 3, 23] {
        p[1..5].copy_from_slice(&seq.to_be_bytes());
        assert!(rx.decode(&p).unwrap().is_some());
        assert!(rx.decode(&p).unwrap().is_none());
    }
    let c = opus::Channels::Mono;
    let mut codec = opus::Encoder::new(RATE, c, opus::Application::Voip).unwrap();
    let mut wrong = vec![0x10, 0, 0, 0, 25];
    wrong.extend(codec.encode_vec(&[0; SAMPLES / 2], MAX_OPUS).unwrap());
    assert!(rx.decode(&wrong).is_err());
    p[1..5].copy_from_slice(&24u32.to_be_bytes());
    assert!(rx.decode(&p).unwrap().is_some());
}

#[cfg(windows)]
#[test]
fn windows_wasapi_input_format_query() {
    use cpal::traits::{DeviceTrait, HostTrait};
    let host = cpal::default_host();
    assert_eq!(host.id(), cpal::HostId::Wasapi);
    if let Some(device) = host.default_input_device() {
        let format = device
            .default_input_config()
            .expect("query default WASAPI input format");
        assert!(format.channels() > 0 && format.sample_rate().0 > 0);
        println!(
            "WASAPI default input format: {} channels, {} Hz, {:?}",
            format.channels(),
            format.sample_rate().0,
            format.sample_format()
        );
    } else {
        println!("WASAPI queried; no default microphone");
    }
}
