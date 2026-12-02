use crate::Config;
use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};

/// Before-images are retained until the caller confirms the verified device change.
/// A later administrator edit takes precedence over automatic recovery.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Journal {
    version: u8,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub operation: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub original_count: Option<usize>,
    pub before: Vec<u8>,
    pub proposed: Vec<u8>,
}
impl Journal {
    pub fn new(before: Vec<u8>, proposed: Vec<u8>) -> Self {
        Self {
            version: 1,
            operation: None,
            original_count: None,
            before,
            proposed,
        }
    }
    pub fn validate_recovery(&self, current: &[u8]) -> Result<()> {
        ensure!(self.version == 1, "unknown VDD journal version");
        Config::parse(&self.before)?;
        Config::parse(&self.proposed)?;
        ensure!(current==self.before||current==self.proposed,"VDD configuration changed externally; preserve the journal and reconcile in Virtual Driver Control");
        Ok(())
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn xml(count: u32) -> Vec<u8> {
        format!("<vdd_settings><monitors><count>{count}</count></monitors></vdd_settings>")
            .into_bytes()
    }
    #[test]
    fn uncertain_commit_recovers_only_known_configurations() {
        let record = Journal::new(xml(0), xml(1));
        let saved = serde_json::to_vec(&record).unwrap();
        let persisted: Journal = serde_json::from_slice(&saved).unwrap();
        assert!(persisted.validate_recovery(&xml(0)).is_ok());
        assert!(persisted.validate_recovery(&xml(1)).is_ok());
        assert!(persisted.validate_recovery(&xml(2)).is_err());
    }
}
