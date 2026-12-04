//! Each side chooses its own loopback endpoint in the local UI. A peer may
//! propose a rule name and direction but cannot provide a socket address.
use super::FeatureContext;
use crate::capability::{PortGrant, PortRole};
use anyhow::{bail, ensure, Context, Result};
use rd_tunnel::{Rule, Stats, Tunnel};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{collections::BTreeMap, net::SocketAddr, time::Duration};
use tokio::time::Instant;
use uuid::Uuid;

const LIMIT: usize = 32;
const APPROVAL_TIMEOUT: Duration = Duration::from_secs(120);

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Side {
    Listen,
    Target,
}
impl Side {
    fn policy(self) -> PortRole {
        match self {
            Self::Listen => PortRole::Listen,
            Self::Target => PortRole::Target,
        }
    }
    fn opposite(self) -> Self {
        match self {
            Self::Listen => Self::Target,
            Self::Target => Self::Listen,
        }
    }
    fn direction(self) -> &'static str {
        match self {
            Self::Listen => "local_to_remote",
            Self::Target => "remote_to_local",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Phase {
    AwaitingLocal,
    AwaitingPeer,
    Starting,
    Active,
    Stopped,
    Failed,
}
impl Phase {
    fn waiting(self) -> bool {
        matches!(
            self,
            Self::AwaitingLocal | Self::AwaitingPeer | Self::Starting
        )
    }
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum Action {
    Offer { name: String, creator_side: Side },
    Approved,
    Ready,
    Active,
    Stop,
    Remove,
    Failed,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Frame {
    // Hex avoids lossy JSON integer conversions in older UI runtimes.
    rule_id: String,
    attempt: Uuid,
    action: Action,
}

struct Entry {
    number: u64,
    name: String,
    side: Side,
    creator: bool,
    attempt: Uuid,
    phase: Phase,
    port: Option<u16>,
    handle: Option<Rule>,
    previous: Stats,
    since: Instant,
    error: Option<String>,
}
impl Entry {
    fn new(
        number: u64,
        name: String,
        side: Side,
        creator: bool,
        attempt: Uuid,
        port: Option<u16>,
    ) -> Self {
        Self {
            number,
            name,
            side,
            creator,
            attempt,
            port,
            phase: if creator {
                Phase::AwaitingPeer
            } else {
                Phase::AwaitingLocal
            },
            handle: None,
            previous: Stats::default(),
            since: Instant::now(),
            error: None,
        }
    }
    fn frame(&self, action: Action) -> Frame {
        Frame {
            rule_id: format!("{:016x}", self.number),
            attempt: self.attempt,
            action,
        }
    }
    fn offer(&self) -> Frame {
        self.frame(Action::Offer {
            name: self.name.clone(),
            creator_side: self.side,
        })
    }
    fn counters(&self) -> Stats {
        let curr = self.handle.as_ref().map(Rule::stats).unwrap_or_default();
        Stats {
            active: curr.active,
            connections: self.previous.connections + curr.connections,
            errors: self.previous.errors + curr.errors,
            uploaded: self.previous.uploaded + curr.uploaded,
            downloaded: self.previous.downloaded + curr.downloaded,
        }
    }
    fn status(&self) -> Value {
        let stats = self.counters();
        json!({"rule_id":format!("{:016x}",self.number),"name":self.name,"direction":self.side.direction(),"local_role":self.side,
            "created_here":self.creator,"state":self.phase,"local_port":self.port,"error":self.error,
            "active_connections":stats.active,"connections":stats.connections,"errors":stats.errors,
            "uploaded":stats.uploaded,"downloaded":stats.downloaded})
    }
    fn state(&mut self, phase: Phase) {
        self.phase = phase;
        self.since = Instant::now();
    }
    async fn stop(&mut self, phase: Phase) {
        if let Some(handle) = self.handle.take() {
            let stats = handle.stop_and_stats().await;
            self.previous.connections += stats.connections;
            self.previous.errors += stats.errors;
            self.previous.uploaded += stats.uploaded;
            self.previous.downloaded += stats.downloaded;
        }
        self.state(phase);
    }
    async fn open(&mut self, tunnel: &Tunnel) -> Result<()> {
        let addr: SocketAddr =
            ([127, 0, 0, 1], self.port.context("missing local approval")?).into();
        self.handle = Some(match self.side {
            Side::Listen => tunnel.listen(self.number, addr).await?,
            Side::Target => tunnel.allow_target(self.number, addr)?,
        });
        Ok(())
    }
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Available {
    name: String,
    direction: String,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Catalog {
    available_rules: Vec<Available>,
}

struct Book {
    available_rules: Vec<Available>,
    rules: BTreeMap<String, Entry>,
    host: bool,
}
impl Book {
    fn new(host: bool) -> Self {
        Self {
            available_rules: vec![],
            rules: BTreeMap::new(),
            host,
        }
    }
    fn list(&self) -> Value {
        json!({"available_rules":self.available_rules,"rules":self.rules.values().map(Entry::status).collect::<Vec<_>>()})
    }
    fn number(&self) -> u64 {
        loop {
            let n = (rand::random::<u64>() & !(1 << 63)) | (u64::from(self.host) << 63);
            if !self.rules.contains_key(&format!("{n:016x}")) {
                return n;
            }
        }
    }
    fn parse_number(s: &str) -> Result<u64> {
        ensure!(
            s.len() == 16
                && s.bytes()
                    .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c)),
            "INVALID_MESSAGE: rule ID"
        );
        Ok(u64::from_str_radix(s, 16)?)
    }
    fn valid_name(s: &str) -> bool {
        !s.trim().is_empty() && s.chars().count() <= 48 && !s.chars().any(char::is_control)
    }
    fn port(p: &Value) -> Result<u16> {
        p["local_port"]
            .as_u64()
            .and_then(|n| u16::try_from(n).ok())
            .filter(|n| *n != 0)
            .context("INVALID_MESSAGE: choose a local port from 1 to 65535")
    }
    async fn command(&mut self, tunnel: &Tunnel, method: &str, p: &Value) -> Result<Option<Frame>> {
        let accepted: &[&str] = match method {
            "ports.list" => &[],
            "ports.create" => &["name", "direction", "local_port"],
            "ports.approve" => &["rule_id", "local_port", "remember"],
            "ports.start" => &["rule_id", "local_port"],
            "ports.stop" | "ports.reject" | "ports.remove" => &["rule_id"],
            _ => bail!("INVALID_MESSAGE: unsupported ports method"),
        };
        ensure!(
            p.as_object()
                .is_some_and(|p| p.keys().all(|k| accepted.contains(&k.as_str()))),
            "INVALID_MESSAGE: unexpected port rule parameters"
        );
        if method == "ports.list" {
            return Ok(None);
        }
        if method == "ports.create" {
            ensure!(self.rules.len() < LIMIT, "CONFLICT: rule limit reached");
            let name = p["name"]
                .as_str()
                .context("INVALID_MESSAGE: missing rule name")?
                .trim();
            ensure!(Self::valid_name(name), "INVALID_MESSAGE: invalid rule name");
            let side = match p["direction"].as_str() {
                Some("local_to_remote") => Side::Listen,
                Some("remote_to_local") => Side::Target,
                _ => bail!("INVALID_MESSAGE: direction"),
            };
            let number = self.number();
            let entry = Entry::new(
                number,
                name.into(),
                side,
                true,
                Uuid::new_v4(),
                Some(Self::port(p)?),
            );
            let frame = entry.offer();
            self.rules.insert(frame.rule_id.clone(), entry);
            return Ok(Some(frame));
        }
        let id = p["rule_id"]
            .as_str()
            .context("INVALID_MESSAGE: missing rule ID")?;
        let e = self.rules.get_mut(id).context("NOT_FOUND: port rule")?;
        let action = match method {
            "ports.start" => {
                ensure!(
                    e.creator && matches!(e.phase, Phase::Stopped | Phase::Failed),
                    "CONFLICT: only the creator may restart a stopped rule"
                );
                if p.get("local_port").is_some() {
                    e.port = Some(Self::port(p)?);
                }
                e.attempt = Uuid::new_v4();
                e.state(Phase::AwaitingPeer);
                e.error = None;
                return Ok(Some(e.offer()));
            }
            "ports.approve" => {
                ensure!(
                    !e.creator && e.phase == Phase::AwaitingLocal,
                    "CONFLICT: no pending local approval"
                );
                e.port = Some(Self::port(p)?);
                if e.side == Side::Target {
                    e.open(tunnel).await?;
                }
                e.state(Phase::Starting);
                Action::Approved
            }
            "ports.stop" | "ports.reject" => {
                e.stop(Phase::Stopped).await;
                e.error = None;
                Action::Stop
            }
            "ports.remove" => {
                e.stop(Phase::Stopped).await;
                let frame = e.frame(Action::Remove);
                self.rules.remove(id);
                return Ok(Some(frame));
            }
            _ => bail!("INVALID_MESSAGE: unsupported ports method"),
        };
        Ok(Some(e.frame(action)))
    }
    async fn receive(&mut self, tunnel: &Tunnel, frame: Frame) -> Result<Option<Frame>> {
        let number = Self::parse_number(&frame.rule_id)?;
        if let Action::Offer { name, creator_side } = frame.action {
            ensure!(
                number >> 63 != u64::from(self.host) && Self::valid_name(&name),
                "INVALID_MESSAGE: invalid peer rule"
            );
            if let Some(e) = self.rules.get_mut(&frame.rule_id) {
                if e.attempt == frame.attempt {
                    return Ok(None);
                }
                ensure!(
                    !e.creator
                        && e.name == name
                        && e.side == creator_side.opposite()
                        && matches!(e.phase, Phase::Stopped | Phase::Failed),
                    "CONFLICT: invalid rule replacement"
                );
                e.attempt = frame.attempt;
                e.port = None;
                e.error = None;
                e.state(Phase::AwaitingLocal);
            } else {
                if self.rules.len() >= LIMIT {
                    return Ok(Some(Frame {
                        rule_id: frame.rule_id,
                        attempt: frame.attempt,
                        action: Action::Failed,
                    }));
                }
                self.rules.insert(
                    frame.rule_id,
                    Entry::new(
                        number,
                        name,
                        creator_side.opposite(),
                        false,
                        frame.attempt,
                        None,
                    ),
                );
            }
            return Ok(None);
        }
        let Some(e) = self.rules.get_mut(&frame.rule_id) else {
            return Ok(None);
        };
        if frame.attempt != e.attempt {
            return Ok(None);
        }
        match frame.action {
            Action::Stop => {
                e.stop(Phase::Stopped).await;
                Ok(None)
            }
            Action::Remove => {
                e.stop(Phase::Stopped).await;
                self.rules.remove(&frame.rule_id);
                Ok(None)
            }
            Action::Failed => {
                e.stop(Phase::Failed).await;
                e.error = Some("对方未能启用端口".into());
                Ok(None)
            }
            Action::Approved if e.creator && e.phase == Phase::AwaitingPeer => {
                if let Err(error) = e.open(tunnel).await {
                    e.stop(Phase::Failed).await;
                    e.error = Some(error.to_string());
                    return Ok(Some(e.frame(Action::Failed)));
                }
                e.state(Phase::Starting);
                Ok(Some(e.frame(Action::Ready)))
            }
            Action::Ready if !e.creator && e.phase == Phase::Starting => {
                if e.side == Side::Listen {
                    if let Err(error) = e.open(tunnel).await {
                        e.stop(Phase::Failed).await;
                        e.error = Some(error.to_string());
                        return Ok(Some(e.frame(Action::Failed)));
                    }
                }
                e.state(Phase::Active);
                Ok(Some(e.frame(Action::Active)))
            }
            Action::Active if e.creator && e.phase == Phase::Starting => {
                e.state(Phase::Active);
                Ok(None)
            }
            _ => Ok(None), // In-flight acknowledgements may arrive after local stop.
        }
    }
}
async fn send_catalog(ctx: &FeatureContext, rules: &[PortGrant]) -> Result<()> {
    let available_rules = rules
        .iter()
        .map(|r| Available {
            name: r.name.clone(),
            direction: match r.local_role {
                PortRole::Target => Side::Listen,
                PortRole::Listen => Side::Target,
            }
            .direction()
            .to_owned(),
        })
        .collect();
    ctx.pc
        .send_text(
            ctx.label,
            &serde_json::to_string(&Catalog { available_rules })?,
        )
        .await
}

pub(super) async fn run(mut ctx: FeatureContext) -> Result<()> {
    let stream = ctx.byte_stream("rd.ports.data.v1").await?;
    let tunnel = Tunnel::from_paired_datachannel(stream, ctx.host);
    let mut book = Book::new(ctx.host);
    let mut grants = vec![];
    if let Some(store) = &ctx.resources {
        grants = store.read()?.ports;
        send_catalog(&ctx, &grants).await?;
    }
    let mut timer = tokio::time::interval(Duration::from_secs(2));
    let changed = |book: &Book| {
        crate::event(
            "ports.changed",
            json!({"sid":ctx.sid,"generation":1,"rules":book.list()["rules"]}),
        )
    };
    let send = |frame: Frame| {
        let pc = ctx.pc.clone();
        let label = ctx.label;
        async move {
            pc.send_text(label, &serde_json::to_string(&frame)?).await?;
            Ok::<_, anyhow::Error>(())
        }
    };
    loop {
        if !ctx
            .grants
            .borrow_and_update()
            .iter()
            .any(|s| s == "view" || (ctx.account_capability && s == "ports"))
        {
            break;
        }
        tokio::select! {biased;
            changed=ctx.grants.changed()=>{if changed.is_err(){break;}}
            _=tunnel.disconnected()=>break,
            req=ctx.commands.recv()=>{
                let Some(req)=req else{break};
                if req.method=="ports.approve" && req.params["remember"]==true && ctx.resources.is_none() {
                    let _ = req.reply.send(Err(anyhow::anyhow!("FORBIDDEN: persistent grants require a local dedicated session")));
                    continue;
                }
                let result=match book.command(&tunnel,&req.method,&req.params).await {
                    Ok(Some(frame))=>{
                        if req.method=="ports.approve" && req.params["remember"]==true {
                            let e=&book.rules[&frame.rule_id];
                            let grant=PortGrant{name:e.name.clone(),local_role:e.side.policy(),local_port:e.port.context("missing local port")?};
                            let store=ctx.resources.as_ref().context("missing local policy")?;
                            grants=store.edit(|p| {p.ports.retain(|g|g.name!=grant.name||g.local_role!=grant.local_role); p.ports.push(grant);Ok(())})?.ports;
                            send_catalog(&ctx,&grants).await?;
                        }
                        send(frame).await?;changed(&book);Ok(book.list())
                    }
                    Ok(None)=>Ok(book.list()),
                    Err(e)=>Err(e),
                };
                let _=req.reply.send(result);
            }
            raw=ctx.pc.recv_text(ctx.label,Duration::from_secs(3600))=>{
                let raw=raw?;ensure!(raw.len()<=16384,"oversize port control");
                if !ctx.host && ctx.account_capability {
                    if let Ok(catalog)=serde_json::from_str::<Catalog>(&raw) {
                        ensure!(catalog.available_rules.len()<=LIMIT && catalog.available_rules.iter().all(|r|Book::valid_name(&r.name)&&matches!(r.direction.as_str(),"local_to_remote"|"remote_to_local")),"invalid port catalog");
                        book.available_rules=catalog.available_rules; changed(&book);continue;
                    }
                }
                ensure!(raw.len()<=2048,"oversize port control");
                let frame:Frame=serde_json::from_str(&raw)?;
                let offer=matches!(&frame.action,Action::Offer{..}).then(||frame.rule_id.clone());
                if let Some(reply)=book.receive(&tunnel,frame).await?{send(reply).await?;}
                if let Some(e)=offer.as_ref().and_then(|id|book.rules.get(id)).filter(|e|e.phase==Phase::AwaitingLocal) {
                    if let Some(g)=grants.iter().find(|g|g.name==e.name && g.local_role==e.side.policy()) {
                        let args=json!({"rule_id":offer,"local_port":g.local_port});
                        if let Some(reply)=book.command(&tunnel,"ports.approve",&args).await? {send(reply).await?;}
                    }
                }
                changed(&book);
            }
            _=timer.tick()=>{
                let mut pending=Vec::new();
                for rule in book.rules.values_mut(){
                    if rule.phase.waiting() && rule.since.elapsed()>=APPROVAL_TIMEOUT {
                        rule.stop(Phase::Failed).await;rule.error=Some("批准请求已超时".into());pending.push(rule.frame(Action::Failed));
                    }
                }
                if !pending.is_empty(){for frame in pending{send(frame).await?;}changed(&book);}
            }
        }
    }
    // Close local sockets first even if the peer no longer reads controls.
    // A local grant may disappear while the authenticated RTC session is still open.
    let mut stops = Vec::new();
    for rule in book.rules.values_mut() {
        rule.stop(Phase::Stopped).await;
        stops.push(rule.frame(Action::Stop));
    }
    let _ = tokio::time::timeout(Duration::from_millis(500), async {
        for frame in stops {
            send(frame).await?;
        }
        Ok::<_, anyhow::Error>(())
    })
    .await;
    tunnel.shutdown().await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::ErrorKind;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};
    use tokio::time::timeout;

    const PROTOCOL_TIMEOUT: Duration = Duration::from_secs(12);
    // Winsock may take over two seconds to report refusal for a closed loopback port.
    const REFUSAL_TIMEOUT: Duration = Duration::from_secs(30);

    async fn port() -> u16 {
        TcpListener::bind("127.0.0.1:0")
            .await
            .unwrap()
            .local_addr()
            .unwrap()
            .port()
    }
    struct Pair {
        a: Book,
        b: Book,
        left: Tunnel,
        right: Tunnel,
    }
    impl Pair {
        fn new() -> Self {
            let (l, r) = tokio::io::duplex(64 * 1024);
            Self {
                a: Book::new(false),
                b: Book::new(true),
                left: Tunnel::from_paired_datachannel(l, false),
                right: Tunnel::from_paired_datachannel(r, true),
            }
        }
        async fn send_from_a(&mut self, f: Frame) {
            let mut next = Some(f);
            let mut receiver_b = true;
            while let Some(frame) = next.take() {
                next = if receiver_b {
                    self.b.receive(&self.right, frame).await.unwrap()
                } else {
                    self.a.receive(&self.left, frame).await.unwrap()
                };
                receiver_b = !receiver_b;
            }
        }
        async fn send_from_b(&mut self, f: Frame) {
            let next = self.a.receive(&self.left, f).await.unwrap();
            if let Some(f) = next {
                self.send_from_a(f).await;
            }
        }
    }

    async fn assert_listener_released(addr: SocketAddr) {
        #[cfg(not(unix))]
        let connect = TcpStream::connect(addr);
        // A concurrently forked Unix child can retain the backlog until exec.
        #[cfg(unix)]
        let connect = async {
            let mut probe = TcpStream::connect(addr).await;
            while let Ok(mut stale) = probe {
                let read = timeout(Duration::from_secs(2), stale.read(&mut [0]))
                    .await
                    .expect("socket accepted after stop did not close")
                    .map_err(|error| error.kind());
                assert!(
                    matches!(
                        read,
                        Ok(0) | Err(ErrorKind::ConnectionReset | ErrorKind::ConnectionAborted)
                    ),
                    "expected EOF or reset after stop, got {read:?}"
                );
                tokio::task::yield_now().await;
                probe = TcpStream::connect(addr).await;
            }
            probe
        };
        let error = timeout(REFUSAL_TIMEOUT, connect)
            .await
            .expect("kernel did not report a connection result after stop")
            .expect_err("stopped listener accepted a connection");
        assert_eq!(
            error.kind(),
            ErrorKind::ConnectionRefused,
            "{addr}: {error}"
        );
        TcpListener::bind(addr)
            .await
            .expect("stopped rule still holds its listening port");
    }

    #[tokio::test]
    async fn both_directions_need_local_approval_and_forward_exact_tcp_bytes() {
        let mut pair = Pair::new();
        for direction in ["local_to_remote", "remote_to_local"] {
            let service = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let target = service.local_addr().unwrap().port();
            let listen = port().await;
            let addr = SocketAddr::from(([127, 0, 0, 1], listen));
            let (here, there) = if direction == "local_to_remote" {
                (listen, target)
            } else {
                (target, listen)
            };
            let (id, attempt) = timeout(PROTOCOL_TIMEOUT, async {
                let offer = pair
                    .a
                    .command(
                        &pair.left,
                        "ports.create",
                        &json!({"name":"本地测试","direction":direction,"local_port":here}),
                    )
                    .await
                    .unwrap()
                    .unwrap();
                let id = offer.rule_id.clone();
                let attempt = offer.attempt;
                pair.send_from_a(offer).await;
                (id, attempt)
            })
            .await
            .expect("creating the port offer timed out");
            let error = timeout(REFUSAL_TIMEOUT, TcpStream::connect(addr))
                .await
                .expect("kernel did not report a connection result before approval")
                .expect_err("unapproved listener accepted a connection");
            assert_eq!(
                error.kind(),
                ErrorKind::ConnectionRefused,
                "{addr}: {error}"
            );
            let payload: Vec<u8> = (0..24577).map(|i| (i % 251) as u8).collect();
            timeout(PROTOCOL_TIMEOUT, async {
                // A message from the peer cannot synthesize local approval.
                pair.send_from_a(Frame {
                    rule_id: id.clone(),
                    attempt,
                    action: Action::Ready,
                })
                .await;
                assert!(pair.b.rules[&id].handle.is_none());
                let approval = pair
                    .b
                    .command(
                        &pair.right,
                        "ports.approve",
                        &json!({"rule_id":id,"local_port":there}),
                    )
                    .await
                    .unwrap()
                    .unwrap();
                pair.send_from_b(approval).await;
                let expected: Vec<_> = payload.iter().rev().copied().collect();
                let task = tokio::spawn(async move {
                    let (mut s, _) = service.accept().await.unwrap();
                    let mut buf = vec![];
                    s.read_to_end(&mut buf).await.unwrap();
                    buf.reverse();
                    s.write_all(&buf).await.unwrap();
                    s.shutdown().await.unwrap();
                });
                let mut client = TcpStream::connect(addr).await.unwrap();
                client.write_all(&payload).await.unwrap();
                client.shutdown().await.unwrap();
                let mut result = vec![];
                client.read_to_end(&mut result).await.unwrap();
                assert_eq!(result, expected);
                task.await.unwrap();
            })
            .await
            .expect("approval or bidirectional TCP transfer timed out");
            timeout(PROTOCOL_TIMEOUT, async {
                let stop = pair
                    .b
                    .command(&pair.right, "ports.stop", &json!({"rule_id":id}))
                    .await
                    .unwrap()
                    .unwrap();
                pair.send_from_b(stop).await;
            })
            .await
            .expect("stopping the rule on both peers timed out");
            assert_listener_released(addr).await;
            for b in [&pair.a, &pair.b] {
                let e = &b.rules[&id];
                assert!(e.phase == Phase::Stopped && e.handle.is_none());
                assert_eq!(e.counters().uploaded, payload.len() as u64);
                assert_eq!(e.counters().downloaded, payload.len() as u64);
                assert_eq!(e.counters().active, 0);
            }
            timeout(PROTOCOL_TIMEOUT, async {
                let restart = pair
                    .a
                    .command(&pair.left, "ports.start", &json!({"rule_id":id}))
                    .await
                    .unwrap()
                    .unwrap();
                pair.send_from_a(restart).await;
                pair.send_from_b(Frame {
                    rule_id: id.clone(),
                    attempt,
                    action: Action::Approved,
                })
                .await;
                assert!(pair.a.rules[&id].handle.is_none());
                let remove = pair
                    .b
                    .command(&pair.right, "ports.remove", &json!({"rule_id":id}))
                    .await
                    .unwrap()
                    .unwrap();
                pair.send_from_b(remove).await;
                assert!(pair.a.rules.is_empty() && pair.b.rules.is_empty());
            })
            .await
            .expect("restarting or removing the port rule timed out");
        }
    }

    #[tokio::test]
    async fn occupied_listener_rejects_both_ends_and_releases_approved_target() {
        let mut pair = Pair::new();
        let occupied = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let offer=pair.a.command(&pair.left,"ports.create",&json!({"name":"occupied","direction":"local_to_remote","local_port":occupied.local_addr().unwrap().port()})).await.unwrap().unwrap();
        let id = offer.rule_id.clone();
        pair.send_from_a(offer).await;
        let approval = pair
            .b
            .command(
                &pair.right,
                "ports.approve",
                &json!({"rule_id":id,"local_port":8080}),
            )
            .await
            .unwrap()
            .unwrap();
        pair.send_from_b(approval).await;
        for b in [&pair.a, &pair.b] {
            let e = &b.rules[&id];
            assert!(e.phase == Phase::Failed && e.handle.is_none());
        }
        let bad = json!({"rule_id":id,"attempt":Uuid::new_v4(),"action":{"op":"offer","name":"x","creator_side":"listen","target":"192.0.2.1:1"}});
        assert!(serde_json::from_value::<Frame>(bad).is_err());
        assert!(pair
            .left
            .allow_target(5, "192.0.2.1:8080".parse().unwrap())
            .is_err());
        assert!(pair
            .left
            .listen(5, "0.0.0.0:0".parse().unwrap())
            .await
            .is_err());
    }
}
