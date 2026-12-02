// Keep cooldowns across form changes without saving mailbox addresses on disk.
export class Registration {
  constructor(api, deadlines = new Map(), now = Date.now) {
    this.api = api;
    this.deadlines = deadlines;
    this.now = now;
    this.policy = null;
  }

  async load() {
    const instance = await this.api.call("instance", undefined, { auth: false });
    this.policy = {
      emailCode: instance.registration_email_verification === true,
      mode: instance.registration_mode,
    };
  }

  remaining(email) {
    const key = email.trim().toLowerCase();
    const seconds = Math.ceil(((this.deadlines.get(key) ?? 0) - this.now()) / 1000);
    if (seconds > 0) return seconds;
    this.deadlines.delete(key);
    return 0;
  }

  fields(email, invite = "") {
    if (!this.policy) throw Error("请先读取此服务的注册设置。");
    if (this.policy.mode === "closed") throw Error("此服务已关闭注册。");
    const inviteCode = invite.trim();
    if (this.policy.mode === "invite" && !inviteCode)
      throw Error("请填写此服务的邀请码。");
    const fields = { email: email.trim() };
    if (inviteCode) fields.invite_code = inviteCode;
    return fields;
  }

  async sendCode(email, invite) {
    const body = this.fields(email, invite);
    if (!this.policy.emailCode || this.remaining(email) > 0)
      throw Error("暂时无法重复发送验证码。");
    const { retry_after, expires_in } = await this.api.call(
      "auth/register/email-code", body, { auth: false },
    );
    if (!Number.isSafeInteger(retry_after) || retry_after < 0 ||
        !Number.isSafeInteger(expires_in) || expires_in < 1)
      throw Error("服务返回了无效的验证码有效期。");
    const now = this.now();
    for (const [key, until] of this.deadlines) {
      if (until <= now) this.deadlines.delete(key);
    }
    this.deadlines.set(body.email.toLowerCase(), now + retry_after * 1000);
    return expires_in;
  }

  async submit({ email, password, invite, email_code }) {
    const body = { ...this.fields(email, invite), password };
    if (this.policy.emailCode) {
      if (typeof email_code !== "string" || !/^[0-9]{6}$/.test(email_code))
        throw Error("请输入六位邮箱验证码。");
      body.email_code = email_code;
    }
    return this.api.call("auth/register", body, { auth: false });
  }
}
