# 参考项目代码审计

> 日期：2026-11-12  
> 目的：决定验证原型应复用现有底座还是独立实现。审计以源码为准，不以 README 推断实现。

## 审计版本

| 项目 | 本地只读副本 | Commit |
|---|---|---|
| Oil Find | `/tmp/space-helper-reference/oil-find` | `8f7b9db9e9785eb0a75746fa7f3c66fd47aae6c8` |
| EverythingMac | `/tmp/space-helper-reference/everything-mac` | `e4f281a20bb310400693b03a26b121946f968653` |
| Radix | `/tmp/space-helper-reference/radix` | `26cae80691173ac18a8224c731a1d7232b2e8616` |
| duh | `/tmp/space-helper-reference/duh` | `b7dd94091222c0f3041fceb95a30987b65b0199d` |

这些副本位于 `/tmp`，不进入本仓库，也不作为依赖或 vendor 代码。

## Oil Find

### 已确认的实现

- `Sources/OilFindCore/Scanner.swift` 使用 worker 共享目录任务队列，每个 worker 持有独立扫描 buffer；目录通过 `open(... O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` 打开，并核对打开后的设备与 file ID。
- 扫描和更新共用 C 批量目录读取；`IndexUpdater.swift` 对变更路径先 `lstat`，然后增删改；新目录和 `MustScanSubDirs` 会读取子树并与旧记录对账。
- `IndexUpdater.swift:144-150` 额外刷新直接父目录，避免 FileEvents 不一定附带父目录事件的问题。
- `IndexUpdater.swift:338-340` 即使本批只有被排除路径，也推进已处理 event ID，避免同一批历史反复回放。
- `IndexStore+Persistence.swift` 使用临时文件、`fsync`、`rename` 原子替换；加载时用 `Data.mappedIfSafe`，但随后把各列复制到 `malloc` 数组，并非持续零拷贝 mmap 读取。
- `FSWatcher.swift` 使用 FileEvents、UseCFTypes、NoDefer，支持按设备流和历史 ID。

### 对本项目的缺口

- `IndexStore` 的目录大小固定为 0，没有目录聚合或物理空间口径。
- `EntryAttrs` 主要是逻辑大小、mtime、类型和标志，缺少 allocated/dataAllocated/clone family 等空间统计字段。
- 当前 watcher 创建标志没有 `WatchRoot`、`FullHistory` 和 extended file ID；本项目不能原样照抄这些标志。
- 二进制持久化和 SoA 很适合搜索，但引入持续空间统计需要扩展格式、变更模型和验证体系。

结论：**扫描、取消、SoA 和更新分层值得借鉴，不适合作为无需大改的底座。**

## EverythingMac

### 已确认的实现

- `FileStoreStorage.swift` 是真实的只读 mmap 基线；通过原子替换避免 mapped inode 被截断，在 APFS 上还尝试映射 unlinked clone 以隔离外部写入。
- `FileStore.swift` 使用稳定槽位、append-only overlay 和稀疏 tombstone；后台压实期间的新增和删除通过 revision/lineage 合并。
- `LiveMonitor.swift` 使用**目录级事件而非 FileEvents**，每次重新列一个目录并 diff。目录 mtime 不变时跳过重复 reconcile，降低高频内容写入的回调成本。
- 目录读取失败不会直接删除旧数据；只有明确的 `ENOENT/ENOTDIR/ELOOP` 才按删除处理，其他错误标记 incomplete 并等待重试。
- `FolderSnapshot.swift` 在不可变 store 上通过叶优先遍历计算目录文件数和逻辑字节，避免依赖 parent slot 顺序。

### 对本项目的缺口

- 目录汇总不是写入时 `O(depth)` 增量维护，而是 `FolderSnapshot.build` 对全部记录执行一次构建；它适合按需显示，不是持续空间数据库。
- `FileStore` 的字段在 append 后不可变。`LiveMonitor` 对同一路径的内容变化只发出 `.metadata` 观察事件，不更新已有记录的 size/mtime；其设计目标不是持续准确的空间统计。
- `IndexActor.swift:825-833` 对卷根部的 deep rescan 降级为单层，深层漏事件需要手动 Rebuild 或其他机制兜底。持续监控工具应把这种情况标为不完整并自动恢复，而不是继续宣称实时。
- 当前模型缺少 allocated、clone、hard-link 统计。

