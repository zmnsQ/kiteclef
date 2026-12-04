//! Application extensions bind to the signed answer and both authenticated ready frames.
use anyhow::{ensure, Result};
use serde_json::Value;

const EXTENSIONS: [(&str, Option<&str>); 8] = [
    ("media.telemetry", Some("view")),
    ("rd.projection.jpeg.v1", Some("view")),
    ("files", None),
    ("ports", None),
    ("avinput", None),
    ("usb", None),
    ("rd.term.v1", Some("terminal")),
    ("rd.seamless.v1", Some("seamless")),
];

pub fn advertised(scopes: &[String]) -> Vec<&'static str> {
    EXTENSIONS
        .iter()
        .filter_map(|&(name, required)| {
            required
                .is_none_or(|scope| scopes.iter().any(|s| s == scope))
                .then_some(name)
        })
        .collect()
}

pub fn negotiate(
    answer_hash: &str,
    granted: &[String],
    local: &Value,
    remote: &Value,
) -> Result<Vec<String>> {
    ensure!(
        answer_hash.len() == 64
            && answer_hash
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            && [local, remote]
                .iter()
                .all(|ready| ready["answer_hash"].as_str() == Some(answer_hash)),
        "session.ready mismatch"
    );
    let names = |ready: &Value| -> Result<Vec<String>> {
        let Some(v) = ready.get("extensions") else {
            return Ok(Vec::new());
        };
        let values = v
            .as_array()
            .filter(|items| items.len() <= 16)
            .ok_or_else(|| anyhow::anyhow!("invalid ready extensions"))?;
        let mut out = Vec::new();
        for item in values {
            let name = item
                .as_str()
                .filter(|s| !s.is_empty() && s.len() <= 32)
                .ok_or_else(|| anyhow::anyhow!("invalid extension label"))?;
            ensure!(!out.iter().any(|v| v == name), "duplicate ready extension");
            out.push(name.to_owned());
        }
        Ok(out)
    };
    let local = names(local)?;
    let remote = names(remote)?;
    Ok(advertised(granted)
        .into_iter()
        .filter(|n| local.iter().any(|s| s == n) && remote.iter().any(|s| s == n))
        .map(str::to_owned)
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn projection_requires_view_both_ready_and_current_answer() {
        let h = "a".repeat(64);
        let ok = json!({"answer_hash":h,"extensions":["rd.projection.jpeg.v1"]});
        assert_eq!(
            negotiate(&h, &["view".into()], &ok, &ok).unwrap(),
            ["rd.projection.jpeg.v1"]
        );
        assert!(negotiate(&h, &["input".into()], &ok, &ok)
            .unwrap()
            .is_empty());
        assert!(
            negotiate(&h, &["view".into()], &ok, &json!({"answer_hash":h}))
                .unwrap()
                .is_empty()
        );
        assert!(negotiate(
            &h,
            &["view".into()],
            &ok,
            &json!({"answer_hash":"b".repeat(64),"extensions":["rd.projection.jpeg.v1"]})
        )
        .is_err());
    }
    #[test]
    fn telemetry_requires_view_and_both_announcements() {
        let h = "a".repeat(64);
        let yes = json!({"answer_hash":h,"extensions":["media.telemetry"]});
        let old = json!({"answer_hash":h});
        let view = ["view".to_owned()];
        assert_eq!(
            negotiate(&h, &view, &yes, &yes).unwrap(),
            ["media.telemetry"]
        );
        assert!(negotiate(&h, &view, &yes, &old).unwrap().is_empty());
        assert!(negotiate(&h, &view, &old, &yes).unwrap().is_empty());
        assert!(negotiate(&h, &[], &yes, &yes).unwrap().is_empty());
    }
    #[test]
    fn both_ready_frames_and_independent_signed_scopes_are_required() {
        let h = "a".repeat(64);
        for (extension, scope) in [("rd.term.v1", "terminal"), ("rd.seamless.v1", "seamless")] {
            let scopes = vec!["view".into(), scope.into()];
            let yes = json!({"answer_hash":h,"extensions":[extension]});
            let missing = json!({"answer_hash":h,"extensions":["view"]});
            let legacy = json!({"answer_hash":h});
            assert_eq!(negotiate(&h, &scopes, &yes, &yes).unwrap(), [extension]);
            assert!(negotiate(&h, &["view".into(), "input".into()], &yes, &yes)
                .unwrap()
                .is_empty());
            for no in [&missing, &legacy] {
                assert!(negotiate(&h, &scopes, &yes, no).unwrap().is_empty());
                assert!(negotiate(&h, &scopes, no, &yes).unwrap().is_empty());
            }
            let stale = json!({"answer_hash":"b".repeat(64),"extensions":[extension]});
            assert!(negotiate(&h, &scopes, &yes, &stale).is_err());
            assert!(negotiate(&h, &scopes, &stale, &yes).is_err());
        }
    }
}
