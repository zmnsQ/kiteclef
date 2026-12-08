import { rememberSignout, pendingSignout } from "./session-lock.js";
import { hashBytes } from "./identity.js";
import { Api, Signals } from "./api.js";
import { Registration } from "./registration.js";
import { Session } from "./session.js";
import { bindInput } from "./input.js";

import { createRemoteWindow } from "./remote-window.js";

const remote = document.getElementById("remote");
const $ = (id) => document.getElementById(id) ??
  (id === "remote" ? remote : remote.querySelector("#" + id));
const el = (tag, text, cls) => {
  const n = document.createElement(tag);
  if (text) n.textContent = text;
  if (cls) n.className = cls;
  return n;
};
const note = (text) => {
  const remote = !$("remote").hidden;
  $("notice").textContent = signup || remote ? "" : (text ?? "");
  $("remoteNotice").textContent = remote ? (text ?? "") : "";
  $("registrationNotice").textContent = signup ? (text ?? "") : "";
};
let api,
  signals,
  current,
  signup = null,
  loading = false,
  listing = 0,
  connecting = false;
let installDismissed = false;
try {
  installDismissed = localStorage.getItem("kiteclef-install-dismissed") === "1";
} catch {}
const standalone = matchMedia("(display-mode: standalone)");
function updateInstall() {
  const ua = navigator.userAgent;
  const apple =
    /iPhone|iPad|iPod/.test(ua) ||
    (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1);
  const safari = /Safari\//.test(ua) && !/CriOS|FxiOS|EdgiOS|OPiOS/.test(ua);
  $("install").hidden = !(
    apple &&
    safari &&
    !standalone.matches &&
    !navigator.standalone &&
    !installDismissed &&
    $("remote").hidden
  );
}
standalone.addEventListener?.("change", updateInstall);
$("dismiss").onclick = () => {
  installDismissed = true;
  try {
    localStorage.setItem("kiteclef-install-dismissed", "1");
  } catch {}
  updateInstall();
};
function page(name) {
  if (name !== "remote") { remoteWindow.restore(); leaveImmersive(); }
  setTools(false);
  $("hudDetails").open = false;
  $("remoteNotice").textContent = "";
  for (const id of ["auth", "home", "remote"]) $(id).hidden = id !== name;
  $("logout").hidden = name !== "home";
  if (name === "remote" && matchMedia("(pointer: coarse)").matches) showImmersive(true);
  updateInstall();
  window.scrollTo(0, 0);
}
function guarded(fn) {
  return async (e) => {
    e?.preventDefault();
    try {
      await fn(e);
    } catch (err) {
      note(err.message);
    }
  };
}
const hudLabels = {
  path: "连接方式",
  encode: "编码延迟",
  network: "网络 RTT",
  decode: "解码延迟",
  fps: "帧率",
  size: "分辨率",
};
for (const [id, label] of Object.entries(hudLabels)) {
  const box = el("div"),
    value = el("dd", "—");
  value.id = "hud-" + id;
  box.append(el("dt", label), value);
  $("hud").append(box);
}
function hud(s = {}) {
  const ms = (n) => (Number.isFinite(n) ? n.toFixed(1) + " ms" : "—");
  const values = {
    path: { lan: "LAN", p2p: "P2P", relay: "Relay" }[s.path] || "—",
    encode: ms(s.encode_ms),
    network: ms(s.network_ms),
    decode: ms(s.decode_ms),
    fps: Number.isFinite(s.fps) ? Math.round(s.fps) + " FPS" : "—",
    size: s.width > 0 && s.height > 0 ? s.width + " × " + s.height : "—",
  };
  for (const [id, value] of Object.entries(values))
    $("hud-" + id).textContent = value;
}
function permissions(enabled) {
  for (const id of ["keyboard", "modeTrackpad", "modeDirect"]) $(id).disabled = !enabled;
  if (!enabled) {
    release();
    $("typing").blur();
    $("typing").hidden = true;
  }
}
function showContact(point) {
  const cursor = $("touchCursor");
  cursor.hidden = !point;
  if (point) {
    const box = cursor.parentElement.getBoundingClientRect();
    cursor.style.left = (point.x - box.left) + "px";
    cursor.style.top = (point.y - box.top) + "px";
  }
}
const {release, setMode, setDocument} = bindInput($("video"), $("typing"), () => current, note, {onContact: showContact});
function chooseMode(mode, remember = true) {
  setMode(mode);
  $("modeDirect").setAttribute("aria-pressed", String(mode === "direct"));
  $("modeTrackpad").setAttribute("aria-pressed", String(mode === "trackpad"));
  if (remember) {
    try { localStorage.setItem("kiteclef-touch-mode", mode); } catch {}
    setTools(false);
  }
}
let preferredMode = "direct";
try {
  if (localStorage.getItem("kiteclef-touch-mode") === "trackpad") preferredMode = "trackpad";
} catch {}
chooseMode(preferredMode, false);
$("modeDirect").onclick = () => chooseMode("direct");
$("modeTrackpad").onclick = () => chooseMode("trackpad");
function setTools(open) {
  $("toolsToggle").setAttribute("aria-expanded", String(open));
  $("sessionTools").hidden = !open;
}
$("toolsToggle").onclick = () => setTools($("sessionTools").hidden);
async function connect(device, grant) {
  if (current || !api?.tokens || connecting) return;
  connecting = true;
  try {
    const owner = api;
    await openSignals(owner);
    const live = await owner.call("devices/" + device.device_id);
    if (api !== owner || !signals) return;
    if (live.revoked || live.presence !== "online") throw Error("对端已离线");
    $("peer").textContent = live.display_name;
    $("verification").hidden = true;
    note("");
    hud();
    permissions(false);
    $("sound").disabled = true;
    setFloatingEnabled(false);
    $("sound").textContent = "开启声音";
    $("stage").textContent = "等待对端授权";
    $("stage").hidden = false;
    if (grant) {
      const digest = await hashBytes(
        new TextEncoder().encode(
          [
            "rd/assist/v1",
            grant.grant_id,
            live.public_key,
            owner.identity.publicKey,
          ].join("/"),
        ),
      );
      if (api !== owner || !signals) return;
      $("verification").textContent =
        "双方核对码　" +
        digest.slice(0, 12).toUpperCase().match(/.{4}/g).join("-");
      $("verification").hidden = false;
    }
    page("remote");
    const s = new Session(api, signals, live, $("video"), {
      stage: (text) => {
        if (current !== s) return;
        $("stage").textContent = text;
        $("stage").hidden = false;
      },
      active: (grants, input) => {
        if (current !== s) return;
        $("stage").hidden = true;
        $("sound").disabled = !grants.includes("audio");
        setFloatingEnabled(true);
        permissions(input);
      },
      permissions,
      stats: hud,
      end: (text) => {
        if (current !== s) return;
        current = null;
        remoteWindow.restore();
        release();
        hud();
        permissions(false);
        if (api?.tokens) {
          page("home");
          refresh().catch(() => {});
        }
        note(text);
      },
    });
    current = s;
    try {
      await s.start(grant);
    } catch (e) {
      s.fail(e);
    }
  } finally {
    connecting = false;
  }
}
async function refresh() {
  const owner = api,
    seq = ++listing,
    devices = await owner.devices();
  if (api !== owner || seq !== listing || !owner.tokens) return;
  const list = devices.filter(
    (d) => d.device_id !== owner.identity.id && !d.revoked,
  );
  list.sort(
    (a, b) =>
      Number(b.presence === "online") - Number(a.presence === "online") ||
      a.display_name.localeCompare(b.display_name),
  );
  const cards = list.map((d) => {
    const online = d.presence === "online",
      card = el("article", null, "device");
    const platform =
      {
        macos: "macOS",
        windows: "Windows",
        linux: "Linux",
        ios: "iOS",
        android: "Android",
      }[d.platform] ?? d.platform;
    const art = el("img");
    art.alt = "";
    art.src =
      "/assets/" +
      (["macos", "linux", "windows", "android"].includes(d.platform)
        ? "cover_" + d.platform + ".jpg"
        : "cover_default.jpg");
    const top = el("div", null, "art"),
      status = el(
        "span",
        online ? "在线" : "离线",
        "badge" + (online ? " online" : ""),
      );
    top.append(art, status);
    const copy = el("div", null, "deviceText"),
      title = el("div"),
      btn = el("button", online ? "连接" : "离线", "connect-device");
    title.append(el("small", platform), el("h2", d.display_name));
    btn.disabled = !online;
    btn.onclick = guarded(() => connect(d));
    const actions = el("div", null, "device-actions");
    actions.append(btn);
    copy.append(title, actions);
    card.append(top, copy);
    return card;
  });
  $("devices").replaceChildren(
    ...(cards.length
      ? cards
      : [el("p", "当前账号还没有其他设备。可在下方输入协助码。", "empty")]),
  );
}
const sessionEvents =
  typeof BroadcastChannel === "function"
    ? new BroadcastChannel("kiteclef-auth")
    : null;
