//! A dedicated session grants exactly one device tool. Its scope set and empty
//! media format list are authenticated by the invitation and acceptance.
use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Capability {
    Files,
    Ports,
    Seamless,
    Terminal,
    Usb,
}
impl Capability {
    pub fn defaults() -> Vec<Self> {
        vec![Self::Files, Self::Ports, Self::Seamless]
    }
    pub fn scopes(self) -> Vec<String> {
        match self {
            Self::Files => vec!["file.read", "file.write"],
            Self::Ports => vec!["ports"],
            Self::Terminal => vec!["terminal"],
            Self::Seamless => vec!["seamless"],
            Self::Usb => vec!["usb"],
        }
        .into_iter()
        .map(str::to_owned)
        .collect()
    }
    pub fn from_scopes(scopes: &[String]) -> Result<Option<Self>> {
        let has = |s| scopes.iter().any(|x| x == s);
        if has("view") && !has("ports") && !has("usb") {
            return Ok(None);
        }
        if !scopes.is_empty()
            && scopes.len() <= 2
            && scopes
                .iter()
                .all(|s| matches!(s.as_str(), "file.read" | "file.write"))
            && (scopes.len() == 1 || scopes[0] != scopes[1])
        {
            return Ok(Some(Self::Files));
        }
        match scopes {
            [s] if s == "terminal" => Ok(Some(Self::Terminal)),
            [s] if s == "ports" => Ok(Some(Self::Ports)),
            [s] if s == "seamless" => Ok(Some(Self::Seamless)),
            [a, b] if (a == "seamless" && b == "input") || (a == "input" && b == "seamless") => {
                Ok(Some(Self::Seamless))
            }
            [s] if s == "usb" => Ok(Some(Self::Usb)),
            _ => bail!("FORBIDDEN: invalid dedicated session scopes"),
        }
    }
    pub fn extension(self) -> &'static str {
        match self {
            Self::Files => "files",
            Self::Ports => "ports",
            Self::Terminal => "rd.term.v1",
            Self::Seamless => "rd.seamless.v1",
            Self::Usb => "usb",
        }
    }
}

