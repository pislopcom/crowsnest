//! Which program listens on which port, and who can reach it.
use crate::pages::run;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    env, fs, io,
    net::IpAddr,
    path::Path,
    sync::mpsc,
    thread,
    time::Duration,
};

/// Programs that hold a port for a container.
const PROXIES: [&str; 5] = [
    "docker-proxy",
    "rootlessport",
    "pasta",
    "slirp4netns",
    "conmon",
];
/// What a port is for by convention, and whether a browser can open it.
const USUAL: [(u16, &str, bool); 14] = [
    (22, "remote login (SSH)", false),
    (53, "name lookup (DNS)", false),
    (80, "web pages", true),
    (139, "file sharing", false),
    (323, "control of the clock service", false),
    (443, "web pages", true),
    (445, "file sharing", false),
    (631, "printing", true),
    (3306, "a MySQL database", false),
    (5353, "finding devices nearby (mDNS)", false),
    (5355, "finding names nearby (LLMNR)", false),
    (5432, "a PostgreSQL database", false),
    (5900, "screen sharing (VNC)", false),
    (6379, "a Redis database", false),
];
const SECTIONS: [(&str, &str); 5] = [
    ("network", "Open to the network"),
    ("temporary", "Temporary UDP ports"),
    ("blocked", "Blocked by the firewall"),
    ("virtual", "Containers and virtual machines"),
    ("local", "Only this computer"),
];

#[derive(Debug, PartialEq)]
struct Socket {
    tcp: bool,
    address: String,
    interface: Option<String>,
    port: u16,
    programs: Vec<(String, u32)>,
    cgroup: String,
}
/// One line of `ss -Hlntupe`.
fn parse(line: &str) -> Option<Socket> {
    let mut fields = line.split_whitespace();
    let tcp = fields.next()? == "tcp";
    let (address, port) = fields.nth(3)?.rsplit_once(':')?;
    let (address, interface) = match address.split_once('%') {
        Some((a, i)) => (a, Some(i.trim_end_matches(']').to_owned())),
        None => (address, None),
    };
    // users:(("name",pid=1,fd=2),("name",pid=3,fd=4))
    let mut programs: Vec<(String, u32)> = line
        .split_once("users:((\"")
        .map_or("", |(_, rest)| rest)
        .split("(\"")
        .filter_map(|part| {
            let (name, rest) = part.split_once("\",pid=")?;
            Some((name.into(), rest.split(',').next()?.parse().ok()?))
        })
        .collect();
    programs.sort();
    programs.dedup();
    let cgroup = line
        .rsplit_once(" cgroup:")
        .and_then(|(_, rest)| rest.split_whitespace().next());
    Some(Socket {
        tcp,
        address: address.trim_matches(['[', ']']).into(),
        interface,
        port: port.parse().ok()?,
        programs,
        cgroup: cgroup.unwrap_or_default().into(),
    })
}
fn sockets() -> io::Result<Vec<Socket>> {
    Ok(run("ss", &["-Hlntupe"])?
        .lines()
        .filter_map(parse)
        .collect())
}

#[derive(Default)]
struct Networks {
    owner: HashMap<IpAddr, String>,
    /// Bridges that only lead to containers and virtual machines.
    inside: BTreeSet<String>,
    /// The others, with their addresses.
    outside: BTreeMap<String, Vec<String>>,
}
impl Networks {
    fn read() -> io::Result<Self> {
        let found: Vec<Value> = serde_json::from_str(&run("ip", &["-j", "addr"])?)?;
        Ok(Self::parse(&found, |name| {
            let folder = Path::new("/sys/class/net").join(name);
            let Ok(members) = fs::read_dir(folder.join("brif")) else {
                return false;
            };
            // A bridge with a real network card in it is part of that network.
            !members.flatten().any(|m| {
                Path::new("/sys/class/net")
                    .join(m.file_name())
                    .join("device")
                    .exists()
            })
        }))
    }
    fn parse(found: &[Value], inside: impl Fn(&str) -> bool) -> Self {
        let mut all = Self::default();
        for link in found {
            let Some(name) = link["ifname"].as_str() else {
                continue;
            };
            let mut shown = vec![];
            for a in link["addr_info"].as_array().into_iter().flatten() {
                let Some(ip) = a["local"].as_str().and_then(|a| a.parse::<IpAddr>().ok()) else {
                    continue;
                };
                all.owner.insert(ip, name.into());
                // IPv6 has many, which change. They are only shown where there is no other.
                if a["scope"] == "global" {
                    shown.push(ip);
                }
            }
            if name == "lo" {
                continue;
            }
            if inside(name) {
                all.inside.insert(name.into());
            } else if !shown.is_empty() {
                if shown.iter().any(IpAddr::is_ipv4) {
                    shown.retain(IpAddr::is_ipv4);
                }
                shown.truncate(1);
                let shown = shown.iter().map(IpAddr::to_string).collect();
                all.outside.insert(name.into(), shown);
            }
        }
        all
    }
    fn reach(&self, socket: &Socket) -> Reach {
        let ip = socket
            .address
            .parse::<IpAddr>()
            .ok()
            .map(|i| i.to_canonical());
        if ip.is_some_and(|i| i.is_loopback()) {
            return Reach::Local;
        }
        let name = socket
            .interface
            .clone()
            .or_else(|| self.owner.get(&ip?).cloned());
        match name {
            Some(name) if name == "lo" => Reach::Local,
            Some(name) if self.inside.contains(&name) => Reach::Inside,
            name => Reach::Network(name),
        }
    }
}
enum Reach {
    Local,
    Inside,
    /// Through this interface, or through all.
    Network(Option<String>),
}

