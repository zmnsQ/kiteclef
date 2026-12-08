// Absolute coordinates refer to the picture, excluding the object-fit letterbox.
export function point(rect, width, height, x, y) {
  if (!width || !height || !rect.width || !rect.height) return null;
  const scale = Math.min(rect.width / width, rect.height / height),
    w = width * scale,
    h = height * scale;
  const px = (x - rect.left - (rect.width - w) / 2) / w,
    py = (y - rect.top - (rect.height - h) / 2) / h;
  return px >= 0 && px <= 1 && py >= 0 && py <= 1 ? { x: px, y: py } : null;
}
const symbols = ["-=[]\\;'\u0060,./", '_+{}|:"~<>?'];
const usages = [45, 46, 47, 48, 49, 51, 52, 53, 54, 55, 56];
export function keyFor(char) {
  if (/^[a-z]$/i.test(char))
    return [
      4 + char.toLowerCase().charCodeAt(0) - 97,
      char !== char.toLowerCase(),
    ];
  const n = "1234567890".indexOf(char),
    sh = "!@#$%^&*()".indexOf(char);
  if (char && (n >= 0 || sh >= 0)) return [30 + (n >= 0 ? n : sh), sh >= 0];
  if (char === " " || char === "\n" || char === "\t")
    return [{ " ": 44, "\n": 40, "\t": 43 }[char], false];
  for (let i = 0; i < 2; i++) {
    const j = symbols[i].indexOf(char);
    if (j >= 0) return [usages[j], i === 1];
  }
  return null;
}
const codes = {
  Enter: 40,
  Escape: 41,
  Backspace: 42,
  Tab: 43,
  Space: 44,
  Minus: 45,
  Equal: 46,
  BracketLeft: 47,
  BracketRight: 48,
  Backslash: 49,
  Semicolon: 51,
  Quote: 52,
  Backquote: 53,
  Comma: 54,
  Period: 55,
  Slash: 56,
  CapsLock: 57,
  Insert: 73,
  Home: 74,
  PageUp: 75,
  Delete: 76,
  End: 77,
  PageDown: 78,
  ArrowRight: 79,
  ArrowLeft: 80,
  ArrowDown: 81,
  ArrowUp: 82,
  ControlLeft: 224,
  ShiftLeft: 225,
  AltLeft: 226,
  MetaLeft: 227,
  ControlRight: 228,
  ShiftRight: 229,
  AltRight: 230,
  MetaRight: 231,
};
function usage(code) {
  if (/^Key[A-Z]$/.test(code)) return code.charCodeAt(3) - 61;
  if (/^Digit[0-9]$/.test(code)) return 30 + "1234567890".indexOf(code[5]);
  if (/^F([1-9]|1[0-2])$/.test(code)) return 57 + Number(code.slice(1));
  return codes[code];
}
export function bindInput(
  video,
  field,
  getSession,
  message,
  { onContact } = {},
) {
  const points = new Map(),
    keys = new Set(),
    mouseButtons = new Set();
  const buttons = ["left", "middle", "right", "back", "forward"];
  let mode = "direct",
    owner,
    epoch,
    mousePointer = null;
  let start, last, multi, moved, cancelled, drag, tapPosition;
  let validTap = true;
  const fingerStarts = new Map();
  let wheelX = 0,
    wheelY = 0,
    contactVisible = false;
  function contact(p) {
    if (p || contactVisible) onContact?.(p);
    contactVisible = !!p;
  }
  function clearContacts() {
    points.clear();
    fingerStarts.clear();
    keys.clear();
    mouseButtons.clear();
    mousePointer = null;
    start = last = tapPosition = null;
    multi = moved = cancelled = drag = false;
    wheelX = wheelY = 0;
    field.value = "";
    contact(null);
  }
  function session() {
    const next = getSession();
    if (
      next !== owner ||
      next?.epoch !== epoch ||
      !next?.active ||
      !next.canInput ||
      next.ended
    ) {
      clearContacts();
      owner = next;
      epoch = next?.epoch;
    }
    return next?.active && next.canInput && !next.ended ? next : null;
  }
  const emit = (type, p) => session()?.input("input." + type, p);
  function release() {
    const previous = owner,
      generation = epoch,
      current = session();
    clearContacts();
    if (current && previous === current && generation === current.epoch)
      current.input("input.state", { keys: [], buttons: [] });
  }
  function setMode(next) {
    if (next !== "direct" && next !== "trackpad")
      throw new RangeError("Invalid touch mode");
    if (mode !== next) {
      release();
      mode = next;
    }
  }
  const hit = (p) =>
    point(
      video.getBoundingClientRect(),
      video.videoWidth,
      video.videoHeight,
      p.x,
      p.y,
    );
  const xy = (e) => ({ x: e.clientX, y: e.clientY });
  const distance = (a, b) => Math.hypot(a.x - b.x, a.y - b.y);
  const button = (name, down) => emit("button", { button: name, down });
  function mouseState(mask) {
    // Pointer Events report extra buttons in a chord via pointermove.
    for (const [index, bit] of [1, 4, 2, 8, 16].entries()) {
      const name = buttons[index],
        pressed = (mask & bit) !== 0;
      if (mouseButtons.has(name) === pressed) continue;
      if (pressed) mouseButtons.add(name);
      else mouseButtons.delete(name);
      button(name, pressed);
    }
  }
  const absolute = (p) => {
    const pos = hit(p);
    if (pos) emit("absolute", pos);
    return !!pos;
  };
  function center() {
    const [a, b] = points.values();
    return { x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 };
  }
  function wheel(dx, dy) {
    // The host expects whole scroll lines. Preserve sub-line gestures.
    wheelX += dx;
    wheelY += dy;
    const lines = (v) => Math.max(-120, Math.min(120, Math.trunc(v)));
    const x = lines(wheelX),
      y = lines(wheelY);
    wheelX -= Math.trunc(wheelX);
    wheelY -= Math.trunc(wheelY);
    if (x || y) emit("wheel", { dx: x, dy: y });
  }
  video.addEventListener("contextmenu", (e) => e.preventDefault());
  video.addEventListener(
    "wheel",
    (e) => {
      if (!session()) return;
      e.preventDefault();
      const units = e.deltaMode === 1 ? 1 : e.deltaMode === 2 ? 20 : 1 / 24;
      wheel(e.deltaX * units, e.deltaY * units);
    },
    { passive: false },
  );
  video.onpointerdown = (e) => {
    const peer = getSession();
    if (!peer || peer.ended || (!peer.active && !video.srcObject)) return;
    // Safari can require a user gesture to begin playback even for view-only sessions.
    video.play().catch(() => {});
    if (!session()) return;
    const p = xy(e);
    if (mode === "direct" && !hit(p)) return;
    video.focus({ preventScroll: true });
    e.preventDefault();
    video.setPointerCapture(e.pointerId);
    if (e.pointerType === "mouse") {
      if (absolute(p)) {
        mousePointer = e.pointerId;
        mouseState(e.buttons);
      }
      return;
    }
    points.set(e.pointerId, p);
    fingerStarts.set(e.pointerId, p);
    if (points.size === 1) {
      start = last = tapPosition = p;
      if (mode === "trackpad") contact(p);
      multi = moved = cancelled = drag = false;
      validTap = true;
    } else if (points.size === 2 && !multi) {
      contact(null);
      if (drag) button("left", false);
      drag = false;
      multi = true;
      // A second finger after a drag must not turn the drag into a right click.
      start = last = tapPosition = center();
      wheelX = wheelY = 0;
    } else {
      cancelled = true;
    }
  };
  video.onpointermove = (e) => {
    const current = session();
    if (!current) return;
    const p = xy(e);
    if (e.pointerType === "mouse") {
      absolute(p);
      if (e.pointerId === mousePointer) mouseState(e.buttons);
      return;
    }
    const previous = points.get(e.pointerId);
    if (!previous || cancelled) return;
    if (distance(fingerStarts.get(e.pointerId), p) > 6) validTap = false;
    points.set(e.pointerId, p);
    if (!multi && mode === "trackpad") contact(p);
    if (multi && points.size !== 2) return;
    const now = multi ? center() : p;
    if (!moved && distance(start, now) <= 6) return;
    if (!moved && multi && mode === "direct" && !absolute(start)) return;
    moved = true;
    if (multi) {
      wheel((last.x - now.x) / 24, (last.y - now.y) / 24);
    } else if (mode === "direct") {
      if (!drag && absolute(start)) {
        drag = true;
        button("left", true);
      }
      absolute(now);
    } else {
      const box = video.getBoundingClientRect();
      const scale = Math.min(
        box.width / video.videoWidth,
        box.height / video.videoHeight,
      );
      if (Number.isFinite(scale) && scale > 0) {
        current.move((now.x - last.x) / scale, (now.y - last.y) / scale);
      }
    }
    last = now;
  };
  video.onpointerup = (e) => {
    if (!session()) return;
    if (e.pointerType === "mouse") {
      if (e.pointerId === mousePointer) {
        mouseState(0);
        mousePointer = null;
      }
      return;
    }
    if (!points.has(e.pointerId)) return;
    // Some browsers coalesce the final move into pointerup.
    if (!multi && !cancelled && distance(points.get(e.pointerId), xy(e)) > 0) {
      video.onpointermove(e);
    }
    if (distance(fingerStarts.get(e.pointerId), xy(e)) > 6) validTap = false;
    fingerStarts.delete(e.pointerId);
    points.delete(e.pointerId);
    contact(null);
    if (points.size) return;
    if (drag) button("left", false);
    else if (
      !cancelled &&
      validTap &&
      !moved &&
      (mode === "trackpad" || absolute(multi ? tapPosition : xy(e)))
    ) {
      const name = multi ? "right" : "left";
      button(name, true);
      button(name, false);
    }
    drag = false;
  };
  video.onpointercancel = (e) => {
    if (points.has(e.pointerId) || e.pointerId === mousePointer) release();
  };
  video.addEventListener("lostpointercapture", (e) => {
    // Normal touch pointerup also releases capture. Keep the other finger alive.
    if (points.has(e.pointerId) || e.pointerId === mousePointer) release();
  });
  const key = (usage, down) => emit("key", { usage, down });
  const onKey = (e) => {
    if (!session() || e.isComposing || e.keyCode === 229 || !e.code) return;
    if (e.target !== field && e.target.closest?.("button,input,textarea"))
      return;
    const u = usage(e.code);
    if (!u) return;
    e.preventDefault();
    if (e.type === "keydown" && !e.repeat) {
      keys.add(u);
      key(u, true);
    }
    if (e.type === "keyup" && keys.delete(u)) key(u, false);
  };
  const blurEvents = ["blur", "pagehide"], keyEvents = ["keydown", "keyup"];
  let boundDoc;
  const onVisibility = () => { if (boundDoc.hidden) release(); };
  function setDocument(next) {
    if (boundDoc === next) return;
    if (boundDoc) {
      release();
      for (const event of blurEvents) (boundDoc.defaultView ?? window).removeEventListener(event, release);
      for (const event of keyEvents) (boundDoc.defaultView ?? window).removeEventListener(event, onKey);
      boundDoc.removeEventListener("visibilitychange", onVisibility);
    }
    boundDoc = next;
    for (const event of blurEvents) (boundDoc.defaultView ?? window).addEventListener(event, release);
    for (const event of keyEvents) (boundDoc.defaultView ?? window).addEventListener(event, onKey);
    boundDoc.addEventListener("visibilitychange", onVisibility);
  }
  setDocument(video.ownerDocument ?? document);
  video.addEventListener("blur", () => {
    if (keys.size || mouseButtons.size || points.size) release();
  });
  field.addEventListener("focus", session);
  field.addEventListener("blur", release);
  field.addEventListener("beforeinput", (e) => {
    if (!session()) return;
    const special = {
      deleteContentBackward: 42,
      deleteContentForward: 76,
      insertLineBreak: 40,
      insertParagraph: 40,
    }[e.inputType];
    if (special && e.cancelable) {
      e.preventDefault();
      key(special, true);
      key(special, false);
    }
  });
  function typeText() {
    if (!session()) return;
    const chars = Array.from(field.value);
    field.value = "";
    if (chars.length > 1024 || chars.some((c) => !keyFor(c))) {
      message("当前远程键盘支持英文、数字及常用符号。");
      return;
    }
    for (const c of chars) {
      const [u, shift] = keyFor(c);
      if (shift) key(225, true);
      key(u, true);
      key(u, false);
      if (shift) key(225, false);
    }
  }
  field.oninput = (e) => {
    if (!e.isComposing) typeText();
  };
  field.oncompositionend = () => {
    const current = session(),
      grant = epoch;
    queueMicrotask(() => {
      if (current && session() === current && grant === epoch) typeText();
    });
  };
  return { release, setMode, setDocument };
}
