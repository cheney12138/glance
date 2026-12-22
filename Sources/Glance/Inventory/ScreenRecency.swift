import AppKit
import GlanceCore

/// **按屏记录"最近用过的 App"**(2026-09-22 用户实报后加)。
///
/// 病例(用户原话):「我在内建屏操作完之后, 回来外接屏直接选中默认选中 Chrome 了,
/// 但我外接屏本来就停留在 Chrome 的。应该是 Chrome 的上一个 —— ghostty」。
/// 真因:面板里的 App 集合是**按屏**的(ADR-0008 ✓),但**排序用的是全局 MRU** ✗
/// ⇒ 一旦在另一块屏上用过别的 App,这块屏的"上一个 App"就变了 ✗(用户看到落点跳到了错误的人身上)。
///
/// 口径:每块屏各记一本"最近用过的 pid(新→旧)" ✓。
/// 观测点用 `didActivateApplicationNotification`(系统**只报 App、不报屏** ✗)⇒
/// 归属屏取"那一刻该 App 最前一扇窗所在的那块屏" ✓ ——
/// 与切换用的归属判定**同一套规则**(`ownsByContextScreen` ✓,绝不自造第二套 ✓)。
///
/// 2026-12-17 补齐延迟开窗与菜单栏浮窗先激活场景：
/// 激活瞬间若尚未出现 layer-0 窗，通过 `ScreenRecencyPolicy` 挂出渐进式延迟补探，
/// 同时订阅 `FrontmostAXHub` 新建/焦点/主窗变化通知，避免设置窗/更新窗落漏按屏 MRU。
final class ScreenRecency: @unchecked Sendable {
    static let shared = ScreenRecency()
    private init() {}

    static let didResolveDelayedWindow = Notification.Name("com.cheney12138.glance.screenRecency.didResolveDelayedWindow")

    private static let defaultsKey = "mru.screenBundleOrder"
    private static let maxPerScreen = 40

    private let lock = NSLock()
    /// 专用串行队列（`.userInitiated` 防高负载下记账滞后被快速 ⌘Tab 甩开）
    private let queue = DispatchQueue(label: "glance.recency", qos: .userInitiated)
    /// 屏名(localizedName)→ 身份键(`bundleID` 或 `"pid:<pid>"`，新 → 旧)，跨重启持久化
    private var byScreen: [String: [String]] = [:]
    private var activationState = ScreenRecencyPolicy.ActivationState()
    private var observing = false

    /// 仅在 `queue` 上读写
    private var delayedProbeWorks: [DispatchWorkItem] = []
    /// 仅在 `queue` 上读写
    private var axProbeWork: DispatchWorkItem?
    /// 仅在 `@MainActor` 的 `start()` 内订阅一次
    private var hubToken: FrontmostAXHub.SubscriptionToken?

