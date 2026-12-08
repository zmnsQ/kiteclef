import test from "node:test";
import assert from "node:assert/strict";
import { Session, PEER_CLOSE_GRACE_MS } from "../public/assets/session.js";
import { canonical, raw64, sign } from "../public/assets/identity.js";

const format = (width) => ({width, height: 720, fps: 30, codec: "h264", chroma: "420", depth: 8, hdr: false});
function fixture(t) {
  const confirmed = [], active = [], ended = [], signals = [];
  const s = Object.create(Session.prototype);
  const video = {
    play: async () => {}, requestVideoFrameCallback(fn) { this.present = fn; return 7; },
    cancelVideoFrameCallback() {},
  };
  Object.assign(s, {
    video, stream: {getTracks: () => []}, events: {
      stage() {}, stats() {}, permissions() {}, active: (...args) => active.push(args),
      end: (...args) => ended.push(args),
    },
    sid: crypto.randomUUID(), selectIds: new Set(), secured: true, peerReady: true,
    grants: ["view", "input"], canInput: true, livePermissions: true,
    rx: 0, seen: new Set(), expires: Date.now() + 60000, inviteHash: "abc",
    invitedFormats: new Set([canonical(format(1280)), canonical(format(1920))]),
    wire(type, payload) { confirmed.push([type, payload]); },
    send: async (_, payload) => { signals.push(payload.reason); },
  });
  t.after(() => s.end());
  function select(seq, width, id = crypto.randomUUID()) {
    s.data(JSON.stringify({v: 1, generation: 1, sid: s.sid, type: "media.select", seq, id, payload: {format: format(width)}}));
    return id;
  }
  return {s, select, confirmed, active, ended, signals};
}

test("selection and reselection confirm each new signed format; only presentation unlocks input", (t) => {
  const {s, select, confirmed, active, signals} = fixture(t);
  const first = select(1, 1920);
  const timer = s.statsTimer, stream = s.video.srcObject;
  s.input("input.key", {});
  select(1, 1920, first);
  const second = select(2, 1280);
  s.video.present(1, {presentedFrames: 0, width: 0, height: 0});
  assert.equal(active.length, 0);
  s.video.present(2, {presentedFrames: 1, width: 1280, height: 720});
  const third = select(3, 1920);
  assert.deepEqual(confirmed, [first, second, third].map(select_id => ["media.confirm", {select_id}]));
  assert.equal(s.statsTimer, timer);
  assert.equal(s.video.srcObject, stream);
  assert.equal(active.length, 1);
  assert.throws(() => select(4, 1920, third), /重复/);
  assert.throws(() => select(5, 4096), {reason: "unsupported"});
  s.end();
  assert.deepEqual(signals, ["user"]);
});

test("zero decoded frames retain deadline; fallback only accepts nonzero real video counters", async (t) => {
  const {s, select, active, ended, signals} = fixture(t);
  delete s.video.requestVideoFrameCallback;
  Object.assign(s.video, {readyState: 4, paused: false, videoWidth: 1280, videoHeight: 720});
  const report = new Map([["v", {id: "v", type: "inbound-rtp", kind: "video", framesDecoded: 0}]]);
  s.pc = {getStats: async () => report, close() {}};
  s.deadline = setTimeout(() => s.end("transport", "等待远端首帧超时"), 10);
  select(1, 1280);
  await s.stats();
  assert.equal(active.length, 0);
  await new Promise(resolve => setTimeout(resolve, 30));
  assert.deepEqual(signals, ["transport"]);
  assert.deepEqual(ended, [["等待远端首帧超时", "transport"]]);
  report.get("v").framesDecoded = 1;
  await s.stats();
  assert.equal(active.length, 0);
  const fresh = fixture(t);
  Object.assign(fresh.s.video, s.video, {muted: true});
  delete fresh.s.video.requestVideoFrameCallback;
  fresh.s.pc = s.pc;
  fresh.select(1, 1280);
  await fresh.s.stats();
  assert.equal(fresh.active.length, 1);
});

