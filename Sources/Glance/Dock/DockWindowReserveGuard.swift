import AppKit
import ApplicationServices
import GlanceCore

// ─────────────────────────────────────────────────────────────────────────────
// `_AXUIElementGetWindow`(未公开符号):AX 元素 → CGWindowID。
// 与 `Inventory/AXWindowList.swift` 同一份声明(同在 `Focus/WindowFocuser.swift` 之外)。
// 这里只用来给「防打架冷却表」做窗口身份键 —— 拿不到时 `CFHash` 兜底,功能不受影响 ✓
// ─────────────────────────────────────────────────────────────────────────────
@_silgen_name("_AXUIElementGetWindow") @discardableResult
private func _AXUIElementGetWindow(_ element: AXUIElement,
                                   _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

/// 单屏常驻模式下的**事件驱动窗口边界避让**(ADR-0018 方案 A / 方案 1A)。
///
/// 要解决的问题:常驻条带停在屏边,用户把窗口「铺满 / Zoom / 双击标题栏 / 左右分屏」时,
/// 窗口会伸进条带那一条带子底下 —— 底边一截被啃掉 ✗。
///
/// 处方(三条纪律):
///   1. **只对当前常驻的那一块屏**动手(`target.displayID`),别的屏一概不碰 ✓
///   2. **零轮询**:同一时刻最多只挂 1 个 AXObserver(当前前台、非自身 App),
///      监听 4 个窗口通知 + 1 个 App 激活通知 ⇒ 空闲 0 唤醒 ✓
///   3. **误伤比漏判贵**:全屏免疫三重、非标准窗跳过、拖拽期间绝不抢窗、
///      同一扇窗反复抗拒 resize 时进冷却不再拉扯 ✓
///
/// 几何判定全部落在 `GlanceCore.DockAlwaysOnPolicy`(纯函数、可单测),
/// 这里只负责 AX 读写与事件接线 ✓
@MainActor
final class DockWindowReserveGuard {

    /// 常驻条带在屏上的**占位描述**(值语义:相等即无需重装 observer)✓
    struct Target: Equatable {
        let displayID: CGDirectDisplayID
        /// 整块屏的 Quartz frame(原点在主屏左上,Y 向下)
        let screenFrameQuartz: CGRect
        /// 可见区(避开菜单栏与原生 Dock)的 Quartz frame
        let visibleFrameQuartz: CGRect
        let position: DockPosition
        /// 条带占住的厚度(含 4pt 余量)
        let reservedThickness: CGFloat
    }

    /// 万一发现某屏其实处于全屏(而我们没来得及收条带)⇒ 通知 DockController 立即重评。
    var onFullscreenDetected: (() -> Void)?
    /// 外部跨屏搬窗等场景下抑制避让（返回 `true` 时不调度防抖、也不派发后台 AX 校验）。
    var isSuppressed: (() -> Bool)?

    /// 每个窗口「最近一次我们尝试修正」的记录 —— 防打架的核心。
    private struct CooldownRecord {
        let sourceFrame: CGRect
        let targetFrame: CGRect
        let appliedAt: CFAbsoluteTime
        /// 同一目标的连续尝试次数（App 不认时用来自行降频，见 `runEnforceOnAXQueue`）
        var attempts: Int
    }

    /// 串行后台队列独占的冷却状态盒（只在 `axQueue` 上读写，零主线程竞争）。
    private final class CooldownStore: @unchecked Sendable {
        var records: [String: CooldownRecord] = [:]
        var suppressedUntilByWID: [CGWindowID: CFAbsoluteTime] = [:]
    }

    /// 跨进程 AX 读写统一放进串行后台队列，杜绝前台 Electron/IDEA 卡 AX 时冻住主线程。
    private nonisolated static let axQueue = DispatchQueue(label: "glance.dockReserve.ax", qos: .userInitiated)

    // MARK: 常量

    /// 事件合并窗口:80ms 内的连续 AX 通知只跑一次判定(拖动/缩放时通知是连发的)✓
    private static let debounceInterval: Double = 0.08
    /// 同一扇窗在这么近的时间内又「弹回原样」⇒ 它抗拒 resize,放弃 ✗
    private nonisolated static let refusedRepeatWindow: CFAbsoluteTime = 0.8
    /// 同一扇窗在这么近的时间内已经到了目标位置 ⇒ 我们自己写出来，不用再看 ✓
    private nonisolated static let settledWindow: CFAbsoluteTime = 0.4
    /// 同一个目标在这么近的时间内重复不成立 ⇒ 这扇窗不认，别再拉扯
    private nonisolated static let repeatAttemptWindow: CFAbsoluteTime = 1.5
    /// 冷却记录保留时长(超过就该被清掉,表不会无限长)
    private nonisolated static let cooldownLifetime: CFAbsoluteTime = 5
    /// 几何比较容差(AX 取整带来的 1pt 级差异不算变化)
    private nonisolated static let frameTolerance: CGFloat = 2
    /// 写属性的 AX 消息超时 —— 抓一个卡死的 App 也不会卡死后台队列
    private nonisolated static let axMessagingTimeout: Float = 0.12
    /// 订阅的 4 个窗口通知（由共享 `FrontmostAXHub` 统一托管单 AXObserver）✓
    private static let observedNotifications: Set<String> = [
        kAXWindowResizedNotification as String,
        kAXWindowMovedNotification as String,
        kAXFocusedWindowChangedNotification as String,
        kAXWindowCreatedNotification as String,
    ]

    // MARK: 状态

    private var target: Target?
    private var hubToken: FrontmostAXHub.SubscriptionToken?
    private var debounceWork: DispatchWorkItem?
    private var mouseUpMonitor: Any?
    /// `axQueue` 串行独占的窗口冷却表（键 = `w<CGWindowID>`, 兜底 `h<pid>-<CFHash>`）
    private nonisolated let cooldownStore = CooldownStore()
    /// 最新生效的 enforce 代号（保护后台排队中的旧任务在 disable/新事件后立刻跳过）
    private nonisolated let enforceGenLock = NSLock()
    private nonisolated(unsafe) var latestEnforceGen: UInt64 = 0

    // MARK: - 生命周期(由 DockController 驱动)

    /// 装/拆:传 `nil` 立即全拆(零副作用、不留空边);同一 target 重复传直接返回 ✓
    func update(target newTarget: Target?) {
        guard let newTarget else {
            disable()
            return
        }
        if target == newTarget { return }
        target = newTarget
        installHubSubscriptionIfNeeded()
        // 开局先看一眼当前前台那一扇窗(此刻可能就已经铺满了)✓
        scheduleEnforce(delay: Self.debounceInterval)
    }

    /// 完整卸载:FrontmostAXHub 订阅 / 一次性 mouseUp 监听 / 防抖任务 / 冷却表 ✓
    func disable() {
        debounceWork?.cancel()
        debounceWork = nil
        _ = bumpEnforceGeneration()
        if let token = hubToken {
            FrontmostAXHub.shared.unsubscribe(token)
            hubToken = nil
        }
        removeMouseUpMonitor()
        let store = cooldownStore
        Self.axQueue.async {
            store.records.removeAll()
            store.suppressedUntilByWID.removeAll()
        }
        target = nil
    }

    /// 外部跨屏搬窗前/后调用：取消待跑防抖、作废在途 `axQueue` 任务，
    /// 并在后台冷却表预置窗口级宽限，防止延迟到达的 `kAXWindowMovedNotification` 将刚搬走的窗拽回。
    func suppressWindowsDuringExternalMove(_ wids: Set<CGWindowID>, duration: TimeInterval = 0.65) {
        debounceWork?.cancel()
        debounceWork = nil
        _ = bumpEnforceGeneration()
        guard !wids.isEmpty, duration > 0 else { return }
        let until = CFAbsoluteTimeGetCurrent() + duration
        let store = cooldownStore
        Self.axQueue.async {
            let now = CFAbsoluteTimeGetCurrent()
            if !store.suppressedUntilByWID.isEmpty {
                store.suppressedUntilByWID = store.suppressedUntilByWID.filter { $0.value > now }
            }
            for wid in wids where wid != 0 {
                let existing = store.suppressedUntilByWID[wid] ?? 0
                if until > existing {
                    store.suppressedUntilByWID[wid] = until
                }
            }
        }
    }

    deinit {
        if let debounceWork { debounceWork.cancel() }
        if let token = hubToken {
            Task { @MainActor in
                FrontmostAXHub.shared.unsubscribe(token)
            }
        }
        if let mouseUpMonitor {
            NSEvent.removeMonitor(mouseUpMonitor)
        }
    }

    // MARK: - 事件接线

    /// 订阅共享 `FrontmostAXHub`（前台 App 切换 + 4 个窗口通知统一由中心复用单 AXObserver）✓
    private func installHubSubscriptionIfNeeded() {
        guard hubToken == nil else { return }
        hubToken = FrontmostAXHub.shared.subscribe(
            appNotifications: Self.observedNotifications,
            trackFocusedWindowDestruction: false
        ) { [weak self] event in
            guard let self else { return }
            switch event {
            case .frontmostAppChanged:
                self.handleFrontmostAppChanged()
            case .appNotification:
                self.handleAXEvent()
            case .focusedWindowDestroyed:
                break
            }
        }
    }

    private func handleFrontmostAppChanged() {
        guard target != nil else { return }
        scheduleEnforce(delay: Self.debounceInterval)
    }

    /// AX 通知进门(主线程):合并到一次 80ms 防抖 ✓
    private func handleAXEvent() {
        scheduleEnforce(delay: Self.debounceInterval)
    }

    private func scheduleEnforce(delay: Double) {
        guard target != nil else { return }
        if isSuppressed?() == true {
            debounceWork?.cancel()
            debounceWork = nil
            return
        }
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.debounceWork = nil
            guard self.isSuppressed?() != true else { return }
            self.enforceFrontmostWindowIfNeeded()
        }
        debounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private nonisolated func bumpEnforceGeneration() -> UInt64 {
        enforceGenLock.lock()
        latestEnforceGen &+= 1
        let gen = latestEnforceGen
        enforceGenLock.unlock()
        return gen
    }

    private nonisolated func isCurrentEnforceGeneration(_ gen: UInt64) -> Bool {
        enforceGenLock.lock()
        let ok = (latestEnforceGen == gen)
        enforceGenLock.unlock()
        return ok
    }

    // MARK: - 拖拽保护

    /// 用户正按着鼠标(拖动/缩放窗口)⇒ 绝不中途抢窗,等他松手 ✓
    private func installMouseUpMonitorIfNeeded() {
        guard mouseUpMonitor == nil else { return }
        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            guard let self, Thread.isMainThread else { return }
            MainActor.assumeIsolated {
                // 延迟一拍摘除自身监听，避免在监视器回调栈内直接 removeMonitor
                DispatchQueue.main.async { [weak self] in
                    self?.removeMouseUpMonitor()
                }
                self.scheduleEnforce(delay: Self.debounceInterval)
            }
        }
    }

    private func removeMouseUpMonitor() {
        if let mouseUpMonitor {
            NSEvent.removeMonitor(mouseUpMonitor)
            self.mouseUpMonitor = nil
        }
    }

    // MARK: - 判定与写入

    private func enforceFrontmostWindowIfNeeded() {
        guard let target else { return }
        guard AXIsProcessTrusted() else { return }

        if NSEvent.pressedMouseButtons != 0 {
            installMouseUpMonitorIfNeeded()
            return
        }

        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        let pid = front.processIdentifier
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }
        guard let screen = Self.screen(for: target.displayID) else { return }

        let ownerName = front.localizedName ?? "?"
        let screenFrame = screen.frame
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? 0
        let gen = bumpEnforceGeneration()
        let store = cooldownStore

        Self.axQueue.async { [weak self] in
            guard let self, self.isCurrentEnforceGeneration(gen) else { return }
            let detectedFullscreen = Self.runEnforceOnAXQueue(
                pid: pid,
                ownerName: ownerName,
                target: target,
                screenFrame: screenFrame,
                primaryHeight: primaryHeight,
                cooldownStore: store,
                isStillCurrent: { self.isCurrentEnforceGeneration(gen) }
            )
            if detectedFullscreen {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.target == target else { return }
                    self.onFullscreenDetected?()
                }
            }
        }
    }

    /// 全部跨进程 AX 读写 + 全屏 Space 探针 + 冷却表判定都在 `axQueue` 串行执行，主线程零阻塞。
    /// 返回 `true` 表示检测到全屏窗口，调用方需回到主线程触发 `onFullscreenDetected`。
    private nonisolated static func runEnforceOnAXQueue(
        pid: pid_t,
        ownerName: String,
        target: Target,
        screenFrame: CGRect,
        primaryHeight: CGFloat,
        cooldownStore: CooldownStore,
        isStillCurrent: () -> Bool
    ) -> Bool {
        guard isStillCurrent() else { return false }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axMessagingTimeout)
        guard let window = focusedWindow(ofApp: app) else { return false }

        let identity = windowIdentity(window, pid: pid)
        let now = CFAbsoluteTimeGetCurrent()
        if !cooldownStore.suppressedUntilByWID.isEmpty {
            cooldownStore.suppressedUntilByWID = cooldownStore.suppressedUntilByWID.filter { $0.value > now }
            if identity.wid != 0,
               let until = cooldownStore.suppressedUntilByWID[identity.wid],
               now < until {
                if isTraceEnabled {
                    glog("[Dock避让] 跳过:\(ownerName) wid=\(identity.wid) 处于跨屏搬窗宽限期")
                }
                return false
            }
        }

        // 只处理标准窗:弹窗 / sheet / 面板 / 无标准标题栏的浮层一律跳过 ✓
        var subroleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subroleRef) == .success,
              let subrole = subroleRef as? String,
              subrole == kAXStandardWindowSubrole else { return false }

        // 全屏免疫 ①:这扇窗自己声明是全屏窗
        if boolAttribute(window, "AXFullScreen") == true {
            return true
        }
        // 全屏免疫 ②:这块屏当前被某个全屏窗占着(Space 级)⇒ 该整条让位
        if DockFullscreenProbe.isScreenInFullscreen(screenFrame: screenFrame, primaryHeight: primaryHeight) {
            return true
        }

        guard isStillCurrent(), let windowFrame = readFrame(window) else { return false }

        // 全屏免疫 ③ + 铺满判定:纯函数在核里,返回 nil = 不动,0 AX 写 ✓
        guard let desiredFrame = DockAlwaysOnPolicy.clampedFrameIfNeeded(
            windowFrame: windowFrame,
            screenFrame: target.screenFrameQuartz,
            visibleFrame: target.visibleFrameQuartz,
            position: target.position,
            reservedThickness: target.reservedThickness
        ) else { return false }

        // 防打架:同一扇窗反复弹回原样 ⇒ 它抗拒 resize(或有硬最小尺寸)⇒ 放弃 ✗
        let key = identity.key
        pruneCooldowns(&cooldownStore.records, now: now)
        var attempts = 1
        if let record = cooldownStore.records[key] {
            let elapsed = now - record.appliedAt
            if elapsed <= refusedRepeatWindow,
               nearlyEqual(windowFrame, record.sourceFrame) {
                if isTraceEnabled {
                    glog("[Dock避让] 跳过:\(ownerName) 抗拒 resize,不反复拉扯")
                }
                return false
            }
            if elapsed <= settledWindow,
               nearlyEqual(windowFrame, record.targetFrame) {
                return false
            }
            // 同一个目标已经连续 2 次不认（Electron 网格重排 / 硬约束）：
            // 无条件停手并把 appliedAt 刷新为 now（让 5s 生命期从最后一次拒绝起算 ⇒
            // 一直在弹就一直不碰；静下来 5s 后自然过期恢复）✓
            let sameTarget = nearlyEqual(desiredFrame, record.targetFrame)
            if sameTarget, record.attempts >= 2 {
                cooldownStore.records[key] = CooldownRecord(
                    sourceFrame: record.sourceFrame,
                    targetFrame: record.targetFrame,
                    appliedAt: now,
                    attempts: record.attempts
                )
                if isTraceEnabled {
                    glog("[Dock避让] 跳过:\(ownerName) 连续两次不认目标位置,冷却续期")
                }
                return false
            }
            attempts = (sameTarget && elapsed <= repeatAttemptWindow) ? record.attempts + 1 : 1
        }

        guard isStillCurrent() else { return false }
        cooldownStore.records[key] = CooldownRecord(
            sourceFrame: windowFrame,
            targetFrame: desiredFrame,
            appliedAt: now,
            attempts: attempts
        )
        apply(
            window: window,
            from: windowFrame,
            to: desiredFrame,
            ownerName: ownerName
        )
        return false
    }

    /// 干净单次写入:**位置 → 尺寸 → 再钉一次位置**(尺寸变化会把窗口拉回,尤其 `.left` 那侧)✓
    private nonisolated static func apply(window: AXUIElement, from current: CGRect, to desired: CGRect, ownerName: String) {
        AXUIElementSetMessagingTimeout(window, axMessagingTimeout)
        let originChanged = abs(current.minX - desired.minX) > 1 || abs(current.minY - desired.minY) > 1
        let sizeChanged = abs(current.width - desired.width) > 1 || abs(current.height - desired.height) > 1

        var wrote: [String] = []
        if originChanged, setPosition(window, desired.origin) {
            wrote.append("位置")
        }
        if sizeChanged, setSize(window, desired.size) {
            wrote.append("尺寸")
        }
        if originChanged {
            // 补写一次位置:resize 之后系统/App 会按自己的锚点重排位置,不补就白改 ✓
            _ = setPosition(window, desired.origin)
        }

        if isTraceEnabled {
            glog("[Dock避让] \(ownerName) 窗口 "
                 + "(\(Int(current.minX)),\(Int(current.minY)) \(Int(current.width))x\(Int(current.height)))"
                 + " ⇒ (\(Int(desired.minX)),\(Int(desired.minY)) \(Int(desired.width))x\(Int(desired.height)))"
                 + " 写入=\(wrote.isEmpty ? "无" : wrote.joined(separator: "+"))")
        }
    }

    // MARK: - AX 读写小工具

    private nonisolated static func focusedWindow(ofApp app: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private nonisolated static func readFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return nil }
        guard size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private nonisolated static func boolAttribute(_ element: AXUIElement, _ name: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &ref) == .success,
              let ref else { return nil }
        return (ref as? NSNumber)?.boolValue
    }

    private nonisolated static func setPosition(_ element: AXUIElement, _ origin: CGPoint) -> Bool {
        var origin = origin
        guard let value = AXValueCreate(.cgPoint, &origin) else { return false }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success
    }

    private nonisolated static func setSize(_ element: AXUIElement, _ size: CGSize) -> Bool {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) == .success
    }

    // MARK: - 小型几何/身份工具

    /// 窗口身份:优先 CGWindowID(最便宜),取不到再退到 `CFHash` ✓
    private nonisolated static func windowIdentity(_ window: AXUIElement, pid: pid_t) -> (wid: CGWindowID, key: String) {
        var wid: CGWindowID = 0
        if _AXUIElementGetWindow(window, &wid) == .success, wid != 0 {
            return (wid, "w\(wid)")
        }
        return (0, "h\(pid)-\(CFHash(window))")
    }

    /// 四边差都在容差内 = 两个 frame 实际上是同一个 ✓
    private nonisolated static func nearlyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= frameTolerance
            && abs(a.minY - b.minY) <= frameTolerance
            && abs(a.width - b.width) <= frameTolerance
            && abs(a.height - b.height) <= frameTolerance
    }

    private nonisolated static func pruneCooldowns(_ records: inout [String: CooldownRecord], now: CFAbsoluteTime) {
        guard !records.isEmpty else { return }
        records = records.filter { now - $0.value.appliedAt <= cooldownLifetime }
    }

    private static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
    }
}
