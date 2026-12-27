# StatusBar

<img width="1803" height="51" alt="image" src="https://github.com/user-attachments/assets/17ff03fd-3c4f-4493-8d73-3fed147de346" />

https://github.com/user-attachments/assets/ff474554-a8e3-4ccc-91ff-edb0f0bb1ed2

> A Swift-native custom status bar for macOS, inspired by [sketchybar](https://github.com/FelixKratz/SketchyBar).

[![CI](https://github.com/hytfjwr/StatusBar/actions/workflows/ci.yml/badge.svg)](https://github.com/hytfjwr/StatusBar/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/hytfjwr/StatusBar?logo=github)](https://github.com/hytfjwr/StatusBar/releases/latest)
[![Homebrew](https://img.shields.io/badge/Homebrew-hytfjwr/tap-FBB040?logo=homebrew&logoColor=white)](https://github.com/hytfjwr/homebrew-tap)
[![Swift 6.2](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)](https://www.swift.org)
[![macOS 26+](https://img.shields.io/badge/macOS-26+-000000?logo=apple&logoColor=white)](https://developer.apple.com/macos/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

---

## Requirements

- **macOS 26** or later
- **Xcode 26** or later ([download](https://developer.apple.com/download/)) — only for building from source

## Installation

### Homebrew (recommended)

```bash
brew tap hytfjwr/tap
brew install --cask statusbar
```

### Build from Source

```bash
git clone https://github.com/hytfjwr/StatusBar.git
cd StatusBar
make run-dev   # Debug build
make run-app   # Release build
```

### Code signing and Gatekeeper

Releases since v0.20.4 are signed with a self-signed certificate named "StatusBar Self-Signed". They are **not notarized** by Apple: there is no Developer ID. The Homebrew cask removes the quarantine attribute after install (`xattr -cr` on `StatusBar.app`), which is why Gatekeeper does not block the app. Installing through the cask therefore means trusting the GitHub release and the [hytfjwr/tap](https://github.com/hytfjwr/homebrew-tap) cask, without Apple's notarization check.

Because every release is signed with the same certificate, macOS keeps the privacy permissions you granted (Apple Events, Bluetooth, Calendars, Microphone) across updates. A name can be copied by anyone, so to check that an app really carries this certificate, compare its SHA-1 fingerprint:

```bash
cd "$(mktemp -d)" && codesign -d --extract-certificates /Applications/StatusBar.app && shasum -a 1 codesign0
# 25f2829e44f7257e5a556082dfd719830ab22d50  codesign0
```

Builds from source are signed ad hoc unless you pass `SIGN_IDENTITY`.

## Built-in Widgets

| Widget | Description | Update |
|--------|-------------|--------|
| Apple Menu | System actions & preferences | Event |
| Front App | Currently focused application | Event |
| CPU Graph | Real-time CPU usage mini-graph, per-core & top-process popup | 2s |
| Memory Graph | RAM usage mini-graph, memory breakdown & top-process popup | 2s |
| Network | Upload / download speeds, SSID / IP / per-interface popup | 2s |
| Battery | Charge level & charging state | 60s |
| Volume | Volume level with popup control | Event |
| Bluetooth | Connected device count, AirPods L/R/Case battery in popup | 10s |
| Disk Usage | Disk utilization percentage | 30s |
| Mic / Camera | Active mic/camera indicator | Event |
| Input Source | Keyboard input source | Event |
| Time | Clock (customizable format) | 2s |
| Date | Date & calendar events | Event |
| Focus Timer | Pomodoro-style timer | Event |
| Chevron | Section separator | — |

## Plugins

StatusBar supports third-party plugins distributed as `.statusplugin.zip` archives via GitHub Releases. Install and manage plugins through the Preferences UI, the `sbar plugins` CLI, or by hand-editing `plugins.yml`.

<img width="722" height="673" alt="Plugin Management UI" src="https://github.com/user-attachments/assets/9eed1e64-fda5-48d9-88a6-03f885442770" />

### Manifest & lockfile

Plugin state lives in two YAML files alongside `config.yml`:

- **`~/.config/statusbar/plugins.yml`** — declarative manifest. Each entry is `source: github:owner/repo` plus `version: "1.2.0"` (exact) or `version: latest`. Sources are compared without case and without a trailing `.git`, so `github:Owner/Repo.git` names the same plugin as `github:owner/repo`; only one `.git` is dropped, and a source that does not parse (such as `github:owner/repo.git.git`), in plugins.yml or plugins-lock.yml, stops a sync before anything changes. It holds no secrets, so it can live in your dotfiles, but it decides which code StatusBar downloads and runs: review changes to it as you would a script, and prefer exact versions over `latest` for repositories you do not control.
- **`~/.config/statusbar/plugins-lock.yml`** — resolved snapshot. Auto-generated and updated by sync; records the resolved version, asset URL, and zip SHA-256 needed to reinstall the same versions on another machine. Versions are recorded without a leading `v` (release `v1.2.0` is recorded as `1.2.0`), not as the exact tag. Entries created when `plugins.yml` was first generated from installed plugins have no asset URL or checksum until the next regular sync records them.

GUI install/uninstall, manual edits, `sbar plugins install/uninstall`, and `sbar plugins sync` all update the same files. A "Sync Plugins" button in Preferences (and `sbar plugins sync`) reconciles the manifest with what's installed: missing plugins are downloaded, declared updates applied, and plugins removed from `plugins.yml` are auto-uninstalled. Each plugin's result is reported on its own: one that fails or that you decline in the confirmation dialog does not stop the others. When any entry fails or is declined, plugins no longer in `plugins.yml` are kept (with their lockfile entries) until a sync goes through, since the failed entry may be meant to replace one, and a sync that installs, updates and removes nothing does not rewrite `plugins-lock.yml` (undoing an update can still put an entry back). The Preferences button loads what it installed right away, while an update of a plugin whose code StatusBar has already loaded takes effect after a restart, because that code cannot be removed until StatusBar quits (the previous version keeps running until then); `sbar plugins sync` places new and updated plugins on disk, and they are loaded at the next start of StatusBar; an update that does not load then is undone while its previous version is still there (see below, including the known limits). A missing or empty `plugins.yml` does not count as "no plugins" while plugins are installed from it: sync, install and uninstall refuse to run until it is restored. To remove every plugin, write `plugins: []`. While either file cannot be read, or changes on disk during an operation, nothing is changed.

Run `sbar plugins sync --frozen` to install the versions recorded in the lockfile instead of resolving them — useful for restoring a known-good environment. It does not look up releases or `latest` through the GitHub API and ignores the versions in `plugins.yml`. For each entry, a plugin is left alone only when it is installed from the same source at the locked version and its folder is in place, holds the locked plugin id, and passes the checks the loader runs before loading (manifest, StatusBarKit compatibility, dylib, owner and permissions). A local plugin never counts as the locked one. Otherwise the plugin is downloaded from the asset URL recorded in the lockfile (still a GitHub download) and refused if its zip SHA-256 differs from the recorded one, if the URL is not a release download of the locked repository, or if the downloaded plugin is not the locked plugin id. A regular sync skips a plugin the same way. An entry with no complete lockfile record fails. As in a regular sync, plugins installed from GitHub that are not in `plugins.yml` are uninstalled; local plugins (bundles placed in the plugins folder directly, such as a plugin's `make dev` build) are never removed by sync.

A frozen request never joins a regular sync that is already running (or the other way round): it waits for it and then runs on its own. Like a regular sync, the command returns at once and reports the result as a notification.

From the CLI:

```bash
sbar plugins install hytfjwr/statusbar-plugin-spotify       # latest release
sbar plugins install hytfjwr/statusbar-plugin-spotify --version 0.3.0
sbar plugins install https://github.com/hytfjwr/statusbar-plugin-spotify  # clone URLs work too
sbar plugins uninstall hytfjwr/statusbar-plugin-spotify
```

Install resolves `--version` against GitHub releases (omit it to pick `latest`, or to keep a version already pinned in `plugins.yml`), downloads the `.statusplugin.zip` asset, asks in StatusBar for confirmation before placing it (see below; the command waits for the answer, and a declined or unanswered dialog installs nothing), updates the manifest + lockfile, and loads a newly installed plugin so the widget appears without restart. An update of a plugin whose code is already loaded takes effect after a restart: StatusBar cannot remove that code while it runs, so the previous version keeps running until then, and the command says `Restart StatusBar to load v…`. `sbar plugins list` marks every plugin whose installed version waits for a restart with `[restart required]`; with `--json`, both commands report it as `restartRequired`. A plugin that is already installed at that version is left as it is, and one turned off in Preferences is installed but not loaded. When an update does not load, the previous version, its registry entry and its lockfile entry are put back and the command reports the failure; a first install that does not load stays installed and is listed under load errors. If the new version cannot be recorded in `plugins.yml` or `plugins-lock.yml`, the install is undone the same way. StatusBar records each install and update in `plugins/.pending-updates.json` before it changes anything, and the next start uses that record to settle one that a crash or a quit cut off: an update that got as far as recording its version is kept if the new version loads, anything earlier is undone, and the previous version is deleted only after the new one has loaded and is still in place. If the previous version has gone missing and the installed copy is not it, the update cannot be undone: the plugin is not loaded and a notification says so; uninstall it and install it again. An undo puts a lockfile entry back only while it is still the one the update wrote, so an entry you edited is kept. If that file cannot be read, StatusBar keeps every previous version, does not load the plugins that have one, and pauses installs, updates and uninstalls until the file is fixed or removed and StatusBar restarts. An update keeps the data files a plugin stores in its own folder (files that are not code; a file the new version ships itself wins). Other entries of the old version, such as folders, are not kept, and a notification names them; a data file over 1 MiB stops the update. Uninstall reverses all of that. A local plugin (see below) can be uninstalled the same way, by the GitHub repository its `manifest.json` names as `homepage`, or with the trash button in Preferences, which asks first: its folder moves to the Trash, since StatusBar cannot download it again, and `plugins.yml` and `plugins-lock.yml` stay as they are, so a plugin they list is downloaded again by the next sync.

Known limits of installs and updates:

- If you edit `plugins-lock.yml` after `sbar plugins sync` placed an update and before StatusBar restarts, the restart can keep that update even though its checksum is no longer the pinned one.
- If `plugins/.pending-updates.json` cannot be read after a crash during a plugin's first install, that plugin can still load.
- When an update joins an earlier one that was placed but not loaded yet and is undone after a temporary registry error, the sync can write the earlier update's checksum back while the previous version is installed.
- After a crash during a first install while there is no `plugins.yml` yet, the next start can add that plugin to `plugins.yml` and `plugins-lock.yml` before it undoes the install.
- When two installs of the same plugin overlap, the version that gets loaded, and reported, can be the later one.
- Turning on a plugin that was not loaded can call its widgets' `start()` more than once.
- A file the new version ships with the same name as a data file of the old version replaces that data file without a notification, whatever its size.

Plugins installed from GitHub are placed in `~/.config/statusbar/plugins/<plugin id>.statusplugin` (plugins installed earlier keep their folder). A bundle you put there yourself, such as a plugin's `make dev` build, may use any folder name; StatusBar registers it as a local plugin. Keep one copy of each plugin: a local copy of a plugin that is also installed from `plugins.yml` is not loaded (Preferences lists it under load errors), and installing a plugin from GitHub is refused while a local copy of it is in the folder, so neither `sbar plugins install` nor a sync replaces a local plugin. To move from a local copy to the published version, press Update in Preferences (shown when the repository the plugin names as `homepage` has a newer release) and confirm the replacement: the published version takes over the local copy's folder and is added to `plugins.yml` and `plugins-lock.yml`, and the local copy is deleted once the new version loads. If it does not load, the local copy, its registry entry and both files' entries are put back. Or uninstall the local copy first. To try a development build of an installed plugin, uninstall the installed one first. A repository keeps one plugin id: an update whose release changes the plugin id is refused; uninstall the plugin and install it again.

### Plugin trust

A plugin is a dynamic library loaded into StatusBar. It runs with your user account's access and with the privacy permissions you granted StatusBar. Install only plugins whose author you trust.

What StatusBar checks today (v0.20.4):

- Plugin zips are downloaded over HTTPS from GitHub releases.
- Plugins are loaded only from a plugins folder that you own and no other user can write to, and each plugin's folder, `manifest.json` and `plugin.dylib` must be yours and not writable by others either. If the plugins folder was writable by others, StatusBar removes that access and loads nothing until you have checked the plugins in it and restarted. Only owner and permission bits are checked, not ACLs or the folders above it.
- `plugins-lock.yml` records the SHA-256 of each downloaded zip. Every sync (frozen or not), `sbar plugins install` and the Preferences UI compare a download of a version the lockfile already records with that hash, before unpacking it, and refuse a different file. A version the lockfile has not seen yet is trusted on first use and its hash recorded. The `sha256` in a plugin's own `manifest.json` is not used for this: it ships in the same archive, so it says nothing about who made it.
- Before a downloaded plugin is placed, StatusBar shows its id, repository, version and the start of its zip SHA-256, and asks you to confirm (Cancel is the default button; an alert left unanswered for two minutes counts as declined). It asks for every first install, every change from the installed version (even to a version the lockfile records), a download for a lockfile entry that has no checksum yet, and every replacement of a local plugin. It does not ask when the lockfile already records this plugin, version and checksum and the installed version stays the same, such as restoring a deleted plugin folder or restoring `plugins.yml` and `plugins-lock.yml` onto a new machine.
- Plugins are not signature-checked: an unsigned plugin installs like any other. The exception is official plugins (installed from `hytfjwr/statusbar-plugin-*`): before loading one, StatusBar checks that its `plugin.dylib` is signed with the StatusBar certificate under the plugin's id, and for now only warns (and loads it) when it is not; update the plugin to fix that.

Planned, not yet released:

- Official plugins whose code signature cannot be verified are refused instead of loaded with a warning.

### Official Plugins

| Plugin | Description | Update |
|--------|-------------|--------|
| [AeroSpace](https://github.com/hytfjwr/statusbar-plugin-aerospace) | Tiling window manager workspace indicator | Event |
| [Spotify](https://github.com/hytfjwr/statusbar-plugin-spotify) | Now playing track title & artist | Event |
| [Docker](https://github.com/hytfjwr/statusbar-plugin-docker) | Running container count | 10s |
| [VPN](https://github.com/hytfjwr/statusbar-plugin-vpn) | VPN connection status | 5s |
| [Claude](https://github.com/hytfjwr/statusbar-plugin-claude) | Claude API usage & status | Event |

Install from Preferences > Plugins > Add Plugin using `hytfjwr/<plugin-name>`.

### Create Your Own

Use the [plugin template](https://github.com/hytfjwr/statusbar-plugin-template) to get started.

## Configuration

A default config is generated at `~/.config/statusbar/config.yml` on first launch. The file is hot-reloaded — edits are applied instantly without restarting. All settings are also available through the Preferences window (Apple Menu > Preferences).

Plugin state is split across `plugins.yml` (declarative manifest) and `plugins-lock.yml` (resolved versions and checksums) in the same directory — see [Plugins](#plugins) for details.

<details>
<summary>Bar</summary>

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `height` | number | 40 | Bar height in pixels |
| `cornerRadius` | number | 12 | Corner radius in pixels |
| `margin` | number | 8 | Margin from screen edges |
| `yOffset` | number | 4 | Vertical offset from top |
| `widgetSpacing` | number | 6 | Space between widgets |
| `widgetPaddingH` | number | 6 | Horizontal padding inside each widget |

</details>

<details>
<summary>Appearance</summary>

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `accent` | hex color | `#007AFF` | Accent color |
| `green` | hex color | `#34C759` | Green semantic color |
| `yellow` | hex color | `#FF9F0A` | Yellow semantic color |
| `red` | hex color | `#FF3B30` | Red semantic color |
| `cyan` | hex color | `#64D2FF` | Cyan semantic color |
| `purple` | hex color | `#BF5AF2` | Purple semantic color |
| `barTint` | hex color | `#000000` | Bar background tint color |
| `barTintOpacity` | number | 0.0 | Bar tint opacity (0.0–1.0) |
| `textPrimaryOpacity` | number | 1.0 | Primary text opacity |
| `textSecondaryOpacity` | number | 0.55 | Secondary text opacity |
| `textTertiaryOpacity` | number | 0.30 | Tertiary text opacity |
| `shadowEnabled` | bool | true | Drop shadow on bar |
| `popupCornerRadius` | number | 10 | Popup corner radius |
| `popupPadding` | number | 12 | Popup internal padding |

</details>

<details>
<summary>Typography</summary>

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `iconFontSize` | number | 13 | Icon font size (pt) |
| `labelFontSize` | number | 13 | Label font size (pt) |
| `smallFontSize` | number | 11 | Small text font size (pt) |
| `monoFontSize` | number | 12 | Monospace font size (pt) |

</details>

<details>
<summary>Graphs</summary>

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `width` | number | 30 | Graph width in pixels |
| `height` | number | 14 | Graph height in pixels |
| `dataPoints` | integer | 50 | Number of data points to display (values outside 2–1000 are limited to that range) |
| `cpuColor` | hex color | `#007AFF` | CPU graph color |
| `memoryColor` | hex color | `#34C759` | Memory graph color |

</details>

<details>
<summary>Behavior</summary>

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `autoHide` | bool | true | Auto-hide bar at top edge |
| `autoHideDwellTime` | number | 0.3 | Seconds before hiding |
| `autoHideFadeDuration` | number | 0.2 | Fade animation duration (s) |
| `launchAtLogin` | bool | false | Launch at system startup |

</details>

<details>
<summary>Notifications</summary>

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `batteryLow` | bool | false | Enable low battery alert |
| `batteryThreshold` | number | 20.0 | Battery level (%) to trigger |
| `cpuHigh` | bool | false | Enable high CPU alert |
| `cpuThreshold` | number | 90.0 | CPU usage (%) to trigger |
| `cpuSustainedDuration` | number | 5.0 | Seconds above threshold before alert |
| `memoryHigh` | bool | false | Enable high memory alert |
| `memoryThreshold` | number | 90.0 | Memory usage (%) to trigger |
| `memorySustainedDuration` | number | 5.0 | Seconds above threshold before alert |
| `bluetoothBatteryLow` | bool | false | Enable low Bluetooth device battery alert (AirPods L/R, Magic Mouse, …) |
| `bluetoothBatteryThreshold` | number | 20.0 | Device battery level (%) to trigger |

</details>

<details>
<summary>Widget Layout</summary>

Each widget entry in the `widgets` array:

| Key | Type | Description |
|-----|------|-------------|
| `id` | string | Widget identifier (e.g. `"time"`, `"cpu"`, `"battery"`) |
| `section` | string | Position: `"left"`, `"center"`, or `"right"` |
| `sortIndex` | integer | Order within the section |
| `visible` | bool | Whether the widget is displayed |

</details>

<details>
<summary>Example config</summary>

```yaml
bar:
  height: 40
  cornerRadius: 12
  margin: 8
  yOffset: 4

appearance:
  accent: "#007AFF"
  barTint: "#000000"
  barTintOpacity: 0.0
  shadowEnabled: true

behavior:
  autoHide: true
  autoHideDwellTime: 0.3
  launchAtLogin: false

widgets:
  - id: apple-menu
    section: left
    sortIndex: 0
    visible: true
  - id: front-app
    section: left
    sortIndex: 1
    visible: true
  - id: time
    section: right
    sortIndex: 0
    visible: true
  - id: battery
    section: right
    sortIndex: 1
    visible: true
```

</details>

### Custom Script Widgets

Define your own status bar items with a shell command — no plugin required. Add entries under `customWidgets:` at the top level of `config.yml`:

```yaml
customWidgets:
  - id: k8s-context
    position: right
    icon: "⎈"
    script: "kubectl config current-context"
    interval: 30
    clickScript: "open -a Lens"
    timeout: 5
```

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| `id` | string | *(required)* | Unique identifier. Letters, digits, `-`, and `_` only |
| `script` | string | *(required)* | Shell command run via `bash -c` |
| `position` | string | `right` | `left`, `center`, or `right` |
| `icon` | string | — | Emoji or short text shown before the label |
| `sfSymbol` | string | — | SF Symbol name shown before the label (used if `icon` is not set) |
| `interval` | number | 30 | Seconds between script runs. `0` disables the timer (runs once at start, and again on click) |
| `clickScript` | string | — | Shell command run when the widget is clicked. If omitted, clicking re-runs `script` |
| `timeout` | number | 5 | Script timeout in seconds (clamped to 1–30) |

By default the widget displays the first line of the script's stdout as its label. For richer output, print a JSON object instead:

```json
{"text": "3 pods", "icon": "⎈", "sfSymbol": "circle.fill", "color": "#FF3B30"}
```

Any stdout starting with `{` is parsed this way; all fields are optional and override the corresponding `customWidgets` entry values for that update. This lets a script change its icon, label, or color dynamically (e.g. turn red when a check fails).

Custom widgets are hot-reloaded along with the rest of `config.yml` — add, edit, or remove an entry and save the file to see the change immediately.

> **Treat `config.yml` like a script.** `script` and `clickScript` run arbitrary shell commands as your user, with the privacy permissions granted to StatusBar, and edits take effect as soon as the file is saved. Do not use a `config.yml` (or a dotfiles repository providing one) from a source you would not run a shell script from, and keep it writable only by you.

## CLI (`sbar`)

StatusBar includes a command-line tool `sbar` for controlling the app from the terminal or scripts. It communicates with the running app via Unix domain socket.

The app checks the code signature of every process that connects, and serves it only if it is signed with the hardened runtime and:

- for release builds (signed with the StatusBar release certificate): it has the signing identifier `io.github.hytfjwr.StatusBar.sbar` and is signed with that same certificate;
- for any other build (ad hoc development builds, or builds signed with another certificate): it is the exact `sbar` binary next to the app's executable (same cdhash).

Anything else is refused, including a separately built `sbar` and the `sbar` of v0.20.4 and earlier (signed without that identifier and without the hardened runtime). The check identifies the program on the other end of the socket, not who started it: any process running as your user can still run the bundled `sbar` itself.

When installed via Homebrew, `sbar` is automatically available on your PATH. For development builds, run `make run-dev` and then `make install-cli`, which links the `sbar` inside the debug bundle onto your PATH.

### Commands

```bash
# List all widgets
sbar list
sbar list --json

# Get widget details
sbar get battery
sbar get cpu-graph --json

# Set widget settings
sbar set battery showPercentage=true
sbar set cpu-graph visible=false
sbar set time format="HH:mm:ss"

# Set global preferences
sbar set --global bar.height=44
sbar set --global appearance.accent=#FF0000
sbar set --global behavior.autoHide=false

# Send custom events to plugin widgets
sbar trigger com.example.myapp.deploy_finished
sbar trigger com.example.myapp.count --payload 42
sbar trigger com.example.myapp.deploy --payload '{"repo":"myapp","status":"ok"}'

# Subscribe to real-time events (NDJSON stream)
sbar subscribe front_app_switched volume_changed config_reloaded

# Wildcard: subscribe to all battery events
sbar subscribe 'battery_*'

# Subscribe to all events
sbar subscribe '*'

# Pipe events to jq for filtering
sbar subscribe front_app_switched | jq '.payload'

# Toast notifications
sbar toast --title "Deploy done" --message "v1.2.3 shipped" --level success
sbar toast --title "CPU Warning" --level warning --duration 10
sbar toast --title "Error" --level error --action-label "Open Logs" --action "open /var/log"

# Plugin manifest (reads/writes ~/.config/statusbar/plugins.yml)
sbar plugins list
sbar plugins list --json
sbar plugins sync
sbar plugins sync --frozen                # install the versions in plugins-lock.yml without looking up releases (may download recorded assets)
sbar plugins install owner/repo           # accepts owner/repo, github:owner/repo, or https URL
sbar plugins install owner/repo --version 1.2.0
sbar plugins install owner/repo --json    # emit InstalledPluginDTO for scripts
sbar plugins uninstall owner/repo

# Relaunch the app
sbar reload
```

Use `--json` for machine-readable output (pipe to `jq` for filtering).

`sbar get bluetooth --json` includes live connected-device state alongside settings:

- `settings.state.deviceCount` — number of connected devices
- `settings.state.devices` — JSON-encoded array of `{id, name, category, battery?, batteryLeft?, batteryRight?, batteryCase?}`. Decode with `jq -r '.settings["state.devices"] | fromjson'`.

<details>
<summary>Event subscription</summary>

`sbar subscribe` keeps the connection open and streams events as newline-delimited JSON (NDJSON) to stdout. Supports wildcard patterns — a name ending in `*` matches any event with that prefix (e.g., `battery_*` matches `battery_changed`, `battery_charging_changed`, `battery_low`).

**Raw events** (emitted on every value change):

| Event | Payload | Source |
|-------|---------|--------|
| `battery_changed` | `percent`, `charging`, `hasBattery` | Battery widget |
| `cpu_updated` | `percent` | CPU graph widget |
| `memory_updated` | `percent` | Memory graph widget |
| `network_updated` | `downloadBytesPerSec`, `uploadBytesPerSec` | Network widget |
| `disk_updated` | `usedPercent`, `usedBytes`, `totalBytes` | Disk widget |
| `volume_changed` | `volume`, `muted` | Volume widget |
| `mic_camera_changed` | `micActive`, `cameraActive` | Mic/Camera widget |

**State transition events** (emitted on discrete state changes):

| Event | Payload | Trigger |
|-------|---------|---------|
| `front_app_switched` | `appName`, `bundleID` | Active app changes |
| `battery_charging_changed` | `charging` | Charger plugged/unplugged |
| `input_source_changed` | `abbreviation` | Keyboard source switched |
| `volume_muted` | — | Audio muted |
| `volume_unmuted` | — | Audio unmuted |
| `mic_activated` / `mic_deactivated` | — | Microphone starts/stops |
| `camera_activated` / `camera_deactivated` | — | Camera starts/stops |
| `bluetooth_devices_changed` | `connectedCount`, `deviceNames`, `devices[]` (`name`, `category`, optional `battery`/`batteryLeft`/`batteryRight`/`batteryCase`) | Device list changes |
| `bluetooth_device_connected` | `name`, `category` | New device connected |
| `bluetooth_device_disconnected` | `name` | Device disconnected |
| `focus_timer_started` | `mode`, `durationSeconds` | Timer started |
| `focus_timer_stopped` | — | Timer cancelled |
| `focus_timer_completed` | `mode` | Timer finished |
| `calendar_next_event_changed` | `title`, `startDate`, `timeUntilStartSeconds` | Next event changes |
| `bluetooth_battery_low` | `deviceName`, `component` (`"left"`/`"right"`/`null`), `percent`, `threshold` | Connected device battery drops below threshold |

**Threshold events** (emitted when crossing configured boundaries):

| Event | Payload | Trigger |
|-------|---------|---------|
| `battery_low` | `percent`, `threshold` | Battery drops below threshold |
| `cpu_high` | `usagePercent`, `threshold`, `sustainedSeconds` | CPU sustained above threshold |
| `memory_high` | `usagePercent`, `threshold`, `sustainedSeconds` | Memory sustained above threshold |
| `disk_high` | `usedPercent`, `threshold` | Disk crosses 80% or 90% |

**Infrastructure events:**

| Event | Trigger |
|-------|---------|
| `config_reloaded` | Config file hot-reloaded from disk |

Each line is a JSON object:

```json
{"event":"front_app_switched","timestamp":1711411234.56,"payload":{"appName":"Safari","bundleID":"com.apple.Safari"}}
```

Examples:

```bash
# React to focus timer completion
sbar subscribe focus_timer_completed | while read -r line; do
  osascript -e 'display notification "Break time!" with title "Focus Timer"'
done

# Log all battery events
sbar subscribe 'battery_*' | jq -c '{event, payload}'

# Monitor privacy indicators
sbar subscribe mic_activated mic_deactivated camera_activated camera_deactivated
```

The stream ends when the app quits or the connection is interrupted (Ctrl-C).

</details>

<details>
<summary>Trigger events</summary>

`sbar trigger` sends custom events to plugin widgets that have subscribed to them via `subscribedEvents`. Plugins receive events through the `handleEvent(_:)` callback.

```bash
sbar trigger <event> [--payload <value>]
```

| Argument | Required | Description |
|----------|----------|-------------|
| `<event>` | Yes | Fully-qualified event name (e.g. `com.example.myapp.deploy_finished`) |
| `--payload` | No | Event payload — parsed as JSON if valid, otherwise treated as a plain string |

Payload examples:

```bash
sbar trigger com.example.myapp.ping                              # no payload
sbar trigger com.example.myapp.count --payload 42                # number
sbar trigger com.example.myapp.status --payload "building"       # string
sbar trigger com.example.myapp.deploy --payload '{"status":"ok"}' # JSON object
```

</details>

<details>
<summary>Toast notifications</summary>

`sbar toast` displays a Liquid Glass notification panel below the bar. Toasts stack vertically (up to 4) and auto-dismiss after a configurable duration.

```bash
sbar toast --title <text> [options]
```

| Option | Default | Description |
|--------|---------|-------------|
| `--title` | (required) | Toast title |
| `--message` | — | Body text |
| `--icon` | (per level) | SF Symbol name |
| `--level` | `info` | `info`, `success`, `warning`, `error` |
| `--duration` | `5` | Auto-dismiss seconds (`0` = persistent) |
| `--action-label` | — | Action button label |
| `--action` | — | Shell command on action click |

Returns the toast ID (UUID) on success.

Plugins can also post toasts via `ToastService.shared.post(request)`.

</details>

<details>
<summary>Global key paths</summary>

The `sbar set --global` command uses dot-separated key paths matching the YAML config structure:

| Category | Key paths |
|----------|-----------|
| Bar | `bar.height`, `bar.cornerRadius`, `bar.margin`, `bar.yOffset`, `bar.widgetSpacing`, `bar.widgetPaddingH` |
| Appearance | `appearance.accent`, `appearance.barTint`, `appearance.barTintOpacity`, `appearance.shadowEnabled`, `appearance.popupCornerRadius`, `appearance.popupPadding` |
| Typography | `typography.iconFontSize`, `typography.labelFontSize`, `typography.smallFontSize`, `typography.monoFontSize` |
| Graphs | `graphs.width`, `graphs.height`, `graphs.dataPoints`, `graphs.cpuColor`, `graphs.memoryColor` |
| Behavior | `behavior.autoHide`, `behavior.autoHideDwellTime`, `behavior.autoHideFadeDuration`, `behavior.launchAtLogin`, `behavior.hideInFullscreen` |
| Notifications | `notifications.batteryLow`, `notifications.batteryThreshold`, `notifications.cpuHigh`, `notifications.cpuThreshold`, `notifications.memoryHigh`, `notifications.memoryThreshold`, `notifications.bluetoothBatteryLow`, `notifications.bluetoothBatteryThreshold` |

</details>

## Security

To report a vulnerability, see [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
