import { hashBytes } from "./identity.js";
import { Api, Signals } from "./api.js";
import { Session } from "./session.js";
import { bindInput } from "./input.js";

const $ = (id) => document.getElementById(id);
const el = (tag, text, cls) => {
  const n = document.createElement(tag);
  if (text) n.textContent = text;
  if (cls) n.className = cls;
  return n;
};
const note = (text) => {
  $("notice").textContent = text ?? "";
};
let api,
  signals,
  current,
  register = false,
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
  if (name !== "remote" && document.fullscreenElement === $("remote"))
    document.exitFullscreen().catch(() => {});
  for (const id of ["auth", "home", "remote"]) $(id).hidden = id !== name;
  $("logout").hidden = name !== "home";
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
  $("keyboard").disabled = !enabled;
  if (!enabled) {
    $("typing").blur();
    $("typing").hidden = true;
  }
}
const release = bindInput($("video"), $("typing"), () => current, note);
async function connect(device, grant) {
  if (current || !signals || connecting) return;
  connecting = true;
  try {
    const owner = api;
    const live = await owner.call("devices/" + device.device_id);
    if (api !== owner || !signals) return;
    if (live.revoked || live.presence !== "online") throw Error("对端已离线");
    $("peer").textContent = live.display_name;
    $("verification").hidden = true;
    note("");
    hud();
    permissions(false);
    $("sound").disabled = true;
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
        permissions(input);
      },
      permissions,
      stats: hud,
      end: (text) => {
        if (current !== s) return;
        current = null;
        $("remote").classList.remove("expanded");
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
      s.end(e.message);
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
      (["macos", "linux", "windows"].includes(d.platform)
        ? "cover_" + d.platform + ".jpg"
        : "login_hero.jpg");
    const top = el("div", null, "art"),
      status = el(
        "span",
        online ? "在线" : "离线",
        "badge" + (online ? " online" : ""),
      );
    top.append(art, status);
    const copy = el("div", null, "deviceText"),
      title = el("div"),
      btn = el("button", online ? "连接" : "离线");
    title.append(el("small", platform), el("h2", d.display_name));
    btn.disabled = !online;
    btn.onclick = guarded(() => connect(d));
    copy.append(title, btn);
    card.append(top, copy);
    return card;
  });
  $("devices").replaceChildren(
    ...(cards.length
      ? cards
      : [el("p", "当前账号还没有其他设备。可在下方输入协助码。", "empty")]),
  );
}
function logout(text = "") {
  const old = signals;
  signals = null;
  const owner = api;
  api = null;
  current?.end(text || "已退出账号");
  old?.stop();
  owner?.stop();
  if (register) $("switchAuth").click();
  $("devices").replaceChildren();
  $("login").reset();
  $("assist").reset();
  page("auth");
  note(text);
}
$("logout").onclick = () => logout();
$("refresh").onclick = guarded(async () => {
  await refresh();
  note("设备列表已刷新");
});
$("disconnect").onclick = () => {
  release();
  current?.end();
};
$("switchAuth").onclick = () => {
  register = !register;
  $("authTitle").textContent = register ? "注册筝序" : "登录筝序";
  $("submit").textContent = register ? "创建账号" : "登录";
  $("switchAuth").textContent = register ? "已有账号，返回登录" : "注册新账号";
  $("login").elements.password.autocomplete = register
    ? "new-password"
    : "current-password";
  $("inviteCode").hidden = !register;
  note("");
};
$("login").onsubmit = guarded(async () => {
  if (loading) return;
  loading = true;
  $("submit").disabled = true;
  const owner = (api = new Api());
  const { email, password, invite } = Object.fromEntries(
    new FormData($("login")),
  );
  try {
    note(register ? "正在注册账号…" : "正在验证设备身份…");
    if (register)
      await owner.call(
        "auth/register",
        {
          email: email.trim(),
          password,
          ...(invite ? { invite_code: invite } : {}),
        },
        { auth: false },
      );
    await owner.login(email.trim(), password);
    const sock = (signals = new Signals(owner));
    sock.onpeer = (f) => current?.receive(f);
    sock.onpresence = () => {
      if (!$("home").hidden) refresh().catch((e) => note(e.message));
    };
    sock.onclose = () => {
      if (signals === sock) logout("信令已断开，请重新登录。");
    };
    await sock.open();
    await refresh();
    $("login").reset();
    page("home");
    note("");
  } catch (e) {
    logout(e.message);
    throw e;
  } finally {
    loading = false;
    $("submit").disabled = false;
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
  if (!t.hidden) t.focus();
  else t.blur();
};
$("fullscreen").onclick = guarded(async () => {
  const r = $("remote");
  if (document.fullscreenElement) await document.exitFullscreen();
  else if (r.requestFullscreen) await r.requestFullscreen();
  else r.classList.toggle("expanded");
});
$("video").addEventListener("playing", () => {
  if (current?.active) $("stage").hidden = true;
});
window.addEventListener("pagehide", () => logout());
page("auth");
hud();
if ("serviceWorker" in navigator)
  navigator.serviceWorker.register("/sw.js").catch(() => {});
