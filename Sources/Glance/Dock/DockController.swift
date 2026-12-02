import AppKit
import GlanceCore
import SwiftUI

/// Dock 独立无边框悬浮窗（永不抢占 key 焦点：避免 AppKit 吞掉第一击设为 key 或在
/// `_SLPSSetFrontProcessWithOptions` 前抢走前台激活，与 `GlancePanel(keyable: false)` 同理）。
final class DockFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// 禁止 AppKit 把屏外起跑框或带 108pt 透明阴影呼吸区的条带窗框夹回菜单栏/屏内，
    /// 否则 `setFrame(offEdgeFrame)` 会被静默挪偏 Y/X，造成入场斜着滑出 ✗
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    init(level: NSWindow.Level) {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = level
        isReleasedWhenClosed = false
        isFloatingPanel = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isMovable = false
        acceptsMouseMovedEvents = true
        // 默认穿透，仅当指针实际落在玻璃内容区内时由 `syncPanelMousePassthrough` 打开接收，
        // 避免 108pt/96pt 阴影透明呼吸区拦截底层 App 点击 ✓
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    }
}

/// 常驻条带上的**独立渲染槽**（App 加入 / 退出时的丝滑伸缩）。
///
/// 为什么渲染层不再直接遍历 `groups`：增删那一拍我们需要「正在退出的 App 还留在原槽位收拢」，
/// 而 `groups` 是业务名单（索引语义、hover、托盘、稳定槽位全压在它身上），绝不能塞幽灵条目进去 ✗。
/// ⇒ 业务认 `groups`，渲染只认这份槽位表。
struct RunningStripSlot: Identifiable {
    let pid: pid_t
    var group: AppGroup
    var isExiting: Bool
    /// 0 = 收起透明，1 = 完全展开落位（参数驱动，保证系统开启 reduceMotion 时依然可由 MotionPolicy 放行完整弹簧动画）
    var progress: CGFloat
    var id: pid_t { pid }
}

/// Dock 替代条带与窗口预览托盘的控制器（与 `PanelController` 完全隔离）。
@MainActor
final class DockController: ObservableObject {
    @Published var isVisible: Bool = false
    @Published var position: DockPosition = Keys.currentDockPosition
    @Published var groups: [AppGroup] = []
    /// 常驻条带渲染槽（可能含「正在退出」的幽灵槽，`progress` 收到 0 后静默剔除）。
    /// **只供渲染层**：业务一律认 `groups`（见 `RunningStripSlot` 的注释）。
    @Published var runningSlots: [RunningStripSlot] = []
    /// **图标版本号**(2026-11-25 根因 C):后台真的把图标落进账本时 +1,作为 token 传给
    /// `DockRunningIconCell`。它是纯值参数子视图 —— 父视图重算时参数一比特没变就会跳过 `body`,
    /// 于是真 logo 落了账也画不上屏(要等 hover / 重开程序坞才突然变出来 ✗)
    @Published private(set) var iconRevision: Int = 0
    @Published var launchables: [DockAppsProvider.LaunchableApp] = []
    @Published var showingLaunchSegment: Bool = false
    @Published var hoveredAppIndex: Int?
    @Published var hoveredLaunchIndex: Int?
    @Published var hoveredTailToggle: Bool = false
    @Published var selectedWindowIndex: Int = 0
    @Published var isSideChipStackExpanded: Bool = false
    @Published var glassEpoch: Int = 0
    @Published var screenScale: CGFloat = 2
    @Published var metrics: DockMetrics = DockMetrics()
    @Published var stripContentSize: CGSize = .zero
    @Published var trayContentSize: CGSize = .zero
    @Published var trayAvailableSize: CGSize = CGSize(width: 600, height: 600)
    /// 应用启动/提醒衰减状态（key = bundleID），驱动常驻轻探 2 下后静驻与自动隐藏单图标探头。
    @Published private(set) var attentionByBundleID: [String: DockAppAttention] = [:]
    /// 系统原生 Dock AX 树采集到的当前角标文案（key = bundleID，如 `"3"` / `"!"`）。
    @Published private(set) var badgesByBundleID: [String: String] = [:]

    private let attentionMonitor = DockAttentionMonitor()
    let peekChipController = DockPeekChipController()
    private var attentionMonitoringEnabled = false

    /// 供 App 层统一判断是否正处于 Dock / 托盘 / 探头交互态（避免关闭窗口焦点归还中途抢焦）。
    var isInteractionActive: Bool {
        if isVisible && !isShowingPersistentStrip { return true }
        if trayPanel?.isVisible == true { return true }
        if peekChipController.isPeekVisible { return true }
        if isShowingPersistentStrip && (
            hoveredAppIndex != nil || hoveredLaunchIndex != nil || hoveredTailToggle || showingLaunchSegment
        ) {
            return true
        }
        return false
    }

    /// 供 Snapshotter 预拍门禁感知 Dock 托盘是否正在台上（与 Panel 共享可见性保护）。
    var isTrayVisible: Bool {
        trayPanel?.isVisible == true
    }

    /// 打开前回调（供 App 层收起可能开着的 ⌘Tab 面板）。
    var onWillOpen: (() -> Void)?
    /// 收起后回调（通知边缘传感器复位）。
    var onDidDismiss: (() -> Void)?

    // MARK: - 常驻模式状态（ADR-0018 方案 A：悬浮常驻 + 全屏自动避让）

    /// 常驻模式是否开启（与「此刻条带是否真在屏上」无关：全屏避让时仍为 `true`）。
    @Published var isAlwaysOnActive: Bool = false
    /// 是否因**目标屏被全屏占用**而暂时避让（条带收起，但常驻模式仍然开着）。
    @Published var isHiddenForFullscreen: Bool = false
    /// 常驻条带所属的屏（全屏避让期间也保留 ⇒ 退出全屏后能回到同一块屏）。
    @Published var alwaysOnDisplayID: CGDirectDisplayID?
    /// 常驻条带在屏上可见/不可见的**归属变化**回调。
    ///
    /// 参数 = 条带此刻「占住」的那块屏；`nil` 表示条带当前不可见（全屏避让 / 关闭常驻）。
    /// 供 `DockEdgeSensor.ignoredDisplayID` 使用：占住的那块屏不再响应贴边唤起，
    /// 其余屏照常 ⇒ 常驻条带可以靠贴边换屏 ✓
    var onAlwaysOnDisplayStateChanged: ((_ ignoredDisplayID: CGDirectDisplayID?) -> Void)?

