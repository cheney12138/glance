import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import GlanceCore

/// 原生程序坞三层防钻出与卡死自愈守卫（见 ADR-0018）。
///
/// 职责边界：
/// - 子系统 A（主动边缘压制）：通过仅监听移动/拖拽事件的 `CGEventTap` 拦截对侧停靠边缘的过度推入，
///   消除屏边触碰与拖拽顶出原生 Dock 的机会（永不拦截点击、滚轮或键盘事件）；
/// - 子系统 B（逃逸/卡死后台看门狗）：在独立串行后台队列联合巡检 `CGWindowList` 与 `com.apple.dock` AX 树，
///   仅在确认越界入侵且非 Mission Control / Exposé / Launchpad、非用户 `⌥⌘D` 主动放行时，
///   经两步且持续时间达标的二次确认后触发 `NativeDockTakeover.forceRehideStuckDock` 自愈。
@MainActor
final class NativeDockGuard {
    static let shared = NativeDockGuard()

    /// 命中调度中心快捷键（`⌃↑` / `⌃↓` / `F3` / `⌥F3`）时在主线程回调，供上层即时收起自由排窗工作台。
    var onMissionControlShortcut: (() -> Void)?

    private init() {}

    // MARK: - 跨线程共享几何与控制状态（由 edgeLock 保护）

    private nonisolated let edgeLock = NSLock()
    private nonisolated(unsafe) var isGuardActive = false
    private nonisolated(unsafe) var tapRunning = false
    private nonisolated(unsafe) var keyTapRunning = false
    private nonisolated(unsafe) var cachedEventTap: CFMachPort?
    private nonisolated(unsafe) var cachedKeyTap: CFMachPort?
    private nonisolated(unsafe) var cachedParkedEdge: ParkedDockEdge?
    private nonisolated(unsafe) var cachedDisplayFrames: [CGRect] = []
    private nonisolated(unsafe) var cachedParkedOrientation = ""
    private nonisolated(unsafe) var cachedGlancePosition: DockPosition = .bottom
    private nonisolated(unsafe) var guardGeneration: UInt64 = 0
    private nonisolated(unsafe) var lastEdgeContactProbeTime: CFAbsoluteTime = 0

    // MARK: - 主线程生命周期状态

    private var isRunning = false
    private var currentGlancePosition: DockPosition = .bottom
    private var activeTapSession: TapThreadSession?
    private var screenObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var observerProbeWorkItems: [DispatchWorkItem] = []

    // MARK: - 后台巡检队列状态（仅在 probeQueue 上访问）

    private nonisolated let probeQueue = DispatchQueue(label: "glance.dock.nativeGuard.probe", qos: .utility)
    private nonisolated(unsafe) var safetyTimer: DispatchSourceTimer?
    private nonisolated(unsafe) var edgeContactWorkItems: [DispatchWorkItem] = []
    private nonisolated(unsafe) var intrusionConfirmWorkItem: DispatchWorkItem?
    private nonisolated(unsafe) var consecutiveIntrusionCount = 0
    private nonisolated(unsafe) var firstIntrusionAt: Double?
    private nonisolated(unsafe) var lastRecoveryAt: Double?
    private nonisolated(unsafe) var manualEscapeActive = false
    private nonisolated(unsafe) var lastManualToggleAt: Double?
    private nonisolated(unsafe) var lastAutoHideRestoreAt: Double?
    private nonisolated(unsafe) var manualToggleConfirmWorkItem: DispatchWorkItem?
    private nonisolated(unsafe) var autoHideRestoreVerifyWorkItem: DispatchWorkItem?
    private nonisolated(unsafe) var missionControlWatchTimer: DispatchSourceTimer?
    private nonisolated(unsafe) var missionControlWatchDeadline: CFAbsoluteTime = 0
    private nonisolated(unsafe) var missionControlActiveSince: CFAbsoluteTime?
    private nonisolated(unsafe) var wasInMissionControl = false
    private nonisolated(unsafe) var postMissionControlWorkItems: [DispatchWorkItem] = []

    private nonisolated static let safetyTimerIntervalSeconds: TimeInterval = 3.0
    /// 必须大于边缘接触首拍/次拍探针延迟（0.18s / 0.42s），彻底消除持续移鼠标时探针被反复取消饿死的竞态。
    private nonisolated static let edgeContactThrottleSeconds: CFAbsoluteTime = 0.48
    private nonisolated static let intrusionConfirmDelaySeconds: TimeInterval = 0.20
    private nonisolated static let autoHideRestoreVerifyDelaySeconds: TimeInterval = 0.35
    private nonisolated static let manualToggleConfirmDelaySeconds: TimeInterval = 0.20
    private nonisolated static let missionControlWatchIntervalSeconds: TimeInterval = 0.25
    private nonisolated static let missionControlWatchGraceSeconds: CFAbsoluteTime = 2.5
    private nonisolated static let missionControlWatchMaxDurationSeconds: CFAbsoluteTime = 120.0

    // MARK: - 公开生命周期

