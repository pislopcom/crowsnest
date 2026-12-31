use crate::metrics::{Traffic, size};
use chrono::{Days, Local, NaiveDate};
use std::{collections::BTreeMap, env, fs, io, path::PathBuf};

type DaysLog = BTreeMap<NaiveDate, Traffic>;
fn folder() -> io::Result<PathBuf> {
    let state = env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/state")))
        .ok_or(io::ErrorKind::NotFound)?;
    Ok(state.join("pislop-crowsnest"))
}
fn load() -> io::Result<DaysLog> {
    match fs::read(folder()?.join("traffic.json")) {
        Ok(data) => Ok(serde_json::from_slice(&data)?),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(DaysLog::new()),
        Err(e) => Err(e),
    }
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
pub struct Recorder {
    _lock: fs::File,
    log: DaysLog,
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
            log: load()?,
            ticks: 0,
        })
    }
    pub fn record(&mut self, traffic: &Traffic) -> io::Result<()> {
        add(&mut self.log, Local::now().date_naive(), traffic);
        self.ticks += 1;
        if self.ticks % 12 == 1 {
            let dir = folder()?;
            let temp = dir.join("traffic.tmp");
            fs::write(&temp, serde_json::to_vec(&self.log)?)?;
            fs::rename(temp, dir.join("traffic.json"))?;
        }
        Ok(())
    }
}
pub fn show(today_only: bool) -> io::Result<String> {
    let today = Local::now().date_naive();
    let mut rows = vec![];
    for (day, traffic) in load()?.iter().rev() {
        if today_only && *day != today {
            continue;
        }
        for (name, [rx, tx]) in traffic {
            rows.push(format!(
                "{day}   {name}   ↓ {}   ↑ {}",
                size(*rx),
                size(*tx)
            ))
        }
    }
    Ok(rows.join("\n"))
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
    }
}
