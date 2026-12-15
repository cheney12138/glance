# Glance 免费期底座打磨 · 需求清单与分阶段开发任务书

> **分支**：`feat/auto-return-focus`（全程保持工作区未提交，等待用户实机验收后决定提交/发版）  
> **关联路线图**：[docs/roadmap.md](roadmap.md)  
> **质量门禁**：每完成一个里程碑必须通过 `bash Tools/regress.sh`（领域层全量 `swift test` + `Tools/check-architecture.swift` 0 违例 + Debug `xcodebuild` 无新 warning）；严禁注入 HID 事件或抓屏；全部完成后由独立只读评审复核并经 `bash Tools/run.sh` 上屏验证。

---

## 一、总体需求清单（按执行顺序）

| 编号 | 里程碑 | 核心目标 | 涉及层级 | 状态 |
|---|---|---|---|---|
| **M1** | `trace.log` 体积轮转 | 日志满 5MB 自动轮转为 `trace.prev.log`（启动期 + 运行期），保留最近现场不直接删除 | `GlanceCore` + `Diagnostics` | `已完成 ✓` |
| **M2** | 按 App 禁用多指手势（手势黑名单） | 在指定前景 App（如 Figma / Blender / 游戏 / 远程桌面）中屏蔽三指/三指双击/四指手势，复用现有 App 选择器 | `GlanceCore` + `App/Keys` + `Trigger` + `Settings` + `Diagnostics` | `已完成 ✓` |
| **M3** | 外接板 / 内建板独立触感与灵敏度 | 自动识别当前活跃触控板（内建 vs 外接），独立配置触感强度与三指判定灵敏度（稳健/标准/灵敏），兼容现有单开关 | `GlanceCore` + `App/Keys` + `Trigger` + `Design` + `Settings` | `已完成 ✓` |
| **M4** | Multitouch 独立轻量辅助进程（`--multitouch-helper`） | 复用主二进制，在 `NSApplication` 初始化前分支运行 ~3MB 无头子进程承载私有 `MultitouchSupport`；死锁/睡醒失联时 `<100ms` 仅重启子进程，主进程永不自重启 | `GlanceCore` + `App(main.swift)` + `Trigger` + `Xcode proj` | `已完成 ✓` |

---

## 二、全局工程红线（所有任务书共守）

1. **模块隔离（`Tools/check-architecture.swift` 强校验）**：
   - `GlanceCore` 纯核仅允许 `Foundation / CoreGraphics / Carbon / Carbon.HIToolbox / Darwin`，严禁引入 `AppKit / SwiftUI / Combine`。
   - `Trigger`、`Dock`、`Panel`、`Settings`、`Design` 严格遵守禁引符号表；跨模块状态沉淀至 `GlanceCore` 或由 `App` 层闭包装配。
2. **键名与出厂默认值唯一来源**：
   - 所有新增用户设置键统一定义在 `Sources/Glance/App/Keys.swift`，默认值统一定义在 `KeyDefaults`（跨层键与 `GlanceCore` 互指注释一致）；所有界面可改键必须有真实运行时读取点（规矩 ④）。
3. **零破坏兼容**：
   - 老用户未写过新键时 100% 沿用现网默认行为；不改动任何既有键名字符串。
4. **可测与可降级**：
   - 所有纯逻辑决策（轮转判定、手势黑名单匹配、设备分档与灵敏度计算、二进制帧协议编解码与状态机）均沉淀在 `GlanceCore` 并补齐 XCTest 单测。

---

## 三、分阶段开发任务书

### 任务书 M1：`trace.log` 体积轮转（启动期 + 运行期）

