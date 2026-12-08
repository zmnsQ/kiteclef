use super::*;
use rand::{rngs::OsRng, RngCore};
use std::io::ErrorKind;

/// The desktop frontend supplies its private identity directory. A standalone
/// bidirectional RPC process can also keep its state under its private inbox.
pub(super) fn directory(mode: NodeMode, inbox: &std::path::Path) -> Option<PathBuf> {
    std::env::var_os("RD_IDENTITY_DIR")
        .map(PathBuf::from)
        .or_else(|| (mode == NodeMode::Bidirectional).then(|| inbox.join(".node-identity")))
}

pub(super) fn identity(
    dir: Option<&std::path::Path>,
    server: &str,
    account: Uuid,
    mode: NodeMode,
) -> Result<(Uuid, DeviceKeypair)> {
    match dir {
        Some(dir) => identity_in(dir, server, account, mode),
        None => Ok((Uuid::new_v4(), DeviceKeypair::generate())),
    }
}

pub(super) fn incoming_path(
    dir: &std::path::Path,
    server: &str,
    account: Uuid,
    device: Uuid,
) -> PathBuf {
    let name =
        rd_identity::sha256_hex(format!("{server}\n{account}\n{device}\nincoming").as_bytes());
    dir.join(format!("{name}.json"))
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Approval {
    Auto,
    Ask,
}

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct IncomingPolicy {
    pub enabled: bool,
    pub same_account_approval: Approval,
    pub auto_scopes: Vec<String>,
    #[serde(default = "default_gamepad_auto")]
    pub gamepad_auto: bool,
    #[serde(default = "Capability::defaults")]
    pub account_capabilities: Vec<Capability>,
}
fn default_gamepad_auto() -> bool {
    true
}
impl Default for IncomingPolicy {
    fn default() -> Self {
        Self {
            enabled: true,
            gamepad_auto: true,
            account_capabilities: Capability::defaults(),
            same_account_approval: Approval::Auto,
            auto_scopes: ["view", "audio", "input"].map(str::to_owned).to_vec(),
        }
    }
}
impl IncomingPolicy {
    pub fn fixed(enabled: bool) -> Self {
        Self {
            enabled,
            same_account_approval: Approval::Ask,
            ..Self::default()
        }
    }
    fn validate(&self) -> Result<()> {
        ensure!(
            self.account_capabilities
                .iter()
                .collect::<std::collections::BTreeSet<_>>()
                .len()
                == self.account_capabilities.len(),
            "INVALID_MESSAGE: duplicate capability"
        );
        let mut seen = std::collections::BTreeSet::new();
        ensure!(
            self.auto_scopes.iter().all(|s| matches!(
                s.as_str(),
                "view"
                    | "audio"
                    | "input"
                    | "clipboard.read"
                    | "clipboard.write"
                    | "file.read"
                    | "file.write"
            ) && seen.insert(s.as_str()))
                && seen.contains("view"),
            "INVALID_MESSAGE: invalid automatic scopes"
        );
        Ok(())
    }
    pub fn automatic(
        &self,
        same_account: bool,
        has_grant: bool,
        requested: &[String],
    ) -> Option<Vec<String>> {
        (self.enabled
            && same_account
            && !has_grant
            && requested.iter().any(|s| s == "view")
            && !requested
                .iter()
                .any(|s| matches!(s.as_str(), "terminal" | "seamless")))
        .then(|| {
            requested
                .iter()
                .filter(|s| self.auto_scopes.contains(*s))
                .cloned()
                .collect()
        })
    }
    /// The saved device policy decides whether same-account window operations
    /// may use background (accessibility) control. This is separate from the
    /// session's generic input scope.
    pub fn tool_background(&self) -> bool {
        self.enabled && self.auto_scopes.iter().any(|s| s == "input")
    }
    /// Dedicated tools are same-account only and follow the zero-prompt rule.
    /// Only the optional input scope follows the device's auto-scope policy;
    /// read-only and disabled settings stay authoritative.
    pub fn automatic_tool(&self, requested: &[String]) -> Option<Vec<String>> {
        self.enabled.then(|| {
            requested
                .iter()
                .filter(|s| {
                    s.as_str() != "input" || self.auto_scopes.iter().any(|a| a == "input")
                })
                .cloned()
                .collect()
        })
    }
}
pub(super) fn load_incoming(path: &std::path::Path) -> Result<IncomingPolicy> {
    match std::fs::read(path) {
        Ok(value) => {
            let raw: Value =
                serde_json::from_slice(&value).context("invalid saved incoming preference")?;
            let policy = if let Some(enabled) = raw.as_bool() {
                IncomingPolicy {
                    enabled,
                    ..Default::default()
                }
            } else {
                serde_json::from_value(raw).context("invalid saved incoming policy")?
            };
            policy.validate()?;
            Ok(policy)
        }
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(IncomingPolicy::default()),
        Err(e) => Err(e).context("cannot read incoming preference"),
    }
}
pub(super) fn update_incoming(path: &std::path::Path, patch: &Value) -> Result<IncomingPolicy> {
    let fields = patch
        .as_object()
        .context("INVALID_MESSAGE: incoming policy must be an object")?;
    ensure!(
        !fields.is_empty(),
        "INVALID_MESSAGE: no incoming policy fields"
    );
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(path.with_extension("lock"))?;
    fs2::FileExt::lock_exclusive(&lock)?;
    let mut new = serde_json::to_value(load_incoming(path)?)?;
    new.as_object_mut().unwrap().extend(fields.clone());
    let policy: IncomingPolicy =
        serde_json::from_value(new).context("INVALID_MESSAGE: invalid incoming policy fields")?;
    policy.validate()?;
    let dir = path
        .parent()
        .context("missing incoming preference directory")?;
    let mut file = tempfile::NamedTempFile::new_in(dir)?;
    serde_json::to_writer(&mut file, &policy)?;
    file.as_file().sync_all()?;
    file.persist(path)?;
    Ok(policy)
}

fn identity_in(
    dir: &std::path::Path,
    server: &str,
    account: Uuid,
    mode: NodeMode,
) -> Result<(Uuid, DeviceKeypair)> {
    std::fs::create_dir_all(dir)?;
    let path_for = |slot: &str| {
        dir.join(rd_identity::sha256_hex(
            format!("{server}\n{account}\n{slot}").as_bytes(),
        ))
    };
    let slot = match mode {
        NodeMode::Fixed(Role::Host) => "true",
        NodeMode::Fixed(Role::Viewer) => "false",
        NodeMode::Bidirectional => "node",
    };
    let path = path_for(slot);
    let decode = |bytes: &[u8]| -> Result<(Uuid, DeviceKeypair)> {
        ensure!(bytes.len() == 48, "invalid device identity");
        Ok((
            Uuid::from_slice(&bytes[..16])?,
            DeviceKeypair::from_seed(bytes[16..].try_into()?),
        ))
    };
    if path.try_exists()? {
        return decode(&std::fs::read(&path)?);
    }
    let mut data = [0; 48];
    data[..16].copy_from_slice(Uuid::new_v4().as_bytes());
    OsRng.fill_bytes(&mut data[16..]);
    if mode == NodeMode::Bidirectional {
        // Prefer the old Host trust anchor (saved by remote controllers). A
        // viewer-only installation keeps its existing registration as well.
        for previous in [path_for("true"), path_for("false")] {
            if previous.try_exists()? {
                let old = std::fs::read(previous)?;
                ensure!(old.len() == data.len(), "invalid legacy device identity");
                data.copy_from_slice(&old);
                break;
            }
        }
    }
    let mut f = tempfile::NamedTempFile::new_in(dir)?;
    f.write_all(&data)?;
    f.as_file().sync_all()?;
    match f.persist_noclobber(&path) {
        Ok(_) => decode(&data),
        Err(e) if e.error.kind() == ErrorKind::AlreadyExists => decode(&std::fs::read(&path)?),
        Err(e) => Err(e.into()),
    }
}

/// Both endpoints derive this value locally from their keys and the one-use grant.
pub(super) fn verification(grant: Uuid, host: &str, viewer: &str) -> String {
    let digest =
        rd_identity::sha256_hex(format!("rd/assist/v1/{grant}/{host}/{viewer}").as_bytes());
    format!("{}-{}-{}", &digest[..4], &digest[4..8], &digest[8..12]).to_uppercase()
}

#[cfg(test)]
mod tests {
    use super::*;
    fn read(dir: &std::path::Path, account: Uuid, mode: NodeMode) -> (Uuid, String) {
        let (id, key) = identity_in(dir, "https://desk.test/v1", account, mode).unwrap();
        (id, key.public_key_b64())
    }
    #[test]
    fn tool_input_follows_auto_scopes() {
        let mut policy = IncomingPolicy::default();
        let requested = vec!["seamless".to_string(), "input".to_string()];
        assert_eq!(policy.automatic_tool(&requested).unwrap(), requested);
        policy.same_account_approval = Approval::Ask;
        assert_eq!(policy.automatic_tool(&requested).unwrap(), requested);
        policy.same_account_approval = Approval::Auto;
        policy.auto_scopes.retain(|s| s != "input");
        assert_eq!(
            policy.automatic_tool(&requested).unwrap(),
            vec!["seamless".to_string()]
        );
        assert_eq!(
            policy
                .automatic_tool(&["file.read".into(), "file.write".into()])
                .unwrap(),
            vec!["file.read".to_string(), "file.write".to_string()]
        );
    }
    #[test]
    fn same_account_auto_ignores_saved_ask_and_tool_background_follows_auto_scopes() {
        let mut policy = IncomingPolicy::default();
        policy.same_account_approval = Approval::Ask;
        let requested = vec!["view".to_string(), "input".to_string()];
        assert_eq!(policy.automatic(true, false, &requested).unwrap(), requested);
        assert!(policy.tool_background());
        policy.auto_scopes.retain(|s| s != "input");
        assert_eq!(
            policy.automatic(true, false, &requested).unwrap(),
            vec!["view".to_string()]
        );
        assert!(policy.automatic(false, false, &requested).is_none());
        assert!(!policy.tool_background());
    }
    #[test]
    fn incoming_default_saved_choice_and_scope() {
        let dir = tempfile::tempdir().unwrap();
        let account = Uuid::new_v4();
        let first = Uuid::new_v4();
        let path = incoming_path(dir.path(), "https://a/v1", account, first);
        assert!(load_incoming(&path).unwrap().enabled);
        update_incoming(&path, &json!({"enabled":false})).unwrap();
        assert!(!load_incoming(&path).unwrap().enabled);
        for other in [
            incoming_path(dir.path(), "https://b/v1", account, first),
            incoming_path(dir.path(), "https://a/v1", Uuid::new_v4(), first),
            incoming_path(dir.path(), "https://a/v1", account, Uuid::new_v4()),
        ] {
            assert!(load_incoming(&other).unwrap().enabled);
        }
        update_incoming(&path, &json!({"enabled":true})).unwrap();
        assert!(load_incoming(&path).unwrap().enabled);
        std::fs::write(&path, b"damaged").unwrap();
        assert!(load_incoming(&path).is_err());
        assert!(
            update_incoming(&dir.path().join("absent/choice"), &json!({"enabled":false})).is_err()
        );
    }
    #[test]
    fn same_account_policy_intersects_local_scopes_and_never_auto_approves_a_grant() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("host.json");
        // Migrate a previously persisted boolean, including explicit opt-out.
        std::fs::write(&path, b"false").unwrap();
        let requested =
            ["view", "audio", "input", "clipboard.write", "file.read"].map(str::to_owned);
        assert!(load_incoming(&path)
            .unwrap()
            .automatic(true, false, &requested)
            .is_none());
        let policy = update_incoming(&path, &json!({"enabled":true})).unwrap();
        assert_eq!(
            policy.automatic(true, false, &requested[..3]).unwrap(),
            ["view", "audio", "input"]
        );
        // Android 0.2.3 sends optional clipboard/file scopes with ordinary
        // screen invitations. Sign only the local allow-list intersection.
        assert_eq!(
            policy.automatic(true, false, &requested).unwrap(),
            ["view", "audio", "input"]
        );
        for (same, grant) in [(true, true), (false, true), (false, false)] {
            assert!(policy.automatic(same, grant, &requested[..3]).is_none());
        }
        for scope in ["terminal", "seamless"] {
            assert!(policy
                .automatic(true, false, &["view".into(), scope.into()])
                .is_none());
        }
        let manual = update_incoming(
            &path,
            &json!({"same_account_approval":"ask","auto_scopes":["view","file.read"]}),
        )
        .unwrap();
        // Saved Ask is legacy; same-account allowed scopes now auto-approve.
        assert_eq!(
            manual.automatic(true, false, &requested).unwrap(),
            ["view", "file.read"]
        );
        assert!(update_incoming(&path, &json!({"auto_scopes":["file.read"]})).is_err());
        assert!(update_incoming(&path, &json!({"auto_scopes":["view","invented"]})).is_err());
        assert!(update_incoming(&path, &json!({"same_account":true})).is_err());
        let resumed = update_incoming(&path, &json!({"same_account_approval":"auto"})).unwrap();
        assert!(resumed.enabled);
        assert_eq!(
            resumed
                .automatic(true, false, &["view".into(), "file.read".into()])
                .unwrap(),
            ["view", "file.read"]
        );
    }

    #[test]
    fn unified_identity_survives_restart_and_migrates_both_legacy_roles() {
        for old in [
            vec![],
            vec![Role::Viewer],
            vec![Role::Host],
            vec![Role::Viewer, Role::Host],
        ] {
            let dir = tempfile::tempdir().unwrap();
            let account = Uuid::new_v4();
            let mut preferred = None;
            for role in old {
                preferred = Some(read(dir.path(), account, NodeMode::Fixed(role)));
            }
            let unified = read(dir.path(), account, NodeMode::Bidirectional);
            if let Some(expected) = preferred {
                assert_eq!(unified, expected);
            } else {
                assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
            }
            assert_eq!(read(dir.path(), account, NodeMode::Bidirectional), unified);
            assert_ne!(
                read(dir.path(), Uuid::new_v4(), NodeMode::Bidirectional),
                unified
            );
        }
    }
}
