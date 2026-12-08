//! Local native application identity; accepts no remote executable or icon data.
use super::{read_record, send};
use anyhow::{ensure, Context, Result};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, process::Stdio, time::Duration};
use tokio::{
    process::{Child, ChildStdin, ChildStdout},
    task::JoinSet,
    time::timeout,
};
use uuid::Uuid;

const PREFIX: &str = "dev.kiteclef.seamless-window";

fn application_identity(peer: Uuid, application: &str) -> String {
    let mut hash = Sha256::new();
    hash.update(peer.as_bytes());
    hash.update([0]);
    hash.update(application.as_bytes());
    let sum = hash.finalize();
    format!("{PREFIX}.{}", hex::encode(&sum[..16]))
}

#[cfg(any(target_os = "macos", all(test, unix)))]
fn display_name(name: &str) -> String {
    let label: String = name
        .chars()
        .filter(|c| {
            !c.is_control() && !matches!(*c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        })
        .take(55)
        .collect();
    let name = label.trim();
    if name.is_empty() {
        "筝序远程应用".into()
    } else {
        format!("{name} · 筝序远程")
    }
}

#[cfg(any(target_os = "macos", all(test, unix)))]
fn xml_string(raw: &str) -> String {
    raw.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}

#[cfg(any(target_os = "macos", all(test, unix)))]
fn mac_proxy(
    helper: &std::path::Path,
    id: &str,
    name: &str,
) -> Result<(tempfile::TempDir, std::path::PathBuf)> {
    use std::{fs, os::unix::fs::PermissionsExt};
    // Use a private directory and a fixed filename. Display labels and remote
    // identifiers never become filesystem paths or executable arguments.
    let owned = tempfile::Builder::new()
        .prefix("kiteclef-proxy-")
        .permissions(fs::Permissions::from_mode(0o700))
        .tempdir()?;
    let contents = owned.path().join("KiteclefRemote.app").join("Contents");
    let executables = contents.join("MacOS");
    fs::create_dir_all(&executables)?;
    let file = executables.join("rd-seamless-window");
    ensure!(fs::metadata(helper)?.is_file(), "missing bundled helper");
    fs::copy(helper, &file)?;
    fs::set_permissions(&file, fs::Permissions::from_mode(0o700))?;
    let label = xml_string(&display_name(name));
    let plist = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
         <plist version=\"1.0\"><dict>\
         <key>CFBundlePackageType</key><string>APPL</string>\
         <key>CFBundleExecutable</key><string>rd-seamless-window</string>\
         <key>CFBundleIdentifier</key><string>{id}</string>\
         <key>CFBundleName</key><string>{label}</string>\
         <key>CFBundleDisplayName</key><string>{label}</string>\
         <key>CFBundleVersion</key><string>1</string>\
         </dict></plist>\n"
    );
    fs::write(contents.join("Info.plist"), plist)?;
    Ok((owned, file))
}

struct Worker {
    child: Child,
    input: ChildStdin,
    output: ChildStdout,
    isolated: bool,
    #[cfg(target_os = "macos")]
    _bundle: Option<tempfile::TempDir>,
}
impl Worker {
    fn open(id: &str, _name: &str, isolated: bool) -> Result<Self> {
        let helper = std::env::current_exe()?.with_file_name(format!(
            "rd-seamless-window{}",
            std::env::consts::EXE_SUFFIX
        ));
        #[cfg(target_os = "macos")]
        let (bundle, helper) = if isolated {
            let (bundle, proxy) = mac_proxy(&helper, id, _name)
                .context("CAPABILITY_UNAVAILABLE: 无法准备独立应用窗口")?;
            (Some(bundle), proxy)
        } else {
            (None, helper)
        };
        let mut command = tokio::process::Command::new(helper);
        // The fallback is the existing, trusted embedded helper and is never
        // promoted to a regular AppKit application by inherited environment.
        if isolated {
            command.env("KITECLEF_NATIVE_APP_ID", id);
        } else {
            command.env_remove("KITECLEF_NATIVE_APP_ID");
        }
        let mut child = command
            .kill_on_drop(true)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .context("CAPABILITY_UNAVAILABLE: 无法启动本机独立窗口组件")?;
        Ok(Self {
            input: child.stdin.take().context("native stdin")?,
            output: child.stdout.take().context("native stdout")?,
            child,
            isolated,
            #[cfg(target_os = "macos")]
            _bundle: bundle,
        })
    }
    async fn call(&mut self, msg: &Value, payload: &[u8]) -> Result<Value> {
        ensure!(
            self.child.try_wait()?.is_none(),
            "CAPABILITY_UNAVAILABLE: 本机独立窗口已退出"
        );
        send(&mut self.input, msg, payload).await?;
        let reply = timeout(Duration::from_secs(5), read_record(&mut self.output)).await??;
        ensure!(reply.bytes.is_empty(), "invalid native response");
        reply
            .meta
            .get("ok")
            .cloned()
            .context("CAPABILITY_UNAVAILABLE: 本机无法显示或操作该窗口")
    }
}
/// Each app/device has a native worker. All windows of that app share the
/// worker, and retain their individual authenticated window+lease bindings.
pub(super) struct Surface {
    peer: Uuid,
    workers: BTreeMap<String, Worker>,
    bindings: BTreeMap<(String, u64), String>,
    failed: Vec<Value>,
}
impl Surface {
    pub(super) fn new(peer: Uuid) -> Self {
        Self {
            peer,
            workers: BTreeMap::new(),
            bindings: BTreeMap::new(),
            failed: Vec::new(),
        }
    }
    fn invalidate_app(&mut self, app: &str) {
        self.workers.remove(app);
        self.bindings.retain(|(id, lease), owner| {
            if owner.as_str() == app {
                self.failed.push(json!({"window_id":id,"lease":lease}));
                false
            } else {
                true
            }
        });
    }