let challenge,
  codeTimer,
  renewalTimer,
  restoring,
  socketOpening,
  signingOut = false;
function logout(text = "", reason = "user") {
  clearTimeout(renewalTimer);
  clearChallenge();
  $("trustedDevices").replaceChildren();
  if ($("accountSettings").open) $("accountSettings").close();
  $("forgetOnLogout").checked = false;

  const old = signals;
  signals = null;
  const owner = api;
  api = null;
  current?.end(reason, text || "已退出账号");
  old?.stop();
  owner?.stop();
  setAuthMode(false);
  $("devices").replaceChildren();
  $("login").reset();
  $("assist").reset();
  page("auth");
  note(text);
}
$("logout").onclick = guarded(async () => {
  if (!api || signingOut) return;
  signingOut = true;
  const owner = api;
  rememberSignout($("forgetOnLogout").checked);
  sessionEvents?.postMessage({ type: "logout" });
  let message = "";
  try {
    await owner.finishSignout();
  } catch {
    message = "已退出此页面，联网后将完成会话注销。";
  } finally {
    if (owner === api) logout(message);
    signingOut = false;
  }
});
$("refresh").onclick = guarded(async () => {
  await refresh();
  note("设备列表已刷新");
});
$("disconnect").onclick = () => {
  release();
  current?.end();
};
const loginForm = $("login");
const resendDeadlines = new Map();
let sendingCode = false,
  countdownTimer;
