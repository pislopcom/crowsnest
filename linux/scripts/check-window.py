"""Run from linux/ with a display and a release build."""
import json
import re
import sys
from pathlib import Path

src = Path("src")
titles = re.findall(r'\("([a-z]+)", "([^"]+)"\)', (src / "pages.rs").read_text())
sys.argv = ["test", str(Path("target/release/pislop-crowsnest").resolve()), json.dumps(titles)]
exec((src / "window.py").read_text().split("app = Adw.Application(")[0])
test = Adw.Application(application_id="com.pislop.crowsnest.Test")
test.register()
window = Window(test)
window.present()
loop = GLib.MainLoop()
GLib.timeout_add(1800, loop.quit)
loop.run()
assert window.cards[0][0].get_label().endswith("%")
window.fetch = lambda *args: None
window.grid.get_child_at(0, 0).emit("clicked")
assert window.page == "cpu"
for index, (key, title) in enumerate(titles):
    window.select(index)
    assert window.page == key
    assert window.actions.get_visible() == (key == "awake")
window.report = "one\ntwo"
window.search.set_text("two")
window.render()
assert window.text.get_buffer().get_char_count() == 3
import tempfile
with tempfile.TemporaryDirectory() as temp:
    window.config = Path(temp) / "projects.json"
    window.select(7)
    window.save_roots([temp])
    assert json.loads(window.config.read_text()) == [temp]
    window.report = json.dumps([dict(folder=temp, detail="main", status="clean")])
    window.render()
    assert window.summary.get_label().startswith("1 project")
    window.only.set_active(True)
    window.save_roots([])
    assert json.loads(window.config.read_text()) == []
window.select(6)
window.report = json.dumps([dict(name="Example", folder="/sample", detail="Codex",
                                 status="Working", time=1767225600)])
window.render()
assert "1 working" in window.summary.get_label()
session = "00000000-0000-4000-8000-000000000001"
item = dict(detail="Codex", session=session, folder="/sample project", status="Completed")
opened = []
window.launch_terminal = opened.append
window.open_agent(item)
assert opened == [["ghostty", "--working-directory=/sample project", "-e", "codex", "resume", session]]
assert terminal_command(dict(item, detail="Claude"))[3:] == ["claude", "--resume", session]
for bad in (None, "", "--last", session + "; echo"):
    assert terminal_command(dict(item, session=bad)) is None
window.open_agent(dict(item, status="Working"))
dialog = next(w for w in Gtk.Window.list_toplevels() if isinstance(w, Adw.MessageDialog) and w.get_transient_for() == window)
assert isinstance(dialog, Adw.MessageDialog)
dialog.response("cancel")
assert len(opened) == 1
window.close()