    async fn poll(&mut self) -> Result<Value> {
        let mut jobs = JoinSet::new();
        // Poll concurrently, with a bounded wait. Dropping an unanswered stream
        // is necessary: its next response could belong to the expired request.
        for (app, mut worker) in std::mem::take(&mut self.workers) {
            jobs.spawn(async move {
                let result = timeout(
                    Duration::from_millis(400),
                    worker.call(&json!({"op":"poll"}), &[]),
                )
                .await;
                (app, worker, result)
            });
        }
        let mut intents = Vec::<rd_seamless::Command>::new();
        let mut events = Vec::<Value>::new();
        while let Some(job) = jobs.join_next().await {
            let Ok((app, worker, Ok(Ok(reply)))) = job else {
                // Its bindings are invalidated below; other workers run on.
                continue;
            };
            let Ok(mut pending) = Vec::<rd_seamless::Command>::deserialize(&reply["intents"])
            else {
                continue;
            };
            let Ok(mut updates) = Vec::<Value>::deserialize(&reply["content_events"]) else {
                continue;
            };
            intents.append(&mut pending);
            events.append(&mut updates);
            self.workers.insert(app, worker);
        }
        let lost: std::collections::BTreeSet<_> = self
            .bindings
            .values()
            .filter(|app| !self.workers.contains_key(*app))
            .cloned()
            .collect();
        for app in lost {
            self.invalidate_app(&app);
        }
        Ok(
            json!({"intents":intents,"content_events":events,"native_failed":std::mem::take(&mut self.failed)}),
        )
    }

