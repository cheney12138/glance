# Glance 高自由度窗口分屏与排窗系统（Stage Tiling）技术可行性与架构设计

> 状态：工程评估与架构定稿草案（2026-12-24）  
> 目标平台：macOS 14（Sonoma）– macOS 26（Tahoe）  
> 对齐基线：ADR-0001（语境屏锁定）、ADR-0002（私有 API 圈禁与降级）、ADR-0005（系统热键偏好接管与四重恢复）、ADR-0008（候选集永不跨屏）、ADR-0018（Dock 模块硬隔离与原生 Exposé 硬边界）、`docs/architecture.md`、`docs/手势-输入源-IOHID-可行性.md`

---

## 执行摘要

在**不破 SIP、不注入 `Dock.app` / `WindowServer`、不破坏 Glance 既有 `Panel/` 与 `Dock/` 硬隔离**的前提下，Windows 级高自由度排窗体验（上滑接管调度中心 + 拖窗顶边 Snap Bar / 自由网格 + Snap Assist 连环补位 + 活体共享分割线联动）在 macOS 14–26 上**完全可行，但必须对平台硬限制做诚实的体感分层与降级设计**：

| 能力 | 工程结论 | 关键路线 | 核心诚实取舍 |
| :--- | :--- | :--- | :--- |
| **1. 三/四指上滑接管调度中心** | ✅ 高可行 | **偏好接管 + 四重恢复守卫 + 复用 `--multitouch-helper` 原始 `GMT1` 触控流**（放弃 `CGEventTap` 吞 `CGEventType(29)`） | 依赖 `MultitouchSupport` 私有帧布局与用户偏好写入；默认 opt-in；保留 `⌃↑`/`⌥F3` 原生逃生口 |
| **2. 桌面实时识别「拖窗」** | ✅ 高可行 | **`.listenOnly` 监听 + 过死区后单次 `CGWindowList` 窗口原点位移差分快路径**（零主线程 AX 轮询） | 与 Custom CSD（Electron/Chrome/VS Code/Ghostty）100% 兼容；拖拽态天然抑制 `DockEdgeSensor` |
| **3. 活体共享分割线** | ⚠️ 需分层 | 默认 **120Hz 纯本地液态玻璃轮廓预览 + 松手并发按 PID 批量 AX 提交 + 60ms 二次回读校准**；可选低频「实时跟随」实验档 | 跨进程 AX 单窗 5–30ms（重 Electron/IDE 50–300ms），无法做到全应用真 120Hz 同步像素重排 |
| **4. Snap Assist 与 Snap Group** | ✅ 高可行 | **`CGWindowID` + `displayUUID`（可选 `spaceID`）** 纯事件驱动生命周期，派生式浮层杜绝幽灵分割线 | App 重启或最小化还原偶发更换 `CGWindowID`，通过按槽位降级/解散自愈 |
| **5. `GlanceCore` 纯核与隔离** | ✅ 高可行 | 新增 `GlanceCore/Stage/` 与 `Sources/Glance/Stage/`，手势接管/探针放 `Trigger/`，在 `App/InteractionArbiter` 协调 | 零破坏 `Panel/` 与 `Dock/` 既有代码；`check-architecture.swift` 新增双向禁引守卫 |

---

## 0. 代码库实勘基线（已核查可复用资产）

本设计严格建立在 Glance 现有代码与实测病例之上，避免重复造轮子或重踩历史事故：

| 现有模块/文件 | 已核查能力与关键约束 | 本方案复用方式 |
| :--- | :--- | :--- |
| `Sources/Glance/Focus/WindowFocuser.swift` | 唯一允许出现私有 SkyLight / SLPS / `_AXUIElementGetWindow` 的 ADR-0002 圈禁区；已实现 `moveBatch(pid:requests:)`（专用 `.userInteractive` 串行 `moveQueue`、按 PID 批量扫 `kAXWindowsAttribute`、60s/64 项 `axElementCache`、包裹 `AXEnhancedUserInterface` 开关、**`setSize → setPosition → setSize`**、60ms 单次异步回读校准、`reconcileAchievedOrigin` / `hasConverged`、自家 PID 禁走后台 AX 防死锁）；提供 `anyWindowHasLiveSpace` / `isActiveSpaceFullscreen` / `anyWindowOnFullscreenSpace` / `unminimize(window:)` / `focus(window:)` | 排窗批量提交、`minSize` 校准、单窗落焦、单窗取消最小化、Space 态判断全部收口至此 |
| `Sources/Glance/Trigger/MultitouchHelperMain.swift` & `MultitouchHelperClient.swift` | 无头子进程 `--multitouch-helper` 隔离 `MultitouchSupport.framework`（防 `MTDeviceStop` 卡死，见 2026-10-09 病例）；通过 `GMT1` 二进制协议向主进程输出每指 `TapRound.Contact`（`id` / `normalized` / `absolute` / `size` / `majorAxis` / `state`）及 2s 心跳；含 `kqueue EVFILT_PROC` + `STDIN EOF` 双重父进程死亡守卫与 `<50ms` `SIGKILL` 热重启 | 直接复用同一条 `GMT1` 触控帧流识别三/四指上滑位移 `dy` 与跟手进度，**零新增私有框架加载** |
| `Sources/Glance/Trigger/ThreeFingerTap.swift` | 已实测主机开启 `TrackpadThreeFingerDrag = 1`；`helperClient.onFrame` 已在主进程就绪 | 共享设备级触控流分发；自动依据 `TrackpadThreeFingerDrag` 切换 3 指 / 4 指上滑策略 |
| `Sources/Glance/Trigger/NativeDockTakeover.swift` & `NativeHotkeyGuards.swift` | 完整的偏好快照持久化 + `~/Library/Application Support/Glance/dock-takeover.marker` 脏标记 + 四重恢复守卫（`willTerminate` / `NSSetUncaughtExceptionHandler` / `DispatchSource.makeSignalSource([SIGTERM, SIGINT, SIGHUP, SIGTRAP])` / 启动脏标记自愈）+ 非阻塞 `emergencyRestoreOnCrash()`（`lock.try()` 防死锁）+ `suppressRestoreForSelfRelaunch` | 手势偏好接管严格复用同一套四重守卫与快路径范式，统一收口在 `Trigger/` |
| `Sources/Glance/Trigger/NativeDockGuard.swift` | `.defaultTap` 边缘推入钳制（`left/right/bottom`）+ `.listenOnly` 键盘观察 `⌥⌘D` 与 `⌃↑`/`⌃↓`/`F3` + `notifySystemGesture(reason:)` 调度中心盯防 | Stage 逃生口触发原生 Mission Control 时主动调用 `notifySystemGesture`，防 Dock 守卫误判 |
| `Sources/Glance/Trigger/DockEdgeSensor.swift` | 全局/本地 `.mouseMoved`（主线程直调 `MainActor.assumeIsolated`）+ `DockTriggerMachine` 已接收 `mouseButtonsPressed: NSEvent.pressedMouseButtons != 0` + `ignoredDisplayID` + `isSuppressed` | 拖窗期天然阻断边缘 Dock 误弹；Stage 交互浮层打开期间通过 `isDockEdgeSuppressed` 互斥 |
| `Sources/Glance/Dock/DockWindowReserveGuard.swift` | 订阅共享 `FrontmostAXHub`（单 `AXObserver`）、`axQueue` 后台串行、80ms 防抖、0.12s AX 超时、`refusedRepeatWindow = 0.8s` / `attempts >= 2` 抗拒退避、`suppressWindowsDuringExternalMove(_:duration:)` | Stage 批量提交与共享分割线落窗前调用抑制作废钩子，防常驻 Dock 避让守卫与排窗器抢窗 |
| `Sources/Glance/App/InteractionArbiter.swift` | 统一收口 `Panel` / `Dock` / `DockEdgeSensor` / `HotkeyTapCenter` / `MoveFocusedWindowToNextScreen` / `FocusReturnOnWindowClose` 的互斥与活跃态 | 作为唯一跨子系统协调口接入 `StageController` 与 `StageGestureTakeover` |
| `Sources/Glance/Inventory/FrontmostAXHub.swift` & `AXWindowList.swift` | 全系统最多 1 个 `AXObserver`（绑定前台非自身 PID）；后台 `axSetupQueue` 挂载；支持 `kAXUIElementDestroyedNotification`；`AXWindowList` 已记录 530–548ms 慢 AX 超时病例并将枚举超时压到 0.15s | 复用窗口销毁/移动通知驱动 Snap Group 生命周期；严禁在主线程或无超时处扫 `kAXWindowsAttribute` |
| `Packages/GlanceCore/Sources/GlanceCore/ScreenMovePolicy.swift` | `snapTolerance = 12`、`reconcileAchievedOrigin`、`hasConverged`，并固化 DataGrip 病例（请求 `1728×1084` → 实得 `1752×1084`，最小宽溢出 24pt） | Stage 溢出策略与不动点收敛判据直接复用 |

> 附：`docs/手势-输入源-IOHID-可行性.md` 已于 2026-10-14 实测证伪了「IOHID 非 seize 共享读厂商页多点报点」（4 个厂商页接口 8s 合计 0 包），因此本文不再重走 IOHID 方案。

---

## 1. 原生三/四指上滑调度中心拦截方案对比与选型

