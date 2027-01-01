use std::{
    collections::BTreeMap,
    fs, io,
    path::{Path, PathBuf},
    time::Instant,
};

pub type Traffic = BTreeMap<String, [u64; 2]>;
pub struct Sample {
    time: Instant,
    cpu: [u64; 2],
    memory: u64,
    pub net: Traffic,
    pub battery: String,
}

fn cpu(text: &str) -> Option<[u64; 2]> {
    // Guest time is already counted in user and nice.
    let v = text
        .lines()
        .next()?
        .split_whitespace()
        .skip(1)
        .take(8)
        .map(str::parse::<u64>)
        .collect::<Result<Vec<_>, _>>()
        .ok()?;
    Some([v.iter().sum(), v.get(3)? + v.get(4).unwrap_or(&0)])
}
/// A figure in kB from a file such as /proc/meminfo.
pub fn kb(text: &str, key: &str) -> Option<u64> {
    let line = text.lines().find(|line| line.starts_with(key))?;
    line.split_whitespace().nth(1)?.parse().ok()
}
fn memory(text: &str) -> Option<u64> {
    let total = kb(text, "MemTotal:")?;
    (total.saturating_sub(kb(text, "MemAvailable:")?) * 100).checked_div(total)
}
fn network(text: &str) -> Traffic {
    text.lines()
        .filter_map(|line| {
            let (name, fields) = line.rsplit_once(':')?;
            let name = name.trim();
            if name == "lo" {
                return None;
            }
            let mut fields = fields.split_whitespace();
            Some((
                name.into(),
                [fields.next()?.parse().ok()?, fields.nth(7)?.parse().ok()?],
            ))
        })
        .collect()
}
pub fn delta(old: &Traffic, new: &Traffic) -> Traffic {
    new.iter()
        .filter_map(|(name, current)| {
            let last = old.get(name)?;
            Some((
                name.clone(),
                std::array::from_fn(|i| current[i].saturating_sub(last[i])),
            ))
        })
        .collect()
}
/// The batteries of this computer itself, not those of a mouse or headphones.
pub fn batteries() -> Vec<PathBuf> {
    let read = |path: &Path, key: &str| {
        let text = fs::read_to_string(path.join(key)).unwrap_or_default();
        text.trim().to_owned()
    };
    let mut found: Vec<PathBuf> = fs::read_dir("/sys/class/power_supply")
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.path())
        .filter(|p| {
            read(p, "type") == "Battery"
                && read(p, "scope") != "Device"
                && read(p, "present") != "0"
                && !read(p, "capacity").is_empty()
        })
        .collect();
    found.sort();
    found
}
fn battery() -> String {
    let level = |p: &PathBuf| fs::read_to_string(p.join("capacity")).ok();
    let rows = batteries()
        .iter()
        .filter_map(level)
        .map(|l| format!("BAT {}%", l.trim()))
        .collect::<Vec<_>>();
    rows.join("  ")
}
pub fn size(bytes: u64) -> String {
    if bytes < 1024 {
        return format!("{bytes} B");
    }
    let mut value = bytes as f64;
    for unit in ["B", "KiB", "MiB", "GiB", "TiB"] {
        if value < 1024. || unit == "TiB" {
            return format!("{value:.1} {unit}");
        }
        value /= 1024.;
    }
    unreachable!()
}
pub struct Figures {
    pub cpu: u64,
    pub memory: u64,
    pub down: u64,
    pub up: u64,
}
impl Sample {
    pub fn read() -> io::Result<Self> {
        Ok(Self {
            time: Instant::now(),
            cpu: cpu(&fs::read_to_string("/proc/stat")?).ok_or(io::ErrorKind::InvalidData)?,
            memory: memory(&fs::read_to_string("/proc/meminfo")?)
                .ok_or(io::ErrorKind::InvalidData)?,
            net: network(&fs::read_to_string("/proc/net/dev")?),
            battery: battery(),
        })
    }
    /// Clock ticks of all cores together since then.
    pub fn ticks(&self, last: &Self) -> u64 {
        self.cpu[0].saturating_sub(last.cpu[0])
    }
    pub fn figures(&self, last: &Self, traffic: &Traffic) -> Figures {
        let ticks = self.cpu[0].saturating_sub(last.cpu[0]);
        let busy = ticks.saturating_sub(self.cpu[1].saturating_sub(last.cpu[1]));
        let cpu = (100 * busy).checked_div(ticks).unwrap_or(0);
        let seconds = self.time.duration_since(last.time).as_secs_f64();
        // Prefer physical devices to avoid counting both tunnel and underlying traffic.
        let physical = |name: &str| {
            Path::new("/sys/class/net")
                .join(name)
                .join("device")
                .exists()
        };
        let has_device = traffic.keys().any(|name| physical(name));
        let rate = |i: usize| {
            (traffic
                .iter()
                .filter(|(name, _)| !has_device || physical(name))
                .map(|(_, v)| v[i])
                .sum::<u64>() as f64
                / seconds) as u64
        };
        Figures {
            cpu,
            memory: self.memory,
            down: rate(0),
            up: rate(1),
        }
    }
    pub fn summary(&self, last: &Self, traffic: &Traffic) -> String {
        let f = self.figures(last, traffic);
        format!(
            "CPU {}%   RAM {}%   ↓ {}/s   ↑ {}/s   {}",
            f.cpu,
            f.memory,
            size(f.down),
            size(f.up),
            self.battery
        )
        .trim_end()
        .into()
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn counters() {
        assert_eq!(cpu("cpu  10 5 5 70 10 0 0 0 4 2"), Some([100, 80]));
        assert_eq!(
            memory("MemTotal: 100 kB\nMemFree: 3 kB\nMemAvailable: 32 kB"),
            Some(68)
        );
        assert_eq!(memory("MemTotal: 0\nMemAvailable: 0"), None);
    }
    #[test]
    fn interfaces() {
        let a = network("lo: 1 0 0 0 0 0 0 0 1\n eth0: 20 1 2 3 4 5 6 7 30");
        assert_eq!(a.len(), 1);
        let b = network("eth0: 2 0 0 0 0 0 0 0 50\ntun0: 1 0 0 0 0 0 0 0 2");
        assert_eq!(delta(&a, &b), Traffic::from([("eth0".into(), [0, 20])]));
    }
}
