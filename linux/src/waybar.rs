//! Where Crowsnest is in Waybar, and what to add to Waybar's settings. It only reads them: they are the person's own.
use std::{env, fs, path::PathBuf};

const NAME: &str = "custom/crowsnest";
const SIDES: [(&str, &str); 3] = [
    ("left", "modules-left"),
    ("center", "modules-center"),
    ("right", "modules-right"),
];

/// One list of modules.
struct List {
    side: &'static str,
    /// Where it starts in the text.
    start: usize,
    items: Vec<String>,
}
/// Finds the lists in a file that can have comments and several bars.
fn lists(text: &str) -> Vec<List> {
    let bytes = text.as_bytes();
    let (mut found, mut open): (Vec<List>, Vec<List>) = (vec![], vec![]);
    // The brackets around this place, each with where it starts.
    let mut around: Vec<(u8, usize)> = vec![];
    let (mut last, mut key) = (None::<String>, None::<String>);
    let mut i = 0;
    while i < bytes.len() {
        let rest = &text.as_bytes()[i..];
        if rest.starts_with(b"//") {
            i += rest.iter().position(|b| *b == b'\n').unwrap_or(rest.len());
            continue;
        }
        if rest.starts_with(b"/*") {
            i += rest
                .windows(2)
                .skip(2)
                .position(|w| w == b"*/")
                .map_or(rest.len(), |n| n + 4);
            continue;
        }
        match bytes[i] {
            b'"' => {
                let start = i;
                i += 1;
                while i < bytes.len() && bytes[i] != b'"' {
                    i += if bytes[i] == b'\\' { 2 } else { 1 };
                }
                i = (i + 1).min(bytes.len());
                let Some(raw) = text.get(start..i) else {
                    return vec![];
                };
                let name: String = serde_json::from_str(raw).unwrap_or_default();
                if let (Some((b'[', at)), Some(list)) = (around.last(), open.last_mut())
                    && list.start == *at
                {
                    list.items.push(name.clone());
                }
                last = Some(name);
                continue;
            }
            b':' => key = last.take(),
            b',' => key = None,
            b'{' => {
                around.push((b'{', i));
                key = None;
            }
            b'[' => {
                let side = SIDES.iter().find(|(_, k)| key.as_deref() == Some(k));
                if let (Some((side, _)), Some((b'{', _))) = (side, around.last()) {
                    open.push(List {
                        side,
                        start: i,
                        items: vec![],
                    });
                }
                around.push((b'[', i));
                key = None;
            }
            b'}' | b']' => {
                let start = around.pop().map(|(_, at)| at);
                if open.last().is_some_and(|l| Some(l.start) == start) {
                    found.extend(open.pop());
                }
            }
            _ => {}
        }
        i += 1;
    }
    found
}
fn side_in(text: &str) -> Option<&'static str> {
    let has = |l: &List| l.items.iter().any(|name| name == NAME);
    lists(text).iter().find(|l| has(l)).map(|l| l.side)
}

/// The file a running Waybar was started with, or the first of its usual places.
fn file() -> Option<PathBuf> {
    let running = || {
        fs::read_dir("/proc").ok()?.flatten().find_map(|e| {
            let name = fs::read_to_string(e.path().join("comm")).ok()?;
            let args = fs::read(e.path().join("cmdline"))
                .ok()
                .filter(|_| name.trim() == "waybar")?;
            let args = String::from_utf8_lossy(&args).into_owned();
            let mut args = args.split('\0');
            while let Some(arg) = args.next() {
                if arg == "-c" || arg == "--config" {
                    let path = PathBuf::from(args.next()?);
                    return Some(if path.is_absolute() {
                        path
                    } else {
                        fs::read_link(e.path().join("cwd")).ok()?.join(path)
                    });
                }
                if let Some(path) = arg.strip_prefix("--config=") {
                    return Some(path.into());
                }
            }
            None
        })
    };
    let usual = || {
        let home = PathBuf::from(env::var_os("HOME")?);
        let config = env::var_os("XDG_CONFIG_HOME")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute());
        let config = config
            .unwrap_or_else(|| home.join(".config"))
            .join("waybar");
        ["config", "config.jsonc"]
            .iter()
            .map(|n| config.join(n))
            .find(|p| p.is_file())
    };
    running().or_else(usual)
}
/// The side Crowsnest is on, and the file that says so. Nothing when Crowsnest can't find itself there.
pub fn side() -> Option<(&'static str, PathBuf)> {
    let path = file()?;
    Some((side_in(&fs::read_to_string(&path).ok()?)?, path))
}
/// The line that makes Waybar read Crowsnest's own file, as the installer puts it there.
pub fn include() -> String {
    let share = env::var("XDG_DATA_HOME").unwrap_or_default();
    include_from(&share, &env::var("HOME").unwrap_or_default())
}
fn include_from(share: &str, home: &str) -> String {
    let share = match share.strip_prefix(home) {
        _ if share.is_empty() => "~/.local/share".into(),
        Some(rest) if rest.starts_with('/') => format!("~{rest}"),
        _ => share.to_owned(),
    };
    format!("\"include\": [\"{share}/pislop-crowsnest/waybar.jsonc\"],")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn sides() {
        let text = r#"// "modules-right": ["custom/crowsnest"]
{
  /* the "modules-left" [ */
  "modules-left": ["sway/workspaces", "custom/crowsnest", "sway/window"], // stays
  "modules-right": [
    "tray", // "custom/crowsnest"
    "clock"
  ],
  "custom/crowsnest": { "exec": "a \"b\" // c", "modules-left": "no" },
}"#;
        assert_eq!(side_in(text), Some("left"));
        let bars = r#"[{"modules-right":["clock"]},{"modules-left":[],"modules-right":["custom/crowsnest"]}]"#;
        assert_eq!(side_in(bars), Some("right"));
        assert_eq!(
            side_in(r#"{"modules-left":["clock"],"custom/crowsnest":{}}"#),
            None
        );
        assert_eq!(side_in("{\"modules-left\":[\"cut off"), None);
    }
    #[test]
    fn module_file() {
        // Only the module: a list here would decide the place for bars that have none.
        let file = include_str!("../waybar.jsonc");
        assert!(lists(file).is_empty());
        let plain: String = file
            .lines()
            .filter(|l| !l.trim().starts_with("//"))
            .collect();
        let found: serde_json::Value = serde_json::from_str(&plain).unwrap();
        assert!(found.as_object().unwrap().keys().eq([NAME]));
        let path = |share| include_from(share, "/home/me");
        assert_eq!(
            path(""),
            "\"include\": [\"~/.local/share/pislop-crowsnest/waybar.jsonc\"],"
        );
        assert_eq!(
            path("/home/me/data"),
            "\"include\": [\"~/data/pislop-crowsnest/waybar.jsonc\"],"
        );
        assert_eq!(
            path("/home/metoo"),
            "\"include\": [\"/home/metoo/pislop-crowsnest/waybar.jsonc\"],"
        );
    }
}
