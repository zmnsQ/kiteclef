use super::*;
use std::{
    io::{BufRead, BufReader},
    path::Path,
    process::{Child, Command, Stdio},
};
use tempfile::tempdir;

struct Mock(Child, String);
impl Mock {
    fn start() -> Result<Self> {
        let path =
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/auth_control.py");
        let mut child = ["python3", "python"]
            .iter()
            .find_map(|p| {
                Command::new(p)
                    .arg(&path)
                    .stdout(Stdio::piped())
                    .spawn()
                    .ok()
            })
            .context("Python 3 is required for the loopback WebSocket fixture")?;
        let mut port = String::new();
        BufReader::new(child.stdout.take().unwrap()).read_line(&mut port)?;
        Ok(Self(
            child,
            format!("http://127.0.0.1:{}", port.trim().parse::<u16>()?),
        ))
    }
    async fn state(&self, p: Value) -> Result<Value> {
        Ok(reqwest::Client::new()
            .post(format!("{}/v1/state", self.1))
            .json(&p)
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?)
    }
}
impl Drop for Mock {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
fn node(root: &Path) -> Node {
    let (tx, _) = mpsc::channel(16);
    Node::idle(
        NodeMode::Bidirectional,
        "synthetic",
        false,
        root.to_owned(),
        root.join("identity"),
        tx,
    )
}
async fn close(n: &mut Node) {
    n.login.take();
    if let Some(ws) = n.ws.take() {
        tokio::time::timeout(Duration::from_secs(3), ws)
            .await
            .unwrap()
            .unwrap();
    }
}
fn verify(challenge: &Value) -> Value {
    json!({"challenge_id":challenge["challenge_id"],"email_code":"012345","remember_device":true,"device_name":"Remembered desktop"})
}
#[tokio::test]
async fn account_rpc_rotates_restores_verifies_and_forgets() -> Result<()> {
    let mock = Mock::start()?;
    let temp = tempdir()?;
    let server = format!("{}/v1", mock.1);
    let p = json!({"server":server,"email":"Owner@Example.test","password":"fixture-password","name":"Office"});
    let mut n = node(temp.path());
    assert_eq!(
        n.rpc("auth.restore", &json!({})).await?,
        json!({"restored":false})
    );
    let policy = n.rpc("account.registration_policy", &p).await?;
    assert_eq!(policy["login_email_2fa"], true);
    assert_eq!(policy["latest_release"]["version"], "test");
    let mfa = n.rpc("login", &p).await?;
    assert_eq!(mfa["mfa_required"], true);
    assert!(n.login.is_none());
    let cid = json!({"challenge_id":mfa["challenge_id"]});
    assert!(n
        .rpc("login.email_code", &json!({"challenge_id":"wrong"}))
        .await
        .is_err());
    assert_eq!(n.rpc("login.email_code", &cid).await?["retry_after"], 60);
    let limited = n.rpc("login.email_code", &cid).await.unwrap_err();
    let http = limited.downcast_ref::<HttpError>().unwrap();
    assert_eq!((http.status, http.retry_after), (429, Some(59)));
    let mut wrong = verify(&mfa);
    wrong["email_code"] = json!("987654");
    assert!(n.rpc("login.verify", &wrong).await.is_err());
    mock.state(json!({"ttl":1})).await?;
    let success = n.rpc("login.verify", &verify(&mfa)).await?;
    assert_eq!(success["mfa_required"], false);
    assert!(success.get("refresh_token").is_none());
    let device = success["device_id"].clone();
    let store = n.auth_store();
    let old = store.lock(&server).await?.data.session.clone().unwrap();
    let email = old.email.clone();
    assert_eq!(old.device_name, "Remembered desktop");
    assert_eq!(email, "owner@example.test");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for path in std::fs::read_dir(&store.0)? {
            let path = path?.path();
            assert_eq!(
                std::fs::metadata(&path)?.permissions().mode() & 0o777,
                0o600
            );
            assert!(!std::fs::read_to_string(path)?.contains("fixture-password"));
        }
    }
    mock.state(json!({"ttl":900})).await?;
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if mock.state(json!({})).await?["rotations"].as_u64().unwrap() > 0 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        Ok::<(), anyhow::Error>(())
    })
    .await??;
    let rotated = store
        .lock(&server)
        .await?
        .data
        .session
        .clone()
        .unwrap()
        .refresh_token;
    assert_ne!(old.refresh_token, rotated);
    close(&mut n).await;
    let mut n = node(temp.path());
    let restored = n.rpc("auth.restore", &json!({})).await?;
    assert_eq!(restored["restored"], true);
    assert_eq!(restored["device_id"], device);
    assert_eq!(restored["email"], email);
    assert_ne!(
        store
            .lock(&server)
            .await?
            .data
            .session
            .as_ref()
            .unwrap()
            .refresh_token,
        rotated
    );
    assert!(mock.state(json!({})).await?["sockets"].as_u64().unwrap() >= 2);
    assert_eq!(n.rpc("logout", &json!({})).await?["server_revoked"], true);
    assert!(store.lock(&server).await?.data.trusted.contains_key(&email));
    assert_eq!(n.rpc("auth.restore", &p).await?["restored"], false);
    let mut other = p.clone();
    other["server"] = json!(format!("{}/other", mock.1));
    assert_eq!(
        http::status(&n.rpc("login", &other).await.unwrap_err()),
        Some(401)
    );
    assert_eq!(n.rpc("login", &p).await?["device_id"], device);
    assert_eq!(mock.state(json!({})).await?["trust_used"], true);
    let list = n.rpc("auth.trusted_devices", &json!({})).await?;
    assert_eq!(list["devices"][0]["current"], true);
    n.rpc(
        "auth.revoke_trusted_device",
        &json!({"id":list["devices"][0]["id"]}),
    )
    .await?;
    assert!(!store.lock(&server).await?.data.trusted.contains_key(&email));
    n.rpc("logout", &json!({})).await?;
    let next = n.rpc("login", &p).await?;
    n.rpc("login.verify", &verify(&next)).await?;
    close(&mut n).await;
    mock.state(json!({"revoke":true})).await?;
    let mut n = node(temp.path());
    assert_eq!(n.rpc("auth.restore", &p).await?, json!({"restored":false}));
    {
        let l = store.lock(&server).await?;
        assert!(l.data.session.is_none() && l.data.trusted.contains_key(&email));
    }
    n.rpc("login", &p).await?;
    n.rpc("logout", &json!({"forget_device":true})).await?;
    let state = mock.state(json!({})).await?;
    assert_eq!(
        state["logouts"].as_array().unwrap().last().unwrap(),
        &json!({"forget":true,"current_refresh":true,"current_trust":true})
    );
    assert!(!store.lock(&server).await?.data.trusted.contains_key(&email));
    assert_eq!(n.rpc("login", &p).await?["mfa_required"], true);
    Ok(())
}

