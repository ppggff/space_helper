# macOS 实时磁盘空间分布与搜索工具：前期调研

> 调研日期：2026-11-12  
> 目标：持续监控磁盘空间分布和变化，常驻开销尽量低，提供近实时统计与文件名/元数据搜索。  
> 本文只做调研与方案设计，不包含开发实现。项目性能数字均来自各自 README 或作者文章，未在本机复测。
>
> 后续进展：[参考项目代码审计](docs/REFERENCE_AUDIT.md) · [验证结果](docs/VALIDATION.md) · [开发文档](docs/DEVELOPMENT.md)

## 1. 结论摘要

1. **你记得的很可能是 [`noahdunnagan/fsearch`](https://github.com/noahdunnagan/fsearch)**：新的 macOS Rust 全盘搜索项目，使用 `getattrlistbulk + FSEvents + mmap + 位图预过滤 + 模糊匹配`，与本需求的技术路线高度相关。另一个容易混淆的项目是 Linux/GTK 的 `cboxdoerfer/fsearch`。如果你记得的是带原生 macOS 界面的工具，候选还包括 **Cling** 和 **Oil Find**。
2. **推荐路线不是周期性地反复扫描，而是：首次批量扫描建立索引，之后用 FSEvents 增量维护，搜索和空间汇总都查询同一个索引。**无变化时基本不做工作，有变化时只读取变更路径的元数据。
3. **不能直接照搬 Windows Everything。**Everything 依赖 NTFS 的 MFT 缓存和 USN Journal；macOS 没有公开、稳定的 APFS 等价接口。`FSEvents` 是变更通知和对账机制，不是包含完整新旧元数据的操作日志。
4. **最值得参考的项目组合：**
   - `EverythingMac`：整体功能最接近，已有实时索引和目录递归大小。
   - `Oil Find`：Swift + C、SoA 索引、批量扫描、增量更新和快速搜索，工程架构很适合参考。
   - `fsearch`：高性能索引、历史补放、压缩与搜索优化。
   - `Radix`：APFS 空间统计、增量扫描、扫描快照对比和可视化。
   - `duh`：APFS clone/hardlink 的“实际可释放空间”算法参考。
5. **首版建议只做文件名和元数据搜索，不做文件内容索引。**`fsearch` 的全文 trigram 索引很优秀，但会扩大磁盘、内存和后台更新成本，不符合“性能占用极低”的首要目标。
6. **必须先定义“大小”。**逻辑大小、实际分配大小、删除后可释放大小、卷剩余空间是四个不同指标。APFS clone、hard link、稀疏文件、快照、云占位文件和 APFS 容器共享空间都会导致它们不一致。

**总体判断：技术可行，且已有多个开源实现证明“常驻增量索引 + 快速搜索”可行。真正的难点不是搜索速度，而是长期运行下的正确对账、APFS 空间语义、极端文件变更场景和可验证的资源预算。**

---

## 2. 你记得的高性能搜索工具

### 2.1 主要候选对比

| 项目 | 技术与许可 | 核心原理 | 项目自测/声明 | 对本项目的价值 |
|---|---|---|---|---|
| [fsearch](https://github.com/noahdunnagan/fsearch) 0.2.2 | Rust，MIT | 首次 `getattrlistbulk`；FSEvents 实时更新与重启补放；文件名按目录存入 mmap；字符位图排除候选；内容搜索另用 trigram | 名称查询约 0.1 ms；改名/删除约 15–18 ms 可见；不同数据集 daemon 内存约 21–35 MB | **底层路线高度适合**；可借鉴索引和搜索。内容索引、Rust 集成及目录空间汇总需要另行取舍 |
| [Cling](https://github.com/FuzzyIdeas/Cling) | Swift，GPL-3.0；公开仓库注明暂停提交、后续私有 | `fts_read`；每范围二进制索引；mmap；位图预过滤；并行 fzf 评分；FSEvents 和退出期间 catch-up journal | 160 万文件约 60–100 MB；900 万文件查询通常低于 100 ms；索引约 160 B/文件 | 很完整的常驻产品设计参考；**GPL 和后续闭源状态意味着不能直接任意搬代码** |
| [Oil Find](https://github.com/oil-oil/oil-find) 1.8.2 | Swift + C，公开核心 MIT，Pro 闭源 | SoA 连续数组；C/NEON 批量子串匹配；连续输入缩小候选；FSEvents；SoA 哈希表；二进制持久化 | 85 万条目扫描 3.0 s、内存 45 MB、常见查询 0.3–3.9 ms；750 万条目扫描 27.2 s、内存 343 MB | **原生技术栈最值得优先审计**；已有大小和日期筛选，但目录大小记 0，没有本项目需要的空间树 |
| [EverythingMac](https://github.com/alesloa/everything-mac) 0.6.3 | 纯 Swift，MIT | mmap 只读基线 + 增量 overlay + 墓碑删除；不可变搜索快照；后台压实；重名归组和位图；FSEvents | README 称支持数百万文件，未给出统一可复现 benchmark | **功能上最接近**：已有 Indexed Size、目录递归大小、FSEvents、搜索和索引进退；项目较新，需审计正确性和常驻开销 |
| [Everything / voidtools](https://www.voidtools.com/support/everything/db/) | Windows | NTFS MFT 的缓存；按卷保存 USN Journal ID 和 Next USN | Windows 上即时搜索的标杆 | 只能借鉴产品交互和索引思想，**MFT/USN 的实现不能移植到 APFS** |

补充说明：

- `fsearch` 的名称索引与内容索引应当分开评估。其内容索引只覆盖部分文本文件，并排除部分大 JSON、压缩/构建产物等；高变动目录还会等待安静后再更新。这种取舍合理，但说明“所有内容都严格实时”并不是它的目标。
- `mmap` 不等于零内存。它让系统按需载入并可回收页面，减少常驻私有内存和启动读取，但查询过的页面仍可能计入进程 RSS；评估时应分别记录私有内存、物理足迹、映射索引大小和磁盘大小。
- 上表查询延迟不能横向直接排名：机器、文件集、查询类型、是否包含打分排序、是否热缓存均不同。

### 2.2 搜索项目采用的通用优化

1. **不在每次搜索时访问文件系统**，只扫描内存或 mmap 中的元数据。
2. **连续、列式存储（SoA）**，减少每个文件一个 Swift/Rust 对象带来的指针追逐和堆分配。
3. **廉价预过滤**：字符位图、扩展名 ID、目录范围先淘汰大部分记录，再做模糊评分。
4. **增量收窄**：新查询确实只会缩小结果集时，在上次候选中继续搜索。
5. **快照读写分离**：搜索读取不可变快照，写入者维护增量；旧搜索结果不会被压实或重扫破坏。
6. **删除用墓碑，后台压实**，避免每次变更都复制整个索引。
7. **搜索与 UI 解耦**：过期查询取消，表格只渲染可见行，不在每次文件变化时重建整棵树。

这些优化大部分适用于本项目。全文 trigram、复杂相关度排序、拼音和多来源 AI 搜索则不是首版必需项。

---

## 3. 磁盘空间分析与监控项目

| 项目 | 已有能力 | 与本目标的差距 | 可借鉴点与限制 |
|---|---|---|---|
| [Radix](https://github.com/colinvkim/Radix) 1.8.0 | Swift/SwiftUI，MIT；treemap/sunburst、搜索、扫描快照、两次扫描对比、增量复用旧结果、APFS full/partial clone 识别 | 主要是扫描和快照工作流，README 未证明它持续常驻维护全盘实时索引 | **空间统计、快照对比、UI 和 MIT 代码均值得重点审计** |
| [EverythingMac](https://github.com/alesloa/everything-mac) | FSEvents 常驻索引；Indexed Size/Files；目录递归汇总；快照和搜索 | 空间可视化和 APFS“可释放空间”不是核心 | 当前最接近“搜索 + 实时空间树”的单一参考项目 |
| [Spacie](https://github.com/AlexGladkov/Spacie) 1.4.1 | `fts_open/fts_read`；arena/tree + string interning；二进制缓存；FSEvents 增量失效；逻辑/物理大小、clone/hardlink | README 中“100 万文件低于 10 秒”等是目标而非独立实测；不是以持续监控为主 | 架构有参考价值，但**非商业许可证**限制复用 |
| [SquirrelDisk](https://github.com/adileo/squirreldisk) 2.6.1 | Rust，AGPL-3.0；sunburst/treemap；物理空间、云占位文件、链接去重；外部删除后图表更新 | 跨平台实现未必针对 macOS 做最深的 APFS 优化；未看到“退出后仍是全盘实时数据库”的明确承诺 | 可视化和文件监听参考；**AGPL 代码复用有约束** |
| [DaisyDisk](https://daisydiskapp.com) | 闭源商业软件；物理空间；避免 clone/hardlink 重复计数；管理员扫描；快照管理；卷容量实时显示 | 不提供可复用核心；实时容量显示不等于目录树持续实时更新 | 作为扫描速度、空间准确性和交互的**对标产品** |
| [duh](https://github.com/cheapsteak/duh) 3.1.0 | Rust + SQLite，MIT；clone ID 和 inode 识别共享块；按 clone/hardlink 家族的最低共同祖先计算 `freeable(dir)`；内存有界流式扫描 | 新项目、扫描型工具，无实时索引；排除目录会影响家族归属 | **“删除到底释放多少”算法很有价值**；其“精确”声明仍需针对 partial clone、快照和卷边界独立验证 |
| [dumac / 作者文章](https://healeycodes.com/maybe-the-fastest-disk-usage-program-on-macos) | Rust + Tokio + `getattrlistbulk`；批量元数据；有限并发；分片 inode 集合去重 hard link | 只做扫描汇总，无持久索引、搜索和监听；高并发时 system CPU 很高 | 首次扫描和局部重扫的优秀参考；不能直接代表常驻低开销 |
| GrandPerspective、Disk Inventory X、OmniDiskSweeper | 成熟的扫描和空间可视化工具 | 主要是静态扫描结果，不是持续监控数据库 | 可对标基本交互，不是主要技术参考 |

**市场空位：**“扫描型空间分析器”和“Everything 型搜索器”都很多，但把**低开销常驻索引、准确 APFS 空间语义、目录增量汇总、变化历史和快速搜索**统一起来的项目较少。`EverythingMac` 已覆盖其中一部分，说明方向可行，也降低了从零验证的必要工作量。

---

## 4. macOS 底层机制与适用性

### 4.1 `getattrlistbulk`：首次扫描和局部重扫的首选

Apple 的接口可一次返回多个目录项及请求的元数据，相当于批量 `readdir + stat`。可请求名称、对象类型、file ID、逻辑大小、分配大小、链接信息等；返回符号链接自身而不是目标。[Apple XNU man page](https://raw.githubusercontent.com/apple-oss-distributions/xnu/main/bsd/man/man2/getattrlistbulk.2)

适合：

- 首次建立索引；
- FSEvents 合并或丢事件后的目录/子树重扫；
- 外部卷初次接入；
- 定时抽样校验。

不适合：

- 代替 FSEvents 做高频全盘轮询；
- 在没有文件变化时反复计算目录总大小。

`dumac` 作者在约 40.95 万个小文件的热缓存基准中取得约 `6.39× du` 的速度，但也显示扫描主要成本仍在系统调用，且并发会消耗多个核心。因此它应作为**有界、可取消、低优先级的后台阶段**，而不是常驻循环。

### 4.2 FSEvents：增量维护的核心，但必须“对账”

Apple 明确说明：

- 它用于告诉客户端哪些路径需要重新检查，避免递归轮询；
- `FileEvents` 可提供文件级事件，但会显著增加事件量；
- 事件标志只是提示，**不能把事件流当作可重放后必然得到当前文件系统状态的历史日志**；
- `MustScanSubDirs`、`UserDropped`、`KernelDropped`、`RootChanged` 等情况要求局部或全量重扫；
- 每卷持久化事件 ID 和数据库 UUID 可用于重启后补放，但 UUID 改变或历史不可用时必须重建；
- 官方建议先启动监听再扫描，并重新处理扫描期间变化的目录，避免竞态漏变更。[FSEvents Programming Guide](https://developer.apple.com/library/archive/documentation/Darwin/Conceptual/FSEvents_ProgGuide/UsingtheFSEventsFramework/UsingtheFSEventsFramework.html)

建议标志：

- `FileEvents`：需要文件路径；
- `WatchRoot`：处理监控根本身被移动/删除；
- `UseExtendedData`：尽量获取 file ID 辅助识别移动；
- 历史补放时使用 `FullHistory`（macOS 10.15+），允许重复事件，用幂等对账避免漏事件；
- 自己写索引文件时可用 `IgnoreSelf`，同时把应用索引目录排除在统计外；它不影响历史事件，不能作为唯一保障。

**关键实现原则：收到事件后读取“当前状态”，而不是根据 Created/Modified/Removed 标志盲目推演。**文件可能在事件到达前又变了一次。

### 4.3 `stat` / `lstat` / `getattrlist`：变更后的元数据读取

FSEvents 不提供可靠的新旧大小。更新流程应是：

- 修改：读取新元数据，与索引旧值做差；
- 删除：使用索引保存的旧值，无法访问时再按身份和父目录对账；
- 改名/移动：优先按 `(volume, fileID)` 识别身份，更新父链，不能把整棵子树重复计数；
- 目录事件不确定时：重新读取该目录并与旧子项集合比较；
- 任何事件丢失：进入恢复扫描，不继续宣称索引是实时准确的。

### 4.4 卷容量：`statfs` 与 Foundation 资源键

- 用 `statfs` 或 `URLResourceKey` 读取总容量、可用容量、important usage 可用容量等；
- 本地卷可每 5–15 秒低频读取，或在文件事件后合并刷新；网络卷不应高频 `statfs`；
- 挂载/卸载用 FSEvents 的 Mount/Unmount 与 Disk Arbitration 协同处理；
- **卷可用空间是独立数据源，不能用目录大小之和替代。**

APFS 容器内多个卷共享容量，快照、系统卷、purgeable space、其他用户/不可访问目录都会造成“已索引文件总量”和 `df` 不一致。UI 应同时展示两者，并明确“未归因/不可访问/系统与快照”差额，而不是强行对齐。

### 4.5 不建议作为核心路线的机制

| 机制 | 结论 |
|---|---|
| Spotlight / `MDQuery` | 可作为补充搜索或最近文件来源，但受索引范围、用户排除和元数据覆盖影响；不能作为全盘物理空间的权威账本 |
| `kqueue` / `EVFILT_VNODE` | 适合少量文件或目录；整棵树需要逐目录 fd，不适合全盘 |
| APFS Fast Directory Sizing | APFS 有目录统计能力，但公开可用性、预先启用条件和历史目录覆盖不能满足通用全盘工具；不要依赖私有 `dirstat_np` |
| 直接解析 APFS 裸设备 | 需要高权限，复杂、脆弱且不利于签名、公证和升级维护；没有必要 |
| Endpoint Security | 需要特殊 entitlement/系统扩展，监听语义和部署成本都超出本需求 |
| 定时完整 `du` | 实现简单，但重复 I/O 和 CPU 与“极低常驻占用、实时”冲突 |

本机 MacOSX 27.2 SDK 的 `FSEvents.h` 也再次明确：FSEvents 只指示路径变化，客户端必须将文件系统真实状态与内部模型对账。`sys/attr.h` 中可确认 `ATTR_CMNEXT_CLONEID`、`ATTR_CMNEXT_PRIVATESIZE` 等字段存在，但具体语义和跨版本行为仍需原型验证，不能只凭常量名设计算法。

---

## 5. 空间统计必须先定义口径

建议至少保留以下三种文件/目录指标，并把卷指标单独展示：

| 指标 | 含义 | 用途 |
|---|---|---|
| Logical | 文件逻辑长度之和；稀疏文件空洞也计入 | 与用户看到的文件内容大小接近 |
| Allocated | 文件分配块之和；默认按 hard link/clone 规则说明是否去重 | 估算当前树关联的物理空间 |
| Freeable | 删除这个子树后，理论上可归还给卷的空间；共享块只有在最后一个引用消失时才计入 | 清理决策，最接近用户真正关心的问题 |
| Volume Available | 文件系统报告的可用空间，可另列 important usage 和 purgeable | 判断磁盘是否真的快满了 |

### 必须处理的边界情况

- **Hard link**：以卷内稳定 link/inode 身份去重，不能按路径累加。
- **APFS full clone**：多个文件报告分配大小，但共享物理块；可用 `ATTR_CMNEXT_CLONEID` 识别 clone 家族。
- **Partial clone**：只有部分块共享，不能简单地将整个文件大小只计一次。`Radix` 和 `duh` 可作为实现参考，但需要专门构造用例验证。
- **Freeable 的归属**：`duh` 的思路是把共享家族的块计到所有成员的最低共同祖先；若家族有扫描范围之外的成员，当前子树删除后未必能释放这些块。排除目录也会改变结论，必须显示统计覆盖范围。
- **稀疏文件和压缩文件**：逻辑大小与分配大小不同。
- **云占位/dataless 文件**：只读元数据，不读取内容、不触发下载；其本地物理占用可能为零。
- **APFS snapshot 和 purgeable space**：不一定归属当前目录树，单列，不伪造目录归属。
- **符号链接、firmlink、挂载点**：默认不跟随符号链接；按设备边界决定下探策略，避免循环、跨卷重复统计或意外扫描网络卷。
- **权限**：没有完全磁盘访问权限时明确“未覆盖”，不能把跳过目录当成零大小。

首版为了控制复杂度，可以先准确提供 **Logical + Allocated + Volume Available**，把 **Freeable** 作为第二阶段的高级功能；如果首版就承诺“删除可释放多少”，APFS 验证工作会显著增加。

---

## 6. 推荐技术方案

### 6.1 技术栈与进程形态

- **macOS 14+，优先验证 Apple Silicon，不在数据层主动排除 Intel。**
- **Swift + 少量 C**：Swift 负责索引、状态和 UI；C 封装 `getattrlistbulk`、批量字节扫描和可选 NEON 优化。
- **SwiftUI + AppKit 混合**：设置、图表和布局用 SwiftUI；百万行结果和精细刷新用 `NSTableView`/AppKit，避免 SwiftUI 全量 diff。
- **单个原生应用 + 可选登录启动**，无需 root daemon。完全磁盘访问权限作为可选增强；没有权限时降级并显示覆盖率。
- 若目标是整盘索引，优先考虑 Developer ID 直接分发；不要把 App Store 沙盒作为首版约束。

Rust 也可行，尤其如果决定复用 `fsearch`，但在需要深度集成原生 UI 和 APFS 统计时，Swift + C 的增量改造成本更低。建议先审计 `Oil Find` 与 `EverythingMac`，再决定是否引入 Rust。

### 6.2 数据流

```text
卷发现 / 权限状态
        │
        ▼
先启动 FSEvents ───────────────┐
        │                       │ 变更路径
        ▼                       ▼
后台批量扫描             事件合并、去重、自适应退避
getattrlistbulk                   │
        │                       ▼
        │                读取当前元数据 / 目录对账
        │                       │
        └──────────► 统一索引写入者 ◄──────────┘
                               │
                计算 delta，并沿父链传播 O(depth)
                               │
          ┌────────────────────┼────────────────────┐
          ▼                    ▼                    ▼
    mmap 基线 + overlay    目录空间快照         搜索/变化历史
          │                    │                    │
          └────────────► 不可变读取快照 ◄───────────┘
                               │
                               ▼
                       AppKit/SwiftUI 限频刷新
```

### 6.3 索引模型

每条记录建议包含：

- 卷身份、`fileID`、父记录 ID；
- 名称在字符串区的偏移、类型、深度、标志位；
- logical size、allocated size；
- mtime，可选 generation/change token；
- hard-link identity、可选 clone family ID；
- 目录自身的聚合 logical/allocated/file count/descendant count；
- 墓碑和版本号。

设计要点：

- 路径不重复存完整字符串，使用 `parent + basename` 还原；
- SoA/arena 存储，减少对象和分配；
- `(parent, name)` 与 `(volume, fileID)` 两套索引分别服务路径对账和移动识别；
- 文件大小改变时只更新该记录及祖先聚合，复杂度约为 `O(目录深度)`；
- 重扫只替换受影响子树，搜索始终持有旧快照，不阻塞；
- 索引文件自身放在明确的排除目录，防止自写事件形成反馈循环。

### 6.4 启动、退出和崩溃恢复

1. 有保存索引时，先 mmap 并让搜索/旧统计可用，同时显示“正在补齐变更”。
2. 校验卷 UUID、FSEvents 数据库 UUID、配置指纹和事件游标。
3. 有效则从上次 event ID 补放；无效或历史不足则后台恢复扫描。
4. 全量扫描时先启动 SinceNow 流，再扫描；扫描期间命中的目录至少重读一次。
5. 保存“已完成对账”的游标，而不是仅保存最后收到的事件 ID。
6. 基线定期后台压实并原子替换；增量日志批量写入，绝不每个事件同步写盘。

### 6.5 实时策略与资源控制

“实时”建议定义为**近实时、最终一致**：

- FSEvents latency 可从 0.2–1.0 秒起步，按变更密度自适应；
- 内部索引目标是在普通负载下半秒内更新，UI 以 1–2 Hz 合并刷新；
- 构建目录、缓存和日志等高频区域使用 dirty-set 合并与 1–5 秒退避；
- 退避只影响高频目录，不应阻塞其他目录；
- 扫描 worker 有上限，使用 utility/background QoS；电池、低电量或用户活跃时可降低并发；
- UI 不可见时暂停图表布局和搜索结果重排，只维护必要索引；
- 不用定时全盘扫描维持正确性，只保留可配置的低频抽检或手动校验。

### 6.6 搜索能力建议

首版：

- 文件名连续子串、路径范围、扩展名；
- `size:`、`mtime:`、`type:`、`in:` 等过滤；
- 大文件、最近增长目录、最近变化文件；
- 精确匹配优先，模糊匹配作为可选项。

暂不做：

- 默认全文内容索引；
- OCR、图片语义、AI embedding；
- 网络卷常驻索引；
- 无限制永久保存每次文件变化。

变化历史建议使用**有界 ring buffer + 降采样时间序列**：近期保留路径级事件，长期只保留卷和重点目录的小时/天级聚合，避免历史数据库无限增长。

---

## 7. 性能目标与验证方式

以下是**建议验收目标，不是已测得结果**，应在技术原型阶段调整：

| 指标 | 建议首版目标 | 测量方式 |
|---|---|---|
| 无文件变化、UI 关闭 | 接近 0 CPU；1 分钟平均尽量低于 0.1% | `top`、Activity Monitor、Instruments 多点采样 |
| 普通变更到索引可见 | p95 < 0.5 s | 自动创建/写入/改名并记录事件与提交时间 |
| 普通变更到 UI 可见 | p95 < 1 s | UI 自动化或统一时间戳 |
| 100 万条目名称子串搜索 | 常见查询 p95 < 50 ms | 固定数据集、Release、冷热查询分别测 |
| 100 万条目私有内存 | 争取 < 150 MB，同时单独报告映射和磁盘索引 | `footprint`、vmmap、索引文件统计，不能只看 RSS |
| 启动已有索引 | 1 s 内可搜索旧快照，后台补齐 | 冷启动与热启动分别测 |
| 高频写入 | 不丢最终一致性；不无限积压；不反复全扫 | 构建目录、日志写入、批量改名压力测试 |
| 持久化 | 崩溃可恢复；无每事件 fsync；索引不无限增长 | kill -9、断电等价测试、长期 soak test |

必须同时记录**吞吐和能耗**。极短的全核搜索可能可以接受，长期多核扫描则不行；“扫描更快”不等于“常驻更省电”。

---

## 8. 三种落地路线

### 路线 A：自主实现 Swift + C 核心（推荐的中长期方案）

优点：空间语义、目录聚合、历史、资源预算和 UI 都可按需求设计；无 GPL 传染问题。  
缺点：FSEvents 对账、索引格式和 APFS 验证工作最多。

### 路线 B：以 Oil Find 或 EverythingMac 为底座（推荐先审计）

- `Oil Find`：扫描、SoA、事件恢复和搜索架构清晰，适合增加目录聚合、物理大小和 clone 元数据。
- `EverythingMac`：功能缺口更小，已有 mmap + overlay 与目录递归汇总，适合评估是否直接贡献空间视图和 APFS 统计。

优点：显著缩短可用原型时间，均为 MIT。  
缺点：需要先确认其长期稳定性、内存口径和事件正确性；不能仅根据 README 决定 fork。

### 路线 C：嵌入或改造 fsearch

优点：高性能 Rust 引擎、持久化、补放和搜索能力现成。  
缺点：内容索引不是必需；需要 Rust FFI/进程通信；目录空间树、APFS freeable 和原生 UI 仍需自行实现。

**建议决策顺序：先对 `Oil Find`、`EverythingMac` 做小规模代码审计和 benchmark，再决定 B 还是 A；暂不因单次搜索速度选择 C。**

---

## 9. 下一步验证计划（仍属于方案验证，不是完整开发）

### 阶段 0：代码审计

重点查看：

- `Oil Find`：`Scanner`、`IndexStore`、`FSWatcher`、恢复扫描和持久化；
- `EverythingMac`：`IndexActor`、`FileStore`、overlay、目录汇总和缓存；
- `Radix`：clone/partial clone 统计、增量扫描与快照比较；
- `duh`：clone family、LCA/freeable 计算及测试用例。

### 阶段 1：最小技术原型，只做四项

1. `getattrlistbulk` 扫描并记录 logical/allocated/fileID/parent；
2. FSEvents 增量更新和目录 delta 传播；
3. mmap 或现有核心加载与名称搜索；
4. 资源测量和故障注入。

### 必测场景

- 连续写入同一文件、原子保存、批量创建/删除；
- 大目录整体移动、监控根移动、文件跨目录移动；
- 应用退出后变更、重启补放、事件历史失效、User/Kernel drop；
- hard link、full clone、partial clone、稀疏文件；
- iCloud dataless 文件、外置卷插拔、APFS 多卷共享容器；
- 无完全磁盘访问权限、扫描中权限变化；
- 索引写盘导致自身事件、崩溃后基线/overlay 一致性；
- 与 `df`、DaisyDisk/Radix 及手工构造用例交叉核对。

### 建议 MVP 边界

- 本机 APFS 卷、单用户、文件名和元数据搜索；
- 目录树 + 大文件列表 + 最近增长/缩小；
- Logical、Allocated、Volume Available；
- 有界变化历史和明确覆盖率；
- 不做内容索引、云盘、网络卷、删除清理和精确 Freeable。

---

## 10. 主要来源

### 搜索与索引

- [noahdunnagan/fsearch：README、原理和作者基准](https://github.com/noahdunnagan/fsearch)
- [FuzzyIdeas/Cling：索引、内存、FSEvents 与搜索流程](https://github.com/FuzzyIdeas/Cling)
- [Oil Find：README 和作者基准](https://github.com/oil-oil/oil-find)
- [Oil Find：架构文档](https://raw.githubusercontent.com/oil-oil/oil-find/main/docs/ARCHITECTURE.md)
- [EverythingMac：mmap + overlay、目录汇总和实时索引](https://github.com/alesloa/everything-mac)
- [voidtools Everything：DB、MFT 与 USN 信息](https://www.voidtools.com/support/everything/db/)

### 磁盘空间

- [Radix：扫描、增量复用、APFS clone 和快照比较](https://github.com/colinvkim/Radix)
- [Spacie：扫描、缓存和 FSEvents 设计](https://github.com/AlexGladkov/Spacie)
- [SquirrelDisk：物理空间和图表更新](https://github.com/adileo/squirreldisk)
- [DaisyDisk：物理空间、clone/hardlink、快照和卷容量](https://daisydiskapp.com)
- [duh：clone/hardlink 与 freeable 算法](https://github.com/cheapsteak/duh)
- [dumac：getattrlistbulk 优化过程和基准](https://healeycodes.com/maybe-the-fastest-disk-usage-program-on-macos)

### Apple / 系统接口

- [Apple：File System Events Programming Guide](https://developer.apple.com/library/archive/documentation/Darwin/Conceptual/FSEvents_ProgGuide/UsingtheFSEventsFramework/UsingtheFSEventsFramework.html)
- [Apple XNU：`getattrlistbulk(2)`](https://raw.githubusercontent.com/apple-oss-distributions/xnu/main/bsd/man/man2/getattrlistbulk.2)
- [Apple XNU：`getattrlist(2)`](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/getattrlist.2)
- [Apple XNU：`sys/attr.h`，volume capability、file/clone 属性](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/attr.h)
- 本机交叉核对：`MacOSX27.2.sdk` 中 `FSEvents.h`、`sys/attr.h`、`sys/mount.h`。

## 最终建议

**采用“统一文件元数据索引”而不是“磁盘分析器 + 搜索器两套引擎”。首次 `getattrlistbulk`，日常 FSEvents，变更后读取当前元数据，目录聚合沿父链增量更新，搜索读取同一不可变快照。**首版把准确性和常驻开销放在模糊搜索、全文索引和高级清理之前；优先验证 `Oil Find` / `EverythingMac` 能否作为底座，并用 `Radix` / `duh` 补齐 APFS 空间语义。
