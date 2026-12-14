# Space Helper

English · [简体中文](README.zh-CN.md)

Space Helper is a read-only disk space monitor for macOS. It reads disk capacity directly, indexes names in the folders you select, and uses FSEvents to track what grows and shrinks. Browse space usage, search the index, and review changes from a native SwiftUI window.

![Space Helper dashboard with a treemap, a disk used-space trend, and recent folder changes in a sample workspace](docs/images/dashboard.png)

## Install and update

The release supports Apple Silicon Macs running macOS 14 or later.

```sh
brew install --cask ppggff/tap/space-helper
```

For a manual install, download the ZIP from the [latest GitHub release](https://github.com/ppggff/space_helper/releases/latest), extract it, and drag `Space Helper.app` into Applications.

1. **Open the app for the first time.** Releases are signed with the project's self-signed certificate and are currently distributed without Apple notarization. Download only from the sources above. If macOS reports that it cannot verify the developer, try opening the app first, then choose **Open Anyway** for Space Helper in **System Settings → Privacy & Security**. This grants an exception for the app. You can leave your certificate trust settings as they are. [Apple's first-launch instructions](https://support.apple.com/en-us/102445)
2. **View disk capacity or start monitoring folders.** When no folders are enabled, the main window shows startup disk capacity. Add and enable individual folders in Settings, then use **Start Folder Monitoring** to track them together. For file monitoring, enable `Space Helper.app` in **System Settings → Privacy & Security → Full Disk Access**. Quit and reopen the app if macOS asks. You can recheck from the permission prompt or **Settings → Advanced → Disk Access**.
3. **Check for updates.** Open **Settings → General → Software Update** to see the time and result of the last check or click **Check Now**. Automatic checks are on by default and run every 24 hours. You can change the interval or turn off automatic checks and continue checking manually.

![Software Update settings showing the 24-hour interval, an example check result, and the Check Now button](docs/images/software-update.png)

You can also choose **Check for Updates…** from the **Space Helper** menu or click **Update Available** at the top of the main window when it appears. Follow Sparkle’s prompts to download, install, and relaunch. If your older local build predates the updater, quit it and install the current release at the same location once.

## Explore the dashboard

- **Browse by size.** Open folders as the first scan discovers them. Switch the space distribution panel between bars and a treemap. Select a file to highlight it, or open a folder to drill down.
- **Search by name or path.** Press `/` to focus search and `Esc` to leave it. Search the whole location or the current folder and its descendants. Separate words with spaces, use `/` for path components, and put a phrase in quotes to keep its spaces. Enable fuzzy search to match abbreviations such as `shl` for `SpaceHelper`. Prefix a word with `=` to require a contiguous match.
- **Track what changed.** Open a file or folder from the growth and shrinkage lists. Use **View All Changes** to browse recent or historical changes, including paths that have been removed or moved. The trend shows cumulative net changes over the selected interval.
- **Compare disk and folder usage.** The dashboard shows folder usage, net change, and net rate alongside free disk space. When multiple folders are enabled, use the menu in the upper left to switch between them. Click the icon beside a panel title to switch that panel between disk and folder data. In **Live Changes**, switching views keeps the same time range. The disk chart shows used space from filesystem capacity and free-space readings. The line rises as usage grows and falls as space is freed. The summary shows current usage, the net change, and peak usage.
- **Monitor while the window is closed.** Add or disable locations in Settings. Closing the main window leaves monitoring running. Click the menu bar item to open the main window or right-click it for **Settings…**. Under **Settings → General → Menu Bar**, preview a disk usage ring, other icons or just numbers, with up to two fixed-width readings. Use **Minimum** below the folder space chart to filter small entries without changing totals. Use `⌘+`, `⌘−`, and `⌘0` to change interface zoom, or `⌘Q` to quit the client. Drag panel titles and dividers to rearrange the dashboard.
- **Keep monitoring after quitting.** Turn on **Settings → Advanced → Background Monitoring → Separate monitoring service** and relaunch. Once connected, the service records disk capacity and changes in monitored folders even after you quit.
- **Measure restricted folders.** With the separate service connected, you can enable **Restricted Folder Statistics** in **Advanced**. If prompted, approve Space Helper’s `space-helper-privileged` in **System Settings → General → Login Items & Extensions**. This system service measures eligible folders on the startup disk, including newly discovered user and sensitive system folders. It returns allocated space, file counts and coverage without reading file contents. Both services are off by default.
- **Update or uninstall.** In-app updates handle the service handoff. Before replacing the app manually (including via Homebrew) or uninstalling, choose **Disable and Remove Privileged Service** if enabled, then turn off the separate monitoring service. Quit and relaunch to confirm monitoring has returned to the app, then quit again.

![Space Helper search showing matching files and folders, highlighted names, and their containing folders](docs/images/search.png)

**How space is counted.** Allocated size is counted for each path. Deduplicated and reclaimable sizes are estimates based on hard-link and APFS clone metadata. Partially shared blocks can affect the estimates. Free space comes directly from the filesystem. The dashboard reports inaccessible paths and errors separately.

## Startup and diagnostics

When monitoring resumes from a saved index, **Verifying Startup History** can appear after the local queues have drained. Space Helper is still waiting for or checking the macOS file-event archive before it can advance the saved checkpoint.

**Record Diagnostics** and **Allow Local Diagnostics** under **Settings → Advanced → Diagnostics** are separate and off by default on a fresh install. Recording keeps rotating logs on this Mac. The connection lets processes running as the same macOS user query the running app and turn recording on or off. See [the diagnostics commands](docs/DEVELOPMENT.md) for details.

## Build from source

Use macOS 14 or later and a Swift 6 toolchain. Run these commands from the repository root.

```sh
swift test
Scripts/package_app.sh
open "build/Space Helper.app"
```

The CLI can scan, search, and verify an index independently. Use a folder that your shell can access.

```sh
swift build -c release --product space-helper
.build/release/space-helper scan /path/to/folder --output /tmp/space-helper.shidx
.build/release/space-helper search /tmp/space-helper.shidx filename
.build/release/space-helper verify /tmp/space-helper.shidx /path/to/folder
```

## Headless test API

The app can run its monitoring and search model against a real folder with temporary index and history files. It reads one JSON request per line and writes one JSON response per line.

```sh
swift run -c release space-helper-app --test-api Sources <<'JSONL'
{"op":"status"}
{"op":"search","query":"ChangeTracker"}
{"op":"open","path":"SpaceHelperApp/ChangeTracker.swift"}
{"op":"changes","interval":"minute"}
{"op":"quit"}
JSONL
```

Use `waitReady` to wait for the full index and `waitForRow` to assert changes after creating, renaming, or removing files. `quit` or end of input stops monitoring and removes the temporary state. The [Chinese README](README.zh-CN.md#无窗口测试-api) has the full command reference. Run `python3 Scripts/test_api_smoke.py .build/release/space-helper-app` for the smoke test.

[Development and operation](docs/DEVELOPMENT.md) · [Validation](docs/VALIDATION.md) · [Snapshot format](docs/BINARY_FORMAT.md) · [Release process](docs/RELEASING.md)

## License

Space Helper is available under the [MIT License](LICENSE). See the notices for [fzf](Resources/fzf-LICENSE.txt) and [Sparkle](Resources/Sparkle-LICENSE.txt).
