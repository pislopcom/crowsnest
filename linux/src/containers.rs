use crate::pages::run;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    env, io,
    os::{fd::AsFd, unix::process::CommandExt},
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

const ENGINES: [(&str, &str); 2] = [("docker", "Docker"), ("podman", "Podman")];

// The ID is last, as `run` trims the end, where an empty label would lose its tab.
const FORMAT: &str = "{{.Names}}\t{{.Image}}\t{{.State}}\t{{.Status}}\t{{.Ports}}\t{{.Label \"com.docker.compose.project\"}}\t{{.Label \"k3d.cluster\"}}\t{{.ID}}";

/// Asks every installed engine at once, as one that hangs or is off must not hide the others.
fn ask<T: Send>(
    docker: fn() -> io::Result<T>,
    podman: fn() -> io::Result<T>,
) -> Vec<(&'static str, io::Result<T>)> {
    let installed = |program: &str| {
        env::var_os("PATH")
            .is_some_and(|path| env::split_paths(&path).any(|p| p.join(program).is_file()))
    };
    thread::scope(|scope| {
        ENGINES
            .into_iter()
            .zip([docker, podman])
            .filter(|((program, _), _)| installed(program))
            .map(|((_, title), read)| (title, scope.spawn(read)))
            .collect::<Vec<_>>()
            .into_iter()
            .map(|(title, thread)| {
                let failed = |_| Err(io::Error::other(format!("{title} could not be read")));
                (title, thread.join().unwrap_or_else(failed))
            })
            .collect()
    })
}
/// The containers of all engines, and what went wrong with an engine.
pub fn list() -> io::Result<Value> {
    let answers = ask(docker, podman);
    if answers.is_empty() {
        return Err(io::Error::other("Neither Docker nor Podman is installed"));
    }
    let mut rows: Vec<Value> = vec![];
    let mut problems = vec![];
    for (title, answer) in answers {
        match answer {
            Ok(found) => {
                // The command docker can be Podman under another name.
                rows.retain(|r| found.iter().all(|f| f["id"] != r["id"]));
                rows.extend(found);
            }
            Err(e) => problems.push(json!({"engine":title,"text":e.to_string()})),
        }
    }
    rows.sort_by_cached_key(|r| {
        let text = |key: &str| r[key].as_str().unwrap_or_default().to_owned();
        (text("state") != "running", text("name"), text("engine"))
    });
    Ok(json!({"rows":rows,"problems":problems}))
}
fn docker() -> io::Result<Vec<Value>> {
    let text = run("docker", &["ps", "-a", "--format", FORMAT])?;
    let mut rows: Vec<Value> = text.lines().filter_map(parse_docker).collect();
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
    Ok(rows)
}
fn parse_docker(line: &str) -> Option<Value> {
    let f: Vec<&str> = line.split('\t').collect();
    let [name, image, state, status, published, compose, k3d, id] = f[..] else {
        return None;
    };
    let group = if compose.is_empty() { k3d } else { compose };
    Some(
        json!({"engine":"docker","id":id,"name":name,"image":short(image),"state":state,
        "status":status,"group":group,"ports":ports(docker_ports(published))}),
    )
}
fn podman() -> io::Result<Vec<Value>> {
    let text = run("podman", &["ps", "-a", "--pod", "--format", "json"])?;
    parse_podman(&text)
}
fn parse_podman(text: &str) -> io::Result<Vec<Value>> {
    let found: Vec<Value> = serde_json::from_str(text)?;
    Ok(found
        .iter()
        // Each pod has a container of Podman's own, which holds it together.
        .filter(|c| c["IsInfra"] != true)
        .filter_map(|c| {
            let text = |v: &Value| v.as_str().unwrap_or_default().to_owned();
            let group = [
                &c["Labels"]["com.docker.compose.project"],
                &c["Labels"]["io.podman.compose.project"],
                &c["PodName"],
                &c["Labels"]["k3d.cluster"],
            ]
            .into_iter()
            .map(text)
            .find(|g| !g.is_empty())
            .unwrap_or_default();
            let published = c["Ports"].as_array().into_iter().flatten().filter_map(|p| {
                let number = |key: &str| u16::try_from(p[key].as_u64()?).ok();
                text(&p["protocol"]).contains("tcp").then_some(())?;
                Some((
                    text(&p["host_ip"]),
                    number("host_port")?,
                    number("container_port")?,
                    number("range").unwrap_or(1),
                ))
            });
            Some(
                json!({"engine":"podman","id":c["Id"].as_str()?.get(..12)?,"name":text(&c["Names"][0]),
                "image":short(&text(&c["Image"])),"state":text(&c["State"]),"status":text(&c["Status"]),
                "group":group,"ports":ports(published),"temporary":c["AutoRemove"] == true}),
            )
        })
        .collect())
}
/// An image without its checksum.
fn short(image: &str) -> &str {
    image.split('@').next().unwrap_or(image)
}
/// Address, first port on this computer, first port inside, and how many.
type Published = (String, u16, u16, u16);
/// "0.0.0.0:8080->80/tcp, [::]:8080->80/tcp, 127.0.0.1:90-91->90-91/tcp"
fn docker_ports(text: &str) -> impl Iterator<Item = Published> {
    text.split(", ").filter_map(|part| {
        let (host, inside) = part.split_once("->")?;
        let (address, host) = host.rsplit_once(':')?;
        let (first, last) = host.split_once('-').unwrap_or((host, host));
        let inside = inside.strip_suffix("/tcp")?.split('-').next()?;
        let first: u16 = first.parse().ok()?;
        let count = last
            .parse::<u16>()
            .ok()?
            .checked_sub(first)?
            .saturating_add(1);
        Some((address.into(), first, inside.parse().ok()?, count))
    })
}
fn ports(published: impl Iterator<Item = Published>) -> Vec<Value> {
    let mut found = BTreeMap::new();
    for (address, host, inside, count) in published {
        let everywhere = ["", "0.0.0.0", "[::]", "::"].contains(&address.as_str());
        let local = everywhere || ["127.0.0.1", "[::1]", "::1"].contains(&address.as_str());
        let name = match &address {
            _ if local => "localhost".into(),
            a if a.contains(':') && !a.starts_with('[') => format!("[{a}]"),
            a => a.clone(),
        };
        for i in 0..count {
            let (Some(port), Some(inside)) = (host.checked_add(i), inside.checked_add(i)) else {
                break;
            };
            let scheme = if [443, 6443, 8443].contains(&inside) {
                "https"
            } else {
                "http"
            };
            let url = format!("{scheme}://{name}:{port}");
            *found.entry((port, url)).or_insert(false) |= !local || everywhere;
        }
    }
    found
        .into_iter()
        .map(|((port, url), exposed)| json!({"port":port,"url":url,"exposed":exposed}))
        .collect()
}
/// How many run, for the bar.
pub fn running() -> io::Result<usize> {
    let found = list()?;
    let rows = found["rows"].as_array().map_or(&[][..], |r| r);
    match found["problems"][0]["text"].as_str() {
        Some(problem) if rows.is_empty() => Err(io::Error::other(problem)),
        _ => Ok(rows.iter().filter(|r| r["state"] == "running").count()),
    }
}
/// For the terminal.
pub fn table() -> io::Result<String> {
    let found = list()?;
    let rows = found["rows"].as_array().into_iter().flatten().map(|r| {
        let ports: Vec<String> = r["ports"]
            .as_array()
            .into_iter()
            .flatten()
            .map(|p| p["port"].to_string())
            .collect();
        let text = |key: &str| r[key].as_str().unwrap_or_default().to_owned();
        [
            text("name"),
            text("engine"),
            text("status"),
            ports.join(", "),
        ]
    });
    let titles = ["NAME", "ENGINE", "STATUS", "PORTS"].map(String::from);
    let rows: Vec<_> = std::iter::once(titles).chain(rows).collect();
    let wide = |i: usize| rows.iter().map(|r| r[i].chars().count()).max().unwrap_or(0);
    let (a, b, c) = (wide(0), wide(1), wide(2));
    let mut lines: Vec<String> = rows
        .iter()
        .map(|[name, engine, status, ports]| {
            let line = format!("{name:a$}   {engine:b$}   {status:c$}   {ports}");
            line.trim_end().into()
        })
        .collect();
    for problem in found["problems"].as_array().into_iter().flatten() {
        lines.push(problem["text"].as_str().unwrap_or_default().into());
    }
    Ok(lines.join("\n"))
}
/// Processor and memory of each running container. It takes about two seconds.
pub fn usage() -> Value {
    ask(docker_usage, podman_usage)
        .into_iter()
        .filter_map(|(_, answer)| answer.ok())
        .flatten()
        .collect()
}
type Usage = Vec<(String, Value)>;
fn docker_usage() -> io::Result<Usage> {
    let format = "{{.ID}}\t{{.CPUPerc}}\t{{.MemUsage}}";
    let text = run("docker", &["stats", "--no-stream", "--format", format])?;
    let row = |line: &str| {
        let mut f = line.split('\t');
        Some((f.next()?.into(), describe(f.next()?, f.next()?)?))
    };
    Ok(text.lines().filter_map(row).collect())
}
fn podman_usage() -> io::Result<Usage> {
    // Podman's own percentage is the average since the container started, so compare two readings.
    let read = || {
        let format = "{{.ID}}\t{{.CPUNano}}\t{{.MemUsage}}";
        run("podman", &["stats", "--no-stream", "--format", format]).map(|t| (Instant::now(), t))
    };
    let (start, before) = read()?;
    thread::sleep(Duration::from_secs(1));
    let (end, after) = read()?;
    Ok(compare(&before, &after, end - start))
}
fn compare(before: &str, after: &str, time: Duration) -> Usage {
    let parse = |line: &str| {
        let mut f = line.split('\t');
        let (id, nanos) = (f.next()?.to_owned(), f.next()?.parse::<u64>().ok()?);
        Some((id, (nanos, f.next()?.to_owned())))
    };
    let before: BTreeMap<_, _> = before.lines().filter_map(parse).collect();
    after
        .lines()
        .filter_map(|line| {
            let (id, (nanos, memory)) = parse(line)?;
            let used = nanos.checked_sub(before.get(&id)?.0)?;
            let percent = used as f64 * 100.0 / time.as_nanos() as f64;
            Some((id, describe(&format!("{percent:.2}%"), &memory)?))
        })
        .collect()
}
fn describe(cpu: &str, memory: &str) -> Option<Value> {
    let memory = memory.split(" / ").next()?;
    let unit = memory.find(|c: char| c.is_ascii_alphabetic())?;
    let (number, unit) = memory.split_at(unit);
    Some(format!("{cpu} CPU · {number} {unit}").into())
}
pub fn act(verb: &str, engine: &str, id: &str) -> io::Result<()> {
    if ENGINES.iter().all(|(program, _)| *program != engine) {
        return Err(io::Error::other("Give docker or podman, then an ID"));
    }
    if id.is_empty() || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(io::Error::other("Give the ID of a container"));
    }
    match verb {
        "start" | "stop" | "restart" | "unpause" => run(engine, &[verb, id]).map(|_| ()),
        // What the container wrote to either stream, in the order it came.
        "logs" => Err(Command::new(engine)
            .args(["logs", "--tail=500", id])
            .stderr(Stdio::from(io::stdout().as_fd().try_clone_to_owned()?))
            .exec()),
        _ => Err(io::Error::other("Unknown action")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn urls(found: &[Value]) -> Vec<(&str, bool)> {
        found
            .iter()
            .map(|p| (p["url"].as_str().unwrap(), p["exposed"] == true))
            .collect()
    }
    #[test]
    fn docker_rows() {
        let row =
            parse_docker("web\tnginx@sha256:00\trunning\tUp 2 hours\t\tshop\t\t0a1b").unwrap();
        assert_eq!(
            (&row["group"], &row["image"]),
            (&"shop".into(), &"nginx".into())
        );
        assert!(parse_docker("broken").is_none());
    }
    #[test]
    fn podman_rows() {
        let rows = parse_podman(
            r#"[{"Id":"0123456789abcdef","Names":["web"],"Image":"nginx","State":"running","Status":"Up 2 hours",
            "AutoRemove":true,"IsInfra":false,"PodName":"shop","Labels":null,"Ports":[
            {"host_ip":"","container_port":80,"host_port":8080,"range":2,"protocol":"tcp"},
            {"host_ip":"","container_port":53,"host_port":53,"range":1,"protocol":"udp"}]},
            {"Id":"fedcba9876543210","Names":["x-infra"],"IsInfra":true}]"#,
        )
        .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(
            (&rows[0]["id"], &rows[0]["group"]),
            (&"0123456789ab".into(), &"shop".into())
        );
        assert_eq!(rows[0]["temporary"], true);
        assert_eq!(
            urls(rows[0]["ports"].as_array().unwrap()),
            [
                ("http://localhost:8080", true),
                ("http://localhost:8081", true)
            ]
        );
    }
    #[test]
    fn published_ports() {
        let found = ports(docker_ports(
            "0.0.0.0:8080->80/tcp, [::]:8080->80/tcp, 127.0.0.1:90-91->443-444/tcp, 53/udp, 0.0.0.0:53->53/udp, 192.0.2.1:70->70/tcp",
        ));
        assert_eq!(
            urls(&found),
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
        let found = compare(
            "0a\t1000000000\t1MB / 3GB\n0b\t5\t1MB / 3GB",
            "0a\t2000000000\t813.6MB / 3GB\n0c\t5\t1MB / 3GB",
            Duration::from_secs(2),
        );
        assert_eq!(found, [("0a".into(), "50.00% CPU · 813.6 MB".into())]);
    }
    #[test]
    fn only_ids() {
        assert!(act("stop", "docker", "--help").is_err());
        assert!(act("rm", "podman", "0a1b").is_err());
        assert!(act("stop", "sh", "0a1b").is_err());
    }
}
