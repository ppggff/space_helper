# Space Helper 二进制索引格式

当前格式为 `SHIDX001` 版本 6。监控遇到旧格式会重新扫描，独立保存的变化历史仍按监控位置加载。单独打开旧快照查询时会收到格式错误。

## 快照和增量

快照只写存活记录，按原有顺序重新分配连续 ID，并重映射父记录。定时保存使用写时复制视图，后台写临时文件并同步内容，之后通过原子替换发布。持有旧映射的读者可以完成原有查询。

运行时的新增记录进入追加区。删除、属性更新和目录汇总使用覆盖表。保存新基线后，控制器会重放保存期间积累的变化。

足够大的基线允许同目录的 `<索引文件名>.delta`。增量包含相对基线的累计增删、更新、移动和最近确认的事件游标，同时保留校准时间与覆盖范围。增量有 16,384 项加权变更、8 MiB、基线文件大小四分之一这三个上限。是否建立增量日志采用解码后的列大小判断。每次发布只会替换上次的增量。

增量包含 `SHDELTA1`、JSON 的 32 字节 SHA-256 和 JSON 数据。JSON 引用对应快照的 128 字节头。每次新建基线在覆盖信息里记录新的 generation UUID。增量损坏或重放失败时恢复基线并清零事件游标，再由监控校准磁盘状态。导出生成单个完整快照。

## 文件布局

```text
128 字节固定头
根路径 UTF-8
FSEvents UUID UTF-8（可选）
覆盖信息 JSON（excludedPaths、retryPaths、generation）
23 个 UInt64 列字节数
各列的压缩块
```

固定头采用小端序。

| 偏移 | 类型 | 内容 |
|---:|---|---|
| 0 | 8 bytes | `SHIDX001` |
| 8 | UInt32 | 版本 6 |
| 12 | UInt32 | 固定头大小 128 |
| 16 | UInt64 | 存活记录数 |
| 24 | UInt64 | 名称区解码后的字节数 |
| 32 | UInt32 | 根记录 ID |
| 36 | UInt32 | 根路径字节数 |
| 40 | UInt64 | 已完成对账的 FSEvents event ID |
| 48 | UInt32 | FSEvents UUID 字节数 |
| 52 | UInt32 | 列数 23 |
| 56 | UInt64 | 保留 |
| 64 | Int64 | 保存时间，Unix 秒 |
| 72 | UInt64 | 目录记录数 |
| 80 | Int64 | 最近全量校准时间，Unix 秒 |
| 88 | UInt32 | 覆盖信息字节数 |
| 92 | UInt32 | 保留 |
| 96 | 32 bytes | SHA-256，依次覆盖固定头后的数据和固定头前 96 字节 |

列按下表的 ID 顺序排列。名称列按字节计数。六个目录汇总列按目录数计数，其余列按记录数计数。

| ID | 名称 | 元素类型 | 说明 |
|---:|---|---|---|
| 1 | names | UInt8 | 连续存放 basename 字节 |
| 3 | nameLengths | UInt32 | basename 字节数 |
| 4 | parents | Int32 | 父记录 ID，根为 -1 |
| 5 | deviceIDs | Int32 | 逻辑卷设备 ID |
| 6 | fileIDs | UInt64 | file/inode ID |
| 7 | physicalDeviceIDs | UInt64 | clone 语义使用的物理设备 ID |
| 8 | kinds | UInt8 | 文件、目录、符号链接或其他 |
| 9 | logicalSizes | UInt64 | 逻辑大小 |
| 10 | allocatedSizes | UInt64 | 分配大小 |
| 11 | dataAllocatedSizes | UInt64 | data fork 分配量与 allocatedSizes 的 XOR |
| 12 | linkCounts | UInt32 | 硬链接计数 |
| 13 | cloneIDs | UInt64 | clone ID 与 fileIDs 的 XOR |
| 14 | cloneReferenceCounts | UInt32 | clone 引用计数 |
| 15 | flags | UInt32 | BSD 文件标志 |
| 16 | extendedFlags | UInt64 | 扩展文件标志 |
| 17 | modificationSeconds | Int64 | mtime 秒 |
| 18 | modificationNanoseconds | Int64 | mtime 纳秒 |
| 19 | logicalTotals | Int64 | 子树逻辑大小汇总 |
| 20 | allocatedTotals | Int64 | 子树分配大小汇总 |
| 21 | fileCounts | Int64 | 子树 regular file 数 |
| 22 | directoryCounts | Int64 | 子树目录数，包含目录自身 |
| 25 | uniqueAllocatedTotals | Int64 | 子树去重后分配大小汇总 |
| 26 | freeableTotals | Int64 | 子树删除后可释放分配大小的保守下限 |

名称、名称长度、父记录、逻辑设备、文件身份和类型列的块上限是 256 KiB 解码数据。其余列的块上限是 64 KiB。每块以 UInt32 开头。低 31 位是后续数据字节数，高位为 1 表示压缩。名称列使用 LZFSE，其余列使用 Brotli。压缩结果未缩小时直接写该块的原始列数据。

压缩前，多字节字按低位到高位拆成字节平面。逻辑设备、物理设备、clone ID 和 mtime 秒列直接压缩。父记录和文件身份列另外先计算块内的相邻差值并用 ZigZag 编码，块首以零为基准。差值按原整数宽度回绕，因此保留完整位模式。上表约定的 XOR 在分块前就已计算。

完整基线里的记录均存活。名称偏移量由长度前缀和重建。目录汇总的行号从类型位图和累计目录数推导。

## 加载与校验

加载时校验文件类型、版本、列尺寸、索引引用、块结构和 SHA-256，并验证每个压缩块可解码。文件通过只读内存映射访问。常访问的父记录、身份和名称偏移使用按组缩窄的内存列。查询按需解码名称及其他属性，使用限量块缓存。

有效非零游标和匹配的卷 UUID 支持正常历史回放。匹配启动卷设备日志时保持实时监听，等设备游标推进后再核对启动交界处的事件。在这段回放确认前，保存沿用最近确认的游标。零游标、缺失或变更的 UUID，以及加载失败后的监控启动会重新扫描。

记录数上限为 `Int32.max`，名称区上限为 `UInt32.max` 字节。记录 ID 只在一个基线内稳定。完整路径通过父记录链重建。SHA-256 校验用于检测损坏，快照内的路径和元数据由本地文件权限保护。
