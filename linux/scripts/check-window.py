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
    assert window.in_bar.get_visible() == (key == "battery")
window.report = "one\ntwo"
window.search.set_text("two")
window.render()
assert window.text.get_buffer().get_char_count() == 3
import tempfile
with tempfile.TemporaryDirectory() as temp:
    window.config = Path(temp) / "projects.json"
    for shown in (not window.bar_switch.get_active(), window.bar_switch.get_active()):
        window.bar_switch.set_active(shown)
        assert json.loads((Path(temp) / "bar.json").read_text()) == {"battery": shown}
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
assert live_terminal(dict(detail="Codex")) is None
assert live_terminal(dict(detail="Claude", pid=os.getpid())) is None
before = {1: ("1", "same", False, False), 2: ("1", "same", False, False)}
assert target_window(before, before) is None
assert target_window(before, {1: before[1]}) == 1
assert target_window(before, {**before, 2: ("1", "same", False, True)}) == 2
assert target_window(before, {**before, 1: ("1", "same", True, False)}) == 1
window.close()
assert target_window(before, before, "same") is None
assert target_window(before, before, "same", 2) == 2
assert target_window(before, before, "same", 99) is None
named = {**before, 2: ("1", "✳ Sample task", False, False)}
assert target_window(before, named, "Sample task") == 2
assert target_window(before, named, "sampled") is None