结论：**mmap 基线 + overlay 和不可变读取快照是很好的存储参考，但直接 fork 仍需重写实时元数据和目录聚合，不能视为最短路线。**

## Radix

### 已确认的实现

- `BulkDirectoryEnumerator.swift` 直接解析 `getattrlistbulk` buffer，并校验每条记录长度、名称字节、Unicode 规范化碰撞和必需属性；不支持的文件系统回退到 Foundation。
- 请求字段包括 `ATTR_FILE_TOTALSIZE`、`ATTR_FILE_ALLOCSIZE`、`ATTR_FILE_DATAALLOCSIZE`、`ATTR_CMNEXT_REALDEVID`、`ATTR_CMNEXT_CLONEID`、`ATTR_CMNEXT_CLONE_REFCNT`、`EF_MAY_SHARE_BLOCKS`。
- clone identity 使用 physical device + clone ID，只有 clone reference count > 1 时建立共享组；遍历身份仍使用逻辑设备，避免混淆。
- `SharedAllocationOwnerAccumulator.swift` 先按 hard-link identity 去重，再按 clone identity 将 data-fork allocation 分配给一个 winner，避免 hard link 又进入 clone 组造成重复扣减。
- `IncrementalScanService.swift` 基于事件 checkpoint 规划浅层 relist 和子树重扫；共享块的拓扑变化无法确认时回退全扫，而不是假装增量结果准确。
- `FileSystemChangeWatcher.swift` 使用 WatchRoot、FullHistory，并设置有界邮箱；溢出会变成明确的 uncertainty 事件，不会静默丢路径。

### 对本项目的缺口

- 核心抽象是扫描快照、增量重扫和快照比较，不是常驻、逐事件更新的索引。
- 共享空间算法把共享块归属到一个路径，适合“去重后的占用展示”，不等同于 `duh` 的“删除后可释放空间”。

结论：**APFS 元数据字段、共享块去重和恢复策略是首要参考。首版原型采用其 conservative fallback 原则。**

## duh

### 已确认的实现

- `attrs/macos.rs` 请求 logical/allocated/link count/clone ID，并按 returned attribute set 解析字段；缺少 file attributes 时回退 `lstat`。
- 源码确认 `ATTR_CMNEXT_CLONEID = 0x100`，并记录 APFS 上 `ATTR_FILE_ALLOCSIZE == st_blocks * 512` 的验证结果，包括 decmpfs 压缩样例。
- `freeable.rs` 将 clone family 和 hard-link family 分开处理。
- hard-link 家族若观察到的链接数小于 `nlinks`，说明范围外仍有链接，保守地不给当前范围计入可释放空间。
- clone family 使用家族中最大的 blocks 作为共享 credit，并把 credit 放到成员最低共同祖先；`locked_here` 处理必须删除多个 sibling 才能释放的共享块。
- SQLite 和 dense arrays 服务于大范围、内存有界的扫描计算。

### 对本项目的缺口与风险

- `max(blocks)` 是 clone family 的工程近似/规则，partial clone、私有块和范围外成员需要单独验证，不能直接扩展成“任何情况下精确”。
- 计算以扫描数据库为输入，没有实时增量维护。
- 默认排除目录会改变家族可见性，必须向用户暴露统计范围。

结论：**Freeable 留作第二阶段算法参考，不纳入最小原型的准确性承诺。**

## 决策

采用**独立 Swift + C 验证原型**，不直接 fork：

1. C 层只负责批量元数据读取，字段对齐 Radix/duh 已验证的 APFS 属性。
2. Swift 层先实现路径树、目录聚合、FSEvents 对账和搜索，随后迁移到 SoA 基线和 overlay，见 [BINARY_FORMAT.md](BINARY_FORMAT.md)。
3. 快照先验证原子保存和 mapped 加载，随后已实现 mmap 基线 + overlay；实测见 [VALIDATION.md](VALIDATION.md)。
4. 所有事件丢失、缓冲区溢出、身份不明和共享块拓扑不确定都显式进入恢复流程。
5. 第一轮只承诺 Logical、Allocated、目录增量汇总和基础搜索；Freeable 暂不承诺。

## 许可证

- Oil Find 公开核心、EverythingMac、Radix、duh 均为 MIT，可在保留许可和版权声明的前提下复用。
- 当前原型不复制其实现文件，只借鉴接口行为和验证场景；若后续复制代码，需同步加入对应版权与许可文本。
