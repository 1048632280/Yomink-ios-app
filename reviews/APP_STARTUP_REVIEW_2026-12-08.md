# App 启动链路审查

- 日期：2026-12-08（Asia/Hong_Kong）。
- 基线：1be6c87。
- 本轮为源码与异步调度审查，没有修改业务代码或测试，也未触发云端构建。
- 确认 3 项 P2 问题；未确认新的 P0/P1。

## 正常启动链路

1. 系统进入 `AppDelegate.init`，主线程安装 Home Indicator 桥接，创建 `AppEnvironment.live()`。
2. `AppEnvironment.bootstrap` 在后台创建 AppFileStore、数据库池；执行数据库迁移和暂存删除恢复，再装配 repository、ImportService。
3. `didFinishLaunching` 创建 UIWindow 与 UIHostingController<LibraryView>，显示初始化提示。
4. 服务成功后在主线程发布 ready；失败则发布 failed 并展示“重试初始化”。代次检查阻止旧初始化覆盖新结果。
5. `LibraryView.task(id: bootstrapTaskID)` 调用 LibraryViewModel.bootstrap。并行读取设置和分组，随后读取全量书籍及当前作用域书籍，成功后显示书架。
6. 初始作用域固定为未分组；当前没有自动重新打开上次阅读书籍的启动路径。
7. 外部文件冷启动：AppDelegate → ExternalOpenURLRelay → pendingSharedOpenURL；服务未就绪时暂存 URL，就绪后处理 TXT 导入确认。

## 1. [P2] 分组切换触发重复 bootstrap，迟到的设置快照可覆盖用户修改

位置：LibraryView.swift:1001–1006、269–275、385–389；LibraryViewModel.swift:110–114、272–288。

分组切换既调用 reloadBooks(for:)，又因 selectedScope 改变 bootstrapTaskID，触发完整 bootstrap。同一次切换会发出手动刷新 3 个查询和初始化 4 个查询，代次检查只阻止旧结果写入，不能避免重复查询。

更重要的是，bootstrap 不校验 settingsSaveGeneration 就将 settings 与 persistedSettings 替换为此前读取的快照。可成立的顺序如下：

1. bootstrap 读到旧设置（列表），等待分组/书籍查询。
2. 用户切换网格；updateLibrarySettings 将内存更新为网格，保存尚未完成。
3. bootstrap 完成，当前加载代次仍匹配，将内存 settings 改回列表。
4. 保存完成，数据库写入网格；后续 reloadCurrentBooks 只刷新书籍，不重新应用设置。

结果：数据库为网格、当前页面却为列表；若涉及排序，列表结果也可能按旧设置加载。启动首屏加载期间允许打开侧栏操作，也能进入相同竞态。

建议：将首次设置初始化与普通书架刷新分离，分组切换只走一个加载入口；异步设置应用必须保护用户在读取开始后的修改。

## 2. [P2] 初次设置读取失败后，被视为已加载且刷新不能完整重试

位置：LibraryViewModel.swift:121–126、130–168；LibraryView.swift:261–266、650–654。

若设置查询或任意首屏查询抛错，bootstrap 的 catch 仍设置 hasLoadedInitialData=true。首次失败时 books 为空，关闭错误弹窗后显示正常空书架。

同作用域下 bootstrapTaskID 不变；下拉刷新只走 loadBooks，这个方法从不读取库设置。因此设置查询曾暂时失败时，即使后续数据库恢复，刷新也会一直使用默认列表/最近阅读排序；用户此时更改某个设置，可能连同另一个默认字段覆盖原有偏好。

建议：明确区分未初始化、加载成功、加载失败；首次失败的重试应重跑完整初始化，不把失败当成空书库。

## 3. [P2] 服务就绪前选择文件，导入结果直接丢失

位置：LibraryView.swift:155–157、172–174；关联 1301–1306、143、332–339。

启动或初始化失败页上，右上角添加按钮及右侧抽屉仍可打开文件/目录选择器。界面只因 isImporting 禁用，没有按服务就绪状态禁用。

若文件选择完成时 AppEnvironment 仍处于 bootstrapping 或 failed，两个选择器的回调都会 guard 后直接 return：没有排队、没有错误反馈，之后 ready 也不会重新处理选中的 URL。文件选择器会正常关闭，用户却没有得到导入预览。

建议：服务就绪前禁用依赖服务的操作；或者将选择结果暂存，在就绪后继续处理。外部打开文件已有 pendingSharedOpenURL，可作为行为参照。

## 性能观察（未计入缺陷）

- Home Indicator 桥接在 AppDelegate.init 的主线程扫描全部已注册 Objective-C 类。这是首帧前同步工作，但没有真机耗时数据，不能据此认定为当前启动慢的主因。
- 每次初始化数据库都会先 SELECT 全部 books.id，再检查删除暂存目录；不存在暂存目录时也有一次全量 ID 读取。可先检查是否存在待恢复任务以减少大书库的启动工作。
- 当前 bootstrap 日志计时只覆盖服务构建，不包括桥接扫描、Window/SwiftUI 创建、书架查询与首屏绘制，不能代表用户看到书架的总启动耗时。

## 验证边界

- 对照当前源码核对了每个问题的入口、guard、任务 ID、代次和设置赋值顺序。
- 现有测试未找到 AppEnvironment 启动重试、首屏失败恢复和启动期间导入的针对性用例。
- 上轮基线云端 128 个测试通过，仅证明既有测试通过，不代表上述启动竞态已覆盖。
- Windows 环境未运行 iOS 冷启动、真机首帧测量或 UIKit 交互复现。
