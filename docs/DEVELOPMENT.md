# 开发文档

## 当前状态

本仓库包含一个 **Swift + C 的验证原型**，以及一个只读 SwiftUI 垂直切片，尚不是可分发的完整 macOS 应用：

- 已实现：C 连续批次构建、兄弟链表子项索引、稀疏目录汇总、紧凑身份哈希表、FSEvents 对账、二进制 V6 压缩列式快照、mmap 基线、有界增量保存与重放、有界 Top-N 搜索、低频 allocated 校准、hard-link/clone 去重与保守 Freeable、紧凑 SwiftUI 仪表盘、多监控位置、设置、菜单栏入口、本地签名应用包和自动化验证。
- 已验证：百万级文件、权限拒绝保留、外置 APFS 卷监听、真实挂载边界、多位置并行与恢复、快照校验与增量重放、一小时受控驻留、真实窗口与菜单栏交互、实时增量展示和本地签名。
- 未实现：独立 overlay journal、内容搜索、Developer ID/公证发布；partial clone 的精确共享块和可释放空间仍未验证。真实约 204 万条稳定监控的 `phys_footprint` 已约 83 MiB，但首次构建、保存峰值和更多场景的长期驻留仍需验证。
- 参考项目审计见 [REFERENCE_AUDIT.md](REFERENCE_AUDIT.md)。
- 实测结果与未验证边界见 [VALIDATION.md](VALIDATION.md)。
- 启动卷事件放大根因与重构方案见 [EVENT_RECONCILIATION_REVIEW.md](EVENT_RECONCILIATION_REVIEW.md)。
- 二进制布局见 [BINARY_FORMAT.md](BINARY_FORMAT.md)。

## 环境

- macOS 14+（当前实测为 macOS 27.2.1，Apple Silicon）
- Xcode / Swift 6.x
- 无第三方 Swift package 依赖

常用命令：

```sh
swift build
swift test
swift test --sanitize=address
swift build -c release
```

## 应用图标

四款 Dock 图标共用 [AppIcon.svg](../Resources/AppIcon.svg)。母版可直接打开，默认显示赤陶日光。底板、圆角、方块、圆点和缩放只在母版里编辑。石墨黑、雾银白和极夜蓝的配色在 [generate_app_icons.py](../Scripts/generate_app_icons.py) 的 `PALETTES` 中维护。经典图标和菜单栏模板独立保留。

常规打包直接使用仓库里的 ICNS。修改图标时，在 macOS 上安装 librsvg（`brew install librsvg`），从仓库根目录运行：

```sh
python3 Scripts/test_app_icons.py
python3 Scripts/generate_app_icons.py
python3 Scripts/generate_app_icons.py --check
```

几何测试仅需 Python 标准库。生成器将母版直接渲染为 16、32、128、256、512 pt 的 1× 和 2× 资源，再用系统 `iconutil` 打包。提交时一并包含更新的源文件和 `Sources/SpaceHelperApp/Resources/Space*.icns`。单独运行 `--check` 只在临时目录重建并逐字节比对，渲染器或系统版本变化也可能影响结果。当前资源使用 librsvg 2.63.0 生成。

## CLI

以下命令均使用 `.build/release/space-helper`；Debug 可用 `.build/debug/space-helper`。

### 扫描并保存快照

```sh
.build/release/space-helper scan /path/to/root --output /tmp/space-helper-index.shidx
```

输出包括记录数、目录数、扫描耗时、issue 数、logical/allocated、文件数和目录数。`--output` 路径会被自动排除在本次扫描外。旧 JSON 快照不再受支持。

### 搜索快照

```sh
.build/release/space-helper search /tmp/space-helper-index.shidx query --limit 100
.build/release/space-helper search /tmp/space-helper-index.shidx query --min-allocated 1048576
```

输出字段依次为路径、逻辑大小、分配大小。加载使用只读 mmap，不再执行 JSON 反序列化。

### 快照与全新扫描对账

```sh
.build/release/space-helper verify /tmp/space-helper-index.shidx /path/to/root
```

流式遍历 fresh 索引，并通过快照侧路径字典比较文件元数据、目录身份/类型和目录汇总。目录修改时间不参与判断；任何权限问题或差异都会失败。校验字典会使用额外内存，不属于产品常驻路径。可重复使用 `--exclude PATH`，快照自身自动排除。

### 监听变化

```sh
.build/release/space-helper watch /path/to/root \
  --snapshot /tmp/space-helper-index.shidx --duration 30
```

V6 快照有已保存的游标且卷 UUID 匹配时，加载索引、重放历史并补扫未覆盖范围。旧格式、零游标或卷 UUID 不匹配时后台重建。`--snapshot` 位于监控根内也会被排除，不会进入索引。监听会通过 `configurePersistence` 启用后台保存：默认间隔 300 秒、overlay 阈值 100,000 条；普通变化合并保存，超限立即排队，停止监听前刷新脏快照。`PersistenceOptions.initialSaveDelay` 默认 0；UI 使用 1 秒，让首次内容读取优先于首次快照保存。

自定义目录注册监听器后，会比较根目录身份与修改时间，发生变化时核对直接子项。此操作沿用已确认的游标。启动卷从上次保存的游标开始回放并持续监听。启动时记录设备已经归档的位置，待设备归档游标推进，再用第二条短期事件流核对启动交界处的变更。核对完成前，快照保留上次确认的游标。macOS 报告事件丢失时，控制器仍会启动恢复。

自定义目录收到文件创建、改名或删除通知后，会在约一秒内合并同一父目录的核对工作，重新读取直接子项。批量操作只报告部分文件名时，这一步也能修正同目录其他文件的新增和删除。

实时事件超过 4,096 个不同路径时，纯删除批次可按每次 512 条让出索引队列，供读取请求穿插执行。剩余条目留在原事件队列，保留失败状态、过滤游标和补扫约束。混合移动、历史边界及明确丢失信号仍按整体处理。删除路径按批匹配待重试子树。只有过滤游标推进时也按保存间隔检查持久化，达到覆盖层上限时可以提前执行。

延后批次可以在后台预读大目录的直接子项，再在索引队列内核验并安装。新提示与实际索引变更按目录使预读失效，重试一次时保留仍有效的兄弟目录列表。批次应用完成前，待办继续约束保存游标。排查浏览目录的排队时间时，可将同一单调时钟上的 `browse_index_queue` 与 `deferred_batch`、`shallow_reconcile` 的区间对齐。`deferred_listing_read` 是后台枚举时间，`shallow_reconcile.details.prepared` 表示该次安装是否用了预读结果。

局部对账根据索引规模估算成本。仅按目录个数触发全卷重建时，必须同时达到 32 个目录和当前索引条目数的一半。另外两个触发条件分别是直接路径数与深扫范围数之和达到 10 万，或估算的深扫记录达到 10 万且至少占索引的一半。诊断里的 `plannedDirectPaths`、`plannedDeepRoots`、`estimatedDeepRecords` 可用于核对触发原因。

后台深扫完成后，索引队列按父目录比较新旧两棵树的直接子项，整支移除消失的目录，再按父目录优先的顺序应用元数据和回放期间的事件。`deep_reconcile` 分别记录扫描耗时 `scanMilliseconds`、结果排队耗时 `installWaitMilliseconds` 和队列内安装及回放耗时 `installMilliseconds`。可用 `installStartUptime` 对齐同一台机器上的查询计时。

### 诊断日志与启动卷测试

`scan` 和 `watch` 支持 `--diagnostics LOG.jsonl`，按时间记录 start、initial_scan、events、save、calibration 和 stop。字段包括记录数、目录数、事件数、revision、耗时、issue 数和聚合 allocated；不记录完整文件路径或文件名。`IndexController` 的 `DiagnosticsRecorder` 是可选项，默认不启用，不给正常 UI 增加持久化日志开销。