    /// **常驻条带此刻是否真的在屏上**（唯一判据）。
    ///
    /// 两种运行态在这里分叉：
    ///   · `true`  ⇒ 常驻条带：dock 层级、`[.canJoinAllSpaces, .transient]`、空闲 0Hz；
    ///   · `false` ⇒ 老行为（自动隐藏，或全屏避让后的贴边临时唤起）：`.popUpMenu`、
    ///     `[.canJoinAllSpaces, .fullScreenAuxiliary, .transient]`、60Hz hover 轮询。
    var isShowingPersistentStrip: Bool { isAlwaysOnActive && !isHiddenForFullscreen }

    /// 常驻态指针离开「交互区 + 近场」的起始时刻（0.26s 宽限后收托盘退回 0Hz）。
    var alwaysOnLeaveStartedAt: CFAbsoluteTime?
    /// 交互期间后台刷到的新名单：等 `endAlwaysOnInteraction` 时再正式落地（防鼠标底下重排）。
    var pendingAlwaysOnGroups: [AppGroup]?
    var pendingAlwaysOnLaunchables: [DockAppsProvider.LaunchableApp]?
    var alwaysOnRefreshWork: DispatchWorkItem?
    var alwaysOnRefreshInFlight: Bool = false
    /// 期间是否有「必须重扫 candidates（Dock plist + LaunchServices）」的请求没被满足。
    /// 在途去重时合并进来，保证这轮最重的活不会因为一次去重就被丢掉 ✓
    var alwaysOnNeedsCandidatesRefresh: Bool = false
    var alwaysOnEvaluateWork: DispatchWorkItem?
    var alwaysOnMoveGlobalMonitor: Any?
    var alwaysOnMoveLocalMonitor: Any?

    /// 单屏常驻的**窗口边界避让**（方案 1A：事件驱动、零轮询）。
    /// 只对当前常驻的那一块屏生效；条带不在屏上时它是完全卸载状态（`disable()`）✓
    let windowReserveGuard = DockWindowReserveGuard()
    /// 条带占位之外再留的余量（pt）—— 0pt 直接贴合玻璃环内侧外缘（与 macOS 原生常驻 Dock 的 visibleFrame 贴边一致，避免留出多余黑沟 ✓）
    static let reservedGap: CGFloat = 0
    /// 常驻图标的**稳定槽位顺序**（按屏记）：新开的 App 追加到末尾，刷新 / 切 App 不跳变。
    /// 只在常驻态使用；自动隐藏模式的 MRU 逻辑一个字都不变 ✓
    var alwaysOnStableOrderByDisplay: [CGDirectDisplayID: [pid_t]] = [:]

    /// 常驻态指针离开交互区的宽限（与 `GlanceCore.DockTriggerMachine.leaveGraceDuration` 同口径）。
    static let alwaysOnLeaveGrace: CFAbsoluteTime = 0.26

    var stripPanel: DockFloatingPanel?
    var stripHostingView: ClickThroughHostingView<DockStripView>?
    var trayPanel: DockFloatingPanel?
    var trayHostingView: ClickThroughHostingView<DockTrayView>?

    var activeScreen: NSScreen?
    var activeDisplayID: CGDirectDisplayID?
    var currentStripContentRect: CGRect?
    var currentTrayContentRect: CGRect?

    // MARK: - 常驻条带增删动效（App 加入/退出时的弹簧伸缩）

    /// morph 代次：任何一次新 morph / 立即同步都会 +1，在途的 start / finish 任务按它校验作废 ✓
    var stripMorphGeneration: Int = 0
    var stripMorphStartWork: DispatchWorkItem?
    var stripMorphFinishWork: DispatchWorkItem?
    /// morph 的**目标**窗框；非 nil = 正活在「包络窗框」里演弹簧（收尾后清空）。
    /// 它同时是「当前是否处于 morph」的唯一判据（`layoutAndShowStrip` 靠它让路）✓
    var stripMorphTargetWindowFrame: CGRect?

    struct CachedGroups {
        var groups: [AppGroup]
        var updatedAt: CFAbsoluteTime
        /// 这份缓存**干净**吗？写入时 `epochAtStart == cacheEpoch` 才置 true；
        /// `scheduleCacheRefreshSoon(markDirty: true)` 打回 false（`updatedAt = 0`）。
        /// `prunePIDFromCache` 剪枝后**不**标脏：剪过的名单依旧是有效名单 ✓
        /// 干净的缓存即使超过 0.4s 也能 0ms 直出（贴边唤起不许为「续鲜」等枚举）✓
        var isFresh: Bool
    }

    /// 按屏预热/续鲜缓存：干净的缓存可 0ms 直出；超时仅作 55ms 极端卡顿兜底，禁止先吐旧名单再现场重排。
    var freshGroupsByDisplay: [CGDirectDisplayID: CachedGroups] = [:]
    private var lastPrewarmStartedAt: [CGDirectDisplayID: CFAbsoluteTime] = [:]
    private var prewarmInFlightDisplays: Set<CGDirectDisplayID> = []
    /// 在途 prewarm 是从哪个 `cacheEpoch` 起跑的、什么时候起跑的。
    /// 用途：① `open` 撞上同 epoch 的在途预热 ⇒ 复用它，不再并起第二趟抢 AX IPC；
    /// ② 预热结果落地时按起跑时刻剪「起跑后才退出的进程」✓
    private var prewarmEpochByDisplay: [CGDirectDisplayID: Int] = [:]
    private var prewarmStartedAtByDisplay: [CGDirectDisplayID: CFAbsoluteTime] = [:]
    var cacheEpoch: Int = 0
    private var recentlyPrunedPIDs: [pid_t: CFAbsoluteTime] = [:]
    private var debouncedRefreshWork: DispatchWorkItem?
    var openFallbackWork: DispatchWorkItem?
    /// 悬停扫过多个 Dock 图标时的 120ms 驻留防抖：未驻留前 0ms 展示已有缓存帧/快照，
    /// 驻留满 120ms 才起重量级 SCStream 实时流与 Snapshotter 补拍，避免扫 4 个图标就轰出 5 条流 + 12 张截屏拖慢切焦 ✓
    var liveCaptureDebounceWork: DispatchWorkItem?
    var openGeneration: Int = 0

