use chrono::{DateTime, Days, Local, Utc};
use serde_json::{Value, json};
use std::{
    env, fs,
    io::{self, BufRead, BufReader, Read, Seek, SeekFrom},
    path::Path,
    time::SystemTime,
};

fn row(
    session: Option<&str>,
    tool: &str,
    name: Option<&str>,
    folder: &str,
    status: &str,
    time: DateTime<Local>,
) -> Value {
    let name = name
        .filter(|n| !n.is_empty())
        .or_else(|| Path::new(folder).file_name()?.to_str())
        .unwrap_or("Session");
    json!({"session":session,"name":name,"folder":folder,"detail":tool,"status":status,"time":time.timestamp()})
}
fn claude(path: &Path) -> Option<Value> {
    let s: Value = serde_json::from_slice(&fs::read(path).ok()?).ok()?;
    let pid = u32::try_from(s["pid"].as_u64()?).ok()?;
    if !Path::new("/proc").join(pid.to_string()).exists() {
        return None;
    }
    let status = match s["status"].as_str() {
        Some("busy") => "Working",
        Some("shell") => "Command",
        Some("done" | "completed") => "Completed",
        _ => "Waiting",
    };
    let time = s["statusUpdatedAt"]
        .as_i64()
        .or_else(|| s["updatedAt"].as_i64())
        .and_then(DateTime::from_timestamp_millis)
        .map(DateTime::<Local>::from)
        .unwrap_or_else(Local::now);
    let mut item = row(
        s["sessionId"].as_str(),
        "Claude",
        s["name"].as_str(),
        s["cwd"].as_str()?,
        status,
        time,
    );
    item["pid"] = json!(pid);
    Some(item)
}
fn state(tail: &[u8], recent: bool) -> &'static str {
    for line in tail.rsplit(|b| *b == b'\n') {
        let Ok(event) = serde_json::from_slice::<Value>(line) else {
            continue;
        };
        if event["type"] != "event_msg" {
            continue;
        }
        match event["payload"]["type"].as_str() {
            Some("task_complete") => return "Completed",
            Some("turn_aborted") => return "Stopped",
            Some("task_started" | "user_message" | "agent_message" | "exec_command_begin") => break,
            _ => {}
        }
    }
    if recent { "Working" } else { "Inactive" }
}
fn codex(path: &Path) -> Option<Value> {
    let mut file = fs::File::open(path).ok()?;
    let meta = file.metadata().ok()?;
    let modified = meta.modified().ok()?;
    let age = SystemTime::now()
        .duration_since(modified)
        .unwrap_or_default()
        .as_secs();
    if age >= 12 * 3600 {
        return None;
    }
    let mut head = Vec::new();
    BufReader::new((&mut file).take(1024 * 1024))
        .read_until(b'\n', &mut head)
        .ok()?;
    let header: Value = serde_json::from_slice(&head).ok()?;
    if header["type"] != "session_meta" {
        return None;
    }
    let folder = header["payload"]["cwd"].as_str().unwrap_or("");
    file.seek(SeekFrom::Start(meta.len().saturating_sub(256 * 1024)))
        .ok()?;
    let mut tail = Vec::new();
    file.take(256 * 1024).read_to_end(&mut tail).ok()?;
    let mut item = row(
        header["payload"]["id"].as_str(),
        "Codex",
        None,
        folder,
        state(&tail, age < 600),
        modified.into(),
    );
    item["log"] = json!(path);
    Some(item)
}
fn scan(
    dir: &Path,
    extension: &str,
    parse: fn(&Path) -> Option<Value>,
    rows: &mut Vec<Value>,
) -> io::Result<()> {
    let entries = match fs::read_dir(dir) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
        result => result?,
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().is_some_and(|s| s == extension)
            && entry.file_type().is_ok_and(|t| t.is_file())
            && let Some(item) = parse(&path)
        {
            rows.push(item)
        }
    }
    Ok(())
}
// A terminal client can exist without a local rollout, or share its directory
// with unrelated desktop threads. Never identify a session by directory alone.
fn live_codex(rows: &mut Vec<Value>) {
    let Ok(entries) = fs::read_dir("/proc") else {
        return;
    };
    for entry in entries.flatten() {
        let Ok(pid) = entry.file_name().to_string_lossy().parse::<u32>() else {
            continue;
        };
        let proc = entry.path();
        if !fs::read_to_string(proc.join("comm")).is_ok_and(|s| s.trim() == "codex")
            || !fs::read_link(proc.join("fd/0")).is_ok_and(|p| p.starts_with("/dev/pts"))
        {
            continue;
        }
        let Ok(cwd) = fs::read_link(proc.join("cwd")) else {
            continue;
        };
        let logs = fs::read_dir(proc.join("fd"))
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|f| fs::read_link(f.path()).ok())
            .filter(|p| p.extension().is_some_and(|ext| ext == "jsonl"))
            .collect::<Vec<_>>();
        let mut matches = rows.iter_mut().filter(|r| {
            r["log"]
                .as_str()
                .is_some_and(|path| logs.iter().any(|log| log == Path::new(path)))
        });
        if let Some(item) = matches.next()
            && matches.next().is_none()
        {
            item["pid"] = json!(pid);
            continue;
        }
        let mut item = row(
            None,
            "Codex",
            None,
            &cwd.to_string_lossy(),
            "Live",
            proc.metadata()
                .and_then(|m| m.modified())
                .unwrap_or(SystemTime::now())
                .into(),
        );
        item["pid"] = json!(pid);
        rows.push(item);
    }
}
pub fn list() -> io::Result<Vec<Value>> {
    let home = env::var_os("HOME").ok_or(io::ErrorKind::NotFound)?;
    let home = Path::new(&home);
    let mut rows = vec![];
    scan(&home.join(".claude/sessions"), "json", claude, &mut rows)?;
    let root = env::var_os("CODEX_HOME")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| home.join(".codex"))
        .join("sessions");
    for n in 0..7 {
        let date = Utc::now().date_naive() - Days::new(n);
        scan(
            &root.join(date.format("%Y/%m/%d").to_string()),
            "jsonl",
            codex,
            &mut rows,
        )?;
    }
    live_codex(&mut rows);
    rows.sort_by_key(|r| {
        (
            r["pid"].is_null(),
            r["status"] != "Working",
            std::cmp::Reverse(r["time"].as_i64()),
        )
    });
    Ok(rows)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn session_states() {
        let path = env::temp_dir().join(format!("crowsnest-session-{}.json", std::process::id()));
        for (status, expected) in [
            ("busy", "Working"),
            ("idle", "Waiting"),
            ("shell", "Command"),
        ] {
            fs::write(&path,json!({"pid":std::process::id(),"cwd":"/sample","status":status,"updatedAt":1767225600000_i64}).to_string()).unwrap();
            let item = claude(&path).unwrap();
            assert_eq!(item["status"], expected);
            assert_eq!(item["time"], 1767225600);
        }
        fs::remove_file(path).unwrap();
    }
    #[test]
    fn turns() {
        let mut log = String::new();
        for (kind, expected) in [
            ("task_started", "Working"),
            ("task_complete", "Completed"),
            ("task_started", "Working"),
            ("turn_aborted", "Stopped"),
        ] {
            log += &format!("{}\n", json!({"type":"event_msg","payload":{"type":kind}}));
            assert_eq!(state(log.as_bytes(), true), expected);
        }
        log += r#"{"type":"response_item","payload":{"type":"task_started"}}"#;
        assert_eq!(state(log.as_bytes(), true), "Stopped");
        assert_eq!(state(b"partial", false), "Inactive");
    }
}
