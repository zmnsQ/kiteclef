//! Media measurements belong to one live session. Keep time in the clock domain
//! that measured it. ICE RTT and renderer presentation time are distinct.
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::time::{Duration, Instant};
use uuid::Uuid;

const FRESH: Duration = Duration::from_secs(3);

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
pub(super) struct VideoSample {
    pub(super) encode_ms: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) capture_delivery_ms: Option<f64>,
    pub(super) fps: Option<f64>,
    pub(super) width: Option<u32>,
    pub(super) height: Option<u32>,
}

impl VideoSample {
    pub(super) fn read(value: &Value) -> Option<Self> {
        let sample: Self = serde_json::from_value(value.clone()).ok()?;
        if [sample.encode_ms, sample.capture_delivery_ms, sample.fps]
            .into_iter()
            .flatten()
            .any(|n| !n.is_finite() || n < 0.)
        {
            return None;
        }
        match (sample.width, sample.height) {
            (None, None) | (Some(1..=16384), Some(1..=16384)) => Some(sample),
            _ => None,
        }
    }
}

#[derive(Default)]
pub(super) struct Telemetry {
    source: Option<(Instant, VideoSample)>,
    decoded: Option<(Instant, VideoSample, Option<f64>)>,
}

impl Telemetry {
    pub(super) fn source(&mut self, sample: VideoSample, now: Instant) {
        self.source = Some((now, sample));
    }
    pub(super) fn decoded(&mut self, value: &Value, now: Instant) {
        self.decoded =
            VideoSample::read(value).map(|sample| (now, sample, value["decode_ms"].as_f64()));
    }
    pub(super) fn clear_source(&mut self) {
        self.source = None;
    }
    pub(super) fn host_frame(&self, sid: Uuid, now: Instant, ts: i64) -> Value {
        json!({"v":1,"sid":sid,"ts":ts,"type":"media.telemetry","payload":self.source_at(now)})
    }
    fn source_at(&self, now: Instant) -> VideoSample {
        self.source
            .as_ref()
            .filter(|(at, _)| now.duration_since(*at) <= FRESH)
            .map(|(_, sample)| sample.clone())
            .unwrap_or_default()
    }
    pub(super) fn hud(&self, path: &Value, now: Instant) -> Value {
        let source = self.source_at(now);
        let decoded = self
            .decoded
            .as_ref()
            .filter(|(at, _, _)| now.duration_since(*at) <= FRESH);
        // Once a viewer has a local sample its rate is the displayed/decoded rate,
        // including a missing first-frame rate. Do not substitute the host rate.
        let video = if self.decoded.is_some() {
            decoded.map(|(_, s, _)| s)
        } else {
            Some(&source)
        };
        let mut hud = json!({"path":path["kind"],"network_ms":path["rtt_ms"],"encode_ms":source.encode_ms,
            "decode_ms":decoded.and_then(|(_,_,d)|*d),"fps":video.and_then(|s|s.fps),"width":video.and_then(|s|s.width),"height":video.and_then(|s|s.height)});
        if let Some(ms) = source.capture_delivery_ms {
            hud["capture_delivery_ms"] = json!(ms);
        }
        hud
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn host_and_viewer_measurements_expire_independently() {
        let start = Instant::now();
        let mut metrics = Telemetry::default();
        let path = json!({"kind":"p2p","rtt_ms":17.6});
        let empty = metrics.hud(&Value::Null, start);
        assert_eq!(empty.as_object().unwrap().len(), 7);
        assert!(empty.as_object().unwrap().values().all(Value::is_null));
        let source = json!({"fps":59.3,"width":1920,"height":1080,"encode_ms":3.1});
        metrics.source(VideoSample::read(&source).unwrap(), start);
        let sid = Uuid::new_v4();
        let wire = metrics.host_frame(sid, start, 123);
        assert_eq!(
            wire,
            json!({"v":1,"sid":sid,"type":"media.telemetry","ts":123,"payload":source})
        );
        let decoded = json!({"width":320,"height":180,"decode_ms":0.72});
        metrics.decoded(&decoded, start + Duration::from_secs(2));
        let hud = metrics.hud(&path, start + Duration::from_secs(2));
        assert_eq!(
            hud,
            json!({"path":"p2p","network_ms":17.6,"encode_ms":3.1,"decode_ms":0.72,"fps":null,"width":320,"height":180})
        );
        assert!(metrics.hud(&path, start + Duration::from_secs(4))["encode_ms"].is_null());
        assert!(metrics.hud(&path, start + Duration::from_secs(6))["width"].is_null());
        metrics.source(
            VideoSample::read(&source).unwrap(),
            start + Duration::from_secs(6),
        );
        assert!(metrics.hud(&path, start + Duration::from_secs(6))["fps"].is_null());
        assert!(VideoSample::read(&json!({"width":320})).is_none());
        assert!(VideoSample::read(&json!({"encode_ms":-1})).is_none());
    }
}
