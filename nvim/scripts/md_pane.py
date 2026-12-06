#!/usr/bin/env python3
"""Render the markdown preview page in headless Chrome and hand frames to
Neovim. Started and driven by lua/md_pane.lua; standard library only.

Protocol, one JSON object per line:
  stdin   {"cmd": "open", "url": U, "width": W, "height": H}
          {"cmd": "resize", "width": W, "height": H}
          {"cmd": "redraw"}        re-announce the newest frame
          EOF                      shut down
  stdout  {"event": "ready", "version": V}
          {"event": "frame", "path": P}   a PNG of exactly W x H pixels
          {"event": "error", "message": M}
The URL arrives on stdin, not argv, because it carries the preview's session
token and argv is visible to every local user through ps.

Chrome is driven over --remote-debugging-pipe (fds 3 and 4, NUL-delimited
JSON), not a debugging port: a port would let any local process take over
the browser. Frames come from Page.startScreencast, which only produces one
when the page actually repaints; they are coalesced so a burst (smooth
scrolling, a re-render) costs one PNG per FRAME_INTERVAL, not one per paint.

Network lockdown, in layers so that one gap does not leak:
  - Fetch interception fails every page request that is not to the preview's
    own origin, including raw-IP URLs that never touch the resolver;
  - a dead proxy catches what Fetch does not see (WebSockets, anything the
    browser starts itself); loopback bypasses proxies implicitly;
  - resolver rules stop hostname lookups from ever reaching DNS;
  - WebRTC may only use the (dead) proxy, so it sends no UDP;
  - background services that phone home are switched off, and D-Bus is
    pointed nowhere.
"""

import base64
import fcntl
import json
import os
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit

CHROME = os.environ.get(
    "MD_PANE_CHROME", "/opt/chrome-headless-shell/chrome-headless-shell"
)
FRAME_INTERVAL = 0.12  # seconds between emitted frames during a burst
KEEP_FRAMES = 3  # frame files kept on disk; Lua reads the newest right away

FLAGS = [
    "--remote-debugging-pipe",
    "--hide-scrollbars",
    "--no-first-run",
    "--proxy-server=http://127.0.0.1:9",
    "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1",
    "--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
    "--disable-background-networking",
    "--disable-component-update",
    "--disable-domain-reliability",
    "--disable-sync",
    "--disable-breakpad",
    "--no-pings",
    "--disable-features=OptimizationHints,Translate,MediaRouter,"
    "DialMediaRouteProvider,NetworkTimeServiceQuerying",
]


def emit(**event):
    sys.stdout.write(json.dumps(event) + "\n")
    sys.stdout.flush()


