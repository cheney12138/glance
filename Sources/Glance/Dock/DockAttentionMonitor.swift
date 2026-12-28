import AppKit
import ApplicationServices
import CoreGraphics
import GlanceCore

@_silgen_name("_AXUIElementGetWindow") @discardableResult
private func _AXUIElementGetWindow(
    _ element: AXUIElement,
    _ wid: UnsafeMutablePointer<CGWindowID>
) -> AXError

/// Dock 应用活跃/介入提醒采集器（ADR-0018 独立于 Panel / Trigger / Settings）：
/// - 信号 1（即时零轮询）：未运行常规应用启动中（`willLaunch` → `didLaunch`，严格过滤已运行应用的子进程与当前前台应用）；
/// - 信号 2（后台弹窗 / 活跃介入探测）：每 1s 轻量比对在屏 `CGWindowList`，专门捕捉后台非前台应用新弹出的
///   模态确认框（如重启时 IDEA 确认退出弹窗、`NSAlert`、`AXDialog`/`AXSheet`），或
///   后台应用 0 窗弹出 / 换窗为登录确认窗（如手机端退出 Mac 微信登录）；
/// - 衰减交由 `GlanceCore.DockAttentionTracker` 纯状态机：轻唤期 1.8s 后自动转为静驻态（彻底停止动画），
///   切回目标应用即刻清零，空闲时衰减定时器自动卸载（0Hz）。
@MainActor
final class DockAttentionMonitor {
    private static let pollInterval: TimeInterval = 2.0
    private static let decayTickInterval: TimeInterval = 0.35
    private nonisolated static let appAXTimeout: Float = 0.12
    /// 刚从某应用切走后的宽限期（秒），防切走瞬间还没关/开完的窗口误判成后台弹窗。
    private nonisolated static let recentActiveGraceSeconds: TimeInterval = 3.0
    /// 切桌面（Space）/ 唤醒 / 换屏后的静默重基线窗口（秒），防止环境切换把存量窗口当成新弹窗。
    private static let spaceResyncGraceSeconds: TimeInterval = 1.5

    /// 状态变更回调：`states`（轻唤/静驻字典）、`badges`（保留为空，不污染极简图标）、`newlyPulsed`（本次新触发轻唤的 bundleID）。
    var onStateChanged: ((_ states: [String: DockAppAttention], _ badges: [String: String], _ newlyPulsed: [String]) -> Void)?

    private let pollQueue = DispatchQueue(label: "glance.dock.attention", qos: .utility)
    private var tracker = DockAttentionTracker()
    private var running = false
    private var pausedForSleep = false
    private var pollInFlight = false
    private var launchWindowCheckInFlight = false
    private var pollTimer: Timer?
    private var decayTimer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []

    /// 最近一次处于前台的时间（按 bundleID），防刚切走就误判。
    private var lastActiveAtByBundleID: [String: CFAbsoluteTime] = [:]
    private var lastSpaceChangeAt: CFAbsoluteTime = 0
    private var needsWindowBaselineResync = true

    /// 正在启动中的应用真实 PID 与 `didFinishLaunching` 到达时刻，用于等到首窗出现后再收口 `.launching`。
    private var launchedPIDByBundleID: [String: pid_t] = [:]
    private var didFinishLaunchingAtByBundleID: [String: CFAbsoluteTime] = [:]

    /// 后台窗口基线（仅在 `pollQueue` 上读写）：`bundleID -> 上一轮可见普通/模态 wid 集合`。
    private nonisolated(unsafe) var knownWindowIDsByBundleID: [String: Set<CGWindowID>] = [:]
    /// 触发后台弹窗提醒的具体窗口 ID（仅在 `pollQueue` 上读写）：弹窗全部关闭后自动收口提醒。
    private nonisolated(unsafe) var attentionTriggerWindowIDsByBundleID: [String: Set<CGWindowID>] = [:]
    /// 上一轮在屏候选窗指纹（仅在 `pollQueue` 上读写）：窗口集合完全没变时直接短路，避免每秒全量枚举 `runningApplications` 与跨 Space IPC。
    private nonisolated(unsafe) var lastRawWindowSignature: Set<UInt64>?
    private nonisolated(unsafe) var windowBaselinePrimed = false

    var states: [String: DockAppAttention] { tracker.states }
    var badges: [String: String] { [:] }
    var hasQuietHold: Bool { tracker.hasQuietHold }
    var mostRecentQuietHoldBundleID: String? { tracker.mostRecentQuietHoldBundleID }
    var activePeekCandidateBundleID: String? { tracker.activePeekCandidateBundleID }