function renderRegistration() {
  clearTimeout(countdownTimer);
  const policy = signup?.policy;
  const needsCode = policy?.emailCode === true;
  const email = loginForm.elements.email.value;
  const remaining = needsCode ? signup.remaining(email) : 0;
  $("emailVerification").hidden = !needsCode;
  $("emailCode").disabled = !needsCode;
  $("emailCode").required = needsCode;
  loginForm.elements.invite.required = policy?.mode === "invite";
  $("sendEmailCode").disabled =
    loading || sendingCode || remaining > 0 || policy?.mode === "closed";
  $("sendEmailCode").textContent = sendingCode
    ? "正在发送…"
    : remaining
      ? remaining + " 秒后重试"
      : "获取验证码";
  $("submit").disabled =
    loading ||
    sendingCode ||
    Boolean(signup && (!policy || policy.mode === "closed"));
  $("switchAuth").disabled = loading;
  if (remaining > 0) countdownTimer = setTimeout(renderRegistration, 1000);
}

async function loadRegistration() {
  const view = signup;
  $("retryPolicy").hidden = true;
  note("正在读取注册设置…");
  try {
    await view.load();
    if (signup === view)
      note(view.policy.mode === "closed" ? "此服务已关闭注册。" : "");
  } catch {
    if (signup === view) {
      note("无法读取注册设置，请检查网络后重试。");
      $("retryPolicy").hidden = false;
    }
  } finally {
    if (signup === view) renderRegistration();
  }
}
function setAuthMode(register) {
  signup?.api.stop();
  signup = register ? new Registration(new Api(), resendDeadlines) : null;
  sendingCode = false;
  $("authTitle").textContent = register ? "注册筝序" : "登录筝序";
  $("submitLabel").textContent = register ? "创建账号" : "登录";
  $("switchAuth").textContent = register ? "已有账号，返回登录" : "注册新账号";
  loginForm.elements.password.autocomplete = register
    ? "new-password"
    : "current-password";
  $("inviteCode").hidden = !register;
  $("emailCode").value = "";
  $("retryPolicy").hidden = true;
  note("");
  renderRegistration();
  if (register) void loadRegistration();
}
$("switchAuth").onclick = () => setAuthMode(!signup);
$("retryPolicy").onclick = loadRegistration;
loginForm.elements.email.addEventListener("input", () => {
  if (!signup) return;
  $("emailCode").value = "";
  note("");
  renderRegistration();
});
$("sendEmailCode").onclick = async () => {
  const view = signup;
  const { email, invite } = loginForm.elements;
  if (
    !view?.policy?.emailCode ||
    sendingCode ||
    !email.reportValidity() ||
    !invite.reportValidity()
  )
    return;
  const recipient = email.value.trim();
  sendingCode = true;
  renderRegistration();
  try {
    const seconds = await view.sendCode(recipient, invite.value);
    if (signup === view && email.value.trim() === recipient) {
      note("验证码已发送至 " + recipient + "，有效期 " + seconds + " 秒。");
      $("emailCode").focus();
    }
  } catch (error) {
    if (signup === view && email.value.trim() === recipient)
      note(
        error.code === "FORBIDDEN"
          ? "服务未允许发送，请核对注册策略和邀请码。"
          : error.message,
      );
  } finally {
    if (signup === view) {
      sendingCode = false;
      renderRegistration();
    }
  }
};
loginForm.onsubmit = guarded(async () => {
  if (loading || sendingCode || (signup && !signup.policy)) return;
  loading = true;
  renderRegistration();
  api?.stop();
  const owner = (api = new Api());
  let registered;
  const view = signup;
  const fields = Object.fromEntries(new FormData(loginForm));
  const { email, password } = fields;
  try {
    await owner.finishSignout();
    if (api !== owner) return;
    if (view) {
      note("正在注册账号…");
      try {
        registered = await view.submit(fields);
      } catch (error) {
        if (signup === view) {
          let message = error.message;
          if (error.code === "FORBIDDEN" && view.policy.emailCode) {
            message =
              view.policy.mode === "invite"
                ? "请核对邀请码和邮箱验证码后重试。"
                : "请核对邮箱验证码后重试。";
          }
          note(message);
        }
        owner.stop();
        if (api === owner) api = null;
        return;
      }
      if (api !== owner) return;
      setAuthMode(false);
    }
    note("正在验证设备身份…");
    if (registered?.token || registered?.access_token)
      owner.install(registered);
    else {
      const next = await owner.login(email.trim(), password);
      if (api !== owner) return;
      if (next) {
        showChallenge(next);
        return;
      }
    }
    await enterAccount(owner);
    sessionEvents?.postMessage({
      type: "login",
      account: owner.tokens.account_id,
    });
  } catch (e) {
    if (owner === api) logout(e.message, "revoked");
  } finally {
    loading = false;
    renderRegistration();
  }
});
$("assist").onsubmit = guarded(async () => {
  if (current || connecting) return;
  const grant = await api.redeem($("assist").elements.code.value);
  $("assist").reset();
  await connect({ device_id: grant.host_device_id }, grant);
});
$("server").onsubmit = guarded(() => {
  const u = new URL($("server").elements.url.value);
  if (
    u.username ||
    u.password ||
    !(
      u.protocol === "https:" ||
      (u.protocol === "http:" &&
        ["localhost", "127.0.0.1", "[::1]"].includes(u.hostname))
    )
  )
    throw Error("请输入 HTTPS 控制面地址");
  location.assign(new URL("/app/", u.origin).href);
});
$("sound").onclick = guarded(async () => {
  const v = $("video");
  v.muted = !v.muted;
  try {
    await v.play();
  } catch (e) {
    v.muted = true;
    throw e;
  }
  $("sound").textContent = v.muted ? "开启声音" : "静音";
});
$("keyboard").onclick = () => {
  const t = $("typing");
  t.hidden = !t.hidden;
  if (!t.hidden) { setTools(false); t.focus(); }
  else t.blur();
};
// Keep the video inline: input and disconnect must share the fullscreen element.
function fullscreenOwner() {
  return document.fullscreenElement || document.webkitFullscreenElement;
}
function updateViewport() {
  if (remote.classList.contains("immersive") && window.visualViewport) {
    remote.style.setProperty("--session-height", window.visualViewport.height + "px");
  } else remote.style.removeProperty("--session-height");
}
function showImmersive(value) {
  remote.classList.toggle("immersive", value);
  document.documentElement.classList.toggle("remote-immersive", value);
  $("fullscreen").setAttribute("aria-pressed", String(value));
  $("fullscreen").textContent = value ? "退出全屏" : "全屏";
  updateViewport();
}
function leaveImmersive() {
  showImmersive(false);
  if (fullscreenOwner() === remote) {
    const exit = document.exitFullscreen || document.webkitExitFullscreen;
    if (exit) Promise.resolve(exit.call(document)).catch(() => {});
  }
}
window.visualViewport?.addEventListener("resize", updateViewport);
for (const event of ["fullscreenchange", "webkitfullscreenchange"]) {
  document.addEventListener(event, () => {
    if (fullscreenOwner() === remote && remote.hidden) leaveImmersive();
    else showImmersive(fullscreenOwner() === remote);
  });
}
$("fullscreen").onclick = () => {
  setTools(false);
  if (remote.classList.contains("immersive")) return leaveImmersive();
  enterImmersive();
};
function enterImmersive() {
  showImmersive(true);
  const request = remote.requestFullscreen || remote.webkitRequestFullscreen;
  if (request) {
    try { Promise.resolve(request.call(remote)).catch(() => {}); } catch {}
  }
}
function setFloatingEnabled(value) {
  $("detachWindow").disabled = !value;
  $("pictureWindow").disabled = !value;
}
const remoteWindow = createRemoteWindow(window, remote, {
  usable: () => Boolean(current?.active && !current.ended && !remote.hidden),
  beforeMove: () => {
    release();
    const field = $("typing");
    field.blur();
    field.hidden = true;
    setTools(false);
    leaveImmersive();
  },
  moved: (owner, mode, focus) => {
    const detached = Boolean(mode);
    const video = $("video");
    remote.classList.toggle("detached", detached);
    setDocument(owner);
    $("returnWindow").hidden = !detached;
    $("detachedSession").hidden = !detached;
    $("fullscreen").hidden = detached;
    $("detachWindow").hidden = detached;
    $("pictureWindow").hidden = detached || !window.documentPictureInPicture?.requestWindow;
    const session = current;
    if (session?.active && video.srcObject && video.paused) {
      void video.play().catch(() => {
        if (current !== session || video.muted || video.ownerDocument !== owner) return;
        video.muted = true;
        $("sound").textContent = "开启声音";
        void video.play().catch(() => {});
      });
    }
    if (focus && current?.active) {
      if (!detached && matchMedia("(pointer: coarse)").matches) showImmersive(true);
      $(detached ? "returnWindow" : "toolsToggle").focus();
    }
  },
  failed: note,
  fallback: () => {
    setTools(false);
    enterImmersive();
    note("浏览器未打开分离窗口，已切到本页全屏，仍可操作远程画面。");
  },
});
$("pictureWindow").hidden = !window.documentPictureInPicture?.requestWindow;
$("pictureWindow").onclick = () => void remoteWindow.start("pip");
$("detachWindow").onclick = () => void remoteWindow.start("popup");
$("returnWindow").onclick = $("restoreWindow").onclick = () => remoteWindow.restore({ focus: true });
$("video").addEventListener("playing", () => {
  if (current?.active) $("stage").hidden = true;
});
function updateCodeButton() {
  clearTimeout(codeTimer);
  if (!challenge) return;
  const seconds = Math.max(
    0,
    Math.ceil((challenge.retryUntil - Date.now()) / 1000),
  );
  $("resendLoginCode").disabled = seconds > 0 || challenge.busy;
  $("verifyLogin").disabled = challenge.busy;
  $("backToPassword").disabled = challenge.busy;
  $("resendLoginCode").textContent = seconds
    ? seconds + " 秒后重发"
    : "重新发送";
  if (seconds > 0) codeTimer = setTimeout(updateCodeButton, 1000);
}
function clearChallenge() {
  challenge = null;
  clearTimeout(codeTimer);
  $("mfaForm").reset();
  $("mfaForm").hidden = true;
  $("mfaNotice").textContent = "";
  $("login").hidden = false;
  $("switchAuth").hidden = false;
}
function showChallenge(reply) {
  challenge = {
    id: reply.challenge_id,
    retryUntil: Date.now() + 1000 * reply.retry_after,
    busy: false,
  };
  $("login").elements.password.value = "";
  $("login").hidden = $("switchAuth").hidden = true;
  $("authTitle").textContent = "验证登录邮箱";
  $("mfaDestination").textContent = "验证码已发送至 " + reply.masked_email;
  $("mfaForm").hidden = false;
  $("loginEmailCode").focus();
  note("");
  updateCodeButton();
}
$("backToPassword").onclick = () => logout();
$("resendLoginCode").onclick = guarded(async () => {
  const step = challenge;
  if (!step || step.busy) return;
  step.busy = true;
  updateCodeButton();
  try {
    const r = await api.call(
      "auth/login/email-code",
      { challenge_id: step.id },
      { auth: false },
    );
    if (challenge !== step) return;
    step.retryUntil = Date.now() + r.retry_after * 1000;
    $("mfaNotice").textContent = "新验证码已发送。";
  } catch (e) {
    if (challenge !== step) return;
    if (e.retryAfter) step.retryUntil = Date.now() + e.retryAfter * 1000;
    $("mfaNotice").textContent = e.message;
  } finally {
    step.busy = false;
    updateCodeButton();
  }
});
$("mfaForm").onsubmit = guarded(async () => {
  const step = challenge,
    owner = api;
  if (!step || step.busy) return;
  step.busy = true;
  updateCodeButton();
  try {
    const tokens = await owner.call(
      "auth/login/verify",
      {
        challenge_id: step.id,
        email_code: $("loginEmailCode").value,
        remember_device: $("mfaForm").elements.remember.checked,
        device_name: "筝序网页版 · " + (navigator.platform || "浏览器"),
      },
      { auth: false },
    );
    if (challenge !== step || owner !== api) return;
    owner.install(tokens);
    clearChallenge();
    await enterAccount(owner);
    sessionEvents?.postMessage({
      type: "login",
      account: owner.tokens.account_id,
    });
  } catch (e) {
    if (challenge === step)
      $("mfaNotice").textContent =
        e.status === 401
          ? "验证码无效或已过期。请核对验证码，或返回密码登录重新验证。"
          : e.message;
    else if (owner === api) note(e.message);
  } finally {
    step.busy = false;
    updateCodeButton();
  }
});

