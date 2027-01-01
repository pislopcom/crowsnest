use crate::{
    agents, history,
    metrics::{self, Sample, delta},
    pages,
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    env, fs,
    io::{self, Write},
    os::unix::{fs::MetadataExt, process::CommandExt},
    path::Path,
    process::Command,
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

struct Item {
    key: &'static str,
    title: &'static str,
    about: &'static str,
    word: &'static str,
    icon: &'static str, // Font Awesome
    seconds: u64,       // Between readings in the background. 0: read with the bar itself
}
const fn item(
    key: &'static str,
    title: &'static str,
    about: &'static str,
    word: &'static str,
    icon: &'static str,
    seconds: u64,
) -> Item {
    Item {
        key,
        title,
        about,
        word,
        icon,
        seconds,
    }
}
const ITEMS: [Item; 10] = [
    item("cpu", "Processor", "Load", "CPU", "\u{f2db}", 0),
    item("memory", "Memory", "Used", "RAM", "\u{f538}", 0),
    item("network", "Network", "Download and upload speed", "", "", 0),
    item("battery", "Battery", "Charge", "BAT", "\u{f240}", 0),
    item(
        "storage",
        "Storage",
        "Free space on the root disk",
        "DISK",
        "\u{f0a0}",
        60,
    ),
    item(
        "awake",
        "Stay Awake",
        "Only while Crowsnest’s timer runs",
        "AWAKE",
        "\u{f0f4}",
        5,
    ),
    item(
        "agents",
        "Agents",
        "How many are working",
        "AGENTS",
        "\u{f544}",
        5,
    ),
    item(
        "projects",
        "Projects",
        "How many have loose ends",
        "GIT",
        "\u{f126}",
        300,
    ),
    item(
        "containers",
        "Containers",
        "How many are running",
        "CONTAINERS",
        "\u{f1b2}",
        30,
    ),
    item(
        "ports",
        "Ports",
        "How many are in use",
        "PORTS",
        "\u{f1e6}",
        30,
    ),
];
/// The widest gap in pixels.
const MOST: u64 = 100;
const FIRST: [&str; 4] = ["cpu", "memory", "network", "battery"];
type Values = BTreeMap<&'static str, String>;

/// What the bar shows, in order. Saved by the Menu Bar page as "+cpu", "-memory" and so on.
pub struct Settings {
    items: Vec<(&'static Item, bool)>,
    labels: &'static str,
    speed: &'static str,
    /// Pixels between two figures, and extra ones on both sides of them all.
    gap: u64,
    beside: u64,
}
impl Settings {
    fn parse(text: &str) -> Self {
        let saved: Value = serde_json::from_str(text).unwrap_or_default();
        let pick = |key: &str, options: [&'static str; 3]| {
            options
                .into_iter()
                .find(|o| saved[key] == *o)
                .unwrap_or(options[0])
        };
        let pixels = |key: &str, usual: u64| saved[key].as_u64().map_or(usual, |n| n.min(MOST));
        let mut items: Vec<(&Item, bool)> = vec![];
        let chosen = saved["items"].as_array();
        for entry in chosen.into_iter().flatten().filter_map(Value::as_str) {
            let on = entry.starts_with('+');
            if let Some(item) = ITEMS
                .iter()
                .find(|i| entry.strip_prefix(['+', '-']) == Some(i.key))
                && !items.iter().any(|(i, _)| i.key == item.key)
            {
                items.push((item, on))
            }
        }
        for item in &ITEMS {
            if !items.iter().any(|(i, _)| i.key == item.key) {
                // Up to 0.7.0 the file only had a switch for the battery.
                let on = chosen.is_none()
                    && FIRST.contains(&item.key)
                    && !(item.key == "battery" && saved["battery"] == false);
                items.push((item, on))
            }
        }
        Self {
            items,
            labels: pick("labels", ["words", "icons", "none"]),
            speed: pick("speed", ["full", "compact", "small"]),
            gap: pixels("gap", 24),
            beside: pixels("beside", 0),
        }
    }
    fn on(&self) -> impl Iterator<Item = &'static Item> {
        self.items.iter().filter(|(_, on)| *on).map(|(i, _)| *i)
    }
    /// For Waybar and the window, with gaps in pixels.
    fn markup(&self, values: &Values) -> String {
        // A space of almost no size, made as wide as needed. At the ends, Pango needs something beside it.
        let space = |n: u64| match n {
            0 => String::new(),
            n => format!("<span size='1' letter_spacing='{}'> </span>", n * 1024),
        };
        let edge = if self.beside == 0 { "" } else { "\u{200b}" };
        let beside = space(self.beside);
        // Also between download and upload.
        let text = self.text(values).replace("   ", &space(self.gap));
        format!("{edge}{beside}{text}{beside}{edge}")
    }
    fn text(&self, values: &Values) -> String {
        self.parts(values).join("   ")
    }
    fn parts(&self, values: &Values) -> Vec<String> {
        let parts: Vec<String> = self
            .on()
            .filter_map(|item| {
                let value = values.get(item.key).filter(|v| !v.is_empty())?;
                let label = match self.labels {
                    "words" => item.word,
                    "icons" => item.icon,
                    _ => "",
                };
                Some(format!("{label} {value}").trim().to_owned())
            })
            .collect();
        // Never empty: Waybar would hide it, and there would be nothing left to click.
        if parts.is_empty() {
            return vec!["Crowsnest".into()];
        }
        parts
    }
    fn tooltip(&self, values: &Values) -> String {
        let mut rows: Vec<String> = self
            .on()
            .filter_map(|i| {
                let value = values.get(i.key).filter(|v| !v.is_empty())?;
                Some(format!("{} · {}: {value}", i.title, i.about))
            })
            .collect();
        rows.push("Click to open, right-click for Claude and Codex usage".into());
        rows.join("\n")
    }
}
fn read_settings() -> String {
    pages::config("bar.json")
        .and_then(fs::read_to_string)
        .unwrap_or_default()
}
fn speed(bytes: u64, compact: bool) -> String {
    let text = metrics::size(bytes);
    match text.split_once(' ') {
        Some((number, unit)) if compact => format!("{number}{}", &unit[..1]),
        _ => text + "/s",
    }
}
/// At most four characters, such as 0K, 9.9K, 12K or 1.2M, filled up to always be as wide.
fn small(bytes: u64) -> String {
    let mut value = bytes as f64 / 1024.;
    let mut units = ["K", "M", "G", "T"].into_iter();
    let mut unit = units.next().unwrap_or_default();
    while value >= 999.5 {
        let Some(next) = units.next() else { break };
        (value, unit) = (value / 1024., next);
    }
    let text = match value {
        v if v < 0.05 => format!("0{unit}"),
        v if v < 9.95 => format!("{v:.1}{unit}"),
        v => format!("{v:.0}{unit}"),
    };
    // A space as wide as a digit.
    "\u{2007}".repeat(4_usize.saturating_sub(text.len())) + &text
}
fn quick(last: &Sample, now: &Sample, settings: &Settings) -> Values {
    let f = now.figures(last, &delta(&last.net, &now.net));
    let compact = settings.speed == "compact";
    Values::from([
        ("cpu", format!("{}%", f.cpu)),
        ("memory", format!("{}%", f.memory)),
        (
            "network",
            match settings.speed {
                "small" => format!("↓{} ↑{}", small(f.down), small(f.up)),
                _ => format!("↓ {}   ↑ {}", speed(f.down, compact), speed(f.up, compact)),
            },
        ),
        ("battery", now.battery.replace("BAT ", "")),
    ])
}
fn slow(key: &str) -> io::Result<String> {
    let count = |rows: Vec<Value>, wanted: fn(&Value) -> bool| {
        rows.iter()
            .filter(|r| wanted(&r["status"]))
            .count()
            .to_string()
    };
    Ok(match key {
        "storage" => {
            let free = pages::run("df", &["-B1", "--output=avail", "/"])?;
            let bytes = free.lines().last().and_then(|l| l.trim().parse().ok());
            metrics::size(bytes.ok_or(io::ErrorKind::InvalidData)?)
        }
        // It fails when the timer is off.
        "awake" => pages::run("systemctl", &["--user", "is-active", pages::AWAKE])
            .map_or(String::new(), |_| "on".into()),
        "agents" => count(agents::list()?, |s| s == "Working"),
        "projects" => count(pages::projects()?, |s| s != "clean"),
        "containers" => crate::containers::running()?.to_string(),
        _ => ports(&pages::run("ss", &["-Hlntu"])?).to_string(),
    })
}
fn ports(text: &str) -> usize {
    text.lines()
        .filter_map(|l| l.split_whitespace().nth(4)?.rsplit_once(':'))
        .map(|(_, port)| port)
        .collect::<std::collections::BTreeSet<_>>()
        .len()
}
fn unknown(result: io::Result<String>) -> String {
    result.unwrap_or_else(|_| "–".into())
}

/// For the Menu Bar page.
pub fn describe() -> Value {
    let settings = Settings::parse(&read_settings());
    let items: Vec<Value> = settings
        .items
        .iter()
        .map(|(i, on)| json!({"key":i.key,"title":i.title,"about":i.about,"on":on}))
        .collect();
    let (side, file) = crate::waybar::side().unzip();
    let back = serde_json::from_str::<Value>(&read_settings()).unwrap_or_default()["back"].take();
    json!({"items":items,"labels":settings.labels,"speed":settings.speed,"gap":settings.gap,
        "beside":settings.beside,"most":MOST,"side":side,"file":file,"back":back})
}
/// What the bar shows now.
pub fn preview(markup: bool) -> io::Result<String> {
    let settings = Settings::parse(&read_settings());
    let last = Sample::read()?;
    thread::sleep(Duration::from_millis(500));
    let mut values = quick(&last, &Sample::read()?, &settings);
    for item in settings.on().filter(|i| i.seconds > 0) {
        values.insert(item.key, unknown(slow(item.key)));
    }
    Ok(match markup {
        true => settings.markup(&values),
        false => settings.text(&values),
    })
}
/// Which file a program is: an update puts another one in its place.
fn version(program: &Path) -> Option<(u64, i64)> {
    let data = fs::metadata(program).ok()?;
    Some((data.ino(), data.mtime()))
}
pub fn run() -> io::Result<()> {
    let program = env::current_exe()?;
    let (mine, mut seen) = (version(&program), version(&program));
    let mut recorder = history::Recorder::open()
        .inspect_err(|e| eprintln!("History unavailable: {e}"))
        .ok();
    let mut last = Sample::read()?;
    let mut saved = read_settings();
    let mut found = Values::new();
    // When each figure is due again. None: it is being read, and a program that hangs holds up nothing else.
    let mut due: BTreeMap<&str, Option<Instant>> = BTreeMap::new();
    let (sender, receiver) = mpsc::channel();
    let mut seconds = 1;
    loop {
        // A new choice, or a figure that was still missing, shows within a second.
        for _ in 0..seconds {
            thread::sleep(Duration::from_secs(1));
            let text = read_settings();
            let changed = text != saved;
            saved = text;
            let mut first = false;
            for (item, value) in receiver.try_iter() {
                let item: &'static Item = item;
                first |= found.insert(item.key, value).is_none();
                due.insert(
                    item.key,
                    Some(Instant::now() + Duration::from_secs(item.seconds)),
                );
            }
            if changed || first {
                break;
            }
        }
        seconds = 5;
        let settings = Settings::parse(&saved);
        for item in settings.on().filter(|i| i.seconds > 0) {
            if due
                .get(item.key)
                .is_none_or(|t| t.is_some_and(|t| t <= Instant::now()))
            {
                due.insert(item.key, None);
                let sender = sender.clone();
                thread::spawn(move || sender.send((item, unknown(slow(item.key)))));
            }
        }
        // After an update, go on as the new version. Seen twice, so that it is there completely.
        let installed = version(&program);
        if installed.is_some() && installed != mine && installed == seen {
            let error = Command::new(&program).args(env::args_os().skip(1)).exec();
            eprintln!("The new version didn’t start: {error}");
        }
        seen = installed;
        let now = Sample::read()?;
        if let Some(writer) = &mut recorder
            && let Err(e) = {
                let traffic = delta(&last.net, &now.net);
                writer.record(&traffic, &now.figures(&last, &traffic))
            }
        {
            eprintln!("History write failed: {e}")
        }
        let mut values = quick(&last, &now, &settings);
        values.extend(found.clone());
        writeln!(
            io::stdout().lock(),
            "{}",
            json!({"text":settings.markup(&values),"tooltip":settings.tooltip(&values)})
        )?;
        last = now;
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn on(text: &str) -> Vec<&str> {
        Settings::parse(text).on().map(|i| i.key).collect()
    }
    #[test]
    fn choices() {
        for untouched in ["", "broken", "[]", "{}", r#"{"battery": true}"#] {
            assert_eq!(on(untouched), FIRST);
        }
        assert_eq!(on(r#"{"battery": false}"#), ["cpu", "memory", "network"]);
        let text = r#"{"items": ["+agents", "-cpu", "+cpu", "+nothing", 3, "+memory", "ports"]}"#;
        assert_eq!(on(text), ["agents", "memory"]);
        assert_eq!(Settings::parse(text).items.len(), ITEMS.len());
        assert!(on(r#"{"items": []}"#).is_empty());
    }
    #[test]
    fn texts() {
        let values = Values::from([
            ("agents", "2".into()),
            ("cpu", "7%".into()),
            ("awake", "".into()),
        ]);
        let text = |labels: &str| {
            Settings::parse(
                &json!({"items":["+agents","+awake","+ports","+cpu"],"labels":labels}).to_string(),
            )
            .text(&values)
        };
        assert_eq!(text("words"), "AGENTS 2   CPU 7%");
        assert_eq!(text("icons"), "\u{f544} 2   \u{f2db} 7%");
        assert_eq!(text("none"), "2   7%");
        assert_eq!(
            Settings::parse(r#"{"items":[]}"#).text(&values),
            "Crowsnest"
        );
        let spaced = |gap: u64, beside: u64| {
            let text =
                json!({"items":["+agents","+cpu"],"labels":"none","gap":gap,"beside":beside});
            Settings::parse(&text.to_string()).markup(&values)
        };
        let space = |n| format!("<span size='1' letter_spacing='{n}'> </span>");
        assert_eq!(spaced(0, 0), "27%");
        assert_eq!(spaced(8, 0), format!("2{}7%", space(8192)));
        assert_eq!(
            spaced(0, 1),
            format!("\u{200b}{0}27%{0}\u{200b}", space(1024))
        );
        let network = Values::from([("network", "↓ 1   ↑ 2".into())]);
        let only = Settings::parse(r#"{"items":["+network"],"labels":"none","gap":8}"#);
        assert_eq!(only.markup(&network), format!("↓ 1{}↑ 2", space(8192)));
        assert_eq!(spaced(5000, 0), format!("2{}7%", space(102400)));
        for (bytes, expected) in [
            (0, "\u{2007}\u{2007}0K"),
            (600, "0.6K"),
            (11776, "\u{2007}12K"),
            (1023 * 1024, "1.0M"),
            (999 * 1024, "999K"),
            (10180, "9.9K"),
            (10190, "\u{2007}10K"),
            (300 << 20, "300M"),
            (5 << 30, "5.0G"),
        ] {
            assert_eq!(small(bytes), expected);
        }
        assert_eq!(speed(11776, true), "11.5K");
        assert_eq!(speed(11776, false), "11.5 KiB/s");
        assert_eq!(
            ports(
                "tcp LISTEN 0 1 0.0.0.0:22 0.0.0.0:*\ntcp LISTEN 0 1 [::]:22 [::]:*\nudp UNCONN 0 0 *:53 *:*"
            ),
            2
        );
    }
}
