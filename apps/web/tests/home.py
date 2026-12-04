"""Exercise the native download links and the PWA entry before media interop."""

from urllib.parse import urlparse

RELEASE = "https://github.com/zmnsQ/kiteclef/releases"
VERSION = "0.2.5"
TAG = f"v{VERSION}"
PACKAGES = [
    "macos-universal.dmg", "android-arm64-v8a-release.apk", "android-universal-release.apk",
    *(f"windows-{arch}{suffix}" for arch in ("x64", "arm64")
      for suffix in ("-setup.exe", "-portable.zip", ".msix")),
]
ASSETS = {f"{RELEASE}/download/{TAG}/Kiteclef-{VERSION}-{name}" for name in PACKAGES}
ASSETS.add(f"{RELEASE}/download/{TAG}/SHA256SUMS.txt")


def check_windows_packages(page):
    for arch in ("x64", "arm64"):
        packages = page.locator(f"#download-windows-{arch} a.package")
        assert packages.first.get_attribute("href").endswith(f"-{arch}-setup.exe")
        msix = packages.filter(has_text="未签名，推荐 EXE 安装")
        assert msix.is_visible() and msix.get_attribute("href").endswith(f"-{arch}.msix")
        assert "未签名" in msix.get_attribute("aria-label")


def check_home(browser, mobile, origin, output=None):
    desktop = browser.new_page(
        viewport={"width": 1440, "height": 980}, ignore_https_errors=True
    )
    try:
        desktop.goto(origin)
        assert "手中牵线" in desktop.locator("h1").inner_text()
        assert not desktop.locator("#login").count()
        hrefs = desktop.locator("a").evaluate_all("(links) => links.map(a => a.href)")
        assert {u for u in hrefs if "/releases/download/" in u} == ASSETS
        assert RELEASE in hrefs and f"{RELEASE}/tag/{TAG}" in hrefs
        for platform in ("macos", "windows-x64", "windows-arm64", "android"):
            badge = desktop.locator(f"#download-{platform} h3 small")
            assert badge.inner_text() == TAG
        assert hrefs.count(f"{RELEASE}/download/{TAG}/SHA256SUMS.txt") == 1
        check_windows_packages(desktop)
        assert desktop.locator("#site-nav").is_visible()
        assert desktop.evaluate("document.documentElement.scrollWidth===innerWidth")
        if output:
            desktop.screenshot(path=output / "home.png", full_page=True, scale="css")
        desktop.add_init_script(
            "Object.defineProperty(navigator, 'standalone', {value: true})"
        )
        desktop.goto(origin)
        desktop.wait_for_url(origin + "/app/")
        assert desktop.locator("#login").is_visible()
        assert not desktop.locator("#install").is_visible()
        desktop.locator(".site-link").click()
        desktop.wait_for_url(origin + "/#downloads")
        desktop.locator("#downloads").wait_for(state="visible")
    finally:
        desktop.close()

    mobile.goto(origin)
    check_windows_packages(mobile)
    assert mobile.evaluate("document.documentElement.scrollWidth===innerWidth")
    mobile.locator("#download-ios.recommended").wait_for()
    assert mobile.locator(".platform-card").first.get_attribute("id") == "download-ios"
    assert (
        mobile.locator("#download-cta").get_attribute("href").endswith("#download-ios")
    )
    if output:
        mobile.screenshot(path=output / "home-mobile.png", scale="css")
    mobile.locator("#nav-toggle").click()
    assert mobile.locator("#site-nav").is_visible()
    mobile.locator('#site-nav a[href="/app/"]').click()
    assert urlparse(mobile.url).path == "/app/"
    assert mobile.locator("#login").is_visible()
    mobile.locator(".site-link").click()
    assert urlparse(mobile.url).path == "/"
    mobile.locator("#download-ios .package").click()
    assert urlparse(mobile.url).path == "/app/"
