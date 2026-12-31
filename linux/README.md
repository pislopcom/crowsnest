<img src="../docs/slop-seal.png" width="130" align="right" alt="PiSlop seal: 100% certified slop, open source">
<img src="../docs/icon.png" width="128" alt="Crowsnest icon">

# Crowsnest for Linux

Open Crowsnest from the application launcher or click the figures in Waybar. Click an overview card or
a sidebar item to browse. Detail pages support scrolling, text selection and filtering. The overview,
network, processor, battery, agents, ports and sleep inhibitors refresh every five seconds. Use the
refresh button on any page for a new snapshot. Closing the window leaves the bar running.

## Install

Use Rust with edition 2024 and file locking support (1.89 or newer), Python 3 with PyGObject, GTK 4 and libadwaita 1.4 or newer, Sway, Waybar, procps, coreutils and iproute2.
Git, Docker and systemd are needed only for their respective pages.

1. From this folder run `scripts/build.sh`. With `--no-install` it stops after the release build, tests and headless Sway config check.
2. Add `"custom/crowsnest"` to a Waybar module list and put this entry in the configuration object.
   ```json
   "custom/crowsnest": {
     "exec": "~/.local/bin/pislop-crowsnest --waybar",
     "return-type": "json",
     "on-click": "~/.local/bin/pislop-crowsnest --window",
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
- Network shows addresses and link counters. Ports lists listening sockets and the owners visible to your account.
  Processor & Memory ranks processes by lifetime CPU percentage and resident memory. Storage lists mounted filesystems.
  Battery includes watts and health when the driver supplies them.
- Stay Awake lists inhibitors and can request 30 minutes or two hours through the systemd user manager.
  Stop the current timer before starting another. Closing the menu leaves the timer running.
- Projects reads Git status for trusted absolute folders and their immediate subfolders. Set `CROWSNEST_PROJECTS`
  to a colon-separated list in the environment of the process opening the menu. It checks the current branch against local tracking data.
- Agents lists processes named claude or codex for your account. Containers lists Docker containers in the selected context.

This first port lacks the [Mac app's](../README.md) alerts, session and plan tracking, automatic and lid-closed sleep controls,
storage scans, container controls, per-app traffic and disk and battery history. It has no separate settings window.

<p align="center"><a href="https://github.com/pislopcom"><img src="../docs/pislop-banner.gif" width="468" height="60" alt="Welcome to PiSlop: free Mac apps, 100% open source, 100% slop"></a></p>
