import assert from "node:assert/strict";
import test from "node:test";
import { bindInput } from "../public/assets/input.js";
import { Session } from "../public/assets/session.js";

function fixture(t) {
  const win = new EventTarget(),
    doc = new EventTarget();
  t.after(() => {
    delete globalThis.window;
    delete globalThis.document;
  });
  Object.assign(globalThis, { window: win, document: doc });
  const field = Object.assign(new EventTarget(), { value: "" });
  const video = Object.assign(new EventTarget(), {
    getBoundingClientRect: () => ({
      left: 10,
      top: 20,
      width: 200,
      height: 200,
    }),
    videoWidth: 400,
    videoHeight: 200,
    setPointerCapture() {},
    focus() {},
    play: () => Promise.resolve(),
  });
  const frames = [],
    contacts = [];
  function newPeer(sid) {
    const channels = new Map(
      ["rd.ctrl.v1", "rd.motion.v1"].map((label) => [
        label,
        {
          readyState: "open",
          send: (raw) => frames.push({ label, ...JSON.parse(raw) }),
        },
      ]),
    );
    return Object.assign(Object.create(Session.prototype), {
      sid,
      active: true,
      canInput: true,
      expires: Date.now() + 60000,
      livePermissions: true,
      epoch: 0,
      channels,
      tx: new Map(),
      motionX: 0,
      motionY: 0,
    });
  }
  let peer = newPeer("first");
  const controls = bindInput(
    video,
    field,
    () => peer,
    () => {},
    {
      onContact: (p) => contacts.push(p),
    },
  );
  let i = 0;
  const pointer = (action, id, x, y, extra = {}) =>
    video["onpointer" + action]({
      pointerType: "touch",
      pointerId: id,
      clientX: x,
      clientY: y,
      button: 0,
      preventDefault() {},
      ...extra,
    });
  function tap(x, y, count = 1) {
    const ids = Array.from({ length: count }, () => ++i);
    ids.forEach((id, n) => pointer("down", id, x + n * 12, y));
    ids.forEach((id, n) => pointer("up", id, x + n * 12, y));
  }
  return {
    ...controls,
    frames,
    contacts,
    pointer,
    tap,
    video,
    field,
    win,
    doc,
    peer: () => peer,
    replace: () => (peer = newPeer("next")),
  };
}
const inputs = (f) => f.frames.map(({ type, payload }) => [type, payload]);
const click = (name) => [
  ["input.button", { button: name, down: true }],
  ["input.button", { button: name, down: false }],
];

test("direct taps and drags use picture coordinates, including letterboxing", (t) => {
  const f = fixture(t);
  f.tap(110, 28);
  assert.deepEqual(f.frames, []);
  f.tap(110, 120);
  assert.deepEqual(inputs(f), [
    ["input.absolute", { x: 0.5, y: 0.5 }],
    ...click("left"),
  ]);
  f.frames.length = 0;
  f.pointer("down", 4, 110, 120);
  f.pointer("move", 4, 136, 130);
  f.pointer("cancel", 4, 136, 130);
  assert.deepEqual(inputs(f), [
    ["input.absolute", { x: 0.5, y: 0.5 }],
    ["input.button", { button: "left", down: true }],
    ["input.absolute", { x: 0.63, y: 0.6 }],
    ["input.state", { buttons: [], keys: [] }],
  ]);
  f.pointer("up", 4, 136, 130);
  assert.equal(f.frames.length, 4);
  assert.ok(f.frames.every((x) => x.label === "rd.ctrl.v1"));
});

test("trackpad motion is cumulative in frame pixels across lifts, mode changes and blur", (t) => {
  const f = fixture(t);
  f.setMode("trackpad");
  f.frames.length = 0;
  f.pointer("down", 1, 110, 120);
  f.pointer("move", 1, 130, 111);
  f.pointer("up", 1, 130, 111);
  assert.equal(f.contacts.at(-1), null);
  assert.deepEqual(f.contacts[0], { x: 110, y: 120 });
  f.win.dispatchEvent(new Event("blur"));
  f.setMode("direct");
  f.setMode("trackpad");
  f.pointer("down", 2, 70, 120);
  f.pointer("move", 2, 77, 120);
  f.pointer("up", 2, 77, 120);
  const motion = f.frames.filter((x) => x.type === "input.motion");
  assert.deepEqual(motion[0].payload, { x_total: 40, y_total: -18 });
  assert.deepEqual(motion.at(-1).payload, { x_total: 54, y_total: -18 });
  assert.ok(
    motion.every((x, i) => x.label === "rd.motion.v1" && x.seq === i + 1),
  );
  assert.ok(!f.frames.some((x) => x.type === "input.absolute"));
  f.frames.length = 0;
  f.tap(30, 120);
  f.tap(110, 120, 2);
  assert.deepEqual(inputs(f), [...click("left"), ...click("right")]);
});

test("both modes scroll by whole lines and a two-finger scroll never clicks", (t) => {
  const f = fixture(t);
  for (const mode of ["direct", "trackpad"]) {
    f.setMode(mode);
    f.frames.length = 0;
    f.pointer("down", 1, 80, 130);
    f.pointer("down", 2, 135, 130);
    f.pointer("move", 1, 80, 104);
    f.pointer("move", 2, 135, 104);
    f.pointer("up", 1, 80, 104);
    f.pointer("up", 2, 135, 104);
    const atTouch = mode === "direct" ? [["input.absolute", { x: .4875, y: .6 }]] : [];
    assert.deepEqual(inputs(f), [...atTouch, ["input.wheel", { dx: 0, dy: 1 }]]);
    assert.equal(f.frames[0].label, "rd.ctrl.v1");
  }
});

