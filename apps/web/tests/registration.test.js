import assert from "node:assert/strict";
import test from "node:test";
import { Registration } from "../public/assets/registration.js";

const email = "pwa@example.test";
const password = "example password";
const publicRequest = { auth: false };
function fixture(instance, sendReply = { retry_after: 17, expires_in: 600 }) {
  const calls = [];
  let time = 100_000;
  const deadlines = new Map();
  const api = {
    async call(path, body, options) {
      calls.push([path, body, options]);
      if (path === "instance") return instance;
      if (path === "auth/register/email-code") return sendReply;
      if (path === "auth/register") return { account_id: "new-account" };
      assert.fail("unexpected endpoint " + path);
    },
  };
  const form = () => new Registration(api, deadlines, () => time);
  return { calls, form, advance: (ms) => { time += ms; } };
}

test("enabled verification requests a code with the invite and preserves leading zeroes at signup", async () => {
  const { form, calls } = fixture({ registration_mode: "invite", registration_email_verification: true });
  const signup = form();
  await signup.load();
  assert.equal(signup.policy.emailCode, true);
  assert.equal(await signup.sendCode(email, " invitation "), 600);
  assert.deepEqual(await signup.submit({ email, password, invite: " invitation ", email_code: "012345" }), {
    account_id: "new-account",
  });
  assert.deepEqual(calls, [
    ["instance", undefined, publicRequest],
    ["auth/register/email-code", { email, invite_code: "invitation" }, publicRequest],
    ["auth/register", { email, invite_code: "invitation", password, email_code: "012345" }, publicRequest],
  ]);
});

for (const [label, metadata] of [
  ["disabled", { registration_email_verification: false }],
  ["older instance", {}],
]) {
  test(label + " uses the original registration body", async () => {
    const { form, calls } = fixture({ registration_mode: "invite", ...metadata });
    const signup = form();
    await signup.load();
    assert.equal(signup.policy.emailCode, false);
    await assert.rejects(signup.sendCode(email, "abc"));
    await signup.submit({ email, password, invite: "abc", email_code: "012345" });
    assert.deepEqual(calls, [
      ["instance", undefined, publicRequest],
      ["auth/register", { email, password, invite_code: "abc" }, publicRequest],
    ]);
  });
}

test("retry_after follows wall time per mailbox and survives switching back to registration", async () => {
  const { form, calls, advance } = fixture({ registration_mode: "open", registration_email_verification: true });
  const signup = form();
  await signup.load();
  await signup.sendCode(email);
  assert.equal(signup.remaining(email), 17);
  advance(16_999);
  const reopened = form();
  await reopened.load();
  assert.equal(reopened.remaining(" PWA@example.test "), 1);
  assert.equal(reopened.remaining("other@example.test"), 0);
  await assert.rejects(reopened.sendCode(email));
  advance(1);
  assert.equal(reopened.remaining(email), 0);
  await reopened.sendCode(email);
  await reopened.submit({ email, password, email_code: "234567" });
  assert.deepEqual(calls.filter(([path]) => path === "auth/register/email-code"), [
    ["auth/register/email-code", { email }, publicRequest],
    ["auth/register/email-code", { email }, publicRequest],
  ]);
  assert.deepEqual(calls.at(-1), ["auth/register", { email, password, email_code: "234567" }, publicRequest]);
});

test("malformed codes and missing required invitations never submit a registration", async () => {
  const { form, calls } = fixture({ registration_mode: "invite", registration_email_verification: true });
  const signup = form();
  await assert.rejects(signup.submit({ email, password }), /注册设置/);
  await signup.load();
  await assert.rejects(signup.sendCode(email), /邀请码/);
  await assert.rejects(signup.submit({ email, password, email_code: "000001" }), /邀请码/);
  for (const email_code of [undefined, "12345", "１２３４５６", "12345x", "1234567", 123456]) {
    await assert.rejects(signup.submit({ email, password, invite: "abc", email_code }), /六位/);
  }
  assert.equal(calls.length, 1);
});

test("closed registration and failed delivery do not start resend timers", async () => {
  const closed = fixture({ registration_mode: "closed", registration_email_verification: true });
  const signup = closed.form();
  await signup.load();
  await assert.rejects(signup.sendCode(email), /关闭/);
  await assert.rejects(signup.submit({ email, password, email_code: "012345" }), /关闭/);
  assert.equal(closed.calls.length, 1);
  const failed = new Registration({
    async call(path) {
      if (path === "instance") return { registration_email_verification: true };
      throw Error("delivery failed");
    },
  });
  await failed.load();
  await assert.rejects(failed.sendCode(email), /delivery failed/);
  assert.equal(failed.remaining(email), 0);
});
