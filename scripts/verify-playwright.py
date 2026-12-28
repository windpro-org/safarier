"""Opt-in local acceptance using the controller's Playwright SDK transport."""
import asyncio
import importlib
import json
import os
from pathlib import Path
import runpy
import sys
import tempfile
import time
from unittest.mock import patch
import uuid

from playwright.async_api import Error

os.environ.setdefault("SAFARIER_TEST_DISPLAY", "auto")
sys.path.insert(0, os.environ["MCP_SERVER_ROOT"])
driver = importlib.import_module("mcp-controller.service.supervisors.safari_playwright")
fixture = runpy.run_path(str(Path(__file__).with_name("smoke-test-package.py")))


class NavigationSite(fixture["Site"]):
    def do_GET(self):
        if self.path == "/stream":
            self.server.stream_requests += 1
            start = b"<!doctype html><div id=target></div>" + b" " * 2048
            end = b"<script>window.tailSeen = true</script>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(start) + len(end)))
            self.end_headers()
            self.wfile.write(start)
            self.wfile.flush()
            time.sleep(0.5)
            self.wfile.write(end)
            return
        if self.path == "/attachment":
            self.send_response(200)
            self.send_header("Content-Disposition", "attachment; filename=fixture.txt")
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", "5")
            self.end_headers()
            self.wfile.write(b"local")
            return
        if self.path == "/region":
            self.server.language = self.headers.get("Accept-Language", "")
        if self.path not in ("/landing", "/policy"):
            return super().do_GET()
        page = b"<!doctype html><title>Navigation</title>"
        if self.path == "/landing":
            page += b"<script>history.replaceState({}, '', '/dashboard')</script>"
        self.send_response(200)
        if self.path == "/policy":
            self.send_header("Content-Security-Policy", "script-src 'self'")
        self.send_header("Content-Length", str(len(page)))
        self.end_headers()
        self.wfile.write(page)


async def verify_region(config, site):
    # Use the same handoff as a language relaunch. No GeoIP service is needed for this check.
    with patch.dict(os.environ, SAFARIER_GEO_RELAUNCHED="1", SAFARIER_GEO_COUNTRY="US",
                    SAFARIER_GEO_LANGUAGES="en-US,en", SAFARIER_GEO_TIMEZONE="America/Los_Angeles",
                    SAFARIER_GEO_SOURCE="lookup:fixture"):
        session, context = await driver.launch(config, asyncio.Event())
    try:
        page = context.pages[0]
        await page.goto(f'http://{fixture["SITE"]}:{site.server_address[1]}/region', timeout=10000)
        assert site.language.lower().startswith("en-us"), site.language
        observed = await page.evaluate("""async () => {
            function probe() {
                const ctx = new OffscreenCanvas(16, 16).getContext('2d');
                const width = f => {
                    ctx.font = '48px ' + f;
                    return ctx.measureText('mmmWW012 中文字体').width;
                };
                const available = f => ['monospace', 'serif'].some(base =>
                    width('"' + f + '", ' + base) !== width(base));
                return [Intl.DateTimeFormat().resolvedOptions().timeZone, navigator.language,
                        new Date(2026, 0, 15).getTimezoneOffset(), new Date(2026, 6, 15).getTimezoneOffset(),
                        available('Helvetica'), available('PingFang SC'), available('Songti SC')];
            }
            const url = URL.createObjectURL(new Blob(['postMessage((' + probe + ')())'], {type: 'text/javascript'}));
            const worker = new Worker(url);
            try {
                return [probe(), await new Promise((resolve, reject) => {
                    worker.onmessage = e => resolve(e.data);
                    worker.onerror = () => reject(Error('region probe worker failed'));
                    setTimeout(() => reject(Error('region probe timed out')), 5000);
                })];
            } finally {
                worker.terminate();
                URL.revokeObjectURL(url);
            }
        }""")
        assert observed == [["America/Los_Angeles", "en-US", 480, 420, True, False, False]] * 2, observed
        print("Managed page and worker region checks passed", observed[0])
    finally:
        await session.__aexit__()


