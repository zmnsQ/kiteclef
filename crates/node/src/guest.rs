//! The anonymous endpoint is a temporary, assistance-only Host.
use super::*;

pub(super) const SCOPES: [&str; 3] = ["view", "audio", "input"];

pub(super) fn scopes(scopes: &[String]) -> Result<()> {
    ensure!(
        scopes.iter().any(|s| s == "view")
            && scopes.len() <= SCOPES.len()
            && scopes
                .iter()
                .enumerate()
                .all(|(i, s)| SCOPES.contains(&s.as_str()) && !scopes[..i].contains(s)),
        "FORBIDDEN: guest assistance permits view, audio and input only"
    );
    Ok(())
}

pub(super) fn method_allowed(method: &str) -> bool {
    matches!(
        method,
        "guest.stop"
            | "assist.create"
            | "approve"
            | "decline"
            | "disconnect"
            | "incoming.get"
            | "incoming.set"
            | "engine.probe"
            | "platform.permissions"
            | "session.permissions.get"
            | "session.permissions.set"
            | "stats"
    )
}

pub(super) fn policy(enabled: bool) -> device::IncomingPolicy {
    device::IncomingPolicy {
        enabled,
        same_account_approval: device::Approval::Ask,
        auto_scopes: vec![],
        account_capabilities: vec![],
        gamepad_auto: false,
    }
}

pub(super) fn incoming_patch(params: &Value) -> Result<device::IncomingPolicy> {
    let fields = params
        .as_object()
        .context("INVALID_MESSAGE: expected enabled")?;
    ensure!(
        fields.len() == 1,
        "FORBIDDEN: guest approval policy is fixed"
    );
    Ok(policy(
        params["enabled"]
            .as_bool()
            .context("INVALID_MESSAGE: expected enabled boolean")?,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_assisted_host_controls_are_available() {
        let limits = SCOPES.map(str::to_string);
        assert!(scopes(&limits).is_ok());
        for item in [
            "file.read",
            "clipboard.write",
            "terminal",
            "seamless",
            "ports",
            "usb",
            "view",
        ] {
            assert!(scopes(&["view".into(), item.into()]).is_err());
        }
        assert!(scopes(&["audio".into()]).is_err());
        assert!(policy(true).automatic(false, false, &limits).is_none());
        assert!(incoming_patch(&json!({"enabled":true,"auto_scopes":["input"]})).is_err());
        for method in [
            "connect",
            "assist.redeem",
            "usb.devices",
            "ports.list",
            "clipboard.set",
            "file.send",
            "terminal.open",
            "wake",
            "devices.list",
            "config.get",
            "account.register",
            "gamepad.start",
        ] {
            assert!(!method_allowed(method));
        }
    }
}
