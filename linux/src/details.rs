//! The pages as figures, charts and rows, which the window draws and the terminal prints.
use crate::{
    history,
    metrics::{self, Sample, delta, size},
    pages::{self, run},
};
use chrono::{DateTime, Local};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashMap},
    env, fs, io,
    path::Path,
    thread,
    time::{Duration, Instant},
};

pub fn page(key: &str, span: &str, link: &str) -> Option<io::Result<Value>> {
    Some(match key {
        "overview" => crate::overview::page(),
        "network" => network(),
        "cpu" => processor(),
        "storage" => crate::storage::volumes(),
        "battery" => battery(),
        "awake" => awake(),
        "data" => history::data(span, link),
        "history" => history::days(span),
        _ => return None,
    })
}
pub fn figure(label: &str, value: impl Into<String>, detail: impl Into<String>) -> Value {
    json!({"label":label,"value":value.into(),"detail":detail.into()})
}
pub fn row(title: impl Into<String>, about: impl Into<String>, value: impl Into<String>) -> Value {
    json!({"title":title.into(),"about":about.into(),"value":value.into()})
}
pub fn section(title: &str, about: &str, rows: Vec<Value>) -> Value {
    json!({"title":title,"about":about,"rows":rows})
}
pub fn both(traffic: [u64; 2], end: &str) -> String {
    format!("↓ {}{end}   ↑ {}{end}", size(traffic[0]), size(traffic[1]))
}
/// For the terminal.
pub fn text(page: &Value) -> String {
    let all = |v: &Value| v.as_array().cloned().unwrap_or_default();
    let get = |v: &Value, key: &str| v[key].as_str().unwrap_or_default().to_owned();
    let mut lines = vec![get(page, "summary")];
    for f in all(&page["figures"]) {
        lines.push(format!(
            "{}: {}   {}",
            get(&f, "label"),
            get(&f, "value"),
            get(&f, "detail")
        ));
    }
    for c in all(&page["charts"]) {
        lines.push(format!(
            "{}: {}   {}",
            get(&c, "title"),
            get(&c, "value"),
            get(&c, "detail")
        ));
    }
    for s in all(&page["sections"]) {
        let rows = all(&s["rows"]);
        lines.extend([String::new(), get(&s, "title").to_uppercase()]);
        if rows.is_empty() {
            lines.push(get(&s, "about"));
        }
        let wide = |key: &str| {
            rows.iter()
                .map(|r| get(r, key).chars().count())
                .max()
                .unwrap_or(0)
        };
        let (a, b) = (wide("title"), wide("value"));
        for r in &rows {
            let (title, value, about) = (get(r, "title"), get(r, "value"), get(r, "about"));
            lines.push(format!("{title:a$}   {value:b$}   {about}"));
        }
    }
    let lines: Vec<&str> = lines.iter().map(|l| l.trim_end()).collect();
    lines.join("\n").trim().into()
}

/// A round number at or above this many bytes, for the top of a chart.
pub fn top(most: u64) -> u64 {
    let mut unit = 1;
    while most > unit * 1000 && unit < 1 << 50 {
        unit *= 1024;
    }
    let steps = [1, 2, 5, 10, 20, 50, 100, 200, 500, 1000];
    steps
        .into_iter()
        .map(|s| s * unit)
        .find(|s| *s >= most)
        .unwrap_or(most)
}
pub fn ticks(top: u64, end: &str) -> Value {
    let short = |n: u64| size(n).replace(".0 ", " ") + end;
    json!([[0, "0"], [top / 2, short(top / 2)], [top, short(top)]])
}
/// The last ten minutes, from the bar.
fn recent(
    title: &str,
    names: &[&str],
    show: impl Fn(&history::Moment) -> (Vec<u64>, String),
    percent: bool,
) -> Value {
    let now = Local::now().timestamp();
    let points: Vec<(f64, Vec<u64>, String)> = history::recent()
        .iter()
        .map(|m| {
            let (values, text) = show(m);
            (
                1. - (now - m.0) as f64 / history::RECENT as f64,
                values,
                text,
            )
        })
        .filter(|(x, ..)| (0. ..=1.).contains(x))
        .collect();
    let most = points
        .iter()
        .flat_map(|p| p.1.iter().copied())
        .max()
        .unwrap_or(0);
    let (top, ticks) = match percent {
        true => (100, json!([[0, "0%"], [50, "50%"], [100, "100%"]])),
        false => {
            let top = top(most.max(10 * 1024));
            (top, ticks(top, "/s"))
        }
    };
    let points: Vec<Value> = points
        .into_iter()
        .map(|(x, values, text)| {
            let ago = ((1. - x) * history::RECENT as f64) as i64;
            json!({"x":x,"values":values,"text":text,"label":format!("{}:{:02} ago", ago / 60, ago % 60)})
        })
        .collect();
    json!({"title":title,"value":"","detail":"","kind":"line","series":names,"points":points,
        "bottom":0,"top":top,"ticks":ticks,"start":"10 minutes ago","end":"Now","gap":0.04,
        "empty":"The last 10 minutes show here while Crowsnest runs in Waybar."})
}

