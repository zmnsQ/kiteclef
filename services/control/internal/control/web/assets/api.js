import {
  withSessionLock,
  pendingSignout,
  acknowledgeSignout,
} from "./session-lock.js";
import { id, identityFor, sign } from "./identity.js";
export class Api {
  tokens = null;
  refreshTask = null;
  constructor() {
    this.abort = new AbortController();
  }
  stop() {
    this.abort.abort();
    this.tokens = null;
    this.legacyRefresh = null;
  }
  async finishSignout() {
    if (!pendingSignout()) return;
    await withSessionLock(this.abort.signal, async () => {
      const intent = pendingSignout();
      if (!intent) return;
      const body = { forget_device: intent.startsWith("forget:") };
      if (this.legacyRefresh) body.refresh_token = this.legacyRefresh;
      try {
        await this.call("auth/logout", body, { auth: false, locked: true });
      } catch (e) {
        if (e.status !== 404) throw e;
      }
      acknowledgeSignout(intent);
    });
  }
  renew() {
    if (!this.refreshTask) {
      const body = this.legacyRefresh
        ? { refresh_token: this.legacyRefresh }
        : {};
      this.refreshTask = this.call("auth/refresh", body, { auth: false })
        .then((tokens) => this.install(tokens))
        .finally(() => {
          this.refreshTask = null;
        });
    }
    return this.refreshTask;
  }
  async call(
    path,
    body,
    {
      auth = true,
      idem = false,
      method = body ? "POST" : "GET",
      locked = false,
    } = {},
  ) {
    if (auth && this.tokens && Date.now() >= this.expires - 15000)
      await this.renew();
    const cookie = [
      "auth/refresh",
      "auth/login",
      "auth/register",
      "auth/login/verify",
      "auth/logout",
    ].includes(path);
    const headers = { Accept: "application/json" };
    if (auth) {
      if (!this.tokens) throw Error("请重新登录");
      headers.Authorization = "Bearer " + this.tokens.access_token;
    }
    if (body) headers["Content-Type"] = "application/json";
    if (idem) headers["Idempotency-Key"] = id();
    if (cookie) headers["X-Kiteclef-Auth"] = "1";
    const send = async () => {
      const timeout = new AbortController();
      const stop = () => timeout.abort();
      const timer = cookie ? setTimeout(stop, 20000) : null;
      this.abort.signal.addEventListener("abort", stop, { once: true });
      if (this.abort.signal.aborted) stop();
      try {
        const r = await fetch("/v1/" + path, {
          method,
          headers,
          body: body && JSON.stringify(body),
          cache: "no-store",
          keepalive: path === "auth/logout",
          credentials: cookie ? "same-origin" : "omit",
          referrerPolicy: cookie ? "strict-origin" : "no-referrer",
          redirect: "error",
          signal: timeout.signal,
        });
        if (r.status === 204) return null;
        const data = await r.json();
        if (!r.ok)
          throw Object.assign(
            Error(
              {
                UNAUTHENTICATED: "登录或设备身份验证失败",
                FORBIDDEN: "未获授权",
                DEVICE_OFFLINE: "设备已离线",
                NOT_FOUND: "未找到设备或协助码",
                RATE_LIMITED: "请求过于频繁，请稍后再试",
                CONFLICT: "请求冲突，请刷新",
              }[data.code] ||
                data.code ||
                "服务不可用",
            ),
            { code: data.code, retryAfter: data.retry_after, status: r.status },
          );
        return data;
      } finally {
        clearTimeout(timer);
        this.abort.signal.removeEventListener("abort", stop);
      }
    };
    return cookie && !locked
      ? withSessionLock(this.abort.signal, send)
      : send();
  }
  install(tokens) {
    if (this.abort.signal.aborted)
      throw new DOMException("Aborted", "AbortError");
    const account = tokens.account_id ?? tokens.user?.id;
    const access = tokens.access_token ?? tokens.token;
    const expires = Number.isFinite(tokens.expires_in)
      ? Date.now() + tokens.expires_in * 1000
      : Date.parse(tokens.expires_at);
    if (!account || !access || !Number.isFinite(expires))
      throw Error("无效的登录响应");
    if (this.tokens && this.tokens.account_id !== account) {
      throw Object.assign(Error("账号已切换"), { code: "ACCOUNT_CHANGED" });
    }
    this.email = tokens.user?.email;
    this.legacyRefresh = tokens.refresh_expires_at
      ? null
      : tokens.refresh_token;
    this.tokens = { account_id: account, access_token: access };
    this.expires = expires;
  }
  async login(email, password) {
    const response = await this.call(
      "auth/login",
      { email, password },
      { auth: false },
    );
    if (response.mfa_required) return response;
    this.install(response);
  }
  async prepareDevice() {
    this.identity = await identityFor(this.tokens.account_id);
    const i = this.identity;
    let device;
    try {
      device = await this.call("devices/" + i.id);
    } catch (e) {
      if (e.code !== "NOT_FOUND") throw e;
      const proof = await this.proof("register");
      const ua = navigator.userAgent;
      const platform =
        /iPhone|iPad|iPod/.test(ua) ||
        (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1)
          ? "ios"
          : /Android/.test(ua)
            ? "android"
            : /Windows/.test(ua)
              ? "windows"
              : /Mac/.test(ua)
                ? "macos"
                : "linux";
      try {
        device = await this.call(
          "devices",
          {
            device_id: i.id,
            display_name: "筝序网页端",
            platform,
            public_key: i.publicKey,
            ...proof,
          },
          { idem: true },
        );
      } catch (e) {
        if (e.code !== "CONFLICT") throw e;
        device = await this.call("devices/" + i.id);
      }
    }
    if (
      device.revoked ||
      device.device_id !== i.id ||
      device.account_id !== this.tokens.account_id ||
      device.public_key !== i.publicKey ||
      device.key_version !== i.version
    )
      throw Error("浏览器设备身份不匹配");
  }
  async proof(purpose) {
    const i = this.identity;
    const challenge = await this.call("devices/challenges", {
      purpose,
      device_id: i.id,
    });
    if (
      challenge.device_id !== i.id ||
      challenge.account_id !== this.tokens.account_id ||
      challenge.purpose !== purpose ||
      !(Date.parse(challenge.expires_at) > Date.now())
    )
      throw Error("设备验证请求无效");
    return {
      challenge_id: challenge.challenge_id,
      proof: await sign(i, "device", { challenge, public_key: i.publicKey }),
    };
  }
  async devices() {
    const list = [],
      cursors = new Set();
    let cursor = "";
    do {
      const d = await this.call(
        "devices?limit=100" +
          (cursor ? "&cursor=" + encodeURIComponent(cursor) : ""),
      );
      list.push(...d.devices);
      cursor = d.next_cursor;
      if (cursor && cursors.has(cursor)) throw Error("设备目录游标重复");
      cursors.add(cursor);
    } while (cursor);
    return list;
  }
  async signalTicket() {
    return this.call(
      "devices/" + this.identity.id + "/signal-tickets",
      await this.proof("socket"),
    );
  }
  redeem(code) {
    return this.call(
      "access-codes/redeem",
      { code, viewer_device_id: this.identity.id },
      { idem: true },
    );
  }
}
export class Signals {
  pending = new Map();
  constructor(api) {
    this.api = api;
  }
  async open() {
    const { ticket } = await this.api.signalTicket();
    const url = new URL("/web/signal", location.href);
    url.protocol = location.protocol === "https:" ? "wss:" : "ws:";
    const ws = (this.ws = new WebSocket(url, ["rd.v1", "rd.ticket." + ticket]));
    ws.onmessage = (e) => this.receive(e.data);
    ws.onclose = (event) => {
      this.stop();
      this.onclose?.(event);
    };
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        ws.close();
        reject(Error("信令连接超时"));
      }, 12000);
      ws.onopen = () => {
        clearTimeout(timer);
        ws.protocol === "rd.v1" ? resolve() : reject(Error("信令版本不匹配"));
      };
      ws.onerror = () => {
        clearTimeout(timer);
        reject(Error("无法连接信令服务"));
      };
    });
    this.heartbeat = setInterval(
      () =>
        this.server("heartbeat", { wake_targets: [] }).catch(() => ws.close()),
      15000,
    );
  }
  stop() {
    clearInterval(this.heartbeat);
    for (const p of this.pending.values()) p.reject(Error("信令已断开"));
    this.pending.clear();
    if (this.ws && this.ws.readyState < 2) this.ws.close();
  }
  receive(wire) {
    if (typeof wire !== "string" || wire.length > 262144)
      return this.ws.close();
    try {
      const f = JSON.parse(wire);
      if (f.v !== 1 || f.to !== this.api.identity.id) return;
      if (f.from !== "server") {
        this.onpeer?.(f);
        return;
      }
      const p = this.pending.get(f.payload?.request_id);
      if (!p) {
        if (f.type === "presence") this.onpresence?.(f.payload);
        return;
      }
      if (f.type === "error") p.reject(Error(f.payload.code));
      else if (
        f.type === p.reply &&
        f.sid === p.frame.sid &&
        f.generation === p.frame.generation
      )
        p.resolve(f);
      else if (f.type === "ack" && p.reply === "ack") p.resolve(f);
      else p.reject(Error("信令回执不匹配"));
    } catch {
      this.ws.close();
    }
  }
  request(frame, reply = "ack") {
    if (this.ws?.readyState !== WebSocket.OPEN)
      return Promise.reject(Error("信令未就绪"));
    return new Promise((resolve, reject) => {
      const finish = (fn) => (value) => {
        clearTimeout(timer);
        this.pending.delete(frame.id);
        fn(value);
      };
      const timer = setTimeout(
        () => finish(reject)(Error("信令请求超时")),
        12000,
      );
      this.pending.set(frame.id, {
        resolve: finish(resolve),
        reject: finish(reject),
        reply,
        frame,
      });
      try {
        this.ws.send(JSON.stringify(frame));
      } catch (e) {
        finish(reject)(e);
      }
    });
  }
  server(type, payload, scope = {}, reply = "ack") {
    return this.request(
      {
        v: 1,
        id: id(),
        from: this.api.identity.id,
        to: "server",
        type,
        payload,
        ...scope,
      },
      reply,
    );
  }
}
