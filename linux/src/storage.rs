//! Free space, and a scan of what uses the rest.
use crate::{
    details::{bar, row, section},
    metrics::size,
    pages::run,
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashSet},
    fs,
    io::{self, Write},
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    sync::{Condvar, Mutex},
    thread,
    time::{Duration, Instant},
};

pub fn volumes() -> io::Result<Value> {
    let text = run(
        "df",
        &["-l", "-B1", "--output=source,fstype,size,used,avail,target"],
    )?;
    let mut found: BTreeMap<String, (Vec<String>, String, [u64; 3])> = BTreeMap::new();
    for line in text.lines().skip(1) {
        let mut f = line.split_whitespace();
        let (Some(source), Some(kind)) = (f.next(), f.next()) else {
            continue;
        };
        let sizes: Vec<u64> = f.by_ref().take(3).filter_map(|n| n.parse().ok()).collect();
        let target = f.collect::<Vec<_>>().join(" ");
        // Only what is on a disk. A read-only image is always full.
        if !source.starts_with('/') || ["squashfs", "iso9660", "erofs"].contains(&kind) {
            continue;
        }
        if let [total, used, free] = sizes[..] {
            let entry =
                found
                    .entry(source.into())
                    .or_insert((vec![], kind.into(), [total, used, free]));
            entry.0.push(target);
        }
    }
    let mut all: Vec<_> = found.into_iter().collect();
    all.sort_by_key(|(_, (targets, _, [total, ..]))| {
        (!targets.iter().any(|t| t == "/"), std::cmp::Reverse(*total))
    });
    let summary = all.first().map_or(
        "No disks found".into(),
        |(_, (targets, _, [_, _, free]))| {
            format!(
                "{} free on {}",
                size(*free),
                if targets.iter().any(|t| t == "/") {
                    "the system disk"
                } else {
                    &targets[0]
                }
            )
        },
    );
    let rows = all
        .iter()
        .map(|(source, (targets, kind, [total, used, free]))| {
            let about = format!(
                "{kind} on {}  ·  {} used of {}",
                source.trim_start_matches("/dev/"),
                size(*used),
                size(*total)
            );
            // What root keeps for itself isn't free for anybody else.
            let share = *used as f64 / (used + free).max(1) as f64;
            let mut item = bar(
                row(
                    targets.join("  and  "),
                    about,
                    format!("{} free", size(*free)),
                ),
                share,
            );
            if share > 0.9 {
                item["tone"] = "error".into();
            }
            item["go"] =
                json!({"do":"folder","arg":targets[0],"tip":format!("Open {}", targets[0])});
            item
        })
        .collect();
    Ok(json!({"summary":summary,"sections":[section("Disks", "", rows)]}))
}