// Processor and memory

struct Process {
    parent: u32,
    name: String,
    ticks: u64,
}
fn processes() -> HashMap<u32, Process> {
    fs::read_dir("/proc")
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let pid = e.file_name().to_str()?.parse().ok()?;
            Some((
                pid,
                parse_process(&fs::read_to_string(e.path().join("stat")).ok()?)?,
            ))
        })
        .collect()
}
/// A name can contain spaces and brackets itself.
fn parse_process(stat: &str) -> Option<Process> {
    let (start, rest) = stat.rsplit_once(')')?;
    let fields: Vec<&str> = rest.split_whitespace().collect();
    let number = |i: usize| fields.get(i)?.parse::<u64>().ok();
    Some(Process {
        parent: number(1)? as u32,
        name: start.split_once('(')?.1.into(),
        ticks: number(11)? + number(12)?,
    })
}
/// Helpers of a program count under the name of the process that started them.
fn app(pid: u32, all: &HashMap<u32, Process>, files: &HashMap<u32, std::path::PathBuf>) -> String {
    let mut pid = pid;
    for _ in 0..32 {
        let Some(p) = all.get(&pid) else { break };
        if p.parent == 2 || pid == 2 {
            return "Linux kernel".into();
        }
        match (files.get(&pid), files.get(&p.parent)) {
            (Some(a), Some(b)) if a == b => pid = p.parent,
            _ => break,
        }
    }
    let name = all.get(&pid).map(|p| p.name.clone()).unwrap_or_default();
    // Linux cuts names off after 15 characters.
    let file = files.get(&pid).and_then(|f| f.file_name()?.to_str());
    match file {
        Some(file) if name.len() == 15 && file.starts_with(&name) => file.into(),
        _ => name,
    }
}
pub struct Load {
    /// Share of the whole processor, and bytes of memory.
    apps: Vec<(String, f64, u64)>,
    pub figures: metrics::Figures,
}
impl Load {
    pub fn measure() -> io::Result<Self> {
        let (last, before) = (Sample::read()?, processes());
        thread::sleep(crate::measuring());
        let (now, after) = (Sample::read()?, processes());
        let ticks = now.ticks(&last).max(1) as f64;
        let files: HashMap<u32, std::path::PathBuf> = after
            .keys()
            .filter_map(|pid| Some((*pid, fs::read_link(format!("/proc/{pid}/exe")).ok()?)))
            .collect();
        let mut apps: HashMap<String, (f64, u64)> = HashMap::new();
        for (pid, p) in &after {
            let used = before
                .get(pid)
                .map_or(0, |b| p.ticks.saturating_sub(b.ticks));
            let status = fs::read_to_string(format!("/proc/{pid}/status")).unwrap_or_default();
            let entry = apps.entry(app(*pid, &after, &files)).or_default();
            entry.0 += used as f64 / ticks;
            entry.1 += metrics::kb(&status, "RssAnon:").unwrap_or(0) * 1024;
        }
        Ok(Self {
            apps: apps
                .into_iter()
                .map(|(name, (cpu, ram))| (name, cpu, ram))
                .collect(),
            figures: now.figures(&last, &delta(&last.net, &now.net)),
        })
    }
    pub fn busiest(&mut self, count: usize) -> Vec<Value> {
        self.apps
            .sort_by(|a, b| b.1.total_cmp(&a.1).then(a.0.cmp(&b.0)));
        let most = self.apps.first().map_or(0., |a| a.1).max(0.001);
        let used = self.apps.iter().filter(|a| a.1 >= 0.0005).take(count);
        used.map(|(name, share, _)| {
            bar(row(name, "", format!("{:.1}%", share * 100.)), share / most)
        })
        .collect()
    }
}
pub fn bar(mut row: Value, share: f64) -> Value {
    row["share"] = json!((share * 1000.).round() / 1000.);
    row
}
fn processor() -> io::Result<Value> {
    let mut load = Load::measure()?;
    let info = fs::read_to_string("/proc/meminfo")?;
    let bytes = |key: &str| metrics::kb(&info, key).unwrap_or(0) * 1024;
    let total = bytes("MemTotal:");
    let swapped = bytes("SwapTotal:").saturating_sub(bytes("SwapFree:"));
    let pressure = memory_pressure();
    let cores = thread::available_parallelism().map_or(1, |n| n.get());
    let average = fs::read_to_string("/proc/loadavg")?;
    let busiest = load.busiest(8);
    load.apps.sort_by(|a, b| b.2.cmp(&a.2).then(a.0.cmp(&b.0)));
    let most = load.apps.first().map_or(1, |a| a.2).max(1) as f64;
    let memory = load.apps.iter().filter(|a| a.2 > 0).take(8);
    let memory = memory
        .map(|(name, _, n)| bar(row(name, "", size(*n)), *n as f64 / most))
        .collect();
    Ok(json!({
    "summary":format!("Processor at {}%, memory at {}%", load.figures.cpu, load.figures.memory),
    "figures":[
        figure("Processor", format!("{}%", load.figures.cpu), format!("of {cores} cores")),
        figure("Memory used", size(total.saturating_sub(bytes("MemAvailable:"))), format!("of {}", size(total))),
        figure("Memory pressure", pressure, match swapped {
            0 => "Nothing moved to swap".into(),
            n => format!("{} moved to swap", size(n)),
        }),
        figure("Waiting or running", average.split(' ').next().unwrap_or_default(), "processes on average, last minute"),
    ],
    "charts":[processor_chart()],
    "sections":[
        section("Using the processor most", "Share of the whole computer, measured over a second. Other tools often count per core.", busiest),
        section("Using the most memory", "Memory of their own, without what programs share or what was moved to swap.", memory),
    ]}))
}
pub fn memory_pressure() -> &'static str {
    match pressure(&fs::read_to_string("/proc/pressure/memory").unwrap_or_default()) {
        Some(p) if p < 1. => "Low",
        Some(p) if p < 10. => "Some",
        Some(_) => "High",
        None => "Unknown",
    }
}
pub fn processor_chart() -> Value {
    let show = |m: &history::Moment| {
        (
            vec![m.1, m.2],
            format!("Processor {}%   Memory {}%", m.1, m.2),
        )
    };
    recent("Last 10 minutes", &["Processor", "Memory"], show, true)
}
pub fn network_chart() -> Value {
    let show = |m: &history::Moment| (vec![m.3, m.4], both([m.3, m.4], "/s"));
    recent("Last 10 minutes", &["Download", "Upload"], show, false)
}
/// The share of time in the last minute that something had to wait for memory.
fn pressure(text: &str) -> Option<f64> {
    let line = text.lines().find(|l| l.starts_with("some"))?;
    line.split_once("avg60=")?.1.split(' ').next()?.parse().ok()
}

