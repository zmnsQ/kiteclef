//! Session-local capability and reply routing for the signed display catalog.
use super::*;
use crate::office::Office;
use crate::virtual_display::Lease;
use rd_rtc::RtcEngine;
use std::time::Instant;

#[derive(Default)]
pub(super) struct DisplayControl {
    pub extended: bool,
    pub windows_host: bool,
    pub authorized: bool,
    pub profiles: Vec<Value>,
    pub lease: Option<Lease>,
    pub restore: Option<(Value, Instant)>,
    pending: Option<(Uuid, Instant, oneshot::Sender<Result<Value>>)>,
    pub incoming: Option<(Uuid, String, Value)>,
}
impl DisplayControl {
    pub fn snapshot(&self) -> Value {
        json!({"extended_profiles":self.extended,"profile_formats":self.profiles,"remote_virtual_display":self.windows_host,"virtual_display_authorized":self.authorized})
    }
    pub fn expire(&mut self) {
        if self.pending.as_ref().is_some_and(|(_, at, reply)| {
            at.elapsed() >= Duration::from_secs(150) || reply.is_closed()
        }) {
            let (_, _, reply) = self.pending.take().unwrap();
            let _ = reply.send(Err(anyhow!("remote virtual display request timed out")));
        }
    }
}
impl Office {
    pub(super) fn display_snapshot(&self) -> Value {
        let mut snapshot = self.display.snapshot();
        snapshot["sid"] = json!(self.sid);
        snapshot["generation"] = json!(1);
        snapshot["remote_profiles"] = json!(self.remote_profiles);
        snapshot
    }
    pub(super) async fn publish_display(&mut self, pc: &RtcEngine) -> Result<()> {
        let snapshot = self.display_snapshot();
        event("session.display_capabilities", snapshot);
        if self.display.extended && self.host {
            self.send(pc, "display.capabilities", self.display.snapshot())
                .await?;
        }
        Ok(())
    }
    pub(super) fn accept_display(&mut self, p: &Value) -> Result<()> {
        ensure!(
            self.display.extended && !self.host,
            "unexpected display capability message"
        );
        let profiles = p["profile_formats"]
            .as_array()
            .filter(|v| v.len() <= 96)
            .context("invalid display capability list")?;
        let codec = self
            .formats
            .first()
            .and_then(|f| f["codec"].as_str())
            .unwrap_or("h264");
        for v in profiles {
            let profile = crate::profiles::request(v, codec)?;
            ensure!(
                self.formats.contains(&profile.format()),
                "display profile outside signed catalog"
            );
        }
        self.display.profiles = profiles.clone();
        self.display.windows_host = p["remote_virtual_display"] == true;
        self.display.authorized =
            self.display.windows_host && p["virtual_display_authorized"] == true;
        Ok(())
    }
    pub(super) async fn submit_display(&mut self, pc: &RtcEngine, req: Request) {
        self.display.expire();
        let result = async {
            ensure!(
                !self.host
                    && req.params["target"] == "host"
                    && self.display.extended
                    && self.display.windows_host,
                "CAPABILITY_UNAVAILABLE: remote Windows display control unavailable"
            );
            ensure!(self.allowed("view"), "FORBIDDEN: missing view grant");
            if req.method != "virtual_display.list" {
                ensure!(
                    self.display.authorized && self.allowed("input"),
                    "FORBIDDEN: session Host has not authorized display changes"
                );
            }
            ensure!(
                self.display.pending.is_none(),
                "CONFLICT: remote display operation in progress"
            );
            let mut p = req.params;
            p.as_object_mut()
                .context("invalid request")?
                .remove("target");
            self.send(
                pc,
                "display.vdd.request",
                json!({"method":req.method,"params":p}),
            )
            .await
        }
        .await;
        match result {
            Ok(id) => self.display.pending = Some((id, Instant::now(), req.reply)),
            Err(e) => {
                let _ = req.reply.send(Err(e));
            }
        }
    }
    pub(super) async fn display_control(
        &mut self,
        pc: &RtcEngine,
        t: &str,
        f: &Value,
    ) -> Result<()> {
        ensure!(self.display.extended, "unnegotiated display control");
        let p = &f["payload"];
        match t {
            "display.capabilities" => {
                self.accept_display(p)?;
                event("session.display_capabilities", self.display_snapshot());
            }
            "display.vdd.request" if self.host => {
                let id = id(f, "id")?;
                let m = val(p, "method")?;
                let listed = m == "virtual_display.list";
                if self.display.windows_host
                    && self.allowed("view")
                    && (listed
                        || (self.display.authorized
                            && self.allowed("input")
                            && matches!(m, "virtual_display.create" | "virtual_display.remove")))
                    && self.display.incoming.is_none()
                    && !self.display_operation
                {
                    self.display.incoming = Some((id, m.to_owned(), p["params"].clone()));
                } else {
                    self.send(pc,"display.vdd.result",json!({"request_id":id,"error":"FORBIDDEN: remote display operation unavailable or busy"})).await?;
                }
            }
            "display.vdd.result" if !self.host => {
                let id = id(p, "request_id")?;
                if self
                    .display
                    .pending
                    .as_ref()
                    .is_some_and(|(pending, _, _)| *pending == id)
                {
                    let (_, _, reply) = self.display.pending.take().unwrap();
                    let result = if let Some(e) = p["error"].as_str() {
                        Err(anyhow!("{e}"))
                    } else {
                        Ok(p["result"].clone())
                    };
                    let _ = reply.send(result);
                }
            }
            _ => bail!("invalid display operation"),
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rd_rtc::CTRL;

    async fn deliver(receiver: &mut Office, peer: &RtcEngine) -> Result<()> {
        let raw = peer.recv_text(CTRL, Duration::from_secs(5)).await?;
        receiver.control(peer, &raw, CTRL).await
    }

    #[tokio::test]
    async fn profile_requests_and_scoped_display_replies_cross_dtls() -> Result<()> {
        let a = RtcEngine::new(rd_rtc::RtcConfig::local()).await?;
        let b = RtcEngine::new(rd_rtc::RtcConfig::local()).await?;
        let offer = a.create_offer().await?;
        a.accept_answer(&b.accept_offer(&offer).await?).await?;
        a.wait_channel_open(CTRL).await?;
        b.wait_channel_open(CTRL).await?;
        let sid = Uuid::new_v4();
        let dir = tempfile::tempdir()?;
        let grants = vec!["view".into(), "input".into()];
        let mut host = Office::new(sid, true, dir.path().into(), grants.clone());
        let mut viewer = Office::new(sid, false, dir.path().into(), grants);
        let format = crate::profiles::preset("uhd144", "h264")?;
        for peer in [&mut host, &mut viewer] {
            peer.formats = vec![format.format()];
            peer.display.extended = true;
        }
        host.display.profiles = vec![json!(format)];
        host.display.windows_host = true;
        viewer.remote_profiles = true;
        host.publish_display(&a).await?;
        deliver(&mut viewer, &b).await?;
        assert_eq!(viewer.display.snapshot()["profile_formats"][0]["fps"], 144);
        viewer
            .command(&b, "media.profile.request", &json!(format))
            .await?;
        deliver(&mut host, &a).await?;
        assert_eq!(host.requested_profile.take(), Some(json!(format)));

        let command = |method: &str| {
            let (reply, wait) = oneshot::channel();
            (
                Request {
                    method: method.into(),
                    params: json!({"target":"host","display_id":"leased"}),
                    reply,
                },
                wait,
            )
        };
        let (denied, ack) = command("virtual_display.remove");
        viewer.submit_display(&b, denied).await;
        assert!(ack.await?.is_err());
        let (list, ack) = command("virtual_display.list");
        viewer.submit_display(&b, list).await;
        deliver(&mut host, &a).await?;
        let (id, method, _) = host.display.incoming.take().context("missing request")?;
        assert_eq!(method, "virtual_display.list");
        host.send(
            &a,
            "display.vdd.result",
            json!({"request_id":id,"result":{"driver_installed":false}}),
        )
        .await?;
        deliver(&mut viewer, &b).await?;
        assert_eq!(ack.await??["driver_installed"], false);
        // The Host must independently reject a stale/forged viewer-side grant.
        viewer.display.authorized = true;
        let (remove, ack) = command("virtual_display.remove");
        viewer.submit_display(&b, remove).await;
        deliver(&mut host, &a).await?;
        assert!(host.display.incoming.is_none());
        deliver(&mut viewer, &b).await?;
        assert!(ack.await?.is_err());
        host.display.authorized = true;
        let (remove, _ack) = command("virtual_display.remove");
        viewer.submit_display(&b, remove).await;
        deliver(&mut host, &a).await?;
        assert_eq!(
            host.display
                .incoming
                .take()
                .context("missing authorized request")?
                .1,
            "virtual_display.remove"
        );
        a.close().await?;
        b.close().await?;
        Ok(())
    }
}
