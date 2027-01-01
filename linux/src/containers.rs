use crate::pages::run;
use serde_json::{Value, json};
use std::{
    io,
    os::{fd::AsFd, unix::process::CommandExt},
    process::{Command, Stdio},
};

// The ID is last, as `run` trims the end, where an empty label would lose its tab.
const FORMAT: &str = "{{.Names}}\t{{.Image}}\t{{.State}}\t{{.Status}}\t{{.Ports}}\t{{.Label \"com.docker.compose.project\"}}\t{{.Label \"k3d.cluster\"}}\t{{.ID}}";

pub fn list() -> io::Result<Vec<Value>> {
    let text = run("docker", &["ps", "-a", "--format", FORMAT])?;
    let mut rows: Vec<Value> = text.lines().filter_map(parse).collect();
    // Started with --rm: Docker deletes these when they stop.
    let mut args = vec![
        "inspect",
        "--type=container",
        "--format={{if .HostConfig.AutoRemove}}{{.Id}}{{end}}",
    ];
    args.extend(text.lines().filter_map(|l| l.rsplit('\t').next()));
    if !rows.is_empty() {
        // It fails when a container is gone by now, but still prints the others.
        let out = Command::new("docker").args(args).output()?;
        let temporary = String::from_utf8_lossy(&out.stdout).into_owned();
        for row in &mut rows {
            let id = row["id"].as_str().unwrap_or_default().to_owned();
            row["temporary"] = temporary.lines().any(|l| l.starts_with(&id)).into();
        }
    }
    rows.sort_by_cached_key(|r| {
        let text = |key: &str| r[key].as_str().unwrap_or_default().to_owned();
        (text("state") != "running", text("name"))
    });
    Ok(rows)
}
fn parse(line: &str) -> Option<Value> {
    let f: Vec<&str> = line.split('\t').collect();
    let [name, image, state, status, published, compose, k3d, id] = f[..] else {
        return None;
    };
    let group = if compose.is_empty() { k3d } else { compose };
    Some(
        json!({"id":id,"name":name,"image":image,"state":state,"status":status,
        "group":group,"ports":ports(published)}),
    )
}
/// "0.0.0.0:8080->80/tcp, [::]:8080->80/tcp, 127.0.0.1:90-91->90-91/tcp"
fn ports(text: &str) -> Vec<Value> {
    let mut found = std::collections::BTreeMap::new();
    for (host, inside) in text.split(", ").filter_map(|p| p.split_once("->")) {
        let Some(inside) = inside.strip_suffix("/tcp") else {
            continue;
        };
        let Some((address, host)) = host.rsplit_once(':') else {
            continue;
        };
        let range = |s: &str| {
            let (a, b) = s.split_once('-').unwrap_or((s, s));
            Some(a.parse::<u16>().ok()?..=b.parse::<u16>().ok()?)
        };
        let (Some(host), Some(inside)) = (range(host), range(inside)) else {
            continue;
        };
        let everywhere = ["0.0.0.0", "[::]", "::"].contains(&address);
        let local = everywhere || ["127.0.0.1", "[::1]"].contains(&address);
        for (port, inside) in host.zip(inside) {
            let scheme = if [443, 6443, 8443].contains(&inside) {
                "https"
            } else {
                "http"
            };
            let name = if local { "localhost" } else { address };
            let url = format!("{scheme}://{name}:{port}");
            *found.entry((port, url)).or_insert(false) |= !local || everywhere;
        }
    }
    found
        .into_iter()
        .map(|((port, url), exposed)| json!({"port":port,"url":url,"exposed":exposed}))
        .collect()
}
/// Processor and memory of each running container. Docker takes about two seconds.
pub fn usage() -> io::Result<Value> {
    let format = "{{.ID}}\t{{.CPUPerc}}\t{{.MemUsage}}";
    let text = run("docker", &["stats", "--no-stream", "--format", format])?;
    Ok(text.lines().filter_map(parse_usage).collect())
}
fn parse_usage(line: &str) -> Option<(String, Value)> {
    let mut f = line.split('\t');
    let (id, cpu, memory) = (f.next()?, f.next()?, f.next()?.split(" / ").next()?);
    let unit = memory.find(|c: char| c.is_ascii_alphabetic())?;
    let (number, unit) = memory.split_at(unit);
    Some((id.into(), format!("{cpu} CPU · {number} {unit}").into()))
}
pub fn act(verb: &str, id: &str) -> io::Result<()> {
    if id.is_empty() || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(io::Error::other("Give the ID of a container"));
    }
    match verb {
        "start" | "stop" | "restart" | "unpause" => run("docker", &[verb, id]).map(|_| ()),
        // What the container wrote to either stream, in the order it came.
        "logs" => Err(Command::new("docker")
            .args(["logs", "--tail=500", id])
            .stderr(Stdio::from(io::stdout().as_fd().try_clone_to_owned()?))
            .exec()),
        _ => Err(io::Error::other("Unknown action")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rows() {
        let row = parse("web\tnginx\trunning\tUp 2 hours\t\tshop\t\t0a1b").unwrap();
        assert_eq!(
            (&row["group"], &row["state"]),
            (&"shop".into(), &"running".into())
        );
        assert!(parse("broken").is_none());
    }
    #[test]
    fn published_ports() {
        let found = ports(
            "0.0.0.0:8080->80/tcp, [::]:8080->80/tcp, 127.0.0.1:90-91->443-444/tcp, 53/udp, 0.0.0.0:53->53/udp, 192.0.2.1:70->70/tcp",
        );
        let found: Vec<_> = found
            .iter()
            .map(|p| (p["url"].as_str().unwrap(), p["exposed"] == true))
            .collect();
        assert_eq!(
            found,
            [
                ("http://192.0.2.1:70", true),
                ("https://localhost:90", false),
                ("http://localhost:91", false),
                ("http://localhost:8080", true),
            ]
        );
    }
    #[test]
    fn measured() {
        let (id, text) = parse_usage("0a1b\t6.91%\t813.6MiB / 3GiB").unwrap();
        assert_eq!(
            (id.as_str(), text),
            ("0a1b", "6.91% CPU · 813.6 MiB".into())
        );
    }
    #[test]
    fn only_ids() {
        assert!(act("stop", "--help").is_err() && act("rm", "0a1b").is_err());
    }
}