> 目标：用户三指或四指上滑时，**不弹系统原生 Mission Control**，而是呼出 Glance 的「自由画布编辑器 & 排窗台」（仅覆盖语境屏，左侧副屏不动）。

### 1.1 两条技术路线硬核对比

| 维度 | 路线 A：`CGEventTap` 截获 `CGEventType(29)` (DockSwipe) | 路线 B（推荐）：**偏好接管 + 四重恢复守卫 + 复用 `--multitouch-helper` 原始坐标追踪** |
| :--- | :--- | :--- |
| **私有/未公开依赖面** | 依赖未公开事件编号 `29` 及内部 `CGEventField`（如阶段/手势类型/位移字段号 `110`/`119`/`123`/`124`/`132` 等），不同 macOS 主版本字段偏移与符号常变 | 复用 Glance 已经生产验证并进程隔离的 `MultitouchSupport`（`--multitouch-helper` + `GMT1`）+ 标准 `CFPreferences` 系统偏好域 |
| **先发拦截可靠性** | **结构性漏招**。与 ADR-0005 中 v1.12 吞 `⌘Tab` 失败模式完全同构：一旦主 RunLoop 忙引发 `tapDisabledByTimeout`，那一帧 DockSwipe 直接透传给 `Dock.app`，用户会看到“滑着滑着弹回原生调度中心” | **从源头关闭原生触发**。`Dock.app` 根本不响应上滑手势，不存在竞态漏招与闪烁 |
| **120Hz 跟手可行性** | 受限于合成后的 DockSwipe 阶段离散化（Began/Changed/Ended），且若tap挂在主线程会放大输入延迟；另外部分外接触控板与系统平滑惯性耦合较强 | `GMT1` 二进制帧流**直接携带每根手指的 `identifier`、`normalized (x, y)`、`state`、`timestamp`**，实测触控板原生 60–120Hz 推送，可在 `GlanceCore` 纯状态机里实时计算多指质心位移 `dy` 与瞬时速度 `vy`，支撑**真跟手阻尼展开进度 `progress ∈ [0, 1]`** |
| **与「三指拖移」兼容性** | 必须自行在未知字段里猜手势指型与拖移冲突，极易误吞拖窗/选字 | 可直接读取 `TrackpadThreeFingerDrag` 偏好，**开启时自动将 Stage 上滑切换/限定为四指上滑**，零误吞拖窗与选字 |
| **对常开 HID tap 的影响** | 需新增常开 `.defaultTap`（含未公开事件掩码），增加输入法/窗口事件卡顿与辅助功能失效面 | **零新增 destructive `CGEventTap`**，完全符合 ADR-0005 纪律 |
| **Crash / 强杀恢复风险** | 进程挂掉后无需恢复偏好（仅优势点） | 系统偏好跨进程退出持久化，需四重恢复守卫 + 脏标记 + 独立应急 CLI；`SIGKILL` 极端场景下需等下次启动自愈或执行应急脚本 |
| **macOS 14–26 演进韧性** | `CGEventType(29)` 内部字段在 macOS 15/26 已有变更史且无文档保证 | 偏好键稳定多年（自 macOS 10.7 沿用至今）；`MultitouchSupport` 已隔离于独立子进程并具备故障热重启与降级 |

**选型结论：采用路线 B（偏好接管 + 四重恢复守卫 + 复用 `--multitouch-helper` 原始坐标追踪）。**  
路线 A 仅作为「极端情况下 `MultitouchSupport` 失效且用户不愿关闭偏好」的**历史对照项，不予落地**。同时注意，现有代码库中零处引用 `CGEventType(29)` 或 `DockSwipe`，没有沉没成本。

### 1.2 偏好键清单、双域同步与「三指拖移」自动适配

在 macOS 上，触控板手势开关同时分布于**内建触控板域**、**蓝牙 Magic Trackpad 域**与**Dock 域**（缺任一域会导致“内建屏好了，外接妙控板还在弹调度中心”）：

| 偏好域（`CFPreferences` Domain） | 键名 | 类型 | 作用与接管值 |
| :--- | :--- | :--- | :--- |
| `com.apple.AppleMultitouchTrackpad` | `TrackpadThreeFingerVertSwipeGesture` | `Int` | 三指垂直轻扫（`2` = 调度中心/App Exposé，`0` = 关闭） |
| `com.apple.AppleMultitouchTrackpad` | `TrackpadFourFingerVertSwipeGesture` | `Int` | 四指垂直轻扫（`2` = 调度中心/App Exposé，`0` = 关闭） |
| `com.apple.driver.AppleBluetoothMultitouch.trackpad` | 同上两键 | `Int` | 外接蓝牙 Magic Trackpad 对应开关，必须镜像读写 |
| `com.apple.dock` | `showMissionControlGestureEnabled` | `Bool` | Dock 总闸（`false` = 关闭触控板拉起调度中心） |

**「三指拖拽」冲突自动适配策略（启动 + 系统设置变更时重读）：**
1. 同时读取两域的 `TrackpadThreeFingerDrag`（`Bool` / `Int == 1`）；
2. 若任一设备启用了三指拖拽（本机 2026-09-17 实测为 `1`）：
   - **绝不动 `TrackpadThreeFingerDrag`**，也不把三指上滑当作 Stage 触发（否则拖窗/选字直接废掉）；
   - 自动将 Stage 上滑目标指型设为 **4 指**，仅接管 `TrackpadFourFingerVertSwipeGesture` → `0` 与 `com.apple.dock.showMissionControlGestureEnabled` → `false`（在设置 UI 中明文提示「检测到已开启三指拖移，已自动适配为四指上滑」）。
3. 若未开启三指拖拽：允许用户选择接管「三指 / 四指 / 两者皆可」（仅写用户显式选中的指型键，严格保持**最小变更原则**）。
4. **生效与重载协同（关键细节）**：
   - `showMissionControlGestureEnabled` 属 `com.apple.dock`，变更后需通知 `Dock` 重载（实测仅 `CFPreferencesAppSynchronize` 不一定即时生效，必要时走 `/usr/bin/killall Dock`）。
   - **防双闪合并**：当 Glance 替代 Dock（`NativeDockTakeover`）与 Stage 手势接管同时启用时，将 `showMissionControlGestureEnabled` 纳入 `NativeDockTakeover` 的**同一份快照/同一次 `killall Dock` 批次**中应用与校验，杜绝启动时连续两次 `killall Dock` 闪烁菜单栏。
   - **默认关闭（opt-in）**：严守 ADR-0005 / ADR-0018 纪律，新开关 `stage.takeoverMissionControlSwipe` 出厂默认为 `false`，未开启时不触碰任何系统偏好键。

### 1.3 四重退出恢复守卫与崩溃保障

完全复刻 `NativeDockTakeover` + `NativeHotkeyGuards` 的成熟体系，新增 `Trigger/NativeGestureTakeover.swift` 与纯核计划 `GlanceCore/Stage/StageGestureTakeoverPlan.swift`：

1. **接管前快照**：将上述 3 个域的原始值（精确区分 `nil` 未设置 vs 显式 `0`/`2`/`false`/`true`）写入 `UserDefaults.standard` 的 `Keys.stageSavedGestureSnapshot`，并原子写入脏标记 `~/Library/Application Support/Glance/stage-gesture-takeover.marker`。
2. **正常退出**：`NSApplication.willTerminateNotification` 调用 `restoreIfNeeded()`（`waitForExit: true`）。
3. **信号退出**：在 `NativeHotkeyGuards.install()` 现有的 `[SIGTERM, SIGINT, SIGHUP, SIGTRAP]` GCD `DispatchSourceSignal` 处理器里追加 `NativeGestureTakeover.restoreIfNeeded()`（与 `NativeHotkeys.restoreAll()`、`NativeDockTakeover.restoreIfNeeded()` 同队列串行、确保退出前完成落盘）。
4. **未捕获异常崩溃**：`emergencyRestoreAfterException` 中调用非阻塞 `NativeGestureTakeover.emergencyRestoreOnCrash()`（采用 `lock.try()`，若恰好崩在持锁中则走无锁硬恢复删除我们写过的键值或置回默认，绝不死锁）。
5. **启动脏标记自愈 + 应急 CLI**：启动检测到残留 `.marker`（上次被 `SIGKILL` 强杀）时自动按当前开关状态恢复或重同步；并提供独立脚本 `Tools/NativeGestures.swift restore` 作为人工救援通道。
6. **自重启交接**：沿用 `suppressRestoreForSelfRelaunch` 机制，避免 `--multitouch-helper` 触发的罕见自重启引发偏好抖动。
7. **原生逃生口**：保留系统 **`⌥F3` / `⌃↑` / `⌃↓` / `F3`** 原生调度中心快捷键**完全不接管**；当 `NativeDockGuard` 的 `keyTap` 观察到用户按下这些键时，Stage 浮层立刻退场让路，并沿用 `NativeDockGuard.notifySystemGesture(reason:)` 与 ADR-0018 约定——**Exposé 停留期间严禁 `killall Dock` 或强行压制原生 Dock**。

### 1.4 复用 `--multitouch-helper` 实时追踪垂直位移 `dy` 与 120Hz 跟手状态机