    @MainActor
    func start() {
        guard !observing else { return }
        observing = true
        loadPersisted()

        if let front = NSWorkspace.shared.frontmostApplication {
            handleAppActivation(
                pid: front.processIdentifier,
                bundleID: front.bundleIdentifier,
                pointerLocation: NSEvent.mouseLocation
            )
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.handleAppActivation(
                pid: app.processIdentifier,
                bundleID: app.bundleIdentifier,
                pointerLocation: NSEvent.mouseLocation
            )
        }

        hubToken = FrontmostAXHub.shared.subscribe(
            appNotifications: [
                kAXWindowCreatedNotification as String,
                kAXFocusedWindowChangedNotification as String,
                kAXMainWindowChangedNotification as String,
            ],
            trackFocusedWindowDestruction: false
        ) { [weak self] event in
            guard case .appNotification(let pid, _) = event,
                  let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier == pid else { return }
            self?.scheduleAXWindowProbe(
                pid: pid,
                bundleID: front.bundleIdentifier,
                pointerLocation: NSEvent.mouseLocation
            )
        }

        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let w = note.object as? NSWindow,
                      w.level == .normal,
                      w.frame.width > 60, w.frame.height > 60,
                      let screen = w.screen else { return }
                let pid = ProcessInfo.processInfo.processIdentifier
                let bid = Bundle.main.bundleIdentifier
                self?.record(pid: pid, bundleID: bid, on: screen)
                MruEvidence.shared.bump(pid, bundleID: bid)
            }
        }
    }

    /// 该 App 在某块屏上的名次(0 = 最近用过 ✓;没记录过 = nil ⇒ 调用方回落到全局 MRU / 窗口 Z 序 ✓)
    func rank(of pid: pid_t, bundleID: String? = nil, on screen: NSScreen) -> Int? {
        let key = Self.identityKey(pid: pid, bundleID: bundleID)
        let screenName = screen.localizedName
        lock.lock(); defer { lock.unlock() }
        return rankLocked(pid: pid, key: key, screenName: screenName)
    }

    /// 判断 `WindowEnumerator.orderByMRU` 是否应把当前前台 App 补录到本屏首位（单次持锁，零竞态）。
    func shouldBackfillFrontmost(pid: pid_t, bundleID: String? = nil, on screen: NSScreen) -> Bool {
        let key = Self.identityKey(pid: pid, bundleID: bundleID)
        let screenName = screen.localizedName
        lock.lock(); defer { lock.unlock() }
        let currentRank = rankLocked(pid: pid, key: key, screenName: screenName)
        return ScreenRecencyPolicy.shouldBackfillFrontmost(
            pid: pid,
            screenName: screenName,
            currentRank: currentRank,
            state: activationState
        )
    }

    /// 同步记一笔（由 Glance 面板/Dock 确认切换或当前屏前台兜底直接调用，零异步竞态且精确归属目标屏）
    func record(pid: pid_t, bundleID: String? = nil, on screen: NSScreen) {
        guard pid > 0 else { return }
        let key = Self.identityKey(pid: pid, bundleID: bundleID)
        let screenName = screen.localizedName
        lock.lock()
        ScreenRecencyPolicy.markExplicitRecord(pid: pid, screenName: screenName, state: &activationState)
        let snapshotToPersist = recordLocked(pid: pid, key: key, screenName: screenName)
        lock.unlock()
        if let snapshot = snapshotToPersist {
            queue.async {
                UserDefaults.standard.set(snapshot, forKey: Self.defaultsKey)
            }
        }
    }

    private func rankLocked(pid: pid_t, key: String, screenName: String) -> Int? {
        guard let list = byScreen[screenName] else { return nil }
        if let i = list.firstIndex(of: key) { return i }
        let pidKey = "pid:\(pid)"
        if key != pidKey, let i = list.firstIndex(of: pidKey) { return i }
        return nil
    }

    private func recordLocked(pid: pid_t, key: String, screenName: String) -> [String: [String]]? {
        var list = byScreen[screenName] ?? []
        guard list.first != key else { return nil }
        list.removeAll { $0 == key || $0 == "pid:\(pid)" }
        list.insert(key, at: 0)
        if list.count > Self.maxPerScreen { list.removeLast(list.count - Self.maxPerScreen) }
        byScreen[screenName] = list
        return persistedSnapshotLocked()
    }

    private func handleAppActivation(pid: pid_t, bundleID: String?, pointerLocation: NSPoint) {
        guard pid > 0 else { return }
        lock.lock()
        let generation = ScreenRecencyPolicy.beginActivation(pid: pid, state: &activationState)
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.axProbeWork?.cancel()
            self.axProbeWork = nil
            self.cancelDelayedProbesOnQueue()
            self.performProbe(
                trigger: .immediateActivation,
                generation: generation,
                pid: pid,
                bundleID: bundleID,
                pointerLocation: pointerLocation
            )
        }
    }

    private func scheduleAXWindowProbe(pid: pid_t, bundleID: String?, pointerLocation: NSPoint) {
        guard pid > 0 else { return }
        lock.lock()
        let generation = activationState.generation
        let matchesPID = (activationState.pid == pid)
        lock.unlock()
        guard matchesPID else { return }

        queue.async { [weak self] in
            guard let self else { return }
            self.axProbeWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.performProbe(
                    trigger: .frontmostWindowChanged,
                    generation: generation,
                    pid: pid,
                    bundleID: bundleID,
                    pointerLocation: pointerLocation
                )
            }
            self.axProbeWork = work
            self.queue.asyncAfter(deadline: .now() + ScreenRecencyPolicy.axCoalesceDelay, execute: work)
        }
    }

    private func cancelDelayedProbesOnQueue() {
        for item in delayedProbeWorks { item.cancel() }
        delayedProbeWorks.removeAll()
    }

    private func performProbe(
        trigger: ScreenRecencyPolicy.ProbeTrigger,
        generation: UInt64,
        pid: pid_t,
        bundleID: String?,
        pointerLocation: NSPoint
    ) {
        lock.lock()
        let stillRelevant = (activationState.generation == generation && activationState.pid == pid)
            && !(trigger == .delayedRetry && activationState.recordedScreen != nil)
        lock.unlock()
        guard stillRelevant else { return }

        let snapshot = screenSnapshotForActivation(ofPID: pid, pointerLocation: pointerLocation)
        let frontName = snapshot.frontScreen?.localizedName
        let ownedNames = snapshot.ownedScreens.map(\.localizedName)
        let pointerName = snapshot.pointerScreen?.localizedName
        let key = Self.identityKey(pid: pid, bundleID: bundleID)

        var snapshotToPersist: [String: [String]]?
        lock.lock()
        let action = ScreenRecencyPolicy.resolveProbe(
            trigger: trigger,
            generation: generation,
            pid: pid,
            frontWindowScreen: frontName,
            ownedScreens: ownedNames,
            pointerScreen: pointerName,
            state: &activationState
        )
        if case .record(let screenName, _) = action,
           let matchedScreen = snapshot.ownedScreens.first(where: { $0.localizedName == screenName }) ?? snapshot.frontScreen {
            snapshotToPersist = recordLocked(pid: pid, key: key, screenName: matchedScreen.localizedName)
        }
        lock.unlock()

        if let persist = snapshotToPersist {
            UserDefaults.standard.set(persist, forKey: Self.defaultsKey)
        }

        switch action {
        case .ignore:
            break
        case .scheduleDelayedProbes:
            cancelDelayedProbesOnQueue()
            for delay in ScreenRecencyPolicy.delayedProbeDelays {
                let work = DispatchWorkItem { [weak self] in
                    self?.performProbe(
                        trigger: .delayedRetry,
                        generation: generation,
                        pid: pid,
                        bundleID: bundleID,
                        pointerLocation: pointerLocation
                    )
                }
                delayedProbeWorks.append(work)
                queue.asyncAfter(deadline: .now() + delay, execute: work)
            }
        case .record(let screenName, let isDelayed):
            guard isDelayed else { return }
            cancelDelayedProbesOnQueue()
            if isTraceEnabled {
                let triggerTag = trigger == .frontmostWindowChanged ? "AX新窗" : "延迟重试"
                let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? bundleID ?? "pid:\(pid)"
                glog("[MRU] 按屏补录(\(triggerTag)): \(appName) → \(screenName)")
            }
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didResolveDelayedWindow, object: nil)
            }
        }
    }

    /// 采集当前激活 App 的在屏 layer-0 窗分布：最前窗屏、所有有窗屏列表以及指针所在屏。
    private func screenSnapshotForActivation(
        ofPID pid: pid_t,
        pointerLocation: NSPoint
    ) -> (frontScreen: NSScreen?, ownedScreens: [NSScreen], pointerScreen: NSScreen?) {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else {
            return (nil, [], nil)
        }
        let screens = NSScreen.screens
        var frontScreen: NSScreen?
        var ownedScreens: [NSScreen] = []
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let wd = b["Width"], let h = b["Height"],
                  wd > 60, h > 60 else { continue }
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            guard alpha > 0.05 else { continue }
            let bounds = CGRect(x: x, y: y, width: wd, height: h)
            guard let owner = screens.first(where: { WindowEnumerator.ownsByContextScreen(bounds, contextScreen: $0) }) else {
                continue
            }
            if frontScreen == nil { frontScreen = owner }
            if !ownedScreens.contains(where: { $0.localizedName == owner.localizedName }) {
                ownedScreens.append(owner)
            }
        }
        let pointerScreen = screens.first(where: { $0.frame.contains(pointerLocation) })
        return (frontScreen, ownedScreens, pointerScreen)
    }

    private static func identityKey(pid: pid_t, bundleID: String?) -> String {
        if let bundleID, !bundleID.isEmpty { return bundleID }
        if let bid = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, !bid.isEmpty {
            return bid
        }
        return "pid:\(pid)"
    }

    private func loadPersisted() {
        guard let raw = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: [String]] else { return }
        lock.lock()
        for (screenName, items) in raw {
            byScreen[screenName] = Array(items.prefix(Self.maxPerScreen))
        }
        lock.unlock()
    }

    /// 持久化时过滤临时 `pid:` 键（跨重启 PID 失效），只保留稳定的 `bundleID`
    private func persistedSnapshotLocked() -> [String: [String]] {
        var out: [String: [String]] = [:]
        for (screenName, list) in byScreen {
            let stable = list.filter { !$0.hasPrefix("pid:") }
            if !stable.isEmpty {
                out[screenName] = stable
            }
        }
        return out
    }
}
