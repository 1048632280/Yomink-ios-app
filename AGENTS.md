# 项目协作规范

## 文件处理

- 所有文件读写使用 UTF-8 编码，修改文件时不要改变原有编码。
- 执行本地 shell 命令默认使用 PowerShell 7。
- 代码注释使用中文。

## 代码逻辑与编码哲学规范

以下原则用于指导代码设计、实现演进与依赖使用，防止过度设计、代码腐化与临时拼凑。

### 一、演进与变更原则

#### 1. 不保留向后兼容，直接清理废弃路径

> Do not preserve backward compatibility. Remove obsolete paths instead of adding compatibility layers, fallbacks, or migrations.

- 核心要求：需求或设计变更时，直接移除旧路径并同步更新调用方，保持代码库中只有一套干净的当前逻辑。
- 避免做法：为了“稳妥”而保留废弃函数、增加兼容层（compatibility layers）、编写兜底回退逻辑（fallbacks）或冗余的迁移代码。

#### 2. 渐进式分层演进

> Grow the system in layers. Start from the smallest version that works end to end, and add each new capability on top of a product that already works. Never trade a working product for unfinished complexity.

- 核心要求：从能够端到端跑通的最小可用版本起步，在已经能正常工作的产品之上逐层叠加新能力。
- 避免做法：一次性铺开过大范围的重构或特性开发，导致系统长时间处于无法运行、半成品的复杂状态。

### 二、设计与实现原则

#### 3. 极简实现（YAGNI）

> Choose the simplest implementation that fully meets the current requirements. Avoid speculative abstractions, configuration, and indirection.

- 核心要求：选择能够完全满足当前需求的最简方案，降低代码的阅读与维护成本。
- 避免做法：为假想的未来需求提前编写猜测性抽象（speculative abstractions）、多余的配置项和不必要的间接封装层（indirection）。

#### 4. 模块化与关注点分离

> Keep components modular and concerns clearly separated.

- 核心要求：保持组件职责单一、边界清晰，不同关注点的逻辑相互解耦，便于独立理解、测试与替换。

#### 5. 长期主义的架构决策

> Make architectural decisions for the long term. Do not accept a stopgap that only works for now and is meant to be replaced later.

- 核心要求：在涉及底层结构和模块边界的决策上着眼长远，一次做到位。
- 避免做法：接受“先凑合用、以后再重构”的临时权宜方案（stopgap）。

#### 如何平衡极简实现与长期架构

极简不等于敷衍。不在功能上做超前抽象，但在模块边界与底层设计上不打折扣：既不写多余的未来代码，也不留明知要返工的技术债。

### 三、依赖与复用原则

#### 6. 优先采用成熟可靠的外部库

> Prefer established, well-maintained libraries when they reduce overall complexity or improve reliability. Do not reimplement common functionality without a clear reason.

- 核心要求：当成熟、维护良好的第三方库能够降低整体复杂度或提升可靠性时，优先直接采用。
- 避免做法：在没有明确理由的情况下，重复造轮子去实现通用基础功能。

#### 7. 优先挖掘项目现有依赖

> Lean on the dependencies already in the project before writing your own implementation or adding packages. Do not assume a library lacks a capability without checking its documentation and types.

- 核心要求：在自己手写实现或引入新包之前，先充分检查和利用项目已有的依赖。
- 避免做法：未查阅文档或类型定义就主观臆断现有库不支持某项能力，导致重复实现或依赖膨胀。

## 版本与交付规则

- 版本采用 `x.y.z`：`x` 表示大型跨版本更新，`y` 表示功能更新，`z` 表示 bug 修复；增加高位时低位归零。
- 每次正式发布迭代一次版本号；同一待发布版本内的开发、测试和返工共用版本号，通过构建号区分。单次改动、提交、推送、构建失败或测试失败均不单独递增版本号；混合更新按本次发布包含的最高变更级别递增。
- 目标版本在发布候选包构建前确定并写入项目，Actions 中带版本号的产物仅表示该版本的候选构建，不表示已正式发布。构建、测试及用户验收通过后，才按用户发布指令创建版本标签和正式 Release；返工继续使用同一目标版本。
- 发布版本时，App 版本、Git 标签 `vX.Y.Z` 与 Actions 产物中的版本必须一致。
- Actions 的 IPA 文件名、产物名称、符号包及测试截图产物带版本和实际构建号，例如 `Yomink-v2.0.0(400)-unsigned.ipa`；`CFBundleVersion` 使用该工作流的实际运行编号，不写死。Debug/Release 测试与正式归档使用相同构建号。新一次工作流运行产生新构建号；直接重跑同一次运行时编号不变，使用工作流重试次数（`GITHUB_RUN_ATTEMPT`）区分重试记录，不因此递增 App 版本号。
- GitHub 正式 Release 的标题和标签只用 `vX.Y.Z`，发布附件只带版本号，例如 `Yomink-v2.0.0-unsigned.ipa`，不加构建号；附件必须来自同一提交已通过构建和测试的 Actions IPA，重命名不重新打包。
- 发布前核验 IPA 内版本号与构建号、构建提交与标签一致；README 同步正式版下载链接和实际功能。
- 关于页只显示 `vX.Y.Z`，不显示构建号。
- 用户明确暂缓版本发布时，保留现有版本与构建配置，不创建或推送版本标签；待用户确认准备发布后，再统一确定目标版本并构建验收，不能为发布重命名附件而另行修改或重新打包已验收的 IPA。
- 修复完成后按用户授权提交推送；推送后不主动追踪 Actions，除非用户明确要求查看。