/// What one zone of firewalld lets in.
#[derive(Default)]
struct Zone {
    everything: bool,
    /// Has rules that Crowsnest doesn't read.
    special: bool,
    ports: Vec<(u16, u16, String)>,
}
impl Zone {
    fn allows(&self, tcp: bool, port: u16) -> Option<bool> {
        let protocol = if tcp { "tcp" } else { "udp" };
        let listed = self
            .ports
            .iter()
            .any(|(first, last, p)| p == protocol && (*first..=*last).contains(&port));
        match self.everything || listed {
            true => Some(true),
            false if self.special => None,
            false => Some(false),
        }
    }
    fn add(&mut self, ports: &Value) {
        for p in ports["data"].as_array().into_iter().flatten() {
            let (Some(range), Some(protocol)) = (p[0].as_str(), p[1].as_str()) else {
                continue;
            };
            let (first, last) = range.split_once('-').unwrap_or((range, range));
            if let (Ok(first), Ok(last)) = (first.parse(), last.parse()) {
                self.ports.push((first, last, protocol.into()));
            }
        }
    }
}
struct Firewall {
    zones: BTreeMap<String, Zone>,
    interfaces: HashMap<String, String>,
    default: String,
    /// Zones for certain senders, whatever the interface.
    senders: Vec<String>,
}
impl Firewall {
    /// Nothing without firewalld. Other firewalls only show their rules to root.
    fn read() -> Option<Self> {
        let mut all = Self {
            zones: BTreeMap::new(),
            interfaces: HashMap::new(),
            default: ask("", "getDefaultZone", None)?.as_str()?.into(),
            senders: vec![],
        };
        let active = ask(".zone", "getActiveZones", None)?;
        for (zone, uses) in active.as_object()? {
            for name in uses["interfaces"].as_array().into_iter().flatten() {
                all.interfaces.insert(name.as_str()?.into(), zone.clone());
            }
            if uses["sources"].as_array().is_some_and(|s| !s.is_empty()) {
                all.senders.push(zone.clone());
            }
        }
        // A policy can let more in than the zone does. This one comes with firewalld.
        let policies = ask(".policy", "getActivePolicies", None).unwrap_or_default();
        let policy = policies.as_object().into_iter().flatten().any(|(name, p)| {
            let host = json!("HOST");
            name != "allow-host-ipv6"
                && p["egress_zones"]
                    .as_array()
                    .is_some_and(|z| z.contains(&host))
        });
        let mut names: BTreeSet<String> = active.as_object()?.keys().cloned().collect();
        names.insert(all.default.clone());
        for name in names {
            let found = ask(".zone", "getZoneSettings2", Some(&name))?;
            let some = |key: &str| found[key]["data"].as_array().is_some_and(|a| !a.is_empty());
            let mut zone = Zone {
                everything: found["target"]["data"] == "ACCEPT",
                special: policy
                    || ["rules_str", "protocols", "source_ports", "forward_ports"]
                        .into_iter()
                        .any(some),
                ports: vec![],
            };
            zone.add(&found["ports"]);
            let list = |v: &Value| -> Vec<String> {
                let names = v["data"].as_array().into_iter().flatten();
                names.filter_map(|s| Some(s.as_str()?.into())).collect()
            };
            let (mut services, mut seen) = (list(&found["services"]), BTreeSet::new());
            while let Some(service) = services.pop() {
                if !seen.insert(service.clone()) {
                    continue;
                }
                match ask("", "getServiceSettings2", Some(&service)) {
                    Some(found) => {
                        zone.add(&found["ports"]);
                        services.extend(list(&found["includes"]));
                    }
                    None => zone.special = true,
                }
            }
            all.zones.insert(name, zone);
        }
        Some(all)
    }
    /// Whether anything gets through to this port. Nothing when that isn't certain.
    fn allows(&self, interfaces: &[&str], tcp: bool, port: u16) -> Option<bool> {
        let zone = |i: &&str| self.interfaces.get(*i).unwrap_or(&self.default);
        let mut zones: BTreeSet<&String> = interfaces.iter().map(zone).collect();
        zones.extend(&self.senders);
        if zones.is_empty() {
            zones.insert(&self.default);
        }
        let answers: Vec<_> = zones
            .into_iter()
            .map(|z| self.zones.get(z)?.allows(tcp, port))
            .collect();
        if answers.contains(&Some(true)) {
            return Some(true);
        }
        answers.iter().all(|a| *a == Some(false)).then_some(false)
    }
}
/// Asks firewalld. busctl neither starts it nor asks for a password.
fn ask(part: &str, method: &str, name: Option<&str>) -> Option<Value> {
    let interface = format!("org.fedoraproject.FirewallD1{part}");
    let mut args = vec![
        "--auto-start=no",
        "--timeout=3",
        "--json=short",
        "call",
        "org.fedoraproject.FirewallD1",
        "/org/fedoraproject/FirewallD1",
        &interface,
        method,
    ];
    if let Some(name) = name {
        args.extend(["s", name]);
    }
    let mut found: Value = serde_json::from_str(&run("busctl", &args).ok()?).ok()?;
    Some(found["data"][0].take())
}

