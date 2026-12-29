import AppKit
import ApplicationServices
import CoreGraphics
import GlanceCore

/// **关闭最后可见窗口后自动归还焦点**：
/// 针对微信等在 macOS 上关闭/隐藏最后窗口（`⌘W` / 点 `×` / 自定义全局快捷键）后
/// 不调用 `NSApp.hide()`、导致自身以 0 窗口状态继续霸占前台焦点的应用。
///
/// 设计约束（零轮询、防误触）：
/// 1. 仅在当前前台常规应用（`.regular`）上挂载轻量 `AXObserver`，切换应用时立即换绑；
///    同时辅以被动全局键鼠监听（仅 `leftMouseUp`、`Esc`、带修饰键组合或功能键，完全忽略普通打字），
///    兜底部分框架（如 Qt/Electron）`orderOut:` 静默藏窗不发 AX 通知的场景；
/// 2. 严格要求「状态跃迁」：只有该应用在前台**曾经拥有 ≥1 扇可见普通窗**，随后变成 **0 扇可见窗**才触发，
///    主动切到本就无窗的应用（想按 `⌘N` 或操作菜单栏）绝不误踢；
/// 3. 150ms 防抖 + 二次确认：确认仍为同一前台应用、无弹窗/浮窗/打开中的菜单、鼠标未按下、
///    非刚切换桌面（Space 切换后 1s 静默期）、且 Glance 自身面板未打开；
/// 4. 归还目标按 `MruEvidence` 历史顺序（兜底当前屏 Z 序）找最近一个在屏有可见窗的常规应用，
///    通过 `WindowFocuser.focus(window:)` 精确回焦到其最前窗口（不改目标或原应用隐藏状态，不触发跨桌面跳转）。
@MainActor
final class FocusReturnOnWindowClose {
    static let shared = FocusReturnOnWindowClose()

    /// Glance 自身面板/快捷键会话进行中时暂停干预（由 `GlanceApp` 注入，避免层越界）。
    var isInteractionBusy: () -> Bool = { false }

    private let probeQueue = DispatchQueue(label: "glance.focus-return", qos: .userInteractive)

    private var started = false
    private var enabled = false
    private var trackedPID: pid_t?
    private var generation: UInt64 = 0
    private var trackingState = FocusReturnPolicy.TrackingState()
    private var refreshFullscreenAfterVisible = false
    private var lastKnownContextScreenFrame: CGRect?
    private var cachedActiveSpaceFullscreen = false
    private var lastSpaceChangeAt: CFAbsoluteTime = 0
    private var lastRestoreAt: CFAbsoluteTime = 0

    private var activeSpaceObserver: NSObjectProtocol?
    private var userDefaultsObserver: NSObjectProtocol?
    private var hubToken: FrontmostAXHub.SubscriptionToken?
    private var globalEventMonitor: Any?

    private var pendingDebounce: DispatchWorkItem?
    private var pendingDebounceDeadline: CFAbsoluteTime = 0
    private var activationProbes: [DispatchWorkItem] = []

    private init() {}