应用「设置 → 监控位置 → 文件事件合并间隔」默认 200 ms，也可选 120 ms。更改时会从各自保存的索引继续启动正在运行的监控。命令行可以独立覆盖该参数，`start` 诊断会记录实际值 `fseventsLatencyMS`。

日常监控用 200 ms。需要更快看到高频重复写入后的索引更新时，可试 120 ms。2026-12-08 的隔离目录对照中，每种写入模式、每档各四轮。反复写入同一批文件时，120 → 200 ms 将回调中位数从 49 降到 30，进程 CPU 时间中位数从 0.107 秒降到 0.072 秒，末次写入后追平从 168 ms 增到 266 ms。分散写入时，200 ms 的追平中位数为 174 ms，120 ms 为 202 ms。这些读数来自同一 Release 核心的路径监听，实际启动卷和窗口显示延迟要按各自负载测量。

```sh
.build/release/space-helper watch /path/to/fixture --duration 30 \
  --fsevents-latency-ms 120 --diagnostics /tmp/space-helper-watch-120.jsonl
```

启动卷受控测试：

```sh
Scripts/run_startup_volume_test.sh 300
```

脚本监控 `/`，排除 `benchmarks/results`，保存 JSONL、控制台输出、每秒 CPU/RSS/VSZ 采样和每 15 秒 `phys_footprint`，结束后从同一快照重启 2 秒，用于确认是否发生不必要重扫。挂载边界仍由 `stat.st_dev` 检查。原始产物保留在本机 `benchmarks/results`，不提交。

在应用的「设置 → 诊断」开启记录，可立即为正在运行的监控收集诊断。开关保存在 `settings.json`。没有保存过开关的设置仍可用 `--record-diagnostics` 启动诊断。每个监控位置的 JSONL 日志保存在设置中的日志文件夹。详细事件日志达到 8 MiB 后尝试轮换，只有旧文件最后一次写入已满一小时才允许覆盖。应用重启后仍按修改时间检查。每组保留当前和上一份文件，高负载时允许超过 8 MiB。停用、手动清除或磁盘写入失败可能导致缺口。除核心事件外，`ui_content` 记录视图模型发布内容，`ui_catchup` 记录队列追平及覆盖状态。事件批次记录索引分配量和处理到的事件 ID，省略搜索词和文件名。

开启诊断并监控启动卷根目录时，应用内监控和后台服务都在容量日志 `volume-capacity.jsonl` 中写入 `capacity_reconciliation`。每条记录对应刚结束的一分钟，使用分钟边界前最后一次容量采样。它复用容量采样和索引历史，不额外枚举目录。首个不完整分钟不做对账。采样间隔超过 10 秒、缺少 Data 卷读数或监控跨越重启时，不把缺失的一侧记为零。

- `diskDeltaBytes` 是整盘已用变化，`dataDeltaBytes` 是 Data 卷变化，`outsideDataBytes` 为两者之差。能取得 VM 卷读数时另记 `vmDeltaBytes`。
- `directoryDeltaBytes` 是根目录的净分配量变化，已含补读和受限统计。各 `source.*` 是其中的来源分量，不能再加一次。
- `unexplainedBytes` 为 Data 卷减目录的变化，绝对值达到 500 MB 时标记 `largeResidual`。先检查 `status`、`limited`、`incompleteCoverage`、前后分钟是否相互抵消，再对照 `largestStepBytes` 和同一时段的事件日志。分钟边界工作未完成时为 `unverified`。共享块、排除路径和延迟补放都可能造成差额，不能把差额直接归到某个目录。

- `boundaryEventID` 为跨分钟采样到达索引队列时已接收的游标，包含待处理和已过滤的事件。只跟踪当时的工作及其衍生任务，后来的独立扫描不阻塞。队列可持续接收新事件。每 100 毫秒异步检查一次，等待预算 10 秒。等待超时、恢复、失败和中断由 `boundaryStatus` 区分。该检查不会推进持久化游标，也不强制刷新事件流。
- `queueEmptyAtSample` 和 `queueEmptyAtCompletion` 描述全队列状态，`boundaryWaitMilliseconds` 表示本次检查耗时。队列健康另看批次中最老事件的年龄、待处理数量趋势和处理失败。跨分钟时仍按实际入账时间统计，延迟写入不倒填至上一分钟。完成检查只证明已收到的工作处理完毕，不能证明系统尚未投递的变化也已入账。

运行 `python3 Scripts/reconcile_capacity.py` 可只读汇总最近 1、6、12、24 小时的可比分钟，也可传入复制出的诊断目录。输出包含匹配分钟数、净差额、绝对差额之和和大额差异最大的 10 个分钟。相邻分钟合计能帮助识别跨分钟延迟。另列最近连续 1、5、15、60 分钟的差额，存在缺口时标记为不完整。队列趋势使用当前和上一份详细日志的实时批次样本，按五分钟分组，不代表队列空闲时间的占比。日志轮换或采样不足时，只统计匹配分钟，不外推整段。

### 目录变化的核对方法

整库恢复与全盘校准会按路径配对两棵树的目录。每个目录先从自身占用中扣除直属子目录的占用，再比较两侧差额。这样父目录净变化为零时仍能定位发生增减的子目录。后台比较使用冻结索引，安装前校验两侧修订号。若并发修改或保留不可读子树导致结果过期，则按最终索引重新计算。首次扫描只建立基线。

活动归档的可选 `anchors` 保存最近两次索引冻结后各直属目录已记账的净额，用于处理索引与历史异步落盘。仅在卷与排除范围、索引保存时间、游标、记录数和分配量相符，且能核对归档总量时抵扣。再次中断时用 `pendingOverlap` 保存尚未抵扣的部分。追平后结清离线期间回到旧大小的目录。不同事件日志或缺少有效基准的旧版超前归档不强行推断重复量。过去已丢失的明细无法从当前索引恢复。


- 每次事务只生成一份路径增量。前 8,192 个文件可保留文件名，其余按直属目录记账。大目录移动按各目录直属占用转移，避免把子树变化重复计入父目录。文件明细不完整时，目录总量和来源仍保留，列表隐藏该目录可能只剩一侧的文件名。目录条数随有变化的目录数增长，文件预算不限制目录数。
- 1、3、6、12、24 小时的起点取起始分钟，包含恰在起点发生的变化。最近 24 个已结束小时另存分钟摘要，只拆分跨起点的首小时。旧归档缺少摘要时保留实际小时起点，标记明细受限。原先已被丢弃的明细无法补回。
- 运行 `swift test -c release --filter 'AttributionTests|LedgerTests'`。参考实现按独立事件列表和路径前缀求和，验证固定种子的 30 小时负载、归档恢复、历史曲线、时间边界及 10 万和 100 万条内存批次。这些测试不模拟真实卷的共享块分配或 FSEvents 丢失。
- 旧版没有逐分钟对账日志时，可在独立工作树运行 `mkdir -p build/verification`，再运行 `python3 Scripts/shadow_capacity.py --hours 24 > build/verification/shadow.csv`。省略 `--hours` 只采一次。每 10 分钟只读启动卷归档和容量日志，CSV 不包含路径。运行 `python3 Scripts/shadow_capacity.py --report build/verification/shadow.csv` 按最后匹配分钟汇总，重复分钟取最后一笔。休眠、日志轮换、缺少分钟桶和监控间断会减少匹配数。覆盖标记按小时保守计算。旧版队列是否已追平未知，不能用该结果证明所有事件已送达，也不能替代新版现场验证。