/// Local resource grants live next to the identity policy, outside all shared
/// file roots. A different server, account, local device, or peer key gets a
/// different file. Nothing from the signaling service can modify its contents.
#[derive(Clone)]
pub(super) struct GrantStore(std::path::PathBuf);
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct PortGrant {
    pub name: String,
    pub local_role: PortRole,
    pub local_port: u16,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum PortRole {
    Listen,
    Target,
}
#[derive(Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub(super) struct Resources {
    pub ports: Vec<PortGrant>,
    pub apps: Option<Vec<String>>,
    pub background_apps: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub badge_apps: Vec<String>,
}
impl GrantStore {
    pub fn new(local_path: &std::path::Path, peer: uuid::Uuid, key: &str) -> Self {
        let name = format!(
            "{}\n{peer}\n{key}",
            local_path.file_name().unwrap_or_default().to_string_lossy()
        );
        Self(local_path.with_file_name(format!(
            "resources-{}.json",
            rd_identity::sha256_hex(name.as_bytes())
        )))
    }
    pub fn read(&self) -> Result<Resources> {
        match std::fs::read(&self.0) {
            Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Resources::default()),
            Err(e) => Err(e.into()),
        }
    }
    pub fn edit(&self, patch: impl FnOnce(&mut Resources) -> Result<()>) -> Result<Resources> {
        let lock = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(self.0.with_extension("lock"))?;
        fs2::FileExt::lock_exclusive(&lock)?;
        let mut value = self.read()?;
        patch(&mut value)?;
        anyhow::ensure!(
            value.background_apps.len() <= 32
                && value.badge_apps.len() <= 32
                && value.ports.len() <= 32
                && value.apps.as_ref().is_none_or(|a| a.len() <= 32),
            "INVALID_MESSAGE: resource limit"
        );
        for (i, r) in value.ports.iter().enumerate() {
            anyhow::ensure!(
                r.local_port > 0
                    && !r.name.trim().is_empty()
                    && r.name == r.name.trim()
                    && r.name.chars().count() <= 48
                    && !r.name.chars().any(char::is_control)
                    && !value.ports[..i]
                        .iter()
                        .any(|v| v.name == r.name && v.local_role == r.local_role),
                "INVALID_MESSAGE: invalid or duplicate port rule"
            );
        }
        for apps in [
            value.apps.as_deref().unwrap_or_default(),
            value.background_apps.as_slice(),
            value.badge_apps.as_slice(),
        ] {
            for (i, a) in apps.iter().enumerate() {
                anyhow::ensure!(
                    !a.trim().is_empty()
                        && a.len() <= 2048
                        && !a.chars().any(char::is_control)
                        && !apps[..i].contains(a),
                    "INVALID_MESSAGE: invalid or duplicate application"
                );
            }
        }
        let mut tmp = tempfile::NamedTempFile::new_in(
            self.0
                .parent()
                .ok_or_else(|| anyhow::anyhow!("invalid private resource path"))?,
        )?;
        serde_json::to_writer(&mut tmp, &value)?;
        tmp.as_file().sync_all()?;
        tmp.persist(&self.0)?;
        Ok(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn each_tool_accepts_only_its_own_signed_scopes() {
        assert!(!Capability::defaults().contains(&Capability::Terminal));
        assert!(!Capability::defaults().contains(&Capability::Usb));
        for tool in Capability::defaults()
            .into_iter()
            .chain([Capability::Terminal, Capability::Usb])
        {
            assert_eq!(Capability::from_scopes(&tool.scopes()).unwrap(), Some(tool));
        }
        assert_eq!(
            Capability::from_scopes(&["file.read".into()]).unwrap(),
            Some(Capability::Files)
        );
        assert_eq!(
            Capability::from_scopes(&["seamless".into()]).unwrap(),
            Some(Capability::Seamless)
        );
        assert_eq!(
            Capability::from_scopes(&["input".into(), "seamless".into()]).unwrap(),
            Some(Capability::Seamless)
        );
        for scopes in [
            vec![],
            vec!["terminal", "ports"],
            vec!["ports", "view"],
            vec!["usb", "view"],
            vec!["usb", "input"],
            vec!["usb", "ports"],
            vec!["seamless", "file.write"],
        ] {
            assert!(Capability::from_scopes(
                &scopes.into_iter().map(str::to_owned).collect::<Vec<_>>()
            )
            .is_err());
        }
    }

    #[test]
    fn resources_are_private_to_both_devices_and_the_verified_peer_key() {
        let dir = tempfile::tempdir().unwrap();
        let local = dir.path().join("local.json");
        let peer = uuid::Uuid::new_v4();
        let empty = GrantStore::new(&local, peer, "empty-policy");
        assert!(empty.read().unwrap().apps.is_none());
        empty
            .edit(|r| {
                r.apps = Some(vec![]);
                Ok(())
            })
            .unwrap();
        assert_eq!(empty.read().unwrap().apps, Some(vec![]));
        let grant = PortGrant {
            name: "dev".into(),
            local_role: PortRole::Target,
            local_port: 8400,
        };
        let store = GrantStore::new(&local, peer, "first-key");
        store
            .edit(|r| {
                r.ports.push(grant.clone());
                Ok(())
            })
            .unwrap();
        assert_eq!(
            GrantStore::new(&local, peer, "first-key")
                .read()
                .unwrap()
                .ports
                .as_slice(),
            std::slice::from_ref(&grant)
        );
        for other in [
            GrantStore::new(&local, peer, "rotated"),
            GrantStore::new(&local, uuid::Uuid::new_v4(), "first-key"),
            GrantStore::new(&dir.path().join("other.json"), peer, "first-key"),
        ] {
            assert!(other.read().unwrap().ports.is_empty());
        }
        assert!(store
            .edit(|r| {
                r.ports.push(grant);
                Ok(())
            })
            .is_err());
        assert_eq!(store.read().unwrap().ports.len(), 1);
        store
            .edit(|r| {
                r.ports.clear();
                Ok(())
            })
            .unwrap();
        assert!(store.read().unwrap().ports.is_empty());
    }
}
