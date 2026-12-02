use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};
use std::time::{Duration, Instant};

use rd_session::*;
use serde_json::json;
use uuid::Uuid;

fn u(s: &str) -> Uuid {
    Uuid::parse_str(s).unwrap()
}

#[test]
fn path_preference_lan_ipv6_p2p_relay() {
    let lan = Candidate::new(
        CandidateKind::Lan,
        SocketAddr::from((Ipv4Addr::new(192, 168, 1, 2), 5000)),
    );
    let v6 = Candidate::new(
        CandidateKind::Ipv6,
        SocketAddr::from((Ipv6Addr::LOCALHOST, 5000)),
    );
    let relay = Candidate::new(
        CandidateKind::Relay,
        SocketAddr::from((Ipv4Addr::new(203, 0, 113, 1), 3478)),
    );
    assert_eq!(
        choose_path(&[relay.clone(), v6.clone(), lan.clone()])
            .unwrap()
            .path,
        PathKind::Lan
    );
    assert_eq!(
        choose_path(&[relay.clone(), v6.clone()]).unwrap().path,
        PathKind::Ipv6
    );
    assert_eq!(
        choose_path(std::slice::from_ref(&relay)).unwrap().path,
        PathKind::Relay
    );
    assert_eq!(
        choose_path(&[Candidate::new(
            CandidateKind::ServerReflexive,
            relay.address
        )])
        .unwrap()
        .path,
        PathKind::P2p
    );
    assert!(choose_path(&[]).is_none());
}

#[test]
fn path_machine_transitions_and_relay_recheck() {
    let now = Instant::now();
    let mut m = PathMachine::new(now);
    assert_eq!(m.phase(), PathPhase::Inviting);
    m.approve();
    m.start_checking();
    let relay = Candidate::new(
        CandidateKind::Relay,
        SocketAddr::from((Ipv4Addr::new(203, 0, 113, 1), 3478)),
    );
    let decision = m.select(&[relay], now).unwrap();
    assert_eq!(decision.path, PathKind::Relay);
    m.secure();
    assert_eq!(m.phase(), PathPhase::Active);
    assert!(!m.relay_recheck_due(now + Duration::from_secs(29)));
    assert!(m.relay_recheck_due(now + Duration::from_secs(30)));
    m.relay_recheck_failed(now + Duration::from_secs(30));
    assert!(!m.relay_recheck_due(now + Duration::from_secs(31)));
    assert!(m.relay_recheck_due(now + Duration::from_secs(90)));
    let direct = Candidate::new(
        CandidateKind::Lan,
        SocketAddr::from((Ipv4Addr::new(192, 168, 1, 2), 5000)),
    );
    let direct_decision = choose_path(&[direct]).unwrap();
    assert!(!m.direct_path_stable(now + Duration::from_secs(100)));
    assert!(m.direct_path_stable(now + Duration::from_secs(104)));
    m.switch_to_direct(direct_decision);
    assert_eq!(m.phase(), PathPhase::Active);
}

#[test]
fn generation_guard_rejects_duplicate_and_stale() {
    let sid = u("00000000-0000-4000-8000-000000000003");
    let from = u("00000000-0000-4000-8000-000000000001");
    let id = u("00000000-0000-4000-8000-00000000000b");
    let frame = json!({
        "v": 1, "type": "session.invite", "id": id, "from": from, "to": u("00000000-0000-4000-8000-000000000002"),
        "sid": sid, "generation": 1, "key_version": 1, "payload": {}
    });
    let mut g = GenerationGuard::new(sid);
    let meta = g.accept(&frame).unwrap();
    assert_eq!(meta.from, from);
    assert_eq!(g.accept(&frame), Err(GenerationReject::Duplicate));
    let mut stale = frame.clone();
    stale["generation"] = json!(2);
    stale["id"] = json!(u("00000000-0000-4000-8000-00000000000c"));
    assert!(matches!(
        g.accept(&stale),
        Err(GenerationReject::StaleGeneration { .. })
    ));
    let mut wrong_sid = frame.clone();
    wrong_sid["sid"] = json!(Uuid::new_v4());
    assert!(matches!(
        g.accept(&wrong_sid),
        Err(GenerationReject::WrongSession)
    ));
    g.new_session(Uuid::new_v4());
    assert_eq!(g.generation(), 1);
    assert_eq!(g.seen_count(), 0);
}

#[test]
fn dtls_three_way_matches_vectors_and_rejects_tamper() {
    let v: serde_json::Value =
        serde_json::from_str(include_str!("../../../protocol/v1/vectors.json")).unwrap();
    let frames = v["signaling"].as_array().unwrap();
    for frame in frames {
        if frame["type"] != "rtc.offer" && frame["type"] != "rtc.answer" {
            continue;
        }
        let from = frame["from"].as_str().unwrap();
        let cert = rd_identity::decode_b64url(v["dtls_cert_der"][from].as_str().unwrap()).unwrap();
        let sdp = frame["payload"]["sdp"].as_str().unwrap();
        let signed = frame["payload"]["fingerprint_sha256"].as_str().unwrap();
        let ok = verify_three_way(signed, sdp, std::slice::from_ref(&cert)).unwrap();
        assert_eq!(ok.certificate_fingerprint, signed);
        let mut bad = signed.to_string();
        bad.replace_range(0..2, "00");
        assert!(verify_three_way(&bad, sdp, &[cert]).is_err());
    }
}

#[test]
fn magic_packet_shape() {
    let packet = magic_packet([0x00, 0x11, 0x22, 0x33, 0x44, 0x55]);
    assert_eq!(packet.len(), 102);
    assert_eq!(&packet[..6], &[0xFF; 6]);
    for i in 0..16 {
        assert_eq!(
            &packet[6 + i * 6..12 + i * 6],
            &[0x00, 0x11, 0x22, 0x33, 0x44, 0x55]
        );
    }
}

#[tokio::test]
async fn media_engine_trait_builtin_and_bridge() {
    let format = Format {
        width: 1920,
        height: 1080,
        fps: 60,
        codec: "h264".into(),
        chroma: "420".into(),
        depth: 8,
        hdr: false,
    };
    let builtin = engine::BuiltinRtcEngine::new(format.clone());
    let caps = builtin.probe().await.unwrap();
    assert!(caps.available);
    assert_eq!(caps.mode, MediaMode::BuiltinRtc);
    builtin
        .start(EngineStart {
            sid: Uuid::new_v4(),
            generation: 1,
            mode: MediaMode::BuiltinRtc,
            format: format.clone(),
            audio: true,
            bridge: None,
        })
        .await
        .unwrap();
    let bridge = engine::BridgeGameStreamEngine;
    let caps = bridge.probe().await.unwrap();
    assert!(!caps.available);
    let err = bridge
        .start(EngineStart {
            sid: Uuid::new_v4(),
            generation: 1,
            mode: MediaMode::BridgeGamestream,
            format,
            audio: true,
            bridge: None,
        })
        .await
        .unwrap_err();
    assert!(matches!(err, engine::EngineError::CapabilityUnavailable(_)));
}