class Chrome:
    def __init__(self, profile):
        to_r, self.to_w = os.pipe()
        self.from_r, from_w = os.pipe()
        # subprocess closes every fd not in pass_fds *after* preexec_fn, so 3
        # and 4 themselves are listed; park both ends above 9 first so
        # neither dup2 clobbers the other.
        hi_r = fcntl.fcntl(to_r, fcntl.F_DUPFD, 10)
        hi_w = fcntl.fcntl(from_w, fcntl.F_DUPFD, 10)

        def remap():
            os.dup2(hi_r, 3)
            os.dup2(hi_w, 4)

        env = dict(
            os.environ,
            DBUS_SESSION_BUS_ADDRESS="disabled:",
            DBUS_SYSTEM_BUS_ADDRESS="disabled:",
        )
        self.proc = subprocess.Popen(
            [CHROME, f"--user-data-dir={profile}", *FLAGS, "about:blank"],
            preexec_fn=remap,
            pass_fds=(3, 4),
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        for fd in {to_r, from_w, hi_r, hi_w}:
            os.close(fd)
        self.buf = b""
        self.next_id = 0
        self.replies = {}
        self.events = []
        # Called after every read, including while call() waits: Page.navigate
        # does not reply until the document request is let through Fetch.
        self.on_events = lambda: None

    def send(self, method, session=None, **params):
        self.next_id += 1
        msg = {"id": self.next_id, "method": method, "params": params}
        if session:
            msg["sessionId"] = session
        os.write(self.to_w, json.dumps(msg).encode() + b"\0")
        return self.next_id

    def read_available(self):
        """Read what the pipe has; queue replies and events. False on EOF."""
        chunk = os.read(self.from_r, 1 << 20)
        if not chunk:
            return False
        self.buf += chunk
        while b"\0" in self.buf:
            raw, self.buf = self.buf.split(b"\0", 1)
            msg = json.loads(raw)
            if "id" in msg:
                self.replies[msg["id"]] = msg
            else:
                self.events.append(msg)
        return True

    def call(self, method, session=None, timeout=15, **params):
        want = self.send(method, session, **params)
        deadline = time.monotonic() + timeout
        while want not in self.replies:
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([self.from_r], [], [], left)[0]:
                raise TimeoutError(method)
            if not self.read_available():
                raise RuntimeError("Chrome exited")
            self.on_events()
        reply = self.replies.pop(want)
        if "error" in reply:
            raise RuntimeError(f"{method}: {reply['error'].get('message')}")
        return reply.get("result", {})

    def close(self):
        if self.proc.poll() is None:
            try:
                self.send("Browser.close")
                self.proc.wait(10)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait()


class Pane:
    def __init__(self):
        self.profile = tempfile.mkdtemp(prefix="md-pane-profile-")
        self.frames_dir = tempfile.mkdtemp(prefix="md-pane-frames-")
        self.chrome = Chrome(self.profile)
        self.chrome.on_events = self.handle_events
        self.session = None
        self.origin = None
        self.size = None
        self.pending = None  # newest undelivered frame (PNG bytes)
        self.last_emit = 0.0
        self.last_path = None
        self.frame_no = 0

    # -- page setup ---------------------------------------------------------
    def open(self, url, width, height):
        u = urlsplit(url)
        self.origin = f"{u.scheme}://{u.netloc}"
        c = self.chrome
        target = c.call("Target.createTarget", url="about:blank")["targetId"]
        self.session = c.call("Target.attachToTarget", targetId=target, flatten=True)[
            "sessionId"
        ]
        c.call("Fetch.enable", self.session, patterns=[{"urlPattern": "*"}])
        c.call("Page.enable", self.session)
        self.resize(width, height)
        c.call("Page.navigate", self.session, url=url)
        emit(event="ready", version=c.call("Browser.getVersion")["product"])

    def resize(self, width, height):
        self.size = (width, height)
        c = self.chrome
        c.call(
            "Emulation.setDeviceMetricsOverride",
            self.session,
            width=width,
            height=height,
            deviceScaleFactor=1,
            mobile=False,
        )
        # Restart so frames come at the new size; a screencast keeps the
        # dimensions it started with.
        c.call("Page.stopScreencast", self.session)
        c.call(
            "Page.startScreencast",
            self.session,
            format="png",
            maxWidth=width,
            maxHeight=height,
            everyNthFrame=1,
        )

    # -- event handling -----------------------------------------------------
    def handle_events(self):
        c = self.chrome
        while c.events:
            msg = c.events.pop(0)
            method, p = msg.get("method"), msg.get("params", {})
            if method == "Fetch.requestPaused":
                self.gate(msg.get("sessionId"), p)
            elif method == "Page.screencastFrame":
                c.send(
                    "Page.screencastFrameAck", self.session, sessionId=p["sessionId"]
                )
                meta = p.get("metadata", {})
                # Drop frames from before the last resize.
                if self.size and round(meta.get("deviceWidth", 0)) == self.size[0]:
                    self.pending = base64.b64decode(p["data"])
            elif method == "Inspector.detached" or method == "Target.targetCrashed":
                raise RuntimeError(f"page lost: {method}")

    def gate(self, session, p):
        u = urlsplit(p["request"]["url"])
        if u.scheme in ("data", "blob") or f"{u.scheme}://{u.netloc}" == self.origin:
            self.chrome.send("Fetch.continueRequest", session, requestId=p["requestId"])
        else:
            self.chrome.send(
                "Fetch.failRequest",
                session,
                requestId=p["requestId"],
                errorReason="BlockedByClient",
            )

    def flush_frame(self):
        if self.pending is None or time.monotonic() - self.last_emit < FRAME_INTERVAL:
            return
        self.frame_no += 1
        path = os.path.join(self.frames_dir, f"frame-{self.frame_no}.png")
        tmp = path + ".tmp"
        with open(tmp, "wb") as f:
            f.write(self.pending)
        os.replace(tmp, path)
        stale = os.path.join(
            self.frames_dir, f"frame-{self.frame_no - KEEP_FRAMES}.png"
        )
        if os.path.exists(stale):
            os.remove(stale)
        self.pending = None
        self.last_emit = time.monotonic()
        self.last_path = path
        emit(event="frame", path=path)

    def time_to_next_frame(self):
        if self.pending is None:
            return None
        return max(0.0, FRAME_INTERVAL - (time.monotonic() - self.last_emit))

    # -- commands from Neovim -------------------------------------------------
    def command(self, line):
        msg = json.loads(line)
        cmd = msg.get("cmd")
        if cmd == "open":
            self.open(msg["url"], int(msg["width"]), int(msg["height"]))
        elif cmd == "resize" and self.session:
            size = (int(msg["width"]), int(msg["height"]))
            if size != self.size:
                self.resize(*size)
        elif cmd == "redraw" and self.last_path:
            emit(event="frame", path=self.last_path)

    def run(self):
        stdin = sys.stdin.fileno()
        pipe = self.chrome.from_r
        inbuf = b""
        while True:
            ready, _, _ = select.select(
                [stdin, pipe], [], [], self.time_to_next_frame()
            )
            if pipe in ready and not self.chrome.read_available():
                raise RuntimeError("Chrome exited")
            if stdin in ready:
                chunk = os.read(stdin, 65536)
                if not chunk:
                    return
                inbuf += chunk
                while b"\n" in inbuf:
                    line, inbuf = inbuf.split(b"\n", 1)
                    if line.strip():
                        self.command(line)
            self.handle_events()
            self.flush_frame()

    def close(self):
        self.chrome.close()
        shutil.rmtree(self.profile, ignore_errors=True)
        shutil.rmtree(self.frames_dir, ignore_errors=True)


def main():
    if not os.access(CHROME, os.X_OK):
        emit(event="error", message=f"headless Chrome not found at {CHROME}")
        return 1
    # jobstop() sends SIGTERM; turn it into a normal exit so cleanup runs.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    pane = Pane()
    try:
        pane.run()
    except (RuntimeError, TimeoutError) as e:
        emit(event="error", message=str(e))
        return 1
    finally:
        pane.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