```mermaid
flowchart LR
    MT["--multitouch-helper\n(MultitouchSupport 进程隔离)"] -- "GMT1 二进制帧\n(id, norm.x/y, state, ts)" --> C["MultitouchHelperClient\n(glance.tap.helper.client)"]
    C --> D["ThreeFingerTap\n统一帧分发口"]
    D --> T["TapRound\n(既有 3/4 指轻点判卷)"]
    D --> S["StageSwipeDetector\n(GlanceCore 纯状态机)"]
    S -- "progress 0→1 / commit / cancel" --> SC["StageController\n(主线程 CA/SwiftUI 渲染)"]
```

- **按 `fingerId` 独立追踪（防包围盒误算）**：复用 `ThreeFingerTap.swift` 踩过的坑——绝不算多指包围盒，而是记录每根手指落板时的锚点 `anchorY[fingerId]`，每帧计算当前活跃目标指群（如 `count == 4` 或 `count == 3`）的**质心中位 `dy = median(curr.y - anchor.y)`**，天然免疫个别手指微抖或拇指误触边缘。
- **与 `TapRound` 轻点互斥判据**：
  - 起手判定：`abs(dy) >= 0.035` 且方向一致（`dy > 0` 为上滑，且 `abs(dy) >= 1.5 * abs(dx)` 过滤横扫切 Space），立即置 `swipeClaimed = true` 锁住本轮，同时通过闭包通知 `TapRound` 作废本轮轻点候选（避免「四指上滑顺带误开未启动环」）。
  - 实时进度映射：`progress = clamp((dy - 0.035) / 0.16, 0, 1)`，配合速度外推（`vy > 0.65 /s` 时即使位移未满阈值，抬手仍判定 `commit`）。
  - 渲染预算：帧回调在 `glance.tap.helper.client` 队列解码，通过**节流/DisplayLink 合帧**（最多每 VSync 1 次）推送给 `StageController`，只驱动**纯 GPU 合成的 `CALayer` / SwiftUI `opacity`、`scale`、`blur`**，确保 Mac 120Hz ProMotion 下端到端跟手零掉帧。
- **双设备隔离**：沿用 `deviceKey`（内建 vs 外接 Magic Trackpad）独立维护 `SwipeRoundState`，防止两块触控板同时接触串帧。
- **失活自愈**：直接受益于 `MultitouchHelperClient` 现有的心跳监控、`<50ms` `SIGKILL` 热重启与进程内回退机制。若 helper 连续崩溃降级且系统 `MultitouchSupport` 彻底无帧，Stage 自动提示用户「触控手势暂不可用，请使用快捷键（默认 `⌃⌥ Return`，对齐 UX 设计 `docs/stage-tiling-design.md`）打开排窗台」，核心能力**优雅降级**。

---

## 2. 桌面上实时识别「正在拖拽窗口」的低开销无卡顿方案

### 2.1 核心难题：为什么高频 AX 轮询会害死主线程

直接做法（每次 `leftMouseDragged` 调 `AXUIElementCopyElementAtPosition` 或扫 `kAXWindowsAttribute`）在 macOS 上有三个致命伤：
1. **Electron / Chrome / JetBrains 拖卡**：实测（`AXWindowList.swift` 2026-10-27 病例）慢 App 单次 AX 可达 `530–548ms`，在 `leftMouseDragged` 里同步调用会直接把指针拖成幻灯片甚至触发 `CGEventTap` 超时停用。
2. **自定义无标题栏窗口（CSD）误判**：VS Code、Arc、Ghostty、Slack、Linear、JetBrains 新 UI 的标题栏通常是 `AXGroup` / `AXWebArea` / 自绘按钮，根本不暴露标准 `AXTitleBar` 角色——仅靠 AX 元素角色会**漏判超过一半主力生产力工具**。
3. **文字拖选 / 文件拖拽混淆**：拖选网页文字、拖动 Finder 文件或画布里拖图形时，`leftMouseDragged` 也在高频触发。

### 2.2 推荐方案：三层漏斗 + 「CGWindowList 原点差分快路径」

采用**完全零空闲开销、零主线程 AX IPC** 的三层漏斗状态机（逻辑收口进 `GlanceCore.StageDragClassifier`）：

```mermaid
flowchart TD
    A["Idle (0 CPU)"] -- "leftMouseDown\n(被动 .listenOnly 监听)" --> B["记录 downPos、downTime\n记录当前最前 layer==0 窗口候选\n(CGWindowList 快照 <0.15ms)"]
    B -- "leftMouseUp" --> A
    B -- "leftMouseDragged\n且 hypot(dx,dy) ≥ 6pt" --> C{"L1: 极速几何差分\n(零 AX IPC!)"}
    C -- "仅查询目标 wid 当前 bounds\n(.optionIncludingWindow, ~0.08ms)" --> D{"origin 平移量 ≈ 鼠标位移\n且 width/height 变化 ≤ 1pt?"}
    D -- "否 (前 3 次拖拽采样\n仍不动 → 判为选字/拖文件)" --> E["DraggingOther\n本轮不再探测 (直到 mouseUp)"]
    D -- "是 (100% 实锤拖窗!)" --> F["DraggingWindow\n(后台一次性核验 standard/resizable)"]
    F --> G{"热区分类 (GlanceCore)"}
    G --> H["顶边 y ≤ visible.minY + 14pt\n→ 滑出 Snap Bar"]
    G --> I["左/右/四角边缘 ≤ 12pt\n→ 预览半屏/四分屏"]
    G --> J["按住 ⇧ (Shift)\n→ 呼出自由网格\n支持多格跨格合并"]
    F -- "leftMouseUp" --> K["并发 AX 落位 + 进入 Snap Assist"]
```

**为什么 L1 差分快路径极其可靠且廉价：**
- **`CGWindowListCopyWindowInfo([.optionIncludingWindow], wid)`** 是纯 WindowServer 内存快照，不进入目标 App 进程空间，实测耗时 **`0.05–0.15ms`**，哪怕 Chrome/IDEA 主线程卡死也能瞬间返回。
- **拖拽窗口的充要数学指纹**：
  - `|ΔwinOrigin.x - Δmouse.x| ≤ 4pt` 且 `|ΔwinOrigin.y - Δmouse.y| ≤ 4pt`（兼容 2× 缩放与低频合成抖动）；
  - `|ΔwinSize.width| ≤ 1pt` 且 `|ΔwinSize.height| ≤ 1pt`（与**拖边缩放窗口**彻底区分！拖左上角缩放时 `origin` 会变但 `size` 也必然变，绝不会误弹 Snap Bar）。
- **天然覆盖全部 CSD 窗口**：只要鼠标拖动让窗口在 WindowServer 里动起来了（无论拖的是原生 `NSTitlebar`、Electron 自绘区域、macOS Sequoia 的 `⌃⌘+拖拽` 还是 BetterTouchTool 移动），**`CGWindowList` 原点必动**；反之，拖选文字、拖图片、拖文件、画布内拖元素时，窗口自身 `origin` 纹丝不动，**3 次采样（~25ms 内）立即锁定 `.draggingOther`，本轮鼠标抬起前开销归零**！
- **单次确认后的轻探针（后台队列执行）**：一旦确认 `.draggingWindow`，仅在后台 `stageQueue` 发起**1 次**异步 AX 读（超时 `0.08s`）检查是否可缩放（`AXUIElementIsAttributeSettable(..., kAXSizeAttribute)`）以及是否标准窗（`subrole == kAXStandardWindowSubrole`），防止把固定尺寸小工具/弹窗错误拉伸铺满半屏。若 AX 超时，乐观允许移动但不强制缩放（优雅降级）。
- **防误判多窗叠加边界**：若 `leftMouseDown` 点中的是**非前台后台窗**（用户直接拖动后面的窗口），在 L1 取候选时不仅取 z 序第一扇，而是按 `(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements]))` 在 `downPos` 命中的最顶层 `layer == 0`、`ownerPID != ownPID` 且非系统壳窗口作为 `targetWID`（一次快照 ~0.2ms）。

### 2.3 顶边 Snap Bar、屏边吸附、按住 `⇧` 自由网格与边缘仲裁

