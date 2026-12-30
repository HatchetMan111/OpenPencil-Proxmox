#!/usr/bin/env python3
"""UI-, PWA- und Layout-Check für OpenPencil (Playwright/Chromium).

Prüft eine laufende Instanz (HTTPS, selbstsigniertes Zertifikat → ignore_https_errors):
  - Öffentliche Seiten: /welcome, /auth/sign-in, /auth/sign-up
  - Angemeldet: / (Workspace-Start), DOC_URL (Editor), /admin (Konsole)
  - Mobile 320/360/375/390/414/430 px + Tablet 768 + Desktop 1024/1280/1440/1920:
    kein horizontales Scrollen, keine Überläufer, Inputs >= 16 px (iOS-Zoom),
    Touch-Ziele >= 40 px (Upstream-UI → als Hinweise geloggt)
  - PWA: Manifest-Link, Felder, Icons 192/512/maskable, apple-touch-icon 180,
    viewport-fit=cover, theme-color, /sw.js
  - Browser-Konsole/Netzwerk: echte Fehler (erwartete 401-Session-Checks und
    MCP-localhost-Sondierung werden gefiltert)

Usage:
  BASE_URL=https://10.120.1.238 OP_EMAIL=admin@example.test OP_PASSWORD=… \
    DOC_URL=https://10.120.1.238/documents/<id> \
    SHOTS_DIR=/tmp/op-shots python3 harness/ui_check.py
"""
from __future__ import annotations

import json
import os
import sys
import urllib.error
import urllib.request

from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "https://127.0.0.1").rstrip("/")
EMAIL = os.environ.get("OP_EMAIL", "")
PASSWORD = os.environ.get("OP_PASSWORD", "")
DOC_URL = os.environ.get("DOC_URL", "")
SHOTS = os.environ.get("SHOTS_DIR", "")
MOBILE_WIDTHS = [320, 360, 375, 390, 414, 430]
DESKTOP_WIDTHS = [768, 1024, 1280, 1440, 1920]
HEIGHT = 900
CHROME_ARGS = ["--use-gl=swiftshader", "--enable-webgl", "--ignore-gpu-blocklist"]

PASSED = 0
ISSUES: list[str] = []
UPSTREAM: list[str] = []
VERBOSE = bool(os.environ.get("UI_VERBOSE"))


def ok(msg: str) -> None:
    global PASSED
    PASSED += 1
    if VERBOSE:
        print(f"  ✔ {msg}")


def issue(msg: str) -> None:
    ISSUES.append(msg)
    print(f"  ✘ {msg}")


def upstream(msg: str) -> None:
    if msg not in UPSTREAM:
        UPSTREAM.append(msg)
    if VERBOSE:
        print(f"  ℹ Upstream: {msg}")


def http_status(url: str) -> tuple[int, str]:
    try:
        ctx = _insecure_ssl_ctx()
        req = urllib.request.Request(url)
        with urllib.request.urlopen(req, timeout=15, context=ctx) as resp:
            return resp.status, resp.headers.get("Content-Type", "")
    except urllib.error.HTTPError as e:
        return e.code, ""
    except Exception:
        return 0, ""


def _insecure_ssl_ctx():
    import ssl
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


AUDIT_JS = r"""
() => {
  const de = document.documentElement, body = document.body;
  const winW = window.innerWidth;
  const overflow = Math.max(de.scrollWidth, body.scrollWidth) - winW;
  const sx0 = window.scrollX;
  window.scrollTo(200, 0);
  const scrolledX = window.scrollX;
  window.scrollTo(sx0, window.scrollY);
  const visible = el => {
    const r = el.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0) return false;
    const s = getComputedStyle(el);
    return s.display !== 'none' && s.visibility !== 'hidden' && s.opacity !== '0';
  };
  const clippedByAncestor = el => {
    for (let p = el.parentElement; p && p !== body && p !== de; p = p.parentElement) {
      const s = getComputedStyle(p);
      if (['auto', 'scroll', 'hidden', 'clip'].includes(s.overflowX)) return true;
      if (s.clipPath && s.clipPath !== 'none') return true;
    }
    return false;
  };
  const overflowers = [];
  for (const el of document.querySelectorAll('body *')) {
    if (!visible(el)) continue;
    const r = el.getBoundingClientRect();
    if ((r.right > winW + 1 || r.left < -1) && !clippedByAncestor(el)) {
      overflowers.push(el.tagName.toLowerCase() + '.' + String(el.className || '').slice(0, 40) + ' right=' + Math.round(r.right));
    }
  }
  const inputs = [...document.querySelectorAll('input, select, textarea')].filter(visible).map(el => ({
    name: el.name || el.id || el.type || '',
    fs: parseFloat(getComputedStyle(el).fontSize) || 0,
    h: Math.round(el.getBoundingClientRect().height),
  }));
  const targets = [...document.querySelectorAll('button, a[href], input, select, textarea')]
    .filter(visible)
    .map(el => ({ tag: el.tagName.toLowerCase(), name: el.name || el.id || (el.innerText || '').trim().slice(0, 20), h: Math.round(el.getBoundingClientRect().height) }));
  const smallTargets = targets.filter(t => t.h < 40);
  return {
    overflow, scrolledX,
    overflowX: getComputedStyle(de).overflowX,
    overflowers: overflowers.slice(0, 10),
    inputs, smallTargets: smallTargets.slice(0, 12), smallCount: smallTargets.length,
    bodyText: body.innerText.slice(0, 200),
  };
}
"""