「设置 → 诊断 → 允许本机诊断连接」为当前用户开关 Unix socket。连接默认关闭，设置立即生效。可用 `space-helper live-diagnostics status` 或已打包可执行文件的 `--live-diagnostics status` 查询运行实例。每个监控位置返回最近一次采样及其年龄、待处理队列、内存游标、已确认保存的检查点游标，以及启动历史核对进度。应用发现归档就绪的时间记为 `archiveReadyUptime`。同一入口的 `recording on` 和 `recording off` 对应设置里的「记录诊断信息」。

启动历史检查的默认间隔上限是 3 秒。设置中的诊断区域会显示默认值。CLI 的 `watch --history-poll-max-seconds` 可覆盖本轮测试值。原生测试入口 `space-helper-app --test-api ROOT --snapshot COPY --history-poll-max-seconds 15` 将提供的测试快照和增量复制到独立工作区。该入口也接受 `{"op":"restart","historyPollMaxSeconds":3}`，下一次启动监控时采用新值。测试 API 的 `status` 返回实际生效的 `historyPollMaxSeconds`。

容量日志每两秒采样启动盘共享可用空间和同一 APFS 容器下各已挂载卷的占用。两次采样间变化达到 256 MiB 时使用 `volume_capacity_jump`。采样独立于窗口和索引状态，按大小轮换。「清理诊断记录」清理容量日志、监控诊断日志和旧版诊断文件。

### 基准

```sh
.build/release/space-helper benchmark /path/to/root --runs 3 --query file
```

`--query` 可省略。输出扫描 JSON 和每次搜索耗时。完整基准脚本为 `Scripts/run_benchmarks.sh [fixture] [runs] [directories] [files-per-directory]`，默认生成 256×390 文件；百万级复现使用 `Scripts/run_benchmarks.sh benchmarks/fixtures/synthetic-1m 2 1000 1000`。

对比两个已构建版本的日常事件处理开销，传入各自的 `Contents/MacOS/space-helper-app` 可执行文件。先构建用于生成初始索引的 CLI。

```sh
swift build -c release --product space-helper
python3 Scripts/measure_event_cpu.py "$BASELINE" "$CANDIDATE" --seconds 25
```

脚本创建 128 个目录、每目录 384 个文件的临时数据集。两个应用通过 `--test-api` 读取同一份刚生成、没有独立校准记录的快照，各用独立状态接收真实文件事件。两边追平后开始计时，分别测量隐藏窗口刚启动的一段时间、继续静置、每秒两次分散写入、每秒集中写入 64 和 128 个文件、前台模型每秒集中写入 64 个文件、保持前台模型静置。第二轮交换启动顺序并重新扫描。

输出逐行 JSON，CPU 以单核为 100%，每秒采样一次物理内存。用 `proc_pid_rusage` 的指令计数差除以阶段耗时，作为主频波动时的辅助指标。系统没有返回指令数时该字段为 `null`。每段检查追平状态、记录数和分配量，并报告游标是否相同，最后核对所有根目录行。此测试不渲染窗口。默认两轮计时共 350 秒，生成数据和等待追平另计。

加 `--restart` 可在首个测量阶段结束后让两个实例分别停止并重新打开刚保存的索引，再测其余阶段。用这个选项对比已有校准计划的情况时，应给第一阶段留出足够时间完成启动工作。

去重口径偏差使用 `Scripts/measure_clone_bias.sh [SIZE_MB] [WORK_DIR]`：在独立目录构造无共享、hard link、整文件 clone、partial clone 和混合家族五种数据集，用卷可用空间差作为物理占用真值，输出 raw / 去重后 / 可释放三个口径的误差 CSV 到 `benchmarks/results/clone-bias-*.csv`（不提交）。

驻留采样使用 `Scripts/measure_watch.sh ROOT SNAPSHOT [SECONDS] [--exclude PATH ...]`，结果写入不提交的 `benchmarks/results/watch-*.csv`，字段为秒数、RSS KiB 和 VSZ KiB。该脚本会构建 Release 并运行真实监听，采样 CSV 自动排除。

分阶段内存对照可运行 `python3 Scripts/measure_scan_memory.py /path/to/space-helper ROOT --watch`。脚本采样 RSS 和 `phys_footprint`，通过诊断记录定位扫描完成与映射快照安装，另取安装 60 秒后的读数。它使用独立快照并在运行结束后清理。省略 `--watch` 时只运行扫描，可加 `--workers` 比较并行度。阶段读数以 100 ms 外部采样为准，短进程可能在观察到完成记录前退出。

长期驻留使用 `Scripts/run_soak.sh ROOT [SECONDS]`，默认 3,600 秒。脚本只写入项目内的专用 fixture，持续执行创建、修改、改名、目录移动和删除，记录 RSS/VSZ，并从快照重启后执行 `verify`。`benchmarks/results` 整目录及自身日志排除，避免历史快照的 COW allocated 变化和日志追加干扰对账；结束后清理事件 fixture。

## 原生 UI 原型

```sh
.build/debug/space-helper-app
.build/debug/space-helper-app --self-test
.build/release/space-helper-app --benchmark-ui /path/to/root
Scripts/package_app.sh
open "build/Space Helper.app"
```

正常模式显示只读 SwiftUI 主窗口，默认 980×690，支持调整大小和全屏。主窗口展示当前位置；顶部提供目录 allocated/logical、卷可用空间、区间净变化和最近一分钟速率。空查询时，空间分布、趋势和目录表共用当前目录与 1 分钟、1/3/6/12/24 小时、3/7 天和会话时间范围；非空查询执行全局文件名搜索并返回最多 100 条结果。单击目录将其设为当前位置，路径栏可跳转到任一上级目录，也可按 ⌘↑ 返回上级。拖动面板标题可交换位置或将面板放到工作区边缘，分隔线可调整大小。搜索结果显示相对路径和占监控根的比例，点击“定位”打开所在目录。空间分布按容量比例绘条，变化面板分别列出增长和缩小项目，可通过“查看全部变化”查看完整的已保留明细。表格支持按名称、逻辑大小、分配大小或文件数排序。不会修改或删除被监控的文件。

`MonitoringCatalog` 持有多个 `MonitorLocation` 和各自的 `IndexViewModel`/`IndexController`。默认位置为 `/` 的“内置启动磁盘”，可以添加其他内置目录；每个位置以稳定 UUID 在 `Application Support/SpaceHelper/locations` 保存独立快照和历史。旧版单目录配置会迁移为自定义位置，不会因为升级而自动扫描整盘。当前位置、启用状态和活动位置保存在独立 `settings.json`；退出时保存所有活动控制器，重开后并行恢复。添加或启用重叠位置时可以确认停用原位置并切换，移除位置需要确认并清理对应本地数据。

所有位置都禁止跨越挂载点。`DirectoryScanner.isSameVolume` 使用路径 `stat.st_dev` 与监控根比较，扫描和深层事件对账都执行该检查；不能仅依赖批量元数据中的 device 字段。自定义位置也只允许启动卷上的现有目录，并拒绝 `/Volumes`。启动卷仍会受完全磁盘访问和系统保护限制，不承诺能读取所有受保护文件。

主窗口顶部选择当前查看的位置，并提供开始、停止监控。设置页管理监控位置的添加、启用和移除，也提供每位置子树跳过规则、登录启动、启动时显示主窗口、1–7 天完整校准间隔、低 IO 开关、历史保留、局部/完整手动校准和清空历史。修改跳过规则会重启该位置的控制器，使已有索引也按新规则收敛。

位置设置读取失败时保留原文件并暂停写入，未知的缩放值回退到 100%。权限验证未通过时暂停监控并保留用户的启动意愿，重新验证成功后仅恢复仍有启动意愿的已启用位置。移除位置时，待清理的 UUID 与位置列表同时保存。若清理中断，下次启动时只重试已经移除且不属于存档分组的 ID。

