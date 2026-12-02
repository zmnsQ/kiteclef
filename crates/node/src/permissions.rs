//! Per-session controls derived exclusively from the authenticated grants.
use super::*;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Group {
    Input = 0,
    Clipboard = 1,
    File = 2,
}

impl Group {
    pub(super) fn for_scope(s: &str) -> Option<Self> {
        match s {
            "input" => Some(Self::Input),
            "clipboard.read" | "clipboard.write" => Some(Self::Clipboard),
            "file.read" | "file.write" => Some(Self::File),
            _ => None,
        }
    }
    pub(super) fn for_message(t: &str) -> Option<Self> {
        match t.split_once('.')?.0 {
            "input" => Some(Self::Input),
            "clipboard" => Some(Self::Clipboard),
            "file" => Some(Self::File),
            _ => None,
        }
    }
}

const GROUPS: [(&str, Group); 3] = [
    ("input", Group::Input),
    ("clipboard", Group::Clipboard),
    ("file", Group::File),
];

#[derive(Clone, Copy)]
pub(super) struct Permissions {
    ceiling: [bool; 3],
    enabled: [bool; 3],
    epochs: [u32; 3],
}

impl Permissions {
    pub(super) fn new(grants: &[String]) -> Self {
        let mut ceiling = [false; 3];
        for g in grants.iter().filter_map(|s| Group::for_scope(s)) {
            ceiling[g as usize] = true;
        }
        Self {
            ceiling,
            enabled: ceiling,
            epochs: [0; 3],
        }
    }
    pub(super) fn on(self, group: Group) -> bool {
        self.enabled[group as usize]
    }
    pub(super) fn epoch(self, group: Group) -> u32 {
        self.epochs[group as usize]
    }
    pub(super) fn flags(self) -> Value {
        json!({"input":self.on(Group::Input),"clipboard":self.on(Group::Clipboard),"file":self.on(Group::File)})
    }
    pub(super) fn patch(mut self, p: &Value) -> Result<Self> {
        let options = p
            .as_object()
            .context("INVALID_MESSAGE: expected permission switches")?;
        ensure!(
            !options.is_empty(),
            "INVALID_MESSAGE: missing permission switches"
        );
        for (name, value) in options {
            let (_, g) = GROUPS
                .iter()
                .find(|(k, _)| name == k)
                .context("INVALID_MESSAGE: unknown permission")?;
            let enabled = value
                .as_bool()
                .context("INVALID_MESSAGE: expected boolean")?;
            let i = *g as usize;
            ensure!(
                !enabled || self.ceiling[i],
                "FORBIDDEN: outside approved {name} scopes"
            );
            if self.enabled[i] != enabled {
                self.epochs[i] = self.epochs[i]
                    .checked_add(1)
                    .context("permission epoch exhausted")?;
                self.enabled[i] = enabled;
            }
        }
        Ok(self)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn switches_restore_only_signed_directions_and_leave_other_epochs_alone() {
        let caps: Vec<_> = ["view", "audio", "clipboard.read", "input"]
            .map(String::from)
            .into();
        let p = Permissions::new(&caps);
        assert!(!p.on(Group::File));
        assert!(p.patch(&json!({"input":false,"file":true})).is_err());
        assert!(p.on(Group::Input));
        let disabled = p.patch(&json!({"input":false})).unwrap();
        assert_eq!(disabled.epoch(Group::Input), 1);
        assert_eq!(disabled.epoch(Group::Clipboard), 0);
        let reopened = disabled.patch(&json!({"input":true})).unwrap();
        assert_eq!(reopened.epoch(Group::Input), 2);
        assert!(reopened.patch(&json!({"view":false})).is_err());
        assert!(reopened.patch(&json!({"file":null})).is_err());
    }
}
