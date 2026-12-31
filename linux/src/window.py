"""Desktop front end. All page commands run off the GTK thread."""
import datetime
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import threading

import gi
gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, GLib, Gtk, Gio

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


def terminal_command(item):
    session = item.get("session")
    folder = item["folder"]
    if not isinstance(session, str) or not re.fullmatch(
            r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", session):
        return None
    if not folder.startswith("/") or "\x00" in folder:
        return None
    cli = {"Claude": ["claude", "--resume"], "Codex": ["codex", "resume"]}.get(item["detail"])
    if not cli:
        return None
    return ["ghostty", "--working-directory=" + folder, "-e", *cli, session]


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
        tools = Gtk.Box(spacing=8)
        self.tools = tools
        self.summary = Gtk.Label(xalign=0, hexpand=True, wrap=True, css_classes=["heading"])
        tools.append(self.summary)
        self.only = Gtk.ToggleButton(label="Needs attention")
        self.only.connect("toggled", lambda *_: self.render())
        tools.append(self.only)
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
        browse = self.page in ("agents", "projects")
        self.scroll.set_visible(not browse and self.page != "overview")
        self.tools.set_visible(browse)
        self.browser.set_visible(browse)
        self.browser.get_vadjustment().set_value(0)
        self.only.set_visible(self.page == "projects")
        self.add.set_visible(self.page == "projects")
        self.render()
        self.scroll.get_vadjustment().set_value(0)
        self.next_scan = GLib.get_monotonic_time() + 30000000
        self.fetch()

    def tick(self):
        if self.page in ("overview", "network", "cpu", "battery", "agents", "ports", "awake"):
            self.fetch()
        if self.page == "projects" and GLib.get_monotonic_time() >= self.next_scan:
            self.next_scan = GLib.get_monotonic_time() + 30000000
            self.fetch()
        return True

    def fetch(self, action=None):
        key = action or self.page
        if key in self.pending:
            return
        self.pending.add(key)
        if action:
            self.actions.set_sensitive(False)

        roots = tuple(self.roots)
        def worker():
            try:
                arg = f"--{key}-json" if key in ("agents", "projects") else key
                result = subprocess.run([binary, arg], capture_output=True, text=True,
                                        env=dict(os.environ, CROWSNEST_PROJECTS=":".join(roots)),
                                        errors="replace", timeout=20)
                message = (result.stderr if result.returncode else result.stdout).strip()
                ok = result.returncode == 0
            except (OSError, subprocess.TimeoutExpired) as error:
                message, ok = str(error), False
            GLib.idle_add(self.receive, key, message, ok, roots)
        threading.Thread(target=worker, daemon=True).start()

    def receive(self, key, message, ok, roots):
        self.pending.discard(key)
        if key.startswith("--awake-"):
            self.actions.set_sensitive(True)
            self.toast.add_toast(Adw.Toast(title="Timer updated" if ok else message))
            if self.page == "awake":
                self.fetch()
            return
        if key != self.page:
            return
        if key == "projects" and roots != tuple(self.roots):
            self.fetch()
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
        if key in ("agents", "projects") and message == self.report:
            return
        self.report = message
        self.render()

    def render(self):
        query = self.search.get_text().casefold()
        if self.page in ("agents", "projects"):
            self.browse(query)
            return
        value = "\n".join(line for line in self.report.splitlines() if query in line.casefold())
        buf = self.text.get_buffer()
        if buf.get_text(*buf.get_bounds(), False) != value:
            adj = self.scroll.get_vadjustment()
            position = adj.get_value()
            buf.set_text(value)
            GLib.idle_add(adj.set_value, position)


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

    def save_roots(self, roots):
        try:
            self.config.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            Gio.File.new_for_path(str(self.config)).replace_contents(
                json.dumps(roots).encode(), None, False, Gio.FileCreateFlags.PRIVATE, None)
        except (GLib.Error, OSError) as exc:
            self.toast.add_toast(Adw.Toast(title=str(exc)))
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
                command = terminal_command(item)
                button = Gtk.Button(label="Open in Ghostty", valign=Gtk.Align.CENTER,
                                    sensitive=bool(command))
                button.set_tooltip_text("Resume this conversation in a new terminal" if command
                                        else "Missing session ID or working folder")
                button.connect("clicked", lambda _, agent=item: self.open_agent(agent))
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

    def open_agent(self, item):
        command = terminal_command(item)
        if not command:
            return
        if item["detail"] == "Claude" or item["status"] in ("Working", "Command", "Waiting"):
            dialog = Adw.MessageDialog(
                transient_for=self, heading="Resume in another terminal?",
                body="This session may still be running. Ghostty will open a new copy. "
                     "Avoid sending prompts in both terminals at once.")
            dialog.add_response("cancel", "Cancel")
            dialog.add_response("resume", "Resume in Ghostty")
            dialog.set_close_response("cancel")
            dialog.set_default_response("cancel")
            dialog.connect("response", lambda _, answer: self.launch_terminal(command)
                           if answer == "resume" else None)
            dialog.present()
        else:
            self.launch_terminal(command)

    def launch_terminal(self, command):
        try:
            for index in (0, 3):
                program = shutil.which(command[index])
                if not program:
                    program = shutil.which(str(Path.home() / ".local/bin" / command[index]))
                if not program:
                    raise FileNotFoundError(f"Cannot find {command[index]} on PATH")
                command[index] = program
            if not Path(command[1].split("=", 1)[1]).is_dir():
                raise FileNotFoundError("Session folder is unavailable")
            process = Gio.Subprocess.new(command, Gio.SubprocessFlags.NONE)
            process.wait_check_async(None, self.terminal_closed)
        except (OSError, GLib.Error) as exc:
            self.toast.add_toast(Adw.Toast(title=str(exc)))

    def terminal_closed(self, process, result):
        try:
            process.wait_check_finish(result)
        except GLib.Error:
            self.toast.add_toast(Adw.Toast(title="Ghostty exited with an error"))

    def open_folder(self, path):
        try:
            Gio.AppInfo.launch_default_for_uri(Path(path).as_uri(), None)
        except GLib.Error as exc:
            self.toast.add_toast(Adw.Toast(title=str(exc)))


def activate(app):
    window = app.get_active_window() or Window(app)
    window.present()


app = Adw.Application(application_id="com.pislop.crowsnest")
app.connect("activate", activate)
app.run([])
