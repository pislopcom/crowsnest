"""Plan usage of Claude Code and Codex, in a popup at the pointer."""
from concurrent.futures import ThreadPoolExecutor
import ctypes
import datetime as dt
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from zoneinfo import ZoneInfo

try:  # It must be loaded before GTK. Without it, the popup is an ordinary small window.
    ctypes.CDLL("libgtk4-layer-shell.so.0")
    layered = True
except OSError:
    layered = False
import gi
gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
if layered:
    try:
        gi.require_version("Gtk4LayerShell", "1.0")
        from gi.repository import Gtk4LayerShell as Layer
    except (ValueError, ImportError):
        layered = False
from gi.repository import Adw, Gdk, Gio, GLib, Gtk

binary = sys.argv[1]
vertical = Gtk.Orientation.VERTICAL
EMPTY = "No plan limits to show"
TOOLS = [("claude", "Claude Code", "Claude usage…", "https://claude.ai/settings/usage"),
         ("codex", "Codex", "Codex usage…", "https://chatgpt.com/codex/settings/usage")]
CODEX_REQUEST = "\n".join(map(json.dumps, [
    {"id": 1, "method": "initialize", "params": {"clientInfo": {"name": "crowsnest", "version": "1.0"}}},
    {"method": "initialized"}, {"id": 2, "method": "account/rateLimits/read"}])) + "\n"
MONTHS = "jan feb mar apr may jun jul aug sep oct nov dec".split()
CSS = """
/* Not quite transparent: GTK shows the layer, and so finds the pointer, only once something is drawn. */
window.usage { background: rgba(0, 0, 0, 0.01); }
.usage-card { background: var(--popover-bg-color); color: var(--popover-fg-color); border-radius: 12px;
  border: 1px solid alpha(currentColor, 0.15); box-shadow: 0 3px 12px rgba(0, 0, 0, 0.3); padding: 14px; }
.usage-card button { padding: 3px 8px; min-height: 22px; }
.usage-card progressbar trough, .usage-card progressbar progress { min-height: 8px; border-radius: 4px; }
.usage-card progressbar progress { background: alpha(var(--popover-fg-color), 0.55); }
.usage-card progressbar.high progress { background: var(--warning-bg-color); }
.usage-card progressbar.full progress { background: var(--error-bg-color); }
"""


def reset_time(text, now):
    m = re.search(r"resets\s+(?:([A-Za-z]{3})[a-z]* (\d{1,2})(?:,? (\d{4}))?,? )?(?:at )?"
                  r"(\d{1,2})(?::(\d{2}))?\s*([ap])m(?: \(([^)]+)\))?\s*$", text, re.I)
    if not m:
        return None
    month, day, year, hour, minute, half, zone = m.groups()
    try:
        today = dt.datetime.fromtimestamp(now, ZoneInfo(zone) if zone else None)
        date = today.replace(hour=int(hour) % 12 + (12 if half.lower() == "p" else 0),
                             minute=int(minute or 0), second=0, microsecond=0)
        if not month:
            if date.timestamp() < now - 300:
                date += dt.timedelta(days=1)
            return date.timestamp()
        month = MONTHS.index(month.lower()) + 1
        if year:
            return date.replace(year=int(year), month=month, day=int(day)).timestamp()
        # No year is given: take the first such date that has not passed.
        for year in (today.year - 1, today.year, today.year + 1):
            try:
                stamp = date.replace(year=year, month=month, day=int(day)).timestamp()
            except ValueError:  # 29 February
                continue
            if stamp >= now - 300:
                return stamp
    except (ValueError, OSError, KeyError):  # An unknown time zone is a KeyError
        pass
    return None


def parse_claude(text, now):
    limits = []
    for title, percent, rest in re.findall(r"^Current ([^:\n]+):\s*(\d+(?:\.\d+)?)% used\b(.*)$", text, re.M):
        week = re.fullmatch(r"week \((.+)\)", title)
        title = "5-hour limit" if title == "session" else "Weekly · " + week[1] if week else title
        limits.append(dict(title=title, used=min(1, float(percent) / 100), resets=reset_time(rest, now)))
    return limits


def parse_codex(reply):
    if "error" in reply:
        message = str((reply["error"] or {}).get("message", "")).lower()
        login = any(s in message for s in ("sign in", "logged in", "login", "unauthorized", "authentication"))
        return dict(error="Not signed in to Codex" if login else "Couldn’t read Codex usage")
    rates = (reply.get("result") or {}).get("rateLimits") or {}
    limits = []
    for key, usual in (("primary", 300), ("secondary", 10080)):
        window = rates.get(key)
        if not window:
            continue
        mins = window.get("windowDurationMins") or usual
        title = ("Weekly limit" if mins == 10080 else f"{mins // 1440}-day limit" if mins % 1440 == 0
                 else f"{mins // 60}-hour limit" if mins % 60 == 0 else f"{mins}-minute limit")
        limits.append(dict(title=title, used=max(0, min(1, window["usedPercent"] / 100)),
                           resets=window.get("resetsAt")))
    return dict(plan=rates.get("planType"), limits=limits, error=None if limits else EMPTY)


