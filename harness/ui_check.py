#!/usr/bin/env python3
"""UI-, Setup/Login-, Layout-, PWA- und Offline-Check für Wednesday (Playwright/Chromium).

Aufruf:
    python3 harness/ui_check.py --base http://10.120.1.42:4000 \
        --setup-code '<code>' --admin-name 'Alex Jordan' \
        --admin-email admin@example.local --admin-password '…' \
        --save-previews

Prüft:
  * HTTP: /api/health, /, Assets, Content-Types, PWA-Bausteine (Manifest/SW/Icons)
  * Erster Start: Setup-Formular mit Code, Admin-Anlage, Demo-Daten
  * Login-Formular (wenn bereits eingerichtet)
  * App-Shell: Topbar, Sidebar, Board-Ansicht, keine JS-Fehler/404-Assets
  * Layout Mobile 320–430 px + Desktop 768–1920 px
  * Offline-Verhalten (Service Worker / Cache / Reload)
  * Screenshots: docs/preview.png (1440×900) + docs/preview-mobile.png (390×844)

Upstream-Wednesday v1.0.1 hat kein Manifest und keinen Service Worker –
entsprechende Befunde werden als WARN mit Details gemeldet, nicht als
Installer-Fehler. Harte FAILs betreffen Funktion/Layout-Fehler.
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
import urllib.error
import urllib.request
from pathlib import Path

from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parents[1]
MOBILE_WIDTHS = [320, 360, 375, 390, 414, 430]
DESKTOP_WIDTHS = [768, 1024, 1280, 1440, 1920]
IPHONE_UA = ("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
             "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1")

passed = 0
failed = 0
warned = 0
failures: list[str] = []
warnings: list[str] = []


def check(name: str, cond: bool, detail: str = "") -> bool:
    global passed, failed
    if cond:
        passed += 1
        print(f"PASS: {name}")
        return True
    failed += 1
    failures.append(name)
    print(f"FAIL: {name}" + (f" – {detail}" if detail else ""))
    return False


def warn(name: str, detail: str = "") -> None:
    global warned
    warned += 1
    warnings.append(name)
    print(f"WARN: {name}" + (f" – {detail}" if detail else ""))


def http_get(url: str, timeout: int = 15) -> tuple[int, str, bytes]:
    try:
        req = urllib.request.Request(url, headers={"Cache-Control": "no-cache"})
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return int(r.status), r.headers.get("Content-Type", ""), r.read()
    except urllib.error.HTTPError as e:
        return int(e.code), e.headers.get("Content-Type", "") if e.headers else "", b""
    except Exception:
        return 0, "", b""


def wait_app(page, timeout: int = 25000) -> bool:
    """Wartet bis die eingeloggte App-Shell sichtbar ist (mobil ist #side hinter dem Menü)."""
    try:
        page.wait_for_selector('[data-testid="who"]', state="visible", timeout=timeout)
        page.wait_for_function("""() => {
          const top = document.querySelector('#top');
          const main = document.querySelector('#main');
          const topVis = top && getComputedStyle(top).display !== 'none'
            && top.getBoundingClientRect().height > 0;
          return topVis && main && main.innerText.trim().length > 0;
        }""", timeout=timeout)
        try:
            page.wait_for_load_state("networkidle", timeout=8000)
        except Exception:
            pass
        page.wait_for_timeout(500)
        return True
    except Exception as e:
        print(f"  (wait_app: {e})")
        return False


def measure_layout(page) -> dict:
    return page.evaluate("""() => {
      const vw = window.innerWidth;
      const de = document.documentElement;
      window.scrollTo(200, 0);
      const sx = window.scrollX;
      window.scrollTo(0, 0);
      const over = [];
      for (const el of document.querySelectorAll('body *')) {
        const cs = getComputedStyle(el);
        if (cs.display === 'none' || cs.visibility === 'hidden') continue;
        const r = el.getBoundingClientRect();
        if (r.width === 0 || r.height === 0) continue;
        if (r.right > vw + 0.5 || r.left < -0.5) {
          let p = el.parentElement, inScroll = false;
          while (p && p !== document.body) {
            const pcs = getComputedStyle(p);
            if (/(auto|scroll|hidden|clip)/.test(pcs.overflowX)) { inScroll = true; break; }
            p = p.parentElement;
          }
          if (!inScroll) {
            const cls = (typeof el.className === 'string' && el.className.trim())
              ? '.' + el.className.trim().split(/\\s+/).slice(0, 2).join('.') : '';
            over.push(el.tagName.toLowerCase() + (el.id ? '#' + el.id : '') + cls +
              ' [' + Math.round(r.left) + '..' + Math.round(r.right) + '] vw=' + vw);
          }
        }
      }
      return {
        vw: vw,
        docScrollW: de.scrollWidth,
        bodyScrollW: document.body.scrollWidth,
        scrollX: sx,
        overflowX: getComputedStyle(de).overflowX,
        overscrollX: getComputedStyle(de).overscrollBehaviorX,
        over: over.slice(0, 8),
      };
    }""")


def measure_inputs(page) -> list[dict]:
    return page.evaluate("""() => [...document.querySelectorAll('input,select,textarea')]
      .filter(el => {
        const cs = getComputedStyle(el);
        if (cs.display === 'none' || cs.visibility === 'hidden') return false;
        const r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      })
      .map(el => ({
        tag: el.tagName.toLowerCase(),
        name: el.getAttribute('name') || el.id || el.getAttribute('type') || '',
        fs: parseFloat(getComputedStyle(el).fontSize),
      }))""")


def measure_touch_targets(page) -> list[str]:
    return page.evaluate("""() => {
      const small = [];
      for (const el of document.querySelectorAll('button, a[href], [role="button"], .btn, .nav')) {
        const cs = getComputedStyle(el);
        if (cs.display === 'none' || cs.visibility === 'hidden') continue;
        const r = el.getBoundingClientRect();
        if (r.width === 0 || r.height === 0) continue;
        if (r.width < 40 || r.height < 40) {
          const label = (el.getAttribute('aria-label') || el.textContent || '').trim().slice(0, 24);
          small.push(el.tagName.toLowerCase() + ' "' + label + '" ' + Math.round(r.width) + 'x' + Math.round(r.height));
        }
      }
      return small;
    }""")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True, help="z. B. http://10.120.1.42:4000")
    ap.add_argument("--setup-code", default="")
    ap.add_argument("--admin-name", default="Alex Jordan")
    ap.add_argument("--admin-email", default="admin@example.local")
    ap.add_argument("--admin-password", default="")
    ap.add_argument("--login-email", default="")
    ap.add_argument("--login-password", default="")
    ap.add_argument("--save-previews", action="store_true")
    ap.add_argument("--save-dir", default="/tmp/wednesday-ui")
    args = ap.parse_args()
    base = args.base.rstrip("/")
    save_dir = Path(args.save_dir)
    save_dir.mkdir(parents=True, exist_ok=True)

    # ── HTTP-Basis ──────────────────────────────────────────────────────────
    print("── HTTP-Checks")
    code, ctype, body = http_get(f"{base}/api/health")
    health_ok = False
    try:
        health = json.loads(body.decode())
        health_ok = code == 200 and health.get("ok") is True
    except Exception:
        health = {}
    check("GET /api/health = 200 mit {\"ok\":true}", health_ok, f"HTTP {code} {body[:120]!r}")

    code, ctype, body = http_get(f"{base}/")
    html = body.decode("utf-8", "replace")
    check("GET / = 200 HTML mit App-Shell", code == 200 and "text/html" in ctype and "window.WEDNESDAY=" in html,
          f"HTTP {code} {ctype}")
    for path, expect_ct, needle in [
        ("/app.js", "javascript", None),
        ("/styles.css", "css", None),
        ("/brand/mark.svg", "svg", None),
        ("/fonts/montserrat.css", "css", None),
    ]:
        c, ct, b = http_get(base + path)
        check(f"Asset {path} = 200 ({expect_ct})", c == 200 and expect_ct in ct.lower() and len(b) > 20,
              f"HTTP {c} {ct} {len(b)}B")

    head = html.split("</head>")[0] if "</head>" in html else html
    check("Viewport-Meta vorhanden", 'name="viewport"' in head)
    for needle, label in [
        ('rel="manifest"', "Manifest-Link"),
        ('rel="apple-touch-icon"', "apple-touch-icon"),
        ('name="theme-color"', "theme-color"),
        ("apple-mobile-web-app-capable", "apple-mobile-web-app-capable"),
        ("viewport-fit=cover", "viewport-fit=cover"),
    ]:
        if needle in head:
            check(f"PWA-Baustein: {label} vorhanden", True)
        else:
            warn(f"PWA-Baustein fehlt (Upstream): {label}")

    for path, label in [("/manifest.webmanifest", "Manifest"), ("/sw.js", "Service Worker")]:
        c, ct, b = http_get(base + path)
        text = b.decode("utf-8", "replace")[:200]
        if c == 200 and "html" not in ct.lower() and len(b) > 10:
            check(f"{label} {path} = 200 (kein HTML-Fallback)", True)
        else:
            warn(f"Kein {label} (Upstream): {path} -> HTTP {c} {ct} {(text[:60] if text else '').strip()!r}")

    # ── Browser ─────────────────────────────────────────────────────────────
    with sync_playwright() as pw:
        browser = pw.chromium.launch(headless=True)
        ctx = browser.new_context(viewport={"width": 1440, "height": 900}, locale="en-US")
        page = ctx.new_page()
        console_errors: list[str] = []
        page_errors: list[str] = []
        bad_responses: list[str] = []
        page.on("console", lambda m: console_errors.append(m.text) if m.type == "error" else None)
        page.on("pageerror", lambda e: page_errors.append(str(e)))
        page.on("response", lambda r: bad_responses.append(f"{r.status} {r.url}") if r.status >= 400 else None)

        print("── Erster Start / Login")
        page.goto(f"{base}/", wait_until="domcontentloaded", timeout=30000)
        page.wait_for_function("""() => {
          const vis = el => {
            if (!el) return false;
            const cs = getComputedStyle(el);
            const r = el.getBoundingClientRect();
            return cs.display !== 'none' && cs.visibility !== 'hidden' && r.width > 0 && r.height > 0;
          };
          const side = document.querySelector('#side');
          return vis(document.querySelector('form#setup')) || vis(document.querySelector('form#login'))
            || (vis(side) && side.children.length > 0);
        }""", timeout=20000)

        if page.locator("form#setup").is_visible():
            check("Erster Start zeigt Setup-Formular", True)
            if not args.setup_code or not args.admin_password:
                check("Setup-Code und Admin-Passwort übergeben", False,
                      "--setup-code/--admin-password fehlen für die Erstanlage")
                browser.close()
                return 1
            page.goto(f"{base}/#setup={args.setup_code}", wait_until="domcontentloaded")
            page.reload(wait_until="domcontentloaded")
            page.wait_for_selector("form#setup", timeout=15000)
            prefilled = page.locator("form#setup input[name=code]").input_value()
            check("Setup-Code aus URL-Hash übernommen", prefilled == args.setup_code,
                  f"Feldwert: {prefilled[:6]}…")
            page.screenshot(path=str(save_dir / "desktop-setup.png"))
            page.fill("form#setup input[name=name]", args.admin_name)
            page.fill("form#setup input[name=email]", args.admin_email)
            page.fill("form#setup input[name=password]", args.admin_password)
            # Demo-Haken ist standardmäßig gesetzt -> liefert Beispiel-Boards für UI/Preview
            demo_checked = page.locator("form#setup input[name=demo]").is_checked()
            check("Setup: Beispiel-Inhalte standardmäßig angehakt", demo_checked)
            page.click("form#setup button[type=submit]")
            page.wait_for_timeout(800)
            ok = wait_app(page)
            check("Admin-Konto angelegt, App-Shell geladen", ok)
            if ok:
                check("Angemeldet als Admin (Name in Topbar)",
                      args.admin_name.split()[0] in page.locator('[data-testid="who"]').inner_text())
        elif page.locator("form#login").is_visible():
            check("Login-Formular angezeigt (Setup bereits erledigt)", True)
            email = args.login_email or args.admin_email
            pwd = args.login_password or args.admin_password
            check("Login-Daten vorhanden", bool(email and pwd))
            page.screenshot(path=str(save_dir / "desktop-login.png"))
            page.fill("form#login input[name=email]", email)
            page.fill("form#login input[name=password]", pwd)
            page.click("form#login button[type=submit]")
            ok = wait_app(page)
            check("Login erfolgreich, App-Shell geladen", ok)
        else:
            ok = wait_app(page)
            check("Bereits angemeldet / App-Shell geladen", ok)
            if not ok:
                page.screenshot(path=str(save_dir / "desktop-unknown.png"))

        body_text = page.locator("body").inner_text()
        if ok:
            check("Sidebar zeigt 'My work'", "My work" in body_text, body_text[:120].replace("\n", " | "))
            page.screenshot(path=str(save_dir / "desktop-mywork.png"))

            # Board-Ansicht öffnen: bevorzugt ein echtes Projekt-Board (kein Register/Schedule/Template)
            navs = page.locator('#side .nav[data-a="go"][data-id^="b"]')
            board_nav = None
            for idx in range(navs.count()):
                cand = navs.nth(idx)
                title = cand.get_attribute("title") or cand.inner_text() or ""
                if not re.search(r"register|schedule|template", title, re.I):
                    board_nav = cand
                    break
            if board_nav is None and navs.count() > 0:
                board_nav = navs.first
            if board_nav is not None and board_nav.count() > 0:
                board_title = board_nav.get_attribute("title") or board_nav.inner_text()
                board_nav.click()
                page.wait_for_timeout(900)
                try:
                    page.wait_for_load_state("networkidle", timeout=6000)
                except Exception:
                    pass
                main_text = page.locator("#main").inner_text()
                check("Board-Ansicht lädt Inhalt", len(main_text.strip()) > 20,
                      f"Board '{board_title}', main len={len(main_text)}")
                page.screenshot(path=str(save_dir / "desktop-board.png"))
                if args.save_previews:
                    shutil.copyfile(save_dir / "desktop-board.png", ROOT / "docs" / "preview.png")
            else:
                warn("Keine Board-Navigation in der Sidebar gefunden (keine Demo-Daten?)")
                if args.save_previews:
                    shutil.copyfile(save_dir / "desktop-mywork.png", ROOT / "docs" / "preview.png")

            # Weitere Seiten: Profil, Admin (Branding/Users) – nur Existenz/keine Fehler
            for hash_id, label in [("pg-mywork", "My work"), ("pg-profile", "Profil")]:
                page.goto(f"{base}/#{hash_id}", wait_until="domcontentloaded")
                page.wait_for_timeout(700)
                txt = page.locator("#main").inner_text()
                check(f"Seite {label} rendert Inhalt", len(txt.strip()) > 10, f"{len(txt)} Zeichen")

        # JS-Konsole / Netzwerk (erwartete 401 von /api/me vor Login herausfiltern)
        real_bad = [b for b in bad_responses if not b.endswith("/api/me")]
        # Erwartete 401 von /api/me auf der Login-Seite (Session-Prüfung vor Anmeldung)
        real_console = [e for e in console_errors if "status of 401" not in e]
        check("Keine JS-Konsolenfehler (erwartete /api/me-401 vor Login ignoriert)",
              len(real_console) == 0, "; ".join(real_console[:3]))
        check("Keine unbehandelten Page-Errors", len(page_errors) == 0, "; ".join(page_errors[:3]))
        check("Keine fehlgeschlagenen Assets/Requests (>=400)", len(real_bad) == 0, "; ".join(real_bad[:5]))

        # Fokus-Sichtbarkeit (grobe Prüfung: CSS-Regel vorhanden + Tab fokussiert)
        has_focus_css = page.evaluate("""() => {
          try {
            for (const ss of document.styleSheets) {
              for (const r of ss.cssRules) {
                if (r.selectorText && /:focus/.test(r.selectorText)) return true;
              }
            }
          } catch (e) {}
          return false;
        }""")
        check(":focus-Styles im CSS vorhanden", bool(has_focus_css))
        page.keyboard.press("Tab")
        focused = page.evaluate("() => document.activeElement && document.activeElement.tagName")
        check("Tab fokussiert ein Element", focused not in (None, "BODY"), str(focused))

        # ── Desktop-Layout ────────────────────────────────────────────────
        print("── Desktop-Layout")
        page.goto(f"{base}/", wait_until="domcontentloaded")
        wait_app(page)
        for w in DESKTOP_WIDTHS:
            page.set_viewport_size({"width": w, "height": 900})
            page.wait_for_timeout(350)
            m = measure_layout(page)
            check(f"Desktop {w}px: kein horizontales Scrollen",
                  m["docScrollW"] <= w + 1 and m["bodyScrollW"] <= w + 1 and m["scrollX"] == 0,
                  f"doc={m['docScrollW']} body={m['bodyScrollW']} scrollX={m['scrollX']} over={m['over']}")
            if w >= 1024:
                side_vis = page.evaluate("() => { const s = document.querySelector('#side'); if (!s) return false; const r = s.getBoundingClientRect(); return r.width > 100 && getComputedStyle(s).display !== 'none'; }")
                check(f"Desktop {w}px: Sidebar sichtbar", bool(side_vis))
            if w in (768, 1440):
                page.screenshot(path=str(save_dir / f"desktop-{w}.png"))
        page.set_viewport_size({"width": 1440, "height": 900})

        # ── Mobile-Layout (eingeloggt) ────────────────────────────────────
        print("── Mobile-Layout")
        state = ctx.storage_state()
        for w in MOBILE_WIDTHS:
            mctx = browser.new_context(
                viewport={"width": w, "height": 844}, user_agent=IPHONE_UA,
                is_mobile=True, has_touch=True, device_scale_factor=3,
                storage_state=state, locale="en-US")
            mp = mctx.new_page()
            mp.goto(f"{base}/", wait_until="domcontentloaded", timeout=30000)
            wait_app(mp)
            mp.wait_for_timeout(400)
            m = measure_layout(mp)
            check(f"Mobile {w}px: kein horizontales Scrollen",
                  m["docScrollW"] <= w + 1 and m["bodyScrollW"] <= w + 1 and m["scrollX"] == 0,
                  f"doc={m['docScrollW']} body={m['bodyScrollW']} scrollX={m['scrollX']} over={m['over']}")
            small_inputs = [i for i in measure_inputs(mp) if i["fs"] < 16]
            if small_inputs:
                warn(f"Mobile {w}px: Inputs < 16px (iOS-Auto-Zoom, Upstream)",
                     "; ".join(f"{i['tag']}[{i['name']}]={i['fs']}px" for i in small_inputs[:4]))
            small_targets = measure_touch_targets(mp)
            if small_targets:
                warn(f"Mobile {w}px: Touch-Ziele < 40px (Upstream, {len(small_targets)})",
                     "; ".join(small_targets[:3]))
            mp.screenshot(path=str(save_dir / f"mobile-{w}.png"))
            if w == 390:
                # Mobiles Menü (Sidebar) öffnen und prüfen/screenshotten
                menu_btn = mp.locator('button[data-a="menu"]').first
                if menu_btn.count() > 0:
                    menu_btn.click()
                    mp.wait_for_timeout(450)
                    mm = measure_layout(mp)
                    check("Mobile 390px Menü offen: kein horizontales Scrollen",
                          mm["docScrollW"] <= 391 and mm["bodyScrollW"] <= 391 and mm["scrollX"] == 0,
                          f"doc={mm['docScrollW']} body={mm['bodyScrollW']} over={mm['over']}")
                    mp.screenshot(path=str(save_dir / "mobile-390-menu.png"))
                    if args.save_previews:
                        shutil.copyfile(save_dir / "mobile-390.png", ROOT / "docs" / "preview-mobile.png")
                else:
                    warn("Mobiler Menü-Button nicht gefunden")
            mctx.close()

        # ── Auth-Seite mobil (Login ohne Session) ─────────────────────────
        actx = browser.new_context(
            viewport={"width": 390, "height": 844}, user_agent=IPHONE_UA,
            is_mobile=True, has_touch=True, device_scale_factor=3, locale="en-US")
        ap = actx.new_page()
        ap.goto(f"{base}/", wait_until="domcontentloaded", timeout=30000)
        ap.wait_for_selector("form#login, form#setup", timeout=15000)
        am = measure_layout(ap)
        check("Mobile 390px Loginseite: kein horizontales Scrollen",
              am["docScrollW"] <= 391 and am["bodyScrollW"] <= 391,
              f"doc={am['docScrollW']} body={am['bodyScrollW']} over={am['over']}")
        a_inputs = measure_inputs(ap)
        if any(i["fs"] < 16 for i in a_inputs):
            warn("Mobile 390px Loginseite: Inputs < 16px (iOS-Auto-Zoom, Upstream)",
                 "; ".join(f"{i['name']}={i['fs']}px" for i in a_inputs if i["fs"] < 16))
        ap.screenshot(path=str(save_dir / "mobile-390-login.png"))
        actx.close()

        # ── Offline / Service Worker ──────────────────────────────────────
        print("── Offline / Service Worker")
        try:
            sw_count = page.evaluate("async () => (navigator.serviceWorker && navigator.serviceWorker.getRegistrations) ? (await navigator.serviceWorker.getRegistrations()).length : -1")
            cache_keys = page.evaluate("async () => (window.caches) ? await caches.keys() : []")
            check("Keine Auth-/API-Daten im Cache Storage", len(cache_keys) == 0, str(cache_keys))
            if sw_count == 0:
                warn("Kein Service Worker registriert (Upstream v1.0.1) – online-only")
            elif sw_count == -1:
                warn("Service Worker im LAN-HTTP nicht verfügbar (kein Secure Context)")
            else:
                check("Service Worker registriert", sw_count > 0, f"{sw_count} Registrierungen")
            ctx.set_offline(True)
            reload_error = ""
            try:
                page.reload(wait_until="domcontentloaded", timeout=8000)
            except Exception as e:
                reload_error = str(e).splitlines()[0]
            if reload_error:
                check("Offline: Reload liefert Browser-Fehlerseite (kein Offline-Cache) – erwartet für online-only",
                      "ERR_INTERNET_DISCONNECTED" in reload_error or "net::" in reload_error,
                      reload_error[:120])
                warn("Offline nicht nutzbar (online-only, Upstream ohne Service Worker): Reload schlägt fehl")
            else:
                txt = page.locator("body").inner_text()[:120].replace("\n", " ")
                check("Offline: App-Shell aus Cache geladen", len(txt) > 10, txt)
            ctx.set_offline(False)
        except Exception as e:
            warn(f"Offline-Check übersprungen: {e}")

        browser.close()

    print()
    print(f"Ergebnis: {passed} bestanden, {failed} fehlgeschlagen, {warned} Warnungen")
    if warnings:
        print("Warnungen (Upstream-Einschränkungen, im README dokumentieren):")
        for w in warnings:
            print(f"  - {w}")
    if failures:
        print("Fehlgeschlagen:")
        for f in failures:
            print(f"  - {f}")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
