# 2.2.0 文件拆分与目录整理

## 范围与不变量

本轮只搬迁类型、成员与文件，调整必要的跨文件可见性和 Xcode Sources 引用。不修改方法体、状态初值、事务、SQL、动画参数、并发与取消流程、排序或持久化格式。版本保持 2.2.0 开发版。

每完成一个原文件的拆分后独立提交，并等待 IPA 构建及 Debug / Release 全量测试通过后继续。通过 Swift 语法树逐项对照搬迁前后的属性、方法、初始化与辅助实现；忽略文件包装、必要的访问修饰符和明确记录的辅助属性重命名。

## 验证记录

| 项目 | 提交 | Actions | 结果 |
| --- | --- | --- | --- |
| 书架独立类型拆分 | `edd085f` | [回归](https://github.com/1048632280/Yomink-ios-app/actions/runs/49766852988) | IPA 成功；Debug / Release 各 406 项，0 失败 |
| 仓储领域扩展拆分 | `eec0a65` | [回归](https://github.com/1048632280/Yomink-ios-app/actions/runs/49770210307) | IPA 成功；Debug / Release 各 406 项，0 失败 |
| LibraryView 按界面、动作和导入拆分 | `c94d422` | [回归](https://github.com/1048632280/Yomink-ios-app/actions/runs/49774567563) | IPA 成功；Debug / Release 各 406 项，0 失败 |
| 阅读器控制器功能扩展拆分 | `b39ce92` | [回归](https://github.com/1048632280/Yomink-ios-app/actions/runs/49778558858) | IPA 成功；Debug / Release 各 406 项，0 失败 |
| 测试按功能拆分 | `fbcdc62` | [回归](https://github.com/1048632280/Yomink-ios-app/actions/runs/49781742903) | IPA 成功；Debug / Release 各 406 项，0 失败 |
| 导入服务管线与云端准备拆分 | `e6242d1` | [回归](https://github.com/1048632280/Yomink-ios-app/actions/runs/49785953246) | IPA 成功；Debug / Release 各 406 项，0 失败 |
| 阅读设置展示模型拆分 | `6ae7329` | [回归](https://github.com/1048632280/Yomink-ios-app/actions/runs/49790160887) | IPA 成功；Debug / Release 各 406 项，0 失败 |
| 阅读菜单布局拆分 | `34f8a08` | [回归](https://github.com/1048632280/Yomink-ios-app/actions/runs/49793316526) | IPA 成功；Debug / Release 各 406 项，0 失败 |
| 滚动容器表格代理拆分 | `f722f22` | [回归](https://github.com/1048632280/Yomink-ios-app/actions/runs/49796908281) | IPA 成功；Debug / Release 各 406 项，0 失败 |
| Library 目录归类 | `b075e2a` | [回归](https://github.com/1048632280/Yomink-ios-app/actions/runs/49800222053) | IPA 成功；Debug / Release 各 406 项，0 失败 |

## 必要的结构调整

- 书架：原文件内私有 `String.firstBookCoverCharacter` 拆分后需要跨文件共用，与阅读器同名私有扩展冲突；仅将书架声明及两处调用改名为 `shelfFirstBookCoverCharacter`，计算实现原样保留。
- 共享样式和辅助成员只在确实跨文件使用时放开到同模块可见；文件内部辅助继续保持私有。
- 滚动代理：首轮编译发现主文件调用了代理扩展中的私有 `loadPreviousChapterNearTop()`；仅调整该方法为同模块可见，原方法体保持不变，随后重新回归。

## 测试基线

拆分前完整套件 406 项，其中 ReaderV2CoreTests 325 项。测试拆分时保留测试方法名称、断言、actor 标注与辅助实现，核对发现数量不变。

## 目标文件组织

- 书架保留纯 UIKit Cell、原生列表与网格控制器，SwiftUI 行和封面组件归 ItemViews。
- 仓储沿用现有 Query / Helpers，主文件保留类型、初始化和设置读写，其余使用领域扩展。
- LibraryView 保留状态与主骨架，Chrome / Actions / Import 承载原有成员，收藏详情单独归档。
- 阅读器生命周期与 override 留在主类型；分页、菜单设置、自动阅读、导航、持久化和手势使用同类型扩展，不引入新的协调层。
- 原 ReaderV2CoreTests 的 325 个测试迁入八个功能测试类；公共无测试方法的基类只提供原有夹具，仓储替身和跨页宿主分开存放。各功能独用的 mock 保持在对应文件私有。全套仍为 406 项。
- 导入服务只拆出管线和 iCloud 相关成员，设置面板只拆展示模型，菜单只拆布局装配，滚动容器只拆已有表格代理扩展。
- Library 最后按 Shelf / ImportExport / Pages / Settings 浅层归类；实际文件搬迁逐字节比对，Xcode 文件与 Sources 标识保持。ReaderV2 的既有目录不变。

250–600 行作为阅读性参考，不为凑行数继续切碎完整功能。分页和部分功能测试较长，优先保持完整职责边界。

## 验证边界

每项的验证链接对应该项代码提交。文件组织与编译测试已验证，不以本次拆分声称改变产品功能或提高运行性能。构建与测试均沿用现有工作流配置，没有跳过测试或降低优化级别。

## 最终索引复核

在最终代码提交 `b075e2a` 上运行 [Periphery 复核](https://github.com/1048632280/Yomink-ios-app/actions/runs/49800351307)，App 与测试目标编译成功，扫描成功。报告仍为 41 项；按文件名、声明名、种类和提示类型逐项比较，与第一步清理结束的报告完全一致，没有新增或减少。原有映射、合成哈希、预览和 UIKit 初始化项继续保留。

最终全仓语法树对照：3,857 项生产声明与实现、655 项测试声明与实现和类型头均与拆分前基线 `f92a94b` 一致；仅放开必要的跨文件访问，调整文件包装和书架辅助属性命名。29 项 Library 目录迁移均为 100% 内容不变的文件重命名。