    var outsideGlobalClickMonitor: Any?
    var outsideLocalClickMonitor: Any?
    var escGlobalMonitor: Any?
    var escLocalMonitor: Any?
    var clickGateTimer: Timer?
    var hoverPollTimer: Timer?

    /// Safe-Triangle 防误串：上一次指针落在「当前 hoveredAppIndex 图标自身」上的位置（三角形顶点）。
    var lastSafeAnchorPoint: CGPoint?
    /// Safe-Triangle 防误串：斜向移入托盘首次进入宽限的时刻（CFAbsoluteTime）。
    var diagonalHoldStartedAt: CFAbsoluteTime?
    /// Safe-Triangle 防误串：上一帧指针位置（区分「仍在推进」与「已经停住」）。
    var lastMousePoint: CGPoint?
    /// 斜向移入托盘的宽限上限：停住超过这个时长，说明用户真的停在隔壁图标上，放行切换。
    static let diagonalHoldGraceLimit: CFAbsoluteTime = 0.18
    var stripAnimTimer: Timer?
    var trayAnimTimer: Timer?
    var hasRevealedInSession: Bool = false
    var isEnteringStrip: Bool = false
    var isExitingStrip: Bool = false
    var animStartFrame: CGRect = .zero
    var animTargetFrame: CGRect = .zero
    var animStartAlpha: CGFloat = 0
    var animTargetAlpha: CGFloat = 1
    var animStartedAt: CFAbsoluteTime = 0
    var animDuration: Double = 0.22
    private var observers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    init() {
        installSystemObservers()
        // 避让守卫万一发现目标屏其实处于全屏（我们自己没判到）⇒ 立刻重评，让条带让位
        windowReserveGuard.onFullscreenDetected = { [weak self] in
            self?.scheduleAlwaysOnFullscreenEvaluation(delay: 0.05)
        }
        setupAttentionPipeline()
    }

    deinit {
        // 4 枚定时器都要显式 invalidate：主 run loop 持有 Timer 本身，不 invalidate 就一直躺着跑
        // （常驻态那条 60Hz 的尤其贵）✗
        stripAnimTimer?.invalidate()
        trayAnimTimer?.invalidate()
        clickGateTimer?.invalidate()
        hoverPollTimer?.invalidate()
        // 增删动效的两个在途任务也要显式取消：它们各自持有一份 self 弱引用 + 捕获的代次，
        // 不取消就得在队列里白躺到 0.36s（与上面 4 枚定时器同一条纪律）✓
        stripMorphStartWork?.cancel()
        stripMorphFinishWork?.cancel()
        // 4 枚点击/Esc 监听同理：不移除就永久挂着闭包（P3 deinit 泄漏）✗
        if let monitor = outsideGlobalClickMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = outsideLocalClickMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = escGlobalMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = escLocalMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = alwaysOnMoveGlobalMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = alwaysOnMoveLocalMonitor {
            NSEvent.removeMonitor(monitor)
        }
        // 常驻避让守卫不需要在这里叫 disable()：`deinit` 是非隔离上下文，而它自己的
        // `deinit` 会完整拆掉 AXObserver source / workspace observer / 一次性 mouseUp 监听 /
        // 防抖任务（见 DockWindowReserveGuard.deinit）⇒ 本对象释放时一并清干净 ✓
        for token in observers {
            NotificationCenter.default.removeObserver(token)
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        for token in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(token)
        }
    }

    var activeHoveredGroup: AppGroup? {
        guard !showingLaunchSegment,
              let idx = hoveredAppIndex,
              groups.indices.contains(idx) else {
            return nil
        }
        return groups[idx]
    }

    /// 当前 hover 的那一格对应哪个 App。**身份是 PID**：稳定顺序下同一个下标随时可能换成别的 App
    /// （渲染槽里还可能有正在退出的幽灵槽），按下标点确认会点错 ✗
    var hoveredAppPID: pid_t? {
        guard let idx = hoveredAppIndex, groups.indices.contains(idx) else { return nil }
        return groups[idx].pid
    }

    var showsTailToggleButton: Bool {
        !launchables.isEmpty || showingLaunchSegment
    }

    // MARK: - 公开生命周期接口

    /// 开启或关闭程序坞应用提醒微动效（常驻轻探 + 自动隐藏单图标探头与静态微光边线）。
    func setAttentionMonitoringEnabled(_ enabled: Bool) {
        attentionMonitoringEnabled = enabled
        if enabled {
            attentionMonitor.start()
            syncEdgeBeacon()
        } else {
            attentionMonitor.stop()
            peekChipController.hideAll()
            attentionByBundleID = [:]
            badgesByBundleID = [:]
        }
    }

    func dismissAttention(bundleID: String) {
        attentionMonitor.dismiss(bundleID: bundleID)
    }

    private func setupAttentionPipeline() {
        attentionMonitor.onStateChanged = { [weak self] states, badges, newlyPulsed in
            guard let self else { return }
            self.attentionByBundleID = states
            self.badgesByBundleID = badges

            // 自动隐藏态且主条带未展开时，由屏边单图标毛玻璃探头轻唤 2.5 秒后自动收回
            if self.attentionMonitoringEnabled,
               !self.isShowingPersistentStrip,
               !self.isVisible,
               let latestBid = newlyPulsed.last,
               let item = states[latestBid],
               let screen = CursorScreenAnchor.cursorScreen ?? NSScreen.main {
                self.peekChipController.showPeek(
                    bundleID: latestBid,
                    kind: item.kind,
                    badgeLabel: item.badgeLabel ?? badges[latestBid],
                    position: Keys.currentDockPosition,
                    screen: screen
                )
            } else {
                // 当前正在展示（或待展示）的探头应用已就绪/已切到前台并清零状态时，立即收回探头
                if let currentPeekBid = self.peekChipController.currentPeekBundleID,
                   states[currentPeekBid] == nil {
                    self.peekChipController.hidePeek(animated: true)
                }
                self.syncEdgeBeacon()
            }
        }

        peekChipController.onActivateApp = { [weak self] bundleID, pid in
            guard let self else { return }
            self.attentionMonitor.dismiss(bundleID: bundleID)
            if let pid, NSRunningApplication(processIdentifier: pid) != nil {
                WindowFocuser.activateApp(pid: pid)
            } else if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                WindowFocuser.activateApp(pid: app.processIdentifier)
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
        }

        peekChipController.onDismissAttention = { [weak self] bundleID in
            self?.attentionMonitor.dismiss(bundleID: bundleID)
            self?.syncEdgeBeacon()
        }

        peekChipController.onPeekDidHide = { [weak self] in
            self?.syncEdgeBeacon()
        }
    }

