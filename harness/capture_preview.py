#!/usr/bin/env python3
"""Erzeugt die README-Vorschaubilder (Desktop 1440×900, Mobil 390×844) von
einer laufenden OpenPencil-Instanz (angemeldet, Demo-Dokument im Editor).

Usage:
  BASE_URL=https://10.120.1.238 OP_EMAIL=admin@example.test OP_PASSWORD=… \
    DOC_URL=https://10.120.1.238/documents/<id> OUT_DIR=docs \
    python3 harness/capture_preview.py
"""
from __future__ import annotations

import os
import sys

from PIL import Image
from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "https://127.0.0.1").rstrip("/")
EMAIL = os.environ.get("OP_EMAIL", "")
PASSWORD = os.environ.get("OP_PASSWORD", "")
DOC_URL = os.environ.get("DOC_URL", BASE + "/")
OUT_DIR = os.environ.get("OUT_DIR", "docs")


def optimize(path: str) -> None:
    im = Image.open(path).convert("RGB")
    im.save(path, "PNG", optimize=True)
    if os.path.getsize(path) > 500 * 1024:
        im.quantize(colors=256, method=Image.Quantize.MEDIANCUT).save(path, "PNG", optimize=True)
    print(f"{path}: {os.path.getsize(path) // 1024} KB")


def login(browser) -> dict:
    ctx = browser.new_context(viewport={"width": 1440, "height": 900}, locale="en-US",
                              ignore_https_errors=True)
    page = ctx.new_page()
    page.goto(BASE + "/auth/sign-in", wait_until="domcontentloaded", timeout=30000)
    page.wait_for_selector("#portal-account-email", timeout=15000)
    page.fill("#portal-account-email", EMAIL)
    page.fill("#portal-account-password", PASSWORD)
    page.click("button[type=submit]")
    page.wait_for_timeout(5000)
    state = ctx.storage_state()
    ctx.close()
    return state


def zoom_to(page, label: str) -> None:
    try:
        page.locator("button", has_text="%").first.click(timeout=5000)
        page.wait_for_timeout(700)
        page.get_by_text(label, exact=True).click(timeout=4000)
        page.wait_for_timeout(1500)
    except Exception as e:  # noqa: BLE001
        print(f"Zoom '{label}' nicht gesetzt: {str(e)[:100]}")


def capture(browser, state: dict, width: int, height: int, mobile: bool, out: str,
            zoom: str | None) -> None:
    kwargs = dict(viewport={"width": width, "height": height}, locale="en-US",
                  ignore_https_errors=True, storage_state=state)
    if mobile:
        kwargs.update(is_mobile=True, has_touch=True, device_scale_factor=2)
    ctx = browser.new_context(**kwargs)
    page = ctx.new_page()
    page.goto(DOC_URL, wait_until="load", timeout=30000)
    page.wait_for_timeout(11000)
    if zoom:
        zoom_to(page, zoom)
    page.wait_for_timeout(2500)
    page.screenshot(path=out, full_page=False)
    ctx.close()


def main() -> int:
    os.makedirs(OUT_DIR, exist_ok=True)
    desktop = os.path.join(OUT_DIR, "preview.png")
    mobile = os.path.join(OUT_DIR, "preview-mobile.png")
    with sync_playwright() as pw:
        browser = pw.chromium.launch(
            args=["--ignore-certificate-errors", "--use-gl=swiftshader", "--enable-webgl",
                  "--ignore-gpu-blocklist"])
        state = login(browser)
        capture(browser, state, 1440, 900, False, desktop, "Zoom to 200%")
        capture(browser, state, 390, 844, True, mobile, None)
        browser.close()
    optimize(desktop)
    optimize(mobile)
    print("Vorschaubilder erstellt:", desktop, mobile)
    return 0


if __name__ == "__main__":
    sys.exit(main())