    pub(super) async fn call(&mut self, msg: Value, payload: &[u8]) -> Result<Value> {
        let op = msg["op"].as_str().context("native window operation")?;
        if op == "poll" {
            return self.poll().await;
        }
        let window = msg["binding"]["window_id"]
            .as_str()
            .context("native window id")?
            .to_owned();
        let lease = msg["binding"]["lease"].as_u64().context("native lease")?;
        let b = (window, lease);
        let native_key = msg["window"]["native_app_key"]
            .as_str()
            .filter(|key| key.len() == 64 && key.bytes().all(|b| b.is_ascii_hexdigit()));
        let app = if op == "attach" {
            if let Some(app) = self.bindings.get(&b) {
                app.clone()
            } else {
                match native_key {
                    Some(key) => application_identity(self.peer, key),
                    // Older hosts intentionally redact native identity. Preserve a
                    // usable window without claiming an app-specific shell identity.
                    _ => application_identity(self.peer, &format!("legacy:{b:?}")),
                }
            }
        } else {
            self.bindings
                .get(&b)
                .context("native lease not open")?
                .clone()
        };
        let attach = op == "attach";
        let detach = op == "detach";
        let cached = self.workers.contains_key(&app);
        let mut result = if attach && !cached {
            ensure!(self.workers.len() < 4, "too many native apps");
            let name = msg["window"]["app_name"].as_str().unwrap_or("");
            let mut identified = Worker::open(&app, name, native_key.is_some());
            if let Ok(worker) = &mut identified {
                if let Ok(status) = worker.call(&msg, payload).await {
                    self.workers
                        .insert(app.clone(), identified.expect("worker opened"));
                    Ok(status)
                } else {
                    // An unsupported OS/signing model retains the existing
                    // accessory helper behavior without adding privileges.
                    drop(identified);
                    let mut fallback = Worker::open(&app, name, false)?;
                    let status = fallback.call(&msg, payload).await;
                    if status.is_ok() {
                        self.workers.insert(app.clone(), fallback);
                    }
                    status
                }
            } else {
                let mut fallback = Worker::open(&app, name, false)?;
                let status = fallback.call(&msg, payload).await;
                if status.is_ok() {
                    self.workers.insert(app.clone(), fallback);
                }
                status
            }
        } else {
            self.workers
                .get_mut(&app)
                .context("native app worker unavailable")?
                .call(&msg, payload)
                .await
        };
        if attach && result.is_ok() {
            self.bindings.insert(b.clone(), app.clone());
        }
        if detach {
            self.bindings.remove(&b);
        }
        if result.is_err() && cached {
            self.invalidate_app(&app);
        }
        if (attach || detach) && !self.bindings.values().any(|owner| *owner == app) {
            self.workers.remove(&app);
        }
        if let Ok(ref mut status) = result {
            if status.get("native_surfaces").is_some() {
                status["native_surfaces"] = json!(self.bindings.len());
                status["native_app_identity"] =
                    json!(self.workers.get(&app).is_some_and(|w| w.isolated));
            }
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn same_app_groups_only_within_a_peer() {
        let p = Uuid::from_u128(1);
        let q = Uuid::from_u128(2);
        let a = application_identity(p, "com.example.app");
        assert_eq!(a, application_identity(p, "com.example.app"));
        assert_ne!(a, application_identity(p, "com.example.app2"));
        assert_ne!(a, application_identity(q, "com.example.app"));
        assert_eq!(a.len(), PREFIX.len() + 33);
        assert!(a.starts_with("dev.kiteclef.seamless-window."));
        assert!(a
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '.'));
    }
    #[cfg(unix)]
    #[test]
    fn app_names_are_quoted_and_not_used_as_paths() {
        assert_eq!(
            xml_string(&display_name("../<X>&'")),
            "../&lt;X&gt;&amp;&apos; · 筝序远程"
        );
        assert_eq!(display_name("\n\u{202e}"), "筝序远程应用");
    }

    #[cfg(unix)]
    #[test]
    fn app_proxy_is_private_and_never_uses_remote_text_as_a_path() {
        use std::{fs, os::unix::fs::PermissionsExt};
        let source = tempfile::tempdir().unwrap();
        let helper = source.path().join("trusted-helper");
        fs::write(&helper, b"local embedded executable").unwrap();
        let identity = application_identity(Uuid::from_u128(3), "com.example.app");
        let (bundle, exe) = mac_proxy(&helper, &identity, "../<remote>&").unwrap();
        let suffix = exe.strip_prefix(bundle.path()).unwrap();
        assert_eq!(
            suffix.to_str().unwrap(),
            "KiteclefRemote.app/Contents/MacOS/rd-seamless-window"
        );
        assert_eq!(fs::read(&exe).unwrap(), b"local embedded executable");
        assert_eq!(
            fs::metadata(bundle.path()).unwrap().permissions().mode() & 0o077,
            0
        );
        assert_eq!(
            fs::metadata(&exe).unwrap().permissions().mode() & 0o777,
            0o700
        );
        let plist =
            fs::read_to_string(exe.parent().unwrap().parent().unwrap().join("Info.plist")).unwrap();
        assert!(plist.contains(&identity));
        assert!(plist.contains("../&lt;remote&gt;&amp; · 筝序远程"));
        assert!(!plist.contains("../<remote>"));
        let root = bundle.path().to_path_buf();
        drop(bundle);
        assert!(!root.exists());
    }

    #[cfg(all(unix, not(target_os = "macos")))]
    #[test]
    fn a_stalled_worker_loses_only_its_own_binding() {
        // Exercise the real worker transport with two local children and
        // fixed bytes, without relying on a native window server.
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        runtime.block_on(async {
            fn test_worker(script: &str) -> Worker {
                let mut child = tokio::process::Command::new("/bin/sh")
                    .args(["-c", script])
                    .kill_on_drop(true)
                    .stdin(Stdio::piped())
                    .stdout(Stdio::piped())
                    .spawn()
                    .unwrap();
                Worker {
                    input: child.stdin.take().unwrap(),
                    output: child.stdout.take().unwrap(),
                    child,
                    isolated: true,
                }
            }
            let mut data = Vec::new();
            rd_seamless::surface_io::write_record(
                &mut data,
                &json!({"ok":{"intents":[],"content_events":[{"kind":"survivor"}]}}),
                &[],
            )
            .unwrap();
            let printed = data
                .iter()
                .map(|b| format!("\\{:03o}", b))
                .collect::<String>();
            let mut router = Surface::new(Uuid::nil());
            router.workers.insert(
                "healthy".into(),
                test_worker(&format!("printf '{printed}'; exec cat >/dev/null")),
            );
            router
                .workers
                .insert("stalled".into(), test_worker("exec sleep 3"));
            router
                .bindings
                .insert(("first".into(), 1), "healthy".into());
            router
                .bindings
                .insert(("second".into(), 2), "stalled".into());
            let state = router.poll().await.unwrap();
            assert_eq!(
                state["native_failed"],
                json!([{"window_id":"second","lease":2}])
            );
            assert_eq!(state["content_events"], json!([{"kind":"survivor"}]));
            assert_eq!(router.workers.len(), 1);
            assert_eq!(router.bindings.len(), 1);
            assert!(router.workers.contains_key("healthy"));
        });
    }
}
