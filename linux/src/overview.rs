//! The dashboard: what needs attention, and the state of every page at a glance.
use crate::{
    agents, containers,
    details::{self, section},
    history,
    metrics::size,
    ports, storage,
};
use serde_json::{Value, json};
use std::{io, sync::mpsc, thread, time::Duration};

/// Reads in the background. An engine or disk that hangs must not hold up the rest.
fn ask<T: Send + 'static>(
    read: impl FnOnce() -> io::Result<T> + Send + 'static,
) -> impl FnOnce() -> io::Result<T> {
    let (send, receive) = mpsc::channel();
    thread::spawn(move || send.send(read()));
    move || {
        let late = |_| Err(io::Error::other("No answer yet"));
        receive
            .recv_timeout(Duration::from_secs(4))
            .unwrap_or_else(late)
    }
}
fn card(page: &str, value: impl Into<String>, detail: impl Into<String>) -> Value {
    json!({"page":page,"value":value.into(),"detail":detail.into()})
}
fn rows(v: &Value) -> &[Value] {
    v.as_array().map_or(&[], |r| r)
}
fn text<'a>(v: &'a Value, key: &str) -> &'a str {
    v[key].as_str().unwrap_or_default()
}
fn many(n: usize, one: &str) -> String {
    format!("{n} {one}{}", if n == 1 { "" } else { "s" })
}
/// A few names, and how many more there are.
fn names(all: &[&str]) -> String {
    match all.len() {
        0..=2 => all.join(", "),
        n => format!("{}, {} and {} more", all[0], all[1], n - 2),
    }
}
/// Where a card, a line under "Needs attention" or a row leads to.
fn to(mut item: Value, page: &str) -> Value {
    item["go"] = json!({"do":"page","arg":page,"tip":"Show more"});
    item
}

fn container_card(found: &Value, warnings: &mut Vec<Value>) -> Value {
    let all = rows(&found["rows"]);
    let running = all.iter().filter(|r| r["state"] == "running").count();
    let bad = |r: &&Value| {
        text(r, "status").contains("(unhealthy)")
            || ["restarting", "dead"].contains(&text(r, "state"))
    };
    let bad: Vec<&str> = all.iter().filter(bad).map(|r| text(r, "name")).collect();
    let mut item = card(
        "containers",
        format!("{running} running"),
        format!("of {}", many(all.len(), "container")),
    );
    if all.is_empty()
        && let Some(problem) = rows(&found["problems"]).first()
    {
        item = card("containers", "Unavailable", text(problem, "text"));
    }
    if !bad.is_empty() {
        item["tone"] = "warning".into();
        item["detail"] = format!("Trouble with {}", names(&bad)).into();
        warnings.push(details::row(
            format!("{} in trouble", many(bad.len(), "container")),
            names(&bad),
            "",
        ));
        let last = warnings.len() - 1;
        warnings[last] = to(warnings[last].take(), "containers");
    }
    item
}
fn port_card(found: &Value) -> Value {
    let open: Vec<&Value> = rows(&found["rows"])
        .iter()
        .filter(|r| r["section"] == "network")
        .collect();
    let mut numbers: Vec<u64> = open.iter().filter_map(|r| r["port"].as_u64()).collect();
    numbers.dedup();
    let mut programs: Vec<&str> = open.iter().map(|r| text(r, "name")).collect();
    programs.sort();
    programs.dedup();
    let detail = match programs.len() {
        0 => "No other device can connect".into(),
        _ => names(&programs),
    };
    card("ports", format!("{} open", numbers.len()), detail)
}
fn agent_card(all: &[Value]) -> Value {
    let count = |status: &str| all.iter().filter(|a| a["status"] == status).count();
    let waiting = all
        .iter()
        .filter(|a| a["status"] == "Waiting" && !a["pid"].is_null())
        .count();
    let detail = match (waiting, all.len()) {
        (0, 0) => "No recent sessions".into(),
        (0, n) => many(n, "recent session"),
        (n, _) => format!("{n} waiting for you"),
    };
    card("agents", format!("{} working", count("Working")), detail)
}
fn battery_card(warnings: &mut Vec<Value>) -> Option<Value> {
    let found = details::battery_state();
    let figures = rows(&found["figures"]);
    let level = text(figures.first()?, "value");
    let percent: f64 = level.trim_end_matches('%').parse().ok()?;
    let state = text(&figures[0], "detail");
    let left = figures.iter().find(|f| f["label"] == "Time left");
    let detail = match left {
        Some(f) => format!(
            "{} {}",
            text(f, "value"),
            text(f, "detail").split(',').next().unwrap_or_default()
        ),
        None => state.into(),
    };
    let mut item = details::bar(card("battery", level, detail.clone()), percent / 100.);
    if percent <= 20. && state == "Discharging" {
        item["tone"] = "error".into();
        warnings.push(to(
            details::row(format!("Battery at {level}"), detail, ""),
            "battery",
        ));
    }
    Some(item)
}
fn storage_card(found: &Value, warnings: &mut Vec<Value>) -> Value {
    let disks = rows(&found["sections"][0]["rows"]);
    for d in disks.iter().filter(|d| d["tone"] == "error") {
        let title = format!("{} is almost full", text(d, "title"));
        warnings.push(to(details::row(title, text(d, "value"), ""), "storage"));
    }
    let Some(first) = disks.first() else {
        return card("storage", "Unknown", "No disks found");
    };
    let used = text(first, "about")
        .rsplit("  ·  ")
        .next()
        .unwrap_or_default();
    let mut item = details::bar(
        card("storage", text(first, "value"), used),
        first["share"].as_f64().unwrap_or(0.),
    );
    item["tone"] = first["tone"].clone();
    item
}

