use std::time::Duration;

use anyhow::Result;
use clap::Parser;
use rd_input::{InputState, MotionAccumulator, MotionPayload};
use rd_rtc::{RtcConfig, RtcEngine, CTRL, FILE, MOTION};
use rd_session::{ControlClient, Register, SignalClient, SocketAuth};
use rd_transfer::{
    decode_file_chunk, encode_file_chunk, sha256_bytes, ClipboardDirection, ClipboardSync,
    FileOffer, FileReceiver,
};
use serde_json::{json, Value};
use uuid::Uuid;

#[derive(Debug, Parser)]
#[command(name = "rd-host", about = "Remote desktop host skeleton")]
struct Args {
    /// Serve the Flutter JSON-RPC endpoint on inherited standard pipes.
    #[arg(long)]
    rpc: bool,
    /// Use one device identity and select the local role for each approved session.
    #[arg(long, requires = "rpc")]
    bidirectional: bool,
    #[arg(long, default_value = if cfg!(target_os = "macos") { "screen" } else { "synthetic" }, value_parser=["screen","synthetic"])]
    source: String,
    #[arg(long,value_parser=["echo","os"])]
    input_backend: Option<String>,
    /// Run a local two-peer WebRTC/file/input/clipboard demo without a server.
    #[arg(long)]
    demo: bool,
    /// Control-plane base URL, e.g. http://127.0.0.1:8080/v1
    #[arg(long)]
    server: Option<String>,
    /// Signaling URL; derived from --server when omitted.
    #[arg(long)]
    ws: Option<String>,
    #[arg(long, default_value = "host@example.com")]
    email: String,
    #[arg(long, default_value = "change-me")]
    password: String,
    #[arg(long, default_value = "rd-host")]
    device_name: String,
    #[arg(long, default_value = "macos")]
    platform: String,
    /// After connecting the WSS, wait for and print one signaling frame.
    #[arg(long)]
    wait_invite: bool,
}

#[tokio::main]
async fn main() -> Result<()> {
    let args = Args::parse();
    rd_node::init_logging(args.rpc);
    if args.rpc {
        let os_input = args.input_backend.as_deref().map_or(
            cfg!(target_os = "macos") && args.source == "screen",
            |backend| backend == "os",
        );
        if args.bidirectional {
            return rd_node::serve_bidirectional(&args.source, os_input).await;
        }
        return rd_node::serve_with_input(true, &args.source, os_input).await;
    }
    if args.demo {
        run_demo().await
    } else if let Some(ref server) = args.server {
        run_server(server, &args).await
    } else {
        anyhow::bail!("use --demo or --server <URL>")
    }
}

async fn run_server(server: &str, args: &Args) -> Result<()> {
    let client = ControlClient::new(server);
    let tokens = client.login(&args.email, &args.password).await?;
    println!(
        "logged in account={} expires_in={}",
        tokens.account_id, tokens.expires_in
    );
    let key = rd_identity::DeviceKeypair::generate();
    let device_id = Uuid::new_v4();
    let challenge = client.create_device_challenge(device_id).await?;
    let challenge_value = serde_json::to_value(&challenge)?;
    let proof = key.sign_device_proof(&challenge_value, &key.public_key_b64())?;
    let register = Register {
        device_id,
        display_name: args.device_name.clone(),
        platform: args.platform.clone(),
        public_key: key.public_key_b64(),
        challenge_id: challenge.challenge_id,
        proof,
    };
    let device = client.register_device(&register).await?;
    println!(
        "registered device_id={} key_version={}",
        device.device_id, device.key_version
    );

    let socket_challenge = client.create_challenge(device.device_id, "socket").await?;
    let socket_value = serde_json::to_value(&socket_challenge)?;
    let socket_proof = key.sign_device_proof(&socket_value, &key.public_key_b64())?;
    let ticket = client
        .signal_ticket(
            device.device_id,
            &SocketAuth {
                challenge_id: socket_challenge.challenge_id,
                proof: socket_proof,
            },
        )
        .await?;
    let ws_url = args.ws.clone().unwrap_or_else(|| derive_ws(server));
    let mut signal = SignalClient::connect(&ws_url, &ticket.ticket).await?;
    println!("signal connected {}", ws_url);
    if args.wait_invite {
        let frame = signal.recv_frame().await?;
        println!("signal frame: {}", serde_json::to_string_pretty(&frame)?);
    }
    Ok(())
}

fn derive_ws(base: &str) -> String {
    let base = base.trim_end_matches('/');
    let ws = if let Some(rest) = base.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = base.strip_prefix("http://") {
        format!("ws://{rest}")
    } else {
        base.to_string()
    };
    format!("{ws}/signal")
}

