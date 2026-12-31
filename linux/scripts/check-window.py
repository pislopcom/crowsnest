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
window.close()
