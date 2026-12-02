import assert from "node:assert/strict";
import test from "node:test";
import { recommendation } from "../public/assets/site.js";

test("recommend the matching platform and Windows installer architecture", () => {
  const check = (hints, expected) =>
    assert.deepEqual(recommendation(hints).cards, expected);
  check(
    {
      platform: "Windows",
      architecture: "arm",
      bitness: "64",
      userAgent: "Windows NT; Win64; x64",
    },
    ["windows-arm64"],
  );
  check({ platform: "Windows", architecture: "x86", bitness: "64" }, [
    "windows-x64",
  ]);
  check({ platform: "Win32", userAgent: "Windows NT 10.0; WOW64" }, [
    "windows-x64",
  ]);
  check({ platform: "Win32", userAgent: "Windows NT 10.0; ARM64" }, [
    "windows-arm64",
  ]);
  check({ platform: "Windows" }, ["windows-x64", "windows-arm64"]);
  check({ platform: "macOS", architecture: "arm" }, ["macos"]);
  check({ platform: "macOS", architecture: "x86" }, ["ios"]);
  check({ platform: "iPhone" }, ["ios"]);
  check({ platform: "MacIntel", maxTouchPoints: 5 }, ["ios"]);
  check({ platform: "Linux aarch64", userAgent: "Android 14" }, ["android"]);
  check({ platform: "Linux x86_64" }, ["ios"]);
  check({}, []);
});
test("desktop Safari's compatibility token does not establish the Mac chip", () => {
  const hint = recommendation({
    platform: "MacIntel",
    userAgent: "Macintosh; Intel Mac OS X",
  });
  assert.deepEqual(hint, { cards: ["macos"], label: "请核对芯片" });
});