/// Local two-peer demo: real ICE/DTLS/SCTP, file chunk, clipboard, input.
async fn run_demo() -> Result<()> {
    let host = RtcEngine::new(RtcConfig::local()).await?;
    let viewer = RtcEngine::new(RtcConfig::local()).await?;
    let offer = viewer.create_offer().await?;
    let answer = host.accept_offer(&offer).await?;
    viewer.accept_answer(&answer).await?;
    viewer.wait_connected().await?;
    host.wait_connected().await?;
    for label in [CTRL, MOTION, FILE] {
        host.wait_channel_open(label).await?;
        viewer.wait_channel_open(label).await?;
    }

    let offer_fp = rd_identity::sdp_fingerprint_sha256(&offer)?;
    let answer_fp = rd_identity::sdp_fingerprint_sha256(&answer)?;
    let host_sees_viewer = host.remote_certificates().await?;
    let viewer_sees_host = viewer.remote_certificates().await?;
    rd_session::verify_three_way(&offer_fp, &offer, &host_sees_viewer)?;
    rd_session::verify_three_way(&answer_fp, &answer, &viewer_sees_host)?;

    let sid = Uuid::new_v4();
    let mut input = InputState::new(1);
    input.on_key(0x04, true);
    let state = json!({
        "v": 1, "sid": sid, "generation": 1, "id": Uuid::new_v4(), "seq": 1,
        "type": "input.state", "payload": input.snapshot()
    });
    viewer.send_text(CTRL, &state.to_string()).await?;
    let got: Value = serde_json::from_str(&host.recv_text(CTRL, Duration::from_secs(5)).await?)?;
    assert_eq!(got["type"], "input.state");
    assert_eq!(got["payload"]["keys"][0], 4);

    input.release_all();
    let release = json!({
        "v": 1, "sid": sid, "generation": 1, "id": Uuid::new_v4(), "seq": 2,
        "type": "input.state", "payload": input.snapshot()
    });
    viewer.send_text(CTRL, &release.to_string()).await?;
    let got: Value = serde_json::from_str(&host.recv_text(CTRL, Duration::from_secs(5)).await?)?;
    assert_eq!(got["payload"]["keys"].as_array().unwrap().len(), 0);

    let mut motion = MotionAccumulator::new(1);
    assert_eq!(
        motion.on_packet(
            1,
            MotionPayload {
                x_total: 12,
                y_total: -3
            }
        ),
        Some((12, -3))
    );
    let m = json!({
        "v": 1, "sid": sid, "generation": 1, "id": Uuid::new_v4(), "seq": 1,
        "type": "input.motion", "payload": {"x_total": 12, "y_total": -3}
    });
    viewer.send_text(MOTION, &m.to_string()).await?;
    let got: Value = serde_json::from_str(&host.recv_text(MOTION, Duration::from_secs(5)).await?)?;
    let p: MotionPayload = serde_json::from_value(got["payload"].clone())?;
    assert_eq!((p.x_total, p.y_total), (12, -3));

    let mut clipboard_send = ClipboardSync::new(ClipboardDirection::Both);
    let mut clipboard_recv = ClipboardSync::new(ClipboardDirection::Both);
    let text = clipboard_send.outbound("hello clipboard").unwrap().unwrap();
    let msg = json!({
        "v": 1, "sid": sid, "generation": 1, "id": Uuid::new_v4(), "seq": 3,
        "type": "clipboard.text", "payload": text
    });
    viewer.send_text(CTRL, &msg.to_string()).await?;
    let got: Value = serde_json::from_str(&host.recv_text(CTRL, Duration::from_secs(5)).await?)?;
    let incoming = got["payload"]["text"].as_str().unwrap();
    assert_eq!(
        clipboard_recv.inbound(incoming)?,
        Some("hello clipboard".to_string())
    );

    let content = b"hello file transfer";
    let file_id = Uuid::new_v4();
    let offer_file = FileOffer {
        file_id,
        name: "demo.txt".to_string(),
        size: content.len() as u64,
        sha256: sha256_bytes(content),
    };
    let msg = json!({
        "v": 1, "sid": sid, "generation": 1, "id": Uuid::new_v4(), "seq": 4,
        "type": "file.offer", "payload": offer_file
    });
    viewer.send_text(CTRL, &msg.to_string()).await?;
    let got: Value = serde_json::from_str(&host.recv_text(CTRL, Duration::from_secs(5)).await?)?;
    let offer_file: FileOffer = serde_json::from_value(got["payload"].clone())?;
    let dir = std::env::temp_dir().join(format!("rd-demo-{}", Uuid::new_v4()));
    let mut receiver = FileReceiver::new(offer_file.clone(), &dir)?;
    let accept = receiver.accept();
    let ack = json!({
        "v": 1, "sid": sid, "generation": 1, "id": Uuid::new_v4(), "seq": 5,
        "type": "file.accept", "payload": accept
    });
    host.send_text(CTRL, &ack.to_string()).await?;

    let chunk = encode_file_chunk(sid, 1, file_id, 0, content)?;
    viewer.send_binary(FILE, &chunk).await?;
    let wire = host.recv_binary(FILE, Duration::from_secs(5)).await?;
    let (header, payload) = decode_file_chunk(&wire)?;
    receiver.write_chunk(header, payload)?;
    let result = receiver.commit()?;
    assert_eq!(result.status, rd_transfer::FileStatus::Complete);
    assert_eq!(std::fs::read(dir.join("demo.txt"))?, content);

    println!("demo ok: P2P + DTLS + input + clipboard + file");
    Ok(())
}