    func start(glancePosition: DockPosition) {
        currentGlancePosition = glancePosition
        refreshGeometry(glancePosition: glancePosition)

        if isRunning {
            edgeLock.lock()
            let activeGeneration = guardGeneration
            edgeLock.unlock()
            if let session = activeTapSession, session.requestInstallMissingTaps() {
                // 已有活跃后台 tap 线程，已投递补装检查（例如后续才授予辅助功能权限）
            } else {
                startTapThread(generation: activeGeneration)
            }
            probeQueue.async { [weak self] in
                self?.resetConsecutiveCountOnQueue()
            }
            return
        }

        isRunning = true
        edgeLock.lock()
        isGuardActive = true
        guardGeneration &+= 1
        let activeGeneration = guardGeneration
        edgeLock.unlock()

        startTapThread(generation: activeGeneration)
        installObservers()
        startSafetyTimer(generation: activeGeneration)
    }

    func stop() {
        isRunning = false

        edgeLock.lock()
        isGuardActive = false
        tapRunning = false
        keyTapRunning = false
        let tapToInvalidate = cachedEventTap
        cachedEventTap = nil
        let keyTapToInvalidate = cachedKeyTap
        cachedKeyTap = nil
        cachedParkedEdge = nil
        cachedDisplayFrames = []
        cachedParkedOrientation = ""
        lastEdgeContactProbeTime = 0
        guardGeneration &+= 1
        edgeLock.unlock()

        let sessionToStop = activeTapSession
        activeTapSession = nil

        let axTrusted = AXIsProcessTrusted()
        if let tap = tapToInvalidate {
            if axTrusted {
                CGEvent.tapEnable(tap: tap, enable: false)
            }
            CFMachPortInvalidate(tap)
        }
        if let kTap = keyTapToInvalidate {
            if axTrusted {
                CGEvent.tapEnable(tap: kTap, enable: false)
            }
            CFMachPortInvalidate(kTap)
        }

        sessionToStop?.requestStop()

        removeObservers()
        cancelObserverProbeWorkItems()

        safetyTimer?.cancel()
        safetyTimer = nil

        probeQueue.async { [weak self] in
            self?.resetProbeStateOnQueue()
        }
    }

    /// 供多指滑动放行与调度中心快捷键监听通知：启动/续期短周期调度中心盯防。
    nonisolated func notifySystemGesture(reason: String) {
        edgeLock.lock()
        let active = isGuardActive
        let generation = guardGeneration
        edgeLock.unlock()
        guard active else { return }

        probeQueue.async { [weak self] in
            self?.startMissionControlWatchOnQueue(reason: reason, generation: generation)
        }
    }

    // MARK: - 几何计算与同步

    private func refreshGeometry(glancePosition: DockPosition) {
        let frames = Self.currentQuartzDisplayFrames()
        let orientation = DockTakeoverPlan.parkedNativeOrientation(for: glancePosition)
        let edge = NativeDockGuardPolicy.parkedEdge(orientation: orientation, displayFrames: frames)

        edgeLock.lock()
        cachedDisplayFrames = frames
        cachedParkedOrientation = orientation
        cachedParkedEdge = edge
        cachedGlancePosition = glancePosition
        edgeLock.unlock()
    }

    private static func currentQuartzDisplayFrames() -> [CGRect] {
        let screens = NSScreen.screens
        guard let primaryHeight = (screens.first { $0.frame.origin == .zero } ?? screens.first)?.frame.height else {
            return []
        }
        return screens.map { s in
            let f = s.frame
            return CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
        }
    }

    // MARK: - 子系统 A：独立后台 CFRunLoop 线程与 CGEventTap 边缘推入抑制

    private func startTapThread(generation: UInt64) {
        activeTapSession?.requestStop()
        let session = TapThreadSession(generation: generation, owner: self)
        activeTapSession = session
        session.start()
    }

