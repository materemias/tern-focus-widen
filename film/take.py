#!/usr/bin/env python3
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Films docs/focus-widen.mp4 and .gif: this checkout's plugin in a real Tern window, on a private
session daemon with a scratch HOME, so your windows and sessions stay out of it. Four native omp
clients resume made-up transcripts inside offline Bubblewrap sandboxes; none is asked anything.

Each glide is shot frame by frame: Tern's animations are held (`freeze-anims`) and stepped
(`motion-at`), so the film shows the real glide at an even pace. Frames, captions, pointer moves
and clicks go to WORK/timeline.json for film/compose.py.

    headless-gui -- uv run film/take.py [WORK]      (default /tmp/focus-widen-film)
    uv run film/compose.py [WORK]

Needs Linux, Bubblewrap, Tern and omp.
"""

import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import textwrap
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SIZE = (1500, 820)
FONT = 14
MODEL = "claude-sonnet-5-5"
FRAME_MS = 33
GLIDE_MS = 560
WIDGETS = [{"id": "agents"}, {"id": "spacer"}, {"id": "focuswiden/width"}]

# One pane per session, left to right.
SESSIONS = [
    {"id": "6b1e0c52-3f7a-4d19-8e2b-91a4c7d0e311", "folder": "atlas", "title": "Fix flaky retry test",
     "turns": [("user", "The retry test fails about once in twenty runs on CI. Find out why."),
               ("assistant", "The test waits a fixed 50 ms for the second attempt, but the backoff adds up to 40 ms of jitter "
                "on top of its 30 ms base, so a slow runner misses the window.\n\n"
                "I replaced the sleep with the fake clock the other retry tests already use. The test now advances "
                "the clock past the longest possible backoff and asserts on the attempt count, so it no longer "
                "depends on the runner's speed. It passed 500 runs in a row locally.")]},
    {"id": "2d84f6a1-90c5-4e7b-b3d2-5a6e1f08c742", "folder": "beacon", "title": "Add rate limit headers",
     "turns": [("user", "Add RateLimit headers to the public API responses."),
               ("assistant", "Every response from the public router now carries `RateLimit-Limit`, `RateLimit-Remaining` "
                "and `RateLimit-Reset`, read from the same bucket the limiter checks, so they never disagree with "
                "a 429.\n\nA 429 also sends `Retry-After` in seconds. The internal routes are unchanged.")]},
    {"id": "9f3c2b7e-5a14-4c8d-a6f0-2e7b9d1c4a58", "folder": "cobalt", "title": "Profile slow search",
     "turns": [("user", "Search got slow after the last release. Profile it."),
               ("assistant", "Most of the time goes to building the highlight snippets: each result re-tokenises "
                "the whole document to find its matches.\n\nThe tokens are already in the index, so I read the "
                "match offsets from there instead. A search over the 40k-document fixture went from 820 ms to 95 ms.")]},
    {"id": "c47a1d9e-08b3-4f62-9e15-7d2a6b3f8c90", "folder": "delta", "title": "Draft release notes",
     "turns": [("user", "Draft the release notes for 2.4 from the merged pull requests."),
               ("assistant", "There are 23 merged pull requests since 2.3. I grouped them into features, fixes "
                "and docs, and left out the 9 internal ones.\n\nThe draft is in `CHANGELOG.md` under 2.4. "
                "Two entries need your call: the search speed-up and the new export format both change what "
                "users see.")]},
]


class Take:
    def __init__(self, work: Path):
        self.work = work
        self.home = work / "home"
        self.bin = work / "bin"
        self.sock = work / "win.sock"
        self.daemon_sock = work / "d.sock"
        self.config = work / "tern-config"
        self.shots = work / "target/shots/tern/live"
        self.procs: list[subprocess.Popen] = []
        self.frames: list[dict] = []
        self.events: list[dict] = []
        self.t = 0.0  # the film's clock, in ms
        self.pointer = (SIZE[0] * 0.55, SIZE[1] * 0.45)

    # Setup.

    def prepare(self):
        sentinel = self.work / ".take"
        if self.work.exists():
            if not sentinel.exists():
                sys.exit(f"{self.work} exists and wasn't made by film/take.py: pick a new folder")
            shutil.rmtree(self.work)
        self.shots.mkdir(parents=True)
        sentinel.write_text("")
        self.bin.mkdir()
        agents = self.work / "agents"
        agents.mkdir()
        shell = self.bin / "film-shell"
        shell.write_text(textwrap.dedent(f"""\
            #!/bin/sh
            export HOME={shlex.quote(str(self.home))} PATH={shlex.quote(str(agents))}:/usr/bin:/bin PS1='\\W $ '
            exec /bin/bash --norc --noprofile "$@"
            """))
        shell.chmod(0o755)
        self.env = {k: os.environ[k] for k in ("PATH", "LANG", "DISPLAY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR",
                                                "DBUS_SESSION_BUS_ADDRESS") if k in os.environ}
        if not self.env.get("WAYLAND_DISPLAY"):
            sys.exit("no Wayland display: run the take under headless-gui")
        self.env.update(HOME=str(self.home), SHELL=str(shell), TERN_DAEMON_SOCKET=str(self.daemon_sock),
                        TERN_CONFIG_DIR=str(self.config))
        self.prepare_omp()
        (self.config / "plugins").mkdir(parents=True)
        (self.config / "plugins/focuswiden.path").write_text(str(REPO))
        (self.config / "settings.json").write_text(json.dumps(
            {"theme": "Dark", "widgets": WIDGETS, "new_tabs": "Home", "font_size": FONT, "ui_font_size": 13,
             "cursor": {"blink": False}}, indent=1))
        (self.config / "omp").mkdir()
        (self.config / "omp/state.json").write_text(json.dumps(
            {"managed": False, "checked": 0, "no_build": False, "offered": True}, indent=1))
        # Your Stencil account's picture sits in the tab bar; banners and toasts would cover panes.
        (self.work / "film.css").write_text(
            "nav#tabbar button.tn-peers { display: none !important; }\n"
            "div#banners.tn-bn-stack, div#banners.tn-bn-stack > div.tn-bn { display: none !important; }\n"
            "div.toast { display: none !important; }\n"
            ".tn-glow { display: none !important; }\n")

    def prepare_omp(self):
        self.omp_home = self.home / ".omp/agent"
        self.omp_home.mkdir(parents=True)
        (self.omp_home / "config.yml").write_text(
            "setupVersion: 3\nstartup:\n  checkUpdate: false\n  quiet: true\nupdate:\n  auto: false\n")
        # A provider no request reaches: the clients only show their transcripts.
        (self.omp_home / "models.yml").write_text(
            "providers:\n  anthropic:\n    baseUrl: http://127.0.0.1:1\n    apiKey: film\n")
        for s in SESSIONS:
            self.write_transcript(s)
        (self.work / "panes").mkdir()
        (self.work / "passwd").write_text(f"demo:x:{os.getuid()}:{os.getgid()}:Demo:{self.home}:/bin/bash\n")
        (self.work / "group").write_text(f"demo:x:{os.getgid()}:\n")
        omp = shutil.which("omp")
        if not omp:
            sys.exit("omp isn't on PATH")
        home = str(self.home)
        env = {"HOME": home, "USER": "demo", "LOGNAME": "demo", "PATH": "/app:/usr/bin", "SHELL": "/bin/bash",
               "LANG": "C.UTF-8", "TERM": "xterm-256color", "COLORTERM": "truecolor"}
        cmd = ["bwrap", "--die-with-parent", "--unshare-net", "--unshare-pid", "--clearenv",
               "--ro-bind", "/usr", "/usr", "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib", "/lib64",
               "--symlink", "usr/bin", "/bin", "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp",
               "--bind", home, home, "--ro-bind", str(Path(omp).resolve()), "/app/omp",
               "--ro-bind", str(self.work / "passwd"), "/etc/passwd", "--ro-bind", str(self.work / "group"), "/etc/group"]
        for key, value in env.items():
            cmd.extend(["--setenv", key, value])
        ids = "|".join(s["id"] for s in SESSIONS)
        script = self.work / "agents/omp"
        script.write_text(textwrap.dedent(f"""\
            #!/bin/sh
            set -eu
            case "${{2-}}" in {ids}) id=$2 ;; *) exit 2 ;; esac
            echo "$TERN_PANE" > {shlex.quote(str(self.work))}/panes/"$id"
            exec {shlex.join(cmd)} --chdir "$PWD" --setenv TERN_PANE "$TERN_PANE" /app/omp --resume "$id"
            """))
        script.chmod(0o755)

    def write_transcript(self, s: dict):
        """An omp session file holding `turns`, as omp writes one, so `omp --resume` shows them."""
        cwd = self.home / "code" / s["folder"]
        cwd.mkdir(parents=True)
        start = datetime.now(timezone.utc) - timedelta(minutes=5, seconds=40 * len(s["turns"]))
        stamp = lambda d: d.strftime("%Y-%m-%dT%H:%M:%S.") + f"{d.microsecond // 1000:03d}Z"  # noqa: E731
        folder = self.omp_home / "sessions" / ("-" + str(cwd.relative_to(self.home)).replace("/", "-"))
        folder.mkdir(parents=True, exist_ok=True)
        lines = [
            {"type": "title", "v": 1, "title": s["title"], "source": "auto", "updatedAt": stamp(start), "pad": ""},
            {"type": "session", "version": 3, "id": s["id"], "timestamp": stamp(start), "cwd": str(cwd)},
            {"type": "model_change", "id": "m0", "parentId": None, "timestamp": stamp(start),
             "model": f"anthropic/{MODEL}", "resolvedModelIsFallback": False},
        ]
        parent = "m0"
        for i, (role, text) in enumerate(s["turns"]):
            at = start + timedelta(seconds=40 * (i + 1))
            message = {"role": role, "content": [{"type": "text", "text": text}], "timestamp": int(at.timestamp() * 1000)}
            if role == "user":
                message["attribution"] = "user"
            else:
                message.update(api="anthropic-messages", provider="anthropic", model=MODEL, stopReason="stop",
                               usage={"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "totalTokens": 0})
            lines.append({"type": "message", "id": f"t{i}", "parentId": parent, "timestamp": stamp(at), "message": message})
            parent = f"t{i}"
        compact = lambda line: json.dumps(line, separators=(",", ":"), ensure_ascii=False)  # noqa: E731
        # omp pads the title line to 256 bytes so it can rewrite it in place.
        lines[0]["pad"] = " " * (255 - len(compact(lines[0]).encode()))
        path = folder / f"{start.strftime('%Y-%m-%dT%H-%M-%S')}-{start.microsecond // 1000:03d}Z_{s['id']}.jsonl"
        path.write_text("".join(compact(line) + "\n" for line in lines))

    def start(self):
        out = open(self.work / "tern.log", "w")
        self.procs.append(subprocess.Popen(["tern", "daemon", "--socket", str(self.daemon_sock)],
                                           env=self.env, stdout=out, stderr=out))
        time.sleep(1.5)
        self.procs.append(subprocess.Popen(["tern", "--control", str(self.sock), str(self.home / "code")],
                                           cwd=self.work, env=self.env, stdout=out, stderr=out))
        deadline = time.monotonic() + 30
        while not (self.sock.exists() and (self.ctl("state").get("focused") or {}).get("prompt")):
            if time.monotonic() >= deadline:
                raise RuntimeError("the scratch shell did not reach its prompt")
            time.sleep(0.2)
        self.ctl("resize", str(SIZE[0]), str(SIZE[1]))
        self.ctl("css", "focus-widen-film", str(self.work / "film.css"))
        self.ctl("style", "solid")

    def tern(self, *args: str) -> str:
        p = subprocess.run(["tern", *args], env=self.env, capture_output=True, text=True, timeout=20)
        if p.returncode:
            raise RuntimeError(f"tern {' '.join(args)}: {p.stderr or p.stdout}")
        return p.stdout

    def ctl(self, *args: str) -> dict:
        p = subprocess.run(["tern", "ctl", "--control", str(self.sock), *args], env=self.env,
                           capture_output=True, text=True, timeout=30)
        line = next((ln for ln in p.stdout.splitlines() if ln.startswith("{")), None)
        reply = json.loads(line) if line else {"ok": False, "error": p.stdout + p.stderr}
        if not reply.get("ok"):
            raise RuntimeError(f"ctl {' '.join(args)}: {reply.get('error')}")
        return reply

    def blocks(self) -> list[dict]:
        tree = json.loads(self.tern("ls", "--json"))
        return [b for s in tree["sessions"] for t in s["tabs"] for b in t["blocks"]]

    def build_workspace(self):
        first = [b["id"] for b in self.blocks()]
        self.panes: list[int] = []
        for s in SESSIONS:
            launch = ["--cwd", str(self.home / "code" / s["folder"]), "--", str(self.work / "agents/omp"), "--resume", s["id"]]
            if not self.panes:
                made = json.loads(self.tern("new", "tab", "--json", *launch))
            else:
                made = json.loads(self.tern("split", str(self.panes[-1]), "right", "--json", *launch))
            self.panes.append(made["block"])
        for block in first:
            self.tern("close", str(block))
        self.tern("rename", str(self.panes[0]), "agents")
        deadline = time.monotonic() + 40
        for s, pane in zip(SESSIONS, self.panes):
            words = " ".join(s["turns"][0][1].split()[:3])
            while words not in " ".join(self.tern("capture", str(pane), "--surfaces").split()):
                if time.monotonic() >= deadline:
                    raise RuntimeError(f"transcript {s['id']} did not appear")
                time.sleep(0.25)

    # Filming: every frame is a shot held for `ms` of film time.

    def snap(self, ms: float = FRAME_MS):
        name = f"f{len(self.frames):05d}"
        self.ctl("shot", name)
        self.frames.append({"t": self.t, "file": str(self.shots / f"{name}.png")})
        self.t += ms

    def hold(self, ms: float):
        self.snap(ms)

    def event(self, kind: str, **fields):
        self.events.append({"t": self.t, "kind": kind, **fields})

    def caption(self, text: str):
        self.event("caption", text=text)

    def glide_to(self, x: float, y: float, ms=520):
        x0, y0 = self.pointer
        steps = max(1, round(ms / FRAME_MS))
        for i in range(1, steps + 1):
            k = i / steps
            e = 2 * k * k if k < 0.5 else 1 - (-2 * k + 2) ** 2 / 2
            at = (x0 + (x - x0) * e, y0 + (y - y0) * e)
            self.ctl("move", f"{at[0]:.1f}", f"{at[1]:.1f}")
            self.event("move", x=round(at[0], 1), y=round(at[1], 1))
            self.snap()
        self.pointer = (x, y)

    def click(self, settle_ms=GLIDE_MS):
        """Clicks at the pointer with the window's motion held, then steps the motion it starts."""
        self.ctl("freeze-anims")
        self.event("click")
        self.ctl("click", f"{self.pointer[0]:.1f}", f"{self.pointer[1]:.1f}")
        time.sleep(0.15)  # the plugin's widen runs on Tern's focus event
        at = 0
        while at <= settle_ms:
            self.ctl("motion-at", str(at))
            time.sleep(0.02)
            self.snap()
            at += FRAME_MS
        self.ctl("thaw")
        time.sleep(0.4)

    def elements(self) -> list[dict]:
        """The window's visible elements and boxes, from a shot's layout JSON."""
        self.ctl("shot", "layout")
        els = json.loads((self.shots / "layout.layout.json").read_text())["elements"]
        return [e for e in els if e["visible"] and e["rect"][2] > 0]

    def pane_center(self, n: int) -> tuple[float, float]:
        """The middle of the nth pane from the left, a little above its centre (the transcript)."""
        panes = sorted(e["rect"] for e in self.elements() if re.search(r"section\.tn-pane[^>]*$", e["path"]))
        r = panes[n]
        return r[0] + r[2] / 2, r[1] + r[3] * 0.45

    def widget_center(self) -> tuple[float, float]:
        """The plugin's widget: the widget bar's last carded widget, where WIDGETS puts it."""
        r = [e["rect"] for e in self.elements() if e["path"].endswith("div.wg-row>div.wg.carded")][-1]
        return r[0] + r[2] / 2, r[1] + r[3] / 2

    def card_button(self, row: int, plus: bool) -> tuple[float, float]:
        """A − or + button in the widget's card: row 0 is Min columns, row 1 Focus width."""
        buttons = sorted((e["rect"] for e in self.elements() if e["path"].endswith("button.wgc-btn.wgc-plugin-act")),
                         key=lambda r: (r[1], r[0]))
        r = buttons[row * 2 + plus]
        return r[0] + r[2] / 2, r[1] + r[3] / 2

    def film(self):
        self.tern("focus", str(self.panes[0]))
        time.sleep(2.5)
        self.ctl("move", f"{self.pointer[0]:.1f}", f"{self.pointer[1]:.1f}")
        self.event("move", x=self.pointer[0], y=self.pointer[1])

        self.caption("Four agents. The one you work in gets the room.")
        self.hold(2200)
        self.caption("Click another one. The room follows.")
        for n in (1, 2, 3):
            self.glide_to(*self.pane_center(n))
            self.click()
            self.hold(1100)

        self.caption("Set how wide from the widget bar.")
        self.glide_to(*self.widget_center())
        # Close in on the widget and its card, then step back so the glide shows.
        self.camera(0.55)
        self.event("click")
        self.ctl("click", f"{self.pointer[0]:.1f}", f"{self.pointer[1]:.1f}")
        time.sleep(0.5)
        self.hold(1300)
        self.glide_to(*self.card_button(1, True), ms=400)
        self.camera(0.85)
        self.caption("Focus width: 2× to 2.5×. The focused agent widens.")
        for _ in range(2):
            self.click()
            self.hold(450)
        self.hold(1800)

    def camera(self, zoom: float, ms=700):
        """Frames the window's bottom-right `zoom` part, where the widget and its card sit."""
        w, h = SIZE[0] * zoom, SIZE[1] * zoom
        self.event("camera", rect=[SIZE[0] - w, SIZE[1] - h, w, h], ms=ms)
        self.hold(ms + 100)

    def save(self):
        (self.work / "timeline.json").write_text(json.dumps(
            {"size": SIZE, "end": self.t, "frames": self.frames, "events": self.events}, indent=1))

    def stop(self):
        # A take that failed before the window opened has nothing to quit; terminate() still runs.
        if self.sock.exists():
            subprocess.run(["tern", "ctl", "--control", str(self.sock), "quit"], env=self.env,
                           capture_output=True, timeout=30, check=False)
        for p in reversed(self.procs):
            p.terminate()
        for p in self.procs:
            try:
                p.wait(5)
            except subprocess.TimeoutExpired:
                p.kill()


def main():
    take = Take(Path(sys.argv[1] if len(sys.argv) > 1 else "/tmp/focus-widen-film").resolve())
    take.prepare()
    try:
        take.start()
        take.build_workspace()
        take.film()
        take.save()
        print(f"{len(take.frames)} frames, {take.t / 1000:.1f} s -> {take.work / 'timeline.json'}")
    finally:
        take.stop()


if __name__ == "__main__":
    main()
