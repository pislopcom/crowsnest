"""Desktop front end. All page commands run off the GTK thread."""
import datetime
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import threading
import urllib.parse
import urllib.request

import gi
gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
gi.require_version("PangoCairo", "1.0")
from gi.repository import Adw, GLib, Gtk, Gio, Pango, PangoCairo

binary, pages = sys.argv[1], json.loads(sys.argv[2])
icons = ["view-grid", "network-wired", "utilities-system-monitor", "drive-harddisk",
         "battery", "preferences-system-time", "system-run", "folder",
         "package-x-generic", "network-server", "network-transmit-receive", "document-open-recent",
         "preferences-desktop"]
vertical = Gtk.Orientation.VERTICAL
engines = {"docker": "Docker", "podman": "Podman"}
# The pages that Crowsnest describes as figures, charts and rows.
described = ("overview", "network", "cpu", "storage", "battery", "awake", "data", "history")
# Each container engine has a stripe in its own colour.
css = """.engine { border-left: 4px solid; padding-left: 16px; }
.engine > button { padding: 4px 8px; margin-left: -8px; }
.figure { padding: 14px; }
.tile { padding: 14px; font-weight: normal; }
.board trough { min-width: 60px; }
.attention { border-left: 4px solid var(--warning-color); padding-left: 12px; }
.engine.docker { border-color: #2496ed; } .engine.podman { border-color: #a347ba; }"""


def inset(widget, n):
    widget.set_margin_start(n)
    widget.set_margin_end(n)
    widget.set_margin_top(n)
    widget.set_margin_bottom(n)
    return widget


class Chart(Gtk.Box):
    """Lines over time or stacked bars, with the values under the pointer above it."""
    colors = {False: ((0.145, 0.490, 0.878), (0.957, 0.447, 0.188)), True: ((0.200, 0.549, 0.929), (0.906, 0.400, 0.141))}
    left, bottom, above = 78, 22, 8

    def __init__(self):
        super().__init__(orientation=vertical, spacing=8, css_classes=["card"])
        box = inset(Gtk.Box(orientation=vertical, spacing=8), 14)
        box.set_hexpand(True)
        self.append(box)
        top = self.top = Gtk.Box(spacing=12)
        box.append(top)
        self.name = Gtk.Label(xalign=0, css_classes=["heading"])
        self.value = Gtk.Label(xalign=0, css_classes=["numeric"])
        self.detail = Gtk.Label(xalign=0, css_classes=["dim-label"], ellipsize=Pango.EllipsizeMode.END)
        self.under = Gtk.Label(xalign=1, hexpand=True, css_classes=["numeric"])
        for label in (self.name, self.value, self.detail, self.under):
            top.append(label)
        self.area = Gtk.DrawingArea(content_height=150, hexpand=True, accessible_role=Gtk.AccessibleRole.IMG)
        self.area.set_draw_func(self.draw)
        box.append(self.area)
        self.legend = Gtk.Box(spacing=16)
        box.append(self.legend)
        self.empty = Gtk.Label(wrap=True, xalign=0, css_classes=["dim-label"])
        box.append(self.empty)
        self.chart, self.at, self.names = None, None, None
        motion = Gtk.EventControllerMotion()
        motion.connect("motion", lambda _, x, y: self.point(x))
        motion.connect("leave", lambda *_: self.point(None))
        self.area.add_controller(motion)

    def repaint(self):
        self.area.queue_draw()
        for dot in self.dots:
            dot.queue_draw()

    def show(self, chart):
        self.chart = chart
        self.name.set_label(chart["title"])
        self.value.set_label(chart["value"])
        self.detail.set_label(chart["detail"])
        if chart["series"] != self.names:
            self.names, self.dots = chart["series"], []
            while child := self.legend.get_first_child():
                self.legend.remove(child)
            for i, name in enumerate(self.names):
                key = Gtk.Box(spacing=6)
                dot = Gtk.DrawingArea(content_width=10, content_height=10, valign=Gtk.Align.CENTER)
                dot.set_draw_func(self.draw_dot, i)
                self.dots.append(dot)
                key.append(dot)
                key.append(Gtk.Label(label=name, css_classes=["caption"]))
                self.legend.append(key)
        points = chart["points"]
        self.area.set_visible(bool(points))
        self.legend.set_visible(bool(points) and len(self.names) > 1)
        self.empty.set_visible(not points)
        self.empty.set_label(chart.get("empty", "Nothing recorded yet"))
        last = points[-1]["text"] if points else "nothing recorded"
        self.area.update_property([Gtk.AccessibleProperty.LABEL], [f"{chart['title']}, latest: {last}"])
        self.point(self.at)
        self.area.queue_draw()

    def place(self, x):
        return self.left + x * (self.area.get_width() - self.left - 6)

    def nearest(self):
        if self.at is None or not self.chart or not self.chart["points"]:
            return None
        found = min(self.chart["points"], key=lambda p: abs(self.place(p["x"]) - self.at))
        return found if abs(self.place(found["x"]) - self.at) < 40 else None

    def point(self, x):
        self.at = x
        found = self.nearest()
        self.under.set_label(f"{found['label']}:  {found['text']}" if found else "")
        self.area.queue_draw()

    def draw_dot(self, _, cr, width, height, i):
        cr.set_source_rgb(*self.colors[Adw.StyleManager.get_default().get_dark()][i])
        cr.arc(width / 2, height / 2, 4, 0, 6.2832)
        cr.fill()

    def draw(self, area, cr, width, height):
        chart = self.chart
        if not chart or not chart["points"]:
            return
        ink = area.get_color()
        colors = self.colors[Adw.StyleManager.get_default().get_dark()]
        base, low, high = height - self.bottom, chart["bottom"], chart["top"]
        level = lambda v: base - (v - low) / ((high - low) or 1) * (base - self.above)

        def write(text, x, y, align):
            layout = area.create_pango_layout(text)
            layout.set_font_description(Pango.FontDescription("Sans 8"))
            w, h = layout.get_pixel_size()
            cr.set_source_rgba(ink.red, ink.green, ink.blue, 0.65)
            cr.move_to(x - w * align, y - h / 2)
            PangoCairo.show_layout(cr, layout)
        cr.set_line_width(1)
        for value, text in chart["ticks"]:
            y = round(level(value)) + 0.5
            cr.set_source_rgba(ink.red, ink.green, ink.blue, 0.12)
            cr.move_to(self.left, y)
            cr.line_to(width, y)
            cr.stroke()
            write(text, self.left - 8, y, 1)
        write(chart["start"], self.left, height - 8, 0)
        write(chart["end"], width, height - 8, 1)
        under = self.nearest()
        if under:
            cr.set_source_rgba(ink.red, ink.green, ink.blue, 0.35)
            x = round(self.place(under["x"])) + 0.5
            cr.move_to(x, self.above)
            cr.line_to(x, base)
            cr.stroke()
        points = chart["points"]
        if chart["kind"] == "bars":
            thick = max(2, min(24, (width - self.left - 6) / len(points) - 2))
            for p in points:
                x, y = self.place(p["x"]) - thick / 2, base
                filled = [i for i, v in enumerate(p["values"]) if v > 0]
                for i in filled:
                    size = base - level(p["values"][i])
                    # Anything above nothing shows, with a gap between the two parts.
                    size = max(size - (2 if i != filled[0] else 0), 1)
                    y -= size + (2 if i != filled[0] else 0)
                    cr.set_source_rgb(*colors[i])
                    r = min(4, size, thick / 2) if i == filled[-1] else 0
                    cr.new_path()
                    cr.move_to(x, y + size)
                    cr.line_to(x, y + r)
                    if r:
                        cr.arc(x + r, y + r, r, 3.1416, 4.7124)
                        cr.arc(x + thick - r, y + r, r, 4.7124, 6.2832)
                    else:
                        cr.line_to(x + thick, y)
                    cr.line_to(x + thick, y + size)
                    cr.close_path()
                    cr.fill()
            return
        cr.set_line_width(2)
        cr.set_line_join(1)
        cr.set_line_cap(1)
        for i in reversed(range(len(chart["series"]))):
            cr.set_source_rgb(*colors[i])
            last = None
            for p in points:
                go = cr.line_to if last is not None and p["x"] - last <= chart["gap"] else cr.move_to
                go(self.place(p["x"]), level(p["values"][i]))
                last = p["x"]
            cr.stroke()
            end = under or points[-1]
            cr.arc(self.place(end["x"]), level(end["values"][i]), 4, 0, 6.2832)
            cr.fill()


def live_terminal(item):
    """Match only a live agent on a PTY owned by Rex or Ghostty, as (app, pid, terminal)."""
    pid = item.get("pid")
    if type(pid) is not int or pid <= 0:
        return None
    proc = Path("/proc") / str(pid)
    try:
        if (proc / "comm").read_text().strip() != item["detail"].lower():
            return None
        if not re.fullmatch(r"/dev/pts/\d+", os.readlink(proc / "fd/0")):
            return None
        env = dict(v.split(b"=", 1) for v in (proc / "environ").read_bytes().split(b"\0") if b"=" in v)
        for _ in range(32):
            pid = int((proc / "stat").read_text().rsplit(")", 1)[1].split()[1])
            if pid <= 1:
                return None
            proc = Path("/proc") / str(pid)
            app = (proc / "comm").read_text().strip()
            # One terminal can start the other and pass on its variables. The nearest one owns the agent.
            if app == "ghostty":
                surface = int(env[b"GHOSTTY_SURFACE_ID"], 0)
                return ("Ghostty", pid, surface) if 0 < surface < 2**64 else None
            if app == "rex":
                block = env[b"REX_BLOCK"].decode()
                return ("Rex", pid, block) if re.fullmatch(r"block:[0-9a-f-]+", block) else None
    except (OSError, ValueError, KeyError, IndexError):
        return None
    return None