    fileprivate nonisolated func makeEventTap() -> CFMachPort? {
        let eventTypes: [CGEventType] = [
            .mouseMoved,
            .leftMouseDragged,
            .rightMouseDragged,
            .otherMouseDragged,
        ]
        let mask = eventTypes.reduce(CGEventMask(0)) { $0 | CGEventMask(1 << $1.rawValue) }

        // ★ 2026-12-28 病例（侧边滑动疯狂掉帧）：
        //   严禁把 120Hz `mouseMoved` / `*MouseDragged` 的 `.defaultTap` 挂到 `.cghidEventTap`！
        //   `.cghidEventTap` 直接串在 WindowServer 硬件光标管线上，既会在后台有 CPU 波动时拖慢整机光标，
        //   又会在边缘改写 `location` / 吞事件时与 HID 光标状态打架导致剧烈掉帧。
        //   统一留在 `.cgSessionEventTap`，原生全屏漏弹交由后台 `probeQueue`（零鼠标热路径开销）快速自愈 ✓
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: nativeDockGuardTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            glog("[Dock守卫] 创建边缘抑制 CGEventTap 失败（可能缺少辅助功能权限）")
            return nil
        }
        return tap
    }

    /// 只读键盘事件 tap（`.listenOnly`）：在 WindowServer 消费系统符号热键前被动观察
    /// `⌥⌘D`（用户主动唤起原生 Dock）与 `⌃↑`/`⌃↓`/`F3`（调度中心快捷键），绝不阻塞或修改任何按键。
    fileprivate nonisolated func makeKeyTap() -> CFMachPort? {
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        return CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: nativeDockGuardKeyTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )
    }

    fileprivate nonisolated func registerEventTap(_ tap: CFMachPort, generation: UInt64) -> Bool {
        edgeLock.lock()
        guard isGuardActive, guardGeneration == generation else {
            edgeLock.unlock()
            return false
        }
        cachedEventTap = tap
        tapRunning = true
        edgeLock.unlock()
        return true
    }

    fileprivate nonisolated func registerKeyTap(_ tap: CFMachPort, generation: UInt64) -> Bool {
        edgeLock.lock()
        guard isGuardActive, guardGeneration == generation else {
            edgeLock.unlock()
            return false
        }
        cachedKeyTap = tap
        keyTapRunning = true
        edgeLock.unlock()
        return true
    }

    fileprivate nonisolated func unregisterTaps(generation: UInt64) {
        edgeLock.lock()
        if guardGeneration == generation {
            cachedEventTap = nil
            tapRunning = false
            cachedKeyTap = nil
            keyTapRunning = false
        }
        edgeLock.unlock()
    }

    fileprivate nonisolated func handleKeyTapEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            edgeLock.lock()
            let shouldReenable = keyTapRunning
            let tap = cachedKeyTap
            edgeLock.unlock()
            if shouldReenable, let tap, AXIsProcessTrusted() {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }
        guard type == .keyDown else { return }
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        handleKeyDown(keyCode: keyCode, flags: event.flags)
    }

    fileprivate nonisolated func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            edgeLock.lock()
            let shouldReenable = tapRunning
            let tap = cachedEventTap
            edgeLock.unlock()
            if shouldReenable, let tap, AXIsProcessTrusted() {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        edgeLock.lock()
        let active = isGuardActive
        let edge = cachedParkedEdge
        edgeLock.unlock()

        guard active, let edge else {
            return Unmanaged.passUnretained(event)
        }

        let loc = event.location
        let dx = event.getDoubleValueField(.mouseEventDeltaX)
        let dy = event.getDoubleValueField(.mouseEventDeltaY)

        switch NativeDockGuardPolicy.evaluatePointerEvent(location: loc, deltaX: dx, deltaY: dy, edge: edge) {
        case .passThrough:
            if NativeDockGuardPolicy.isNearParkedEdge(location: loc, edge: edge) {
                scheduleEdgeContactProbeThrottled()
            }
            return Unmanaged.passUnretained(event)

        case .swallow:
            scheduleEdgeContactProbeThrottled()
            return nil

        case .clamp(let safePoint, let zeroDX, let zeroDY):
            scheduleEdgeContactProbeThrottled()
            event.location = safePoint
            if zeroDX {
                event.setIntegerValueField(.mouseEventDeltaX, value: 0)
                event.setDoubleValueField(.mouseEventDeltaX, value: 0)
            }
            if zeroDY {
                event.setIntegerValueField(.mouseEventDeltaY, value: 0)
                event.setDoubleValueField(.mouseEventDeltaY, value: 0)
            }
            return Unmanaged.passUnretained(event)
        }
    }

    private nonisolated func scheduleEdgeContactProbeThrottled() {
        let now = CFAbsoluteTimeGetCurrent()
        edgeLock.lock()
        guard isGuardActive, now - lastEdgeContactProbeTime >= Self.edgeContactThrottleSeconds else {
            edgeLock.unlock()
            return
        }
        lastEdgeContactProbeTime = now
        let generation = guardGeneration
        edgeLock.unlock()

        probeQueue.async { [weak self] in
            self?.scheduleEdgeContactWorkItemsOnQueue(generation: generation)
        }
    }

    // MARK: - 子系统 B：观察者、安全网定时器与后台探针

    private func installObservers() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleEnvironmentChanged(reason: "屏幕参数变化")
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        let wsNotifications: [(NSNotification.Name, String)] = [
            (NSWorkspace.activeSpaceDidChangeNotification, "切换Space"),
            (NSWorkspace.didWakeNotification, "系统唤醒"),
            (NSWorkspace.screensDidWakeNotification, "屏幕唤醒"),
        ]
        workspaceObservers = wsNotifications.map { name, reason in
            wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleEnvironmentChanged(reason: reason)
                }
            }
        }
    }

    private func removeObservers() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if !workspaceObservers.isEmpty {
            let wsCenter = NSWorkspace.shared.notificationCenter
            for token in workspaceObservers {
                wsCenter.removeObserver(token)
            }
            workspaceObservers.removeAll()
        }
    }

    private nonisolated func handleKeyDown(keyCode: UInt16, flags: CGEventFlags) {
        let cmd = flags.contains(.maskCommand)
        let opt = flags.contains(.maskAlternate)
        let ctrl = flags.contains(.maskControl)
        let shift = flags.contains(.maskShift)

        if NativeDockGuardPolicy.isNativeDockToggleShortcut(
            keyCode: keyCode,
            command: cmd,
            option: opt,
            control: ctrl,
            shift: shift
        ) {
            let now = CFAbsoluteTimeGetCurrent()
            edgeLock.lock()
            let active = isGuardActive
            let generation = guardGeneration
            edgeLock.unlock()
            guard active else { return }

            probeQueue.async { [weak self] in
                self?.recordManualToggleOnQueue(at: now, generation: generation)
            }
        } else if NativeDockGuardPolicy.isMissionControlShortcut(
            keyCode: keyCode,
            command: cmd,
            option: opt,
            control: ctrl,
            shift: shift
        ) {
            notifySystemGesture(reason: "调度中心快捷键")
            Task { @MainActor [weak self] in
                self?.onMissionControlShortcut?()
            }
        }
    }

    private func handleEnvironmentChanged(reason: String) {
        guard isRunning else { return }
        refreshGeometry(glancePosition: currentGlancePosition)

        edgeLock.lock()
        let generation = guardGeneration
        edgeLock.unlock()

        scheduleObserverProbes(reason: reason, generation: generation)
    }

    private func scheduleObserverProbes(reason: String, generation: UInt64) {
        cancelObserverProbeWorkItems()
        let delays: [TimeInterval] = [0.35, 0.9, 1.8]
        observerProbeWorkItems = delays.map { delay in
            let item = DispatchWorkItem { [weak self] in
                self?.runProbeOnQueue(reason: reason, generation: generation)
            }
            probeQueue.asyncAfter(deadline: .now() + delay, execute: item)
            return item
        }
    }

    private func cancelObserverProbeWorkItems() {
        for item in observerProbeWorkItems {
            item.cancel()
        }
        observerProbeWorkItems.removeAll()
    }

    private func startSafetyTimer(generation: UInt64) {
        safetyTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: probeQueue)
        timer.schedule(
            deadline: .now() + Self.safetyTimerIntervalSeconds,
            repeating: Self.safetyTimerIntervalSeconds,
            leeway: .seconds(1)
        )
        timer.setEventHandler { [weak self] in
            self?.runProbeOnQueue(reason: "定时巡检", generation: generation)
        }
        safetyTimer = timer
        timer.resume()
    }

    private nonisolated func scheduleEdgeContactWorkItemsOnQueue(generation: UInt64) {
        for item in edgeContactWorkItems {
            item.cancel()
        }
        edgeContactWorkItems.removeAll()

        // 首拍（0.18s）与次拍（0.42s）严格早于 `edgeContactThrottleSeconds`（0.48s），
        // 保证在屏边持续晃动鼠标时依然能跑完两次连续确认（活性保证），不发生无限重置饿死。
        let delays: [TimeInterval] = [0.18, 0.42, 0.95]
        edgeContactWorkItems = delays.map { delay in
            let item = DispatchWorkItem { [weak self] in
                self?.runProbeOnQueue(reason: "边缘接触复核", generation: generation)
            }
            probeQueue.asyncAfter(deadline: .now() + delay, execute: item)
            return item
        }
    }

    private nonisolated func scheduleIntrusionConfirmProbeOnQueue(generation: UInt64) {
        intrusionConfirmWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.intrusionConfirmWorkItem = nil
            self?.runProbeOnQueue(reason: "持续入侵二次确认", generation: generation)
        }
        intrusionConfirmWorkItem = item
        probeQueue.asyncAfter(deadline: .now() + Self.intrusionConfirmDelaySeconds, execute: item)
    }

    fileprivate nonisolated func isActiveGeneration(_ generation: UInt64) -> Bool {
        edgeLock.lock()
        let active = isGuardActive && guardGeneration == generation
        edgeLock.unlock()
        return active
    }

    private nonisolated func recordManualToggleOnQueue(at now: Double, generation: UInt64) {
        guard isActiveGeneration(generation) else { return }
        lastManualToggleAt = now
        manualToggleConfirmWorkItem?.cancel()
        autoHideRestoreVerifyWorkItem?.cancel()
        autoHideRestoreVerifyWorkItem = nil

        let confirmItem = DispatchWorkItem { [weak self] in
            guard let self, self.isActiveGeneration(generation) else { return }
            let autohideEnabled = Self.readAutoHideEnabled()
            if !autohideEnabled {
                self.manualEscapeActive = true
                self.resetConsecutiveCountOnQueue()
                glog("[Dock守卫] 检测到用户按下 ⌥⌘D，临时放行原生 Dock（再次按 ⌥⌘D 自动恢复拦截）")
            } else {
                self.manualEscapeActive = false
                self.lastManualToggleAt = nil
                self.resetConsecutiveCountOnQueue()
                if isTraceEnabled {
                    glog("[Dock守卫] 检测到用户再次按 ⌥⌘D 收起原生 Dock，恢复守卫")
                }
            }
        }
        manualToggleConfirmWorkItem = confirmItem
        probeQueue.asyncAfter(deadline: .now() + Self.manualToggleConfirmDelaySeconds, execute: confirmItem)
    }

    private nonisolated func startMissionControlWatchOnQueue(reason: String, generation: UInt64) {
        guard isActiveGeneration(generation) else { return }
        missionControlWatchDeadline = max(
            missionControlWatchDeadline,
            CFAbsoluteTimeGetCurrent() + Self.missionControlWatchGraceSeconds
        )
        guard missionControlWatchTimer == nil else { return }

        let timer = DispatchSource.makeTimerSource(queue: probeQueue)
        timer.schedule(
            deadline: .now() + Self.missionControlWatchIntervalSeconds,
            repeating: Self.missionControlWatchIntervalSeconds,
            leeway: .milliseconds(50)
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.isActiveGeneration(generation) else {
                self.stopMissionControlWatchOnQueue()
                return
            }
            self.runProbeOnQueue(reason: "调度中心盯防(\(reason))", generation: generation)

            let now = CFAbsoluteTimeGetCurrent()
            if !self.wasInMissionControl && now >= self.missionControlWatchDeadline {
                self.stopMissionControlWatchOnQueue()
                return
            }
            if let activeSince = self.missionControlActiveSince,
               now - activeSince >= Self.missionControlWatchMaxDurationSeconds {
                self.stopMissionControlWatchOnQueue()
            }
        }
        missionControlWatchTimer = timer
        timer.resume()
    }

    private nonisolated func stopMissionControlWatchOnQueue() {
        missionControlWatchTimer?.cancel()
        missionControlWatchTimer = nil
    }

    private nonisolated func schedulePostMissionControlProbesOnQueue(generation: UInt64) {
        for item in postMissionControlWorkItems {
            item.cancel()
        }
        postMissionControlWorkItems.removeAll()

        let delays: [TimeInterval] = [0.12, 0.34, 0.75]
        postMissionControlWorkItems = delays.map { delay in
            let item = DispatchWorkItem { [weak self] in
                self?.runProbeOnQueue(reason: "退出调度中心复核", generation: generation)
            }
            probeQueue.asyncAfter(deadline: .now() + delay, execute: item)
            return item
        }
    }

    private nonisolated func resetConsecutiveCountOnQueue() {
        consecutiveIntrusionCount = 0
        firstIntrusionAt = nil
        intrusionConfirmWorkItem?.cancel()
        intrusionConfirmWorkItem = nil
    }

    private nonisolated func resetProbeStateOnQueue() {
        consecutiveIntrusionCount = 0
        firstIntrusionAt = nil
        lastRecoveryAt = nil
        manualEscapeActive = false
        lastManualToggleAt = nil
        lastAutoHideRestoreAt = nil
        manualToggleConfirmWorkItem?.cancel()
        manualToggleConfirmWorkItem = nil
        autoHideRestoreVerifyWorkItem?.cancel()
        autoHideRestoreVerifyWorkItem = nil
        stopMissionControlWatchOnQueue()
        missionControlWatchDeadline = 0
        missionControlActiveSince = nil
        wasInMissionControl = false
        for item in postMissionControlWorkItems {
            item.cancel()
        }
        postMissionControlWorkItems.removeAll()
        for item in edgeContactWorkItems {
            item.cancel()
        }
        edgeContactWorkItems.removeAll()
        intrusionConfirmWorkItem?.cancel()
        intrusionConfirmWorkItem = nil
    }

    private nonisolated func runProbeOnQueue(reason: String, generation: UInt64) {
        edgeLock.lock()
        let active = isGuardActive && guardGeneration == generation
        let displayFrames = cachedDisplayFrames
        let parkedOrientation = cachedParkedOrientation
        let glancePos = cachedGlancePosition
        edgeLock.unlock()

        guard active, !displayFrames.isEmpty else { return }

        guard let dockPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier else {
            resetConsecutiveCountOnQueue()
            return
        }

        let cgInExpose = Self.detectMissionControlActive(dockPID: dockPID, displayFrames: displayFrames)
        let axState = cgInExpose ? nil : Self.inspectDockAXState(dockPID: dockPID)
        let inMissionControl = cgInExpose || (axState?.hasExposeOrLaunchpad == true)
        if inMissionControl {
            resetConsecutiveCountOnQueue()
            if !wasInMissionControl {
                wasInMissionControl = true
                missionControlActiveSince = CFAbsoluteTimeGetCurrent()
            }
            missionControlWatchDeadline = CFAbsoluteTimeGetCurrent() + Self.missionControlWatchGraceSeconds
            startMissionControlWatchOnQueue(reason: "调度中心活跃", generation: generation)
            return
        }

        if wasInMissionControl && !inMissionControl {
            wasInMissionControl = false
            missionControlActiveSince = nil
            schedulePostMissionControlProbesOnQueue(generation: generation)
        }

        let autohideEnabled = Self.readAutoHideEnabled()
        let now = CFAbsoluteTimeGetCurrent()
        switch NativeDockGuardPolicy.evaluateAutoHideState(
            autohideEnabled: autohideEnabled,
            manualEscapeActive: manualEscapeActive,
            now: now,
            lastManualToggleAt: lastManualToggleAt
        ) {
        case .healthy:
            if lastManualToggleAt == nil || (now - lastManualToggleAt!) >= NativeDockGuardPolicy.manualToggleGraceSeconds {
                manualEscapeActive = false
                lastManualToggleAt = nil
            }

        case .allowManualEscape:
            resetConsecutiveCountOnQueue()
            return

        case .restoreAutoHide:
            resetConsecutiveCountOnQueue()
            HIServicesDockBridge.setAutoHideEnabled?(true)
            let cooldownElapsed = lastAutoHideRestoreAt.map {
                now < $0 || now - $0 >= NativeDockGuardPolicy.recoveryCooldownSeconds
            } ?? true
            if cooldownElapsed {
                lastAutoHideRestoreAt = now
                glog("[Dock守卫] 检测到非 ⌥⌘D 导致的 autohide 漂移(\(reason)) ⇒ 自动拉回隐藏")
                autoHideRestoreVerifyWorkItem?.cancel()
                let verifyItem = DispatchWorkItem { [weak self] in
                    guard let self, self.isActiveGeneration(generation) else { return }
                    guard !Self.readAutoHideEnabled(), !self.manualEscapeActive else { return }
                    if let lastToggle = self.lastManualToggleAt,
                       CFAbsoluteTimeGetCurrent() - lastToggle < NativeDockGuardPolicy.manualToggleGraceSeconds {
                        return
                    }
                    Task { @MainActor [weak self] in
                        guard let self, self.isRunning else { return }
                        NativeDockTakeover.verifyAndReapplyIfNeeded(glancePosition: glancePos)
                    }
                }
                autoHideRestoreVerifyWorkItem = verifyItem
                probeQueue.asyncAfter(deadline: .now() + Self.autoHideRestoreVerifyDelaySeconds, execute: verifyItem)
            }
            return
        }

        let dockListFrame = axState?.listFrame
        let axIntruding = dockListFrame.map {
            NativeDockGuardPolicy.isDockIntruding(
                dockListFrame: $0,
                displayFrames: displayFrames,
                orientation: parkedOrientation
            )
        } ?? false
        let coreDockRect = Self.readCoreDockRect()
        let coreRectIntruding = coreDockRect.map {
            NativeDockGuardPolicy.isCoreDockRectIntruding(
                rect: $0,
                displayFrames: displayFrames,
                orientation: parkedOrientation
            )
        } ?? false
        if dockListFrame == nil && coreDockRect == nil {
            resetConsecutiveCountOnQueue()
            return
        }

        let intruding = axIntruding || coreRectIntruding
        guard intruding else {
            resetConsecutiveCountOnQueue()
            return
        }

        if consecutiveIntrusionCount == 0 || firstIntrusionAt == nil || now < firstIntrusionAt! {
            // 2026-12-21 日志实锤：autohide 已为 1 时再调 setAutoHideEnabled(true) 会被系统
            // "Skipping no-op autohide change" 吞掉且白重载 controls；严禁 false→true 双写以免收缩 visibleFrame。
            firstIntrusionAt = now
            consecutiveIntrusionCount = 1
            scheduleIntrusionConfirmProbeOnQueue(generation: generation)
            return
        }

        consecutiveIntrusionCount += 1
        if NativeDockGuardPolicy.shouldRecoverStuckDock(
            autohideEnabled: true,
            inMissionControl: false,
            isIntruding: true,
            consecutiveIntrusionCount: consecutiveIntrusionCount,
            now: now,
            lastRecoveryAt: lastRecoveryAt,
            firstIntrusionAt: firstIntrusionAt
        ) {
            lastRecoveryAt = now
            resetConsecutiveCountOnQueue()
            for item in postMissionControlWorkItems {
                item.cancel()
            }
            postMissionControlWorkItems.removeAll()
            let axDesc = dockListFrame.map {
                "AXList=(\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height)))"
            } ?? "AXList=nil"
            let coreDesc = coreDockRect.map {
                "CoreRect=(\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height)))"
            } ?? "CoreRect=nil"
            glog("[Dock守卫] 检测到原生 Dock 异常弹出/卡住(\(reason)): \(axDesc) \(coreDesc) parked=\(parkedOrientation) ⇒ 自动自愈收起")
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                NativeDockTakeover.forceRehideStuckDock(glancePosition: glancePos)
            }
        } else if intrusionConfirmWorkItem == nil,
                  let firstAt = firstIntrusionAt,
                  (now - firstAt) < NativeDockGuardPolicy.minIntrusionDurationSeconds {
            scheduleIntrusionConfirmProbeOnQueue(generation: generation)
        }
    }

    // MARK: - HIServices / AX / CGWindow 查询辅助

    private nonisolated static func readAutoHideEnabled() -> Bool {
        if let fn = HIServicesDockBridge.getAutoHideEnabled {
            return fn()
        }
        if let raw = CFPreferencesCopyAppValue("autohide" as CFString, "com.apple.dock" as CFString) {
            if let value = raw as? Bool { return value }
            if let number = raw as? NSNumber { return number.boolValue }
        }
        return true
    }

    private nonisolated static func readCoreDockRect() -> CGRect? {
        guard let fn = HIServicesDockBridge.getRect else { return nil }
        var rect = CGRect.zero
        fn(&rect)
        return rect
    }

    private nonisolated static func inspectDockAXState(dockPID: pid_t) -> (listFrame: CGRect?, hasExposeOrLaunchpad: Bool) {
        let dockApp = AXUIElementCreateApplication(dockPID)
        AXUIElementSetMessagingTimeout(dockApp, 0.25)

        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(dockApp, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return (nil, false)
        }

        var listFrame: CGRect?
        for child in children {
            var roleRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRef) == .success,
                  let role = roleRef as? String else {
                continue
            }
            if role == "AXList" {
                if listFrame == nil {
                    listFrame = readAXFrame(child)
                }
                continue
            }
            if NativeDockGuardPolicy.isExposeOrLaunchpadAXIdentifier(role) {
                return (listFrame, true)
            }
            var subroleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(child, kAXSubroleAttribute as CFString, &subroleRef) == .success,
               let subrole = subroleRef as? String,
               NativeDockGuardPolicy.isExposeOrLaunchpadAXIdentifier(subrole) {
                return (listFrame, true)
            }
        }
        return (listFrame, false)
    }

    private nonisolated static func readAXFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    private nonisolated static func detectMissionControlActive(dockPID: pid_t, displayFrames: [CGRect]) -> Bool {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }

        for info in infoList {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == dockPID else {
                continue
            }
            guard let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue else {
                continue
            }
            let name = (info[kCGWindowName as String] as? String) ?? ""
            let bounds: CGRect
            if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
               let rect = CGRect(dictionaryRepresentation: boundsDict) {
                bounds = rect
            } else {
                bounds = .zero
            }
            if NativeDockGuardPolicy.isMissionControlWindow(
                name: name,
                layer: layer,
                bounds: bounds,
                displayFrames: displayFrames
            ) {
                return true
            }
        }
        return false
    }
}

