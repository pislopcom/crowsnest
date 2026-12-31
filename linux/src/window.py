"""Desktop front end. All page commands run off the GTK thread."""
import datetime
import json
import re
import shutil
import subprocess
import sys
import threading

import gi
gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, GLib, Gtk

binary, pages = sys.argv[1], json.loads(sys.argv[2])
icons = ["view-grid", "network-wired", "utilities-system-monitor", "drive-harddisk",
         "battery", "preferences-system-time", "system-run", "folder",
         "package-x-generic", "network-server", "network-transmit-receive", "document-open-recent"]
vertical = Gtk.Orientation.VERTICAL


def inset(widget, n):
    widget.set_margin_start(n)
    widget.set_margin_end(n)
    widget.set_margin_top(n)
    widget.set_margin_bottom(n)
    return widget


class Window(Adw.ApplicationWindow):
    def __init__(self, app):
        super().__init__(application=app, title="Crowsnest", default_width=1040, default_height=710)
        self.pending = set()
        self.page = None
        self.set_icon_name("com.pislop.crowsnest")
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
        self.grid = Gtk.Grid(column_spacing=16, row_spacing=16, column_homogeneous=True)
        self.dashboard = Gtk.ScrolledWindow(child=self.grid, vexpand=True)
        body.append(self.dashboard)
        self.cards = []
        for i, (name, target) in enumerate([("Processor", 2), ("Memory", 2), ("Download", 1),
                                             ("Upload", 1), ("Root disk used", 3), ("Battery", 4)]):
            box = Gtk.Box(orientation=vertical, spacing=10)
            top = Gtk.Box(spacing=8)
            top.append(Gtk.Image(icon_name=icons[target] + "-symbolic", css_classes=["accent"]))
            top.append(Gtk.Label(label=name, hexpand=True, xalign=0))
            top.append(Gtk.Image(icon_name="go-next-symbolic", css_classes=["dim-label"]))
            box.append(top)
            value = Gtk.Label(label="—", xalign=0, css_classes=["title-1"])
            box.append(value)
            meter = Gtk.ProgressBar()
            if i not in (2, 3):
                box.append(meter)
            self.cards.append((value, meter))
            button = Gtk.Button(child=inset(box, 12), css_classes=["card"], cursor=None)
            button.set_cursor_from_name("pointer")
            button.connect("clicked", lambda _, n=target: self.select(n))
            self.grid.attach(button, i % 2, i // 2, 1, 1)
        self.actions = Gtk.Box(spacing=8)
        for label, arg in [("Keep awake for 30 min", "30"), ("2 hours", "120"), ("Stop timer", "stop")]:
            button = Gtk.Button(label=label)
            button.connect("clicked", lambda _, a=arg: self.fetch("--awake-" + a))
            self.actions.append(button)
        body.append(self.actions)
        self.search = Gtk.SearchEntry(placeholder_text="Filter rows")
        self.search.connect("search-changed", lambda *_: self.render())
        body.append(self.search)
        self.text = Gtk.TextView(editable=False, monospace=True, left_margin=16, top_margin=16,
                                 bottom_margin=16, right_margin=16, pixels_below_lines=5)
        self.scroll = Gtk.ScrolledWindow(child=self.text, vexpand=True, css_classes=["card"])
        body.append(self.scroll)
        self.nav.connect("row-selected", self.changed)
        self.select(0)
        self.timer = GLib.timeout_add_seconds(5, self.tick)
        self.connect("close-request", self.close_timer)

    def close_timer(self, *_):
        GLib.source_remove(self.timer)
        return False

    def select(self, index):
        self.nav.select_row(self.nav.get_row_at_index(index))

    def changed(self, _, row):
        if row is None:
            return
        self.page, title = pages[row.get_index()]
        self.title.set_title(title)
        self.title.set_subtitle("Loading…")
        self.report = ""
        self.search.set_text("")
        self.dashboard.set_visible(self.page == "overview")
        self.actions.set_visible(self.page == "awake")
        self.search.set_visible(self.page != "overview")
        self.scroll.set_visible(self.page != "overview")
        self.render()
        self.scroll.get_vadjustment().set_value(0)
        self.fetch()

    def tick(self):
        if self.page in ("overview", "network", "cpu", "battery", "agents", "ports", "awake"):
            self.fetch()
        return True

    def fetch(self, action=None):
        key = action or self.page
        if key in self.pending:
            return
        self.pending.add(key)
        if action:
            self.actions.set_sensitive(False)

        def worker():
            try:
                result = subprocess.run([binary, key], capture_output=True, text=True,
                                        errors="replace", timeout=20)
                message = (result.stderr if result.returncode else result.stdout).strip()
                ok = result.returncode == 0
            except (OSError, subprocess.TimeoutExpired) as error:
                message, ok = str(error), False
            GLib.idle_add(self.receive, key, message, ok)
        threading.Thread(target=worker, daemon=True).start()

    def receive(self, key, message, ok):
        self.pending.discard(key)
        if key.startswith("--awake-"):
            self.actions.set_sensitive(True)
            self.toast.add_toast(Adw.Toast(title="Timer updated" if ok else message))
            if self.page == "awake":
                self.fetch()
            return
        if key != self.page:
            return
        self.title.set_subtitle(datetime.datetime.now().strftime("Updated %X") if ok else "Unavailable")
        if key == "overview" and ok:
            disk = shutil.disk_usage("/")
            parts = re.split("   +", message)
            values = [part.split(" ", 1)[1] for part in parts[:4]]
            values.extend([f"{disk.used / disk.total:.0%}", parts[4].split()[1] if len(parts) > 4 else "N/A"])
            for (label, meter), value in zip(self.cards, values):
                label.set_label(value)
                if value.endswith("%"):
                    meter.set_fraction(float(value[:-1]) / 100)
            return
        if key == "overview":
            self.toast.add_toast(Adw.Toast(title=message))
            return
        self.report = message
        self.render()

    def render(self):
        query = self.search.get_text().casefold()
        value = "\n".join(line for line in self.report.splitlines() if query in line.casefold())
        buf = self.text.get_buffer()
        if buf.get_text(*buf.get_bounds(), False) != value:
            adj = self.scroll.get_vadjustment()
            position = adj.get_value()
            buf.set_text(value)
            GLib.idle_add(adj.set_value, position)


def activate(app):
    window = app.get_active_window() or Window(app)
    window.present()


app = Adw.Application(application_id="com.pislop.crowsnest")
app.connect("activate", activate)
app.run([])
