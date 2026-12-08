import assert from "node:assert/strict";
import test from "node:test";
import { applyRelease, recommendation } from "../public/assets/site.js";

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
  check({ platform: "macOS", architecture: "x86" }, ["macos"]);
  check({ platform: "iPhone" }, ["ios"]);
  check({ platform: "MacIntel", maxTouchPoints: 5 }, ["ios"]);
  check({ platform: "Linux aarch64", userAgent: "Android 14" }, ["android"]);
  check({ platform: "Linux x86_64" }, ["ios"]);
  check({}, []);
});
test("desktop Safari receives the Universal DMG without chip detection", () => {
  const hint = recommendation({
    platform: "MacIntel",
    userAgent: "Macintosh; Intel Mac OS X",
  });
  assert.deepEqual(hint, { cards: ["macos"], label: "适合此设备" });
});

test("the already-deployed homepage swaps every link and badge to the next stable release", () => {
  const base = "https://github.com/zmnsQ/kiteclef/releases/";
  const names = {
    macos: "Kiteclef-0.2.9-macos-universal.dmg",
    "windows-x64": "Kiteclef-0.2.9-windows-x64-setup.exe",
    "windows-arm64": "Kiteclef-0.2.9-windows-arm64-setup.exe",
    android: "Kiteclef-0.2.9-android-universal-release.apk",
    sha256: "SHA256SUMS.txt",
  };
  const assets = Object.fromEntries(Object.entries(names)
    .map(([key, name]) => [key, base + "download/v0.2.9/" + name]));
  const links = [...Object.keys(names), "windows-arm64-msix"].map((key) => ({
    dataset: { releaseAsset: key }, href: "v0.2.8-fallback",
    classList: { toggle: (_name, hide) => {} },
    removeAttribute(name) { delete this[name]; },
  }));
  const badges = [{textContent: "v0.2.8"}, {textContent: "v0.2.8"}];
  const cta = {hidden: false, textContent: "v0.2.8"};
  const releaseLink = {href: base + "tag/v0.2.8"};
  const doc = {
    querySelectorAll(selector) { return selector === "[data-release-asset]" ? links : badges; },
    querySelector(selector) { return selector === ".button-version" ? cta : releaseLink; },
  };

  assert.equal(applyRelease(doc, {tag: "v0.2.9", assets: {...assets, sha256: ""}}), false);
  assert.equal(applyRelease(doc, {tag: "v0.2.9", assets: {...assets, macos: "https://other.example/file.dmg"}}), false);
  assert.equal(links[0].href, "v0.2.8-fallback");
  assert.equal(cta.textContent, "v0.2.8");

  assert.equal(applyRelease(doc, {tag: "v0.2.9", assets}), true);
  for (const link of links) assert.equal(link.href, assets[link.dataset.releaseAsset]);
  assert.deepEqual(badges.map(badge => badge.textContent), ["v0.2.9", "v0.2.9"]);
  assert.equal(cta.textContent, "v0.2.9");
  assert.equal(releaseLink.href, base + "tag/v0.2.9");
});
