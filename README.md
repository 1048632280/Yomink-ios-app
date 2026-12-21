# Yomink

<p align="center">
  <img src="Yomink/App/Assets.xcassets/AppIcon.appiconset/icon-1024-light.png" width="96" alt="Yomink 图标">
</p>

Yomink 是一款 iOS 纯本地 TXT 阅读器，支持离线导入、整理、阅读、搜索与导出。没有书源、广告、追踪或云同步服务。

**正式版：[v2.3.0](https://github.com/1048632280/Yomink-ios-app/releases/tag/v2.3.0)** · **[下载 IPA](https://github.com/1048632280/Yomink-ios-app/releases/download/v2.3.0/Yomink-v2.3.0-unsigned.ipa)** · [构建与测试](https://github.com/1048632280/Yomink-ios-app/actions/workflows/build-unsigned-ipa.yml)

> [!NOTE]
> 支持 iOS 15.5 及以上版本。IPA 未签名，安装前需自行签名。

## Features

- **导入与导出**　从“文件”或其他 App 导入 TXT，支持文件夹批量导入、重复检测和进度查看。可单本或批量导出 TXT，导出内容仅含正文。
- **文本处理**　支持 UTF-8、UTF-16、GB18030、Big5 等编码，自动识别章节，为没有标题的长文分章。
- **书架整理**　在列表和网格间切换，用分组、标签、收藏和置顶整理书籍。支持中文及拼音搜索，也可从书架随机抽书。
- **封面样式**　经典、淡彩和雅韵三种封面均在本机绘制。雅韵提供 18 款底纹，搭配日月、飞鸟等点缀，修改书名后保留原有搭配。
- **阅读与排版**　支持平移、仿真翻页、连续滚动和自动阅读。可调整字体、行段距、页边距、主题和九宫格翻页区域。
- **定位与过滤**　自动保存阅读进度，支持阅读足迹、书签、目录搜索和正文搜索。可为单本书设置文本删除或替换规则，保留原文。
- **阅读统计**　查看阅读时长、阅读天数和书籍排行，按月历、近 7 天或近 30 天回顾阅读记录。统计默认开启，可随时关闭或清空，不影响书籍、进度和足迹。
- **本地存储**　书籍和阅读记录均保存在设备上。可查看存储占用，删除书架中的书籍会清理 App 内的正文副本，保留外部原文件。

## 致谢与许可

部分阅读界面和交互设计借鉴了香色闺阁。Yomink 使用 [GRDB.swift](https://github.com/groue/GRDB.swift) 管理本地 SQLite 数据库。相关产品名称和权益归各自权利方所有。

本项目采用 [MIT 协议](LICENSE)，仅涵盖项目作者拥有版权的代码与资源。
