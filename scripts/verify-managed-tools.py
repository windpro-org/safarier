"""Opt-in, isolated Safari Worker test. All sites, files and profile data are synthetic."""
import asyncio
import base64
import importlib
import io
import json
import os
from pathlib import Path
import runpy
import secrets
import socket
import sys
import tempfile
import time
import uuid

import httpx
from mcp import ClientSession
from mcp.client.streamable_http import streamablehttp_client
from PIL import Image

os.environ.setdefault("SAFARIER_TEST_DISPLAY", "auto")
sys.path.insert(0, os.environ["MCP_SERVER_ROOT"])
os.environ["MCP_BROWSER_ENGINE"] = "safari"
worker = importlib.import_module("mcp-controller.service.supervisors.camoufox_worker")
fixture = runpy.run_path(str(Path(__file__).with_name("smoke-test-package.py")))
TOOLS = set("""
    list_pages select_page close_page navigate go_back go_forward click type press_key
    scroll evaluate wait_for_selector wait screenshot storage_state upload download new_page mouse_move
""".split())
SLOT = "art-" + "1" * 32
URI = f"artifact://{SLOT}/"

PAGES = {
    "/gate": "<p id=country>192.0.2.7 US</p>",
    "/stop": "<p id=country>192.0.2.8 FR</p>",
    "/jump": '<img src="/slow"><script>setTimeout(()=>location.replace("/hop"),50)</script>',
    "/hop": '<img src="/slow"><script>location.replace("/panel")</script>',
    "/controls": """
        <div style="overflow:auto;height:80px;width:250px" id=box>
          <div style="height:260px"></div><button id=below onclick="hits++">nested</button>
        </div>
        <script>window.hits=window.menus=window.edits=0</script>
        <button id=menuTarget oncontextmenu="menus++">Context</button>
        <input id=plain><input id=limited maxlength=3>
        <input id=formatted oninput="edits++; this.value=this.value.toUpperCase()">
        <input id=canceled onbeforeinput="return false">
        <input id=keep value="original" onbeforeinput="return false">
        <div id=placeholder contenteditable><p><br></p></div>
        <div id=clearable contenteditable onkeydown="event.preventDefault()"
             oninput="this.dataset.edits=Number(this.dataset.edits||0)+1">original</div>
        <div id=custom contenteditable>initial</div>
        <div id=structured contenteditable><p>initial</p></div>
        <div id=mismatch contenteditable onbeforeinput="event.preventDefault();this.textContent='other'">original</div>
        <div id=refuse contenteditable onbeforeinput="event.preventDefault()">original</div>
        <script>
          window.structuredEdits=0;
          structured.onbeforeinput=e=>{
            e.preventDefault();
            structuredEdits++;
            const lines=e.data.split(String.fromCharCode(10));
            structured.replaceChildren(...lines.map(line=>{
              const p=document.createElement('p');
              p.textContent=line+String.fromCharCode(8203);
              return p;
            }));
          };
          window.customEdits=0;
          custom.onbeforeinput=e=>{
            e.preventDefault();
            customEdits++;
            const value=e.data;
            setTimeout(()=>custom.textContent=value ?? '',40);
          };
        </script>
        <div id=rich contenteditable oninput="this.append('&#8203;')">Text</div>""",
    "/editing": """
        <div id=editor contenteditable=true><p data-placeholder="Ask"><br></p></div>
        <div id=multi contenteditable=true><p>keep</p><p>stale text</p><p>tail</p></div>
        <input id=search><label for=search>Search</label>
        <div id=feed style="overflow:auto;height:80px"><div style="height:500px">List</div></div>
        <script>
          window.keys=[];
          document.onkeydown=e=>keys.push([e.target.id,e.key,e.isTrusted]);
        </script>""",
    "/hover": """
        <style>button {position:fixed;left:90px;top:100px;width:160px;height:50px}</style>
        <button id=under>Other</button><button id=target>Target</button>
        <script>
          window.events=[];
          for (const name of ['mousedown','click','contextmenu'])
            document.addEventListener(name, e=>events.push(e.target.id+':'+name), true);
        </script>""",
    "/panel": """
        <input id=first><script>
        window.keys=[]; first.onkeydown=e=>keys.push([e.key,e.code,first.selectionStart, first.selectionEnd]);
        </script><button aria-label="Account" onclick="document.querySelector('aside').hidden=false">Open</button>
        <aside hidden>Panel</aside><button disabled>Unavailable</button>""",
    "/list": """
        <div id=feed style="margin-left:200px;overflow:auto;height:160px;width:300px">
          <div style="height:2000px;width:900px">Row</div>
        </div><script>
          window.clicks=window.wheels=window.presses=window.drags=0;
          window.lastMove=null;
          feed.onmousemove=e=>{lastMove=[e.clientX,e.clientY,e.buttons,e.isTrusted]};
          document.onmousedown=()=>presses++; document.ondragstart=()=>drags++;
          feed.onclick=()=>clicks++; feed.onwheel=()=>wheels++;
        </script>""",
    "/ask": """
        <style>
          #modal{position:fixed;inset:0;background:silver;z-index:2}
          #editor{border:1px solid;width:540px;height:74px}
          #side,#feed{overflow:auto;width:300px;height:160px}
          #side{float:left} #feed{margin-left:330px}
        </style>
        <div id=modal><button onclick="this.parentElement.remove()">Dismiss</button></div>
        <div contenteditable id=editor>stale text</div>
        <button disabled id=send>Send</button><span id=echo></span>
        <div id=side><div style="height:1200px"></div></div><div id=feed></div>
        <script>
          window.inputs=window.before=window.submits=0;
          editor.onbeforeinput=()=>before++;
          editor.oninput=()=>{inputs++; send.disabled=false};
          send.onclick=()=>{
            submits++; echo.innerText=editor.innerText;
            setTimeout(()=>feed.innerHTML='<div style="height:1250px">Answer</div><div id=end>Done</div>',250);
          };
        </script>""",
    "/files": """
        <label for=chooser>File</label><input id=chooser hidden type=file multiple><a download href="/sample">Download</a>
        <script>
          window.clicks=0; chooser.onclick=()=>clicks++;
          chooser.onchange=async e=>{
            window.result=null;
            const files=Array.from(e.target.files);
            await new Promise(ok=>setTimeout(ok,150));
            window.result=await Promise.all(files.map(async f=>[f.name,f.type,await f.text()]));
          }
        </script>""",
    "/storage": """
        <p>Preparing</p><script>
          localStorage.setItem("port", location.port);
          const done = name=>new Promise(resolve=>{
            const db=indexedDB.open(name,1);
            db.onupgradeneeded=()=>db.result.createObjectStore("items");
            db.onsuccess=()=>{
              const tx=db.result.transaction("items","readwrite");
              tx.objectStore("items").put(location.port,1);
              tx.oncomplete=()=>{db.result.close();resolve()};
            }
          });
          Promise.all([done('first'),done('second')]).then(()=>document.querySelector('p').id='ready');
        </script>""",
    "/masked": """
        <style>body {margin:0;background:white;height:345vh}
          .private {width:130px;height:45px}
          #fixed {position:fixed;top:44px;left:30px;background:red}
          #pin {position:sticky;top:60px;margin-left:240px;background:blue}
          #tail {position:fixed;bottom:30px;left:440px;background:yellow}
        </style>
        <div style="height:200px"></div><div class=private id=pin></div>
        <div class=private id=fixed></div><div class=private id=tail></div>""",
    "/photo": """
        <style>body{margin:0} #mark{height:50px;background:red}
        footer{margin-top:2100px;background:blue;height:50px}</style>
        <div id=mark></div><footer></footer>""",
}
PAGES["/pending"] = PAGES["/ask"].replace(",250);", ",60000);")


