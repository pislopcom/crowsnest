<img src="../docs/slop-seal.png" width="130" align="right" alt="PiSlop seal: 100% certified slop, open source">
<img src="../docs/icon.png" width="128" alt="Crowsnest icon">

# Crowsnest for Linux

Open Crowsnest from the application launcher or click the figures in Waybar. Click an overview card or
a sidebar item to browse. Detail pages support scrolling, text selection and filtering. The overview,
network, processor, battery, agents, ports and sleep inhibitors refresh every five seconds. Use the
refresh button on any page for a new snapshot. Closing the window leaves the bar running.
Opening Crowsnest again brings its window forward, also from another workspace.

Right-click the figures to see how much of your Claude Code and Codex plans you’ve used and when the limits reset.
Click beside the popup, press Esc or right-click again to close it.

## Install

Use Rust with edition 2024 and file locking support (1.89 or newer), Python 3 with PyGObject, GTK 4 and libadwaita 1.4 or newer, Sway, Waybar, procps, coreutils and iproute2.
Git, Docker or Podman, and systemd are needed only for their respective pages.

1. From this folder run `scripts/build.sh`. With `--no-install` it stops after the release build, tests and headless Sway config check.
2. Add `"custom/crowsnest"` to a Waybar module list and put this entry in the configuration object.
   ```json
   "custom/crowsnest": {
     "exec": "~/.local/bin/pislop-crowsnest --waybar",
     "return-type": "json",
     "on-click": "~/.local/bin/pislop-crowsnest --window",
     "on-click-right": "~/.local/bin/pislop-crowsnest --usage",
     "exec-on-event": false,
     "restart-interval": 5
   }
   ```
3. Optionally copy the rules in `waybar.css` to Waybar's stylesheet. For the shortcut, include
   `include ~/.local/share/pislop-crowsnest/sway.conf` after setting `$mod` in Sway. Adjust the share path if using a custom XDG_DATA_HOME.
4. Restart Waybar and reload Sway. Waybar runs the monitor. No login service is needed.

For terminal use, run `~/.local/bin/pislop-crowsnest --help` for page names. With no arguments it opens the window.
Use `overview` for a one-second sample or `--menu` for the optional fuzzel menu.
After building, `python3 scripts/check-window.py` briefly opens a test window on the current display.
To remove it, undo the config changes, restart Waybar, reload Sway and run `scripts/uninstall.sh`. History stays on disk.

## What it measures

- The bar updates every five seconds. Network speed uses interfaces with a device in sysfs when available.
  Otherwise it sums all interfaces except loopback, which can count tunnel traffic twice.
- Data Use and History show daily bytes per interface, including tunnels, in local calendar days. Only time with the bar running counts.
  One writer saves up to 730 days in `$XDG_STATE_HOME/pislop-crowsnest/traffic.json` (default under `~/.local/state`).
  The last minute can be lost when the bar closes.
- Network shows addresses and link counters. Processor & Memory ranks processes by lifetime CPU percentage and resident memory. Storage lists mounted filesystems.
  Battery includes watts and health when the driver supplies them.
- Stay Awake lists inhibitors and can request 30 minutes or two hours through the systemd user manager.
  A new timer replaces the current one. Closing the menu leaves the timer running.
  swayidle follows the timer only when its command has a `before-sleep`, `after-resume`, `lock`, `unlock` or `idlehint` entry.
  With only `timeout` entries it still locks the screen or turns it off.
- Projects checks the folders you add and their immediate subfolders every 30 seconds while visible.
  Only choose trusted locations. Git reads the current branch, local tracking counts, changes and stashes.
  No fetch is performed. Click a repository to open its folder. The minus button only stops watching.
  The window saves choices in `$XDG_CONFIG_HOME/pislop-crowsnest/projects.json` (default under `~/.config`).
  For terminal use set `CROWSNEST_PROJECTS` to absolute paths separated by colons. This also seeds the window before the first save.
  Without it, the terminal and the bar use the folders saved by the window.
- Agents reads live Claude session metadata from `~/.claude/sessions` and recent Codex sessions from
  `$CODEX_HOME/sessions` (default under `~/.codex`). It checks the last seven UTC date folders for logs
  modified in the last 12 hours. Codex activity is an estimate based on the last 256 KiB of events.
  Ten minutes of silence makes an unfinished session inactive. A completed turn does not imply a closed window.
  Click a session to open its working folder.
  **Show in Rex** or **Show in Ghostty** switches to the terminal the agent runs in. It never launches an agent or resumes a conversation.
  Live terminals appear first. Claude supplies the process ID. Codex clients without a unique open session log
  appear separately as Live. Saved sessions without a linked terminal have a disabled button.
  For [Rex](https://www.superlogical.com/rex), Crowsnest focuses the pane in your personal server and opens a `rex://`
  link to its tab, so it needs `rex` and a client that handles these links, such as Rex Rune.
  For Ghostty, the window asks it to present the terminal surface, then uses Sway activation changes or a unique
  session name in the window title to find the window. If necessary, choose from the running Ghostty windows.
  Crowsnest remembers that choice while both windows stay open. Tab selection needs Ghostty’s GTK action.
  Crowsnest does not display or save conversation text.
- Plan usage comes from `claude -p /usage` and `codex app-server`, using their existing sign-ins. It is read when the
  popup opens, at most once a minute unless you press Refresh. The last figures stay in `$XDG_RUNTIME_DIR` until you log out.
  With `gtk4-layer-shell` the popup opens under the pointer, beside the bar. Without it, it is an ordinary small window.
- Menu Bar chooses what Waybar shows and in what order: processor, memory, network, battery, free disk space, the Stay Awake timer,
  working agents, projects with loose ends, running containers and ports in use. Labels can be words, icons or none, and the
  network speed can be short. The bar follows within a few seconds. Icons need Font Awesome in the font list of Waybar's stylesheet.
  Only figures that are on are read: Git projects every five minutes, the disk every minute, containers and ports every 30 seconds.
  The choice is saved in `$XDG_CONFIG_HOME/pislop-crowsnest/bar.json`. `pislop-crowsnest bar` prints what the bar would show.
- Ports shows which program, service or container listens on which port, and who can reach it: other devices on the network,
  only containers and virtual machines, or only this computer. Ports that firewalld blocks are listed apart.
  It reads firewalld's zones without a password, but not rich rules or policies: then it says that the firewall may limit a port.
  Other firewalls only show their rules to root, so the page says that one may still block a port. It never tests from outside.
  Docker lets the network in to its containers past those zones, so their ports count as open. Without Docker's userland proxy they aren't listed.
  Copy a port's address for another device, open it in the browser, or ask a program of your own account to quit.
- Containers shows Docker's containers in the selected context and your own account's Podman containers, with processor and memory use.
  When both are in use, each has a section of its own. Click its heading to collapse it.
  Containers of the same Compose project, pod or k3d cluster are grouped. Podman containers of root or other accounts aren't shown.
  Start, stop, restart or resume them, and read the last 500 lines of their logs, which follow while that window is open.
  A port opens in the browser. Its tooltip says when other devices may reach it. Crowsnest never deletes a container, but Docker
  and Podman delete one started with `--rm` when it stops, so Crowsnest asks first.

This first port lacks the [Mac app's](../README.md) alerts, automatic and lid-closed sleep controls,
storage scans, per-app traffic and disk and battery history. It has no separate settings window.

<p align="center"><a href="https://github.com/pislopcom"><img src="../docs/pislop-banner.gif" width="468" height="60" alt="Welcome to PiSlop: free Mac apps, 100% open source, 100% slop"></a></p>
