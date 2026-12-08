use super::super::*;
use base64::{engine::general_purpose::STANDARD, Engine};
use reqwest::{Method, StatusCode};
use std::fmt;
use time::{format_description::well_known::Rfc3339, OffsetDateTime};

#[derive(Clone)]
pub(super) struct Endpoint {
    pub server: String,
    pub control: ControlClient,
    pub ca: Option<Vec<u8>>,
    http: reqwest::Client,
}
pub(crate) struct HttpError {
    pub status: u16,
    pub code: String,
    pub retry_after: Option<u64>,
    message: String,
}
impl fmt::Display for HttpError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "HTTP {} {}: {}", self.status, self.code, self.message)
    }
}
impl fmt::Debug for HttpError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}
impl std::error::Error for HttpError {}
pub(super) fn status(e: &anyhow::Error) -> Option<u16> {
    e.downcast_ref::<HttpError>().map(|e| e.status)
}
pub(super) fn canonical(server: &str) -> Result<String> {
    reqwest_url(server)?;
    Ok(reqwest::Url::parse(server)?
        .to_string()
        .trim_end_matches('/')
        .to_owned())
}
impl Endpoint {
    pub fn new(server: &str, ca: Option<&str>) -> Result<Self> {
        let server = canonical(server)?;
        let raw = match ca.filter(|s| !s.is_empty()) {
            Some(p) if p.starts_with("-----BEGIN CERTIFICATE-----") => Some(p.as_bytes().to_vec()),
            Some(path) => Some(std::fs::read(path).context("cannot read control CA")?),
            None => std::env::var_os("RD_CA_DER")
                .map(std::fs::read)
                .transpose()?,
        };
        let ca = raw
            .map(|raw| -> Result<Vec<u8>> {
                if raw.starts_with(b"-----BEGIN CERTIFICATE-----") {
                    let pem = std::str::from_utf8(&raw)?
                        .trim()
                        .strip_prefix("-----BEGIN CERTIFICATE-----")
                        .and_then(|p| p.strip_suffix("-----END CERTIFICATE-----"))
                        .context("invalid CA PEM")?;
                    Ok(STANDARD.decode(pem.split_whitespace().collect::<String>())?)
                } else {
                    Ok(raw)
                }
            })
            .transpose()?;
        let mut builder = reqwest::Client::builder()
            .timeout(Duration::from_secs(7))
            .redirect(reqwest::redirect::Policy::none());
        let control = if let Some(ca) = &ca {
            builder = builder.add_root_certificate(reqwest::Certificate::from_der(ca)?);
            ControlClient::with_ca(&server, ca)?
        } else {
            ControlClient::new(&server)
        };
        Ok(Self {
            server,
            control,
            ca,
            http: builder.build()?,
        })
    }
    pub async fn request(
        &self,
        m: Method,
        path: &str,
        body: Option<&Value>,
        authenticated: bool,
    ) -> Result<(StatusCode, Value)> {
        self.request_keyed(m, path, body, authenticated, None).await
    }
    /// Send a request bound to a durable idempotency key. A replay with the
    /// same key returns the original rotation result instead of consuming the
    /// refresh credential again.
    pub async fn request_keyed(
        &self,
        m: Method,
        path: &str,
        body: Option<&Value>,
        authenticated: bool,
        idempotency_key: Option<&str>,
    ) -> Result<(StatusCode, Value)> {
        let mut req = self.http.request(m, format!("{}{path}", self.server));
        if authenticated {
            req = req.bearer_auth(self.control.token().context("login required")?);
        }
        if let Some(key) = idempotency_key {
            req = req.header("Idempotency-Key", key);
        }
        if let Some(p) = body {
            req = req.json(p);
        }
        let response = req.send().await?;
        let status = response.status();
        let header = response
            .headers()
            .get("retry-after")
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.parse().ok());
        let bytes = response.bytes().await?;
        if !status.is_success() {
            let v: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
            let e = v.get("error").unwrap_or(&v);
            return Err(HttpError {
                status: status.as_u16(),
                code: e["code"]
                    .as_str()
                    .unwrap_or(if status == StatusCode::TOO_MANY_REQUESTS {
                        "RATE_LIMITED"
                    } else {
                        "UNAVAILABLE"
                    })
                    .into(),
                message: e["message"].as_str().unwrap_or("request failed").into(),
                retry_after: header
                    .or_else(|| e["retry_after"].as_u64())
                    .or_else(|| v["retry_after"].as_u64())
                    .or_else(|| e["details"]["retry_after"].as_u64()),
            }
            .into());
        }
        Ok((
            status,
            if bytes.is_empty() {
                Value::Null
            } else {
                serde_json::from_slice(&bytes)?
            },
        ))
    }
}

pub(super) struct Tokens {
    pub access: Option<String>,
    pub account: Uuid,
    pub refresh: Option<String>,
    pub refresh_expiry: Option<String>,
    pub delay: Duration,
}
impl Tokens {
    pub fn read(v: &Value, require_access: bool) -> Result<Self> {
        let text = |k: &str| v[k].as_str().filter(|s| !s.is_empty());
        let id = text("account_id")
            .or(v["user"]["id"].as_str())
            .or(v["user"]["account_id"].as_str())
            .context("missing account identity")?;
        let seconds = match v.get("expires_at").filter(|v| !v.is_null()) {
            Some(t) => {
                let expiry = if let Some(s) = t.as_str() {
                    OffsetDateTime::parse(s, &Rfc3339)?.unix_timestamp()
                } else {
                    t.as_i64().context("invalid access expiry")?
                };
                expiry
                    .saturating_sub(OffsetDateTime::now_utc().unix_timestamp())
                    .max(1) as u64
            }
            None => v["expires_in"].as_u64().unwrap_or(900).max(1),
        };
        let account = Uuid::parse_str(id)?;
        if let Some(user_id) = v["user"]["id"].as_str() {
            ensure!(
                Uuid::parse_str(user_id)? == account,
                "IDENTITY_MISMATCH: inconsistent token account"
            );
        }
        let access = text("access_token")
            .or_else(|| text("token"))
            .map(str::to_owned);
        ensure!(!require_access || access.is_some(), "missing access token");
        Ok(Self {
            account,
            access,
            refresh: text("refresh_token").map(str::to_owned),
            refresh_expiry: v
                .get("refresh_expires_at")
                .filter(|v| !v.is_null())
                .map(|x| {
                    x.as_str()
                        .map(str::to_owned)
                        .unwrap_or_else(|| x.to_string())
                }),
            delay: Duration::from_millis(
                seconds
                    .saturating_mul(1000)
                    .saturating_sub(seconds.saturating_mul(100).clamp(250, 90_000))
                    .clamp(250, 86_400_000),
            ),
        })
    }
}