变化历史按实际安装到索引的分配量差额记账。增删、移动和对账批次合并后沿路径累计，相同祖先上的移动净额为零。首次建立索引作为基线。历史记录来源包括实时事件、停机补放、权限补读、校准和恢复，最近一分钟速率只取实时净额。秒级保留最近一分钟，完整分钟桶保留最近一小时。1、3、6、12、24 小时预设的磁盘和目录起点向下取整到分钟。3 至 24 小时窗口只拆分开头不完整的一小时，其余使用小时汇总。最近 24 个已结束小时的精简分钟摘要保存在基线的 `boundaries` 中，每分钟超过 128 条后按 64 条的明细预算压缩文件名，目录余额不受此限制。旧记录没有对应摘要时沿用整小时并标记明细受限，不能从小时净额推算分钟变化。单批超过 8192 个路径后，新增文件优先归到直属目录，分支整体移动或删除仍保留其路径。每个时间桶优先保留顶层及变化达到 100 MB 的分支与祖先，超限会显示明细已汇总。大目录整体删除或移动时保留各级目录余额。关窗和未浏览的目录使用同一记账路径。监控间断、权限范围及历史粒度通过无窗口 API 暴露。

趋势图按可见时长和绘图区宽度分组，每组按时间顺序保留首点、最低点、最高点和尾点。文件夹画累计净变化的阶梯线，同一秒内的变化合并。实时和历史浏览共用目录时间序列，缩放后按可见起点重新计算净变化。会话图覆盖本次会话仍在保留期内的部分。小时桶可附带最多 128 条目录路径、共 8192 个观测点的稀疏明细。明细随时间或容量压力分级压缩，超过 168 小时后仅保留原有汇总。旧存档和超限目录可回退到原有的小时、分钟和秒级汇总。统计表、来源和速率仍由原有计数器计算。

磁盘画实际占用量折线。正常每 10 秒采样，诊断模式每 2 秒采样。最近约一小时的原始点仅保留在内存中，重启后和更早的历史使用分钟首尾与极值。相邻样本相隔超过 90 秒时断开曲线，各段分别降采样。

每个位置的历史由 `*.activity.json` 主清单、可选的 `*.activity.json.recent` 尾部和同名 `*.activity.json.segments/` 分块目录组成。仅浏览目录不会触发历史保存。有已结束的小时桶时，同一小时内的后续周期保存原子替换 `activity.json.recent`，它包含当前小时、最近的分钟桶和完整的检查点元数据。两份文件必须匹配同一基线 ID、根路径、卷和监控范围，尾部不可用时回退到基线。跨小时后的首次保存、停止和正常退出合并保存完整历史。停止时额外保留秒级桶和会话总量，只在停止时间、游标、记录数和占用与检查点匹配时恢复这些读数。启动新的实时监控会话不会继承旧会话的速率。首次读取旧 `history.json` 时按原路径迁移已采样的差额，标记历史明细不完整，保留旧文件以便回退。

历史格式 v2 在每个时间桶内按父子关系分配整数 ID，用变长有符号整数保留精确字节数和各来源的差额，再用 LZFSE 压缩。显式零值、隐含祖先、目录归属、折叠标记和图表采样分别保存。分块以 SHA-256 命名，先写新块，再原子替换清单，最后回收不再引用的块。最近尾部读取失败会退回匹配的完整基线。主清单缺块时拒绝载入，不将缺失记录当作零值。校验通过后保留压缩数据，查询时展开所需时间桶。已展开的路径树按估算成本进行 LRU 淘汰，预算 48 MiB，最多 256 棵。活跃桶、读者持有的快照和索引另计。

索引快照和增量检查点都有唯一 ID。发布索引前，先持久化同 ID 的历史锚点，同时保留磁盘上已有基线和增量的锚点。只有匹配锚点时才抵扣已入账的补放数据。缺少证据的恢复时段会标出缺口。活动历史坏块、未知格式或暂时不可读时，保留原清单、尾部和分块，改写同名 `*.activity.json.recovery/` 下的后续历史。目录索引和历史回退时一起恢复。

迁移前应在停止写入后备份完整的位置数据。读取旧 JSON 不改动原文件，首次成功保存才切换至 v2。备份和迁移需要一起复制主清单、尾部和分块目录。旧程序不能直接读取 v2，回退时恢复匹配的整套备份。离线工具也可以用 `space-helper export-history <副本.activity.json> <新文件.json>` 导出合并后的单文件 v1 历史，目标必须不存在。导出时内存需求可能较高。导出文件包含本地路径，应按原始索引的隐私要求保管。

运行 `SPACE_HELPER_HISTORY_DAY=1 swift test -c release --filter ActivityStorageTests.testSyntheticDay` 可验证连续 1470 分钟的模拟数据。真实副本对照测试需要显式设置 `SPACE_HELPER_HISTORY_FIXTURES`，在该目录的 `input/` 放入旧版 `history.activity.json` 及可选尾部，在 `compact/` 放入同一份历史迁移后的同名清单和分块。测试不会访问日用目录。

菜单栏支持图标、动态容量环和一至两行读数，也可以只显示数字。设置预览和状态项共用排版，按指标预留数字和单位的宽度。右键或按住 Control 单击可打开菜单。`AppDelegate` 持有 `StatusItemController`，单击状态项会激活已有主窗口、恢复已最小化的主窗口，或通过 `Window("Space Helper", id: "main")` 重新打开主窗口。关闭主窗口后，后台监控继续运行。Dock 的重新打开操作也使用同一入口。“启动时显示主窗口”关闭时，应用在 SwiftUI 初始布局完成后关闭主窗口。每个位置拥有独立的搜索和后台监控状态。

启动、停止、查询、目录读取和排序在后台执行。界面用代次和查询序号防止旧结果覆盖。活动文件名查询保留按路径排序的前 200 个候选，展示前 100 个。后续修订复查候选、新增行和改名行，使用当前元数据与目录汇总。候选不足以确定前 100 项、目录移动可能改变截断边界或索引重建时，再完整搜索。保存普通快照时按完整路径转移候选、新增行和待处理的改名行。转移工作超出上限或路径无法映射时，下次查询会重新完整搜索。独立 CLI 查询仍可按类型、大小和数量限制查询。

当前监控页显示非空查询时，每 200 毫秒检查索引修订号，状态、历史和卷容量仍按约一秒更新。关窗、最小化、切换设置页或切换到另一位置后，模型继续维护后台索引和根目录变化。关闭状态下，索引仍按对账批次记录目录差额，菜单摘要打开时更新排名。重新打开监控页会立即刷新当前目录或查询。诊断中的 `name_search.strategy` 区分全量扫描、路径顺序遍历、同词刷新，以及从上一页或完整候选集收窄。诊断另记录查询耗时、队列等待和返回行数。`background_summary` 记录后台汇总，`ui_content` 记录窗口内容发布。卷容量使用 `NSFileSystemFreeSize` 与 `NSFileSystemSize`。

监控页通过 Swift Observation 跟踪各视图读取的字段。页脚、顶部指标和图表分别刷新。空间分布复用当前结果和门槛对应的汇总，目录行或门槛变化时重新计算。曲线和悬停标记分开绘制。悬停时保留指针的精确横坐标，采样点变化时才刷新标记和提示。监控生命周期和菜单栏读数仍合并通知位置管理器，浏览偏好单独持久化。关闭主窗口后，索引与历史继续更新，菜单栏图像只在显示内容或配置改变时更新。

全量扫描在 Apple Silicon 的内置卷按性能核心数使用 4 至 6 个读取线程，其他扫描位置默认使用 4 个。带显式目录延迟的测试使用单线程。每个读取线程通过同步回调交付有界 C 批次。写入端为子目录分配索引行号，后续批次按父目录行号提交。首次构建的预览索引与持久化分开，能够优先读取正在浏览的分支。目录读取失败会记录覆盖问题，保存发生在索引成功完成之后。对单个普通文件进行 APFS 复核时检查当前设备号和 inode，使用实时的私有字节及硬链接数估算删除该路径的效果。目录统计使用索引中的分配量、共享引用数和扩展标志。