private enum HIServicesDockBridge {
    typealias GetAutoHideFn = @convention(c) () -> Bool
    typealias SetAutoHideFn = @convention(c) (Bool) -> Void
    typealias GetRectFn = @convention(c) (UnsafeMutablePointer<CGRect>) -> Void

    private static let handle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/HIServices.framework/Versions/A/HIServices",
        RTLD_LAZY
    )

    static let getAutoHideEnabled: GetAutoHideFn? = {
        guard let handle, let sym = dlsym(handle, "CoreDockGetAutoHideEnabled") else { return nil }
        return unsafeBitCast(sym, to: GetAutoHideFn.self)
    }()

    static let setAutoHideEnabled: SetAutoHideFn? = {
        guard let handle, let sym = dlsym(handle, "CoreDockSetAutoHideEnabled") else { return nil }
        return unsafeBitCast(sym, to: SetAutoHideFn.self)
    }()

    static let getRect: GetRectFn? = {
        guard let handle, let sym = dlsym(handle, "CoreDockGetRect") else { return nil }
        return unsafeBitCast(sym, to: GetRectFn.self)
    }()
}

private final class TapThreadSession: @unchecked Sendable {
    private static let threadName = "com.glance.dock.nativeGuard.tap"

    let generation: UInt64
    private weak var owner: NativeDockGuard?

