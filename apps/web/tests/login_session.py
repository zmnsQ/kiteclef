"""Exercise persistent PWA login against the Go service and a loopback TLS mailbox."""

import base64
import contextlib
import os
from email import policy
from email.parser import BytesParser
from pathlib import Path
from queue import Queue
import re
import secrets
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from urllib.request import urlopen

from playwright.sync_api import expect, sync_playwright

ROOT = Path(__file__).resolve().parents[3]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "tests/interop"))
import m3


class Mailbox(socketserver.StreamRequestHandler):
    def handle(self):
        def reply(line):
            self.wfile.write((line + "\r\n").encode())

        reply("220 localhost")
        while line := self.rfile.readline():
            command = line.split(None, 1)[0].upper()
            if command == b"EHLO":
                reply("250-localhost")
                reply("250 AUTH PLAIN")
            elif command == b"AUTH":
                submitted = base64.b64decode(line.split()[2])
                assert submitted == b"\0sender@example.test\0" + self.server.secret.encode()
                reply("235 accepted")
            elif command in (b"MAIL", b"RCPT"):
                reply("250 OK")
            elif command == b"DATA":
                reply("354 ready")
                lines = []
                while (line := self.rfile.readline()) not in (b".\r\n", b""):
                    lines.append(line)
                msg = BytesParser(policy=policy.default).parsebytes(b"".join(lines))
                match = re.search(r"(?m)^([0-9]{6})\r?$", msg.get_content())
                self.server.messages.put((msg["To"].addresses[0].addr_spec, str(msg["Subject"]), match[1]))
                reply("250 accepted")
            elif command == b"QUIT":
                reply("221 bye")
                return
            else:
                reply("500 unsupported command")


def exercise(browser, pw, origin, inbox, engine):
    context = browser.new_context(**pw.devices["iPhone 13"], ignore_https_errors=True)
    if engine.endswith("compat"):
        context.add_init_script("Object.defineProperty(navigator, 'locks', {value: undefined})")
    errors = []
    try:
        page = context.new_page()
        page.on("pageerror", lambda e: errors.append(str(e)))
        email = f"{engine}@example.test"
        password = secrets.token_urlsafe(18)
        page.goto(origin + "/app/")

        # Create a new account, then explicitly log out of the registration session.
        page.locator("#switchAuth").click()
        page.locator("[name=email]").fill(email)
        page.locator("[name=password]").fill(password)
        page.locator("#submit").click()
        expect(page.locator("#home")).to_be_visible()
        page.locator("#logout").click()
        expect(page.locator("#login")).to_be_visible()

        def password_login():
            page.locator("[name=email]").fill(email)
            page.locator("[name=password]").fill(password)
            page.locator("#submit").click()

        password_login()
        expect(page.locator("#mfaForm")).to_be_visible()
        expect(page.locator("#resendLoginCode")).to_be_disabled()
        expect(page.locator("#mfaForm [name=remember]")).to_be_checked()
        recipient, subject, code = inbox.get(timeout=3)
        assert recipient == email and "登录" in subject
        page.locator("#loginEmailCode").fill("111111" if code == "000000" else "000000")
        page.locator("#verifyLogin").click()
        expect(page.locator("#mfaNotice")).to_contain_text("验证码无效")
        page.locator("#loginEmailCode").fill(code)
        page.locator("#verifyLogin").click()
        expect(page.locator("#home")).to_be_visible()
        page.locator("#openAccountSettings").click()
        expect(page.locator("#trustedDevices")).to_contain_text("当前设备")
        first = {c["name"]: c for c in context.cookies(origin)}
        for name in ("kc_device_trust", "kc_refresh"):
            assert first[name]["httpOnly"] and first[name]["secure"] and first[name]["sameSite"] == "Strict"

        page.reload()
        expect(page.locator("#home")).to_be_visible()
        second = context.new_page()
        second.goto(origin + "/app/")
        expect(second.locator("#home")).to_be_visible()
        second.bring_to_front()
        second.wait_for_function("!document.hidden")
        expect(second.locator("#home")).to_have_attribute("aria-busy", "false")
        with second.expect_response(lambda r: r.url.endswith("/v1/auth/refresh") and r.ok):
            second.evaluate("document.dispatchEvent(new Event('visibilitychange'))")
        assert next(c["value"] for c in context.cookies(origin) if c["name"] == "kc_refresh") != first["kc_refresh"]["value"]
        # Concurrent requests from different tabs must not present the same spent cookie.
        renew = """() => { window.pendingRenew = import('/assets/api.js').then(async ({Api}) => {
          const client = new Api(); await client.renew(); return client.email;
        }); }"""
        page.evaluate(renew)
        second.evaluate(renew)
        assert page.evaluate("window.pendingRenew") == email
        assert second.evaluate("window.pendingRenew") == email
        second.close()
        page.bring_to_front()
        expect(page.locator("#home")).to_be_visible()

        page.locator("#logout").click()
        expect(page.locator("#login")).to_be_visible()
        assert "kc_device_trust" in [c["name"] for c in context.cookies(origin)]
        password_login()
        expect(page.locator("#home")).to_be_visible()
        assert inbox.empty()
        page.locator("#openAccountSettings").click()
        page.locator("#trustedDevices button").click()
        expect(page.locator("#trustedDevices")).to_contain_text("暂无")
        page.locator("#closeAccountSettings").click()
        page.locator("#logout").click()
        expect(page.locator("#login")).to_be_visible()
        password_login()
        expect(page.locator("#mfaForm")).to_be_visible()
        assert inbox.get(timeout=3)[0] == email
        assert not errors, errors
        print(f"{engine}: email MFA, trust, reload, new tab, foreground, logout and removal passed", flush=True)
    finally:
        context.close()


def main():
    with contextlib.ExitStack() as stack:
        work = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        subprocess.run(["go", "build", "-o", work / "control", "./cmd/control"], cwd=ROOT/"services/control", check=True)
        cert, key = m3.certificates(work)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, key)
        server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Mailbox)
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        server.messages = Queue()
        server.secret = secrets.token_urlsafe(16)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.server_close)
        stack.callback(server.shutdown)
        port = m3.ephemeral_port()
        origin = f"https://127.0.0.1:{port}"
        proc = subprocess.Popen([work/"control"], env={
            "PATH":os.environ["PATH"], "HOME":os.environ["HOME"], "REGISTRATION_MODE":"open",
            "CONTROL_ADDR":f"127.0.0.1:{port}", "TLS_CERT":str(cert), "TLS_KEY":str(key),
            "RD_LOGIN_EMAIL_2FA":"true", "RD_SMTP_HOST":"127.0.0.1", "RD_SMTP_PORT":str(server.server_address[1]),
            "RD_SMTP_CA_FILE":str(work/"ca.pem"), "RD_SMTP_USERNAME":"sender@example.test",
            "RD_SMTP_PASSWORD":server.secret,
        })
        stack.callback(m3.close_process, proc)
        ca = ssl.create_default_context(cafile=str(work/"ca.pem"))
        for _ in range(100):
            try:
                with urlopen(origin+"/healthz", context=ca, timeout=1) as resp:
                    assert resp.status == 204
                break
            except OSError:
                time.sleep(.05)
        pw = stack.enter_context(sync_playwright())
        for engine in ("chrome", "webkit", "webkit-compat"):
            browser = (pw.chromium.launch(channel="chrome", args=["--ignore-certificate-errors"])
                       if engine == "chrome" else pw.webkit.launch())
            try:
                exercise(browser, pw, origin, server.messages, engine)
            finally:
                browser.close()

if __name__ == "__main__":
    main()
