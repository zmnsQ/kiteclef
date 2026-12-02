"use strict";
const bytes = (value) =>
  Uint8Array.from(atob(value.replace(/-/g, "+").replace(/_/g, "/")), (ch) =>
    ch.charCodeAt(0),
  );
const encode = (buffer) =>
  btoa(
    Array.from(new Uint8Array(buffer), (b) => String.fromCharCode(b)).join(""),
  )
    .replace(/=/g, "")
    .replace(/\+/g, "-")
    .replace(/\//g, "_");
async function request(path, data) {
  const response = await fetch(path, {
    method: "POST",
    credentials: "same-origin",
    headers: {
      "Content-Type": "application/json",
      "X-CSRF-Token": document.querySelector('meta[name="csrf-token"]').content,
    },
    body: JSON.stringify(data),
  });
  const result = await response.json();
  if (!response.ok) throw new Error(result.error || "验证未完成，请重试。");
  return result;
}
async function passkey(button) {
  const stage = button.dataset.passkey;
  const create = stage !== "login";
  const path = "/admin/" + stage + "/passkey/";
  const notice = document.querySelector("#key-result");
  button.disabled = true;
  try {
    if (!window.isSecureContext || !window.PublicKeyCredential)
      throw new Error("请在支持通行证的浏览器中，通过 HTTPS 打开后台。");
    notice.textContent = "请在系统窗口中完成身份验证…";
    const { publicKey } = await request(path + "options", {
      name: document.querySelector("#passkey-name")?.value,
    });
    publicKey.challenge = bytes(publicKey.challenge);
    if (create) publicKey.user.id = bytes(publicKey.user.id);
    for (const descriptor of publicKey.allowCredentials ||
      publicKey.excludeCredentials ||
      [])
      descriptor.id = bytes(descriptor.id);
    const credential = create
      ? await navigator.credentials.create({ publicKey })
      : await navigator.credentials.get({ publicKey });
    const r = credential.response;
    const response = { clientDataJSON: encode(r.clientDataJSON) };
    if (create) {
      response.attestationObject = encode(r.attestationObject);
      if (r.getTransports) response.transports = r.getTransports();
    } else {
      response.authenticatorData = encode(r.authenticatorData);
      response.signature = encode(r.signature);
      if (r.userHandle) response.userHandle = encode(r.userHandle);
    }
    const result = await request(path + "finish", {
      id: credential.id,
      rawId: encode(credential.rawId),
      type: credential.type,
      response,
      clientExtensionResults: credential.getClientExtensionResults(),
    });
    location.assign(result.next);
  } catch (err) {
    notice.textContent =
      err.name === "NotAllowedError"
        ? "验证已取消或超时，可再次尝试。"
        : err.message;
    button.disabled = false;
  }
}
document
  .querySelectorAll("[data-passkey]")
  .forEach((button) => button.addEventListener("click", () => passkey(button)));