def rex(*args):
    path = shutil.which("rex") or str(Path.home() / ".local/bin/rex")
    result = subprocess.run([path, "--autostart=false", *args], capture_output=True, text=True, timeout=5)
    if result.returncode:
        raise OSError(result.stderr.strip() or "Rex did not answer")
    return json.loads(result.stdout)


def rex_windows():
    windows = {}
    for client in rex("client", "ls", "--json").get("clients") or []:
        if client["info"].get("kind") == "app" and client["principal"].get("pid"):
            windows.update(sway_windows(client["principal"]["pid"]))
    return windows


def rex_link(block):
    """Focus the agent's pane in the Rex server and return the link to its tab."""
    found = rex("block", "inspect", "--json", block)
    session, tab = found["session_id"], found["block"].get("window_id")
    if not tab:
        raise OSError("This terminal is not in a Rex tab")
    rex("api", "call", "session.focus_block", json.dumps({"session_id": session, "block_id": block}))
    return "rex://session?" + urllib.parse.urlencode({"host": "local", "session": session, "tab": tab})


def sway_windows(pid):
    windows = {}
    def walk(node, workspace=""):
        if node["type"] == "workspace":
            workspace = node["name"]
        if node.get("pid") == pid and node.get("app_id"):
            windows[node["id"]] = (workspace, node.get("name") or "Ghostty",
                                   node["focused"], node["urgent"])
        for child in node["nodes"] + node["floating_nodes"]:
            walk(child, workspace)
    walk(json.loads(subprocess.check_output(["swaymsg", "-r", "-t", "get_tree"], timeout=2)))
    return windows


def target_window(before, after, name="", remembered=None):
    if len(after) == 1:
        return next(iter(after))
    changed = [key for key, row in after.items() if key in before and
               ((row[2] and not before[key][2]) or (row[3] and not before[key][3]))]
    if len(changed) == 1:
        return changed[0]
    if remembered in after:
        return remembered
    name = name.strip().casefold()
    if name and name != "session":
        matches = [key for key, row in after.items()
                   if re.search(r"(?<!\w)" + re.escape(name) + r"(?!\w)", row[1].casefold())]
        if len(matches) == 1:
            return matches[0]
    return None


def present_surface(pid, surface, platform):
    # Address the running application by unique bus name. Never activate a new instance.
    bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    def dbus(method, args=None):
        return bus.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus",
                             "org.freedesktop.DBus", method, args, None,
                             Gio.DBusCallFlags.NO_AUTO_START, 1000, None).unpack()[0]
    for name in dbus("ListNames"):
        if not name.startswith(":"):
            continue
        try:
            owner = dbus("GetConnectionUnixProcessID", GLib.Variant("(s)", (name,)))
        except GLib.Error:
            continue
        if owner != pid:
            continue
        try:
            bus.call_sync(name, "/com/mitchellh/ghostty", "org.gtk.Actions", "Activate",
                          GLib.Variant("(sava{sv})", ("present-surface", [GLib.Variant("t", surface)], platform)),
                          None, Gio.DBusCallFlags.NO_AUTO_START, 1500, None)
            return
        except GLib.Error:
            continue
    raise OSError("This Ghostty instance does not expose terminal switching")


