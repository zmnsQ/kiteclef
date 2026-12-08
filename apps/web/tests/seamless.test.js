import test from "node:test";
import assert from "node:assert/strict";
import { AppWindows, WindowRecords, encodeRecord, jpegSize, frameViewport } from "../public/assets/seamless.js";
import { Session, WINDOW_CHANNEL, validWindowGrant } from "../public/assets/session.js";

const jpeg = Uint8Array.of(0xff, 0xd8, 0xff, 0xc0, 0, 8, 8, 0, 60, 0, 100, 1, 0xff, 0xd9);

function record(meta, bytes = new Uint8Array()) {
  const raw = encodeRecord(meta), packet = new Uint8Array(raw.length + bytes.length);
  packet.set(raw);
  packet.set(bytes, raw.length);
  new DataView(packet.buffer).setUint32(4, bytes.length);
  return packet;
}
function read(raw) { return JSON.parse(new TextDecoder().decode(raw.subarray(8))); }

test("host byte-stream parser reassembles split headers/payloads and multiple coalesced records", () => {
  const received = [], parser = new WindowRecords((m, bytes) => received.push([m.type, [...bytes]]));
  const a = record({ type: "state" }), b = record({ type: "frame" }, jpeg);
  const joined = Uint8Array.from([...a, ...b]);
  for (const [i, j] of [[0, 1], [1, 7], [7, joined.length - 2], [joined.length - 2, joined.length]]) {
    parser.push(joined.slice(i, j).buffer);
  }
  assert.deepEqual(received, [["state", []], ["frame", [...jpeg]]]);
});

test("parser rejects huge, empty or invalid metadata and SCTP chunks without allocating oversized frames", () => {
  for (const [meta, payload] of [[0, 0], [96 * 1024 + 1, 0], [10, 4 * 1024 * 1024 + 1]]) {
    const raw = new Uint8Array(8), header = new DataView(raw.buffer);
    header.setUint32(0, meta);
    header.setUint32(4, payload);
    assert.throws(() => new WindowRecords(() => assert.fail()).push(raw.buffer), /超出限制/);
  }
  assert.throws(() => new WindowRecords(() => assert.fail()).push(new ArrayBuffer(12 * 1024 + 1)), /分片/);
  const raw = record({ type: "state" });
  raw[8] = 0xff;
  assert.throws(() => new WindowRecords(() => assert.fail()).push(raw.buffer));
  assert.deepEqual(jpegSize(jpeg), { width: 100, height: 60 });
  assert.throws(() => jpegSize(jpeg.subarray(0, 10)), /JPEG/);
  const huge = jpeg.slice(); huge[7] = 0xff; huge[9] = 0xff;
  assert.throws(() => jpegSize(huge), /尺寸超出限制/);
});

const state = (epoch, bindings = {}, enabled = true) => ({
  type: "state", status: {
    windows: [{ window_id: "w1", app_name: "TextEdit", title: "Sample" }], epoch, bindings, enabled,
  },
});
const reply = (serial, epoch, id = "w1", lease = 3) => ({
  type: "reply", serial, epoch, result: { kind: "attached", binding: { window_id: id, lease } },
});
const frame = (epoch, lease = 3, window_id = "w1", geometry = 1) => ({
  type: "frame", epoch, header: { window_id, lease, geometry, width: 100, height: 60 },
});
function appFixture(t, decode = async () => ({ width: 100, height: 60 }), authorized = () => false) {
  const notices = [], outgoing = [], rendered = [], errors = [], controls = [];
  const apps = new AppWindows({
    send: raw => outgoing.push(read(raw)),
    decode,
    show: img => rendered.push(img),
    clear: () => notices.push("clear"),
    update: (...args) => notices.push(args),
    fail: e => errors.push(e),
    controls: state => controls.push(state),
    authorized,
  });
  t.after(() => apps.close());
  return { apps, outgoing, rendered, notices, errors, controls };
}
const settled = () => new Promise(done => setImmediate(done));

