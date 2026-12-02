import { readFile } from "node:fs/promises";
import test from "node:test";
import assert from "node:assert/strict";
import { bytes64, frameHash, sign, verify } from "../public/assets/identity.js";
import { Session, fingerprint } from "../public/assets/session.js";
import { pathOf, readStats } from "../public/assets/stats.js";
import { keyFor, point } from "../public/assets/input.js";

const vectors = JSON.parse(
  await readFile(new URL("../../../protocol/v1/vectors.json", import.meta.url)),
);
for (const native of [true, false]) {
  test(
    native
      ? "native Ed25519 interop vectors"
      : "older Safari Ed25519 fallback interop vectors",
    async (t) => {
      const seed = Uint8Array.from({ length: 32 }, (_, i) => i);
      let key;
      if (native) {
        const der = Buffer.concat([
          Buffer.from("302e020100300506032b657004220420", "hex"),
          seed,
        ]);
        key = {
          privateKey: await crypto.subtle.importKey(
            "pkcs8",
            der,
            "Ed25519",
            false,
            ["sign"],
          ),
        };
      } else {
        const wrapKey = await crypto.subtle.generateKey(
          { name: "AES-GCM", length: 256 },
          false,
          ["encrypt", "decrypt"],
        );
        const iv = crypto.getRandomValues(new Uint8Array(12));
        key = {
          wrapKey,
          iv,
          sealed: await crypto.subtle.encrypt(
            { name: "AES-GCM", iv },
            wrapKey,
            seed,
          ),
        };
        t.mock.method(crypto.subtle, "importKey", () => {
          throw new DOMException("unsupported", "NotSupportedError");
        });
      }
      const reg = vectors.register;
      assert.equal(
        await sign(key, "device", reg.signed_body),
        reg.request.proof,
      );
      assert.ok(
        await verify(
          reg.request.public_key,
          "device",
          reg.signed_body,
          reg.request.proof,
        ),
      );
      for (const [i, f] of vectors.signaling.entries()) {
        const { sig, ...unsigned } = f;
        const pub = vectors.device_keys[f.from];
        assert.ok(await verify(pub, "signal", unsigned, sig));
        assert.equal(
          await verify(pub, "signal", { ...unsigned, generation: 9 }, sig),
          false,
        );
        assert.equal(await frameHash(f), vectors.frame_hashes[i]);
        if (f.from === reg.request.device_id)
          assert.equal(await sign(key, "signal", unsigned), sig);
        if (f.payload.sdp)
          assert.equal(
            fingerprint(f.payload.sdp),
            f.payload.fingerprint_sha256,
          );
      }
      assert.throws(() => bytes64("a+"));
    },
  );
}
test("decline unbound media and mixed fingerprints", () => {
  const sdp = vectors.signaling.find((f) => f.payload.sdp).payload.sdp;
  assert.throws(() =>
    fingerprint(sdp.replace("a=group:BUNDLE", "a=group:UNBOUND")),
  );
  assert.throws(() => fingerprint(sdp.replace("UDP/TLS/RTP/SAVPF", "RTP/AVP")));
  assert.throws(() =>
    fingerprint(
      sdp + "\r\na=fingerprint:sha-256 " + "00:".repeat(31) + "00\r\n",
    ),
  );
});
test("HUD derives selected path, codec/latency and resolution only from samples", () => {
  for (const [a, b, p] of [
    ["host", "host", "lan"],
    ["host", "srflx", "p2p"],
    ["prflx", "host", "p2p"],
    ["host", "relay", "relay"],
    ["host", "", null],
  ])
    assert.equal(pathOf({ candidateType: a }, { candidateType: b }), p);
  const rows = [
    { id: "t", type: "transport", selectedCandidatePairId: "p" },
    {
      id: "p",
      type: "candidate-pair",
      currentRoundTripTime: 0.007,
      responsesReceived: 3,
      localCandidateId: "l",
      remoteCandidateId: "r",
    },
    { id: "l", candidateType: "host" },
    { id: "r", candidateType: "srflx" },
    {
      id: "v",
      type: "inbound-rtp",
      kind: "video",
      timestamp: 2000,
      framesDecoded: 80,
      totalDecodeTime: 0.4,
      frameWidth: 960,
      frameHeight: 540,
    },
  ];
  const r = new Map(rows.map((s) => [s.id, s])),
    prior = {
      id: "v",
      timestamp: 1000,
      framesDecoded: 50,
      totalDecodeTime: 0.25,
    };
  const s = readStats(r, prior, { encode_ms: 4.2 });
  assert.equal(s.path, "p2p");
  assert.equal(s.network_ms, 7);
  assert.equal(s.fps, 30);
  assert.ok(Math.abs(s.decode_ms - 5) < 1e-10);
  assert.equal(s.encode_ms, 4.2);
  assert.equal(s.width, 960);
  assert.equal(s.height, 540);
  const missing = readStats(new Map());
  for (const name of [
    "encode_ms",
    "network_ms",
    "decode_ms",
    "fps",
    "width",
    "height",
    "path",
  ])
    assert.equal(missing[name], null);
  assert.equal(readStats(r, prior).encode_ms, null);
});
test("touch targets exclude letterbox, and HID mappings preserve shifted symbols", () => {
  const rect = { left: 0, top: 0, width: 300, height: 300 };
  assert.equal(point(rect, 1600, 900, 50, 15), null);
  assert.deepEqual(point(rect, 1600, 900, 150, 150), { x: 0.5, y: 0.5 });
  assert.deepEqual(keyFor("a"), [4, false]);
  assert.deepEqual(keyFor("Z"), [29, true]);
  assert.deepEqual(keyFor("/"), [56, false]);
  assert.deepEqual(keyFor("_"), [45, true]);
  assert.equal(keyFor("筝"), null);
});

test("encoding requires bilateral capability, a matching SID and a fresh host sample", async () => {
  const session = Object.create(Session.prototype);
  let latest;
  Object.assign(session, {
    sid: crypto.randomUUID(),
    active: true,
    pc: { getStats: async () => new Map() },
    events: { stats: (s) => (latest = s) },
  });
  const msg = {
    v: 1,
    type: "media.telemetry",
    sid: session.sid,
    ts: Date.now(),
    payload: { encode_ms: 2.75 },
  };
  session.data(JSON.stringify(msg));
  assert.equal(session.telemetry, undefined);
  session.telemetryAllowed = true;
  session.data(JSON.stringify({ ...msg, sid: crypto.randomUUID() }));
  assert.equal(session.telemetry, undefined);
  session.data(JSON.stringify(msg));
  await session.stats();
  assert.equal(latest.encode_ms, 2.75);
  session.telemetry.at -= 4000;
  await session.stats();
  assert.equal(latest.encode_ms, null);
});
