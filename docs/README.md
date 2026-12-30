# Glance 文档与物料地图

本目录存放 Glance 的架构约定、开发手册、决策记录（ADR）、实机调试病例与已结案专题归档。

## 一、现役核心文档（改代码前先看）

| 文档 | 用途 |
|---|---|
| [../CHANGELOG.md](../CHANGELOG.md) | 版本演进与未发版开发分支改动 |
| [design-tokens.md](design-tokens.md) · [JSON](design-tokens.json) · [CSS](design-tokens.css) · [1:1 仿真演示台](design-tokens-specimen.html) | 1:1 源码级视觉与动效设计 Token 规范（文档表 + JSON + CSS 变量 + 实景交互标本演示台，覆盖切换器、程序坞、废纸篓/气泡菜单、工作台与快捷设置） |
| [architecture.md](architecture.md) | 模块职责划分、依赖方向与 `GlanceCore` 边界约定（由 `Tools/check-architecture.swift` 强校验） |
| [开发手册-面板与窗口生命期.md](开发手册-面板与窗口生命期.md) | 面板生命期、异步代数门禁、`CATransaction.flush()` 与防残帧 Code Review 5 条红线 |
| [预览托盘-铁律.md](预览托盘-铁律.md) | 预览托盘（卡片行 / 芯片 / `.clear` 玻璃 / 落位）11 条铁律 |
| [debugging.md](debugging.md) | 实机调试工具用法、窗口自截口径与完整事故病例库（#1–#21） |
| [live-preview-设计.md](live-preview-设计.md) | 实时流预览（ScreenCaptureKit）施工契约与 16 条实机病例 |
| [存量面清单.md](存量面清单.md) | 改新功能前后的全量回归自检清单 |
| [tasks.md](tasks.md) | 研发任务台账与历史里程碑决策细节 |
| [roadmap.md](roadmap.md) | 免费期体验打磨清单、Pro 付费能力储备与商业化边界备忘 |
| [free-polish-spec.md](free-polish-spec.md) | 免费期底座打磨（M1–M4）需求清单、开发任务书与验收台账 |

## 二、目录分类说明

- **`docs/adr/`**：架构与行为硬边界决策（`0001`–`0018`），提新方案前先核对是否触及既有硬边界。
- **`docs/patterns/`**：可复用的交互/系统能力工程模式沉淀：
  - [拖拽源浮窗.md](patterns/拖拽源浮窗.md)（贴身跟随系统设置窗的 Finder 同款 App 拖拽浮层模式）
- **`docs/archive/`**：已结案的一次性阶段排查与验收档案（历史留痕，平时无需翻阅）：
  - `白光排查记录.md` · `排查-托盘卡片要点两次.md` · `掉帧排查-现状.md` · `验收-未启动环黑白名单.md` · `托盘与环-两条独立的比例.md`
- **保留在 `docs/` 顶层的源码引用专题**：[架构-领域与基础设施.md](架构-领域与基础设施.md)、[重构清单.md](重构清单.md)、[量尺代价表.md](量尺代价表.md)、[手势-输入源-IOHID-可行性.md](手势-输入源-IOHID-可行性.md)（已被源码注释或 ADR 直接引用，保持原路径不变）。
- **本地资产（`.gitignore`，不进远端）**：
  - `../design/`：HTML 交互实验台、Icon 裁切脚本、`v4/` 设计稿与规范（源码注释仍有路径引用，仅保留在本机参照）。
  - `../AGENTS.md` / `../CONTEXT.md`：本地编码协作规矩与领域词表。
