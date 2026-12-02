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

pub(super) struct Renewal {
    account: Option<auth::Account>,
    guest: Option<String>,
    at: Option<Instant>,
}
impl Renewal {
    pub fn new(account: Option<auth::Account>, guest: Option<String>) -> Self {
        let delay = account
            .as_ref()
            .and_then(|a| a.delay)
            .or_else(|| guest.as_ref().map(|_| Duration::from_secs(810)));
        Self {
            account,
            guest,
            at: delay.map(|d| Instant::now() + d),
        }
    }
    async fn refresh(&mut self, control: &ControlClient) -> Result<()> {
        let delay = if let Some(token) = self.guest.as_mut() {
            let t = control.refresh(token).await?;
            *token = t.refresh_token;
            Duration::from_secs(810)
        } else if let Some(account) = &self.account {
            match account.rotate().await {
                Ok((delay, _)) => delay,
                Err(e)
                    if e.downcast_ref::<reqwest::Error>().is_some()
                        || e.downcast_ref::<auth::HttpError>()
                            .is_some_and(|e| e.status == 429 || e.status >= 500) =>
                {
                    Duration::from_secs(5)
                }
                Err(e) => return Err(e),
            }
        } else {
            return Ok(());
        };
        self.at = Some(Instant::now() + delay);
        Ok(())
    }
}
async fn due(at: Option<Instant>) {
    match at {
        Some(at) => tokio::time::sleep_until(at).await,
        None => std::future::pending().await,
    }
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
        mut renewal: Renewal,
        mut out: mpsc::Receiver<Value>,
        tx: mpsc::Sender<Incoming>,
        targets: wake::Targets,
    ) -> Result<()> {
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
                        _ = due(renewal.at) => renewal.refresh(&self.control).await?,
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
                    if renewal.at.is_some_and(|at| Instant::now() >= at) {
                        renewal.refresh(&self.control).await?;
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
