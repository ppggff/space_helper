# Space Helper

[English](README.md) · 简体中文

Space Helper 是 macOS 的只读磁盘空间监控工具。它直接读取磁盘容量，在选定的文件夹中建立文件名索引，使用 FSEvents 更新目录汇总，提供 SwiftUI 主窗口、菜单栏入口和命令行对账。

![Space Helper 示例目录的空间分布、磁盘已用空间趋势和最近目录变化](docs/images/dashboard.png)

## 安装与更新

发行包支持 Apple Silicon Mac，要求 macOS 14 或更新版本。使用以下 Homebrew 命令安装。

```sh
brew install --cask ppggff/tap/space-helper
```

也可以从 [GitHub 最新发行版](https://github.com/ppggff/space_helper/releases/latest) 下载 ZIP，解压后将 `Space Helper.app` 拖进「应用程序」。

1. **首次打开。** 发行包使用项目的自签名证书，尚无 Apple 公证。请从上述官方渠道获取。如果 macOS 提示无法验证开发者，尝试打开后进入「系统设置」→「隐私与安全性」，找到 Space Helper 并选「仍要打开」。该操作仅放行这个应用，无需安装或信任证书。 [Apple 的首次打开说明](https://support.apple.com/zh-cn/102445)
2. **查看磁盘容量或开启文件监控。** 没有启用的文件夹时，主窗口自动显示启动磁盘的容量。要跟踪文件占用和变化，可以添加文件夹并点击「开始监控文件夹」。开启文件监控前，请在「系统设置 → 隐私与安全性 → 完全磁盘访问」添加并启用 `Space Helper.app`。如系统提示退出并重新打开，请按提示操作。可以从主窗口的权限提示或「设置 → 高级 → 磁盘访问」重新验证。
3. **检查更新。** 在「设置 → 通用 → 软件更新」查看最近一次检查的时间和结果，也可点击「立即检查」。自动检查默认开启，每 24 小时检查一次。可以调整间隔，关闭自动检查后仍可手动检查。

![软件更新区块显示 24 小时的检查间隔、示例检查结果和立即检查按钮](docs/images/software-update.png)

也可以从「Space Helper」应用菜单选择「检查更新…」，或点击主窗口顶部出现的「有可用更新」，按 Sparkle 提示下载、安装和重启。如果本地旧版尚未内置更新功能，请先退出旧版，再将当前发行版安装到原位置。

## 本地运行

需要 macOS 14 或更新版本和 Swift 6 工具链。在仓库目录执行：

```sh
swift build -c release
swift test
Scripts/package_app.sh
open "build/Space Helper.app"
```

在窗口中选择监控位置并开始。应用会在启动监控前检查完全磁盘访问。CLI 可在普通样例目录独立使用：

```sh
.build/release/space-helper scan /path/to/folder --output /tmp/space-helper.shidx
.build/release/space-helper search /tmp/space-helper.shidx 文件名
.build/release/space-helper verify /tmp/space-helper.shidx /path/to/folder
```

首次建立索引时可以进入已经读到的目录。扫描期间目录大小会继续累加，界面会显示“首次扫描中”。已有索引的整卷重建继续提供上一次完整结果。Apple Silicon 的内置卷默认按性能核心数使用 4 至 6 个读取线程，其他扫描位置默认使用 4 个。CLI 的 `scan --workers N` 可指定 1 至 16 个读取线程。

主窗口的「空间分布」可切换横条与矩形树图。矩形面积对应按路径分配量，橙色描边表示增长，绿色描边表示缩小。单击文件会高亮选中，单击目录会将其设为当前目录。树图下方的「小块明细」和「其他」可在图表内展开项目。路径栏可直接返回任一上级目录。返回上级时会保留最近访问的下级路径，进入另一条分支时再替换。

主窗口支持全屏。拖到另一面板的标题或中央可交换位置。拖到另一面板内容区的上沿或下沿，可将这两块叠在同一侧；拖到左沿或右沿可让两块排在同一行。拖到整个工作区的左缘，可把该面板放在左侧，另外两块叠在右侧。拖动时只预览能改变当前布局的落点。拖动分隔线可调整面板大小。应用会记住面板布局。

按 `/` 进入搜索，按 Esc 或点击外部离开输入框。搜索栏右侧的搜索范围菜单可切换「整个监控位置」和「此目录及子目录」。单个词匹配名称内的连续文字。多个词用空格分开，顺序不限。词可分别匹配名称和父目录，至少一个词要命中名称。用 `/` 表示路径层级，例如 `src/config` 可以找到 `App/src/internal/config.swift`，`src/` 列出匹配目录里的条目。双引号可以保留词中的空格。

![Space Helper 在示例目录中搜索文件和文件夹](docs/images/search.png)

开启「模糊匹配」后，`shl` 可以找到 `SpaceHelper`。可在词前加 `=` 强制连续匹配，例如 `=config bak`，也可以写 `="final report"` 或 `src/=config`。名称和父目录高亮实际命中部分。同一个搜索词使用同一种颜色，多个词按输入顺序分色。索引按路径取前 100 项，窗口按当前列排序。

每个监控位置对应一个文件夹。启用多个文件夹时，可从主窗口左上角切换。在设置中启用所需的文件夹，再用主窗口的按钮统一开始或停止文件夹监控。停止后可以浏览最后保存的索引，底部会显示停止时间。选中文件夹后，顶部依次显示当前目录占用、磁盘可用空间、当前目录净变化和净速率。点各面板标题旁的图标，可以单独切换该面板显示的磁盘或目录数据。关闭主窗口后，后台监控继续运行。单击菜单栏图标或数字打开主窗口，右键或按住 Control 单击可打开菜单。在「设置 → 通用 → 菜单栏」可预览动态容量环、其他图标或纯数字，最多显示两行读数。在文件夹的「空间分布」图下方调整「门槛」，可按已分配空间过滤小项目，总占用和占比保持不变。按 `⌘+`、`⌘−` 或 `⌘0` 调整界面缩放，按 `⌘Q` 退出客户端。每个数据目录只允许一个进程写入索引。

在「设置 → 高级 → 后台监控」启用[独立后台服务](docs/DAILY_MONITOR.md)，退出再重新打开后生效。连接后，退出客户端仍会记录磁盘容量和已启用文件夹的变化。

连接后可在「高级」单独启用「受限目录统计」。如系统提示，请在「系统设置 → 通用 → 登录项与扩展」批准 Space Helper 的 `space-helper-privileged`。它会统计启动磁盘上通过校验的受限目录，包括新发现的用户目录和敏感系统目录。服务只返回分配空间、文件数和覆盖情况，不读取文件内容。两项服务默认关闭。

应用内更新会自动交接。手动换包（包括使用 Homebrew 升级）或卸载前，如已启用特权服务，先点「停用并移除特权服务」。再关闭「独立后台服务」，退出并重开，确认显示「当前由应用监控」后再退出。

底部「访问受限」和「错误」可打开路径明细。目录在扫描期间消失时，复查确认路径已经不存在后会清除该项。

点击增长与缩小列表中的目录可直接进入，点击文件可定位并在目录表高亮。点击表头的「变化」可在按增长和按缩小排序之间切换。「查看全部变化」支持按时间范围逐层浏览，也会标记已删除或移走的路径。主窗口和变化详情显示当前目录最近一分钟的净速率。速率只计入能归因于实时变化的分配字节净额。启动补放、权限补读和校准差额在历史中单列。

在「实时变化」中切换「磁盘」和「目录」时，会保留所选时间范围。磁盘图根据文件系统的总容量和可用空间绘制已用空间。占用增加时曲线上升，释放空间时下降。图上摘要显示当前已用空间、区间净变化和峰值占用。目录趋势图按记录时间绘制已索引目录的累计净变化，只有一条变化时也会标出时间和增减量。较长区间沿用已有的分钟或小时汇总，会话趋势最多显示最近一小时。

**空间口径。** 按路径分配量分别计入每个路径。去重占用和可释放量根据 hard link、APFS clone 元数据估算，部分共享块会造成偏差。卷可用空间直接取自文件系统。界面会单独列出未覆盖的路径数。

在目录列表、搜索结果、路径栏、空间分布和变化列表中，右键点击文件或文件夹可以在 Finder 中显示、复制完整路径或查看空间详情。文件详情可以复核 APFS 独占字节和当前硬链接数。文件夹详情显示已索引文件的按路径分配量、去重后占用和预计可释放量。

## 启动与诊断

从已有索引恢复监控时，本地队列清空后仍可能显示「正在核对启动历史」。应用在等待或核对 macOS 文件事件归档，核对通过后才能推进已保存的游标。

「设置 → 高级 → 诊断」中的「记录诊断信息」和「允许本机诊断连接」可以分别开启，全新安装时均默认关闭。记录开关启用后，日志保存在本机并按大小轮换。连接开关启用后，同一个 macOS 用户下的进程可以查询运行状态和开关日志记录。具体命令见[开发与运行](docs/DEVELOPMENT.md)。

## 无窗口测试 API

在仓库根目录运行下面的示例。测试进程使用主窗口的模型和真实文件系统事件，独立创建临时索引和历史。每次启动都会扫描指定目录。脚本通过标准输入发送一行 JSON，在标准输出读取一行响应。

```sh
swift run -c release space-helper-app --test-api Sources <<'JSONL'
{"op":"status"}
{"op":"search","query":"ChangeTracker"}
{"op":"open","path":"SpaceHelperApp/ChangeTracker.swift"}
{"op":"changes","interval":"minute"}
{"op":"quit"}
JSONL
```

| 操作 | 行为 |
|---|---|
| `status` | 读取根目录、索引条数、按路径分配字节、未覆盖和权限错误数。`caughtUp` 表示事件队列已追平，`incomplete` 单独反映不完整覆盖。 |
| `rows`、`search` | 读取当前行，或用 `query` 执行窗口搜索。`scope` 可用 `location`（默认）或 `directory`（此目录及子目录），`fuzzy: true` 开启模糊匹配。搜索行的 `nameHighlights` 和 `parentHighlights` 是 UTF-16 起止偏移，结束位置不包含在内。空字符串返回目录浏览。 |
| `open`、`parent`、`sort` | `open.path` 使用响应中的根相对路径，打开目录，或定位搜索结果的父目录。`parent` 返回上级。`sort.field` 可用 `name`、`allocated`、`logical`、`files`，目录浏览时还可用 `change`。重复选择同一项切换方向。 |
| `waitForRow` | 等待当前结果出现指定的 `path`，或用 `present:false` 等待它消失。`timeoutMs` 默认 10,000，最长 300,000。适合外部脚本实际创建、改名、删除文件之后断言。 |
| `changes` | 可传 `interval` 为 `minute`、`hour`、`day`、`week`、`session`。可传根相对 `path` 查询未浏览或已删除的路径。`fromUnixSeconds`、`resolutionSeconds`、`gap`、`limitedDetail`、`incompleteCoverage` 分别表示统计起点、时间粒度、监控间断、明细压缩与覆盖缺失。返回该目录的区间净变化、有变化的子项及 `directoryNetBytesPerSecond`，同时提供根目录的会话净变化和最近一分钟净字节速率。`fullHistory` 表示该目录的历史是否覆盖所选区间。 |
| `detail` | 传当前文件行的 `path`，重新读取分配量、独占字节、硬链接数及删除该路径的预计可释放量。 |
| `restart`、`waitReady` | `restart` 使用同一隔离状态停止并重新启动监控。用 `--test-api ROOT --progressive` 观察第一次发布的部分结果，`status.partialScan` 标明是否正在首次构建，`waitReady` 等待完整索引。 |
| `window` | 传 `visible:false` 模拟关窗，两种状态均可读 `status` 和 `changes`。传 `visible:true` 恢复浏览。 |

行列表支持 `offset` 和 `limit`，默认返回前 100 行，单次最多 1,000 行。`count` 是分页前的结果数。操作成功返回 `{"ok":true,"result":…}`，命令错误或等待超时返回 `{"ok":false,"error":"…"}`，下一条命令仍可执行。`quit` 或输入结束会停止监听并清理临时状态。启动失败会写入标准错误并以非零状态退出。

`changes.trend` 提供图表的时间起止、汇总粒度及各点的记录时间、增减量和累计净变化。所选期间没有净变化时返回 `null`。

运行 `python3 Scripts/test_api_smoke.py .build/release/space-helper-app` 可在临时目录验证整套交互，需要本机进程能够启动 FSEvents。API 测量到模型发布为止，原生窗口的实际绘制、焦点和系统权限弹窗仍通过界面验收。

[开发与运行](docs/DEVELOPMENT.md) · [验证记录](docs/VALIDATION.md) · [快照兼容性](docs/BINARY_FORMAT.md) · [项目审查](docs/PROJECT_REVIEW_2026-12-01.md)

## 许可证

项目采用 [MIT 许可证](LICENSE)。第三方许可见 [fzf](Resources/fzf-LICENSE.txt) 和 [Sparkle](Resources/Sparkle-LICENSE.txt)。发布维护见[发行流程](docs/RELEASING.md)。
