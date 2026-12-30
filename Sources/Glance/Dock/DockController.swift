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

struct DockAppDropState: Equatable {
    enum Target: Equatable {
        case running(pid: pid_t)
        case launchable(id: String)
    }

    let target: Target
    let appName: String
    let appURL: URL
    let bundleID: String?
    let runningPID: pid_t?
    let decision: DockAppFileDropDecision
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
    /// 环内内容 3D 翻牌角（0 = 正对用户；±`PanelMetrics.ringFlipLimit` = 侧立不可见；只翻内容，绝不转玻璃壳）。
    @Published var segmentFlipAngle: Double = 0
    /// 本次段切换的目标段（点击瞬间即更新，供环尾图标立即响应用；`showingLaunchSegment` 在 88° 侧立中点翻换）。
    @Published var segmentFlipTarget: Bool = false
    @Published var hoveredAppIndex: Int?
    @Published var hoveredLaunchIndex: Int?
    @Published var hoveredTailToggle: Bool = false
    @Published var showsTrashButton: Bool = Keys.isDockShowTrash
    @Published var hoveredTrash: Bool = false
    @Published var trashDropAction: DockTrashDropAction = .none
    @Published var trashDropFeedbackMessage: String? = nil
    @Published var activeAppDrop: DockAppDropState? = nil
    @Published var isDragHoveringTailToggle: Bool = false
    @Published var selectedWindowIndex: Int = 0
    @Published var isSideChipStackExpanded: Bool = false
    @Published var glassEpoch: Int = 0
    @Published var screenScale: CGFloat = 2
    @Published var metrics: DockMetrics = DockMetrics()
    @Published var stripContentSize: CGSize = .zero
    @Published var trayContentSize: CGSize = .zero
    @Published var trayAvailableSize: CGSize = CGSize(width: 600, height: 600)
    /// Tier-2 滑轨流体视口状态（仅 `.rail` 启用包络零 `setFrame` 滑移；`.row` 保持 false 完全不变）。
    @Published var isFluidEnvelopeActive: Bool = false
    @Published var trayEnvelopeSize: CGSize = .zero
    @Published var trayTargetOriginInEnvelope: CGPoint = .zero
    @Published var trayTargetContentSize: CGSize = .zero
    @Published var traySlideEpoch: Int = 0
    /// 应用启动/提醒衰减状态（key = bundleID），驱动常驻轻探 2 下后静驻与自动隐藏单图标探头。
    @Published private(set) var attentionByBundleID: [String: DockAppAttention] = [:]
    /// 系统原生 Dock AX 树采集到的当前角标文案（key = bundleID，如 `"3"` / `"!"`）。
    @Published private(set) var badgesByBundleID: [String: String] = [:]
    /// 探头归位接力期间暂时隐藏条带内对应图标，防止 0.20s 过渡期内出现双影。
    @Published var handoffHiddenBundleID: String? = nil

    let attentionMonitor = DockAttentionMonitor()
    let peekChipController = DockPeekChipController()
    let trashService = DockTrashService()
    let appFileDropService = DockAppFileDropService()
    @Published var contextMenuRunningPID: pid_t? = nil
    @Published var contextMenuLaunchID: String? = nil
    var isFileDragHoveringStrip: Bool = false
    var isContextMenuOpen: Bool = false
    var stripDropHostView: DockDropHostView?
    var trashFeedbackDismissWork: DispatchWorkItem?
    var contextMenuPanel: DockFloatingPanel?
    var contextMenuHostingView: ClickThroughHostingView<DockContextMenuView>?
    let contextMenuModel = DockBubbleMenuModel()
    var currentContextMenuPlacement: DockContextMenuLayout.Placement?
    var currentContextMenuContentRect: CGRect? { currentContextMenuPlacement?.contentRect }
    var contextMenuRowHandlers: [Int: (primary: () -> Void, alternate: (() -> Void)?)] = [:]
    var contextMenuGeneration: Int = 0
    var optionFlagsLocalMonitor: Any?
    var optionFlagsGlobalMonitor: Any?
    var lastTrashDropHapticAction: DockTrashDropAction = .none
    var lastAppDropHapticTarget: DockAppDropState.Target? = nil
    var tailToggleSpringLoadWork: DispatchWorkItem? = nil
    var tailToggleSpringLoadedThisVisit: Bool = false
    private var trashMonitoringAllowed: Bool = false
    private var attentionMonitoringEnabled = false
    private var preferredPeekDisplayByBundleID: [String: CGDirectDisplayID] = [:]
    private var pendingHandoffBundleID: String? = nil
    private var peekSlotResolveGeneration: UInt64 = 0
    private var pendingPeekResolveBundleID: String? = nil
    private var peekSlotFallbackWork: DispatchWorkItem?

    var appDropRunningPID: pid_t? {
        if case .running(let pid) = activeAppDrop?.target { return pid }
        return nil
    }

    var appDropLaunchID: String? {
        if case .launchable(let id) = activeAppDrop?.target { return id }
        return nil
    }

    func appDropCenterAlongAxis(in stripSize: CGSize) -> CGFloat? {
        _ = stripSize
        guard let target = activeAppDrop?.target else { return nil }
        switch target {
        case .running(let pid):
            guard let idx = runningSlots.firstIndex(where: { !$0.isExiting && $0.pid == pid }) else {
                return nil
            }
            return metrics.rowPadX
                + runningSlots.prefix(idx).reduce(CGFloat.zero) { $0 + $1.progress } * metrics.pitch
                + metrics.icon / 2
        case .launchable(let id):
            guard let idx = launchables.firstIndex(where: { $0.id == id }) else {
                return nil
            }
            return metrics.rowPadX + CGFloat(idx) * metrics.pitch + metrics.icon / 2
        }
    }

    func tailToggleCenterAlongAxis(in stripSize: CGSize) -> CGFloat {
        let mainLength = position.isVertical ? stripSize.height : stripSize.width
        let trashSpan: CGFloat = showsTrashButton ? (metrics.trashAxisSpan(for: position) + metrics.tailItemGap) : 0
        return mainLength - metrics.rowPadX - trashSpan - metrics.toggleButtonSize / 2
    }

