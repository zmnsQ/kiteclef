//! Detailed local diagnostics map to the deployed signaling protocol's smaller enum.
use std::fmt;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Failure {
    ScreenPermission,
    SharingStopped,
    Ice,
    Capture,
    Format,
    Expired,
    Transport,
}
impl Failure {
    pub fn code(self) -> &'static str {
        match self {
            Self::SharingStopped => "revoked",
            Self::ScreenPermission => "host_screen_permission",
            Self::Ice => "ice_failed",
            Self::Capture => "media_capture_failed",
            Self::Format => "format_mismatch",
            Self::Expired => "expired",
            Self::Transport => "transport",
        }
    }
    pub fn wire(self) -> &'static str {
        match self {
            Self::SharingStopped => "revoked",
            Self::ScreenPermission | Self::Capture | Self::Format => "unsupported",
            Self::Ice | Self::Transport => "transport",
            Self::Expired => "expired",
        }
    }
    pub fn classify(err: &anyhow::Error) -> Self {
        if let Some(tag) = err.downcast_ref::<Self>() {
            return *tag;
        }
        Self::Transport
    }
}
impl fmt::Display for Failure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.code())
    }
}
impl std::error::Error for Failure {}

pub(super) fn peer_reason(kind: &str, reason: Option<&str>) -> &'static str {
    if kind == "session.reject" {
        match reason {
            Some("unsupported") => return "unsupported",
            Some("occupied") => return "occupied",
            Some("expired") => return "expired",
            _ => {}
        }
    }
    if kind == "session.close" {
        match reason {
            Some("transport") => return "transport",
            Some("unsupported") => return "unsupported",
            Some("expired") => return "expired",
            Some("revoked") => return "revoked",
            Some("identity") => return "identity",
            Some("user") => return "user",
            _ => {}
        }
    }
    "peer closed or declined"
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn typed_failures_survive_context_and_use_schema_compatible_wire_reasons() {
        for (failure, local, wire) in [
            (
                Failure::ScreenPermission,
                "host_screen_permission",
                "unsupported",
            ),
            (Failure::SharingStopped, "revoked", "revoked"),
            (Failure::Capture, "media_capture_failed", "unsupported"),
            (Failure::Format, "format_mismatch", "unsupported"),
            (Failure::Ice, "ice_failed", "transport"),
            (Failure::Expired, "expired", "expired"),
        ] {
            let e = anyhow::anyhow!("driver detail")
                .context(failure)
                .context("negotiate");
            assert_eq!(Failure::classify(&e).code(), local);
            assert_eq!(Failure::classify(&e).wire(), wire);
            assert!(format!("{e:#}").contains("driver detail"));
        }
        assert_eq!(
            Failure::classify(&anyhow::anyhow!("connection reset")),
            Failure::Transport
        );
        for r in [
            "unsupported",
            "expired",
            "revoked",
            "user",
            "transport",
            "identity",
        ] {
            assert_eq!(peer_reason("session.close", Some(r)), r);
        }
        assert_eq!(
            peer_reason("session.reject", Some("unsupported")),
            "unsupported"
        );
        assert_eq!(
            peer_reason("session.reject", Some("declined")),
            "peer closed or declined"
        );
        assert_eq!(peer_reason("session.reject", Some("occupied")), "occupied");
        assert_eq!(peer_reason("session.reject", Some("expired")), "expired");
        assert_eq!(
            peer_reason("session.close", Some("occupied")),
            "peer closed or declined"
        );
    }
}