| 触发条件（全部基于**语境屏 Quartz `visibleFrame` + 常驻 Dock 预留避让区**） | 行为与参数 | 误触防抖 |
| :--- | :--- | :--- |
| **拖窗触顶**：`mouse.y <= workArea.minY + 14pt` | 在该屏顶部居中丝滑滑出液态玻璃 **Snap Bar**（含预设 + 用户自定义版式缩略图）；拖出 `y > workArea.minY + 140pt` 或退出 Snap Bar 热区 + 180ms 宽限自动收回 | 需连续 60ms 停留在顶边触发带，快速划过不闪烁；**忽略右上角控制中心/菜单栏图标点击**（L1 已证明非拖窗） |
| **拖窗贴左 / 右 / 四角**：距对应 `workArea` 边 ≤ 12pt（角区为边长 80pt 正方形） | 实时渲染液态玻璃半屏 / 1/4 屏目标预览框，松手吸附落位 | 与 `ScreenMovePolicy.snapTolerance = 12` 保持单一语义口径 |
| **拖窗期间按住 `⇧`（Shift）** | 监听 `flagsChanged`（复用 `HotkeyTapCenter` 的只读 `.listenOnly` `flagsTap`，或本地 `.flagsChanged` 被动监听，**零吞键**）：按下 `⇧` 瞬间在**当前光标所在屏**展开当前自由网格分区（FancyZones 风格）；指针扫过多个相邻 Zone 时实时计算跨格合并外框并显示百分比徽标（如 `66% × 100%`）；松开 `⇧` 立即收起网格恢复自由拖拽 | **仅在 `.draggingWindow` 态下响应 `⇧`**，日常打字/选字按 `⇧` 零反应；跨屏拖窗时自动跟随光标切换目标屏并锁定目标屏的 `workArea` |
| **与 `DockEdgeSensor` 共存** | 拖窗期间 `NSEvent.pressedMouseButtons != 0`，`DockEdgeSensor` 传入 `DockTriggerMachine.edgeEntered(mouseButtonsPressed: true)` **天然抑制边缘 Dock 弹出**；同时 `InteractionArbiter.isDockEdgeSuppressed` 增加 `stageController.isInteractiveOverlayVisible`（Snap Bar / Snap Assist / 画布编辑器打开期间一律抑制 Dock 贴边唤起） | 零新冲突；若用户开启了**常驻 Dock**，Stage 的 `workArea` 直接扣除 `DockController` 提供的常驻条带厚度（复用 `MoveFocusedWindowToNextScreen.reservedVisibleFrameProvider` 同款注入钩子） |
| **与 `NativeDockGuard` 共存** | Stage Snap Bar 永远固定在**屏顶**（菜单栏正下方），而 `NativeDockGuard` 压制的是原生 Dock 停靠侧（`left` / `right` / `bottom`，见 `DockTakeoverPlan.parkedNativeOrientation`），**空间正交不抢边**；拖窗贴左/右边缘触发吸附时，若恰与原生 Dock 停靠边重合，`NativeDockGuard` 照常防原生 Dock 钻出，Stage 预览框紧贴 `workArea` 内缘 | 注意：`NativeDockGuard` 在 `clamp` 边缘时仍保持 `mouse.x` 位于该屏边缘内 1px，Stage 边缘吸附阈值设为 `12pt`，完全在钳制范围内正常触发 |

> **关键细节**：`top` 边缘吸附同时避开菜单栏！在 macOS 上，`NSScreen.visibleFrame` 的顶部已经扣除了菜单栏（刘海屏约 32–38pt，普通屏 24–25pt）。用户拖窗口标题栏触碰「屏顶」时，鼠标光标物理坐标常落在**菜单栏区域内**（`screenFrame.minY <= mouse.y <= visibleFrame.minY`）。因此 **Snap Bar 触发带必须按 `[screenFrame.minY, visibleFrame.minY + 14pt]` 计算**，而**窗口最终落位矩形严格夹紧在 `workArea`（扣除菜单栏与常驻 Dock 后）之内**。

---

## 3. 活体共享分割线（Live Shared Divider）的 AX 性能真相与最优手感设计

### 3.1 直面 macOS 平台真相（不可回避的 4 座大山）

在 Windows 上，DWM（桌面窗口管理器）在同一合成管线内同步更新两扇窗的客户区矩形，因此拖分割线能做到丝滑的 120Hz 同步缩放。macOS 上**没有任何公开 API 允许第三方进程批量原子重排其他 App 的窗口**，只能走跨进程 Accessibility（AX）IPC：

1. **跨进程 IPC 高延迟与抖动**：
   - 原生轻应用（Finder / Safari / Notes / TextEdit）：单窗 `setAXPosition` + `setAXSize` 约 **5–15ms**；
   - 中型 App / Chromium / Electron（Chrome / VS Code / Slack / Cursor / 微信）：单窗 **15–40ms**，主线程重渲染时尖峰可达 **80–300ms**；
   - 重型 JVM/IDE（IntelliJ IDEA / DataGrip）：窗口重排与内部 Swing/JCEF 布局耦合，单次 resize 可达 **30–120ms**（仓库实测 `AXWindowList` 已记录 530–548ms 超时病例）。
   - 如果在 120Hz（8.3ms 帧预算）里同步对 2–3 扇窗发 AX 写，**IPC 队列会瞬间积压 → 窗口橡皮筋式滞后追帧、光标抽搐、CPU 飙升、甚至 App 自身崩溃/卡死**。
2. **`AXEnhancedUserInterface` 隐形炸弹**：
   - Chrome / Electron 等应用在 `AXEnhancedUserInterface == true` 时会为每次 AX 设窗触发额外无障碍树重建与系统级缓动动画，拖拽体验灾难级卡顿。
   - **已有实证对策**：`WindowFocuser.swift` 的 `performMoveBatchOnMoveQueue` 已经在整批写入前读取 `AXEnhancedUserInterface`，若为 `true` 则临时设为 `false`，并在 60ms 复核 `defer` 时恢复原值——Stage 必须严格沿用！
3. **App 最小宽高硬限制与网格量化**：
   - **硬溢出真实病例**（`ScreenMovePolicy.swift` 2026-09-24）：请求 DataGrip `1728×1084`，它只肯给 **`1752×1084`**（硬最小宽溢出 24pt）；
   - **字符网格量化**：Terminal / Ghostty / iTerm2 会将尺寸吸附到整数字符格（导致相邻两窗之间出现 3–7pt 不齐的黑缝）；
   - **非可调尺寸或锁定比例窗**：部分工具窗、`AVPlayer` 或设置窗 `kAXSizeAttribute` 不可写或强制宽高比。
   - **缺失统一的 `kAXMinimumSizeAttribute`**：大量 App（尤其 Electron/Qt）不实现该属性，或返回值与真实拒绝值不符。
4. **`DockWindowReserveGuard` 抢窗打架与自身 PID 死锁**：
   - 批量调整分屏组窗口时会触发 `kAXWindowResizedNotification` / `kAXWindowMovedNotification`，若不提前通知 `DockWindowReserveGuard.suppressWindowsDuringExternalMove(wids, duration: 0.8)`，避让守卫可能在 80ms 后把刚摆好的窗又往回拽；
   - 若组内包含 Glance 自身窗口（如设置窗），后台队列对自身 PID 调 AX 会触发 HIServices 死锁（2026-12-22 病例），必须沿用 `WindowFocuser.moveBatch` 的主线程 `win.setFrame` 直通分支。

### 3.2 工程最优解：默认「120Hz 液态玻璃轮廓预览 + 松手并发齐发 + 二次校准」

把「用户拖动手柄时的视觉反馈」与「跨进程重排窗口的昂贵 IPC」彻底解耦：

```mermaid
sequenceDiagram
    participant U as 用户指针 (120Hz)
    participant O as StageOverlayWindow (本地 GPU)
    participant S as StageDividerSolver (GlanceCore)
    participant E as StageLayoutExecutor (按 PID 并发)
    participant W as 目标 App (AX IPC)

    U->>O: 按下共享分割线手柄
    Note over O: 冻结组内窗口快照 + 读取 minSize 缓存
    loop 拖拽中 (120Hz 零 AX IPC)
        U->>S: 传入指针坐标 delta
        S-->>O: 返回约束后各槽位目标矩形 + 阻尼状态 + 读数 (如 68% | 32%)
        O->>O: GPU 重绘液态玻璃边框/半透明轮廓 (≤1ms/帧)
    end
    U->>E: 松手 (mouseUp)
    E->>E: 通知 DockWindowReserveGuard 抑制本组 wid (0.8s)
    par 不同 PID 并行派发 (同 PID 严格串行)
        E->>W: PID-A: 关 AXEnhancedUI → setSize→setPosition→setSize
        E->>W: PID-B: 关 AXEnhancedUI → setSize→setPosition→setSize
    end
    Note over E: +60ms 共享异步复核 (不阻塞主线程)
    E->>W: 单次 readFrame 回读校验
    E->>E: 若 hasConverged 且实得 > 请求 ⇒ 学习更新该 wid minSize 缓存 + reconcileAchievedOrigin 纠偏
    E->>E: 恢复 AXEnhancedUI + 刷新分割线手柄坐标至真实接缝
```

**核心工程细节：**
1. **拖拽期 120Hz 纯本地反馈**：高亮受影响的 2–3 扇窗（支持 T 型布局同步联动）目标外框，使用与 Glance 同源的 `RingGlassSurface`（薄边 + 苹果蓝 `#0a84ff` 强调描边 + 微型百分比胶囊读数 `68% ｜ 32%`），触及某窗已学习 `minSize` 时施加**轻量弹性阻尼 + 琥珀色/高对比边线提示**（可配合 `HapticPolicy` 单次轻量触感反馈，绝不连震）。
2. **松手并发批量提交**：
   - 将受影响窗口按 **`pid` 分组**；**不同 PID 之间并发派发**（两扇不同 App 的窗总耗时 = `max(tA, tB)` 而非 `tA + tB`！），**同一 PID 内串行**（避免同一 App 内部两个并发 AX 写竞态或卡死）。
   - 单窗写入严格复用 `WindowFocuser.moveBatch` 的 **`setSize → setPosition → setSize`** 三段法，防止从窄改宽或靠右改左时因中间状态出界被系统夹回。
3. **动态 `minSize` 学习缓存（解决没有统一 `kAXMinimumSizeAttribute`）**：
   - 初次入组时异步尝试读 `kAXMinimumSizeAttribute`（存在则作为初始下界）；
   - 每次落位 60ms 复核时，若 `!reached` 且 `ScreenMovePolicy.hasConverged(first: f0, second: f1, tolerance: 1.5)`：
     - 说明窗口拒绝缩小到目标值，将 `max(cached, achieved)` 记入内存表 `learnedMinSize[wid]`（按 `bundleID` 附带弱参考下界，新开同 App 窗可复用，防下次再碰壁）；
     - 同步按 `ScreenMovePolicy.reconcileAchievedOrigin` 校准原点，并将真实接缝回写给 `StageDividerSolver` 重算手柄位置，**绝不把分割线悬在半空穿模进窗口里**！
