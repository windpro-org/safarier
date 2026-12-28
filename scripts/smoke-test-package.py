#!/usr/bin/env python3
"""Check the signed app with isolated profiles and an in-process SOCKS5 fixture."""
import argparse
import base64
import fcntl
from pathlib import Path
import uuid
import http.server
import json
import os
import re
import shutil
import signal
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time

TITLE = "Safarier package smoke test"
SITE = "smoke.safarier.test"
DIRECT = "direct.safarier.test"
MUST_BE_ACTIVE = ("dataIsolation", "localNetworkGuard")
MUST_BE_ACTIVE_WITH_PROXY = ("proxy", "proxyBypassGuard")

PAGE = f"<!doctype html><meta charset=utf-8><title>{TITLE}</title><h1>{TITLE}</h1>"
requests = []
proxied = []


class Site(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        requests.append(self.path)
        body = PAGE.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *arguments):
        pass


class Socks(socketserver.BaseRequestHandler):
    """SOCKS5 without a password. It knows one name, and otherwise reaches only this Mac."""

    def exactly(self, count):
        data = b""
        while len(data) < count:
            part = self.request.recv(count - len(data))
            if not part:
                raise ConnectionError("closed")
            data += part
        return data

    def handle(self):
        try:
            self.exactly(self.exactly(2)[1])
            self.request.sendall(b"\x05\x00")
            _, command, _, kind = self.exactly(4)
            if kind == 1:
                host = socket.inet_ntoa(self.exactly(4))
            elif kind == 3:
                host = self.exactly(self.exactly(1)[0]).decode()
            else:
                host = socket.inet_ntop(socket.AF_INET6, self.exactly(16))
            port = int.from_bytes(self.exactly(2), "big")
            proxied.append(host)
            if command != 1 or host not in (SITE, "127.0.0.1"):
                self.request.sendall(b"\x05\x02\x00\x01" + bytes(6))
                return
            with socket.create_connection(("127.0.0.1", port), timeout=20) as upstream:
                self.request.sendall(b"\x05\x00\x00\x01" + bytes(6))
                back = threading.Thread(target=self.copy, args=(upstream, self.request), daemon=True)
                back.start()
                self.copy(self.request, upstream)
                back.join(20)
        except OSError:
            pass

    @staticmethod
    def copy(source, target):
        try:
            while data := source.recv(65536):
                target.sendall(data)
            target.shutdown(socket.SHUT_WR)
        except OSError:
            pass


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True


