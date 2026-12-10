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

    private static let axDebounceInterval: TimeInterval = 0.02
    private static let inputDebounceInterval: TimeInterval = 0.09
    /// 全屏退出（如 Chrome 视频全屏按 ESC）会伴随 ~350–500ms 的 Space 动画与临时辅助窗销毁，
    /// 期间 `.optionOnScreenOnly` 会短暂看不到主窗；改用长防抖等 Space 动画落定再判定，绝不误切走。
    private static let fullscreenSettleInterval: TimeInterval = 0.65
    private static let spaceChangeGraceSeconds: TimeInterval = 1.0
    private static let restoreCooldownSeconds: TimeInterval = 0.45

    private let probeQueue = DispatchQueue(label: "glance.focus-return", qos: .userInteractive)

    private var started = false
    private var enabled = false
    private var trackedPID: pid_t?
    private var generation: UInt64 = 0
    private var hadVisibleWindow = false
    private var hadFullscreenWindow = false
    /// 当前跟踪的前台应用已通过 AX 核验为真实非最小化的在屏窗口 ID 集合；
    /// 鼠标点击后只要其中任一真窗仍在屏即 0 次 AX IPC 快速放行，避免频繁占用前台进程 AX 队列拖慢 ⌘Tab。
    private var knownRealWindowIDs: Set<CGWindowID> = []
    private var lastSpaceChangeAt: CFAbsoluteTime = 0
    private var lastRestoreAt: CFAbsoluteTime = 0

    private var hubToken: FrontmostAXHub.SubscriptionToken?
    private var globalEventMonitor: Any?

    private var pendingDebounce: DispatchWorkItem?
    private var pendingDebounceDeadline: CFAbsoluteTime = 0
    private var activationProbes: [DispatchWorkItem] = []

    private init() {}

    func start() {
        guard !started else { return }
        started = true

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleActiveSpaceChanged()
            }
        }
        NotificationCenter.default.addObserver(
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

    // MARK: - 开关同步

    private func syncEnabledState() {
        let shouldEnable = Keys.autoReturnFocus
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
        lastSpaceChangeAt = CFAbsoluteTimeGetCurrent()
        pendingDebounce?.cancel()
        pendingDebounce = nil
        pendingDebounceDeadline = 0
        guard enabled else { return }
        // 切桌面后重新以当前桌面事实校准，不把切 Space 误判为关窗
        hadVisibleWindow = false
        hadFullscreenWindow = false
        knownRealWindowIDs.removeAll()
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
        hadVisibleWindow = false
        hadFullscreenWindow = false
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
            if hadVisibleWindow {
                let delay = hadFullscreenWindow ? Self.fullscreenSettleInterval : Self.axDebounceInterval
                scheduleDisappearanceCheck(for: pid, generation: currentGen, delay: delay, reason: notification)
            } else {
                probeVisibility(for: pid, generation: currentGen, allowReturnFocus: false)
            }
        case kAXUIElementDestroyedNotification as String,
             kAXWindowMiniaturizedNotification as String:
            if hadVisibleWindow {
                let delay = hadFullscreenWindow ? Self.fullscreenSettleInterval : Self.axDebounceInterval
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
        if hadVisibleWindow {
            let delay = hadFullscreenWindow ? Self.fullscreenSettleInterval : Self.inputDebounceInterval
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
        hadVisibleWindow = false
        hadFullscreenWindow = false
        knownRealWindowIDs.removeAll()
    }

    // MARK: - 可见性探测与归还决策

    private func scheduleInitialVisibilityProbes(
        for pid: pid_t,
        generation: UInt64,
        refreshFullscreenAfterVisible: Bool
    ) {
        for item in activationProbes { item.cancel() }
        activationProbes.removeAll()

        for delay in [0.0, 0.25, 0.7] {
            let work = DispatchWorkItem { [weak self] in
                guard let self,
                      self.enabled,
                      self.trackedPID == pid,
                      self.generation == generation else { return }
                if self.hadVisibleWindow && !(refreshFullscreenAfterVisible && !self.hadFullscreenWindow) {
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
              trackedPID == pid,
              self.generation == generation,
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == pid,
              !front.isTerminated,
              front.activationPolicy == .regular else { return }

        if allowReturnFocus {
            guard hadVisibleWindow,
                  !isInteractionBusy(),
                  NSEvent.pressedMouseButtons == 0 else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastSpaceChangeAt < Self.spaceChangeGraceSeconds { return }
            if now - lastRestoreAt < Self.restoreCooldownSeconds { return }
        }

        let mruSnapshot = MruEvidence.shared.order
        let screenQuartzFrames = NSScreen.screens.map { WindowEnumerator.quartzFrame(of: $0) }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let closedName = front.localizedName ?? "?"
        let knownRealSnapshot = knownRealWindowIDs
        let previouslyFullscreen = hadFullscreenWindow
        let forceAXCheck = !hadVisibleWindow || !allowReturnFocus

        probeQueue.async { [weak self] in
            let outcome = Self.evaluateOnScreenState(
                pid: pid,
                ownPID: ownPID,
                mruOrder: mruSnapshot,
                screenQuartzFrames: screenQuartzFrames,
                knownRealWIDs: knownRealSnapshot,
                previouslyFullscreen: previouslyFullscreen,
                forceAXCheck: forceAXCheck,
                resolveFallbackTarget: allowReturnFocus
            )
            DispatchQueue.main.async {
                guard let self,
                      self.enabled,
                      self.trackedPID == pid,
                      self.generation == generation else { return }

                if outcome.hasVisibleNormalWindow {
                    self.hadFullscreenWindow = outcome.hasFullscreenWindow
                    if !outcome.verifiedRealWIDs.isEmpty {
                        self.knownRealWindowIDs = outcome.verifiedRealWIDs
                    }
                    if !self.hadVisibleWindow {
                        self.hadVisibleWindow = true
                        if !outcome.hasFullscreenWindow {
                            // 普通窗已确认；若仍在切 Space 后补查全屏态则保留探针
                        } else {
                            for item in self.activationProbes { item.cancel() }
                            self.activationProbes.removeAll()
                        }
                    }
                    return
                }

                self.knownRealWindowIDs.removeAll()

                guard allowReturnFocus,
                      self.hadVisibleWindow,
                      !outcome.hasPopupOrModal,
                      !self.isInteractionBusy(),
                      NSEvent.pressedMouseButtons == 0,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                    return
                }

                let now = CFAbsoluteTimeGetCurrent()
                if now - self.lastSpaceChangeAt < Self.spaceChangeGraceSeconds { return }
                if now - self.lastRestoreAt < Self.restoreCooldownSeconds { return }

                guard let target = outcome.returnTarget else { return }

                self.hadVisibleWindow = false
                self.hadFullscreenWindow = false
                self.lastRestoreAt = now
                glog("[归还焦点] \(closedName) 已无可见窗(\(reason)) → 归还到 \(target.ownerName) wid=\(target.wid)")
                WindowFocuser.focus(window: target)
            }
        }
    }

    private struct ProbeOutcome: Sendable {
        let hasVisibleNormalWindow: Bool
        let hasFullscreenWindow: Bool
        let hasPopupOrModal: Bool
        let verifiedRealWIDs: Set<CGWindowID>
        let returnTarget: WindowRecord?
    }

    /// 后台线程一次 `CGWindowList` 快照完成两件事：
    /// 1. 判定 `pid` 在当前桌面是否仍有可见普通窗、全屏窗或弹窗/浮窗/菜单；
    /// 2. 仅当已 0 窗（且 AX 同样确认无非最小化真窗）并需要归还时，按 `mruOrder`（兜底在屏 Z 序）解析目标窗口。
    private nonisolated static func evaluateOnScreenState(
        pid: pid_t,
        ownPID: pid_t,
        mruOrder: [pid_t],
        screenQuartzFrames: [CGRect],
        knownRealWIDs: Set<CGWindowID>,
        previouslyFullscreen: Bool,
        forceAXCheck: Bool,
        resolveFallbackTarget: Bool
    ) -> ProbeOutcome {
        guard let allInfos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return ProbeOutcome(hasVisibleNormalWindow: true, hasFullscreenWindow: false, hasPopupOrModal: false, verifiedRealWIDs: knownRealWIDs, returnTarget: nil)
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

        // 快速通路：若此前已通过 AX 核验的真实窗口此刻仍在屏幕可见列表中，无需每次鼠标点击重复打跨进程 AX IPC。
        // ★ 2026-12-08 病例（刘海屏 Chrome 全屏窗高 1084 < 整屏 1117）：
        //   快路径没查 AX，绝不能拿 `coversScreen == false` 把此前 AX 已证实的 `hadFullscreenWindow` 抹成 false，
        //   否则退出全屏时防抖会从 650ms 退化为 20ms/90ms，在 Space 过渡动画中途提前裁决。
        if !forceAXCheck, !knownRealWIDs.isEmpty {
            let stillOnScreenReal = normalWindows.filter { knownRealWIDs.contains($0.wid) }
            if !stillOnScreenReal.isEmpty {
                let coversScreen = normalWindows.contains { coversAnyScreen($0.bounds, screenQuartzFrames: screenQuartzFrames) }
                return ProbeOutcome(
                    hasVisibleNormalWindow: true,
                    hasFullscreenWindow: previouslyFullscreen || coversScreen,
                    hasPopupOrModal: hasPopupOrModal,
                    verifiedRealWIDs: Set(stillOnScreenReal.map(\.wid)),
                    returnTarget: nil
                )
            }
        }

        let axPresence = AXWindowList.windowPresence(ofPID: pid)

        if !normalWindows.isEmpty {
            // 剔除已知无标题 AXUnknown 空壳窗与动画中的已最小化窗；AX 无响应时保守视为仍有窗
            if let axPresence {
                let realWindows = normalWindows.filter {
                    !axPresence.ghosts.contains($0.wid) && !axPresence.minimized.contains($0.wid)
                }
                if !realWindows.isEmpty {
                    let coversScreen = realWindows.contains { coversAnyScreen($0.bounds, screenQuartzFrames: screenQuartzFrames) }
                    return ProbeOutcome(
                        hasVisibleNormalWindow: true,
                        hasFullscreenWindow: axPresence.hasFullscreenWindow || coversScreen,
                        hasPopupOrModal: hasPopupOrModal,
                        verifiedRealWIDs: Set(realWindows.map(\.wid)),
                        returnTarget: nil
                    )
                }
            } else {
                let coversScreen = normalWindows.contains { coversAnyScreen($0.bounds, screenQuartzFrames: screenQuartzFrames) }
                return ProbeOutcome(
                    hasVisibleNormalWindow: true,
                    hasFullscreenWindow: previouslyFullscreen || coversScreen,
                    hasPopupOrModal: hasPopupOrModal,
                    verifiedRealWIDs: Set(normalWindows.map(\.wid)),
                    returnTarget: nil
                )
            }
        }

        // ★ 2026-11-29 & 2026-12-08 病例（Chrome 退出全屏被误切回上一个 App）：
        //   全屏退出动画中途，主窗短暂离开 `.optionOnScreenOnly`，但 Chrome 的 `AXUnknown` 辅助/工具栏空壳窗
        //   （如 1728×115）仍在 `normalWindows` 里；此前这条兜底写在 `else` 里，空壳窗被滤空后直接跳过兜底 ✗。
        //   只要当前屏没有真实普通窗（无论 `normalWindows` 为空还是只剩空壳/已最小化窗），都必须核对 AX：
        //   只要 AX 无响应或明确仍有非最小化真窗 / 全屏窗，就绝不误判为“已关光窗口”。
        if axPresence == nil || axPresence?.hasRealNonMinimizedWindow == true || axPresence?.hasFullscreenWindow == true {
            return ProbeOutcome(
                hasVisibleNormalWindow: true,
                hasFullscreenWindow: axPresence?.hasFullscreenWindow ?? previouslyFullscreen,
                hasPopupOrModal: hasPopupOrModal,
                verifiedRealWIDs: [],
                returnTarget: nil
            )
        }

        // ★ 2026-12-08 根治（Chrome 进/出全屏 Space 动画中途被误归还到上一个 App）：
        //   macOS 上 `.optionOnScreenOnly` 与 `kAXWindowsAttribute` 都只列**当前 Space** 的窗口；
        //   当 Chrome 窗口在「桌面 Space ↔ 全屏 Space」过渡动画中途（`activeSpaceDidChangeNotification` 尚未到达前），
        //   两者会同时看不到主窗 `wid=116`，但该真窗并未被关闭或 `orderOut:`，在 WindowServer 侧仍归属活 Space（如 `[820]`）。
        //   对先前已由 AX 核验的真窗集合（剔除已最小化窗）做 `anyWindowHasLiveSpace` 核验：
        //   - 真关窗 / 微信 `orderOut:` ⇒ Space 集合为空 `[]`，放行立即归还；
        //   - 全屏进出跨 Space 过渡 ⇒ 仍在活 Space 上，绝不抢焦并保留 `knownRealWIDs` ✓
        let survivingCandidateWIDs = knownRealWIDs.subtracting(axPresence?.minimized ?? [])
        if !survivingCandidateWIDs.isEmpty, WindowFocuser.anyWindowHasLiveSpace(survivingCandidateWIDs) {
            return ProbeOutcome(
                hasVisibleNormalWindow: true,
                hasFullscreenWindow: true,
                hasPopupOrModal: hasPopupOrModal,
                verifiedRealWIDs: survivingCandidateWIDs,
                returnTarget: nil
            )
        }

        guard resolveFallbackTarget, !hasPopupOrModal else {
            return ProbeOutcome(hasVisibleNormalWindow: false, hasFullscreenWindow: false, hasPopupOrModal: hasPopupOrModal, verifiedRealWIDs: [], returnTarget: nil)
        }

        let target = pickReturnTarget(excludingPID: pid, ownPID: ownPID, mruOrder: mruOrder, allInfos: allInfos)
        return ProbeOutcome(hasVisibleNormalWindow: false, hasFullscreenWindow: false, hasPopupOrModal: false, verifiedRealWIDs: [], returnTarget: target)
    }

    private nonisolated static func coversAnyScreen(_ bounds: CGRect, screenQuartzFrames: [CGRect]) -> Bool {
        screenQuartzFrames.contains { frame in
            bounds.width >= frame.width - 2 && bounds.height >= frame.height - 2
                && abs(bounds.midX - frame.midX) < 2 && abs(bounds.midY - frame.midY) < 2
        }
    }

    private nonisolated static func pickReturnTarget(
        excludingPID closedPID: pid_t,
        ownPID: pid_t,
        mruOrder: [pid_t],
        allInfos: [[String: Any]]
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

        for candidatePID in candidateOrder {
            guard let records = windowsByPID[candidatePID], !records.isEmpty else { continue }
            // 仅一扇窗时 AX admission 的安全阀必放行；多窗且最前窗有明确标题时也直接落焦，
            // 省掉对 Chrome/IDEA 的跨进程 AX IPC（约 15–50ms）
            if records.count == 1 || records[0].title != "(无标题)" {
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
}
