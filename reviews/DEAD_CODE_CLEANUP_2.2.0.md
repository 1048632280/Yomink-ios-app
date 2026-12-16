# 2.2.0 第一步：死代码与冗余清理

## 验证范围

使用 Periphery 3.8.0、Xcode 16.4，在 GitHub Actions macOS runner 上编译 App 与测试目标后分析编译器索引。命令保留 Objective-C 可访问入口，未排除测试；不配置批量忽略或以告警数量强制通过。

| 阶段 | 扫描提交 | 报告项数 | Actions |
| --- | --- | ---: | --- |
| 正式版基线 | `v2.1.9` / `5fe31b4` | 67 | [基线扫描](https://github.com/1048632280/Yomink-ios-app/actions/runs/49757437274) |
| 源码清单清理 | `8da8529` | 61 | [第一轮扫描](https://github.com/1048632280/Yomink-ios-app/actions/runs/49758007835) |
| 索引交叉核查与清理 | `f2a4f5d` | 41 | [最终扫描](https://github.com/1048632280/Yomink-ios-app/actions/runs/49759389375) |

报告条数不等于删除声明数：未被调用的父声明会遮蔽内部声明，测试引用和 Objective-C 保留规则也会影响结果。每次扫描的 JSON、构建日志、提交和工具版本均作为 Actions artifact 保留 30 天。

## 已清理

- 无调用的 SwiftUI 书架按钮、页面分隔线样式、旧封面字符工具及间距常量。
- 单本导出包装与返回类型、旧文件删除包装；实际导出和暂存删除路径保留。
- 字体 body/title 包装及旧描边接口；字号归一化与字重测试改用实际 `font` 接口。
- 仅旧测试使用的异步章节读取包装链；章节读取测试改用生产同步接口。
- 未接入的 iPad 布局预设；固定手机布局迁入 `YominkTests/ReaderLayoutFixtures.swift`，46 处测试调用和原数值保持不变。
- 选词刷新旧入口、重复持有的长按识别器、只写不读的单本预览任务句柄，以及重复持有标签导航动作的 HostingController 包装。标签根视图仍持有动作对象。
- 无读取方的内存章节时间戳、ReaderRecord 时间戳与分页签名、电池状态便利属性；持久化进度字段保留。
- 无生产调用的独立标签写入和旧元数据保存重载，统一为元数据与标签同事务入口；测试继续覆盖保留/替换标签、关联与失败回滚。
- 20 条废弃本地化 key，以及核实无使用的 import。外观 3 条和触区方位 9 条动态 key 保留。现有 UTF-8 BOM 与换行格式保持不变。
- ObjC 操作与翻页代理保留完整签名，未使用的内部参数名改为 `_`。

## 剩余报告项的保留理由

### 数据库映射（27 项）

GRDB 通过 Codable 编解码、FetchableRecord 和 PersistableRecord 读写这些字段。源码没有显式 getter 不代表没有持久化用途，删除会改变数据库映射。这一步不改数据库结构或数据格式。

### 业务数据模型（5 项）

`Book.encoding`、`SearchHistoryItem.createdAt`、`ReadingHistoryItem.chapterTitle/offset`、`Chapter.bookID` 属于数据库返回的数据结构，并参与模型的完整性与合成 Equatable；不因当前页面未直接读取就删掉业务数据。

### 合成 Hashable（4 项）

词云碰撞格子的 `x/y` 决定字典键；抽书历史更新标识的 `ids/count` 决定 SwiftUI `.task(id:)` 是否重新运行。它们通过编译器生成的哈希和相等比较被使用，不能删除。

### SwiftUI 预览（2 项）

`LibraryView_Previews` 是 Xcode 预览入口，它会调用 `AppEnvironment.preview()`。运行时入口无法按普通调用图判断；两者保留。

### UIKit 必需初始化（3 项）

`ReaderV2MenuSlider`、`ReaderV2VoiceSlider` 和 `ReaderPageCurlContainer` 的 `init(coder:)` 用于满足 UIKit 初始化要求并明确不支持 Storyboard，保留签名与不可用声明。

## 剩余项明细

### SwiftUI 预览（2 项）

- `Yomink/App/AppEnvironment.swift`：`preview()`。
- `Yomink/Presentation/Library/LibraryView.swift`：`LibraryView_Previews`。

### 数据库映射（27 项）

- `Yomink/Data/Database/GRDBLibraryRepository.swift`：`key`。
- `Yomink/Data/Database/Records/BookGroupRecord.swift`：`createdAt`。
- `Yomink/Data/Database/Records/BookRecord.swift`：`title`、`author`、`intro`、`fileName`、`fileSize`、`encoding`、`wordCount`、`importedAt`、`lastReadAt`、`favoriteAt`、`pinnedAt`、`groupId`、`contentHash`、`importSourceDisplayPath`、`sourceBookmark`、`sourcePath`。
- `Yomink/Data/Database/Records/ReadingProgressRecord.swift`：`bookId`、`chapterId`、`chapterOffset`、`globalProgress`、`pageIndex`、`pageCount`、`usesPageIndex`、`paginationSignature`、`updatedAt`。

### 业务数据模型（5 项）

- `Yomink/Domain/Models/Book.swift`：`encoding`、`createdAt`、`chapterTitle`、`offset`。
- `Yomink/Domain/Models/Chapter.swift`：`bookID`。

### 合成 Hashable（4 项）

- `Yomink/Presentation/Library/LibraryTagsComponents.swift`：`x`、`y`。
- `Yomink/Presentation/Library/RandomBookPickerComponents.swift`：`ids`、`count`。

### UIKit 必需初始化（3 项）

- `Yomink/Presentation/ReaderV2/Chrome/ReaderV2Slider.swift`：`init(coder:)`、`init(coder:)`。
- `Yomink/Presentation/ReaderV2/Containers/ReaderPageCurlContainer.swift`：`init(coder:)`。

## 重新扫描

在 Actions 中手动运行 `Periphery Dead Code Scan`。`scan_ref` 接受完整提交 SHA、分支或标签，留空使用触发提交。发现未使用声明不会让工作流失败；checkout、编译、索引或扫描错误会正常失败，不吞错误。

后续如果修改协议、持久化模型或运行时注册，需要重新核查报告，不能把本文当作永久白名单。

## 回归验证

- 最终扫描已通过 App 与测试目标的编译及索引分析。
- 同一代码提交 `f2a4f5d` 的 [完整构建与回归测试](https://github.com/1048632280/Yomink-ios-app/actions/runs/49759348772)：IPA 构建成功；Debug 与 Release 各 406 项单测全部通过，均为 0 失败。
- 目标版本保持 `2.2.0`，当前为开发构建，未创建正式发布标签。
