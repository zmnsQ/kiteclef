use super::*;
use rd_session::{send_magic_packet, WolTarget};
use serde::Deserialize;
use std::{collections::BTreeMap, net::SocketAddr};
use time::{format_description::well_known::Rfc3339, OffsetDateTime};

#[derive(Deserialize)]
pub struct Target {
    mac: [u8; 6],
    destination: SocketAddr,
}
pub type Targets = BTreeMap<Uuid, Target>;

pub fn configured() -> Result<Targets> {
    let Some(path) = std::env::var_os("RD_WOL_MAP") else {
        return Ok(Targets::new());
    };
    let targets: Targets = serde_json::from_slice(&std::fs::read(path)?)?;
    ensure!(targets.len() <= 64, "too many local wake targets");
    Ok(targets)
}

pub async fn dispatch(targets: &Targets, device: Uuid, frame: &Value) -> Result<Value> {
    let p = &frame["payload"];
    let target = targets.get(&id(p, "target_device_id")?);
    let expiry = OffsetDateTime::parse(val(p, "expires_at")?, &Rfc3339)?;
    let outcome = if expiry <= OffsetDateTime::now_utc() {
        Err("EXPIRED")
    } else if let Some(target) = target {
        send_magic_packet(&WolTarget::new(target.mac, target.destination))
            .await
            .map_err(|_| "UNAVAILABLE")
    } else {
        Err("FORBIDDEN")
    };
    let mut payload = json!({"wake_id":id(p,"wake_id")?,"state":"sent"});
    if let Err(code) = outcome {
        payload["state"] = json!("failed");
        payload["error_code"] = json!(code);
    }
    Ok(
        json!({"v":1,"id":Uuid::new_v4(),"type":"wol.result","from":device,"to":"server","payload":payload}),
    )
}
