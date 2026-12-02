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
export function bindInput(video, field, getSession, message) {
  const points = new Map(),
    keys = new Set();
  const emit = (type, p) => getSession()?.input("input." + type, p);
  const position = (x, y) => {
    const p = point(
      video.getBoundingClientRect(),
      video.videoWidth,
      video.videoHeight,
      x,
      y,
    );
    if (p) emit("absolute", p);
    return !!p;
  };
  let start,
    multi = false,
    moved = false,
    previous,
    mouseDown;
  const center = () => {
    const ps = [...points.values()];
    return {
      x: ps.reduce((n, p) => n + p.x, 0) / ps.length,
      y: ps.reduce((n, p) => n + p.y, 0) / ps.length,
    };
  };
  const wheel = (dx, dy) =>
    emit(
      "wheel",
      Object.fromEntries(
        Object.entries({ dx, dy }).map(([k, v]) => [
          k,
          Math.max(-120, Math.min(120, Math.round(v))),
        ]),
      ),
    );
  video.addEventListener("contextmenu", (e) => e.preventDefault());
  video.addEventListener(
    "wheel",
    (e) => {
      e.preventDefault();
      wheel(e.deltaX, e.deltaY);
    },
    { passive: false },
  );
  video.onpointerdown = (e) => {
    if (!getSession()?.active) return;
    video.focus({ preventScroll: true });
    video.play().catch(() => {});
    e.preventDefault();
    video.setPointerCapture(e.pointerId);
    if (e.pointerType === "mouse") {
      if (position(e.clientX, e.clientY)) {
        mouseDown = e.button === 2 ? "right" : "left";
        emit("button", { button: mouseDown, down: true });
      }
      return;
    }
    if (!points.size) {
      start = { x: e.clientX, y: e.clientY };
      moved = false;
      multi = false;
    }
    points.set(e.pointerId, { x: e.clientX, y: e.clientY });
    if (points.size === 2) {
      multi = true;
      previous = center();
      start = previous;
    }
    if (points.size > 2) moved = true;
  };
  video.onpointermove = (e) => {
    if (e.pointerType === "mouse") {
      if (getSession()?.active) position(e.clientX, e.clientY);
      return;
    }
    if (!points.has(e.pointerId)) return;
    points.set(e.pointerId, { x: e.clientX, y: e.clientY });
    if (multi && points.size !== 2) return;
    const now = center();
    if (Math.hypot(now.x - start.x, now.y - start.y) > 6) moved = true;
    if (moved && multi) wheel(previous.x - now.x, previous.y - now.y);
    if (moved && !multi) position(now.x, now.y);
    previous = now;
  };
  video.onpointerup = (e) => {
    if (e.pointerType === "mouse") {
      if (mouseDown) emit("button", { button: mouseDown, down: false });
      mouseDown = null;
      return;
    }
    if (!points.delete(e.pointerId) || points.size) return;
    if (!moved && position(start.x, start.y)) {
      const button = multi ? "right" : "left";
      emit("button", { button, down: true });
      emit("button", { button, down: false });
    }
  };
  const release = () => {
    points.clear();
    keys.clear();
    mouseDown = null;
    emit("state", { keys: [], buttons: [] });
  };
  video.onpointercancel = release;
  window.addEventListener("blur", release);
  document.addEventListener("visibilitychange", () => {
    if (document.hidden) release();
  });
  const key = (usage, down) => emit("key", { usage, down });
  for (const type of ["keydown", "keyup"])
    window.addEventListener(type, (e) => {
      if (
        !getSession()?.active ||
        !getSession().canInput ||
        e.isComposing ||
        e.keyCode === 229 ||
        !e.code
      )
        return;
      if (e.target !== field && e.target.closest?.("button,input,textarea"))
        return;
      const u = usage(e.code);
      if (!u) return;
      e.preventDefault();
      if (type === "keydown" && !e.repeat) {
        keys.add(u);
        key(u, true);
      }
      if (type === "keyup" && keys.delete(u)) key(u, false);
    });
  video.addEventListener("blur", () => {
    if (keys.size) release();
  });
  field.addEventListener("blur", release);
  field.addEventListener("beforeinput", (e) => {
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
  field.oncompositionend = () => queueMicrotask(typeText);
  return release;
}