    private let lock = NSLock()
    private var runLoop: CFRunLoop?
    private var controlSource: CFRunLoopSource?
    private var eventTap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var keyTap: CFMachPort?
    private var keyTapSource: CFRunLoopSource?
    private var isStopped = false
    private var needsInstallCheck = false
    private var hasExited = false

    private let readySemaphore = DispatchSemaphore(value: 0)
    private var didSignalReady = false

    init(generation: UInt64, owner: NativeDockGuard) {
        self.generation = generation
        self.owner = owner
    }

    func start() {
        let thread = Thread { [self] in
            self.runLoopThreadMain()
        }
        thread.name = Self.threadName
        thread.qualityOfService = .userInteractive
        thread.start()

        // 仅等待后台 RunLoop 注册好控制源（不等待 CGEvent.tapCreate），避免主线程被 WindowServer 阻塞。
        _ = readySemaphore.wait(timeout: .now() + .seconds(1))
    }

    @discardableResult
    func requestInstallMissingTaps() -> Bool {
        lock.lock()
        if isStopped || hasExited {
            lock.unlock()
            return false
        }
        let hasMissing = (eventTap == nil || keyTap == nil)
        guard hasMissing else {
            needsInstallCheck = false
            lock.unlock()
            return true
        }
        needsInstallCheck = true
        let rl = runLoop
        let src = controlSource
        lock.unlock()

        if let src {
            CFRunLoopSourceSignal(src)
        }
        if let rl {
            CFRunLoopWakeUp(rl)
        }
        return true
    }