    func syncEdgeBeacon() {
        let shouldShow = attentionMonitoringEnabled
            && !isShowingPersistentStrip
            && !isVisible
            && attentionMonitor.hasQuietHold
        let screen = CursorScreenAnchor.cursorScreen ?? NSScreen.main
        peekChipController.syncBeacon(
            shouldShow: shouldShow,
            accentBundleID: attentionMonitor.mostRecentQuietHoldBundleID,
            position: Keys.currentDockPosition,
            screen: screen
        )
    }

    func prewarm(on displayID: CGDirectDisplayID) {
        // 常驻态：**换屏的目标屏**必须允许预热（否则新屏要等一次真实枚举才有名单，P2）；
        // 只要不是「常驻且目标就是当前常驻屏」，其余口径与老行为一致 ✓
        guard !isVisible || (isAlwaysOnActive && displayID != alwaysOnDisplayID) else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if let last = lastPrewarmStartedAt[displayID], now - last < 0.15 {
            return
        }
        guard !prewarmInFlightDisplays.contains(displayID),
              let screen = Self.screen(for: displayID) else {
            return
        }

        lastPrewarmStartedAt[displayID] = now
        prewarmInFlightDisplays.insert(displayID)
        let epochAtStart = cacheEpoch
        prewarmEpochByDisplay[displayID] = epochAtStart
        prewarmStartedAtByDisplay[displayID] = now

        Task.detached(priority: .userInitiated) {
            let raw = WindowEnumerator.rawGroups(on: screen, includeMinimized: true)
            let candidates = DockAppsProvider.computeCandidates()
            let running = DockAppsProvider.computeRunningSet()

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.prewarmInFlightDisplays.remove(displayID)
                let startedAt = self.prewarmStartedAtByDisplay.removeValue(forKey: displayID) ?? now
                self.prewarmEpochByDisplay.removeValue(forKey: displayID)
                guard let currentScreen = Self.screen(for: displayID) else {
                    return
                }
                let ordered = WindowEnumerator.orderByMRU(raw, on: currentScreen)
                // ★★ 2026-11-27:无论 epoch 变没变都先**洗掉死进程**再落地 ——
                //   刚退出的 App 的 `didTerminate` 可能还排在队列里，靠它剪是赶不上这一趟的 ✗
                let cleaned = self.filterAliveGroups(ordered, prunedSince: startedAt)
                DockAppsProvider.storeCandidates(candidates)
                DockAppsProvider.storeRunningSet(running)
                if epochAtStart == self.cacheEpoch {
                    self.freshGroupsByDisplay[displayID] = CachedGroups(
                        groups: cleaned,
                        updatedAt: CFAbsoluteTimeGetCurrent(),
                        isFresh: true
                    )
                }
                // ★★ 2026-11-27:贴边唤起的 `open` 正在等名单（兜底还没吐）⇒ 直接把预热结果交接过去，
                //   省掉一趟重复枚举 + 90ms 兜底的卡顿 ✓
                if epochAtStart == self.cacheEpoch,
                   self.isVisible,
                   !self.isShowingPersistentStrip,
                   self.activeDisplayID == displayID {
                    self.handleOpenEnumerationResult(
                        ordered: ordered,
                        running: running,
                        displayID: displayID,
                        generation: self.openGeneration,
                        startedAt: startedAt
                    )
                }
            }
        }
    }

    func open(on displayID: CGDirectDisplayID) {
        // 常驻态分流（ADR-0018 方案 A）：
        //   · 已在别的屏上常驻 ⇒ 这次贴边是「换屏」，走 moveAlwaysOn（原地换屏、不播退场动画）；
        //   · 正在本屏常驻 ⇒ 条带已经在了，open 无事可做；
        //   · 仅「本屏因全屏避让而收起」时才落到下面的临时唤起流程 ✓
        if isAlwaysOnActive {
            if displayID != alwaysOnDisplayID {
                moveAlwaysOn(to: displayID)
                return
            }
            if isShowingPersistentStrip {
                return
            }
        }
        if isVisible && activeDisplayID == displayID {
            return
        }
        guard let screen = Self.screen(for: displayID) else {
            glog("[Dock] 未找到 displayID=\(displayID) 对应的 NSScreen，取消打开")
            return
        }

        onWillOpen?()
        peekChipController.hideAll()

        // 若正在播退场动画，立刻中断并准备原地滑回（无缝可打断）
        let resumingFromExit = isExitingStrip && (stripPanel?.isVisible == true)
        stopStripAnimation()
        stopTrayAnimation()
        openFallbackWork?.cancel()
        openFallbackWork = nil

        if isVisible || (trayPanel?.isVisible == true) {
            hideTray()
        }
        syncPanelMousePassthrough()

        activeScreen = screen
        activeDisplayID = displayID
        position = Keys.currentDockPosition
        openGeneration &+= 1
        let gen = openGeneration
        if !resumingFromExit {
            glassEpoch &+= 1
        }
        hasRevealedInSession = false

        showingLaunchSegment = false
        hoveredAppIndex = nil
        hoveredLaunchIndex = nil
        hoveredTailToggle = false
        selectedWindowIndex = 0
        isSideChipStackExpanded = false
        resetDiagonalGuard()
        isVisible = true
        LivePreviewPool.shared.setAccepting(true, owner: .dock, gateDelay: 0)
        screenScale = screen.backingScaleFactor

        launchables = DockAppsProvider.launchables(excluding: DockAppsProvider.runningSet())

        installMonitors()
        startHoverPolling()

        let now = CFAbsoluteTimeGetCurrent()
        // ★★ 2026-11-27:缓存**干净**（没被标脏，剪枝过的名单依旧有效）就 0ms 直出，
        //   不再卡「0.4s 有效期」—— 贴边唤起为一次无意义的「续鲜」等枚举是纯浪费 ✗
        if let cached = freshGroupsByDisplay[displayID],
           cached.isFresh || now - cached.updatedAt <= 0.4 {
            let alive = filterAliveGroups(cached.groups)
            // 干净的缓存就算这次全员被洗掉（例如刚全部退出）也直出，别把用户押在枚举上 ✓
            if !alive.isEmpty || cached.isFresh {
                groups = isAlwaysOnActive
                    ? mergeAlwaysOnStableOrder(fresh: alive, displayID: displayID)
                    : alive
                layoutAndShowStrip(on: screen)
                pollHover()
            }
            // 干净但久未续鲜：补一趟**不改顺序**的轻量复核（只剔幽灵 + 同步窗口数）✓
            // 已有同 epoch 在途预热时让它去干，不重复枚举 ✓
            if now - cached.updatedAt > 0.4,
               !prewarmInFlightDisplays.contains(displayID) {
                let startedAt = now
                Task.detached(priority: .utility) {
                    let raw = WindowEnumerator.rawGroups(on: screen, includeMinimized: true)
                    let running = DockAppsProvider.computeRunningSet()

                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        let targetScreen = Self.screen(for: displayID) ?? screen
                        let ordered = WindowEnumerator.orderByMRU(raw, on: targetScreen)
                        DockAppsProvider.storeRunningSet(running)
                        self.handleOpenEnumerationResult(
                            ordered: ordered,
                            running: running,
                            displayID: displayID,
                            generation: gen,
                            startedAt: startedAt
                        )
                    }
                }
            }
            return
        }

        let hasCachedAlive = !filterAliveGroups(freshGroupsByDisplay[displayID]?.groups ?? []).isEmpty
        let fallbackWork = DispatchWorkItem { [weak self] in
            guard let self,
                  self.isVisible,
                  gen == self.openGeneration,
                  !self.hasRevealedInSession,
                  let currentScreen = Self.screen(for: displayID) ?? self.activeScreen else {
                return
            }
            // ★★ 2026-11-27:兜底也是「上屏」的路径，一样要洗掉已退出的进程（通知还在队列里）✗
            let aliveFallback = self.filterAliveGroups(self.freshGroupsByDisplay[displayID]?.groups ?? [])
            self.groups = self.isAlwaysOnActive
                ? self.mergeAlwaysOnStableOrder(fresh: aliveFallback, displayID: displayID)
                : aliveFallback
            self.layoutAndShowStrip(on: currentScreen)
            self.pollHover()
        }
        openFallbackWork = fallbackWork
        // 有可用旧缓存时 55ms 即可兜底；彻底无缓存（休眠唤醒 / 换屏 / 重启后冷启）时别在 55ms
        // 急着吐出一块 120pt 高的「无本屏窗口」小方块（随后真名单落地猛涨高度会闪跳），给真枚举 0.18s 一次到位 ✓
        let fallbackDelay: TimeInterval = hasCachedAlive ? 0.055 : 0.18
        DispatchQueue.main.asyncAfter(deadline: .now() + fallbackDelay, execute: fallbackWork)

        let epochAtStart = cacheEpoch
        let startedAt = now

        // ★★ 2026-11-27:贴边停驻期间 prewarm 已在途且 epoch 未变 ⇒ 复用它（它落地时会直接
        //   把结果交接给本趟 open），再起第二趟只会两条并发枚举互抢 AX IPC，把延迟拉爆 ✗
        if prewarmInFlightDisplays.contains(displayID),
           prewarmEpochByDisplay[displayID] == cacheEpoch {
            return
        }

        Task.detached(priority: .userInitiated) {
            let raw = WindowEnumerator.rawGroups(on: screen, includeMinimized: true)
            let candidates = DockAppsProvider.computeCandidates()
            let running = DockAppsProvider.computeRunningSet()

            await MainActor.run { [weak self] in
                guard let self else { return }
                let targetScreen = Self.screen(for: displayID) ?? self.activeScreen ?? screen
                let ordered = WindowEnumerator.orderByMRU(raw, on: targetScreen)
                // ★★ 2026-11-25:新冒出来的 App(刚启动 / 刚从无窗变有窗)先派后台预热图标 ——
                //   已命中 bundleID 二级缓存的当场 0ms 回填,其余抢在用户看到白纸之前落账 ✓
                IconProvider.prewarmMissing(for: ordered.map { (pid: $0.pid, bundleID: $0.bundleID) })
                DockAppsProvider.storeCandidates(candidates)
                DockAppsProvider.storeRunningSet(running)
                if epochAtStart == self.cacheEpoch {
                    self.freshGroupsByDisplay[displayID] = CachedGroups(
                        groups: self.filterAliveGroups(ordered, prunedSince: startedAt),
                        updatedAt: CFAbsoluteTimeGetCurrent(),
                        isFresh: true
                    )
                }
                self.handleOpenEnumerationResult(
                    ordered: ordered,
                    running: running,
                    displayID: displayID,
                    generation: gen,
                    startedAt: startedAt
                )
            }
        }
    }

    // MARK: - 真实枚举回流（open / prewarm 共用入口）

    /// 三条纪律：
    ///   1. **先剔死进程**（`filterAliveGroups`）：`didTerminate` 通知可能还排在队列里，
    ///      刚退出的微信不能指望它剪，直接按 `runningApplications.isTerminated` 判 ✓
    ///   2. **首屏之后不重排**：`hasRevealedInSession == true` 时冻结已有顺序，
    ///      只按 PID 剔除幽灵 / 原地换新 `AppGroup`（仅窗口数变化时连窗框都不碰）✓
    ///   3. 任何一次回流都作废兜底任务，避免陈旧兜底在真名单之后又把幽灵吐回来 ✓
    private func handleOpenEnumerationResult(
        ordered: [AppGroup],
        running: Set<String>,
        displayID: CGDirectDisplayID,
        generation: Int,
        startedAt: CFAbsoluteTime
    ) {
        guard isVisible,
              generation == openGeneration,
              activeDisplayID == displayID,
              let currentScreen = Self.screen(for: displayID) ?? activeScreen else {
            return
        }

        openFallbackWork?.cancel()
        openFallbackWork = nil

        let cleaned = filterAliveGroups(ordered, prunedSince: startedAt)
        let resolvedGroups = isAlwaysOnActive
            ? mergeAlwaysOnStableOrder(fresh: cleaned, displayID: displayID)
            : cleaned

        // a) 首屏还没上屏 ⇒ 直接按本轮枚举落名单（这是唯一允许「整块换」的时刻）✓
        guard hasRevealedInSession else {
            groups = resolvedGroups
            launchables = DockAppsProvider.launchables(excluding: running)
            layoutAndShowStrip(on: currentScreen)
            pollHover()
            return
        }

        // b) 已上屏但当前是空名单（兜底吐了个空）⇒ 整块补上，同样不许空屏
        guard !groups.isEmpty || resolvedGroups.isEmpty else {
            groups = resolvedGroups
            launchables = DockAppsProvider.launchables(excluding: running)
            layoutAndShowStrip(on: currentScreen)
            pollHover()
            return
        }

        // c) 已上屏：**冻结已有顺序**，只按 PID 剔幽灵 / 原地换新事实（鼠标底下重排 = 跳）✓
        var freshByPID: [pid_t: AppGroup] = [:]
        freshByPID.reserveCapacity(resolvedGroups.count)
        for group in resolvedGroups where freshByPID[group.pid] == nil {
            freshByPID[group.pid] = group
        }
        var updated: [AppGroup] = []
        updated.reserveCapacity(groups.count)
        var removedPIDs: [pid_t] = []
        var windowsChanged = false
        for existing in groups {
            guard let fresh = freshByPID[existing.pid] else {
                removedPIDs.append(existing.pid)
                continue
            }
            if fresh.windows.count != existing.windows.count { windowsChanged = true }
            updated.append(fresh)
        }
        guard !removedPIDs.isEmpty || windowsChanged else { return }

        let hoveredPIDNow: pid_t? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].pid : nil }
        groups = updated
        launchables = DockAppsProvider.launchables(excluding: running)

        if !removedPIDs.isEmpty {
            // 与 `prunePIDFromVisibleAutoHideGroups` 同一口径修 hover / 托盘 / 选中窗
            if let hoveredPIDNow, !removedPIDs.contains(hoveredPIDNow),
               let newIndex = groups.firstIndex(where: { $0.pid == hoveredPIDNow }) {
                hoveredAppIndex = newIndex
                let windowCount = groups[newIndex].windows.count
                selectedWindowIndex = min(selectedWindowIndex, max(0, windowCount - 1))
                if trayPanel?.isVisible == true {
                    updateTray(for: newIndex, on: currentScreen)
                }
            } else if hoveredPIDNow != nil {
                hoveredAppIndex = nil
                selectedWindowIndex = 0
                isSideChipStackExpanded = false
                hideTray()
            }
            layoutAndShowStrip(on: currentScreen)
        } else {
            // PID 集合没变、只有窗口数变了 ⇒ 只换槽里的 group，**不碰窗框**（一个像素都不挪）✓
            refreshRunningSlotGroups()
        }
    }

    func dismiss(reason: String, instantTrayHide: Bool = false) {
        guard isVisible else { return }
        // 常驻条带**不可被 dismiss 收走**（ADR-0018 方案 A 的硬约束）：常驻态下外面那些
        // 「互斥/配置变更」调用一律降级为「只收托盘」，条带原地不动。
        // 真要关掉常驻必须走 `setAlwaysOnMode(false)` ✓
        if isShowingPersistentStrip {
            if isTraceEnabled { glog("[Dock] 常驻态 dismiss 降级为仅收托盘: \(reason)") }
            dismissTrayOnly(reason: reason)
            return
        }
        if isTraceEnabled { glog("[Dock] 收起: \(reason)") }
        isVisible = false
        openGeneration &+= 1
        let dismissGen = openGeneration

        openFallbackWork?.cancel()
        openFallbackWork = nil
        liveCaptureDebounceWork?.cancel()
        liveCaptureDebounceWork = nil
        if !instantTrayHide {
            LivePreviewPool.shared.stopAll(reason: "程序坞关闭", owner: .dock)
        }
        stopHoverPolling()
        stopClickGateTimer()
        removeMonitors()
        stopStripAnimation()
        stopTrayAnimation()

        // 退场动画期间立即释放事件穿透，不挡用户后续点击
        stripPanel?.ignoresMouseEvents = true
        trayPanel?.ignoresMouseEvents = true

        let savedPosition = position
        let savedStripSize = stripContentSize
        let hadTrayVisible = !instantTrayHide
            && (trayPanel?.isVisible == true)
            && ((trayPanel?.alphaValue ?? 0) > 0.01)
        let trayStartAlpha = trayPanel?.alphaValue ?? 0
        let hadStripVisible = (stripPanel?.isVisible == true) && ((stripPanel?.alphaValue ?? 0) > 0.01)

        // 退场动画期间冻结视觉 @Published 状态，避免第 0 帧触发全体图标弹簧落位与托盘闪空
        currentStripContentRect = nil
        currentTrayContentRect = nil
        activeScreen = nil
        activeDisplayID = nil

        onDidDismiss?()

        let finalizeHide: () -> Void = { [weak self] in
            guard let self, self.openGeneration == dismissGen else { return }
            self.isExitingStrip = false
            self.trayPanel?.alphaValue = 0
            self.trayPanel?.orderOut(nil)
            self.trayPanel?.ignoresMouseEvents = true
            self.stripPanel?.alphaValue = 0
            self.stripPanel?.orderOut(nil)
            self.stripPanel?.ignoresMouseEvents = true
            self.hoveredAppIndex = nil
            self.hoveredLaunchIndex = nil
            self.hoveredTailToggle = false
            self.selectedWindowIndex = 0
            self.isSideChipStackExpanded = false
            self.showingLaunchSegment = false
            self.resetDiagonalGuard()
            self.trayContentSize = .zero
            self.groups = []
            // 渲染槽一并清空（否则退场后还提着一位幽灵槽的 group）
            self.syncRunningSlotsImmediately()
            self.glassEpoch &+= 1
            self.scheduleCacheRefreshSoon(markDirty: false)
            self.syncEdgeBeacon()
        }

        guard hadStripVisible, let panel = stripPanel else {
            finalizeHide()
            return
        }

        if !hadTrayVisible {
            trayPanel?.alphaValue = 0
            trayPanel?.orderOut(nil)
            trayPanel?.ignoresMouseEvents = true
        }

        let startFrame = panel.frame
        let exitFrame = offEdgeFrame(
            for: startFrame,
            contentSize: savedStripSize,
            position: savedPosition
        )
        animateStrip(
            from: startFrame,
            to: exitFrame,
            fromAlpha: panel.alphaValue,
            toAlpha: 0,
            duration: instantTrayHide ? 0.11 : 0.16,
            entering: false,
            trayFadeOutFromAlpha: hadTrayVisible ? trayStartAlpha : nil,
            trayFadeOutDuration: 0.10,
            generation: dismissGen,
            completion: finalizeHide
        )
    }

    // MARK: - 系统监听与缓存续鲜

    /// 按**进程存活**洗一遍名单：`didTerminate` 通知还在队列里排队时，缓存/枚举结果里
    /// 依旧会带着刚退出的 App（病例 2026-11-27：微信刚退出就贴边唤起，它死死钉在排头第一位）✗
    ///
    /// - Parameter prunedSince: 非 nil 时额外剪掉「这时刻之后被通知显式剪过的 PID」
    ///   （通知比枚举晚到那一类：缓存 epoch 已变，枚举还在路上）✓
    private func filterAliveGroups(_ list: [AppGroup], prunedSince: CFAbsoluteTime? = nil) -> [AppGroup] {
        let alivePIDs = Set(
            NSWorkspace.shared.runningApplications.lazy
                .filter { !$0.isTerminated }
                .map(\.processIdentifier)
        )
        let pruned = prunedSince.map { activePrunedPIDs(since: $0) } ?? []
        return list.filter { alivePIDs.contains($0.pid) && !pruned.contains($0.pid) }
    }

    /// 自动隐藏态（非常驻）：terminate / hide 时**立即**从当前屏幕上的条带名单里剪掉该 PID。
    ///
    /// 病例（2026-11-27）：老三段只调了 `prunePIDFromCache`（剪后台缓存），
    /// 屏幕上正在显示的 `groups` 一个字没动 ⇒ 已退出的 App 直到下一次真实枚举才消失 ✗
    private func prunePIDFromVisibleAutoHideGroups(_ pid: pid_t) {
        guard !isAlwaysOnActive, isVisible, !isExitingStrip,
              groups.contains(where: { $0.pid == pid }) else { return }

        // hover 身份按 **PID** 记：删项后下标会错位，按下标重映射必然点错 App ✗
        let hoveredPIDNow: pid_t? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].pid : nil }
        var remaining = groups
        remaining.removeAll { $0.pid == pid }
        groups = remaining

        if let hoveredPIDNow, hoveredPIDNow != pid,
           let newIndex = groups.firstIndex(where: { $0.pid == hoveredPIDNow }) {
            hoveredAppIndex = newIndex
            let windowCount = groups[newIndex].windows.count
            selectedWindowIndex = min(selectedWindowIndex, max(0, windowCount - 1))
            if trayPanel?.isVisible == true, let screen = activeScreen {
                updateTray(for: newIndex, on: screen)
            }
        } else if hoveredPIDNow != nil {
            hoveredAppIndex = nil
            selectedWindowIndex = 0
            isSideChipStackExpanded = false
            hideTray()
        }

        // 立刻重排：`layoutAndShowStrip` 内部会把 `runningSlots` 同步成新名单（无幽灵槽）✓
        if let screen = activeScreen ?? activeDisplayID.flatMap(Self.screen(for:)) {
            layoutAndShowStrip(on: screen)
        }
    }

    private func prunePIDFromCache(_ pid: pid_t) {
        cacheEpoch &+= 1
        let now = CFAbsoluteTimeGetCurrent()
        recentlyPrunedPIDs[pid] = now
        recentlyPrunedPIDs = recentlyPrunedPIDs.filter { now - $0.value <= 2.0 }
        for displayID in freshGroupsByDisplay.keys {
            freshGroupsByDisplay[displayID]?.groups.removeAll { $0.pid == pid }
        }
    }

    func activePrunedPIDs(since timestamp: CFAbsoluteTime) -> Set<pid_t> {
        var result: Set<pid_t> = []
        for (pid, prunedAt) in recentlyPrunedPIDs where prunedAt >= timestamp {
            result.insert(pid)
        }
        return result
    }

    func scheduleCacheRefreshSoon(markDirty: Bool) {
        cacheEpoch &+= 1
        if markDirty {
            for displayID in freshGroupsByDisplay.keys {
                freshGroupsByDisplay[displayID]?.updatedAt = 0
                // 标脏 = 名单不再可信，下次唤起必须重枚举；干净的缓存才能 0ms 直出 ✓
                freshGroupsByDisplay[displayID]?.isFresh = false
            }
        }
        guard !isVisible else { return }
        debouncedRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isVisible else { return }
            self.refreshAllDisplaysCacheInBackground()
        }
        debouncedRefreshWork = work
        // 避开切焦后 0~400ms 的目标 App 激活窗口（旧 0.15s 会在 Chrome/ELYTerminal 刚激活时立刻去扫 kAXWindowsAttribute 争抢 IPC ✓）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    private func refreshAllDisplaysCacheInBackground() {
        let screensSnapshot: [(CGDirectDisplayID, NSScreen)] = NSScreen.screens.compactMap { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            return (num.uint32Value, screen)
        }
        guard !screensSnapshot.isEmpty else { return }
        let epochAtStart = cacheEpoch

        Task.detached(priority: .utility) {
            let rawByDisplay: [(CGDirectDisplayID, NSScreen, [AppGroup])] = screensSnapshot.map { displayID, screen in
                (displayID, screen, WindowEnumerator.rawGroups(on: screen, includeMinimized: true))
            }
            let candidates = DockAppsProvider.computeCandidates()
            let running = DockAppsProvider.computeRunningSet()

            await MainActor.run { [weak self] in
                guard let self, epochAtStart == self.cacheEpoch else { return }
                DockAppsProvider.storeCandidates(candidates)
                DockAppsProvider.storeRunningSet(running)
                let updatedAt = CFAbsoluteTimeGetCurrent()
                for (displayID, originalScreen, raw) in rawByDisplay {
                    let currentScreen = Self.screen(for: displayID) ?? originalScreen
                    let ordered = WindowEnumerator.orderByMRU(raw, on: currentScreen)
                    self.freshGroupsByDisplay[displayID] = CachedGroups(
                        groups: self.filterAliveGroups(ordered),
                        updatedAt: updatedAt,
                        isFresh: true
                    )
                }
            }
        }
    }

    private func installSystemObservers() {
        let lockToken = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 锁屏：常驻模式**不关**（解锁后就该还在），只把临时交互收一下；
                // 锁屏伴随的屏幕休眠会走 screensDidSleepNotification，唤醒时 resync 接回来 ✓
                if self.isAlwaysOnActive {
                    self.endAlwaysOnInteraction(exitLaunchSegment: true)
                    return
                }
                self.dismiss(reason: "锁屏")
            }
        }
        distributedObservers.append(lockToken)

        let wsCenter = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            let token = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    // 休眠：常驻态只收临时交互，**不清 isAlwaysOnActive**（唤醒后恢复）✓
                    if self.isAlwaysOnActive {
                        self.endAlwaysOnInteraction(exitLaunchSegment: true)
                        return
                    }
                    self.dismiss(reason: "系统休眠")
                }
            }
            observers.append(token)
        }

        // 唤醒：常驻态接回条带；自动隐藏态顺手后台预热缓存，避免久置唤醒后首次贴边冷启空窗 ✓
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            let token = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.isAlwaysOnActive {
                        self.resyncAlwaysOnAfterWake()
                    } else {
                        self.scheduleCacheRefreshSoon(markDirty: false)
                    }
                }
            }
            observers.append(token)
        }

        // 退出 / 隐藏：同步立刻从所有屏缓存中剪掉该 PID，并做轻防抖后台续鲜。
        // 常驻态还要**立即**从条带名单里剪掉并原地重排（不等后台枚举）✓
        for name in [
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
        ] {
            let token = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let pid {
                        self.prunePIDFromCache(pid)
                    }
                    if self.isAlwaysOnActive {
                        if let pid {
                            self.prunePIDFromAlwaysOnGroups(pid)
                        }
                        // 退出可能是被卸载 ⇒ 顺手重扫 candidates；隐藏只是状态变化 ⇒ 不重扫 ✓
                        let needsCandidates = (name == NSWorkspace.didTerminateApplicationNotification)
                        self.refreshAlwaysOnGroupsSoon(includeCandidates: needsCandidates)
                    } else if let pid {
                        // ★★ 2026-11-27:自动隐藏态（用户默认口径）也得把**屏幕上正在显示的**名单
                        //   就地剪一遍 —— 只剪后台缓存的话，已退出的 App 会一直钉在排头第一位 ✗
                        self.prunePIDFromVisibleAutoHideGroups(pid)
                    }
                    self.scheduleCacheRefreshSoon(markDirty: false)
                }
            }
            observers.append(token)
        }

        // 激活 / 启动 / 取消隐藏 / 切空间：标脏缓存并在关闭态下轻防抖（0.15s）后台续鲜；
        // 常驻态额外重评全屏避让（切换全屏 App / 切 Space 都会走这里）并防抖续鲜名单 ✓
        for name in [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
        ] {
            let token = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.scheduleCacheRefreshSoon(markDirty: true)
                    if self.isAlwaysOnActive {
                        self.scheduleAlwaysOnFullscreenEvaluation()
                        // 只有「新 App 起来了」才需要重扫 Dock plist / LaunchServices；
                        // 切 App / 取消隐藏 / 换 Space 只刷窗口名单（didActivate 一天上千次，重扫太贵）✓
                        let needsCandidates = (name == NSWorkspace.didLaunchApplicationNotification)
                        self.refreshAlwaysOnGroupsSoon(includeCandidates: needsCandidates)
                    }
                }
            }
            observers.append(token)
        }

        let screenToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.freshGroupsByDisplay.removeAll()
                self.lastPrewarmStartedAt.removeAll()
                self.prewarmInFlightDisplays.removeAll()
                self.prewarmEpochByDisplay.removeAll()
                self.prewarmStartedAtByDisplay.removeAll()
                self.debouncedRefreshWork?.cancel()
                self.debouncedRefreshWork = nil
                self.cacheEpoch &+= 1
                // 常驻态：重新解析目标屏 + 重评全屏 + 原地重排，**不** dismiss 掉常驻模式 ✓
                if self.isAlwaysOnActive {
                    self.handleAlwaysOnScreenParametersChanged()
                    return
                }
                if self.isVisible {
                    self.dismiss(reason: "屏幕参数变化")
                }
                // 屏参变化清完旧屏缓存后立即排一趟后台预热，下次贴边直接 0ms 热出 ✓
                self.scheduleCacheRefreshSoon(markDirty: false)
            }
        }
        observers.append(screenToken)

        let iconToken = NotificationCenter.default.addObserver(
            forName: IconProvider.iconCacheDidFill,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // ★★ 2026-11-25 根因 C:即使此刻 `!isVisible` 也要自增 —— 下一局首次求值时就是新值,
                //   不会把旧 token 带过去 ✓(自增本身只是几纳秒,不值得为它加条件)
                self.iconRevision &+= 1
                guard self.isVisible else { return }
                self.objectWillChange.send()
            }
        }
        observers.append(iconToken)
    }

    static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
                .uint32Value == displayID
        }
    }
}
