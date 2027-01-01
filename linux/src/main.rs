mod agents;
mod bar;
mod containers;
mod details;
mod history;
mod metrics;
mod pages;
mod ports;
mod storage;
mod waybar;
use metrics::{Sample, delta};
use std::{
    env,
    io::{self, Write},
    process::{Command, ExitCode, Stdio},
    thread,
    time::Duration,
};

/// How long to measure. The window asks for a short look when it has nothing to show yet.
fn measuring() -> Duration {
    let quick = env::var_os("CROWSNEST_QUICK").is_some_and(|v| !v.is_empty());
    Duration::from_millis(if quick { 200 } else { 1000 })
}
fn sample_once() -> io::Result<String> {
    let last = Sample::read()?;
    thread::sleep(measuring());
    let now = Sample::read()?;
    Ok(now.summary(&last, &delta(&last.net, &now.net)))
}
fn choose(title: &str, rows: &[&str]) -> io::Result<Option<usize>> {
    let mut child = Command::new("fuzzel")
        .args([
            "--dmenu",
            "--index",
            "--only-match",
            "--width=90",
            "--prompt",
            &format!("{title} › "),
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let sent = child
        .stdin
        .take()
        .unwrap()
        .write_all(rows.join("\n").as_bytes());
    let out = child.wait_with_output()?;
    if !out.status.success() {
        return Ok(None);
    }
    sent?;
    Ok(String::from_utf8_lossy(&out.stdout)
        .trim()
        .parse()
        .ok()
        .filter(|i: &usize| *i < rows.len()))
}
fn menu() -> io::Result<()> {
    let titles = pages::PAGES.map(|(_, title)| title);
    while let Some(i) = choose("Crowsnest", &titles)? {
        let (key, title) = pages::PAGES[i];
        loop {
            let report = pages::show(key).unwrap_or_else(|e| e.to_string());
            let mut rows = vec!["← All pages", "Refresh"];
            if key == "awake" {
                rows.extend([
                    "Keep awake for 30 minutes",
                    "Keep awake for 2 hours",
                    "Stop Crowsnest timer",
                ])
            }
            rows.extend(report.lines());
            match choose(title, &rows)? {
                Some(1) => continue,
                Some(j @ 2..=4) if key == "awake" => {
                    let result =
                        pages::keep(["30", "120", "stop"][j - 2]).unwrap_or_else(|e| e.to_string());
                    choose(title, &[&result])?;
                }
                _ => break,
            }
        }
    }
    Ok(())
}
fn main() -> ExitCode {
    match start() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("{e}");
            ExitCode::FAILURE
        }
    }
}
fn start() -> io::Result<()> {
    match env::args().nth(1).as_deref() {
        Some("--agents-json") => {
            println!("{}", serde_json::to_string(&agents::list()?)?);
            Ok(())
        }
        Some("--projects-json") => {
            println!("{}", serde_json::to_string(&pages::projects()?)?);
            Ok(())
        }
        Some("--containers-json") => {
            println!("{}", containers::list()?);
            Ok(())
        }
        Some("--ports-json") => {
            println!("{}", ports::list()?);
            Ok(())
        }
        Some("--port-stop") => ports::stop(
            &env::args().nth(2).unwrap_or_default(),
            &env::args().nth(3).unwrap_or_default(),
        ),
        Some("--containers-usage") => {
            println!("{}", containers::usage());
            Ok(())
        }
        Some(action) if action.starts_with("--container-") => containers::act(
            &action["--container-".len()..],
            &env::args().nth(2).unwrap_or_default(),
            &env::args().nth(3).unwrap_or_default(),
        ),
        Some("--bar-json") => {
            println!("{}", bar::describe());
            Ok(())
        }
        Some("--bar-preview") => {
            println!("{}", bar::preview(true)?);
            Ok(())
        }
        Some("--bar-side") => {
            let place = env::args().nth(3).and_then(|n| n.parse().ok());
            println!(
                "{}",
                waybar::put(&env::args().nth(2).unwrap_or_default(), place)?
            );
            Ok(())
        }
        Some("--waybar") => bar::run(),
        Some("--menu") => menu(),
        Some("--window") | None => {
            use std::os::unix::process::CommandExt;
            Err(Command::new("python3")
                .args(["-c", include_str!("window.py")])
                .arg(env::current_exe()?)
                .arg(serde_json::to_string(&pages::PAGES)?)
                .exec())
        }
        Some("--usage") => {
            use std::os::unix::process::CommandExt;
            Err(Command::new("python3")
                .args(["-c", include_str!("usage.py")])
                .arg(env::current_exe()?)
                .exec())
        }
        Some(action) if action.starts_with("--awake-") => {
            pages::keep(&action["--awake-".len()..]).map(|_| ())
        }
        Some("--wait-for-agents") => {
            details::wait_for_agents();
            Ok(())
        }
        Some("--scan") => storage::scan(&env::args().nth(2).unwrap_or_default()),
        Some("--page-json") => {
            let arg = |i| env::args().nth(i).unwrap_or_default();
            let page = details::page(&arg(2), &arg(3), &arg(4));
            println!("{}", page.ok_or(io::ErrorKind::InvalidInput)??);
            Ok(())
        }
        Some("--help" | "-h") => {
            println!(
                "pislop-crowsnest [--window | --usage | --waybar | --menu | {}]",
                pages::PAGES.map(|p| p.0).join(" | ")
            );
            Ok(())
        }
        page => {
            println!("{}", pages::show(page.unwrap_or("overview"))?);
            Ok(())
        }
    }
}
