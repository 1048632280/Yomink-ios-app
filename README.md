# Yomink

<p align="center">
  <img src="Yomink/App/Assets.xcassets/AppIcon.appiconset/icon-1024-light.png" width="96" alt="Yomink 图标">
</p>

Yomink 是一款 iOS 纯本地 TXT 阅读器，支持离线导入、整理、阅读、搜索与导出。没有书源、广告、追踪或云同步服务。

**正式版：[v2.1.4](https://github.com/1048632280/Yomink-ios-app/releases/tag/v2.1.4)** · **[下载 IPA](https://github.com/1048632280/Yomink-ios-app/releases/download/v2.1.4/Yomink-v2.1.4-unsigned.ipa)** · [构建与测试](https://github.com/1048632280/Yomink-ios-app/actions/workflows/build-unsigned-ipa.yml)

> [!NOTE]
> Release 提供未签名 IPA，需要自行签名后安装，支持 iOS 15.5 及以上。项目借鉴了香色闺阁的部分阅读 UI 与交互习惯，主要面向个人学习与自用；相关产品名称与权益归原作者或权利方所有。

## v2.1.4 更新

- 书名支持全拼、首字母和连续拼音片段搜索：`douluo`、`dldl`、`dl`、`luo` 都可匹配《斗罗大陆》。常见多音词加入读音纠正，少见人名和自创地名仍可能存在读音歧义。
- 优化内容过滤的区间匹配与复制，减少无命中规则的开销，保留旧规则先、新规则后逐条替换及原文位置映射；新建规则在管理列表顶部显示。
- 文内搜索每批复用文件句柄，未命中且无过滤规则的章节跳过位置映射生成。摘要围绕关键词截取、不跨段；章节标题使用白底和底部分隔线。
- 搜索支持点击加载与松手上拉加载，回弹后继续扫描并显示系统加载动画；惯性不触发加载，无结果时只显示居中提示。
- 完善文字选择：拖动手柄显示 1.5 倍放大镜，保留镜内选区和手柄；手柄随行高适配并扩大触摸范围，拖入行末空白或页边距时吸附文字，交叉时固定另一端、至少保留一个完整字符，支持 Emoji 和组合字符。
- TXT 导入未填写简介时从首章开头自动生成一次，跳过匹配的章节标题，优先在句末或换行处截断；手填简介保留全文。详情页简介最多显示 160pt、超出尾部省略，编辑页随全文增高且不在框内滚动。
- 修复书籍详情标签越界、主题色、动态字体与简介入场布局；未保存修改时返回会提示，编辑页和标签选择页使用系统「返回」文案。阅读页取消侧滑返回书架后自动收起菜单。
- 标签管理采用系统分组列表，右上角加号新建，左滑重命名或删除并保留书籍关联；重名有明确提示，加载失败可重试。词云适配深色、扩大短标签点击范围，最多展示 40 个高频标签，下方「全部标签」列表保留完整标签。
- 标签书单可在右上角切换列表/网格，独立记忆显示偏好；修复标签页侧滑灰显及标签、分组名称保存回调。

正式附件来自 [通过构建与测试的同一提交](https://github.com/1048632280/Yomink-ios-app/actions/runs/49327757433)：Debug 与 Release 各 226 项测试全部通过；仅去掉附件文件名中的构建号，未重新打包。

## v2.0.0 更新

- 统一书架、侧边栏与阅读辅助页面的导航样式，完善原生返回、侧滑返回与状态栏转场。
- 完善设置页：阅读设置汇总入口、恢复默认、启动继续上次阅读、跟随系统/浅色/深色外观及关于页。
- 外部分享与内部导入使用相同表单；先展示书籍信息，点击“导入”后再解码全文和分章。
- 优化自动阅读的每帧计算、正文排版复用与章节衔接，实时调速范围为 **20～250 点/秒，默认 50**；进入后台暂停滚动并保留调速面板。
- 更新 App 图标与书架视图选择页，修复阅读进度、设置保存、足迹操作等问题。

## 功能概览

| 功能 | 支持内容 |
| --- | --- |
| 导入与导出 | 系统文件选择器、文件夹批量导入、其他 App 分享 TXT、单本或批量导出 |
| 文本处理 | UTF-8、UTF-16、GB18030（含 GBK/GB2312）、Big5 等编码；自动识别章节与伪章节 |
| 书架整理 | 列表/网格、分组、标签、收藏、排序、中文/拼音书名搜索与搜索历史、多选/反选 |
| 阅读 | 左右平移、仿真翻页、上下连续滚动、自动阅读、目录、书签、内容搜索、内容过滤 |
| 阅读设置 | 字号、字重、描边、行段距、页边距、缩进、排版预设、自定义排版、主题、九宫格翻页区域 |
| 阅读辅助 | 屏幕常亮、自动隐藏状态栏/小横条、底部手势防误触、阅读小部件、进度保存 |
| 管理 | 阅读足迹、随机抽书与统计、存储管理、全局阅读设置、App 外观 |

## 使用方式

1. 从书架导入本地 TXT 或文件夹，也可以在其他 App 的分享面板中选择 Yomink。
2. 在导入表单中确认书名、作者、简介和标签，点击“导入”。
3. 从书架打开书籍；阅读菜单提供目录、书签、搜索、过滤、自动阅读和阅读设置。
4. 在“设置 → 阅读设置”中调整全局阅读偏好，无需先打开一本书。
5. 导出 TXT 时通过系统分享面板选择保存位置或目标 App。

## 数据与隐私

Yomink 没有业务网络请求入口，也未集成广告、统计、追踪或崩溃上报 SDK。

导入后，正文转换为 UTF-8 并保存在 App 私有目录。SQLite 数据库存储书籍信息、目录位置、阅读进度、书签、足迹、过滤规则、分组、标签、搜索历史和设置。

```text
Application Support/Yomink/
  yomink.sqlite                  本地数据库
  Books/<书籍 ID>/content.txt     每本书的正文副本
```

- 不上传书籍、阅读记录或设置。
- 删除书籍会同步清理数据库记录和 App 内的正文副本，不删除用户外部原文件。
- 外部分享的 Inbox 副本在本次导入完成或退出后清理，编辑期间保留。
- 导出 TXT 只包含文本，不能替代阅读记录、标签、分组和设置的完整备份。

## 开发与构建

技术栈：**Swift 5 · SwiftUI · UIKit · CoreText · GRDB / SQLite · XCTest**。

使用 Xcode 16 或更新版本打开 `Yomink.xcodeproj`，选择 `Yomink` scheme 和 iOS 15.5+ 模拟器或真机。真机安装需配置自己的签名。

```bash
xcodebuild build \
  -project Yomink.xcodeproj \
  -scheme Yomink \
  -configuration Debug \
  -destination 'platform=iOS Simulator,name=iPhone 16'

xcodebuild test \
  -project Yomink.xcodeproj \
  -scheme Yomink \
  -configuration Debug \
  -destination 'platform=iOS Simulator,name=iPhone 16'
```

```text
Yomink/
  App/              App 入口、环境装配、资源与 Info.plist
  Data/             SQLite、文件存储、TXT 解码、章节索引
  Domain/           业务模型、仓储协议、导入服务
  Presentation/
    Library/        书架、导入、设置、标签、分组、足迹、存储管理
    ReaderV2/       正文渲染、分页、翻页、阅读辅助页面与自动阅读
    Sidebars/       侧边栏
YominkTests/        单元测试与界面回归
scripts/           构建标识与 IPA 体积报告
.github/workflows/ IPA 归档与 Debug/Release 测试
```

## 版本与构建产物

版本采用 `x.y.z`：大型跨版本更新递增 `x`，功能更新递增 `y`，问题修复递增 `z`；递增高位后，低位归零。

[GitHub Actions](.github/workflows/build-unsigned-ipa.yml) 在相关代码推送到 `main` 或 `codex/**` 后自动运行，也可手动触发。工作流构建未签名 IPA，执行 Debug/Release 测试，并核对主程序与 dSYM 的 UUID。

| 位置 | 命名规则 |
| --- | --- |
| App 关于页 | `v2.1.4` |
| Actions 构建标识 | `v2.1.4(构建号)`，构建号取实际工作流运行编号 |
| Actions IPA 文件 | `Yomink-v2.1.4(构建号)-unsigned.ipa` |
| Actions 产物 | `Yomink-unsigned-ipa-v2.1.4(构建号)`；符号包与测试截图同样带版本和构建号 |
| 正式 Release 标题与标签 | `v2.1.4` |
| 正式 Release 附件 | `Yomink-v2.1.4-unsigned.ipa`，不加构建号 |

Actions 的 IPA 与测试截图保留 14 天，符号包和体积报告保留 90 天。正式 Release 附件从通过构建及测试的同一提交产物直接重命名发布；App 内部仍保留实际构建号供开发核对。

本项目采用 [MIT 协议](LICENSE)，仅涵盖项目作者拥有版权的代码与资源。
