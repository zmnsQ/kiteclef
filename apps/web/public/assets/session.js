import {
  canonical,
  frameHash,
  hashBytes,
  id,
  pin,
  sign,
  verify,
} from "./identity.js";
import { readStats } from "./stats.js";

const formats = [
  [1920, 1080],
  [2560, 1440],
  [3840, 2160],
  [320, 180],
  [1280, 720],
].flatMap(([width, height]) =>
  (width === 1280 ? [60, 30, 8] : [60, 30]).map((fps) => ({
    width,
    height,
    fps,
    codec: "h264",
    chroma: "420",
    depth: 8,
    hdr: false,
  })),
);
const uuid =
  /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const insist = (ok, message) => {
  if (!ok) throw Error(message);
};
export function fingerprint(sdp) {
  const lines = sdp.trim().split(/\r?\n/);
  const bundle =
    lines
      .find((l) => l.startsWith("a=group:BUNDLE "))
      ?.slice(15)
      .split(" ") ?? [];
  const sections = sdp.trim().split(/\r?\n(?=m=)/),
    header = sections.shift();
  const fpLines = (s) =>
    [...s.matchAll(/^a=fingerprint:(.+)\r?$/gm)].map((m) => m[1].trim());
  const all = fpLines(sdp);
  insist(
    all.length &&
      all.every(
        (fp) =>
          /^sha-256 ([a-f0-9]{2}:){31}[a-f0-9]{2}$/i.test(fp) &&
          fp.toLowerCase() === all[0].toLowerCase(),
      ),
    "媒体证书指纹无效",
  );
  const active = sections.filter((s) => s.split(" ")[1] !== "0");
  const mids = new Set();
  for (const s of active) {
    const mid = s.match(/^a=mid:(\S+)/m)?.[1];
    insist(
      bundle.includes(mid) &&
        !mids.has(mid) &&
        (fpLines(s).length || fpLines(header).length) &&
        /^(?:UDP\/TLS\/RTP\/SAVPF|TCP\/TLS\/RTP\/SAVPF|UDP\/DTLS\/SCTP|TCP\/DTLS\/SCTP|DTLS\/SCTP)$/.test(
          s.split(" ")[2],
        ),
      "媒体传输绑定无效",
    );
    mids.add(mid);
  }
  insist(mids.size, "媒体会话为空");
  return all[0].slice(8).replaceAll(":", "").toLowerCase();
}
const ice = (sdp) => ({
  mid: sdp.match(/^a=group:BUNDLE (\S+)/m)?.[1],
  ufrag: sdp.match(/^a=ice-ufrag:(\S+)/m)?.[1],
});
export class Session {
  constructor(api, signals, device, video, events) {
    Object.assign(this, {
      api,
      signals,
      device,
      video,
      events,
      sid: id(),
      epoch: 0,
      motionX: 0,
      motionY: 0,
      seen: new Set(),
      localIce: [],
      remoteIce: [],
      channels: new Map(),
      tx: new Map(),
      rx: 0,
      inbound: Promise.resolve(),
      outbound: Promise.resolve(),
      queued: 0,
      stream: new MediaStream(),
    });
  }
  async start(grant) {
    const i = this.api.identity;
    insist(this.device.device_id !== i.id, "请选择其他设备");
    insist(
      grant || this.device.account_id === this.api.tokens.account_id,
      "跨账号连接需要协助码",
    );
    await pin(this.api.tokens.account_id, this.device);
    if (this.ended) return;
    this.scopes = ["view", "audio", "input"].filter(
      (s) => !grant || grant.scopes.includes(s),
    );
    if (grant)
      insist(
        grant.viewer_device_id === i.id &&
          grant.host_device_id === this.device.device_id &&
          Date.parse(grant.expires_at) > Date.now(),
        "协助授权无效",
      );
    insist(this.scopes.includes("view"), "未获画面权限");
    this.deadline = setTimeout(() => this.end("等待对端超时"), 65000);
    const expires_at = new Date(Date.now() + 55000)
      .toISOString()
      .replace(/\.\d{3}Z$/, "Z");
    this.expires = Date.parse(expires_at);
    await this.send(
      "session.invite",
      {
        mode: "builtin.rtc",
        formats,
        scopes: this.scopes,
        expires_at,
        ...(grant ? { grant_id: grant.grant_id } : {}),
      },
      async (f) => {
        this.inviteHash = await frameHash(f);
      },
    );
  }
  send(type, payload, before) {
    const run = this.outbound.then(async () => {
      if (this.ended && type !== "session.close") return;
      const identity = this.api.identity;
      const f = {
        v: 1,
        id: id(),
        from: identity.id,
        to: this.device.device_id,
        type,
        sid: this.sid,
        generation: 1,
        key_version: identity.version,
        payload,
      };
      f.sig = await sign(identity, "signal", f);
      await before?.(f);
      await this.signals.request(f);
    });
    this.outbound = run.catch(() => {});
    return run;
  }
  receive(f) {
    if (
      this.ended ||
      f.sid !== this.sid ||
      f.from !== this.device.device_id ||
      f.to !== this.api.identity.id ||
      f.generation !== 1
    )
      return;
    if (++this.queued > 128) return this.end("信令队列超出限制");
    this.inbound = this.inbound
      .then(() => this.handle(f))
      .catch((e) => this.end(e.message))
      .finally(() => this.queued--);
  }
  async handle(f) {
    if (this.ended || this.seen.has(f.id)) return;
    const { sig, ...unsigned } = f;
    insist(
      f.v === 1 &&
        uuid.test(f.id) &&
        f.key_version === this.device.key_version &&
        (await verify(this.device.public_key, "signal", unsigned, sig)),
      "对端签名无效",
    );
    if (this.ended) return;
    insist(
      Date.now() < this.expires && this.seen.size < 1024,
      "会话信令已过期",
    );
    this.seen.add(f.id);
    const p = f.payload;
    if (f.type === "session.close") return this.end("对方已断开", false);
    if (f.type === "session.reject" || f.type === "session.accept") {
      insist(
        !this.acceptHash && p.invite_hash === this.inviteHash,
        "邀请摘要不匹配",
      );
      if (f.type === "session.reject") return this.end("对方已拒绝邀请", false);
      const expires = Date.parse(p.expires_at);
      insist(
        expires > Date.now() &&
          expires <= Date.now() + 3600000 &&
          p.mode === "builtin.rtc" &&
          Array.isArray(p.granted) &&
          p.granted.includes("view") &&
          p.granted.every((s) => this.scopes.includes(s)),
        "对端授权无效",
      );
      this.expires = expires;
      this.expiryTimer = setTimeout(
        () => this.end("授权已到期"),
        expires - Date.now(),
      );
      this.grants = p.granted;
      this.canInput = this.grants.includes("input");
      this.acceptHash = await frameHash(f);
      this.events.stage("正在建立加密连接");
      return this.offer();
    }
    insist(this.acceptHash, "未收到对端授权");
    if (f.type === "rtc.answer") {
      insist(
        this.offerHash &&
          !this.answerHash &&
          p.offer_hash === this.offerHash &&
          fingerprint(p.sdp) === p.fingerprint_sha256,
        "应答或媒体证书无效",
      );
      this.remoteFP = p.fingerprint_sha256;
      this.remoteTransport = ice(p.sdp);
      this.answerHash = await frameHash(f);
      await this.pc.setRemoteDescription({ type: "answer", sdp: p.sdp });
      for (const candidate of this.remoteIce.splice(0))
        await this.add(candidate);
      return this.secure();
    }
    if (f.type === "ice.candidate" || f.type === "ice.end") {
      if (!this.pc?.remoteDescription) {
        insist(this.remoteIce.length < 128, "ICE 候选过多");
        this.remoteIce.push(p);
      } else await this.add(p);
    }
  }
  async add(p) {
    insist(
      p.mid === this.remoteTransport.mid &&
        p.ufrag === this.remoteTransport.ufrag,
      "ICE 凭据不匹配",
    );
    await this.pc.addIceCandidate(
      p.candidate
        ? { sdpMid: p.mid, usernameFragment: p.ufrag, candidate: p.candidate }
        : null,
    );
  }
  async offer() {
    const [instance, relay] = await Promise.all([
      this.api.call("instance", undefined, { auth: false }),
      this.signals
        .server(
          "relay.request",
          { reason: "refresh" },
          { sid: this.sid, generation: 1 },
          "relay.ticket",
        )
        .catch(() => null),
    ]);
    if (this.ended) return;
    const iceServers = [];
    if (instance.stun_urls?.length)
      iceServers.push({ urls: instance.stun_urls });
    const t = relay?.payload;
    if (t && Date.parse(t.expires_at) > Date.now())
      iceServers.push({
        urls: t.urls,
        username: t.username,
        credential: t.credential,
      });
    const pc = (this.pc = new RTCPeerConnection({
      iceServers,
      bundlePolicy: "max-bundle",
    }));
    pc.onconnectionstatechange = () => {
      if (pc.connectionState === "failed") this.end("媒体连接失败");
    };
    pc.ontrack = (e) => {
      if (
        e.track.kind === "video" ||
        (e.track.kind === "audio" && this.grants.includes("audio"))
      )
        this.stream.addTrack(e.track);
    };
    const vt = pc.addTransceiver("video", { direction: "recvonly" });
    const codecs = globalThis.RTCRtpReceiver?.getCapabilities?.(
      "video",
    )?.codecs?.filter((c) => c.mimeType.toLowerCase() === "video/h264");
    if (codecs?.length) vt.setCodecPreferences?.(codecs);
    if (this.grants.includes("audio"))
      pc.addTransceiver("audio", { direction: "recvonly" });
    for (const label of ["rd.ctrl.v1", "rd.motion.v1", "rd.file.v1"]) {
      const ch = pc.createDataChannel(
        label,
        label === "rd.motion.v1" ? { ordered: false, maxRetransmits: 0 } : {},
      );
      this.channels.set(label, ch);
      ch.onopen = () => this.secure().catch((e) => this.end(e.message));
      ch.onclose = () => this.end("媒体通道已断开");
      if (label === "rd.ctrl.v1")
        ch.onmessage = (e) => {
          try {
            this.data(e.data);
          } catch (err) {
            this.end(err.message);
          }
        };
    }
    pc.onicecandidate = (e) => {
      if (!this.offerSent) {
        this.localIce.push(e.candidate);
        return;
      }
      this.sendCandidate(e.candidate);
    };
    const offer = await pc.createOffer();
    await pc.setLocalDescription(offer);
    if (this.ended) return;
    const sdp = pc.localDescription.sdp;
    this.localTransport = ice(sdp);
    await this.send(
      "rtc.offer",
      {
        accept_hash: this.acceptHash,
        sdp,
        fingerprint_sha256: fingerprint(sdp),
      },
      async (f) => {
        this.offerHash = await frameHash(f);
      },
    );
    this.offerSent = true;
    for (const c of this.localIce.splice(0)) this.sendCandidate(c);
  }
  sendCandidate(c) {
    if (c && (!c.candidate || c.sdpMid !== this.localTransport.mid)) return;
    this.send(c ? "ice.candidate" : "ice.end", {
      ...this.localTransport,
      ...(c ? { candidate: c.candidate } : {}),
    }).catch((e) => this.end(e.message));
  }
  async secure() {
    if (
      this.ended ||
      this.verifying ||
      !this.answerHash ||
      this.channels.size !== 3 ||
      [...this.channels.values()].some((c) => c.readyState !== "open")
    )
      return;
    this.verifying = true;
    const dtls =
      this.pc.sctp?.transport ??
      this.pc.getTransceivers()[0]?.receiver.transport;
    let der = dtls?.getRemoteCertificates?.()[0];
    if (!der) {
      const report = await this.pc.getStats();
      const transport = [...report.values()].find(
        (s) => s.type === "transport" && s.remoteCertificateId,
      );
      const b64 = report.get(transport?.remoteCertificateId)?.base64Certificate;
      if (b64) der = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
    }
    insist(
      der && (await hashBytes(der)) === this.remoteFP,
      "未能验证实际媒体证书",
    );
    if (this.ended) return;
    this.secured = true;
    this.wire("session.ready", {
      answer_hash: this.answerHash,
      profile_requests: false,
      live_permissions: true,
      extensions: ["media.telemetry"],
    });
    if (this.earlyReady) this.acceptReady(this.earlyReady);
  }
  acceptReady(p) {
    insist(
      !this.peerReady && p.answer_hash === this.answerHash,
      "会话确认摘要无效",
    );
    this.peerReady = true;
    this.livePermissions = p.live_permissions === true;
    this.telemetryAllowed =
      Array.isArray(p.extensions) && p.extensions.includes("media.telemetry");
  }
  data(raw) {
    if (this.ended || typeof raw !== "string" || raw.length > 65536) return;
    const f = JSON.parse(raw),
      p = f.payload;
    if (f.v !== 1 || f.sid !== this.sid) return;
    if (f.type === "media.telemetry") {
      if (
        this.active &&
        this.telemetryAllowed &&
        Number.isSafeInteger(f.ts) &&
        Math.abs(Date.now() - f.ts) < 10000 &&
        f.ts > (this.telemetry?.ts ?? 0) &&
        p &&
        typeof p === "object"
      )
        this.telemetry = { ts: f.ts, at: performance.now(), values: p };
      return;
    }
    if (
      f.generation !== 1 ||
      !uuid.test(f.id) ||
      !Number.isSafeInteger(f.seq) ||
      f.seq <= this.rx
    )
      return;
    this.rx = f.seq;
    if (f.type === "session.ready") {
      if (this.secured) this.acceptReady(p);
      else {
        insist(!this.earlyReady, "重复会话确认");
        this.earlyReady = p;
      }
      return;
    }
    insist(this.secured && this.peerReady, "媒体会话尚未确认");
    if (f.type === "media.select") {
      insist(
        !this.active &&
          formats.some((v) => canonical(v) === canonical(p.format)),
        "对端选择了未协商的格式",
      );
      this.wire("media.confirm", { select_id: f.id });
      this.active = true;
      clearTimeout(this.deadline);
      this.video.srcObject = this.stream;
      this.video.play().catch(() => this.events.stage("轻点画面开始播放"));
      this.events.active(this.grants, this.canInput);
      this.statsTimer = setInterval(() => this.stats(), 1000);
    } else if (f.type === "session.permissions") {
      insist(
        this.active &&
          this.livePermissions &&
          typeof p.input === "boolean" &&
          p.clipboard === false &&
          p.file === false &&
          (!p.input || this.grants.includes("input")),
        "无效的权限变更",
      );
      if (this.canInput !== p.input) {
        this.epoch++;
        this.canInput = p.input;
        this.events.permissions(p.input);
        // The host consumes the first motion packet after revocation as a new
        // baseline. Use the existing generation totals across permission changes.
        if (p.input) this.move(0, 0);
      }
      this.wire("session.permissions.ack", { file_epoch: 0 });
    }
  }
  wire(type, payload, label = "rd.ctrl.v1") {
    const ch = this.channels.get(label),
      seq = (this.tx.get(label) ?? 0) + 1;
    insist(ch?.readyState === "open", "数据通道未连接");
    this.tx.set(label, seq);
    ch.send(
      JSON.stringify({
        v: 1,
        id: id(),
        sid: this.sid,
        generation: 1,
        seq,
        type,
        payload,
        ...(this.livePermissions && type.startsWith("input.")
          ? { permission_epoch: this.epoch }
          : {}),
      }),
    );
  }
  move(dx, dy) {
    if (
      !this.active ||
      this.ended ||
      !this.canInput ||
      Date.now() >= this.expires ||
      !Number.isFinite(dx) ||
      !Number.isFinite(dy)
    )
      return;
    const bound = (n) => Math.max(-2147483648, Math.min(2147483647, n));
    this.motionX = bound(this.motionX + dx);
    this.motionY = bound(this.motionY + dy);
    this.input("input.motion", {
      x_total: Math.round(this.motionX),
      y_total: Math.round(this.motionY),
    });
  }
  input(type, payload) {
    if (
      !this.active ||
      this.ended ||
      !this.canInput ||
      Date.now() >= this.expires
    )
      return;
    this.wire(
      type,
      payload,
      type === "input.motion" ? "rd.motion.v1" : "rd.ctrl.v1",
    );
  }
  async stats() {
    if (this.reading || this.ended) return;
    this.reading = true;
    try {
      const report = await this.pc.getStats();
      if (this.ended) return;
      const t = this.telemetry;
      const stats = readStats(
        report,
        this.sample,
        t && performance.now() - t.at <= 3500 ? t.values : null,
      );
      this.sample = stats.sample;
      this.events.stats(stats);
    } catch {
      if (!this.ended) this.events.stats({});
    } finally {
      this.reading = false;
    }
  }
  end(reason = "已断开连接", notify = true) {
    if (this.ended) return;
    this.ended = true;
    this.active = false;
    if (notify && this.inviteHash)
      this.send("session.close", { reason: "user" }).catch(() => {});
    clearInterval(this.statsTimer);
    clearTimeout(this.deadline);
    clearTimeout(this.expiryTimer);
    this.pc?.close();
    for (const track of this.stream.getTracks()) track.stop();
    this.video.srcObject = null;
    this.video.muted = true;
    this.events.end(reason);
  }
}