4. **冲突回弹语义**：若用户把分割线强拉导致邻窗超出 `minSize` 且对侧也无法再让步（比如两扇 DataGrip 最小宽之和 > 屏宽），求解器自动钳制在最优合法解；若发生不可调和硬重叠，松手后保留各自贴边锚点并提示微型轻量气泡「窗口已达最小尺寸」，**绝不循环死拉（Anti-fighting）**。

### 3.3 三种分割线策略诚实对比（支持可选实验档）

| 策略 | 拖拽帧率 | 真实窗口滞后 | CPU / IPC 压力 | 推荐定位 |
| :--- | :--- | :--- | :--- | :--- |
| **策略 1：纯本地液态玻璃轮廓 + 松手并发提交** | 恒定 **120Hz** | 松手后 20–80ms 一次齐发落位 | 极低（拖拽期 0 IPC） | **默认正式方案**（兼顾全 App 稳健性与顶级手感） |
| **策略 2：低频节流「实时跟随」（Live Follow）** | 窗口本体 **15–30Hz**（33–66ms 节流） | 轻原生 App 可感跟手；Electron/IDE 易掉帧 | 中–高（需 `inFlight` 单飞闸门：上一拍未完直接丢帧） | **可选实验开关**（默认关）；运行期动态测得某窗滚动 AX RTT > **25ms** 或检测到 `AXEnhancedUserInterface` 时**自动优雅降级回策略 1 轮廓预览** |
| **策略 3：无节流 120Hz 实时 AX** | 实际退化为 5–20Hz 卡顿 | 严重积压排队、指针发木 | 极高，易拖死前台 App | **明确否决** |

> 即使在「策略 2」里，**手柄本体与百分比读数仍保持 120Hz 纯本地渲染**，且必须带「单飞闸门（In-Flight Coalescing）」——只向后台队列投递最新一帧目标位置，绝不堆积过时尺寸请求。

---

## 4. Snap Assist 与 Snap Group 生命周期管理

### 4.1 组身份键与数据模型

绝不靠脆弱的“窗口标题字符串”或“全局 Z 序下标”追踪布局组。每个布局组以**显示器 UUID 为锚点、窗口 ID 为成员身份**：

```text
StageGroup:
  id: UUID
  displayUUID: String            // CGDisplayCreateUUIDFromDisplayID → 稳定跨重启/拔插
  spaceID: UInt64?               // 可选，由 Focus/WindowFocuser (ADR-0002) 提供，符号缺失时为 nil
  workArea: CGRect               // 建组/最近校准时的 Quartz 可用区（扣除菜单栏与常驻 Dock）
  tree: StageSplitTree           // 纯 Swift BSP 切分树（含每条分割线比例与缝隙）
  members: [StageSlotID: StageGroupMember]
  isPausedForFullscreen: Bool    // 原生全屏 Space 暂停标志（不销毁组，退出全屏自动恢复）

StageGroupMember:
  wid: CGWindowID
  pid: pid_t
  bundleID: String
  expectedFrame: CGRect          // 最近一次提交并校准后的真实 Quartz frame
  learnedMinSize: CGSize?
```

**为何必须用 `displayUUID` 而非 `CGDirectDisplayID`**：拔插扩展坞、唤醒或重启后，`CGDirectDisplayID` 可能会在两块同型号外接屏之间互换，而 `CGDisplayCreateUUIDFromDisplayID` 返回的 CFUUID 在硬件级保持稳定。

### 4.2 零轮询事件驱动生命周期（绝不残留幽灵分割线）

**唯一不变量（Single Source of Truth）**：屏幕上所有活体共享分割线手柄窗口，**纯由 `StageGroupTracker` 当前活跃且未暂停的 `StageGroup` 状态实时派生**；任何组内成员数 `< 2`、显示器断开或所在 Space 不匹配时，对应分割线窗口必须同步 `orderOut`。

| 生命周期事件 | 感知渠道（零高频轮询） | 状态机处理动作 |
| :--- | :--- | :--- |
| **成员窗被关闭**（`⌘W` / 点 `×` / App 退出） | ① `FrontmostAXHub` 既有的 `kAXUIElementDestroyedNotification`；② `NSWorkspace.didTerminateApplicationNotification`；③ 每次任意 `leftMouseUp` 或 App 切换后执行**单次批量 `CGWindowListCopyWindowInfo([.optionIncludingWindow], memberWIDs)`**（实测 `<0.2ms`） | 若组内仍剩 ≥2 扇活窗：**保留组结构，将该槽位标为空槽**（可按配置自动提示 Snap Assist 或留白）或自动解散局部子分割；若有效成员 `< 2`：**立即解散整组并摘除所有分割线** |
| **用户手动把某窗拖出组外** | 被动 `.listenOnly` 监听 `leftMouseUp`（**仅在刚刚发生过拖拽且距上次 Stage 提交 >250ms 后**）→ 批量读该组 `wid` 的 `CGWindowList` `bounds`，与 `expectedFrame` 比较 | 偏离 > **`12pt`**（同 `ScreenMovePolicy.snapTolerance`）：将该窗从对应槽位摘除（`detach`），视为用户主动打破布局；若余下有效成员 `< 2`，立即解散组 |
| **用户手动缩放某窗边缘（未走 Stage 手柄）** | 同上 `mouseUp` 轻探针 | 若另一窗未受影响且不再共边（接缝偏移 > `12pt`），摘除该窗或刷新共享边；**严禁强行把用户刚拖好的窗弹回原样** |
| **成员窗被最小化 / `⌘H` 隐藏** | ① `NSWorkspace.didHideApplicationNotification`；② 前台切换 / `mouseUp` 时对失踪 `wid` 补做 1 次 `WindowFocuser.hasMinimizedWindow(ofPID:)`（独立 0.2s 超时）或 `WindowFocuser.anyWindowHasLiveSpace` | 隐藏/最小化窗立刻从当前活跃分割线参与集合移除；若剩余 ≥2 扇在屏窗则降级重建，否则暂时隐藏分割线（不抢焦点、不残留悬空线） |
| **切换虚拟桌面 Space / 进入原生全屏** | `NSWorkspace.activeSpaceDidChangeNotification` + `WindowFocuser.isActiveSpaceFullscreen()` + `DockFullscreenProbe.isScreenInFullscreen` | `spaceID` 不匹配或屏处于原生全屏 Space 时，置 `isPausedForFullscreen = true` 隐藏分割线；切回原 Space 时若 `wid` 与 `expectedFrame` 仍吻合则秒级恢复 |
| **拔插 / 旋转 / 改分辨率显示器** | `NSApplication.didChangeScreenParametersNotification` | 用 `displayUUID` 对账：① 显示器已断开 → 挂起或解散该屏组并**立即销毁其所有浮层窗口**；② 仅分辨率/Dock 厚度变化 → 按最新 `workArea` 比例重算并做一次安全校准（不强制抢未聚焦后台窗，除非用户确认） |
| **窗口换 `CGWindowID`（罕见 App 行为）** | 已知 `ThreeFingerTap` / `WindowFocuser` 病例：某些 App 从最小化还原会换新 `wid` | 仅靠 `CGWindowID` 匹配不到时优雅解散，宁可少一条分割线，绝不误绑同 App 的另一扇窗（防串窗） |

> **关键防误触**：若用户点击组内某扇窗**只是打字、滚动或切换标签页**（没有拖拽），不会触发 `bounds` 变更，分割线保持常驻且低存在感（默认极细 1–2pt 半透明发丝线或仅鼠标进入接缝 ±6pt 热区时浮现液态玻璃手柄）。

### 4.3 Snap Assist 连环智能补位状态机

- **触发时机**：用户通过拖窗贴边、Snap Bar、自由网格或快捷键将窗口 A 落位到当前屏**某局部槽位**（面积占比 < 90%），且该布局树存在至少 1 个**未填满的相邻空槽**。
- **候选集硬铁律（严守 ADR-0008）**：
  - 仅枚举**当前语境屏**内的可用窗口（复用 `WindowEnumerator.ownsByContextScreen` 与 `AXWindowList` 准入过滤）；
  - 显式排除已在本组占槽的 `wid` 及 Glance 自身窗；
  - 支持收录**本屏最小化窗口**（复用 `WindowEnumerator` 既有的 `includeMinimized: true` 能力，选中最小化窗时调用单窗 `WindowFocuser.unminimize(window:)` + `WindowFocuser.focus(window:)`，**绝不级联拉起同 App 其他窗**）。
- **呈现与连环交互**：
  - 浮层面板精准嵌入**主剩余空白槽**（若有多块空槽，按「面积最大且与刚落位窗相邻」优先，或依次顺次推进）；
  - 用户点击窗口 B → 异步落位 B 填入空槽（`expectedFrame` 写入组账）→ 立即单窗落焦 B → 若树中仍有空槽且候选集非空，自动移至下一空槽继续提示；全部填满或无候选时优雅退场并激活本组共享分割线。