class Site(fixture["Site"]):
    def do_GET(self):
        fixture["requests"].append(self.path)
        if self.path == "/slow":
            time.sleep(0.6)
            self.close_connection = True
            return
        file = self.path == "/sample"
        data = b"fixture" if file else ("<!doctype html><meta charset=utf-8>" + PAGES.get(self.path, "")).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream" if file else "text/html")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Test", "local")
        if file:
            self.send_header("Content-Disposition", 'attachment; filename="fixture.txt"')
        if self.path == "/storage":
            self.send_header("Set-Cookie", "demo=local; Path=/; HttpOnly; SameSite=Lax")
        self.end_headers()
        self.wfile.write(data)


async def verify(client, origins, folder):
    tools = {tool.name: tool.inputSchema for tool in (await client.list_tools()).tools}
    assert TOOLS <= tools.keys(), TOOLS - tools.keys()
    assert set(tools["scroll"]["properties"]) == {"delta_x", "delta_y"}
    assert tools["scroll"]["required"] == ["delta_x", "delta_y"]
    assert tools["mouse_move"]["required"] == ["x", "y"]
    seen = set()

    async def call(name, *, error=False, **args):
        response = await asyncio.wait_for(client.call_tool(name, arguments=args), 12)
        assert bool(response.isError) == error, (name, response.content[0].text if response.isError else "expected error")
        if error:
            return
        seen.add(name)
        if name == "screenshot":
            return base64.b64decode(response.content[0].data)
        if response.structuredContent is not None:
            data = response.structuredContent
            data = data["result"] if list(data) == ["result"] else data
            return json.loads(data) if isinstance(data, str) else data
        if not response.content:
            return None
        return json.loads(response.content[0].text)

    async def read(expr, arg=None):
        return (await call("evaluate", expression=f"arg => ({{value: ({expr})}})", arg=arg))["value"]

    async def goto(path, origin=0, stage="load"):
        url = origins[origin] + path
        response = await call("navigate", url=url, wait_until=stage, timeout=5000)
        assert response["url"] == url and response["status"] == 200 and response["status_text"] == "OK"
        assert response["headers"]["x-test"] == "local"

    async def visible(selector):
        assert (await call("wait_for_selector", selector=selector, strict=True, timeout=2000))["element_ref"]

    async def aim():
        xy = await read("((b)=>({x:b.left+80,y:b.top+80}))(feed.getBoundingClientRect())")
        assert await call("mouse_move", **xy) is None
        await call("wait", timeout=120)
        assert await read("feed.contains(document.elementFromPoint(arg.x,arg.y)) && feed.matches(':hover')", xy)
        return xy

    async def wheel(delta):
        assert await call("scroll", delta_x=0, delta_y=delta) is None
        await call("wait", timeout=240)
        return await read("feed.scrollTop")

    original, = await call("list_pages")
    task = await call("new_page")
    assert original["page_id"] != task["page_id"]
    assert (await call("select_page", page_id=task["page_id"]))["url"] == "about:blank"
    await goto("/stop")
    assert (await read("country.innerText")).endswith(" FR")
    assert "/panel" not in fixture["requests"]
    await goto("/gate", stage="domcontentloaded")
    assert (await read("country.innerText")).endswith(" US")
    for tool, path in [("go_back", "/stop"), ("go_forward", "/gate")]:
        response = await call(tool, timeout=3000)
        assert response["status"] == 200 and response["url"].endswith(path), response
    response = await call("navigate", url=origins[0]+"/jump", timeout=3000)
    assert response["url"] == origins[0]+"/panel" and response["status"] == 200
    await visible("#first")
    assert await read("location.pathname") == "/panel"
    await call("navigate", url=origins[0]+"/jump", wait_until="commit", timeout=3000)
    await visible("#first")
    await goto("/panel", stage="networkidle")
    await call("press_key", key="Tab")
    await call("wait", timeout=120)
    assert await read("document.activeElement.id") == "first"
    await call("type", selector="#first", value="one", strict=True)
    await call("press_key", selector="#first", key="End")
    await call("press_key", selector="#first", key="x", delay=20)
    await call("wait", timeout=120)
    assert await read("first.value") == "onex", await read("[first.value,keys,first.selectionStart]")
    await call("type", selector="#first", value="", timeout=1500)
    await call("click", selector="button", strict=True, error=True)
    await call("click", selector="button:disabled", timeout=200, error=True)
    button = 'role=button[name="Account"]'
    await call("click", selector=button, trial=True, timeout=2000)
    assert await call("wait_for_selector", selector="aside", state="hidden", timeout=500) is None
    await call("click", selector=button, timeout=2000)
    await visible("aside")
    assert (await call("screenshot")).startswith(b"\x89PNG")
    await goto("/editing")
    await call("click", selector="p[data-placeholder]", timeout=1500)
    await call("type", selector="#editor p", value="Hello", timeout=1500)
    assert await read("editor.innerText") == "Hello"
    await call("type", selector="#editor p", value="", timeout=1500)
    assert await read("editor.textContent") == ""
    await call("click", selector="#editor p", timeout=1500)
    await call("press_key", selector="#editor p", key="x", timeout=1500)
    await call("wait", timeout=120)
    assert await read("editor.innerText") == "x"
    await call("type", selector="text=stale text", value="new", timeout=1500)
    assert await read("Array.from(multi.children, p=>p.innerText)") == ["keep", "new", "tail"]
    await call("click", selector="#search", timeout=1500)
    for target in ("body", "#feed", "label"):
        await call("press_key", selector=target, key="Escape", timeout=1500)
    await call("wait", timeout=120)
    assert await read("keys.slice(-3)") == [["search", "Escape", True]] * 3

    # Native hover may move or replace a button before the press.
    for change, expected in [("target.style.left='380px'", ["target:mousedown", "target:click"]),
                             ("target.remove()", []), ("under.style.zIndex=2", [])]:
        await goto("/hover")
        await call("mouse_move", x=520, y=250)
        await read("target.onmousemove=()=>{" + change + "},true")
        await call("click", selector="#target", timeout=750, error=not expected)
        assert await read("events") == expected, change
    await call("click", selector="#under", timeout=1500)
    assert await read("events") == ["under:mousedown", "under:click"]

    await goto("/controls")
    await call("click", selector="#below", timeout=1500)
    assert await read("hits===1 && box.scrollTop>0")
    await read("box.scrollTop=0")
    await call("click", selector="#below", force=True, timeout=1500)
    assert await read("hits===2 && box.scrollTop>0")
    await read("box.scrollTop=below.offsetTop-box.offsetTop-box.clientHeight+6")
    await call("click", selector="#below", timeout=1500)
    assert await read("hits") == 3
    for selector, value, expected in [
        ("#plain", "a\nb", "ab"), ("#limited", "abcd", "abc"),
        ("#formatted", "mixed", "MIXED"), ("#rich", "hello", "hello\u200b")
    ]:
        await call("type", selector=selector, value=value, timeout=1500)
        actual = await read("((e)=>e.value ?? e.textContent)(document.querySelector(arg))", selector)
        assert actual == expected, (selector, actual, expected)
    assert await read("edits") == 1
    for value in ("Message", "Message", ""):
        await call("type", selector="#custom", value=value, timeout=1500)
        assert await read("custom.textContent") == value
    assert await read("customEdits") == 3
    # Replacing the selected paragraph may replace the only child of the same editing host.
    await call("type", selector="#structured p", value="one  part", timeout=1500)
    assert await read("structured.textContent") == "one  part\u200b"
    await call("type", selector="#structured", value="one\ntwo", timeout=1500)
    assert await read("Array.from(structured.children,p=>p.textContent)") == ["one\u200b", "two\u200b"]
    assert await read("structuredEdits") == 2
    await call("type", selector="#mismatch", value="requested", timeout=400, error=True)
    assert await read("mismatch.textContent") == "other"
    for value in ("original", "different", ""):
        await call("type", selector="#refuse", value=value, timeout=400, error=True)
    assert await read("refuse.textContent") == "original"
    await call("type", selector="#canceled", value="blocked", timeout=400, error=True)
    assert await read("canceled.value") == ""
    await call("type", selector="#keep", value="", timeout=400, error=True)
    assert await read("keep.value") == "original"
    for selector in ("#placeholder", "#clearable", "#clearable"):
        await call("type", selector=selector, value="", timeout=1500)
    assert await read("[placeholder.textContent,clearable.textContent,clearable.dataset.edits]") == ["", "", "1"]
    for count, options in enumerate([dict(button="right"), dict(modifiers=["Control"])], 1):
        await call("click", selector="#menuTarget", timeout=1500, **options)
        await call("wait", timeout=120)
        assert await read("menus") == count
    await goto("/list")
    await call("mouse_move", x=20, y=40)
    xy = await aim()
    assert await read("lastMove") == [xy["x"], xy["y"], 0, True]
    for invalid in [dict(x=0), dict(x=-1, y=40), dict(x=10, y=10, steps=0), dict(x=10, y=10, steps=1001)]:
        await call("mouse_move", error=True, **invalid)
    await call("scroll", delta_y=10, error=True)
    await call("wait", timeout=180)
    assert await read("[clicks,presses,drags,wheels,feed.scrollTop,scrollY]") == [0] * 6
    assert await wheel(160) == 160
    # Moving on another page must not displace the first page's cursor.
    other = await call("new_page")
    await goto("/list")
    await call("mouse_move", x=20, y=40, steps=2)
    # Keep the new tab open while targeting the previous one through MCP.
    await call("select_page", page_id=task["page_id"])
    assert await wheel(-100) == 60
    assert await read("[clicks,wheels,scrollY]") == [0, 2, 0]
    await call("scroll", delta_x=80, delta_y=0)
    await call("wait", timeout=200)
    assert await read("feed.scrollLeft") == 80
    await call("select_page", page_id=other["page_id"])
    assert await read("[feed.scrollTop,feed.scrollLeft,wheels]") == [0, 0, 0]
    await read("""(() => {
        window.closeAttempts = 0;
        window.addEventListener("beforeunload", e => { closeAttempts++; e.preventDefault() }, {once:true});
        return true;
    })()""")
    await call("close_page", page_id=other["page_id"], run_before_unload=True)
    assert other["page_id"] in [p["page_id"] for p in await call("list_pages")]
    await call("select_page", page_id=other["page_id"])
    assert await read("closeAttempts") == 1
    await call("close_page", page_id=other["page_id"])
    await call("select_page", page_id=task["page_id"])
    for path in ("/pending", "/ask"):
        await goto(path)
        await call("click", selector="#editor", timeout=200, error=True)
        await call("click", selector="text=Dismiss", timeout=2000)
        assert await call("wait_for_selector", selector="#modal", state="detached") is None
        await call("click", selector="#editor", timeout=2000)
        question = "How can I test a small function?"
        await call("type", selector="#editor", value=question, timeout=2000)
        assert await read("[editor.innerText===arg,inputs,before,!send.disabled]", question) == [True, 1, 1, True]
        await call("click", selector="#send", timeout=2000)
        await call("wait", timeout=460)
        assert await read("[echo.innerText===arg,submits]", question) == [True, 1]
        if path == "/pending":
            assert not await read("!!document.querySelector('#end')")
            assert any(p["page_id"] == task["page_id"] for p in await call("list_pages"))
    await visible("#end")
    await aim()
    for _ in range(8):
        await wheel(140)
    assert await read("feed.scrollTop+feed.clientHeight >= feed.scrollHeight-2 && side.scrollTop===0"
                      " && end.getBoundingClientRect().bottom <= feed.getBoundingClientRect().bottom+2")
    print("Task page, gate, account panel, nested scrolling and single submission passed", flush=True)

    await goto("/files")
    target = folder / SLOT / "input" / "sample.txt"
    target.parent.mkdir(parents=True)
    target.write_bytes(b"hello")
    payload = dict(name="b.txt", mimeType="text/custom", buffer="dHdv")
    for files, expected in [
        (URI+"sample.txt", [["sample.txt", "text/plain", "hello"]]),
        ([], []),
        (payload, [["b.txt", "text/custom", "two"]]),
        ([payload, payload], [["b.txt", "text/custom", "two"]] * 2),
    ]:
        await call("upload", selector="#chooser", files=files, timeout=2200)
        await call("wait", timeout=320)
        actual = await read("[clicks,result]")
        assert actual == [0, expected], (actual, expected)
    for files, expected in [(URI+"sample.txt", "hello"), ([], None), (payload, "two")]:
        await call("upload", selector="label", files=files, timeout=2200)
        await call("wait", timeout=320)
        assert await read("result.length ? result[0][2] : null") == expected
    for change in ["e.target.value=''", "e.target.remove()"]:
        await goto("/files")
        await read("chooser.addEventListener('change',e=>{" + change + "})")
        await call("upload", selector="#chooser", files=URI+"sample.txt", timeout=1800)
        await call("wait", timeout=320)
        assert await read("result") == [["sample.txt", "text/plain", "hello"]]
    output = folder / SLOT / "output"
    await call("download", selector="a", path=URI+"out.txt")
    assert (output / "out.txt").read_bytes() == b"fixture"
    await read("document.querySelector('a').outerHTML='<a target=_blank href=/sample>Popup</a>'")
    await call("download", selector="a", path=URI+"popup.txt")
    assert (output / "popup.txt").read_bytes() == b"fixture"
    assert {p["page_id"] for p in await call("list_pages")} == {original["page_id"], task["page_id"]}
    await goto("/photo")
    data = await call("screenshot", path=URI+"page.jpg", quality=85, clip=dict(x=0,y=0,width=120,height=100))
    assert data.startswith(b"\xff\xd8") and data == (output / "page.jpg").read_bytes()
    data = await call("screenshot", full_page=True, scale="css", mask=["#mark"], mask_color="#00ff00",
                      style="footer { background: #ffff00 }", animations="disabled", caret="hide")
    image = Image.open(io.BytesIO(data)).convert("RGB")
    pixels = [image.getpixel((12, y)) for y in (10, 2180)]
    assert image.height == 2200 and all(abs(a-b) < 10 for actual, expected in zip(pixels, [(0,255,0), (255,255,0)])
                                        for a, b in zip(actual, expected)), (image.size, pixels)
    assert await read("scrollY") == 0
    assert await read("getComputedStyle(document.querySelector('footer')).backgroundColor") == "rgb(0, 0, 255)"
    await goto("/masked")
    height, start = await read("(scrollTo(0,112), [innerHeight,scrollY])")
    assert start == 112
    for clip in [None, dict(x=15, y=20, width=550, height=height*2+130)]:
        data = await call("screenshot", full_page=True, scale="css", mask=[".private"],
                          mask_color="#00ff00", clip=clip)
        image = Image.open(io.BytesIO(data)).convert("RGB")
        # Only the white background and the green masks may survive, even on
        # the last tile where WebKit clamps the requested scroll position.
        colors = image.getcolors(64)
        assert colors and all(g > 240 and abs(r-b) < 10 for _, (r,g,b) in colors), colors
        assert image.getpixel((50, height+60))[0] < 10
        assert image.getpixel((390, height+60))[0] > 240
        assert await read("scrollY") == start

    for index in range(2):
        await goto("/storage", origin=index)
        await visible("#ready")
    await call("close_page", page_id=task["page_id"], reason="test complete")
    assert [p["page_id"] for p in await call("list_pages")] == [original["page_id"]]
    await call("select_page", page_id=task["page_id"], error=True)
    requests = list(fixture["requests"])
    # Repeat after page closure to exercise scheduling of a detached reader.
    for include in (False, True, False, True):
        state = await call("storage_state", indexed_db=include, path=URI+"state.json")
        assert json.loads((output / "state.json").read_text()) == state
        assert {entry["origin"] for entry in state["origins"]} == set(origins)
        assert any(c["name"] == "demo" and c["httpOnly"] for c in state["cookies"])
        for entry in state["origins"]:
            port = entry["origin"].split(":")[-1]
            assert entry["localStorage"] == [dict(name="port", value=port)]
            databases = entry.get("indexedDB", [])
            assert len(databases) == (2 if include else 0)
            for db in databases:
                assert db["stores"][0]["records"] == [{"key": 1, "value": port}]
    assert requests == fixture["requests"]
    await call("close_page", page_id=original["page_id"])
    assert await call("list_pages") == []
    assert (await call("new_page"))["page_id"] != original["page_id"]
    assert TOOLS <= seen
    print(f"{len(seen)} MCP tools passed, including independent pointer movement, files, screenshots and two-origin storage")


