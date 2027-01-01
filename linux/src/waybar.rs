//! Moves Crowsnest to another side of Waybar, in Waybar's own settings.
use crate::pages::run;
use std::{
    env, fs, io,
    ops::Range,
    path::{Path, PathBuf},
};

const NAME: &str = "custom/crowsnest";
const SIDES: [(&str, &str); 3] = [
    ("left", "modules-left"),
    ("center", "modules-center"),
    ("right", "modules-right"),
];

/// One list of modules, with its places in the text.
#[derive(Debug, PartialEq)]
struct List {
    /// Which bar it belongs to, as one file can have several.
    bar: usize,
    side: &'static str,
    inside: Range<usize>,
    items: Vec<(String, Range<usize>)>,
}
/// Finds the lists without touching the rest, as the file has comments that must stay.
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
                    && list.inside.start == at + 1
                {
                    list.items.push((name.clone(), start..i));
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
                if let (Some((side, _)), Some((b'{', bar))) = (side, around.last()) {
                    let inside = i + 1..i + 1;
                    open.push(List {
                        bar: *bar,
                        side,
                        inside,
                        items: vec![],
                    });
                }
                around.push((b'[', i));
                key = None;
            }
            b'}' | b']' => {
                let start = around.pop().map(|(_, at)| at + 1);
                if open.last().is_some_and(|l| Some(l.inside.start) == start) {
                    let mut list = open.pop().unwrap();
                    list.inside.end = i;
                    found.push(list);
                }
            }
            _ => {}
        }
        i += 1;
    }
    found.sort_by_key(|l| l.inside.start);
    found
}
fn place(all: &[List]) -> Option<(&List, usize)> {
    all.iter()
        .find_map(|l| Some((l, l.items.iter().position(|(name, _)| name == NAME)?)))
}
/// The text with Crowsnest on that side, at that place in the list or at its usual end.
fn moved(text: &str, side: &str, at: Option<usize>) -> Option<String> {
    let all = lists(text);
    let (from, index) = place(&all)?;
    if from.side == side {
        return Some(text.into());
    }
    let (_, key) = SIDES.iter().find(|(s, _)| *s == side)?;
    let own = &from.items[index].1;
    let cut = match (from.items.get(index + 1), index.checked_sub(1)) {
        (Some((_, next)), _) => own.start..next.start,
        (None, Some(before)) => from.items[before].1.end..own.end,
        _ => own.clone(),
    };
    let quoted = format!("\"{NAME}\"");
    let (spot, new) = match all.iter().find(|l| l.bar == from.bar && l.side == side) {
        None => (from.inside.end + 1, format!(",\n  \"{key}\": [{quoted}]")),
        Some(to) => {
            // On the right it starts nearest the middle, elsewhere it comes last.
            let usual = if side == "right" { 0 } else { to.items.len() };
            match (to.items.get(at.unwrap_or(usual)), to.items.last()) {
                (Some((_, next)), _) => (next.start, format!("{quoted}, ")),
                (None, Some((_, last))) => (last.end, format!(", {quoted}")),
                _ => (to.inside.start, quoted),
            }
        }
    };
    let mut edits = [(cut, String::new()), (spot..spot, new)];
    edits.sort_by_key(|(range, _)| std::cmp::Reverse(range.start));
    let mut result = text.to_owned();
    for (range, new) in edits {
        result.replace_range(range, &new);
    }
    // Everything else must still be as it was.
    let after = lists(&result);
    let others = |all: &[List]| -> Vec<(&'static str, Vec<String>)> {
        let names = |l: &List| {
            l.items
                .iter()
                .map(|i| i.0.clone())
                .filter(|n| n != NAME)
                .collect()
        };
        all.iter()
            .map(|l| (l.side, names(l)))
            .filter(|(_, n): &(_, Vec<String>)| !n.is_empty())
            .collect()
    };
    let count = after
        .iter()
        .flat_map(|l| &l.items)
        .filter(|i| i.0 == NAME)
        .count();
    let before = all
        .iter()
        .flat_map(|l| &l.items)
        .filter(|i| i.0 == NAME)
        .count();
    (place(&after)?.0.side == side && count == before && others(&after) == others(&all))
        .then_some(result)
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
    let all = lists(&fs::read_to_string(&path).ok()?);
    Some((place(&all)?.0.side, path))
}
/// Returns the place it had in the list it leaves, to be able to go back there.
pub fn put(side: &str, at: Option<usize>) -> io::Result<usize> {
    let missing = || io::Error::other("Crowsnest isn’t in a list of modules in Waybar’s settings");
    let path = file().ok_or_else(missing)?;
    let text = fs::read_to_string(&path)?;
    let (_, index) = place(&lists(&text))
        .map(|(l, i)| (l.side, i))
        .ok_or_else(missing)?;
    let new = moved(&text, side, at).ok_or_else(|| {
        io::Error::other("Waybar’s settings couldn’t be changed safely, so they are as they were")
    })?;
    if new != text {
        save(&path, &new)?;
        // Makes Waybar read its settings again. It fails when Waybar isn't running.
        let _ = run("pkill", &["-USR2", "-x", "waybar"]);
    }
    Ok(index)
}
fn save(path: &Path, text: &str) -> io::Result<()> {
    // The file itself, where a link to it must stay a link.
    let path = fs::canonicalize(path)?;
    let temp = path.with_extension("crowsnest-tmp");
    fs::write(&temp, text)?;
    fs::set_permissions(&temp, fs::metadata(&path)?.permissions())?;
    fs::rename(temp, path)
}

#[cfg(test)]
mod tests {
    use super::*;
    const SAMPLE: &str = r#"// "modules-right": ["custom/crowsnest"]
{
  /* the "modules-left" [ */
  "modules-left": ["sway/workspaces", "custom/crowsnest", "sway/window"], // stays
  "modules-right": [
    "tray", // also stays
    "clock"
  ],
  "custom/crowsnest": { "exec": "a \"b\" // c", "modules-left": "no" },
}"#;
    fn on(text: &str) -> (&'static str, usize) {
        let all = lists(text);
        let (list, index) = place(&all).unwrap();
        (list.side, index)
    }
    #[test]
    fn there_and_back() {
        assert_eq!(on(SAMPLE), ("left", 1));
        let right = moved(SAMPLE, "right", None).unwrap();
        assert_eq!(on(&right), ("right", 0));
        assert!(right.contains("[\"sway/workspaces\", \"sway/window\"], // stays"));
        assert!(right.contains("\"custom/crowsnest\", \"tray\", // also stays"));
        assert_eq!(moved(&right, "left", Some(1)).unwrap(), SAMPLE);
        assert_eq!(on(&moved(&right, "left", None).unwrap()), ("left", 2));
        // A list that isn't there yet.
        let center = moved(SAMPLE, "center", None).unwrap();
        assert_eq!(on(&center), ("center", 0));
        assert_eq!(on(&moved(&center, "right", Some(9)).unwrap()), ("right", 2));
    }
    #[test]
    fn several_bars() {
        let text = r#"[{"modules-right":["clock"]},{"modules-left":["custom/crowsnest"],"modules-right":[]}]"#;
        let new = r#"[{"modules-right":["clock"]},{"modules-left":[],"modules-right":["custom/crowsnest"]}]"#;
        assert_eq!(moved(text, "right", None).unwrap(), new);
        assert_eq!(moved(r#"{"modules-left":["clock"]}"#, "right", None), None);
        assert_eq!(moved("{\"modules-left\":[\"cut off", "right", None), None);
    }
}
