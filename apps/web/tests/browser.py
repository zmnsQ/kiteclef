"""Exercise the published HTTPS shell against a local Go service and synthetic Rust Host."""

import argparse
import contextlib
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import time
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parents[3]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "tests/interop"))
import m3
from home import check_home


def run(stack, work, screenshots, engine, legacy, force_relay, home_screenshots, remote_windows):
    subprocess.run(
        ["go", "build", "-o", str(work / "control"), "./cmd/control"],
        cwd=ROOT / "services/control",
        check=True,
    )
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith(
            ("RD_", "CONTROL_", "SEED_", "TLS_", "TURN_", "REGISTRATION_")
        )
        and k != "DATABASE_URL"
    }
    cert, key = m3.certificates(work)
    port = m3.ephemeral_port()
    addr = f"127.0.0.1:{port}"
    email, password = "studio@example.test", secrets.token_urlsafe(21)
    if force_relay and not os.getenv("RD_TURNSERVER"):
        raise ValueError("--relay-host needs a local RD_TURNSERVER executable")
    turn_env = {}
    if os.getenv("RD_TURNSERVER"):
        turn_port = m3.ephemeral_port(True)
        secret = secrets.token_urlsafe(32)
        cfg = work / "turn.conf"
        cfg.write_text(
            f"listening-ip=127.0.0.1\nrelay-ip=127.0.0.1\nlistening-port={turn_port}\nrealm=rd.test\n"
            f"use-auth-secret\nstatic-auth-secret={secret}\nno-cli\nno-tls\nno-dtls\nno-tcp\nno-tcp-relay\n"
            "allow-loopback-peers\nallowed-peer-ip=127.0.0.1\ndenied-peer-ip=0.0.0.0-255.255.255.255\n"
            f"denied-peer-ip=::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff\nno-multicast-peers\npidfile={work}/turn.pid\nlog-file=stdout\n"
        )
        log = stack.enter_context(open(work / "turn.log", "w"))
        turn = subprocess.Popen(
            [os.environ["RD_TURNSERVER"], "-c", cfg], stdout=log, stderr=log
        )
        stack.callback(m3.close_process, turn)
        turn_env = dict(
            STUN_URLS=f"stun:127.0.0.1:{turn_port}",
            TURN_URLS=f"turn:127.0.0.1:{turn_port}?transport=udp",
            TURN_SECRET=secret,
        )
    proc = subprocess.Popen(
        [work / "control"],
        env=dict(
            env,
            **turn_env,
            CONTROL_ADDR=addr,
            REGISTRATION_MODE="open",
            TLS_CERT=str(cert),
            TLS_KEY=str(key),
            SEED_EMAIL=email,
            SEED_PASSWORD=password,
        ),
    )
    stack.callback(m3.close_process, proc)
    for _ in range(100):
        try:
            with socket.create_connection(("127.0.0.1", port), 0.2):
                break
        except OSError:
            time.sleep(0.05)
    url = f"https://{addr}"
    host = m3.Node(
        stack,
        "host",
        dict(
            env,
            RD_CA_DER=str(work / "ca.der"),
            RD_LOOPBACK_ICE="1",
            RD_FORCE_TURN="1" if force_relay else "0",
            RD_IDENTITY_DIR=str(work / "identity"),
            RD_INBOX=str(work / "inbox"),
            RD_STUN_URL="",
        ),
        input_backend="echo",
        node_dir=Path(os.environ.get("CARGO_TARGET_DIR", ROOT / "target")) / "debug",
    )
    host.rpc(
        "login",
        dict(server=url + "/v1", email=email, password=password, name="工作室 Mac"),
    )
    pw = stack.enter_context(sync_playwright())
    if engine == "webkit":
        browser = pw.webkit.launch()
    else:
        chrome = os.getenv(
            "CHROME_BIN", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        )
        browser = pw.chromium.launch(
            executable_path=chrome, args=["--ignore-certificate-errors", "--allow-loopback-in-peer-connection", "--disable-features=WebRtcHideLocalIpsWithMdns"]
        )
    stack.callback(browser.close)
    ctx = browser.new_context(
        **dict(
            pw.devices["iPhone 13"],
            viewport={"width": 390, "height": 844},
            ignore_https_errors=True,
            device_scale_factor=2,
        )
    )
    page = ctx.new_page()
    page.on("pageerror", lambda error: print("page error:", str(error), flush=True))
    page.on(
        "console",
        lambda m: (
            print("console:", m.text[:250], flush=True)
            if m.type == "error" and "ws" not in m.text
            else None
        ),
    )
    page.add_init_script("""globalThis.RTCPeerConnection = class extends RTCPeerConnection {
      constructor(...options){super(...options);globalThis.testPeer=this;}
    };""")
    if legacy:
        page.add_init_script("""for(const method of ['generateKey','importKey']) {
          const original=SubtleCrypto.prototype[method];
          SubtleCrypto.prototype[method]=function(...args) {
            const alg=args[method==='generateKey'?0:2];
            if((alg?.name ?? alg)==='Ed25519')return Promise.reject(new DOMException('legacy browser','NotSupportedError'));
            return original.apply(this,args);
          };
        }""")
    check_home(browser, page, url, ROOT / "apps/web/docs" if home_screenshots else None)

    if engine == "chromium":
        # Permit host ICE candidates for the two browser endpoints on loopback.
        probes = browser.new_context(permissions=["camera", "microphone"], ignore_https_errors=True)
        probe = probes.new_page()
        try:
            probe.goto(url + "/app/")
            video_probe = (ROOT / "apps/web/tests/video_frames.js").read_text()
            for zero, fallback in ((True, False), (False, False), (False, True)):
                print("Real WebRTC:", probe.evaluate(video_probe, {"zeroFrames": zero, "fallback": fallback}), flush=True)
        finally:
            probes.close()

    def wait_js(expression, timeout=10000):
        deadline = time.monotonic() + timeout / 1000
        while time.monotonic() < deadline:
            if page.evaluate(expression):
                return
            page.wait_for_timeout(100)
        raise AssertionError(expression)

    def tools(opened):
        toggle = page.locator("#toolsToggle")
        if (toggle.get_attribute("aria-expanded") == "true") != opened:
            toggle.tap()
        assert page.locator("#sessionTools").is_visible() == opened

    def assert_stage():
        assert page.evaluate("""() => {
          const v = visualViewport;
          const stage = document.querySelector('#video').getBoundingClientRect();
          const edge = document.querySelector('#disconnect').getBoundingClientRect();
          return stage.width >= v.width - 2 && stage.height >= v.height * .8 &&
            edge.left >= 0 && edge.top >= 0 && edge.right <= v.width + 1 &&
            edge.bottom <= v.height + 1 && document.documentElement.scrollWidth <= innerWidth;
        }""")

    def login(account):
        page.locator("[name=email]").fill(account)
        page.locator("[name=password]").fill(password)
        page.locator("#submit").click()
        try:
            page.locator("#home").wait_for(timeout=17000)
        except Exception as exc:
            raise AssertionError(page.locator("#notice").inner_text()) from exc

    def approve(scopes):
        invitation = host.event("session.invited")
        host.rpc(
            "approve",
            dict(
                sid=invitation["sid"],
                peer_id=invitation["peer_id"],
                pinned_key=invitation["peer_key"],
                scopes=scopes,
            ),
        )
        try:
            wait_js("document.querySelector('video').videoWidth>0", timeout=30000)
        except Exception as exc:
            info = page.evaluate(
                """async()=>{const pc=globalThis.testPeer;if(!pc)return 'no peer connection';const report=[...(await pc.getStats()).values()];return [pc.signalingState,pc.connectionState,pc.iceConnectionState,pc.iceGatheringState,!!pc.remoteDescription,report.filter(x=>x.type.includes('candidate')).map(x=>[x.type,x.candidateType,x.state,x.nominated])]}"""
            )
            raise AssertionError(
                (
                    info,
                    page.locator("#remoteNotice").inner_text(),
                    page.locator("#stage").inner_text(),
                    host.history[-8:],
                )
            ) from exc
        return invitation

    page.locator("#install").wait_for()
    login(email)
    page.locator(".device .connect-device").wait_for()
    assert page.locator(".device .device-actions button").all_text_contents() == ["连接"]
    for selector in ("#applicationPicker", "#applicationPreview", "#applicationControls"):
        assert page.locator(selector).count() == 0
    for selector in ("#video", "#keyboard", "#fullscreen", "#detachWindow", "#pictureWindow"):
        assert page.locator(selector).count() == 1
    # A separate browser profile owns a different signing key. Neither the live
    # browser nor its offline record belongs in this account's host directory.
    other = browser.new_context(**pw.devices["iPhone 13"], ignore_https_errors=True)
    try:
        other_page = other.new_page()
        other_page.goto(url + "/app/")
        other_page.locator("[name=email]").fill(email)
        other_page.locator("[name=password]").fill(password)
        other_page.locator("#submit").click()
        other_page.locator("#home").wait_for()
        assert other_page.locator(".device h2").all_text_contents() == ["工作室 Mac"]
        page.locator("#refresh").click()
        page.get_by_text("设备列表已刷新").wait_for()
        assert page.locator(".device h2").all_text_contents() == ["工作室 Mac"]
    finally:
        other.close()
    assert [d["display_name"] for d in host.rpc("devices.list")["devices"]] == ["工作室 Mac"]
    assert page.evaluate("document.documentElement.scrollWidth <= innerWidth")
    manifest = page.evaluate("fetch('/manifest.webmanifest').then(r=>r.json())")
    assert manifest["start_url"] == "/app/" and manifest["scope"] == "/"
    assert manifest["display"] == "standalone" and len(manifest["icons"]) == 2
    if screenshots:
        page.screenshot(path=ROOT / "apps/web/docs/devices.png")
    page.locator("#dismiss").click()
    assert not page.locator("#install").is_visible()
    page.locator(".device .connect-device").click()
    approve(["view", "input", "audio"])
    wait_js(
        "['path','encode','network','decode','fps','size'].every(k=>document.querySelector('#hud-'+k).textContent!=='—')",
        timeout=12000,
    )
    wait_js("document.querySelector('#remote').classList.contains('immersive')")
    assert_stage()
    assert not page.locator("#sessionTools").is_visible()
    tools(True)
    assert page.locator("#modeDirect").get_attribute("aria-pressed") == "true"
    page.locator("#fullscreen").tap()
    wait_js("!document.querySelector('#remote').classList.contains('immersive')")
    tools(True)
    page.locator("#fullscreen").tap()
    wait_js("document.querySelector('#remote').classList.contains('immersive')")
    tools(True)
    if force_relay:
        assert page.locator("#hud-path").inner_text() == "Relay"
    page.locator("#sound").click()
    assert page.evaluate("!document.querySelector('video').muted")
    assert page.evaluate(
        "document.querySelector('video').srcObject.getAudioTracks().length===1"
    )
    wait_js("""async()=>[...(await globalThis.testPeer.getStats()).values()].some(s=>
      s.type==='inbound-rtp' && (s.kind || s.mediaType)==='audio' && s.packetsReceived>0 && s.bytesReceived>0)""")
    tools(False)
    page.locator("#video").tap()
    host.event("input.absolute")
    host.event("input.state", lambda p: p["state"]["buttons"] == ["left"])
    if engine == "chromium":
        devtools = ctx.new_cdp_session(page)
        box = page.locator("#video").bounding_box()
        middle = box["y"] + box["height"] / 2
        pts = [
            {"x": box["x"] + box["width"] * x, "y": middle, "id": i}
            for i, x in enumerate([0.4, 0.6], start=1)
        ]

        def touch(kind, points):
            devtools.send(
                "Input.dispatchTouchEvent", {"type": kind, "touchPoints": points}
            )

        touch("touchStart", pts)
        touch("touchEnd", [])
        host.event("input.state", lambda p: p["state"]["buttons"] == ["right"])
        touch("touchStart", pts)
        touch("touchMove", [dict(p, y=middle - 25) for p in pts])
        touch("touchEnd", [])
        host.event("input.wheel", lambda p: p["payload"]["dy"] > 0)
        tools(True)
        page.locator("#modeTrackpad").tap()
        assert page.locator("#modeTrackpad").get_attribute("aria-pressed") == "true"
        tools(False)
        # The entire mobile screen acts as a trackpad, including the unobstructed
        # letterbox below a landscape picture on a portrait phone.
        x, y = page.locator("#video").evaluate("""video => {
          const r = video.getBoundingClientRect();
          const pictureHeight = video.videoHeight * Math.min(
            r.width / video.videoWidth, r.height / video.videoHeight);
          if (r.height - pictureHeight < 50) throw Error("fixture needs letterboxing");
          return [r.x + r.width / 2, r.bottom - (r.height - pictureHeight) / 4];
        }""")
        touch("touchStart", [dict(x=x, y=y, id=1)])
        touch("touchMove", [dict(x=x + 36, y=y + 18, id=1)])
        touch("touchEnd", [])
        delta = host.event("input.motion", lambda p: p["dx"] > 0 and p["dy"] > 0)
        # A trackpad tap clicks the remote pointer in place, without warping it
        # to the tap position or emitting an absolute record from the letterbox.
        absolute_count = sum(event == "input.absolute" for event, _ in host.history)
        touch("touchStart", [dict(x=x, y=y, id=2)])
        touch("touchEnd", [])
        host.event("input.state", lambda p: p["state"]["buttons"] == ["left"])
        assert sum(event == "input.absolute" for event, _ in host.history) == absolute_count
        host.event("input.state", lambda p: not p["state"]["buttons"])
        tools(True)
        page.locator("#modeDirect").tap()
        assert page.locator("#modeDirect").get_attribute("aria-pressed") == "true"
        tools(False)
        page.locator("#video").tap()
        host.event("input.absolute")
        print("Touchpad motion on Host:", delta["dx"], delta["dy"], flush=True)
        devtools.detach()
    tools(True)
    page.locator("#keyboard").click()
    page.keyboard.insert_text("b")
    host.event("input.state", lambda p: p["state"]["keys"] == [5])
    page.locator("#typing").press("a")
    host.event("input.state", lambda p: p["state"]["keys"] == [4])
    if page.locator("#typing").is_visible():
        tools(True)
        page.locator("#keyboard").click()
    tools(True)
    page.locator("#hudDetails summary").click()
    page.wait_for_timeout(1200)
    if screenshots:
        page.screenshot(path=ROOT / "apps/web/docs/remote.png")
    print(
        "Browser HUD:", page.locator("#hud").inner_text().replace("\n", " "), flush=True
    )
    tools(False)
    if remote_windows:
        page.evaluate("""() => {
          globalThis.testOriginalVideo = document.querySelector('#video');
          globalThis.testOriginalStream = testOriginalVideo.srcObject;
          globalThis.testOriginalPeer = testPeer;
        }""")
        if engine == "chromium":
            tools(True)
            with page.expect_popup() as popup_info:
                page.locator("#detachWindow").tap()
            popup = popup_info.value
            assert popup.url == "about:blank"
            popup.locator("#returnWindow").wait_for()
            popup.locator("#video").wait_for()
            popup.locator("#video").tap()
            host.event("input.absolute")
            host.event("input.state", lambda p: p["state"]["buttons"] == ["left"])
            popup.locator("#video").press("z")
            host.event("input.state", lambda p: p["state"]["keys"] == [29])
            assert page.locator("#detachedSession").is_visible()
            assert page.evaluate("testOriginalVideo.srcObject === testOriginalStream && testOriginalPeer === testPeer")
            popup.close()
            wait_js("document.querySelector('#video') === testOriginalVideo")
            assert not page.locator("#detachedSession").is_visible()
            assert page.evaluate("testOriginalVideo.srcObject === testOriginalStream && testOriginalPeer === testPeer")
        # Safari's no-PiP/blocked-popup fallback stays interactive without reconnecting.
        page.evaluate("window.open = () => null")
        tools(True)
        page.locator("#detachWindow").tap()
        wait_js("document.querySelector('#remote').classList.contains('immersive')")
        assert page.evaluate("testOriginalVideo.srcObject === testOriginalStream && testOriginalPeer === testPeer")
        assert "本页全屏" in page.locator("#remoteNotice").inner_text()

    page.set_viewport_size({"width": 844, "height": 390})
    assert_stage()
    assert page.evaluate(
        "document.documentElement.scrollWidth<=innerWidth && document.querySelector('video').videoWidth>0"
    )
    page.set_viewport_size({"width": 390, "height": 844})
    host.rpc("session.permissions.set", {"input": False})
    wait_js("document.querySelector('#keyboard').disabled")
    tools(True)
    assert all(page.locator(button).is_disabled() for button in ["#modeTrackpad", "#modeDirect"])
    tools(False)
    count = sum(event in ("input.absolute", "input.motion") for event, _ in host.history)
    page.locator("#video").tap()
    page.locator("#disconnect").click()
    assert host.event("session.closed")["reason"] == "user"
    assert sum(event in ("input.absolute", "input.motion") for event, _ in host.history) == count
    assert not page.locator("#remote").is_visible()
    assert not page.locator("#remote").evaluate("r => r.classList.contains('immersive')")
    page.locator("#logout").click()
    page.locator("#switchAuth").click()
    login("visitor@example.test")
    assert not page.locator(".device").count()
    assist = host.rpc("assist.create", {"scopes": ["view"]})
    page.locator("[name=code]").fill(assist["code"])
    page.locator("#assist button").click()
    invitation = approve(["view"])
    assert not invitation["same_account"] and invitation["grant_id"]
    assert invitation["verification"] in page.locator("#verification").inner_text()
    assert (
        page.locator("#keyboard").is_disabled() and page.locator("#sound").is_disabled()
    )
    page.locator("#disconnect").click()
    page.locator("#logout").click()
    page.reload()
    assert page.locator("#auth").is_visible()
    login(email)
    assert [d["display_name"] for d in host.rpc("devices.list")["devices"]] == ["工作室 Mac"]
    cached = page.evaluate(
        """async()=>{await navigator.serviceWorker.ready;return (await Promise.all((await caches.keys()).map(async k=>(await (await caches.open(k)).keys()).map(r=>new URL(r.url).pathname)))).flat()}"""
    )
    assert (
        "/" in cached
        and "/app/" in cached
        and all(
            p in ["/", "/app/", "/manifest.webmanifest", "/apple-touch-icon.png"]
            or p.startswith("/assets/")
            for p in cached
        )
    )
    page.locator(".device .connect-device").click()
    host.event("session.invited")
    m3.close_process(host.proc)
    page.locator("#home").wait_for(timeout=10000)
    page.get_by_text("对端已离线", exact=True).first.wait_for(timeout=5000)
    print("Go directory offline event ended the outstanding invitation.", flush=True)
    page.locator("#logout").click()
    page.locator("#login").wait_for()
    ctx.set_offline(True)
    page.reload(wait_until="domcontentloaded")
    assert page.locator("#submit").is_visible()
    assert not page.locator("#home").is_visible()
    page.locator(".site-link").click()
    assert page.locator("#downloads").is_visible()
    page.locator("#download-ios .package").click()
    assert page.locator("#login").is_visible()
    page.goto(url + "/app")
    assert page.url == url + "/app/" and page.locator("#login").is_visible()
    print(
        "Device identity reuse, scoped assistance and shell-only cache passed.",
        flush=True,
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--legacy-ed25519", action="store_true")
    parser.add_argument("--relay-host", action="store_true")
    parser.add_argument("--home-screenshots", action="store_true")
    parser.add_argument("--screenshots", action="store_true")
    parser.add_argument("--remote-windows", action="store_true")
    parser.add_argument("--engine", choices=["chromium", "webkit"], default="chromium")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp, contextlib.ExitStack() as stack:
        run(
            stack,
            Path(tmp),
            args.screenshots,
            args.engine,
            args.legacy_ed25519,
            args.relay_host,
            args.home_screenshots,
            args.remote_windows,
        )