- **零打扰退场**：点击空白区、`Esc`、切换 App、开始新的拖窗、或进入全屏 Space，Snap Assist **0ms 立即撤屏**，不抢任何键盘焦点（`nonactivatingPanel`）。

### 4.4 专注清场、两屏整屏互换与显式组唤起（UX 闭环能力可行性）

| 能力 | 实现路径（复用既有资产） | 平台限制与降级策略 |
| :--- | :--- | :--- |
| **专注清场 + `⌃⌥Z` 撤销** | ① 枚举仅限**当前语境屏**的普通在屏窗（严守 ADR-0008），严格排除副屏窗、`⌘H` 隐藏窗、原生全屏窗与已入槽窗，**严禁调用 `terminate`/`hide`（严守 ADR-0012）**；<br>② 按 PID 批处理调用 `WindowFocuser.minimize(window:)`（写 `kAXMinimizedAttribute = true`）并保存一次性的内存撤销快照 `[(wid, pid, bundleID, expectedFrame)]`；<br>③ 按 `⌃⌥Z` 时逐扇调用单窗 `WindowFocuser.unminimize(window:)` 恢复（不级联拉起同 App 其他最小化窗），并通知 `DockWindowReserveGuard` 短暂抑制。 | 少数 App（如部分 Electron/Qt 窗）在最小化还原后会**更换 `CGWindowID`**（见 `WindowFocuser.hasMinimizedWindow` 病例注释）；此时先按 `wid` 精确还原，若失配则**降级为安全跳过并在轻量气泡提示「N 扇窗无法自动恢复，请从程序坞手动打开」**，绝不盲目按 PID 误恢复同 App 其他无关窗口。撤销快照随屏参变更或新一次清场覆盖，不持久化跨重启。 |
| **两屏窗口整屏互换** | ① 仅在双屏（≥2 块活跃显示器）场景下启用；分别快照源屏 A 与目标屏 B 各自的普通在屏非全屏窗集合（排除最小化与 `⌘H` 窗）；<br>② 各自读取对应屏幕的 `reservedVisibleFrameProvider`（扣除两屏菜单栏与常驻 Dock 厚度），经 `ScreenMovePolicy.planFrame`（保留贴边/平铺比例，或按 `StageSplitTree` 同比例映射到目标屏 `workArea`）生成双边搬窗计划；<br>③ 提前合并全部涉及 `wid` 调用 `dockController.suppressReserveGuardDuringExternalMove(wids:)`，再按 **`pid` 分组并发调用 `WindowFocuser.moveBatch`** 双向对调（**全程不调 `NSRunningApplication.activate`**，不改前台 App、不触发级联拉起），60ms 异步复核校准原点并同步互换两组 `StageGroup` 的 `displayUUID`。 | 单窗因 `minSize` 过大在新屏放不下时按 `ScreenMovePolicy.OverflowRule` 对位（保住左/上沿标题栏），不会死循环拉扯；若两屏其中一屏处于原生全屏 Space，则拒绝互换并轻量提示「目标屏处于全屏桌面」。 |
| **显式组唤起（Group Raise）** | 用户点击组唤起徽标或通过快捷键主动呼出已保存/沉底的某 `StageGroup` 时，按组内 **Z 序由底到顶** 逐扇调用 `WindowFocuser.focus(window:)`（或扩充单入口：对前 N−1 扇仅执行 `_SLPSSetFrontProcessWithOptions(psn, wid, modeUserGenerated)` + `kAXRaiseAction` 单窗抬升而不抢最终键焦，最后一扇主窗走完整 `focus(window:)` 获键焦），全程走 `WindowFocuser`（ADR-0002 圈禁区），**严禁调 App 级 `activate(allWindows)`**。 | **诚实限制**：macOS 私有 `_SLPSSetFrontProcessWithOptions` 传入非零 `wid` 在绝大多数原生/Chromium App 可单窗抬升，但部分 App 在 macOS 14+ 协作式激活或自身管理多窗 Z 序（如部分 Electron/JVM 工具）下仍可能忽视后台单窗 raise 或顺带抬起同 App 主窗；此外若 SLPS 符号在未来系统失效，按 ADR-0002 **优雅降级为仅对主窗调用 `WindowFocuser.focus(window:)`**，其余成员窗保持原状并打一次告警日志，绝不反复强拉或崩溃。 |

---

## 5. `GlanceCore` 纯核与模块硬隔离架构

严格遵循 `docs/architecture.md` 的「kernel 与 plumbing 分家」与 ADR-0018 的双向硬隔离范式。

### 5.1 纯核设计：`Packages/GlanceCore/Sources/GlanceCore/Stage/`

纯核**仅允许** `import Foundation` / `CoreGraphics` / `Carbon` / `Carbon.HIToolbox` / `Darwin`（由 `Tools/check-architecture.swift` 规矩 ① 强制校验），所有几何、约束求解与状态机 100% 确定性可单测：

| 新增文件 | 核心数据结构与职责 |
| :--- | :--- |
| `StageTypes.swift` | `StageDisplayKey`（`displayUUID` + `spaceID?`）、`StageZoneID`（UUID 或树路径）、`StageSlot`（id + rect + minRatio）、`StageGapPolicy`（默认内边距/共享缝隙/外边框，整点舍入）、`StageSnapshot`、`StageLayoutTemplate` |
| `StageSplitTree.swift` | 不可变递归 BSP 切分树：`indirect enum Node { case leaf(id: StageZoneID, minSize: CGSize?); case split(id: UUID, axis: SplitAxis, ratio: Double, first: Node, second: Node) }`。提供纯函数：`split(leafID:axis:at:)`, `delete(leafID:)`（兄弟自动回填塌缩）, `setRatio(splitID:to:)`, `flatten(in:gap:)`（像素整点舍入并确保共享边绝对对齐、零 1pt 缝隙或重叠） |
| `StageZoneGraph.swift` | 自由网格 / FancyZones 平面区域图：给定模板 Zones 与鼠标拖拽轨迹经过的 `Set<StageZoneID>`，计算**跨格合并包围盒（Union Rect）**，支持「仅合并连通相邻格（BFS 检查 4-邻接）或取最小凸外包矩形」策略，输出实时占比文案数据（如 `0.66 × 1.00`） |
| `StageDividerSolver.swift` | **活体共享分割线提取与 1D 约束求解器**：<br>1. 从 BSP 树（或扁平贴合矩形集）提取全部公共分割线 `StageDivider`（含垂直/水平方向、线段跨度、**左右/上下两侧的全部相邻槽位集合**——天然支持 **T 型布局一次拖动同时联动 3~4 扇窗**）；<br>2. 求解器 `solve(dividerID:targetCoord:minSizes:in:)`：聚合两侧所有联动窗口的等效 `minWidth`/`minHeight` 约束，推导合法区间 `[minCoord, maxCoord]`；越界时输出钳制坐标 + 弹性阻尼视觉偏移 `rubberBandOffset` + `hitLimit: Bool`；<br>3. 严格守恒不变量：求解后任意两扇槽位交集面积恒为 `0`，并集外框严格落在 `workArea` 内 |
| `StageDragClassifier.swift` | 拖窗识别与热区分类纯状态机：输入 `PointerEvent` + `windowOriginDelta` + `windowSizeDelta` + `shiftDown` + `workArea` + `templates`，输出 `.idle` / `.pending` / `.draggingOther` / `.draggingWindow(zonePreview:)` / `.commit(targetRect)`；内置 6pt 起拖死区、4pt 原点同步容差、1pt 尺寸锁死容差、顶边/角区/Snap Bar 180ms 离区防抖 |
| `StageGroupLifecycle.swift` | Snap Group 与 Snap Assist 纯状态机：处理 `attach` / `detach` / `windowClosed` / `windowMovedExternally` / `windowMinimized` / `spaceChanged` / `fullscreenChanged` / `displayDisconnected` / `advanceSnapAssist` / `dissolve`，强约束「有效成员 `< 2` 必须返回空分割线列表」 |
| `StageLayoutStoreCodec.swift` | `Codable` schema v1 序列化与校验：携带 `schemaVersion: Int`；加载时校验递归深度（≤ 8）、比例范围（clamp `[0.1, 0.9]`）、非空叶子数（`1...12`）；损坏 JSON 自动回退内置预设不崩 |
| `StageGestureTakeoverPlan.swift` | 对标 `DockTakeoverPlan.swift`：纯函数生成 `TrackpadThreeFingerVertSwipeGesture` / `TrackpadFourFingerVertSwipeGesture` / `showMissionControlGestureEnabled` 的最小接管与精确还原 mutation 清单（含 `TrackpadThreeFingerDrag` 自动适配逻辑与旧快照兼容） |

### 5.2 App 侧适配层与目录归属（严格对齐仓库边界）

**关键架构修正（基于真实代码核查）**：在 Glance 中，`NativeDockTakeover`、`NativeDockGuard`、`DockEdgeSensor`、`ThreeFingerTap` 均位于 **`Sources/Glance/Trigger/`**，而非 `Dock/`。因此 Stage 也应严格沿用同一职责分界：