# Erwartete Konsolen-/Netzwerkfehler der Upstream-App (keine Installer-Fehler):
EXPECTED_ERROR_PATTERNS = [
    "/api/account/status",
    "401",
    "127.0.0.1:7600",
    "ERR_CONNECTION_REFUSED",
    "SSL certificate error occurred when fetching the script",
    "ERR_CERT",
    "net::ERR_ABORTED",
    "/api/account/locale",
]


def is_expected_error(msg: str) -> bool:
    return any(p in msg for p in EXPECTED_ERROR_PATTERNS)


def login_state(browser) -> dict:
    ctx = browser.new_context(viewport={"width": 1440, "height": 900}, locale="en-US",
                              ignore_https_errors=True)
    page = ctx.new_page()
    last = None
    for attempt in range(3):
        try:
            page.goto(BASE + "/auth/sign-in", wait_until="domcontentloaded", timeout=45000)
            page.wait_for_selector("#portal-account-email", timeout=20000)
            last = None
            break
        except Exception as e:  # noqa: BLE001
            last = e
            page.wait_for_timeout(2000)
    if last is not None:
        raise last
    page.fill("#portal-account-email", EMAIL)
    page.fill("#portal-account-password", PASSWORD)
    page.click("button[type=submit]")
    page.wait_for_timeout(6000)
    state = ctx.storage_state()
    ctx.close()
    return state


def make_ctx(browser, width: int, mobile: bool, state: dict | None):
    kwargs = dict(viewport={"width": width, "height": HEIGHT}, locale="en-US",
                  ignore_https_errors=True)
    if mobile:
        kwargs.update(is_mobile=True, has_touch=True, device_scale_factor=3)
    ctx = browser.new_context(**kwargs)
    if state:
        ctx.add_cookies(state.get("cookies", []))
    return ctx


def full_url(path: str) -> str:
    return path if path.startswith("http") else BASE + path


def wait_ready(page, kind: str) -> None:
    try:
        if kind == "editor":
            page.wait_for_function(
                "() => document.querySelectorAll('canvas').length > 0 || document.body.innerText.trim().length > 40",
                timeout=35000)
        else:
            page.wait_for_function("() => document.body.innerText.trim().length > 30", timeout=25000)
    except Exception:  # noqa: BLE001
        pass
    page.wait_for_timeout(2500 if kind == "editor" else 1200)


def shot(page, name: str) -> None:
    if not SHOTS:
        return
    os.makedirs(SHOTS, exist_ok=True)
    page.screenshot(path=os.path.join(SHOTS, name), full_page=False)