async function openSignals(owner) {
  if (api !== owner) return;
  if (socketOpening?.owner === owner) return socketOpening.task;
  if (signals?.ws?.readyState === WebSocket.OPEN) return;
  const sock = (signals = new Signals(owner));
  sock.onpeer = (f) => current?.receive(f);
  sock.onpresence = (presence) => {
    if (signals !== sock || owner !== api) return;
    current?.presence(presence);
    if (!$("home").hidden) refresh().catch((e) => note(e.message));
  };
  sock.onclose = (event) => {
    if (signals !== sock || owner !== api) return;
    signals = null;
    current?.end("transport", "信令已断开");
    note("信令已断开，回到此页或点击连接可重新接入。");
    // A second tab with the same browser identity legitimately takes over.
    if (event.code !== 1001 && !document.hidden) scheduleResume(5000);
  };
  const entry = { owner, task: sock.open() };
  socketOpening = entry;
  try {
    await entry.task;
  } catch (e) {
    if (signals === sock) signals = null;
    sock.stop();
    throw e;
  } finally {
    if (socketOpening === entry) socketOpening = null;
  }
  if (owner !== api || signals !== sock) sock.stop();
}

async function enterAccount(owner) {
  if (!owner.identity) await owner.prepareDevice();
  if (api !== owner) return;
  $("login").reset();
  $("accountEmail").textContent = owner.email || "";
  if (!current) page("home");
  try {
    await refresh();
    if (api !== owner) return;
    await openSignals(owner);
    if (api === owner) {
      note("");
      scheduleResume();
    }
  } catch (error) {
    if (api !== owner) return;
    if (error.status === 401 || error.code === "ACCOUNT_CHANGED") throw error;
    note("连接中断，将自动重试。");
    scheduleResume(5000);
  }
}
function scheduleResume(delay) {
  clearTimeout(renewalTimer);
  if (!api?.tokens) return;
  renewalTimer = setTimeout(
    () => {
      if (!document.hidden) void resumeAccount();
    },
    delay ?? Math.max(1000, api.expires - Date.now() - 60000),
  );
}
async function resumeAccount() {
  if (loading || signup || challenge || signingOut || document.hidden) return;
  const owner = (api ??= new Api());
  if (restoring === owner) return;
  restoring = owner;
  $("home").setAttribute("aria-busy", "true");
  try {
    if (pendingSignout()) {
      await owner.finishSignout();
      if (owner === api && !signup && !loading) logout();
      return;
    }
    await owner.renew();
    await enterAccount(owner);
  } catch (e) {
    if (api !== owner) return;
    if (e.code === "ACCOUNT_CHANGED") {
      logout();
      void resumeAccount();
    } else if (e.status === 401 && owner.tokens)
      logout("登录已过期，请重新登录。", "expired");
    else if (owner.tokens) {
      note("暂时无法连接，将自动重试。");
      scheduleResume(10000);
    } else {
      owner.stop();
      api = null;
    }
  } finally {
    if (restoring === owner) {
      restoring = null;
      $("home").setAttribute("aria-busy", "false");
    }
  }
}