// Battery

/// Level, power, time left and health, without the programs.
pub fn battery_state() -> Value {
    let mut figures = vec![];
    let mut details = vec![];
    let mut summary = String::new();
    for path in metrics::batteries() {
        let read = |key: &str| {
            let text = fs::read_to_string(path.join(key)).unwrap_or_default();
            text.trim().to_owned()
        };
        let number = |key: &str| read(key).parse::<f64>().ok();
        let (level, status) = (read("capacity"), read("status"));
        let name = path
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned();
        let volts = number("voltage_now").map(|v| v / 1e6);
        let watts = number("power_now")
            .map(|w| w / 1e6)
            .or_else(|| Some(number("current_now")? / 1e6 * volts?))
            .map(f64::abs);
        // Some drivers count energy, others charge.
        let hours = |key: &str| {
            let charge = || Some(number(&format!("charge_{key}"))? * volts?);
            Some(number(&format!("energy_{key}")).or_else(charge)? / 1e6)
        };
        let health = ["energy", "charge"].iter().find_map(|unit| {
            let design = number(&format!("{unit}_full_design")).filter(|d| *d > 0.)?;
            Some(100. * number(&format!("{unit}_full"))? / design)
        });
        let left = remaining(&status, hours("now"), hours("full"), watts);
        let state = match status.as_str() {
            "Not charging" => "Plugged in, not charging".into(),
            "" | "Unknown" => "State unknown".into(),
            s => s.to_owned(),
        };
        if !figures.is_empty() {
            details.push(row(&name, state, format!("{level}%")));
            continue;
        }
        summary = format!("{level}% · {state}");
        figures.push(figure("Level", format!("{level}%"), state));
        figures.push(figure(
            "Power",
            watts.map_or("Unknown".into(), |w| format!("{w:.1} W")),
            match status.as_str() {
                "Discharging" => "used now",
                "Charging" => "into the battery",
                _ => "The battery isn’t in use",
            },
        ));
        if let Some(minutes) = left {
            let what = if status == "Charging" {
                "until full"
            } else {
                "until empty"
            };
            figures.push(figure(
                "Time left",
                duration(minutes),
                format!("{what}, at this rate"),
            ));
        }
        if let Some(h) = health {
            let cycles = number("cycle_count").filter(|c| *c > 0.);
            let cycles = cycles.map_or("of its first capacity".into(), |c| {
                format!("{c} charge cycles")
            });
            figures.push(figure("Health", format!("{h:.0}%"), cycles));
        }
        if let (Some(full), Some(design)) = (hours("full"), hours("full_design")) {
            details.push(row(
                "Holds when full",
                format!("{design:.1} Wh when new"),
                format!("{full:.1} Wh"),
            ));
        }
        if let Some(limit) = number("charge_control_end_threshold").filter(|l| *l > 0.) {
            details.push(row("Charges up to", "", format!("{limit}%")));
        }
        if let Some(t) = number("temp") {
            details.push(row("Temperature", "", format!("{:.0} °C", t / 10.)));
        }
    }
    json!({"summary":summary,"figures":figures,"sections":[section("Battery", "", details)]})
}
fn battery() -> io::Result<Value> {
    let mut page = battery_state();
    if page["figures"][0].is_null() {
        let none = "Linux reports no battery in this computer.";
        return Ok(json!({"summary":"No battery","sections":[section("Battery", none, vec![])]}));
    }
    let about = "Programs that keep the processor busy usually cost the most energy. Linux doesn’t measure energy per program.";
    let busiest = section(
        "Using the processor most",
        about,
        Load::measure()?.busiest(6),
    );
    if let Some(sections) = page["sections"].as_array_mut() {
        sections.push(busiest);
    }
    Ok(page)
}
/// Minutes until empty or full.
fn remaining(status: &str, now: Option<f64>, full: Option<f64>, watts: Option<f64>) -> Option<u64> {
    let watts = watts.filter(|w| *w > 0.1)?;
    let hours = match status {
        "Discharging" => now? / watts,
        "Charging" => (full? - now?).max(0.) / watts,
        _ => return None,
    };
    Some((hours * 60.) as u64).filter(|m| *m > 0 && *m < 6000)
}
fn duration(minutes: u64) -> String {
    match (minutes / 60, minutes % 60) {
        (0, m) => format!("{m} min"),
        (h, 0) => format!("{h} h"),
        (h, m) => format!("{h} h {m} min"),
    }
}