#[tokio::test]
async fn registration_can_restore_and_old_control_can_log_in_without_refresh() -> Result<()> {
    let mock = Mock::start()?;
    let temp = tempdir()?;
    let mut n = node(temp.path());
    let p = json!({"server":format!("{}/v1",mock.1),"email":"owner@example.test","password":"fixture-password"});
    let reg = n.rpc("account.register", &p).await?;
    assert!(reg["user"].is_object() && reg.get("refresh_token").is_none());
    assert_eq!(n.rpc("auth.restore", &json!({})).await?["restored"], true);
    close(&mut n).await;
    let mut n = node(temp.path());
    assert_eq!(n.rpc("logout", &json!({})).await?["server_revoked"], true);
    assert_eq!(n.rpc("auth.restore", &p).await?["restored"], false);
    let mut legacy = p;
    legacy["server"] = json!(format!("{}/legacy", mock.1));
    assert_eq!(
        n.rpc("instance.get", &legacy).await?["login_email_2fa"],
        false
    );
    assert_eq!(n.rpc("login", &legacy).await?["mfa_required"], false);
    close(&mut n).await;
    let mut restarted = node(temp.path());
    assert_eq!(
        restarted.rpc("auth.restore", &legacy).await?["restored"],
        false
    );
    Ok(())
}