    /// 供 App 层统一判断是否正处于 Dock / 托盘 / 探头交互态（避免关闭窗口焦点归还中途抢焦）。
    var isInteractionActive: Bool {
        if isVisible && !isShowingPersistentStrip { return true }
        if trayPanel?.isVisible == true { return true }
        if peekChipController.isPeekVisible { return true }
        if isShowingPersistentStrip && (
            hoveredAppIndex != nil || hoveredLaunchIndex != nil || hoveredTailToggle || hoveredTrash || isContextMenuOpen || isFileDragHoveringStrip || trashDropAction != .none || activeAppDrop != nil || isDragHoveringTailToggle || showingLaunchSegment || segmentFlipTarget || segmentFlipAngle != 0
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
    /// 外部跨屏搬窗期间抑制常驻窗口边界避让（由 `InteractionArbiter` 注入）。
    var isReserveGuardSuppressed: (() -> Bool)? {
        get { windowReserveGuard.isSuppressed }
        set { windowReserveGuard.isSuppressed = newValue }
    }

    /// 外部跨屏搬窗前/后抑制避让守卫并写入短时窗口冷却，防止延迟 AX 通知将窗拽回。
    func suppressReserveGuardDuringExternalMove(wids: Set<CGWindowID>) {
        windowReserveGuard.suppressWindowsDuringExternalMove(wids)
    }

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

    /// 空闲/休眠/内存压力下回收隐藏悬浮窗后备缓冲所用的离屏极小矩形（`constrainFrameRect` 原样放行）。
    static let tinyBackingRect = NSRect(x: -10000, y: -10000, width: 1, height: 1)

    var stripPanel: DockFloatingPanel?
    var stripHostingView: ClickThroughHostingView<DockStripView>?
    var trayPanel: DockFloatingPanel?
    var trayHostingView: ClickThroughHostingView<DockTrayView>?
    var trayIdleReclaimWork: DispatchWorkItem?
    var stripIdleReclaimWork: DispatchWorkItem?
    var contextMenuIdleReclaimWork: DispatchWorkItem?

    var activeScreen: NSScreen?
    var activeDisplayID: CGDirectDisplayID?
    var currentStripContentRect: CGRect?
    /// 自动隐藏态条带因切段（运行环 ↔ 未启动环）或列表缩短重居中时，把指针甩出新条带后的
    /// 沿边过渡保活走廊（`oldStripRect ∪ newStripRect`）。指针进入新条带、点外部或收起时即清零。
    var stripShrinkKeepAliveRect: CGRect?
    var currentTrayContentRect: CGRect?
    /// 侧边 `.rail` 多窗叠卡预先算好的展开内容区：托盘 `NSPanel` 一次性按该高度预分配，
    /// 展开叠卡时零 `setFrame` / 零 backing-store 重建，仅把命中区从收起态扩到此矩形 ✓
    var expandedSideTrayContentRect: CGRect?
    var currentEnvelopeContentRect: CGRect?
    var lastEnvelopePosition: DockPosition?
    var lastEnvelopeDisplayID: CGDirectDisplayID?

    struct EnvelopeWindowSignature: Equatable {
        let wid: CGWindowID
        let width: Int
        let height: Int
    }

    struct EnvelopeGroupSignature: Equatable {
        let pid: pid_t
        let windows: [EnvelopeWindowSignature]
    }

    struct EnvelopeCacheKey: Equatable {
        let position: DockPosition
        let displayID: CGDirectDisplayID?
        let visibleFrame: CGRect
        let screenFrame: CGRect
        let stripRect: CGRect
        let stripContentSize: CGSize
        let isDockTrayCentered: Bool
        let showsTailToggleButton: Bool
        let showsTrashButton: Bool
        let preferredStripScale: CGFloat
        let preferredTrayScale: CGFloat
        let iconClearance: Double?
        let shadowPadPop: CGFloat
        let groups: [EnvelopeGroupSignature]
    }

    struct EnvelopeCache {
        let key: EnvelopeCacheKey
        let plan: DockTraySlideGeometry.EnvelopePlan
    }

    var envelopeCache: EnvelopeCache?

    // MARK: - 常驻条带增删动效（App 加入/退出时的弹簧伸缩）

    /// morph 代次：任何一次新 morph / 立即同步都会 +1，在途的 start / finish 任务按它校验作废 ✓
    var stripMorphGeneration: Int = 0
    var stripMorphStartWork: DispatchWorkItem?
    var stripMorphFinishWork: DispatchWorkItem?
    /// morph 的**目标**窗框；非 nil = 正活在「包络窗框」里演弹簧（收尾后清空）。
    /// 它同时是「当前是否处于 morph」的唯一判据（`layoutAndShowStrip` 靠它让路）✓
    var stripMorphTargetWindowFrame: CGRect?

    // MARK: - 段切换翻牌（运行环 ↔ 未启动环内容 3D 翻牌，玻璃壳只做平滑尺寸形变）

    var segmentFlipGeneration: Int = 0
    var segmentFlipMidWork: DispatchWorkItem?
    var segmentFlipFinishWork: DispatchWorkItem?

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
    /// 最近一次未过滤的运行名单（按屏记）：供翻进第二段、白/黑名单变动及设置页实时切换无窗模式时 0ms 零丢项重分流。
    var lastOrderedGroupsByDisplay: [CGDirectDisplayID: [AppGroup]] = [:]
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
    var autoHideRefreshWork: DispatchWorkItem?
    var autoHideRefreshInFlight: Bool = false
    var autoHideNeedsCandidatesRefresh: Bool = false
    var lastSpaceTransitionAt: CFAbsoluteTime = 0
    var transientEmptyConfirmCount: Int = 0
    var openEmptyRetryCount: Int = 0
    var openEmptyRetryWork: DispatchWorkItem?
    var autoHideRefreshScheduledFireAt: CFAbsoluteTime = 0
    var autoHideRefreshPendingFollowUpDelay: TimeInterval?
    var alwaysOnRefreshScheduledFireAt: CFAbsoluteTime = 0
    var alwaysOnRefreshPendingFollowUpDelay: TimeInterval?
    /// 可见态轻量 `CGWindowList` 窗口签名巡检（零 AX / 零 XPC，~0.2ms）：
    /// 捕获 `.accessory`（如灵动岛/菜单栏应用）或后台常规应用不触发 `didLaunch`/`didActivate` 就直接弹出/关闭窗口的场景。
    var windowWatchTimer: Timer?
    var windowWatchInFlight: Bool = false
    var lastObservedLayer0WIDs: Set<CGWindowID>?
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
        windowWatchTimer?.invalidate()
        // 增删动效的两个在途任务也要显式取消：它们各自持有一份 self 弱引用 + 捕获的代次，
        // 不取消就得在队列里白躺到 0.36s（与上面 4 枚定时器同一条纪律）✓
        stripMorphStartWork?.cancel()
        stripMorphFinishWork?.cancel()
        segmentFlipMidWork?.cancel()
        segmentFlipFinishWork?.cancel()
        autoHideRefreshWork?.cancel()
        openEmptyRetryWork?.cancel()
        peekSlotFallbackWork?.cancel()
        trashFeedbackDismissWork?.cancel()
        trayIdleReclaimWork?.cancel()
        stripIdleReclaimWork?.cancel()
        contextMenuIdleReclaimWork?.cancel()
        // 4 枚点击/Esc 监听同理：不移除就永久挂着闭包（P3 deinit 泄漏）✗
        if let monitor = outsideGlobalClickMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = outsideLocalClickMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = escGlobalMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = escLocalMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = optionFlagsLocalMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = optionFlagsGlobalMonitor { NSEvent.removeMonitor(monitor) }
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

    /// 立即收束在途段切换翻牌（取消中点/收尾任务、递增代次、对齐目标标志并无动画归零翻牌角）。
    func resetSegmentFlipImmediately() {
        segmentFlipMidWork?.cancel()
        segmentFlipMidWork = nil
        segmentFlipFinishWork?.cancel()
        segmentFlipFinishWork = nil
        segmentFlipGeneration &+= 1
        segmentFlipTarget = showingLaunchSegment
        if segmentFlipAngle != 0 {
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                segmentFlipAngle = 0
            }
        }
    }

    // MARK: - 废纸篓配置、监控与交互动作

    func setTrashMonitoringEnabled(_ enabled: Bool) {
        trashMonitoringAllowed = enabled
        if enabled && showsTrashButton {
            trashService.startMonitoring()
        } else {
            trashService.stopMonitoring()
        }
    }

    func reloadTrashConfiguration() {
        let next = Keys.isDockShowTrash
        let changed = (showsTrashButton != next)
        showsTrashButton = next
        if trashMonitoringAllowed && next {
            trashService.startMonitoring()
        } else {
            trashService.stopMonitoring()
        }
        if !next {
            hoveredTrash = false
            trashDropAction = .none
            if activeAppDrop == nil && !isDragHoveringTailToggle {
                isFileDragHoveringStrip = false
            }
            lastTrashDropHapticAction = .none
            trashFeedbackDismissWork?.cancel()
            trashFeedbackDismissWork = nil
            trashDropFeedbackMessage = nil
        }
        if changed {
            envelopeCache = nil
            if isShowingPersistentStrip {
                reloadAlwaysOnLayoutIfNeeded()
            } else if isVisible,
                      !isExitingStrip,
                      let screen = activeScreen ?? activeDisplayID.flatMap(Self.screen(for:)) {
                layoutAndShowStrip(on: screen)
            }
        }
    }

    func clearContextMenuState() {
        dismissContextMenu(animated: false, resyncHover: false)
    }

    func clearAppFileDropState(resetCache: Bool = true) {
        if activeAppDrop != nil { activeAppDrop = nil }
        if isDragHoveringTailToggle { isDragHoveringTailToggle = false }
        lastAppDropHapticTarget = nil
        tailToggleSpringLoadWork?.cancel()
        tailToggleSpringLoadWork = nil
        tailToggleSpringLoadedThisVisit = false
        if resetCache {
            appFileDropService.resetSessionCache()
        }
    }

    func clearTrashInteractionState() {
        hoveredTrash = false
        trashDropAction = .none
        isFileDragHoveringStrip = false
        clearAppFileDropState(resetCache: true)
        clearContextMenuState()
        lastTrashDropHapticAction = .none
    }

    func openTrashInFinder() {
        if !isShowingPersistentStrip && isVisible {
            dismiss(reason: "在访达中打开废纸篓")
        }
        trashService.openInFinder()
    }

    func emptyTrashFromMenu() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if !self.isShowingPersistentStrip && self.isVisible {
                self.dismiss(reason: "确认清倒废纸篓")
            }
            self.trashService.emptyTrashWithConfirmation()
        }
    }

    func hideTrashFromMenu() {
        UserDefaults.standard.set(false, forKey: Keys.dockShowTrash)
        reloadTrashConfiguration()
    }

    func showTrashFeedback(_ message: String) {
        trashFeedbackDismissWork?.cancel()
        trashDropFeedbackMessage = message
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.trashFeedbackDismissWork = nil
            self.trashDropFeedbackMessage = nil
        }
        trashFeedbackDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
    }

    // MARK: - 空闲与休眠后备缓冲回收

    func cancelTrayIdleReclaim() {
        trayIdleReclaimWork?.cancel()
        trayIdleReclaimWork = nil
    }

    func scheduleTrayIdleReclaim(after delay: TimeInterval = 20) {
        cancelTrayIdleReclaim()
        let work = DispatchWorkItem { [weak self] in
            self?.trayIdleReclaimWork = nil
            self?.reclaimTrayBackingStoreIfHidden()
        }
        trayIdleReclaimWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func cancelStripIdleReclaim() {
        stripIdleReclaimWork?.cancel()
        stripIdleReclaimWork = nil
    }

    func scheduleStripIdleReclaim(after delay: TimeInterval = 45) {
        cancelStripIdleReclaim()
        let work = DispatchWorkItem { [weak self] in
            self?.stripIdleReclaimWork = nil
            self?.reclaimStripBackingStoreIfHidden()
        }
        stripIdleReclaimWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func cancelContextMenuIdleReclaim() {
        contextMenuIdleReclaimWork?.cancel()
        contextMenuIdleReclaimWork = nil
    }

    func scheduleContextMenuIdleReclaim(after delay: TimeInterval = 20) {
        cancelContextMenuIdleReclaim()
        let work = DispatchWorkItem { [weak self] in
            self?.contextMenuIdleReclaimWork = nil
            self?.reclaimContextMenuBackingStoreIfHidden()
        }
        contextMenuIdleReclaimWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func reclaimTrayBackingStoreIfHidden() {
        cancelTrayIdleReclaim()
        guard trayPanel?.isVisible != true, trayAnimTimer == nil else { return }
        envelopeCache = nil
        currentTrayContentRect = nil
        expandedSideTrayContentRect = nil
        currentEnvelopeContentRect = nil
        lastEnvelopePosition = nil
        lastEnvelopeDisplayID = nil
        isFluidEnvelopeActive = false
        trayEnvelopeSize = .zero
        trayTargetOriginInEnvelope = .zero
        trayTargetContentSize = .zero
        trayContentSize = .zero
        if let panel = trayPanel, panel.frame.size != Self.tinyBackingRect.size {
            panel.setFrame(Self.tinyBackingRect, display: false)
        }
    }

    func reclaimStripBackingStoreIfHidden() {
        cancelStripIdleReclaim()
        guard !isVisible, !isShowingPersistentStrip, !isExitingStrip, stripPanel?.isVisible != true else { return }
        currentStripContentRect = nil
        stripShrinkKeepAliveRect = nil
        if let panel = stripPanel, panel.frame.size != Self.tinyBackingRect.size {
            panel.setFrame(Self.tinyBackingRect, display: false)
        }
    }

    func reclaimContextMenuBackingStoreIfHidden() {
        cancelContextMenuIdleReclaim()
        guard !isContextMenuOpen, contextMenuPanel?.isVisible != true else { return }
        var resetTx = Transaction()
        resetTx.disablesAnimations = true
        withTransaction(resetTx) {
            contextMenuModel.rows = []
            contextMenuModel.menuSize = .zero
        }
        if let panel = contextMenuPanel, panel.frame.size != Self.tinyBackingRect.size {
            panel.setFrame(Self.tinyBackingRect, display: false)
        }
    }

    func reclaimIdleBackingStores(includeAutoHideStrip: Bool) {
        reclaimTrayBackingStoreIfHidden()
        reclaimContextMenuBackingStoreIfHidden()
        if includeAutoHideStrip {
            reclaimStripBackingStoreIfHidden()
        }
    }

    // MARK: - 公开生命周期接口

    /// 开启或关闭程序坞应用提醒微动效（常驻轻探 + 自动隐藏单图标探头与静态微光边线）。
    func setAttentionMonitoringEnabled(_ enabled: Bool) {
        attentionMonitoringEnabled = enabled
        if enabled {
            attentionMonitor.start()
            // 自动隐藏态冷启动主动后台预热各屏名单，避免首次启动 App 时槽位缓存为空造成探头定位偏移 ✓
            if !isAlwaysOnActive && freshGroupsByDisplay.isEmpty {
                scheduleCacheRefreshSoon(markDirty: false)
            }
            syncEdgeBeacon()
        } else {
            cancelPendingPeekSlotResolve()
            attentionMonitor.stop()
            peekChipController.hideAll()
            preferredPeekDisplayByBundleID.removeAll()
            attentionByBundleID = [:]
            badgesByBundleID = [:]
        }
    }

    /// 记录指定应用期望展示屏边探头的显示器 ID（用于从多屏 Dock / ⌘Tab 启动后精准落屏）。
    func recordPreferredPeekDisplay(_ displayID: CGDirectDisplayID?, forBundleID bundleID: String) {
        guard !bundleID.isEmpty, let displayID else { return }
        preferredPeekDisplayByBundleID[bundleID] = displayID
    }

    /// 供 App 层转发外部（如 ⌘Tab / 三指未启动环）发起的应用启动，0ms 驱动 Dock 启动中动效。
    func notifyUserLaunched(bundleID: String, preferredDisplayID: CGDirectDisplayID? = nil) {
        guard attentionMonitoringEnabled, !bundleID.isEmpty, !bundleID.hasPrefix("/") else { return }
        recordPreferredPeekDisplay(preferredDisplayID, forBundleID: bundleID)
        attentionMonitor.notifyUserLaunched(bundleID: bundleID)
        if !isVisible && !isShowingPersistentStrip
            && peekChipController.currentPeekBundleID != bundleID
            && pendingPeekResolveBundleID != bundleID
            && !peekChipController.isPeekVisible {
            resumePeekOrBeaconIfNeeded()
        }
    }

    private func preferredPeekScreen(for bundleID: String) -> NSScreen? {
        preferredPeekDisplayByBundleID[bundleID].flatMap(Self.screen(for:))
    }

    func dismissAttention(bundleID: String) {
        attentionMonitor.dismiss(bundleID: bundleID)
    }

    private func setupAttentionPipeline() {
        attentionMonitor.onStateChanged = { [weak self] states, badges, newlyPulsed in
            guard let self else { return }
            self.attentionByBundleID = states
            self.badgesByBundleID = badges
            for bid in Array(self.preferredPeekDisplayByBundleID.keys) where states[bid] == nil {
                self.preferredPeekDisplayByBundleID.removeValue(forKey: bid)
            }

            if self.isVisible && !self.isShowingPersistentStrip {
                // 自动隐藏态 Dock 正展开在屏上：同步占位槽位与未启动列表
                self.syncVisibleAutoHideLaunchingGroups()
                return
            }

            if self.isShowingPersistentStrip {
                // 常驻模式：即时同步启动中占位并刷新常驻条带
                self.syncAlwaysOnLaunchingPlaceholdersImmediately()
                self.refreshAlwaysOnGroupsSoon(includeCandidates: false)
                return
            }

            // 自动隐藏态且主条带未展开时，由屏边单图标毛玻璃探头按真实槽位滑出并弹跳
            guard self.attentionMonitoringEnabled else { return }
            let position = Keys.currentDockPosition

            if let latestBid = newlyPulsed.last,
               let item = states[latestBid],
               let screen = self.preferredPeekScreen(for: latestBid) ?? CursorScreenAnchor.cursorScreen ?? NSScreen.main {
                self.showPeekWithAccurateSlot(
                    bundleID: latestBid,
                    item: item,
                    badgeLabel: item.badgeLabel ?? badges[latestBid],
                    screen: screen,
                    position: position
                )
                return
            }

            // 若当前没有探头在展示，但仍有正在启动中的应用（如另一条提醒刚结束），立即补出探头
            if !self.peekChipController.isPeekVisible,
               let candidateBid = self.attentionMonitor.activePeekCandidateBundleID,
               self.peekChipController.currentPeekBundleID != candidateBid,
               self.pendingPeekResolveBundleID != candidateBid,
               let item = states[candidateBid],
               item.kind == .launching,
               let screen = self.preferredPeekScreen(for: candidateBid) ?? CursorScreenAnchor.cursorScreen ?? NSScreen.main {
                self.showPeekWithAccurateSlot(
                    bundleID: candidateBid,
                    item: item,
                    badgeLabel: item.badgeLabel ?? badges[candidateBid],
                    screen: screen,
                    position: position
                )
                return
            }

            // 当前正在展示（或待展示）的探头应用已就绪/已切到前台并清零状态时，立即收回探头
            if let pendingBid = self.pendingPeekResolveBundleID,
               states[pendingBid] == nil {
                self.cancelPendingPeekSlotResolve()
            }
            if let currentPeekBid = self.peekChipController.currentPeekBundleID,
               states[currentPeekBid] == nil {
                self.peekChipController.hidePeek(animated: true)
            }
            self.syncEdgeBeacon()
        }

        peekChipController.onActivateApp = { [weak self] bundleID, pid in
            guard let self else { return }
            self.attentionMonitor.dismiss(bundleID: bundleID)
            if let pid, pid > 0, NSRunningApplication(processIdentifier: pid) != nil {
                WindowFocuser.activateApp(pid: pid)
            } else if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                WindowFocuser.activateApp(pid: app.processIdentifier)
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
        }

        peekChipController.onDismissAttention = { [weak self] bundleID in
            self?.attentionMonitor.dismiss(bundleID: bundleID)
            self?.resumePeekOrBeaconIfNeeded()
        }

        peekChipController.onPeekDidHide = { [weak self] in
            self?.resumePeekOrBeaconIfNeeded()
        }
    }

    func syncEdgeBeacon() {
        let shouldShow = attentionMonitoringEnabled
            && !isShowingPersistentStrip
            && !isVisible
            && attentionMonitor.hasQuietHold
        let screen = CursorScreenAnchor.cursorScreen ?? NSScreen.main
        let accentBid = attentionMonitor.mostRecentQuietHoldBundleID
        let position = Keys.currentDockPosition
        let slotRect: CGRect? = if shouldShow, let screen, let accentBid {
            slotIconRect(forBundleID: accentBid, on: screen, position: position)
        } else {
            nil
        }
        peekChipController.syncBeacon(
            shouldShow: shouldShow,
            accentBundleID: accentBid,
            slotIconRect: slotRect,
            position: position,
            screen: screen
        )
    }

    func resumePeekOrBeaconIfNeeded() {
        guard attentionMonitoringEnabled,
              !isShowingPersistentStrip,
              !isVisible else {
            syncEdgeBeacon()
            return
        }
        if let candidateBid = attentionMonitor.activePeekCandidateBundleID,
           let item = attentionByBundleID[candidateBid],
           let screen = preferredPeekScreen(for: candidateBid) ?? CursorScreenAnchor.cursorScreen ?? NSScreen.main {
            if (peekChipController.currentPeekBundleID != candidateBid || !peekChipController.isPeekVisible)
                && pendingPeekResolveBundleID != candidateBid {
                let position = Keys.currentDockPosition
                showPeekWithAccurateSlot(
                    bundleID: candidateBid,
                    item: item,
                    badgeLabel: item.badgeLabel ?? badgesByBundleID[candidateBid],
                    screen: screen,
                    position: position
                )
            }
            return
        }
        syncEdgeBeacon()
    }

    func cancelPendingPeekSlotResolve() {
        peekSlotResolveGeneration &+= 1
        pendingPeekResolveBundleID = nil
        peekSlotFallbackWork?.cancel()
        peekSlotFallbackWork = nil
    }

    /// 展示自动隐藏态屏边单图标探头：若目标屏缓存冷空、已标脏或距上次实采超过 2 秒（首次打开 / 屏参变化 / 关窗未触发激活 / 刚触发 didLaunch），
    /// 先跑一次 ~20ms 单屏实采拿到真实运行名单与候选态再落位（85ms 兜底防 AX 慢拖住弹跳），
    /// 确保探头从第 0 帧就精准对齐 Dock 展开后的真实槽位，消除「跳动位置 ≠ Dock 槽位」的位移。
    private func showPeekWithAccurateSlot(
        bundleID: String,
        item: DockAppAttention,
        badgeLabel: String?,
        screen: NSScreen,
        position: DockPosition
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        let displayID = Self.displayID(of: screen)
        let cached = displayID.flatMap { freshGroupsByDisplay[$0] }
        let hasFreshCache = cached.map { $0.isFresh && (now - $0.updatedAt <= 2.0) } ?? false
        let hasCandidates = !DockAppsProvider.candidates().isEmpty
        let isAlreadyShowingSame = peekChipController.isPeekVisible(on: screen, position: position)
            && peekChipController.currentPeekBundleID == bundleID

        if (hasFreshCache && hasCandidates) || isAlreadyShowingSame || displayID == nil {
            cancelPendingPeekSlotResolve()
            let slotRect = slotIconRect(forBundleID: bundleID, on: screen, position: position)
            peekChipController.showPeek(
                bundleID: bundleID,
                kind: item.kind,
                startedAt: item.startedAt,
                badgeLabel: badgeLabel,
                slotIconRect: slotRect,
                position: position,
                screen: screen
            )
            return
        }

        guard let displayID else { return }
        cancelPendingPeekSlotResolve()
        peekSlotResolveGeneration &+= 1
        let gen = peekSlotResolveGeneration
        pendingPeekResolveBundleID = bundleID
        let epochAtStart = cacheEpoch
        let startedAt = now
        let needsCandidates = !hasCandidates

        let fallback = DispatchWorkItem { [weak self] in
            guard let self,
                  self.peekSlotResolveGeneration == gen,
                  self.attentionMonitoringEnabled,
                  !self.isVisible,
                  !self.isShowingPersistentStrip,
                  let liveItem = self.attentionByBundleID[bundleID],
                  let liveScreen = Self.screen(for: displayID) ?? self.preferredPeekScreen(for: bundleID) ?? CursorScreenAnchor.cursorScreen ?? NSScreen.main else {
                return
            }
            self.peekSlotFallbackWork = nil
            let livePos = Keys.currentDockPosition
            let slotRect = self.slotIconRect(forBundleID: bundleID, on: liveScreen, position: livePos)
            self.peekChipController.showPeek(
                bundleID: bundleID,
                kind: liveItem.kind,
                startedAt: liveItem.startedAt,
                badgeLabel: liveItem.badgeLabel ?? self.badgesByBundleID[bundleID] ?? badgeLabel,
                slotIconRect: slotRect,
                position: livePos,
                screen: liveScreen
            )
        }
        peekSlotFallbackWork = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.085, execute: fallback)

        Task.detached(priority: .userInitiated) {
            let raw = WindowEnumerator.rawGroups(on: screen, includeMinimized: true)
            let candidates = needsCandidates ? DockAppsProvider.computeCandidates() : nil
            if !needsCandidates { _ = DockAppsProvider.refreshNativePinnedApps() }
            let running = DockAppsProvider.computeRunningSet()

            await MainActor.run { [weak self] in
                guard let self else { return }
                let liveScreen = Self.screen(for: displayID) ?? screen
                let ordered = WindowEnumerator.orderByMRU(raw, on: liveScreen)
                let cleaned = self.filterAliveGroups(ordered, prunedSince: startedAt)
                if let candidates { DockAppsProvider.storeCandidates(candidates) }
                DockAppsProvider.storeRunningSet(running)
                // 即使途中有 `didLaunch` 递增了 cacheEpoch，依然把最新实采名单落进缓存供 slotIconRect 精确计算 ✓
                self.freshGroupsByDisplay[displayID] = CachedGroups(
                    groups: cleaned,
                    updatedAt: CFAbsoluteTimeGetCurrent(),
                    isFresh: epochAtStart == self.cacheEpoch
                )
                self.lastOrderedGroupsByDisplay[displayID] = self.orderByNativeDockPreservingTail(cleaned)

                guard self.peekSlotResolveGeneration == gen else { return }
                self.peekSlotFallbackWork?.cancel()
                self.peekSlotFallbackWork = nil
                self.pendingPeekResolveBundleID = nil

                guard self.attentionMonitoringEnabled,
                      !self.isVisible,
                      !self.isShowingPersistentStrip,
                      let liveItem = self.attentionByBundleID[bundleID] else {
                    return
                }
                let livePos = Keys.currentDockPosition
                let slotRect = self.slotIconRect(forBundleID: bundleID, on: liveScreen, position: livePos)
                self.peekChipController.showPeek(
                    bundleID: bundleID,
                    kind: liveItem.kind,
                    startedAt: liveItem.startedAt,
                    badgeLabel: liveItem.badgeLabel ?? self.badgesByBundleID[bundleID] ?? badgeLabel,
                    slotIconRect: slotRect,
                    position: livePos,
                    screen: liveScreen
                )
            }
        }
    }

    // MARK: - 启动占位槽位与精确槽位矩形

    static func syntheticLaunchingPID(for bundleID: String) -> pid_t {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in bundleID.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let mag = Int32(hash % 1_999_000) + 1_000
        return -mag
    }

    func launchingBundleIDsInOrder() -> [String] {
        let blacklist = Set(DockAppsProvider.ringBlacklist.map { $0.lowercased() })
        return attentionByBundleID.values
            .filter { item in
                item.kind == .launching && !blacklist.contains(item.bundleID.lowercased())
            }
            .sorted { lhs, rhs in
                if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
                return lhs.pulseToken < rhs.pulseToken
            }
            .map(\.bundleID)
    }

    func effectiveRunningSet(base running: Set<String> = DockAppsProvider.runningSet()) -> Set<String> {
        running.union(launchingBundleIDsInOrder())
    }

    func appendingLaunchingPlaceholders(to baseGroups: [AppGroup]) -> [AppGroup] {
        let launchingBids = launchingBundleIDsInOrder()
        guard !launchingBids.isEmpty else { return baseGroups }

        var result = baseGroups
        var existingBundleIDs = Set(baseGroups.compactMap { $0.bundleID?.lowercased() })
        for bid in launchingBids {
            let lower = bid.lowercased()
            guard !existingBundleIDs.contains(lower) else { continue }
            existingBundleIDs.insert(lower)

            let runningApp = attentionMonitor.pid(forLaunchingBundleID: bid)
                .flatMap { NSRunningApplication(processIdentifier: $0) }
                ?? NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                    .first(where: { !$0.isTerminated })

            let resolvedPID: pid_t
            if let runningApp, !runningApp.isTerminated, runningApp.processIdentifier > 0 {
                resolvedPID = runningApp.processIdentifier
            } else if let trackedPID = attentionMonitor.pid(forLaunchingBundleID: bid), trackedPID > 0 {
                resolvedPID = trackedPID
            } else {
                resolvedPID = Self.syntheticLaunchingPID(for: bid)
            }

            let appName = runningApp?.localizedName
                ?? Self.appDisplayName(forBundleID: bid)
                ?? bid
            result.append(AppGroup(pid: resolvedPID, appName: appName, bundleID: bid, windows: []))
            IconProvider.resolveArtForBundle(pid: resolvedPID > 0 ? resolvedPID : nil, bundleID: bid) { _ in }
        }
        return result
    }

    /// 仅在 `bundleID` 未命中固定区时由 `DockOrderPolicy` 按需读取真实 `bundleURL.path`，避免热路径多余 IPC。
    static func bundlePathForNativeSort(_ group: AppGroup) -> String? {
        guard group.pid > 0 else { return nil }
        return NSRunningApplication(processIdentifier: group.pid)?.bundleURL?.path
    }

    /// 自动隐藏程序坞排序：开启「跟随系统程序坞顺序」时按 Finder → 原生 Dock 固定顺序 → 未固定应用保序排列；
    /// 关闭时直接返回传入顺序（与 ⌘Tab 一致的本屏 MRU 序）。
    func orderByNativeDockPreservingTail(_ groups: [AppGroup]) -> [AppGroup] {
        guard Keys.isDockFollowNativeOrder else { return groups }
        return DockOrderPolicy.ordered(
            groups,
            pinnedApps: DockAppsProvider.nativePinnedApps(),
            bundleID: \.bundleID,
            bundlePath: Self.bundlePathForNativeSort
        )
    }

    /// 统一「运行名单 + 启动占位」的排序口径（探头预判、0ms 热开、55ms 兜底、真枚举落定四处完全一致）：
    /// - 常驻模式：保持原生 Dock 前缀 + 按屏稳定追加尾部顺序（`stableOrderedPreview` / `mergeAlwaysOnStableOrder`）；
    /// - 自动隐藏模式：先走 `WindowEnumerator.orderByMRU` 确定未固定应用的本屏 MRU 序，再按原生 Dock 顺序收口。
    func orderedGroupsWithLaunching(
        base: [AppGroup],
        on screen: NSScreen,
        displayID: CGDirectDisplayID?,
        commitAlwaysOnOrder: Bool = false
    ) -> [AppGroup] {
        let withLaunching = appendingLaunchingPlaceholders(to: base)
        if isAlwaysOnActive, let displayID {
            return commitAlwaysOnOrder
                ? mergeAlwaysOnStableOrder(fresh: withLaunching, displayID: displayID)
                : stableOrderedPreview(fresh: withLaunching, displayID: displayID)
        }
        let mru = WindowEnumerator.orderByMRU(withLaunching, on: screen)
        return orderByNativeDockPreservingTail(mru)
    }

    func isLaunchingPlaceholderGroup(_ group: AppGroup, launchingSet: Set<String>) -> Bool {
        if group.pid < 0 { return true }
        guard let bid = group.bundleID?.lowercased() else { return false }
        return launchingSet.contains(bid)
    }

    /// 统一的无窗应用分流出口（主条带 ↔ 第二段头部 ↔ 完全隐藏）：
    /// 启动中占位 / 尚未出首窗的启动中应用固定 `sessionPinned = true`，绝不被误隐藏。
    func applyWindowlessPartition(
        ordered: [AppGroup],
        unlaunched: [DockAppsProvider.LaunchableApp]
    ) -> (groups: [AppGroup], launchables: [DockAppsProvider.LaunchableApp]) {
        let launchingSet = Set(launchingBundleIDsInOrder().map { $0.lowercased() })
        let hasWindows = ordered.map { !$0.windows.isEmpty }
        let sessionPinned = ordered.map { isLaunchingPlaceholderGroup($0, launchingSet: launchingSet) }
        let partition = WindowlessDisplayPolicy.partition(
            hasWindows: hasWindows,
            sessionPinned: sessionPinned,
            mode: Keys.windowlessDisplayMode,
            applyToTarget: Keys.dockShouldFilterWindowless
        )
        let primaryGroups = partition.primaryIndices.map { ordered[$0] }
        let secondaryGroups = partition.secondaryIndices.map { ordered[$0] }
        let mergedLaunchables = DockAppsProvider.mergedSecondSegment(
            windowlessGroups: secondaryGroups,
            unlaunched: unlaunched
        )
        return (primaryGroups, mergedLaunchables)
    }

    func currentUnfilteredGroups(
        for displayID: CGDirectDisplayID,
        on screen: NSScreen,
        commitAlwaysOnOrder: Bool = false
    ) -> [AppGroup] {
        let base = filterAliveGroups(
            lastOrderedGroupsByDisplay[displayID] ?? freshGroupsByDisplay[displayID]?.groups ?? []
        )
        let unfiltered = orderedGroupsWithLaunching(
            base: base,
            on: screen,
            displayID: displayID,
            commitAlwaysOnOrder: commitAlwaysOnOrder
        )
        lastOrderedGroupsByDisplay[displayID] = unfiltered
        return unfiltered
    }

    func applyWindowlessModeChangeImmediately() {
        let unlaunched = DockAppsProvider.launchables(excluding: effectiveRunningSet())
        if isShowingPersistentStrip,
           let displayID = alwaysOnDisplayID ?? activeDisplayID,
           let screen = activeScreen ?? Self.screen(for: displayID) {
            pendingAlwaysOnGroups = nil
            pendingAlwaysOnLaunchables = nil
            let unfiltered = currentUnfilteredGroups(for: displayID, on: screen)
            let partitioned = applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunched)
            let hoveredPIDNow: pid_t? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].pid : nil }
            let hoveredBundleNow: String? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].bundleID?.lowercased() : nil }
            transitionVisibleStripGroups(to: partitioned.groups, launchables: partitioned.launchables)
            if let idx = hoveredLaunchIndex, !launchables.indices.contains(idx) {
                hoveredLaunchIndex = nil
            }
            reconcileHoverAfterGroupsChange(
                previousHoveredPID: hoveredPIDNow,
                previousHoveredBundleID: hoveredBundleNow,
                on: screen
            )
            refreshAlwaysOnGroupsSoon(includeCandidates: false)
            return
        }
        if isVisible && !isExitingStrip,
           let displayID = activeDisplayID,
           let screen = activeScreen ?? Self.screen(for: displayID) {
            let unfiltered = currentUnfilteredGroups(for: displayID, on: screen)
            let partitioned = applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunched)
            let hoveredPIDNow: pid_t? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].pid : nil }
            let hoveredBundleNow: String? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].bundleID?.lowercased() : nil }
            transitionVisibleStripGroups(to: partitioned.groups, launchables: partitioned.launchables)
            if let idx = hoveredLaunchIndex, !launchables.indices.contains(idx) {
                hoveredLaunchIndex = nil
            }
            reconcileHoverAfterGroupsChange(
                previousHoveredPID: hoveredPIDNow,
                previousHoveredBundleID: hoveredBundleNow,
                on: screen
            )
            refreshVisibleAutoHideGroupsSoon(includeCandidates: false)
            return
        }
        if attentionMonitoringEnabled {
            syncEdgeBeacon()
        }
    }

    func slotIconRect(forBundleID bundleID: String, on screen: NSScreen, position: DockPosition) -> CGRect? {
        let targetGroups: [AppGroup]
        let hasToggle: Bool
        if isVisible && activeScreen === screen && !showingLaunchSegment {
            targetGroups = groups
            hasToggle = showsTailToggleButton
        } else {
            let did = Self.displayID(of: screen)
            let cached = did.flatMap { freshGroupsByDisplay[$0]?.groups } ?? []
            let alive = filterAliveGroups(cached)
            let unfiltered = orderedGroupsWithLaunching(base: alive, on: screen, displayID: did)
            let unlaunched = DockAppsProvider.launchables(excluding: effectiveRunningSet())
            let partitioned = applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunched)
            targetGroups = partitioned.groups
            hasToggle = !partitioned.launchables.isEmpty
        }

        let lower = bundleID.lowercased()
        let index: Int
        let itemCount: Int
        if let found = targetGroups.firstIndex(where: { $0.bundleID?.lowercased() == lower }) {
            index = found
            itemCount = targetGroups.count
        } else {
            index = targetGroups.count
            itemCount = targetGroups.count + 1
        }

        let hasTrash = showsTrashButton
        let fittedMetrics = DockMetrics.fitted(
            visibleSize: screen.visibleFrame.size,
            position: position,
            itemCount: itemCount,
            hasToggle: hasToggle,
            hasTrash: hasTrash,
            trayWindows: [],
            layout: WindowLayout.current,
            sideStackExpanded: false
        )
        let contentSize = fittedMetrics.stripContentSize(
            itemCount: itemCount,
            position: position,
            hasToggle: hasToggle,
            hasTrash: hasTrash
        )
        let stripRect = DockLayoutGeometry.stripContentRect(
            contentSize: contentSize,
            position: position,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame
        )
        return DockLayoutGeometry.slotIconRect(
            at: index,
            itemCount: itemCount,
            stripContentRect: stripRect,
            iconSize: fittedMetrics.icon,
            rowPadX: fittedMetrics.rowPadX,
            rowPadY: fittedMetrics.rowPadY,
            pitch: fittedMetrics.pitch,
            position: position
        )
    }

    private func stableOrderedPreview(fresh: [AppGroup], displayID: CGDirectDisplayID) -> [AppGroup] {
        let existingPIDs = alwaysOnStableOrderByDisplay[displayID] ?? []
        if Keys.isDockFollowNativeOrder {
            return DockOrderPolicy.mergeAlwaysOnNativeOrder(
                existingIDs: existingPIDs,
                fresh: fresh,
                pinnedApps: DockAppsProvider.nativePinnedApps(),
                id: \.pid,
                bundleID: \.bundleID,
                bundlePath: Self.bundlePathForNativeSort
            )
        }
        guard !existingPIDs.isEmpty else { return fresh }
        let orderedPIDs = DockAlwaysOnPolicy.mergeStableOrder(
            existingIDs: existingPIDs,
            freshIDs: fresh.map(\.pid)
        )
        var byPID: [pid_t: AppGroup] = [:]
        for g in fresh where byPID[g.pid] == nil { byPID[g.pid] = g }
        return orderedPIDs.compactMap { byPID[$0] }
    }

    /// 设置页切换「跟随系统程序坞顺序」后立即重排：清空各屏历史槽位表并按最新开关即时落地。
    func reloadSortOrderConfiguration() {
        alwaysOnStableOrderByDisplay.removeAll()
        lastOrderedGroupsByDisplay.removeAll()
        pendingAlwaysOnGroups = nil
        pendingAlwaysOnLaunchables = nil

        let followNative = Keys.isDockFollowNativeOrder
        let applyVisibleIfNeeded: () -> Void = { [weak self] in
            guard let self else { return }
            let unlaunched = DockAppsProvider.launchables(excluding: self.effectiveRunningSet())
            if self.isShowingPersistentStrip,
               let displayID = self.alwaysOnDisplayID ?? self.activeDisplayID,
               let screen = self.activeScreen ?? Self.screen(for: displayID) {
                let rawBase = self.filterAliveGroups(self.freshGroupsByDisplay[displayID]?.groups ?? self.groups)
                let mruBase = WindowEnumerator.orderByMRU(rawBase, on: screen)
                let unfiltered = self.orderedGroupsWithLaunching(
                    base: mruBase,
                    on: screen,
                    displayID: displayID,
                    commitAlwaysOnOrder: true
                )
                self.lastOrderedGroupsByDisplay[displayID] = unfiltered
                let partitioned = self.applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunched)
                let hoveredPIDNow: pid_t? = self.hoveredAppIndex.flatMap { self.groups.indices.contains($0) ? self.groups[$0].pid : nil }
                let hoveredBundleNow: String? = self.hoveredAppIndex.flatMap { self.groups.indices.contains($0) ? self.groups[$0].bundleID?.lowercased() : nil }
                self.transitionVisibleStripGroups(to: partitioned.groups, launchables: partitioned.launchables)
                self.reconcileHoverAfterGroupsChange(
                    previousHoveredPID: hoveredPIDNow,
                    previousHoveredBundleID: hoveredBundleNow,
                    on: screen
                )
                self.refreshAlwaysOnGroupsSoon(includeCandidates: false)
                return
            }
            if self.isVisible && !self.isExitingStrip,
               let displayID = self.activeDisplayID,
               let screen = self.activeScreen ?? Self.screen(for: displayID) {
                let rawBase = self.filterAliveGroups(self.freshGroupsByDisplay[displayID]?.groups ?? self.groups)
                let unfiltered = self.orderedGroupsWithLaunching(
                    base: rawBase,
                    on: screen,
                    displayID: displayID
                )
                self.lastOrderedGroupsByDisplay[displayID] = unfiltered
                let partitioned = self.applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunched)
                let hoveredPIDNow: pid_t? = self.hoveredAppIndex.flatMap { self.groups.indices.contains($0) ? self.groups[$0].pid : nil }
                let hoveredBundleNow: String? = self.hoveredAppIndex.flatMap { self.groups.indices.contains($0) ? self.groups[$0].bundleID?.lowercased() : nil }
                self.transitionVisibleStripGroups(to: partitioned.groups, launchables: partitioned.launchables)
                self.reconcileHoverAfterGroupsChange(
                    previousHoveredPID: hoveredPIDNow,
                    previousHoveredBundleID: hoveredBundleNow,
                    on: screen
                )
                self.refreshVisibleAutoHideGroupsSoon(includeCandidates: false)
            }
        }

        if followNative {
            Task.detached(priority: .userInitiated) {
                _ = DockAppsProvider.refreshNativePinnedApps()
                await MainActor.run {
                    applyVisibleIfNeeded()
                }
            }
        } else {
            applyVisibleIfNeeded()
        }
    }

    /// 读取当前所有屏幕上 `layer == 0` 的可见候选窗口 ID 集合（纯 WindowServer 查询，零 AX/零 XPC，~0.2ms）。
    nonisolated static func captureOnScreenLayer0WIDs() -> Set<CGWindowID> {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let infos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }
        var wids = Set<CGWindowID>()
        wids.reserveCapacity(infos.count)
        for info in infos {
            guard let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ownPID,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 50, bounds.height >= 50 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            if alpha <= 0.05 { continue }
            wids.insert(wid)
        }
        return wids
    }

    func startWindowWatch(interval: TimeInterval) {
        windowWatchTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollOnScreenWindowSignature()
            }
        }
        timer.tolerance = interval * 0.25
        RunLoop.main.add(timer, forMode: .common)
        windowWatchTimer = timer
    }

    func stopWindowWatch() {
        windowWatchTimer?.invalidate()
        windowWatchTimer = nil
        windowWatchInFlight = false
        lastObservedLayer0WIDs = nil
    }

    private func pollOnScreenWindowSignature() {
        guard isVisible, !isExitingStrip, !windowWatchInFlight else { return }
        windowWatchInFlight = true
        let expectedBaseline = lastObservedLayer0WIDs
        Task.detached(priority: .utility) {
            let currentWIDs = Self.captureOnScreenLayer0WIDs()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.windowWatchInFlight = false
                guard self.isVisible, !self.isExitingStrip else { return }
                guard let baseline = expectedBaseline ?? self.lastObservedLayer0WIDs else {
                    self.lastObservedLayer0WIDs = currentWIDs
                    return
                }
                guard currentWIDs != baseline else { return }
                self.lastObservedLayer0WIDs = currentWIDs
                if self.isShowingPersistentStrip {
                    self.refreshAlwaysOnGroupsSoon(includeCandidates: false)
                } else {
                    self.refreshVisibleAutoHideGroupsSoon(includeCandidates: false)
                }
            }
        }
    }

    /// 记录切桌面（`activeSpaceDidChange`）或触控板多指系统手势信号时刻，供空名单抗抖宽限窗口判定。
    func notifySpaceTransitionHint() {
        lastSpaceTransitionAt = CFAbsoluteTimeGetCurrent()
    }

    /// 自动隐藏态展开期间（悬停或持续展示）：轻防抖（默认 0.12s，切桌面传极短延迟）后台刷新当前屏窗口与运行集合，
    /// 保证在程序坞上不移走期间新启动的 App 也能实时枚举并平滑入列，且不会让慢防抖推迟已挂载的快刷新。
    func refreshVisibleAutoHideGroupsSoon(includeCandidates: Bool = false, delay: TimeInterval = 0.12) {
        guard isVisible, !isShowingPersistentStrip else { return }
        if includeCandidates { autoHideNeedsCandidatesRefresh = true }
        if autoHideRefreshInFlight {
            autoHideRefreshPendingFollowUpDelay = min(autoHideRefreshPendingFollowUpDelay ?? .infinity, delay)
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        let targetFireAt = now + delay
        if autoHideRefreshWork != nil,
           autoHideRefreshScheduledFireAt > now,
           targetFireAt > autoHideRefreshScheduledFireAt {
            return
        }
        autoHideRefreshWork?.cancel()
        autoHideRefreshScheduledFireAt = targetFireAt
        let work = DispatchWorkItem { [weak self] in
            self?.startVisibleAutoHideRefresh()
        }
        autoHideRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func startVisibleAutoHideRefresh(includeCandidates: Bool = false) {
        autoHideRefreshWork = nil
        autoHideRefreshScheduledFireAt = 0
        guard isVisible, !isShowingPersistentStrip,
              let displayID = activeDisplayID,
              let screen = Self.screen(for: displayID) ?? activeScreen else {
            return
        }
        let needsCandidates = includeCandidates || autoHideNeedsCandidatesRefresh
        autoHideNeedsCandidatesRefresh = false
        guard !autoHideRefreshInFlight else {
            if needsCandidates { autoHideNeedsCandidatesRefresh = true }
            autoHideRefreshPendingFollowUpDelay = min(autoHideRefreshPendingFollowUpDelay ?? .infinity, 0.12)
            return
        }

        autoHideRefreshInFlight = true
        let gen = openGeneration
        let epochAtStart = cacheEpoch
        let startedAt = CFAbsoluteTimeGetCurrent()
        let existingWIDs = Set(groups.flatMap { $0.windows.map(\.wid) })

        Task.detached(priority: .userInitiated) {
            let sigWIDs = Self.captureOnScreenLayer0WIDs()
            let raw = WindowEnumerator.rawGroups(on: screen, includeMinimized: true)
            let rawHasWindowed = raw.contains { !$0.windows.isEmpty }
            let previousWindowsHaveLiveSpace: Bool = (!rawHasWindowed && !existingWIDs.isEmpty)
                ? WindowFocuser.anyWindowHasLiveSpace(existingWIDs)
                : false
            // 过渡期读空复检直接复用运行集缓存，避免 0.14s 重试期反复同步 com.apple.dock plist 与全进程扫描 ✓
            let skipAuxiliaryScans = !needsCandidates && !rawHasWindowed && !existingWIDs.isEmpty
            let candidates = needsCandidates ? DockAppsProvider.computeCandidates() : nil
            if !needsCandidates && !skipAuxiliaryScans {
                _ = DockAppsProvider.refreshNativePinnedApps()
            }
            let running = skipAuxiliaryScans
                ? DockAppsProvider.runningSet()
                : DockAppsProvider.computeRunningSet()

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.autoHideRefreshInFlight = false
                let pendingFollowUp = self.autoHideRefreshPendingFollowUpDelay
                self.autoHideRefreshPendingFollowUpDelay = nil
                guard self.isVisible,
                      !self.isShowingPersistentStrip,
                      self.openGeneration == gen,
                      self.activeDisplayID == displayID else {
                    return
                }

                let targetScreen = Self.screen(for: displayID) ?? self.activeScreen ?? screen
                var ordered = WindowEnumerator.orderByMRU(raw, on: targetScreen)
                ordered = self.filterAliveGroups(ordered, prunedSince: startedAt)

                // 切桌面前的在途枚举晚到且返回空/全无窗 ⇒ 拒绝落盘，立刻补跑极短复检
                if startedAt < self.lastSpaceTransitionAt,
                   !ordered.contains(where: { !$0.windows.isEmpty }),
                   !self.groups.isEmpty {
                    let retryDelay = min(
                        pendingFollowUp ?? DockEmptyRefreshPolicy.spaceChangeFastRefreshDelay,
                        DockEmptyRefreshPolicy.spaceChangeFastRefreshDelay
                    )
                    self.refreshVisibleAutoHideGroupsSoon(includeCandidates: false, delay: retryDelay)
                    return
                }

                IconProvider.prewarmMissing(for: ordered.map { (pid: $0.pid, bundleID: $0.bundleID) })
                if let candidates { DockAppsProvider.storeCandidates(candidates) }
                if !skipAuxiliaryScans {
                    DockAppsProvider.storeRunningSet(running)
                }

                let newLaunchables = DockAppsProvider.launchables(excluding: self.effectiveRunningSet(base: running))
                let applied = self.applyVisibleAutoHideGroups(
                    ordered,
                    launchables: newLaunchables,
                    displayID: displayID,
                    epochAtStart: epochAtStart,
                    sigWIDs: sigWIDs,
                    previousWindowsHaveLiveSpace: previousWindowsHaveLiveSpace,
                    pendingFollowUpDelay: pendingFollowUp,
                    on: targetScreen
                )
                if applied, let pendingFollowUp {
                    self.refreshVisibleAutoHideGroupsSoon(includeCandidates: false, delay: pendingFollowUp)
                }
            }
        }
    }

    @discardableResult
    private func applyVisibleAutoHideGroups(
        _ ordered: [AppGroup],
        launchables newLaunchables: [DockAppsProvider.LaunchableApp],
        displayID: CGDirectDisplayID,
        epochAtStart: Int,
        sigWIDs: Set<CGWindowID>,
        previousWindowsHaveLiveSpace: Bool,
        pendingFollowUpDelay: TimeInterval?,
        on screen: NSScreen
    ) -> Bool {
        guard isVisible, !isShowingPersistentStrip, !isExitingStrip else { return false }
        let unfiltered = orderedGroupsWithLaunching(
            base: ordered,
            on: screen,
            displayID: activeDisplayID
        )
        let partitioned = applyWindowlessPartition(ordered: unfiltered, unlaunched: newLaunchables)
        let resolvedGroups = partitioned.groups
        let resolvedLaunchables = partitioned.launchables

        let nowEnd = CFAbsoluteTimeGetCurrent()
        let decision = DockEmptyRefreshPolicy.evaluate(
            currentIsNonEmpty: !groups.isEmpty,
            newIsEmpty: resolvedGroups.isEmpty,
            consecutiveEmptyCount: transientEmptyConfirmCount,
            now: nowEnd,
            lastSpaceTransitionAt: lastSpaceTransitionAt,
            previousWindowsHaveLiveSpace: previousWindowsHaveLiveSpace
        )
        if case .deferAndRecheck(let retryDelay) = decision {
            transientEmptyConfirmCount += 1
            let delay = min(pendingFollowUpDelay ?? retryDelay, retryDelay)
            refreshVisibleAutoHideGroupsSoon(includeCandidates: false, delay: delay)
            return false
        }
        transientEmptyConfirmCount = 0
        lastObservedLayer0WIDs = sigWIDs
        lastOrderedGroupsByDisplay[displayID] = unfiltered
        if epochAtStart == cacheEpoch,
           !DockEmptyRefreshPolicy.shouldRejectEmptyCacheWrite(
               newIsEmpty: ordered.isEmpty,
               now: nowEnd,
               lastSpaceTransitionAt: lastSpaceTransitionAt
           ) {
            freshGroupsByDisplay[displayID] = CachedGroups(
                groups: ordered,
                updatedAt: nowEnd,
                isFresh: true
            )
        }

        let hoveredPIDNow: pid_t? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].pid : nil }
        let hoveredBundleNow: String? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].bundleID?.lowercased() : nil }

        guard hasRevealedInSession, !groups.isEmpty else {
            transitionVisibleStripGroups(to: resolvedGroups, launchables: resolvedLaunchables)
            reconcileHoverAfterGroupsChange(
                previousHoveredPID: hoveredPIDNow,
                previousHoveredBundleID: hoveredBundleNow,
                on: screen
            )
            return true
        }

        var freshByPID: [pid_t: AppGroup] = [:]
        var freshByLowerBundleID: [String: AppGroup] = [:]
        freshByPID.reserveCapacity(resolvedGroups.count)
        for group in resolvedGroups {
            if freshByPID[group.pid] == nil {
                freshByPID[group.pid] = group
            }
            if let bid = group.bundleID?.lowercased(), freshByLowerBundleID[bid] == nil {
                freshByLowerBundleID[bid] = group
            }
        }

        let launchingSet = Set(launchingBundleIDsInOrder().map { $0.lowercased() })
        var updated: [AppGroup] = []
        updated.reserveCapacity(max(groups.count, resolvedGroups.count))
        var upgradedPlaceholder = false
        var windowsChanged = false
        var hoveredWindowsChanged = false

        // 悬停期间冻结现有图标顺序：原地更新窗口 / 升级负占位 PID，剔除已退出或离屏且不在启动中的项，新增项追加到尾部
        for (idx, existing) in groups.enumerated() {
            if let fresh = freshByPID[existing.pid] {
                if fresh.windows.count != existing.windows.count
                    || fresh.windows.map(\.wid) != existing.windows.map(\.wid) {
                    windowsChanged = true
                    if idx == hoveredAppIndex { hoveredWindowsChanged = true }
                }
                updated.append(fresh)
            } else if existing.pid < 0,
                      let bid = existing.bundleID?.lowercased(),
                      let fresh = freshByLowerBundleID[bid],
                      fresh.pid > 0 {
                if fresh.windows.count != existing.windows.count
                    || fresh.windows.map(\.wid) != existing.windows.map(\.wid) {
                    windowsChanged = true
                    if idx == hoveredAppIndex { hoveredWindowsChanged = true }
                }
                updated.append(fresh)
                upgradedPlaceholder = true
            } else if existing.pid > 0,
                      let bid = existing.bundleID?.lowercased(),
                      launchingSet.contains(bid),
                      NSRunningApplication(processIdentifier: existing.pid)?.isTerminated == false {
                updated.append(existing)
            }
        }

        let updatedPIDs = Set(updated.map(\.pid))
        let updatedBundleIDs = Set(updated.compactMap { $0.bundleID?.lowercased() })
        for fresh in resolvedGroups where !updatedPIDs.contains(fresh.pid) {
            if let bid = fresh.bundleID?.lowercased(), updatedBundleIDs.contains(bid) {
                continue
            }
            updated.append(fresh)
        }

        let pidListChanged = updated.map(\.pid) != groups.map(\.pid)
        let launchablesChanged = resolvedLaunchables.map(\.id) != launchables.map(\.id)
        guard pidListChanged || upgradedPlaceholder || windowsChanged || launchablesChanged else {
            return true
        }

        if pidListChanged || upgradedPlaceholder {
            transitionVisibleStripGroups(to: updated, launchables: resolvedLaunchables)
            reconcileActiveHandoffIfNeeded(on: screen)
            reconcileHoverAfterGroupsChange(
                previousHoveredPID: hoveredPIDNow,
                previousHoveredBundleID: hoveredBundleNow,
                on: screen
            )
            return true
        }

        let oldHasToggle = showsTailToggleButton
        groups = updated
        launchables = resolvedLaunchables
        if windowsChanged {
            refreshRunningSlotGroups()
        }
        if hoveredWindowsChanged,
           trayPanel?.isVisible == true,
           let idx = hoveredAppIndex,
           groups.indices.contains(idx) {
            if groups[idx].windows.isEmpty {
                hideTray()
            } else {
                updateTray(for: idx, on: screen)
            }
        }
        if oldHasToggle != showsTailToggleButton || showingLaunchSegment {
            layoutAndShowStrip(on: screen)
        }
        return true
    }

    func reconcileHoverAfterGroupsChange(
        previousHoveredPID: pid_t?,
        previousHoveredBundleID: String?,
        on screen: NSScreen?
    ) {
        if let previousHoveredPID {
            if let newIndex = groups.firstIndex(where: { $0.pid == previousHoveredPID })
                ?? previousHoveredBundleID.flatMap({ bid in
                    groups.firstIndex(where: { $0.bundleID?.lowercased() == bid })
                }) {
                hoveredAppIndex = newIndex
                let windowCount = groups[newIndex].windows.count
                selectedWindowIndex = min(selectedWindowIndex, max(0, windowCount - 1))
                if trayPanel?.isVisible == true, let screen {
                    if windowCount > 0 {
                        updateTray(for: newIndex, on: screen)
                    } else {
                        hideTray()
                    }
                }
            } else {
                hoveredAppIndex = nil
                selectedWindowIndex = 0
                isSideChipStackExpanded = false
                hideTray()
            }
        } else if hoveredAppIndex != nil {
            hoveredAppIndex = nil
            selectedWindowIndex = 0
            isSideChipStackExpanded = false
            hideTray()
        }
    }

    private func syncVisibleAutoHideLaunchingGroups() {
        guard isVisible, !isShowingPersistentStrip else { return }
        let oldHasToggle = showsTailToggleButton
        let unlaunched = DockAppsProvider.launchables(excluding: effectiveRunningSet())
        let newLaunchables: [DockAppsProvider.LaunchableApp]
        if let displayID = activeDisplayID, let screen = activeScreen ?? Self.screen(for: displayID) {
            let unfiltered = currentUnfilteredGroups(for: displayID, on: screen)
            newLaunchables = applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunched).launchables
        } else {
            newLaunchables = unlaunched
        }
        guard !showingLaunchSegment, !segmentFlipTarget, segmentFlipAngle == 0 else {
            launchables = newLaunchables
            if showingLaunchSegment,
               segmentFlipAngle == 0, segmentFlipMidWork == nil, segmentFlipFinishWork == nil,
               oldHasToggle != showsTailToggleButton,
               let screen = activeScreen ?? activeDisplayID.flatMap(Self.screen(for:)) {
                layoutAndShowStrip(on: screen)
            }
            return
        }

        let launchingSet = Set(launchingBundleIDsInOrder().map { $0.lowercased() })
        let hoveredPIDNow: pid_t? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].pid : nil }
        let hoveredBundleNow: String? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].bundleID?.lowercased() : nil }

        var needsWindowRefresh = false
        var kept: [AppGroup] = []
        kept.reserveCapacity(groups.count)
        for g in groups {
            if g.pid < 0 {
                if let bid = g.bundleID {
                    if launchingSet.contains(bid.lowercased()) {
                        if let app = attentionMonitor.pid(forLaunchingBundleID: bid)
                            .flatMap({ NSRunningApplication(processIdentifier: $0) })
                            ?? NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                                .first(where: { !$0.isTerminated }),
                           !app.isTerminated, app.processIdentifier > 0 {
                            kept.append(AppGroup(pid: app.processIdentifier, appName: g.appName, bundleID: bid, windows: g.windows))
                        } else {
                            kept.append(g)
                        }
                    } else if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                        .first(where: { !$0.isTerminated && $0.processIdentifier > 0 && $0.activationPolicy == .regular }) {
                        // 刚退出 .launching 且仍在运行，等待窗口枚举拉齐真实窗口
                        kept.append(AppGroup(
                            pid: app.processIdentifier,
                            appName: app.localizedName ?? g.appName,
                            bundleID: bid,
                            windows: g.windows
                        ))
                        needsWindowRefresh = true
                    }
                }
                continue
            }
            let isStillLaunching = g.bundleID.map { launchingSet.contains($0.lowercased()) } ?? false
            if let app = NSRunningApplication(processIdentifier: g.pid), !app.isTerminated {
                if !g.windows.isEmpty || isStillLaunching {
                    kept.append(g)
                } else if app.activationPolicy == .regular {
                    // 刚启动结束（isStillLaunching 刚变 false）但尚未枚举出窗口的存活常规 App：先保留并触发实时枚举
                    kept.append(g)
                    needsWindowRefresh = true
                }
            }
        }

        if needsWindowRefresh {
            refreshVisibleAutoHideGroupsSoon(includeCandidates: true)
        }

        let updated = orderByNativeDockPreservingTail(appendingLaunchingPlaceholders(to: kept))
        guard updated.map(\.pid) != groups.map(\.pid) else {
            launchables = newLaunchables
            if oldHasToggle != showsTailToggleButton,
               let screen = activeScreen ?? activeDisplayID.flatMap(Self.screen(for:)) {
                layoutAndShowStrip(on: screen)
            }
            return
        }

        transitionVisibleStripGroups(to: updated, launchables: newLaunchables)
        if let screen = activeScreen ?? activeDisplayID.flatMap(Self.screen(for:)) {
            reconcileActiveHandoffIfNeeded(on: screen)
        }
        reconcileHoverAfterGroupsChange(
            previousHoveredPID: hoveredPIDNow,
            previousHoveredBundleID: hoveredBundleNow,
            on: activeScreen ?? activeDisplayID.flatMap(Self.screen(for:))
        )
    }

    private func performPeekHandoffIfNeeded(on screen: NSScreen) {
        let bid = pendingHandoffBundleID
        pendingHandoffBundleID = nil
        guard let bid,
              !showingLaunchSegment,
              peekChipController.isPeekVisible(on: screen, position: position),
              let slotRect = slotIconRect(forBundleID: bid, on: screen, position: position),
              let currentPeekRect = peekChipController.currentPeekIconRect else {
            if peekChipController.isPeekVisible || peekChipController.currentPeekBundleID != nil {
                peekChipController.hidePeek(animated: false)
            }
            handoffHiddenBundleID = nil
            return
        }
        let maxAxisDelta = max(metrics.icon * 0.5, 28)
        guard DockLayoutGeometry.shouldHandoffPeekIntoSlot(
            peekIconRect: currentPeekRect,
            slotIconRect: slotRect,
            position: position,
            maxAxisDelta: maxAxisDelta
        ) else {
            // 槽位在启动途中已显著迁移（例如应用刚激活抢占排头）：禁止探头跨格斜飞横穿 Dock，
            // 改由原地极快淡出让位，条带内真槽位直接随条带顺滑入场 ✓
            handoffHiddenBundleID = nil
            peekChipController.dismissForRelocatedDockSlot()
            return
        }
        handoffHiddenBundleID = bid
        let gen = openGeneration
        peekChipController.handoffIntoDockSlot(
            targetIconRect: slotRect,
            inStripHopAmplitude: metrics.icon * 0.18,
            duration: 0.20
        ) { [weak self] in
            guard let self else { return }
            if self.openGeneration == gen, self.handoffHiddenBundleID == bid {
                self.handoffHiddenBundleID = nil
            }
        }
    }

    /// 0.20s 接力途中若真枚举落地微调了条带高度/位置，同步修正接力终点或立即收口，防止落空瞬移。
    private func reconcileActiveHandoffIfNeeded(on screen: NSScreen) {
        guard peekChipController.isHandingOff,
              let bid = handoffHiddenBundleID else {
            return
        }
        guard !showingLaunchSegment,
              let newSlotRect = slotIconRect(forBundleID: bid, on: screen, position: position),
              let currentPeekRect = peekChipController.currentPeekIconRect,
              DockLayoutGeometry.shouldHandoffPeekIntoSlot(
                  peekIconRect: currentPeekRect,
                  slotIconRect: newSlotRect,
                  position: position,
                  maxAxisDelta: max(metrics.icon * 0.5, 28)
              ) else {
            peekChipController.cancelHandoff()
            handoffHiddenBundleID = nil
            return
        }
        peekChipController.retargetHandoff(
            to: newSlotRect,
            inStripHopAmplitude: metrics.icon * 0.18
        )
    }

    private static func appDisplayName(forBundleID bundleID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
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
        let cachedWIDs = Set((freshGroupsByDisplay[displayID]?.groups ?? []).flatMap { $0.windows.map(\.wid) })

        Task.detached(priority: .userInitiated) {
            let sigWIDs = Self.captureOnScreenLayer0WIDs()
            let raw = WindowEnumerator.rawGroups(on: screen, includeMinimized: true)
            let rawHasWindowed = raw.contains { !$0.windows.isEmpty }
            let previousCachedWindowsHaveLiveSpace: Bool = (!rawHasWindowed && !cachedWIDs.isEmpty)
                ? WindowFocuser.anyWindowHasLiveSpace(cachedWIDs)
                : false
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
                if self.isVisible, self.activeDisplayID == displayID {
                    self.lastObservedLayer0WIDs = sigWIDs
                }
                let ordered = WindowEnumerator.orderByMRU(raw, on: currentScreen)
                // ★★ 2026-11-27:无论 epoch 变没变都先**洗掉死进程**再落地 ——
                //   刚退出的 App 的 `didTerminate` 可能还排在队列里，靠它剪是赶不上这一趟的 ✗
                let cleaned = self.filterAliveGroups(ordered, prunedSince: startedAt)
                DockAppsProvider.storeCandidates(candidates)
                DockAppsProvider.storeRunningSet(running)
                let nowEnd = CFAbsoluteTimeGetCurrent()
                if epochAtStart == self.cacheEpoch,
                   !DockEmptyRefreshPolicy.shouldRejectEmptyCacheWrite(
                       newIsEmpty: cleaned.isEmpty,
                       now: nowEnd,
                       lastSpaceTransitionAt: self.lastSpaceTransitionAt
                   ) {
                    self.freshGroupsByDisplay[displayID] = CachedGroups(
                        groups: cleaned,
                        updatedAt: nowEnd,
                        isFresh: true
                    )
                    self.lastOrderedGroupsByDisplay[displayID] = self.orderByNativeDockPreservingTail(cleaned)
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
                        startedAt: startedAt,
                        previousCachedWindowsHaveLiveSpace: previousCachedWindowsHaveLiveSpace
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

        cancelStripIdleReclaim()
        onWillOpen?()
        cancelPendingPeekSlotResolve()
        let nextPosition = Keys.currentDockPosition
        let handingOffBid: String? = peekChipController.isPeekVisible(on: screen, position: nextPosition)
            ? peekChipController.currentPeekBundleID
            : nil
        pendingHandoffBundleID = handingOffBid
        handoffHiddenBundleID = nil
        peekChipController.hideBeacon(animated: false)
        if handingOffBid == nil {
            peekChipController.hideAll()
        }

        // 若正在播退场动画，立刻中断并准备原地滑回（无缝可打断）
        let resumingFromExit = isExitingStrip && (stripPanel?.isVisible == true)
        stopStripAnimation()
        stopTrayAnimation()
        openFallbackWork?.cancel()
        openFallbackWork = nil
        openEmptyRetryWork?.cancel()
        openEmptyRetryWork = nil
        openEmptyRetryCount = 0
        transientEmptyConfirmCount = 0
        autoHideRefreshWork?.cancel()
        autoHideRefreshWork = nil
        autoHideRefreshScheduledFireAt = 0
        autoHideRefreshPendingFollowUpDelay = nil
        autoHideNeedsCandidatesRefresh = false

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
        resetSegmentFlipImmediately()
        hoveredAppIndex = nil
        hoveredLaunchIndex = nil
        hoveredTailToggle = false
        clearTrashInteractionState()
        trashFeedbackDismissWork?.cancel()
        trashFeedbackDismissWork = nil
        trashDropFeedbackMessage = nil
        selectedWindowIndex = 0
        isSideChipStackExpanded = false
        stripShrinkKeepAliveRect = nil
        resetDiagonalGuard()
        isVisible = true
        LivePreviewPool.shared.setAccepting(true, owner: .dock, gateDelay: 0)
        screenScale = screen.backingScaleFactor

        let unlaunched = DockAppsProvider.launchables(excluding: effectiveRunningSet())
        launchables = unlaunched

        installMonitors()
        startHoverPolling()
        startWindowWatch(interval: 0.45)

        let now = CFAbsoluteTimeGetCurrent()
        // ★★ 2026-11-27:缓存**干净**（没被标脏，剪枝过的名单依旧有效）就 0ms 直出，
        //   不再卡「0.4s 有效期」—— 贴边唤起为一次无意义的「续鲜」等枚举是纯浪费 ✗
        if let cached = freshGroupsByDisplay[displayID],
           cached.isFresh || now - cached.updatedAt <= 0.4 {
            let alive = filterAliveGroups(cached.groups)
            // 过渡期内拿到空缓存 ⇒ 不走 0ms 直出「无本屏窗口」，跌落到下方真实枚举路径
            if alive.isEmpty && DockEmptyRefreshPolicy.isInSpaceTransitionGrace(
                now: now,
                lastSpaceTransitionAt: lastSpaceTransitionAt
            ) {
                // fall through to live enumeration below
            } else {
                // 干净的缓存就算这次全员被洗掉（例如刚全部退出）也直出，别把用户押在枚举上 ✓
                if !alive.isEmpty || cached.isFresh {
                    let unfiltered = orderedGroupsWithLaunching(
                        base: alive,
                        on: screen,
                        displayID: displayID,
                        commitAlwaysOnOrder: true
                    )
                    lastOrderedGroupsByDisplay[displayID] = unfiltered
                    let partitioned = applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunched)
                    groups = partitioned.groups
                    launchables = partitioned.launchables
                    layoutAndShowStrip(on: screen)
                    performPeekHandoffIfNeeded(on: screen)
                    pollHover()
                }
                // 干净但久未续鲜：补一趟**不改顺序**的轻量复核（只剔幽灵 + 同步窗口数 + 补新开窗）✓
                // 即使距上次续鲜 ≤0.4s，也做一次 ~0.2ms 的 `CGWindowList` 签名快检，兜住 `.accessory` 等
                // 不发 `didLaunch`/`didActivate` 却刚刚开窗的应用（如灵动岛设置窗）✓
                if !prewarmInFlightDisplays.contains(displayID) {
                    let startedAt = now
                    let epochAtStart = cacheEpoch
                    let needsFullRecheck = (now - cached.updatedAt > 0.4)
                    let cachedWIDs = Set(alive.flatMap { $0.windows.map(\.wid) })
                    let cachedOnScreenWIDs = Set(alive.flatMap { $0.windows.filter { !$0.isMinimized }.map(\.wid) })
                    Task.detached(priority: .utility) {
                        let sigWIDs = Self.captureOnScreenLayer0WIDs()
                        let missingNewWindow = !sigWIDs.subtracting(cachedOnScreenWIDs).isEmpty
                        guard needsFullRecheck || missingNewWindow else {
                            await MainActor.run { [weak self] in
                                guard let self, self.isVisible, self.openGeneration == gen else { return }
                                self.lastObservedLayer0WIDs = sigWIDs
                            }
                            return
                        }
                        let raw = WindowEnumerator.rawGroups(on: screen, includeMinimized: true)
                        let rawHasWindowed = raw.contains { !$0.windows.isEmpty }
                        let previousCachedWindowsHaveLiveSpace: Bool = (!rawHasWindowed && !cachedWIDs.isEmpty)
                            ? WindowFocuser.anyWindowHasLiveSpace(cachedWIDs)
                            : false
                        _ = DockAppsProvider.refreshNativePinnedApps()
                        let running = DockAppsProvider.computeRunningSet()

                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            let targetScreen = Self.screen(for: displayID) ?? screen
                            let ordered = WindowEnumerator.orderByMRU(raw, on: targetScreen)
                            let nowEnd = CFAbsoluteTimeGetCurrent()
                            let cleanedForCache = self.filterAliveGroups(ordered, prunedSince: startedAt)
                            if self.isVisible,
                               self.openGeneration == gen,
                               !(cleanedForCache.isEmpty && DockEmptyRefreshPolicy.isInSpaceTransitionGrace(
                                   now: nowEnd,
                                   lastSpaceTransitionAt: self.lastSpaceTransitionAt
                               )) {
                                self.lastObservedLayer0WIDs = sigWIDs
                            }
                            IconProvider.prewarmMissing(for: ordered.map { (pid: $0.pid, bundleID: $0.bundleID) })
                            DockAppsProvider.storeRunningSet(running)
                            if epochAtStart == self.cacheEpoch,
                               !DockEmptyRefreshPolicy.shouldRejectEmptyCacheWrite(
                                   newIsEmpty: cleanedForCache.isEmpty,
                                   now: nowEnd,
                                   lastSpaceTransitionAt: self.lastSpaceTransitionAt
                               ) {
                                self.freshGroupsByDisplay[displayID] = CachedGroups(
                                    groups: cleanedForCache,
                                    updatedAt: nowEnd,
                                    isFresh: true
                                )
                            }
                            self.handleOpenEnumerationResult(
                                ordered: ordered,
                                running: running,
                                displayID: displayID,
                                generation: gen,
                                startedAt: startedAt,
                                previousCachedWindowsHaveLiveSpace: previousCachedWindowsHaveLiveSpace
                            )
                        }
                    }
                }
                return
            }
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
            let unfiltered = self.orderedGroupsWithLaunching(
                base: aliveFallback,
                on: currentScreen,
                displayID: displayID,
                commitAlwaysOnOrder: true
            )
            self.lastOrderedGroupsByDisplay[displayID] = unfiltered
            let unlaunchedNow = DockAppsProvider.launchables(excluding: self.effectiveRunningSet())
            let partitioned = self.applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunchedNow)
            self.groups = partitioned.groups
            self.launchables = partitioned.launchables
            self.layoutAndShowStrip(on: currentScreen)
            self.performPeekHandoffIfNeeded(on: currentScreen)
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

        let cachedWIDs = Set((freshGroupsByDisplay[displayID]?.groups ?? []).flatMap { $0.windows.map(\.wid) })

        Task.detached(priority: .userInitiated) {
            let sigWIDs = Self.captureOnScreenLayer0WIDs()
            let raw = WindowEnumerator.rawGroups(on: screen, includeMinimized: true)
            let rawHasWindowed = raw.contains { !$0.windows.isEmpty }
            let previousCachedWindowsHaveLiveSpace: Bool = (!rawHasWindowed && !cachedWIDs.isEmpty)
                ? WindowFocuser.anyWindowHasLiveSpace(cachedWIDs)
                : false
            let candidates = DockAppsProvider.computeCandidates()
            let running = DockAppsProvider.computeRunningSet()

            await MainActor.run { [weak self] in
                guard let self else { return }
                let targetScreen = Self.screen(for: displayID) ?? self.activeScreen ?? screen
                let ordered = WindowEnumerator.orderByMRU(raw, on: targetScreen)
                let nowEnd = CFAbsoluteTimeGetCurrent()
                let cleanedForCache = self.filterAliveGroups(ordered, prunedSince: startedAt)
                if self.isVisible,
                   self.openGeneration == gen,
                   !(cleanedForCache.isEmpty && DockEmptyRefreshPolicy.isInSpaceTransitionGrace(
                       now: nowEnd,
                       lastSpaceTransitionAt: self.lastSpaceTransitionAt
                   )) {
                    self.lastObservedLayer0WIDs = sigWIDs
                }
                // ★★ 2026-11-25:新冒出来的 App(刚启动 / 刚从无窗变有窗)先派后台预热图标 ——
                //   已命中 bundleID 二级缓存的当场 0ms 回填,其余抢在用户看到白纸之前落账 ✓
                IconProvider.prewarmMissing(for: ordered.map { (pid: $0.pid, bundleID: $0.bundleID) })
                DockAppsProvider.storeCandidates(candidates)
                DockAppsProvider.storeRunningSet(running)
                if epochAtStart == self.cacheEpoch,
                   !DockEmptyRefreshPolicy.shouldRejectEmptyCacheWrite(
                       newIsEmpty: cleanedForCache.isEmpty,
                       now: nowEnd,
                       lastSpaceTransitionAt: self.lastSpaceTransitionAt
                   ) {
                    self.freshGroupsByDisplay[displayID] = CachedGroups(
                        groups: cleanedForCache,
                        updatedAt: nowEnd,
                        isFresh: true
                    )
                }
                self.handleOpenEnumerationResult(
                    ordered: ordered,
                    running: running,
                    displayID: displayID,
                    generation: gen,
                    startedAt: startedAt,
                    previousCachedWindowsHaveLiveSpace: previousCachedWindowsHaveLiveSpace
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
        startedAt: CFAbsoluteTime,
        previousCachedWindowsHaveLiveSpace: Bool = false
    ) {
        guard isVisible,
              generation == openGeneration,
              activeDisplayID == displayID,
              let currentScreen = Self.screen(for: displayID) ?? activeScreen else {
            return
        }

        openFallbackWork?.cancel()
        openFallbackWork = nil
        openEmptyRetryWork?.cancel()
        openEmptyRetryWork = nil

        let cleaned = filterAliveGroups(ordered, prunedSince: startedAt)
        let unfiltered = orderedGroupsWithLaunching(
            base: cleaned,
            on: currentScreen,
            displayID: displayID,
            commitAlwaysOnOrder: true
        )
        let unlaunched = DockAppsProvider.launchables(excluding: effectiveRunningSet(base: running))
        let partitioned = applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunched)
        let resolvedGroups = partitioned.groups
        let resolvedLaunchables = partitioned.launchables

        // a) 首屏还没上屏 ⇒ 直接按本轮枚举落名单（这是唯一允许「整块换」的时刻）✓
        guard hasRevealedInSession else {
            let now = CFAbsoluteTimeGetCurrent()
            if DockEmptyRefreshPolicy.shouldRetryInitialEmptyOpen(
                newIsEmpty: resolvedGroups.isEmpty,
                retryCount: openEmptyRetryCount,
                now: now,
                lastSpaceTransitionAt: lastSpaceTransitionAt,
                previousCachedWindowsHaveLiveSpace: previousCachedWindowsHaveLiveSpace
            ) {
                openEmptyRetryCount += 1
                let cachedWIDs = Set((freshGroupsByDisplay[displayID]?.groups ?? []).flatMap { $0.windows.map(\.wid) })
                let epochAtRetry = cacheEpoch
                let retryStartedAt = now
                let work = DispatchWorkItem { [weak self] in
                    guard let self,
                          self.isVisible,
                          self.openGeneration == generation,
                          self.activeDisplayID == displayID,
                          !self.hasRevealedInSession,
                          let retryScreen = Self.screen(for: displayID) ?? self.activeScreen else {
                        return
                    }
                    Task.detached(priority: .userInitiated) {
                        let raw = WindowEnumerator.rawGroups(on: retryScreen, includeMinimized: true)
                        let rawHasWindowed = raw.contains { !$0.windows.isEmpty }
                        let hasLiveSpace: Bool = (!rawHasWindowed && !cachedWIDs.isEmpty)
                            ? WindowFocuser.anyWindowHasLiveSpace(cachedWIDs)
                            : false
                        let retryRunning = rawHasWindowed
                            ? DockAppsProvider.computeRunningSet()
                            : DockAppsProvider.runningSet()
                        await MainActor.run { [weak self] in
                            guard let self,
                                  self.isVisible,
                                  self.openGeneration == generation,
                                  self.activeDisplayID == displayID else {
                                return
                            }
                            let targetScreen = Self.screen(for: displayID) ?? self.activeScreen ?? retryScreen
                            let retryOrdered = WindowEnumerator.orderByMRU(raw, on: targetScreen)
                            if rawHasWindowed {
                                DockAppsProvider.storeRunningSet(retryRunning)
                            }
                            let retryNow = CFAbsoluteTimeGetCurrent()
                            let retryCleaned = self.filterAliveGroups(retryOrdered, prunedSince: retryStartedAt)
                            if epochAtRetry == self.cacheEpoch,
                               !DockEmptyRefreshPolicy.shouldRejectEmptyCacheWrite(
                                   newIsEmpty: retryCleaned.isEmpty,
                                   now: retryNow,
                                   lastSpaceTransitionAt: self.lastSpaceTransitionAt
                               ) {
                                self.freshGroupsByDisplay[displayID] = CachedGroups(
                                    groups: retryCleaned,
                                    updatedAt: retryNow,
                                    isFresh: true
                                )
                            }
                            self.handleOpenEnumerationResult(
                                ordered: retryOrdered,
                                running: retryRunning,
                                displayID: displayID,
                                generation: generation,
                                startedAt: retryStartedAt,
                                previousCachedWindowsHaveLiveSpace: hasLiveSpace
                            )
                        }
                    }
                }
                openEmptyRetryWork = work
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + DockEmptyRefreshPolicy.transitionRecheckDelay,
                    execute: work
                )
                return
            }
            openEmptyRetryCount = 0
            lastOrderedGroupsByDisplay[displayID] = unfiltered
            groups = resolvedGroups
            launchables = resolvedLaunchables
            layoutAndShowStrip(on: currentScreen)
            performPeekHandoffIfNeeded(on: currentScreen)
            pollHover()
            return
        }

        // b) 已上屏但当前是空名单（兜底吐了个空）⇒ 整块补上，同样不许空屏
        guard !groups.isEmpty || resolvedGroups.isEmpty else {
            lastOrderedGroupsByDisplay[displayID] = unfiltered
            groups = resolvedGroups
            launchables = resolvedLaunchables
            layoutAndShowStrip(on: currentScreen)
            performPeekHandoffIfNeeded(on: currentScreen)
            pollHover()
            return
        }

        // c) 已上屏：**冻结已有顺序**，只按 PID 剔幽灵 / 原地升级启动占位 / 补末尾新增项 / 原地换新事实 ✓
        var freshByPID: [pid_t: AppGroup] = [:]
        var freshByLowerBundleID: [String: AppGroup] = [:]
        freshByPID.reserveCapacity(resolvedGroups.count)
        for group in resolvedGroups {
            if freshByPID[group.pid] == nil {
                freshByPID[group.pid] = group
            }
            if let bid = group.bundleID?.lowercased(), freshByLowerBundleID[bid] == nil {
                freshByLowerBundleID[bid] = group
            }
        }
        var updated: [AppGroup] = []
        updated.reserveCapacity(max(groups.count, resolvedGroups.count))
        var removedPIDs: [pid_t] = []
        var upgradedPlaceholder = false
        var windowsChanged = false
        for existing in groups {
            if let fresh = freshByPID[existing.pid] {
                if fresh.windows.count != existing.windows.count { windowsChanged = true }
                updated.append(fresh)
            } else if existing.pid < 0,
                      let bid = existing.bundleID?.lowercased(),
                      let fresh = freshByLowerBundleID[bid],
                      fresh.pid > 0 {
                // 负占位 PID 升级为真实正 PID：原地继承槽位，不删不跳
                if fresh.windows.count != existing.windows.count { windowsChanged = true }
                updated.append(fresh)
                upgradedPlaceholder = true
            } else {
                removedPIDs.append(existing.pid)
            }
        }

        let updatedPIDs = Set(updated.map(\.pid))
        let updatedBundleIDs = Set(updated.compactMap { $0.bundleID?.lowercased() })
        var addedAny = false
        for fresh in resolvedGroups where !updatedPIDs.contains(fresh.pid) {
            if let bid = fresh.bundleID?.lowercased(), updatedBundleIDs.contains(bid) {
                continue
            }
            updated.append(fresh)
            addedAny = true
        }

        if updated.isEmpty, !groups.isEmpty {
            let decision = DockEmptyRefreshPolicy.evaluate(
                currentIsNonEmpty: true,
                newIsEmpty: true,
                consecutiveEmptyCount: transientEmptyConfirmCount,
                now: CFAbsoluteTimeGetCurrent(),
                lastSpaceTransitionAt: lastSpaceTransitionAt,
                previousWindowsHaveLiveSpace: previousCachedWindowsHaveLiveSpace
            )
            if case .deferAndRecheck(let retryDelay) = decision {
                transientEmptyConfirmCount += 1
                refreshVisibleAutoHideGroupsSoon(includeCandidates: false, delay: retryDelay)
                return
            }
        }
        transientEmptyConfirmCount = 0
        lastOrderedGroupsByDisplay[displayID] = unfiltered

        let launchablesChanged = resolvedLaunchables.map(\.id) != launchables.map(\.id)
        guard !removedPIDs.isEmpty || addedAny || upgradedPlaceholder || windowsChanged || launchablesChanged else { return }

        let hoveredPIDNow: pid_t? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].pid : nil }
        let hoveredBundleNow: String? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].bundleID?.lowercased() : nil }

        if !removedPIDs.isEmpty || addedAny {
            transitionVisibleStripGroups(to: updated, launchables: resolvedLaunchables)
            reconcileActiveHandoffIfNeeded(on: currentScreen)
            reconcileHoverAfterGroupsChange(
                previousHoveredPID: hoveredPIDNow,
                previousHoveredBundleID: hoveredBundleNow,
                on: currentScreen
            )
        } else if upgradedPlaceholder {
            groups = updated
            launchables = resolvedLaunchables
            syncRunningSlotsImmediately()
            reconcileActiveHandoffIfNeeded(on: currentScreen)
            reconcileHoverAfterGroupsChange(
                previousHoveredPID: hoveredPIDNow,
                previousHoveredBundleID: hoveredBundleNow,
                on: currentScreen
            )
        } else {
            let oldHasToggle = showsTailToggleButton
            groups = updated
            launchables = resolvedLaunchables
            // PID 集合没变、只有窗口数变了 ⇒ 只换槽里的 group，**不碰窗框**（一个像素都不挪）✓
            if windowsChanged {
                refreshRunningSlotGroups()
            }
            if oldHasToggle != showsTailToggleButton || (showingLaunchSegment && launchablesChanged) {
                layoutAndShowStrip(on: currentScreen)
                reconcileActiveHandoffIfNeeded(on: currentScreen)
            }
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
        Haptics.cancelPending()
        cancelPendingPeekSlotResolve()
        pendingHandoffBundleID = nil
        handoffHiddenBundleID = nil
        if peekChipController.isHandingOff {
            peekChipController.hidePeek(animated: false)
        }
        isVisible = false
        openGeneration &+= 1
        let dismissGen = openGeneration

        openFallbackWork?.cancel()
        openFallbackWork = nil
        openEmptyRetryWork?.cancel()
        openEmptyRetryWork = nil
        openEmptyRetryCount = 0
        transientEmptyConfirmCount = 0
        autoHideRefreshWork?.cancel()
        autoHideRefreshWork = nil
        autoHideRefreshScheduledFireAt = 0
        autoHideRefreshPendingFollowUpDelay = nil
        autoHideNeedsCandidatesRefresh = false
        resetSegmentFlipImmediately()
        stripMorphGeneration &+= 1
        stripMorphStartWork?.cancel()
        stripMorphStartWork = nil
        stripMorphFinishWork?.cancel()
        stripMorphFinishWork = nil
        stripMorphTargetWindowFrame = nil
        liveCaptureDebounceWork?.cancel()
        liveCaptureDebounceWork = nil
        if !instantTrayHide {
            LivePreviewPool.shared.stopAll(reason: "程序坞关闭", owner: .dock)
        }
        stopHoverPolling()
        stopWindowWatch()
        stopClickGateTimer()
        removeMonitors()
        stopStripAnimation()
        stopTrayAnimation()

        // 退场动画期间立即释放事件穿透，不挡用户后续点击
        clearTrashInteractionState()
        trashFeedbackDismissWork?.cancel()
        trashFeedbackDismissWork = nil
        trashDropFeedbackMessage = nil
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
        stripShrinkKeepAliveRect = nil
        currentTrayContentRect = nil
        expandedSideTrayContentRect = nil
        currentEnvelopeContentRect = nil
        envelopeCache = nil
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
            if let panel = self.trayPanel, panel.frame.size != Self.tinyBackingRect.size {
                self.scheduleTrayIdleReclaim(after: 20)
            }
            if let panel = self.stripPanel, panel.frame.size != Self.tinyBackingRect.size {
                self.scheduleStripIdleReclaim(after: 45)
            }
            self.hoveredAppIndex = nil
            self.hoveredLaunchIndex = nil
            self.hoveredTailToggle = false
            self.clearTrashInteractionState()
            self.selectedWindowIndex = 0
            self.isSideChipStackExpanded = false
            self.showingLaunchSegment = false
            self.resetSegmentFlipImmediately()
            self.resetDiagonalGuard()
            self.trayContentSize = .zero
            self.resetFluidEnvelopeState()
            self.groups = []
            // 渲染槽一并清空（否则退场后还提着一位幽灵槽的 group）
            self.syncRunningSlotsImmediately()
            self.glassEpoch &+= 1
            self.scheduleCacheRefreshSoon(markDirty: false)
            self.resumePeekOrBeaconIfNeeded()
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
    func filterAliveGroups(_ list: [AppGroup], prunedSince: CFAbsoluteTime? = nil) -> [AppGroup] {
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
    func prunePIDFromVisibleAutoHideGroups(_ pid: pid_t) {
        guard !isAlwaysOnActive, isVisible, !isExitingStrip else { return }
        let inGroups = groups.contains(where: { $0.pid == pid })
        let inLaunchables = launchables.contains(where: { $0.runningPID == pid })
        guard inGroups || inLaunchables else { return }
        transientEmptyConfirmCount = 0

        let oldHasToggle = showsTailToggleButton
        let newLaunchables = launchables.filter { $0.runningPID != pid }
        if !inGroups {
            launchables = newLaunchables
            if (showingLaunchSegment || oldHasToggle != showsTailToggleButton),
               let screen = activeScreen ?? activeDisplayID.flatMap(Self.screen(for:)) {
                layoutAndShowStrip(on: screen)
            }
            return
        }

        // hover 身份按 **PID** 记：删项后下标会错位，按下标重映射必然点错 App ✗
        let hoveredPIDNow: pid_t? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].pid : nil }
        let hoveredBundleNow: String? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].bundleID?.lowercased() : nil }
        var remaining = groups
        remaining.removeAll { $0.pid == pid }
        transitionVisibleStripGroups(to: remaining, launchables: newLaunchables)
        reconcileHoverAfterGroupsChange(
            previousHoveredPID: hoveredPIDNow,
            previousHoveredBundleID: (hoveredPIDNow == pid) ? nil : hoveredBundleNow,
            on: activeScreen ?? activeDisplayID.flatMap(Self.screen(for:))
        )
    }

    func prunePIDFromCache(_ pid: pid_t) {
        cacheEpoch &+= 1
        let now = CFAbsoluteTimeGetCurrent()
        recentlyPrunedPIDs[pid] = now
        recentlyPrunedPIDs = recentlyPrunedPIDs.filter { now - $0.value <= 2.0 }
        for displayID in freshGroupsByDisplay.keys {
            freshGroupsByDisplay[displayID]?.groups.removeAll { $0.pid == pid }
        }
        for displayID in lastOrderedGroupsByDisplay.keys {
            lastOrderedGroupsByDisplay[displayID]?.removeAll { $0.pid == pid }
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
            // ★★ 2026-12-15（病例：⌘Q 退出应用触发系统 didTerminate / didActivate，450ms 后程序坞后台续鲜在
            //   ⌘Tab 面板悬停途中冲进全屏 AX 枚举 + Dock plist 扫描 + 主线程排序，直接打出 +32.6ms 掉帧）：
            //   只要 ⌘Tab 面板仍在台上，就让路并延后再刷，绝不抢占面板悬停带宽 ✓
            if PanelStageProbe.isVisible() {
                self.scheduleCacheRefreshSoon(markDirty: false)
                return
            }
            self.refreshAllDisplaysCacheInBackground()
        }
        debouncedRefreshWork = work
        // 避开切焦后 0~400ms 的目标 App 激活窗口（旧 0.15s 会在 Chrome/ELYTerminal 刚激活时立刻去扫 kAXWindowsAttribute 争抢 IPC ✓）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    private func refreshAllDisplaysCacheInBackground() {
        if PanelStageProbe.isVisible() {
            scheduleCacheRefreshSoon(markDirty: false)
            return
        }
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
                if PanelStageProbe.isVisible() {
                    self.scheduleCacheRefreshSoon(markDirty: false)
                    return
                }
                DockAppsProvider.storeCandidates(candidates)
                DockAppsProvider.storeRunningSet(running)
                let updatedAt = CFAbsoluteTimeGetCurrent()
                var needsRetry = false
                for (displayID, originalScreen, raw) in rawByDisplay {
                    let currentScreen = Self.screen(for: displayID) ?? originalScreen
                    let ordered = WindowEnumerator.orderByMRU(raw, on: currentScreen)
                    let alive = self.filterAliveGroups(ordered)
                    if DockEmptyRefreshPolicy.shouldRejectEmptyCacheWrite(
                        newIsEmpty: alive.isEmpty,
                        now: updatedAt,
                        lastSpaceTransitionAt: self.lastSpaceTransitionAt
                    ) {
                        self.freshGroupsByDisplay[displayID]?.isFresh = false
                        needsRetry = true
                        continue
                    }
                    self.freshGroupsByDisplay[displayID] = CachedGroups(
                        groups: alive,
                        updatedAt: updatedAt,
                        isFresh: true
                    )
                    self.lastOrderedGroupsByDisplay[displayID] = self.orderByNativeDockPreservingTail(alive)
                }
                if needsRetry && !self.isVisible {
                    self.scheduleCacheRefreshSoon(markDirty: false)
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
                    let isSpaceChange = (name == NSWorkspace.activeSpaceDidChangeNotification)
                    if isSpaceChange {
                        self.notifySpaceTransitionHint()
                        self.transientEmptyConfirmCount = 0
                    }
                    self.scheduleCacheRefreshSoon(markDirty: true)
                    let needsCandidates = (name == NSWorkspace.didLaunchApplicationNotification)
                    let delayAutoHide = isSpaceChange ? DockEmptyRefreshPolicy.spaceChangeFastRefreshDelay : 0.12
                    let delayAlwaysOn = isSpaceChange ? DockEmptyRefreshPolicy.spaceChangeFastRefreshDelay : 0.25
                    if self.isAlwaysOnActive {
                        self.scheduleAlwaysOnFullscreenEvaluation()
                        // 只有「新 App 起来了」才需要重扫 Dock plist / LaunchServices；
                        // 切 App / 取消隐藏 / 换 Space 只刷窗口名单（didActivate 一天上千次，重扫太贵）✓
                        if self.isShowingPersistentStrip {
                            self.refreshAlwaysOnGroupsSoon(includeCandidates: needsCandidates, delay: delayAlwaysOn)
                        } else if self.isVisible {
                            self.refreshVisibleAutoHideGroupsSoon(includeCandidates: needsCandidates, delay: delayAutoHide)
                        }
                    } else if self.isVisible && !self.isShowingPersistentStrip {
                        self.refreshVisibleAutoHideGroupsSoon(includeCandidates: needsCandidates, delay: delayAutoHide)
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
                self.lastOrderedGroupsByDisplay.removeAll()
                self.lastPrewarmStartedAt.removeAll()
                self.prewarmInFlightDisplays.removeAll()
                self.prewarmEpochByDisplay.removeAll()
                self.prewarmStartedAtByDisplay.removeAll()
                self.debouncedRefreshWork?.cancel()
                self.debouncedRefreshWork = nil
                self.autoHideRefreshWork?.cancel()
                self.autoHideRefreshWork = nil
                self.autoHideRefreshScheduledFireAt = 0
                self.autoHideRefreshPendingFollowUpDelay = nil
                self.autoHideNeedsCandidatesRefresh = false
                self.openEmptyRetryWork?.cancel()
                self.openEmptyRetryWork = nil
                self.openEmptyRetryCount = 0
                self.transientEmptyConfirmCount = 0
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

        let candidatesToken = NotificationCenter.default.addObserver(
            forName: DockAppsProvider.candidatesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let oldHasToggle = self.showsTailToggleButton
                let unlaunched = DockAppsProvider.launchables(excluding: self.effectiveRunningSet())
                if let displayID = self.activeDisplayID ?? self.alwaysOnDisplayID,
                   let screen = self.activeScreen ?? Self.screen(for: displayID) {
                    let unfiltered = self.currentUnfilteredGroups(for: displayID, on: screen)
                    self.launchables = self.applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunched).launchables
                } else {
                    self.launchables = unlaunched
                }
                guard self.isVisible,
                      self.segmentFlipAngle == 0,
                      self.segmentFlipMidWork == nil,
                      self.segmentFlipFinishWork == nil,
                      self.showingLaunchSegment || oldHasToggle != self.showsTailToggleButton,
                      let screen = self.activeScreen ?? self.activeDisplayID.flatMap(Self.screen(for:)) else {
                    return
                }
                self.layoutAndShowStrip(on: screen)
            }
        }
        observers.append(candidatesToken)

        let windowlessModeToken = NotificationCenter.default.addObserver(
            forName: .glanceWindowlessModeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyWindowlessModeChangeImmediately()
            }
        }
        observers.append(windowlessModeToken)

        let ringBlacklistToken = NotificationCenter.default.addObserver(
            forName: DockAppsProvider.ringBlacklistDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.scheduleCacheRefreshSoon(markDirty: true)
            }
        }
        observers.append(ringBlacklistToken)
    }

    static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
                .uint32Value == displayID
        }
    }
}
