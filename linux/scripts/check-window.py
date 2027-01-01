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
assert window.cards["storage"][0].get_label().endswith("free") and len(window.board_charts) == 2
# Pages are read ahead, so that none starts empty.
for _ in range(40):
    if set(window.known) >= set(described) | {"ports", "agents"}:
        break
    GLib.timeout_add(100, loop.quit)
    loop.run()
window.fetch = lambda *args: None
for index, (key, _) in enumerate(titles):
    if key in described and key != "overview":
        window.select(index)
        assert window.shape and window.title.get_subtitle().startswith("Updated"), key
window.select(0)
window.report = json.dumps(dict(warnings=[dict(title="Battery at 9%", about="", value="", go=dict(do="page", arg="battery", tip=""))],
    charts=[], cards=[dict(page="battery", value="9%", detail="", share=0.09, tone="error"), dict(page="ports", value="1 open", detail=""),
                      dict(page="containers", value="", detail="")],
    sections=[dict(title="Busiest", about="", rows=[dict(title="app", about="", value="1%", share=1, go=dict(do="page", arg="cpu", tip=""))])]))
window.render()
assert list(window.cards) == ["battery", "projects", "ports", "containers"] and window.cards["battery"][0].has_css_class("error")
assert [r.get_title() for r in window.board_rows] == ["Battery at 9%", "app"]
window.board_rows[1].emit("activated")
GLib.timeout_add(100, loop.quit)
loop.run()
assert window.page == "cpu"
for index, (key, title) in enumerate(titles):
    window.select(index)
    assert window.page == key
    assert window.bar_page.get_visible() == (key == "bar")
# A described page: widgets stay while the page keeps its shape.
window.select(1)
def sample(value, title="lan0"):
    return json.dumps(dict(summary="Connected", figures=[dict(label="Download", value=value, detail="")], charts=[dict(
        title="Last", value="", detail="", kind="line", series=["a", "b"], bottom=0, top=10, ticks=[[0, "0"], [10, "10"]], start="", end="",
        gap=1, points=[dict(x=0, values=[1, 2], text="first", label="1"), dict(x=1, values=[3, 4], text="last", label="2")])],
        sections=[dict(title="Links", about="", rows=[dict(title=title, about="", value=value, share=0.5,
            buttons=[dict(label="Copy", icon="edit-copy", do="copy", arg=title, tip="Copy")]), dict(title="vpn0", about="", value="")])]))
window.report = sample("1 B/s")
window.render()
kept = window.rows[0]
window.report = sample("2 B/s", "lan1")
window.render()
assert window.rows[0] is kept and (kept.get_title(), kept.value.get_label()) == ("lan1", "2 B/s")
assert window.figure_labels[0][0].get_label() == "2 B/s" and kept.item["buttons"][0]["arg"] == "lan1"
window.charts[0].point(5000)
assert window.charts[0].under.get_label() == ""
window.charts[0].point(window.charts[0].place(1))
assert window.charts[0].under.get_label().endswith("last")
window.search.set_text("vpn")
window.render()
assert [r.get_title() for r in window.rows] == ["vpn0"]
window.search.set_text("")
window.report = "ip: not found"
window.render()
assert window.summary.get_label() == "Unavailable" and not window.rows
# Storage: look inside a folder of a scan, and go back.
window.select(3)
window.report = json.dumps(dict(summary="", sections=[]))
inner = dict(name="inner", bytes=5, size="5 B", files=1, rest="0 B", inside=[dict(name="file", bytes=5, size="5 B")])
window.scan = dict(title="/sample", largest=[dict(path="/sample/inner/file", bytes=5, size="5 B")])
window.trail = [(dict(name="/sample", bytes=5, size="5 B", files=1, rest="0 B", inside=[inner]), "/sample")]
window.render()
assert [r.get_title() for r in window.rows] == ["inner"]
window.act_on_scan("scan-into", 0)
assert [r.get_title() for r in window.rows] == ["file"] and window.trail[-1][1] == "/sample/inner"
window.act_on_scan("scan-back", "")
window.act_on_scan("scan-list", "")
assert window.rows[0].get_subtitle() == "/sample/inner"
import tempfile
with tempfile.TemporaryDirectory() as temp:
    window.config = Path(temp) / "projects.json"
    window.select(12)
    before = [i["key"] for i in window.bar["items"]]
    window.move_item(0, 1)
    window.change_bar(window.bar["items"][0], "on", True)
    window.change_bar(window.bar, "labels", "icons")
    window.change_bar(window.bar, "gap", 12)
    # Never the real Waybar: this answers as if Crowsnest had been third on the left.
    calls, command = [], window.command
    window.bar["side"], window.bar["back"] = "left", None
    window.command = lambda args, done, timeout=20: (calls.append(args), done(True, "2"))
    window.change_side("right")
    window.change_side("left")
    window.command = command
    assert calls == [["--bar-side", "right"], ["--bar-side", "left", "2"]]
    saved = json.loads((Path(temp) / "bar.json").read_text())
    assert [i[1:] for i in saved["items"]] == [before[1], before[0], *before[2:]]
    assert saved["items"][0][0] == "+" and saved["labels"] == "icons"
    assert saved["gap"] == 12 and saved["back"] == dict(left=2, right=2)
    window.select(7)
    window.save_roots([temp])
    assert json.loads(window.config.read_text()) == [temp]
    window.report = json.dumps([dict(folder=temp, detail="main", status="clean")])
    window.render()
    assert window.summary.get_label().startswith("1 project")
    window.only.set_active(True)
    window.save_roots([])
    assert json.loads(window.config.read_text()) == []
