import assert from "node:assert/strict";
import test from "node:test";
import { Api } from "../public/assets/api.js";
import {
  pendingSignout,
  rememberSignout,
} from "../public/assets/session-lock.js";

function loginReply(access = "access") {
  return {
    access_token: access,
    refresh_token: "private-refresh",
    trust_token: "private-trust",
    expires_in: 900,
    refresh_expires_at: "2030-01-01T00:00:00Z",
    account_id: "alice",
    user: { email: "alice@example.test" },
  };
}

function harness(t, reply) {
  const requests = [];
  const lock = Object.getOwnPropertyDescriptor(navigator, "locks");
  Object.defineProperty(navigator, "locks", {
    configurable: true,
    value: {
      request(name, options, run) {
        assert.equal(name, "kiteclef-session");
        assert.ok(options.signal instanceof AbortSignal);
        return run();
      },
    },
  });
  t.after(() =>
    lock
      ? Object.defineProperty(navigator, "locks", lock)
      : delete navigator.locks,
  );
  t.mock.method(globalThis, "fetch", async (url, options) => {
    requests.push({ url, ...options });
    return reply(url, options);
  });
  return requests;
}

test("two concurrent renewals rotate the cookie once without persisting refresh or trust secrets in JS", async (t) => {
  const req = harness(t, () => Response.json(loginReply("rotated")));
  const api = new Api();
  await Promise.all([api.renew(), api.renew()]);
  assert.equal(req.length, 1);
  assert.equal(req[0].url, "/v1/auth/refresh");
  assert.equal(req[0].headers["X-Kiteclef-Auth"], "1");
  assert.equal(req[0].credentials, "same-origin");
  assert.deepEqual(JSON.parse(req[0].body), {});
  assert.deepEqual(api.tokens, {
    account_id: "alice",
    access_token: "rotated",
  });
  assert.equal(api.legacyRefresh, null);
});

test("existing clients' in-memory sessions still refresh against legacy endpoints", async (t) => {
  const legacy = loginReply();
  delete legacy.refresh_expires_at;
  const req = harness(t, () => Response.json(legacy));
  const api = new Api();
  api.install(legacy);
  await api.renew();
  assert.deepEqual(JSON.parse(req[0].body), {
    refresh_token: "private-refresh",
  });
});

test("near-expiry device requests renew before using the new bearer", async (t) => {
  const req = harness(t, (url) =>
    Response.json(
      url.endsWith("/auth/refresh") ? loginReply("next") : { devices: [] },
    ),
  );
  const api = new Api();
  api.install(loginReply());
  api.expires = Date.now();
  await api.devices();
  assert.equal(req.length, 2);
  assert.equal(req[1].headers.Authorization, "Bearer next");
  assert.equal(req[1].credentials, "omit");
});

test("password challenge does not establish a session", async (t) => {
  const challenge = {
    mfa_required: true,
    challenge_id: "challenge",
    masked_email: "a***@example.test",
    expires_in: 600,
    retry_after: 60,
  };
  const req = harness(t, () => Response.json(challenge, { status: 202 }));
  const api = new Api();
  assert.deepEqual(
    await api.login("alice@example.test", "password"),
    challenge,
  );
  assert.equal(api.tokens, null);
  assert.equal(req[0].credentials, "same-origin");
});

test("changing accounts in another tab cannot mix a prior device identity with its new bearer", async (t) => {
  harness(t, () => Response.json({ ...loginReply(), account_id: "bob" }));
  const api = new Api();
  api.install(loginReply());
  await assert.rejects(api.renew(), { code: "ACCOUNT_CHANGED" });
  assert.equal(api.tokens.account_id, "alice");
});

test("current wire names support session restoration without legacy aliases", () => {
  const api = new Api();
  const expires = "2031-02-03T02:00:00Z";
  api.install({
    token: "bearer",
    expires_at: expires,
    refresh_expires_at: expires,
    user: { id: "bob", email: "bob@example.test" },
  });
  assert.equal(api.legacyRefresh, null);
  assert.deepEqual(api.tokens, { account_id: "bob", access_token: "bearer" });
  assert.equal(api.expires, Date.parse(expires));
});

test("an interrupted sign-out is acknowledged only when the server receives it", async (t) => {
  const original = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  const values = new Map();
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: {
      getItem: (key) => values.get(key) ?? null,
      setItem: (key, value) => values.set(key, value),
      removeItem: (key) => values.delete(key),
    },
  });
  t.after(() =>
    original
      ? Object.defineProperty(globalThis, "localStorage", original)
      : delete globalThis.localStorage,
  );
  let online = false;
  const requests = harness(t, () => {
    if (!online) throw TypeError("offline");
    return new Response(null, { status: 204 });
  });
  rememberSignout(true);
  const intent = pendingSignout();
  await assert.rejects(new Api().finishSignout(), /offline/);
  assert.equal(pendingSignout(), intent);
  online = true;
  await new Api().finishSignout();
  assert.equal(pendingSignout(), null);
  assert.equal(requests.length, 2);
  for (const request of requests) {
    assert.equal(request.keepalive, true);
    assert.deepEqual(JSON.parse(request.body), { forget_device: true });
  }
});