| 模块 | 新增文件 | 允许依赖 | 职责边界 |
| :--- | :--- | :--- | :--- |
| `Trigger/` | `NativeGestureTakeover.swift`<br>`StageSwipeDetector.swift`<br>`StageDragMonitor.swift`（仅采集被动鼠标位移事件，通过闭包抛出，**不引 `StageController` 或 `WindowFocuser`**） | `GlanceCore`, `Diagnostics` | 手势偏好接管 + 四重恢复守卫；消费 `--multitouch-helper` 帧流计算垂直位移 `dy`；被动 `.listenOnly` 鼠标拖移采集。全部对外以闭包钩子暴露 |
| `Focus/` | **仅扩展** `WindowFocuser.swift`（若 Phase 2/3 需要 `activeSpaceID()` / `spaceIDs(for:)` 与 `kAXMinimumSizeAttribute` 读取封装） | `GlanceCore`, `Diagnostics` | **严守 ADR-0002**：零新增私有 API 散落点 |
| `Stage/`（新建，与 `Panel/`、`Dock/` 平级） | `StageController.swift`<br>`StageOverlayWindow.swift`<br>`StageLayoutExecutor.swift`<br>`StageGroupTracker.swift`<br>`StageCanvasEditorView.swift`<br>`StageSnapBarView.swift`<br>`StageSnapAssistView.swift`<br>`StageMetrics.swift` | `Design`, `Inventory`, `Focus`, `GlanceCore`, `Diagnostics`（仅共享叶子层，**严禁引 `Panel/`、`Dock/`、`Trigger/`、`Settings/`、`Permissions/`**） | 排窗台与浮层 UI（复用 `Design/RingGlassSurface` 与 `PanelColors`）；`CGWindowList` 差分判定与组生命周期；按 PID 并发批量 AX 提交与 `minSize` 学习缓存 |
| `App/` | 扩展 `InteractionArbiter.swift`、<br>`Keys.swift`、<br>`GlanceApp.swift` | 全部模块 | **唯一跨模块装配口**：将 `Trigger` 的上滑/拖拽闭包接到 `StageController`；统一 `Panel` ↔ `Dock` ↔ `Stage` 互斥与让路；连接 `DockWindowReserveGuard` 抑制钩子与 `FocusReturnOnWindowClose` 忙碌判据 |
| `Tools/` | 新增 `Tools/NativeGestures.swift`（可选应急 CLI，对标 `Tools/NativeDock.swift`） | 独立脚本 | 人工紧急恢复手势偏好 |

> 关于 `StageDragMonitor` 的落位：原始鼠标事件采集（`.listenOnly`）可放 `Trigger/StageDragMonitor.swift` 并通过闭包向 `App/` 抛出 `(phase, point, shiftDown)`，而 `CGWindowList` 快照与 `StageDragClassifier` 归入 `Stage/`——这样既维持 `Trigger` 绝不引 `Inventory`/`Focus`/`Stage` 的纯粹性，又无需新增第二套系统 tap。

### 5.3 模块依赖图与 `InteractionArbiter` 协调点

```mermaid
flowchart TB
    subgraph App["App/ (唯一装配口)"]
        IA["InteractionArbiter"]
        GA["GlanceApp / Keys"]
    end
    subgraph Features["业务平级模块 (双向硬隔离!)"]
        P["Panel/"]
        D["Dock/"]
        ST["Stage/ (新增)"]
    end
    subgraph Infra["基础设施 / 叶子层"]
        TR["Trigger/\n(含 NativeGestureTakeover,\nStageSwipeDetector)"]
        INV["Inventory/\n(FrontmostAXHub,\nWindowEnumerator)"]
        FOC["Focus/\n(WindowFocuser,\nADR-0002 圈禁区)"]
        DES["Design/\n(RingGlassSurface,\nPanelColors)"]
        CORE["Packages/GlanceCore/\n(含 Stage/ 纯核)"]
    end

    App --> P & D & ST & TR
    P --> DES & INV & FOC & CORE
    D --> DES & INV & FOC & CORE
    ST --> DES & INV & FOC & CORE
    TR --> CORE
    INV --> CORE
    FOC --> CORE
    DES --> CORE
    P x-.-x D
    P x-.-x ST
    D x-.-x ST
```

**`InteractionArbiter.swift` 新增协调项：**
1. `isPreviewStageBusy` / `isAnyInteractionBusy`：并入 `stageController.isInteractiveOverlayVisible || stageController.isApplyingLayout`，防止 `Snapshotter` 预拍抢带宽与 `FocusReturnOnWindowClose` 在排窗途中抢焦；
2. `isDockEdgeSuppressed`：并入 `stageController.isInteractiveOverlayVisible`，Snap Bar / Snap Assist / 画布编辑器打开期间抑制自动隐藏 Dock 误弹；
3. `yieldStageForSwitcher(reason:)` 与 `yieldStageForDock()`：唤起 ⌘Tab 或 Dock 托盘时立即收起 Snap Assist / 画布编辑器（保留后台 Snap Group 及其静默分割线数据）；
4. `yieldSwitcherAndDockForStage(reason:)`：上滑打开排窗台时自动收起 ⌘Tab 面板与 Dock 预览托盘（常驻条带保持避让语义）；
5. `stageController.reservedVisibleFrameProvider`：与 `MoveFocusedWindowToNextScreen.reservedVisibleFrameProvider` 复用同一闭包源，保证排窗落位永远避让常驻 Dock 条带；
6. `stageController.onWillCommitWindows` / `onDidCommitWindows`：复用 `MoveFocusedWindowToNextScreen` 的模式，调用 `dockController.suppressReserveGuardDuringExternalMove(wids:)` 防止避让守卫与分割线提交打架；
7. `NativeDockGuard` 联动：`StageController` 或 `NativeGestureTakeover` 感知用户按下 `⌃↑`/`⌥F3` 原生逃生口时，立即收起排窗台并允许原生调度中心接管。

### 5.4 `Tools/check-architecture.swift` 新增规则清单

落地 Stage 时，须同步更新 `Tools/check-architecture.swift` 与 `docs/architecture.md`：

1. **新增 `Stage` 模块禁引表**：
   ```swift
   "Stage": [
       "PanelController", "PanelView", "PreviewPanelView",
       "DockController", "DockStripView", "DockTrayView", "DockMetrics",
       "SettingsStore", "SettingsView", "PermissionMonitor", "PermissionGuideView",
       "HotkeyTapCenter", "NativeHotkeyGuards", "NativeDockTakeover",
       "NativeDockGuard", "NativeGestureTakeover", "DockEdgeSensor"
   ],
   ```
2. **向现有全部其余模块追加 Stage 符号禁引**（`Design`, `Diagnostics`, `Trigger`, `Inventory`, `Focus`, `Panel`, `Dock`, `Settings`, `Permissions`）：
   ```swift
   let stageSymbols = [
       "StageController", "StageOverlayWindow", "StageLayoutExecutor",
       "StageGroupTracker", "StageCanvasEditorView", "StageSnapBarView",
       "StageSnapAssistView", "StageMetrics", "StageSwipeDetector"
   ]
   ```
3. **补充 `NativeGestureTakeover` 到其余非 `App`/`Trigger` 模块的禁引项**（与 `NativeDockTakeover` 同等待遇）。
4. **规矩 ④ 自动覆盖**：所有新增 `Keys.stage*` 键（出厂默认值统一写在 `Keys.KeyDefaults`）必须存在非 UI 运行时读取点，禁止绑定 `debug.*` 假开关。

---

## 6. 分阶段实施路线、风险矩阵与单元测试计划

### 6.1 分阶段实施路线（可独立验收、渐进交付）

> **与 UX 文档（`docs/stage-tiling-design.md` §6.1）的排期差异说明**：UX 文档从用户完整心智闭环出发，将「上滑接管 + 基础 Stage」放在 Phase 1、「`⇧` 自由网格合并 + 共享分割线」放在 Phase 2；本文从**工程风险递增与零系统偏好污染优先**出发，建议 **Phase 1 先落地零系统接管风险的纯核 + 拖窗 Snap Bar + `⇧` 自由网格 MVP，Phase 3 再上需要写入 `com.apple.dock`/触控板偏好的上滑接管与四重守卫**。两种排期均不冲突，最终顺序由用户拍板。