window.select(8)
rows = [dict(engine=e, id=i, name=n, image="sample", state=s, status=t, group=g, ports=p, temporary=False) for e, i, n, s, t, g, p in [
    ("docker", "0a", "web", "running", "Up 2 hours", "shop", [dict(port=8080, url="http://localhost:8080", exposed=True)]),
    ("podman", "0b", "job", "exited", "Exited (1) 1 hour ago", "", []), ("docker", "0c", "old", "exited", "Exited (143) 1 hour ago", "shop", [])]]
window.report, window.usage = json.dumps(dict(rows=rows, problems=[])), {"0a": "1.00% CPU · 3 MiB"}
window.render()
assert window.summary.get_label() == "1 of 3 running"
kept = window.container_rows["0a"]
def sections():
    found, child = [], window.items.get_first_child()
    while child:
        found += [name for name in ("docker", "podman") if child.has_css_class(name)]
        child = child.get_next_sibling()
    return found
assert sections() == ["docker", "podman"]
assert kept.get_subtitle().endswith("3 MiB")
with tempfile.TemporaryDirectory() as temp:
    window.config, window.collapsed = Path(temp) / "projects.json", set()
    section = window.items.get_first_child()
    section.get_first_child().emit("clicked")
    assert not section.get_last_child().get_visible()
    assert json.loads((Path(temp) / "containers.json").read_text()) == {"collapsed": ["docker"]}
    window.search.set_text("web")
    window.render()
    assert window.items.get_first_child().get_last_child().get_visible()
    window.search.set_text("")
    window.render()
    section = window.items.get_first_child()
    assert not section.get_last_child().get_visible()
    section.get_first_child().emit("clicked")
    assert section.get_last_child().get_visible() and not window.collapsed
kept = window.container_rows["0a"]
window.usage = {"0a": "2.00% CPU · 4 MiB"}
window.render()
assert window.container_rows["0a"] is kept and kept.get_subtitle().endswith("4 MiB")
window.report = window.report.replace("Up 2 hours", "Up 3 hours")
window.render()
assert window.container_rows["0a"] is kept and "3 hours" in kept.get_subtitle()
window.report = window.report.replace("Up 3 hours", "Up 3 hours (unhealthy)")
window.render()
assert window.container_rows["0a"] is not kept
window.running.set_active(True)
assert list(window.container_rows) == ["0a"]
window.running.set_active(False)
window.search.set_text("8080")
window.render()
assert list(window.container_rows) == ["0a"]
window.search.set_text("")
window.report = "docker: cannot connect"
window.render()
assert window.summary.get_label() == "Unavailable" and not window.container_rows
window.report = json.dumps(dict(rows=rows[1:2], problems=[dict(engine="Docker", text="cannot connect")]))
window.render()
assert window.summary.get_label() == "0 of 1 running" and list(window.container_rows) == ["0b"]
assert sections() == ["docker", "podman"]
window.report = json.dumps(dict(rows=rows[1:2], problems=[]))
window.render()
assert sections() == []
window.select(9)
port = dict(about="", protocols=["TCP"], addresses=["*"], pids=[], url=None)
window.report = json.dumps(dict(notes=[], addresses=[dict(interface="lan0", address="192.0.2.5")],
    sections=[dict(key=k, title=k) for k in ("network", "local")],
    rows=[dict(port, section="network", port=22, name="sshd"), dict(port, section="temporary", port=40000, name="call"), dict(port, section="local", port=3000, name="node", pids=[1], url="http://localhost:3000")]))
window.render()
assert window.summary.get_label() == "1 port open to the network, and 1 temporary · 3 in use"
assert [r.get_title() for r in window.port_rows] == ["sshd", "node"]
window.search.set_text("3000")
window.render()
assert [r.get_title() for r in window.port_rows] == ["node"]
window.search.set_text("")
window.report = "ss: not found"
window.render()
assert window.summary.get_label() == "Unavailable" and not window.port_rows
window.select(6)
window.report = json.dumps([dict(name="Example", folder="/sample", detail="Codex",
                                 status="Working", time=1767225600)])
window.render()
assert "1 working" in window.summary.get_label()
assert live_terminal(dict(detail="Codex")) is None
assert live_terminal(dict(detail="Claude", pid=os.getpid())) is None
# The nearest terminal owns the agent, even when it inherited the other one's variables.
import pty
with tempfile.TemporaryDirectory() as temp:
    for name in ("claude", "rex", "ghostty"):
        (Path(temp) / name).symlink_to(sys.executable)
    nest = "import subprocess,sys; subprocess.run(sys.argv[1:])"
    wait = "import os,time; print(os.getpid(), flush=True); time.sleep(20)"
    for near, far in (("rex", "ghostty"), ("ghostty", "rex")):
        control, tty = pty.openpty()
        parent = subprocess.Popen([f"{temp}/{far}", "-c", nest, f"{temp}/{near}", "-c", nest, f"{temp}/claude", "-c", wait],
                                  stdin=tty, stdout=subprocess.PIPE, text=True,
                                  env=dict(os.environ, REX_BLOCK="block:0a-1", GHOSTTY_SURFACE_ID="0x2a"))
        agent = int(parent.stdout.readline())
        found = live_terminal(dict(detail="Claude", pid=agent))
        os.kill(agent, 15)
        parent.wait()
        os.close(control)
        os.close(tty)
        assert found and (found[0], found[2]) == (("Rex", "block:0a-1") if near == "rex" else ("Ghostty", 42)), found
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