test("only the selected, host-confirmed lease and epoch are rendered; detach removes pixels and sends only scoped command", async (t) => {
  const f = appFixture(t);
  f.apps.record(state("epoch"), new Uint8Array());
  assert.throws(() => f.apps.attach("w2"));
  f.apps.attach("w1");
  const req = f.outgoing[0];
  assert.deepEqual(req, { type: "request", epoch: "epoch", serial: 1,
    command: { method: "seamless.window.attach", params: { window_id: "w1" } } });
  f.apps.record(reply(1, "wrong"), new Uint8Array());
  f.apps.record(frame("epoch"), jpeg);
  await settled();
  assert.equal(f.rendered.length, 0);
  f.apps.record(reply(1, "epoch"), new Uint8Array());
  f.apps.record(frame("epoch"), jpeg); // reply alone is not authoritative active state
  f.apps.record(state("epoch", { w1: 3 }), new Uint8Array());
  f.apps.record(frame("epoch", 2), jpeg);
  f.apps.record(frame("old"), jpeg);
  f.apps.record(frame("epoch", 3, "w2"), jpeg);
  f.apps.record(frame("epoch", 3, "w1", 2), jpeg);
  await settled();
  f.apps.record(frame("epoch", 3, "w1", 1), jpeg);
  await settled();
  assert.equal(f.errors.length, 0);
  assert.equal(f.rendered.length, 1);
  f.apps.detach();
  assert.equal(f.notices.at(-2), "clear");
  assert.deepEqual(f.outgoing.at(-1).command, { method: "seamless.window.detach", params: {window_id:"w1",lease:3} });
});

test("revocation clears selected content immediately and suppresses a previously queued JPEG decode", async (t) => {
  let finish;
  const f = appFixture(t, () => new Promise(done => { finish = done; }));
  f.apps.record(state("a"), new Uint8Array());
  f.apps.attach("w1");
  f.apps.record(reply(1, "a"), new Uint8Array());
  f.apps.record(state("a", { w1: 3 }), new Uint8Array());
  f.apps.record(frame("a"), jpeg);
  f.apps.record(state("b", {}, false), new Uint8Array());
  assert.equal(f.notices.at(-2), "clear");
  finish({ width: 100, height: 60 });
  await settled();
  assert.equal(f.rendered.length, 0);
  assert.equal(f.errors.length, 0);
  assert.throws(() => f.apps.attach("w1"), /已共享/);
});

test("data-only peer cannot negotiate a generic desktop fallback, and buffers no unauthenticated delivery", () => {
  const delivery = [];
  const session = Object.assign(Object.create(Session.prototype), {
    seamless: true, answerHash: "a", earlyWindow: [], earlyWindowBytes: 0, secured: true, channels: new Map(), expires: Date.now() + 30000,
    events: { windowReady: () => delivery.push("ready"), windowData: () => delivery.push("binary") },
  });
  session.windowData(new ArrayBuffer(1));
  assert.deepEqual(delivery, []);
  assert.throws(() => session.acceptReady({ answer_hash: "a", extensions: ["media.telemetry"] }), /没有确认/);
  assert.throws(() => session.sendWindow(Uint8Array.of(1)), /连接不可用/);
  session.acceptReady({ answer_hash: "a", extensions: [WINDOW_CHANNEL] });
  assert.deepEqual(delivery, ["ready", "binary"]);
  assert.equal(session.active, true);
});

test("unsolicited lease replacement and header/encoded dimension mismatch never render", async (t) => {
  const f = appFixture(t);
  f.apps.record(state("a"), new Uint8Array());
  f.apps.attach("w1");
  assert.throws(() => f.apps.record(reply(1, "a", "w2"), new Uint8Array()), /授权不匹配/);
  // Start a fresh fixture for an authenticated but malformed JPEG frame.
  const g = appFixture(t);
  g.apps.record(state("a"), new Uint8Array());
  g.apps.attach("w1");
  g.apps.record(reply(1, "a"), new Uint8Array());
  g.apps.record(state("a", { w1: 3 }), new Uint8Array());
  const wrong = frame("a"); wrong.header.width++;
  g.apps.record(wrong, jpeg);
  await settled();
  assert.match(g.errors[0].message, /尺寸不匹配/);
  assert.equal(g.rendered.length, 0);
});

