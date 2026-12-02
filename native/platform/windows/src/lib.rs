pub mod peripherals;
pub mod transaction;
pub mod transport;
use anyhow::{ensure, Context, Result};
use std::io::Cursor;
use xmltree::{Element, XMLNode};

/// Modes offered by the virtual display UI. Each request still needs the
/// driver and Windows to apply and report its actual timing.
pub fn vdd_modes() -> Vec<serde_json::Value> {
    let mut modes = Vec::new();
    for (width, height) in [
        (1280, 720),
        (1920, 1080),
        (1920, 1200),
        (2560, 1440),
        (2560, 1600),
        (2880, 1800),
        (2560, 1080),
        (3440, 1440),
        (3840, 1600),
        (3840, 2160),
        (3840, 2400),
        (5120, 1440),
    ] {
        for fps in [30, 60, 90, 120, 144, 240] {
            if fps != 240 || matches!((width, height), (1920, 1080) | (2560, 1440)) {
                modes.push(serde_json::json!({"width":width,"height":height,"fps":fps}));
            }
        }
    }
    modes
}

pub struct Config {
    root: Element,
    pub count: u32,
}
impl Config {
    pub fn parse(bytes: &[u8]) -> Result<Self> {
        let root = Element::parse(Cursor::new(bytes))?;
        ensure!(root.name == "vdd_settings", "unexpected VDD config");
        let count = root
            .get_child("monitors")
            .and_then(|m| m.get_child("count"))
            .and_then(Element::get_text)
            .context("VDD monitor count missing")?
            .trim()
            .parse()?;
        Ok(Self { root, count })
    }
    pub fn change(&mut self, add: bool, mode: (u32, u32, u32)) -> Result<Vec<u8>> {
        let (w, h, f) = mode;
        ensure!(
            (640..=7680).contains(&w) && (480..=4320).contains(&h) && (24..=240).contains(&f),
            "unsupported virtual monitor mode"
        );
        let n = if add {
            self.count.checked_add(1)
        } else {
            self.count.checked_sub(1)
        }
        .filter(|&n| n <= 16)
        .context("virtual monitor limit")?;
        if add {
            let modes = self
                .root
                .get_mut_child("resolutions")
                .context("missing VDD resolutions")?;
            let fields = [
                ("width", w.to_string()),
                ("height", h.to_string()),
                ("refresh_rate", f.to_string()),
            ];
            if !modes
                .children
                .iter()
                .filter_map(XMLNode::as_element)
                .any(|r| {
                    fields.iter().all(|(k, v)| {
                        r.name == "resolution"
                            && r.get_child(*k)
                                .and_then(Element::get_text)
                                .is_some_and(|text| text.trim() == v)
                    })
                })
            {
                let mut r = Element::new("resolution");
                for (k, v) in fields {
                    let mut e = Element::new(k);
                    e.children.push(XMLNode::Text(v));
                    r.children.push(XMLNode::Element(e));
                }
                modes.children.push(XMLNode::Element(r));
            }
        }
        self.root
            .get_mut_child("monitors")
            .unwrap()
            .get_mut_child("count")
            .unwrap()
            .children = vec![XMLNode::Text(n.to_string())];
        self.count = n;
        let mut out = Vec::new();
        self.root.write(&mut out)?;
        Ok(out)
    }
}
/// Separate guardian owns this snapshot before the parent applies a temporary topology.
pub trait DisplaySystem {
    type Snapshot;
    fn snapshot(&mut self) -> Result<Self::Snapshot>;
    fn restore(&mut self, s: &Self::Snapshot) -> Result<()>;
}
pub struct RestoreGuard<S: DisplaySystem> {
    system: S,
    original: Option<S::Snapshot>,
}
impl<S: DisplaySystem> RestoreGuard<S> {
    pub fn arm(mut system: S) -> Result<Self> {
        let original = Some(system.snapshot()?);
        Ok(Self { system, original })
    }
    /// The caller successfully restored the new hardware through the OS database.
    pub fn recovered(&mut self) {
        self.original = None;
    }
    pub fn restore(&mut self) -> Result<()> {
        if let Some(s) = self.original.as_ref() {
            self.system.restore(s)?;
            self.original = None
        }
        Ok(())
    }
}
impl<S: DisplaySystem> Drop for RestoreGuard<S> {
    fn drop(&mut self) {
        let _ = self.restore();
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::{cell::Cell, rc::Rc};
    struct Screen(Rc<Cell<i32>>);
    impl DisplaySystem for Screen {
        type Snapshot = i32;
        fn snapshot(&mut self) -> Result<i32> {
            Ok(self.0.get())
        }
        fn restore(&mut self, n: &i32) -> Result<()> {
            self.0.set(*n);
            Ok(())
        }
    }
    #[test]
    fn parent_eof_restores_saved_topology() {
        let x = Rc::new(Cell::new(3));
        {
            let _g = RestoreGuard::arm(Screen(x.clone())).unwrap();
            x.set(1)
        }
        assert_eq!(x.get(), 3)
    }
    #[test]
    fn restored_guard_does_not_overwrite_later_changes() {
        let x = Rc::new(Cell::new(3));
        let mut g = RestoreGuard::arm(Screen(x.clone())).unwrap();
        x.set(1);
        g.restore().unwrap();
        x.set(2);
        drop(g);
        assert_eq!(x.get(), 2)
    }
    #[test]
    fn failed_restore_keeps_snapshot_until_retry_or_database_recovery() {
        struct Failing(Rc<Cell<u32>>);
        impl DisplaySystem for Failing {
            type Snapshot = u32;
            fn snapshot(&mut self) -> Result<u32> {
                Ok(17)
            }
            fn restore(&mut self, original: &u32) -> Result<()> {
                let calls = self.0.get();
                self.0.set(calls + 1);
                assert_eq!(*original, 17);
                ensure!(calls > 0, "transient topology");
                Ok(())
            }
        }
        let calls = Rc::new(Cell::new(0));
        let mut g = RestoreGuard::arm(Failing(calls.clone())).unwrap();
        assert!(g.restore().is_err());
        g.restore().unwrap();
        drop(g);
        assert_eq!(calls.get(), 2);
        calls.set(0);
        let mut g = RestoreGuard::arm(Failing(calls.clone())).unwrap();
        assert!(g.restore().is_err());
        g.recovered();
        drop(g);
        assert_eq!(calls.get(), 1);
    }
    #[test]
    fn all_advertised_timings_round_trip_without_duplicate_modes() {
        let xml =
            b"<vdd_settings><monitors><count>1</count></monitors><resolutions/></vdd_settings>";
        let presets = vdd_modes();
        for preset in &presets {
            let value = |key: &str| preset[key].as_u64().unwrap() as u32;
            let mode = (value("width"), value("height"), value("fps"));
            let mut cfg = Config::parse(xml).unwrap();
            let once = cfg.change(true, mode).unwrap();
            let twice = Config::parse(&once).unwrap().change(true, mode).unwrap();
            let doc = Config::parse(&twice).unwrap();
            assert_eq!(doc.count, 3);
            assert_eq!(doc.root.get_child("resolutions").unwrap().children.len(), 1);
        }
        for mode in [
            (3840, 2160, 144),
            (2560, 1440, 240),
            (1920, 1080, 240),
            (2560, 1600, 120),
            (2880, 1800, 144),
            (3440, 1440, 90),
        ] {
            assert!(
                presets.contains(&serde_json::json!({"width":mode.0,"height":mode.1,"fps":mode.2}))
            );
        }
        let mut cfg = Config::parse(xml).unwrap();
        assert!(cfg.change(true, (3000, 2000, 110)).is_ok());
    }
    #[test]
    fn vdd_changes_preserve_other_driver_settings() {
        let xml=b"<vdd_settings><gpu>example</gpu><monitors><count>0</count></monitors><resolutions/></vdd_settings>";
        let mut c = Config::parse(xml).unwrap();
        assert!(c.change(false, (1920, 1080, 60)).is_err());
        let bytes = c.change(true, (3840, 2160, 120)).unwrap();
        let mut d = Config::parse(&bytes).unwrap();
        assert_eq!(d.count, 1);
        assert_eq!(
            d.root.get_child("gpu").unwrap().get_text().unwrap(),
            "example"
        );
        assert!(d.change(true, (0, 0, 0)).is_err());
        d.change(false, (1920, 1080, 60)).unwrap();
        assert_eq!(d.count, 0);
    }
}
