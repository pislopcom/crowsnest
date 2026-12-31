mod agents;
mod history;
mod metrics;
mod pages;
use metrics::{Sample, delta};
use std::{
    env, fs,
    io::{self, Write},
    path::PathBuf,
    process::{Command, Stdio},
    thread,
    time::Duration,
};

fn sample_once() -> io::Result<String> {
    let last = Sample::read()?;
    thread::sleep(Duration::from_secs(1));
    let now = Sample::read()?;
    Ok(now.summary(&last, &delta(&last.net, &now.net)))
}
// Written by the switch on the Battery page. Without the file, the bar shows it.
fn hides_battery(settings: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(settings).is_ok_and(|v| v["battery"] == false)
}
fn bar() -> io::Result<()> {
    let settings = env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| PathBuf::from(env::var_os("HOME").unwrap_or_default()).join(".config"))
        .join("pislop-crowsnest/bar.json");
    let mut recorder = history::Recorder::open()
        .inspect_err(|e| eprintln!("History unavailable: {e}"))
        .ok();
    let mut last = Sample::read()?;
    let mut delay = 1;
    loop {
        thread::sleep(Duration::from_secs(delay));
        delay = 5;
        let mut now = Sample::read()?;
        if fs::read_to_string(&settings).is_ok_and(|s| hides_battery(&s)) {
            now.battery.clear()
        }
        let traffic = delta(&last.net, &now.net);
        if let Some(writer) = &mut recorder
            && let Err(e) = writer.record(&traffic)
        {
            eprintln!("History write failed: {e}")
        }
        let text = now.summary(&last, &traffic);
        writeln!(
            io::stdout().lock(),
            "{}",
            serde_json::json!({"text":text,"tooltip":"Crowsnest · Click to open, right-click for Claude and Codex usage"})
        )?;
        last = now;
    }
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
                    let result = pages::keep([Some(30), Some(120), None][j - 2])
                        .unwrap_or_else(|e| e.to_string());
                    choose(title, &[&result])?;
                }
                _ => break,
            }
        }
    }
    Ok(())
}
fn main() -> io::Result<()> {
    match env::args().nth(1).as_deref() {
        Some("--agents-json") => {
            println!("{}", serde_json::to_string(&agents::list()?)?);
            Ok(())
        }
        Some("--projects-json") => {
            println!("{}", serde_json::to_string(&pages::projects()?)?);
            Ok(())
        }
        Some("--waybar") => bar(),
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
        Some("--awake-30") => pages::keep(Some(30)).map(|_| ()),
        Some("--awake-120") => pages::keep(Some(120)).map(|_| ()),
        Some("--awake-stop") => pages::keep(None).map(|_| ()),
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
#[cfg(test)]
mod tests {
    use super::hides_battery;
    #[test]
    fn bar_settings() {
        assert!(hides_battery(r#"{"battery": false}"#));
        for shown in [r#"{"battery": true}"#, "{}", "[]", "", "broken"] {
            assert!(!hides_battery(shown));
        }
    }
}
