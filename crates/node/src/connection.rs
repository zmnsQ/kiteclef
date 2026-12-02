//! A fresh socket always requires a signed, one-time device ticket.
use super::*;
use rd_session::control::ControlError;
use tokio::time::{sleep, timeout, Instant};

pub(super) struct Connection {
    pub control: ControlClient,
    pub id: Uuid,
    pub account: Uuid,
    pub key: DeviceKeypair,
    pub url: String,
    pub ca: Option<Vec<u8>>,
    pub epoch: Uuid,
    pub guest: bool,
}

impl Connection {
    pub(super) async fn open(&self) -> Result<SignalClient> {
        let ch = self.control.create_challenge(self.id, "socket").await?;
        ensure!(
            ch.account_id == self.account && ch.device_id == self.id && ch.purpose == "socket",
            "invalid socket ticket challenge"
        );
        let ticket = self
            .control
            .signal_ticket(
                self.id,
                &SocketAuth {
                    challenge_id: ch.challenge_id,
                    proof: self.key.sign_device_proof(
                        &serde_json::to_value(&ch)?,
                        &self.key.public_key_b64(),
                    )?,
                },
            )
            .await?;
        Ok(SignalClient::connect_with_ca(&self.url, &ticket.ticket, self.ca.as_deref()).await?)
    }

    pub(super) async fn run(
        self,
        mut ws: SignalClient,
        mut refresh_token: String,
        mut out: mpsc::Receiver<Value>,
        tx: mpsc::Sender<Incoming>,
        targets: wake::Targets,
    ) -> Result<()> {
        let mut refresh_at = Instant::now() + Duration::from_secs(810);
        let mut last_ack = Instant::now();
        let mut heartbeat = Uuid::nil();
        let mut tick = tokio::time::interval(Duration::from_secs(15));
        loop {
            let result: Result<()> = async {
                loop {
                    tokio::select! {
                        received = ws.recv_frame() => {
                            let frame = received?;
                            if frame["type"] == "ack" && frame["payload"]["request_id"] == heartbeat.to_string() {
                                last_ack = Instant::now();
                                event("heartbeat", json!({"device_id":self.id}));
                            }
                            let is_wake = frame["type"] == "wol.dispatch"
                                && frame["from"] == "server" && frame["to"] == self.id.to_string();
                            if is_wake {
                                if !self.guest {
                                    let result = wake::dispatch(&targets, self.id, &frame).await?;
                                    ws.send_frame(&result).await?;
                                }
                            } else {
                                tx.send(Incoming::Frame(self.epoch, frame)).await?;
                            }
                        }
                        _ = tokio::time::sleep_until(refresh_at) => {
                            refresh_token = self.control.refresh(&refresh_token).await?.refresh_token;
                            refresh_at = Instant::now() + Duration::from_secs(810);
                        }
                        frame = out.recv() => match frame {
                            Some(frame) => ws.send_frame(&frame).await?,
                            None => return Ok(()),
                        },
                        _ = tick.tick() => {
                            ensure!(!self.guest || last_ack.elapsed() < Duration::from_secs(45),
                                "guest heartbeat timed out");
                            heartbeat = Uuid::new_v4();
                            let frame = json!({
                                "v":1, "id":heartbeat, "from":self.id, "to":"server", "type":"heartbeat",
                                "payload":{"wake_targets":targets.keys().collect::<Vec<_>>()}
                            });
                            ws.send_frame(&frame).await?;
                        }
                    }
                }
            }.await;
            if result.is_ok() || !self.guest {
                return result;
            }
            // End old sessions before obtaining a new single-use socket ticket.
            tx.send(Incoming::GuestLink(self.epoch, false)).await?;
            let mut backoff = Duration::from_millis(250);
            loop {
                sleep(backoff).await;
                let reconnect = timeout(Duration::from_secs(8), async {
                    if Instant::now() >= refresh_at {
                        refresh_token = self.control.refresh(&refresh_token).await?.refresh_token;
                        refresh_at = Instant::now() + Duration::from_secs(810);
                    }
                    self.open().await
                })
                .await;
                match reconnect {
                    Ok(Ok(fresh)) => {
                        while out.try_recv().is_ok() {}
                        ws = fresh;
                        heartbeat = Uuid::nil();
                        last_ack = Instant::now();
                        tick.reset_immediately();
                        tx.send(Incoming::GuestLink(self.epoch, true)).await?;
                        break;
                    }
                    Ok(Err(e))
                        if matches!(
                            e.downcast_ref::<ControlError>(),
                            Some(ControlError::Status {
                                status: 401 | 403 | 404,
                                ..
                            })
                        ) =>
                    {
                        return Err(e)
                    }
                    _ => backoff = (backoff * 2).min(Duration::from_secs(5)),
                }
            }
        }
    }
}