/// Where other disks are mounted below this folder. The same disk can show at several places.
fn elsewhere(root: &Path, mounts: &str) -> HashSet<PathBuf> {
    let all: Vec<(PathBuf, &str)> = mounts
        .lines()
        .filter_map(|line| {
            let (left, right) = line.split_once(" - ")?;
            let path = left.split(' ').nth(4)?;
            let path = path
                .replace("\\040", " ")
                .replace("\\011", "\t")
                .replace("\\134", "\\");
            Some((path.into(), right.split(' ').nth(1)?))
        })
        .collect();
    let own = all
        .iter()
        .filter(|(p, _)| root.starts_with(p))
        .max_by_key(|(p, _)| p.as_os_str().len());
    let own = own.map_or("", |(_, source)| source);
    let others = all
        .iter()
        .filter(|(p, source)| *source != own && p != root && p.starts_with(root));
    others.map(|(p, _)| p.clone()).collect()
}
#[derive(Default)]
struct Folder {
    name: String,
    parent: usize,
    bytes: u64,
    files: u64,
    largest: Vec<(u64, String)>,
}
#[derive(Default)]
struct Work {
    folders: Vec<Folder>,
    waiting: Vec<(usize, PathBuf)>,
    active: usize,
    /// Folders seen, and files with several names, so each counts once.
    seen: HashSet<(u64, u64)>,
    largest: Vec<(u64, PathBuf)>,
    files: u64,
    bytes: u64,
    failed: u64,
}
const KEEP: usize = 100;
fn keep<T: Ord>(list: &mut Vec<(u64, T)>, slack: usize) {
    if list.len() > slack {
        list.sort_unstable_by(|a, b| b.cmp(a));
        list.truncate(KEEP);
    }
}
fn read(
    path: &Path,
    skip: &HashSet<PathBuf>,
) -> io::Result<(Folder, Vec<(PathBuf, fs::Metadata)>, Vec<fs::Metadata>, u64)> {
    let (mut own, mut inside, mut linked, mut failed) = (Folder::default(), vec![], vec![], 0);
    for entry in fs::read_dir(path)? {
        let Ok((entry, data)) = entry
            .and_then(|e| Ok((e.metadata()?, e)))
            .map(|(d, e)| (e, d))
        else {
            failed += 1;
            continue;
        };
        if data.is_dir() {
            let path = entry.path();
            if !skip.contains(&path) {
                inside.push((path, data));
            }
            continue;
        }
        let bytes = data.blocks() * 512;
        own.files += 1;
        own.bytes += bytes;
        own.largest
            .push((bytes, entry.file_name().to_string_lossy().into_owned()));
        if data.nlink() > 1 {
            linked.push(data);
        }
    }
    keep(&mut own.largest, 0);
    Ok((own, inside, linked, failed))
}
fn worker(work: &Mutex<Work>, ready: &Condvar, skip: &HashSet<PathBuf>) {
    let mut all = work.lock().unwrap();
    loop {
        let Some((at, path)) = all.waiting.pop() else {
            if all.active == 0 {
                ready.notify_all();
                return;
            }
            all = ready.wait(all).unwrap();
            continue;
        };
        all.active += 1;
        drop(all);
        let found = read(&path, skip);
        all = work.lock().unwrap();
        all.active -= 1;
        let Ok((mut own, inside, linked, failed)) = found else {
            all.failed += 1;
            ready.notify_all();
            continue;
        };
        all.failed += failed;
        for data in linked {
            if !all.seen.insert((data.dev(), data.ino())) {
                own.bytes -= data.blocks() * 512;
            }
        }
        for (path, data) in inside {
            if all.seen.insert((data.dev(), data.ino())) {
                let name = path
                    .file_name()
                    .unwrap_or_default()
                    .to_string_lossy()
                    .into_owned();
                let bytes = data.blocks() * 512;
                let new = all.folders.len();
                all.folders.push(Folder {
                    name,
                    parent: at,
                    bytes,
                    ..Folder::default()
                });
                all.waiting.push((new, path));
            }
        }
        all.files += own.files;
        all.bytes += own.bytes;
        all.largest
            .extend(own.largest.iter().map(|(n, name)| (*n, path.join(name))));
        keep(&mut all.largest, 20000);
        let folder = &mut all.folders[at];
        folder.bytes += own.bytes;
        folder.files += own.files;
        folder.largest = own.largest;
        ready.notify_all();
    }
}
/// Prints how far it is twice a second, and then the result.
pub fn scan(path: &str) -> io::Result<()> {
    let start = Instant::now();
    let root = fs::canonicalize(path)?;
    // Without this, a folder that can't be read would look empty.
    fs::read_dir(&root)?;
    let skip = elsewhere(&root, &fs::read_to_string("/proc/self/mountinfo")?);
    let work = Mutex::new(Work {
        folders: vec![Folder {
            name: root.to_string_lossy().into_owned(),
            ..Folder::default()
        }],
        waiting: vec![(0, root.clone())],
        ..Work::default()
    });
    let ready = Condvar::new();
    let threads = thread::available_parallelism()
        .map_or(4, |n| n.get())
        .min(8);
    thread::scope(|scope| -> io::Result<()> {
        let all: Vec<_> = (0..threads)
            .map(|_| scope.spawn(|| worker(&work, &ready, &skip)))
            .collect();
        let mut told = Instant::now();
        while all.iter().any(|t| !t.is_finished()) {
            thread::sleep(Duration::from_millis(20));
            if told.elapsed() > Duration::from_millis(500) {
                told = Instant::now();
                let (files, bytes) = work.lock().map(|w| (w.files, w.bytes)).unwrap();
                // The window closes the pipe when the scan is cancelled.
                if writeln!(
                    io::stdout(),
                    "{}",
                    json!({"files":files,"size":size(bytes)})
                )
                .is_err()
                {
                    std::process::exit(1);
                }
            }
        }
        Ok(())
    })?;
    let mut all = work.into_inner().unwrap();
    all.largest.sort_unstable_by(|a, b| b.cmp(a));
    all.largest.truncate(KEEP);
    let largest: Vec<Value> = all
        .largest
        .iter()
        .map(|(n, p)| json!({"path":p.to_string_lossy(),"bytes":n,"size":size(*n)}))
        .collect();
    let result = json!({"tree":tree(all.folders),"largest":largest,"files":all.files,"failed":all.failed,
        "seconds":(start.elapsed().as_secs_f64() * 10.).round() / 10.});
    writeln!(io::stdout(), "{result}")
}
/// Each folder with its largest contents. What is too small to matter only counts in the total.
fn tree(mut folders: Vec<Folder>) -> Value {
    // A folder always comes after the one it is in.
    for i in (1..folders.len()).rev() {
        let (bytes, files, parent) = (folders[i].bytes, folders[i].files, folders[i].parent);
        folders[parent].bytes += bytes;
        folders[parent].files += files;
    }
    let least = folders[0].bytes / 5000;
    let mut inside: Vec<Vec<(u64, Value)>> = folders.iter().map(|_| vec![]).collect();
    for i in (0..folders.len()).rev() {
        let f = &folders[i];
        if i > 0 && f.bytes < least {
            continue;
        }
        let mut items = std::mem::take(&mut inside[i]);
        let files = f.largest.iter().filter(|(n, _)| *n >= least && *n > 0);
        items.extend(files.map(|(n, name)| (*n, json!({"name":name,"bytes":n,"size":size(*n)}))));
        items.sort_by_key(|(n, _)| std::cmp::Reverse(*n));
        items.truncate(KEEP);
        let rest = f.bytes.saturating_sub(items.iter().map(|(n, _)| n).sum());
        let items: Vec<Value> = items.into_iter().map(|(_, v)| v).collect();
        let node = json!({"name":f.name,"bytes":f.bytes,"size":size(f.bytes),"files":f.files,"inside":items,"rest":size(rest)});
        if i == 0 {
            return node;
        }
        inside[f.parent].push((f.bytes, node));
    }
    Value::Null
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn other_disks() {
        let mounts = "1 0 0:1 /root / rw shared:1 - btrfs /dev/a rw\n2 1 0:1 /home /home rw - btrfs /dev/a rw\n\
            3 1 0:2 / /proc rw - proc proc rw\n4 2 0:3 / /home/me/My\\040disk rw - ext4 /dev/b rw";
        let paths = |root: &str| {
            let mut found: Vec<PathBuf> = elsewhere(Path::new(root), mounts).into_iter().collect();
            found.sort();
            found
        };
        assert_eq!(paths("/"), ["/home/me/My disk", "/proc"].map(PathBuf::from));
        assert!(paths("/home/me/My disk/x").is_empty());
    }
    #[test]
    fn counts_once() {
        let root = std::env::temp_dir().join(format!("crowsnest-scan-{}", std::process::id()));
        fs::create_dir_all(root.join("a/b")).unwrap();
        fs::write(root.join("a/b/big"), vec![1; 300_000]).unwrap();
        fs::hard_link(root.join("a/b/big"), root.join("same")).unwrap();
        fs::write(root.join("a/small"), vec![1; 50_000]).unwrap();
        let work = Mutex::new(Work {
            folders: vec![Folder::default()],
            waiting: vec![(0, root.clone())],
            ..Work::default()
        });
        let ready = Condvar::new();
        thread::scope(|s| {
            for _ in 0..3 {
                s.spawn(|| worker(&work, &ready, &HashSet::new()));
            }
        });
        let all = work.into_inner().unwrap();
        let tree = tree(all.folders);
        fs::remove_dir_all(root).unwrap();
        assert_eq!((all.files, all.failed), (3, 0));
        let bytes = tree["bytes"].as_u64().unwrap();
        assert!((350_000..700_000).contains(&bytes), "{bytes}");
        assert_eq!(tree["files"], 3);
    }
}