// Stay Awake

/// When Crowsnest's timer ends, in words. Nothing while it is off.
fn timer() -> io::Result<Option<String>> {
    let text = run(
        "systemctl",
        &[
            "--user",
            "show",
            "--timestamp=unix",
            "-p",
            "ActiveState,ActiveEnterTimestamp,Description",
            pages::AWAKE,
        ],
    )?;
    let get = |key: &str| {
        text.lines()
            .find_map(|l| l.strip_prefix(key))
            .unwrap_or_default()
    };
    if get("ActiveState=") != "active" {
        return Ok(None);
    }
    let started = get("ActiveEnterTimestamp=@").parse::<i64>().ok();
    let kind = get("Description=").rsplit(' ').next().unwrap_or_default();
    Ok(Some(match (kind, kind.parse::<i64>().ok(), started) {
        ("agents", ..) => "Until no agent is working".into(),
        ("forever", ..) => "Until you turn it off".into(),
        (_, Some(minutes), Some(started)) => {
            let end = DateTime::from_timestamp(started + minutes * 60, 0).unwrap_or_default();
            format!("Until {}", end.with_timezone(&Local).format("%H:%M"))
        }
        _ => "On".into(),
    }))
}
pub fn awake() -> io::Result<Value> {
    let found: Vec<Value> = serde_json::from_str(&run(
        "systemd-inhibit",
        &["--list", "--no-pager", "--json=short"],
    )?)?;
    let (mut holding, mut brief) = (vec![], vec![]);
    for i in &found {
        let text = |key: &str| i[key].as_str().unwrap_or_default();
        let what: Vec<&str> = text("what").split(':').collect();
        let words: Vec<&str> = what.iter().map(|w| stops(w)).collect();
        let item = row(
            text("who"),
            format!("{}  ·  {}", text("why"), text("comm")),
            words.join(", "),
        );
        match text("mode") {
            "delay" => brief.push(item),
            _ => holding.push((!what.iter().any(|w| ["idle", "sleep"].contains(w)), item)),
        }
    }
    let awake = holding.iter().any(|(other, _)| !other);
    holding.sort_by_key(|(other, _)| *other);
    let timer = timer().unwrap_or(None);
    let mut buttons: Vec<Value> = [("30 minutes", "30"), ("1 hour", "60"), ("2 hours", "120"), ("4 hours", "240")]
        .iter()
        .map(|(label, arg)| json!({"label":label,"do":"awake","arg":arg,"tip":format!("Keep this computer awake for {label}")}))
        .collect();
    buttons.extend([
        json!({"label":"While agents work","do":"awake","arg":"agents","tip":"Ends 30 seconds after the last Claude Code or Codex session is done"}),
        json!({"label":"Until turned off","do":"awake","arg":"forever","tip":"Keep this computer awake until you turn it off or log out"}),
    ]);
    if timer.is_some() {
        buttons.push(json!({"label":"Turn off","do":"awake","arg":"stop","tip":"Stop Crowsnest’s timer","style":"destructive-action"}));
    }
    let summary = match (&timer, awake) {
        (Some(_), _) => "Crowsnest keeps this computer awake",
        (None, true) => "Another program keeps this computer awake",
        (None, false) => "This computer can go to sleep",
    };
    Ok(json!({
    "summary":summary,
    "figures":[figure("Crowsnest", timer.unwrap_or("Off".into()), "Closing the lid can still put it to sleep")],
    "buttons":buttons,
    "sections":[
        section("Keeping it awake", if holding.is_empty() { "Nothing holds back sleep right now." } else { "" },
            holding.into_iter().map(|(_, item)| item).collect()),
        section("Asking for a moment first", "These only finish something before sleep or shutdown.", brief),
    ]}))
}
fn stops(what: &str) -> &str {
    match what {
        "sleep" => "Sleep",
        "idle" => "Going idle",
        "shutdown" => "Shutdown",
        "handle-lid-switch" => "Closing the lid",
        "handle-power-key" => "Power button",
        "handle-suspend-key" => "Sleep button",
        "handle-hibernate-key" => "Hibernate button",
        "handle-reboot-key" => "Restart button",
        other => other,
    }
}
/// Runs until no agent has been working for 30 seconds.
pub fn wait_for_agents() {
    let mut quiet = Instant::now();
    while quiet.elapsed() < Duration::from_secs(30) {
        let agents = crate::agents::list().unwrap_or_default();
        if agents.iter().any(|a| a["status"] == "Working") {
            quiet = Instant::now();
        }
        thread::sleep(Duration::from_secs(5));
    }
}