async def run(root):
    sites = [fixture["serve"](Site) for _ in range(2)]
    proxy = fixture["serve"](fixture["Socks"])
    origins = [f'http://{fixture["SITE"]}:{s.server_address[1]}' for s in sites]
    os.environ.update(SAFARIER_HOME=str(root), SAFARIER_GEO_RELAUNCHED="1", SAFARIER_GEO_COUNTRY="US",
                      SAFARIER_GEO_LANGUAGES="en-US,en", SAFARIER_GEO_TIMEZONE="America/Los_Angeles",
                      SAFARIER_GEO_SOURCE="lookup:fixture")
    config = root / "worker.json"
    config.write_text(json.dumps(dict(engine="safari", mode="visible", profile_id=str(uuid.uuid4()),
                                      profile_ref="local-test", proxy_port=proxy.server_address[1],
                                      device_model="macbook-air-13-m2", artifact_dir=str(root / "artifacts"))))
    worker._broker_mode = True
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        sock.listen()
        port = sock.getsockname()[1]
        token = secrets.token_urlsafe(24)
        server = asyncio.create_task(worker._run(config, None, sock.detach(), token))
        try:
            await asyncio.wait_for(worker._ready_context(), 35)
            async with streamablehttp_client(
                f"http://127.0.0.1:{port}/mcp", headers={"Authorization": f"Bearer {token}"},
                httpx_client_factory=lambda **opts: httpx.AsyncClient(trust_env=False, **opts)
            ) as (reader, writer, _):
                async with ClientSession(reader, writer) as client:
                    await client.initialize()
                    await verify(client, origins, root / "artifacts")
            assert set(fixture["proxied"]) == {fixture["SITE"]}
        finally:
            worker._browser_closed.set()
            await asyncio.wait_for(server, 12)
            for service in [proxy, *sites]:
                service.shutdown()
                service.server_close()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        asyncio.run(run(Path(directory)))