async def verify_clipping(page):
    await page.evaluate("""() => {
        document.body.innerHTML = `<style>body{overflow:hidden;height:12px;margin:0}</style>
            <div style="position:fixed;z-index:1;left:300px;top:220px"><button id=modal>Dismiss</button></div>
            <div style="height:80px"></div><button id=flow>Account</button>
            <button id=parent style="position:relative">
                <span id=caption>Label</span><span style="position:absolute;inset:0"></span>
            </button>
            <div style="position:relative;height:310px">
                <div style="overflow:hidden;width:20px;height:20px">
                    <button id=absolute style="position:absolute;left:140px;top:60px">Action</button>
                    <button id=fixed style="position:fixed;left:530px;top:60px">Menu</button>
                </div>
            </div>
            <div style="transform:translateZ(0);overflow:auto;width:120px;height:66px">
                <button id=clipped style="position:fixed;top:47px;height:44px">Item</button>
            </div>`;
        window.hits = [];
        document.querySelectorAll('button').forEach(button => {
            button.onmouseover = () => button.setAttribute('data-over', 'yes');
            button.onclick = () => hits.push(button.id);
        });
    }""")
    # The final button's center is clipped by its transformed containing block.
    for name in ("modal", "flow", "absolute", "fixed", "clipped"):
        selector = "#" + name
        await page.hover(selector, timeout=1500)
        await page.wait_for_selector(selector + "[data-over]", timeout=1500)
        await page.click(selector, timeout=1500)
        await page.click(selector, force=True, timeout=1500)
        assert await page.evaluate("hits.splice(0)") == [name, name]

    # A sibling inside the same button can paint above the matched label.
    await page.hover("#caption", timeout=1500)
    await page.wait_for_selector("#parent[data-over]", timeout=1500)
    await page.click("#caption", timeout=1500)
    assert await page.evaluate("hits.splice(0)") == ["parent"]

    # A static body can be offsetParent even when it does not contain the box.
    # SVG has no HTML offsetParent. Both visible targets must pass native hit tests.
    await page.evaluate("""() => {
        document.body.innerHTML = `<style>html,body{overflow:hidden}body{height:12px;margin:0}</style>
            <button id=outside style="position:absolute;left:250px;top:155px">Open</button>
            <div style="overflow:hidden;width:20px;height:20px">
                <svg id=icon width=60 height=44 style="position:fixed;top:166px;left:330px">
                    <rect width="60" height="44" fill="green"/>
                </svg>
            </div>
            <div id=cover style="position:fixed;left:410px;top:155px;width:140px;height:60px;z-index:2"></div>
            <button id=covered style="position:fixed;left:425px;top:160px">Covered</button>`;
        for (const id of ['outside', 'icon', 'covered']) {
            document.getElementById(id).onclick = () => hits.push(id);
        }
    }""")
    for selector in ("#outside", "#icon"):
        await page.hover(selector, timeout=1500)
        await page.click(selector, timeout=1500)
        await page.click(selector, force=True, timeout=1500)
    try:
        await page.click("#covered", timeout=300)
    except Error as error:
        assert "timeout" in str(error).lower(), error
    else:
        raise AssertionError("An obstructed button was reported as clickable")
    assert await page.evaluate("hits") == ["outside", "outside", "icon", "icon"]
    await page.evaluate("""() => {
        cover.style.left = '200px';
        cover.style.width = '360px';
        cover.onclick = () => hits.push('cover');
        const host = document.body.appendChild(document.createElement('div'));
        host.attachShadow({mode:'open'}).innerHTML =
            '<button id=shadow style="position:absolute;left:230px;top:178px">Action</button>';
    }""")
    for selector in ("#outside", "#icon", "#shadow"):
        await page.hover(selector, force=True, timeout=1500)
        await page.click(selector, force=True, timeout=1500)
    assert await page.evaluate("hits.slice(4)") == ["cover", "cover", "cover"]


async def verify_input_interruption(context, operation):
    page = await context.new_page()
    assert len(context.pages) == 2
    await page.wait_for_load_state(timeout=5000)
    await page.evaluate("""name => {
        document.body.innerHTML = '<button id="target">Target</button>';
        const mark = () => { document.body.id = 'started'; };
        if (name === 'move') document.onmousemove = mark;
        if (name === 'press') target.onkeydown = mark;
        if (name === 'click') {
            target.onmousemove = () => { target.dataset.moved = 'yes'; };
            target.onmousedown = mark;
        }
    }""", operation)
    if operation == "move":
        sender = page.mouse.move(500, 300, steps=1000)
    elif operation == "click":
        sender = page.click("#target", delay=1800)
    else:
        sender = page.press("#target", "x", delay=1800)
    action = asyncio.create_task(sender)
    await page.wait_for_selector("body#started", state="attached", timeout=1500)
    if operation == "click":
        assert await page.evaluate("target.dataset.moved") == "yes"
    await page.close()
    try:
        await asyncio.wait_for(action, 1)
    except Error as error:
        assert "closed" in str(error).lower(), error
    else:
        raise AssertionError(f"{operation} continued after closing the page")
    assert len(context.pages) == 1