test("native tool offer contains one SCTP m-line, no tracks, and exactly two reliable channels", async (t) => {
  const sent = [], channels = [];
  const hash = Array(32).fill("01").join(":");
  const sections = [
    "v=0", "a=group:BUNDLE 0", "m=application 9 UDP/DTLS/SCTP webrtc-datachannel",
    "a=mid:0", "a=ice-ufrag:abcd", "a=fingerprint:sha-256 " + hash, "",
  ];
  const original = globalThis.RTCPeerConnection;
  globalThis.RTCPeerConnection = class {
    createDataChannel(label, options) {
      channels.push({ label, options });
      return {};
    }
    addTransceiver() { assert.fail("desktop RTP is forbidden"); }
    async createOffer() { return { type: "offer", sdp: sections.join("\r\n") }; }
    async setLocalDescription(value) { this.localDescription = value; }
  };
  t.after(() => { if (original) globalThis.RTCPeerConnection = original; else delete globalThis.RTCPeerConnection; });
  const session = new Session({ call: async () => ({}) }, { server: async () => null }, {}, {}, {}, { seamless: true });
  session.send = async (type, payload) => sent.push([type, payload]);
  await session.offer();
  assert.deepEqual(channels, [
    { label: "rd.ctrl.v1", options: {} }, { label: WINDOW_CHANNEL, options: {} },
  ]);
  assert.equal(session.stream, null);
  assert.equal(sent[0][0], "rtc.offer");
  assert.equal(sent[0][1].sdp.match(/^m=/gm).length, 1);
  assert.equal(sent[0][1].fingerprint_sha256, "01".repeat(32));
  sections.splice(-1, 0, "m=video 9 UDP/TLS/RTP/SAVPF 96");
  await assert.rejects(() => session.offer(), /只允许数据通道/);
  assert.equal(sent.length, 1);
});

test("application preview rejects data arriving after its signed grant expires", () => {
  let closed;
  const session = Object.assign(Object.create(Session.prototype), {
    seamless: true, active: true, expires: Date.now() - 1,
    end: reason => { closed = reason; },
    events: { windowData: () => assert.fail("expired authenticated data must not render") },
  });
  session.windowData(new ArrayBuffer(1));
  assert.equal(closed, "expired");
});

const empty = new Uint8Array();
const center = { viewport: { x: 0, y: 0, w: 100, h: 60 }, x: 50, y: 30 };
const hostControls = (epoch, lease, actions = ["press", "scroll", "type", "backspace"]) => {
  const s = state(epoch, { w1: lease });
  s.status.control = true;
  s.status.background_actions = { supported: true, accessibility: true };
  s.status.windows[0].background_actions = actions;
  return s;
};
const applied = (serial, epoch) => ({ type: "reply", serial, epoch, result: { kind: "applied" } });
async function paintSelected(app, { allow = true } = {}) {
  app.record(state("epoch"), empty);
  app.attach("w1");
  app.record(reply(1, "epoch"), empty);
  app.record(allow ? hostControls("epoch", 3) : state("epoch", {w1: 3}), empty);
  app.record(frame("epoch"), jpeg);
  await settled();
}

test("unsigned or unrequested input is denied and host acceptance may be view-only", async (t) => {
  assert.ok(validWindowGrant(["seamless", "input"], ["seamless"]));
  assert.ok(validWindowGrant(["seamless", "input"], ["input", "seamless"]));
  assert.equal(validWindowGrant(["seamless"], ["seamless", "input"]), false);
  assert.equal(validWindowGrant(["seamless", "input"], ["seamless", "seamless"]), false);
  assert.equal(validWindowGrant(["seamless", "input"], ["input", "view"]), false);
  const f = appFixture(t);
  await paintSelected(f.apps);
  assert.equal(f.apps.touch("press", f.apps.painted, center), false);
  assert.throws(() => f.apps.text("type", "unapproved"), /等待被控端确认/);
  const g = appFixture(t, undefined, () => true);
  await paintSelected(g.apps, { allow: false });
  assert.equal(g.apps.touch("press", g.apps.painted, center), false);
  assert.equal(f.outgoing.some(x => x.command?.method === "seamless.window.background"), false);
});