test("revocation, cancelled contacts and replaced sessions cannot inject stale input", (t) => {
  const f = fixture(t);
  f.setMode("trackpad");
  f.pointer("down", 1, 110, 120);
  const peer = f.peer();
  peer.epoch++;
  peer.canInput = false;
  f.release();
  f.frames.length = 0;
  f.tap(110, 120);
  f.pointer("cancel", 1, 110, 120);
  f.field.value = "a";
  f.field.oninput({ isComposing: false });
  assert.deepEqual(f.frames, []);
  assert.equal(f.contacts.at(-1), null);
  peer.canInput = true;
  peer.epoch++;
  f.pointer("up", 1, 110, 120);
  f.pointer("down", 3, 110, 120);
  f.replace();
  f.pointer("move", 3, 140, 120);
  f.pointer("up", 3, 140, 120);
  assert.deepEqual(f.frames, []);
  f.pointer("down", 4, 100, 100);
  f.pointer("move", 4, 110, 100);
  assert.deepEqual(f.frames[0].payload, { x_total: 20, y_total: 0 });
  assert.equal(f.frames[0].sid, "next");
});

test("legacy hosts accept ordinary mouse chords, soft keyboard first input and cumulative motion without epochs", (t) => {
  const f = fixture(t),
    peer = f.peer();
  peer.livePermissions = false;
  f.field.dispatchEvent(new Event("focus"));
  f.field.value = "a";
  f.field.oninput({ isComposing: false });
  assert.deepEqual(inputs(f), [
    ["input.key", { usage: 4, down: true }],
    ["input.key", { usage: 4, down: false }],
  ]);
  function mouse(action, mask) {
    f.pointer(action, 9, 100, 110, { pointerType: "mouse", buttons: mask });
  }
  mouse("down", 1);
  mouse("move", 3);
  mouse("move", 2);
  mouse("up", 0);
  assert.deepEqual(
    inputs(f)
      .filter(([type]) => type === "input.button")
      .map(([, payload]) => payload),
    [
      { button: "left", down: true },
      { button: "right", down: true },
      { button: "left", down: false },
      { button: "right", down: false },
    ],
  );
  peer.move(0.25, -0.25);
  peer.move(0.5, -0.5);
  assert.deepEqual(f.frames.at(-1).payload, { x_total: 1, y_total: -1 });
  assert.ok(f.frames.every((frame) => !("permission_epoch" in frame)));
});
test("regrant sends a motion baseline for the new epoch and never transmits while revoked/expired", (t) => {
  const f = fixture(t),
    peer = f.peer();
  Object.assign(peer, {
    secured: true,
    peerReady: true,
    selectIds: new Set([crypto.randomUUID()]),
    grants: ["view", "input"],
    rx: 0,
    events: {
      permissions: (enabled) => {
        if (!enabled) f.release();
      },
    },
  });
  peer.move(10, -3);
  function permission(seq, input) {
    peer.data(
      JSON.stringify({
        v: 1,
        id: crypto.randomUUID(),
        sid: peer.sid,
        generation: 1,
        seq,
        type: "session.permissions",
        payload: { input, clipboard: false, file: false },
      }),
    );
  }
  permission(1, false);
  peer.move(90, 90);
  permission(2, true);
  peer.move(0.8, -1);
  const motions = f.frames.filter((frame) => frame.type === "input.motion");
  assert.deepEqual(
    motions.map((f) => [f.permission_epoch, f.payload]),
    [
      [0, { x_total: 10, y_total: -3 }],
      [2, { x_total: 10, y_total: -3 }],
      [2, { x_total: 11, y_total: -4 }],
    ],
  );
  const length = f.frames.length;
  peer.expires = Date.now() - 1;
  peer.move(1, 2);
  f.tap(100, 120);
  assert.equal(f.frames.length, length);
});

test("keyboard events move with the detached surface and held input is cleared on return", (t) => {
  const f = fixture(t), child = new EventTarget();
  const childDoc = Object.assign(new EventTarget(), { defaultView: child, hidden: false });
  function key(target, type, code) {
    target.dispatchEvent(Object.assign(new Event(type, { cancelable: true }), { code }));
  }
  key(f.win, "keydown", "KeyA");
  f.setDocument(childDoc);
  key(f.win, "keydown", "KeyC");
  key(child, "keydown", "KeyB");
  f.setDocument(f.doc);
  key(child, "keyup", "KeyB");
  key(f.win, "keydown", "KeyD");
  key(f.win, "keyup", "KeyD");
  assert.deepEqual(inputs(f), [
    ["input.key", { usage: 4, down: true }],
    ["input.state", { keys: [], buttons: [] }],
    ["input.key", { usage: 5, down: true }],
    ["input.state", { keys: [], buttons: [] }],
    ["input.key", { usage: 7, down: true }],
    ["input.key", { usage: 7, down: false }],
  ]);
});
