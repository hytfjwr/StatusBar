# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.23.0] - 2026-12-27

- chore(deps): bump github.com/jpsim/yams from 6.3.0 to 6.4.1 (#183)
- fix(preferences): store slider values with the digits their labels show (#204)
- feat: tell in sbar whether a plugin version waits for a restart (#203)

## [0.22.1] - 2026-12-27

- fix(plugins): let Update replace a local plugin with its published version (#201)
- fix(plugins): let local plugins be removed, moving them to the Trash (#200)
- fix: ask for a restart when an updated plugin's old code is still loaded (#199)
- fix(toast): close the toast panel while the display is asleep (#198)
- perf(disk, battery, date, custom widgets): show numbers without the rolling-digit animation (#197)
- test: keep the graph widgets' own timer out of the data point tests (#196)
- test: wait for the peer to close before expecting EPIPE (#195)
- perf(cpu, memory): redraw the graph without a SwiftUI update (#190)
- perf: watch only the top edge of the screen for auto-hide (#193)
- fix: detect plugins.yml edits that overwrite the file in place (#194)
- perf(bluetooth): ask the kernel for battery services instead of walking the registry (#188)
- test: wait longer for an IPC answer when the Mac is busy (#192)
- perf(network): draw the speeds without a SwiftUI update (#189)
- fix: reload config.yml when it is overwritten in place (#191)
- ci: run lint-and-format on Linux (#187)
- fix(cpu, memory): draw as many graph points as graphs.dataPoints says (#186)
- perf(cpu, memory): show percentages without the rolling-digit animation (#185)
- perf(network): show speeds without the rolling-digit animation (#184)
- fix: open widget popups from the bar on a display with a notch (#181)
- fix: keep tests from writing the user's config.yml (#180)

## [0.22.0] - 2026-12-20

- feat: check official plugins' code signature before loading them (warn only) (#178)

- feat: check the code signature of official plugins (`hytfjwr/statusbar-plugin-*`) before loading them. This release only warns when a signature cannot be verified; update your official plugins, since a future version will refuse them.

## [0.21.0] - 2026-12-20

- fix: accept IPC connections only from the sbar bundled with StatusBar (#159)
- feat: sign the app and sbar with the hardened runtime (#162)
- fix: keep a plugin update undoable until the new version loads, across restarts (#174)
- feat: ask for confirmation before installing a plugin or updating it to a new version (#173)
- fix: pause plugin changes when plugins.yml or plugins-lock.yml cannot be read (#172)
- fix: refuse a plugin download whose checksum differs from plugins-lock.yml (#171)
- fix: explain GitHub's rate limit without suggesting an access token (#170)
- fix: refuse to load or install plugins unless only the user can write to the plugins folder (#169)
- fix: keep the installed plugin until its update is in place and loads (#176)
- fix: name installed plugin folders after the plugin id and keep each id with its source (#167)
- fix: load only plugin.dylib from a regular, link-free plugin bundle and share the checks with the installer (#175)
- fix: check plugin downloads and archives before installing them (#165)
- docs: document code signing, plugin trust and config.yml risks, add SECURITY.md (#163)
- fix: write the relaunch log to the per-user temporary directory (#160)
- ci: pin actions, drop setup-xcode and narrow workflow permissions (#164)
- fix: run ps for the CPU and Memory popups without a shell (#161)
- ci: expose signing secrets only to the certificate import step (#158)

## [0.20.4] - 2026-12-16

- feat: sign releases with a stable self-signed certificate (#156)

> **Note:** Because the signature changes from ad hoc to a certificate, macOS asks for StatusBar's permissions (Apple Events, Bluetooth, Calendars, Microphone) once more after this update. Later updates keep them.

## [0.20.3] - 2026-12-11

- chore(deps): bump StatusBarKit to 1.10.3 and fix ProcessInfoService comment (#154)

## [0.20.2] - 2026-12-11

- fix: confirm the installed version before reporting an update complete (#152)
- fix: check for updates against the tap on GitHub instead of local brew (#151)

## [0.20.1] - 2026-12-11

- fix: update StatusBarKit to 1.10.2 to fix popup shadows on macOS 27 (#149)
- chore(deps): bump github.com/jpsim/yams from 6.2.2 to 6.3.0 (#148)
- chore(deps): bump github.com/simplydanny/swiftlintplugins from 0.63.2 to 0.65.1 (#145)
- chore(deps): bump github.com/hytfjwr/statusbarkit from 1.10.0 to 1.10.1 (#147)

## [0.20.0] - 2026-09-08

- feat: follow the system appearance with a cross-fade (#144)

## [0.19.0] - 2026-07-04

- feat: add rich popups to CPU, Memory, and Network widgets (#142)
- chore(deps): bump actions/checkout from 6 to 7 (#138)
- feat: add YAML-defined custom script widgets (#141)

## [0.18.1] - 2026-06-16

- chore(deps): bump github.com/jpsim/yams from 6.2.1 to 6.2.2 (#133)
- chore(deps): bump github.com/apple/swift-argument-parser from 1.7.1 to 1.8.2 (#136)
- docs: point Homebrew instructions at the renamed hytfjwr/tap

## [0.18.0] - 2026-05-24

- feat: add sbar plugins install / uninstall (#131)

## [0.17.3] - 2026-05-23

- feat: add button to open config.yml in General preferences (#129)

## [0.17.2] - 2026-05-23

- feat: redesign update prompt as a single sheet with skip/later (#127)

## [0.17.1] - 2026-05-23

- feat: add GitHub repository link to About page (#125)

## [0.17.0] - 2026-05-20

- feat: support external displays in brightness widget (#123)
- feat: add display brightness widget (#122)

## [0.16.1] - 2026-05-19

- feat: add Quit option to Apple menu (#120)
- fix: keep onboarding page indicator centered across pages (#119)

## [0.16.0] - 2026-05-19

- feat: plugins.yml and plugins-lock.yml manifest workflow (#117)

## [0.15.3] - 2026-05-01

- fix: keep widget lifecycle consistent across layout changes and stops (#114)
- fix: assorted robustness and crash fixes across UI, IPC, and services (#115)
- fix: harden config loader and add migration-safe decoding (#113)

## [0.15.2] - 2026-04-22

- fix: tighten plugin lifecycle and battery observer cleanup (#111)

## [0.15.1] - 2026-04-17

- fix: restore bar and toast visibility in screen capture (#109)

## [0.15.0] - 2026-04-17

- feat: expose Bluetooth device battery with low-battery alerts (#107)

## [0.14.4] - 2026-04-06

- fix: prevent HDCP protection from being disabled while app is running (#105)

## [0.14.3] - 2026-04-02

- fix: keep toast panel glass backdrop live with CA keepalive animation (#103)

## [0.14.2] - 2026-03-30

- fix: notify all overlapping events, not just the first one (#99)
- feat: add toast notifications for upcoming calendar events (#98)
- fix: filter Join button URLs to known meeting services (#97)
- feat: split next event toggle into bar and popup settings (#96)

## [0.14.1] - 2026-03-28

- chore: add pre-commit hooks and unify SwiftLint to SPM plugin (#93)
- feat: replace system notifications with toast alerts (#92)
- feat: show toast notification on config reload (#91)

## [0.14.0] - 2026-03-28

- feat: toast notification system (#88)
- feat: smooth widget visibility transitions (#87)

## [0.13.1] - 2026-03-27

- feat: enrich EventBus with 23 events, wildcard subscriptions, and rate limiting (#85)

## [0.13.0] - 2026-03-27

- feat: next-event countdown and numeric text animation (#83)

## [0.12.0] - 2026-03-27

- refactor: migrate to string-based IPC event protocol (#81)

## [0.11.2] - 2026-03-27

- fix: preserve plugin order on update (#79)
- fix: preserve plugin order on update (#78)

## [0.11.1] - 2026-03-27

- feat: show update availability indicators in UI (#76)

## [0.11.0] - 2026-03-26

- feat: add trigger event support (sbar trigger) (#74)

## [0.10.0] - 2026-03-25

- feat: add IPC event subscription system (sbar subscribe) (#72)
- fix: handle expected read failure on sbar reload (#71)

## [0.9.0] - 2026-03-25

- fix: align CLI reload command with Apple Menu behavior (#69)

## [0.8.1] - 2026-03-24

- fix: resolve IPC server crash and sbar CLI SIGSEGV (#67)

## [0.8.0] - 2026-03-24

- feat: add IPC server and sbar CLI for runtime control (#65)

## [0.7.2] - 2026-03-24

- feat: improve error logging for plugin operations (#63)
- feat: improve brew update check logging (#61)

## [0.7.1] - 2026-03-24

- refactor: remove unnecessary swiftlint:disable comments (#59)
- feat: add in-app changelog viewer (#58)
- fix: kill running StatusBar process before launching new instance (#57)

## [0.7.0] - 2026-03-24

- fix: update popup tint when preferences change (#55)
- fix: build .app bundle for debug runs to avoid TCC privacy crash (#54)

## [0.6.1] - 2026-03-23

- fix: use Homebrew Cask commands for update detection and upgrade (#52)

## [0.6.0] - 2026-03-23

- feat: add menu bar auto-hide recommendation to onboarding (#46)
- feat: add display mode switching and threshold color coding for CPU/MEM widgets (#47)

## [0.5.6] - 2026-03-23

## [0.5.5] - 2026-03-23

- fix: migrate Homebrew distribution from Formula to Cask (#48)
- docs: restructure README for better readability (#45)

## [0.5.4] - 2026-03-23

- fix: use /Applications symlink for relaunch instead of Launch Services (#43)

## [0.5.3] - 2026-03-23

- refactor: check for updates via Homebrew instead of GitHub Releases API (#39)

## [0.5.2] - 2026-03-23

- fix: use bundle ID for relaunch to survive brew upgrade path changes (#40)

## [0.5.1] - 2026-03-23

- refactor: defer tag/release creation to after PR merge (#37)
- fix: harden plugin security and fix observer leak (#36)

## [0.5.0] - 2026-03-20

- feat: add Developer Mode toggle to gate plugin development UI (#34)

## [0.4.2] - 2026-03-20

- fix: use posix_spawn with POSIX_SPAWN_SETSID for reliable app relaunch (#32)

## [0.4.1] - 2026-03-20

- fix: replace system alert with inline confirmation to fix border clipping (#30)
- fix: use IOBluetooth framework for Bluetooth device detection (#29)

## [0.4.0] - 2026-03-20

- feat: allow plugins to specify settings sheet size (#27)

## [0.3.5] - 2026-03-19

- Revert "chore: release v0.3.5" (#25)
- fix(ci): make update-homebrew idempotent on retry
- fix(ci): add --head flag to gh pr create in update-homebrew
- feat: hide status bar when fullscreen app is active (#23)
- ci: trigger Homebrew update on release PR merge instead of release job
- docs: add demo video to README

## [0.3.4] - 2026-03-19

- fix: app not relaunching after update (#21)
- ci: add reviewer to release PR

## [0.3.3] - 2026-03-19

- Bump github.com/jpsim/yams from 5.4.0 to 6.2.1 (#18)
- fix: prevent duplicate app instances on login (#13)
- fix: limit release notes to changes since previous tag
- Bump github.com/hytfjwr/statusbarkit from 1.0.0 to 1.0.1 (#19)
- Bump actions/checkout from 4 to 6 (#17)
- ci: add Dependabot configuration (#16)

## [0.3.2] - 2026-03-19

- fix: resolve awk newline-in-string error in CHANGELOG generation (#14)
- ci: populate CHANGELOG with commit messages during release (#12)
- feat: in-app update via Homebrew with progress UI (#11)

## [0.3.1] - 2026-03-18

## [0.3.0] - 2026-03-18