async function loadTrusted() {
  const owner = api;
  if (!owner?.tokens) return;
  const list = $("trustedDevices");
  try {
    const { devices } = await owner.call("auth/trusted-devices");
    if (owner !== api) return;
    list.replaceChildren(
      ...devices.map((device) => {
        const row = el("div", null, "trust-row"),
          copy = el("div");
        copy.append(
          el("strong", device.name + (device.current ? " · 当前设备" : "")),
          el(
            "small",
            "有效期至 " + new Date(device.expires_at).toLocaleDateString(),
          ),
        );
        const button = el("button", "移除");
        button.onclick = guarded(async () => {
          button.disabled = true;
          try {
            await owner.call(
              "auth/trusted-devices/" + encodeURIComponent(device.id),
              undefined,
              { method: "DELETE" },
            );
            await loadTrusted();
          } finally {
            button.disabled = false;
          }
        });
        row.append(copy, button);
        return row;
      }),
    );
    if (!devices.length) list.textContent = "暂无已信任的设备。";
  } catch (e) {
    if (api === owner)
      list.textContent =
        e.status === 404 ? "此服务暂不支持信任设备。" : e.message;
  }
}
$("openAccountSettings").onclick = () => {
  $("accountSettings").showModal();
  void loadTrusted();
};
$("closeAccountSettings").onclick = () => $("accountSettings").close();
$("drawerLogout").onclick = () => $("logout").click();
sessionEvents?.addEventListener("message", ({ data }) => {
  if (data?.type === "logout") logout();
  if (data?.type === "login" && data.account !== api?.tokens?.account_id) {
    logout();
    void resumeAccount();
  }
});
window.addEventListener("pagehide", () => {
  remoteWindow.restore();
  clearTimeout(renewalTimer);
  const old = signals;
  signals = null;
  old?.stop();
  current?.end("user", "页面已离开");
});
window.addEventListener("pageshow", resumeAccount);
window.addEventListener("online", resumeAccount);
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) void resumeAccount();
});

page("auth");
void resumeAccount();
hud();
if ("serviceWorker" in navigator)
  navigator.serviceWorker.register("/sw.js").catch(() => {});
