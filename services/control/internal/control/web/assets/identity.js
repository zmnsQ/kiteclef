const text = new TextEncoder();
const domain = (kind) => "remoteDesktop/v1/" + kind;
export const id = () =>
  crypto.randomUUID
    ? crypto.randomUUID()
    : "10000000-1000-4000-8000-100000000000".replace(/[018]/g, (c) =>
        (
          Number(c) ^
          (crypto.getRandomValues(new Uint8Array(1))[0] &
            (15 >> (Number(c) / 4)))
        ).toString(16),
      );
export function canonical(value) {
  if (Array.isArray(value)) return "[" + value.map(canonical).join(",") + "]";
  if (value && typeof value === "object") {
    return (
      "{" +
      Object.keys(value)
        .sort()
        .map((k) => JSON.stringify(k) + ":" + canonical(value[k]))
        .join(",") +
      "}"
    );
  }
  if (typeof value === "number" && !Number.isFinite(value))
    throw Error("无效签名数值");
  return JSON.stringify(value);
}
export function raw64(bytes) {
  return btoa(String.fromCharCode(...new Uint8Array(bytes)))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/, "");
}
export function bytes64(s) {
  if (typeof s !== "string" || !/^[a-zA-Z0-9_-]+$/.test(s))
    throw Error("设备密钥编码无效");
  const b = Uint8Array.from(
    atob(s.replaceAll("-", "+").replaceAll("_", "/")),
    (c) => c.charCodeAt(0),
  );
  if (raw64(b) !== s) throw Error("设备密钥编码无效");
  return b;
}
export const hashBytes = async (bytes) =>
  Array.from(
    new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)),
    (n) => n.toString(16).padStart(2, "0"),
  ).join("");
export const frameHash = (f) => hashBytes(text.encode(canonical(f)));
const message = (kind, value) =>
  text.encode(domain(kind) + "\0" + canonical(value));
let database;
function db() {
  return (database ??= new Promise((resolve, reject) => {
    const req = indexedDB.open("kiteclef-identity", 1);
    req.onupgradeneeded = () => req.result.createObjectStore("keys");
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  }));
}
async function record(key, value) {
  const store = await db();
  return new Promise((resolve, reject) => {
    const tx = store.transaction(
      "keys",
      value === undefined ? "readonly" : "readwrite",
    );
    const req =
      value === undefined
        ? tx.objectStore("keys").get(key)
        : tx.objectStore("keys").add(value, key);
    tx.oncomplete = () => resolve(value ?? req.result);
    tx.onabort = () => reject(tx.error);
  });
}
async function saveFirst(key, value) {
  try {
    return await record(key, value);
  } catch (e) {
    if (e.name === "ConstraintError") return record(key);
    throw e;
  }
}
export async function identityFor(account) {
  const key = "identity/" + account;
  const saved = await record(key);
  if (saved) return saved;
  let pair;
  try {
    pair = await crypto.subtle.generateKey("Ed25519", false, [
      "sign",
      "verify",
    ]);
  } catch (e) {
    if (e.name !== "NotSupportedError") throw e;
  }
  const meta = { id: id(), version: 1 };
  if (pair)
    return saveFirst(key, {
      ...meta,
      privateKey: pair.privateKey,
      publicKey: raw64(await crypto.subtle.exportKey("raw", pair.publicKey)),
    });
  const ed = await import("./ed25519.js");
  const seed = crypto.getRandomValues(new Uint8Array(32));
  const wrapKey = await crypto.subtle.generateKey(
    { name: "AES-GCM", length: 256 },
    false,
    ["encrypt", "decrypt"],
  );
  const iv = crypto.getRandomValues(new Uint8Array(12));
  try {
    const sealed = await crypto.subtle.encrypt(
      { name: "AES-GCM", iv },
      wrapKey,
      seed,
    );
    return await saveFirst(key, {
      ...meta,
      wrapKey,
      iv,
      sealed,
      publicKey: raw64(await ed.getPublicKeyAsync(seed)),
    });
  } finally {
    seed.fill(0);
  }
}
export async function sign(ident, kind, value) {
  const input = message(kind, value);
  if (ident.privateKey)
    return raw64(await crypto.subtle.sign("Ed25519", ident.privateKey, input));
  const ed = await import("./ed25519.js");
  const seed = new Uint8Array(
    await crypto.subtle.decrypt(
      { name: "AES-GCM", iv: ident.iv },
      ident.wrapKey,
      ident.sealed,
    ),
  );
  try {
    return raw64(await ed.signAsync(input, seed));
  } finally {
    seed.fill(0);
  }
}
export async function verify(key, kind, value, signature) {
  const pub = bytes64(key),
    sig = bytes64(signature),
    input = message(kind, value);
  if (pub.length !== 32 || sig.length !== 64) return false;
  try {
    const pk = await crypto.subtle.importKey("raw", pub, "Ed25519", false, [
      "verify",
    ]);
    return await crypto.subtle.verify("Ed25519", pk, sig, input);
  } catch (e) {
    if (e.name !== "NotSupportedError") throw e;
    return (await import("./ed25519.js")).verifyAsync(sig, input, pub, {
      zip215: false,
    });
  }
}
export async function pin(account, device) {
  if (
    device.revoked ||
    !device.public_key ||
    !Number.isInteger(device.key_version)
  )
    throw Error("对端设备已失效");
  const value = { key: device.public_key, version: device.key_version };
  const prior = await saveFirst(
    "peer/" + account + "/" + device.device_id,
    value,
  );
  if (prior.key !== value.key || prior.version !== value.version)
    throw Error("对端设备身份已改变，请重新核对设备");
}