def serve(handler):
    server = Server(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def step(text):
    print(f"\n== {text}", flush=True)


class Failure(Exception):
    pass


failures = []


def fail(text):
    raise Failure(text)


def attempt(action, *arguments, **options):
    """One failed step does not hide what the others would show."""
    try:
        action(*arguments, **options)
    except (Failure, subprocess.SubprocessError, OSError, ValueError, KeyError, TypeError) as error:
        failures.append(str(error))
        print(f"::error::package smoke test: {error}", flush=True)


class App:
    def __init__(self, bundle, home):
        self.binary = os.path.join(bundle, "Contents/MacOS/Safarier")
        self.home = home
        self.environment = {k: v for k, v in os.environ.items() if not k.startswith("SAFARIER_")}
        self.environment["SAFARIER_HOME"] = home

        Path(home).mkdir(mode=0o700)

    def run(self, profile, url=None):
        spec = dict(profileID=profile, startURLs=[url] if url else [], languages=[], probe=True, background=False)
        launch = base64.b64encode(json.dumps(spec).encode()).decode()
        return subprocess.run([self.binary], env=dict(self.environment, SAFARIER_RUNNER=launch),
                              capture_output=True, text=True, timeout=100)

    def probe(self, label, profile, *arguments, required=MUST_BE_ACTIVE):
        step(f"probe: {label}")
        result = self.run(profile, *arguments)
        if result.returncode != 0:
            error = re.search(r'"error" : "(.*)"', result.stdout)
            print(error[1] if error else result.stdout[-3000:], result.stderr[-3000:], sep="\n")
            fail(f"{label}: probe exited with {result.returncode}")
        report, _ = json.JSONDecoder().raw_decode(result.stdout[result.stdout.index("{"):])
        print("environment:", json.dumps(report["environment"], ensure_ascii=False))
        for name, state in sorted(report["capabilities"].items()):
            print(f"  {name}: {state['state']}  {state['detail'] or ''}")
        for line in report["spi"]["diagnostics"]:
            print(f"  [spi] {line}")
        for name in required:
            if report["capabilities"][name]["state"] != "active":
                fail(f"{label}: {name} is {report['capabilities'][name]['state']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("archive", nargs="?")
    source.add_argument("--manager", metavar="APP", help="check only the manager in an existing app bundle")
    args = parser.parse_args()
    work = tempfile.mkdtemp(prefix="sfr-", dir="/tmp")
    home = os.path.join(work, "home")
    try:
        if args.manager:
            attempt(manager, App(os.path.abspath(args.manager), home))
        else:
            attempt(check, args.archive, work)
    finally:
        # A stale PID file is normal. A live lock must never disappear with the test directory.
        owner = manager_owner(home)
        if owner is None:
            shutil.rmtree(work)
        else:
            fail(f"manager lock still held by {owner}, keeping test workspace {work}")
    step(f"{len(failures)} steps failed" if failures else "passed")
    sys.exit(1 if failures else 0)


def check(archive, work):
    step("package")
    subprocess.run(["sw_vers"], check=True)
    folder = os.path.join(work, "App folder")
    subprocess.run(["ditto", "-x", "-k", archive, folder], check=True)
    bundle = os.path.join(folder, "Safarier.app")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
    subprocess.run(["vtool", "-show-build", os.path.join(bundle, "Contents/MacOS/Safarier")], check=True)
    if os.path.isdir(os.path.join(bundle, "Contents/Helpers")):
        fail("unexpected packaged helper")
    for language in ("en", "ru", "tr", "zh-Hans"):
        strings = os.path.join(bundle, "Contents/Resources", f"{language}.lproj", "Localizable.strings")
        subprocess.run(["plutil", "-lint", strings], check=True)
    if not os.path.isfile(os.path.join(bundle, "Contents/Resources/AppIcon.icns")):
        fail("the app has no icon")

    app = App(bundle, os.path.join(work, "home"))
    site, proxy = serve(Site), serve(Socks)
    port = site.server_address[1]
    direct, proxied_id, endpoint = [str(uuid.uuid4()) for _ in range(3)]
    defaults = ["afp", "tz", "safari", "fontlist"]
    profiles = [
        dict(id=direct, name="direct", mode="ephemeral", createdAt=0, spi=defaults),
        dict(id=proxied_id, name="proxy", mode="ephemeral", createdAt=0, proxyID=endpoint,
             spi=defaults + ["webrtc", "webgpu"]),
    ]
    proxies = [dict(id=endpoint, kind="socks5", name="fixture", host="127.0.0.1", port=proxy.server_address[1])]
    for name, rows in (("profiles", profiles), ("proxies", proxies)):
        Path(app.home, name + ".json").write_text(json.dumps(dict(version=1, records=rows)))
    attempt(app.probe, "local page", direct)
    attempt(app.probe, "SOCKS5 page", proxied_id, f"http://{SITE}:{port}/through-proxy",
            required=MUST_BE_ACTIVE + MUST_BE_ACTIVE_WITH_PROXY)
    if SITE not in proxied or "/through-proxy" not in requests:
        fail("the page did not pass through SOCKS5")
    proxy.shutdown()
    proxy.server_close()
    # A preconnected SOCKS tunnel may survive listener shutdown. A fresh port forces a new connection.
    other = serve(Site)
    port = other.server_address[1]
    target = DIRECT if resolves_here(DIRECT) else SITE
    if target == DIRECT:
        attempt(app.probe, "direct target", direct, f"http://{DIRECT}:{port}/direct")
        if "/direct" not in requests:
            fail("direct target unreachable")
    elif os.environ.get("CI"):
        fail("direct.safarier.test needs a local hosts entry")
    attempt(proxy_down, app, proxied_id, f"http://{target}:{port}/outage")
    other.shutdown()
    other.server_close()
    site.shutdown()
    site.server_close()
    attempt(manager, app)


def resolves_here(name):
    try:
        return socket.gethostbyname(name) == "127.0.0.1"
    except OSError:
        return False


def manager_owner(home):
    try:
        with Path(home, "locks", "manager.lock").open("rb") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return lock.read().strip().decode(errors="replace") or "unknown"
    except FileNotFoundError:
        pass
    return None


def manager(app, duration=8, grace=5):
    step("manager")
    # Pin the UI language for this process so a saved preference cannot relaunch it through LaunchServices.
    command = [app.binary, "-AppleLanguages", "(en)", "-SafarierUILanguage", "en"]
    interrupted = []

    def interrupt(number, _frame):
        interrupted.append(number)

    # Defer cancellation across both Popen and wait. Only the child we started may be signalled.
    previous = {s: signal.signal(s, interrupt) for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
    try:
        with tempfile.TemporaryFile() as log:
            process = subprocess.Popen(command, env=app.environment, stdin=subprocess.DEVNULL,
                                       stdout=log, stderr=subprocess.STDOUT)
            try:
                deadline = time.monotonic() + duration
                while not interrupted and process.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.1)
                if interrupted:
                    return
                if process.poll() is not None:
                    log.seek(0)
                    fail(f"manager exited with {process.returncode}: {log.read()[-2000:].decode(errors='replace')}")
                ready = Path(app.home, "locks", "manager.ready")
                pid = str(process.pid)
                if manager_owner(app.home) != pid or not ready.is_file() or ready.read_text().strip() != pid:
                    fail(f"manager {process.pid} did not become ready in the test workspace")
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=grace)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait(timeout=grace)
                        fail(f"manager {process.pid} did not stop after SIGTERM and had to be killed")
    finally:
        for number, handler in previous.items():
            signal.signal(number, handler)
        if interrupted:
            raise SystemExit(128 + interrupted[0])
    print(f"manager {process.pid} ready and stopped")


def proxy_down(app, profile, url):
    step("proxy down")
    requests.clear()
    result = app.run(profile, url)
    # A page that never loads proves nothing if it fails for another reason.
    error = re.search(r'"error" : "(.*)"', result.stdout)
    print(f"probe exited with {result.returncode}: {error and error[1]}")
    if result.returncode != 3 or requests or "-1022" in result.stdout:
        print(result.stdout[-3000:], result.stderr[-3000:], sep="\n")
        fail(f"with the proxy down the page load must fail for that reason (server saw {requests})")


if __name__ == "__main__":
    # During archive checks a signal must unwind subprocess.run and the temporary workspace too.
    def stop(number, _frame):
        raise SystemExit(128 + number)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGHUP, stop)
    main()