校准分为当前目录的局部校准和整个位置的完整校准。局部扫描在后台建立临时子树，串行队列安装；若扫描期间 revision 变化，则安装后再次对当前目录对账。完整校准默认每 3 天执行，低 IO 模式按目录间隔限速；只有成功完成才推进全局水位线。`calibration.json` 保存全局水位线、下一次完整时间、偏差和最多 256 条稀疏局部记录，有子树不可读时，事件队列追平后仍可调度校准。部分完成单独记时，按基准间隔重试，失败时等待一小时。局部校准按目标目录身份比较前后占用，每轮从最多 4,096 条索引记录和已知风险路径中选取可读候选。完整校准根据根 allocated 偏差在 1–7 天内自适应延长或缩短。事件本身不会触发校准，局部与完整时间不混用。完整设计、审查约束和验证见 [CALIBRATION_PLAN.md](CALIBRATION_PLAN.md)。

底部状态栏显示最近一次查询端到端耗时；`MonitoringStatus` 同时保留查询排队、查询执行、保存、发布和校准分段指标。自检使用独立临时目录和当前格式快照，覆盖搜索、目录导航、过期查询、实时增量、稀疏历史删除标记、校准、停止、历史跨重启恢复及损坏快照/历史回退，失败时以断言退出。`--benchmark-ui` 使用真实 ViewModel 和索引测量大目录数据通路，但不渲染窗口。

`Scripts/package_app.sh` 生成 `build/Space Helper.app`，复制 Release 二进制和 `Resources/SpaceHelperApp-Info.plist`，签名并用 `codesign --verify` 验证，最后打印实际生效的指定要求。输出目录被 `.gitignore` 排除；这不是 Developer ID 签名或公证发布包。

打包前读取 Mach-O 的 `LC_BUILD_VERSION`，分别核对当前工具链的 macOS SDK 和 `Info.plist` 中的最低运行版本。`--check-settings-layout` 用 AppKit 在正常的 macOS 图形会话中检查中英文的「界面语言」「外观」和「文件事件合并间隔」选择框，确认它们在宽布局空间里仍保持紧凑。任一检查失败会在替换构建产物前中止。升级 Xcode 或 macOS 后，发布验收还应从签名包打开设置，确认原生控件外观。

签名有两种模式：

- 指定 `SIGN_IDENTITY` 或找到有效的 `SpaceHelper Local Signing` 身份时，脚本使用证书签名。升级验收时，应比较两个包的指定要求，再从同一安装位置分别启动，核对完全磁盘访问是否保留。
- 否则回退 ad-hoc。指定要求是 `cdhash`，每次重建都会变，macOS 会把新包当成新应用，必须重新授权完全磁盘访问。脚本会打印该警告。

`Scripts/create_signing_cert.sh` 默认把本地自签名证书和私钥导入登录钥匙串，信任范围限定为当前用户的代码签名策略。脚本复用有效身份。找到同名证书但没有有效身份时会报错，便于检查私钥、有效期和信任。此身份用于本机开发，证书丢失或重新生成会改变签名身份。对外分发另需 Developer ID 和公证。`SWIFT_FLAGS` 可追加构建参数，`SIGN_KEYCHAIN` 用于指定非默认钥匙串。

真实 `.app` 已用 computer use 后台完成搜索、百万级目录导航和滚动、时间范围、校准、批量变化、权限拒绝/恢复、无效路径、关闭重开、登录启动、退出恢复及菜单栏摘要验证。设计稿为 `docs/design/mockup.html`。

## 代码结构

### 目录与时间线查询

- 窗口和后台 Indexer 通过 `DirectoryRows.read` 读取目录增量、完整列表或搜索结果。调用方负责校验当前会话、补充统计和请求生命周期。无效的目录令牌会触发完整读取，取消读取不会发布半页数据。
- `DirectoryQueries` 负责本地及后台的趋势、历史目录、快速变化和树形变化查询。`TimelineQuery` 在首次挂起前固定监控位置、卷和筛选条件，组合多个面板需要的结果。监控重启和清空历史都会替换快照缓存。新版仪表盘通过 `supportsHistoricalRapid` 检查后台是否支持按快照查询快速变化。
- 点选查询估算对应时间桶开始时的占用，变化量取该桶。框选统计完整保留的左闭右开区间，占用回推到区间终点。图表标记使用实际可统计的边界。悬停和点击共用相邻观测查找，超过 6 个界面点或跨越中断时不吸附。绘制时合并的变化量与提示中的原观测变化量分别保留。
- 历史列表和树形变化使用同一个 `analysisID`。直属目录占用与时间线一起读取，深层目录只补读选中记录涉及的目录，分批校验索引修订号。无法确认的值显示为未知。历史可保留已删除目录的变化，实时定位依赖仍存于索引中的目录。
- `RapidBranch` 共用智能合并、定位深度和剩余变化的计算。先扣除单列子树，再筛选方向。快速变化和树形变化按绝对值排序，普通目录的变化列按带符号数值排序。

用 `swift test -c release --filter DirectoryQueryTests` 核对查询规则，使用 `.build/release/space-helper-app --self-test` 的 `DIRECTORY_QUERIES` 检查本地查询、传输编码、快照隔离和结果排序。

### 图表交互与联动

文件和磁盘趋势共用 `TrendInspection`、`TrendChartFrame`、`TrendPlotArea` 和 `TrendPlotInteraction`。两图独立绘制阶梯线与连续曲线。时间窗口、框选模式和选择由仪表盘持有，点选或框选会固定时间窗口。拖动平移和缩放只改变窗口。切换图表和历史目录保留选择，回到实时、切换监控位置或统计周期时清除选择。框选模式下横向拖动至少 5 点才提交，左右两个方向都可用。

`TimelineRequest` 保存发起选择的图表类型。文件图以可统计的完整时间桶联动磁盘报告，磁盘图保留原始采样时刻，文件统计按自身保留精度查询。磁盘图始终从完整窗口取曲线，摘要、卷列表和容量分布使用选中结果。最近约一小时保留完整采样，长期记录沿用原有分钟格式。仅有磁盘总量的历史峰谷不补造分卷明细。新结果就绪前保留上一份已提交的展示并显示加载状态，取消或过期的请求不能覆盖更新的选择。

```sh
.build/release/space-helper-app --check-chart-interaction
.build/release/space-helper-app --self-test
.build/release/space-helper-app --check-settings-layout
```

第一项在透明的 AppKit 测试窗口内派发鼠标事件，不移动系统指针。第二项中的 `TREND_LINKAGE` 检查时间边界、指标、目录分布、树形查询、下钻和过期结果。`VOLUME_HISTORY` 检查近期读数、重启恢复的峰值和缺口。第三项覆盖标注、纵轴及界面缩放。真实触控板捏合和自然滚动仍需单独验收。

### 监控会话和写入交接

`SpaceHelperEngine.MonitoringSession` 持有一个可写位置的控制器、活动记录和同一代历史写入器。应用内监控由 `IndexViewModel` 驱动，独立后台由 `DailyHost` 为每个位置持有一个 `DailyMonitor`，直接使用会话，不创建窗口模型。连接后台的客户端只发请求。前后台共用 `DirectoryQueries`、校准决策和执行代码。独立服务 `MonitoringEngine` 复用会话，继续使用自身的文件锁、存储位置和维护周期。共享事件流订阅仍然从当前时刻开始，需要首次扫描。