- **背景与痛点**：
  - 现行 [Stdout.swift](file:///Users/qianyuchen/work/glance/Sources/Glance/Diagnostics/Stdout.swift#L75-L78) 仅在启动时判断 `trace.log > 5_000_000` 并直接 `removeItem` 删空——既可能在睡醒重启后抹掉刚刚发生的事故现场，也无法在长时间运行期间防止单文件无限膨胀。
- **目标与规格**：
  1. 在 `Packages/GlanceCore/Sources/GlanceCore/LogRotationPolicy.swift` 新增纯逻辑 `LogRotationPolicy`：
     - 常量：`maxBytes = 5_000_000`（5MB）、`checkIntervalWrites = 256`（运行期每写满 256 行检查一次体积，热路径零系统调用开销）、`primaryFilename = "trace.log"`、`backupFilename = "trace.prev.log"`；
     - `rotateIfNeeded(primaryURL:backupURL:maxBytes:fileManager:) -> Bool`：当 `primaryURL` 存在且体积 `>= maxBytes` 时，原子覆盖轮转 `trace.log → trace.prev.log`（若已存在旧 `trace.prev.log` 先替换/移除再 `moveItem`），返回是否发生轮转。
  2. 在 `Sources/Glance/Diagnostics/Stdout.swift` 接入：
     - 启动期 `mirrorStdoutToLogFileIfTracing()` 改调 `LogRotationPolicy.rotateIfNeeded(...)` 替代直接 `removeItem`，并在日志头标明是否刚完成轮转；
     - 运行期 `glanceLogQueue` 串行队列里累计行数，每满 `checkIntervalWrites` 检查一次，若超 5MB 则 `fflush(stdout)` → `rotateIfNeeded` → `freopen(url.path, "a", stdout)` + `setvbuf(stdout, nil, _IOLBF, 0)`，全程留在后台串行日志队列，主线程 0 阻塞。
- **单测要求**：
  - `Packages/GlanceCore/Tests/GlanceCoreTests/LogRotationPolicyTests.swift`：覆盖未超限不轮转、超限首次轮转生成 `trace.prev.log`、已有 `trace.prev.log` 时新旧覆盖、文件不存在安全返回 `false`。
- **验收标准**：
  - `swift test` 全绿；`Tools/check-architecture.swift` 无违例；Debug 构建无新 warning。

---

### 任务书 M2：按 App 禁用多指手势（多指手势黑名单）

- **背景与痛点**：
  - 在 Figma、Blender、全屏游戏、远程桌面等前景 App 中，用户经常使用三指/四指拖拽画布或透传手势，容易与 Glance 的三指轻点/三指双击/四指唤起冲突。
- **目标与规格**：
  1. **纯核策略**（`Packages/GlanceCore/Sources/GlanceCore/GestureAppFilter.swift`）：
     - `GestureAppFilter.isBlocked(frontmostBundleID: String?, blacklist: [String]) -> Bool`：大小写无关、去首尾空白匹配；`nil` 或空字符串返回 `false`。
     - `GestureAppFilter.normalized(_ list: [String]) -> [String]`：去空、去重（保留首次大小写顺序）。
  2. **配置键与诊断**：
     - `Sources/Glance/App/Keys.swift` 新增 `Keys.pointerGestureBlacklist = "pointer.gestureBlacklist"` 与 `KeyDefaults.gestureBlacklist: [String] = []`（以及便捷静态只读属性 `Keys.gestureBlacklist`）。
     - `DiagnosticReport.swift` / `DiagnosticCollector.swift` 保持兼容（可选记录黑名单数量，不泄隐私）。
  3. **触发层门禁**（`Sources/Glance/Trigger/ThreeFingerTap.swift`）：
     - 在主线程生效前（三指点按、三指双击、四指点按三个入口）新增 `gestureBlockedByFrontmostApp(_ what: String) -> Bool`：读取 `NSWorkspace.shared.frontmostApplication?.bundleIdentifier` 并调用 `GestureAppFilter.isBlocked(...)`，命中则取消 `doubleTapMatcher` 待定态并打印 `[指点按] 前景 App 在手势黑名单内(...) → 忽略手势`，不唤起、不震动。
     - 注意：在 `ThreeFingerTap` 的 `onFire` 之前放行，不影响已打开面板的 `⌘Tab` 键盘操作。
  4. **设置页 UI**（`Sources/Glance/Settings/SettingsView.swift`）：
     - 在「手势操控」分组内，紧跟四指点按开关下方新增一行 `SettingsRow(title: "禁用手势的应用", desc: "这些 App 在前台时忽略三指与四指点按，避免与画布或远程桌面手势冲突。")`，右侧复用 `listCountButton(.gestureBlacklist)`；
     - 在 `LaunchListEditor.Kind` 新增 `.gestureBlacklist`（独立名单、不与未启动环互斥，同 `.ringBlacklist` 模式，`includeLaunchLists: false`），并在 `Tools/check-architecture.swift` 保证 `Keys.pointerGestureBlacklist` 具有运行时读取点（规矩 ④ 通过）。
- **单测要求**：
  - `Packages/GlanceCore/Tests/GlanceCoreTests/GestureAppFilterTests.swift`：覆盖空名单、`nil` 前景、大小写无关匹配、含空白条目、非命中放行、`normalized` 去重。
- **验收标准**：
  - `bash Tools/regress.sh` 全绿；设置页可打开选择器增删 App 并持久化到 `pointer.gestureBlacklist`。

---

### 任务书 M3：外接板 / 内建板独立触感强度与多指判定灵敏度

- **背景与痛点**：
  - 同一档触感（`轻 / 中 / 强`）在 MacBook 内建触控板上清晰，而在外接蓝牙 Magic Trackpad 上偏弱；同时两块触控板的表面尺寸与手掌落点不同，用户常希望分别微调灵敏度与震感。
- **目标与规格**：
  1. **纯核模型与策略**（`Packages/GlanceCore/Sources/GlanceCore/TrackpadDeviceProfile.swift` + `HapticPolicy.swift`）：
     - `public enum TrackpadKind: String, CaseIterable, Sendable { case builtIn, external }`（带中文标签：`内建触控板` / `外接触控板`）。
     - `public enum TapSensitivity: String, CaseIterable, Sendable { case strict, balanced, sensitive }`（中文标签：`稳健` / `标准` / `灵敏`）：
       - `balanced`（默认）：完全沿用现网 `TapRound.Policy` 默认参数（`maxMove = 0.05`, `maxAbsoluteMove = 2.5`, `minContactSize = 0.6`），零行为回退；
       - `strict`（防误触优先）：收紧位移与最小重量（`maxMove = 0.036`, `maxAbsoluteMove = 1.8`, `minContactSize = 0.75`）；
       - `sensitive`（轻触易发）：适度放宽位移与最小重量（`maxMove = 0.068`, `maxAbsoluteMove = 3.4`, `minContactSize = 0.45`）；
       - 提供 `func applying(to base: TapRound.Policy) -> TapRound.Policy` 纯函数（仍尊重显式 `debug.*` 覆写优先于预设）。
     - `TrackpadProfileStore`（线程安全锁保护的轻量运行时状态，在 `GlanceCore`）：
       - 记录最近活跃触控板类型 `lastActiveKind: TrackpadKind?` 以及当前已观测到的设备类型集合 `observedKinds: Set<TrackpadKind>`；
       - 提供配置键名（单一来源，App 侧 `Keys` 引用）：
         - `perDeviceEnabledKey = "trackpad.perDeviceProfileEnabled"`（默认 `false`：老用户 100% 沿用全局单一强度与标准灵敏度）
         - `builtInHapticStrengthKey = "haptic.strength.builtIn"`（默认跟随 `HapticPolicy.strength`）
         - `externalHapticStrengthKey = "haptic.strength.external"`（默认 `.strong`，补偿外接板偏弱）
         - `builtInSensitivityKey = "tap.sensitivity.builtIn"`（默认 `.balanced`）
         - `externalSensitivityKey = "tap.sensitivity.external"`（默认 `.balanced`）
       - 纯决策函数：`effectiveHapticStrength(for kind: TrackpadKind?, perDeviceEnabled: Bool, global: HapticStrength, builtIn: HapticStrength, external: HapticStrength) -> HapticStrength`、`effectiveTapPolicy(base:kind:perDeviceEnabled:builtIn:external:) -> TapRound.Policy`。
     - `HapticPolicy.pattern(for:enabled:deviceKind:)`（兼容旧签名，默认 `deviceKind = TrackpadProfileStore.lastActiveKind`）：当 `perDeviceEnabled == true` 且已知 `deviceKind` 时，自动取对应设备的强度档位。
  2. **驱动层设备识别**（`Sources/Glance/Trigger/ThreeFingerTap.swift`）：
     - 动态加载可选符号 `MTDeviceIsBuiltIn`（`@convention(c) (UnsafeMutableRawPointer) -> Bool`）；在 `performAttach` 时缓存每个 `devKey -> TrackpadKind`（符号不可用时保守回退 `.builtIn`）；
     - 收到触控帧时更新 `TrackpadProfileStore.recordActive(kind)`，并在 `Press.judge` 构造 `TapRound.Policy` 时按该帧来源设备的 `TrackpadKind` 应用灵敏度预设。
  3. **配置键与设置页 UI**（`Sources/Glance/App/Keys.swift` + `Sources/Glance/Settings/SettingsView.swift`）：
     - 在 `Keys.swift` 引用上述单一来源键名并在 `KeyDefaults` 登记默认值；
     - 在设置页「触感」组下新增「区分内建与外接触控板」总开关，开启后展开紧凑子配置行：
       - `内建触控板`：触感强度（轻/中/强）+ 点按灵敏度（稳健/标准/灵敏）；
       - `外接触控板`：触感强度（轻/中/强）+ 点按灵敏度（稳健/标准/灵敏）；
       - 顶部轻提示当前活跃设备（如「当前使用：外接触控板」），调整对应强度时即时触发试震验证；
       - 关掉总开关时回退原统一「触感强度」分段控件，快捷设置弹窗（`QuickSettingsPopover`）同步兼容：若开启了分设备模式，快捷弹窗切强度时同时更新当前活跃设备的强度档位，确保随时点随时生效！
- **单测要求**：
  - `Packages/GlanceCore/Tests/GlanceCoreTests/TrackpadDeviceProfileTests.swift`：覆盖分设备关/开、内建/外接/未知回退、三档灵敏度对 `TapRound.Policy` 的准确映射、`HapticPolicy` 跨设备切换。
- **验收标准**：
  - `bash Tools/regress.sh` 全绿；`QuickSettingsPopover` 与 `SettingsView` 状态一致。

---

### 任务书 M4：Multitouch 独立轻量辅助进程（`--multitouch-helper`）

- **背景与痛点**：
  - 私有 `MultitouchSupport.framework` 在合盖睡醒 / 蓝牙触控板重连时存在驱动级死锁（`MTDeviceStop` 永不返回、投递帧永久归零），同进程内无法安全销毁已卡死的 C 线程，只能靠 `autoRelaunchIfNeeded` 重启整个 Glance 主进程（状态栏、程序坞与设置窗全部中断）。
- **目标与规格**：
  1. **纯核二进制协议与健康状态机**（`Packages/GlanceCore/Sources/GlanceCore/MultitouchWireCodec.swift`）：
     - 零拷贝友好的紧凑二进制帧协议（`magic = 0x474D5431` "GMT1" + `kind: UInt8` + `payloadLen: UInt16` + payload）：
       - `0x01 frame`：`deviceKey: UInt64` + `flags: UInt8 (bit0 = isBuiltIn)` + `timestamp: Double` + `contactCount: UInt8` + `N × (id: Int32, normX: Float, normY: Float, absX: Float, absY: Float, size: Float, majorAxis: Float, state: Int32)`（每帧 ~160B @120Hz ≈ 19KB/s）；
       - `0x02 deviceSummary`：已挂载设备数 + 内建/外接计数（用于日志可观测与启动确认）；
       - `0x03 heartbeat`：周期心跳（供主进程确认子进程存活）。
     - 流式增量解码器 `MultitouchStreamDecoder`：支持任意分片/粘包拼接、损坏魔数自动重同步、超大非法包丢弃保护。
     - 子进程重启退避策略 `MultitouchHelperRestartPolicy`：限制短时间内最大重启次数（如 60 秒内最多 5 次）与指数退避，防止异常环境下重启风暴，超限后平稳降级为进程内模式或静默停用并记日志。
  2. **进程早分支入口**（`Sources/Glance/App/main.swift` + 移除 `GlanceApp.swift` 的 `@main`）：
     - `CommandLine.arguments.contains("--multitouch-helper")` 时直接调用 `MultitouchHelperMain.run()`，**绝不初始化 `NSApplication` / SwiftUI / AppKit / Sparkle / `SingleInstanceGuard`**；
     - 正常启动直接调用 `GlanceApp.main()`，行为与原 `@main` 100% 等价。
  3. **无头辅助进程实现**（`Sources/Glance/Trigger/MultitouchHelperMain.swift`）：
     - 只引入 `Foundation` + `Darwin` + `GlanceCore`（零 AppKit/UI 依赖！）；
     - 双重父进程退出守卫：`kqueue(EVFILT_PROC, NOTE_EXIT)` 监听 `getppid()` + `STDIN` 管道读端 EOF 监听——主进程无论正常退出还是 `SIGKILL`，子进程均在 `<10ms` 内自退，绝不残留僵尸/孤儿进程；
     - 通过 `dlopen(MultitouchSupport)` 挂载所有触控板（`MTDeviceCreateList` / `MTDeviceGetDeviceID` / `MTDeviceIsBuiltIn` / `MTRegisterContactFrameCallback` / `MTDeviceStart`），在 C 回调中将触点编码为二进制帧写入 `STDOUT` 管道（写端非阻塞或带断管 `SIGPIPE` 忽略处理，断管即自退）；
     - 定时每 2s 发送轻量心跳帧，维持管道活性可观测。
  4. **主进程子进程客户端与无缝热切换**（`Sources/Glance/Trigger/MultitouchHelperClient.swift` + `ThreeFingerTap.swift`）：
     - 默认启用子进程模式（保留紧急回滚开关 `debug.multitouchInProcess = true` 可切回同进程模式）；
     - `ThreeFingerTap` 抽离统一的 `feedContactFrame(deviceKey:isBuiltIn:contacts:time:)` 处理管线，子进程解码出的帧与同进程回调共用**100% 同一套 `TapRound` / `ThreeFingerDoubleTapMatcher` / `GestureAppFilter` / `TrackpadProfileStore` 逻辑**；
     - 当睡醒重挂、`reviveIfFramesDead` 发现投递死亡、或子进程异常退出时：**只 `kill(pid, SIGKILL)` 旧子进程并在 `<50ms` 内拉起新子进程**，彻底取代 `autoRelaunchIfNeeded` 重启主进程（仅当子进程模式未启用时才保留原兜底），实现主进程 0 重启、菜单栏与程序坞 0 闪烁；
     - 退出清理：在 `ThreeFingerTap.stop()` 与 `GlanceAppDelegate.applicationWillTerminate` 中主动终止子进程。
  5. **工程与架构注册**：
     - 在 `Glance.xcodeproj/project.pbxproj` 注册 `main.swift`、`MultitouchHelperMain.swift`、`MultitouchHelperClient.swift`；
     - 校验 `Tools/check-architecture.swift` 全部规则通过。
- **单测与实测验证要求**：
  - `Packages/GlanceCore/Tests/GlanceCoreTests/MultitouchWireCodecTests.swift`：覆盖单帧/多帧粘包、单字节碎片分片、损坏字节重同步、空触点抬手帧、设备类型标记往返一致、重启退避与熔断策略；
  - 真实命令行子进程冒烟验证（不注入 HID、不抓屏）：拉起构建产物 `Glance --multitouch-helper` 带管道，验证 ① 子进程内存极轻（数 MB）且无 UI/无 Dock 图标、② 正常输出合法 `GMT1` 设备汇总/心跳二进制包、③ 关闭 stdin 管道后子进程 `<200ms` 自动干净退出（0 残留进程）。

---

## 四、里程碑执行与验收追踪

- [x] **M1**：`trace.log` 体积轮转（代码 + 单测 + `regress.sh`：175/175 单测、0 架构违例、Debug 构建通过）
- [x] **M2**：按 App 禁用多指手势（代码 + 设置 UI + 单测 + `regress.sh`：180/180 单测、0 架构违例、Debug 构建通过）
- [x] **M3**：外接/内建板独立触感与灵敏度（代码 + 设置 UI + 快捷弹窗同步 + 单测 + `regress.sh`：190/190 单测、0 架构违例、Debug 构建通过）
- [x] **M4**：Multitouch 独立轻量辅助进程（代码 + 二进制协议单测 + 子进程冒烟 + `regress.sh`：200/200 单测、0 架构违例、实测挂载 2 设备 1 内建+1 外接、断管 1.3ms / SIGKILL 13.9ms 自退）
- [x] **总验收**：独立只读 Hydrogen 审查（0 P0 / 4 P1 全部修净）→ 全量 `Tools/regress.sh`（200/200 单测、0 架构违例、0 新增 warning）→ `Tools/run.sh` 上屏（主进程 `pid=28934` + 无头辅助进程 `pid=28994` / 11.75MB）→ `trace.log` 健康验证通过
