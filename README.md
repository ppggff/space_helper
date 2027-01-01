# Space Helper

English · [简体中文](README.zh-CN.md)

Space Helper **monitors disk usage in real time** on your Mac and helps you **quickly pinpoint which folders grew or shrank and by how much**.

When free space suddenly drops, check **Live Changes** to see when it happened. Select a time range, then open **Rapid Changes** to find the folders behind the change, even when growth in one subfolder offsets shrinkage in another. Space Helper never modifies the files it monitors.

[What’s new in 0.5.0](docs/releases/0.5.0.md) · [Install](#install) · [First steps](#first-steps) · [Background monitoring](#background-monitoring) · [Updates](#updates-and-removal)

![Sample workspace showing a space usage treemap, the last hour of net changes, and folders that grew or shrank in Rapid Changes](docs/images/dashboard.png)

## Install

The release supports Apple Silicon Macs running macOS 14 or later.

```sh
brew install --cask ppggff/tap/space-helper
```

For a manual install, download the ZIP from the [latest GitHub release](https://github.com/ppggff/space_helper/releases/latest), extract it, and drag `Space Helper.app` into Applications.

Releases are signed with the project's self-signed certificate and are currently distributed without Apple notarization. Download only from the sources above. If macOS reports that it cannot verify the developer, try opening the app first, then choose **Open Anyway** for Space Helper in **System Settings → Privacy & Security**. This grants an exception for the app. You can leave your certificate trust settings as they are. [Apple's first-launch instructions](https://support.apple.com/en-us/102445)

## First steps

| What you want to see | Where to start |
| --- | --- |
| How full is my disk? | Open the app. Disk capacity and its history are available without adding a folder or granting Full Disk Access. |
| Which folders are growing? | Choose **Add Custom Location…** or open **Settings → Monitoring Location**. Enable the folders you want and click **Start** in the title bar. |
| What changed after I quit the app? | Enable the [separate monitoring service](#background-monitoring) before quitting. |
| How much space is in a folder I can’t open? | [Restricted Folder Statistics](#restricted-folder-statistics) can measure eligible folders on the startup disk. |

**For folder monitoring**, give `Space Helper.app` **Full Disk Access** in **System Settings → Privacy & Security**. Reopen the app if macOS asks, then click **Verify Again** or use **Settings → Advanced → Disk Access**.

**Start** and **Stop** apply to all enabled folders. Switch between them at the upper left. Stopping leaves the last index available to browse and keeps disk capacity sampling active. When monitoring the startup disk, Space Helper includes directories found only on the Data volume and avoids counting their mapped counterparts twice.

## Monitor external disks

Open **Settings → Monitoring Location → Add Custom Location**. Select a local folder or disk, enter a path such as `~/Documents`, or choose **Root Folder /** for the startup disk.

**New disks start with capacity tracking only.** Select disks when adding a location, or turn on file monitoring under **Other Disks** in that location’s settings. Choices follow the volume UUID within each location. Upgrading preserves explicit locations and exclusions. Independently monitored disks are visible under their parent folders. Disabling or removing a separate location does not grant permission to its parent. A folder that borrowed an automatic whole-disk index may need its own scan and a fresh history. The old disk index and history stay on this Mac.

- When monitoring `/`, open `Volumes` to browse a mounted disk. Go up one level from the disk to return to `Volumes`. Disks sort alongside folders at their actual mount points. Browsing, locating search results and using Back or Forward leave your monitored locations and selection unchanged.
- **This Disk Only** is the default for each location. You can still open a monitored disk and see its own usage and changes. **Include Other Disks** rolls those amounts up through parent folders and includes the disks in rates, charts and searches. Each disk keeps its own index and history.
- Click the available-space box to choose a second disk. Free space always belongs to an individual disk. In disk view, select a disk or **All**. The lines in **All** share a zero line but use separate scales. Compare the amounts in the legend or point at a sample.
- Disconnecting a disk preserves its data and leaves it out of current totals. A historical estimate includes it only when its size can be reconstructed. A disk without a usable event log needs a full scan on reconnect, which can make earlier sizes unavailable. The background service can miss a quick disconnect and reconnect between checks.
- A new subfolder can reuse a parent index and history. Browsing stays inside the folder. When you change excluded paths, earlier history is kept if the disk and event log can be verified. Statistics across that change may be incomplete. If identity cannot be confirmed, recording starts again. Capacity and connection records remain when you turn off file monitoring.

Network volumes, hidden volumes, disk images and volumes without a readable UUID cannot be added for file monitoring. Time Machine disks are excluded from automatic monitoring. Unknown disk types require explicit opt-in. Restricted folder measurements and minute-by-minute capacity reconciliation are limited to the startup disk. If two copies have the same UUID, only the copy at the recorded mount path can resume monitoring.

## Explore the dashboard

- **Choose how to count current usage.** Click **Current Folder Usage** or **Deduplicated** below the space map. The default estimate divides space among APFS clones and hard links. Three paths sharing the same 12 MB of data contribute about 4 MB each. **By path** counts 12 MB for each path. The choice applies to the folder list, search results, percentages, sorting, bars, treemap and size threshold. Each location remembers its own choice.
- **Find large items.** Browse folders during the first scan. Switch between bars and a treemap, then click a folder to drill down. **Minimum** hides small entries without changing totals. Swipe horizontally in the folder list or space chart to move along the breadcrumb trail.
- **Investigate changes.** In **Live Changes**, switch between disk and folder views without losing the time range. The disk chart shows used space. The folder chart shows cumulative net change. **Settings → General → Stable Y-Axis in Live Changes** is on by default. Drag the plot to pan or pinch to zoom. Click the sliders at the bottom left of the chart to select a preset, enter whole megabytes, or choose **Automatic**. Folder charts start at ±100 MB around zero. Disk charts start with a 1 GB span of used space. The app remembers each choice separately, adjusts immediately to fit new peaks, and waits 30 seconds before narrowing the range down to the selected minimum. **View All Changes** lets you drill into growth and shrinkage, including items that have moved or disappeared.
- **Opening large folders.** The folder list, Rapid Changes, space map and live changes ask before opening a folder with 32,768 or more directly indexed items. The prompt shows the path and count. Cancel keeps the current view and history. Background refreshes never prompt.
- **Inspect a time or range.** Click a point in **Live Changes**, or choose **Select Range** and drag in either direction. Open a folder to investigate the same period in **Change Tree** or **Rapid Changes**. Choose **Back to Live** to clear the selection.
- **Spot large swings.** In **Folder and Changes**, select **Rapid Changes**. The list shows each folder once. File changes count toward their containing folder, and parent changes exclude separately listed subfolders. The search continues even when changes cancel out higher up. Select a subfolder to see Rapid Changes within it, keeping the table, time range, minimum, direction and sort order. In **Rapid Changes**, the Back and Forward buttons and two-finger horizontal swipes follow your visit history. After jumping to a deeply nested folder, go back once to return to where you started. Use the breadcrumb to choose an intermediate folder. The Current Folder row counts changes to direct files. Click it to see the file list. Listed and unlisted net changes add up to the current folder’s net change. **Smart** is the default. Under **Settings → General → Rapid Changes Depth**, choose **Deepest** or limit the search to 1–12 levels. Choose 100 MB, 250 MB, 500 MB, 1 GB or 2 GB, or enter a custom minimum in whole MB. Enter `0` for all nonzero changes. The space chart saves its minimum separately.
- **Inspect the files behind a change.** Option-click a row (including Current Folder), or right-click and choose **View File List**. The largest changes appear first, whether positive or negative. Even after browsing deeper, **Back to Rapid Changes** returns to the original folder, filters, sort order and list position. The regular navigation buttons and swipe gestures still work as usual.
- **Adjust the layout.** Drag panel titles to rearrange panels and dividers to resize them. Use `⌘+`, `⌘−` and `⌘0` to zoom from 90% to 150% or reset to 100%. The window expands when the layout needs more room.
- **Choose an app icon.** In **Settings → General → App Icon**, choose Terracotta Sun (default), Graphite, Frost Silver, Polar Night or Classic. Your choice appears in the Dock while Space Helper runs and is restored at launch. Finder keeps the Terracotta Sun icon.
- **Use the menu bar.** Click to reopen the window or right-click for settings. New installations use Tiles and Dot. In **Settings → General → Menu Bar**, preview other icons, including a disk usage ring, or show up to two lines of numbers. Turn off **Show in Menu Bar** to hide both the icon and the numbers. Click Space Helper in the Dock to reopen the main window.

Click a column heading in a detail table to sort it. Click again to reverse the order. **All Changes** starts with the largest changes by magnitude. Click **Net Change** to sort by signed value.

### Search by name or path

Press `⌘F` or `/`, then choose the entire location or the current folder and its descendants. The **Search Results** panel shows the scope and number of matches displayed. The first 100 matches in path order across the selected disks form the result page. Click a column heading to sort that page. Press `Esc` to leave the search field.

| Query | Match |
| --- | --- |
| `report 2026` | Both words in any order, with at least one in the item name |
| `"final report"` | A phrase with its space preserved |
| `src/config` | A path such as `App/src/internal/config.swift` |
| `shl` | `SpaceHelper` with fuzzy matching enabled |
| `=config bak` | A contiguous `config` even when fuzzy matching is enabled for `bak` |

![Space Helper search showing matching files and folders, highlighted names, and their containing folders](docs/images/search.png)

## Background monitoring

**Closing the window** keeps monitoring active. **Quitting the app** stops it by default. Both services below are optional and off by default.

To keep recording after you quit, enable **Settings → Advanced → Background Monitoring → Separate monitoring service**. Choose **Space Helper → Quit Space Helper** from the menu bar, then reopen the app and check for **Background service connected**. If macOS requests approval, turn on **Space Helper** in **System Settings → General → Login Items & Extensions**, then quit and reopen the app.

### Restricted Folder Statistics

1. Once connected, open **Settings → Advanced → Restricted Folder Statistics**. **View eligible folders** lists candidates for the current location.
2. Choose **Enable Restricted Folder Statistics…**. If administrator approval is requested, click the notification or turn on **Space Helper** in **System Settings → General → Login Items & Extensions**. Measurement starts automatically after approval. You don’t need to add the helper to Full Disk Access.
3. The status bar shows how many paths are **Restricted** and how many of those have been **Measured**, including partial readings. Click the counts to sort by **Allocated** or **Files**. **Reason** explains why the regular index could not read the path. **Measurement** shows whether the service obtained a usable result.

The service runs as root on demand. It checks newly discovered restricted folders in monitored locations on the startup disk, including user and sensitive system folders. It returns allocated bytes, file counts and coverage. It does not read file contents or send back a list of child names. [How the services work](docs/DAILY_MONITOR.md) (Chinese)

| Result | How to read it |
| --- | --- |
| Included | The measurement replaces the regular index’s contribution for that subtree in path totals. |
| Partial · ≥ | Only readable files are counted. The number is a lower bound. |
| — | No usable measurement yet. Check the status for pending work, denied access or a failed check. |

The first measurement sets a baseline. Later comparable changes appear in trends. The **Uncovered** count tracks paths that the regular index could not fully read. A measured folder can still count as uncovered because its contents may remain unsearchable.

**Why totals differ.** The regular index checks clone and hard-link counts in the background. A partially rewritten clone may still share blocks, so deduplicated sizes are estimates. The amount a deletion frees also depends on other references. Restricted measurements contribute to the by-path total and file count. Free space comes directly from the file system.

**Does switching affect history?** Your history stays intact. The default change measure counts shared space when the first copy appears and when the last copy disappears. The time range popover has an independent **By path** option. Historical size estimates continue to use recorded path totals. Older entries that only recorded path totals appear the same under either change measure.

## Updates and removal

- **In-app update (recommended).** Choose **Space Helper → Check for Updates…** or **Settings → General → Software Update → Check Now**. Leave the separate monitoring service and Restricted Folder Statistics enabled if you use them. Follow the prompts to install and relaunch. Space Helper automatically restarts the services you had enabled. If macOS asks for approval again, allow **Space Helper** in **System Settings → General → Login Items & Extensions**.
- **Automatic checks.** The default interval is 24 hours. Change the interval or disable checks in **Software Update**. You can still check manually and see the last check’s time and result.
- **Manual replacement, Homebrew upgrade or uninstall.** If the privileged service is registered, choose **Disable and Remove Privileged Service** first. If the separate service is on, turn it off, quit from the menu bar, reopen the app, and confirm **Monitoring in the app**. Quit before replacing or removing the app. For older builds without an updater, install the new app in the same location.

<details>
<summary>Software Update settings</summary>

![Software Update settings showing the 24-hour interval, an example check result, and the Check Now button](docs/images/software-update.png)

</details>

## Startup and diagnostics

After an update or restart, Space Helper normally reuses the saved index and catches up on changes since the last checkpoint. You can follow progress in the status bar.

| Status | What it means |
| --- | --- |
| **Verifying Startup History** | Space Helper waits for macOS to archive file events, then checks the archive for gaps. |
| **Catching Up** | Space Helper is processing pending changes. This can happen during normal monitoring and does not by itself indicate a full scan. |
| **Waiting for file activity to settle** | macOS reported missing events during heavy file activity. Space Helper will retry recovery automatically. |
| **Rescanning** | Space Helper is rebuilding the index for the monitored location. This can happen if the saved index is missing or damaged, a saved change cannot be replayed, or the macOS event history no longer matches the saved checkpoint. |

If rescans recur, turn on **Record Diagnostics** before the next restart. Starting with 0.3.0, the logs record why a startup scan was needed and, if index recovery failed, where it failed. These entries omit file names and paths. See [snapshot recovery diagnostics](docs/BINARY_FORMAT.md#快照和增量) (Chinese).

**Record Diagnostics** and **Allow Local Diagnostics** under **Settings → Advanced → Diagnostics** are separate and off by default on a fresh install. Logs rotate locally and retain at least the last hour of detailed events. Busy periods can use more disk space. The connection lets processes running as the same macOS user query the running app and turn recording on or off. See [the diagnostics commands](docs/DEVELOPMENT.md) for details.

## Build from source

Use macOS 14 or later and a Swift 6 toolchain. Run these commands from the repository root.

```sh
Scripts/run_tests.py
Scripts/package_app.sh
open "build/Space Helper.app"
```

The default local package runs monitoring in the app. Building the optional services requires a stable signing identity and the [service build options](docs/DAILY_MONITOR.md#构建与验收) (Chinese).

The CLI can scan, search, and verify an index independently. This example indexes the repository’s `Sources` folder and compares the saved snapshot with a fresh scan. The snapshot stays in a temporary directory.

```sh
swift build -c release --product space-helper
sample_dir="$(mktemp -d)"
snapshot="$sample_dir/sample.shidx"
.build/release/space-helper scan "$PWD/Sources" --output "$snapshot"
.build/release/space-helper search "$snapshot" ChangeInterval
.build/release/space-helper verify "$snapshot" "$PWD/Sources"
```

## Headless test API

The app can run its monitoring and search model against a real folder with temporary index and history files. It reads one JSON request per line and writes one JSON response per line.

```sh
swift run -c release space-helper-app --test-api Sources <<'JSONL'
{"op":"status"}
{"op":"search","query":"ChangeInterval"}
{"op":"open","path":"SpaceHelperApp/ChangeInterval.swift"}
{"op":"changes","interval":"minute"}
{"op":"quit"}
JSONL
```

Use `waitReady` to wait for the full index and `waitForRow` to assert changes after creating, renaming, or removing files. `quit` or end of input stops monitoring and removes the temporary state. The [Chinese README](README.zh-CN.md#无窗口测试-api) has the full command reference. Run `python3 Scripts/test_api_smoke.py .build/release/space-helper-app` for the smoke test.

[Development and operation](docs/DEVELOPMENT.md) · [Validation](docs/VALIDATION.md) · [Snapshot format](docs/BINARY_FORMAT.md) · [Release process](docs/RELEASING.md)

## License

Space Helper is available under the [MIT License](LICENSE). See the notices for [fzf](Resources/fzf-LICENSE.txt) and [Sparkle](Resources/Sparkle-LICENSE.txt).
