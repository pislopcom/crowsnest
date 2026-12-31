use crate::{history, metrics};
use std::{env, fs, io, path::Path, process::Command};

pub const PAGES: [(&str, &str); 12] = [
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
];

fn run(program: &str, args: &[&str]) -> io::Result<String> {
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
fn project(path: &Path) -> io::Result<String> {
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
    let mut flags = vec![];
    if status.lines().any(|l| !l.starts_with('#')) {
        flags.push("uncommitted".to_owned())
    }
    if git(&["remote"])?.trim().is_empty() {
        flags.push("no remote".into())
    } else if !status.contains("# branch.upstream ") {
        flags.push("no upstream".into())
    }
    for line in status.lines() {
        if let Some(ab) = line.strip_prefix("# branch.ab +")
            && let Some((ahead, _)) = ab.split_once(' ')
            && ahead != "0"
        {
            flags.push(format!("{ahead} ahead"))
        }
        if let Some(n) = line.strip_prefix("# stash ") {
            flags.push(format!("{n} stashed"))
        }
    }
    if flags.is_empty() {
        flags.push("clean".into())
    }
    Ok(flags.join(", "))
}
fn projects() -> io::Result<String> {
    let mut rows = vec![];
    let roots = env::var_os("CROWSNEST_PROJECTS").ok_or_else(|| {
        io::Error::other("Set CROWSNEST_PROJECTS to trusted folders separated by a colon")
    })?;
    for root in env::split_paths(&roots).filter(|p| p.is_absolute()) {
        let children = fs::read_dir(&root)?
            .flatten()
            .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
            .map(|e| e.path());
        for path in std::iter::once(root).chain(children) {
            if path.join(".git").exists() {
                rows.push(format!(
                    "{}   {}",
                    path.display(),
                    project(&path).unwrap_or_else(|e| e.to_string())
                ))
            }
        }
    }
    rows.sort();
    rows.dedup();
    Ok(rows.join("\n"))
}
pub fn keep(minutes: Option<u32>) -> io::Result<String> {
    let unit = "pislop-crowsnest-awake.service";
    if let Some(n) = minutes {
        run(
            "systemd-run",
            &[
                "--user",
                "--collect",
                "--unit",
                unit,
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
        run("systemctl", &["--user", "stop", unit])?;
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
        "agents" => run(
            "ps",
            &["-u", &run("id", &["-u"])?, "-o", "pid=,comm=,etime=,stat="],
        )?
        .lines()
        .filter(|l| matches!(l.split_whitespace().nth(1), Some("claude" | "codex")))
        .collect::<Vec<_>>()
        .join("\n"),
        "projects" => projects()?,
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
        assert_eq!(project(&path).unwrap(), "no remote");
        fs::write(path.join("new.txt"), "sample").unwrap();
        assert_eq!(project(&path).unwrap(), "uncommitted, no remote");
        fs::remove_dir_all(path).unwrap();
    }
}