test("points exclude letterbox pixels and are sent only with the exact painted dimensions and lease", async (t) => {
  const frameSize = { width: 100, height: 60 }, rect = { width: 100, height: 100, left: 10, top: 20 };
  assert.equal(frameViewport(rect, frameSize, 10, 21), null);
  assert.equal(frameViewport(rect, frameSize, 110, 70), null);
  assert.deepEqual(frameViewport(rect, frameSize, 60, 70), center);
  const f = appFixture(t, undefined, () => true);
  await paintSelected(f.apps);
  const h = f.apps.painted;
  assert.equal(f.apps.touch("press", { ...h }, center), false);
  assert.equal(f.apps.touch("press", h, null), false);
  assert.equal(f.apps.touch("scroll", h, center, [20, -20]), true);
  assert.deepEqual(f.outgoing.at(-1).command, {
    method: "seamless.window.background",
    params: { frame: h, ...center, seq: 2, action: {kind:"scroll",dx:12,dy:-12} },
  });
  f.apps.record(applied(2, "epoch"), empty);
  assert.throws(() => f.apps.text("type", "scroll is not a selection"), /等待被控端确认/);
});

test("text requires successful reply for the latest click generation, dismisses incompatible replies", async (t) => {
  const f = appFixture(t, undefined, () => true);
  await paintSelected(f.apps);
  assert.ok(f.apps.touch("press", f.apps.painted, center));
  assert.throws(() => f.apps.text("type", "premature"), /等待被控端确认/);
  f.apps.record(applied(2, "old"), empty);
  f.apps.record(applied(1, "epoch"), empty);
  assert.throws(() => f.apps.text("type", "wrong reply"), /等待被控端确认/);
  f.apps.record(applied(2, "epoch"), empty);
  f.apps.text("type", "中文");
  assert.deepEqual(f.outgoing.at(-1).command, { method: "seamless.window.key",
    params: { window_id: "w1", lease: 3, seq: 2, action: {kind:"type",text:"中文"} } });
  f.apps.record(applied(3, "epoch"), empty);
  assert.throws(() => f.apps.text("type", "中".repeat(1400)), /4096/);
  assert.ok(f.apps.touch("press", f.apps.painted, center));
  f.apps.record({ type: "reply", serial: 4, epoch: "epoch", error: "StaleFrame" }, empty);
  f.apps.record(applied(2, "epoch"), empty);
  assert.throws(() => f.apps.text("backspace"), /等待被控端确认/);
});

test("grant revocation and repaint clear pending selection; a late reply cannot rearm controls", async (t) => {
  let grant = true;
  const f = appFixture(t, undefined, () => grant);
  await paintSelected(f.apps);
  const oldPaint = f.apps.painted;
  assert.ok(f.apps.touch("press", oldPaint, center));
  f.apps.record(frame("epoch", 3, "w1", 2), jpeg);
  await settled();
  f.apps.record(applied(2, "epoch"), empty);
  assert.throws(() => f.apps.text("type", "old geometry"), /等待被控端确认/);
  assert.equal(f.apps.touch("press", oldPaint, center), false);
  assert.ok(f.apps.touch("press", f.apps.painted, center));
  grant = false;
  f.apps.record(state("revoked", {}, false), empty);
  f.apps.record(applied(3, "epoch"), empty);
  assert.equal(f.apps.painted, null);
  assert.equal(f.controls.at(-1).press, false);
  assert.throws(() => f.apps.text("type", "revoked"), /等待被控端确认/);
  assert.deepEqual(f.outgoing.filter(x => x.command?.method === "seamless.window.key"), []);
});

test("even an explicitly approved window grant cannot invoke desktop input", () => {
  const f = Object.assign(Object.create(Session.prototype), {
    seamless: true, windowInput: true, active: true, canInput: true, grants: ["input", "seamless"],
    expires: Date.now() + 30000, motionX: 0, motionY: 0,
    wire: () => assert.fail("a window scope must never allow the desktop input protocol"),
  });
  f.input("input.key", { usage: 4, down: true });
  f.input("input.button", { button: "left", down: true });
  f.move(20, 40);
  assert.equal(f.motionX, 0);
  assert.equal(f.motionY, 0);
});
