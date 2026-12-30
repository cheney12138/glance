import AppKit
import CoreGraphics
import Foundation
import GlanceCore
import os
import SwiftUI

/// 中间窗口/徽标的 Z 轴景深阶段：
/// - `preEnter`：入场前瞬时蓄势（`animation = nil`，绝不倒放）；
/// - `presented`：沿 Z 轴轻柔推近浮现至终态；
/// - `exiting`：退场时轻柔退回景深。
enum StageDepthPhase: Equatable {
    case preEnter
    case presented
    case exiting
}

/// 带单调令牌与动画开关的景深跃迁描述，供 Core Animation 层精确区分「瞬时预置 / 动画播放 / 静默复位」。
struct StageDepthTransition: Equatable {
    let phase: StageDepthPhase
    let animated: Bool
    let token: UInt64
}

/// 独立景深动效观察器：仅由中间窗口/徽标叶子视图订阅，
/// 翻转时绝不触发 `StageController.objectWillChange`，顶栏、底栏与背景幕零重绘零位移。
@MainActor
final class StageEntranceAnimator: ObservableObject {
    @Published private(set) var transition = StageDepthTransition(phase: .presented, animated: false, token: 0)

    var phase: StageDepthPhase { transition.phase }
    var settled: Bool { transition.phase == .presented }

    func setPhase(_ next: StageDepthPhase, animated: Bool) {
        guard transition.phase != next else { return }
        let nextToken = transition.token &+ 1
        if animated {
            transition = StageDepthTransition(phase: next, animated: true, token: nextToken)
        } else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                transition = StageDepthTransition(phase: next, animated: false, token: nextToken)
            }
        }
    }

    func setSettled(_ value: Bool, animated: Bool) {
        setPhase(value ? .presented : .preEnter, animated: animated)
    }
}

/// 聚焦窗格高清快照存储：仅在 `StageExposeGridView` 局部订阅，
/// 退场后短时保留（默认 30 秒空闲自动释放，内存压力/休眠即刻清空），
/// 避免连续呼出聚焦窗格时每局回退到低清旧缓存并在 0.34s 景深放大中途硬切换图导致画面跳动。
@MainActor
final class StageExposeHiResStore: ObservableObject {
    struct Entry {
        let image: NSImage
        let windowSize: CGSize
        let capturedAt: CFAbsoluteTime
    }

    private static let maxEntries = 12

    @Published private(set) var entries: [CGWindowID: Entry] = [:]
    private var lruOrder: [CGWindowID] = []
    private var idleClearWork: DispatchWorkItem?

    func image(for wid: CGWindowID, matchingWindowSize size: CGSize) -> NSImage? {
        guard let entry = entries[wid] else { return nil }
        guard abs(entry.windowSize.width - size.width) <= 2.0,
              abs(entry.windowSize.height - size.height) <= 2.0 else {
            return nil
        }
        return entry.image
    }

    func needsRefresh(for wid: CGWindowID, windowSize size: CGSize, maxAge: CFAbsoluteTime = 2.5) -> Bool {
        guard let entry = entries[wid] else { return true }
        guard abs(entry.windowSize.width - size.width) <= 2.0,
              abs(entry.windowSize.height - size.height) <= 2.0 else {
            return true
        }
        return (CFAbsoluteTimeGetCurrent() - entry.capturedAt) >= maxAge
    }

    func set(_ image: NSImage, for wid: CGWindowID, windowSize: CGSize) {
        cancelIdleClear()
        entries[wid] = Entry(
            image: image,
            windowSize: windowSize,
            capturedAt: CFAbsoluteTimeGetCurrent()
        )
        if let idx = lruOrder.firstIndex(of: wid) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(wid)
        while lruOrder.count > Self.maxEntries {
            let evicted = lruOrder.removeFirst()
            entries.removeValue(forKey: evicted)
        }
    }

    func remove(_ wid: CGWindowID) {
        entries.removeValue(forKey: wid)
        if let idx = lruOrder.firstIndex(of: wid) {
            lruOrder.remove(at: idx)
        }
    }

    func scheduleIdleClear(after delay: TimeInterval = 30.0) {
        idleClearWork?.cancel()
        guard !entries.isEmpty else {
            idleClearWork = nil
            return
        }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.idleClearWork = nil
                self?.clear()
            }
        }
        idleClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func cancelIdleClear() {
        idleClearWork?.cancel()
        idleClearWork = nil
    }

    func clear() {
        idleClearWork?.cancel()
        idleClearWork = nil
        lruOrder.removeAll(keepingCapacity: false)
        guard !entries.isEmpty else { return }
        entries.removeAll(keepingCapacity: false)
    }
}

@MainActor
final class StageController: ObservableObject {
    // MARK: - 公开状态（与 Stage UI 契约严格对齐）

    /// 仅由 AppKit 协调层和按键门禁同步读取，视图层无任何订阅；去掉 `@Published` 避免
    /// `commitOpen` 抬手瞬间触发 8 个工作台 SwiftUI 视图全树重算并打断 App 徽标景深弹簧。
    private(set) var isVisible: Bool = false {
        didSet { syncInteractiveOverlayVisibleFlag() }
    }
    @Published private(set) var overlayMode: StageOverlayMode = .none {
        didSet { syncInteractiveOverlayVisibleFlag() }
    }
    private(set) var presentationProgress: CGFloat = 0 {
        didSet {
            if (oldValue > 0.001) != (presentationProgress > 0.001) {
                syncInteractiveOverlayVisibleFlag()
            }
        }
    }
    @Published private(set) var glassEpoch: Int = 0
    @Published private(set) var sessionPresentationEpoch: UInt64 = 0
    /// 全屏工作台显存回收态：置 true 时 `StageWorkbenchView` 卸载为空画布，防止窗口缩成 1×1 时
    /// `GeometryReader` 把槽位历史坐标记在左上角 (0, 0) 导致下次唤起从左上角飞入。
    @Published var isOverlayBackingReclaimed: Bool = false
    @Published private(set) var contextScreenName: String = ""
    @Published private(set) var usableFrame: CGRect = .zero
    @Published private(set) var screenAspectRatio: CGFloat = 16.0 / 10.0
    @Published private(set) var hasMultipleScreens: Bool = false
    @Published private(set) var builtInTemplates: [StageLayoutTemplate] = []
    @Published private(set) var customTemplates: [StageLayoutTemplate] = []
    @Published private(set) var activeTemplateID: UUID? = nil
    @Published private(set) var tree: StageSplitTree = StageBuiltInPresets.defaultPreset(forAspectRatio: 1.6).tree
    @Published private(set) var gapPreset: StageGapPreset = StagePolicy.gapPreset()
    @Published private(set) var slots: [StageSlotRect] = []
    @Published private(set) var dividers: [StageDividerHandle] = []
    @Published private(set) var assignments: [UUID: CGWindowID] = [:]
    @Published private(set) var poolWindows: [StageWindowItem] = []
    @Published private(set) var selectedSlotID: UUID? = nil
    @Published private(set) var multiSelectedSlotIDs: Set<UUID> = []
    @Published private(set) var activeDraggingDividerID: UUID? = nil
    @Published private(set) var draggingDividerReadout: String? = nil
    @Published private(set) var draggingDividerHitLimit: Bool = false
    @Published var focusClearEnabled: Bool = StagePolicy.focusClearDefault() {
        didSet {
            guard focusClearEnabled != oldValue else { return }
            UserDefaults.standard.set(focusClearEnabled, forKey: StagePolicy.focusClearDefaultKey)
        }
    }
    @Published var isShowingSavePrompt: Bool = false
    @Published var draftTemplateName: String = ""
    @Published var renamingTemplateID: UUID? = nil
    @Published private(set) var filterAppPID: pid_t? = nil
    @Published private(set) var bannerMessage: StageBannerMessage? = nil
    @Published private(set) var undoBanner: StageUndoBannerState? = nil
    @Published private(set) var isApplying: Bool = false
    @Published private(set) var isCommittingFlyIn: Bool = false
    @Published private(set) var showOuterEdgeTip: Bool = !StagePolicy.hasSeenOuterEdgeTip()
    @Published private(set) var showPoolDoubleClickTip: Bool = !StagePolicy.hasSeenPoolDoubleClickTip()
    @Published private(set) var undoClearShortcutDisplay: String = TriggerConfig.loadStageUndoClear().display
    // MARK: - 聚焦窗格（四指下滑）公开状态

    @Published private(set) var exposeAppPID: pid_t? = nil
    @Published private(set) var exposeAppName: String = ""
    @Published private(set) var exposeAppBundleID: String? = nil
    @Published private(set) var exposeWindows: [StageWindowItem] = []
    @Published private(set) var exposeOtherScreenWindows: [StageWindowItem] = []
    @Published private(set) var exposeIncludeAllScreens: Bool = false
    @Published private(set) var exposeSelectedWID: CGWindowID? = nil

    var displayedExposeWindows: [StageWindowItem] {
        exposeIncludeAllScreens ? (exposeWindows + exposeOtherScreenWindows) : exposeWindows
    }

    var exposeMinimizedCount: Int {
        displayedExposeWindows.filter(\.isMinimized).count
    }

    var canAutoTileExposeWindows: Bool {
        exposeWindows.count >= 2 && !isApplying && !usableFrame.isEmpty
    }

    var exposeAutoTileLabel: String {
        exposeWindows.count == 2 ? "一键并排" : (exposeWindows.count == 3 ? "一键三列" : "一键四宫格")
    }

    var canFillAllCurrentScreenWindows: Bool {
        !isApplying && !usableFrame.isEmpty && poolWindows.contains(where: { !$0.isMinimized })
    }

    var canFillExposeWindows: Bool {
        !isApplying && !usableFrame.isEmpty && displayedExposeWindows.contains(where: { !$0.isMinimized })
    }

    var exposeFillLabel: String {
        displayedExposeWindows.filter { !$0.isMinimized }.count <= 1 ? "撑满屏幕" : "全部撑满"
    }

    func exposeGridColumnCount(for count: Int) -> Int {
        switch count {
        case ...1: return 1
        case 2: return 2
        case 3: return 3
        case 4: return 2
        default: return 3
        }
    }

    /// 独立入场形变观察器（视图层按需局部订阅，绝不在淡入中途拖累 `StageController` 整树重绘）。
    let entranceAnimator = StageEntranceAnimator()
    /// 聚焦窗格临时 Retina 高清快照存储（仅网格子视图订阅，退场立即清空零常驻内存）。
    let exposeHiResStore = StageExposeHiResStore()
    /// 只读转发属性（非 `@Published`），兼容外部同步读取。
    var entranceSettled: Bool { entranceAnimator.settled }
    private(set) var isInteractiveSwiping: Bool = false

    var isEditingTemplateText: Bool {
        isShowingSavePrompt || renamingTemplateID != nil
    }

    /// 非 `@Published` 槽位实时坐标表（以 `screen.frame` 为原点的顶左 SwiftUI 坐标），绝不触发视图重绘。
    var renderedSlotFrames: [UUID: CGRect] = [:]

    // MARK: - 外部注入钩子

    var reservedVisibleFrameProvider: ((_ screen: NSScreen) -> CGRect?)?
    var onWillOpen: (() -> Void)?
    var onDidDismiss: (() -> Void)?
    var onWillCommitWindows: ((_ wids: Set<CGWindowID>) -> Void)?
    var onDidCommitWindows: ((_ wids: Set<CGWindowID>) -> Void)?
    var onShowNativeMissionControlEscape: (() -> Void)?
    var onKeyboardCaptureChanged: ((Bool) -> Void)?

    var isInteractiveOverlayVisible: Bool { isVisible || isInteractiveSwiping || presentationProgress > 0.001 }
    var isApplyingLayout: Bool { isApplying }

    /// 供后台触控线程零竞争读取的可见态镜像（由 `OSAllocatedUnfairLock` 保护）。
    nonisolated var isInteractiveOverlayVisibleNonisolated: Bool {
        interactiveVisibleLock.withLock { $0.visible || $0.mode != .none }
    }

    /// 供后台触控线程零竞争读取的当前浮层模式镜像（收起淡出期立即归 `.none`，方便立刻再次手势唤起）。
    nonisolated var overlayModeNonisolated: StageOverlayMode {
        interactiveVisibleLock.withLock { $0.mode }
    }

    private func syncInteractiveOverlayVisibleFlag() {
        let overlayActuallyVisible = (overlayWindow?.isVisible == true && overlayWindow?.isPrewarming != true)
        let visible = isVisible || isInteractiveSwiping || presentationProgress > 0.001 || overlayActuallyVisible
        let activeMode: StageOverlayMode = (!isDismissing && (isVisible || isInteractiveSwiping || presentationProgress > 0.001))
            ? overlayMode
            : .none
        interactiveVisibleLock.withLock { $0 = (visible: visible, mode: activeMode) }

        let shouldCapture = isVisible && !isDismissing
        if shouldCapture != lastKeyboardCaptureActive {
            lastKeyboardCaptureActive = shouldCapture
            onKeyboardCaptureChanged?(shouldCapture)
        }
    }

    // MARK: - 派生辅助

    var canApplyToDesktop: Bool {
        !isApplying && !assignments.isEmpty && !usableFrame.isEmpty
    }

    var canMergeSelected: Bool {
        multiSelectedSlotIDs.count >= 2 && tree.canMerge(leafIDs: multiSelectedSlotIDs)
    }

    var minimizedPoolCount: Int {
        poolWindows.filter(\.isMinimized).count
    }

    /// 底部窗口池经 App 筛选后的可见切片（不影响画布分配、收起清场与全部还原计数）。
    var filteredPoolWindows: [StageWindowItem] {
        guard let pid = filterAppPID else { return poolWindows }
        let matched = poolWindows.filter { $0.pid == pid }
        return matched.isEmpty ? poolWindows : matched
    }

    func toggleFilterApp(_ pid: pid_t) {
        if filterAppPID == pid {
            filterAppPID = nil
        } else {
            filterAppPID = pid
        }
    }

    func clearFilterApp() {
        filterAppPID = nil
    }

    func windowItem(for wid: CGWindowID) -> StageWindowItem? {
        poolWindows.first { $0.wid == wid }
    }

    func windowItem(for slotID: UUID) -> StageWindowItem? {
        guard let wid = assignments[slotID] else { return nil }
        return windowItem(for: wid)
    }

    func assignedSlotIndex(for wid: CGWindowID) -> Int? {
        guard let slotID = assignments.first(where: { $0.value == wid })?.key else { return nil }
        return slots.first(where: { $0.id == slotID })?.index
    }

    func canSplit(_ slotID: UUID, axis: StageSplitAxis) -> Bool {
        guard !usableFrame.isEmpty else { return false }
        return tree.canSplit(leafID: slotID, axis: axis, in: usableFrame, gap: gapPreset.points)
    }

    func canWrapRoot(edge: StageOuterEdge) -> Bool {
        guard !usableFrame.isEmpty else { return false }
        return tree.canWrapRoot(edge: edge, in: usableFrame, gap: gapPreset.points)
    }

    func canDelete(_ slotID: UUID) -> Bool {
        tree.canDelete(leafID: slotID)
    }

    // MARK: - 内部状态

    private let store: StageLayoutStore
    private var contextScreen: NSScreen?
    private var contextProfileKey: StageDisplayProfileKey?
    private var overlayWindow: StageOverlayWindow?
    private var flyInOverlayWindow: StageFlyInOverlayWindow?
    private var undoToastWindow: StageUndoToastWindow?
    private var _noticeWindow: StageNoticeWindow?
    private var noticeWindow: StageNoticeWindow {
        if let _noticeWindow {
            return _noticeWindow
        }
        let window = StageNoticeWindow()
        _noticeWindow = window
        return window
    }

    private struct StageUndoBatch {
        let id: UUID
        let displayKeys: Set<String>
        let payload: StageUndoPayload
    }

    private var undoBatchByDisplayKey: [String: StageUndoBatch] = [:]
    private var activeUndoBatchID: UUID? = nil
    private var activeUndoDisplayKey: String? = nil
    private var undoDismissTask: Task<Void, Never>?
    private var bannerDismissTask: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?
    private var sessionGeneration: UInt64 = 0
    private var screenConfigGeneration: UInt64 = 0
    private var sessionEnrichmentTask: Task<Void, Never>?
    private var exposeFollowupTask: Task<Void, Never>?
    private var exposeHiResTasks: [Task<Void, Never>] = []
    private var exposeHiResInFlightWIDs: Set<CGWindowID> = []
    private var pendingEnrichedWindows: [StageWindowItem]?
    private var pendingExposeEnrichment: (
        targetPID: pid_t?,
        currentScreenItems: [StageWindowItem],
        otherScreenItems: [StageWindowItem],
        allCurrentScreenItems: [StageWindowItem],
        screen: NSScreen
    )?
    private var hasEntranceAnimationSettledForSnapshots = false
    private var scheduledEntranceMorphGeneration: UInt64 = 0
    private var isFadeInCompletedForSession = false
    private var isEntranceMorphCompletedForSession = false
    private var entranceSettleWorkItem: DispatchWorkItem?
    private var sessionUsedExposeFallback = false
    /// 按屏幕缓存最近一次正常态可见窗口（45s 有效），供 App Exposé 退出动画缩窗期首帧兜底合并，消除 1→9 / 3→9 延迟跳变。
    private var cachedVisibleByDisplayKey: [String: (capturedAt: CFAbsoluteTime, items: [StageWindowItem])] = [:]
    /// 按屏幕缓存最近一次已知的已最小化窗口（30s 乐观热缓存，随清场/还原实时更新），
    /// 让首帧 `< 3ms` 快速开窗时底栏即可一步到位呈现可见 + 最小化窗，消除尾部卡片晚到延迟。
    private var cachedMinimizedByDisplayKey: [String: (capturedAt: CFAbsoluteTime, items: [StageWindowItem])] = [:]
    /// 工作台开启瞬间已在屏的高层常驻窗口（如企业屏幕水印、灵动岛、菜单栏等），
    /// 供全局按键礼让门禁做增量对比：开启后新弹到工作台上方的任何第三方工具（如截图/Spotlight/Raycast）立即让出全部键盘。
    private var baselineOverlayWIDs: Set<CGWindowID> = []

