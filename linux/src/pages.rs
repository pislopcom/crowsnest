use crate::{history, metrics};
use serde_json::{Value, json};
use std::{
    env, fs, io,
    path::{Path, PathBuf},
    process::Command,
};

pub const PAGES: [(&str, &str); 13] = [
    ("overview", "Overview"),
    ("network", "Network"),
    ("cpu", "Processor & Memory"),
    ("storage", "Storage"),
    ("battery", "Battery"),
    ("awake", "Stay Awake"),
    ("agents", "Agents"),
    ("projects", "Projects"),
    ("containers", "Containers"),
    ("ports", "Ports"),
    ("data", "Data Use"),
    ("history", "History"),
    ("bar", "Menu Bar"),
];

pub const AWAKE: &str = "pislop-crowsnest-awake.service";

/// A file in Crowsnest's folder for settings.
pub fn config(name: &str) -> io::Result<PathBuf> {
    let folder = env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| Some(PathBuf::from(env::var_os("HOME")?).join(".config")))
        .ok_or(io::ErrorKind::NotFound)?;
    Ok(folder.join("pislop-crowsnest").join(name))
}
pub fn run(program: &str, args: &[&str]) -> io::Result<String> {
    let out = Command::new(program)
        .args(args)
        .output()
        .map_err(|e| io::Error::other(format!("{program}: {e}")))?;
    if !out.status.success() {
        return Err(io::Error::other(format!(
            "{program}: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        )));
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim_end().into())
}
fn project(path: &Path) -> io::Result<Value> {
    let git = |args: &[&str]| {
        let out = Command::new("git")
            .current_dir(path)
            .args(["--no-optional-locks", "-c", "core.fsmonitor=false"])
            .args(args)
            .output()?;
        if !out.status.success() {
            return Err(io::Error::other("Git could not read this project"));
        }
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    };
    let status = git(&["status", "--porcelain=v2", "--branch", "--show-stash"])?;
    Ok(parse_status(
        path,
        &status,
        !git(&["remote"])?.trim().is_empty(),
    ))
}
fn parse_status(path: &Path, status: &str, has_remote: bool) -> Value {
    let mut flags = vec![];
    let branch = status
        .lines()
        .find_map(|l| l.strip_prefix("# branch.head "))
        .unwrap_or("Unknown branch");
    if status.lines().any(|l| !l.starts_with('#')) {
        flags.push("uncommitted".to_owned())
    }
    if !has_remote {
        flags.push("no remote".into())
    } else if !status.lines().any(|l| l.starts_with("# branch.upstream ")) {
        flags.push("no upstream".into())
    }
    for line in status.lines() {
        if let Some(ab) = line.strip_prefix("# branch.ab +")
            && let Some((ahead, behind)) = ab.split_once(" -")
        {
            if ahead != "0" {
                flags.push(format!("{ahead} ahead"))
            }
            if behind != "0" {
                flags.push(format!("{behind} behind"))
            }
        }
        if let Some(n) = line.strip_prefix("# stash ") {
            flags.push(format!("{n} stashed"))
        }
    }
    if flags.is_empty() {
        flags.push("clean".into())
    }
    json!({"folder":path,"detail":branch,"status":flags.join(", ")})
}
pub fn projects() -> io::Result<Vec<Value>> {
    let mut paths = std::collections::BTreeSet::new();
    let mut rows = vec![];
    // Without the variable, the folders added in the window.
    let roots: Vec<PathBuf> = match env::var_os("CROWSNEST_PROJECTS") {
        Some(roots) => env::split_paths(&roots).collect(),
        None => config("projects.json")
            .and_then(fs::read_to_string)
            .ok()
            .and_then(|text| serde_json::from_str(&text).ok())
            .unwrap_or_default(),
    };
    for root in roots.into_iter().filter(|p| p.is_absolute()) {
        if root.join(".git").exists() {
            paths.insert(root.clone());
        }
        match fs::read_dir(&root) {
            Ok(entries) => {
                for entry in entries.flatten() {
                    if entry.file_type().is_ok_and(|t| t.is_dir())
                        && entry.path().join(".git").exists()
                    {
                        paths.insert(entry.path());
                    }
                }
            }
            Err(e) => {
                rows.push(json!({"folder":root,"detail":e.to_string(),"status":"Unavailable"}))
            }
        }
    }
    for path in paths {
        rows.push(project(&path).unwrap_or_else(
            |e| json!({"folder":path,"detail":e.to_string(),"status":"Unavailable"}),
        ));
    }
    rows.sort_by_key(|r| r["status"] == "clean");
    Ok(rows)
}
fn report(rows: Vec<Value>) -> String {
    rows.iter()
        .map(|r| {
            format!(
                "{}   {}   {}",
                r["detail"].as_str().unwrap_or_default(),
                r["folder"].as_str().unwrap_or_default(),
                r["status"].as_str().unwrap_or_default()
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}
fn stop_timer() -> io::Result<()> {
    let out = Command::new("systemctl")
        .args(["--user", "stop", AWAKE])
        .output()
        .map_err(|e| io::Error::other(format!("systemctl: {e}")))?;
    // 5: there is no such unit, so no timer is running.
    if out.status.success() || out.status.code() == Some(5) {
        return Ok(());
    }
    Err(io::Error::other(format!(
        "systemctl: {}",
        String::from_utf8_lossy(&out.stderr).trim()
    )))
}
/// Starts a timer in place of the last one, or only stops it.
pub fn keep(minutes: Option<u32>) -> io::Result<String> {
    stop_timer()?;
    if let Some(n) = minutes {
        run(
            "systemd-run",
            &[
                "--user",
                "--collect",
                "--unit",
                AWAKE,
                "systemd-inhibit",
                "--what=idle:sleep",
                "--why=Crowsnest",
                "sleep",
                &format!("{n}m"),
            ],
        )?;
        Ok(format!(
            "Requested {n} minutes. Check Stay Awake for active inhibitors."
        ))
    } else {
        Ok("Stopped".into())
    }
}
pub fn show(key: &str) -> io::Result<String> {
    let text = match key {
        "overview" => crate::sample_once()?,
        "network" => format!(
            "{}\n{}",
            run("ip", &["-brief", "address"])?,
            run("ip", &["-s", "link"])?
        ),
        "cpu" => ["-pcpu", "-rss"]
            .iter()
            .map(|sort| {
                run("ps", &["-eo", "pid,comm,pcpu,pmem,rss", "--sort", sort])
                    .map(|s| s.lines().take(11).collect::<Vec<_>>().join("\n"))
            })
            .collect::<io::Result<Vec<_>>>()?
            .join("\n\n"),
        "storage" => run("df", &["-h", "-x", "tmpfs", "-x", "devtmpfs"])?,
        "battery" => metrics::battery(true),
        "awake" => run("systemd-inhibit", &["--list", "--no-pager"])?,
        "agents" => report(crate::agents::list()?),
        "projects" => report(projects()?),
        "containers" => run(
            "docker",
            &[
                "ps",
                "-a",
                "--format",
                "table {{.Names}}\t{{.Status}}\t{{.Ports}}",
            ],
        )?,
        "ports" => run("ss", &["-lntup"])?,
        "bar" => crate::bar::preview()?,
        "data" | "history" => history::show(key == "data")?,
        _ => return Err(io::Error::other("Unknown page. Use --help for the list.")),
    };
    Ok(if text.is_empty() {
        "No entries".into()
    } else {
        text
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn tracking() {
        let status = "# branch.head main\n# branch.upstream origin/main\n# branch.ab +3 -2\n# stash 1\n? new.txt";
        let item = parse_status(Path::new("/sample"), status, true);
        assert_eq!(item["detail"], "main");
        assert_eq!(item["status"], "uncommitted, 3 ahead, 2 behind, 1 stashed");
    }
    #[test]
    fn local_project() {
        let path = env::temp_dir().join(format!("crowsnest-test-{}", std::process::id()));
        fs::create_dir(&path).unwrap();
        assert!(
            Command::new("git")
                .args(["init", "-q"])
                .current_dir(&path)
                .status()
                .unwrap()
                .success()
        );
        assert_eq!(project(&path).unwrap()["status"], "no remote");
        fs::write(path.join("new.txt"), "sample").unwrap();
        assert_eq!(project(&path).unwrap()["status"], "uncommitted, no remote");
        fs::remove_dir_all(path).unwrap();
    }
}