// Network

#[derive(Debug, PartialEq, Clone, Copy)]
pub enum Kind {
    Hardware,
    Tunnel,
    Containers,
    /// Counted elsewhere already, such as one end of a container's cable.
    Part,
}
/// Goes by the name, as the log also has interfaces that are gone.
pub fn kind(name: &str) -> Kind {
    let starts = |all: &[&str]| all.iter().any(|s| name.starts_with(s));
    if starts(&["veth", "vnet", "bond", "team"]) || name == "lo" || name.contains('.') {
        return Kind::Part;
    }
    if starts(&[
        "br-", "docker", "podman", "cni", "virbr", "flannel", "lxc", "lxd", "incus",
    ]) {
        return Kind::Containers;
    }
    if starts(&["en", "eth", "wl", "ww", "usb", "ib"])
        || Path::new("/sys/class/net")
            .join(name)
            .join("device")
            .exists()
    {
        return Kind::Hardware;
    }
    match name.strip_prefix("br") {
        Some(rest) if rest.parse::<u16>().is_ok() => Kind::Part,
        _ => Kind::Tunnel,
    }
}
pub fn title(name: &str) -> String {
    match name {
        n if n.starts_with("wl") => "Wi-Fi",
        n if n.starts_with("ww") => "Mobile network",
        n if n.starts_with("en") || n.starts_with("eth") => "Ethernet",
        n => n,
    }
    .into()
}
/// Bytes received and sent by each open TCP connection, with its program.
fn connections() -> HashMap<String, (String, [u64; 2])> {
    let text = run("ss", &["-Htinpe", "state", "established"]).unwrap_or_default();
    parse_connections(&text)
}
fn parse_connections(text: &str) -> HashMap<String, (String, [u64; 2])> {
    let lines: Vec<&str> = text.lines().collect();
    lines
        .chunks(2)
        .filter_map(|pair| {
            let [head, info] = pair else { return None };
            let ends: Vec<&str> = head.split_whitespace().skip(2).take(2).collect();
            let local = |a: &str| {
                a.starts_with("127.") || a.starts_with("[::1]") || a.starts_with("[::ffff:127.")
            };
            if ends.iter().any(|a| local(a)) {
                return None;
            }
            let name = head
                .split_once("users:((\"")
                .and_then(|(_, rest)| Some(rest.split_once('"')?.0.to_owned()))
                .or_else(|| {
                    let group = head.split_once(" cgroup:")?.1.split_whitespace().next()?;
                    Some(crate::ports::unit(group)?.replace("\\x2d", "-"))
                })
                .unwrap_or("Unknown program".into());
            let count = |key: &str| {
                let field = info.split_whitespace().find_map(|f| f.strip_prefix(key));
                field.and_then(|n| n.parse().ok()).unwrap_or(0)
            };
            Some((
                ends.join(" "),
                (name, [count("bytes_received:"), count("bytes_acked:")]),
            ))
        })
        .collect()
}
/// The fields of a line of `nmcli -t`, where \: is a colon.
fn fields(line: &str) -> Vec<String> {
    let line = line.replace("\\:", "\u{0}");
    line.split(':')
        .map(|f| f.replace('\u{0}', ":").replace("\\\\", "\\"))
        .collect()
}
fn network() -> io::Result<Value> {
    let (last, before, start) = (Sample::read()?, connections(), Instant::now());
    // The slow questions are asked while the second passes.
    let (links, route, router, saved, mullvad) = thread::scope(|s| {
        let json = |program: &'static str, args: &'static [&str]| {
            s.spawn(move || {
                let text = run(program, args).unwrap_or_default();
                serde_json::from_str::<Value>(&text).unwrap_or_default()
            })
        };
        let links = json("ip", &["-j", "addr"]);
        // This only looks up the route. Nothing is sent.
        let route = json("ip", &["-j", "route", "get", "1.1.1.1"]);
        let router = json("ip", &["-j", "route", "show", "default"]);
        let mullvad = json("mullvad", &["status", "--json"]);
        let saved = s.spawn(|| {
            run(
                "nmcli",
                &["-t", "-f", "NAME,TYPE,DEVICE", "connection", "show"],
            )
            .unwrap_or_default()
        });
        thread::sleep(crate::measuring());
        let get = |t: thread::ScopedJoinHandle<Value>| t.join().unwrap_or_default();
        (
            get(links),
            get(route),
            get(router),
            saved.join().unwrap_or_default(),
            get(mullvad),
        )
    });
    let (now, after) = (Sample::read()?, connections());
    let seconds = start.elapsed().as_secs_f64();
    let rate = |t: [u64; 2]| t.map(|n| (n as f64 / seconds) as u64);
    let traffic = delta(&last.net, &now.net);
    let figures = now.figures(&last, &traffic);
    let used = route[0]["dev"].as_str().unwrap_or_default();
    let saved: Vec<Vec<String>> = saved.lines().map(fields).filter(|f| f.len() == 3).collect();

    let (mut hardware, mut tunnels, mut containers, mut addresses) =
        (vec![], vec![], vec![], vec![]);
    for link in links.as_array().into_iter().flatten() {
        let name = link["ifname"].as_str().unwrap_or_default();
        let kind = kind(name);
        let known: Vec<(&str, &str)> = link["addr_info"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|a| a["scope"] == "global" && a["deprecated"] != true)
            .filter_map(|a| Some((a["local"].as_str()?, a["family"].as_str()?)))
            .collect();
        let speed = both(rate(traffic.get(name).copied().unwrap_or_default()), "/s");
        let called = saved
            .iter()
            .find(|f| f[2] == name && f[0] != name)
            .map(|f| f[0].as_str());
        let on = !known.is_empty();
        match kind {
            Kind::Hardware => {
                let about = [Some(name), called, (name == used).then_some("In use")];
                let about: Vec<&str> = about.into_iter().flatten().collect();
                hardware.push(row(
                    title(name),
                    about.join("  ·  "),
                    if on { speed } else { "Not connected".into() },
                ));
            }
            Kind::Tunnel => {
                let place =
                    (mullvad["details"]["endpoint"]["tunnel_interface"] == name).then(|| {
                        let at = &mullvad["details"]["location"];
                        format!(
                            "{}, {}",
                            at["city"].as_str().unwrap_or("Unknown"),
                            at["country"].as_str().unwrap_or("unknown")
                        )
                    });
                let state = match (on, name == used) {
                    (_, true) => "Internet traffic goes through it",
                    (true, _) => "Up, but not the way to the internet",
                    _ => "Has no address",
                };
                let about: Vec<&str> = [Some(state), called, place.as_deref()]
                    .into_iter()
                    .flatten()
                    .collect();
                tunnels.push(row(name, about.join("  ·  "), speed));
            }
            Kind::Containers => containers.push(row(name, "", speed)),
            Kind::Part => continue,
        }
        if kind != Kind::Containers {
            for (address, family) in known.into_iter().take(4) {
                let label = if family == "inet" { "IPv4" } else { "IPv6" };
                addresses.push(copied(row(
                    address,
                    format!("{label}  ·  {} ({name})", title(name))
                        .replace(&format!("{name} ({name})"), name),
                    "",
                )));
            }
        }
    }
    for f in saved
        .iter()
        .filter(|f| f[2].is_empty() && ["vpn", "wireguard"].contains(&f[1].as_str()))
    {
        tunnels.push(row(&f[0], "Set up, but not connected", ""));
    }
    for r in router.as_array().into_iter().flatten().take(2) {
        if let (Some(address), Some(name)) = (r["gateway"].as_str(), r["dev"].as_str()) {
            addresses.push(copied(row(
                address,
                format!("Router  ·  {}", title(name)),
                "",
            )));
        }
    }
    match mullvad["details"]["location"]["ipv4"]
        .as_str()
        .filter(|_| mullvad["state"] == "connected")
    {
        Some(address) => addresses.push(copied(row(address, "Public  ·  Reported by Mullvad", ""))),
        None => {
            let mut public = row("Public address", "What websites see", "");
            public["buttons"] = json!([{"label":"Look up","do":"public","arg":"","tip":"Asks api.ipify.org, which sees your public address"}]);
            addresses.push(public);
        }
    }
    let mut apps: BTreeMap<&str, [u64; 2]> = BTreeMap::new();
    for (ends, (name, bytes)) in &after {
        // A new connection moved all its bytes in this second, more or less.
        let old = before.get(ends).map_or([0, 0], |b| b.1);
        let entry = apps.entry(name).or_default();
        for i in 0..2 {
            entry[i] += bytes[i].saturating_sub(old[i]);
        }
    }
    let mut apps: Vec<(&str, [u64; 2])> = apps.into_iter().map(|(n, t)| (n, rate(t))).collect();
    apps.retain(|(_, t)| t[0] + t[1] > 0);
    apps.sort_by_key(|(name, t)| (std::cmp::Reverse(t[0] + t[1]), *name));
    let most = apps.first().map_or(1, |(_, t)| t[0] + t[1]) as f64;
    let apps = apps
        .iter()
        .take(8)
        .map(|(n, t)| bar(row(*n, "", both(*t, "/s")), (t[0] + t[1]) as f64 / most))
        .collect();
    let today = history::today();
    let mut sections = vec![
        section("Connections", "", hardware),
        section(
            "Tunnels",
            if tunnels.is_empty() {
                "No VPN or other tunnel."
            } else {
                ""
            },
            tunnels,
        ),
        section("Addresses", "", addresses),
        section(
            "Busiest apps",
            "TCP connections only, measured over a second. Video calls and many browser pages use UDP, which Linux doesn’t count per app.",
            apps,
        ),
    ];
    if !containers.is_empty() {
        sections.push(section(
            "Container networks",
            "Traffic between this computer and its containers.",
            containers,
        ));
    }
    Ok(json!({
        "summary":match used {
            "" => "Not connected to the internet".into(),
            name => format!("Connected through {}", title(name)),
        },
        "figures":[
            figure("Download", size(figures.down) + "/s", format!("{} today", size(today[0]))),
            figure("Upload", size(figures.up) + "/s", format!("{} today", size(today[1]))),
        ],
        "charts":[network_chart()],
        "sections":sections}))
}
fn copied(mut row: Value) -> Value {
    row["buttons"] =
        json!([{"icon":"edit-copy","label":"Copy","do":"copy","arg":row["title"],"tip":"Copy"}]);
    row
}
/// The command that keeps the computer awake: for some minutes, for agents, or until it is stopped.
pub fn holder(what: &str) -> io::Result<Vec<String>> {
    Ok(match what {
        "forever" => vec!["sleep".into(), "infinity".into()],
        "agents" => vec![
            env::current_exe()?.to_string_lossy().into_owned(),
            "--wait-for-agents".into(),
        ],
        minutes => {
            let n: u32 = minutes.parse().map_err(|_| io::ErrorKind::InvalidInput)?;
            vec!["sleep".into(), format!("{n}m")]
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn process_names() {
        let p = parse_process("12 (a (b) c) S 7 1 1 0 -1 0 0 0 0 0 30 12 0 0 20").unwrap();
        assert_eq!((p.parent, p.name.as_str(), p.ticks), (7, "a (b) c", 42));
        let process = |parent, name: &str| Process {
            parent,
            name: name.into(),
            ticks: 0,
        };
        let all = HashMap::from([
            (1, process(0, "init")),
            (2, process(0, "kthreadd")),
            (3, process(2, "worker")),
            (10, process(1, "browser")),
            (11, process(10, "tab")),
            (12, process(11, "shell")),
        ]);
        let files = [(10, "/browser"), (11, "/browser"), (12, "/shell")];
        let files = files.map(|(pid, path)| (pid, path.into())).into();
        assert_eq!(
            [3, 10, 11, 12].map(|pid| app(pid, &all, &files)),
            ["Linux kernel", "browser", "browser", "shell"]
        );
    }
    #[test]
    fn interfaces() {
        for (name, expected) in [
            ("wlan9", Kind::Hardware),
            ("enp9s0", Kind::Hardware),
            ("wg9", Kind::Tunnel),
            ("br-0a1b", Kind::Containers),
            ("veth9", Kind::Part),
            ("br9", Kind::Part),
            ("eth0.5", Kind::Part),
        ] {
            assert_eq!(kind(name), expected, "{name}");
        }
    }
    #[test]
    fn traffic_per_program() {
        let text = "0 0 192.0.2.5:5 198.51.100.1:443 users:((\"my app\",pid=1,fd=2)) ino:1\n\t cubic bytes_sent:9 bytes_acked:7 bytes_received:5\n\
            0 0 127.0.0.1:5 127.0.0.1:6 ino:1\n\t cubic bytes_acked:7\n\
            0 0 192.0.2.5:6 198.51.100.1:22 ino:1 cgroup:/system.slice/a\\x2db.service <->\n\t cubic bytes_acked:3";
        let found = parse_connections(text);
        assert_eq!(found.len(), 2);
        assert_eq!(
            found["192.0.2.5:5 198.51.100.1:443"],
            ("my app".into(), [5, 7])
        );
        assert_eq!(found["192.0.2.5:6 198.51.100.1:22"], ("a-b".into(), [0, 3]));
    }
    #[test]
    fn words() {
        assert_eq!(fields(r"My\: net:wifi:wlan0"), ["My: net", "wifi", "wlan0"]);
        assert_eq!(
            remaining("Discharging", Some(30.), Some(60.), Some(10.)),
            Some(180)
        );
        assert_eq!(
            remaining("Charging", Some(30.), Some(60.), Some(20.)),
            Some(90)
        );
        assert_eq!(remaining("Full", Some(60.), Some(60.), Some(0.)), None);
        assert_eq!([45, 120, 125].map(duration), ["45 min", "2 h", "2 h 5 min"]);
        assert_eq!(
            pressure("some avg10=0.00 avg60=2.50 avg300=0.00 total=1\nfull avg60=1.00"),
            Some(2.5)
        );
        assert_eq!(
            [0, 900, 1024, 1500 * 1024, 300 * 1024 * 1024].map(top),
            [1, 1000, 1024, 2 << 20, 500 << 20]
        );
        assert!(holder("x").is_err());
    }
}