#[tokio::test]
async fn concurrent_processes_rotate_the_latest_credential_and_keep_it_on_unavailability(
) -> Result<()> {
    let mock = Mock::start()?;
    let temp = tempdir()?;
    let mut n = node(temp.path());
    let server = format!("{}/v1", mock.1);
    let p = json!({"server":server,"email":"owner@example.test","password":"fixture-password"});
    n.rpc("account.register", &p).await?;
    let mut other = node(temp.path());
    let (first, second) = tokio::join!(n.rpc("auth.restore", &p), other.rpc("auth.restore", &p));
    assert_eq!(first?["restored"], true);
    assert_eq!(second?["restored"], true);
    let a = n.last_account.as_ref().unwrap();
    let b = other.last_account.as_ref().unwrap();
    let (first, second) = tokio::join!(a.rotate(), b.rotate());
    first?;
    second?;
    close(&mut n).await;
    close(&mut other).await;
    let mut restarted = node(temp.path());
    let store = restarted.auth_store();
    let saved = store.lock(&server).await?.data.session.clone().unwrap();
    mock.state(json!({"unavailable":true})).await?;
    assert_eq!(
        http::status(&restarted.rpc("auth.restore", &p).await.unwrap_err()),
        Some(503)
    );
    assert_eq!(
        store
            .lock(&server)
            .await?
            .data
            .session
            .as_ref()
            .unwrap()
            .refresh_token,
        saved.refresh_token
    );
    mock.state(json!({"unavailable":false})).await?;
    assert_eq!(restarted.rpc("auth.restore", &p).await?["restored"], true);
    close(&mut restarted).await;
    Ok(())
}