/// The systemd unit at the end of a control group.
pub fn unit(cgroup: &str) -> Option<&str> {
    cgroup.rsplit('/').find_map(|part| {
        [".service", ".socket", ".scope"]
            .iter()
            .find_map(|end| part.strip_suffix(end))
    })
}
/// The container a socket is in: docker-0a1b….scope or libpod-0a1b….scope.
fn container_id(cgroup: &str) -> Option<&str> {
    cgroup.split('/').find_map(|part| {
        let id = part
            .strip_prefix("docker-")
            .or_else(|| part.strip_prefix("libpod-"))?;
        id.get(..12)
            .filter(|id| id.bytes().all(|b| b.is_ascii_hexdigit()))
    })
}
fn for_container(s: &Socket) -> bool {
    container_id(&s.cgroup).is_some()
        || unit(&s.cgroup) == Some("docker")
        || s.programs
            .iter()
            .any(|(name, _)| PROXIES.contains(&name.as_str()))
}
/// The running containers, unless an engine takes too long. Then the ports only lack their names.
fn containers() -> Vec<Value> {
    let (send, receive) = mpsc::channel();
    thread::spawn(move || send.send(crate::containers::list()));
    let Ok(Ok(mut found)) = receive.recv_timeout(Duration::from_secs(4)) else {
        return vec![];
    };
    match found["rows"].take() {
        Value::Array(rows) => rows,
        _ => vec![],
    }
}
fn folder(pid: u32) -> Option<String> {
    let path = fs::read_link(format!("/proc/{pid}/cwd")).ok()?;
    let home = env::var_os("HOME")?;
    match path.strip_prefix(&home) {
        Ok(rest) if rest.as_os_str().is_empty() => None,
        Ok(rest) => Some(format!("~/{}", rest.display())),
        Err(_) => (path != Path::new("/")).then(|| path.display().to_string()),
    }
}

