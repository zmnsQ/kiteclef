use std::time::Duration;

use rd_rtc::*;

fn tamper_fingerprint(sdp: &str) -> String {
    let zeros = (0..32).map(|_| "00").collect::<Vec<_>>().join(":");
    let mut lines = Vec::new();
    for line in sdp.lines() {
        if line.starts_with("a=fingerprint:sha-256 ") {
            lines.push(format!("a=fingerprint:sha-256 {zeros}"));
        } else {
            lines.push(line.to_string());
        }
    }
    lines.join("\r\n") + "\r\n"
}

#[tokio::test]
async fn local_p2p_data_channels_and_certificates() {
    let a = RtcEngine::new(RtcConfig::local()).await.expect("engine a");
    let b = RtcEngine::new(RtcConfig::local()).await.expect("engine b");

    let offer = a.create_offer().await.expect("offer");
    let answer = b.accept_offer(&offer).await.expect("answer");
    a.accept_answer(&answer).await.expect("accept answer");

    tokio::time::timeout(Duration::from_secs(20), async {
        a.wait_connected().await.expect("a connected");
        b.wait_connected().await.expect("b connected");
    })
    .await
    .expect("connect timeout");

    // Wait for DCEP open on both sides before sending.
    a.wait_channel_open(CTRL).await.expect("a ctrl open");
    b.wait_channel_open(CTRL).await.expect("b ctrl open");
    a.wait_channel_open(FILE).await.expect("a file open");
    b.wait_channel_open(FILE).await.expect("b file open");

    // Ctrl text both ways.
    a.send_text(CTRL, "{\"type\":\"session.ready\"}")
        .await
        .expect("send ctrl");
    let got = b
        .recv_text(CTRL, Duration::from_secs(5))
        .await
        .expect("recv ctrl");
    assert_eq!(got, "{\"type\":\"session.ready\"}");

    // Binary file channel.
    let chunk = vec![1u8, 2, 3, 4, 5];
    a.send_binary(FILE, &chunk).await.expect("send file");
    let got = b
        .recv_binary(FILE, Duration::from_secs(5))
        .await
        .expect("recv file");
    assert_eq!(got, chunk);

    // Three-way certificate check on both sides.
    let offer_fp = rd_identity::sdp_fingerprint_sha256(&offer).expect("offer fp");
    let answer_fp = rd_identity::sdp_fingerprint_sha256(&answer).expect("answer fp");
    let a_sees_b = a.remote_certificates().await.expect("a sees b cert");
    let b_sees_a = b.remote_certificates().await.expect("b sees a cert");
    rd_identity::verify_dtls_fingerprint(&answer_fp, &answer, &a_sees_b[0]).expect("a verifies b");
    rd_identity::verify_dtls_fingerprint(&offer_fp, &offer, &b_sees_a[0]).expect("b verifies a");
    assert_eq!(
        hex::encode(a.remote_certificate_sha256().await.unwrap()),
        answer_fp
    );
    assert_eq!(
        hex::encode(b.remote_certificate_sha256().await.unwrap()),
        offer_fp
    );

    a.close().await.ok();
    b.close().await.ok();
}

#[tokio::test]
async fn tampered_dtls_fingerprint_does_not_connect() {
    let cfg = RtcConfig {
        connect_timeout: Duration::from_secs(3),
        ..RtcConfig::local()
    };
    let a = RtcEngine::new(cfg.clone()).await.expect("engine a");
    let b = RtcEngine::new(cfg).await.expect("engine b");
    let offer = a.create_offer().await.expect("offer");
    let tampered = tamper_fingerprint(&offer);
    let answer = match b.accept_offer(&tampered).await {
        Ok(answer) => answer,
        Err(_) => return, // rejected at SDP/DTLS setup
    };
    let _ = a.accept_answer(&answer).await;
    let result =
        tokio::time::timeout(Duration::from_secs(8), async { a.wait_connected().await }).await;
    assert!(
        result.is_err() || result.as_ref().map(|r| r.is_err()).unwrap_or(true),
        "tampered fingerprint must not connect"
    );
}

#[tokio::test]
async fn guest_disallows_extra_sctp_channels_but_control_still_works() {
    let viewer = RtcEngine::new(RtcConfig::local()).await.unwrap();
    let host = RtcEngine::with_base_channels(RtcConfig::local(), None, &[false])
        .await
        .unwrap();
    let offer = viewer.create_offer().await.unwrap();
    let answer = host.accept_offer(&offer).await.unwrap();
    viewer.accept_answer(&answer).await.unwrap();
    host.wait_channel_open(CTRL).await.unwrap();
    viewer.wait_channel_open(CTRL).await.unwrap();

    // A legacy viewer can send a DCEP OPEN without a ready advertisement.
    // The restricted Host closes it instead of admitting it to the registry.
    let label = "rd.ports.v1";
    assert!(host.create_extension_channel(label).await.is_err());
    viewer.create_extension_channel(label).await.unwrap();
    let channel = viewer.wait_channel(label).await.unwrap();
    tokio::time::timeout(Duration::from_secs(3), async {
        while let Some(event) = channel.poll().await {
            if matches!(event, webrtc::data_channel::DataChannelEvent::OnClose) {
                break;
            }
        }
    })
    .await
    .expect("guest must explicitly close the unsolicited channel");
    viewer.send_text(CTRL, "still here").await.unwrap();
    assert_eq!(
        host.recv_text(CTRL, Duration::from_secs(3)).await.unwrap(),
        "still here"
    );
    viewer.close().await.unwrap();
    host.close().await.unwrap();
}
