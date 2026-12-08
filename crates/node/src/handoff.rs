//! Outstanding same-account desktop handoff offers. Transport authentication,
//! current policy, and screen readiness must be checked by the caller.
use std::collections::{BTreeMap, BTreeSet};
use std::time::{Duration, Instant};

const MAX_OFFERS: usize = 64;
const OFFER_TTL: Duration = Duration::from_secs(30);

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Binding {
    pub current: String,
    pub requester: String,
    pub key_version: u32,
    pub public_key: String,
    pub scopes: BTreeSet<String>,
}

#[derive(Default)]
pub(super) struct Offers(BTreeMap<String, (Binding, Instant)>);

impl Offers {
    pub fn issue(&mut self, nonce: String, binding: Binding, now: Instant) -> bool {
        self.0.retain(|_, (_, expires)| now < *expires);
        if self.0.len() >= MAX_OFFERS || self.0.contains_key(&nonce) {
            return false;
        }
        self.0.insert(nonce, (binding, now + OFFER_TTL));
        true
    }

    pub fn consume(&mut self, nonce: &str, binding: &Binding, now: Instant) -> bool {
        if !self
            .0
            .get(nonce)
            .is_some_and(|(expected, expires)| expected == binding && now < *expires)
        {
            return false;
        }
        self.0.remove(nonce);
        true
    }

    pub fn clear(&mut self) {
        self.0.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn binding() -> Binding {
        Binding {
            current: "old".into(),
            requester: "new".into(),
            key_version: 7,
            public_key: "original-key".into(),
            scopes: ["view".into(), "input".into()].into(),
        }
    }

    #[test]
    fn only_current_exact_claim_can_consume_once() {
        let start = Instant::now();
        let b = binding();
        let mut offers = Offers::default();
        assert!(offers.issue("a".into(), b.clone(), start));
        for mismatch in [
            Binding { current: "replacement".into(), ..b.clone() },
            Binding { requester: "different".into(), ..b.clone() },
            Binding { key_version: 8, ..b.clone() },
            Binding { public_key: "different-key".into(), ..b.clone() },
            Binding { scopes: ["view".into()].into(), ..b.clone() },
        ] {
            assert!(!offers.consume("a", &mismatch, start));
        }
        assert!(!offers.consume("unissued", &b, start));
        assert!(offers.consume("a", &b, start));
        assert!(!offers.consume("a", &b, start));
    }

    #[test]
    fn expiry_capacity_and_lifecycle_reset() {
        let start = Instant::now();
        let b = binding();
        let mut offers = Offers::default();
        for i in 0..MAX_OFFERS {
            assert!(offers.issue(i.to_string(), b.clone(), start));
        }
        assert!(!offers.issue("extra".into(), b.clone(), start));
        let expired = start + OFFER_TTL;
        assert!(!offers.consume("0", &b, expired));
        assert!(offers.issue("extra".into(), b.clone(), expired));
        offers.clear();
        assert!(!offers.consume("extra", &b, expired));
    }
}
