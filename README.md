# SpaceMan

<img src="assets/logo.png" width="128" alt="SpaceMan logo">

Free up space. Speed it up. SpaceMan is a free all-in-one system monitor
and cleaner:

- **Disk space**: see where your space goes, clear caches, build output and
  old downloads safely, and mark things as "do not touch".
- **Performance**: CPU, memory, GPU, disk and network per app, with up to
  24 hours of history, so you can find the app behind a slowdown.
- **Startup apps**: see what starts with your computer, what it costs, and
  switch it off.
- **Batteries**: your laptop and connected accessories at a glance, with
  charge history and a forecast.

A Flutter app on top of a Rust core, connected with
[flutter_rust_bridge](https://cjycode.com/flutter_rust_bridge/). Runs on macOS,
Windows, Linux and Android from the same code. Website:
[ontola.github.io/spaceman](https://ontola.github.io/spaceman/).

<p>
  <img src="docs/screenshots/explore.png" width="420" alt="SpaceMan on macOS: treemap of a drive">
  <img src="docs/screenshots/performance.png" width="420" alt="Performance: compact graphs for CPU, memory, GPU, disk and network with the top processes">
</p>
<p>
  <img src="docs/screenshots/startup.png" width="420" alt="Startup apps: programs that start at login, with their impact and an on/off switch">
  <img src="docs/screenshots/batteries.png" width="420" alt="Batteries: charge levels in the sidebar and a laptop's charge history">
</p>

## Download

<p>
  <a href="https://github.com/ontola/spaceman/releases/latest/download/SpaceMan-macOS.dmg"><img src="https://img.shields.io/badge/Download-macOS-1f6feb?style=for-the-badge&logo=apple" alt="Download for macOS"></a>
  <a href="https://github.com/ontola/spaceman/releases/latest/download/SpaceMan-Windows-Setup.exe"><img src="https://img.shields.io/badge/Download-Windows-1f6feb?style=for-the-badge&logo=windows" alt="Download for Windows"></a>
  <a href="https://github.com/ontola/spaceman/releases/latest/download/SpaceMan-Linux-x86_64.AppImage"><img src="https://img.shields.io/badge/Download-Linux-1f6feb?style=for-the-badge&logo=linux" alt="Download for Linux"></a>
  <a href="https://github.com/ontola/spaceman/releases/latest/download/SpaceMan-Android.apk"><img src="https://img.shields.io/badge/Download-Android-1f6feb?style=for-the-badge&logo=android" alt="Download for Android"></a>
</p>

- **macOS**: open the `.dmg` and drag SpaceMan to Applications. It is signed
  and notarized by Apple, so it opens without a warning.
- **Windows** — run `SpaceMan-Windows-Setup.exe` to install for your account.
  The installer adds a Start menu entry and offers a desktop shortcut. For
  the portable version, extract the full `SpaceMan-Windows-Portable.zip` from
  the release and launch `SpaceMan.exe`. Both versions store preferences and
  recent measurements in your user profile.
- **Linux** (x86_64): `chmod +x SpaceMan-Linux-x86_64.AppImage` and run it.
  There is also a `.tar.gz` with the plain build on the releases page.
- **Android**: open the APK on your phone and allow installing from this
  source.

All versions are on the [releases page](https://github.com/ontola/spaceman/releases).
The newest build of `main` is the [development build](https://github.com/ontola/spaceman/releases/tag/dev).

## Features

- **Explore**: drill down through folders, largest first, as a treemap or
  as a list with sizes and shares of the parent folder. Results appear
  while the scan is still running. Back (Esc, a swipe, the mouse or
  Android back button) returns to the folder you came from, however many
  levels away; go up with Cmd+Up / Alt+Up, scrolling up or pinching out in
  the treemap, or pulling the list down.
- **Clean up**: suggestions for caches, build output (`node_modules`, Rust
  `target`, Flutter `build`, Xcode DerivedData, ...), logs, the Trash, old
  downloads and files of a gigabyte or more, grouped by kind. Nothing is
  ticked for you.
- **Performance** records CPU, memory, GPU, disk and network activity while
  SpaceMan is running. It opens with compact graphs for each resource.
  Click a compact graph or its heading to expand it. Click its heading to return
  to the compact graph. Choose **Processes**, **Applications** or **System**
  and a shared time range from 1 minute to 24 hours.
  Scroll to move through the list. Hold **Ctrl** and scroll over any graph
  to zoom around the time under the pointer.
  CPU uses a fixed 0–100% scale for the whole machine. **By core** gives
  each logical CPU its own 0–100% row, numbered from zero. Height and color
  show how busy it was. Hover to inspect a reading. Blank areas are gaps.
  On Windows, **By core** also requests scheduler data while enabled.
  Click an expanded row or its percentage to see which processes ran on that
  CPU during the recorded interval. These percentages refer to one logical
  CPU. When Windows denies access, SpaceMan labels the process list as
  **All CPUs**. Older readings cannot recover missing per-core process data.
  Disk active time is shown per physical disk. The three network graphs show
  combined, received and sent traffic.
  Hover over a graph to compare all resources at the same time. Press
  **Space** to hold that reading across graphs while you scroll. Press
  **Space** again or **Esc** to resume. Each legend ranks contributors
  over the selected period. Expand a graph to search for a contributor or
  open **Other processes** to see its contributors at the inspected time.
  In **Processes**, three or more processes of the same program with no
  dominant one, such as the compiler jobs of a build, share one band
  (for example `rustc · 16 processes`) and one entry in **Other processes**.
  Click a process name or its color in an expanded graph to reveal the file,
  copy its path or PID, or end the process. Right-clicking a process in a
  compact graph opens the same menu without expanding the row. For an app
  with several processes, choose one PID by its usage at the inspected time.
  **Follow process** highlights that process instance across graphs, even
  outside the top six. **Usage details** shows time-weighted averages,
  recorded peaks and estimated totals over the visible interval.
  On macOS, Windows and Linux, **End process** asks for confirmation and checks
  that the same process is still running. Unsaved work may be lost.
  SpaceMan caches recent samples across restarts without executable paths.
  Gaps show when SpaceMan was closed or the computer was asleep. The
  most recent 15 minutes retain individual samples. Older readings use
  one-minute averages and, after six hours, five-minute averages. Short
  peaks can disappear from these summaries.
  The **System** view shows the
  busiest logical CPU and per-device GPU and disk readings. The available
  counters depend on the OS, driver and permissions. Network interface totals
  remain visible when traffic cannot be attributed to individual processes.
  On Windows the combined per-process network estimate can undercount transfers.
  Separate receive/send readings use Windows performance tracing when permitted.
  macOS reads directional counters through `nettop`. Linux and Android show
  interface traffic totals.
- **Startup apps** lists the programs that start by themselves: login items
  and launch agents and daemons on macOS, Run keys and Startup folders on
  Windows, XDG autostart entries on Linux. Each shows its publisher and its
  current memory, CPU and disk use. When SpaceMan starts at login it measures
  each item's CPU and disk use in the first two minutes and rates its startup
  impact. Switching an item off keeps it installed; it no longer starts at the
  next login.
- **Batteries** on macOS shows the laptop and connected accessories that
  report a charge level. On Windows it shows the PC's own battery, connected
  Bluetooth accessories (the level Settings shows), and a Cooler Master
  MM712 on its 2.4 GHz dongle or cable. Other dongle accessories are unknown
  to Windows and need their vendor's protocol. Click a device in the sidebar
  for a larger chart.
  SpaceMan records device names and percentages locally once a minute while
  running, using the history duration in Settings.
- **Do not touch**: protect any file or folder. Protected items, and
  everything inside them, are never suggested and cannot be removed.
- Removing moves items to the Trash, so it can be undone. Folders that apps
  expect to exist (caches, Downloads) are emptied instead of removed.

## Settings

The gear opens settings. SpaceMan remembers the last tab and graph layout.
You can disable this and shorten local history from 24 hours to 6 hours,
1 hour or 15 minutes.

On macOS, **Show in menu bar** adds a live CPU graph with the current
percentage to the menu bar. Closing the window then keeps monitoring without
a Dock icon. Click the icon to hide or show the window on the same tab.
Right-click it to open Performance, choose CPU, GPU, memory, disk or network
(or the logo on its own), or **Quit**. The same choice is under
**Menu bar shows** in Settings.

On Windows, **Keep running in the system tray** keeps monitoring when you
minimize or close the window. Click the tray icon to hide or show the window on
the same tab. Right-click for **Open Performance** or **Exit**. Enable
**Start with Windows** as well to start in the tray and defer disk scanning
until you open a disk view.

Press **Ctrl+Alt+M** in SpaceMan on Windows to open Performance. Enable
**Use Ctrl+Alt+M system-wide** in Settings to bring it to the front from
another app, even from the tray. After exiting, open **SpaceMan Performance**
from the Start menu or run `SpaceMan.exe --performance` to go straight to
the monitor without starting a disk scan.

Use **Check for updates** to check stable releases. **Check automatically**
is optional and contacts GitHub daily without sending filenames or process
history. Verified updates install on exit for signed per-user installations
on Windows. Other desktop builds can open the release page for a manual update.

## Fast, and cached

- The scanner walks the disk in parallel (rayon work stealing), measures real
  on-disk size (`st_blocks`), never follows symlinks, stays on one filesystem
  and counts hard links once. A warm scan of a 237k file tree takes ~0.2 s,
  about 5x faster than `du`.
- Scan results are cached on disk (bincode + lz4). On startup the last scan is
  shown instantly, then refreshed in the background.
- Rescans reuse the cached listing of every directory whose modification time
  did not change, so only changed folders are read again: ~30 ms for that
  same tree. Use *Full rescan* (right-click the refresh button) to also pick
  up files that changed size in place.
- Files under 1 MB are folded into one "N smaller files" entry per folder, so
  memory stays small even for millions of files. The tree stays in Rust; the
  UI only asks for the rows it shows.

## Feedback and privacy

- **Feedback**: in SpaceMan, open Settings and choose **Send feedback**. The
  form shows what is sent along: app version, system and the open screen.
  Public bug reports and ideas are welcome as
  [GitHub issues](https://github.com/ontola/spaceman/issues). Report
  security problems through **Send feedback**, not in a public issue.
- **Crash reports** are off by default. Turn on **Send crash reports** in
  Settings to send errors to Ontola's Sentry. File and folder names are
  removed before anything is sent. They include the version of your system.
- Scans, file names and process history never leave your device. See the
  [privacy section](https://ontola.github.io/spaceman/#privacy) of the website.

## Alternatives

- [dua](https://github.com/Byron/dua-cli) / [dust](https://github.com/bootandy/dust):
  fast Rust disk usage tools for the terminal. SpaceMan has the same kind of
  parallel Rust scanner, but in a GUI that also runs on mobile.
- [WinDirStat](https://windirstat.net): the classic Windows treemap.
  SpaceMan adds cleanup suggestions, a scan cache and macOS/Android support.
- [WizTree](https://diskanalyzer.com): very fast on Windows by reading the
  NTFS master file table directly. Windows only and closed source.
- [Disk Inventory X](https://www.derlien.com): treemap for macOS, no longer
  actively developed.
- [DaisyDisk](https://daisydiskapp.com): polished paid sunburst for macOS.
- [GrandPerspective](https://grandperspectiv.sourceforge.net) and
  [OmniDiskSweeper](https://www.omnigroup.com/more): free macOS disk viewers.
- [CleanMyMac](https://macpaw.com/cleanmymac): paid macOS cleaner with cleanup
  suggestions, macOS only.
- [TreeSize](https://www.jam-software.com/treesize_free) and
  [SpaceSniffer](https://www.uderzo.it/main_products/space_sniffer/): Windows
  disk viewers.
- [ncdu](https://dev.yorhel.nl/ncdu) / [gdu](https://github.com/dundee/gdu):
  interactive terminal disk usage tools.
- [QDirStat](https://github.com/shundhammer/qdirstat),
  [Filelight](https://apps.kde.org/filelight/) and
  [Baobab](https://apps.gnome.org/Baobab/): Linux desktop disk viewers.
- [Files by Google](https://files.google.com): cleanup suggestions on
  Android, Android only.

## Layout

```
rust/src/core/      platform-independent core (no Flutter)
  scan.rs           parallel, incremental scanner
  tree.rs           flat arena tree of the scan
  cache.rs          on-disk scan cache
  rules.rs          cleanup suggestions, per platform
  protect.rs        "do not touch" list
  live.rs           coarse view of a scan while it runs
  privacy.rs        macOS folders that need Full Disk Access
rust/src/api/       the API exposed to Dart (flutter_rust_bridge)
lib/                Flutter UI
  app_model.dart    app state, forwards actions to the core
  screens/          Explore, Clean up, Do not touch, Performance, Apps (Android)
  widgets/          header, selection bar, row controls, treemap
lib/src/rust/       generated bindings, do not edit
test/               Flutter tests, against a fake core (test/support)
rust_builder/       cargokit glue that builds the Rust crate per platform
```

## Development

Requirements: Flutter (stable), Rust (stable). On macOS also Xcode; on
Windows Visual Studio with the "Desktop development with C++" workload.

A debug build installs as `io.ontola.spaceman.debug` and shows as
"SpaceMan (debug)" on Android and iOS, so it sits next to a released copy.
Debug builds report to Sentry's `development` environment, and only feedback
or crash reports you send yourself.

```sh
flutter run -d macos           # builds the Rust crate automatically
flutter test                   # UI and app state, no Rust needed
cd rust && cargo test          # core tests
cargo run --release --example scan -- ~ /tmp/scan.bin   # benchmark
```

After changing anything in `rust/src/api/`, regenerate the bindings:

```sh
cargo install flutter_rust_bridge_codegen cargo-expand
flutter_rust_bridge_codegen generate
```

The logo is drawn in code (`lib/widgets/logo.dart`) from the colours in
`lib/palette.dart`, which the theme and the treemap use too. After changing
either, regenerate the app icons, Android adaptive icon and splash screens for macOS,
iOS, Windows and Android:

```sh
flutter test tool/generate_icons.dart
```

The screenshots in `docs/screenshots/` (README and website) are drawn from
sample data, so they can be redone after a UI change:

```sh
flutter test tool/screenshots_test.dart
```

### macOS notes

The app is not sandboxed, because it needs to read the whole disk and use the
Trash. That rules out the Mac App Store; distribute it signed and notarized
instead. To scan protected locations (Mail, Messages, other users' folders),
grant SpaceMan *Full Disk Access* in System Settings > Privacy & Security.

### Windows notes

`flutter run -d windows` or `flutter build windows --release`; the app is
`build\windows\x64\runner\Release\SpaceMan.exe` with the DLLs and `data`
folder next to it. No permissions are needed. Removed items go to the Recycle
Bin. Files in OneDrive that are only in the cloud count as taking no space.

Run `./tool/package_windows.ps1` after the release build for the Inno Setup
installer and portable ZIP. See [Windows distribution](docs/windows-release.md)
for signing, verification and WinGet packaging instructions.

CI also publishes development builds as prereleases.
The `.dmg` is signed with the Developer ID of Argu B.V. and notarized when
the repository has the secrets `MACOS_CERT_P12` (base64 of the exported
certificate with its key), `MACOS_CERT_PASSWORD`, `APPLE_ID`,
`APPLE_TEAM_ID` and `APPLE_APP_PASSWORD` (an app-specific password); without
them it is built unsigned.

### Linux notes

Needs `libgtk-3-dev` and `ninja-build` (`sudo apt install libgtk-3-dev ninja-build`).
`flutter build linux --release` builds `build/linux/x64/release/bundle`;
`linux/packaging/package.sh [path to appimagetool]` turns that into
`SpaceMan-Linux-x86_64.tar.gz` and, given
[appimagetool](https://github.com/AppImage/appimagetool), an AppImage. CI
builds on Ubuntu 22.04 so the AppImage runs on older distributions too.
Removed items go to the freedesktop Trash.

### Website

`website/index.html` is published to GitHub Pages by
`.github/workflows/website.yml` on every push to `main` that touches it. The
logo and screenshots are copied in from `assets/` and `docs/screenshots/`.

### Android notes

Open Performance from the file access screen or the navigation bar. The
monitor works without file access. It shows the counters available on the
device and records battery level once a minute while the app is in the
foreground. Tap This device to see the charge history.

SpaceMan scans shared storage (`/storage/emulated/0`) and needs *All files
access* (`MANAGE_EXTERNAL_STORAGE`) for that; the app asks on first start.
Android has no trash for apps, so removing deletes permanently. Other apps'
private data (`Android/data`) stays out of reach, even with that permission.
Google Play only allows this permission for file managers and the like, so
for now the APK is installed directly.

```sh
flutter run -d <device>                    # needs the Android SDK and NDK
flutter build apk --target-platform android-arm64
```

CI publishes `SpaceMan-Android.apk` with every development build. It is
signed with CI's throwaway debug key, so uninstall the previous build before
installing a new one.

## Releasing

Align `pubspec.yaml`, `rust/Cargo.toml` and `AppUpdates.version`, merge to `main`, then
push a matching tag:

```sh
git tag v0.1.0 && git push origin v0.1.0
```

CI builds macOS, Windows, Linux and Android and publishes them as release `v0.1.0`,
which the download buttons above then point at.

After a release, install it from the website's download button on at least
one platform, check that it starts and reports the new version under
Settings, and note any problem in the release notes. How the project is run
(hosting, feedback, error reports) is in [docs/operations.md](docs/operations.md).

## Ideas

- FSEvents (macOS) / USN journal (Windows) for instant, exact incremental scans
- Duplicate file finder
- Treemap / sunburst view
- Docker, Homebrew and simulator cleanup through their own CLIs

## License

[MIT](LICENSE)