def find(tool):
    return shutil.which(tool) or shutil.which(tool, path=str(Path.home() / ".local/bin"))


def run(path, args, timeout, request=None, decode=None):
    """The whole output, or with a request the first line that decode accepts. None if it fails."""
    env = {k: v for k, v in os.environ.items() if k != "CLAUDECODE" and not k.startswith("CLAUDE_CODE_")}
    env["PATH"] = f"{Path.home()}/.local/bin:" + env.get("PATH", "/usr/local/bin:/usr/bin:/bin")
    try:
        process = subprocess.Popen([path, *args], text=True, errors="replace", env=env, cwd=tempfile.gettempdir(),
                                   stdin=subprocess.PIPE if request else subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        return None

    def stop():
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    timer = threading.Timer(timeout, stop)
    timer.start()
    try:
        if not request:
            return process.stdout.read()
        process.stdin.write(request)
        process.stdin.flush()
        return next((found for line in process.stdout if (found := decode(line)) is not None), None)
    except OSError:
        return None
    finally:
        timer.cancel()
        if request:
            stop()
        process.wait()


def parsed(text):
    try:
        value = json.loads(text or "")
        return value if isinstance(value, dict) else {}
    except ValueError:
        return {}


def version(path):
    found = re.search(r"\d+\.\d+\.\d+", run(path, ["--version"], 4) or "")
    return found and found[0]


def read_claude(path):
    status = parsed(run(path, ["auth", "status"], 5))
    usage = dict(plan=status.get("subscriptionType"), version=version(path), limits=[], error=None)
    if status.get("loggedIn") is False:
        return usage | dict(error="Not signed in to Claude Code")
    reply = parsed(run(path, ["-p", "/usage", "--output-format", "json", "--no-session-persistence",
                              "--safe-mode", "--strict-mcp-config"], 20))
    if not isinstance(reply.get("result"), str):
        return usage | dict(error="Claude Code didn’t answer")
    if reply.get("is_error"):
        return usage | dict(error="Couldn’t read Claude Code usage")
    usage["limits"] = parse_claude(reply["result"], time.time())
    return usage | dict(error=None if usage["limits"] else EMPTY)


def read_codex(path):
    def answer(line):
        reply = parsed(line)
        return parse_codex(reply) if reply.get("id") == 2 else None
    usage = run(path, ["app-server"], 15, CODEX_REQUEST, answer) or dict(error="Codex didn’t answer")
    return dict(plan=None, limits=[]) | usage | dict(version=version(path))


def merge(new, old):
    """Keep the last figures after an error, unless they may belong to another account."""
    if not new["error"] or not old:
        return new
    same = not new["error"].startswith("Not signed in") and new["plan"] in (None, old["plan"])
    return dict(plan=new["plan"] or (old["plan"] if same else None), version=new["version"] or old["version"],
                limits=old["limits"] if same else [], error=new["error"])


def left(stamp, now):
    seconds = stamp - now
    if seconds <= 0:
        return "now"
    if seconds >= 86400:
        return f"{int(seconds // 86400)}d"
    return f"{int(seconds // 3600)}h" if seconds >= 3600 else f"{math.ceil(seconds / 60)}m"


def screen_space():
    """Size of the focused output, and what bars take at its top and bottom."""
    try:
        def ask(what):
            rows = json.loads(subprocess.check_output(["swaymsg", "-r", "-t", what], timeout=1))
            return next(row["rect"] for row in rows if row["focused"])
        space, screen = ask("get_workspaces"), ask("get_outputs")
        top = space["y"] - screen["y"]
        return screen["width"], screen["height"], top, screen["height"] - top - space["height"]
    except (OSError, ValueError, KeyError, StopIteration, subprocess.SubprocessError):
        area = Gdk.Display.get_default().get_monitors()[0].get_geometry()
        return area.width, area.height, 0, 0


class Popup(Adw.ApplicationWindow):
    WIDTH = 310

    def __init__(self, app):
        super().__init__(application=app, title="Claude and Codex usage", resizable=False)
        self.tools = [(tool, path) for tool in TOOLS if (path := find(tool[0]))]
        self.cache = Path(GLib.get_user_runtime_dir()) / "pislop-crowsnest-usage.json"
        self.usage, self.updated, self.busy = {}, 0, False
        try:
            stored = json.loads(self.cache.read_text())
            self.usage, self.updated = stored["usage"], stored["updated"]
        except (OSError, ValueError, KeyError, TypeError):
            pass
        self.card = Gtk.Box(orientation=vertical, spacing=10, width_request=self.WIDTH, css_classes=["usage-card"])
        self.limits = Gtk.Box(orientation=vertical, spacing=12)
        self.card.append(self.limits)
        self.state = Gtk.Label(css_classes=["dim-label", "caption"])
        line = Gtk.Box()
        line.append(Gtk.Label(label="Refresh", xalign=0, hexpand=True))
        line.append(self.state)
        self.again = Gtk.Button(child=line, css_classes=["flat"])
        self.again.connect("clicked", lambda *_: self.refresh())
        links = Gtk.Box(homogeneous=True)
        for (_, _, label, url), _ in self.tools:
            button = Gtk.Button(child=Gtk.Label(label=label, xalign=0), css_classes=["flat"])
            button.connect("clicked", self.open_link, url)
            links.append(button)
        if self.tools:
            self.card.append(self.again)
            self.card.append(links)
        self.set_content(self.card)
        keys = Gtk.EventControllerKey()
        keys.connect("key-pressed", lambda _, key, *__: key == Gdk.KEY_Escape and (self.close() or True))
        self.add_controller(keys)
        if layered and Layer.is_supported():
            self.cover_screen()
        self.render()
        self.timer = GLib.timeout_add_seconds(15, lambda: self.render() or True)
        self.connect("close-request", lambda *_: GLib.source_remove(self.timer) and False)
        if time.time() - self.updated >= 60 or any(tool[0] not in self.usage for tool, _ in self.tools):
            self.refresh()

    def cover_screen(self):
        """A transparent layer over the screen tells where the pointer is and closes on a click beside the card."""
        self.add_css_class("usage")
        self.set_resizable(True)  # Otherwise GTK takes clicks only in the window's smallest size
        Layer.init_for_window(self)
        Layer.set_namespace(self, "pislop-crowsnest")
        Layer.set_layer(self, Layer.Layer.OVERLAY)
        Layer.set_exclusive_zone(self, -1)
        Layer.set_keyboard_mode(self, Layer.KeyboardMode.EXCLUSIVE)
        for edge in (Layer.Edge.TOP, Layer.Edge.BOTTOM, Layer.Edge.LEFT, Layer.Edge.RIGHT):
            Layer.set_anchor(self, edge, True)
        self.space = screen_space()
        self.placed = False
        self.card.set_opacity(0)
        self.card.set_halign(Gtk.Align.START)
        self.card.set_valign(Gtk.Align.START)
        pointer = Gtk.EventControllerMotion()
        pointer.connect("enter", lambda _, x, y: self.place(x, y))
        self.add_controller(pointer)
        click = Gtk.GestureClick(button=0)
        click.connect("pressed", self.clicked)
        self.add_controller(click)
        self.connect("map", self.find_pointer)

    def find_pointer(self, *_):
        # Sway announces a still pointer to a new layer only after it "moves". This also hides the bar's tooltip.
        def nudge():
            if self.placed:
                return False
            try:
                subprocess.Popen(["swaymsg", "-q", "seat - cursor move 0 0"])
            except OSError:
                return False
            return True
        GLib.timeout_add(50, nudge)
        GLib.timeout_add(500, lambda: self.place(0, 0))

    def place(self, x, y):
        if self.placed:
            return False
        self.placed = True
        width, height, top, bottom = self.space  # The layer may not have its own size yet
        self.card.set_margin_start(int(max(8, min(x - self.WIDTH / 2, width - self.WIDTH - 40))))
        if y > height / 2:
            self.card.set_valign(Gtk.Align.END)
            self.card.set_margin_bottom(bottom + 6)
        else:
            self.card.set_margin_top(top + 6)
        self.card.set_opacity(1)
        return False

    def clicked(self, _, __, x, y):
        ok, area = self.card.compute_bounds(self)
        if ok and not (area.get_x() <= x <= area.get_x() + area.get_width()
                       and area.get_y() <= y <= area.get_y() + area.get_height()):
            self.close()

    def refresh(self):
        if self.busy or not self.tools:
            return
        self.busy = True
        self.render()

        def worker():
            with ThreadPoolExecutor() as pool:
                jobs = {tool[0]: pool.submit(read_claude if tool[0] == "claude" else read_codex, path)
                        for tool, path in self.tools}
            fresh = {}
            for name, job in jobs.items():
                try:
                    fresh[name] = job.result()
                except Exception as exc:  # A changed format must not leave the popup on "Updating…"
                    print(f"{name}: {exc!r}", file=sys.stderr)
                    fresh[name] = dict(plan=None, version=None, limits=[], error="Couldn’t read the usage")
            GLib.idle_add(self.receive, fresh)
        threading.Thread(target=worker, daemon=True).start()

    def receive(self, fresh):
        self.busy = False
        self.usage = {name: merge(new, self.usage.get(name)) for name, new in fresh.items()}
        if any(not new["error"] for new in fresh.values()):
            self.updated = time.time()
            try:
                Gio.File.new_for_path(str(self.cache)).replace_contents(
                    json.dumps(dict(usage=self.usage, updated=self.updated)).encode(), None, False,
                    Gio.FileCreateFlags.PRIVATE, None)
            except GLib.Error as exc:
                print(exc, file=sys.stderr)
        self.render()

    def render(self):
        now = time.time()
        while child := self.limits.get_first_child():
            self.limits.remove(child)
        for (key, name, _, _), _ in self.tools:
            self.limits.append(self.section(name, self.usage.get(key), now))
            self.limits.append(Gtk.Separator())
        if not self.tools:
            self.limits.append(Gtk.Label(label="Claude Code and Codex aren’t installed.", css_classes=["dim-label"]))
        ago = int(now - self.updated)
        self.state.set_label("Updating…" if self.busy else "" if not self.updated else "Updated " + (
            "just now" if ago < 60 else f"{ago // 60}m ago" if ago < 3600 else f"{ago // 3600}h ago"))

    def section(self, name, usage, now):
        usage = usage or dict(plan=None, version=None, limits=[], error=None)
        box = Gtk.Box(orientation=vertical, spacing=9)
        top = Gtk.Box()
        names = Gtk.Box(orientation=vertical, hexpand=True)
        names.append(Gtk.Label(label=name, xalign=0, css_classes=["heading"]))
        if usage["version"]:
            names.append(Gtk.Label(label="Version " + usage["version"], xalign=0, css_classes=["dim-label", "caption"]))
        top.append(names)
        button = Gtk.Button(label="Open", valign=Gtk.Align.CENTER, tooltip_text="Open Agents in Crowsnest")
        button.connect("clicked", self.open_agents)
        top.append(button)
        box.append(top)
        plan = " · " + usage["plan"].upper() if usage["plan"] else ""
        box.append(Gtk.Label(label="PLAN USAGE LIMITS" + plan, xalign=0, css_classes=["dim-label", "caption-heading"]))
        if not usage["limits"] and not usage["error"]:
            box.append(Gtk.Label(label="Reading…", xalign=0, css_classes=["dim-label"]))
        for limit in usage["limits"]:
            box.append(self.row(limit, now, 0.55 if usage["error"] else 1))
        if usage["error"]:
            box.append(Gtk.Label(label=usage["error"], xalign=0, wrap=True, css_classes=["dim-label"]))
        return box

    def row(self, limit, now, opacity):
        used, resets = limit["used"], limit["resets"]
        box = Gtk.Box(orientation=vertical, spacing=6, opacity=opacity)
        line = Gtk.Box(spacing=8)
        line.append(Gtk.Label(label=limit["title"], xalign=0, hexpand=True))
        value = f"{round(used * 100)}%" + (f" · Resets {left(resets, now)}" if resets else "")
        line.append(Gtk.Label(label=value, css_classes=["dim-label", "numeric"]))
        box.append(line)
        color = ["full"] if used >= 0.95 else ["high"] if used >= 0.8 else []
        box.append(Gtk.ProgressBar(fraction=used, css_classes=color))
        if resets:
            box.set_tooltip_text(dt.datetime.fromtimestamp(resets).strftime("Resets %A %-d %B, %H:%M"))
        return box

    def open_link(self, _, url):
        try:
            Gio.AppInfo.launch_default_for_uri(url, None)
        except GLib.Error as exc:
            print(exc, file=sys.stderr)
        self.close()

    def open_agents(self, *_):
        subprocess.Popen([binary, "--window"], env=dict(os.environ, CROWSNEST_PAGE="agents"), start_new_session=True)
        self.close()


def activate(app):
    # Running the command again closes the popup.
    if window := app.get_active_window():
        window.close()
        return
    style = Gtk.CssProvider()
    style.load_from_string(CSS)
    Gtk.StyleContext.add_provider_for_display(Gdk.Display.get_default(), style,
                                              Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
    Popup(app).present()


app = Adw.Application(application_id="com.pislop.crowsnest.usage")
app.connect("activate", activate)
app.run([])
