import { WINDOW_MAX_CHUNK } from "./session.js";

const MAX_META = 96 * 1024;
const MAX_JPEG = 4 * 1024 * 1024;
const MAX_PIXELS = 12 * 1024 * 1024;
const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", { fatal: true });
const requireValue = (value, message) => { if (!value) throw Error(message); };
const integer = (value) => Number.isSafeInteger(value) && value > 0;
const identifier = (value) => typeof value === "string" && value.length > 0 && value.length <= 128;
const object = (v) => v && typeof v === "object" && !Array.isArray(v);

export function encodeRecord(meta) {
  const text = encoder.encode(JSON.stringify(meta));
  requireValue(text.length > 0 && text.length <= WINDOW_MAX_CHUNK - 8, "应用窗口请求过长");
  const record = new Uint8Array(8 + text.length);
  new DataView(record.buffer).setUint32(0, text.length);
  record.set(text, 8);
  return record;
}

// The host sends an ordered byte stream split independently from record boundaries.
export class WindowRecords {
  constructor(accept) {
    this.accept = accept;
    this.header = new Uint8Array(8);
    this.reset();
  }
  reset() {
    this.at = 0;
    this.body = null;
    this.metaSize = 0;
  }
  push(raw) {
    requireValue(raw instanceof ArrayBuffer && raw.byteLength > 0 &&
      raw.byteLength <= WINDOW_MAX_CHUNK, "无效的应用窗口分片");
    const data = new Uint8Array(raw);
    let offset = 0;
    while (offset < data.length) {
      const target = this.body ?? this.header;
      const n = Math.min(target.length - this.at, data.length - offset);
      target.set(data.subarray(offset, offset + n), this.at);
      this.at += n;
      offset += n;
      if (this.at !== target.length) continue;
      if (!this.body) {
        const view = new DataView(target.buffer);
        const meta = view.getUint32(0), payload = view.getUint32(4);
        requireValue(meta > 0 && meta <= MAX_META && payload <= MAX_JPEG, "应用窗口数据超出限制");
        this.body = new Uint8Array(meta + payload);
        this.metaSize = meta;
        this.at = 0;
      } else {
        const meta = JSON.parse(decoder.decode(target.subarray(0, this.metaSize)));
        const payload = target.subarray(this.metaSize);
        this.reset();
        requireValue(object(meta), "应用窗口消息无效");
        this.accept(meta, payload);
      }
    }
  }
}

// Validate the host JPEG dimensions before asking the platform decoder to allocate pixels.
// The host encodes a normal single-frame JPEG; unknown/truncated marker streams fail closed.
export function jpegSize(data) {
  requireValue(data.length >= 12 && data[0] === 0xff && data[1] === 0xd8, "应用画面不是 JPEG");
  for (let i = 2, segments = 0; i + 3 < data.length && segments < 128; segments++) {
    requireValue(data[i++] === 0xff, "应用画面 JPEG 标记无效");
    while (data[i] === 0xff) i++;
    const mark = data[i++];
    requireValue(mark !== 0xda && mark !== 0xd9 && i + 1 < data.length, "应用画面缺少 JPEG 尺寸");
    const length = data[i] * 256 + data[i + 1];
    requireValue(length >= 2 && i + length <= data.length, "应用画面 JPEG 截断");
    if (mark === 0xc0 || mark === 0xc1 || mark === 0xc2) {
      requireValue(length >= 8 && data[i + 2] === 8, "应用画面色深无效");
      const height = data[i + 3] * 256 + data[i + 4];
      const width = data[i + 5] * 256 + data[i + 6];
      requireValue(width > 0 && height > 0 && width <= 8192 && height <= 8192 &&
        width * height <= MAX_PIXELS, "应用画面尺寸超出限制");
      return { width, height };
    }
    i += length;
  }
  throw Error("应用画面缺少 JPEG 尺寸");
}

// Match object-fit: contain. A letterbox pixel is never projected onto a window.
export function frameViewport(rect, frame, clientX, clientY) {
  const values = [rect.left, rect.top, rect.width, rect.height, frame.width, frame.height, clientX, clientY];
  if (!values.every(Number.isFinite) || rect.width <= 0 || rect.height <= 0 ||
      frame.width <= 0 || frame.height <= 0) return null;
  const scale = Math.min(rect.width / frame.width, rect.height / frame.height);
  const w = frame.width * scale, h = frame.height * scale;
  const x = clientX - rect.left - (rect.width - w) / 2;
  const y = clientY - rect.top - (rect.height - h) / 2;
  if (x < 0 || y < 0 || x >= w || y >= h) return null;
  return { viewport: { x: 0, y: 0, w, h }, x, y };
}