class Window(Adw.ApplicationWindow):
    def __init__(self, app):
        super().__init__(application=app, title="Crowsnest", default_width=1040, default_height=710)
        self.pending = set()
        self.window_links = {}
        self.busy, self.usage, self.shape, self.container_rows = {}, {}, None, {}
        self.next_measure = 0
        self.spans, self.link, self.public = {}, "", ""
        self.figure_labels, self.charts, self.rows = [], [], []
        # The scan that runs, what the last one found, the folders opened in it, and whether to list files.
        self.scanning, self.scan, self.trail, self.by_file, self.scan_note = None, None, [], False, ""
        # The last contents of each page, and the pages still to be read before anybody opens them.
        self.known = {}
        self.ahead = ["cpu", "network", "storage", "ports", "containers", "agents", "awake", "data", "history", "battery", "projects"]
        self.page = None
        self.set_icon_name("com.pislop.crowsnest")
        style = Gtk.CssProvider()
        style.load_from_data(css, -1)
        Gtk.StyleContext.add_provider_for_display(self.get_display(), style, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        layout = Gtk.Box()
        self.toast = Adw.ToastOverlay(child=layout)
        self.set_content(self.toast)
        side = Adw.ToolbarView(css_classes=["sidebar"])
        heading = Adw.HeaderBar(show_end_title_buttons=False)
        heading.set_title_widget(Adw.WindowTitle(title="Crowsnest"))
        side.add_top_bar(heading)
        self.nav = Gtk.ListBox(css_classes=["navigation-sidebar"], width_request=225)
        for (_, title), icon in zip(pages, icons):
            row = Gtk.Box(spacing=12)
            row.append(Gtk.Image(icon_name=icon + "-symbolic"))
            row.append(Gtk.Label(label=title))
            self.nav.append(inset(row, 8))
        side.set_content(Gtk.ScrolledWindow(child=self.nav, hscrollbar_policy=Gtk.PolicyType.NEVER))
        layout.append(side)
        layout.append(Gtk.Separator(orientation=vertical))
        view = Adw.ToolbarView(hexpand=True)
        layout.append(view)
        header = Adw.HeaderBar(show_start_title_buttons=False)
        self.title = Adw.WindowTitle()
        header.set_title_widget(self.title)
        refresh = Gtk.Button(icon_name="view-refresh-symbolic", tooltip_text="Refresh")
        refresh.connect("clicked", lambda *_: self.fetch())
        header.pack_start(refresh)
        view.add_top_bar(header)
        body = inset(Gtk.Box(orientation=vertical, spacing=18), 24)
        view.set_content(body)
        self.board = Gtk.Box(orientation=vertical, spacing=16, css_classes=["board"])
        self.dashboard = Gtk.ScrolledWindow(child=self.board, vexpand=True, hscrollbar_policy=Gtk.PolicyType.NEVER)
        # In a narrow window, what is side by side goes below each other.
        self.frame = Adw.BreakpointBin(child=self.dashboard, vexpand=True, width_request=200, height_request=150)
        self.narrow, self.pairs = False, []
        point = Adw.Breakpoint.new(Adw.BreakpointCondition.parse("max-width: 620px"))
        point.connect("apply", lambda *_: self.set_narrow(True))
        point.connect("unapply", lambda *_: self.set_narrow(False))
        self.frame.add_breakpoint(point)
        body.append(self.frame)
        self.cards, self.board_shape, self.board_rows, self.board_charts = {}, None, [], []
        self.choices = Gtk.Box(orientation=vertical, spacing=18)
        self.bar_page = Gtk.ScrolledWindow(child=self.choices, vexpand=True, hscrollbar_policy=Gtk.PolicyType.NEVER)
        self.preview = Gtk.Label(wrap=True, css_classes=["title-3"])
        # Other fonts have other pictures at the same places as Font Awesome's icons.
        fonts = Pango.AttrList()
        fonts.insert(Pango.attr_family_new("Adwaita Sans, Cantarell, Font Awesome 7 Free, Font Awesome 6 Free, sans-serif"))
        self.preview.set_attributes(fonts)
        self.bar, self.bar_changed = None, False
        body.append(self.bar_page)
        self.search = Gtk.SearchEntry(placeholder_text="Filter rows")
        self.search.connect("search-changed", lambda *_: self.render())
        body.append(self.search)
        self.config = Path(GLib.get_user_config_dir()) / "pislop-crowsnest" / "projects.json"
        self.roots = [p for p in os.environ.get("CROWSNEST_PROJECTS", "").split(":") if p.startswith("/")]
        try:
            stored = json.loads(self.config.read_text())
            if isinstance(stored, list) and all(isinstance(p, str) and p.startswith("/") for p in stored):
                self.roots = stored
        except FileNotFoundError:
            pass
        except (ValueError, OSError) as exc:
            self.toast.add_toast(Adw.Toast(title=str(exc)))
        self.collapsed = set()
        try:
            self.collapsed = set(engines) & set(json.loads(self.config.with_name("containers.json").read_text())["collapsed"])
        except (OSError, ValueError, KeyError, TypeError):
            pass
        tools = Gtk.Box(spacing=8)
        self.tools = tools
        self.summary = Gtk.Label(xalign=0, hexpand=True, wrap=True, css_classes=["heading"])
        tools.append(self.summary)
        self.span_bar = Gtk.Box(css_classes=["linked"])
        tools.append(self.span_bar)
        self.only = Gtk.ToggleButton(label="Needs attention")
        self.only.connect("toggled", lambda *_: self.render())
        tools.append(self.only)
        self.running = Gtk.ToggleButton(label="Running only")
        self.running.connect("toggled", lambda *_: self.render())
        tools.append(self.running)
        self.add = Gtk.Button(label="Add folder…", css_classes=["suggested-action"])
        self.add.connect("clicked", self.pick)
        tools.append(self.add)
        body.append(tools)
        self.items = Gtk.Box(orientation=vertical, spacing=12)
        self.browser = Gtk.ScrolledWindow(child=self.items, vexpand=True,
                                         hscrollbar_policy=Gtk.PolicyType.NEVER)
        body.append(self.browser)
        self.nav.connect("row-selected", self.changed)
        self.select(next((i for i, (key, _) in enumerate(pages) if key == os.getenv("CROWSNEST_PAGE")), 0))
        GLib.idle_add(self.look_ahead)
        self.timer = GLib.timeout_add_seconds(5, self.tick)
        self.charts_follow = Adw.StyleManager.get_default().connect(
            "notify::dark", lambda *_: [chart.repaint() for chart in self.charts + self.board_charts])
        self.connect("close-request", self.close_timer)

    def close_timer(self, *_):
        self.cancel_scan()
        GLib.source_remove(self.timer)
        Adw.StyleManager.get_default().disconnect(self.charts_follow)
        return False

    def select(self, index):
        self.nav.select_row(self.nav.get_row_at_index(index))

    def changed(self, _, row):
        if row is None:
            return
        self.page, title = pages[row.get_index()]
        self.title.set_title(title)
        self.report, updated, roots = self.known.get(self.page, ("", "Loading…", None))
        if self.page == "projects" and roots != tuple(self.roots):
            self.report, updated = "", "Loading…"
        self.title.set_subtitle(updated)
        self.search.set_text("")
        self.frame.set_visible(self.page == "overview")
        self.bar_page.set_visible(self.page == "bar")
        self.search.set_visible(self.page not in ("overview", "history", "bar"))
        browse = self.page not in ("overview", "bar")
        self.shape = None
        self.running.set_visible(self.page == "containers")
        self.span_bar.set_visible(False)
        self.tools.set_visible(browse)
        self.browser.set_visible(browse)
        self.browser.get_vadjustment().set_value(0)
        self.only.set_visible(self.page == "projects")
        self.add.set_visible(self.page == "projects")
        if self.page == "bar":
            self.load_bar()
        self.render()
        self.next_scan = GLib.get_monotonic_time() + 30000000
        self.next_measure = 0
        self.fetch()

    def tick(self):
        if self.page not in ("projects", "storage"):
            self.fetch()
        if self.page in ("projects", "storage", "overview") and GLib.get_monotonic_time() >= self.next_scan:
            self.next_scan = GLib.get_monotonic_time() + 30000000
            self.fetch("projects" if self.page == "overview" else None)
        return True

    def look_ahead(self):
        """Read the next page that hasn't been opened yet, one at a time."""
        while self.ahead:
            key = self.ahead.pop(0)
            if key not in self.known and key not in self.pending:
                self.fetch(key)
                break
        return False

    def fetch(self, key=None):
        key = key or self.page
        if key in self.pending:
            return
        self.pending.add(key)
        roots = tuple(self.roots)
        chosen = (self.spans.get(key, ""), self.link if key == "data" else "")
        def worker():
            try:
                args = (["--page-json", key, *chosen] if key in described else
                        [f"--{key}-json" if key in ("agents", "projects", "containers", "ports") else "--bar-preview"
                         if key == "bar" else key])
                result = subprocess.run([binary, *args], capture_output=True, text=True,
                                        env=dict(os.environ, CROWSNEST_PROJECTS=":".join(roots),
                                                 # The first time, a rough figure now is better than a good one later.
                                                 CROWSNEST_QUICK="" if key in self.known else "1"),
                                        errors="replace", timeout=20)
                message = (result.stderr if result.returncode else result.stdout).strip()
                ok = result.returncode == 0
            except (OSError, subprocess.TimeoutExpired) as error:
                message, ok = str(error), False
            GLib.idle_add(self.receive, key, message, ok, roots, chosen)
        threading.Thread(target=worker, daemon=True).start()

    def receive(self, key, message, ok, roots, chosen=("", "")):
        self.pending.discard(key)
        updated = datetime.datetime.now().strftime("Updated %X")
        if ok:
            self.known[key] = (message, updated, roots)
        else:
            self.known.pop(key, None)
        self.look_ahead()
        if key != self.page:
            # The dashboard also tells about the projects.
            if key == "projects" and self.page == "overview":
                self.render()
            return
        if key == "projects" and roots != tuple(self.roots) or key in described and chosen != (
                self.spans.get(key, ""), self.link if key == "data" else ""):
            self.fetch()
            return
        self.title.set_subtitle(updated if ok else "Unavailable")
        if key == "bar":
            (self.preview.set_markup if ok else self.preview.set_label)(message)
            if self.bar_changed:
                self.bar_changed = False
                self.fetch()
            return
        if key == "containers" and ok:
            self.measure()
        if message == self.report:
            return
        self.report = message
        self.render()

    def render(self):
        query = self.search.get_text().casefold()
        if self.page in ("agents", "projects"):
            self.browse(query)
            return
        if self.page == "containers":
            self.show_containers(query)
            return
        if self.page == "ports":
            self.show_ports(query)
            return
        if self.page == "overview":
            self.show_board()
        elif self.page in described:
            self.show_described(query)

    def pick(self, *_):
        dialog = Gtk.FileDialog(title="Choose a trusted Git project or parent folder")
        dialog.select_folder(self, None, self.picked)

    def picked(self, dialog, result):
        try:
            path = dialog.select_folder_finish(result).get_path()
        except GLib.Error:
            return
        if not path or ":" in path:
            self.toast.add_toast(Adw.Toast(title="Choose a local folder without a colon"))
        elif path not in self.roots:
            self.save_roots(self.roots + [path])

    def save(self, path, value):
        try:
            path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            Gio.File.new_for_path(str(path)).replace_contents(
                json.dumps(value).encode(), None, False, Gio.FileCreateFlags.PRIVATE, None)
            return True
        except (GLib.Error, OSError) as exc:
            self.toast.add_toast(Adw.Toast(title=str(exc)))
            return False

    def load_bar(self):
        try:
            self.bar = json.loads(subprocess.check_output([binary, "--bar-json"], timeout=5))
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            self.bar = None
            self.toast.add_toast(Adw.Toast(title=str(exc)))
        self.show_bar()

    def show_bar(self):
        while child := self.choices.get_first_child():
            self.choices.remove(child)
        if not self.bar:
            return
        group = Adw.PreferencesGroup(title="Now in the bar")
        group.add(inset(self.preview, 12))
        self.choices.append(group)
        group = Adw.PreferencesGroup(title="Figures", description="From left to right. With nothing on, the bar shows “Crowsnest”.")
        self.choices.append(group)
        rows = self.bar["items"]
        names = {"memory": "cpu"}
        symbols = dict(zip((key for key, _ in pages), icons))
        for i, item in enumerate(rows):
            row = Adw.ActionRow(title=item["title"], subtitle=item["about"])
            row.add_prefix(Gtk.Image(icon_name=symbols[names.get(item["key"], item["key"])] + "-symbolic"))
            for step, icon, tip in ((-1, "go-up", "Move up"), (1, "go-down", "Move down")):
                button = Gtk.Button(icon_name=icon + "-symbolic", tooltip_text=tip, valign=Gtk.Align.CENTER,
                                    css_classes=["flat"], sensitive=0 <= i + step < len(rows))
                button.connect("clicked", lambda _, at=i, by=step: self.move_item(at, by))
                row.add_suffix(button)
            switch = Gtk.Switch(active=item["on"], valign=Gtk.Align.CENTER)
            switch.connect("notify::active", lambda s, _, chosen=item: self.change_bar(chosen, "on", s.get_active()))
            row.add_suffix(switch)
            row.set_activatable_widget(switch)
            group.add(row)
        group = Adw.PreferencesGroup(title="Style")
        self.choices.append(group)
        for key, title, about, options in [
                ("labels", "Labels", "Icons need Font Awesome in Waybar’s font list",
                 [("words", "Words"), ("icons", "Icons"), ("none", "None")]),
                ("speed", "Network speed", "", [("full", "11.5 KiB/s"), ("compact", "11.5K"), ("small", "12K, always as wide")])]:
            row = Adw.ComboRow(title=title, subtitle=about, model=Gtk.StringList.new([o[1] for o in options]))
            values = [o[0] for o in options]
            row.set_selected(values.index(self.bar[key]))
            row.connect("notify::selected", lambda r, _, k=key, v=values: self.change_bar(self.bar, k, v[r.get_selected()]))
            group.add(row)
        group = Adw.PreferencesGroup(title="Space and place")
        self.choices.append(group)
        for key, title, about in [("gap", "Gap between figures", "In pixels"),
                                  ("beside", "Extra space beside the figures", "In pixels, on the left and the right")]:
            row = Adw.SpinRow.new_with_range(0, self.bar["most"], 2)
            row.set_title(title)
            row.set_subtitle(about)
            row.set_value(self.bar[key])
            row.connect("notify::value", lambda r, _, k=key: self.change_bar(self.bar, k, int(r.get_value())))
            group.add(row)
        sides = ["left", "center", "right"]
        side = self.bar["side"]
        about = f"Changes {self.bar['file']} and reloads Waybar" if side else "Crowsnest isn’t in a list of modules in Waybar’s settings"
        row = Adw.ComboRow(title="Side of the bar", subtitle=about, use_markup=False, sensitive=bool(side),
                           model=Gtk.StringList.new(["Left", "Center", "Right"]))
        row.set_selected(sides.index(side) if side else Gtk.INVALID_LIST_POSITION)
        row.connect("notify::selected", lambda r, _: self.change_side(sides[r.get_selected()]))
        group.add(row)

    def move_item(self, at, by):
        rows = self.bar["items"]
        rows[at], rows[at + by] = rows[at + by], rows[at]
        self.save_bar()
        # Not while the button that is being removed still handles its click. Keep the place in the list.
        place = self.bar_page.get_vadjustment().get_value()
        def redraw():
            self.show_bar()
            GLib.idle_add(self.bar_page.get_vadjustment().set_value, place)
        GLib.idle_add(redraw)

    def change_bar(self, target, key, value):
        target[key] = value
        self.save_bar()

    def change_side(self, side):
        old, back = self.bar["side"], self.bar["back"] or {}
        if side == old:
            return

        def done(ok, text):
            if ok:
                # Going back later puts it between the same neighbours.
                self.bar["back"] = {**back, old: int(text)}
                self.bar["side"] = side
                self.save_bar()
            else:
                self.toast.add_toast(Adw.Toast(title=text, use_markup=False))
                self.load_bar()
        self.command(["--bar-side", side, *([str(back[side])] if side in back else [])], done)

    def save_bar(self):
        if self.save(self.config.with_name("bar.json"), dict(
                items=[("+" if i["on"] else "-") + i["key"] for i in self.bar["items"]],
                labels=self.bar["labels"], speed=self.bar["speed"], gap=self.bar["gap"],
                beside=self.bar["beside"], back=self.bar["back"])):
            self.bar_changed = "bar" in self.pending
            self.fetch()

    def save_roots(self, roots):
        if not self.save(self.config, roots):
            return
        self.roots = roots
        if self.page == "projects":
            self.report = ""
            self.render()
            self.fetch()

    def browse(self, query):
        projects = self.page == "projects"
        while child := self.items.get_first_child():
            self.items.remove(child)
        try:
            rows = json.loads(self.report or "[]")
        except ValueError:
            self.summary.set_label("Unavailable")
            self.items.append(Gtk.Label(label=self.report, wrap=True))
            rows = []
        else:
            if projects:
                count = sum(r["status"] != "clean" for r in rows)
                self.summary.set_label(f"{len(rows)} project{'s' if len(rows) != 1 else ''} · {count} flagged")
            else:
                count = sum(r["status"] == "Working" for r in rows)
                self.summary.set_label(f"{len(rows)} session{'s' if len(rows) != 1 else ''} · {count} working")
        if projects and self.roots:
            group = Adw.PreferencesGroup(title="Watched folders")
            self.items.append(group)
            for root in self.roots:
                row = Adw.ActionRow(title=root, use_markup=False, title_lines=1)
                remove = Gtk.Button(icon_name="list-remove-symbolic", tooltip_text="Stop watching",
                                    valign=Gtk.Align.CENTER, css_classes=["flat"])
                remove.connect("clicked", lambda _, p=root: self.save_roots([x for x in self.roots if x != p]))
                row.add_suffix(remove)
                group.add(row)
        group = Adw.PreferencesGroup(title="Repositories" if projects else "Recent sessions")
        self.items.append(group)
        shown = 0
        for item in rows:
            folder, status = item["folder"], item["status"]
            if projects and self.only.get_active() and status == "clean":
                continue
            if query not in " ".join(map(str, item.values())).casefold():
                continue
            shown += 1
            name = item.get("name") or Path(folder).name or folder
            detail = item["detail"]
            if not projects:
                stamp = datetime.datetime.fromtimestamp(item["time"]).strftime("%a %H:%M")
                detail += " · " + stamp
            row = Adw.ActionRow(title=name, subtitle=detail + "  ·  " + folder,
                                use_markup=False, title_lines=1, subtitle_lines=2)
            color = {"Working":"accent", "Completed":"success", "clean":"success",
                     "Unavailable":"error"}.get(status, "warning" if projects else "dim-label")
            row.add_suffix(Gtk.Label(label=status, wrap=True, max_width_chars=24,
                                     css_classes=["heading", color]))
            if not projects:
                target = live_terminal(item)
                button = Gtk.Button(label=f"Show in {target[0]}" if target else "Show terminal", valign=Gtk.Align.CENTER,
                                    sensitive=bool(target))
                button.set_tooltip_text("Focus the running terminal" if target
                                        else "No live Rex or Ghostty terminal linked to this session")
                unique = sum(other.get("name") == name and bool(other.get("pid")) for other in rows) == 1
                button.connect("clicked", lambda _, agent=item, link=target, hint=name if unique else "":
                               self.open_agent(agent, link, hint))
                row.add_suffix(button)
            if folder.startswith("/"):
                row.set_activatable(True)
                row.set_tooltip_text("Open " + folder)
                row.add_suffix(Gtk.Image(icon_name="folder-open-symbolic"))
                row.connect("activated", lambda _, path=folder: self.open_folder(path))
            group.add(row)
        if not shown:
            hint = "No matching rows" if rows else "No recent sessions"
            if projects and not rows:
                hint = "No Git repositories found" if self.roots else "Add a trusted repository or a folder of projects"
            group.add(Adw.ActionRow(title=hint))
        if not projects:
            self.items.append(Gtk.Label(label="Claude reports its status. Codex activity is estimated from recent turns.",
                                       wrap=True, xalign=0, css_classes=["dim-label"]))

    def command(self, args, done, timeout=20):
        """Run Crowsnest off the GTK thread, then call done(ok, text) on it."""
        def worker():
            try:
                result = subprocess.run([binary, *args], capture_output=True, text=True, errors="replace", timeout=timeout)
                ok, text = result.returncode == 0, result.stdout if result.returncode == 0 else result.stderr or result.stdout
            except (OSError, subprocess.TimeoutExpired) as error:
                ok, text = False, str(error)

            def finish():
                done(ok, text.strip())
                return False
            GLib.idle_add(finish)
        threading.Thread(target=worker, daemon=True).start()

    def measure(self):
        now = GLib.get_monotonic_time()
        if "usage" in self.pending or now < self.next_measure:
            return
        self.pending.add("usage")
        self.next_measure = now + 10000000

        def done(ok, text):
            self.pending.discard("usage")
            self.usage = json.loads(text) if ok else {}
            if self.page == "containers":
                self.render()
        self.command(["--containers-usage"], done)

    def show_containers(self, query):
        try:
            found = json.loads(self.report or '{"rows": [], "problems": []}')
        except ValueError:
            found = dict(rows=[], problems=[dict(engine="", text=self.report)])
        rows, problems = found["rows"], found["problems"]
        members = [(r["engine"], r["group"]) for r in rows]
        counts = {e: (sum(r["engine"] == e and r["state"] == "running" for r in rows),
                      sum(r["engine"] == e for r in rows)) for e in engines}
        only = self.running.get_active()
        shown = [r for r in rows if (r["state"] == "running" or not only) and query in " ".join(
            [r["name"], r["image"], r["group"], r["status"], r["engine"], *(str(p["port"]) for p in r["ports"])]).casefold()]
        # Times and usage change all the time. Rows are only built again when something else does,
        # such as the exit code or health in the status.
        shape = [problems, bool(self.report), dict(self.busy), members, counts, bool(query), [
            {**r, "status": re.findall(r"\(.*?\)", r["status"])} for r in shown]]
        if shape != self.shape:
            self.shape = shape
            place = self.browser.get_vadjustment().get_value()
            self.build_containers(shown, problems, members, counts, bool(query))
            GLib.idle_add(self.browser.get_vadjustment().set_value, place)
        if self.report:
            count = sum(r["state"] == "running" for r in rows)
            self.summary.set_label(f"{count} of {len(rows)} running" if rows or not problems else "Unavailable")
        else:
            self.summary.set_label("Loading…")
        for item in shown:
            parts = [item["image"], item["status"]]
            if item["state"] == "running" and item["id"] in self.usage:
                parts.append(self.usage[item["id"]])
            self.container_rows[item["id"]].set_subtitle("  ·  ".join(parts))

    def build_containers(self, shown, problems, members, counts, searching):
        while child := self.items.get_first_child():
            self.items.remove(child)
        self.container_rows = {}
        failed = {p["engine"]: p["text"] for p in problems}
        # With only one engine there is nothing to tell apart.
        split = sum(bool(counts[e][1]) or title in failed for e, title in engines.items()) > 1
        for engine, title in engines.items():
            rows = [r for r in shown if r["engine"] == engine]
            problem = failed.pop(title, None)
            if not rows and not problem:
                continue
            section = self.items
            if split:
                section = Gtk.Box(orientation=vertical, spacing=12, margin_bottom=18, css_classes=["engine", engine])
                top = Gtk.Box(spacing=12)
                arrow = Gtk.Image()
                top.append(arrow)
                top.append(Gtk.Label(label=title, xalign=0, hexpand=True, css_classes=["title-2"]))
                top.append(Gtk.Label(label="Unavailable" if problem else "{} of {} running".format(*counts[engine]),
                                     css_classes=["error" if problem else "dim-label"]))
                heading = Gtk.Button(child=top, css_classes=["flat"])
                section.append(heading)
                self.items.append(section)
                content = Gtk.Box(orientation=vertical, spacing=12)
                section.append(content)
                section = content
                # A search shows what it finds, also in a collapsed section.
                self.expand(heading, arrow, content, searching or engine not in self.collapsed)
                heading.connect("clicked", self.toggle_engine, arrow, content, engine, searching)
            self.build_groups(section, rows, members)
            if problem:
                group = Adw.PreferencesGroup()
                group.add(Adw.ActionRow(title=problem, use_markup=False))
                section.append(group)
        hint = next(iter(failed.values()), "")
        if not hint and self.report and not shown and (members or not problems):
            hint = "No matching containers" if members else "No containers yet"
        if hint:
            group = Adw.PreferencesGroup()
            group.add(Adw.ActionRow(title=hint, use_markup=False))
            self.items.append(group)

    def expand(self, heading, arrow, content, on):
        content.set_visible(on)
        arrow.set_from_icon_name("pan-down-symbolic" if on else "pan-end-symbolic")
        heading.set_tooltip_text("Collapse" if on else "Expand")
        heading.update_state([Gtk.AccessibleState.EXPANDED], [int(on)])

    def toggle_engine(self, heading, arrow, content, engine, searching):
        on = not content.get_visible()
        self.expand(heading, arrow, content, on)
        if not searching:
            self.collapsed = self.collapsed - {engine} if on else self.collapsed | {engine}
            self.save(self.config.with_name("containers.json"), dict(collapsed=sorted(self.collapsed)))

    def build_groups(self, section, rows, members):
        groups = {}
        for item in rows:
            # A project with one container needs no heading of its own.
            own = item["group"] and members.count((item["engine"], item["group"])) > 1
            groups.setdefault(item["group"] if own else "", []).append(item)
        # Groups with something running come first, and containers without a group last.
        for name in sorted(groups, key=lambda g: (not g, all(r["state"] != "running" for r in groups[g]), g)):
            title = name or ("Other containers" if len(groups) > 1 else "")
            group = Adw.PreferencesGroup(title=GLib.markup_escape_text(title))
            section.append(group)
            for item in groups[name]:
                group.add(self.container_row(item))

    def container_row(self, item):
        state, key, center = item["state"], item["id"], Gtk.Align.CENTER
        row = Adw.ActionRow(title=item["name"], use_markup=False, title_lines=1, subtitle_lines=2)
        self.container_rows[key] = row
        for port in item["ports"][:4]:
            button = Gtk.Button(label=str(port["port"]), valign=center, css_classes=["flat"])
            button.set_tooltip_text("Open " + port["url"] + ("\nOther devices may reach this port" if port["exposed"] else ""))
            button.connect("clicked", lambda _, url=port["url"]: self.open_uri(url))
            row.add_suffix(button)
        if more := item["ports"][4:]:
            row.add_suffix(Gtk.Label(label=f"+{len(more)}", css_classes=["dim-label"],
                                     tooltip_text=", ".join(str(p["port"]) for p in more)))
        # 130, 137 and 143 are the ordinary codes of a container that was stopped.
        failed = re.match(r"Exited \((?!0\)|130\)|137\)|143\))", item["status"])
        color = ("error" if failed or state == "dead" or "(unhealthy)" in item["status"]
                 else {"running": "success", "paused": "warning", "restarting": "warning"}.get(state, "dim-label"))
        busy = self.busy.get(key)
        row.add_suffix(Gtk.Label(label=busy or ("Failed" if failed else state.capitalize()),
                                 css_classes=["heading", "accent" if busy else color]))
        logs = Gtk.Button(label="Logs", valign=center)
        logs.connect("clicked", lambda *_: self.show_logs(item))
        row.add_suffix(logs)
        restart = Gtk.Button(label="Restart", valign=center,
                             sensitive=state == "running" and not busy)
        restart.connect("clicked", lambda *_: self.control(item, "restart", "Restarting…"))
        row.add_suffix(restart)
        verb, label, doing = {"running": ("stop", "Stop", "Stopping…"), "restarting": ("stop", "Stop", "Stopping…"),
                              "paused": ("unpause", "Resume", "Resuming…")}.get(state, ("start", "Start", "Starting…"))
        button = Gtk.Button(label=label, valign=center, width_request=84,
                            sensitive=not busy and state not in ("dead", "removing"))
        button.connect("clicked", lambda *_: self.control(item, verb, doing))
        row.add_suffix(button)
        return row

    def control(self, item, verb, doing):
        if verb == "stop" and item.get("temporary"):
            dialog = Adw.MessageDialog(transient_for=self, heading=f"Stop and delete {item['name']}?",
                                       body=f"It was started with --rm, so {item['engine'].capitalize()} deletes it and what it stored inside when it stops.")
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("stop", "Stop and Delete")
            dialog.set_response_appearance("stop", Adw.ResponseAppearance.DESTRUCTIVE)
            dialog.connect("response", lambda _, answer: answer == "stop" and self.run_control(item, verb, doing))
            dialog.present()
            return
        self.run_control(item, verb, doing)

    def run_control(self, item, verb, doing):
        key = item["id"]
        if key in self.busy:
            return
        self.busy[key] = doing

        def done(ok, text):
            self.busy.pop(key, None)
            if not ok:
                self.toast.add_toast(Adw.Toast(title=text or f"Could not {verb} {item['name']}", use_markup=False))
            self.next_measure = 0
            if self.page == "containers":
                self.render()
                self.fetch()
        # A container gets some time to finish before it is stopped.
        self.command(["--container-" + verb, item["engine"], key], done, 120)
        # Not while the button that is being removed still handles its click.
        GLib.idle_add(lambda: self.page == "containers" and self.render() and False)

    def show_logs(self, item):
        window = Adw.Window(transient_for=self, title=f"Logs: {item['name']}", default_width=860, default_height=560)
        view = Adw.ToolbarView()
        view.add_top_bar(Adw.HeaderBar())
        text = Gtk.TextView(editable=False, cursor_visible=False, monospace=True, wrap_mode=Gtk.WrapMode.WORD_CHAR, left_margin=16,
                            right_margin=16, top_margin=12, bottom_margin=12)
        scroll = Gtk.ScrolledWindow(child=text, vexpand=True)
        view.set_content(scroll)
        window.set_content(view)
        keys = Gtk.ShortcutController()
        keys.add_shortcut(Gtk.Shortcut.new(Gtk.ShortcutTrigger.parse_string("Escape"),
                                           Gtk.ShortcutAction.parse_string("action(window.close)")))
        window.add_controller(keys)
        state = {"open": True, "reading": False, "last": None}

        def done(_, found):
            state["reading"] = False
            if not state["open"] or found == state["last"]:
                return
            state["last"] = found
            # Without colour codes, and a few very long lines must not slow the window down.
            found = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]|[\x00-\x08\x0b-\x1f]", "", found)[-200000:]
            adj = scroll.get_vadjustment()
            place, end = adj.get_value(), adj.get_value() + adj.get_page_size() >= adj.get_upper() - 24
            text.get_buffer().set_text(found or "Nothing logged yet")

            def move():
                if end:
                    buffer = text.get_buffer()
                    text.scroll_to_mark(buffer.create_mark(None, buffer.get_end_iter(), False), 0, True, 0, 1)
                else:
                    adj.set_value(place)
                return False
            GLib.idle_add(move)

        def read():
            if state["open"] and not state["reading"]:
                state["reading"] = True
                self.command(["--container-logs", item["engine"], item["id"]], done)
            return state["open"]

        def closed(*_):
            state["open"] = False
            return False
        window.connect("close-request", closed)
        read()
        GLib.timeout_add_seconds(3, read)
        window.present()
        return window

    def set_narrow(self, narrow):
        self.narrow = narrow
        for pair in self.pairs:
            pair.set_orientation(vertical if narrow else Gtk.Orientation.HORIZONTAL)

    def project_card(self):
        """Made here, as looking at every project takes longer than the rest and happens less often."""
        report, _, roots = self.known.get("projects", ("", "", None))
        if not self.roots:
            return dict(page="projects", value="None", detail="Add a folder to watch")
        if not report or roots != tuple(self.roots):
            return dict(page="projects", value="…", detail="Looking")
        rows = json.loads(report)
        loose = [Path(r["folder"]).name for r in rows if r["status"] != "clean"]
        more = f" and {len(loose) - 2} more" if len(loose) > 2 else ""
        return dict(page="projects", value=f"{len(loose)} to tidy" if loose else "All tidy",
                    detail=", ".join(loose[:2]) + more if loose else f"{len(rows)} project{'s' if len(rows) != 1 else ''}")

    def show_board(self):
        if not self.report:
            return
        try:
            page = json.loads(self.report)
        except ValueError:
            page = dict(warnings=[dict(title="The overview is unavailable", about=self.report, value="")], charts=[], cards=[], sections=[])
        else:
            page["cards"].insert(-2, self.project_card())
        warnings, charts, cards, sections = page["warnings"], page["charts"], page["cards"], page["sections"]
        shape = [["go" in w for w in warnings], [c["page"] for c in charts], [[c["page"], "share" in c] for c in cards],
                 [[s["title"], s["about"], ["share" in r for r in s["rows"]]] for s in sections]]
        if shape != self.board_shape:
            place = self.dashboard.get_vadjustment().get_value()
            self.board_shape = shape
            self.build_board(warnings, charts, cards, sections)
            GLib.idle_add(self.dashboard.get_vadjustment().set_value, place)
        for widget, chart in zip(self.board_charts, charts):
            widget.show(chart)
        for card in cards:
            value, detail, meter = self.cards[card["page"]]
            value.set_label(card["value"])
            detail.set_label(card["detail"])
            detail.set_tooltip_text(card["detail"])
            if meter:
                meter.set_fraction(min(1, max(0, card["share"])))
            for widget in (value, meter):
                for tone in ("warning", "error") if widget else ():
                    (widget.add_css_class if card.get("tone") == tone else widget.remove_css_class)(tone)
        for row, item in zip(self.board_rows, [*warnings, *(r for s in sections for r in s["rows"])]):
            self.fill_row(row, item)

    def build_board(self, warnings, charts, cards, sections):
        while child := self.board.get_first_child():
            self.board.remove(child)
        self.cards, self.board_rows, self.board_charts, self.pairs = {}, [], [], []
        names, symbols = dict(pages), dict(zip((key for key, _ in pages), icons))

        def add_rows(title, about, rows):
            group = Adw.PreferencesGroup(title=title, description=about, valign=Gtk.Align.START)
            sizes = group.values = Gtk.SizeGroup(mode=Gtk.SizeGroupMode.HORIZONTAL)
            for item in rows:
                row = self.described_row(item)
                if row.meter:
                    row.meter.set_size_request(80, -1)
                    sizes.add_widget(row.value)
                self.board_rows.append(row)
                group.add(row)
            return group
        if warnings:
            group = add_rows("Needs attention", "", warnings)
            group.add_css_class("attention")
            group.set_margin_start(2)
            self.board.append(group)

        def side_by_side(widgets):
            box = Gtk.Box(spacing=18, homogeneous=True, margin_start=3, margin_end=3)
            for widget in widgets:
                box.append(widget)
            self.pairs.append(box)
            self.set_narrow(self.narrow)
            self.board.append(box)
        for chart in charts:
            widget = Chart()
            widget.area.set_content_height(110)
            more = Gtk.Button(icon_name="go-next-symbolic", tooltip_text=f"Show {names[chart['page']]}", css_classes=["flat", "circular"])
            more.connect("clicked", lambda _, page=chart["page"]: self.act("page", page))
            widget.top.append(more)
            self.board_charts.append(widget)
        side_by_side(self.board_charts)
        grid = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, homogeneous=True, column_spacing=12, row_spacing=12,
                           min_children_per_line=2, max_children_per_line=4)
        for card in cards:
            box = Gtk.Box(orientation=vertical, spacing=6)
            top = Gtk.Box(spacing=8)
            top.append(Gtk.Image(icon_name=symbols[card["page"]] + "-symbolic", css_classes=["dim-label"]))
            top.append(Gtk.Label(label=names[card["page"]], xalign=0, css_classes=["dim-label"]))
            box.append(top)
            value = Gtk.Label(xalign=0, css_classes=["title-3", "numeric"], ellipsize=Pango.EllipsizeMode.END,
                              max_width_chars=10)
            detail = Gtk.Label(xalign=0, yalign=0, vexpand=True, css_classes=["dim-label", "caption"], wrap=True, lines=2,
                               wrap_mode=Pango.WrapMode.WORD_CHAR, ellipsize=Pango.EllipsizeMode.END, max_width_chars=16)
            meter = Gtk.ProgressBar() if "share" in card else None
            for widget in (value, meter, detail):
                if widget:
                    box.append(widget)
            button = Gtk.Button(child=box, css_classes=["card", "tile"], width_request=165)
            button.set_cursor_from_name("pointer")
            button.connect("clicked", lambda _, page=card["page"]: self.act("page", page))
            grid.append(Gtk.FlowBoxChild(child=button, focusable=False))
            self.cards[card["page"]] = (value, detail, meter)
        self.board.append(grid)
        side_by_side([add_rows(s["title"], s["about"], s["rows"]) for s in sections])

    def show_described(self, query):
        """Draw the page that Crowsnest described. Widgets stay as long as the page keeps its shape."""
        if not self.report:
            self.summary.set_label("Loading…")
            self.clear()
            return
        try:
            page = json.loads(self.report)
        except ValueError:
            self.summary.set_label("Unavailable")
            self.clear()
            self.items.append(Gtk.Label(label=self.report, wrap=True))
            return
        if self.page == "storage":
            self.add_scan(page)
        spans = page.get("spans", [])
        figures, charts, buttons = page.get("figures", []), page.get("charts", []), page.get("buttons", [])
        sections = []
        for section in page.get("sections", []):
            rows = [r for r in section["rows"] if query in " ".join([section["title"], r["title"], r["about"], r["value"]]).casefold()]
            if rows or not query:
                sections.append({**section, "rows": rows})
        if query and not sections:
            sections = [dict(title="", about="No matching rows", rows=[])]
        shape = [self.page, spans, [f["label"] for f in figures], [c["title"] for c in charts], buttons, page.get("note"), [
            [s["title"], s["about"], s.get("buttons"), [["share" in r, "go" in r, len(r.get("buttons", []))] for r in s["rows"]]]
            for s in sections]]
        if shape != self.shape:
            place = self.browser.get_vadjustment().get_value()
            self.clear()
            self.shape = shape
            self.build_described(page, spans, figures, charts, buttons, sections)
            GLib.idle_add(self.browser.get_vadjustment().set_value, place)
        self.summary.set_label(page["summary"])
        for (value, detail), figure in zip(self.figure_labels, figures):
            value.set_label(figure["value"])
            detail.set_label(figure["detail"])
        for widget, chart in zip(self.charts, charts):
            widget.show(chart)
        for row, item in zip(self.rows, (r for s in sections for r in s["rows"])):
            self.fill_row(row, item)

    def clear(self):
        while child := self.items.get_first_child():
            self.items.remove(child)
        self.shape, self.figure_labels, self.charts, self.rows = None, [], [], []

    def build_described(self, page, spans, figures, charts, buttons, sections):
        while child := self.span_bar.get_first_child():
            self.span_bar.remove(child)
        self.span_bar.set_visible(bool(spans))
        first = None
        for span in spans:
            button = Gtk.ToggleButton(label=span["title"], active=span["on"], group=first)
            first = first or button
            button.connect("toggled", lambda b, key=span["key"]: b.get_active() and self.act("span", key))
            self.span_bar.append(button)
        if figures:
            grid = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, homogeneous=True, column_spacing=12, row_spacing=12,
                               min_children_per_line=min(4, len(figures)), max_children_per_line=len(figures))
            for figure in figures:
                box = Gtk.Box(orientation=vertical, spacing=4, css_classes=["card", "figure"])
                value = Gtk.Label(xalign=0, css_classes=["title-2", "numeric"], ellipsize=Pango.EllipsizeMode.END)
                detail = Gtk.Label(xalign=0, css_classes=["dim-label", "caption"], ellipsize=Pango.EllipsizeMode.END)
                for label in (Gtk.Label(label=figure["label"], xalign=0), value, detail):
                    box.append(label)
                grid.append(Gtk.FlowBoxChild(child=box, focusable=False))
                self.figure_labels.append((value, detail))
            self.items.append(grid)
        if buttons:
            self.items.append(self.button_box(buttons))
        for _ in charts:
            self.charts.append(Chart())
            self.items.append(self.charts[-1])
        for section in sections:
            group = Adw.PreferencesGroup(title=GLib.markup_escape_text(section["title"]),
                                         description=GLib.markup_escape_text(section["about"]))
            if section.get("buttons"):
                group.set_header_suffix(self.button_box(section["buttons"]))
            self.items.append(group)
            # Values as wide as each other, so that the meters line up.
            group.values = Gtk.SizeGroup(mode=Gtk.SizeGroupMode.HORIZONTAL)
            for item in section["rows"]:
                row = self.described_row(item)
                if row.meter:
                    group.values.add_widget(row.value)
                self.rows.append(row)
                group.add(row)
        if page.get("note"):
            self.items.append(Gtk.Label(label=page["note"], wrap=True, xalign=0, css_classes=["dim-label", "caption"]))

    def button_box(self, buttons):
        box = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, max_children_per_line=12, column_spacing=6, row_spacing=6)
        if len(buttons) < 4:
            box = Gtk.Box(spacing=8)
        for b in buttons:
            button = Gtk.Button(label=b["label"], tooltip_text=b["tip"], valign=Gtk.Align.CENTER)
            if b.get("style"):
                button.add_css_class(b["style"])
            button.connect("clicked", lambda _, b=b: self.act(b["do"], b["arg"]))
            box.append(button)
        return box

    def described_row(self, item):
        row = Adw.ActionRow(use_markup=False, title_lines=1, subtitle_lines=2)
        row.meter = row.value = None
        row.keys = []
        if "share" in item:
            row.meter = Gtk.ProgressBar(valign=Gtk.Align.CENTER, width_request=140)
            row.add_suffix(row.meter)
        row.value = Gtk.Label(xalign=1, css_classes=["numeric"])
        row.add_suffix(row.value)
        for i, b in enumerate(item.get("buttons", [])):
            button = Gtk.Button(valign=Gtk.Align.CENTER)
            if b.get("icon"):
                button.set_icon_name(b["icon"] + "-symbolic")
                button.add_css_class("flat")
            else:
                button.set_label(b["label"])
            # Looks at the row's latest contents, as the widgets are used again.
            button.connect("clicked", lambda _, i=i: self.act(row.item["buttons"][i]["do"], row.item["buttons"][i]["arg"]))
            row.keys.append(button)
            row.add_suffix(button)
        if "go" in item:
            row.set_activatable(True)
            row.add_suffix(Gtk.Image(icon_name="go-next-symbolic", css_classes=["dim-label"]))
            row.connect("activated", lambda *_: self.act(row.item["go"]["do"], row.item["go"]["arg"]))
        return row

    def fill_row(self, row, item):
        row.item = item
        row.set_title(item["title"])
        row.set_subtitle(item["about"])
        public = any(b["do"] == "public" for b in item.get("buttons", []))
        row.value.set_label(self.public if public else item["value"])
        row.value.set_visible(bool(row.value.get_label()))
        if row.meter:
            row.meter.set_fraction(min(1, max(0, item["share"])))
        for widget in (row.value, row.meter):
            for tone in ("accent", "error") if widget else ():
                (widget.add_css_class if item.get("tone") == tone else widget.remove_css_class)(tone)
        for button, b in zip(row.keys, item.get("buttons", [])):
            button.set_tooltip_text(b["tip"])
        row.set_tooltip_text(item["go"]["tip"] if "go" in item else None)

    def act(self, what, arg):
        """Do what a button or row of a described page says, once its click is over."""
        def later():
            if what == "page":
                self.select([key for key, _ in pages].index(arg))
            elif what == "copy":
                self.copy(arg)
            elif what == "folder":
                self.open_folder(arg)
            elif what == "awake":
                self.command(["--awake-" + arg], self.awake_done)
            elif what == "public":
                self.look_up()
            elif what in ("span", "link"):
                if what == "span":
                    self.spans[self.page] = arg
                else:
                    self.link = arg
                self.fetch()
            else:
                self.act_on_scan(what, arg)
            return False
        GLib.idle_add(later)

    def awake_done(self, ok, text):
        self.toast.add_toast(Adw.Toast(title="Updated" if ok else text, use_markup=False))
        if self.page == "awake":
            self.fetch()

    def look_up(self):
        """Ask for the public address. Only ever after a click."""
        self.public = "Looking up…"
        self.render()

        def worker():
            try:
                with urllib.request.urlopen("https://api.ipify.org", timeout=10) as answer:
                    found = str(ipaddress.ip_address(answer.read(64).decode().strip()))
            except (OSError, ValueError):
                found = "Not found"
            GLib.idle_add(finish, found)

        def finish(found):
            self.public = found
            if self.page == "network":
                self.render()
            return False
        threading.Thread(target=worker, daemon=True).start()

    def add_scan(self, page):
        button = lambda label, do, arg="", tip="": dict(label=label, do=do, arg=arg, tip=tip or label)
        if self.scanning:
            page["sections"].append(dict(title=f"Scanning {self.scanning['title']}…", about=self.scanning["about"], rows=[],
                                         buttons=[button("Cancel", "scan-cancel")]))
            return
        page["sections"].append(dict(
            title="What uses space?", about=self.scan_note or "A scan only looks. It changes nothing.", rows=[], buttons=[
                button("Home", "scan", str(Path.home()), "Scan your home folder"),
                button("Whole disk", "scan", "/", "Scan everything on the system disk that your account can read"),
                button("Folder…", "scan-choose", "", "Choose a folder to scan")]))
        if not self.scan:
            return
        here, path = self.trail[-1]
        buttons = [button("Back", "scan-back")] if len(self.trail) > 1 and not self.by_file else []
        buttons.append(button("Folders", "scan-list") if self.by_file else button("Largest files", "scan-list"))
        rows = []
        if self.by_file:
            most = max([f["bytes"] for f in self.scan["largest"]] or [1]) or 1
            for f in self.scan["largest"]:
                folder = str(Path(f["path"]).parent)
                rows.append(dict(title=Path(f["path"]).name, about=folder, value=f["size"], share=f["bytes"] / most,
                                 go=dict(do="folder", arg=folder, tip="Open the folder it is in")))
            title, about = "Largest files", self.scan["title"]
        else:
            most = max([f["bytes"] for f in here["inside"]] or [1]) or 1
            for i, f in enumerate(here["inside"]):
                folder = "inside" in f
                full = os.path.join(path, f["name"])
                about = f"{f['files']:,} file{'s' if f['files'] != 1 else ''}" if folder else "File"
                rows.append(dict(title=f["name"], about=about, value=f["size"], share=f["bytes"] / most,
                                 buttons=[dict(icon="folder-open", label="Open", do="folder", arg=full if folder else path,
                                               tip="Open the folder")],
                                 go=dict(do="scan-into", arg=i, tip="Look inside") if folder
                                 else dict(do="folder", arg=path, tip="Open the folder it is in")))
            title, about = path, f"{here['size']} in all, of which {here['rest']} in smaller items"
        page["sections"].append(dict(title=title, about=about, rows=rows, buttons=buttons))

    def act_on_scan(self, what, arg):
        if what == "scan":
            self.start_scan(arg)
        elif what == "scan-cancel":
            self.cancel_scan()
        elif what == "scan-choose":
            dialog = Gtk.FileDialog(title="Choose a folder to scan")
            dialog.select_folder(self, None, self.scan_chosen)
            return
        elif what == "scan-back":
            self.trail.pop()
        elif what == "scan-list":
            self.by_file = not self.by_file
        elif what == "scan-into":
            here, path = self.trail[-1]
            self.trail.append((here["inside"][arg], os.path.join(path, here["inside"][arg]["name"])))
        if self.page == "storage":
            self.render()

    def scan_chosen(self, dialog, result):
        try:
            path = dialog.select_folder_finish(result).get_path()
        except GLib.Error:
            return
        if path:
            self.act_on_scan("scan", path)

    def cancel_scan(self):
        if self.scanning:
            self.scanning["process"].kill()
            self.scanning = None

    def start_scan(self, path):
        self.cancel_scan()
        try:
            process = subprocess.Popen([binary, "--scan", path], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                       text=True, errors="replace")
        except OSError as exc:
            self.scan_note = str(exc)
            return
        scan = self.scanning = dict(process=process, title=path, about="Starting…")

        def worker():
            found = None
            with process:
                for line in process.stdout:
                    found = json.loads(line)
                    if "tree" not in found:
                        GLib.idle_add(progress, found)
                problem = process.stderr.read().strip()
            GLib.idle_add(finish, found, problem)

        def progress(found):
            scan["about"] = f"{found['files']:,} files, {found['size']}"
            if self.scanning is scan and self.page == "storage":
                self.render()
            return False

        def finish(found, problem):
            # Cancelled, or replaced by another scan.
            if self.scanning is not scan:
                return False
            self.scanning = None
            if found and "tree" in found:
                self.scan, self.trail, self.by_file = {**found, "title": path}, [(found["tree"], path)], False
                self.scan_note = f"{found['files']:,} files in {found['seconds']} seconds."
                if found["failed"]:
                    self.scan_note += f" {found['failed']:,} folder{'s' if found['failed'] != 1 else ''} or files couldn’t be read by your account."
            else:
                self.scan_note = problem or "The scan stopped"
            if self.page == "storage":
                self.render()
            return False
        threading.Thread(target=worker, daemon=True).start()

    def show_ports(self, query):
        place = self.browser.get_vadjustment().get_value()
        while child := self.items.get_first_child():
            self.items.remove(child)
        self.port_rows = []
        if not self.report:
            self.summary.set_label("Loading…")
            return
        try:
            found = json.loads(self.report)
        except ValueError:
            self.summary.set_label("Unavailable")
            self.items.append(Gtk.Label(label=self.report, wrap=True))
            return
        rows, addresses = found["rows"], found["addresses"]
        opened = len({r["port"] for r in rows if r["section"] == "network"})
        brief = len({r["port"] for r in rows if r["section"] == "temporary"})
        self.summary.set_label(f"{opened or 'No'} port{'s' if opened != 1 else ''} open to the network"
                               f"{f', and {brief} temporary' if brief else ''} · "
                               f"{len({r['port'] for r in rows})} in use")
        where = " or ".join(f"{a['address']} ({a['interface']})" for a in addresses)
        about = {
            "network": " ".join([f"Other devices can connect to these at {where}." if where
                                 else "Other devices can connect to these once you are on a network.", *found["notes"]]),
            "temporary": "Also open to the network. Programs mostly use these for a while, to get answers to what they send.",
            "blocked": "These programs listen to the network, but the firewall keeps other devices out.",
            "virtual": "Only containers and virtual machines on this computer can connect.",
            "local": "Other devices can’t connect to these."}
        for section in found["sections"]:
            key = section["key"]
            shown = [r for r in rows if r["section"] == key and query in " ".join(
                [str(r["port"]), r["name"], r["about"], *r["protocols"], *r["addresses"]]).casefold()]
            # That nothing is open is worth saying.
            if not shown and (key != "network" or opened or query):
                continue
            group = Adw.PreferencesGroup(title=section["title"], description=GLib.markup_escape_text(
                about[key] if shown else "No program accepts connections from other devices."))
            self.items.append(group)
            for item in shown:
                group.add(self.port_row(item, addresses))
        if query and not self.port_rows:
            group = Adw.PreferencesGroup()
            group.add(Adw.ActionRow(title="No matching ports"))
            self.items.append(group)
        GLib.idle_add(self.browser.get_vadjustment().set_value, place)

    def port_row(self, item, addresses):
        center, port = Gtk.Align.CENTER, item["port"]
        row = Adw.ActionRow(title=item["name"], subtitle=item["about"], use_markup=False, title_lines=1, subtitle_lines=2)
        row.add_prefix(Gtk.Label(label=str(port), width_chars=6, xalign=0, css_classes=["title-4", "numeric"]))
        listens = "Listens on " + ", ".join("all addresses" if a in ("*", "0.0.0.0", "::") else a for a in item["addresses"])
        if "all addresses" in listens:
            listens = "Listens on all addresses"
        row.set_tooltip_text(listens + ("\nProcess " + ", ".join(map(str, item["pids"])) if item["pids"] else ""))
        row.add_suffix(Gtk.Label(label=" + ".join(item["protocols"]), css_classes=["dim-label"]))
        if item["section"] == "network":
            # Its own address when it has only one, or else the first of this computer.
            own = [a for a in item["addresses"] if a in [x["address"] for x in addresses]]
            if address := next(iter(own or [x["address"] for x in addresses]), None):
                text = f"[{address}]:{port}" if ":" in address else f"{address}:{port}"
                copy = Gtk.Button(icon_name="edit-copy-symbolic", tooltip_text=f"Copy {text}", valign=center, css_classes=["flat"])
                copy.connect("clicked", lambda *_: self.copy(text))
                row.add_suffix(copy)
        if item["url"]:
            button = Gtk.Button(label="Open", tooltip_text=f"Open {item['url']} in the browser", valign=center)
            button.connect("clicked", lambda *_: self.open_uri(item["url"]))
            row.add_suffix(button)
        if item["pids"]:
            button = Gtk.Button(label="Stop…", tooltip_text="Ask this program to quit", valign=center)
            button.connect("clicked", lambda *_: self.stop_port(item))
            row.add_suffix(button)
        self.port_rows.append(row)
        return row

    def copy(self, text):
        self.get_clipboard().set(text)
        self.toast.add_toast(Adw.Toast(title=f"Copied {text}"))

    def stop_port(self, item):
        def done(ok, text):
            self.toast.add_toast(Adw.Toast(title=f"Stopped {item['name']}" if ok else text, use_markup=False))
            if self.page == "ports":
                self.fetch()

        def answered(_, answer):
            if answer == "stop":
                for pid in item["pids"]:
                    self.command(["--port-stop", str(item["port"]), str(pid)], done)
        dialog = Adw.MessageDialog(transient_for=self, heading=f"Stop {item['name']}?",
                                   body=f"This asks the whole program to quit, not only port {item['port']}. Unsaved work in it can be lost.")
        dialog.add_response("cancel", "Cancel")
        dialog.add_response("stop", "Stop")
        dialog.set_response_appearance("stop", Adw.ResponseAppearance.DESTRUCTIVE)
        dialog.connect("response", answered)
        dialog.present()
        return dialog

    def open_uri(self, uri):
        try:
            Gio.AppInfo.launch_default_for_uri(uri, self.get_display().get_app_launch_context())
        except GLib.Error as exc:
            self.toast.add_toast(Adw.Toast(title=str(exc)))

    def open_agent(self, item, target, hint):
        if not target or live_terminal(item) != target:
            self.toast.add_toast(Adw.Toast(title="This terminal is no longer available"))
            self.fetch()
            return
        app, pid, surface = target
        if app == "Rex":
            self.open_rex(surface)
            return
        platform = {}
        desktop = Gio.DesktopAppInfo.new("com.mitchellh.ghostty.desktop")
        if desktop:
            ctx = self.get_display().get_app_launch_context()
            token = ctx.get_startup_notify_id(desktop, [])
            if token:
                platform = {key: GLib.Variant("s", token)
                            for key in ("activation-token", "desktop-startup-id")}

        def request():
            try:
                before = sway_windows(pid)
                try:
                    present_surface(pid, surface, platform)
                except (GLib.Error, OSError):
                    if not before:
                        raise
                    # Standalone Ghostty can have a Sway window without a bus action.
                    GLib.idle_add(lambda: self.toast.add_toast(
                        Adw.Toast(title="Window focus only. Ghostty tab switching is unavailable.")))
                GLib.timeout_add(300, self.finish_focus, target, before, hint)
            except (OSError, GLib.Error, ValueError, subprocess.SubprocessError) as exc:
                GLib.idle_add(lambda message=str(exc): self.toast.add_toast(Adw.Toast(title=message)))
        threading.Thread(target=request, daemon=True).start()

    def open_rex(self, block):
        # The app that handles rex:// links goes to the tab in its open window, or opens one.
        ctx = self.get_display().get_app_launch_context()

        def launch(link, before):
            try:
                Gio.AppInfo.launch_default_for_uri(link, ctx)
                if before:
                    GLib.timeout_add(800, self.finish_rex, before)
            except GLib.Error as exc:
                self.toast.add_toast(Adw.Toast(title=str(exc)))

        def request():
            try:
                before = rex_windows()
                GLib.idle_add(launch, rex_link(block), before)
            except (OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
                GLib.idle_add(lambda message=str(exc): self.toast.add_toast(Adw.Toast(title=message)))
        threading.Thread(target=request, daemon=True).start()

    def finish_rex(self, before):
        # Sway may only mark the window urgent instead of showing it.
        def request():
            try:
                after = rex_windows()
                key = target_window(before, after)
                if key is not None and not after[key][2]:
                    subprocess.run(["swaymsg", "-q", f"[con_id={int(key)}] focus"], check=True, timeout=2)
            except (OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
                GLib.idle_add(lambda message=str(exc): self.toast.add_toast(Adw.Toast(title=message)))
        threading.Thread(target=request, daemon=True).start()
        return False

    def finish_focus(self, target, before, hint):
        _, pid, _ = target
        try:
            after = sway_windows(pid)
            key = target_window(before, after, hint, self.window_links.get(target))
            if key is not None:
                if not after[key][2]:
                    self.focus_window(pid, key)
            elif after and not any(w[2] for w in after.values()):
                self.choose_window(target, after)
            elif not after:
                self.toast.add_toast(Adw.Toast(title="Ghostty window closed"))
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            self.toast.add_toast(Adw.Toast(title=str(exc)))
        return False

    def choose_window(self, target, windows):
        def selected(_, key):
            self.window_links[target] = key
            dialog.close()
            self.focus_window(target[1], key)

        dialog = Adw.MessageDialog(transient_for=self, heading="Choose the Ghostty window",
                                   body="Sway could not confirm which window contains the selected terminal.")
        choices = Gtk.ListBox(css_classes=["boxed-list"], selection_mode=Gtk.SelectionMode.NONE)
        for key, (workspace, title, _, _) in windows.items():
            row = Adw.ActionRow(title=title, subtitle=f"Workspace {workspace}", use_markup=False,
                                title_lines=1, activatable=True)
            row.connect("activated", selected, key)
            choices.append(row)
        dialog.set_extra_child(Gtk.ScrolledWindow(child=choices, propagate_natural_height=True,
                                                  max_content_height=360))
        dialog.add_response("cancel", "Cancel")
        dialog.present()

    def focus_window(self, pid, key):
        try:
            if key not in sway_windows(pid):
                raise OSError("Ghostty window closed")
            subprocess.run(["swaymsg", "-q", f"[con_id={int(key)}] focus"], check=True, timeout=2)
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            self.toast.add_toast(Adw.Toast(title=str(exc)))

    def open_folder(self, path):
        try:
            Gio.AppInfo.launch_default_for_uri(Path(path).as_uri(), None)
        except GLib.Error as exc:
            self.toast.add_toast(Adw.Toast(title=str(exc)))


def activate(app):
    if window := app.get_active_window():
        window.present()
        # By default Sway doesn't bring a window forward when its app asks.
        try:
            subprocess.Popen(["swaymsg", "-q", f"[app_id=\"{app.get_application_id()}\"] focus"])
        except OSError:
            pass
        return
    Window(app).present()


app = Adw.Application(application_id="com.pislop.crowsnest")
app.connect("activate", activate)
show_page = Gio.SimpleAction.new("page", GLib.VariantType.new("s"))
show_page.connect("activate", lambda _, key: app.get_active_window() and app.get_active_window().select(
    next((i for i, page in enumerate(pages) if page[0] == key.unpack()), 0)))
app.add_action(show_page)
app.register()
if app.get_is_remote() and os.getenv("CROWSNEST_PAGE"):
    app.activate_action("page", GLib.Variant("s", os.environ["CROWSNEST_PAGE"]))
app.run([])
