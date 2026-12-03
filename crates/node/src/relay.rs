//! Route only the reply to this session's TURN request. A late ticket or denial
//! must never enter the SDP/ICE message queue.
use super::*;
use rd_rtc::RtcConfig;

pub(super) struct Request {
    id: Uuid,
    reply: oneshot::Receiver<Value>,
}
pub(super) struct Reply {
    pub id: Uuid,
    reply: Option<oneshot::Sender<Value>>,
}

pub(super) fn channel() -> (Request, Reply) {
    let id = Uuid::new_v4();
    let (send, recv) = oneshot::channel();
    (
        Request { id, reply: recv },
        Reply {
            id,
            reply: Some(send),
        },
    )
}

impl Reply {
    pub fn deliver(&mut self, sid: Uuid, frame: &Value) -> bool {
        if frame["from"] != "server" || frame["payload"]["request_id"] != self.id.to_string() {
            return false;
        }
        match frame["type"].as_str() {
            Some("error") => {}
            Some("relay.ticket") if frame["sid"] == sid.to_string() && frame["generation"] == 1 => {
            }
            _ => return false,
        }
        if let Some(reply) = self.reply.take() {
            let _ = reply.send(frame.clone());
        }
        true
    }
}
impl Request {
    pub async fn configure(
        self,
        cfg: &mut RtcConfig,
        wire: &mpsc::Sender<Value>,
        from: Uuid,
        sid: Uuid,
    ) -> Result<Option<(String, String)>> {
        let force = cfg.relay_only;
        let reason = if force { "test_force" } else { "refresh" };
        let fetch = async {
            wire.send(json!({"v":1,"id":self.id,"from":from,"to":"server","sid":sid,"generation":1,"type":"relay.request","payload":{"reason":reason}})).await?;
            let f = self.reply.await?;
            let p = &f["payload"];
            ensure!(
                f["type"] == "relay.ticket",
                "TURN unavailable: {}",
                p["code"]
            );
            let user = val(p, "username")?;
            let password = val(p, "credential")?;
            ensure!(
                !user.is_empty() && !password.is_empty(),
                "empty TURN credentials"
            );
            let urls: Vec<String> = serde_json::from_value(p["urls"].clone())?;
            cfg.add_turn_urls(&urls)?;
            Ok((user.to_owned(), password.to_owned()))
        };
        let limit = Duration::from_secs(if force { 10 } else { 2 });
        let result = tokio::time::timeout(limit, fetch)
            .await
            .context("TURN request timed out")
            .and_then(|r| r);
        if force {
            result.map(Some)
        } else {
            Ok(result.ok())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    async fn attempt(force: bool, fail: bool) -> Result<(RtcConfig, bool)> {
        let sid = Uuid::new_v4();
        let (request, mut reply) = channel();
        let (wire, mut sent) = mpsc::channel(1);
        let mut cfg = RtcConfig {
            relay_only: force,
            ice_servers: vec!["stun:example.test".into()],
            ..Default::default()
        };
        let response = async {
            let frame: Value = sent.recv().await.unwrap();
            assert_eq!(
                frame["payload"]["reason"],
                if force { "test_force" } else { "refresh" }
            );
            let kind = if fail { "error" } else { "relay.ticket" };
            let mut f = json!({"from":"server","sid":sid,"generation":1,"type":kind,"payload":{"request_id":Uuid::new_v4(),"code":"RELAY_UNAVAILABLE","urls":["turn:example.test:3478"],"username":"test","credential":"secret"}});
            assert!(!reply.deliver(sid, &f));
            f["payload"]["request_id"] = frame["id"].clone();
            assert!(reply.deliver(sid, &f));
            assert!(reply.deliver(sid, &f)); // duplicate never escapes into the ICE queue
        };
        let (result, ()) = tokio::join!(
            request.configure(&mut cfg, &wire, Uuid::new_v4(), sid),
            response
        );
        Ok((cfg, result?.is_some()))
    }
    #[tokio::test]
    async fn optional_tickets_add_turn_to_stun_and_refusal_preserves_direct_ice() {
        let (cfg, creds) = attempt(false, false).await.unwrap();
        assert!(creds && !cfg.relay_only && cfg.ice_servers.len() == 2);
        let (cfg, creds) = attempt(false, true).await.unwrap();
        assert!(!creds && cfg.ice_servers == ["stun:example.test"]);
        assert!(attempt(true, true).await.is_err());
    }
    #[tokio::test]
    async fn missing_optional_ticket_is_bounded_and_late_response_is_consumed() {
        let (request, mut reply) = channel();
        let (wire, _sent) = mpsc::channel(1);
        let sid = Uuid::new_v4();
        let mut cfg = RtcConfig::default();
        assert!(tokio::time::timeout(
            Duration::from_secs(3),
            request.configure(&mut cfg, &wire, Uuid::new_v4(), sid)
        )
        .await
        .unwrap()
        .unwrap()
        .is_none());
        assert!(reply.deliver(sid,&json!({"type":"error","from":"server","payload":{"request_id":reply.id,"code":"RELAY_UNAVAILABLE"}})));
    }
}