#[tokio::test]
async fn slow_startup_restore_yields_to_guest_and_preserves_the_account() -> Result<()> {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
    const CHILD: &str = "RD_AUTH_TEST_STDIO";
    if std::env::var_os(CHILD).is_some() {
        return crate::serve_bidirectional("synthetic", false).await;
    }
    let mock = Mock::start()?;
    let temp = tempdir()?;
    let server = format!("{}/v1", mock.1);
    let p = json!({"server":server,"email":"owner@example.test","password":"fixture-password"});
    let mut n = node(temp.path());
    n.rpc("account.register", &p).await?;
    let mut child = tokio::process::Command::new(std::env::current_exe()?)
        .args([
            "--exact",
            "auth::tests::slow_startup_restore_yields_to_guest_and_preserves_the_account",
            "--nocapture",
            "--format",
            "terse",
        ])
        .env(CHILD, "1")
        .env_remove("RD_CA_DER")
        .env("RD_INBOX", temp.path())
        .env("RD_IDENTITY_DIR", &n.identity_dir)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .spawn()?;
    let mut input = child.stdin.take().unwrap();
    let mut output = tokio::io::BufReader::new(child.stdout.take().unwrap()).lines();
    let req = |id, method: &str, p: Value| {
        format!(
            "{}\n",
            json!({"jsonrpc":"2.0","id":id,"method":method,"params":p})
        )
    };
    mock.state(json!({"hold_refresh":true})).await?;
    input
        .write_all(req(1, "auth.restore", p.clone()).as_bytes())
        .await?;
    // The cached identity is display-only. It must be observable even while
    // the network is blocked, and carries no credentials or online grants.
    let hint = tokio::time::timeout(Duration::from_secs(4), async {
        while let Some(line) = output.next_line().await? {
            if let Some(i) = line.find('{') {
                if let Ok(event) = serde_json::from_str::<Value>(&line[i..]) {
                    return Ok::<_, anyhow::Error>(event);
                }
            }
        }
        anyhow::bail!("no local restore hint")
    })
    .await??;
    assert_eq!(hint["method"], "auth.restoring");
    assert_eq!(hint["params"], json!({"email":"owner@example.test"}));

    tokio::time::timeout(Duration::from_secs(6), async {
        while mock.state(json!({})).await?["refresh_waiting"] != true {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        Ok::<(), anyhow::Error>(())
    })
    .await??;
    input
        .write_all(req(2, "guest.start", json!({"server":server})).as_bytes())
        .await?;
    async fn response(
        lines: &mut tokio::io::Lines<tokio::io::BufReader<tokio::process::ChildStdout>>,
    ) -> Result<Value> {
        tokio::time::timeout(Duration::from_secs(4), async {
            while let Some(line) = lines.next_line().await? {
                if let Some(i) = line.find('{') {
                    if let Ok(v) = serde_json::from_str::<Value>(&line[i..]) {
                        if v.get("id").is_some() {
                            return Ok(v);
                        }
                    }
                }
            }
            bail!("child exited without an RPC response")
        })
        .await?
    }
    let guest = response(&mut output).await?;
    assert_eq!(guest["id"], 2);
    assert_eq!(guest["result"]["guest"], true);
    mock.state(json!({"hold_refresh":false})).await?;
    let restore = response(&mut output).await?;
    assert_eq!(restore["id"], 1);
    assert_eq!(restore["result"]["restored"], false);
    input
        .write_all(req(3, "guest.stop", json!({})).as_bytes())
        .await?;
    assert_eq!(response(&mut output).await?["result"]["stopped"], true);
    input
        .write_all(req(4, "auth.restore", json!({})).as_bytes())
        .await?;
    let ready = response(&mut output).await?;
    assert_eq!(ready["result"]["restored"], true);
    input
        .write_all(req(5, "auth.trusted_devices", json!({})).as_bytes())
        .await?;
    assert!(response(&mut output).await?["result"]["devices"].is_array());
    drop(input);
    assert!(tokio::time::timeout(Duration::from_secs(6), child.wait())
        .await??
        .success());
    let mut restarted = node(temp.path());
    assert_eq!(
        restarted.rpc("auth.restore", &p).await?["device_id"],
        ready["result"]["device_id"]
    );
    close(&mut restarted).await;
    Ok(())
}

#[tokio::test]
async fn lost_refresh_response_replays_across_process_restart() -> Result<()> {
    let mock = Mock::start()?;
    let temp = tempdir()?;
    let server = format!("{}/v1", mock.1);
    let p = json!({"server":server,"email":"owner@example.test","password":"fixture-password"});
    let id;
    {
        let mut n = node(temp.path());
        n.rpc("account.register", &p).await?;

        // The server consumes the token and rotates, but the response is lost.
        mock.state(json!({"lose_refresh_response": true})).await?;
        assert!(n.rpc("auth.restore", &p).await.is_err());

        // The request identity is persisted before the send, so it survives a
        // process restart and is reused rather than replaying the old token.
        let saved: Value = serde_json::from_slice(&std::fs::read(
            temp.path().join("identity/auth-v1/desktop")
                .join(format!("{}.json", rd_identity::sha256_hex(server.as_bytes()))),
        )?)?;
        id = saved["session"]["refresh_request_id"].as_str().context("missing request id")?.to_owned();
        assert!(!id.is_empty());

        // Same process retry retrieves the same rotation result.
        let first = n.rpc("auth.restore", &p).await?;
        assert_eq!(first["restored"], true);
        close(&mut n).await;
    }

    // A fresh process over the same store restores with the persisted id.
    let state = mock.state(json!({})).await?;
    let keys = state["refresh_keys"].as_array().context("refresh keys")?;
    assert!(keys.len() >= 2, "expected a lost attempt and a replay, got {keys:?}");
    assert!(keys.iter().all(|k| k.as_str() == Some(id.as_str())), "request id changed: {keys:?}");
    assert!(state["resends"].as_u64().unwrap_or(0) >= 1, "no idempotent replay occurred");

    let mut restarted = node(temp.path());
    let me = restarted.rpc("auth.restore", &p).await?;
    assert_eq!(me["restored"], true);
    close(&mut restarted).await;
    Ok(())
}