def check_layout(page, label: str, mobile: bool, page_kind: str) -> None:
    a = page.evaluate(AUDIT_JS)
    if a["overflow"] > 1:
        msg = f"{label}: horizontaler Overflow {a['overflow']}px – {a['overflowers'][:3]}"
        if page_kind == "editor":
            upstream(msg)
        else:
            issue(msg)
    else:
        ok(f"{label}: kein horizontaler Overflow")
    if a["scrolledX"] != 0:
        issue(f"{label}: Seite lässt sich horizontal schieben (scrollX={a['scrolledX']})")
    else:
        ok(f"{label}: scrollX bleibt 0")
    if a["overflowers"]:
        msg = f"{label}: Überläufer – {a['overflowers'][:3]}"
        if page_kind == "editor":
            upstream(msg)
        else:
            issue(msg)
    else:
        ok(f"{label}: keine Überläufer")
    if mobile:
        bad_fs = [i for i in a["inputs"] if i["fs"] < 16]
        for i in bad_fs:
            upstream(f"{label}: Input '{i['name']}' hat {i['fs']:.0f}px (<16px, iOS-Auto-Zoom)")
        if a["inputs"] and not bad_fs:
            ok(f"{label}: alle Inputs ≥16px")
        for t in a["smallTargets"][:6]:
            upstream(f"{label}: Touch-Ziel '{t['name'] or t['tag']}' {t['h']}px hoch (<40px)")
        if a["smallCount"] == 0:
            ok(f"{label}: alle Touch-Ziele ≥40px")
    print(f"    {label}: Text={a['bodyText'][:90]!r}")


def check_pwa(page) -> None:
    href = page.evaluate("() => { const l = document.querySelector('link[rel=\"manifest\"]'); return l ? l.getAttribute('href') : null; }")
    if not href:
        issue("PWA: kein <link rel=manifest>")
        return
    ok(f"PWA: Manifest-Link vorhanden ({href})")
    man_url = href if href.startswith("http") else BASE + ("" if href.startswith("/") else "/") + href
    st, ct = http_status(man_url)
    if st != 200:
        issue(f"PWA: Manifest {man_url} → HTTP {st}")
        return
    ok(f"PWA: Manifest HTTP 200 ({ct})")
    with urllib.request.urlopen(man_url, timeout=15, context=_insecure_ssl_ctx()) as r:
        man = json.loads(r.read().decode())
    for key in ("name", "short_name", "start_url", "display", "theme_color", "background_color"):
        if not man.get(key):
            issue(f"PWA: Manifest-Feld '{key}' fehlt")
        else:
            ok(f"PWA: Manifest {key}={man.get(key)!r}")
    if man.get("display") != "standalone":
        issue(f"PWA: display={man.get('display')!r} (erwartet 'standalone')")
    icons = man.get("icons") or []
    sizes = " ".join(str(i.get("sizes", "")) + ":" + str(i.get("purpose", "any")) for i in icons)
    for need in ("192x192", "512x512"):
        if need not in sizes:
            issue(f"PWA: Icon {need} fehlt im Manifest ({sizes})")
        else:
            ok(f"PWA: Icon {need} im Manifest")
    if "maskable" not in sizes:
        issue(f"PWA: kein maskable Icon im Manifest ({sizes})")
    else:
        ok("PWA: maskable Icon im Manifest")
    for ic in icons[:6]:
        src = ic.get("src", "")
        url = src if src.startswith("http") else BASE + src
        st, ct = http_status(url)
        if st != 200:
            issue(f"PWA: Icon {src} → HTTP {st}")
        else:
            ok(f"PWA: Icon {src} → 200")
    meta = page.evaluate("""() => ({
      ati: (document.querySelector('link[rel="apple-touch-icon"]') || {}).href || null,
      viewport: (document.querySelector('meta[name="viewport"]') || {}).content || '',
      theme: (document.querySelector('meta[name="theme-color"]') || {}).content || '',
      title: document.title,
    })""")
    if not meta["ati"]:
        issue("PWA: apple-touch-icon fehlt")
    else:
        st, _ = http_status(meta["ati"])
        if st != 200:
            issue(f"PWA: apple-touch-icon → HTTP {st}")
        else:
            ok(f"PWA: apple-touch-icon 200 ({meta['ati']})")
        dim = page.evaluate("""() => { const l = document.querySelector('link[rel="apple-touch-icon"]');
          return new Promise(res => { const im = new Image(); im.onload = () => res(im.naturalWidth + 'x' + im.naturalHeight); im.onerror = () => res('error'); im.src = l.href; }); }""")
        if dim != "180x180":
            upstream(f"PWA: apple-touch-icon Größe {dim} (Upstream; erwartet 180x180)")
        else:
            ok("PWA: apple-touch-icon 180x180")
    if "viewport-fit=cover" not in meta["viewport"]:
        issue(f"PWA: viewport ohne viewport-fit=cover ({meta['viewport']})")
    else:
        ok("PWA: viewport-fit=cover")
    if not meta["theme"]:
        issue("PWA: theme-color Meta fehlt")
    else:
        ok(f"PWA: theme-color {meta['theme']}")
    st, ct = http_status(BASE + "/sw.js")
    if st != 200:
        issue(f"PWA: /sw.js → HTTP {st}")
    else:
        ok(f"PWA: /sw.js → 200 ({ct})")