test("signed peer closures retain the protocol reason and never echo a close", async (t) => {
  const keys = await crypto.subtle.generateKey("Ed25519", false, ["sign", "verify"]);
  const pub = raw64(await crypto.subtle.exportKey("raw", keys.publicKey));
  for (const reason of ["user", "transport", "revoked", "expired", "identity", "unsupported"]) {
    const {s, ended, signals} = fixture(t);
    s.device = {key_version: 1, public_key: pub};
    const frame = {type: "session.close", v: 1, id: crypto.randomUUID(), key_version: 1, payload: {reason}};
    await s.handle({...frame, sig: await sign(keys, "signal", frame)});
    assert.equal(ended[0][1], reason);
    assert.equal(signals.length, 0);
  }
});

test("only the target going offline before signed acceptance ends an invitation", async t => {
  const {Signals} = await import("../public/assets/api.js");
  for (const phase of ["waiting", "verifying acceptance", "accepted", "playing"]) {
    const {s, ended, signals} = fixture(t);
    s.device = {device_id: crypto.randomUUID()};
    s.inbound = Promise.resolve();
    if (phase === "verifying acceptance") s.inbound = s.inbound.then(() => { s.acceptHash = "signed"; });
    if (phase === "accepted" || phase === "playing") s.acceptHash = "signed";
    s.active = phase === "playing";
    const socket = new Signals({identity: {id: crypto.randomUUID()}});
    socket.onpresence = p => s.presence(p);
    const notify = (device_id, state) => socket.receive(JSON.stringify({
      v: 1, from: "server", to: socket.api.identity.id, type: "presence", payload: {device_id, state},
    }));
    notify(crypto.randomUUID(), "offline");
    notify(s.device.device_id, "online");
    await s.inbound;
    assert.equal(ended.length, 0);
    notify(s.device.device_id, "offline");
    await s.inbound;
    if (phase === "waiting") {
      assert.deepEqual(ended, [["对端已离线", "transport"]]);
      assert.deepEqual(signals, ["transport"]);
    } else {
      assert.equal(ended.length, 0);
      assert.equal(s.active, phase === "playing");
    }
  }
});

test("media failure waits for signed clean close after native teardown", async (t) => {
  const {s, ended, signals} = fixture(t);
  const keys = await crypto.subtle.generateKey("Ed25519", false, ["sign", "verify"]);
  s.device = {key_version: 1, public_key: raw64(await crypto.subtle.exportKey("raw", keys.publicKey))};
  s.active = true;
  s.transportLost("媒体连接已中断");
  assert.equal(s.active, false);
  await new Promise(resolve => setTimeout(resolve, 570));
  assert.equal(ended.length, 0);
  const frame = {type:"session.close", v:1, id:crypto.randomUUID(), key_version:1, payload:{reason:"user"}};
  await s.handle({...frame, sig:await sign(keys, "signal", frame)});
  assert.deepEqual(ended, [["对方已断开连接", "user"]]);
  assert.deepEqual(signals, []);
});

test("a real missing signed close still has a deadline", async (t) => {
  const {s, ended} = fixture(t);
  t.mock.timers.enable({apis:["setTimeout"]});
  s.transportLost("新会话未建立媒体连接，请重新连接");
  t.mock.timers.tick(PEER_CLOSE_GRACE_MS - 1);
  assert.equal(ended.length, 0);
  t.mock.timers.tick(1);
  assert.deepEqual(ended, [["新会话未建立媒体连接，请重新连接","transport"]]);
});

test("cleanup of an old session must not detach a new video stream", (t) => {
  const {s, ended} = fixture(t);
  const fresh = {};
  s.video.srcObject = fresh;
  s.video.muted = false;
  s.end("user");
  assert.equal(s.video.srcObject, fresh);
  assert.equal(s.video.muted, false);
  assert.deepEqual(ended,[["已断开连接","user"]]);
});
