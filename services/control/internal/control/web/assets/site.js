// The OS string alone cannot distinguish an Intel Mac from an Apple Silicon Mac.
export function recommendation({
  platform,
  architecture,
  bitness,
  wow64,
  userAgent = "",
  maxTouchPoints = 0,
}) {
  const os = platform || "";
  const arch = (architecture || "").toLowerCase();
  const ua = userAgent;
  if (
    /iPhone|iPad|iPod/i.test(os + " " + ua) ||
    (/Mac/i.test(os) && maxTouchPoints > 1)
  )
    return { cards: ["ios"], label: "适合此设备" };
  if (/Android/i.test(os + " " + ua))
    return { cards: ["android"], label: "适合此设备" };
  if (/Windows|Win32|Win64/i.test(os + " " + ua)) {
    if ((arch === "arm" && bitness === "64") || /ARM64|aarch64/i.test(ua))
      return { cards: ["windows-arm64"], label: "适合此设备" };
    if (
      (arch === "x86" && bitness === "64") ||
      wow64 ||
      /Win64; x64|WOW64/i.test(ua)
    )
      return { cards: ["windows-x64"], label: "适合此设备" };
    if (bitness === "32") return { cards: ["ios"], label: "可用网页版" };
    return { cards: ["windows-x64", "windows-arm64"], label: "请核对架构" };
  }
  if (/Mac/i.test(os + " " + ua)) {
    if (arch === "x86") return { cards: ["ios"], label: "可用网页版" };
    return {
      cards: ["macos"],
      label:
        arch === "arm" || /arm64|aarch64/i.test(os)
          ? "适合此设备"
          : "请核对芯片",
    };
  }
  if (/Linux|CrOS/i.test(os + " " + ua))
    return { cards: ["ios"], label: "可用网页版" };
  return { cards: [], label: "" };
}

async function highlight() {
  const ua = navigator.userAgentData;
  let hints = {};
  if (ua?.getHighEntropyValues) {
    try {
      hints = await ua.getHighEntropyValues([
        "architecture",
        "bitness",
        "wow64",
      ]);
    } catch {
      /* Restricted hints still leave the platform and UA available. */
    }
  }
  const { cards, label } = recommendation({
    userAgent: navigator.userAgent,
    maxTouchPoints: navigator.maxTouchPoints,
    platform: ua?.platform || navigator.platform,
    ...hints,
  });
  const matches = cards.map((name) =>
    document.getElementById("download-" + name),
  );
  document.querySelector(".platforms").prepend(...matches);
  for (const card of matches) {
    card.classList.add("recommended");
    const badge = card.querySelector(".recommendation");
    badge.textContent = label;
    badge.hidden = false;
  }
  const version = matches[0]?.querySelector("h3 small")?.textContent;
  if (version) {
    const badge = document.querySelector(".button-version");
    badge.textContent = version;
    badge.hidden = false;
  }
  if (cards.length === 1)
    document.getElementById("download-cta").href = "#download-" + cards[0];
}

function enableMenu() {
  const button = document.getElementById("nav-toggle");
  const nav = document.getElementById("site-nav");
  document.documentElement.classList.add("nav-enabled");
  button.hidden = false;
  function setOpen(open) {
    button.setAttribute("aria-expanded", String(open));
    nav.classList.toggle("open", open);
  }
  button.addEventListener("click", () =>
    setOpen(button.getAttribute("aria-expanded") !== "true"),
  );
  nav.addEventListener("click", () => setOpen(false));
  document.addEventListener("click", (e) => {
    if (!e.target.closest(".site-header")) setOpen(false);
  });
  document.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && nav.classList.contains("open")) {
      setOpen(false);
      button.focus();
    }
  });
}

if (typeof document !== "undefined") {
  // Installed copies of the original PWA may retain the old "/" launch URL.
  if (
    (navigator.standalone ||
      matchMedia("(display-mode: standalone)").matches) &&
    !location.hash
  ) {
    location.replace("/app/");
  } else {
    enableMenu();
    highlight();
  }
}