def main() -> int:
    console_errors: list[str] = []
    with sync_playwright() as pw:
        browser = pw.chromium.launch(args=CHROME_ARGS)
        state = login_state(browser)
        print(f"Login OK ({EMAIL}) – prüfe {BASE}")

        # ── Öffentliche Seiten (ausgeloggt) ─────────────────────────────
        print("\n── Öffentliche Seiten (ausgeloggt)")
        for path, kind in (("/welcome", "portal"), ("/auth/sign-in", "portal"), ("/auth/sign-up", "portal")):
            for w, mob in ((320, True), (390, True), (1440, False)):
                ctx = make_ctx(browser, w, mob, None)
                page = ctx.new_page()
                errs: list[str] = []
                page.on("console", lambda m, e=errs: e.append(m.text[:140]) if m.type == "error" else None)
                page.on("pageerror", lambda ex, e=errs: e.append("pageerror: " + str(ex)[:140]))
                page.goto(full_url(path), wait_until="domcontentloaded", timeout=45000)
                wait_ready(page, kind)
                check_layout(page, f"{path} {w}px", mob, kind)
                if w in (390, 1440):
                    shot(page, f"{path.strip('/').replace('/', '_')}-{w}.png")
                for e in errs:
                    if not is_expected_error(e):
                        console_errors.append(f"{path}@{w}: {e}")
                ctx.close()

        # ── Angemeldet: Workspace-Start, Editor, Admin ──────────────────
        authed = [("/", "home")]
        if DOC_URL:
            authed.append((DOC_URL, "editor"))
        authed.append(("/admin", "portal"))

        for path, kind in authed:
            label = path[len(BASE):] if path.startswith(BASE) else path
            label = label or "/"
            print(f"\n── Angemeldet: {label} ({kind})")
            for w in DESKTOP_WIDTHS:
                ctx = make_ctx(browser, w, False, state)
                page = ctx.new_page()
                errs = []
                page.on("console", lambda m, e=errs: e.append(m.text[:140]) if m.type == "error" else None)
                page.on("pageerror", lambda ex, e=errs: e.append("pageerror: " + str(ex)[:140]))
                page.on("response", lambda r, e=errs: e.append(f"HTTP {r.status} {r.url[:100]}") if r.status >= 400 else None)
                page.goto(full_url(path), wait_until="domcontentloaded", timeout=45000)
                wait_ready(page, kind)
                check_layout(page, f"{label} Desktop {w}px", False, kind)
                if w == 1440:
                    shot(page, f"{kind}-1440.png")
                    if kind == "home":
                        check_pwa(page)
                if w == 768:
                    shot(page, f"{kind}-768.png")
                for e in errs:
                    if not is_expected_error(e):
                        console_errors.append(f"{label}@{w}: {e}")
                ctx.close()

            print(f"── Angemeldet: {label} (mobile)")
            for w in MOBILE_WIDTHS:
                ctx = make_ctx(browser, w, True, state)
                page = ctx.new_page()
                page.goto(full_url(path), wait_until="domcontentloaded", timeout=45000)
                wait_ready(page, kind)
                check_layout(page, f"{label} Mobile {w}px", True, kind)
                if w in (320, 390):
                    shot(page, f"{kind}-{w}.png")
                ctx.close()

        browser.close()

    if console_errors:
        uniq = sorted(set(console_errors))[:8]
        issue(f"Browser-Konsole/Netzwerk: {len(console_errors)} Fehler – {uniq}")
    else:
        ok("Browser-Konsole/Netzwerk: keine unerwarteten Fehler/404")

    print("\n════════════════════════════════════════════════════════════")
    print(f"UI-CHECK: {PASSED} grün, {len(ISSUES)} Probleme, {len(UPSTREAM)} Upstream-Hinweise")
    if UPSTREAM:
        print("Upstream-Hinweise (nicht durch Installer änderbar):")
        for u in UPSTREAM:
            print(f"  ℹ {u}")
    if ISSUES:
        print("Probleme:")
        for i in ISSUES:
            print(f"  ✘ {i}")
        return 1
    print("ERGEBNIS: UI-CHECK GRÜN")
    return 0


if __name__ == "__main__":
    sys.exit(main())
