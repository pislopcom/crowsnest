<img src="../docs/slop-seal.png" width="130" align="right" alt="PiSlop seal: 100% certified slop, open source">
<img src="../docs/icon.png" width="128" alt="Crowsnest icon">

# Crowsnest for Linux

Open Crowsnest from the application launcher or click the figures in Waybar. Click an overview card or
a sidebar item to browse, and type to filter a page's rows. Pages refresh every five seconds, and Projects and
Storage every 30. Point at a chart to read its values.
The window reads every page once when it opens, so a page shows at once and then refreshes. Closing the window leaves the bar running.
Opening Crowsnest again brings its window forward, also from another workspace.

Right-click the figures to see how much of your Claude Code and Codex plans you’ve used and when the limits reset.
Click beside the popup, press Esc or right-click again to close it.

## Install

Use Rust with edition 2024 and file locking support (1.89 or newer), Python 3 with PyGObject and pycairo, GTK 4 and libadwaita 1.4 or newer, Sway, Waybar, procps, coreutils and iproute2.
Git, Docker or Podman, and systemd are needed only for their respective pages.

1. From this folder run `scripts/build.sh`. With `--no-install` it stops after the release build, tests and headless Sway config check.
2. Add these to the bar's object in Waybar's config. Crowsnest never changes that file itself.
   ```json
   "include": ["~/.local/share/pislop-crowsnest/waybar.jsonc"],
   "modules-right": ["custom/crowsnest", "clock"],
   ```
   The included file says what the module does, and updates replace it. Your list says where it goes, on any side: Waybar doesn't merge
   lists. What your own config says wins, so a `"custom/crowsnest": { … }` there hides the installed one. If the included file is missing,
   Waybar starts without Crowsnest.
3. Optionally import the rules in `waybar.css` in Waybar's stylesheet. They set no text color, so they fit a light and a dark bar. For the shortcut, include
   `include ~/.local/share/pislop-crowsnest/sway.conf` after setting `$mod` in Sway. Adjust the share paths if using a custom XDG_DATA_HOME.
4. Restart Waybar and reload Sway. Waybar runs the monitor. No login service is needed.
   After an update the bar switches to the new version by itself within a few seconds.

For terminal use, run `~/.local/bin/pislop-crowsnest --help` for page names. With no arguments it opens the window.
Use `overview` for everything at a glance or `--menu` for the optional fuzzel menu.
After building, `python3 scripts/check-window.py` briefly opens a test window on the current display.
To remove it, undo the config changes, restart Waybar, reload Sway and run `scripts/uninstall.sh`. History stays on disk.

## What it measures

- The bar updates every five seconds. Network speed uses interfaces with a device in sysfs when available.
  Otherwise it sums all interfaces except loopback, which can count tunnel traffic twice.
- Overview shows what needs attention, the last 10 minutes of processor, memory and network, a card for every other page, the busiest
  programs and the open agent sessions. Attention is for a low battery, a disk over 90% full, memory that programs often wait for, and
  containers that are unhealthy or keep restarting. Everything leads to its page. Projects are looked at every 30 seconds.
- Network shows the speed of each connection and tunnel, which one leads to the internet, your addresses, and the busiest apps.
  Apps are measured over a second and only by their TCP connections, as Linux doesn't count UDP per app.
  Your public address comes from Mullvad when that is connected. Otherwise "Look up" asks api.ipify.org, only when you click it.
- Processor & Memory measures every program over a second, as a share of the whole computer. Helper processes count under the program
  that started them. Memory is what a program has for itself, without shared memory or what was moved to swap.
- The charts of the last 10 minutes come from the bar, which keeps them in `$XDG_RUNTIME_DIR` until you log out.
- Storage lists the disks in this computer. A scan of your home folder, the whole disk or another folder shows which folders and files
  use the most. It stays on one disk, counts a file with several names once, and changes nothing. Sizes are before Btrfs compression,
  and copies that share their contents count in full.
- Battery shows watts, time left, health and charge cycles when the driver supplies them.
- Data Use shows traffic per interface for a day, a week, 30 days or a year. Overall adds up network hardware only, as tunnel traffic
  crosses that too. History shows free space, data use and battery health per day. Only time with the bar running counts.
  One writer saves up to 730 local calendar days in `traffic.json` and `days.json` in `$XDG_STATE_HOME/pislop-crowsnest`
  (default under `~/.local/state`). The last minute can be lost when the bar closes.
- Stay Awake shows which programs hold back sleep. It can keep the computer awake for 30 minutes to 4 hours, until you turn it off, or while
  agents work: that ends 30 seconds after the last one is done. It runs through the systemd user manager.
  A new timer replaces the current one. Closing the window leaves the timer running.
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
  network speed can be short, or as small as possible and always equally wide. The gap between figures and the space beside them are in pixels.
  The bar follows within a few seconds. Icons need Font Awesome in the font list of Waybar's stylesheet.
  Only figures that are on are read: Git projects every five minutes, the disk every minute, containers and ports every 30 seconds.
  The side is up to your Waybar config, which Crowsnest only reads: the page shows where the figures are and which lines belong there.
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

This port lacks the [Mac app's](../README.md) alerts, lid-closed sleep control, staying awake by itself whenever an agent works,
and the log of data use per hour and app. It has no separate settings window.

<p align="center"><a href="https://github.com/pislopcom"><img src="../docs/pislop-banner.gif" width="468" height="60" alt="Welcome to PiSlop: free Mac apps, 100% open source, 100% slop"></a></p>
