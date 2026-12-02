//! On-demand checks of the signed-in deployment's published endpoints.
use anyhow::{ensure, Context, Result};
use rd_session::ControlClient;
use serde_json::{json, Value};
use std::time::{Duration, Instant};
use tokio::{
    net::{lookup_host, UdpSocket},
    time::timeout,
};

fn mapped_response(request: &[u8; 20], response: &[u8]) -> bool {
    let Some((header, mut attributes)) = response.split_at_checked(20) else {
        return false;
    };
    if header[..2] != [1, 1]
        || header[4..] != request[4..]
        || usize::from(u16::from_be_bytes([header[2], header[3]])) != attributes.len()
    {
        return false;
    }
    let mut mapped = false;
    while !attributes.is_empty() {
        let Some((tlv, body)) = attributes.split_at_checked(4) else {
            return false;
        };
        let kind = u16::from_be_bytes([tlv[0], tlv[1]]);
        let len = usize::from(u16::from_be_bytes([tlv[2], tlv[3]]));
        let Some((padded, rest)) = body.split_at_checked(len.next_multiple_of(4)) else {
            return false;
        };
        if matches!(kind, 0x0001 | 0x0020) {
            let value = &padded[..len];
            // The reserved first octet is ignored. Address family determines
            // whether the network-order address occupies four or sixteen bytes.
            if !matches!((value.get(1), len), (Some(1), 8) | (Some(2), 20)) {
                return false;
            }
            let xor = kind == 0x0020;
            let port = u16::from_be_bytes([value[2], value[3]]) ^ if xor { 0x2112 } else { 0 };
            // XOR-MAPPED-ADDRESS masks IPv4 with the cookie and IPv6 with the
            // cookie plus the transaction ID. Reject unspecified mapped endpoints.
            if port == 0
                || value[4..]
                    .iter()
                    .enumerate()
                    .all(|(i, &b)| b == if xor { request[4 + i] } else { 0 })
            {
                return false;
            }
            mapped = true;
        }
        attributes = rest;
    }
    mapped
}

async fn binding(url: &str) -> Result<u128> {
    let endpoint = url
        .strip_prefix("stun:")
        .context("UDP STUN required")?
        .trim_start_matches("//");
    let parsed = reqwest::Url::parse(&format!("udp://{endpoint}"))?;
    ensure!(
        parsed.username().is_empty()
            && parsed.password().is_none()
            && parsed.path().trim_matches('/').is_empty(),
        "invalid STUN endpoint"
    );
    let host = parsed
        .host_str()
        .context("missing host")?
        .trim_matches(['[', ']']);
    let addr = lookup_host((host, parsed.port().unwrap_or(3478)))
        .await?
        .next()
        .context("no address")?;
    let sock = UdpSocket::bind(if addr.is_ipv4() {
        "0.0.0.0:0"
    } else {
        "[::]:0"
    })
    .await?;
    sock.connect(addr).await?;
    let mut msg = [0u8; 20];
    msg[1] = 1;
    msg[4..8].copy_from_slice(&0x2112a442u32.to_be_bytes());
    msg[8..].copy_from_slice(&uuid::Uuid::new_v4().as_bytes()[..12]);
    let start = Instant::now();
    sock.send(&msg).await?;
    let mut buf = vec![0u8; u16::MAX as usize];
    loop {
        let n = sock.recv(&mut buf).await?;
        if mapped_response(&msg, &buf[..n]) {
            return Ok(start.elapsed().as_millis());
        }
    }
}

pub async fn probe(control: &ControlClient, fallback: Option<&str>) -> Result<Value> {
    let start = Instant::now();
    let instance = timeout(Duration::from_secs(3), control.instance()).await;
    let elapsed = start.elapsed().as_millis();
    let (http_ok, instance) = match instance {
        Ok(Ok(v)) => (true, v),
        _ => (false, Value::Null),
    };
    let mut urls: Vec<_> = instance["stun_urls"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .take(3)
        .collect();
    if urls.is_empty() {
        urls.extend(fallback);
    }
    let mut stun = Vec::new();
    for url in urls {
        let value = timeout(Duration::from_millis(1200), binding(url))
            .await
            .ok()
            .and_then(Result::ok);
        stun.push(json!({"url":url,"ok":value.is_some(),"rtt_ms":value}));
    }
    let usage = timeout(Duration::from_secs(2), control.metrics())
        .await
        .ok()
        .and_then(Result::ok);
    Ok(
        json!({"control_ok":http_ok,"control_ms":elapsed,"stun":stun,"regions":instance["relay_regions"],"account":usage}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn reply(request: &[u8; 20], attrs: &[u8]) -> Vec<u8> {
        let mut data = request.to_vec();
        data[0..2].copy_from_slice(&[1, 1]);
        data[2..4].copy_from_slice(&(attrs.len() as u16).to_be_bytes());
        data.extend_from_slice(attrs);
        data
    }

    #[test]
    fn checks_mapped_address_family_length_and_trailing_attributes() {
        let mut request = [0u8; 20];
        request[4..8].copy_from_slice(&0x2112a442u32.to_be_bytes());
        let ipv4 = [0, 1, 0, 8, 0, 1, 0x30, 0x39, 127, 0, 0, 1];
        let mut ipv6 = vec![0, 0x20, 0, 20, 0, 2, 0x11, 0x2b];
        ipv6.extend_from_slice(&request[4..]);
        *ipv6.last_mut().unwrap() ^= 1; // ::1 XOR cookie + transaction ID
        assert!(mapped_response(&request, &reply(&request, &ipv4)));
        assert!(mapped_response(&request, &reply(&request, &ipv6)));
        let mut bad = ipv4;
        bad[5] = 2;
        assert!(!mapped_response(&request, &reply(&request, &bad)));
        bad[5] = 3;
        assert!(!mapped_response(&request, &reply(&request, &bad)));
        let mut attrs = vec![0x80, 0x22, 0, 1, b'x', 0, 0, 0];
        attrs.extend_from_slice(&ipv4);
        assert!(mapped_response(&request, &reply(&request, &attrs)));
        attrs.extend_from_slice(&[0x80, 0x22, 0, 1, b'x']);
        assert!(!mapped_response(&request, &reply(&request, &attrs)));
    }

    #[tokio::test]
    async fn ignores_fake_udp_replies_then_accepts_matching_binding() {
        let server = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let url = format!("stun:{}", server.local_addr().unwrap());
        let mut probe = tokio::spawn(async move { binding(&url).await });
        let mut request = [0; 20];
        let (n, client) = timeout(Duration::from_secs(1), server.recv_from(&mut request))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(n, request.len());
        let mut address = vec![0, 0x20, 0, 8, 0, 1];
        address.extend_from_slice(&(client.port() ^ 0x2112).to_be_bytes());
        address.extend_from_slice(&(0x7f000001u32 ^ 0x2112a442).to_be_bytes());
        let valid = reply(&request, &address);
        let mut foreign = valid.clone();
        foreign[8] ^= 1;
        let malformed = reply(&request, &[0, 0x20, 0, 8, 0, 1, 0, 1]);
        let unknown = reply(&request, &[0x80, 0x22, 0, 4, 1, 2, 3, 4]);
        for fake in [foreign, reply(&request, &[]), malformed, unknown] {
            server.send_to(&fake, client).await.unwrap();
        }
        assert!(timeout(Duration::from_millis(60), &mut probe)
            .await
            .is_err());
        server.send_to(&valid, client).await.unwrap();
        timeout(Duration::from_secs(1), probe)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
    }
}