    func pid(forLaunchingBundleID bundleID: String) -> pid_t? {
        launchedPIDByBundleID[bundleID]
    }

    deinit {
        pollTimer?.invalidate()
        decayTimer?.invalidate()
        for token in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        for token in appObservers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func start() {
        guard !running else { return }
        running = true
        pausedForSleep = false
        needsWindowBaselineResync = true
        if let frontBid = NSWorkspace.shared.frontmostApplication?.bundleIdentifier {
            lastActiveAtByBundleID[frontBid] = CFAbsoluteTimeGetCurrent()
        }
        installWorkspaceObservers()
        startPolling()
        pollSignalsNow()
    }

    func stop() {
        guard running else { return }
        running = false
        pausedForSleep = false
        launchWindowCheckInFlight = false
        pollTimer?.invalidate()
        pollTimer = nil
        decayTimer?.invalidate()
        decayTimer = nil
        for token in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()
        for token in appObservers {
            NotificationCenter.default.removeObserver(token)
        }
        appObservers.removeAll()
        lastActiveAtByBundleID.removeAll()
        launchedPIDByBundleID.removeAll()
        didFinishLaunchingAtByBundleID.removeAll()
        needsWindowBaselineResync = true
        pollQueue.async { [weak self] in
            self?.knownWindowIDsByBundleID.removeAll()
            self?.attentionTriggerWindowIDsByBundleID.removeAll()
            self?.lastRawWindowSignature = nil
            self?.windowBaselinePrimed = false
        }
        let hadState = !tracker.states.isEmpty
        tracker = DockAttentionTracker()
        if hadState {
            onStateChanged?([:], [:], [])
        }
    }

    /// 用户在 Glance Dock 点击未启动图标时 0ms 同步标记启动中，不等异步 `willLaunchApplicationNotification`。
    func notifyUserLaunched(bundleID: String) {
        guard running,
              !bundleID.isEmpty,
              !bundleID.hasPrefix("/"),
              bundleID != Bundle.main.bundleIdentifier else { return }
        didFinishLaunchingAtByBundleID.removeValue(forKey: bundleID)
        if tracker.states[bundleID]?.kind == .launching {
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        if tracker.noteLaunching(bundleID: bundleID, now: now) {
            glog("[Dock提醒] 主动触发启动中动效: \(bundleID)")
            syncDecayTimer()
            onStateChanged?(tracker.states, [:], [bundleID])
        }
    }

    func dismiss(bundleID: String) {
        launchedPIDByBundleID.removeValue(forKey: bundleID)
        didFinishLaunchingAtByBundleID.removeValue(forKey: bundleID)
        pollQueue.async { [weak self] in
            self?.attentionTriggerWindowIDsByBundleID.removeValue(forKey: bundleID)
        }
        guard tracker.states[bundleID] != nil else { return }
        tracker.dismiss(bundleID: bundleID)
        syncDecayTimer()
        onStateChanged?(tracker.states, [:], [])
    }

    // MARK: - Workspace 通知（零轮询）

    private func installWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let ownBundleID = Bundle.main.bundleIdentifier

        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.willLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.activationPolicy == .regular,
                      let bid = app.bundleIdentifier,
                      bid != ownBundleID else { return }
                if AutomatedAppFilter.isAutomatedApp(app) {
                    glog("[Dock提醒] 忽略自动化/无头应用启动: \(bid) (pid=\(app.processIdentifier))")
                    return
                }
                let launchedPID = app.processIdentifier
                Task { @MainActor [weak self] in
                    self?.handleWillLaunch(bundleID: bid, launchedPID: launchedPID)
                }
            }
        )

        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bid = app.bundleIdentifier else { return }
                if AutomatedAppFilter.isAutomatedApp(app) {
                    Task { @MainActor [weak self] in
                        self?.dismiss(bundleID: bid)
                    }
                    return
                }
                let launchedPID = app.processIdentifier
                Task { @MainActor [weak self] in
                    self?.handleDidLaunch(bundleID: bid, launchedPID: launchedPID)
                }
            }
        )

        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bid = app.bundleIdentifier else { return }
                Task { @MainActor [weak self] in
                    self?.handleDidActivate(bundleID: bid)
                }
            }
        )

        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bid = app.bundleIdentifier else { return }
                Task { @MainActor [weak self] in
                    self?.lastActiveAtByBundleID[bid] = CFAbsoluteTimeGetCurrent()
                }
            }
        )

        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bid = app.bundleIdentifier else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastActiveAtByBundleID.removeValue(forKey: bid)
                    self.pollQueue.async { [weak self] in
                        self?.knownWindowIDsByBundleID.removeValue(forKey: bid)
                        self?.lastRawWindowSignature = nil
                    }
                    self.dismiss(bundleID: bid)
                }
            }
        )

        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleBaselineResync()
                }
            }
        )

        for sleepName in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            workspaceObservers.append(
                nc.addObserver(forName: sleepName, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.pauseForSleep()
                    }
                }
            )
        }

        for wakeName in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspaceObservers.append(
                nc.addObserver(forName: wakeName, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.resumeFromSleep()
                    }
                }
            )
        }

        appObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleBaselineResync()
                }
            }
        )
    }

    private func scheduleBaselineResync() {
        lastSpaceChangeAt = CFAbsoluteTimeGetCurrent()
        needsWindowBaselineResync = true
    }

    private func pauseForSleep() {
        guard running, !pausedForSleep else { return }
        pausedForSleep = true
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func resumeFromSleep() {
        guard running else { return }
        let wasPaused = pausedForSleep
        pausedForSleep = false
        scheduleBaselineResync()
        if wasPaused || pollTimer == nil {
            startPolling()
        }
    }

    private func handleWillLaunch(bundleID: String, launchedPID: pid_t) {
        guard running else { return }
        // 若已由 `notifyUserLaunched` 提前启动动效，无论当前是否已是 `frontmostApplication`，
        // 仅补记真实 PID 并触发状态同步，绝不覆盖重置 `startedAt`（避免弹跳相位跳变）
        if tracker.states[bundleID]?.kind == .launching {
            if launchedPID > 0 {
                launchedPIDByBundleID[bundleID] = launchedPID
            }
            onStateChanged?(tracker.states, [:], [])
            return
        }
        // ★ 2026-12-01 病例（微信退登后 143ms 弹出的是 Chrome）：
        //   已运行的应用（如 Chrome 派生子进程/PWA/更新器）或已有可见窗口就在前台的应用也会触发 willLaunch，
        //   绝不能把它们当成「新打开的应用」顶掉后台真正的提醒！
        //   但仅当确实已有可见常规窗口时才跳过，避免 Spotlight/Finder 冷启 0 窗应用刚切前台就漏捕获。
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID,
           Self.hasVisibleStandardWindow(forBundleID: bundleID, preferredPID: nil) {
            return
        }
        let alreadyRunning = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains {
            $0.processIdentifier != launchedPID && !$0.isTerminated && $0.isFinishedLaunching
        }
        guard !alreadyRunning else { return }

        if launchedPID > 0 {
            launchedPIDByBundleID[bundleID] = launchedPID
        }

        let now = CFAbsoluteTimeGetCurrent()
        if tracker.noteLaunching(bundleID: bundleID, now: now) {
            glog("[Dock提醒] 捕获新应用启动中: \(bundleID)")
            syncDecayTimer()
            onStateChanged?(tracker.states, [:], [bundleID])
        }
    }

    private func handleDidLaunch(bundleID: String, launchedPID: pid_t) {
        guard running else { return }
        guard tracker.states[bundleID]?.kind == .launching else { return }

        didFinishLaunchingAtByBundleID[bundleID] = CFAbsoluteTimeGetCurrent()
        if launchedPID > 0 {
            launchedPIDByBundleID[bundleID] = launchedPID
        }

        let resolvedPID = launchedPID > 0 ? launchedPID : launchedPIDByBundleID[bundleID]
        if Self.hasVisibleStandardWindow(forBundleID: bundleID, preferredPID: resolvedPID) {
            finishLaunching(bundleID: bundleID, reason: "didLaunch已见首窗")
            return
        }

        // Electron / IDEA / 微信等进程 `didLaunch` 早于首窗出现数秒：保留 `.launching` 继续跳动并轻量复查
        for delay in [0.35, 0.85] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.checkLaunchingCompletion(bundleID: bundleID)
            }
        }
    }

    private func checkLaunchingCompletion(bundleID: String) {
        guard running, tracker.states[bundleID]?.kind == .launching else { return }
        let pid = launchedPIDByBundleID[bundleID]
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first(where: { !$0.isTerminated })?
                .processIdentifier
        if let pid, pid > 0 {
            launchedPIDByBundleID[bundleID] = pid
        }
        let hasVisible = Self.hasVisibleStandardWindow(forBundleID: bundleID, preferredPID: pid)
        let isFinished = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains { !$0.isTerminated && $0.isFinishedLaunching }
        let elapsed = didFinishLaunchingAtByBundleID[bundleID].map { CFAbsoluteTimeGetCurrent() - $0 }
        if DockAttentionTracker.shouldFinishLaunching(
            hasVisibleStandardWindow: hasVisible,
            didFinishLaunchingElapsed: elapsed,
            isFinishedLaunchingProcess: isFinished
        ) {
            let reason = hasVisible ? "复查已见首窗" : "didLaunch后8s无窗兜底"
            finishLaunching(bundleID: bundleID, reason: reason)
        }
    }

    private func finishLaunching(bundleID: String, reason: String = "就绪") {
        launchedPIDByBundleID.removeValue(forKey: bundleID)
        didFinishLaunchingAtByBundleID.removeValue(forKey: bundleID)
        guard tracker.states[bundleID]?.kind == .launching else { return }
        tracker.noteLaunched(bundleID: bundleID)
        if isTraceEnabled {
            glog("[Dock提醒] 结束启动中动效: \(bundleID) (\(reason))")
        }
        syncDecayTimer()
        onStateChanged?(tracker.states, [:], [])
    }

    private func handleDidActivate(bundleID: String) {
        guard running else { return }
        lastActiveAtByBundleID[bundleID] = CFAbsoluteTimeGetCurrent()
        pollQueue.async { [weak self] in
            self?.attentionTriggerWindowIDsByBundleID.removeValue(forKey: bundleID)
        }
        if tracker.states[bundleID]?.kind == .launching {
            let hasWindow = Self.hasVisibleStandardWindow(
                forBundleID: bundleID,
                preferredPID: launchedPIDByBundleID[bundleID]
            )
            if !hasWindow {
                if isTraceEnabled {
                    glog("[Dock提醒] \(bundleID) 已激活但尚无可见窗口，继续保持启动中动效")
                }
                for delay in [0.35, 0.85] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.checkLaunchingCompletion(bundleID: bundleID)
                    }
                }
                return
            }
            finishLaunching(bundleID: bundleID, reason: "激活且已见首窗")
            return
        }
        launchedPIDByBundleID.removeValue(forKey: bundleID)
        didFinishLaunchingAtByBundleID.removeValue(forKey: bundleID)
        guard tracker.states[bundleID] != nil else { return }
        tracker.noteActivated(bundleID: bundleID)
        syncDecayTimer()
        onStateChanged?(tracker.states, [:], [])
    }

    // MARK: - 衰减时钟（空闲时自动 0Hz）

    private func syncDecayTimer() {
        let needsTick = tracker.states.values.contains { $0.phase == .pulsing || $0.kind == .launching }
        if needsTick {
            guard decayTimer == nil else { return }
            let timer = Timer.scheduledTimer(withTimeInterval: Self.decayTickInterval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tickDecay()
                }
            }
            timer.tolerance = 0.08
            RunLoop.main.add(timer, forMode: .common)
            decayTimer = timer
        } else {
            decayTimer?.invalidate()
            decayTimer = nil
        }
    }

    private func tickDecay() {
        guard running else {
            decayTimer?.invalidate()
            decayTimer = nil
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        var changed = false

        for (bid, item) in tracker.states where item.kind == .launching {
            let elapsed = didFinishLaunchingAtByBundleID[bid].map { now - $0 }
            let isFinished = NSRunningApplication.runningApplications(withBundleIdentifier: bid).contains {
                !$0.isTerminated && $0.isFinishedLaunching
            }
            if DockAttentionTracker.shouldFinishLaunching(
                hasVisibleStandardWindow: false,
                didFinishLaunchingElapsed: elapsed,
                isFinishedLaunchingProcess: isFinished
            ) {
                launchedPIDByBundleID.removeValue(forKey: bid)
                didFinishLaunchingAtByBundleID.removeValue(forKey: bid)
                tracker.noteLaunched(bundleID: bid)
                if isTraceEnabled {
                    glog("[Dock提醒] 结束启动中动效: \(bid) (didLaunch后8s无窗兜底)")
                }
                changed = true
            }
        }

        if tracker.tick(now: now) {
            changed = true
        }
        // 清理已超时退役的 `.launching` 附带字典
        for bid in Array(launchedPIDByBundleID.keys) where tracker.states[bid]?.kind != .launching {
            launchedPIDByBundleID.removeValue(forKey: bid)
        }
        for bid in Array(didFinishLaunchingAtByBundleID.keys) where tracker.states[bid]?.kind != .launching {
            didFinishLaunchingAtByBundleID.removeValue(forKey: bid)
        }

        let remainingLaunching: [(String, pid_t?)] = tracker.states.values
            .filter { $0.kind == .launching }
            .map { ($0.bundleID, launchedPIDByBundleID[$0.bundleID]) }
        if !remainingLaunching.isEmpty, !launchWindowCheckInFlight {
            launchWindowCheckInFlight = true
            pollQueue.async { [weak self] in
                var visibleBundleIDs: [String] = []
                for (bid, pid) in remainingLaunching {
                    if Self.hasVisibleStandardWindow(forBundleID: bid, preferredPID: pid) {
                        visibleBundleIDs.append(bid)
                    }
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.launchWindowCheckInFlight = false
                    guard self.running else { return }
                    for bid in visibleBundleIDs {
                        self.finishLaunching(bundleID: bid, reason: "首窗出现")
                    }
                }
            }
        }

        syncDecayTimer()
        if changed {
            onStateChanged?(tracker.states, [:], [])
        }
    }

    // MARK: - 低频后台弹窗/介入探测

    private func startPolling() {
        pollTimer?.invalidate()
        guard running, !pausedForSleep else {
            pollTimer = nil
            return
        }
        let timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollSignalsNow()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func pollSignalsNow() {
        guard running, !pausedForSleep, !pollInFlight, AXIsProcessTrusted() else { return }
        pollInFlight = true
        let now = CFAbsoluteTimeGetCurrent()
        let activeBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let ownBundleID = Bundle.main.bundleIdentifier
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let recentActiveSnapshot = lastActiveAtByBundleID
        let launchingBundleIDs = Set(tracker.states.values.filter { $0.kind == .launching }.map(\.bundleID))
        let shouldResyncBaseline = needsWindowBaselineResync || (now - lastSpaceChangeAt < Self.spaceResyncGraceSeconds)
        if needsWindowBaselineResync && (now - lastSpaceChangeAt >= Self.spaceResyncGraceSeconds) {
            needsWindowBaselineResync = false
        }

        pollQueue.async { [weak self] in
            guard let self else { return }
            let result = self.detectBackgroundAttentionPopups(
                activeBundleID: activeBundleID,
                ownBundleID: ownBundleID,
                ownPID: ownPID,
                recentActiveAt: recentActiveSnapshot,
                launchingBundleIDs: launchingBundleIDs,
                resyncBaselineOnly: shouldResyncBaseline,
                now: now
            )

            DispatchQueue.main.async {
                self.pollInFlight = false
                guard self.running else { return }
                if result.alerted.isEmpty,
                   result.dismissed.isEmpty,
                   result.launchingVisibleBundleIDs.isEmpty,
                   self.tracker.states.isEmpty {
                    return
                }
                let oldStates = self.tracker.states
                let eventNow = CFAbsoluteTimeGetCurrent()
                var newlyPulsed: [String] = []

                // 0. 启动中的应用一旦出现可见常规窗口、或 `didFinishLaunching` 满 8s（无窗口菜单栏兜底）即收口
                for (bid, item) in self.tracker.states where item.kind == .launching {
                    let hasVisible = result.launchingVisibleBundleIDs.contains(bid)
                    let elapsed = self.didFinishLaunchingAtByBundleID[bid].map { eventNow - $0 }
                    let isFinished = NSRunningApplication.runningApplications(withBundleIdentifier: bid).contains {
                        !$0.isTerminated && $0.isFinishedLaunching
                    }
                    if DockAttentionTracker.shouldFinishLaunching(
                        hasVisibleStandardWindow: hasVisible,
                        didFinishLaunchingElapsed: elapsed,
                        isFinishedLaunchingProcess: isFinished
                    ) {
                        let reason = hasVisible ? "轮询已见首窗" : "didLaunch后8s无窗兜底"
                        self.launchedPIDByBundleID.removeValue(forKey: bid)
                        self.didFinishLaunchingAtByBundleID.removeValue(forKey: bid)
                        self.tracker.noteLaunched(bundleID: bid)
                        if isTraceEnabled {
                            glog("[Dock提醒] 结束启动中动效: \(bid) (\(reason))")
                        }
                    }
                }

                // 1. 触发弹窗已全部关闭的应用自动消退提醒
                for bid in result.dismissed {
                    if self.tracker.states[bid]?.kind == .attention {
                        self.tracker.dismiss(bundleID: bid)
                    }
                }

                // 2. 推进静驻超时衰减（复用 1s 轮询，不额外起定时器）
                _ = self.tracker.tick(now: eventNow)
                for bid in Array(self.launchedPIDByBundleID.keys) where self.tracker.states[bid]?.kind != .launching {
                    self.launchedPIDByBundleID.removeValue(forKey: bid)
                }
                for bid in Array(self.didFinishLaunchingAtByBundleID.keys) where self.tracker.states[bid]?.kind != .launching {
                    self.didFinishLaunchingAtByBundleID.removeValue(forKey: bid)
                }

                // 3. 记录本轮新捕获的真实后台弹窗/介入请求
                for bid in result.alerted {
                    if self.tracker.noteExternalAttention(
                        bundleID: bid,
                        activeBundleID: activeBundleID,
                        now: eventNow
                    ), !newlyPulsed.contains(bid) {
                        newlyPulsed.append(bid)
                        glog("[Dock提醒] 捕获后台应用新弹窗/介入请求: \(bid)")
                    }
                }

                self.syncDecayTimer()
                if !newlyPulsed.isEmpty || self.tracker.states != oldStates {
                    self.onStateChanged?(self.tracker.states, [:], newlyPulsed)
                }
            }
        }
    }

    /// 检测后台常规应用（非前台、非刚切走、非刚启动）新弹出的模态确认窗、或 0 窗/换窗弹出介入窗
    /// （覆盖重启时 IDEA 确认退出弹窗、手机端退出 Mac 微信登录弹窗/登录窗等真实 `requestUserAttention` 场景）。
    private nonisolated func detectBackgroundAttentionPopups(
        activeBundleID: String?,
        ownBundleID: String?,
        ownPID: pid_t,
        recentActiveAt: [String: CFAbsoluteTime],
        launchingBundleIDs: Set<String>,
        resyncBaselineOnly: Bool,
        now: CFAbsoluteTime
    ) -> (alerted: [String], dismissed: [String], launchingVisibleBundleIDs: Set<String>) {
        guard let allInfos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return ([], [], [])
        }

        struct RawWindowInfo {
            let pid: pid_t
            let wid: CGWindowID
            let layer: Int
            let bounds: CGRect
        }
        var rawWindows: [RawWindowInfo] = []
        rawWindows.reserveCapacity(allInfos.count)
        var rawSignature = Set<UInt64>()
        rawSignature.reserveCapacity(allInfos.count)

        for info in allInfos {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ownPID,
                  let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  (layer == 0 || layer == 8),
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 120, bounds.height >= 60 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            if alpha <= 0.05 { continue }

            let meetsAttentionSize: UInt64 = (bounds.width >= 150 && bounds.height >= 70) ? 1 : 0
            let key = (UInt64(UInt32(bitPattern: pid)) << 33) | (UInt64(wid) << 1) | meetsAttentionSize
            rawSignature.insert(key)
            rawWindows.append(RawWindowInfo(pid: pid, wid: wid, layer: layer, bounds: bounds))
        }

        // ★ 快路径（常态 99% 命中）：在屏候选窗集合零变化、且无待收敛启动/提醒窗时，
        //   直接短路，跳过 `NSWorkspace.shared.runningApplications`（数百进程 LaunchServices IPC）
        //   与 `WindowFocuser.anyWindowHasLiveSpace` 跨 Space 查询，把空载 CPU 压到近 0% ✓
        if windowBaselinePrimed,
           !resyncBaselineOnly,
           launchingBundleIDs.isEmpty,
           attentionTriggerWindowIDsByBundleID.isEmpty,
           lastRawWindowSignature == rawSignature {
            return ([], [], [])
        }
        lastRawWindowSignature = rawSignature

        let runningApps = NSWorkspace.shared.runningApplications
        var appByPID: [pid_t: NSRunningApplication] = [:]
        var runningRegularBundleIDs = Set<String>()
        for app in runningApps {
            guard app.activationPolicy == .regular,
                  !app.isTerminated,
                  !AutomatedAppFilter.isAutomatedApp(app),
                  let bid = app.bundleIdentifier,
                  bid != ownBundleID else { continue }
            appByPID[app.processIdentifier] = app
            runningRegularBundleIDs.insert(bid)
        }

        struct WindowEntry {
            let wid: CGWindowID
            let layer: Int
            let bounds: CGRect
        }
        var currentByBundle: [String: (pid: pid_t, app: NSRunningApplication, windows: [WindowEntry])] = [:]
        var launchingVisibleBundleIDs = Set<String>()

        for win in rawWindows {
            guard let app = appByPID[win.pid],
                  let bid = app.bundleIdentifier else { continue }

            if win.layer == 0, launchingBundleIDs.contains(bid) {
                launchingVisibleBundleIDs.insert(bid)
            }

            guard win.bounds.width >= 150, win.bounds.height >= 70 else { continue }
            var entry = currentByBundle[bid] ?? (pid: win.pid, app: app, windows: [])
            entry.windows.append(WindowEntry(wid: win.wid, layer: win.layer, bounds: win.bounds))
            currentByBundle[bid] = entry
        }

        var nextKnown: [String: Set<CGWindowID>] = [:]
        for bid in runningRegularBundleIDs {
            var known = Set(currentByBundle[bid]?.windows.map(\.wid) ?? [])
            // ★ 2026-12-08 病例（退出 Chrome 全屏回桌面时 7 个桌面 App 集体误报并弹出 Obsidian 轻唤芯片）：
            //   停留在全屏 Space 时，桌面 Space 的原有窗口暂离 `.optionOnScreenOnly`，但仍挂在原活 Space 上；
            //   不能把它们从基线抹成 0 窗（否则切回桌面时抢在 `activeSpaceDidChange` 之前轮询会全员误判为「0 窗新弹窗」）。
            //   仅剔除真正销毁或 `orderOut:` 脱离全部 Space 的窗口，仍挂在活 Space 上的旧窗留在基线里 ✓
            if let prev = knownWindowIDsByBundleID[bid] {
                for wid in prev.subtracting(known) where WindowFocuser.anyWindowHasLiveSpace([wid]) {
                    known.insert(wid)
                }
            }
            nextKnown[bid] = known
        }

        if !windowBaselinePrimed || resyncBaselineOnly {
            knownWindowIDsByBundleID = nextKnown
            windowBaselinePrimed = true
            return ([], [], launchingVisibleBundleIDs)
        }

        // 已触发提醒但对应弹窗已全部关闭的应用，直接自动消除
        var dismissed: [String] = []
        for (bid, triggerWIDs) in attentionTriggerWindowIDsByBundleID {
            let currentWIDs = nextKnown[bid] ?? []
            if triggerWIDs.isDisjoint(with: currentWIDs) {
                dismissed.append(bid)
                attentionTriggerWindowIDsByBundleID.removeValue(forKey: bid)
            }
        }

        struct PendingAlert {
            let bid: String
            let matchedWIDs: Set<CGWindowID>
            let viaStandardWindowFallback: Bool
        }
        var pendingAlerts: [PendingAlert] = []
        let nowDate = Date()

        for (bid, snapshot) in currentByBundle {
            guard bid != activeBundleID else { continue }
            if let recent = recentActiveAt[bid], now - recent < Self.recentActiveGraceSeconds {
                continue
            }
            if let launchDate = snapshot.app.launchDate, nowDate.timeIntervalSince(launchDate) < 3.5 {
                continue
            }

            let oldWIDs = knownWindowIDsByBundleID[bid] ?? []
            let newWIDs = Set(snapshot.windows.map(\.wid)).subtracting(oldWIDs)
            guard !newWIDs.isEmpty else { continue }

            // 仅当应用从 0 窗弹出单窗，或原有窗口全部被替换成单个新窗（如手机端踢掉 Mac 微信弹出登录窗）时，
            // 才允许标准主窗触发提醒；多窗编辑器/浏览器新建或重建子窗一律只认真正的模态/对话框。
            let hadZeroWindows = oldWIDs.isEmpty
            let replacedOldWindows = !oldWIDs.isEmpty && oldWIDs.isDisjoint(with: Set(snapshot.windows.map(\.wid)))
            let allowStandardWindow = (hadZeroWindows || replacedOldWindows) && snapshot.windows.count == 1

            let matchedWIDs = Self.matchingAttentionNewAXWindowIDs(
                pid: snapshot.pid,
                newWindowIDs: newWIDs,
                allowStandardWindow: allowStandardWindow
            )
            if !matchedWIDs.isEmpty {
                pendingAlerts.append(PendingAlert(
                    bid: bid,
                    matchedWIDs: matchedWIDs,
                    viaStandardWindowFallback: allowStandardWindow
                ))
            }
        }

        // 兜底防线（如冷启动时已在全屏 Space、首次切回桌面）：同一轮轮询里 ≥2 个后台应用集体通过
        // 「0 窗/换窗 → 单标准窗」冒头，实为 Space / 屏幕切换过渡，跳过本轮标准窗提醒并同步基线 ✓
        let standardBurstCount = pendingAlerts.filter(\.viaStandardWindowFallback).count
        let suppressStandardBurst = standardBurstCount >= 2
        if suppressStandardBurst {
            glog("[Dock提醒] 同拍检测到 \(standardBurstCount) 个后台应用集体上屏（疑为切 Space/退出全屏过渡），跳过标准窗提醒并同步基线")
        }

        var alerted: [String] = []
        for item in pendingAlerts {
            if suppressStandardBurst && item.viaStandardWindowFallback {
                continue
            }
            alerted.append(item.bid)
            attentionTriggerWindowIDsByBundleID[item.bid, default: []].formUnion(item.matchedWIDs)
        }

        knownWindowIDsByBundleID = nextKnown
        return (alerted.sorted(), dismissed.sorted(), launchingVisibleBundleIDs)
    }

    private nonisolated static func hasVisibleStandardWindow(forBundleID bundleID: String, preferredPID: pid_t?) -> Bool {
        let targetPIDs: Set<pid_t>
        if let preferredPID, preferredPID > 0 {
            targetPIDs = [preferredPID]
        } else {
            targetPIDs = Set(
                NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                    .filter { !$0.isTerminated }
                    .map(\.processIdentifier)
            )
        }
        guard !targetPIDs.isEmpty,
              let allInfos = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements],
                  kCGNullWindowID
              ) as? [[String: Any]] else {
            return false
        }
        for info in allInfos {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  targetPIDs.contains(pid),
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 120,
                  bounds.height >= 60 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            if alpha > 0.05 {
                return true
            }
        }
        return false
    }

    /// 严格只校验本次新出现的 `newWindowIDs` 对应的 AX 窗口（绝不扫旧窗、绝不把自定义标题栏无 CloseButton 当弹窗）。
    private nonisolated static func matchingAttentionNewAXWindowIDs(
        pid: pid_t,
        newWindowIDs: Set<CGWindowID>,
        allowStandardWindow: Bool
    ) -> Set<CGWindowID> {
        let appAX = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appAX, appAXTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &value) == .success,
              let axWindows = value as? [AXUIElement] else {
            return []
        }

        var matched = Set<CGWindowID>()

        for window in axWindows {
            if axBool(window, kAXMinimizedAttribute) == true { continue }

            // 情况 1：挂在已有父窗上的新 AXSheet（如 AppKit `beginSheetModal`）
            if let children = axElements(window, kAXChildrenAttribute) {
                for child in children where axString(child, kAXRoleAttribute) == kAXSheetRole {
                    var sheetWID: CGWindowID = 0
                    if _AXUIElementGetWindow(child, &sheetWID) == .success,
                       sheetWID != 0,
                       newWindowIDs.contains(sheetWID) {
                        matched.insert(sheetWID)
                    }
                }
            }

            // 情况 2：顶级 AX 窗口本身必须属于本次新出现的 `newWindowIDs`
            var wid: CGWindowID = 0
            guard _AXUIElementGetWindow(window, &wid) == .success,
                  wid != 0,
                  newWindowIDs.contains(wid) else {
                continue
            }

            let role = axString(window, kAXRoleAttribute) ?? ""
            let subrole = axString(window, kAXSubroleAttribute) ?? ""
            let isModal = axBool(window, kAXModalAttribute) ?? false
            let isMain = axBool(window, kAXMainAttribute) ?? false
            let title = axString(window, kAXTitleAttribute) ?? ""

            if subrole == kAXUnknownSubrole && !isMain && title.isEmpty {
                continue
            }

            // 仅认系统级明确的模态 / 对话框 / Sheet 语义，不再用 `!hasCloseButton` 误杀自定义标题栏与 Electron 窗口
            let isAlertOrDialog = isModal
                || role == kAXSheetRole
                || subrole == kAXDialogSubrole
                || subrole == "AXSheet"
                || subrole == kAXSystemDialogSubrole

            if isAlertOrDialog {
                matched.insert(wid)
            } else if allowStandardWindow && (subrole == kAXStandardWindowSubrole || isMain) {
                matched.insert(wid)
            }
        }
        return matched
    }

    private nonisolated static func axElements(_ element: AXUIElement, _ attr: String) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success else { return nil }
        return ref as? [AXUIElement]
    }

    private nonisolated static func axString(_ element: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private nonisolated static func axBool(_ element: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success else { return nil }
        return (ref as? NSNumber)?.boolValue
    }
}
