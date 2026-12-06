#!/usr/bin/env python3
"""Render the markdown preview page in headless Chrome and hand frames to
Neovim. Started and driven by lua/md_pane.lua; standard library only.

Protocol, one JSON object per line:
  stdin   {"cmd": "open", "url": U, "width": W, "height": H, "cell": C}
          {"cmd": "resize", "width": W, "height": H, "cell": C}
          EOF                      shut down
  stdout  {"event": "frame", "path": P}   a PNG of the page at the newest size
          {"event": "error", "message": M}
W and H are the split's size and C the width of one terminal cell, all in
terminal pixels. The page is zoomed so that a character of fenced code is C
wide: the page's own sizes are CSS pixels picked for a browser tab, and say
nothing about how large the editor's text is.
The URL arrives on stdin, not argv, because it carries the preview's session
token and argv is visible to every local user through ps.

Chrome is driven over --remote-debugging-pipe (fds 3 and 4, NUL-delimited
JSON), not a debugging port: a port would let any local process take over
the browser. Page.startScreencast says when the page has repainted, since it
only produces a frame then. Repaints are coalesced, so a burst (smooth
scrolling, a re-render) costs one PNG per FRAME_INTERVAL, not one per paint.

Where the PNG comes from depends on the zoom. A screencast frame is the size
of the viewport in CSS pixels, so on a zoomed page it is too small and the
PNG is a Page.captureScreenshot instead. On an unzoomed page the frame is
already right and is used as it is: there a screenshot makes Chrome repaint,
which the screencast reports, which would ask for the next screenshot without
end.

Network lockdown, in layers:
  - Fetch interception fails every page request that is not to the preview's
    own origin, including raw-IP URLs that never touch the resolver;
  - a dead proxy catches what Fetch does not see (WebSockets, anything the
    browser starts itself);
  - resolver rules stop hostname lookups from ever reaching DNS;
  - WebRTC may only use the (dead) proxy, so it sends no UDP;
  - background services that phone home are switched off, and D-Bus is
    pointed nowhere.
Most traffic meets two of these, but not all: a WebSocket to a raw IP
address meets only the proxy, WebRTC only its policy, and a WebSocket to
another port on this machine none, because loopback bypasses the proxy. The
page's own CSP (connect-src 'self' in nvim/assets/index.html) also stops the
WebSockets; CSP does not govern WebRTC.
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
PARSE_WAIT = 3.0  # seconds to wait for the page to parse before not zooming

# The width in CSS pixels of one character of fenced code, or null while the
# document is still loading. Measured on a hidden copy of the markup the page
# gives a code block, so the page's stylesheet decides the answer. Added and
# removed in one task: nothing else in the page sees it.
CODE_ADVANCE_JS = """
(() => {
  if (document.readyState === "loading" || location.protocol === "about:") return null;
  const host = document.createElement("div");
  host.id = "content";
  host.style.cssText = "position:absolute;visibility:hidden;left:0;top:0";
  const run = document.createElement("span");
  run.textContent = "0".repeat(100);
  host.appendChild(document.createElement("pre"))
    .appendChild(document.createElement("code"))
    .appendChild(run);
  document.body.appendChild(host);
  const width = run.getBoundingClientRect().width;
  host.remove();
  return width > 0 ? width / 100 : null;
})()
"""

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
        self.size = None  # (width, height, cell) as Neovim last sent them
        self.css_width = None  # the viewport's width in CSS pixels
        self.code_advance = None  # CSS pixels per character of fenced code
        self.zoomed = False  # frames are screenshots, not screencast frames
        self.dirty = False  # the page has repainted since the last frame
        self.cast = None  # newest screencast frame (base64 PNG), unzoomed only
        self.sent = None  # the last frame handed to Neovim (base64 PNG)
        self.last_emit = 0.0
        self.frame_no = 0

    # -- page setup ---------------------------------------------------------
    def open(self, url, width, height, cell):
        u = urlsplit(url)
        self.origin = f"{u.scheme}://{u.netloc}"
        c = self.chrome
        target = c.call("Target.createTarget", url="about:blank")["targetId"]
        self.session = c.call("Target.attachToTarget", targetId=target, flatten=True)[
            "sessionId"
        ]
        c.call("Fetch.enable", self.session, patterns=[{"urlPattern": "*"}])
        c.call("Page.enable", self.session)
        c.call("Page.navigate", self.session, url=url)
        # Before the first frame, so the preview never shows at one size and
        # then jumps to another.
        self.code_advance = self.measure_code_advance()
        self.resize(width, height, cell)

    def measure_code_advance(self):
        """CSS pixels per character of fenced code; None if the page does
        not arrive in time."""
        c = self.chrome
        deadline = time.monotonic() + PARSE_WAIT
        while time.monotonic() < deadline:
            value = c.call(
                "Runtime.evaluate",
                self.session,
                expression=CODE_ADVANCE_JS,
                returnByValue=True,
            )
            advance = value.get("result", {}).get("value")
            if advance:
                return advance
            # The page is still loading, and its requests wait on gate().
            if select.select([c.from_r], [], [], 0.05)[0]:
                if not c.read_available():
                    raise RuntimeError("Chrome exited")
                self.handle_events()
        return None

    def viewport(self, width, height, cell):
        """The CSS-pixel viewport and the zoom that fill width x height
        terminal pixels with fenced code one cell wide per character."""
        if not self.code_advance or cell <= 0:
            return width, height, 1
        # The zoom is the nearest one that makes the frame exactly `width`
        # pixels wide, so the terminal shows it without resampling; the height
        # rounds down, leaving at most a pixel row of the split unpainted.
        css_width = max(1, round(width * self.code_advance / cell))
        scale = width / css_width
        return css_width, max(1, int(height / scale)), scale

    def resize(self, width, height, cell):
        self.size = (width, height, cell)
        css_width, css_height, scale = self.viewport(width, height, cell)
        self.css_width = css_width
        self.zoomed = scale != 1
        # Neovim places the image anew with each frame, so every resize is
        # owed one, even one identical to the last.
        self.dirty, self.cast, self.sent = False, None, None
        c = self.chrome
        c.call(
            "Emulation.setDeviceMetricsOverride",
            self.session,
            width=css_width,
            height=css_height,
            deviceScaleFactor=scale,
            mobile=False,
        )
        # Restart so the screencast reports the new size, which is how
        # handle_events tells its frames from those of the size before. Zoomed,
        # its frames are only read as "repainted", so they are made cheap.
        cast = (
            {"format": "jpeg", "quality": 1, "maxWidth": 64, "maxHeight": 64}
            if self.zoomed
            else {"format": "png", "maxWidth": width, "maxHeight": height}
        )
        c.call("Page.stopScreencast", self.session)
        c.call("Page.startScreencast", self.session, everyNthFrame=1, **cast)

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
                # Not a repaint of the page as it is now sized, if from before
                # the last resize.
                if round(meta.get("deviceWidth", 0)) == self.css_width:
                    self.dirty = True
                    self.cast = None if self.zoomed else p["data"]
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
        if not self.dirty or time.monotonic() - self.last_emit < FRAME_INTERVAL:
            return
        # Cleared first: a repaint during the capture is one the PNG may miss.
        self.dirty = False
        png = self.cast
        if self.zoomed:
            shot = self.chrome.call(
                "Page.captureScreenshot", self.session, format="png"
            )
            png = shot["data"]
        # A repaint that changed nothing is not worth sending to the terminal.
        if png is None or png == self.sent:
            return
        self.sent = png
        self.frame_no += 1
        path = os.path.join(self.frames_dir, f"frame-{self.frame_no}.png")
        tmp = path + ".tmp"
        with open(tmp, "wb") as f:
            f.write(base64.b64decode(png))
        os.replace(tmp, path)
        stale = os.path.join(
            self.frames_dir, f"frame-{self.frame_no - KEEP_FRAMES}.png"
        )
        if os.path.exists(stale):
            os.remove(stale)
        self.last_emit = time.monotonic()
        emit(event="frame", path=path)

    def time_to_next_frame(self):
        if not self.dirty:
            return None
        return max(0.0, FRAME_INTERVAL - (time.monotonic() - self.last_emit))

    # -- commands from Neovim -------------------------------------------------
    def command(self, line):
        msg = json.loads(line)
        cmd = msg.get("cmd")
        if cmd == "open":
            self.open(msg["url"], *self.size_of(msg))
        elif cmd == "resize" and self.session:
            size = self.size_of(msg)
            if size != self.size:
                self.resize(*size)

    @staticmethod
    def size_of(msg):
        return int(msg["width"]), int(msg["height"]), int(msg.get("cell", 0))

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
