use crate::{
    details::{self, Kind, both, row, section, ticks, title, top},
    metrics::{self, Figures, Traffic, size},
    pages::run,
};
use chrono::{Datelike, Days, Local, NaiveDate};
use serde::{Serialize, de::DeserializeOwned};
use serde_json::{Value, json};
use std::{collections::BTreeMap, env, fs, io, path::PathBuf};

type DaysLog = BTreeMap<NaiveDate, Traffic>;
/// Free bytes, and the health in percent and charge cycles of the battery.
type Figure = (Option<u64>, Option<f64>, Option<u64>);
type FiguresLog = BTreeMap<NaiveDate, Figure>;
/// Time, processor and memory in percent, and bytes per second down and up.
#[derive(Clone, serde::Deserialize, Serialize)]
pub struct Moment(pub i64, pub u64, pub u64, pub u64, pub u64);
/// How many seconds of moments are kept.
pub const RECENT: i64 = 600;

fn folder() -> io::Result<PathBuf> {
    let state = env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/state")))
        .ok_or(io::ErrorKind::NotFound)?;
    Ok(state.join("pislop-crowsnest"))
}
fn load<T: DeserializeOwned + Default>(path: PathBuf) -> io::Result<T> {
    match fs::read(path) {
        Ok(data) => Ok(serde_json::from_slice(&data)?),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(T::default()),
        Err(e) => Err(e),
    }
}
fn save(path: PathBuf, value: &impl Serialize) -> io::Result<()> {
    let temp = path.with_extension("tmp");
    fs::write(&temp, serde_json::to_vec(value)?)?;
    fs::rename(temp, path)
}
fn traffic() -> io::Result<DaysLog> {
    load(folder()?.join("traffic.json"))
}
/// In memory, and gone after logging out.
fn recent_file() -> Option<PathBuf> {
    Some(PathBuf::from(env::var_os("XDG_RUNTIME_DIR")?).join("pislop-crowsnest-recent.json"))
}
pub fn recent() -> Vec<Moment> {
    recent_file().and_then(|f| load(f).ok()).unwrap_or_default()
}
fn add(log: &mut DaysLog, day: NaiveDate, traffic: &Traffic) {
    let totals = log.entry(day).or_default();
    for (name, [rx, tx]) in traffic {
        let entry = totals.entry(name.clone()).or_default();
        entry[0] += rx;
        entry[1] += tx;
    }
    log.retain(|d, _| *d > day - Days::new(730));
}
fn figures_now() -> Figure {
    let free = run("df", &["-B1", "--output=avail", "/"]).ok();
    let free = free.and_then(|t| t.lines().last()?.trim().parse().ok());
    let battery = metrics::batteries().into_iter().next();
    let number = |key: &str| {
        let text = fs::read_to_string(battery.as_ref()?.join(key)).ok()?;
        text.trim().parse::<f64>().ok().filter(|n| *n > 0.)
    };
    let health = ["energy", "charge"].iter().find_map(|unit| {
        Some(100. * number(&format!("{unit}_full"))? / number(&format!("{unit}_full_design"))?)
    });
    (free, health, number("cycle_count").map(|c| c as u64))
}
pub struct Recorder {
    _lock: fs::File,
    log: DaysLog,
    figures: FiguresLog,
    recent: Vec<Moment>,
    ticks: u32,
}
impl Recorder {
    pub fn open() -> io::Result<Self> {
        let dir = folder()?;
        fs::create_dir_all(&dir)?;
        let lock = fs::File::create(dir.join("writer.lock"))?;
        lock.try_lock()?;
        Ok(Self {
            _lock: lock,
            log: traffic()?,
            figures: load(dir.join("days.json"))?,
            recent: recent(),
            ticks: 0,
        })
    }
    pub fn record(&mut self, traffic: &Traffic, now: &Figures) -> io::Result<()> {
        let (time, today) = (Local::now().timestamp(), Local::now().date_naive());
        add(&mut self.log, today, traffic);
        self.recent
            .push(Moment(time, now.cpu, now.memory, now.down, now.up));
        self.recent.retain(|m| (0..=RECENT).contains(&(time - m.0)));
        if let Some(file) = recent_file() {
            save(file, &self.recent)?;
        }
        self.ticks += 1;
        // Once a minute, and every ten minutes.
        if self.ticks % 12 == 1 {
            save(folder()?.join("traffic.json"), &self.log)?;
        }
        if self.ticks % 120 == 1 {
            self.figures.insert(today, figures_now());
            self.figures.retain(|d, _| *d > today - Days::new(730));
            save(folder()?.join("days.json"), &self.figures)?;
        }
        Ok(())
    }
}

