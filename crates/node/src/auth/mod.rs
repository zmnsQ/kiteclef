mod http;
mod store;
use super::*;
pub(super) use http::HttpError;
use http::{Endpoint, Tokens};
use reqwest::{Method, StatusCode};
use store::{Session, Store, Trust};
use tokio::time::Instant;

enum GrantKind {
    Login,
    RememberDevice,
    Registration,
}
#[derive(Clone)]
pub(super) struct Account {
    endpoint: Endpoint,
    store: Store,
    pub email: String,
    name: String,
    family: Uuid,
    revision: u64,
    id: Uuid,
    pub delay: Option<Duration>,
}
pub(super) struct PendingLogin {
    endpoint: Endpoint,
    email: String,
    name: String,
    id: String,
    expires: Instant,
}
pub(super) struct Prepared {
    pub control: ControlClient,
    pub server: String,
    pub ca: Option<Vec<u8>>,
    pub account_id: Uuid,
    pub name: String,
    pub account: Option<Account>,
}
impl Account {
    fn prepared(&self) -> Prepared {
        Prepared {
            control: self.endpoint.control.clone(),
            server: self.endpoint.server.clone(),
            ca: self.endpoint.ca.clone(),
            account_id: self.id,
            name: self.name.clone(),
            account: Some(self.clone()),
        }
    }
    /// Serialize across processes as the server consumes a refresh token on use.
    pub async fn rotate(&self) -> Result<(Duration, u64)> {
        let mut locked = self.store.lock(&self.endpoint.server).await?;
        // Bind this rotation to a durable id. Persisting it before the first
        // send means a lost response, a retry or a process restart all replay
        // the same key and retrieve the same server-side result instead of
        // re-consuming the refresh credential.
        let request_id = match locked.data.session.as_ref() {
            Some(s) if s.family == self.family => match &s.refresh_request_id {
                Some(id) => id.clone(),
                None => {
                    let id = Uuid::new_v4().to_string();
                    if let Some(s) = locked.data.session.as_mut() {
                        s.refresh_request_id = Some(id.clone());
                    }
                    locked.save()?;
                    id
                }
            },
            _ => bail!("EXPIRED: saved login was replaced"),
        };
        let refresh_token = locked
            .data
            .session
            .as_ref()
            .context("missing saved session")?
            .refresh_token
            .clone();
        let response = self
            .endpoint
            .request_keyed(
                Method::POST,
                "/auth/refresh",
                Some(&json!({"refresh_token":refresh_token})),
                false,
                Some(&request_id),
            )
            .await;
        let v = match response {
            Ok((_, v)) => v,
            Err(e) if http::status(&e) == Some(401) => {
                locked.data.session = None;
                locked.save()?;
                return Err(e);
            }
            Err(e) => return Err(e), // keep the id on disk for a later replay
        };
        let t = Tokens::read(&v, true)?;
        ensure!(
            self.id == t.account,
            "IDENTITY_MISMATCH: refreshed account changed"
        );
        let session = locked
            .data
            .session
            .as_mut()
            .context("missing saved session")?;
        session.refresh_token = t
            .refresh
            .context("invalid refresh response: missing rotated credential")?;
        session.refresh_expires_at = t.refresh_expiry;
        session.refresh_request_id = None;
        session.revision = session
            .revision
            .checked_add(1)
            .context("invalid credential revision")?;
        let revision = session.revision;
        locked.save()?;
        self.endpoint.control.set_token(t.access);
        Ok((t.delay, revision))
    }
    pub async fn clear_session(&self) -> Result<()> {
        let mut l = self.store.lock(&self.endpoint.server).await?;
        if l.data
            .session
            .as_ref()
            .is_some_and(|s| s.family == self.family && s.revision == self.revision)
        {
            l.data.session = None;
            l.save()?;
        }
        Ok(())
    }
    async fn logout(&self, forget: bool) -> Result<Value> {
        let body = self.store.lock(&self.endpoint.server).await?.take_logout(
            Some(self.family),
            Some(&self.email),
            forget,
        )?;
        let revoked = self
            .endpoint
            .request(Method::POST, "/auth/logout", Some(&body), true)
            .await
            .is_ok();
        self.endpoint.control.set_token(None);
        Ok(json!({"logged_out":true,"server_revoked":revoked}))
    }
    async fn trusted(&self) -> Result<Value> {
        let (_, v) = self
            .endpoint
            .request(Method::GET, "/auth/trusted-devices", None, true)
            .await?;
        let rows = v["devices"]
            .as_array()
            .context("invalid trusted device list")?;
        if let Some(id) = rows
            .iter()
            .find(|r| r["current"] == true || r["is_current"] == true)
            .and_then(|r| r["id"].as_str())
        {
            let mut l = self.store.lock(&self.endpoint.server).await?;
            if l.data
                .session
                .as_ref()
                .is_some_and(|s| s.family == self.family)
            {
                if let Some(t) = l.data.trusted.get_mut(&self.email) {
                    t.id = Some(id.into());
                    l.save()?;
                }
            }
        }
        Ok(v)
    }
    async fn revoke(&self, id: &str) -> Result<Value> {
        ensure!(
            !id.is_empty()
                && id.len() <= 256
                && id
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_')),
            "INVALID_MESSAGE: invalid trusted device id"
        );
        self.endpoint
            .request(
                Method::DELETE,
                &format!("/auth/trusted-devices/{id}"),
                None,
                true,
            )
            .await?;
        let mut l = self.store.lock(&self.endpoint.server).await?;
        if l.data
            .trusted
            .get(&self.email)
            .and_then(|t| t.id.as_deref())
            == Some(id)
        {
            l.data.trusted.remove(&self.email);
            l.save()?;
        }
        Ok(json!({}))
    }
}
impl Node {
    fn auth_store(&self) -> Store {
        let slot = match self.mode {
            NodeMode::Bidirectional => "desktop",
            NodeMode::Fixed(r) => r.name(),
        };
        Store(self.identity_dir.join("auth-v1").join(slot))
    }
    pub(super) fn auth_name(&self, p: &Value) -> String {
        p["device_name"]
            .as_str()
            .or(p["name"].as_str())
            .or(p["display_name"].as_str())
            .unwrap_or(match self.mode {
                NodeMode::Bidirectional => "Desktop",
                NodeMode::Fixed(Role::Host) => "Host",
                NodeMode::Fixed(Role::Viewer) => "Viewer",
            })
            .into()
    }
    async fn save_login(
        &self,
        endpoint: Endpoint,
        email: String,
        name: String,
        v: &Value,
        grant: GrantKind,
    ) -> Result<Account> {
        let t = Tokens::read(v, !matches!(grant, GrantKind::Registration))?;
        if let Some(returned) = v["user"]["email"].as_str() {
            ensure!(
                returned.trim().to_lowercase() == email,
                "IDENTITY_MISMATCH: login email changed"
            );
        }
        let store = self.auth_store();
        let family = Uuid::new_v4();
        let mut l = store.lock(&endpoint.server).await?;
        let delay = t.refresh.as_ref().map(|_| t.delay);
        l.data.last_email = Some(email.clone());
        l.data.session = t.refresh.map(|refresh_token| Session {
            family,
            revision: 0,
            account: t.account,
            email: email.clone(),
            device_name: name.clone(),
            refresh_token,
            refresh_expires_at: t.refresh_expiry,
            refresh_request_id: None,
        });
        if matches!(grant, GrantKind::RememberDevice) {
            if let Some(token) = v["trust_token"].as_str().filter(|s| !s.is_empty()) {
                l.data.trusted.insert(
                    email.clone(),
                    Trust {
                        token: token.into(),
                        id: v["trusted_device_id"]
                            .as_str()
                            .or(v["trust_id"].as_str())
                            .map(str::to_owned),
                    },
                );
            }
        }
        l.save()?;
        store.remember(&endpoint.server)?;
        endpoint.control.set_token(t.access);
        Ok(Account {
            endpoint,
            store,
            email,
            name,
            family,
            revision: 0,
            id: t.account,
            delay,
        })
    }
    async fn password_login(&mut self, p: &Value) -> Result<Value> {
        ensure!(self.login.is_none(), "CONFLICT: already signed in");
        let endpoint = endpoint(p)?;
        let email = val(p, "email")?.trim().to_lowercase();
        let name = self.auth_name(p);
        let legacy = json!({"email":email,"password":val(p,"password")?});
        let mut body = legacy.clone();
        body["device_name"] = json!(name);
        let store = self.auth_store();
        if store.exists(&endpoint.server)? {
            if let Some(t) = store.lock(&endpoint.server).await?.data.trusted.get(&email) {
                body["trust_token"] = json!(t.token);
            }
        }
        let response = endpoint
            .request(Method::POST, "/auth/login", Some(&body), false)
            .await;
        let (status, v) = match response {
            Err(e)
                if http::status(&e) == Some(400)
                    && e.downcast_ref::<HttpError>().is_some_and(|e| {
                        matches!(
                            e.code.as_str(),
                            "INVALID_MESSAGE" | "INVALID_REQUEST" | "BAD_REQUEST"
                        )
                    }) =>
            {
                endpoint
                    .request(Method::POST, "/auth/login", Some(&legacy), false)
                    .await?
            }
            r => r?,
        };
        if status == StatusCode::ACCEPTED {
            ensure!(v["mfa_required"] == true, "invalid login challenge");
            let challenge = val(&v, "challenge_id")?.to_owned();
            let seconds = v["expires_in"]
                .as_u64()
                .filter(|n| *n > 0 && *n <= 86400)
                .context("invalid challenge lifetime")?;
            self.pending_login = Some(PendingLogin {
                endpoint,
                email,
                name,
                id: challenge,
                expires: Instant::now() + Duration::from_secs(seconds),
            });
            return Ok(
                json!({"mfa_required":true,"challenge_id":v["challenge_id"],"masked_email":v["masked_email"],"expires_in":seconds,"retry_after":v["retry_after"]}),
            );
        }
        ensure!(status == StatusCode::OK, "unexpected login response");
        self.pending_login = None;
        let account = self
            .save_login(endpoint, email, name, &v, GrantKind::Login)
            .await?;
        self.account_online(&account, false).await
    }
    async fn account_online(&mut self, account: &Account, restore: bool) -> Result<Value> {
        self.last_account = Some(account.clone());
        let outcome = tokio::time::timeout(
            Duration::from_secs(9),
            self.online(account.prepared(), None),
        )
        .await
        .context("control connection timed out")?;
        match outcome {
            Ok(mut v) => {
                v["mfa_required"] = json!(false);
                v["email"] = json!(account.email);
                if restore {
                    v["restored"] = json!(true)
                }
                Ok(v)
            }
            Err(e)
                if restore
                    && (e
                        .downcast_ref::<rd_session::control::ControlError>()
                        .is_some_and(|c| {
                            matches!(
                                c,
                                rd_session::control::ControlError::Status { status: 401, .. }
                            )
                        })
                        || e.to_string() == "EXPIRED: device revoked") =>
            {
                account.clear_session().await?;
                self.last_account = None;
                Ok(json!({"restored":false}))
            }
            Err(e) => Err(e),
        }
    }
    pub(super) async fn restore_auth(
        &mut self,
        p: &Value,
        cancel: Option<oneshot::Receiver<()>>,
    ) -> Result<Value> {
        if let Some(login) = &self.login {
            if login.guest {
                return Ok(json!({"restored":false}));
            }
            bail!("CONFLICT: already signed in");
        }
        let store = self.auth_store();
        let Some(server) = (match p["server"].as_str().or(p["server_url"].as_str()) {
            Some(s) => Some(s.to_owned()),
            None => store.last()?,
        }) else {
            return Ok(json!({"restored":false}));
        };
        let server = http::canonical(&server)?;
        if !store.exists(&server)? {
            return Ok(json!({"restored":false}));
        }
        let Some(s) = store.lock(&server).await?.data.session.clone() else {
            return Ok(json!({"restored":false}));
        };
        // Local display hint only. No authenticated RPC is available until refresh succeeds.
        event("auth.restoring", json!({"email":s.email}));
        let endpoint = Endpoint::new(&server, p["ca"].as_str())?;
        let mut account = Account {
            endpoint,
            store,
            email: s.email,
            name: s.device_name,
            family: s.family,
            revision: s.revision,
            id: s.account,
            delay: None,
        };
        match account.rotate().await {
            Ok((delay, revision)) => {
                account.delay = Some(delay);
                account.revision = revision;
            }
            Err(e) if http::status(&e) == Some(401) => return Ok(json!({"restored":false})),
            Err(e) => return Err(e),
        }
        self.pending_login = None;
        let online = self.account_online(&account, true);
        if let Some(cancel) = cancel {
            // Finish the rotation transaction even if the user switched modes.
            // Only a still-current restore may register or open a signaling socket.
            tokio::select! { biased;
                _ = cancel => Ok(json!({"restored":false})),
                result = online => result,
            }
        } else {
            online.await
        }
    }
    async fn email_challenge(&mut self, p: &Value, verify: bool) -> Result<Value> {
        ensure!(self.login.is_none(), "CONFLICT: already signed in");
        if self
            .pending_login
            .as_ref()
            .is_some_and(|c| Instant::now() >= c.expires)
        {
            self.pending_login = None;
        }
        let c = self
            .pending_login
            .as_ref()
            .context("EXPIRED: no pending login")?;
        ensure!(
            val(p, "challenge_id")? == c.id,
            "INVALID_MESSAGE: challenge mismatch"
        );
        if !verify {
            let (_, v) = c
                .endpoint
                .request(
                    Method::POST,
                    "/auth/login/email-code",
                    Some(&json!({"challenge_id":c.id})),
                    false,
                )
                .await?;
            if let Some(s) = v["expires_in"].as_u64().filter(|s| *s > 0 && *s <= 86400) {
                self.pending_login.as_mut().unwrap().expires =
                    Instant::now() + Duration::from_secs(s);
            }
            return Ok(v);
        }
        let code = val(p, "email_code")?;
        ensure!(
            code.len() == 6 && code.bytes().all(|b| b.is_ascii_digit()),
            "INVALID_MESSAGE: expected six-digit email code"
        );
        let remember = p
            .get("remember_device")
            .map(|v| {
                v.as_bool()
                    .context("INVALID_MESSAGE: remember_device must be boolean")
            })
            .transpose()?
            .unwrap_or(false);
        let name = p["device_name"].as_str().unwrap_or(&c.name).to_owned();
        let (_,v)=c.endpoint.request(Method::POST,"/auth/login/verify",Some(&json!({"challenge_id":c.id,"email_code":code,"remember_device":remember,"device_name":name})),false).await?;
        let c = self.pending_login.take().unwrap();
        let account = self
            .save_login(
                c.endpoint,
                c.email,
                name,
                &v,
                if remember {
                    GrantKind::RememberDevice
                } else {
                    GrantKind::Login
                },
            )
            .await?;
        self.account_online(&account, false).await
    }
    async fn logout_account(&mut self, p: &Value) -> Result<Value> {
        let forget = p
            .get("forget_device")
            .map(|v| {
                v.as_bool()
                    .context("INVALID_MESSAGE: forget_device must be boolean")
            })
            .transpose()?
            .unwrap_or(false);
        self.pending_login = None;
        if self.login.as_ref().is_some_and(|l| l.guest) {
            return self.stop_guest().await;
        }
        let _ = self.stop_session("logout").await;
        self.clear_pending("logout");
        self.local_signals.clear();
        let result = if let Some(a) = self.last_account.as_ref() {
            a.logout(forget).await?
        } else {
            // The frontend may sign out from a new process after an offline restore.
            let store = self.auth_store();
            let server = match p["server"].as_str() {
                Some(s) => Some(s.to_owned()),
                None => store.last()?,
            };
            if let Some(server) = server {
                let server = http::canonical(&server)?;
                if store.exists(&server)? {
                    let body = store.lock(&server).await?.take_logout(None, None, forget)?;
                    let revoked = match Endpoint::new(&server, p["ca"].as_str()) {
                        Ok(endpoint) => endpoint
                            .request(Method::POST, "/auth/logout", Some(&body), false)
                            .await
                            .is_ok(),
                        Err(_) => false,
                    };
                    json!({"logged_out":true,"server_revoked":revoked})
                } else {
                    json!({"logged_out":true})
                }
            } else {
                json!({"logged_out":true})
            }
        };
        self.last_account = None;
        self.login = None;
        if let Some(ws) = self.ws.take() {
            ws.abort();
            let _ = ws.await;
        }
        Ok(result)
    }
    pub(super) async fn auth_rpc(&mut self, m: &str, p: &Value) -> Result<Value> {
        match m {
            "login" => self.password_login(p).await,
            "auth.restore" => self.restore_auth(p, None).await,
            "login.email_code" | "login.verify" => {
                self.email_challenge(p, m == "login.verify").await
            }
            "logout" => self.logout_account(p).await,
            "auth.trusted_devices" | "auth.revoke_trusted_device" => {
                ensure!(
                    self.login.as_ref().is_some_and(|s| !s.guest),
                    "FORBIDDEN: account login required"
                );
                let a = self
                    .last_account
                    .as_ref()
                    .context("account session unavailable")?;
                if m == "auth.trusted_devices" {
                    a.trusted().await
                } else {
                    a.revoke(val(p, "id")?).await
                }
            }
            "account.registration_policy" | "instance.get" => {
                let endpoint = endpoint(p)?;
                let mut v = match endpoint
                    .request(Method::GET, "/instance", None, false)
                    .await
                {
                    Ok((_, v)) => v,
                    Err(e) if http::status(&e) == Some(404) => json!({}),
                    Err(e) => return Err(e),
                };
                v["login_email_2fa"] = json!(v["login_email_2fa"] == true);
                v["registration_email_verification"] =
                    json!(v["registration_email_verification"] == true);
                Ok(v)
            }
            "account.register" | "register" => {
                ensure!(self.login.is_none(), "CONFLICT: already signed in");
                let endpoint = endpoint(p)?;
                let email = val(p, "email")?.trim().to_lowercase();
                let mut body = json!({"email":email,"password":val(p,"password")?});
                if let Some(value) = p.get("email_code") {
                    let code = value
                        .as_str()
                        .context("INVALID_MESSAGE: expected six-digit email code")?;
                    ensure!(
                        code.len() == 6 && code.bytes().all(|b| b.is_ascii_digit()),
                        "INVALID_MESSAGE: expected six-digit email code"
                    );
                    body["email_code"] = json!(code);
                }
                if let Some(invite) = p["invite_code"].as_str() {
                    body["invite_code"] = json!(invite);
                }
                let (_, mut v) = endpoint
                    .request(Method::POST, "/auth/register", Some(&body), false)
                    .await?;
                if v["refresh_token"].as_str().is_some() {
                    self.save_login(
                        endpoint,
                        email,
                        self.auth_name(p),
                        &v,
                        GrantKind::Registration,
                    )
                    .await?;
                }
                if let Some(o) = v.as_object_mut() {
                    for k in ["refresh_token", "access_token", "token", "trust_token"] {
                        o.remove(k);
                    }
                }
                Ok(v)
            }
            _ => bail!("unknown authentication method"),
        }
    }
}
fn endpoint(p: &Value) -> Result<Endpoint> {
    Endpoint::new(
        p["server"]
            .as_str()
            .or(p["server_url"].as_str())
            .context("INVALID_MESSAGE: missing server")?,
        p["ca"].as_str(),
    )
}

pub(super) fn control_endpoint(p: &Value) -> Result<(String, Option<Vec<u8>>, ControlClient)> {
    let e = endpoint(p)?;
    Ok((e.server, e.ca, e.control))
}

#[cfg(test)]
mod tests;