pub fn page() -> io::Result<Value> {
    let engines = ask(containers::list);
    let disks = ask(storage::volumes);
    let sessions = ask(agents::list);
    let sleep = ask(details::awake);
    // Names of containers come from the same answer, so the engines are only asked once.
    let open = ask(move || {
        let engines = engines();
        let known = engines.as_ref().ok().map(|e| rows(&e["rows"]).to_vec());
        Ok((engines, ports::list(Some(known.unwrap_or_default()))))
    });
    let mut load = details::Load::measure()?;
    let mut warnings = vec![];
    let failed = |page: &str, e: io::Error| card(page, "Unavailable", e.to_string());

    let (engines, open) = open().unwrap_or_else(|e| {
        let text = e.to_string();
        (Err(e), Err(io::Error::other(text)))
    });
    let disks = disks().map_or_else(
        |e| failed("storage", e),
        |d| storage_card(&d, &mut warnings),
    );
    let battery = battery_card(&mut warnings);
    let awake = sleep().map_or_else(
        |e| failed("awake", e),
        |found| {
            let timer = text(&found["figures"][0], "value").to_owned();
            match (
                timer.as_str(),
                text(&found, "summary").starts_with("Another"),
            ) {
                ("Off", false) => card("awake", "Can sleep", "Nothing keeps this computer awake"),
                ("Off", true) => card(
                    "awake",
                    "Awake",
                    format!(
                        "Because of {}",
                        text(&found["sections"][0]["rows"][0], "title")
                    ),
                ),
                (until, _) => card("awake", "Awake", until),
            }
        },
    );
    let sessions = sessions();
    let agents = match &sessions {
        Ok(all) => agent_card(all),
        Err(e) => card("agents", "Unavailable", e.to_string()),
    };
    let engines = match engines {
        Ok(found) => container_card(&found, &mut warnings),
        Err(e) if e.to_string().contains("installed") => card("containers", "None", e.to_string()),
        Err(e) => failed("containers", e),
    };
    let open = open.map_or_else(|e| failed("ports", e), |found| port_card(&found));
    let today = history::today();
    let data = card(
        "data",
        size(today[0] + today[1]),
        format!("today, {} of it uploaded", size(today[1])),
    );
    let memory = details::memory_pressure();
    if memory == "High" {
        let about = "Programs often have to wait for memory. Closing some helps.";
        warnings.push(to(details::row("Memory is tight", about, ""), "cpu"));
    }

    let f = &load.figures;
    let now = [
        format!("{}%   ·   memory {}%", f.cpu, f.memory),
        details::both([f.down, f.up], "/s"),
    ];
    let charts: Vec<Value> = [
        (details::processor_chart(), "cpu", "Processor"),
        (details::network_chart(), "network", "Network"),
    ]
    .into_iter()
    .zip(now)
    .map(|((mut chart, page, title), now)| {
        chart["title"] = title.into();
        chart["value"] = now.into();
        chart["page"] = page.into();
        chart
    })
    .collect();
    let busiest = load.busiest(5).into_iter().map(|r| to(r, "cpu")).collect();
    // Only sessions with a live process, as the others are over.
    let live = sessions.unwrap_or_default();
    let live = live
        .iter()
        .filter(|a| !a["pid"].is_null())
        .take(5)
        .map(|a| {
            let mut item = to(
                details::row(text(a, "name"), text(a, "detail"), text(a, "status")),
                "agents",
            );
            if a["status"] == "Working" {
                item["tone"] = "accent".into();
            }
            item
        });
    let live: Vec<Value> = live.collect();
    let none = if live.is_empty() {
        "No Claude Code or Codex session is open."
    } else {
        ""
    };
    let cards: Vec<Value> = [
        Some(disks),
        battery,
        Some(data),
        Some(awake),
        Some(agents),
        Some(engines),
        Some(open),
    ]
    .into_iter()
    .flatten()
    .collect();
    Ok(json!({"warnings":warnings,"charts":charts,"cards":cards,
        "sections":[section("Busiest programs", "", busiest), section("Agents", none, live)]}))
}
/// For the terminal.
pub fn summary(page: &Value) -> String {
    let mut lines = vec![];
    for w in rows(&page["warnings"]) {
        lines.push(format!("! {}   {}", text(w, "title"), text(w, "about")));
    }
    for c in rows(&page["charts"]) {
        lines.push(format!("{:12} {}", text(c, "title"), text(c, "value")));
    }
    for c in rows(&page["cards"]) {
        let title = crate::pages::PAGES
            .iter()
            .find(|(key, _)| c["page"] == *key);
        lines.push(format!(
            "{:12} {}   {}",
            title.map_or("", |t| t.1),
            text(c, "value"),
            text(c, "detail")
        ));
    }
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cards() {
        let mut warnings = vec![];
        let found = json!({"problems":[],"rows":[
            {"name":"web","state":"running","status":"Up 2 hours (unhealthy)"},
            {"name":"job","state":"exited","status":"Exited (1) 2 days ago"}]});
        let c = container_card(&found, &mut warnings);
        assert_eq!(
            (text(&c, "value"), text(&c, "detail")),
            ("1 running", "Trouble with web")
        );
        // A container that failed days ago is no news.
        assert_eq!(text(&warnings[0], "title"), "1 container in trouble");
        let off = json!({"rows":[],"problems":[{"engine":"Docker","text":"off"}]});
        assert_eq!(
            text(&container_card(&off, &mut warnings), "value"),
            "Unavailable"
        );

        let port = |section: &str, port: u64, name: &str| json!({"section":section,"port":port,"name":name});
        let found = json!({"rows":[port("network", 22, "sshd"), port("network", 53, "a"), port("network", 53, "b"), port("local", 80, "c")]});
        let c = port_card(&found);
        assert_eq!(
            (text(&c, "value"), text(&c, "detail")),
            ("2 open", "a, b and 1 more")
        );

        let c = agent_card(&[
            json!({"status":"Working","pid":1}),
            json!({"status":"Waiting","pid":2}),
            json!({"status":"Waiting"}),
        ]);
        assert_eq!(
            (text(&c, "value"), text(&c, "detail")),
            ("1 working", "1 waiting for you")
        );

        warnings.clear();
        let found = json!({"sections":[{"rows":[
            {"title":"/","about":"ext4 on a  ·  1 GiB used of 2 GiB","value":"1 GiB free","share":0.5},
            {"title":"/data","about":"","value":"0 B free","share":1.0,"tone":"error"}]}]});
        let c = storage_card(&found, &mut warnings);
        assert_eq!(
            (text(&c, "detail"), warnings.len()),
            ("1 GiB used of 2 GiB", 1)
        );
    }
}