    func requestStop() {
        lock.lock()
        isStopped = true
        let rl = runLoop
        let src = controlSource
        lock.unlock()

        if let src {
            CFRunLoopSourceSignal(src)
        }
        if let rl {
            CFRunLoopWakeUp(rl)
        }
    }

    fileprivate func handleControlSourceSignal() {
        lock.lock()
        let shouldStop = isStopped
        let shouldInstall = !shouldStop && needsInstallCheck
        needsInstallCheck = false
        lock.unlock()

        if shouldStop {
            CFRunLoopStop(CFRunLoopGetCurrent())
            return
        }
        if shouldInstall {
            installMissingTapsIfActive()
        }
    }

    private func isStopRequested() -> Bool {
        lock.lock()
        let stopped = isStopped
        lock.unlock()
        return stopped
    }

    private func signalReadyIfNeeded() {
        lock.lock()
        let shouldSignal = !didSignalReady
        didSignalReady = true
        lock.unlock()
        if shouldSignal {
            readySemaphore.signal()
        }
    }

    private func markExited() {
        lock.lock()
        hasExited = true
        lock.unlock()
    }

    private func makeControlSource() -> CFRunLoopSource? {
        var context = CFRunLoopSourceContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil,
            equal: nil,
            hash: nil,
            schedule: nil,
            cancel: nil,
            perform: nativeDockGuardTapControlSourcePerform
        )
        return CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context)
    }

    private func runLoopThreadMain() {
        let currentRunLoop = CFRunLoopGetCurrent()
        let source = makeControlSource()

        lock.lock()
        if isStopped {
            lock.unlock()
            signalReadyIfNeeded()
            markExited()
            return
        }
        guard let source else {
            lock.unlock()
            signalReadyIfNeeded()
            markExited()
            return
        }
        runLoop = currentRunLoop
        controlSource = source
        CFRunLoopAddSource(currentRunLoop, source, .commonModes)
        lock.unlock()

        signalReadyIfNeeded()

        installMissingTapsIfActive()

        // 使用持久化的 controlSource 配合 CFRunLoopRunInMode，避免 CFRunLoopStop 发生在进入循环前导致空等。
        while !isStopRequested() {
            let result = CFRunLoopRunInMode(.defaultMode, CFTimeInterval.greatestFiniteMagnitude, false)
            if result == .stopped || result == .finished {
                break
            }
        }

        teardownOnTapThread()
        markExited()
    }

    private func installMissingTapsIfActive() {
        guard !isStopRequested(), let owner, owner.isActiveGeneration(generation) else { return }

        lock.lock()
        let needEventTap = (eventTap == nil)
        let needKeyTap = (keyTap == nil)
        let currentRunLoop = runLoop
        lock.unlock()

        guard let currentRunLoop else { return }

        if needEventTap, let tap = owner.makeEventTap() {
            attachTap(
                tap,
                to: currentRunLoop,
                isEventTap: true,
                owner: owner
            )
        }

        guard !isStopRequested(), owner.isActiveGeneration(generation) else { return }

        if needKeyTap, let tap = owner.makeKeyTap() {
            attachTap(
                tap,
                to: currentRunLoop,
                isEventTap: false,
                owner: owner
            )
        }
    }

    private func attachTap(
        _ tap: CFMachPort,
        to currentRunLoop: CFRunLoop,
        isEventTap: Bool,
        owner: NativeDockGuard
    ) {
        guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            CFMachPortInvalidate(tap)
            return
        }

        guard owner.isActiveGeneration(generation) else {
            CFRunLoopSourceInvalidate(source)
            CFMachPortInvalidate(tap)
            return
        }

        lock.lock()
        if isStopped {
            lock.unlock()
            CFRunLoopSourceInvalidate(source)
            CFMachPortInvalidate(tap)
            return
        }
        if isEventTap {
            eventTap = tap
            tapSource = source
        } else {
            keyTap = tap
            keyTapSource = source
        }
        lock.unlock()

        CFRunLoopAddSource(currentRunLoop, source, .commonModes)

        let registered = isEventTap
            ? owner.registerEventTap(tap, generation: generation)
            : owner.registerKeyTap(tap, generation: generation)
        guard registered, !isStopRequested() else {
            CFRunLoopRemoveSource(currentRunLoop, source, .commonModes)
            CFRunLoopSourceInvalidate(source)
            if CFMachPortIsValid(tap) {
                if AXIsProcessTrusted() {
                    CGEvent.tapEnable(tap: tap, enable: false)
                }
                CFMachPortInvalidate(tap)
            }
            lock.lock()
            if isEventTap {
                eventTap = nil
                tapSource = nil
            } else {
                keyTap = nil
                keyTapSource = nil
            }
            lock.unlock()
            return
        }

        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func teardownOnTapThread() {
        lock.lock()
        let rl = runLoop
        let ctrlSource = controlSource
        let eTap = eventTap
        let eSource = tapSource
        let kTap = keyTap
        let kSource = keyTapSource
        runLoop = nil
        controlSource = nil
        eventTap = nil
        tapSource = nil
        keyTap = nil
        keyTapSource = nil
        lock.unlock()

        let axTrusted = AXIsProcessTrusted()
        if let rl, let eSource {
            CFRunLoopRemoveSource(rl, eSource, .commonModes)
            CFRunLoopSourceInvalidate(eSource)
        }
        if let eTap, CFMachPortIsValid(eTap) {
            if axTrusted {
                CGEvent.tapEnable(tap: eTap, enable: false)
            }
            CFMachPortInvalidate(eTap)
        }

        if let rl, let kSource {
            CFRunLoopRemoveSource(rl, kSource, .commonModes)
            CFRunLoopSourceInvalidate(kSource)
        }
        if let kTap, CFMachPortIsValid(kTap) {
            if axTrusted {
                CGEvent.tapEnable(tap: kTap, enable: false)
            }
            CFMachPortInvalidate(kTap)
        }

        if let rl, let ctrlSource {
            CFRunLoopRemoveSource(rl, ctrlSource, .commonModes)
            CFRunLoopSourceInvalidate(ctrlSource)
        }

        owner?.unregisterTaps(generation: generation)
    }
}

private func nativeDockGuardTapControlSourcePerform(_ info: UnsafeMutableRawPointer?) {
    guard let info else { return }
    let session = Unmanaged<TapThreadSession>.fromOpaque(info).takeUnretainedValue()
    session.handleControlSourceSignal()
}

private func nativeDockGuardTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let guardInstance = Unmanaged<NativeDockGuard>.fromOpaque(userInfo).takeUnretainedValue()
    return guardInstance.handleTapEvent(type: type, event: event)
}

private func nativeDockGuardKeyTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let guardInstance = Unmanaged<NativeDockGuard>.fromOpaque(userInfo).takeUnretainedValue()
    guardInstance.handleKeyTapEvent(type: type, event: event)
    return Unmanaged.passUnretained(event)
}