async def verify():
    with tempfile.TemporaryDirectory() as root:
        os.environ["SAFARIER_HOME"] = root
        site = fixture["serve"](NavigationSite)
        other = fixture["serve"](fixture["Site"])
        proxy = fixture["serve"](fixture["Socks"])
        config = dict(profile_id=str(uuid.uuid4()), profile_ref="sdk",
                      proxy_port=proxy.server_address[1], device_model="macbook-air-13-m2")
        try:
            await verify_region(config, site)
            fixture["proxied"].clear()
            driver_session, context = await driver.launch(config, asyncio.Event())
            try:
                profile, = json.loads((Path(root) / "profiles.json").read_text())["records"]
                assert profile["deviceModel"] == config["device_model"]
                assert profile["managedPort"] == config["proxy_port"]
                assert profile["followProxyTimeZone"] and not profile["followProxyLanguages"]
                assert not profile.get("timeZoneIdentifier") and not profile["languages"]
                # This SOCKS stub rejects external names. A fresh launch must query through this
                # proxy and still be able to load the test site when all three providers fail.
                assert {"ipwho.is", "api.ip.sb", "www.cloudflare.com"} <= set(fixture["proxied"])
                page = context.pages[0]
                await page.wait_for_load_state("load", timeout=5000)
                url = f'http://{fixture["SITE"]}:{site.server_address[1]}/'
                response = await page.goto(url, timeout=10000)
                assert response.ok and await page.title() == fixture["TITLE"]
                assert fixture["SITE"] in fixture["proxied"]
                await verify_clipping(page)
                arg = {"text": "hello", "values": [1, False, 2.3]}
                assert await page.evaluate("arg => ({arg, ok:true})", arg) == dict(arg=arg, ok=True)
                await page.evaluate("""() => {
                    document.body.innerHTML = '<input id="field"><button>Save</button>';
                    document.querySelector('button').onclick = () => document.title = document.querySelector('input').value;
                }""")
                await page.wait_for_selector("#field", timeout=4000)
                await page.evaluate("""() => {
                    window.motion = [];
                    document.addEventListener("mousemove", e => motion.push([e.clientX, e.clientY, e.buttons, e.isTrusted]));
                }""")
                await page.mouse.move(40, 100)
                await page.wait_for_timeout(100)
                await page.mouse.move(160, 160, steps=3)
                await page.wait_for_timeout(150)
                events = await page.evaluate("motion")
                assert events[-4:] == [[40, 100, 0, True], [80, 120, 0, True],
                                      [120, 140, 0, True], [160, 160, 0, True]], events
                await page.focus("#field")
                await page.focus("body", timeout=1000)
                assert await page.evaluate("document.activeElement.id") == "field"
                await page.fill("#field", "Safari")
                await page.click("button")
                assert await page.title() == "Safari"
                assert (await page.screenshot()).startswith(bytes.fromhex("89504e470d0a1a0a"))
                assert await page.evaluate("document.title;") == "Safari"
                assert await page.evaluate("const field = document.querySelector('input'); field.value;") == "Safari"
                assert await page.evaluate("value => value + 1;", 41) == 42
                await page.evaluate("""() => {
                    const link = document.createElement("a");
                    link.href = URL.createObjectURL(new Blob(["fixture"]));
                    link.download = "managed-test.txt";
                    link.id = "save";
                    link.textContent = "Download";
                    document.body.append(link);
                }""")
                downloads = asyncio.Queue()
                listener = downloads.put_nowait
                page.on("download", listener)
                for _ in range(2):
                    await page.click("#save", timeout=2500)
                    item = await asyncio.wait_for(downloads.get(), 4)
                    assert (await item.path()).read_bytes() == b"fixture"
                    await item.delete()
                page.remove_listener("download", listener)
                # A regular navigation converted to an attachment never replaces this document.
                await page.evaluate("""() => {
                    const link = document.getElementById("save");
                    link.removeAttribute("download");
                    link.href = "/attachment";
                }""")
                async with page.expect_download(timeout=4500) as pending:
                    await page.click("#save", timeout=2500)
                item = await pending.value
                assert (await item.path()).read_bytes() == b"local"
                await item.delete()
                await page.wait_for_load_state("domcontentloaded", timeout=1000)
                await page.wait_for_load_state("load", timeout=1000)
                assert page.url == url and await page.title() == "Safari"
                await page.evaluate("history.pushState({}, '', '/pushed')")
                await page.wait_for_url("**/pushed", timeout=2500)
                await page.go_back(timeout=2500)
                await page.wait_for_url(url, timeout=2500)
                await page.go_forward(timeout=2500)
                await page.wait_for_url("**/pushed", timeout=2500)
                # A new fragment preserves the active document even after history traversal.
                before = fixture["requests"].count("/pushed")
                for suffix in ("#", "#detail", "#section"):
                    target = url + "pushed" + suffix
                    assert await page.goto(target, timeout=2500) is None
                    assert page.url == target and await page.evaluate("document.title") == "Safari"

                async with context.expect_page(timeout=5000) as opened:
                    await page.evaluate("""() => {
                        const link = document.createElement('a');
                        link.href = '/popup';
                        link.target = '_blank';
                        document.body.appendChild(link);
                        link.click();
                    }""")
                popup = await opened.value
                await popup.wait_for_load_state(timeout=5000)
                result = (popup.url, await popup.title())
                assert result == (url + "popup", fixture["TITLE"]), result
                stale = await popup.wait_for_selector("body", state="attached", timeout=2000)
                assert stale is not None
                await popup.close()
                await asyncio.wait_for(stale.dispose(), 3)
                assert await asyncio.wait_for(page.evaluate("6 * 7"), 3) == 42
                async with context.expect_page(timeout=5000) as window:
                    assert await page.evaluate("() => { const w = window.open('/child', '_blank'); return w?.opener === window; }")
                child = await window.value
                await child.wait_for_load_state(timeout=5000)
                assert child.url == url + "child" and await child.evaluate("window.opener !== null")
                await child.close()
                for operation in ("move", "click", "press"):
                    await verify_input_interruption(context, operation)

                assert fixture["requests"].count("/pushed") == before
                assert await page.evaluate("document.title") == "Safari"
                # Repeating the exact URL, including the same fragment, loads a new document.
                reloaded = await page.goto(url + "pushed#section", timeout=2500)
                assert reloaded and reloaded.ok and page.url == url + "pushed#section"
                assert fixture["requests"].count("/pushed") == before + 1
                assert await page.title() == fixture["TITLE"]
                await page.evaluate("history.pushState({modal: 1}, '', location.href)")
                await page.go_back(timeout=2500)
                assert await page.evaluate("history.state?.modal ?? 0") == 0
                await page.go_forward(timeout=2500)
                assert await page.evaluate("history.state.modal") == 1
                # A fragment must keep waiting for the original document after an early commit.
                site.stream_requests = 0
                await page.goto(url + "stream", wait_until="commit", timeout=5000)
                assert await page.goto(url + "stream#target", wait_until="load", timeout=2500) is None
                assert await page.evaluate("[document.readyState, !!window.tailSeen]") == ["complete", True]
                assert site.stream_requests == 1
                await page.goto(url + "landing", timeout=5000)
                assert page.url == url + "dashboard", page.url
                await page.goto(url + "policy", timeout=5000)
                assert await page.evaluate("document.title;") == "Navigation"
                assert await page.evaluate("const name = document.title; name + ' test';") == "Navigation test"
                assert await page.evaluate("async () => { await document.fonts.ready; return document.readyState; }") == "complete"

                proxy.shutdown()
                proxy.server_close()
                # An existing, idle tunnel must not serve the outage request.
                try:
                    await page.goto(f'http://{fixture["SITE"]}:{other.server_address[1]}/down', timeout=10000)
                except Error as error:
                    assert "WebKit navigation failed" in str(error), error
                else:
                    raise AssertionError("navigation succeeded after proxy shutdown")
                assert "/down" not in fixture["requests"]
            finally:
                await driver_session.__aexit__()
        finally:
            for server in (site, other, proxy):
                server.shutdown()
                server.server_close()
    print("Playwright and SOCKS5 checks passed")


if __name__ == "__main__":
    asyncio.run(asyncio.wait_for(verify(), 60))
