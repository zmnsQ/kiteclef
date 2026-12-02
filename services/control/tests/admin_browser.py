"""Exercise admin enrollment and operations on a disposable loopback HTTPS server.

Run with Python Playwright and its Chromium browser installed. Pass --screenshots
to update the three admin previews. Only ephemeral test credentials are used.
"""
import argparse
import base64
import hmac
import os
import re
from pathlib import Path
import secrets
import socket
import ssl
import struct
import subprocess
import tempfile
import time
import urllib.request
from contextlib import ExitStack

from playwright.sync_api import expect, sync_playwright

ROOT = Path(__file__).resolve().parents[1]
SHOTS = ROOT.parent.parent / "docs/architecture/screenshots"


def otp(secret, offset=0):
    counter = int(time.time()) // 30 + offset
    digest = hmac.digest(base64.b32decode(secret), struct.pack(">Q", counter), "sha1")
    pos = digest[-1] & 15
    return f"{(struct.unpack_from('>I', digest, pos)[0] & 0x7fffffff) % 1000000:06}"


def service(stack, temp, initial, postgres):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    cert, key, binary = [str(temp / name) for name in ("cert.pem", "key.pem", "control")]
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                    "-subj", "/CN=localhost", "-days", "1", "-keyout", key, "-out", cert],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    subprocess.run(["go", "build", "-o", binary, "./cmd/control"], cwd=ROOT, check=True)
    addr = f"127.0.0.1:{port}"
    env = {"CONTROL_ADDR": addr, "TLS_CERT": cert, "TLS_KEY": key, "ADMIN_TOKEN": initial,
           "CONTROL_KEY": secrets.token_urlsafe(32), "PATH": os.environ["PATH"]}
    if postgres:
        data = str(temp / "db")
        subprocess.run(["initdb", "-D", data, "-A", "trust", "-U", "postgres", "--no-locale", "--encoding=UTF8"],
                       check=True, stdout=subprocess.DEVNULL)
        command = ["pg_ctl", "-D", data, "-w"]
        subprocess.run([*command, "-l", str(temp / "pg.log"), "-o", f"-k {temp} -h '' -p {port}", "start"],
                       check=True, stdout=subprocess.DEVNULL)
        stack.callback(subprocess.run, [*command, "-m", "fast", "stop"], check=True, stdout=subprocess.DEVNULL)
        env["DATABASE_URL"] = f"postgresql:///postgres?user=postgres&host={temp}&port={port}&sslmode=disable"
    origin = f"https://localhost:{port}"
    server = None

    def stop():
        nonlocal server
        if server is not None:
            server.terminate()
            server.wait(7)
            server = None

    def start():
        nonlocal server
        if server is not None:
            stop()
            env.pop("ADMIN_TOKEN", None)
        server = subprocess.Popen([binary], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(100):
            try:
                with urllib.request.urlopen(origin + "/healthz", context=ssl._create_unverified_context(), timeout=1) as r:
                    if r.status == 204:
                        return
            except OSError:
                time.sleep(.05)
        raise RuntimeError("local control did not start")
    stack.callback(stop)
    start()
    return origin, start


def endpoint(browser, origin, email, password):
    ctx = browser.new_context(ignore_https_errors=True)
    page = ctx.new_page()
    page.goto(origin + "/app/")
    page.evaluate("""async ([email, password]) => {
      const {Api, Signals} = await import('/assets/api.js');
      window.api = new Api();
      await api.login(email, password);
      window.signals = new Signals(api);
      await signals.open();
      signals.ws.addEventListener('close', e => window.closedFrame = [e.code, e.reason]);
    }""", [email, password])
    return page


def run(screenshots, postgres):
    initial = secrets.token_urlsafe(32)
    password = "Mfa!" + secrets.token_urlsafe(24)
    account_password = secrets.token_urlsafe(24)
    with ExitStack() as stack:
        temp = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        origin, restart = service(stack, temp, initial, postgres)
        pw = stack.enter_context(sync_playwright())
        channel = None if Path(pw.chromium.executable_path).exists() else "chrome"
        browser = pw.chromium.launch(channel=channel, args=["--allow-insecure-localhost"])
        stack.callback(browser.close)
        ctx = browser.new_context(ignore_https_errors=True, viewport={"width": 1440, "height": 900}, locale="zh-CN")
        page = ctx.new_page()
        page.set_default_timeout(10000)
        errors = []
        page.on("pageerror", lambda error: errors.append(str(error)))
        page.on("response", lambda r: print(r.status, r.url.split("/admin/")[-1], flush=True) if "/passkey/" in r.url else None)
        cdp = ctx.new_cdp_session(page)
        cdp.send("WebAuthn.enable")
        authenticator = cdp.send("WebAuthn.addVirtualAuthenticator", {"options": {"protocol": "ctap2", "transport": "internal",
                 "hasResidentKey": True, "hasUserVerification": True, "isUserVerified": True,
                 "automaticPresenceSimulation": True}})
        def shot(name):
            if screenshots:
                page.screenshot(path=str(SHOTS / (name + ".png")), animations="disabled")

        def fill_form(action, fields, button=None):
            form = page.locator('form[action="' + action + '"]').first
            for field, value in fields.items():
                control = form.locator('[name="' + field + '"]')
                if control.evaluate("el => el.tagName") == "SELECT":
                    control.select_option(value)
                else:
                    control.fill(value)
            form.locator(button or "button").click()
            page.wait_for_load_state()

        def section(name):
            page.goto(origin + "/admin?section=" + name)

        assert page.goto(origin + "/admin").status == 401
        shot("admin_login")
        fill_form("/admin/login", {"username": "admin", "password": initial})
        expect(page).to_have_url(origin + "/admin/setup")
        assert page.goto(origin + "/admin").url.endswith("/admin/setup")
        fill_form("/admin/setup/credentials", {"username": "team.operator", "password": password})
        expect(page.locator(".qr")).to_be_visible()
        secret = page.locator("#manual-secret").inner_text()
        shot("admin_setup")
        fill_form("/admin/setup/totp", {"code": otp(secret, -1)})
        expect(page.locator(".codes code")).to_have_count(8)
        recovery = page.locator(".codes code").first.inner_text()
        page.locator('[data-passkey="setup"]').click()
        expect(page.get_by_role("heading", name="运行概览")).to_be_visible()
        assert not any(c["name"] == "rd_admin_flow" for c in ctx.cookies())
        session = next(c for c in ctx.cookies() if c["name"] == "rd_admin_session")
        assert session["secure"] and session["httpOnly"] and session["sameSite"] == "Strict"
        if postgres:
            restart()
            assert page.goto(origin + "/admin").status == 200
            print("PostgreSQL restart preserved enrolled profile and session after removing bootstrap token", flush=True)
        old = page.request.get(origin + "/admin", headers={"Authorization": "Basic " + base64.b64encode(("admin:" + initial).encode()).decode(), "Cookie": ""})
        assert old.status == 401
        fill_form("/admin/logout", {})
        fill_form("/admin/login", {"username": "admin", "password": initial})
        expect(page.get_by_role("alert")).to_contain_text("无效")
        fill_form("/admin/login", {"username": "team.operator", "password": password})
        fill_form("/admin/login/totp", {"code": otp(secret)})
        page.locator('[data-passkey="login"]').click()
        expect(page.get_by_role("heading", name="运行概览")).to_be_visible()
        print("bootstrap, TOTP enrollment, CDP passkey creation, logout and three-factor login passed", flush=True)

        section("accounts")
        email = "studio@example.test"
        for addr in (email, "design@example.test", "support@example.test"):
            fill_form("/admin/accounts/create", {"email": addr, "password": account_password, "limit": "100"})
        row = page.locator("tr").filter(has_text=email)
        row.locator('input[name="limit"]').fill("200")
        row.locator('form[action="/admin/quota"] button').click()

        host = endpoint(browser, origin, email, account_password)
        viewer = endpoint(browser, origin, email, account_password)
        host_id = host.evaluate("api.identity.id")
        host.evaluate("""async () => {
          const {sign,frameHash} = await import('/assets/identity.js');
          signals.onpeer = async f => {
            if (f.type !== 'session.invite') return;
            const accept = {v:1,id:crypto.randomUUID(),sid:f.sid,type:'session.accept',from:api.identity.id,
              to:f.from,generation:1,key_version:1,payload:{mode:'builtin.rtc',granted:['view'],
              invite_hash:await frameHash(f),expires_at:new Date(Date.now()+300000).toISOString().slice(0,19)+'Z'}};
            accept.sig=await sign(api.identity,'signal',accept);
            await signals.request(accept);window.acceptedSession=f.sid;
          };
        }""")
        sid = viewer.evaluate("""async host => {
          const {sign} = await import('/assets/identity.js');
          const sid = crypto.randomUUID();
          const frame = {v:1,id:crypto.randomUUID(),sid,type:'session.invite',from:api.identity.id,
            to:host,generation:1,key_version:1,payload:{mode:'builtin.rtc',scopes:['view'],
            formats:[{width:1280,height:720,fps:30,codec:'h264',chroma:'420',depth:8,hdr:false}],
            expires_at:new Date(Date.now()+55000).toISOString().replace(/\\.\\d{3}Z$/,'Z')}};
          frame.sig=await sign(api.identity,'signal',frame);
          await signals.request(frame);return sid;
        }""", host_id)
        host.wait_for_function("sid => window.acceptedSession === sid", arg=sid)
        page.goto(origin + "/admin")
        shot("admin_console")
        section("devices")
        expect(page.locator("#sessions")).to_contain_text(sid)
        page.locator('form[action="/admin/sessions/terminate"] button').click()
        for ep in (host, viewer):
            ep.wait_for_function("window.closedFrame?.[0] === 1008")
            assert ep.evaluate("closedFrame[1]") == "session.close " + sid

        host.evaluate("signals.open()")
        section("devices")
        page.locator('form[action="/admin/devices/disconnect"] button').click()
        host.wait_for_function("signals.ws.readyState === WebSocket.CLOSED")
        device_row = page.locator('form[action="/admin/devices/revoke"]').filter(has=page.locator('input[value="' + host_id + '"]'))
        device_row.locator("..").locator("summary").click()
        device_row.locator("button").click()
        expect(page.get_by_text("已吊销", exact=True)).to_be_visible()

        section("accounts")
        def account_action(path, fields=None):
            target = page.locator("tr").filter(has_text=email)
            target.locator("summary").click()
            f = target.locator('form[action="' + path + '"]')
            for k,v in (fields or {}).items():
                f.locator('[name="' + k + '"]').fill(v)
            f.locator("button").click()
            page.wait_for_load_state()
        account_action("/admin/accounts/status")
        expect(page.get_by_text("已禁用", exact=True)).to_be_visible()
        account_action("/admin/accounts/status")
        account_action("/admin/accounts/revoke-sessions")
        account_action("/admin/accounts/password", {"password": secrets.token_urlsafe(24)})
        section("registration")
        invite_form = page.locator('form[action="/admin/invites"]')
        mode = page.locator('select[name="mode"]')
        user_ctx = browser.new_context(ignore_https_errors=True)
        stack.callback(user_ctx.close)

        def register(addr, code=None):
            body = {"email": addr + "@example.test", "password": account_password}
            if code is not None:
                body["invite_code"] = code
            return user_ctx.request.post(origin + "/v1/auth/register", data=body)

        expect(mode).to_have_value("closed")
        expect(invite_form).to_have_count(0)
        assert register("closed-registration").status == 403
        fill_form("/admin/settings/registration", {"mode": "open"})
        expect(mode).to_have_value("open")
        expect(invite_form).to_have_count(0)
        assert register("open-registration").status == 201

        fill_form("/admin/settings/registration", {"mode": "invite"})
        expect(mode).to_have_value("invite")
        expect(invite_form.locator('input[name="code"]')).to_be_visible()
        assert register("invitation-required").status == 403

        manual = "A7B3C9"
        fill_form("/admin/invites", {"code": manual, "duration": "7d", "note": "指定邀请码测试"})
        expect(page.get_by_role("status")).to_contain_text("邀请码")
        expect(page.locator(".recovery code")).to_have_text(manual)
        section("registration")
        expect(page.locator(".recovery code")).to_have_count(0)
        custom_row = page.get_by_role("row").filter(has_text="指定邀请码测试")
        expect(custom_row).to_be_visible()
        expect(custom_row).not_to_contain_text(manual)
        assert register("invited-member", manual.lower()).status == 201
        assert register("reused-invite", manual).status == 403
        section("registration")
        expect(custom_row).to_have_count(0)

        fill_form("/admin/invites", {"code": "", "duration": "24h", "note": "自动邀请码测试"})
        generated = page.locator(".recovery code").inner_text()
        assert re.fullmatch(r"(?=.*[A-Z])(?=.*[0-9])[A-Z0-9]{6}", generated)
        section("registration")
        random_row = page.get_by_role("row").filter(has_text="自动邀请码测试")
        expect(random_row).not_to_contain_text(generated)
        random_row.get_by_role("button", name="作废").click()
        expect(page.get_by_role("status")).to_contain_text("作废")
        expect(random_row).to_have_count(0)
        assert register("revoked-invite", generated).status == 403
        print("closed/open/invite policies, six-character manual and automatic invitations, "
              "lowercase redemption, one-time use and revocation passed", flush=True)
        section("audit")
        for event in ("session.terminate", "device.revoke", "device.disconnect", "account.disable",
                      "account.enable", "account.password_reset", "account.sessions_revoke",
                      "invite.revoke", "registration.update"):
            expect(page.get_by_role("cell").filter(has_text=event).first).to_be_visible()

        section("security")
        expect(page.get_by_text("我的设备", exact=True)).to_be_visible()
        cdp.send("WebAuthn.setAutomaticPresenceSimulation", {"authenticatorId": authenticator["authenticatorId"], "enabled": False})
        cdp.send("WebAuthn.addVirtualAuthenticator", {"options": {"protocol": "ctap2", "transport": "usb",
                 "hasResidentKey": True, "hasUserVerification": True, "isUserVerified": True, "automaticPresenceSimulation": True}})
        page.locator("#passkey-name").fill("备用密钥")
        page.locator('[data-passkey="security"]').click()
        backup_key = page.locator(".key").filter(has_text="备用密钥")
        expect(backup_key).to_be_visible()
        backup_key.locator("summary").click()
        rename = backup_key.locator('form[action$="/rename"]')
        rename.locator('[name="name"]').fill("便携密钥")
        rename.locator("button").click()
        expect(page.get_by_text("便携密钥", exact=True)).to_be_visible()
        first_device = page.locator(".key").filter(has_text="我的设备")
        first_device.locator("summary").click()
        first_device.locator('form[action$="/remove"] button').click()
        expect(page.get_by_text("我的设备", exact=True)).to_have_count(0)
        updated = "Updated!" + secrets.token_urlsafe(24)
        fill_form("/admin/security/password", {"old_password": password, "password": updated})
        password = updated
        fill_form("/admin/security/recovery", {})
        expect(page.locator(".codes code")).to_have_count(8)
        new_code = page.locator(".codes code").first.inner_text()
        fill_form("/admin/logout", {})
        fill_form("/admin/login", {"username": "team.operator", "password": password})
        fill_form("/admin/login/totp", {"code": recovery})
        expect(page.get_by_role("alert")).to_contain_text("无效")
        fill_form("/admin/login/totp", {"code": new_code})
        page.locator('[data-passkey="login"]').click()
        expect(page.get_by_role("heading", name="运行概览")).to_be_visible()
        assert not errors, errors
        print("real device registration, signed WSS, both close reasons, account, invitation and recovery operations passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--screenshots", action="store_true")
    parser.add_argument("--postgres", action="store_true", help="start a private disposable PostgreSQL cluster and verify restart")
    args = parser.parse_args()
    run(args.screenshots, args.postgres)
