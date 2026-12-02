//! Typed HTTP client for protocol/v1/openapi.json.

use std::sync::{Arc, RwLock};

use reqwest::{Method, StatusCode};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use thiserror::Error;
use uuid::Uuid;

#[derive(Debug, Error)]
pub enum ControlError {
    #[error("http: {0}")]
    Http(#[from] reqwest::Error),
    #[error("json: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid or repeated device pagination cursor")]
    InvalidCursor,
    #[error("not authenticated")]
    MissingToken,
    #[error("HTTP {status} {code}: {message}")]
    Status {
        status: u16,
        code: String,
        message: String,
    },
}

pub type Result<T> = std::result::Result<T, ControlError>;

#[derive(Debug, Clone, Deserialize)]
pub struct Tokens {
    pub access_token: String,
    pub refresh_token: String,
    pub expires_in: u32,
    pub token_type: String,
    pub account_id: Uuid,
}

#[derive(Deserialize)]
pub struct GuestTokens {
    #[serde(flatten)]
    pub tokens: Tokens,
    pub device_id: Uuid,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Challenge {
    pub purpose: String,
    pub account_id: Uuid,
    pub device_id: Uuid,
    pub challenge_id: Uuid,
    pub nonce: String,
    pub expires_at: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct Register {
    pub device_id: Uuid,
    pub display_name: String,
    pub platform: String,
    pub public_key: String,
    pub challenge_id: Uuid,
    pub proof: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Device {
    pub device_id: Uuid,
    pub account_id: Uuid,
    pub display_name: String,
    pub platform: String,
    pub public_key: String,
    pub key_version: u32,
    pub presence: String,
    pub revoked: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Devices {
    pub devices: Vec<Device>,
    #[serde(default)]
    pub next_cursor: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct Rotate {
    pub new_public_key: String,
    pub challenge_id: Uuid,
    pub old_proof: String,
    pub new_proof: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct SocketAuth {
    pub challenge_id: Uuid,
    pub proof: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct SocketTicket {
    pub ticket: String,
    pub expires_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AclEntry {
    pub viewer_device_id: Uuid,
    pub scopes: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct Acl {
    pub revision: u32,
    pub entries: Vec<AclEntry>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct AccessCode {
    pub code: String,
    pub expires_at: String,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct Grant {
    pub grant_id: Uuid,
    pub host_device_id: Uuid,
    pub viewer_device_id: Uuid,
    pub scopes: Vec<String>,
    pub expires_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Wake {
    pub wake_id: Uuid,
    pub target_device_id: Uuid,
    pub state: String,
    pub expires_at: String,
    #[serde(default)]
    pub error_code: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Preferences {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub keyboard_layout: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target_fps: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prefer_mode: Option<String>,
    #[serde(flatten)]
    pub extra: std::collections::BTreeMap<String, Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Config {
    pub revision: u32,
    pub preferences: Preferences,
}

#[derive(Clone)]
pub struct ControlClient {
    base: String,
    http: reqwest::Client,
    token: Arc<RwLock<Option<String>>>,
}

impl ControlClient {
    pub fn new(base_url: impl Into<String>) -> Self {
        Self {
            base: base_url.into().trim_end_matches('/').to_string(),
            http: reqwest::Client::new(),
            token: Arc::new(RwLock::new(None)),
        }
    }

    pub fn with_ca(base_url: &str, ca_der: &[u8]) -> Result<Self> {
        let mut client = Self::new(base_url);
        client.http = reqwest::Client::builder()
            .add_root_certificate(reqwest::Certificate::from_der(ca_der)?)
            .build()?;
        Ok(client)
    }

    pub fn set_token(&self, token: Option<String>) {
        *self.token.write().expect("token lock") = token;
    }

    pub fn token(&self) -> Option<String> {
        self.token.read().expect("token lock").clone()
    }

    pub async fn login(&self, email: &str, password: &str) -> Result<Tokens> {
        let tokens: Tokens = self
            .request(
                Method::POST,
                "/auth/login",
                Some(serde_json::json!({"email": email, "password": password})),
                false,
            )
            .await?;
        self.set_token(Some(tokens.access_token.clone()));
        Ok(tokens)
    }

    pub async fn start_guest(&self, public_key: &str) -> Result<GuestTokens> {
        let response = self
            .http
            .post(format!("{}/auth/guest", self.base))
            .json(&serde_json::json!({"public_key": public_key}))
            .send()
            .await?;
        let status = response.status();
        let bytes = response.bytes().await?;
        if !status.is_success() {
            return Err(parse_error(status, &bytes));
        }
        let guest: GuestTokens = serde_json::from_slice(&bytes)?;
        self.set_token(Some(guest.tokens.access_token.clone()));
        Ok(guest)
    }

    pub async fn stop_guest(&self) -> Result<()> {
        self.request_empty(Method::DELETE, "/auth/guest", true)
            .await?;
        self.set_token(None);
        Ok(())
    }

    pub async fn refresh(&self, refresh_token: &str) -> Result<Tokens> {
        let tokens: Tokens = self
            .request(
                Method::POST,
                "/auth/refresh",
                Some(serde_json::json!({"refresh_token": refresh_token})),
                false,
            )
            .await?;
        self.set_token(Some(tokens.access_token.clone()));
        Ok(tokens)
    }

    pub async fn create_device_challenge(&self, device_id: Uuid) -> Result<Challenge> {
        self.create_challenge(device_id, "register").await
    }

    pub async fn create_challenge(&self, device_id: Uuid, purpose: &str) -> Result<Challenge> {
        self.request(
            Method::POST,
            "/devices/challenges",
            Some(serde_json::json!({"purpose": purpose, "device_id": device_id})),
            true,
        )
        .await
    }

    pub async fn register_device(&self, register: &Register) -> Result<Device> {
        self.request(
            Method::POST,
            "/devices",
            Some(serde_json::to_value(register)?),
            true,
        )
        .await
    }

    pub async fn list_devices(&self) -> Result<Devices> {
        self.request(Method::GET, "/devices", None, true).await
    }

    /// The desktop directory shows owned devices only. Other devices visible
    /// through a temporary grant remain available to the signaling lookup.
    pub async fn account_devices(&self, account: Uuid) -> Result<Devices> {
        let mut devices = Vec::new();
        let mut cursors = std::collections::HashSet::new();
        let mut seen = std::collections::HashSet::new();
        let mut page = self.list_devices().await?;
        loop {
            devices.extend(
                page.devices
                    .into_iter()
                    .filter(|d| d.account_id == account && seen.insert(d.device_id)),
            );
            let Some(cursor) = page.next_cursor else {
                break;
            };
            if cursor.is_empty() || cursor.len() > 512 || !cursors.insert(cursor.clone()) {
                return Err(ControlError::InvalidCursor);
            }
            page = self
                .request_query(
                    Method::GET,
                    "/devices",
                    None,
                    true,
                    &[("cursor", cursor.as_str())],
                )
                .await?;
        }
        Ok(Devices {
            devices,
            next_cursor: None,
        })
    }

    pub async fn get_device(&self, device_id: Uuid) -> Result<Device> {
        self.request(Method::GET, &format!("/devices/{device_id}"), None, true)
            .await
    }

    pub async fn rotate_key(&self, device_id: Uuid, body: &Rotate) -> Result<Device> {
        self.request(
            Method::PUT,
            &format!("/devices/{device_id}/key"),
            Some(serde_json::to_value(body)?),
            true,
        )
        .await
    }

    pub async fn revoke_key(&self, device_id: Uuid) -> Result<()> {
        self.request_empty(Method::DELETE, &format!("/devices/{device_id}/key"), true)
            .await
    }

    pub async fn signal_ticket(&self, device_id: Uuid, body: &SocketAuth) -> Result<SocketTicket> {
        self.request(
            Method::POST,
            &format!("/devices/{device_id}/signal-tickets"),
            Some(serde_json::to_value(body)?),
            true,
        )
        .await
    }

    pub async fn get_acl(&self, device_id: Uuid) -> Result<Acl> {
        self.request(
            Method::GET,
            &format!("/devices/{device_id}/acl"),
            None,
            true,
        )
        .await
    }

    pub async fn put_acl(
        &self,
        device_id: Uuid,
        revision: u32,
        entries: Vec<AclEntry>,
    ) -> Result<Acl> {
        self.request(
            Method::PUT,
            &format!("/devices/{device_id}/acl"),
            Some(serde_json::json!({"expected_revision": revision, "entries": entries})),
            true,
        )
        .await
    }

    pub async fn create_access_code(
        &self,
        device_id: Uuid,
        scopes: Vec<String>,
    ) -> Result<AccessCode> {
        self.request(
            Method::POST,
            &format!("/devices/{device_id}/access-codes"),
            Some(serde_json::json!({"scopes": scopes})),
            true,
        )
        .await
    }

    pub async fn redeem_access_code(
        &self,
        host_device_id: Uuid,
        viewer_device_id: Uuid,
        code: &str,
    ) -> Result<Grant> {
        self.redeem_code(Some(host_device_id), viewer_device_id, code)
            .await
    }

    pub async fn redeem_code(&self, host: Option<Uuid>, viewer: Uuid, code: &str) -> Result<Grant> {
        let mut body = serde_json::json!({"viewer_device_id":viewer,"code":code});
        if let Some(host) = host {
            body["host_device_id"] = serde_json::json!(host);
        }
        self.request(Method::POST, "/access-codes/redeem", Some(body), true)
            .await
    }

    pub async fn wake(&self, device_id: Uuid) -> Result<Wake> {
        self.request(
            Method::POST,
            &format!("/devices/{device_id}/wake"),
            None,
            true,
        )
        .await
    }

    pub async fn get_wake(&self, wake_id: Uuid) -> Result<Wake> {
        self.request(Method::GET, &format!("/wake/{wake_id}"), None, true)
            .await
    }

    pub async fn get_config(&self) -> Result<Config> {
        self.request(Method::GET, "/me/config", None, true).await
    }

    pub async fn put_config(&self, revision: u32, preferences: Preferences) -> Result<Config> {
        self.request(
            Method::PUT,
            "/me/config",
            Some(serde_json::json!({"expected_revision": revision, "preferences": preferences})),
            true,
        )
        .await
    }

    pub async fn register_account(
        &self,
        email: &str,
        password: &str,
        invite: Option<&str>,
    ) -> Result<Value> {
        self.register_account_with_email_code(email, password, invite, None)
            .await
    }

    pub async fn register_account_with_email_code(
        &self,
        email: &str,
        password: &str,
        invite: Option<&str>,
        email_code: Option<&str>,
    ) -> Result<Value> {
        let mut body = serde_json::json!({"email":email,"password":password});
        if let Some(code) = invite {
            body["invite_code"] = Value::String(code.to_owned());
        }
        if let Some(code) = email_code {
            body["email_code"] = Value::String(code.to_owned());
        }
        self.request(Method::POST, "/auth/register", Some(body), false)
            .await
    }

    pub async fn registration_email_code(
        &self,
        email: &str,
        invite: Option<&str>,
    ) -> Result<Value> {
        let mut body = serde_json::json!({"email":email});
        if let Some(code) = invite {
            body["invite_code"] = Value::String(code.to_owned());
        }
        self.request(Method::POST, "/auth/register/email-code", Some(body), false)
            .await
    }

    pub async fn registration_policy(&self) -> Result<Value> {
        let instance = match self.instance().await {
            Ok(instance) => instance,
            Err(ControlError::Status { status: 404, .. }) => Value::Null,
            Err(e) => return Err(e),
        };
        let mut policy = serde_json::json!({
            "registration_email_verification": instance["registration_email_verification"].as_bool() == Some(true)
        });
        if let Some(mode @ ("closed" | "invite" | "open")) = instance["registration_mode"].as_str()
        {
            policy["registration_mode"] = Value::from(mode);
        }
        Ok(policy)
    }

    pub async fn change_password(&self, old: &str, new: &str) -> Result<Value> {
        self.request(
            Method::POST,
            "/auth/password",
            Some(serde_json::json!({"old_password":old,"new_password":new})),
            true,
        )
        .await
    }

    pub async fn instance(&self) -> Result<Value> {
        self.request(Method::GET, "/instance", None, false).await
    }

    pub async fn metrics(&self) -> Result<Value> {
        self.request(Method::GET, "/metrics/summary", None, true)
            .await
    }

    pub async fn report_path(&self, session: Uuid, device: Uuid, path: &str) -> Result<Value> {
        self.request(
            Method::POST,
            &format!("/sessions/{session}/path"),
            Some(serde_json::json!({"device_id":device,"generation":1,"path":path})),
            true,
        )
        .await
    }

    async fn request_empty(&self, method: Method, path: &str, auth: bool) -> Result<()> {
        let url = format!("{}{}", self.base, path);
        let mut req = self
            .http
            .request(method, url)
            .header("Idempotency-Key", Uuid::new_v4().to_string());
        if auth {
            let token = self.token().ok_or(ControlError::MissingToken)?;
            req = req.bearer_auth(token);
        }
        let resp = req.send().await?;
        let status = resp.status();
        let bytes = resp.bytes().await?;
        if !status.is_success() {
            return Err(parse_error(status, &bytes));
        }
        Ok(())
    }

    async fn request<T: DeserializeOwned>(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
        auth: bool,
    ) -> Result<T> {
        self.request_query(method, path, body, auth, &[]).await
    }

    async fn request_query<T: DeserializeOwned>(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
        auth: bool,
        query: &[(&str, &str)],
    ) -> Result<T> {
        let url = format!("{}{}", self.base, path);
        let mut req = self
            .http
            .request(method, url)
            .query(query)
            .header("Idempotency-Key", Uuid::new_v4().to_string());
        if auth {
            let token = self.token().ok_or(ControlError::MissingToken)?;
            req = req.bearer_auth(token);
        }
        if let Some(body) = body {
            req = req.json(&body);
        }
        let resp = req.send().await?;
        let status = resp.status();
        let bytes = resp.bytes().await?;
        if !status.is_success() {
            return Err(parse_error(status, &bytes));
        }
        Ok(serde_json::from_slice(&bytes)?)
    }
}

fn parse_error(status: StatusCode, bytes: &[u8]) -> ControlError {
    let fallback = ControlError::Status {
        status: status.as_u16(),
        code: status.canonical_reason().unwrap_or("UNKNOWN").to_string(),
        message: String::from_utf8_lossy(bytes).to_string(),
    };
    let Ok(value) = serde_json::from_slice::<Value>(bytes) else {
        return fallback;
    };
    let error = value.get("error").unwrap_or(&value);
    let code = error
        .get("code")
        .and_then(Value::as_str)
        .unwrap_or("UNKNOWN")
        .to_string();
    let message = error
        .get("message")
        .and_then(Value::as_str)
        .unwrap_or("request failed")
        .to_string();
    ControlError::Status {
        status: status.as_u16(),
        code,
        message,
    }
}

#[cfg(test)]
mod directory_tests {
    use super::*;
    use serde_json::json;
    use tokio::{
        io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
        net::TcpListener,
    };

    #[tokio::test]
    async fn registration_policy_accepts_legacy_instances_and_surfaces_service_failures() {
        for (status, body, expected) in [
            ("200 OK", "{}", Some(false)),
            ("404 Not Found", "not found", Some(false)),
            (
                "200 OK",
                r#"{"registration_email_verification":false}"#,
                Some(false),
            ),
            (
                "200 OK",
                r#"{"registration_email_verification":true}"#,
                Some(true),
            ),
            ("503 Service Unavailable", "unavailable", None),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let control =
                ControlClient::new(format!("http://{}/v1", listener.local_addr().unwrap()));
            let server = tokio::spawn(async move {
                let (s, _) = listener.accept().await.unwrap();
                let mut stream = BufReader::new(s);
                let mut headers = String::new();
                loop {
                    let mut line = String::new();
                    assert!(stream.read_line(&mut line).await.unwrap() > 0);
                    if line == "\r\n" {
                        break;
                    }
                    headers.push_str(&line);
                }
                assert!(headers.starts_with("GET /v1/instance HTTP/1.1\r\n"));
                assert!(!headers.to_ascii_lowercase().contains("authorization:"));
                let response = format!(
                    "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                stream
                    .get_mut()
                    .write_all(response.as_bytes())
                    .await
                    .unwrap();
            });
            assert_eq!(
                control
                    .registration_policy()
                    .await
                    .ok()
                    .and_then(|value| value["registration_email_verification"].as_bool()),
                expected
            );
            server.await.unwrap();
        }
    }

    #[tokio::test]
    async fn directory_follows_opaque_cursors_and_excludes_other_accounts() {
        let account = Uuid::new_v4();
        let first = Uuid::new_v4();
        let last = Uuid::new_v4();
        let device = |id, owner| json!({"device_id":id,"account_id":owner,"display_name":"fixture","platform":"test","public_key":"test","key_version":1,"presence":"offline","revoked":false});
        let pages = [
            json!({"devices":[device(first,account)],"next_cursor":"x+y&z"}),
            json!({"devices":[device(Uuid::new_v4(),Uuid::new_v4())],"next_cursor":"middle"}),
            json!({"devices":[device(first,account),device(last,account)]}),
        ];
        let local = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let u = format!("http://{}/v1", local.local_addr().unwrap());
        let server = tokio::spawn(async move {
            for (i, body) in pages.into_iter().enumerate() {
                let (stream, _) = local.accept().await.unwrap();
                let mut s = BufReader::new(stream);
                let mut request = String::new();
                s.read_line(&mut request).await.unwrap();
                let expected = [
                    "/v1/devices",
                    "/v1/devices?cursor=x%2By%26z",
                    "/v1/devices?cursor=middle",
                ][i];
                assert_eq!(request, format!("GET {expected} HTTP/1.1\r\n"));
                loop {
                    request.clear();
                    s.read_line(&mut request).await.unwrap();
                    if request == "\r\n" {
                        break;
                    }
                }
                let body = body.to_string();
                let response = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                s.get_mut().write_all(response.as_bytes()).await.unwrap();
            }
        });
        let control = ControlClient::new(u);
        *control.token.write().unwrap() = Some("fixture".into());
        let result = control.account_devices(account).await.unwrap();
        assert_eq!(
            result
                .devices
                .iter()
                .map(|v| v.device_id)
                .collect::<Vec<_>>(),
            [first, last]
        );
        assert!(result.next_cursor.is_none());
        server.await.unwrap();
    }
}