| 阶段 | 交付范围 | 退出门槛（验收标准） | 估算复杂度 |
| :--- | :--- | :--- | :--- |
| **Phase 1：纯核 + 桌面拖窗吸附 MVP** | - `GlanceCore/Stage/` 全部基础纯核（`StageTypes`、`StageSplitTree`、`StageZoneGraph`、`StageDragClassifier`、`StageLayoutStoreCodec`）+ 全量单测<br>- `Sources/Glance/Stage/` 骨架 + `check-architecture.swift` 双向隔离守卫<br>- L0/L1 `CGWindowList` 原点差分拖窗识别<br>- 顶边 **Snap Bar** + 左右/四角吸附 + 按住 `⇧` **自由网格跨格合并**（默认使用预设与基础自定义网格）<br>- 复用 `WindowFocuser.moveBatch` 与常驻 Dock `reservedVisibleFrameProvider` | - `swift Tools/check-architecture.swift` 全绿<br>- `cd Packages/GlanceCore && swift test` 全绿<br>- 拖 Chrome/VS Code/Ghostty/DataGrip/Finder 标题栏流畅出 Snap Bar，拖选文字/拖文件 0 误触发<br>- 不碰任何系统偏好键（零接管风险） | 中 |
| **Phase 2：Snap Assist + 活体共享分割线** | - `GlanceCore/Stage/` 补齐 `StageDividerSolver`（含 T 型多窗联动）与 `StageGroupLifecycle`<br>- `StageGroupTracker`（`displayUUID` + `CGWindowID` + 零轮询事件驱动生命周期）<br>- **Snap Assist** 连环补位浮层（本屏隔离 + 最小化窗单窗恢复）<br>- **活体共享分割线**默认模式（120Hz 液态玻璃轮廓预览 + 松手按 PID 并发提交 + 60ms 二次回读校准 + `minSize` 动态学习缓存） | - 关窗/手动拖走/最小化/拔插显示器均无幽灵分割线残留<br>- T 型 3 窗布局拖主分割线正确联动 3 扇窗且零重叠穿帮<br>- DataGrip 等高最小宽 App 触底平滑限位，不反复拉扯<br>- 与 `DockWindowReserveGuard` 零打架 | 中–高 |
| **Phase 3：上滑接管 + 自由画布编辑器 + 进阶打磨** | - `StageGestureTakeoverPlan` + `Trigger/NativeGestureTakeover.swift` + 四重恢复守卫 + `Tools/NativeGestures.swift`（默认 **opt-in 关**）<br>- `Trigger/StageSwipeDetector.swift` 复用 `--multitouch-helper` 原始帧实现 120Hz 跟手上滑 + `TrackpadThreeFingerDrag` 自动适配 4 指<br>- **自由画布编辑器 & 排窗台**（递归竖切/横切、拖分割线改比例、合并/删格、保存自定义版式并同步回 Snap Bar 与 `⇧` 网格、专注清场、两屏整屏互换）<br>- 可选实验开关：低频节流「实时跟随（Live Follow）」+ 超 25ms RTT 自动降级回轮廓预览 | - 模拟 `SIGTERM` / `SIGINT` 与异常崩溃均能 100% 恢复原始手势偏好<br>- 合并进 `NativeDockTakeover` 快照后启动仅 1 次 `killall Dock`<br>- 开启三指拖拽时自动适配四指上滑，零误触拖窗/选字<br>- `⌥F3`/`⌃↑` 原生调度中心逃生口立即可用 | 高 |

### 6.2 风险矩阵与应对措施

| 风险项 | 严重度 | 触发概率 | 缓解 / 降级方案 |
| :--- | :---: | :---: | :--- |
| **`SIGKILL` 强杀导致手势偏好未恢复** | 高 | 中 | 默认 opt-in；脏标记启动自愈；提供 `Tools/NativeGestures.swift restore`；文档明确提示停 App 用 `pkill -TERM` 而非 Xcode Stop（沿用 ADR-0005） |
| **多指触控辅助进程卡死 / macOS 26 帧布局变更** | 高 | 低–中 | 已隔离在 `--multitouch-helper` 子进程；心跳检测 + 热重启 + 进程内回退；彻底失帧时优雅降级为快捷键呼出排窗台 |
| **重型 Electron / IDE 拖拽分割线卡顿或 `AXEnhancedUserInterface` 拖动画** | 中 | 高 | 默认走 120Hz 纯本地轮廓预览 + 松手并发提交；临时关闭并恢复 `AXEnhancedUserInterface`；实验「实时跟随」内置 25ms RTT 自动降级 |
| **App 最小尺寸硬溢出 / 字符网格量化导致拼缝不齐** | 中 | 高 | 学习缓存 `learnedMinSize[wid]` + 求解器阻尼钳制 + `reconcileAchievedOrigin` 校准 + `attempts >= 2` 退避防拉扯 + 手柄吸附回真实接缝 |
| **与 `NativeDockTakeover` 同时写 `com.apple.dock` 导致双次 `killall Dock` 闪烁** | 中 | 中 | 将 `showMissionControlGestureEnabled` 合并进 `NativeDockTakeover` 的统一快照与快路径，确保启动最多 1 次重载 |
| **拔插显示器 / 全屏 Space 切换残留幽灵分割线** | 中 | 中 | 严格以 `displayUUID` + 派生渲染为唯一真理源；监听屏参变化、Space 切换与全屏探针，失配立即 `orderOut` |
| **Exposé 期间 Dock 无法压制 / `killall Dock` 闪退调度中心** | 低 | 必现（原生逃生时） | 严守 ADR-0018 固化边界：原生逃生口触发的 Exposé 期间不压制 Dock、不执行 `killall Dock`，仅收起 Stage 浮层 |
| **后台线程对 Glance 自身窗口调 AX 引发死锁** | 高 | 低 | 严禁对 `getpid()` 走 `moveQueue` AX IPC，统一经 `WindowFocuser.moveBatch` 自身分支主线程 `win.setFrame` |
| **自定义无标题栏窗口（CSD）漏判拖拽** | 中 | 高（若仅用 AX） | 采用 `CGWindowList` 原点差分快路径，天然绕过标题栏角色差异 |

### 6.3 单元测试计划（`Packages/GlanceCore/Tests/GlanceCoreTests/Stage/`）

所有核心几何、约束求解与状态机均在 `swift test` 中独立验证（零 AppKit / 零真机 HID 依赖）：

| 测试文件 | 必测用例与不变式断言（规避空真断言） |
| :--- | :--- |
| `StageSplitTreeTests.swift` | ① 递归竖切/横切后所有叶子矩形面积和 + 缝隙总面积 == `workArea` 面积；② 整点舍入后相邻叶子共享边绝对重合（零 1pt 缝隙或重叠）；③ 删除叶子后兄弟正确塌缩；④ 单叶树拒绝删除或返回原状；⑤ 比例越界自动 clamp 到 `[0.1, 0.9]` |
| `StageZoneGraphTests.swift` | ① 单格/相邻多格/L 型/2×2 矩形跨格合并包围盒；② 不相邻对角格的连通性判定规则；③ 空集合/越界 ID 安全返回 `nil`（非空真通过）；④ 合并占比文案精度（如 `66% × 100%`） |
| `StageDividerSolverTests.swift` | ① 双窗竖/横分割线拖动守恒；② **T 型 3 窗布局**拖动主分割线同时联动 3 扇窗且零重叠；③ 十字 4 窗交叉拖动边界；④ 单侧/双侧触及 `minSize` 时的钳制与 `rubberBandOffset` 方向；⑤ 两窗 `minSize` 之和 > 容器宽的不可解冲突回弹，不产出 `NaN`/`Infinity`/负宽高 |
| `StageDragClassifierTests.swift` | ① 拖选文字（鼠移 40pt、窗原点移 0pt）3 采样锁定 `.draggingOther`；② 拖边缩放（原点移 20pt 且宽高变 20pt）不误判为拖窗；③ 真拖窗（原点与鼠标同步移 ≥ 6pt 且尺寸不变）精准进入 `.draggingWindow`；④ 顶边菜单栏带内触顶触发 Snap Bar，快划过未满驻留不闪；⑤ `⇧` 按下/松开切换自由网格与跨格合并态；⑥ 左右/四角 12pt 吸附边界 |
| `StageGroupLifecycleTests.swift` | ① 建组 → 填槽 → Snap Assist 顺次推进 → 全满关闭；② 关窗/拖走/最小化使剩余有效成员从 2 降到 1 时**强制解散且分割线数组为空**；③ 显示器断开（`displayUUID` 失配）立即清理；④ 原生全屏暂停与退出恢复；⑤ 非空前提显式断言（避免空组 vacuously true） |
| `StageLayoutStoreCodecTests.swift` | ① `Codable` 往返无损；② 未来/未知版本与损坏 JSON 安全回退内置预设；③ 恶意超深树（depth > 8）与非法负比例拦截 |
| `StageGestureTakeoverPlanTests.swift` | ① 开启 `TrackpadThreeFingerDrag = 1` 时**绝不动三指键**、仅接管四指与 Dock 键；② `nil` vs 显式 `0`/`2` 精确还原；③ 二次接管幂等性，不覆盖原始快照；④ 内建 + 蓝牙双域镜像对称生成 |

### 6.4 真机手动验收清单（供用户实机执行，严禁 Agent 擅自抓屏/注 HID）

1. **三/四指上滑**：在「三指拖移开启」状态下四指上滑弹出语境屏排窗台、左副屏不动、系统调度中心不弹出；三指拖窗与选字 100% 正常；`⌃↑`/`⌥F3` 正常唤醒原生调度中心。
2. **退出恢复**：`pkill -TERM Glance` 后确认上述系统偏好键已精确还原；用 `Tools/NativeGestures.swift` 可独立应急还原。
3. **拖窗与自由网格**：分别拖动 Finder、Safari、Chrome、VS Code、Ghostty、DataGrip 标题栏，验证顶边 Snap Bar、左右/四角吸附、`⇧` 自由网格跨格合并；对比拖选网页文字与拖边缩放窗口确认零误触。
4. **Snap Assist 与生命周期**：左半屏贴窗后确认右侧空白区出现 Snap Assist（含最小化窗且不跨屏）；点入第二窗后拉动共享分割线（含 T 型 3 窗）验证 120Hz 预览顺滑与松手对齐；逐一测试关窗、拖出、最小化、切 Space、全屏与拔插外接屏，确认无幽灵分割线。
5. **共存验证**：同时开启 Glance 替代 Dock（自动隐藏 & 常驻底部），验证拖窗贴边不误弹 Dock、排窗不盖住常驻 Dock 条带、`DockWindowReserveGuard` 不把分屏窗口拽偏。
