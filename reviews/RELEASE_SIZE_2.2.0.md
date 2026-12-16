# 2.2.0 Release 体积优化实测

## 最终决定

保留 AboutAppIcon 精准缩图和 App Target Release 的 `ASSETCATALOG_COMPILER_OPTIMIZATION = space`。项目级优化与 ThinLTO 的提议经过独立归档对照，没有减少可执行文件或代码段，不合入主分支。不追加 Swift 编译器私有或实验参数。

AppIcon、设备支持、背景纹理、滑块、反射元数据和 GRDB 依赖保持原样；业务 Swift 代码没有修改。目标版本仍为 2.2.0 开发版，未创建正式发布。

## 对照口径与结果

使用 Xcode 16.4（16F6）、iOS 18.5 SDK、arm64 未签名 Release 归档；依赖锁定 GRDB 7.10.0。基线代码为 `b075e2a`，资源优化为 `a232bac`。实验分支由资源提交派生，两个配置各使用独立 DerivedData 重新归档。

| 方案 | IPA 字节 | 可执行文件字节 | __TEXT.__text 字节 |
| --- | ---: | ---: | ---: |
| 基线 | 3008078 | 6720944 | 4803900 |
| About 缩图 + space | 2990910 | 6720944 | 4803900 |
| 再补项目级 -Osize / GCC s | 2990909 | 6720944 | 4803900 |
| 再设 LLVM_LTO = YES_THIN | 2990906 | 6720944 | 4803900 |

- 第一刀 IPA 减少 **17,168 字节（16.77 KiB，约 0.57%）**。可执行文件大小、UUID、代码段哈希均与基线相同。
- `Assets.car` 未压缩大小从 276,464 增至 282,768 字节；ZIP 压缩后从 217,099 降至 199,931 字节。因此不声称 Assets.car 减半，也不声称安装占用下降。
- 两组编译配置实验的可执行文件、代码段大小完全相同，代码段 SHA-256 也相同。IPA 的数个字节差异来自产物内容和压缩的微小波动，不作为优化收益。实验构建号为独立工作流的实际运行号 1，主线资源构建号为 525；比较重点为可执行文件、代码段和资源数据。
- 两组归档耗时分别为 157 秒和 147 秒，只有一次样本，不能据此推断 ThinLTO 提速。

## 资源调整

关于页固定显示 88 × 88pt。原 imageset 的两张 1024px RGB 图片与 AppIcon 原图相同；从各自浅深原图通过 Lanczos 生成 176px（2x）和 264px（3x）四张 PNG，并分别声明 scale 与 dark appearance，删除旧 imageset 原图。AppIcon 内的原图不变。

四张 PNG 合计 41,118 字节，原两张合计 82,076 字节。按每像素四字节估算，单个 3x 图的像素缓冲约 272 KiB，1024px 图约 4 MiB；这是理论像素缓冲比较，不是 Instruments 实测常驻内存。

## 编译参数核查

- 基线 App Swift 命令已经使用 `-Osize`，Clang 链接命令已为 `-Os`。
- 两组实验中 GRDB 的实际 Swift 命令均为 `-O`；项目 Release 的 `SWIFT_OPTIMIZATION_LEVEL` 未覆盖 Swift Package 目标。
- ThinLTO 实验的有效设置输出确实包含 `LLVM_LTO = YES_THIN`，但 App 与 GRDB 的 Swift 编译命令没有 `-lto=llvm-thin` 等 Swift LTO 参数，最终代码段与无该设置的实验逐字节一致。不能把设置存在解释为 Swift LTO 已生效，也不声称已验证真正 Swift LTO 的性能或兼容性。
- 两组实验均通过 App/dSYM UUID 一致性核验和 `atos` 地址抽样，抽样为 AppDelegate 的编译器生成 getter。此抽样不等同于所有崩溃栈与源码行的完整验证。

## Actions 证据

- [基线归档与完整回归](https://github.com/1048632280/Yomink-ios-app/actions/runs/49800222053)：构建号 524。
- [资源优化归档与完整回归](https://github.com/1048632280/Yomink-ios-app/actions/runs/49847125726)：构建号 525；IPA 与 dSYM 核验成功，Debug / Release 各 406 项测试全部通过，0 失败（包括关于页界面回归）。
- [两组编译参数独立实验](https://github.com/1048632280/Yomink-ios-app/actions/runs/49847446811)：归档和符号检查成功；报告包含两份 size.json、实际构建设置、完整归档日志、耗时和符号化抽样。实验仅作归档对照，没有运行单测；其配置不进入最终主线。

正式工作流没有关闭 LTO、跳过测试或降低优化级别；最终产品沿用原有编译配置，仅增加资源空间优化。
