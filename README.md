<img src="docs/slop-seal.png" width="130" align="right" alt="PiSlop seal: 100% certified slop, open source">
<img src="docs/icon.png" width="128" alt="Crowsnest icon">

# Crowsnest

[Linux with Sway and Waybar](linux/README.md) has its own build and a smaller set of tools.

One macOS app that keeps an eye on everything: a window with a page per tool, and one small panel in the menu bar.
Right-click or Control-click the menu bar item to see how much of your Claude Code and Codex plans you’ve used and when the limits reset.
Closing the window leaves Crowsnest in the menu bar. In Settings (⌘,) you choose which tools show a figure there, in what order, and what you want to be notified about.
On macOS 26 or later, Settings also has a Liquid Glass option: glass cards and buttons, and a see-through main window.

![Crowsnest Overview in dark mode showing sample network speed, processor and memory use, storage, battery, sleep status, agents, projects, containers and ports](docs/screenshot.png)

| Page | Shows |
|---|---|
| Network | Speed, tunnels and who owns them, IP addresses, busiest apps |
| Processor & Memory | Load, memory pressure, and which apps use the most |
| Storage | Free space, and a fast scan of what uses the rest |
| Battery | Real watts, time left, health, and what uses the most energy |
| Stay Awake | Keeps the Mac awake for a set time or until an agent finishes, or whenever any agent is working; also with the lid closed |
| Agents | Which Claude Code and Codex sessions are working or done, with optional notifications |
| Projects | Git projects with uncommitted, unpushed or stashed work, or no remote |
| Containers | Colima and its containers, with start and stop |
| Ports | Which program or container listens on which port, and whether it listens beyond localhost |
| Data Use | Upload and download per interface and tunnel, and the apps behind it, per hour or day |
| History | Free space, data use and battery health per day |

`scripts/build.sh` builds the app, moves it to `~/Applications`, and starts it on first install or if it was running.
Use `scripts/build.sh --no-install` to leave the app in `build/` without installing or starting it.
Needs macOS 14 or later and only the Command Line Tools. `scripts/uninstall.sh` removes the app and its helper.

## How it works
- A tool is only read while a page, the panel, the menu bar or a feature that is switched on needs it. For the menu bar alone
  that is less often: from every 5 seconds for agents to every 5 minutes for projects.
- **Alerts** are off until you choose them. They read only what they need: tunnels every 5 seconds, the rest every 30. Each problem is
  told once, until it is over. The two about data use look at the log once a minute, and tell once a day: over 20 GB in total, or an app
  that uploads over 1 GB in a clock hour. VPN apps are left out of that one, as they carry the traffic of the others.
- **Awake whenever an agent works:** ends 30 seconds after the last agent is done. A command an agent left running counts for an hour,
  so a forgotten server doesn't keep the Mac awake. "Turn off" pauses it until the agents are done.
- **History** is one line of figures a day in `~/Library/Application Support/Crowsnest/history.json`, kept for two years.
  Data use is only counted while Crowsnest runs.
- **Data Use** is kept per hour, interface and app in `usage.sqlite` in the same folder, for two years. Interface totals are the kernel's
  own counters. Apps come from `nettop`, which is asked every 10 seconds, so a connection that opens and closes in between is missed and
  shows as "Not matched to an app". Recording apps can be turned off in Settings. Overall counts only the hardware interfaces, because
  tunnel traffic crosses those too. macOS counts Mullvad's downloads twice on its tunnel; Crowsnest notices that and halves them.
- **Only one copy runs:** a second one shows the first and closes. The default build leaves no app in `build/`, because macOS could open
  that one at login. At each start the app asks macOS for its login setting, which points
  Open at login to the copy in use.
- **Lid closed:** needs a root helper, installed from the Stay Awake page with your password.
  The password dialog installs the helper from the app in your own Applications folder, so only install it if you trust the programs running under your account.
  It accepts three words (`awake`, `normal`, `status`) from your user only. `awake` runs out after 3 minutes unless the app
  repeats it, and the helper retries if restoring sleep fails. It stops at 20% battery or when macOS reports serious heat. When it stops by itself with the lid
  closed and no external display, the Mac goes to sleep. Rebuilding can change the helper; the page then offers to install it again.
- **Agents** reads `~/.claude/sessions` and the logs in `~/.codex/sessions`. Both are undocumented and may change.
  "Show in Rex" finds a Claude session's pane through `REX_BLOCK` in its environment. To switch sessions, Rex needs
  Remote Control turned on in its Settings, under General.
- **Projects** lists the folders you add and the ones directly inside them, if they are Git projects. Only add folders you trust.
  "Open in Rex" goes to a terminal that is already in the project, or starts a session there with the shell you
  choose on the page. It needs Remote Control too.
- **Containers** and **Projects** run `colima`, `docker` and `git`. Git is only used to read.
- **Plan usage limits** come from `claude -p /usage` and `codex app-server`. Crowsnest checks automatically at most once a minute,
  only while the usage panel is open. Both tools ask their own servers, so Crowsnest never reads your logins. Both output formats may change.
- Crowsnest itself sends nothing anywhere, except when you click "Look up" for your public IP (api.ipify.org).

## Checks
- `scripts/check.sh` compares the scanner with `du` on awkward files, at several thread counts and under the sanitizers.
- `~/Applications/Crowsnest.app/Contents/MacOS/Crowsnest --check` tests parsing, the alerts, the history file and the keep-awake rules.
- The same program with `--render <dir> --scan <folder>` saves every page in light and dark.
- For screenshots you can share, use `--render <dir> --sample` with an existing output directory. It uses invented data and UTC times, and ignores `--scan`.

## Bugs and ideas
Open an issue. Pull requests are turned off.

## License
[MIT](LICENSE)

<p align="center"><a href="https://github.com/pislopcom"><img src="docs/pislop-banner.gif" width="468" height="60" alt="Welcome to PiSlop: free Mac apps, 100% open source, 100% slop"></a></p>