#[derive(Default)]
struct Row {
    about: Vec<String>,
    protocols: BTreeSet<&'static str>,
    addresses: BTreeSet<String>,
    pids: BTreeSet<u32>,
    url: Option<String>,
    uncertain: bool,
}
fn rows(
    sockets: &[Socket],
    networks: &Networks,
    firewall: Option<&Firewall>,
    containers: &[Value],
    temporary: (u16, u16),
) -> Vec<Value> {
    let mut found: BTreeMap<(usize, u16, String), Row> = BTreeMap::new();
    for s in sockets {
        let docker = unit(&s.cgroup) == Some("docker")
            || s.programs.iter().any(|(name, _)| name == "docker-proxy");
        let container = for_container(s)
            .then(|| {
                if let Some(id) = container_id(&s.cgroup)
                    && let Some(c) = containers.iter().find(|c| c["id"] == id)
                {
                    return Some((c, None));
                }
                containers.iter().find_map(|c| {
                    let ports = c["ports"].as_array()?;
                    let port = ports.iter().find(|p| s.tcp && p["port"] == s.port)?;
                    ((c["engine"] == "docker") == docker).then_some((c, port["url"].as_str()))
                })
            })
            .flatten();
        let mut uncertain = false;
        let section = match networks.reach(s) {
            Reach::Local => "local",
            Reach::Inside => "virtual",
            Reach::Network(through) => {
                let through: Vec<&str> = match &through {
                    Some(name) => vec![name],
                    None => networks.outside.keys().map(String::as_str).collect(),
                };
                // Docker lets the network in to its containers itself, past the rules of the zone.
                let allowed = match docker {
                    true => Some(true),
                    false => firewall.and_then(|f| f.allows(&through, s.tcp, s.port)),
                };
                uncertain = firewall.is_some() && allowed.is_none();
                match allowed {
                    Some(false) => "blocked",
                    _ if !s.tcp && (temporary.0..=temporary.1).contains(&s.port) => "temporary",
                    _ => "network",
                }
            }
        };
        let mut about = vec![];
        let name = if let Some((c, _)) = container {
            let engine = if c["engine"] == "docker" {
                "Docker"
            } else {
                "Podman"
            };
            about.push(format!("{engine} container"));
            c["name"].as_str().unwrap_or_default().to_owned()
        } else if let Some((name, pid)) = s.programs.first() {
            about.extend(folder(*pid));
            name.clone()
        } else if let Some(unit) = unit(&s.cgroup) {
            about.push("System service".into());
            unit.replace("\\x2d", "-")
        } else {
            about.push("Belongs to the system or another account".into());
            "Unknown program".into()
        };
        let usual = USUAL.iter().find(|u| u.0 == s.port);
        if let Some((_, text, _)) = usual {
            about.push(format!("Usually {text}"));
        }
        let at = SECTIONS
            .iter()
            .position(|(key, _)| *key == section)
            .unwrap_or(0);
        let row = found.entry((at, s.port, name)).or_insert_with(|| Row {
            about,
            ..Row::default()
        });
        row.protocols.insert(if s.tcp { "TCP" } else { "UDP" });
        let interface = s.interface.as_ref().map(|i| format!("%{i}"));
        row.addresses
            .insert(s.address.clone() + &interface.unwrap_or_default());
        row.uncertain |= uncertain;
        if container.is_none() {
            row.pids.extend(s.programs.iter().map(|(_, pid)| pid));
        }
        if s.tcp && usual.is_none_or(|u| u.2) && row.url.is_none() {
            let host = match s.address.parse::<IpAddr>().map(|i| i.to_canonical()) {
                Ok(i) if i.is_loopback() || i.is_unspecified() => "localhost".into(),
                Ok(i @ IpAddr::V6(_)) => format!("[{i}]"),
                Ok(i) => i.to_string(),
                Err(_) => "localhost".into(),
            };
            let secure = [443, 6443, 8443].contains(&s.port);
            let scheme = if secure { "https" } else { "http" };
            let own = container.and_then(|(_, url)| url.map(String::from));
            row.url = Some(own.unwrap_or(format!("{scheme}://{host}:{}", s.port)));
        }
    }
    found
        .into_iter()
        .map(|((section, port, name), mut row)| {
            if row.uncertain {
                row.about.push("The firewall may limit this".into());
            }
            json!({"section":SECTIONS[section].0,"port":port,"name":name,
                "about":row.about.join("  ·  "),"protocols":row.protocols,
                "addresses":row.addresses,"pids":row.pids,"url":row.url})
        })
        .collect()
}
/// With the containers, when they are known already.
pub fn list(known: Option<Vec<Value>>) -> io::Result<Value> {
    let (networks, firewall) = thread::scope(|scope| {
        let firewall = scope.spawn(Firewall::read);
        (Networks::read(), firewall.join().unwrap_or(None))
    });
    let (sockets, networks) = (sockets()?, networks?);
    let mut containers = match known {
        Some(all) => all,
        None if sockets.iter().any(for_container) => containers(),
        None => vec![],
    };
    containers.retain(|c| c["state"] == "running");
    let range = fs::read_to_string("/proc/sys/net/ipv4/ip_local_port_range").unwrap_or_default();
    let mut ends = range.split_whitespace().filter_map(|n| n.parse().ok());
    let temporary = (ends.next().unwrap_or(32768), ends.next().unwrap_or(60999));
    let mut notes = vec![];
    if firewall.is_none() {
        notes.push("Crowsnest can’t see a firewall’s rules here, so one may still block these.");
    }
    if run("mullvad", &["lan", "get"]).is_ok_and(|t| t.ends_with("block")) {
        notes.push("Mullvad’s local network sharing is off, so it blocks devices nearby while it is connected.");
    }
    // Network cards come before tunnels: their address is the one to give to a device nearby.
    let mut outside: Vec<_> = networks.outside.iter().collect();
    outside.sort_by_key(|(name, _)| {
        !Path::new("/sys/class/net")
            .join(name)
            .join("device")
            .exists()
    });
    let addresses: Vec<Value> = outside
        .into_iter()
        .flat_map(|(name, all)| {
            all.iter()
                .map(move |a| json!({"interface":name,"address":a}))
        })
        .collect();
    let sections: Vec<_> = SECTIONS
        .iter()
        .map(|(key, title)| json!({"key":key,"title":title}))
        .collect();
    Ok(json!({
        "rows":rows(&sockets, &networks, firewall.as_ref(), &containers, temporary),
        "addresses":addresses,"notes":notes,"sections":sections}))
}
/// For the terminal.
pub fn table() -> io::Result<String> {
    let found = list(None)?;
    let mut lines: Vec<String> = vec![];
    let all = found["rows"].as_array().map_or(&[][..], |r| r);
    for (key, title) in SECTIONS {
        let rows: Vec<&Value> = all.iter().filter(|r| r["section"] == key).collect();
        if rows.is_empty() {
            continue;
        }
        if !lines.is_empty() {
            lines.push(String::new());
        }
        lines.push(title.to_uppercase());
        for r in rows {
            let protocols: Vec<&str> = r["protocols"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .collect();
            let text = |key: &str| r[key].as_str().unwrap_or_default();
            let line = format!(
                "{:>5}   {:7}   {:24}   {}",
                r["port"].to_string(),
                protocols.join("+"),
                text("name"),
                text("about")
            );
            lines.push(line.trim_end().into());
        }
    }
    for note in found["notes"].as_array().into_iter().flatten() {
        lines.extend([String::new(), note.as_str().unwrap_or_default().into()]);
    }
    Ok(lines.join("\n"))
}
/// Asks a program of this account to stop, if it still has the port.
pub fn stop(port: &str, pid: &str) -> io::Result<()> {
    let invalid = |_| io::Error::from(io::ErrorKind::InvalidInput);
    let port: u16 = port.parse().map_err(invalid)?;
    let pid: u32 = pid.parse().map_err(invalid)?;
    let listens = || -> io::Result<bool> {
        Ok(sockets()?
            .iter()
            .any(|s| s.port == port && s.programs.iter().any(|(_, p)| *p == pid)))
    };
    // The number may belong to another program by now.
    if !listens()? {
        return Ok(());
    }
    run("kill", &["-TERM", "--", &pid.to_string()])?;
    for _ in 0..20 {
        thread::sleep(Duration::from_millis(150));
        if !listens()? {
            return Ok(());
        }
    }
    Err(io::Error::other(
        "It was asked to stop, but still uses the port",
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    const LINES: &str = r#"tcp LISTEN 0 4096 0.0.0.0:22 0.0.0.0:* ino:1 sk:1 cgroup:/system.slice/sshd.service <->
tcp LISTEN 0 4096 [::]:22 [::]:* ino:2 sk:2 cgroup:/system.slice/sshd.service v6only:1 <->
tcp LISTEN 0 4096 *:3000 *:* users:(("my app",pid=4000001,fd=1),("my app",pid=4000000,fd=1)) uid:1 ino:3 sk:3 cgroup:/user.slice/a.scope v6only:0 <->
udp UNCONN 0 0 *:3000 *:* users:(("my app",pid=4000000,fd=2)) uid:1 ino:3 sk:3 cgroup:/user.slice/a.scope v6only:0 <->
tcp LISTEN 0 4096 [::ffff:127.0.0.1]:900 *:* ino:3 sk:3 cgroup:/system.slice/a\x2db.service <->
udp UNCONN 0 0 127.0.0.53%lo:53 0.0.0.0:* ino:4 sk:4 cgroup:/system.slice/names.service <->
tcp LISTEN 0 4096 172.17.0.1:900 0.0.0.0:* ino:5 sk:5 cgroup:/system.slice/b.service <->
tcp LISTEN 0 4096 0.0.0.0:80 0.0.0.0:* ino:6 sk:6 cgroup:/system.slice/docker.service <->
udp UNCONN 0 0 [fe80::1]%lan0:546 [::]:* ino:7 sk:7 cgroup:/system.slice/c.service <->
udp UNCONN 0 0 0.0.0.0:40000 0.0.0.0:* ino:8 sk:8
tcp LISTEN 0 5 127.0.0.1:81 0.0.0.0:* ino:9 sk:9 cgroup:/system.slice/docker-0123456789abcdef.scope <->"#;

    fn sample(firewall: Option<&Firewall>) -> Vec<(String, u64, String, usize)> {
        let sockets: Vec<Socket> = LINES.lines().filter_map(parse).collect();
        assert_eq!(sockets.len(), 11);
        let links = json!([
            {"ifname":"lo","addr_info":[{"local":"127.0.0.1","scope":"host"}]},
            {"ifname":"lan0","addr_info":[{"local":"192.0.2.5","scope":"global"},{"local":"2001:db8::5","scope":"global"}]},
            {"ifname":"docker0","addr_info":[{"local":"172.17.0.1","scope":"global"}]}]);
        let networks = Networks::parse(links.as_array().unwrap(), |name| name == "docker0");
        assert_eq!(networks.outside["lan0"], ["192.0.2.5"]);
        let containers = [
            json!({"engine":"docker","id":"aaaaaaaaaaaa","name":"web","ports":[{"port":80,"url":"http://localhost:80"}]}),
            json!({"engine":"docker","id":"0123456789ab","name":"host","ports":[]}),
        ];
        rows(&sockets, &networks, firewall, &containers, (32768, 60999))
            .iter()
            .map(|r| {
                let text = |key: &str| r[key].as_str().unwrap().to_owned();
                let count = r["protocols"].as_array().unwrap().len();
                (
                    text("section"),
                    r["port"].as_u64().unwrap(),
                    text("name"),
                    count,
                )
            })
            .collect()
    }
    fn row(section: &str, port: u64, name: &str, count: usize) -> (String, u64, String, usize) {
        (section.into(), port, name.into(), count)
    }
    #[test]
    fn reach() {
        assert_eq!(
            sample(None),
            [
                row("network", 22, "sshd", 1),
                row("network", 80, "web", 1),
                row("network", 546, "c", 1),
                row("network", 3000, "my app", 2),
                row("temporary", 40000, "Unknown program", 1),
                row("virtual", 900, "b", 1),
                row("local", 53, "names", 1),
                row("local", 81, "host", 1),
                row("local", 900, "a-b", 1),
            ]
        );
    }
    #[test]
    fn firewall() {
        let mut zone = Zone::default();
        zone.add(&json!({"data":[["22","tcp"],["3000-3010","udp"]]}));
        let mut firewall = Firewall {
            zones: BTreeMap::from([("home".into(), zone)]),
            interfaces: HashMap::new(),
            default: "home".into(),
            senders: vec![],
        };
        // Docker's port is open all the same.
        let found = sample(Some(&firewall));
        assert_eq!(
            found[..3],
            [
                row("network", 22, "sshd", 1),
                row("network", 80, "web", 1),
                row("network", 3000, "my app", 1),
            ]
        );
        assert!(found.contains(&row("blocked", 3000, "my app", 1)));
        assert!(found.contains(&row("blocked", 40000, "Unknown program", 1)));
        firewall.zones.get_mut("home").unwrap().special = true;
        assert_eq!(firewall.allows(&["lan0"], true, 9), None);
        assert_eq!(firewall.allows(&[], true, 22), Some(true));
        // Open through one network is open.
        firewall.zones.insert(
            "work".into(),
            Zone {
                everything: true,
                ..Zone::default()
            },
        );
        firewall.interfaces.insert("vpn0".into(), "work".into());
        assert_eq!(firewall.allows(&["lan0", "vpn0"], true, 9), Some(true));
    }
    #[test]
    fn programs() {
        let found = parse(LINES.lines().nth(2).unwrap()).unwrap();
        let name = || "my app".to_owned();
        assert_eq!(found.programs, [(name(), 4000000), (name(), 4000001)]);
    }
}