fn overall(traffic: &Traffic) -> [u64; 2] {
    sum(traffic
        .iter()
        .filter(|(name, _)| details::kind(name) == Kind::Hardware)
        .map(|(_, t)| *t))
}
fn sum(all: impl Iterator<Item = [u64; 2]>) -> [u64; 2] {
    all.fold([0, 0], |a, b| [a[0] + b[0], a[1] + b[1]])
}
pub fn today() -> [u64; 2] {
    let log = traffic().unwrap_or_default();
    log.get(&Local::now().date_naive()).map_or([0, 0], overall)
}
fn spans(all: &[(&str, &str)], chosen: &str) -> Value {
    all.iter()
        .map(|(key, title)| json!({"key":key,"title":title,"on":*key == chosen}))
        .collect()
}
/// One bar a day, or a month when there are too many days.
fn bars(
    log: &DaysLog,
    today: NaiveDate,
    days: u64,
    pick: impl Fn(&Traffic) -> [u64; 2],
) -> Vec<(NaiveDate, String, [u64; 2])> {
    let mut found: Vec<(NaiveDate, String, [u64; 2])> = vec![];
    for day in (0..days).rev().map(|n| today - Days::new(n)) {
        let monthly = days > 90;
        let used = log.get(&day).map_or([0, 0], &pick);
        match found.last_mut() {
            Some(last) if monthly && last.0.month() == day.month() => {
                last.2 = sum([last.2, used].into_iter())
            }
            _ => found.push((
                day,
                day.format(if monthly { "%B %Y" } else { "%a %-d %b" })
                    .to_string(),
                used,
            )),
        }
    }
    found
}
fn bar_chart(name: &str, all: &[(NaiveDate, String, [u64; 2])]) -> Value {
    let top = top(all
        .iter()
        .map(|b| b.2[0] + b.2[1])
        .max()
        .unwrap_or(0)
        .max(1024));
    let points: Vec<Value> = all
        .iter()
        .enumerate()
        .map(|(i, (_, label, t))| {
            json!({"x":(i as f64 + 0.5) / all.len() as f64,"values":t,"label":label,"text":both(*t, "")})
        })
        .collect();
    let at = |b: Option<&(NaiveDate, String, [u64; 2])>| b.map_or(String::new(), |b| b.1.clone());
    json!({"title":name,"value":both(sum(all.iter().map(|b| b.2)), ""),"detail":"","kind":"bars",
        "series":["Download", "Upload"],"points":points,"bottom":0,"top":top,"ticks":ticks(top, ""),
        "start":at(all.first()),"end":at(all.last())})
}
pub fn data(span: &str, link: &str) -> io::Result<Value> {
    let options = [
        ("1", "Today"),
        ("7", "7 days"),
        ("30", "30 days"),
        ("365", "1 year"),
    ];
    let span = options
        .iter()
        .find(|(key, _)| *key == span)
        .map_or("1", |(key, _)| key);
    let days: u64 = span.parse().unwrap_or(1);
    let (log, today) = (traffic()?, Local::now().date_naive());
    let mut links = Traffic::new();
    for (_, traffic) in log.range(today - Days::new(days - 1)..=today) {
        for (name, used) in traffic {
            let entry = links.entry(name.clone()).or_default();
            *entry = sum([*entry, *used].into_iter());
        }
    }
    let total = overall(&links);
    let link = if links.contains_key(link) { link } else { "" };
    let item = |name: &str, used: [u64; 2]| {
        let (heading, about) = match name {
            "" => ("Overall".into(), "All network hardware together"),
            n if title(n) == n => (title(n), ""),
            n => (title(n), n),
        };
        let mut r = row(heading, about, both(used, ""));
        r["go"] = json!({"do":"link","arg":name,"tip":"Show in the chart"});
        if name == link {
            r["tone"] = "accent".into();
        }
        r
    };
    let of = |kind: Kind| -> Vec<Value> {
        let mut found: Vec<(&String, &[u64; 2])> = links
            .iter()
            .filter(|(name, t)| details::kind(name) == kind && t[0] + t[1] > 0)
            .collect();
        found.sort_by_key(|(_, t)| std::cmp::Reverse(t[0] + t[1]));
        found.into_iter().map(|(name, t)| item(name, *t)).collect()
    };
    let mut hardware = vec![item("", total)];
    hardware.extend(of(Kind::Hardware));
    let mut sections = vec![section(
        "Network hardware",
        "Choose one to see it in the chart.",
        hardware,
    )];
    for (kind, heading, about) in [
        (
            Kind::Tunnel,
            "Tunnels",
            "This traffic also crosses the hardware above, so it isn’t added to Overall.",
        ),
        (
            Kind::Containers,
            "Container networks",
            "Traffic that stays on this computer, or also counts above.",
        ),
    ] {
        let rows = of(kind);
        if !rows.is_empty() {
            sections.push(section(heading, about, rows));
        }
    }
    let all = bars(&log, today, days, |t| match link {
        "" => overall(t),
        name => t.get(name).copied().unwrap_or_default(),
    });
    let name = if link.is_empty() {
        "Overall".into()
    } else {
        title(link)
    };
    let mut charts = vec![];
    if days > 1 {
        charts.push(bar_chart(&name, &all));
        let most = all
            .iter()
            .map(|b| b.2[0] + b.2[1])
            .max()
            .unwrap_or(0)
            .max(1) as f64;
        let used = all.iter().rev().filter(|b| b.2[0] + b.2[1] > 0);
        let rows = used.map(|(_, label, t)| {
            details::bar(row(label, "", both(*t, "")), (t[0] + t[1]) as f64 / most)
        });
        sections.push(section(
            if days > 90 { "Per month" } else { "Per day" },
            &name,
            rows.collect(),
        ));
    }
    let when = if days == 1 {
        "today".into()
    } else {
        format!("in {days} days")
    };
    Ok(
        json!({"summary":format!("{} {when}", both(total, "")),"spans":spans(&options, span),"charts":charts,
        "sections":sections,"note":"Counted while Crowsnest runs in Waybar, and kept for two years."}),
    )
}
fn line_chart(
    name: &str,
    points: &[(NaiveDate, f64)],
    start: NaiveDate,
    days: u64,
    text: impl Fn(f64) -> String,
) -> Value {
    let (low, high) = points
        .iter()
        .fold((f64::MAX, f64::MIN), |(a, b), p| (a.min(p.1), b.max(p.1)));
    // A flat line should look flat.
    let room = ((high - low) * 0.15).max(high.abs() * 0.02).max(1.);
    let (bottom, top) = ((low - room).max(0.), high + room);
    let shown: Vec<Value> = points
        .iter()
        .map(|(day, v)| {
            let x = (*day - start).num_days() as f64 / (days - 1) as f64;
            json!({"x":x,"values":[v],"label":day.format("%a %-d %b").to_string(),"text":text(*v)})
        })
        .collect();
    let ticks = json!([
        [bottom, text(bottom)],
        [(bottom + top) / 2., text((bottom + top) / 2.)],
        [top, text(top)]
    ]);
    json!({"title":name,"value":points.last().map_or(String::new(), |p| text(p.1)),"detail":"","kind":"line",
        "series":[name],"points":shown,"bottom":bottom,"top":top,"ticks":ticks,
        "start":start.format("%-d %b").to_string(),"end":"Today","gap":1})
}
pub fn days(span: &str) -> io::Result<Value> {
    let options = [("30", "30 days"), ("90", "90 days"), ("365", "1 year")];
    let span = options
        .iter()
        .find(|(key, _)| *key == span)
        .map_or("30", |(key, _)| key);
    let days: u64 = span.parse().unwrap_or(30);
    let (log, today) = (traffic()?, Local::now().date_naive());
    let figures: FiguresLog = load(folder()?.join("days.json"))?;
    let start = today - Days::new(days - 1);
    let pick = |value: fn(&Figure) -> Option<f64>| -> Vec<(NaiveDate, f64)> {
        figures
            .range(start..=today)
            .filter_map(|(d, f)| Some((*d, value(f)?)))
            .collect()
    };
    let (free, health) = (pick(|f| f.0.map(|n| n as f64)), pick(|f| f.1));
    let mut charts = vec![];
    if let Some((first, last)) = free.first().zip(free.last()) {
        let mut chart = line_chart("Free space", &free, start, days, |n| size(n as u64));
        let change = last.1 - first.1;
        if first.0 != last.0 {
            let word = if change < 0. { "less" } else { "more" };
            let since = first.0.format("%-d %b");
            chart["detail"] =
                format!("{} {word} than on {since}", size(change.abs() as u64)).into();
        }
        charts.push(chart);
    }
    charts.push(bar_chart("Data use", &bars(&log, today, days, overall)));
    if !health.is_empty() {
        let mut chart = line_chart("Battery health", &health, start, days, |n| {
            format!("{n:.0}%")
        });
        if let Some(cycles) = figures.values().rev().find_map(|f| f.2) {
            chart["detail"] = format!("{cycles} charge cycles").into();
        }
        charts.push(chart);
    }
    let first = log.keys().chain(figures.keys()).min();
    let summary = first.map_or("Nothing recorded yet".into(), |d| {
        format!("Recorded since {}", d.format("%-d %B %Y"))
    });
    let file = folder()?;
    Ok(
        json!({"summary":summary,"spans":spans(&options, span),"charts":charts,
        "buttons":[{"label":"Show files","do":"folder","arg":file,"tip":"Open the folder with the recorded figures"}],
        "note":"One set of figures a day, kept for two years on this computer. Recorded while Crowsnest runs in Waybar."}),
    )
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn daily_totals() {
        let mut log = DaysLog::new();
        let date = NaiveDate::from_ymd_opt(2026, 1, 1).unwrap();
        let traffic = Traffic::from([("eth0".into(), [10, 20])]);
        for days in [730, 729, 0, 0] {
            add(&mut log, date - Days::new(days), &traffic)
        }
        assert_eq!(log.len(), 2);
        assert_eq!(log[&date]["eth0"], [20, 40]);
        let all = bars(&log, date, 365, overall);
        assert_eq!((all.len(), all.last().unwrap().2), (13, [20, 40]));
        assert_eq!(bars(&log, date, 7, overall).len(), 7);
    }
    #[test]
    fn hardware_only() {
        let all = ["eth9", "wg9", "docker9", "veth9"].map(|name| (name.to_owned(), [1, 2]));
        assert_eq!(overall(&Traffic::from(all)), [1, 2]);
    }
}