    func start() {
        if started {
            cachedActiveSpaceFullscreen = WindowFocuser.isActiveSpaceFullscreen()
            syncEnabledState()
            return
        }
        started = true
        cachedActiveSpaceFullscreen = WindowFocuser.isActiveSpaceFullscreen()

        let ws = NSWorkspace.shared.notificationCenter
        activeSpaceObserver = ws.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleActiveSpaceChanged()
            }
        }
        userDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncEnabledState()
            }
        }

        syncEnabledState()
    }

    func stop() {
        guard started else { return }
        started = false
        if let activeSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activeSpaceObserver)
            self.activeSpaceObserver = nil
        }
        if let userDefaultsObserver {
            NotificationCenter.default.removeObserver(userDefaultsObserver)
            self.userDefaultsObserver = nil
        }
        enabled = false
        removeHubSubscription()
        teardownTracking()
        removeGlobalEventMonitor()
    }

    // MARK: - 开关同步

    private func syncEnabledState() {
        let shouldEnable = started && Keys.autoReturnFocus && AXIsProcessTrusted()
        guard shouldEnable != enabled else { return }
        enabled = shouldEnable
        if enabled {
            installHubSubscriptionIfNeeded()
            installGlobalEventMonitorIfNeeded()
            handleAppActivated(NSWorkspace.shared.frontmostApplication)
        } else {
            removeHubSubscription()
            teardownTracking()
            removeGlobalEventMonitor()
        }
    }

    // MARK: - 生命周期事件

    private func handleActiveSpaceChanged() {
        let now = CFAbsoluteTimeGetCurrent()
        cachedActiveSpaceFullscreen = WindowFocuser.isActiveSpaceFullscreen()
        lastSpaceChangeAt = now
        pendingDebounce?.cancel()
        pendingDebounce = nil
        pendingDebounceDeadline = 0
        guard enabled else { return }
        // 切桌面后重新以当前桌面事实校准，保留切 Space 继承候选与全屏时间戳，不把切 Space 误判为关窗
        FocusReturnPolicy.applySpaceChanged(state: &trackingState, now: now)
        if let pid = trackedPID {
            generation &+= 1
            scheduleInitialVisibilityProbes(for: pid, generation: generation, refreshFullscreenAfterVisible: true)
        }
    }

    private func handleAppActivated(_ app: NSRunningApplication?) {
        guard enabled else { return }
        teardownTracking()

        guard let app,
              !app.isTerminated,
              app.activationPolicy == .regular,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return
        }

        let pid = app.processIdentifier
        trackedPID = pid
        generation &+= 1
        let currentGen = generation

        // 快捷键呼出应用时窗口可能在 activate 后 20–250ms 才上屏，分三拍确认“有窗”
        scheduleInitialVisibilityProbes(for: pid, generation: currentGen, refreshFullscreenAfterVisible: false)
    }

    private func handleAXNotification(pid: pid_t, name notification: String) {
        guard enabled, let trackedPID, trackedPID == pid else { return }
        let currentGen = generation

        switch notification {
        case kAXWindowCreatedNotification as String:
            // 新窗创建可能是刚进入网页/视频全屏的覆盖窗，即使已 hadVisibleWindow 也要刷新全屏态
            probeVisibility(for: pid, generation: currentGen, allowReturnFocus: false)
        case kAXFocusedWindowChangedNotification as String,
             kAXMainWindowChangedNotification as String:
            if trackingState.hadVisibleWindow {
                let delay = FocusReturnPolicy.disappearanceDelay(
                    for: .axNotification,
                    state: trackingState,
                    activeSpaceIsFullscreen: cachedActiveSpaceFullscreen,
                    now: CFAbsoluteTimeGetCurrent()
                )
                scheduleDisappearanceCheck(for: pid, generation: currentGen, delay: delay, reason: notification)
            } else {
                probeVisibility(for: pid, generation: currentGen, allowReturnFocus: false)
            }
        case kAXUIElementDestroyedNotification as String,
             kAXWindowMiniaturizedNotification as String:
            if trackingState.hadVisibleWindow {
                let delay = FocusReturnPolicy.disappearanceDelay(
                    for: .axNotification,
                    state: trackingState,
                    activeSpaceIsFullscreen: cachedActiveSpaceFullscreen,
                    now: CFAbsoluteTimeGetCurrent()
                )
                scheduleDisappearanceCheck(for: pid, generation: currentGen, delay: delay, reason: notification)
            }
        default:
            break
        }
    }

    // MARK: - FrontmostAXHub 订阅与被动事件兜底

    private static let observedAppNotifications: Set<String> = [
        kAXWindowCreatedNotification as String,
        kAXUIElementDestroyedNotification as String,
        kAXWindowMiniaturizedNotification as String,
        kAXFocusedWindowChangedNotification as String,
        kAXMainWindowChangedNotification as String,
    ]

    private func installHubSubscriptionIfNeeded() {
        guard hubToken == nil else { return }
        hubToken = FrontmostAXHub.shared.subscribe(
            appNotifications: Self.observedAppNotifications,
            trackFocusedWindowDestruction: true
        ) { [weak self] event in
            self?.handleHubEvent(event)
        }
    }

    private func removeHubSubscription() {
        if let token = hubToken {
            FrontmostAXHub.shared.unsubscribe(token)
            hubToken = nil
        }
    }

    private func handleHubEvent(_ event: FrontmostAXHub.Event) {
        switch event {
        case .frontmostAppChanged(let pid, _, _):
            handleAppActivated(NSRunningApplication(processIdentifier: pid))
        case .appNotification(let pid, let name):
            handleAXNotification(pid: pid, name: name)
        case .focusedWindowDestroyed(let pid):
            handleAXNotification(pid: pid, name: kAXUIElementDestroyedNotification as String)
        }
    }

    private func installGlobalEventMonitorIfNeeded() {
        guard globalEventMonitor == nil else { return }
        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp, .keyDown]) { [weak self] event in
            let eventType = event.type
            let keyCode: UInt16
            let modifiers: NSEvent.ModifierFlags
            if eventType == .keyDown {
                keyCode = event.keyCode
                modifiers = event.modifierFlags
            } else {
                keyCode = 0
                modifiers = []
            }
            Task { @MainActor [weak self] in
                self?.handleGlobalInput(type: eventType, keyCode: keyCode, modifiers: modifiers)
            }
        }
    }

    private func removeGlobalEventMonitor() {
        if let monitor = globalEventMonitor {
            NSEvent.removeMonitor(monitor)
            globalEventMonitor = nil
        }
    }

    private func handleGlobalInput(type: NSEvent.EventType, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        guard enabled, let pid = trackedPID else { return }
        switch type {
        case .leftMouseUp:
            break
        case .keyDown:
            // 普通打字直接跳过，零额外开销；仅放行 Esc、带修饰键组合或功能键
            let hasShortcutModifier = !modifiers.intersection([.command, .control, .option]).isEmpty
            let isEsc = (keyCode == 53)
            let isFunctionKey = modifiers.contains(.function)
            guard hasShortcutModifier || isEsc || isFunctionKey else { return }
        default:
            return
        }

        let currentGen = generation
        if trackingState.hadVisibleWindow {
            let delay = FocusReturnPolicy.disappearanceDelay(
                for: .userInput,
                state: trackingState,
                activeSpaceIsFullscreen: cachedActiveSpaceFullscreen,
                now: CFAbsoluteTimeGetCurrent()
            )
            scheduleDisappearanceCheck(
                for: pid,
                generation: currentGen,
                delay: delay,
                reason: type == .leftMouseUp ? "mouseUp" : "shortcut"
            )
        } else {
            // 若某些应用激活后很久才弹窗，首次点击/操作顺带补认一次有窗状态
            probeVisibility(for: pid, generation: currentGen, allowReturnFocus: false)
        }
    }

    private func teardownTracking() {
        pendingDebounce?.cancel()
        pendingDebounce = nil
        pendingDebounceDeadline = 0
        for item in activationProbes { item.cancel() }
        activationProbes.removeAll()
        trackedPID = nil
        trackingState = FocusReturnPolicy.TrackingState()
        refreshFullscreenAfterVisible = false
        lastKnownContextScreenFrame = nil
    }

    // MARK: - 可见性探测与归还决策

    private func scheduleInitialVisibilityProbes(
        for pid: pid_t,
        generation: UInt64,
        refreshFullscreenAfterVisible: Bool
    ) {
        for item in activationProbes { item.cancel() }
        activationProbes.removeAll()
        self.refreshFullscreenAfterVisible = refreshFullscreenAfterVisible

        for delay in [0.0, 0.25, 0.7] {
            let work = DispatchWorkItem { [weak self] in
                guard let self,
                      self.enabled,
                      self.trackedPID == pid,
                      self.generation == generation else { return }
                if FocusReturnPolicy.shouldSkipActivationProbe(
                    state: self.trackingState,
                    refreshFullscreenAfterVisible: refreshFullscreenAfterVisible
                ) {
                    return
                }
                self.probeVisibility(for: pid, generation: generation, allowReturnFocus: false)
            }
            activationProbes.append(work)
            if delay == 0 {
                DispatchQueue.main.async(execute: work)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
    }

    private func scheduleDisappearanceCheck(
        for pid: pid_t,
        generation: UInt64,
        delay: TimeInterval,
        reason: String
    ) {
        let deadline = CFAbsoluteTimeGetCurrent() + delay
        // 若已有更早到期的探测在途（例如 AX 事件连续突发，或 AX 已排期 20ms 后键鼠兜底才到），
        // 不把到期时间往后顺延，避免突发事件拉长体感延迟
        if pendingDebounce != nil, pendingDebounceDeadline <= deadline {
            return
        }
        pendingDebounce?.cancel()
        pendingDebounceDeadline = deadline
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingDebounce = nil
            self.pendingDebounceDeadline = 0
            self.probeVisibility(for: pid, generation: generation, allowReturnFocus: true, reason: reason)
        }
        pendingDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func probeVisibility(
        for pid: pid_t,
        generation: UInt64,
        allowReturnFocus: Bool,
        reason: String = ""
    ) {
        guard enabled,
              AXIsProcessTrusted(),
              trackedPID == pid,
              self.generation == generation,
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == pid,
              !front.isTerminated,
              front.activationPolicy == .regular else { return }

        if allowReturnFocus {
            guard trackingState.hadVisibleWindow,
                  !isInteractionBusy(),
                  NSEvent.pressedMouseButtons == 0 else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastSpaceChangeAt < FocusReturnPolicy.spaceChangeGraceSeconds { return }
            if now - lastRestoreAt < FocusReturnPolicy.restoreCooldownSeconds { return }
        }

        let mruSnapshot = MruEvidence.shared.order
        let screenQuartzFrames = NSScreen.screens.map { WindowEnumerator.quartzFrame(of: $0) }
        let preferredScreenFrame = lastKnownContextScreenFrame
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let closedName = front.localizedName ?? "?"
        let knownRealSnapshot = trackingState.knownRealWIDs
        let liveSpaceCandidateSnapshot = trackingState.liveSpaceCandidateWIDs
        let previouslyFullscreen = trackingState.hadFullscreenWindow
        let forceAXCheck = !trackingState.hadVisibleWindow || !allowReturnFocus || trackingState.knownRealWIDs.isEmpty

        probeQueue.async { [weak self] in
            let outcome = Self.evaluateOnScreenState(
                pid: pid,
                ownPID: ownPID,
                mruOrder: mruSnapshot,
                screenQuartzFrames: screenQuartzFrames,
                preferredScreenFrame: preferredScreenFrame,
                knownRealWIDs: knownRealSnapshot,
                liveSpaceCandidateWIDs: liveSpaceCandidateSnapshot,
                previouslyFullscreen: previouslyFullscreen,
                forceAXCheck: forceAXCheck,
                resolveFallbackTarget: allowReturnFocus
            )
            DispatchQueue.main.async {
                guard let self,
                      self.enabled,
                      AXIsProcessTrusted(),
                      self.trackedPID == pid,
                      self.generation == generation else { return }

                self.cachedActiveSpaceFullscreen = outcome.activeSpaceIsFullscreen
                if let trackedFrame = outcome.trackedWindowScreenFrame {
                    self.lastKnownContextScreenFrame = trackedFrame
                }

                if let blockReason = outcome.guardBlockReason, isTraceEnabled {
                    glog("[归还焦点·拦截] \(closedName) \(blockReason) (\(reason)) · \(outcome.diagnosticSummary)")
                }

                let now = CFAbsoluteTimeGetCurrent()
                let frontStillMatches = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                if !outcome.facts.hasVisibleNormalWindow, !frontStillMatches {
                    return
                }

                let action = FocusReturnPolicy.reduceProbe(
                    state: &self.trackingState,
                    facts: outcome.facts,
                    allowReturnFocus: allowReturnFocus && frontStillMatches,
                    hasReturnTarget: outcome.returnTarget != nil,
                    isInteractionBusy: self.isInteractionBusy(),
                    mouseButtonsPressed: NSEvent.pressedMouseButtons != 0,
                    activeSpaceIsFullscreen: outcome.activeSpaceIsFullscreen,
                    now: now,
                    lastSpaceChangeAt: self.lastSpaceChangeAt,
                    lastRestoreAt: self.lastRestoreAt,
                    refreshFullscreenAfterVisible: self.refreshFullscreenAfterVisible
                )

                switch action {
                case .keepCurrent(let cancelActivationProbes):
                    if cancelActivationProbes {
                        for item in self.activationProbes { item.cancel() }
                        self.activationProbes.removeAll()
                    }
                case .ignore:
                    break
                case .scheduleFullscreenReconfirm(let delay):
                    if isTraceEnabled {
                        glog("[归还焦点·复核] \(closedName) 全屏保护期首次 0 窗(\(reason))，延后 \(Int(delay * 1000))ms 二次确认 · \(outcome.diagnosticSummary)")
                    }
                    self.scheduleDisappearanceCheck(
                        for: pid,
                        generation: generation,
                        delay: delay,
                        reason: "\(reason)+复核"
                    )
                case .returnFocus:
                    guard let target = outcome.returnTarget else { return }
                    self.lastRestoreAt = now
                    glog("[归还焦点] \(closedName) 已无可见窗(\(reason)) → 归还到 \(target.ownerName) wid=\(target.wid) · \(outcome.diagnosticSummary)")
                    let bid = NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier
                    MruEvidence.shared.bump(target.pid, bundleID: bid)
                    if let targetScreen = ScreenWindowIndex.screen(owning: target.bounds) {
                        ScreenRecency.shared.record(pid: target.pid, bundleID: bid, on: targetScreen)
                    }
                    WindowFocuser.focus(window: target)
                }
            }
        }
    }

    private struct ProbeOutcome: Sendable {
        let facts: FocusReturnPolicy.ProbeFacts
        let returnTarget: WindowRecord?
        let activeSpaceIsFullscreen: Bool
        let trackedWindowScreenFrame: CGRect?
        let guardBlockReason: String?
        let diagnosticSummary: String
    }

    /// 后台线程一次 `CGWindowList` 快照完成五层防护判定与兜底目标解析：
    /// 1. 快路径命中已核验真窗；
    /// 2. `filterTrustedOnScreenWIDs` 结合 AX 过滤空壳/最小化窗；
    /// 3. AX 兜底（AX 无响应或仍有非最小化真窗/全屏窗，并回传 `axPresence?.realWIDs`）；
    /// 4. 跨 Space 存活兜底 #1（`liveSpaceCandidateWIDs` 减最小化窗走 `anyWindowHasLiveSpace`）；
    /// 5. 跨 Space 存活兜底 #2（冷启动/空缓存时仅命中 `type == 4` 原生全屏 Space 实窗）。
    private nonisolated static func evaluateOnScreenState(
        pid: pid_t,
        ownPID: pid_t,
        mruOrder: [pid_t],
        screenQuartzFrames: [CGRect],
        preferredScreenFrame: CGRect?,
        knownRealWIDs: Set<CGWindowID>,
        liveSpaceCandidateWIDs: Set<CGWindowID>,
        previouslyFullscreen: Bool,
        forceAXCheck: Bool,
        resolveFallbackTarget: Bool
    ) -> ProbeOutcome {
        let activeSpaceIsFullscreen = WindowFocuser.isActiveSpaceFullscreen()

        guard let allInfos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return ProbeOutcome(
                facts: FocusReturnPolicy.ProbeFacts(
                    hasVisibleNormalWindow: true,
                    hasFullscreenEvidence: previouslyFullscreen || activeSpaceIsFullscreen,
                    verifiedRealWIDs: knownRealWIDs,
                    isFastPath: true,
                    hasPopupOrModal: false
                ),
                returnTarget: nil,
                activeSpaceIsFullscreen: activeSpaceIsFullscreen,
                trackedWindowScreenFrame: nil,
                guardBlockReason: nil,
                diagnosticSummary: ""
            )
        }

        var normalWindows: [(wid: CGWindowID, bounds: CGRect)] = []
        var hasPopupOrModal = false

        for info in allInfos {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == pid,
                  let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else { continue }

            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            if alpha <= 0.05 { continue }

            if layer == 0 {
                if bounds.width >= 50, bounds.height >= 50 {
                    normalWindows.append((wid: wid, bounds: bounds))
                }
            } else if layer > 0, layer <= 101, layer != 25 {
                // layer 25 为顶部状态栏图标（如微信菜单栏图标），必须排除；
                // layer 3（浮窗/语音通话条）、8（模态弹窗）、101（下拉/右键菜单）视为仍在交互中
                if bounds.width >= 80, bounds.height >= 40 {
                    hasPopupOrModal = true
                }
            }
        }

        let trackedWindowScreenFrame = normalWindows.first.flatMap {
            owningScreenFrame(for: $0.bounds, screenQuartzFrames: screenQuartzFrames)
        }

        // 1. 快速通路：若此前已通过 AX 核验的真实窗口此刻仍在屏幕可见列表中，无需每次鼠标点击重复打跨进程 AX IPC。
        // ★ 2026-12-08 病例（刘海屏 Chrome 全屏窗高 1084 < 整屏 1117）：
        //   快路径没查 AX，绝不能拿 `coversScreen == false` 把此前 AX 已证实的 `hadFullscreenWindow` 抹成 false。
        if !forceAXCheck, !knownRealWIDs.isEmpty {
            let stillOnScreenReal = normalWindows.filter { knownRealWIDs.contains($0.wid) }
            if !stillOnScreenReal.isEmpty {
                let coversScreen = stillOnScreenReal.contains { coversAnyScreen($0.bounds, screenQuartzFrames: screenQuartzFrames) }
                let realScreenFrame = stillOnScreenReal.first.flatMap {
                    owningScreenFrame(for: $0.bounds, screenQuartzFrames: screenQuartzFrames)
                }
                return ProbeOutcome(
                    facts: FocusReturnPolicy.ProbeFacts(
                        hasVisibleNormalWindow: true,
                        hasFullscreenEvidence: previouslyFullscreen || coversScreen || activeSpaceIsFullscreen,
                        verifiedRealWIDs: Set(stillOnScreenReal.map(\.wid)),
                        isFastPath: true,
                        hasPopupOrModal: hasPopupOrModal
                    ),
                    returnTarget: nil,
                    activeSpaceIsFullscreen: activeSpaceIsFullscreen,
                    trackedWindowScreenFrame: realScreenFrame ?? trackedWindowScreenFrame,
                    guardBlockReason: nil,
                    diagnosticSummary: ""
                )
            }
        }

        let axPresence = AXWindowList.windowPresence(ofPID: pid)

        // 2. 在屏可信窗过滤：结合 AX 剔除已知无标题 AXUnknown 空壳窗与动画中的已最小化窗
        if !normalWindows.isEmpty {
            let trustedWIDs = FocusReturnPolicy.filterTrustedOnScreenWIDs(
                cgNormalWIDs: Set(normalWindows.map(\.wid)),
                axRealWIDs: axPresence?.realWIDs ?? [],
                axGhosts: axPresence?.ghosts ?? [],
                axMinimized: axPresence?.minimized ?? [],
                axAvailable: axPresence != nil
            )
            if !trustedWIDs.isEmpty {
                let trustedWindows = normalWindows.filter { trustedWIDs.contains($0.wid) }
                let coversScreen = trustedWindows.contains {
                    coversAnyScreen($0.bounds, screenQuartzFrames: screenQuartzFrames)
                }
                let trustedScreenFrame = trustedWindows.first.flatMap {
                    owningScreenFrame(for: $0.bounds, screenQuartzFrames: screenQuartzFrames)
                }
                return ProbeOutcome(
                    facts: FocusReturnPolicy.ProbeFacts(
                        hasVisibleNormalWindow: true,
                        hasFullscreenEvidence: (axPresence?.hasFullscreenWindow ?? previouslyFullscreen) || coversScreen || activeSpaceIsFullscreen,
                        verifiedRealWIDs: trustedWIDs,
                        isFastPath: false,
                        hasPopupOrModal: hasPopupOrModal
                    ),
                    returnTarget: nil,
                    activeSpaceIsFullscreen: activeSpaceIsFullscreen,
                    trackedWindowScreenFrame: trustedScreenFrame ?? trackedWindowScreenFrame,
                    guardBlockReason: nil,
                    diagnosticSummary: ""
                )
            }
        }

        // 3. AX 兜底（无论 normalWindows 为空还是只剩覆层/空壳/最小化窗）：
        // ★ 2026-11-29 & 2026-12-08 病例（Chrome 退出全屏被误切回上一个 App）：
        //   全屏退出动画中途主窗短暂离开 `.optionOnScreenOnly`，但 AX 仍可见真窗或全屏窗；
        //   必须同时把 `axPresence?.realWIDs` 回传，确保后续切 Space 或过渡期间保留真实窗口 ID。
        if axPresence == nil || axPresence?.hasRealNonMinimizedWindow == true || axPresence?.hasFullscreenWindow == true {
            return ProbeOutcome(
                facts: FocusReturnPolicy.ProbeFacts(
                    hasVisibleNormalWindow: true,
                    hasFullscreenEvidence: (axPresence?.hasFullscreenWindow ?? previouslyFullscreen) || activeSpaceIsFullscreen,
                    verifiedRealWIDs: axPresence?.realWIDs ?? [],
                    isFastPath: false,
                    hasPopupOrModal: hasPopupOrModal
                ),
                returnTarget: nil,
                activeSpaceIsFullscreen: activeSpaceIsFullscreen,
                trackedWindowScreenFrame: trackedWindowScreenFrame,
                guardBlockReason: nil,
                diagnosticSummary: ""
            )
        }

        let diagnosticSummary = "cg=\(normalWindows.count) axReal=\(axPresence?.realWIDs.count ?? -1) axMin=\(axPresence?.minimized.count ?? -1) known=\(liveSpaceCandidateWIDs.sorted()) fsSpace=\(activeSpaceIsFullscreen) prevFS=\(previouslyFullscreen)"

        // 4. 跨 Space 存活兜底 #1（已知实窗 ∪ 切 Space 继承候选，剔除最小化窗）：
        // ★ 2026-12-08 根治（Chrome 进/出全屏 Space 动画中途被误归还到上一个 App）：
        //   `isFastPath: true` 保留 `transitionCandidateWIDs`，直到真窗重新回到当前在屏视图。
        let surviving = liveSpaceCandidateWIDs.subtracting(axPresence?.minimized ?? [])
        if !surviving.isEmpty, WindowFocuser.anyWindowHasLiveSpace(surviving) {
            return ProbeOutcome(
                facts: FocusReturnPolicy.ProbeFacts(
                    hasVisibleNormalWindow: true,
                    hasFullscreenEvidence: true,
                    verifiedRealWIDs: surviving,
                    isFastPath: true,
                    hasPopupOrModal: hasPopupOrModal
                ),
                returnTarget: nil,
                activeSpaceIsFullscreen: activeSpaceIsFullscreen,
                trackedWindowScreenFrame: trackedWindowScreenFrame,
                guardBlockReason: "跨Space实窗存活 surviving=\(surviving.sorted())",
                diagnosticSummary: diagnosticSummary
            )
        }

        // 5. 跨 Space 存活兜底 #2（冷启动 / 空缓存全屏 Space 兜底）：
        //   仅命中 `type == 4` 原生全屏 Space，绝不误伤普通桌面 Space 的隐藏辅助窗（如 Chrome 查找栏）。
        var allSpaceCandidates = Set<CGWindowID>()
        if let allSpaceInfos = CGWindowListCopyWindowInfo([], kCGNullWindowID) as? [[String: Any]] {
            let excludedWIDs = (axPresence?.minimized ?? []).union(axPresence?.ghosts ?? [])
            for info in allSpaceInfos {
                guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                      ownerPID == pid,
                      let wid = info[kCGWindowNumber as String] as? CGWindowID,
                      !excludedWIDs.contains(wid),
                      let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                      let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict),
                      bounds.width >= 50, bounds.height >= 50 else { continue }
                let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
                if alpha <= 0.05 { continue }
                allSpaceCandidates.insert(wid)
            }
        }
        if !allSpaceCandidates.isEmpty, WindowFocuser.anyWindowOnFullscreenSpace(allSpaceCandidates) {
            return ProbeOutcome(
                facts: FocusReturnPolicy.ProbeFacts(
                    hasVisibleNormalWindow: true,
                    hasFullscreenEvidence: true,
                    verifiedRealWIDs: [],
                    isFastPath: true,
                    hasPopupOrModal: hasPopupOrModal
                ),
                returnTarget: nil,
                activeSpaceIsFullscreen: activeSpaceIsFullscreen,
                trackedWindowScreenFrame: trackedWindowScreenFrame,
                guardBlockReason: "全屏Space实窗存活 candidates=\(allSpaceCandidates.sorted())",
                diagnosticSummary: diagnosticSummary
            )
        }

        let target = (resolveFallbackTarget && !hasPopupOrModal)
            ? pickReturnTarget(
                excludingPID: pid,
                ownPID: ownPID,
                mruOrder: mruOrder,
                allInfos: allInfos,
                screenQuartzFrames: screenQuartzFrames,
                preferredScreenFrame: preferredScreenFrame
            )
            : nil
        return ProbeOutcome(
            facts: FocusReturnPolicy.ProbeFacts(
                hasVisibleNormalWindow: false,
                hasFullscreenEvidence: false,
                verifiedRealWIDs: [],
                isFastPath: false,
                hasPopupOrModal: hasPopupOrModal
            ),
            returnTarget: target,
            activeSpaceIsFullscreen: activeSpaceIsFullscreen,
            trackedWindowScreenFrame: trackedWindowScreenFrame,
            guardBlockReason: nil,
            diagnosticSummary: diagnosticSummary
        )
    }

    private nonisolated static func owningScreenFrame(
        for bounds: CGRect,
        screenQuartzFrames: [CGRect]
    ) -> CGRect? {
        screenQuartzFrames.max { a, b in
            let ra = bounds.intersection(a)
            let rb = bounds.intersection(b)
            let aa = ra.isNull ? 0 : ra.width * ra.height
            let ab = rb.isNull ? 0 : rb.width * rb.height
            return aa < ab
        }
    }

    private nonisolated static func coversAnyScreen(_ bounds: CGRect, screenQuartzFrames: [CGRect]) -> Bool {
        screenQuartzFrames.contains { frame in
            bounds.width >= frame.width - 2 && bounds.height >= frame.height - 2
                && abs(bounds.midX - frame.midX) < 2 && abs(bounds.midY - frame.midY) < 2
        }
    }

    private nonisolated static func selectCandidateWindow(
        candidateOrder: [pid_t],
        windowsByPID: [pid_t: [WindowRecord]],
        restrictedToScreen preferredScreenFrame: CGRect?,
        screenQuartzFrames: [CGRect]
    ) -> WindowRecord? {
        for candidatePID in candidateOrder {
            guard let allRecords = windowsByPID[candidatePID], !allRecords.isEmpty else { continue }
            let records: [WindowRecord]
            if let preferredScreenFrame {
                records = allRecords.filter {
                    owningScreenFrame(for: $0.bounds, screenQuartzFrames: screenQuartzFrames)?.equalTo(preferredScreenFrame) == true
                }
                guard !records.isEmpty else { continue }
            } else {
                records = allRecords
            }
            // 最前窗有明确标题时直接落焦，省掉对 Chrome/IDEA 的跨进程 AX IPC（约 15–50ms）；
            // 若最前窗是 "(无标题)"（哪怕只有一扇），仍须经过 AX admission 校验，
            // 防止纯空壳幽灵窗被误选为回焦目标。
            if records[0].title != "(无标题)" {
                return records[0]
            }
            if let admission = AXWindowList.admission(ofPID: candidatePID) {
                if let valid = records.first(where: { admission.admitted.contains($0.wid) }) {
                    return valid
                }
                continue
            }
            return records[0]
        }
        return nil
    }

    private nonisolated static func pickReturnTarget(
        excludingPID closedPID: pid_t,
        ownPID: pid_t,
        mruOrder: [pid_t],
        allInfos: [[String: Any]],
        screenQuartzFrames: [CGRect],
        preferredScreenFrame: CGRect?
    ) -> WindowRecord? {
        let runningApps = NSWorkspace.shared.runningApplications
        var regularAppByPID: [pid_t: NSRunningApplication] = [:]
        for app in runningApps {
            guard app.activationPolicy == .regular,
                  !app.isTerminated,
                  !app.isHidden,
                  app.processIdentifier != closedPID,
                  app.processIdentifier != ownPID else { continue }
            regularAppByPID[app.processIdentifier] = app
        }

        // 收集所有其他常规应用的在屏普通窗，保持 CGWindowList 从前到后的 Z 序
        var windowsByPID: [pid_t: [WindowRecord]] = [:]
        var zOrderPIDs: [pid_t] = []
        var seenPIDs = Set<pid_t>()

        for info in allInfos {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let app = regularAppByPID[pid],
                  let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 50, bounds.height >= 50 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            if alpha <= 0.05 { continue }

            let owner = (info[kCGWindowOwnerName as String] as? String) ?? app.localizedName ?? "(未知应用)"
            let title = (info[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "(无标题)"
            let record = WindowRecord(wid: wid, pid: pid, ownerName: owner, title: title, bounds: bounds)
            windowsByPID[pid, default: []].append(record)
            if seenPIDs.insert(pid).inserted {
                zOrderPIDs.append(pid)
            }
        }

        // 先按 MRU 顺序（上一个激活的应用）查找，若 Glance 刚启动尚未积攒历史则回退到屏幕 Z 序
        var candidateOrder: [pid_t] = []
        var added = Set<pid_t>()
        for pid in mruOrder where windowsByPID[pid] != nil {
            if added.insert(pid).inserted { candidateOrder.append(pid) }
        }
        for pid in zOrderPIDs {
            if added.insert(pid).inserted { candidateOrder.append(pid) }
        }

        // 优先从被关窗 App 所在语境屏的候选中选回焦目标（不轻易双屏跨屏抢焦），本屏无候选时才退回其余屏。
        if let preferredScreenFrame, screenQuartzFrames.count > 1,
           let sameScreenTarget = selectCandidateWindow(
               candidateOrder: candidateOrder,
               windowsByPID: windowsByPID,
               restrictedToScreen: preferredScreenFrame,
               screenQuartzFrames: screenQuartzFrames
           ) {
            return sameScreenTarget
        }
        return selectCandidateWindow(
            candidateOrder: candidateOrder,
            windowsByPID: windowsByPID,
            restrictedToScreen: nil,
            screenQuartzFrames: screenQuartzFrames
        )
    }
}