1. `MonitoringFiles` 统一快照、增量、活动历史、旧历史和校准文件的命名。只用于扫描的排除项不参与历史范围比对。打开已有数据时核对文件系统卷、事件日志、检查点身份及历史锚点。旧样本按原规则迁移，损坏的清单保留原件并另写恢复记录。
2. 打开与注册监听分开。取消打开不会启动监听，启动中止时通过控制器终止标记阻止迟到的注册。每个位置只允许启动一次，重新监控会创建新会话。每个宿主最多并行启动两个位置。
3. 调整保留天数时继续使用原写入器，清空历史使之前排队的保存失效。关闭时拒绝新保存，等待已开始的历史写入，停止事件流并完成索引检查点，最后保存历史和校准记录。重复关闭不会重复保存。后台替换位置前等待旧启动任务退出。
4. 后台用已有的服务定时器检查活动修订号，按需保存历史，不计算隐藏窗口的列表或趋势。每个监控位置分别维护校准进度、历史缓存和目录页令牌。历史清空使旧令牌失效，旧版历史和当前历史在同一写队列中清理。
5. 暂停时保存停止时间及短时历史，`readStopped` 只读加载，不注册事件流。客户端退出时由前台连接策略决定后台是否继续工作。

```sh
swift test -c release --filter 'MonitoringSessionTests|testRepeatedUncertaintyDuringRecovery'
.build/release/space-helper-app --self-test
.build/release/space-helper-app --check-chart-interaction
python3 -B Scripts/DailyQA/run.py
SPACE_HELPER_INDEXER_ONLY=1 swift build -c release --product space-helper-indexer
```

`Scripts/DailyQA/run.py` 使用临时签名包及独立登录项验证后台接手、客户端重连、目录查询、取消、受限目录样本、清空与退出。成功时自动注销并清理。

`--check-chart-interaction` 在隔离的原生窗口中向磁盘和目录图表发送鼠标事件，核对请求范围、可用历史范围、容量、目录占用、分析树及快速变化表。

`--self-test` 中的 `MONITOR_HANDOFF` 验证启动取消、后台模式退出、前台接手和暂停期间退出。可用 `SPACE_HELPER_SESSION_COPY` 指向隔离的旧版 `.shidx` 副本，旁边放置同名增量及配套历史清单、尾部和分块目录，运行 `MonitoringSessionTests.testExistingCheckpointIsReadableWithoutSubscribing`。该用例不启动监听。未设置变量时使用旧控制器接口生成临时检查点。

### FSEvents 丢事件恢复

- `event_overflow` 记录应用队列达到容量时的压缩或分批处理。只有系统报告丢事件、事件 ID 回绕或监控根变化等覆盖不确定信号才走这条恢复路径。正常高吞吐不会单独触发全扫。
- 低负载下首次丢失立即恢复。一秒计数窗口达到 1024 条时，丢失后先保留监听，等待高峰过去 8 秒。扫描中再次丢失会取消扫描和比较，丢弃尚未安装的结果。共用一个重试计时器，按 1 到 60 秒指数退避，单轮最多等 180 秒再尝试。重新注册失败或丢失后的扫描报错也会退避重试。
- 等待期间只统计后续通知。下一次尝试先获取游标、注册新监听，再扫描并重放新流的缓冲。旧流迟到的通知按代次丢弃。等待超时只允许重试，不能据此确认追平。恢复前停止或主动保存会把快照游标置零，下次启动沿用原有的完整恢复流程。
- `recovery_stream_loss` 标记扫描期间再次丢失，`recovery_deferred` 记录等待时长和系统标志，`recovery_start` 标记真正开始扫描。只有安装的结果计入恢复次数及目录净变化。历史保留缺口，无法还原期间每笔操作的时间。

受限目录服务注册监听一秒后，仅对已经完成测量、有可用索引、至多 128 项且没有待处理通知的小目录标记一次复核。实际读取在下一次请求时发生。停止或换流后旧计时器失效。此检查不会触发启动卷索引重建。

以下测试在临时目录运行。根目录替换测试使用系统 WatchRoot 通知，检验换流后新写入、目录净变化及独立扫描结果。其他测试分别使用真实文件操作加注入的丢失标志，以及可控的批量通知替身。

```sh
swift test -c release --filter 'testStorm|testRealWatcherRootReplacement|testRealWatcherAfterLoss|testRecoveryPressure|testRepeatedUncertainty'
```

### 项目文件

```text
Package.swift
Sources/
  CSpaceHelper/
    include/CSpaceHelper.h      # C 元数据结构
    CSpaceHelper.c              # 批量元数据、连续记录与 UTF-8 名称区
  SpaceHelperCore/
    Models.swift                # 元数据、身份、目录汇总、路径规则
    DirectoryScanner.swift      # 批量目录读取、递归扫描、排除路径
    BinaryFormat.swift          # 二进制列定义、mmap 和严格格式校验
    IndexStore.swift            # SoA 基线/overlay、身份映射、汇总、搜索
    IdentityIndex.swift         # 仅存 record ID 的开放寻址身份哈希表
    FSEventsWatcher.swift       # FSEvents 生命周期和历史游标
    EventJournal.swift          # 持续路径归并、逐级提升和有界事件游标
    IndexController.swift       # 事件合并、当前状态对账、恢复扫描
    Diagnostics.swift           # 可选的无路径 JSONL 诊断事件
    SnapshotStore.swift         # 二进制压实、原子保存、mapped 加载
    ChangeHistoryStore.swift    # 历史的原子保存、串行写入和加载
  SpaceHelperEngine/
    MonitoringSession.swift     # 可写会话、停止状态读取、写入交接
    MonitoringEngine.swift      # 独立监控服务的锁、维护和校准
    CalibrationJournal.swift    # 全局水位线、稀疏局部状态和自适应计划
  space-helper/
    main.swift                  # 验证 CLI
  SpaceHelperApp/
    AppEntry.swift              # 窗口、自检和 UI 基准入口
    SpaceHelperApp.swift        # SwiftUI Scene 与状态栏生命周期
    ContentView.swift           # 紧凑主窗口与窗口尺寸限制
    DashboardComponents.swift   # 指标、树图、趋势和目录变化表
    ChangeTracker.swift         # 有界采样、稀疏子项变化与时间范围计算
    MonitoringCatalog.swift     # 多位置配置、并行模型、独立数据和设置持久化
    SettingsView.swift          # 位置、跳过规则、通用和性能设置
    StatusItemController.swift  # NSStatusItem 与 NSPopover 控制
    Formatters.swift            # 大小、比例与耗时格式
    IndexViewModel.swift        # 异步查询、生命周期和验证
Tests/SpaceHelperCoreTests/
Resources/
  SpaceHelperApp-Info.plist   # 应用 bundle 元数据
Scripts/
  generate_benchmark_fixture.py
  run_benchmarks.sh
  measure_watch.sh
  measure_event_cpu.py
  run_soak.sh
  run_startup_volume_test.sh  # 启动卷诊断、资源采样和快照重启
  package_app.sh
docs/
  design/mockup.html           # 紧凑窗口与菜单栏摘要设计稿
  REFERENCE_AUDIT.md
  VALIDATION.md
  DEVELOPMENT.md
  CALIBRATION_PLAN.md          # 局部/完整校准、低 IO 与水位线方案
  BINARY_FORMAT.md
```

## 核心不变量

### 空间汇总

- `logicalSize` 和 `allocatedSize` 当前是 **raw per-path** 统计。hard link 的每个路径分别计数；clone 不做共享块去重，不能把目录汇总解释为 APFS 物理唯一块总量。
- regular file 才计入文件大小和 `fileCount`；符号链接不按目标文件统计。
- 目录的 `directoryCount` 包含目录自身。
- 目录大小变化沿父链传播，正常文件变更为 `O(depth)`。
- overlay 仅给目录分配汇总存储；文件通过 `totalIndices == -1` 读取零值，不为每条文件保存 4 个无用汇总字段。
- COW 引用释放可在没有路径事件时改变 allocated。事件更新保证路径状态对账，allocated 的物理值只保证最近校准时刻准确；UI 必须保留校准时间。
- `uniqueAllocatedSize` 是**去重后**口径：单文件贡献 `allocated / (linkCount × cloneReferenceCount)`。
  hard link 的多个路径与 clone 家族共享的块只计一次，因此子树求和等于物理占用，可以放心横向相加。