    private var lastSnapHapticAt: CFAbsoluteTime = 0
    private var lastLimitHapticAt: CFAbsoluteTime = 0
    private var lastPoolClickWID: CGWindowID?
    private var lastPoolClickAt: CFAbsoluteTime = 0
    private var wasAtDividerLimit = false
    private var blockedSwipeMode: StageOverlayMode? = nil
    private var isDismissing = false
    private var lastKeyboardCaptureActive = false
    nonisolated private let interactiveVisibleLock = OSAllocatedUnfairLock<(visible: Bool, mode: StageOverlayMode)>(
        initialState: (visible: false, mode: .none)
    )

    init(store: StageLayoutStore? = nil) {
        self.store = store ?? .shared
        self.hasMultipleScreens = NSScreen.screens.count > 1

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleScreenParametersChanged()
            }
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        undoDismissTask?.cancel()
        bannerDismissTask?.cancel()
        sessionEnrichmentTask?.cancel()
        exposeFollowupTask?.cancel()
        for task in exposeHiResTasks {
            task.cancel()
        }
    }

    func tearDown() {
        sessionGeneration &+= 1
        cancelSessionEnrichment()
        undoDismissTask?.cancel()
        undoDismissTask = nil
        bannerDismissTask?.cancel()
        bannerDismissTask = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        flyInOverlayWindow?.cancel()
        flyInOverlayWindow?.contentView = nil
        flyInOverlayWindow?.orderOut(nil)
        flyInOverlayWindow = nil
        undoToastWindow?.contentView = nil
        undoToastWindow?.orderOut(nil)
        undoToastWindow = nil
        overlayWindow?.contentView = nil
        overlayWindow?.orderOut(nil)
        overlayWindow = nil
        _noticeWindow?.contentView = nil
        _noticeWindow?.orderOut(nil)
        _noticeWindow = nil
    }

    func trimForIdleOrSleep(critical: Bool) {
        guard !isVisible,
              !isInteractiveSwiping,
              !isDismissing,
              presentationProgress <= 0.001,
              !isApplying,
              !isCommittingFlyIn else {
            return
        }
        let tinyRect = NSRect(x: -10000, y: -10000, width: 1, height: 1)
        overlayWindow?.reclaimBackingStoreIfHidden()
        if let win = flyInOverlayWindow, !win.isVisible {
            if critical {
                win.cancel()
                win.contentView = nil
                flyInOverlayWindow = nil
            } else if win.frame.size != tinyRect.size {
                win.setFrame(tinyRect, display: false)
            }
        }
        if let win = undoToastWindow, !win.isVisible {
            if critical {
                win.contentView = nil
                undoToastWindow = nil
            } else if win.frame.size != tinyRect.size {
                win.setFrame(tinyRect, display: false)
            }
        }
        if let win = _noticeWindow, !win.isVisible {
            if critical {
                win.contentView = nil
                _noticeWindow = nil
            } else if win.frame.size != tinyRect.size {
                win.setFrame(tinyRect, display: false)
            }
        }
        clearExposeState(clearHiResCache: true)
        if critical {
            cachedVisibleByDisplayKey.removeAll(keepingCapacity: false)
            cachedMinimizedByDisplayKey.removeAll(keepingCapacity: false)
        }
    }

    // MARK: - 启动预热（消除首次唤起建窗、卡片树构建与液态玻璃着色器冷启动掉帧）

    func prewarmOverlayIfNeeded() {
        guard overlayWindow == nil,
              !isVisible,
              !isInteractiveOverlayVisible,
              contextScreen == nil else {
            return
        }
        guard let screen = currentCursorScreen() ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let targetScreenName = screen.localizedName

        Task.detached(priority: .utility) { [weak self] in
            let raw = WindowEnumerator.rawGroups(on: screen, includeMinimized: false)
            await MainActor.run { [weak self] in
                guard let self,
                      self.overlayWindow == nil,
                      !self.isVisible,
                      !self.isInteractiveOverlayVisible,
                      self.contextScreen == nil else {
                    return
                }
                let orderedGroups = WindowEnumerator.orderByMRU(raw, on: screen)
                let frame = self.resolvedUsableFrame(for: screen)
                if self.usableFrame != frame {
                    self.usableFrame = frame
                }
                let aspect = screen.frame.width / max(screen.frame.height, 1)
                if abs(self.screenAspectRatio - aspect) > 0.0001 {
                    self.screenAspectRatio = aspect
                }
                let multiScreens = NSScreen.screens.count > 1
                if self.hasMultipleScreens != multiScreens {
                    self.hasMultipleScreens = multiScreens
                }

                let key = StageLayoutStore.profileKey(for: screen)
                let nextBuiltIn = StageBuiltInPresets.presets(forAspectRatio: Double(aspect))
                if self.builtInTemplates != nextBuiltIn {
                    self.builtInTemplates = nextBuiltIn
                }
                let nextCustom = self.store.customTemplates(for: key)
                if self.customTemplates != nextCustom {
                    self.customTemplates = nextCustom
                }
                let all = self.builtInTemplates + self.customTemplates
                let chosen: StageLayoutTemplate
                if let lastID = self.store.lastSelectedID(for: key),
                   let matched = all.first(where: { $0.id == lastID }) {
                    chosen = matched
                } else {
                    chosen = StageBuiltInPresets.defaultPreset(forAspectRatio: Double(aspect))
                }
                if self.activeTemplateID != chosen.id {
                    self.activeTemplateID = chosen.id
                }
                let nextGap = chosen.gapOverride ?? StagePolicy.gapPreset()
                if self.gapPreset != nextGap {
                    self.gapPreset = nextGap
                }
                if self.tree != chosen.tree {
                    self.tree = chosen.tree
                }

                let items = self.buildStageWindowItems(from: orderedGroups, screenName: targetScreenName)
                self.updateCachedVisible(
                    from: items,
                    forDisplayKey: key.id,
                    shrunkLikely: false
                )
                if self.poolWindows != items {
                    self.poolWindows = items
                }
                self.recomputeGeometry()
                self.autoAssignVisibleWindows()
                self.clampSelection()
                // 预热帧直接停泊在 `.preEnter`（减动效模式除外），避免 WindowServer 显存里残留
                // `scale = 1.0` 的终态徽标，导致冷启动首次上滑闪现 `1.0 → 0.86 → 1.0` 的回弹假象。
                self.entranceAnimator.setSettled(MotionPolicy.reduced, animated: false)

                let window = self.ensureOverlayWindow()
                let count = items.count
                window.prewarm(on: screen) {
                    glog("[Stage] 工作台首帧真实预热完成 (\(targetScreenName) · 预置窗数=\(count))")
                }
            }
        }
    }

    // MARK: - 会话生命周期（ADR-0001 语境屏锁定）

    func toggle() {
        if isVisible {
            if let cursorScreen = currentCursorScreen(),
               let contextScreen,
               cursorScreen !== contextScreen {
                open(initialProgress: 1.0)
            } else {
                dismiss()
            }
        } else {
            open(initialProgress: 1.0)
        }
    }

    func open(initialProgress: CGFloat = 1.0) {
        flyInOverlayWindow?.cancel()
        isCommittingFlyIn = false
        blockedSwipeMode = nil
        renderedSlotFrames.removeAll(keepingCapacity: true)

        guard let screen = currentCursorScreen() else { return }
        guard prepareSession(on: screen) else { return }

        let clamped = max(0, min(1, initialProgress))
        let shouldAnimateOpen = clamped >= 0.999 && !MotionPolicy.reduced
        isDismissing = false
        isInteractiveSwiping = false
        isVisible = clamped >= 0.999
        presentationProgress = clamped

        let window = ensureOverlayWindow()
        let openGen = sessionGeneration
        let wasReclaimed = window.present(on: screen, initialAlpha: shouldAnimateOpen ? 0.02 : clamped, makeKey: isVisible)
        syncInteractiveOverlayVisibleFlag()

        if shouldAnimateOpen {
            scheduleEntranceMorph(generation: openGen, on: window, waitFrames: wasReclaimed ? 2 : 1)
            window.animateFadeIn(duration: 0.22) { [weak self] in
                self?.markFadeInCompleted(generation: openGen)
            }
        } else {
            if !entranceAnimator.settled {
                entranceAnimator.setSettled(true, animated: false)
            }
            isEntranceMorphCompletedForSession = true
            markFadeInCompleted(generation: openGen)
        }
        if isVisible {
            window.makeKeyWindowIfNeeded()
        }
    }

    func openAppExpose(initialProgress: CGFloat = 1.0) {
        flyInOverlayWindow?.cancel()
        isCommittingFlyIn = false
        blockedSwipeMode = nil
        renderedSlotFrames.removeAll(keepingCapacity: true)

        guard let screen = currentCursorScreen() else { return }
        guard prepareAppExposeSession(on: screen) else { return }

        let clamped = max(0, min(1, initialProgress))
        let shouldAnimateOpen = clamped >= 0.999 && !MotionPolicy.reduced
        isDismissing = false
        isInteractiveSwiping = false
        isVisible = clamped >= 0.999
        presentationProgress = clamped

        let window = ensureOverlayWindow()
        let openGen = sessionGeneration
        let wasReclaimed = window.present(on: screen, initialAlpha: shouldAnimateOpen ? 0.02 : clamped, makeKey: isVisible)
        syncInteractiveOverlayVisibleFlag()

        if shouldAnimateOpen {
            // 保护 0.34s 景深放大弹簧：不在开场第 0 帧抢跑抓图，待 `tryFlushPostEntranceWorkIfReady`
            // 在入场落定后静默补拍缺失/过期高清图；30 秒内重开直接 0ms 复用热高清缓存。
            scheduleEntranceMorph(generation: openGen, on: window, waitFrames: wasReclaimed ? 2 : 1)
            window.animateFadeIn(duration: 0.22) { [weak self] in
                self?.markFadeInCompleted(generation: openGen)
            }
        } else {
            if !entranceAnimator.settled {
                entranceAnimator.setSettled(true, animated: false)
            }
            isEntranceMorphCompletedForSession = true
            markFadeInCompleted(generation: openGen)
        }
        if isVisible {
            window.makeKeyWindowIfNeeded()
        }
    }

    func dismiss(fastForCommit: Bool = false) {
        performDismissTeardown(fastForCommit: fastForCommit, reason: "dismiss")
    }

    private func performDismissTeardown(fastForCommit: Bool, reason: String) {
        let wasActive = isInteractiveOverlayVisible
            || contextScreen != nil
            || (overlayWindow?.isVisible == true && overlayWindow?.isPrewarming != true)
        let prevMode = overlayMode
        let prevScreen = contextScreen?.localizedName ?? "none"
        let prevProgress = presentationProgress

        sessionGeneration &+= 1
        let dismissGen = sessionGeneration
        cancelSessionEnrichment()
        blockedSwipeMode = nil
        resetTransientInteractionState()
        clearBanner()
        if !fastForCommit {
            isCommittingFlyIn = false
        }

        guard wasActive else {
            isDismissing = false
            isInteractiveSwiping = false
            isVisible = false
            isCommittingFlyIn = false
            presentationProgress = 0
            contextScreen = nil
            contextProfileKey = nil
            overlayMode = .none
            clearExposeState()
            syncInteractiveOverlayVisibleFlag()
            return
        }

        isDismissing = true
        isInteractiveSwiping = false
        isVisible = false
        let shouldAnimateExit = !fastForCommit && !MotionPolicy.reduced && (overlayWindow?.willAnimateDismiss == true)
        if shouldAnimateExit {
            entranceAnimator.setPhase(.exiting, animated: true)
        }
        syncInteractiveOverlayVisibleFlag()
        let animateDuration = fastForCommit
            ? (MotionPolicy.reduced ? 0.06 : 0.10)
            : (MotionPolicy.reduced ? 0.07 : 0.16)

        glog("[Stage] \(reason) (mode=\(prevMode) · screen=\(prevScreen) · progress=\(String(format: "%.2f", prevProgress)) · fast=\(fastForCommit) · anim=\(shouldAnimateExit))")

        let finish: () -> Void = { [weak self] in
            guard let self, self.isDismissing, self.sessionGeneration == dismissGen else { return }
            self.isDismissing = false
            self.isVisible = false
            self.isCommittingFlyIn = false
            self.presentationProgress = 0
            self.contextScreen = nil
            self.contextProfileKey = nil
            self.overlayMode = .none
            self.clearExposeState()
            // 退场收尾统一回到 `.preEnter` 蓄势态（减动效模式回 `.presented`），
            // 与 `prewarm` 及下次 `prepareEntranceMorphStartState()` 保持一致，避免隐藏态残留 `1.0`。
            self.entranceAnimator.setPhase(MotionPolicy.reduced ? .presented : .preEnter, animated: false)
            self.syncInteractiveOverlayVisibleFlag()
            self.onDidDismiss?()
        }

        if let overlayWindow {
            overlayWindow.dismissAnimated(duration: animateDuration, completion: finish)
        } else {
            finish()
        }
    }

    private func handleCancelOpen(mode: StageOverlayMode, label: String) {
        if isVisible && overlayMode != mode {
            if blockedSwipeMode == mode {
                blockedSwipeMode = nil
            }
            glog("[Stage] 忽略跨模式 \(label) (当前模式=\(overlayMode))")
            return
        }
        let wasBlocked = (blockedSwipeMode == mode)
        let wasActive = isInteractiveOverlayVisible
            || contextScreen != nil
            || (overlayWindow?.isVisible == true && overlayWindow?.isPrewarming != true)
        if wasBlocked && !wasActive {
            glog("[Stage] \(label) (cleared-blocked)")
        }
        performDismissTeardown(fastForCommit: false, reason: label)
    }

    func handleSwipeEvent(_ event: StageSwipeEvent) {
        switch event {
        case .none:
            return

        case let .interactiveProgress(rawProgress):
            if blockedSwipeMode == .workbench { return }
            if blockedSwipeMode != nil { blockedSwipeMode = nil }
            if isVisible && overlayMode != .workbench { return }
            let progress = max(0, min(1, CGFloat(rawProgress)))
            if (contextScreen == nil || isDismissing || overlayMode != .workbench) && !isVisible {
                let wasDismissing = isDismissing
                guard let screen = currentCursorScreen() else {
                    blockedSwipeMode = .workbench
                    if wasDismissing && overlayWindow?.isVisible != true {
                        performDismissTeardown(fastForCommit: false, reason: "dismiss(no-screen)")
                    }
                    return
                }
                guard prepareSession(on: screen) else {
                    blockedSwipeMode = .workbench
                    if wasDismissing && overlayWindow?.isVisible != true {
                        performDismissTeardown(fastForCommit: false, reason: "dismiss(swipe-blocked)")
                    }
                    return
                }
                if isCommittingFlyIn || flyInOverlayWindow?.isVisible == true {
                    flyInOverlayWindow?.cancel()
                }
                isCommittingFlyIn = false
                isDismissing = false
                isInteractiveSwiping = true
                renderedSlotFrames.removeAll(keepingCapacity: true)
                presentationProgress = progress
                let window = ensureOverlayWindow()
                let swipeGen = sessionGeneration
                // 跟手未提交阶段保持 `makeKey: false`，避免轻划取消时抢走用户正在输入窗口的焦点；
                // 待松手 `.commitOpen` 时再调用 `makeKeyWindowIfNeeded()` 升级为 key window。
                // 首帧透明度兜底 ≥ 0.02，避免 WindowServer 将 `0.0` 窗口判为不可见并跳过首帧布局。
                let wasReclaimed = window.present(on: screen, initialAlpha: max(0.02, progress), initialProgress: progress, makeKey: false)
                syncInteractiveOverlayVisibleFlag()
                scheduleEntranceMorph(generation: swipeGen, on: window, waitFrames: wasReclaimed ? 2 : 1)
            } else {
                if isCommittingFlyIn || flyInOverlayWindow?.isVisible == true {
                    flyInOverlayWindow?.cancel()
                }
                isCommittingFlyIn = false
                isDismissing = false
                isInteractiveSwiping = true
                presentationProgress = progress
                overlayWindow?.setInteractiveProgress(max(0.02, progress))
            }

        case .commitOpen:
            let blocked = (blockedSwipeMode == .workbench)
            blockedSwipeMode = nil
            if blocked { return }
            if overlayMode != .workbench && overlayMode != .none {
                glog("[Stage] 忽略跨模式 commitOpen (当前模式=\(overlayMode))")
                return
            }
            flyInOverlayWindow?.cancel()
            isCommittingFlyIn = false
            guard overlayMode == .workbench, let targetScreen = contextScreen else {
                open(initialProgress: 1.0)
                return
            }
            isDismissing = false
            isInteractiveSwiping = false
            isVisible = true
            presentationProgress = 1.0
            let commitGen = sessionGeneration
            glog("[Stage] commitOpen (\(targetScreen.localizedName) · 窗数=\(poolWindows.count))")
            if let overlayWindow {
                var wasReclaimed = false
                if !overlayWindow.isVisible {
                    wasReclaimed = overlayWindow.present(on: targetScreen, initialAlpha: max(0.02, overlayWindow.alphaValue), makeKey: true)
                } else {
                    overlayWindow.makeKeyWindowIfNeeded()
                }
                if !entranceAnimator.settled && scheduledEntranceMorphGeneration != commitGen {
                    scheduleEntranceMorph(generation: commitGen, on: overlayWindow, waitFrames: wasReclaimed ? 2 : 1)
                }
                overlayWindow.animateFadeIn(duration: 0.20) { [weak self] in
                    self?.markFadeInCompleted(generation: commitGen)
                }
            } else {
                if !entranceAnimator.settled {
                    entranceAnimator.setSettled(true, animated: true)
                }
                isEntranceMorphCompletedForSession = true
                markFadeInCompleted(generation: commitGen)
            }
            syncInteractiveOverlayVisibleFlag()

        case .cancelOpen:
            handleCancelOpen(mode: .workbench, label: "cancelOpen")

        case let .interactiveExposeProgress(rawProgress):
            if blockedSwipeMode == .appExpose { return }
            if blockedSwipeMode != nil { blockedSwipeMode = nil }
            if isVisible && overlayMode != .appExpose { return }
            let progress = max(0, min(1, CGFloat(rawProgress)))
            if (contextScreen == nil || isDismissing || overlayMode != .appExpose) && !isVisible {
                let wasDismissing = isDismissing
                guard let screen = currentCursorScreen() else {
                    blockedSwipeMode = .appExpose
                    if wasDismissing && overlayWindow?.isVisible != true {
                        performDismissTeardown(fastForCommit: false, reason: "dismiss(no-screen)")
                    }
                    return
                }
                guard prepareAppExposeSession(on: screen) else {
                    blockedSwipeMode = .appExpose
                    if wasDismissing && overlayWindow?.isVisible != true {
                        performDismissTeardown(fastForCommit: false, reason: "dismiss(expose-blocked)")
                    }
                    return
                }
                if isCommittingFlyIn || flyInOverlayWindow?.isVisible == true {
                    flyInOverlayWindow?.cancel()
                }
                isCommittingFlyIn = false
                isDismissing = false
                isInteractiveSwiping = true
                renderedSlotFrames.removeAll(keepingCapacity: true)
                presentationProgress = progress
                let window = ensureOverlayWindow()
                let swipeGen = sessionGeneration
                let wasReclaimed = window.present(on: screen, initialAlpha: max(0.02, progress), initialProgress: progress, makeKey: false)
                syncInteractiveOverlayVisibleFlag()
                scheduleEntranceMorph(generation: swipeGen, on: window, waitFrames: wasReclaimed ? 2 : 1)
            } else {
                if isCommittingFlyIn || flyInOverlayWindow?.isVisible == true {
                    flyInOverlayWindow?.cancel()
                }
                isCommittingFlyIn = false
                isDismissing = false
                isInteractiveSwiping = true
                presentationProgress = progress
                overlayWindow?.setInteractiveProgress(max(0.02, progress))
            }

        case .commitOpenExpose:
            let blocked = (blockedSwipeMode == .appExpose)
            blockedSwipeMode = nil
            if blocked { return }
            if overlayMode != .appExpose && overlayMode != .none {
                glog("[Stage] 忽略跨模式 commitOpenExpose (当前模式=\(overlayMode))")
                return
            }
            flyInOverlayWindow?.cancel()
            isCommittingFlyIn = false
            guard overlayMode == .appExpose, let targetScreen = contextScreen else {
                openAppExpose(initialProgress: 1.0)
                return
            }
            isDismissing = false
            isInteractiveSwiping = false
            isVisible = true
            presentationProgress = 1.0
            let commitGen = sessionGeneration
            glog("[Stage] commitOpenExpose (\(targetScreen.localizedName) · app=\(exposeAppName) · 窗数=\(displayedExposeWindows.count))")
            if let overlayWindow {
                var wasReclaimed = false
                if !overlayWindow.isVisible {
                    wasReclaimed = overlayWindow.present(on: targetScreen, initialAlpha: max(0.02, overlayWindow.alphaValue), makeKey: true)
                } else {
                    overlayWindow.makeKeyWindowIfNeeded()
                }
                if !entranceAnimator.settled && scheduledEntranceMorphGeneration != commitGen {
                    scheduleEntranceMorph(generation: commitGen, on: overlayWindow, waitFrames: wasReclaimed ? 2 : 1)
                }
                overlayWindow.animateFadeIn(duration: 0.20) { [weak self] in
                    self?.markFadeInCompleted(generation: commitGen)
                }
            } else {
                if !entranceAnimator.settled {
                    entranceAnimator.setSettled(true, animated: false)
                }
                isEntranceMorphCompletedForSession = true
                markFadeInCompleted(generation: commitGen)
            }
            syncInteractiveOverlayVisibleFlag()

        case .cancelOpenExpose:
            handleCancelOpen(mode: .appExpose, label: "cancelOpenExpose")

        case .commitDismiss:
            blockedSwipeMode = nil
            if isInteractiveOverlayVisible
                || contextScreen != nil
                || (overlayWindow?.isVisible == true && overlayWindow?.isPrewarming != true) {
                performDismissTeardown(fastForCommit: false, reason: "commitDismiss")
            }
        }
    }

    func triggerNativeMissionControlEscape() {
        dismiss()
        onShowNativeMissionControlEscape?()
    }

    // MARK: - ⌃⌥ 1…9 快捷套用

    func quickApplyTemplate(atOneBasedIndex index: Int) {
        guard StagePolicy.isQuickApplyEnabled() else { return }
        guard index >= 1, !isApplying else { return }
        guard let screen = currentCursorScreen() else { return }

        let windows = enumerateWindows(on: screen)
        if isScreenFullscreen(screen, visibleWindows: windows) {
            let text = "当前屏幕处于全屏桌面，按 ⌥F3 进入原生调度中心"
            glog("[Stage] 拦截快捷套用：全屏桌面 (\(screen.localizedName))")
            noticeWindow.show(text: text, on: screen)
            return
        }

        let key = StageLayoutStore.profileKey(for: screen)
        let aspect = screen.frame.width / max(screen.frame.height, 1)
        let all = store.allTemplates(for: key, aspectRatio: Double(aspect))
        let zeroBased = index - 1
        guard all.indices.contains(zeroBased) else { return }

        let template = all[zeroBased]
        let frame = resolvedUsableFrame(for: screen)
        let gap = template.gapOverride ?? StagePolicy.gapPreset()
        let computedSlots = template.tree.flatten(in: frame, gap: gap.points)
        let visiblePool = windows.filter { !$0.isMinimized }

        var slotAssignments: [UUID: StageWindowItem] = [:]
        for (slotIdx, slot) in computedSlots.enumerated() where slotIdx < visiblePool.count {
            slotAssignments[slot.id] = visiblePool[slotIdx]
        }
        guard !slotAssignments.isEmpty else {
            noticeWindow.show(text: "当前屏幕暂无可排布窗口", on: screen)
            return
        }

        if isVisible || presentationProgress > 0.001 {
            dismiss()
        }

        store.setLastSelected(template.id, for: key)
        isApplying = true
        let willCommit = onWillCommitWindows
        let didCommit = onDidCommitWindows

        Task { @MainActor [weak self] in
            _ = await StageLayoutExecutor.applyLayout(
                tree: template.tree,
                gap: gap.points,
                slotAssignments: slotAssignments,
                usableFrame: frame,
                focusClearItems: [],
                onWillCommit: willCommit,
                onDidCommit: didCommit
            )
            self?.isApplying = false
        }
    }

    // MARK: - 模板与间距操作

    func selectTemplate(_ template: StageLayoutTemplate) {
        applyTemplate(template)
    }

    func applyTemplate(_ template: StageLayoutTemplate) {
        activeTemplateID = template.id
        if let override = template.gapOverride {
            gapPreset = override
        }
        tree = template.tree
        if let key = contextProfileKey {
            store.setLastSelected(template.id, for: key)
        }
        recomputeGeometry()
        autoAssignVisibleWindows()
        clampSelection()
    }

    func setGapPreset(_ preset: StageGapPreset) {
        selectGapPreset(preset)
    }

    func selectGapPreset(_ preset: StageGapPreset) {
        gapPreset = preset
        UserDefaults.standard.set(preset.rawValue, forKey: StagePolicy.gapPresetKey)
        recomputeGeometry()
    }

    func beginSaveTemplatePrompt() {
        beginSavePrompt()
    }

    func beginSavePrompt() {
        draftTemplateName = ""
        isShowingSavePrompt = true
    }

    func cancelSaveTemplatePrompt() {
        cancelSavePrompt()
    }

    func cancelSavePrompt() {
        isShowingSavePrompt = false
        draftTemplateName = ""
    }

    func commitSaveTemplate() {
        confirmSaveCustomTemplate()
    }

    func confirmSaveCustomTemplate() {
        guard let key = contextProfileKey else {
            cancelSavePrompt()
            return
        }
        let saved = store.saveCustomTemplate(
            name: draftTemplateName,
            tree: tree,
            gapOverride: nil,
            for: key
        )
        customTemplates = store.customTemplates(for: key)
        activeTemplateID = saved.id
        isShowingSavePrompt = false
        draftTemplateName = ""
        performHaptic(.levelChange)
        showBanner("已保存版式「\(saved.name)」", isWarning: false)
    }

    func beginTemplateRename(id: UUID) {
        renamingTemplateID = id
    }

    func cancelTemplateRename() {
        renamingTemplateID = nil
    }

    func renameCustomTemplate(id: UUID, newName: String) {
        guard let key = contextProfileKey else { return }
        store.renameCustomTemplate(id: id, newName: newName, for: key)
        customTemplates = store.customTemplates(for: key)
    }

    func deleteCustomTemplate(id: UUID) {
        guard let key = contextProfileKey else { return }
        store.deleteCustomTemplate(id: id, for: key)
        customTemplates = store.customTemplates(for: key)
        if activeTemplateID == id {
            activeTemplateID = nil
        }
        if renamingTemplateID == id {
            renamingTemplateID = nil
        }
    }

    func setDefaultTemplate(id: UUID) {
        guard let key = contextProfileKey else { return }
        store.setLastSelected(id, for: key)
        showBanner("已设为本屏默认版式", isWarning: false)
    }

    // MARK: - 槽位与窗口编辑

    func selectSlot(_ slotID: UUID, extendSelection: Bool = false) {
        guard slots.contains(where: { $0.id == slotID }) else { return }
        lastPoolClickWID = nil
        lastPoolClickAt = 0
        if extendSelection {
            if multiSelectedSlotIDs.contains(slotID) {
                if multiSelectedSlotIDs.count > 1 {
                    multiSelectedSlotIDs.remove(slotID)
                }
                if selectedSlotID == slotID {
                    selectedSlotID = multiSelectedSlotIDs.first
                }
            } else {
                multiSelectedSlotIDs.insert(slotID)
                selectedSlotID = slotID
            }
        } else {
            selectedSlotID = slotID
            multiSelectedSlotIDs = [slotID]
        }
    }

    func splitSlot(_ slotID: UUID, axis: StageSplitAxis) {
        guard let result = tree.splitting(leafID: slotID, axis: axis, ratio: 0.5, in: usableFrame, gap: gapPreset.points) else {
            performLimitHapticIfNeeded(hitLimit: true)
            return
        }
        tree = result.tree
        activeTemplateID = nil
        recomputeGeometry()
        selectedSlotID = result.newLeafID
        multiSelectedSlotIDs = [result.newLeafID]
        performHaptic(.levelChange)
    }

    func dismissOuterEdgeTip() {
        guard showOuterEdgeTip else { return }
        showOuterEdgeTip = false
        UserDefaults.standard.set(true, forKey: StagePolicy.outerEdgeTipSeenKey)
    }

    func dismissPoolDoubleClickTip() {
        guard showPoolDoubleClickTip else { return }
        showPoolDoubleClickTip = false
        UserDefaults.standard.set(true, forKey: StagePolicy.poolDoubleClickTipSeenKey)
    }

    @discardableResult
    func wrapRoot(edge: StageOuterEdge, assigningWindow wid: CGWindowID? = nil) -> UUID? {
        guard !usableFrame.isEmpty else { return nil }
        guard let result = tree.wrappingRoot(
            edge: edge,
            newBandFraction: 0.30,
            in: usableFrame,
            gap: gapPreset.points
        ) else {
            showBanner("已达排布上限或最小尺寸，无法再增栏", isWarning: true)
            return nil
        }
        tree = result.tree
        activeTemplateID = nil
        recomputeGeometry()
        selectedSlotID = result.newLeafID
        multiSelectedSlotIDs = [result.newLeafID]
        if let wid {
            assignWindow(wid, to: result.newLeafID)
        }
        dismissOuterEdgeTip()
        performHaptic(.alignment)
        return result.newLeafID
    }

    func wrapRootMovingSlot(_ sourceSlotID: UUID, to edge: StageOuterEdge) {
        let wid = assignments[sourceSlotID]
        wrapRoot(edge: edge, assigningWindow: wid)
    }

    func mergeSelectedSlots() {
        guard let result = tree.merging(leafIDs: multiSelectedSlotIDs) else { return }
        let keptWID: CGWindowID? = {
            if let sel = selectedSlotID, multiSelectedSlotIDs.contains(sel), let wid = assignments[sel] {
                return wid
            }
            for slot in slots where multiSelectedSlotIDs.contains(slot.id) {
                if let wid = assignments[slot.id] { return wid }
            }
            return nil
        }()

        for id in multiSelectedSlotIDs {
            assignments.removeValue(forKey: id)
        }
        if let keptWID {
            assignments[result.survivorID] = keptWID
        }

        tree = result.tree
        activeTemplateID = nil
        recomputeGeometry()
        selectedSlotID = result.survivorID
        multiSelectedSlotIDs = [result.survivorID]
        performHaptic(.levelChange)
    }

    func deleteSlot(_ slotID: UUID) {
        guard let nextTree = tree.deleting(leafID: slotID) else { return }
        assignments.removeValue(forKey: slotID)
        tree = nextTree
        activeTemplateID = nil
        recomputeGeometry()
        clampSelection()
    }

    func clearSlotAssignment(_ slotID: UUID) {
        clearSlot(slotID)
    }

    func clearSlot(_ slotID: UUID) {
        assignments.removeValue(forKey: slotID)
    }

    func clickPoolWindow(_ wid: CGWindowID) {
        guard let targetSlot = selectedSlotID ?? slots.first?.id else { return }
        assignWindow(wid, to: targetSlot)
    }

    /// 底部窗口池卡片点击统一入口：单击零延迟填入当前选中槽，双击同一张卡片直接打开/还原该窗口并关闭工作台。
    /// 在单次 `.onTapGesture` 内基于同卡双击窗 + AppKit `clickCount` 识别，避免额外 `.onTapGesture(count: 2)`
    /// 与卡片 `.onDrag` 抢手势或拖慢单击响应。
    func handlePoolWindowTap(_ wid: CGWindowID) {
        guard poolWindows.contains(where: { $0.wid == wid }) else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let event = NSApp.currentEvent
        let isEventDoubleClick = (event?.type == .leftMouseUp || event?.type == .leftMouseDown)
            && (event?.clickCount ?? 0) >= 2
        let doubleClickThreshold = max(0.25, min(NSEvent.doubleClickInterval, 0.55))
        let isSameCardDoubleTap = lastPoolClickWID == wid
            && (isEventDoubleClick || (now - lastPoolClickAt) <= doubleClickThreshold)

        if isSameCardDoubleTap {
            lastPoolClickWID = nil
            lastPoolClickAt = 0
            openPoolWindow(wid)
            return
        }

        withAnimation(StageMetrics.selectAnimation) {
            clickPoolWindow(wid)
        }
        lastPoolClickWID = wid
        lastPoolClickAt = now
    }

    func openPoolWindow(_ wid: CGWindowID) {
        guard !isApplying,
              let item = poolWindows.first(where: { $0.wid == wid }) else {
            return
        }
        dismissPoolDoubleClickTip()
        focusWindowAndDismiss(item)
    }

    func assignWindow(_ wid: CGWindowID, to slotID: UUID) {
        guard slots.contains(where: { $0.id == slotID }) else { return }
        guard poolWindows.contains(where: { $0.wid == wid }) else { return }

        if let existingSlot = assignments.first(where: { $0.value == wid })?.key {
            if existingSlot == slotID { return }
            let displaced = assignments[slotID]
            assignments[slotID] = wid
            if let displaced {
                assignments[existingSlot] = displaced
            } else {
                assignments.removeValue(forKey: existingSlot)
            }
        } else {
            assignments[slotID] = wid
        }
        selectSlot(slotID)
    }

    func swapSlots(_ sourceSlotID: UUID, _ targetSlotID: UUID) {
        guard sourceSlotID != targetSlotID else { return }
        guard slots.contains(where: { $0.id == sourceSlotID }),
              slots.contains(where: { $0.id == targetSlotID }) else { return }
        let srcWID = assignments[sourceSlotID]
        let dstWID = assignments[targetSlotID]
        assignments[sourceSlotID] = dstWID
        assignments[targetSlotID] = srcWID
        selectSlot(targetSlotID)
    }

    // MARK: - 分割线拖拽

    func beginDividerDrag(_ dividerID: UUID) {
        beginDraggingDivider(dividerID)
    }

    func beginDraggingDivider(_ dividerID: UUID) {
        activeDraggingDividerID = dividerID
        wasAtDividerLimit = false
        draggingDividerHitLimit = false
        if let handle = dividers.first(where: { $0.id == dividerID }) {
            draggingDividerReadout = "\(handle.firstPercent)% / \(handle.secondPercent)%"
        }
    }

    func updateDividerDrag(_ dividerID: UUID, rawRatio: Double, optionHeld: Bool) {
        updateDraggingDivider(dividerID, toRawRatio: rawRatio, magnetEnabled: !optionHeld)
    }

    func updateDraggingDivider(_ dividerID: UUID, toRawRatio ratio: Double, magnetEnabled: Bool) {
        let result = tree.settingRatio(
            splitID: dividerID,
            to: ratio,
            magnetEnabled: magnetEnabled,
            in: usableFrame
        )
        tree = result.tree
        activeTemplateID = nil
        activeDraggingDividerID = dividerID
        draggingDividerHitLimit = result.hitLimit

        let firstPct = min(99, max(1, Int((result.appliedRatio * 100.0).rounded())))
        draggingDividerReadout = "\(firstPct)% / \(100 - firstPct)%"
        recomputeGeometry()

        if result.didSnap {
            performSnapHapticIfNeeded()
        }
        performLimitHapticIfNeeded(hitLimit: result.hitLimit)
    }

    func endDividerDrag(_ dividerID: UUID) {
        endDraggingDivider(dividerID)
    }

    func endDraggingDivider(_ dividerID: UUID) {
        guard activeDraggingDividerID == dividerID else { return }
        activeDraggingDividerID = nil
        draggingDividerReadout = nil
        draggingDividerHitLimit = false
        wasAtDividerLimit = false
    }

    // MARK: - 应用到桌面 / 撤销专注清场 / 双屏互换

    func applyToDesktop() {
        guard canApplyToDesktop, let screen = contextScreen else { return }
        let frame = usableFrame
        let currentTree = tree
        let currentGap = gapPreset
        let itemByWID = Dictionary(poolWindows.map { ($0.wid, $0) }, uniquingKeysWith: { first, _ in first })

        var slotAssignments: [UUID: StageWindowItem] = [:]
        var placedWIDs = Set<CGWindowID>()
        var specs: [StageFlyInCardSpec] = []

        // 若某槽位尚未上报实时坐标，按画布居中尺寸反算近似兜底矩形，保证零缺卡。
        let fallbackOuterSize = StageMetrics.canvasOuterSize(
            in: screen.frame.size,
            aspectRatio: screenAspectRatio
        )
        let fallbackInnerSize = CGSize(
            width: max(120, fallbackOuterSize.width - StageMetrics.canvasBezelPadding * 2),
            height: max(80, fallbackOuterSize.height - StageMetrics.canvasBezelPadding * 2)
        )
        let fallbackGap = StageMetrics.previewGap(
            for: currentGap,
            canvasInnerWidth: fallbackInnerSize.width,
            usableWidth: frame.width
        )
        let fallbackOrigin = CGPoint(
            x: (screen.frame.width - fallbackInnerSize.width) / 2,
            y: (screen.frame.height - fallbackInnerSize.height) / 2
        )
        let fallbackSlotsByID = Dictionary(
            currentTree.flatten(in: CGRect(origin: fallbackOrigin, size: fallbackInnerSize), gap: fallbackGap)
                .map { ($0.id, $0.pixelRect) },
            uniquingKeysWith: { first, _ in first }
        )

        for slot in slots {
            guard let wid = assignments[slot.id], let item = itemByWID[wid] else { continue }
            slotAssignments[slot.id] = item
            placedWIDs.insert(wid)

            let startRect = renderedSlotFrames[slot.id] ?? fallbackSlotsByID[slot.id]
            if let startRect, !startRect.isEmpty {
                specs.append(StageFlyInCardSpec(
                    slotID: slot.id,
                    slotIndex: slot.index,
                    startRectInScreenTopLeft: startRect,
                    targetRectQuartz: slot.pixelRect,
                    pid: item.pid,
                    bundleID: item.bundleID
                ))
            }
        }
        guard !slotAssignments.isEmpty else { return }

        let clearItems: [StageWindowItem] = focusClearEnabled
            ? poolWindows.filter { !$0.isMinimized && !placedWIDs.contains($0.wid) }
            : []

        isApplying = true
        let willCommit = onWillCommitWindows
        let didCommit = onDidCommitWindows
        let screenGen = screenConfigGeneration

        if !specs.isEmpty {
            isCommittingFlyIn = true
            ensureFlyInWindow().play(specs: specs, on: screen)
            dismiss(fastForCommit: true)
        } else {
            dismiss()
        }

        Task { @MainActor [weak self] in
            let cleared = await StageLayoutExecutor.applyLayout(
                tree: currentTree,
                gap: currentGap.points,
                slotAssignments: slotAssignments,
                usableFrame: frame,
                focusClearItems: clearItems,
                onWillCommit: willCommit,
                onDidCommit: didCommit,
                onFinalFramesResolved: { [weak self] finalRects in
                    self?.flyInOverlayWindow?.retarget(finalRectsQuartz: finalRects)
                }
            )
            guard let self else { return }
            self.isApplying = false
            guard self.screenConfigGeneration == screenGen else { return }
            if !cleared.isEmpty {
                let displayKey = StageLayoutStore.profileKey(for: screen).id
                let clearedItems = cleared.map { entry in
                    StageWindowItem(
                        id: entry.record.wid,
                        record: WindowRecord(
                            wid: entry.record.wid,
                            pid: entry.record.pid,
                            ownerName: entry.record.ownerName,
                            title: entry.record.title,
                            bounds: entry.record.bounds,
                            isMinimized: true
                        ),
                        appName: entry.record.ownerName,
                        bundleID: NSRunningApplication(processIdentifier: entry.record.pid)?.bundleIdentifier,
                        isMinimized: true
                    )
                }
                self.mergeCachedMinimized(clearedItems, forDisplayKey: displayKey)
                self.presentUndoBanner(
                    payload: .focusClear(cleared),
                    kind: .focusClear,
                    on: screen,
                    usableFrameQuartz: frame
                )
            }
        }
    }

    /// 一键还原当前语境屏所有已最小化窗口并提到台前。
    func restoreAllMinimizedWindows() {
        guard !isApplying else { return }
        guard let screen = contextScreen ?? currentCursorScreen() else { return }

        let fromPool = isVisible ? poolWindows.filter(\.isMinimized) : []
        let minimized = fromPool.isEmpty ? enumerateWindows(on: screen).filter(\.isMinimized) : fromPool
        guard !minimized.isEmpty else {
            noticeWindow.show(text: "当前屏暂无已最小化窗口", on: screen)
            return
        }

        let displayKey = StageLayoutStore.profileKey(for: screen).id
        cachedMinimizedByDisplayKey.removeValue(forKey: displayKey)
        if let existing = undoBatchByDisplayKey[displayKey],
           case .focusClear = existing.payload {
            for associatedKey in existing.displayKeys {
                if undoBatchByDisplayKey[associatedKey]?.id == existing.id {
                    undoBatchByDisplayKey.removeValue(forKey: associatedKey)
                }
            }
            if activeUndoBatchID == existing.id {
                dismissUndoBanner()
            }
        }

        isApplying = true
        if isVisible {
            dismiss()
        }

        let willCommit = onWillCommitWindows
        let didCommit = onDidCommitWindows

        Task { @MainActor [weak self] in
            let result = await StageLayoutExecutor.restoreMinimizedWindows(
                items: minimized,
                onWillCommit: willCommit,
                onDidCommit: didCommit
            )
            guard let self else { return }
            self.isApplying = false
            let suffix = result.skipped > 0 ? "，\(result.skipped) 扇已跳过" : ""
            self.noticeWindow.show(
                text: "已还原 \(result.restored) 扇窗口\(suffix)",
                on: screen
            )
        }
    }

    /// 撤销浮条按钮点击入口：优先还原正在展示的该屏撤销批次。
    func undoFocusClear() {
        undoLastFocusClear(preferActiveBannerDisplay: true)
    }

    /// 快捷键 `⌃⌥Z` 入口：严格按当前语境屏独立撤销该屏记录（清场或撑满原位）；无记录时仅还原当前屏最小化窗口。
    func undoLastFocusClear(preferActiveBannerDisplay: Bool = false) {
        guard !isApplying else { return }
        let screen = contextScreen ?? currentCursorScreen()
        let screenKey = screen.map { StageLayoutStore.profileKey(for: $0).id }
        let targetKey: String? = {
            if preferActiveBannerDisplay,
               let activeKey = activeUndoDisplayKey,
               let activeBatch = undoBatchByDisplayKey[activeKey],
               activeBatch.payload.count > 0 {
                return activeKey
            }
            return screenKey
        }()

        guard let key = targetKey,
              let batch = undoBatchByDisplayKey[key],
              batch.payload.count > 0 else {
            restoreAllMinimizedWindows()
            return
        }
        for associatedKey in batch.displayKeys {
            if undoBatchByDisplayKey[associatedKey]?.id == batch.id {
                undoBatchByDisplayKey.removeValue(forKey: associatedKey)
            }
        }
        if activeUndoBatchID == batch.id {
            dismissUndoBanner()
        }

        isApplying = true
        let willCommit = onWillCommitWindows
        let didCommit = onDidCommitWindows

        switch batch.payload {
        case .focusClear(let entries):
            let restoredWIDs = Set(entries.map(\.record.wid))
            removeCachedMinimized(wids: restoredWIDs, forDisplayKey: key)

            Task { @MainActor [weak self] in
                defer { self?.isApplying = false }
                let result = await StageLayoutExecutor.undoFocusClear(
                    entries: entries,
                    onWillCommit: willCommit,
                    onDidCommit: didCommit
                )
                guard let self, result.skipped > 0, let screen else { return }
                self.noticeWindow.show(
                    text: "已恢复 \(result.restored) 扇窗，\(result.skipped) 扇因窗口变化已跳过",
                    on: screen
                )
            }

        case .restoreFrames(let entries):
            Task { @MainActor [weak self] in
                defer { self?.isApplying = false }
                let result = await StageLayoutExecutor.restoreWindowFrames(
                    entries: entries,
                    onWillCommit: willCommit,
                    onDidCommit: didCommit
                )
                guard let self, let screen else { return }
                let suffix = result.skipped > 0 ? "，\(result.skipped) 扇已跳过" : ""
                self.noticeWindow.show(
                    text: "已恢复 \(result.restored) 扇窗口原位\(suffix)",
                    on: screen
                )
            }
        }
    }

    /// 一键撑满当前屏所有可见窗口（忽略底部 App 筛选芯片，保持原 Z 序不抢焦点）。
    func fillAllCurrentScreenWindows() {
        guard !isApplying else { return }
        guard let screen = contextScreen ?? currentCursorScreen() else { return }
        let targetFrame = resolvedUsableFrame(for: screen)
        guard !targetFrame.isEmpty else { return }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let visibleItems = buildStageWindowItems(
            from: WindowEnumerator.enumerate(owning: screen, includeMinimized: false),
            screenName: screen.localizedName
        ).filter { !$0.isMinimized && $0.pid != ownPID && $0.record.bounds.width > 1 && $0.record.bounds.height > 1 }

        guard !visibleItems.isEmpty else {
            showBanner("当前屏暂无可撑满的可见窗口", isWarning: false)
            return
        }
        guard !visibleItems.allSatisfy({ StagePolicy.isFrameFilled($0.record.bounds, in: targetFrame) }) else {
            showBanner("本屏窗口均已撑满", isWarning: false)
            return
        }

        let displayKey = StageLayoutStore.profileKey(for: screen).id
        let targets = visibleItems.map { (item: $0, targetUsableFrame: targetFrame, displayKey: displayKey) }
        let screenGen = screenConfigGeneration
        isApplying = true
        performHaptic(.alignment)
        dismiss(fastForCommit: true)

        let willCommit = onWillCommitWindows
        let didCommit = onDidCommitWindows
        Task { @MainActor [weak self] in
            let result = await StageLayoutExecutor.fillWindows(
                targets: targets,
                focusWindowID: nil,
                onWillCommit: willCommit,
                onDidCommit: didCommit
            )
            guard let self else { return }
            self.isApplying = false
            guard self.screenConfigGeneration == screenGen else { return }
            if !result.undoEntries.isEmpty {
                self.presentUndoBanner(
                    payload: .restoreFrames(result.undoEntries),
                    kind: .fillScreen(scopeLabel: "本屏"),
                    on: screen,
                    usableFrameQuartz: targetFrame,
                    associatedDisplayKeys: Set(result.undoEntries.map(\.displayKey))
                )
            } else if result.alreadyFullCount > 0 && result.skippedCount == 0 {
                self.noticeWindow.show(text: "本屏窗口均已撑满", on: screen)
            } else if result.alreadyFullCount > 0 {
                self.noticeWindow.show(text: "其余窗口均已撑满，\(result.skippedCount) 扇已跳过", on: screen)
            } else {
                self.noticeWindow.show(text: "没有可调整尺寸的窗口", on: screen)
            }
        }
    }

    func dismissUndoBanner() {
        undoDismissTask?.cancel()
        undoDismissTask = nil
        activeUndoBatchID = nil
        activeUndoDisplayKey = nil
        undoBanner = nil
        undoToastWindow?.dismissAnimated()
    }

    func swapDualScreensNow() {
        swapWithOtherScreen()
    }

    func swapWithOtherScreen() {
        guard !isApplying else { return }
        let screens = NSScreen.screens
        guard screens.count > 1, let current = contextScreen ?? currentCursorScreen() else { return }
        let other = screens.first(where: { $0 !== current }) ?? screens[0]
        guard other !== current else { return }

        isApplying = true
        dismiss()
        let willCommit = onWillCommitWindows
        let didCommit = onDidCommitWindows
        let provider: (NSScreen) -> CGRect = { [weak self] s in
            self?.resolvedUsableFrame(for: s) ?? WindowEnumerator.quartzVisibleFrame(of: s)
        }

        Task { @MainActor [weak self] in
            defer { self?.isApplying = false }
            let result = await StageLayoutExecutor.swapScreens(
                screenA: current,
                screenB: other,
                usableFrameProvider: provider,
                onWillCommit: willCommit,
                onDidCommit: didCommit
            )
            guard let self else { return }
            if let error = result.errorMessage {
                self.noticeWindow.show(text: error, on: current)
            } else {
                self.noticeWindow.show(text: "已互换两屏 \(result.swappedCount) 扇窗口", on: current)
            }
        }
    }

    func clearBanner() {
        bannerDismissTask?.cancel()
        bannerDismissTask = nil
        bannerMessage = nil
    }

    // MARK: - 完整键盘命令

    func handleGlobalKeyDown(keyCode: UInt16, cgFlags: CGEventFlags) -> Bool {
        guard isInteractiveOverlayVisible, !isDismissing else { return false }
        // 工作台上方出现新唤起的第三方工具/浮窗（截图工具、Spotlight、Raycast 等），
        // 或指针已移到其他屏幕时，100% 礼让放行全部按键，绝不干扰其他 App。
        if shouldYieldGlobalKeyboardToOtherApp() {
            return false
        }
        let hasCommand = cgFlags.contains(.maskCommand)
        let hasControl = cgFlags.contains(.maskControl)
        let hasOption = cgFlags.contains(.maskAlternate)
        let hasShift = cgFlags.contains(.maskShift)

        let noMods = !hasCommand && !hasControl && !hasOption && !hasShift
        let onlyOption = hasOption && !hasCommand && !hasControl && !hasShift
        let onlyControl = hasControl && !hasCommand && !hasOption && !hasShift
        if ((keyCode == 99 || keyCode == 160) && (noMods || onlyOption))
            || (keyCode == 126 && onlyControl) {
            triggerNativeMissionControlEscape()
            return true
        }

        // Esc：无论是否在输入框里都 100% 截获。
        if keyCode == 53 {
            if isShowingSavePrompt {
                cancelSavePrompt()
            } else if renamingTemplateID != nil {
                cancelTemplateRename()
            } else {
                dismiss()
            }
            return true
        }

        // 跟手未提交态：除原生调度中心逃生键与 Esc 外一律放行，避免误吞前台按键。
        if !isVisible && presentationProgress > 0.001 {
            return false
        }

        if isEditingTemplateText {
            return false
        }

        return handleStageKey(
            keyCode: keyCode,
            hasCommand: hasCommand,
            hasControl: hasControl,
            hasOption: hasOption,
            hasShift: hasShift
        )
    }

    func handleKeyCommand(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCommand = flags.contains(.command)
        let hasControl = flags.contains(.control)
        let hasOption = flags.contains(.option)
        let hasShift = flags.contains(.shift)

        // Esc：弹窗开启时先关弹窗，否则退出工作台。
        if event.keyCode == 53 {
            if isShowingSavePrompt {
                cancelSavePrompt()
            } else if renamingTemplateID != nil {
                cancelTemplateRename()
            } else {
                dismiss()
            }
            return true
        }

        if isEditingTemplateText {
            return false
        }

        return handleStageKey(
            keyCode: event.keyCode,
            hasCommand: hasCommand,
            hasControl: hasControl,
            hasOption: hasOption,
            hasShift: hasShift
        )
    }

    private func handleStageKey(
        keyCode: UInt16,
        hasCommand: Bool,
        hasControl: Bool,
        hasOption: Bool,
        hasShift: Bool
    ) -> Bool {
        if overlayMode == .appExpose {
            return handleAppExposeKey(
                keyCode: keyCode,
                hasCommand: hasCommand,
                hasControl: hasControl,
                hasOption: hasOption,
                hasShift: hasShift
            )
        }

        // ⌘↩（Return / Keypad Enter）：应用到桌面（避免单独 Return 与输入法/系统确认冲突）
        if (keyCode == 36 || keyCode == 76)
            && hasCommand && !hasControl && !hasOption && !hasShift {
            applyToDesktop()
            return true
        }
        // ⌘F：一键撑满当前屏所有可见窗口（保持原 Z 序、不抢焦点）
        if keyCode == 3 && hasCommand && !hasControl && !hasOption && !hasShift {
            fillAllCurrentScreenWindows()
            return true
        }

        guard !hasCommand && !hasControl && !hasOption else { return false }

        switch keyCode {
        case 123: // ←
            moveSelection(direction: .left)
            return true
        case 124: // →
            moveSelection(direction: .right)
            return true
        case 125: // ↓
            moveSelection(direction: .down)
            return true
        case 126: // ↑
            moveSelection(direction: .up)
            return true

        case 48: // Tab
            cycleSelection(forward: !hasShift)
            return true

        case 51, 117: // Delete / Forward Delete
            if let selectedSlotID {
                if hasShift {
                    withAnimation(StageMetrics.slideAnimation) {
                        deleteSlot(selectedSlotID)
                    }
                } else {
                    clearSlot(selectedSlotID)
                }
                return true
            }
            return false

        case 49: // Space
            if let selectedSlotID {
                clearSlot(selectedSlotID)
                return true
            }
            return false

        case 9: // V
            if hasShift {
                withAnimation(StageMetrics.slideAnimation) {
                    wrapRoot(edge: .right)
                }
                return true
            }
            if let selectedSlotID {
                withAnimation(StageMetrics.slideAnimation) {
                    splitSlot(selectedSlotID, axis: .vertical)
                }
                return true
            }
            return false

        case 4: // H
            if hasShift {
                withAnimation(StageMetrics.slideAnimation) {
                    wrapRoot(edge: .bottom)
                }
                return true
            }
            if let selectedSlotID {
                withAnimation(StageMetrics.slideAnimation) {
                    splitSlot(selectedSlotID, axis: .horizontal)
                }
                return true
            }
            return false

        case 7: // X
            if canMergeSelected {
                withAnimation(StageMetrics.slideAnimation) {
                    mergeSelectedSlots()
                }
                return true
            }
            return false

        case 33: // [
            withAnimation(StageMetrics.slideAnimation) {
                nudgeSelectedDivider(delta: -0.05)
            }
            return true

        case 30: // ]
            withAnimation(StageMetrics.slideAnimation) {
                nudgeSelectedDivider(delta: 0.05)
            }
            return true

        default:
            if let digit = digitValue(forKeyCode: keyCode) {
                let poolIndex = digit - 1
                if let selectedSlotID, poolWindows.indices.contains(poolIndex) {
                    assignWindow(poolWindows[poolIndex].wid, to: selectedSlotID)
                    return true
                }
            }
            return false
        }
    }

    // MARK: - 内部装配与辅助

    private func prepareSession(on screen: NSScreen) -> Bool {
        let t0 = CFAbsoluteTimeGetCurrent()
        let fastSnapshot = WindowEnumerator.fastVisibleSnapshot(owning: screen)
        let tSnap = CFAbsoluteTimeGetCurrent()
        let fastWindows = buildStageWindowItems(from: fastSnapshot.groups)
        if isScreenFullscreen(screen, visibleWindows: fastWindows) {
            let text = "当前屏幕处于全屏桌面，按 ⌥F3 进入原生调度中心"
            glog("[Stage] 拦截打开工作台：全屏桌面 (\(screen.localizedName))")
            noticeWindow.show(text: text, on: screen)
            return false
        }
        let tFS = CFAbsoluteTimeGetCurrent()

        sessionGeneration &+= 1
        let gen = sessionGeneration
        cancelSessionEnrichment()
        hasEntranceAnimationSettledForSnapshots = false
        sessionUsedExposeFallback = false

        onWillOpen?()
        let tWill = CFAbsoluteTimeGetCurrent()
        let screenName = screen.localizedName
        let multiScreens = NSScreen.screens.count > 1
        let frame = resolvedUsableFrame(for: screen)
        let aspect = screen.frame.width / max(screen.frame.height, 1)
        let key = StageLayoutStore.profileKey(for: screen)
        let nextBuiltIn = StageBuiltInPresets.presets(forAspectRatio: Double(aspect))
        let nextCustom = store.customTemplates(for: key)
        let all = nextBuiltIn + nextCustom
        let chosen: StageLayoutTemplate
        if let lastID = store.lastSelectedID(for: key),
           let matched = all.first(where: { $0.id == lastID }) {
            chosen = matched
        } else {
            chosen = StageBuiltInPresets.defaultPreset(forAspectRatio: Double(aspect))
        }
        let latestUndoShortcut = TriggerConfig.loadStageUndoClear().display
        let nextGap = chosen.gapOverride ?? StagePolicy.gapPreset()
        let hasAnyCache = cachedVisibleByDisplayKey[key.id] != nil || cachedMinimizedByDisplayKey[key.id] != nil
        let alivePIDs: Set<pid_t>? = hasAnyCache ? fastSnapshot.alivePIDs : nil
        let (mergedVisible, usedExposeFallback) = mergeExposeFallbackVisibleWindows(
            fastWindows: fastWindows,
            shrunkGhostCount: fastSnapshot.shrunkGhostCount,
            forDisplayKey: key.id,
            alivePIDs: alivePIDs
        )
        let optimisticMinimized = optimisticMinimizedWindows(
            forDisplayKey: key.id,
            excludingVisible: mergedVisible,
            alivePIDs: alivePIDs
        )
        let nextPool = mergedVisible + optimisticMinimized

        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            sessionPresentationEpoch &+= 1
            if overlayMode != .workbench {
                overlayMode = .workbench
            }
            clearExposeState()
            contextScreen = screen
            if contextScreenName != screenName {
                contextScreenName = screenName
            }
            if hasMultipleScreens != multiScreens {
                hasMultipleScreens = multiScreens
            }
            if usableFrame != frame {
                usableFrame = frame
            }
            if abs(screenAspectRatio - aspect) > 0.0001 {
                screenAspectRatio = aspect
            }
            contextProfileKey = key
            if builtInTemplates != nextBuiltIn {
                builtInTemplates = nextBuiltIn
            }
            if customTemplates != nextCustom {
                customTemplates = nextCustom
            }
            if latestUndoShortcut != undoClearShortcutDisplay {
                undoClearShortcutDisplay = latestUndoShortcut
            }
            if activeTemplateID != chosen.id {
                activeTemplateID = chosen.id
            }
            if gapPreset != nextGap {
                gapPreset = nextGap
            }
            if tree != chosen.tree {
                tree = chosen.tree
            }
            sessionUsedExposeFallback = usedExposeFallback
            if poolWindows != nextPool {
                poolWindows = nextPool
            }
            recomputeGeometry()
            autoAssignVisibleWindows()
            clampSelection()
            resetTransientInteractionState()
            prepareEntranceMorphStartState()
        }

        // 已有缓存缩略图 0ms 直接展示；缺失冷窗截屏延后到开场动画落地后补拍，避免抢占首帧 GPU/主线程。
        baselineOverlayWIDs = fastSnapshot.highLayerWIDs
        syncInteractiveOverlayVisibleFlag()
        startBackgroundSessionEnrichment(for: screen, generation: gen)
        if usedExposeFallback {
            scheduleExposeFollowupEnrichment(for: screen, generation: gen)
        }
        let tEnd = CFAbsoluteTimeGetCurrent()
        glog(String(format: "[Stage] 准备会话 %.1fms (snap=%.1f fs=%.1f will=%.1f state=%.1f) · 快窗 %d · 合并 %d · 最小化 %d · shrunk=%d",
                    (tEnd - t0) * 1000,
                    (tSnap - t0) * 1000,
                    (tFS - tSnap) * 1000,
                    (tWill - tFS) * 1000,
                    (tEnd - tWill) * 1000,
                    fastWindows.count,
                    mergedVisible.count,
                    optimisticMinimized.count,
                    fastSnapshot.shrunkGhostCount))
        return true
    }

    private func prepareEntranceMorphStartState() {
        scheduledEntranceMorphGeneration = 0
        isFadeInCompletedForSession = false
        isEntranceMorphCompletedForSession = MotionPolicy.reduced
        entranceSettleWorkItem?.cancel()
        entranceSettleWorkItem = nil
        entranceAnimator.setSettled(MotionPolicy.reduced, animated: false)
    }

    private func scheduleEntranceMorph(
        generation gen: UInt64,
        on window: StageOverlayWindow,
        waitFrames: Int = 1
    ) {
        guard !MotionPolicy.reduced else {
            entranceAnimator.setSettled(true, animated: false)
            isEntranceMorphCompletedForSession = true
            tryFlushPostEntranceWorkIfReady(generation: gen)
            return
        }
        guard scheduledEntranceMorphGeneration != gen else { return }
        scheduledEntranceMorphGeneration = gen

        window.scheduleAfterVSyncFrames(waitFrames) { [weak self] in
            guard let self,
                  self.sessionGeneration == gen,
                  !self.isDismissing,
                  self.contextScreen != nil else { return }
            self.entranceAnimator.setSettled(true, animated: true)

            self.entranceSettleWorkItem?.cancel()
            let settleWork = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.sessionGeneration == gen, !self.isDismissing else { return }
                    self.entranceSettleWorkItem = nil
                    self.isEntranceMorphCompletedForSession = true
                    self.tryFlushPostEntranceWorkIfReady(generation: gen)
                }
            }
            self.entranceSettleWorkItem = settleWork
            // 保护 0.34s 景深弹簧 + 最多 60ms 错峰完全落定，避免中途回填 poolWindows / 补拍快照打断动画
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.38, execute: settleWork)
        }
    }

    private func markFadeInCompleted(generation gen: UInt64) {
        guard sessionGeneration == gen, !isDismissing else { return }
        isFadeInCompletedForSession = true
        if !entranceAnimator.settled && scheduledEntranceMorphGeneration != gen {
            entranceAnimator.setSettled(true, animated: !MotionPolicy.reduced)
            isEntranceMorphCompletedForSession = true
        }
        tryFlushPostEntranceWorkIfReady(generation: gen)
    }

    private func tryFlushPostEntranceWorkIfReady(generation gen: UInt64) {
        guard sessionGeneration == gen,
              isVisible,
              !isDismissing,
              isFadeInCompletedForSession,
              isEntranceMorphCompletedForSession,
              !hasEntranceAnimationSettledForSnapshots,
              let screen = contextScreen else { return }
        hasEntranceAnimationSettledForSnapshots = true
        switch overlayMode {
        case .workbench:
            applyPendingEnrichedWindowsIfNeeded(on: screen)
            scheduleMissingSnapshots(for: poolWindows)
        case .appExpose:
            applyPendingExposeEnrichmentIfNeeded(on: screen)
            scheduleExposeSnapshots(for: displayedExposeWindows)
        case .none:
            break
        }
    }

    private func shouldYieldGlobalKeyboardToOtherApp() -> Bool {
        guard let screen = contextScreen else { return false }
        // 门禁 A（多屏独立）：鼠标已移到其他屏幕操作时，不拦截全局键盘。
        if !NSMouseInRect(NSEvent.mouseLocation, screen.frame, false) {
            return true
        }
        // 门禁 B（Z 序增量礼让）：检查工作台窗口上方是否新出现了其他 App 的可见浮窗/覆盖层。
        guard let overlayWindow, overlayWindow.isVisible else { return false }
        let rawNumber = overlayWindow.windowNumber
        guard rawNumber > 0 else { return false }
        let stageWID = CGWindowID(rawNumber)
        guard let aboveInfos = CGWindowListCopyWindowInfo(
            [.optionOnScreenAboveWindow, .excludeDesktopElements],
            stageWID
        ) as? [[String: Any]] else {
            return false
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let screenQuartz = WindowEnumerator.quartzFrame(of: screen)
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var cachedFrontmostFocusedWID: CGWindowID?? = nil

        for info in aboveInfos {
            guard let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ownPID,
                  !baselineOverlayWIDs.contains(wid) else {
                continue
            }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 48, bounds.height >= 36,
                  bounds.intersects(screenQuartz) else {
                continue
            }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            // 排除顶部系统菜单栏条及菜单栏图标微窗（常驻图标多已在 baseline，此处兜底动态刷新的状态项）
            if (layer == 24 || layer == 25) && bounds.height <= 42 {
                continue
            }

            // 1. 全屏 / 半屏以上覆盖交互层（Snapcut 截图选区与标注、系统 screencaptureui、微信截图、CleanShot 等）
            if bounds.width >= screenQuartz.width * 0.50 && bounds.height >= screenQuartz.height * 0.50 {
                return true
            }
            // 1b. 非前台上下文菜单 / 状态栏弹出菜单（NSPopUpMenuWindowLevel == 101，即使较窄 < 420pt 也需要键盘方向键/回车/Esc）
            if layer == 101 {
                return true
            }
            // 2. 屏幕水平居中的宽幅启动器/弹窗（Spotlight、Raycast、Alfred、1Password 等）
            if bounds.width >= 420 && bounds.height >= 48
                && abs(bounds.midX - screenQuartz.midX) <= screenQuartz.width * 0.20 {
                return true
            }
            // 3. 已激活到前台且经 AX 验证确为当前键盘焦点窗口（排除截完图右下角不吃键盘的缩略图/成功提示 Toast）
            if let frontmostPID, pid == frontmostPID, bounds.width >= 120 && bounds.height >= 44 {
                if cachedFrontmostFocusedWID == nil {
                    cachedFrontmostFocusedWID = .some(WindowFocuser.focusedWindow(ofPID: frontmostPID)?.wid)
                }
                if let focusedWID = cachedFrontmostFocusedWID ?? nil, focusedWID == wid {
                    return true
                }
            }
        }
        return false
    }

    private func cancelSessionEnrichment() {
        sessionEnrichmentTask?.cancel()
        sessionEnrichmentTask = nil
        exposeFollowupTask?.cancel()
        exposeFollowupTask = nil
        entranceSettleWorkItem?.cancel()
        entranceSettleWorkItem = nil
        scheduledEntranceMorphGeneration = 0
        isFadeInCompletedForSession = false
        isEntranceMorphCompletedForSession = false
        cancelExposeHiResTasks()
        pendingEnrichedWindows = nil
        pendingExposeEnrichment = nil
    }

    private func cancelExposeHiResTasks() {
        for task in exposeHiResTasks {
            task.cancel()
        }
        exposeHiResTasks.removeAll(keepingCapacity: false)
        exposeHiResInFlightWIDs.removeAll(keepingCapacity: false)
    }

    private func mergeExposeFallbackVisibleWindows(
        fastWindows: [StageWindowItem],
        shrunkGhostCount: Int,
        forDisplayKey key: String,
        alivePIDs: Set<pid_t>? = nil
    ) -> (items: [StageWindowItem], usedFallback: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        if let cached = cachedVisibleByDisplayKey[key] {
            if now - cached.capturedAt > 45.0 {
                cachedVisibleByDisplayKey.removeValue(forKey: key)
            } else {
                let resolvedAlive = alivePIDs ?? Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
                let aliveCached = cached.items.filter { resolvedAlive.contains($0.pid) }
                let shouldMerge = shrunkGhostCount > 0
                    || (fastWindows.count <= 3 && aliveCached.count >= fastWindows.count + 2)
                if shouldMerge {
                    var seen = Set(fastWindows.map(\.wid))
                    let supplements = aliveCached.filter { seen.insert($0.wid).inserted }
                    if !supplements.isEmpty {
                        return (fastWindows + supplements, true)
                    }
                }
            }
        }
        if shrunkGhostCount == 0 && !fastWindows.isEmpty && (fastWindows.count >= 2 || cachedVisibleByDisplayKey[key] == nil) {
            cachedVisibleByDisplayKey[key] = (now, fastWindows)
        }
        return (fastWindows, shrunkGhostCount > 0)
    }

    private func updateCachedVisible(from enriched: [StageWindowItem], forDisplayKey key: String, shrunkLikely: Bool) {
        let visible = enriched.filter { !$0.isMinimized }
        guard !visible.isEmpty else { return }
        if shrunkLikely,
           let existing = cachedVisibleByDisplayKey[key],
           CFAbsoluteTimeGetCurrent() - existing.capturedAt <= 45.0,
           visible.count < existing.items.count {
            return
        }
        cachedVisibleByDisplayKey[key] = (CFAbsoluteTimeGetCurrent(), visible)
    }

    private func optimisticMinimizedWindows(
        forDisplayKey key: String,
        excludingVisible visible: [StageWindowItem],
        alivePIDs: Set<pid_t>? = nil
    ) -> [StageWindowItem] {
        guard let cached = cachedMinimizedByDisplayKey[key] else { return [] }
        guard CFAbsoluteTimeGetCurrent() - cached.capturedAt <= 30.0 else {
            cachedMinimizedByDisplayKey.removeValue(forKey: key)
            return []
        }
        let visibleWIDs = Set(visible.map(\.wid))
        let resolvedAlive = alivePIDs ?? Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        return cached.items.filter { !visibleWIDs.contains($0.wid) && resolvedAlive.contains($0.pid) }
    }

    private func updateCachedMinimized(from enriched: [StageWindowItem], forDisplayKey key: String) {
        let minimized = enriched.filter(\.isMinimized)
        if minimized.isEmpty {
            cachedMinimizedByDisplayKey.removeValue(forKey: key)
        } else {
            cachedMinimizedByDisplayKey[key] = (CFAbsoluteTimeGetCurrent(), minimized)
        }
    }

    private func mergeCachedMinimized(_ additions: [StageWindowItem], forDisplayKey key: String) {
        guard !additions.isEmpty else { return }
        var existing = cachedMinimizedByDisplayKey[key]?.items ?? []
        var seen = Set(existing.map(\.wid))
        for item in additions where seen.insert(item.wid).inserted {
            existing.append(item)
        }
        cachedMinimizedByDisplayKey[key] = (CFAbsoluteTimeGetCurrent(), existing)
    }

    private func removeCachedMinimized(wids: Set<CGWindowID>, forDisplayKey key: String) {
        guard !wids.isEmpty, var cached = cachedMinimizedByDisplayKey[key] else { return }
        cached.items.removeAll { wids.contains($0.wid) }
        if cached.items.isEmpty {
            cachedMinimizedByDisplayKey.removeValue(forKey: key)
        } else {
            cachedMinimizedByDisplayKey[key] = (CFAbsoluteTimeGetCurrent(), cached.items)
        }
    }

    private func startBackgroundSessionEnrichment(for screen: NSScreen, generation gen: UInt64) {
        sessionEnrichmentTask = Task.detached(priority: .userInitiated) { [weak self] in
            let raw = WindowEnumerator.rawGroups(on: screen, includeMinimized: true)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.sessionGeneration == gen,
                      self.contextScreen === screen,
                      (self.isInteractiveOverlayVisible || self.isVisible),
                      !self.isDismissing else { return }
                let orderedGroups = WindowEnumerator.orderByMRU(raw, on: screen)
                let enriched = self.buildStageWindowItems(from: orderedGroups)
                self.sessionEnrichmentTask = nil
                if self.isInteractiveSwiping || !self.hasEntranceAnimationSettledForSnapshots {
                    self.pendingEnrichedWindows = enriched
                } else {
                    self.applyEnrichedWindows(enriched, on: screen)
                }
            }
        }
    }

    private func scheduleExposeFollowupEnrichment(for screen: NSScreen, generation gen: UInt64) {
        exposeFollowupTask?.cancel()
        exposeFollowupTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 340_000_000)
            guard !Task.isCancelled else { return }
            let raw = await Task.detached(priority: .userInitiated) {
                WindowEnumerator.rawGroups(on: screen, includeMinimized: true)
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.sessionGeneration == gen,
                      self.contextScreen === screen,
                      (self.isInteractiveOverlayVisible || self.isVisible),
                      !self.isDismissing else { return }
                self.exposeFollowupTask = nil
                let orderedGroups = WindowEnumerator.orderByMRU(raw, on: screen)
                let enriched = self.buildStageWindowItems(from: orderedGroups)
                if self.isInteractiveSwiping {
                    self.pendingEnrichedWindows = enriched
                } else {
                    self.applyEnrichedWindows(enriched, on: screen, isExposeFollowup: true)
                }
            }
        }
    }

    private func applyPendingEnrichedWindowsIfNeeded(on screen: NSScreen) {
        guard let enriched = pendingEnrichedWindows else { return }
        pendingEnrichedWindows = nil
        applyEnrichedWindows(enriched, on: screen)
    }

    private func applyEnrichedWindows(_ enriched: [StageWindowItem], on screen: NSScreen, isExposeFollowup: Bool = false) {
        if isScreenFullscreen(screen, visibleWindows: enriched) {
            if isInteractiveOverlayVisible || isVisible {
                let text = "当前屏幕处于全屏桌面，按 ⌥F3 进入原生调度中心"
                dismiss()
                noticeWindow.show(text: text, on: screen)
            }
            return
        }

        let displayKey = StageLayoutStore.profileKey(for: screen).id
        let shrunkLikely: Bool
        if isExposeFollowup {
            shrunkLikely = WindowEnumerator.fastVisibleSnapshot(owning: screen).shrunkGhostCount > 0
            if !shrunkLikely {
                sessionUsedExposeFallback = false
            }
        } else {
            shrunkLikely = sessionUsedExposeFallback
        }
        updateCachedVisible(from: enriched, forDisplayKey: displayKey, shrunkLikely: shrunkLikely)
        updateCachedMinimized(from: enriched, forDisplayKey: displayKey)

        let resolvedPool: [StageWindowItem]
        if shrunkLikely && !isExposeFollowup {
            let enrichedVisible = enriched.filter { !$0.isMinimized }
            let enrichedMinimized = enriched.filter(\.isMinimized)
            let (mergedVisible, _) = mergeExposeFallbackVisibleWindows(
                fastWindows: enrichedVisible,
                shrunkGhostCount: 1,
                forDisplayKey: displayKey
            )
            resolvedPool = mergedVisible + enrichedMinimized
        } else {
            resolvedPool = enriched
        }

        if resolvedPool != poolWindows {
            poolWindows = resolvedPool
        }

        let validWIDs = Set(resolvedPool.map(\.wid))
        let cleanedAssignments = assignments.filter { validWIDs.contains($0.value) }
        if cleanedAssignments != assignments {
            assignments = cleanedAssignments
        }
        if assignments.isEmpty && resolvedPool.contains(where: { !$0.isMinimized }) {
            autoAssignVisibleWindows()
        }

        if let pid = filterAppPID, !resolvedPool.contains(where: { $0.pid == pid }) {
            filterAppPID = nil
        }

        if hasEntranceAnimationSettledForSnapshots {
            scheduleMissingSnapshots(for: resolvedPool)
        }
    }

    private func resetTransientInteractionState() {
        if isShowingSavePrompt { isShowingSavePrompt = false }
        if !draftTemplateName.isEmpty { draftTemplateName = "" }
        if renamingTemplateID != nil { renamingTemplateID = nil }
        if filterAppPID != nil { filterAppPID = nil }
        baselineOverlayWIDs.removeAll(keepingCapacity: true)
        if activeDraggingDividerID != nil { activeDraggingDividerID = nil }
        if draggingDividerReadout != nil { draggingDividerReadout = nil }
        if draggingDividerHitLimit { draggingDividerHitLimit = false }
        wasAtDividerLimit = false
        lastPoolClickWID = nil
        lastPoolClickAt = 0
    }

    private func enumerateWindows(on screen: NSScreen) -> [StageWindowItem] {
        buildStageWindowItems(from: WindowEnumerator.enumerate(owning: screen, includeMinimized: true))
    }

    private func buildStageWindowItems(from groups: [AppGroup], screenName: String? = nil) -> [StageWindowItem] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var visible: [StageWindowItem] = []
        var minimized: [StageWindowItem] = []

        for group in groups where group.pid != ownPID {
            for record in group.windows where record.pid != ownPID {
                let item = StageWindowItem(
                    id: record.wid,
                    record: record,
                    appName: group.appName,
                    bundleID: group.bundleID,
                    isMinimized: record.isMinimized,
                    screenName: screenName
                )
                if record.isMinimized {
                    minimized.append(item)
                } else {
                    visible.append(item)
                }
            }
        }
        return visible + minimized
    }

    private func isScreenFullscreen(_ screen: NSScreen, visibleWindows: [StageWindowItem]) -> Bool {
        let visibleWIDs = Set(visibleWindows.filter { !$0.isMinimized }.map(\.wid))
        if WindowFocuser.anyWindowOnFullscreenSpace(visibleWIDs) {
            return true
        }
        if screen === NSScreen.main && visibleWIDs.isEmpty {
            return WindowFocuser.isActiveSpaceFullscreen()
        }
        return false
    }

    private func currentCursorScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
    }

    private func resolveOwningScreen(for item: StageWindowItem, fallback: NSScreen) -> NSScreen {
        let screens = NSScreen.screens
        let center = CGPoint(x: item.record.bounds.midX, y: item.record.bounds.midY)
        if let hit = screens.first(where: { WindowEnumerator.quartzFrame(of: $0).contains(center) }) {
            return hit
        }
        if let name = item.screenName, let matched = screens.first(where: { $0.localizedName == name }) {
            return matched
        }
        return fallback
    }

    private func resolvedUsableFrame(for screen: NSScreen) -> CGRect {
        if let custom = reservedVisibleFrameProvider?(screen), !custom.isEmpty {
            return custom
        }
        return WindowEnumerator.quartzVisibleFrame(of: screen)
    }

    private func recomputeGeometry() {
        guard !usableFrame.isEmpty else {
            if !slots.isEmpty { slots = [] }
            if !dividers.isEmpty { dividers = [] }
            return
        }
        let nextSlots = tree.flatten(in: usableFrame, gap: gapPreset.points)
        let nextDividers = tree.dividers(in: usableFrame, gap: gapPreset.points)
        if slots != nextSlots { slots = nextSlots }
        if dividers != nextDividers { dividers = nextDividers }
    }

    private func autoAssignVisibleWindows() {
        let visiblePool = poolWindows.filter { !$0.isMinimized }
        var next: [UUID: CGWindowID] = [:]
        for (idx, slot) in slots.enumerated() where idx < visiblePool.count {
            next[slot.id] = visiblePool[idx].wid
        }
        if assignments != next {
            assignments = next
        }
    }

    private func clampSelection() {
        let validIDs = Set(slots.map(\.id))
        var nextMulti = multiSelectedSlotIDs.intersection(validIDs)
        let nextSelected: UUID?
        if let selectedSlotID, validIDs.contains(selectedSlotID) {
            nextSelected = selectedSlotID
            if nextMulti.isEmpty {
                nextMulti = [selectedSlotID]
            }
        } else {
            nextSelected = slots.first?.id
            nextMulti = nextSelected.map { [$0] } ?? []
        }
        if selectedSlotID != nextSelected {
            selectedSlotID = nextSelected
        }
        if multiSelectedSlotIDs != nextMulti {
            multiSelectedSlotIDs = nextMulti
        }
    }

    private func moveSelection(direction: StageNavDirection) {
        guard let current = selectedSlotID ?? slots.first?.id else { return }
        if let next = tree.neighborLeaf(from: current, direction: direction, in: usableFrame) {
            selectSlot(next)
        }
    }

    private func cycleSelection(forward: Bool) {
        guard !slots.isEmpty else { return }
        guard let current = selectedSlotID,
              let idx = slots.firstIndex(where: { $0.id == current }) else {
            selectSlot(slots[0].id)
            return
        }
        let nextIdx = forward
            ? (idx + 1) % slots.count
            : (idx - 1 + slots.count) % slots.count
        selectSlot(slots[nextIdx].id)
    }

    private func nudgeSelectedDivider(delta: Double) {
        guard let selectedSlotID else { return }
        guard let nextTree = tree.nudgingAdjacentDivider(for: selectedSlotID, delta: delta, in: usableFrame) else {
            return
        }
        tree = nextTree
        activeTemplateID = nil
        recomputeGeometry()
    }

    private func digitValue(forKeyCode keyCode: UInt16) -> Int? {
        switch keyCode {
        case 18: return 1
        case 19: return 2
        case 20: return 3
        case 21: return 4
        case 23: return 5
        case 22: return 6
        case 26: return 7
        case 28: return 8
        case 25: return 9
        default: return nil
        }
    }

    private func scheduleMissingSnapshots(for items: [StageWindowItem]) {
        let missing = items.filter { !$0.isMinimized && Snapshotter.shared.cache[$0.wid] == nil }.map(\.record)
        guard !missing.isEmpty else { return }
        Snapshotter.shared.precapture(missing, onlyMissing: true)
    }

    // MARK: - 聚焦窗格（当前 App 全窗平铺）

    private func prepareAppExposeSession(on screen: NSScreen) -> Bool {
        let fastSnapshot = WindowEnumerator.fastVisibleSnapshot(owning: screen)
        let screenName = screen.localizedName
        let fastWindows = buildStageWindowItems(from: fastSnapshot.groups, screenName: screenName)
        if isScreenFullscreen(screen, visibleWindows: fastWindows) {
            let text = "当前屏幕处于全屏桌面，按 ⌥F3 进入原生调度中心"
            glog("[Stage] 拦截打开聚焦窗格：全屏桌面 (\(screenName))")
            noticeWindow.show(text: text, on: screen)
            return false
        }

        sessionGeneration &+= 1
        let gen = sessionGeneration
        cancelSessionEnrichment()
        exposeHiResStore.cancelIdleClear()
        hasEntranceAnimationSettledForSnapshots = false
        sessionUsedExposeFallback = false

        onWillOpen?()
        let multiScreens = NSScreen.screens.count > 1
        let frame = resolvedUsableFrame(for: screen)
        let aspect = screen.frame.width / max(screen.frame.height, 1)
        let key = StageLayoutStore.profileKey(for: screen)

        let hasAnyCache = cachedVisibleByDisplayKey[key.id] != nil || cachedMinimizedByDisplayKey[key.id] != nil
        let alivePIDs: Set<pid_t>? = hasAnyCache ? fastSnapshot.alivePIDs : nil
        let (mergedVisible, usedExposeFallback) = mergeExposeFallbackVisibleWindows(
            fastWindows: fastWindows,
            shrunkGhostCount: fastSnapshot.shrunkGhostCount,
            forDisplayKey: key.id,
            alivePIDs: alivePIDs
        )
        let optimisticMinimized = optimisticMinimizedWindows(
            forDisplayKey: key.id,
            excludingVisible: mergedVisible,
            alivePIDs: alivePIDs
        ).map { item in
            item.screenName == nil ? item.withBounds(item.record.bounds, screenName: screenName) : item
        }
        let allCurrentScreenItems = mergedVisible + optimisticMinimized

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frontmost = NSWorkspace.shared.frontmostApplication
        let frontmostPID = (frontmost != nil && frontmost!.processIdentifier != ownPID)
            ? frontmost!.processIdentifier
            : nil

        let targetPID: pid_t?
        if let frontmostPID, allCurrentScreenItems.contains(where: { $0.pid == frontmostPID }) {
            targetPID = frontmostPID
        } else if let firstVisible = mergedVisible.first {
            targetPID = firstVisible.pid
        } else if let firstMin = optimisticMinimized.first {
            targetPID = firstMin.pid
        } else {
            targetPID = frontmostPID
        }

        let targetWindows: [StageWindowItem]
        if let targetPID {
            let matching = allCurrentScreenItems.filter { $0.pid == targetPID }
            targetWindows = matching.filter { !$0.isMinimized } + matching.filter(\.isMinimized)
        } else {
            targetWindows = []
        }

        let nextExposeAppName: String
        let nextExposeAppBundleID: String?
        if let first = targetWindows.first {
            nextExposeAppName = first.appName
            nextExposeAppBundleID = first.bundleID
        } else if let targetPID, let app = NSRunningApplication(processIdentifier: targetPID) {
            nextExposeAppName = app.localizedName ?? "当前应用"
            nextExposeAppBundleID = app.bundleIdentifier
        } else {
            nextExposeAppName = "当前应用"
            nextExposeAppBundleID = nil
        }

        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            sessionPresentationEpoch &+= 1
            if overlayMode != .appExpose {
                overlayMode = .appExpose
            }
            contextScreen = screen
            if contextScreenName != screenName {
                contextScreenName = screenName
            }
            if hasMultipleScreens != multiScreens {
                hasMultipleScreens = multiScreens
            }
            if usableFrame != frame {
                usableFrame = frame
            }
            if abs(screenAspectRatio - aspect) > 0.0001 {
                screenAspectRatio = aspect
            }
            contextProfileKey = key
            sessionUsedExposeFallback = usedExposeFallback
            exposeAppPID = targetPID
            exposeAppName = nextExposeAppName
            exposeAppBundleID = nextExposeAppBundleID
            exposeWindows = targetWindows
            exposeOtherScreenWindows = []
            exposeIncludeAllScreens = false
            exposeSelectedWID = targetWindows.first?.wid
            resetTransientInteractionState()
            prepareEntranceMorphStartState()
        }
        baselineOverlayWIDs = fastSnapshot.highLayerWIDs
        syncInteractiveOverlayVisibleFlag()
        startBackgroundExposeEnrichment(for: targetPID, on: screen, generation: gen)
        return true
    }

    private func startBackgroundExposeEnrichment(for targetPID: pid_t?, on screen: NSScreen, generation gen: UInt64) {
        let currentScreenName = screen.localizedName
        let otherScreens = NSScreen.screens.filter { $0 !== screen }
        let otherScreenNames = otherScreens.map(\.localizedName)

        sessionEnrichmentTask = Task.detached(priority: .userInitiated) { [weak self] in
            let currentRaw = WindowEnumerator.rawGroups(on: screen, includeMinimized: true)
            guard !Task.isCancelled else { return }

            var collectedOtherPairs: [(String, [AppGroup])] = []
            collectedOtherPairs.reserveCapacity(otherScreens.count)
            for (idx, otherScreen) in otherScreens.enumerated() {
                guard !Task.isCancelled else { return }
                let raw = WindowEnumerator.rawGroups(on: otherScreen, includeMinimized: true)
                collectedOtherPairs.append((otherScreenNames[idx], raw))
            }
            let otherPairs = collectedOtherPairs

            await MainActor.run { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.sessionGeneration == gen,
                      self.contextScreen === screen,
                      self.overlayMode == .appExpose,
                      (self.isInteractiveOverlayVisible || self.isVisible),
                      !self.isDismissing else { return }

                let orderedCurrent = WindowEnumerator.orderByMRU(currentRaw, on: screen)
                let allCurrentItems = self.buildStageWindowItems(from: orderedCurrent, screenName: currentScreenName)

                let resolvedPID: pid_t?
                if let targetPID, allCurrentItems.contains(where: { $0.pid == targetPID }) {
                    resolvedPID = targetPID
                } else if let targetPID {
                    let hasOther = otherPairs.contains { pair in
                        pair.1.contains { $0.pid == targetPID && !$0.windows.isEmpty }
                    }
                    resolvedPID = hasOther ? targetPID : allCurrentItems.first?.pid
                } else {
                    resolvedPID = allCurrentItems.first?.pid
                }

                let currentMatching: [StageWindowItem]
                var otherMatching: [StageWindowItem] = []
                if let resolvedPID {
                    let filtered = allCurrentItems.filter { $0.pid == resolvedPID }
                    currentMatching = filtered.filter { !$0.isMinimized } + filtered.filter(\.isMinimized)
                    var seenOther = Set(currentMatching.map(\.wid))
                    for (otherName, groups) in otherPairs {
                        let items = self.buildStageWindowItems(from: groups, screenName: otherName)
                            .filter { $0.pid == resolvedPID && seenOther.insert($0.wid).inserted }
                        otherMatching.append(contentsOf: items)
                    }
                } else {
                    currentMatching = []
                }

                self.sessionEnrichmentTask = nil
                let payload = (
                    targetPID: resolvedPID,
                    currentScreenItems: currentMatching,
                    otherScreenItems: otherMatching,
                    allCurrentScreenItems: allCurrentItems,
                    screen: screen
                )
                if self.isInteractiveSwiping || !self.hasEntranceAnimationSettledForSnapshots {
                    self.pendingExposeEnrichment = payload
                } else {
                    self.applyExposeEnrichment(payload)
                }
            }
        }
    }

    private func applyPendingExposeEnrichmentIfNeeded(on screen: NSScreen) {
        guard let payload = pendingExposeEnrichment, payload.screen === screen else { return }
        pendingExposeEnrichment = nil
        applyExposeEnrichment(payload)
    }

    private func applyExposeEnrichment(
        _ payload: (
            targetPID: pid_t?,
            currentScreenItems: [StageWindowItem],
            otherScreenItems: [StageWindowItem],
            allCurrentScreenItems: [StageWindowItem],
            screen: NSScreen
        )
    ) {
        let displayKey = StageLayoutStore.profileKey(for: payload.screen).id
        updateCachedVisible(
            from: payload.allCurrentScreenItems,
            forDisplayKey: displayKey,
            shrunkLikely: sessionUsedExposeFallback
        )
        updateCachedMinimized(from: payload.allCurrentScreenItems, forDisplayKey: displayKey)

        if let pid = payload.targetPID {
            exposeAppPID = pid
            if let first = payload.currentScreenItems.first ?? payload.otherScreenItems.first {
                exposeAppName = first.appName
                exposeAppBundleID = first.bundleID
            } else if let app = NSRunningApplication(processIdentifier: pid) {
                exposeAppName = app.localizedName ?? exposeAppName
                exposeAppBundleID = app.bundleIdentifier ?? exposeAppBundleID
            }
        }

        if exposeWindows != payload.currentScreenItems {
            exposeWindows = payload.currentScreenItems
        }
        if exposeOtherScreenWindows != payload.otherScreenItems {
            exposeOtherScreenWindows = payload.otherScreenItems
        }
        clampExposeSelection()

        if hasEntranceAnimationSettledForSnapshots {
            scheduleExposeSnapshots(for: displayedExposeWindows)
        }
    }

    private func scheduleExposeSnapshots(for items: [StageWindowItem]) {
        let visibleRecords = items.filter { !$0.isMinimized }.map(\.record)
        guard !visibleRecords.isEmpty else { return }

        // 先对尚无有效高清现图（缺图 / 窗口尺寸变化 / 超过 2.5s）且不在拍摄途中的窗口发起 Retina 现拍
        // （1–2 窗上限 1800px，3–4 窗 1400px，5+ 窗 1000px），避免复用切换器低分辨率旧缓存或中途重复抓图。
        let pendingHiRes = visibleRecords.filter {
            exposeHiResStore.needsRefresh(for: $0.wid, windowSize: $0.bounds.size)
                && !exposeHiResInFlightWIDs.contains($0.wid)
        }
        guard !pendingHiRes.isEmpty else { return }

        let gen = sessionGeneration
        let backingScale = contextScreen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let totalCount = max(displayedExposeWindows.count, visibleRecords.count)
        let maxLongSide: CGFloat = totalCount <= 2 ? 1800 : (totalCount <= 4 ? 1400 : 1000)

        let windowSizesByWID = Dictionary(uniqueKeysWithValues: pendingHiRes.map { ($0.wid, $0.bounds.size) })
        let pendingWIDs = Set(pendingHiRes.map(\.wid))
        exposeHiResInFlightWIDs.formUnion(pendingWIDs)

        let innerTask = Snapshotter.shared.captureHiResBatch(
            pendingHiRes,
            backingScale: backingScale,
            maxLongSidePx: maxLongSide
        ) { [weak self] wid, image in
            guard let self, self.sessionGeneration == gen else { return }
            self.exposeHiResInFlightWIDs.remove(wid)
            guard self.overlayMode == .appExpose,
                  !self.isDismissing else { return }
            let capturedSize = windowSizesByWID[wid] ?? image.size
            self.exposeHiResStore.set(image, for: wid, windowSize: capturedSize)
        }
        let cleanupTask = Task { @MainActor [weak self] in
            await innerTask.value
            guard let self, self.sessionGeneration == gen else { return }
            self.exposeHiResInFlightWIDs.subtract(pendingWIDs)
        }
        exposeHiResTasks.append(innerTask)
        exposeHiResTasks.append(cleanupTask)
    }

    func selectExposeWindow(_ wid: CGWindowID) {
        guard displayedExposeWindows.contains(where: { $0.wid == wid }) else { return }
        exposeSelectedWID = wid
    }

    func focusExposeWindow(_ wid: CGWindowID) {
        guard let item = displayedExposeWindows.first(where: { $0.wid == wid }) else { return }
        focusWindowAndDismiss(item)
    }

    private func focusWindowAndDismiss(_ item: StageWindowItem) {
        guard isVisible else { return }
        let wid = item.wid
        let targetScreen = contextScreen
        dismiss()

        let willCommit = onWillCommitWindows
        let didCommit = onDidCommitWindows
        Task { @MainActor [weak self] in
            willCommit?([wid])
            defer { didCommit?([wid]) }
            if item.isMinimized {
                let restored = await WindowFocuser.unminimizeBatch([item.record])
                if !restored.isEmpty {
                    if let targetScreen {
                        let key = StageLayoutStore.profileKey(for: targetScreen).id
                        self?.removeCachedMinimized(wids: [wid], forDisplayKey: key)
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                let activeRecord = WindowRecord(
                    wid: item.record.wid,
                    pid: item.record.pid,
                    ownerName: item.record.ownerName,
                    title: item.record.title,
                    bounds: item.record.bounds,
                    isMinimized: false
                )
                WindowFocuser.focus(window: activeRecord)
            } else {
                WindowFocuser.focus(window: item.record)
            }
        }
    }

    func closeExposeWindow(_ wid: CGWindowID) {
        guard let item = displayedExposeWindows.first(where: { $0.wid == wid }) else { return }
        let displayed = displayedExposeWindows
        let prevIndex = displayed.firstIndex(where: { $0.wid == wid })

        WindowFocuser.close(window: item.record)
        performHaptic(.alignment)

        exposeWindows.removeAll { $0.wid == wid }
        exposeOtherScreenWindows.removeAll { $0.wid == wid }
        poolWindows.removeAll { $0.wid == wid }
        exposeHiResStore.remove(wid)
        if let screen = contextScreen {
            let key = StageLayoutStore.profileKey(for: screen).id
            removeCachedMinimized(wids: [wid], forDisplayKey: key)
        }

        let remaining = displayedExposeWindows
        if remaining.isEmpty {
            dismiss()
            return
        }
        if let prevIndex {
            let nextIndex = min(prevIndex, remaining.count - 1)
            exposeSelectedWID = remaining[nextIndex].wid
        } else {
            exposeSelectedWID = remaining.first?.wid
        }
    }

    func toggleMinimizeExposeWindow(_ wid: CGWindowID) {
        guard let item = displayedExposeWindows.first(where: { $0.wid == wid }) else { return }
        let targetMinimized = !item.isMinimized
        updateExposeItem(wid) { $0.withMinimized(targetMinimized) }
        if let screen = contextScreen {
            let key = StageLayoutStore.profileKey(for: screen).id
            if targetMinimized {
                mergeCachedMinimized([item.withMinimized(true)], forDisplayKey: key)
            } else {
                removeCachedMinimized(wids: [wid], forDisplayKey: key)
            }
        }
        performHaptic(.alignment)

        let gen = sessionGeneration
        let willCommit = onWillCommitWindows
        let didCommit = onDidCommitWindows
        Task { @MainActor [weak self] in
            willCommit?([wid])
            defer { didCommit?([wid]) }
            let changed: Set<CGWindowID>
            if targetMinimized {
                changed = await WindowFocuser.minimizeBatch([item.record])
            } else {
                changed = await WindowFocuser.unminimizeBatch([item.record])
            }
            guard let self else { return }
            if changed.isEmpty {
                // 回滚乐观状态
                self.updateExposeItem(wid) { $0.withMinimized(!targetMinimized) }
                if let screen = self.contextScreen {
                    let key = StageLayoutStore.profileKey(for: screen).id
                    if targetMinimized {
                        self.removeCachedMinimized(wids: [wid], forDisplayKey: key)
                    } else {
                        self.mergeCachedMinimized([item.withMinimized(true)], forDisplayKey: key)
                    }
                }
                self.showBanner("该窗口暂不支持\(targetMinimized ? "最小化" : "还原")", isWarning: true)
            } else if !targetMinimized {
                try? await Task.sleep(nanoseconds: 80_000_000)
                let restoredItem = item.withMinimized(false)
                Snapshotter.shared.precapture([restoredItem.record], force: false)
                guard self.sessionGeneration == gen,
                      self.overlayMode == .appExpose,
                      !self.isDismissing else { return }
                self.scheduleExposeSnapshots(for: [restoredItem])
            }
        }
    }

    func moveExposeWindowToNextScreen(_ wid: CGWindowID) {
        let screens = NSScreen.screens
        guard screens.count > 1,
              let item = displayedExposeWindows.first(where: { $0.wid == wid }) else { return }

        let center = CGPoint(x: item.record.bounds.midX, y: item.record.bounds.midY)
        let sourceScreen: NSScreen
        if let hit = screens.first(where: { WindowEnumerator.quartzFrame(of: $0).contains(center) }) {
            sourceScreen = hit
        } else if let name = item.screenName, let matched = screens.first(where: { $0.localizedName == name }) {
            sourceScreen = matched
        } else {
            sourceScreen = contextScreen ?? screens[0]
        }

        guard let targetScreen = screens.first(where: { $0 !== sourceScreen }) else { return }
        let sourceVisible = resolvedUsableFrame(for: sourceScreen)
        let targetVisible = resolvedUsableFrame(for: targetScreen)
        let planned = ScreenMovePolicy.planFrame(
            current: item.record.bounds,
            source: sourceVisible,
            target: targetVisible
        )

        let movedItem = item.withBounds(planned.frame, screenName: targetScreen.localizedName, isMinimized: false)
        let movingToContext = (contextScreen != nil && targetScreen === contextScreen)
        if movingToContext {
            exposeOtherScreenWindows.removeAll { $0.wid == wid }
            if !exposeWindows.contains(where: { $0.wid == wid }) {
                exposeWindows.insert(movedItem, at: 0)
            } else {
                updateExposeItem(wid) { _ in movedItem }
            }
        } else {
            exposeWindows.removeAll { $0.wid == wid }
            exposeOtherScreenWindows.removeAll { $0.wid == wid }
            exposeOtherScreenWindows.append(movedItem)
        }
        clampExposeSelection()
        performHaptic(.alignment)

        let screenLabel: String
        if screens.count == 2 {
            screenLabel = targetScreen === NSScreen.main ? "主屏" : "副屏"
        } else {
            screenLabel = targetScreen.localizedName
        }
        showBanner("已移至\(screenLabel)", isWarning: false)

        let willCommit = onWillCommitWindows
        let didCommit = onDidCommitWindows
        Task { @MainActor [weak self] in
            willCommit?([wid])
            defer { didCommit?([wid]) }
            if item.isMinimized {
                _ = await WindowFocuser.unminimizeBatch([item.record])
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            let record = WindowRecord(
                wid: item.record.wid,
                pid: item.record.pid,
                ownerName: item.record.ownerName,
                title: item.record.title,
                bounds: item.record.bounds,
                isMinimized: false
            )
            let req = WindowFocuser.WindowMoveRequest(
                window: record,
                planned: planned,
                targetVisible: targetVisible,
                overflowRule: .keepLeft
            )
            let achieved = await WindowFocuser.moveBatchWithAchievedFrames(
                pid: item.pid,
                requests: [req],
                settleDelayMs: 60
            )
            if let finalRect = achieved[wid] {
                self?.updateExposeItem(wid) {
                    $0.withBounds(finalRect, screenName: targetScreen.localizedName, isMinimized: false)
                }
            }
        }
    }

    func autoTileExposeWindows() {
        guard canAutoTileExposeWindows else { return }
        let frame = usableFrame
        let ordered = exposeWindows.filter { !$0.isMinimized } + exposeWindows.filter(\.isMinimized)
        guard ordered.count >= 2 else { return }

        let tileTree: StageSplitTree
        if ordered.count == 2 {
            tileTree = StageBuiltInPresets.regular5050.tree
        } else if ordered.count == 3 {
            tileTree = StageBuiltInPresets.regularThreeEqual.tree
        } else {
            tileTree = StageBuiltInPresets.regularQuadGrid.tree
        }

        let gap = gapPreset.points
        let targetSlots = tileTree.flatten(in: frame, gap: gap)
        var slotAssignments: [UUID: StageWindowItem] = [:]
        for (idx, slot) in targetSlots.enumerated() where idx < ordered.count {
            slotAssignments[slot.id] = ordered[idx]
        }
        guard !slotAssignments.isEmpty else { return }

        isApplying = true
        let willCommit = onWillCommitWindows
        let didCommit = onDidCommitWindows
        dismiss(fastForCommit: true)

        Task { @MainActor [weak self] in
            defer { self?.isApplying = false }
            _ = await StageLayoutExecutor.applyLayout(
                tree: tileTree,
                gap: gap,
                slotAssignments: slotAssignments,
                usableFrame: frame,
                focusClearItems: [],
                onWillCommit: willCommit,
                onDidCommit: didCommit
            )
        }
    }

    /// 撑满当前应用所有可见窗口；「全部屏」模式下各窗就地撑满各自所在屏幕。
    func fillAllExposeWindows() {
        guard !isApplying else { return }
        guard let screen = contextScreen ?? currentCursorScreen() else { return }
        let appName = exposeAppName
        let visibleItems = displayedExposeWindows.filter { !$0.isMinimized }
        guard !visibleItems.isEmpty else {
            showBanner("当前应用暂无可撑满的可见窗口", isWarning: false)
            return
        }

        let targets: [(item: StageWindowItem, targetUsableFrame: CGRect, displayKey: String)] = visibleItems.map { item in
            let owningScreen = resolveOwningScreen(for: item, fallback: screen)
            let displayKey = StageLayoutStore.profileKey(for: owningScreen).id
            return (item: item, targetUsableFrame: resolvedUsableFrame(for: owningScreen), displayKey: displayKey)
        }
        guard !targets.allSatisfy({ StagePolicy.isFrameFilled($0.item.record.bounds, in: $0.targetUsableFrame) }) else {
            showBanner(visibleItems.count == 1 ? "该窗口已撑满屏幕" : "当前应用窗口均已撑满", isWarning: false)
            return
        }

        let bannerFrame = resolvedUsableFrame(for: screen)
        let focusWID: CGWindowID? = visibleItems.count == 1 ? visibleItems[0].wid : nil
        let screenGen = screenConfigGeneration
        isApplying = true
        performHaptic(.alignment)
        dismiss(fastForCommit: true)

        let willCommit = onWillCommitWindows
        let didCommit = onDidCommitWindows
        Task { @MainActor [weak self] in
            let result = await StageLayoutExecutor.fillWindows(
                targets: targets,
                focusWindowID: focusWID,
                onWillCommit: willCommit,
                onDidCommit: didCommit
            )
            guard let self else { return }
            self.isApplying = false
            guard self.screenConfigGeneration == screenGen else { return }
            if !result.undoEntries.isEmpty {
                self.presentUndoBanner(
                    payload: .restoreFrames(result.undoEntries),
                    kind: .fillScreen(scopeLabel: appName.isEmpty ? nil : appName),
                    on: screen,
                    usableFrameQuartz: bannerFrame,
                    associatedDisplayKeys: Set(result.undoEntries.map(\.displayKey))
                )
            } else if result.alreadyFullCount > 0 && result.skippedCount == 0 {
                self.noticeWindow.show(
                    text: visibleItems.count == 1 ? "该窗口已撑满屏幕" : "当前应用窗口均已撑满",
                    on: screen
                )
            } else if result.alreadyFullCount > 0 {
                self.noticeWindow.show(
                    text: "其余窗口均已撑满，\(result.skippedCount) 扇已跳过",
                    on: screen
                )
            } else {
                self.noticeWindow.show(text: "没有可调整尺寸的窗口", on: screen)
            }
        }
    }

    /// 单窗撑满并聚焦（支持已最小化窗口自动还原后撑满）。
    func fillAndFocusExposeWindow(_ wid: CGWindowID) {
        guard !isApplying else { return }
        guard let item = displayedExposeWindows.first(where: { $0.wid == wid }) else { return }
        guard let screen = contextScreen ?? currentCursorScreen() else { return }

        let owningScreen = resolveOwningScreen(for: item, fallback: screen)
        let owningDisplayKey = StageLayoutStore.profileKey(for: owningScreen).id
        let targetFrame = resolvedUsableFrame(for: owningScreen)
        let label = item.appName
        let wasMinimized = item.isMinimized
        let screenGen = screenConfigGeneration

        isApplying = true
        performHaptic(.alignment)
        dismiss(fastForCommit: true)

        let willCommit = onWillCommitWindows
        let didCommit = onDidCommitWindows
        Task { @MainActor [weak self] in
            let result = await StageLayoutExecutor.fillWindows(
                targets: [(item: item, targetUsableFrame: targetFrame, displayKey: owningDisplayKey)],
                focusWindowID: wid,
                onWillCommit: willCommit,
                onDidCommit: didCommit
            )
            guard let self else { return }
            self.isApplying = false
            guard self.screenConfigGeneration == screenGen else { return }
            if wasMinimized && (result.filledCount > 0 || result.alreadyFullCount > 0 || result.unminimizedCount > 0) {
                let key = StageLayoutStore.profileKey(for: owningScreen).id
                self.removeCachedMinimized(wids: [wid], forDisplayKey: key)
            }
            if !result.undoEntries.isEmpty {
                self.presentUndoBanner(
                    payload: .restoreFrames(result.undoEntries),
                    kind: .fillScreen(scopeLabel: label),
                    on: owningScreen,
                    usableFrameQuartz: targetFrame,
                    associatedDisplayKeys: Set(result.undoEntries.map(\.displayKey))
                )
            } else if result.skippedCount > 0 && result.alreadyFullCount == 0 && result.unminimizedCount == 0 {
                self.noticeWindow.show(text: "该窗口无法撑满或已变化", on: owningScreen)
            }
        }
    }

    func restoreAllExposeMinimizedWindows() {
        let targets = (exposeIncludeAllScreens ? displayedExposeWindows : exposeWindows).filter(\.isMinimized)
        guard !targets.isEmpty else { return }
        let targetWIDs = Set(targets.map(\.wid))

        exposeWindows = exposeWindows.map { targetWIDs.contains($0.wid) ? $0.withMinimized(false) : $0 }
        exposeOtherScreenWindows = exposeOtherScreenWindows.map { targetWIDs.contains($0.wid) ? $0.withMinimized(false) : $0 }
        if let screen = contextScreen {
            let key = StageLayoutStore.profileKey(for: screen).id
            removeCachedMinimized(wids: targetWIDs, forDisplayKey: key)
        }
        performHaptic(.alignment)

        let records = targets.map(\.record)
        let willCommit = onWillCommitWindows
        let didCommit = onDidCommitWindows
        Task { @MainActor in
            willCommit?(targetWIDs)
            defer { didCommit?(targetWIDs) }
            let restored = await WindowFocuser.unminimizeBatch(records)
            if !restored.isEmpty {
                try? await Task.sleep(nanoseconds: 80_000_000)
                let refreshed = targets.filter { restored.contains($0.wid) }.map { $0.withMinimized(false).record }
                Snapshotter.shared.precapture(refreshed, force: false)
            }
        }
    }

    func toggleExposeAllScreens() {
        guard !exposeOtherScreenWindows.isEmpty || exposeIncludeAllScreens else { return }
        exposeIncludeAllScreens.toggle()
        clampExposeSelection()
        if exposeIncludeAllScreens {
            scheduleExposeSnapshots(for: displayedExposeWindows)
        }
    }

    func switchExposeToWorkbench() {
        guard let screen = contextScreen else { return }
        let gen = sessionGeneration &+ 1
        sessionGeneration = gen
        cancelSessionEnrichment()

        let appWindowsOrdered = exposeWindows.filter { !$0.isMinimized } + exposeWindows.filter(\.isMinimized)
        let aspect = screen.frame.width / max(screen.frame.height, 1)
        let key = StageLayoutStore.profileKey(for: screen)
        contextProfileKey = key

        let nextBuiltIn = StageBuiltInPresets.presets(forAspectRatio: Double(aspect))
        builtInTemplates = nextBuiltIn
        let nextCustom = store.customTemplates(for: key)
        customTemplates = nextCustom
        let allTemplates = nextBuiltIn + nextCustom

        let chosenTemplate: StageLayoutTemplate
        if appWindowsOrdered.count == 2 {
            chosenTemplate = allTemplates.first(where: { $0.tree.leafIDs.count == 2 })
                ?? StageBuiltInPresets.regular5050
        } else if appWindowsOrdered.count == 3 {
            chosenTemplate = allTemplates.first(where: { $0.tree.leafIDs.count == 3 })
                ?? StageBuiltInPresets.regularThreeEqual
        } else if appWindowsOrdered.count >= 4 {
            chosenTemplate = allTemplates.first(where: { $0.tree.leafIDs.count == 4 })
                ?? StageBuiltInPresets.regularQuadGrid
        } else if let lastID = store.lastSelectedID(for: key),
                  let matched = allTemplates.first(where: { $0.id == lastID }) {
            chosenTemplate = matched
        } else {
            chosenTemplate = StageBuiltInPresets.defaultPreset(forAspectRatio: Double(aspect))
        }

        let cachedVisible = cachedVisibleByDisplayKey[key.id]?.items ?? []
        let cachedMin = cachedMinimizedByDisplayKey[key.id]?.items ?? []
        var mergedPool: [StageWindowItem] = []
        var seen = Set<CGWindowID>()
        for item in appWindowsOrdered + cachedVisible + cachedMin where seen.insert(item.wid).inserted {
            mergedPool.append(item)
        }
        poolWindows = mergedPool

        activeTemplateID = chosenTemplate.id
        gapPreset = chosenTemplate.gapOverride ?? StagePolicy.gapPreset()
        tree = chosenTemplate.tree
        recomputeGeometry()

        if appWindowsOrdered.count >= 2 {
            var nextAssignments: [UUID: CGWindowID] = [:]
            for (idx, slot) in slots.enumerated() where idx < appWindowsOrdered.count {
                nextAssignments[slot.id] = appWindowsOrdered[idx].wid
            }
            assignments = nextAssignments
        } else {
            autoAssignVisibleWindows()
        }
        clampSelection()
        resetTransientInteractionState()
        clearExposeState()
        overlayMode = .workbench
        hasEntranceAnimationSettledForSnapshots = true
        isFadeInCompletedForSession = true
        isEntranceMorphCompletedForSession = true
        entranceAnimator.setSettled(true, animated: !MotionPolicy.reduced)
        startBackgroundSessionEnrichment(for: screen, generation: gen)
    }

    private func handleAppExposeKey(
        keyCode: UInt16,
        hasCommand: Bool,
        hasControl: Bool,
        hasOption: Bool,
        hasShift: Bool
    ) -> Bool {
        // ⌘W: 关窗
        if keyCode == 13 && hasCommand && !hasControl && !hasOption && !hasShift {
            if let selected = exposeSelectedWID ?? displayedExposeWindows.first?.wid {
                closeExposeWindow(selected)
                return true
            }
            return false
        }
        // ⌘M: 最小化 / 还原
        if keyCode == 46 && hasCommand && !hasControl && !hasOption && !hasShift {
            if let selected = exposeSelectedWID ?? displayedExposeWindows.first?.wid {
                toggleMinimizeExposeWindow(selected)
                return true
            }
            return false
        }
        // ⌘⇧M: 移至另一屏
        if keyCode == 46 && hasCommand && hasShift && !hasControl && !hasOption {
            if let selected = exposeSelectedWID ?? displayedExposeWindows.first?.wid {
                moveExposeWindowToNextScreen(selected)
                return true
            }
            return false
        }
        // ⌘T: 一键并排 / 三列 / 四宫格
        if keyCode == 17 && hasCommand && !hasControl && !hasOption && !hasShift {
            if canAutoTileExposeWindows {
                autoTileExposeWindows()
                return true
            }
            return false
        }
        // ⌘F: 撑满当前应用窗口
        if keyCode == 3 && hasCommand && !hasControl && !hasOption && !hasShift {
            if canFillExposeWindows {
                fillAllExposeWindows()
                return true
            }
            return false
        }
        // ⌘⇧F: 撑满并聚焦选中窗口
        if keyCode == 3 && hasCommand && hasShift && !hasControl && !hasOption {
            if let selected = exposeSelectedWID ?? displayedExposeWindows.first?.wid {
                fillAndFocusExposeWindow(selected)
                return true
            }
            return false
        }

        guard !hasCommand && !hasControl && !hasOption else { return false }

        let displayed = displayedExposeWindows
        let columns = exposeGridColumnCount(for: displayed.count)

        switch keyCode {
        case 123: // ←
            moveExposeSelection(delta: -1)
            return true
        case 124: // →
            moveExposeSelection(delta: 1)
            return true
        case 126: // ↑
            moveExposeSelection(delta: -columns)
            return true
        case 125: // ↓
            moveExposeSelection(delta: columns)
            return true
        case 48: // Tab / ⇧Tab
            cycleExposeSelection(forward: !hasShift)
            return true
        case 36, 76, 49: // Return / Keypad Enter / Space
            if let selected = exposeSelectedWID ?? displayed.first?.wid {
                focusExposeWindow(selected)
                return true
            }
            return false
        default:
            if let digit = digitValue(forKeyCode: keyCode) {
                let idx = digit - 1
                if displayed.indices.contains(idx) {
                    focusExposeWindow(displayed[idx].wid)
                    return true
                }
            }
            return false
        }
    }

    private func moveExposeSelection(delta: Int) {
        let displayed = displayedExposeWindows
        guard !displayed.isEmpty else { return }
        let currentIdx = exposeSelectedWID.flatMap { sel in displayed.firstIndex(where: { $0.wid == sel }) } ?? 0
        let nextIdx = max(0, min(displayed.count - 1, currentIdx + delta))
        exposeSelectedWID = displayed[nextIdx].wid
    }

    private func cycleExposeSelection(forward: Bool) {
        let displayed = displayedExposeWindows
        guard !displayed.isEmpty else { return }
        guard let current = exposeSelectedWID,
              let idx = displayed.firstIndex(where: { $0.wid == current }) else {
            exposeSelectedWID = displayed[0].wid
            return
        }
        let nextIdx = forward
            ? (idx + 1) % displayed.count
            : (idx - 1 + displayed.count) % displayed.count
        exposeSelectedWID = displayed[nextIdx].wid
    }

    private func clampExposeSelection() {
        let displayed = displayedExposeWindows
        if let sel = exposeSelectedWID, displayed.contains(where: { $0.wid == sel }) {
            return
        }
        exposeSelectedWID = displayed.first?.wid
    }

    private func updateExposeItem(_ wid: CGWindowID, transform: (StageWindowItem) -> StageWindowItem) {
        if let idx = exposeWindows.firstIndex(where: { $0.wid == wid }) {
            exposeWindows[idx] = transform(exposeWindows[idx])
        }
        if let idx = exposeOtherScreenWindows.firstIndex(where: { $0.wid == wid }) {
            exposeOtherScreenWindows[idx] = transform(exposeOtherScreenWindows[idx])
        }
    }

    private func clearExposeState(clearHiResCache: Bool = false) {
        cancelExposeHiResTasks()
        if clearHiResCache {
            exposeHiResStore.clear()
        } else {
            exposeHiResStore.scheduleIdleClear(after: 30.0)
        }
        if exposeAppPID != nil { exposeAppPID = nil }
        if !exposeAppName.isEmpty { exposeAppName = "" }
        if exposeAppBundleID != nil { exposeAppBundleID = nil }
        if !exposeWindows.isEmpty { exposeWindows = [] }
        if !exposeOtherScreenWindows.isEmpty { exposeOtherScreenWindows = [] }
        if exposeIncludeAllScreens { exposeIncludeAllScreens = false }
        if exposeSelectedWID != nil { exposeSelectedWID = nil }
        pendingExposeEnrichment = nil
    }

    private func ensureOverlayWindow() -> StageOverlayWindow {
        if let overlayWindow {
            return overlayWindow
        }
        let window = StageOverlayWindow(controller: self)
        window.onKeyDown = { [weak self] event in
            self?.handleKeyCommand(event) ?? false
        }
        window.onCancelOperation = { [weak self] in
            guard let self else { return }
            if self.isShowingSavePrompt {
                self.cancelSaveTemplatePrompt()
            } else if self.renamingTemplateID != nil {
                self.cancelTemplateRename()
            } else {
                self.dismiss()
            }
        }
        window.onMissionControlEscape = { [weak self] in
            self?.triggerNativeMissionControlEscape()
        }
        overlayWindow = window
        return window
    }

    private func ensureFlyInWindow() -> StageFlyInOverlayWindow {
        if let flyInOverlayWindow {
            return flyInOverlayWindow
        }
        let window = StageFlyInOverlayWindow()
        flyInOverlayWindow = window
        return window
    }

    private func ensureUndoToastWindow() -> StageUndoToastWindow {
        if let undoToastWindow {
            return undoToastWindow
        }
        let window = StageUndoToastWindow(
            onUndo: { [weak self] in self?.undoFocusClear() },
            onDismiss: { [weak self] in self?.dismissUndoBanner() }
        )
        undoToastWindow = window
        return window
    }

    private func presentUndoBanner(
        payload: StageUndoPayload,
        kind: StageUndoKind,
        on screen: NSScreen,
        usableFrameQuartz: CGRect,
        associatedDisplayKeys: Set<String> = []
    ) {
        undoDismissTask?.cancel()
        let bannerKey = StageLayoutStore.profileKey(for: screen).id
        let allKeys = associatedDisplayKeys.union([bannerKey])
        let batch = StageUndoBatch(id: UUID(), displayKeys: allKeys, payload: payload)
        for key in allKeys {
            undoBatchByDisplayKey[key] = batch
        }
        activeUndoBatchID = batch.id
        activeUndoDisplayKey = bannerKey
        let state = StageUndoBannerState(
            kind: kind,
            count: payload.count,
            shortcutDisplay: TriggerConfig.loadStageUndoClear().display
        )
        undoBanner = state
        let toast = ensureUndoToastWindow()
        toast.present(state: state, glassEpoch: glassEpoch, on: screen, usableFrameQuartz: usableFrameQuartz)

        undoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.dismissUndoBanner()
        }
    }

    private func showBanner(_ text: String, isWarning: Bool) {
        bannerDismissTask?.cancel()
        bannerMessage = StageBannerMessage(text: text, isWarning: isWarning)
        bannerDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.bannerMessage = nil
        }
    }

    private func handleScreenParametersChanged() {
        sessionGeneration &+= 1
        screenConfigGeneration &+= 1
        cancelSessionEnrichment()
        hasMultipleScreens = NSScreen.screens.count > 1
        flyInOverlayWindow?.cancel()
        isCommittingFlyIn = false
        blockedSwipeMode = nil
        undoBatchByDisplayKey.removeAll()
        activeUndoBatchID = nil
        cachedVisibleByDisplayKey.removeAll()
        cachedMinimizedByDisplayKey.removeAll()
        dismissUndoBanner()
        if isInteractiveOverlayVisible || contextScreen != nil || overlayWindow?.isVisible == true {
            dismiss()
        }
    }

    // MARK: - 触感反馈

    private func performHaptic(_ pattern: NSHapticFeedbackManager.FeedbackPattern) {
        guard HapticPolicy.enabled else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }

    private func performSnapHapticIfNeeded() {
        guard HapticPolicy.enabled else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastSnapHapticAt >= 0.12 else { return }
        lastSnapHapticAt = now
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    private func performLimitHapticIfNeeded(hitLimit: Bool) {
        guard hitLimit else {
            wasAtDividerLimit = false
            return
        }
        guard !wasAtDividerLimit else { return }
        wasAtDividerLimit = true

        guard HapticPolicy.enabled else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastLimitHapticAt >= 0.25 else { return }
        lastLimitHapticAt = now
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }
}