export class AppWindows {
  constructor({ send, decode, show, clear, update, fail, authorized = () => false, controls = () => {} }) {
    Object.assign(this, { send, decode, show, clear, update, fail, authorized, controls });
    this.serial = 0;
    this.closed = false;
    this.windows = new Map();
    this.records = new WindowRecords((meta, payload) => this.record(meta, payload));
  }
  receive(raw) {
    if (!this.closed) this.records.push(raw);
  }
  changes(message) {
    this.update([...this.windows.values()], Boolean(this.binding || this.pending), message);
  }
  request(method, params) {
    this.send(encodeRecord({
      type: "request", epoch: this.epoch, serial: ++this.serial, command: { method, params },
    }));
    return this.serial;
  }
  attach(id) {
    requireValue(!this.closed && this.windows.has(id) && !this.binding && !this.pending,
      "请选择对方已共享的应用窗口");
    const serial = this.request("seamless.window.attach", { window_id: id });
    this.pending = { serial, id };
    this.deadline = setTimeout(() => {
      if (this.pending?.serial === serial) this.fail(Error("等待应用窗口授权超时"));
    }, 8000);
    this.changes("正在打开选中的应用窗口");
  }
  detach() {
    if (!this.binding || this.closed) return;
    const { window_id, lease } = this.binding;
    this.clearBinding();
    this.request("seamless.window.detach", { window_id, lease });
    this.changes("请选择对方已共享的应用窗口");
  }
  capable(action) {
    return Boolean(!this.closed && this.authorized() && this.binding?.confirmed && this.painted &&
      this.windowControl?.has(action));
  }
  notifyControls(message = "") {
    this.controls({
      press: this.capable("press"),
      scroll: this.capable("scroll"),
      text: this.capable("type") && Boolean(this.selection),
      backspace: this.capable("backspace") && Boolean(this.selection),
      busy: Boolean(this.operation),
      message,
    });
  }
  clearControl() {
    this.selection = null;
    this.operation = null;
    clearTimeout(this.operationTimer);
    this.notifyControls();
  }
  controlCall(method, params, stamp) {
    requireValue(!this.operation, "上一项窗口操作尚未完成");
    const serial = this.request(method, params);
    this.operation = { serial, binding: this.binding, stamp, press: params.action.kind === "press" };
    this.operationTimer = setTimeout(() => {
      if (this.operation?.serial !== serial) return;
      this.clearControl();
      this.notifyControls("窗口未确认操作，请重新点选目标");
    }, 4000);
    this.notifyControls();
  }
  touch(kind, at, viewport, delta) {
    if (!["press", "scroll"].includes(kind) || !this.capable(kind) ||
      at !== this.painted || !viewport || this.operation) return false;
    if (kind === "scroll" && (!Array.isArray(delta) || !delta.every(Number.isFinite))) return false;
    const action = kind === "scroll" ? {
      kind, dx: Math.max(-12, Math.min(12, delta[0])), dy: Math.max(-12, Math.min(12, delta[1])),
    } : { kind };
    if (kind === "press") this.selection = null;
    this.controlCall("seamless.window.background", {
      frame: at, ...viewport, seq: this.serial + 1, action,
    }, at);
    return true;
  }
  text(kind, text) {
    requireValue(["type", "backspace"].includes(kind) && this.capable(kind) && this.selection &&
      !this.operation && this.selection.binding === this.binding && this.selection.stamp === this.painted,
      "请先点选应用中的文本框，并等待被控端确认");
    const action = { kind };
    if (kind === "type") {
      requireValue(typeof text === "string" && text.length > 0 && text.length <= 4096 &&
        !text.includes("\0") && encoder.encode(text).length <= 4096, "文字最多 4096 字节");
      action.text = text;
    }
    this.controlCall("seamless.window.key", {
      window_id: this.binding.window_id, lease: this.binding.lease, seq: this.selection.seq, action,
    }, this.painted);
  }
  controlReply(meta) {
    const operation = this.operation;
    if (!operation || meta.serial !== operation.serial || meta.epoch !== this.epoch) return false;
    this.operation = null;
    clearTimeout(this.operationTimer);
    if (operation.binding !== this.binding || operation.stamp !== this.painted ||
        !this.authorized() || !this.windowControl?.size) {
      this.clearControl();
      return true;
    }
    if (meta.error != null || meta.result?.kind !== "applied") {
      this.selection = null;
      this.notifyControls("被控端未执行这次操作，请根据当前画面重新点选");
      return true;
    }
    if (operation.press && this.capable("press")) {
      this.selection = { seq: operation.serial, binding: this.binding, stamp: this.painted };
    }
    this.notifyControls();
    return true;
  }
  clearBinding() {
    const hadWindow = this.binding || this.pending;
    this.binding = null;
    this.painted = null;
    this.windowControl = null;
    this.clearControl();
    this.pending = null;
    clearTimeout(this.deadline);
    if (hadWindow) this.clear();
  }
  close() {
    this.closed = true;
    this.windows.clear();
    this.records.reset();
    this.clearBinding();
  }
  state(status) {
    requireValue(object(status) && typeof status.enabled === "boolean" &&
      identifier(status.epoch) && Array.isArray(status.windows) && status.windows.length <= 128 &&
      object(status.bindings), "应用共享状态无效");
    const next = new Map();
    if (status.enabled) for (const win of status.windows) {
      requireValue(object(win) && identifier(win.window_id) && !next.has(win.window_id) &&
        typeof win.title === "string" && typeof win.app_name === "string", "应用共享目录无效");
      next.set(win.window_id, {
        id: win.window_id, title: win.title.slice(0, 160), app: win.app_name.slice(0, 80),
        actions: new Set(Array.isArray(win.background_actions)
          ? win.background_actions.filter(value => ["press", "scroll", "type", "backspace"].includes(value)) : []),
      });
    }
    this.windows = next;
    if (this.epoch !== status.epoch || !status.enabled ||
      (this.pending && !next.has(this.pending.id)) ||
      (this.binding && (!next.has(this.binding.window_id) ||
        !Object.hasOwn(status.bindings, this.binding.window_id) ||
        status.bindings[this.binding.window_id] !== this.binding.lease))) {
      this.clearBinding();
    } else if (this.binding) {
      this.binding.confirmed = true;
      const old = this.windowControl;
      const advertised = status.control === true && status.background_actions?.supported === true &&
        status.background_actions?.accessibility === true && this.authorized();
      this.windowControl = advertised ? next.get(this.binding.window_id).actions : null;
      if (!this.windowControl || (old && [...old].some(action => !this.windowControl.has(action)))) {
        this.clearControl();
      } else {
        this.notifyControls();
      }
    }
    this.epoch = status.epoch;
    this.changes(!status.enabled ? "被控端未开启应用分享" :
      next.size ? "请选择对方已共享的应用窗口" : "对方没有可用的已共享窗口");
  }
  reply(meta) {
    if (this.controlReply(meta)) return;
    const pending = this.pending;
    if (!pending || meta.serial !== pending.serial || meta.epoch !== this.epoch) return;
    this.pending = null;
    clearTimeout(this.deadline);
    if (meta.error != null) {
      this.changes("被控端没有打开该窗口，请刷新共享范围后重试");
      return;
    }
    const { binding } = meta.result ?? {};
    requireValue(meta.result?.kind === "attached" && object(binding) && binding.window_id === pending.id &&
      integer(binding.lease) && this.windows.has(pending.id), "应用窗口授权不匹配");
    this.binding = { window_id: binding.window_id, lease: binding.lease, confirmed: false, geometry: 0 };
    this.changes("正在等待独立窗口首帧");
  }
  ack(epoch) {
    if (!this.closed) this.send(encodeRecord({ type: "ack", epoch }));
  }
  async frame(meta, payload) {
    requireValue(identifier(meta.epoch) && object(meta.header) && payload.length > 0, "应用画面无效");
    const h = meta.header, b = this.binding;
    if (meta.epoch !== this.epoch || !b?.confirmed || h.window_id !== b.window_id || h.lease !== b.lease) {
      this.ack(meta.epoch);
      return;
    }
    requireValue(!this.decoding, "应用画面发送未等待确认");
    requireValue(integer(h.geometry), "应用画面版本无效");
    if (h.geometry < b.geometry) {
      this.ack(meta.epoch);
      return;
    }
    const size = jpegSize(payload);
    requireValue(h.width === size.width && h.height === size.height, "应用画面尺寸不匹配");
    this.decoding = true;
    try {
      const decoded = await this.decode(payload);
      try {
        if (!this.closed && this.binding === b && meta.epoch === this.epoch) {
          requireValue(decoded.width === size.width && decoded.height === size.height, "应用画面解码尺寸不匹配");
          b.geometry = h.geometry;
          this.show(decoded);
          if (this.closed || this.binding !== b) return;
          if (this.painted?.geometry !== h.geometry || this.painted.width !== h.width ||
              this.painted.height !== h.height) {
            // Retain only the exact painted dimensions/stamp, not arbitrary host fields.
            this.painted = Object.freeze({ window_id: b.window_id, lease: b.lease,
              geometry: h.geometry, width: h.width, height: h.height });
            this.clearControl();
          }
        }
      } finally {
        decoded.close?.();
      }
    } finally {
      this.decoding = false;
    }
    this.ack(meta.epoch);
  }
  record(meta, payload) {
    if (meta.type === "frame") {
      void this.frame(meta, payload).catch((error) => { if (!this.closed) this.fail(error); });
      return;
    }
    requireValue(payload.length === 0, "非画面消息包含未知数据");
    if (meta.type === "state") this.state(meta.status);
    else if (meta.type === "reply") this.reply(meta);
    else throw Error("未知的应用窗口消息");
  }
}