- `freeableSize` 是**保守下限**：只统计 `linkCount == 1`、`cloneReferenceCount <= 1` 且 `extendedFlags == 0` 的文件，其余为 0。
  `extendedFlags` 这一条不能省：APFS 在 partial COW 之后会把 refcount 降为 1 并分配新的 clone ID，
  只有 `ATTR_CMNEXT_EXT_FLAGS` 还保留"仍有共享 extent"的痕迹（实测 0 = 独占，1 = 部分共享，65 = 整文件共享）。
  该门槛是启发式，失败方向必须是低估。实测见 [VALIDATION.md](VALIDATION.md) 第 23 节。
- `uniqueAllocatedSize` 对无共享、hard link、整文件 clone 精确；对 partial clone 会**高估**占用
  （实测 +33%～+60%），因为 extent 级共享比例无法从公开属性取得。高估占用是安全方向，不会虚报可释放空间。
- 这两个量都必须是可加的，才能沿用 `propagate` 的增量路径。禁止在查询时对子树做全量去重扫描。
- 去重口径与 raw allocated 一样，只保证最近一次事件或完整校准时刻准确。hard link 的 `linkCount`
  变化只带来变化路径自身的事件，其他链接的均摊分母要等各自事件或完整校准才更新。
- 读取 v1/v2 时先根据已存元数据重算目录汇总，零字节也可以是有效的去重估算。
- 不把 raw allocated 当作可安全释放空间，也不把 Freeable 与 raw allocated 混用同一个标签。
- 卷可用空间独立于目录汇总，使用文件系统 free/size 属性；不能用当前目录汇总替代 `df`。UI 同时显示卷已用/可用与按路径 Allocated，不能混称。
- 设置页提供完全磁盘访问入口和授权说明。macOS 强制保护、云占位文件和其他挂载卷仍可能跳过；`totalIssueCount` 和 `hasIncompleteSubtrees` 必须显示为未覆盖，不得宣称完整全盘。
- 启动或恢复前必须验证完全磁盘访问；验证失败停止所有位置，不开始扫描。完全磁盘访问没有公开 TCC 状态 API，不使用私有接口，不主动请求其他权限类型。
- 探针以只读方式打开受保护的常规文件并立即关闭。候选包括系统 TCC 数据库、Safari 历史、Messages 数据库。EPERM/EACCES 表示实际读取被拒绝；ENOENT 跳过；其他 I/O 错误或文件类型不符会使结果无法确认。至少一个常规文件可打开、其他候选均成功或缺失时才通过。系统开关和扫描覆盖分别核验。[权限验证边界](VALIDATION.md#权限和启动卷性能验收2026-12-01)
- 探测结果有三态：`granted` / `denied` / `inconclusive`。只有 `granted` 才允许启动；`denied` 和 `inconclusive` 都停止监控并给出不同的提示文案。
- 探测必须通过 `MonitoringCatalog.init(diskAccessProbe: () -> DiskAccessStatus)` 注入。自检不得读取宿主真实 TCC 状态，否则同一份代码在有/无权限的机器上结论不同；自检要覆盖 `denied`、`inconclusive` 都不启动，只有 `granted` 才启动。
- 开始按钮不得因为未确认授权而变成不可操作；授权失败要在点击时以错误信息反馈，保证任何窗口状态都能自行恢复。
- 主窗口通过右上角的“设置”和设置页首行的“返回”切换页面。位置名称只切换“当前查看”，启用开关只决定是否允许监控；开始/停止必须经过 `MonitoringCatalog` 的位置与授权检查。
- 队列追平状态由 `eventQueueCaughtUp` 决定；即使存在未覆盖路径，也不能一直显示“正在补齐变化”。

### 事件与游标

- FSEvents 只提示路径；处理时重新读取当前元数据或目录内容。
- `MustScanSubDirs` 做子树对账；RootChanged、UserDropped、KernelDropped、EventIdsWrapped 做恢复扫描。
- 每条 FSEvents 流有单调递增的 generation；替换或停止流后，迟到回调直接丢弃，不能进入新工作集或推进游标。
- 同一时刻最多一个自动恢复事务。恢复先启动从当前时刻开始的新流，再在后台扫描；本代事件进入独立有界邮箱，安装新结果后重放并对账，旧流历史不会再次触发同一恢复。
- 恢复中的新 uncertainty 只合并为一个后续事务；扫描失败不自动重试，避免持续全校准。
- `EventJournal` 在事件到达时按规范化路径持续归并，同路径保留合并 flags 和最新 eventID；改名的新旧路径仍分别保留。
- 唯一路径超过上限时逐层提升到直接父目录并转为局部 `MustScanSubDirs`，不得直接跳到卷根或伪装成 `UserDropped`；只有系统报告的未知丢失才全校准。
- 实时队列、恢复缓冲和每个后台深扫共用 `EventJournal`。深扫安装后只重放该子树内的事件，不能用全局 revision 变化作为重扫整棵子树的理由。
- 已有深扫时禁止仅因新增工作量估算而启动全校准；新工作进入局部 journal，避免丢弃尚未完成的局部扫描。
- 已存在目录的普通结构事件只做浅层对账；新目录和显式 `MustScanSubDirs` 才深扫。浅层发现新子目录时单独安排深扫，队列按祖先范围去重。
- 新目录深扫使用 0.2 秒初始合并窗口，显式深扫不延迟。活动目录被移动/删除、父任务覆盖、恢复或停止时通过 `ScanCancellation` 在目录边界协作取消；取消不记为错误，旧结果不得安装。
- 深扫前目标已删除的 `ENOENT/ENOTDIR` 是正常瞬态，移除索引记录并继续；权限和其他 IO 错误仍标记不完整。
- 手动校准同样先缓冲事件，安装后同步重放，避免新基线覆盖校准期间已应用到旧索引的变化。
- 只有本批事件及其后续深扫处理成功才推进 `lastEventID`；失败会标记 `isCaughtUp = false`，不能提前发布尚未处理的游标。
- `MonitoringStatus` 和事件 JSONL 记录 pending/recovery/deferred/deep 数量、最老未处理事件年龄和已处理游标；`deep_start` 与状态指标还记录当前深扫已知规模、队列长度和持续耗时。
- 诊断关闭时，热路径不得构造 JSON 字符串或额外队列指标；只有启用 recorder 才生成事件详情。
- 保存的卷/FSEvents UUID 不匹配时，旧索引只能作为过期数据处理，必须恢复扫描。

### 身份与移动

- `(deviceID, fileID)` 用于识别移动和同路径替换。
- 身份哈希表只保存 record ID，比较和 rehash 时通过 `identity(at:)` 回读索引列；不得在探测期间无同步地改变身份列。
- hard link 的多个路径共享身份，因此不能简单按身份把所有路径视为移动；当前只对目录或 `linkCount == 1` 的对象走移动快捷路径。
- 删除目录时使用保存的子树汇总，而不是重新读取已不存在的文件。
- 记录 ID 只在当前快照内稳定；保存压实会重排 ID，跨快照身份使用路径或卷 + fileID。

### 排除路径

- 应用快照和缓存必须排除，避免自写事件反馈。
- 启动时会从旧索引删除已排除记录；扫描和事件处理使用同一排除规则。

### 基线、overlay 与快照

- V6 将 UTF-8 basename 区和元数据按列分块压缩。完整路径通过 parent 链还原。快照保留排除规则、失败范围和设备级事件检查点，加载旧格式时重建索引。启动时保持实时监听，设备日志推进后再核对交界处的事件，随后提交新游标。
- 基线只读 mmap；新增进入 appended overlay，删除使用 tombstone。
- 加载验证只读映射的 SHA-256、块尺寸和记录引用。父记录、名称偏移和身份列按组缩窄驻留，其他列按需解码并限制缓存大小。
- `firstChildByParent` 使用按 record ID 直接索引的 `Int32` 数组；纯 mmap 基线重建走无 override/tombstone 字典检查的专用路径。
- 基线元数据修改进入 `overrides`，目录汇总修改进入 `totalsOverrides`。
- 完整定时保存通过 `copyForSnapshot` 冻结写时复制视图，在索引队列外完成写入、校验、映射及子项链和身份索引的构建。后台取出已提交的并发变更并按原顺序回放到尚未发布的新基线，即使只有一条也交给后台处理。切换时在索引队列内验证保存代次和日志，只补齐随后提交的变更。切换保留实时覆盖状态、校准时间及已确认的事件游标。
- 超过 16,384 个变更工作单位、基线已被替换或回放失败时保留实时索引。磁盘文件仍是冻结时刻的一致快照。放弃安装后的后台压缩重试至少间隔 30 秒，退出时仍保存当前状态。
- 普通周期保存等待事件队列、延迟任务和深扫稳定；恢复/深扫期间只保留保存意图。overlay 超限仍可强制后台保存，显式和停止保存不等待空闲。
- 默认保存间隔为 300 秒，overlay 压力上限为 100,000 次新增/删除/覆盖/汇总变更；使用 `overlayMutationCount`，不能只统计 appended。
- 从已有快照配置持久化时，以文件修改时间恢复 `lastSaveTime`，不得让 `distantPast` 导致第一条变化立即全量重写。
- 已有保存定时器时不得重复推迟 `nextSaveDate`；提前触发的定时器退出后必须由稳定状态转换重新安排。
- 停止或显式保存通过 `saveGroup` 等待在途写入，并用保存代次使旧发布失效。目标 URL 变化时不得采用旧目标的基线。
- 保存仅写存活记录并重映射 parent ID。当前读写 V6。`MonitoringStatus` 提供读取、写入、校验、发布耗时和最近全量校准时间。
- 对解码后至少 1 MiB 的当前格式基线，常规保存及退出优先原子替换同目录的 `.shidx.delta`。其中包括自基线以来的累计变更、覆盖范围、校准日期和已核对游标。超限时写完整基线。备份最新状态需在应用退出后一起复制基线和增量。详细格式与故障恢复见 [二进制索引格式](BINARY_FORMAT.md)。
- `recordCount` 使用随 append/delete/rebuild 同步维护的 O(1) 存活计数，禁止在每批事件或 UI 读取时全量扫描。
- 每个索引的目录名称缓存分两组。小目录共享 1,536 个名额，至多 8 项的目录占 1 个名额，9 至 32 项占 2 个，小目录合计至多 24,576 行。更大的目录最多缓存 256 个。每组用 `LookupRecency` 维护访问顺序，淘汰时直接取最久未使用的目录。目录跨过阈值时调整，重建基线时清空。不得用无界全路径字典替代。
- 直接事件按基线行号缓存最近两批已核对的原始属性，每批最多 1,024 行。缓存不保留路径，覆盖记录优先，切换基线时清空。整页目录核对绕过此缓存。没有深扫、且涉及 32 至 1,024 个父目录时，先按行号预读尚未缓存的父目录属性，实际读取文件系统与应用变更的顺序不变。
- 当前目录页只跟踪可能影响本页的变更。移动同时检查来源和目标，上级目录被替换、增量超过 128 个工作单位或影响超过 32 行时退回整页读取。
- 目录核对每批最多 4,096 行。只有当前批实际涉及的大小列数据块超过单列缓存容量时，才按存储顺序预读本批剩余行。应用变更前仍按实时名称检查行号和覆盖状态。批量删除只复用同级链的前驱提示，事件、历史与保存日志顺序保持一致。
- `records`、`orderedRecords`、`totals`、`children` 是兼容和测试用的物化视图。生产热路径使用 `record(at:)`、`totals(at:)`、`childPaths(at:)` 和 `search`，避免全量分配；搜索和计数直接跳过 tombstone，不创建完整 `liveRecordIDs`。

## 验证策略

每次改动至少运行：

```sh
swift test
```

涉及 C buffer、指针、mmap 或索引布局时：

```sh
swift test --sanitize=address
```

涉及扫描、搜索或存储性能时：

```sh
swift build -c release
Scripts/run_benchmarks.sh
```

合成 fixture 与原始 benchmark 输出位于 `benchmarks/fixtures/`、`benchmarks/results/`，均不提交；将重要结果整理进 `docs/VALIDATION.md`。

测试需要保持以下原则：

- 单元测试的文件操作必须在独立临时目录执行。真实目录 soak 只写项目内专用 fixture，其余内容只读，并排除自身日志。
- 增量结果必须与同一 fixture 的全新扫描比较。
- 不只测试成功事件；必须测试乱序、重复、RootChanged、drop 和历史失效。
- 二进制测试必须覆盖截断、checksum、overlay 修改、压实和旧映射生命周期。
- 环境不支持某项 APFS 能力时明确 skip 并记录原因，不能放宽成虚假通过。

## 下一阶段实施顺序

1. **启动卷事件对账与常驻内存**
   - 流代次、单事务恢复、持续路径 journal、逐级父目录提升、每深扫日志、保存节流、浅层目录对账和瞬态删除处理已完成。
   - 最新启动卷约 210 秒追平，60 秒稳定期和保存/重启完成；deep_start/完成从 228/60 降至 76/27。协作式取消和合并窗口已实现。
   - O(1) 存活计数、父目录缓存和保存水位修复已完成；重启不再因 distantPast 立即全量重写。无到期保存的 60 秒采样 CPU 增量中位数约 1%，采样无 SnapshotStore.write。
   - 流式 checksum 后，同配置 60 秒采样 CPU 增量中位数约 2%，RSS 中位数约 273 MiB；保存水位和 mmap 页面驻留问题已显著改善。
   - 下一步继续验证不同事件负载下的内存与 CPU，并处理完全磁盘访问权限和产品化状态，不优先调整首次恢复。
   - 保留首次扫描、后台深扫、保存和重启稳态的分阶段资源数据；保留权限不完整与事件历史追平状态。
   - 保留 C batch 回调内借用规则，禁止在回调后访问已释放记录。
2. **覆盖与恢复**
   - 受控真实 APFS 一小时 soak 已通过；继续验证冷缓存、云文件、网络卷和历史失效。
   - 补充非 ASCII 搜索、过滤和大目录窗口交互验证。
3. **APFS 共享块与校准**
   - COW 引用释放可在无路径事件时降低 allocated；局部校准、低 IO、默认 3 天完整校准和全局水位线已实现，继续验证真实偏差与调度成本。
   - hard link 与 clone 去重已按引用均摊实现（v3 汇总列），Freeable 以保守下限实现；剩余工作是验证 partial clone 的精确共享块。
   - 继续用真实 APFS clone/hard-link 数据集核对去重偏差，并确认均摊分母在只收到单侧事件时的收敛速度。
4. **应用产品化**
   - 本地 `.app` 和 ad-hoc 签名已完成；发布前再处理权限引导、Developer ID、签名和公证。

## Git

仓库已通过 `git init` 初始化，并已创建可验证基线 commit。构建产物、fixture 和原始 benchmark 输出由 `.gitignore` 排除；源码、测试和文档应纳入版本控制，后续变更按阶段提交。
