"""Run from linux/. Checks how plan usage is read, with sample replies only."""
import datetime
import sys
from pathlib import Path

sys.argv = ["test", ""]
exec((Path("src") / "usage.py").read_text().split("class Popup(")[0])
utc = datetime.timezone.utc
now = datetime.datetime(2025, 12, 31, 20, tzinfo=utc).timestamp()
stamp = lambda *parts: datetime.datetime(*parts, tzinfo=utc).timestamp()
text = """Current session: 30% used · 2h of 5h · resets Jan 1, 2026, 2:30am (UTC)
Current week (all models): 55.5% used · resets Jan 4 at 12am (UTC)
Current week (Sample): 0% used
Last 24h · 10 requests
"""
assert parse_claude(text, now) == [
    dict(title="5-hour limit", used=0.3, resets=stamp(2026, 1, 1, 2, 30)),
    dict(title="Weekly · all models", used=0.555, resets=stamp(2026, 1, 4)),
    dict(title="Weekly · Sample", used=0, resets=None)]
for reset, expected in [("resets 11pm (UTC)", stamp(2025, 12, 31, 23)), ("resets 3am (UTC)", stamp(2026, 1, 1, 3)),
                        ("resets Jan 2, 4am (Asia/Tokyo)", stamp(2026, 1, 1, 19)),
                        ("resets 3am (No/Where)", None), ("resets Foo 3 at 3am (UTC)", None), ("", None)]:
    assert reset_time(reset, now) == expected, reset
codex = parse_codex({"id": 2, "result": {"rateLimits": {
    "primary": {"usedPercent": 120, "windowDurationMins": 300, "resetsAt": 5}, "secondary": {"usedPercent": 4},
    "planType": "plus"}}})
assert [(r["title"], r["used"], r["resets"]) for r in codex["limits"]] == [
    ("5-hour limit", 1, 5), ("Weekly limit", 0.04, None)] and codex["plan"] == "plus"
assert parse_codex({"error": {"message": "Login required"}})["error"] == "Not signed in to Codex"
assert parse_codex({"result": {}})["error"] == EMPTY
old = dict(plan="plus", version="1.0.0", limits=[1], error=None)
failed = dict(plan=None, version=None, limits=[], error="Codex didn’t answer")
assert merge(failed, old) == old | dict(error=failed["error"])
assert merge(failed | dict(plan="pro"), old)["limits"] == []
assert merge(failed | dict(error="Not signed in to Codex"), old)["limits"] == []
assert [left(s, 0) for s in (0, 61, 7200, 200000)] == ["now", "2m", "2h", "2d"]
assert run("/bin/sleep", ["5"], 0.2) == ""
assert run("/nonexistent", [], 1) is None
