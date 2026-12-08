import test from "node:test";
import assert from "node:assert/strict";
import { createRemoteWindow } from "../public/assets/remote-window.js";

function fixture({
  blockPopup = false, crossOrigin = false, pip = undefined, moved = undefined,
} = {}) {
  const events = [], stream = {}, browser = new EventTarget();
  const owner = {
    documentElement: { lang: "zh-CN" },
    createComment: () => ({
      after(item) { item.ownerDocument = owner; },
    }),
    querySelectorAll: () => [
      {href: "https://kite.example/assets/style.css"},
      {href: "https://outside.example/forbidden.css"},
    ],
  };
  const surface = { before() {}, ownerDocument: owner, stream };
  const child = {
    URL: crossOrigin ? "https://other.example/" : "about:blank",
    title: "",
    documentElement: { classList: { add: part => events.push(part) } },
    createElement: tag => ({ tag }),
    body: { append(item) { item.ownerDocument = child; } },
    head: { append(item) { events.push(item); } },
  };
  function makeWindow() {
    return Object.assign(new EventTarget(), {
      document: child, opener: browser,
      close() { this.dispatchEvent(new Event("pagehide")); this.closed = true; },
    });
  }
  const popup = makeWindow();
  let active = true;
  const host = {
    location: new URL("https://kite.example/app/"),
    open(...args) {
      assert.deepEqual(args, ["", "_blank", "popup,width=1024,height=660,resizable=yes"]);
      events.push("open");
      return blockPopup ? null : popup;
    },
    documentPictureInPicture: pip && { requestWindow: opts => pip(popup, opts) },
  };
  const control = createRemoteWindow(host, surface, {
    usable: () => active,
    beforeMove: () => events.push("release"),
    moved: (doc, mode, focus) => {
      events.push([doc === child, mode, focus]);
      moved?.(mode);
    },
    failed: message => events.push(message),
    fallback: () => events.push("inline"),
  });
  return { ...control, owner, popup, surface, child, events, stream, deactivate: () => { active = false; } };
}

test("popup inherits origin, copies only local CSS and preserves the same surface and stream", async () => {
  const f = fixture();
  await f.start("popup");
  assert.equal(f.popup.opener, null);
  assert.equal(f.surface.ownerDocument, f.child);
  assert.equal(f.surface.stream, f.stream);
  assert.deepEqual(f.events.filter(x => x.tag === "link").map(x => x.href), ["https://kite.example/assets/style.css"]);
  f.popup.close();
  assert.equal(f.surface.ownerDocument, f.owner);
  assert.deepEqual(f.events.filter(Array.isArray), [[true, "popup", true], [false, null, true]]);
  assert.equal(f.events.filter(x => x === "release").length, 2);
});

test("Document PiP uses the same interactive surface and explicit restore closes it", async () => {
  const f = fixture({ pip: (win, opts) => {
    assert.deepEqual(opts, { width: 820, height: 520 });
    return Promise.resolve(win);
  } });
  await f.start("pip");
  assert.equal(f.surface.ownerDocument, f.child);
  f.restore();
  assert.equal(f.popup.closed, true);
  assert.equal(f.surface.ownerDocument, f.owner);
  assert.deepEqual(f.events.filter(Array.isArray), [[true, "pip", true], [false, null, false]]);
});

test("blocked popup goes to inline full screen; an unexpected document receives nothing", async () => {
  for (const setup of [{ blockPopup: true }, { crossOrigin: true }]) {
    const f = fixture(setup);
    await f.start("popup");
    assert.equal(f.surface.ownerDocument, f.owner);
    assert.deepEqual(f.events, ["open", "inline"]);
  }
});

test("if the session ends while the Document PiP promise is open, leave the surface in its owner", async () => {
  let resolve;
  const f = fixture({ pip: (win) => new Promise(done => { resolve = () => done(win); }) });
  const pending = f.start("pip");
  f.deactivate();
  f.restore();
  resolve();
  await pending;
  assert.equal(f.surface.ownerDocument, f.owner);
  assert.equal(f.popup.closed, true);
  assert.deepEqual(f.events, []);
});

test("a rejected Document PiP request suggests safe alternatives without opening a tab", async () => {
  const f = fixture({ pip: () => Promise.reject(new Error("activation no longer available")) });
  await f.start("pip");
  assert.equal(f.surface.ownerDocument, f.owner);
  assert.equal(f.events.length, 1);
  assert.match(f.events[0], /分离窗口/);
});
