import AppKit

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
final class ScreenRecency {
    static let shared = ScreenRecency()
    private init() {}

    private static let defaultsKey = "mru.screenBundleOrder"
    private static let maxPerScreen = 40

    private let lock = NSLock()
    /// 专用串行队列（`.userInitiated` 防高负载下记账滞后被快速 ⌘Tab 甩开）
    private let queue = DispatchQueue(label: "glance.recency", qos: .userInitiated)
    /// 屏名(localizedName)→ 身份键(`bundleID` 或 `"pid:<pid>"`，新 → 旧)，跨重启持久化
    private var byScreen: [String: [String]] = [:]
    private var observing = false

    func start() {
        guard !observing else { return }
        observing = true
        loadPersisted()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            let bid = app.bundleIdentifier
            let pointer = NSEvent.mouseLocation
            self?.queue.async { [weak self] in
                self?.note(pid: pid, bundleID: bid, pointerLocation: pointer)
            }
        }
    }

    /// 该 App 在某块屏上的名次(0 = 最近用过 ✓;没记录过 = nil ⇒ 调用方回落到全局 MRU / 窗口 Z 序 ✓)
    func rank(of pid: pid_t, bundleID: String? = nil, on screen: NSScreen) -> Int? {
        let key = Self.identityKey(pid: pid, bundleID: bundleID)
        lock.lock(); defer { lock.unlock() }
        guard let list = byScreen[screen.localizedName] else { return nil }
        if let i = list.firstIndex(of: key) { return i }
        let pidKey = "pid:\(pid)"
        if key != pidKey, let i = list.firstIndex(of: pidKey) { return i }
        return nil
    }

    /// 同步记一笔（由 Glance 面板/Dock 确认切换或当前屏前台兜底直接调用，零异步竞态且精确归属目标屏）
    func record(pid: pid_t, bundleID: String? = nil, on screen: NSScreen) {
        guard pid > 0 else { return }
        let key = Self.identityKey(pid: pid, bundleID: bundleID)
        let screenName = screen.localizedName
        var snapshotToPersist: [String: [String]]?
        lock.lock()
        var list = byScreen[screenName] ?? []
        if list.first != key {
            list.removeAll { $0 == key || $0 == "pid:\(pid)" }
            list.insert(key, at: 0)
            if list.count > Self.maxPerScreen { list.removeLast(list.count - Self.maxPerScreen) }
            byScreen[screenName] = list
            snapshotToPersist = persistedSnapshotLocked()
        }
        lock.unlock()
        if let snapshot = snapshotToPersist {
            queue.async {
                UserDefaults.standard.set(snapshot, forKey: Self.defaultsKey)
            }
        }
    }

    /// 前台 App 变了 ⇒ 记一笔（多屏 App 优先归属指针所在屏，其次取最前一扇普通窗所在屏 ✓）
    private func note(pid: pid_t, bundleID: String?, pointerLocation: NSPoint) {
        guard let screen = screenOwningActivation(ofPID: pid, pointerLocation: pointerLocation) else { return }
        record(pid: pid, bundleID: bundleID, on: screen)
    }

    /// 判定激活归属屏：若该 App 仅在单屏有可见窗，直接归该屏；
    /// 若跨多屏有窗且指针落在其中一个有窗屏上，优先归指针屏（避免另一屏辅助窗抢走归属导致本屏掉到环尾）；
    /// 否则回退到该 App 最前一扇普通窗所在屏。
    private func screenOwningActivation(ofPID pid: pid_t, pointerLocation: NSPoint) -> NSScreen? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else { return nil }
        let screens = NSScreen.screens
        var frontScreen: NSScreen?
        var ownedScreens: [NSScreen] = []
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let wd = b["Width"], let h = b["Height"],
                  wd > 60, h > 60 else { continue }
            let bounds = CGRect(x: x, y: y, width: wd, height: h)
            guard let owner = screens.first(where: { WindowEnumerator.ownsByContextScreen(bounds, contextScreen: $0) }) else {
                continue
            }
            if frontScreen == nil { frontScreen = owner }
            if !ownedScreens.contains(where: { $0.localizedName == owner.localizedName }) {
                ownedScreens.append(owner)
            }
        }
        guard let frontScreen else { return nil }
        if ownedScreens.count > 1,
           let pointerScreen = screens.first(where: { $0.frame.contains(pointerLocation) }),
           ownedScreens.contains(where: { $0.localizedName == pointerScreen.localizedName }) {
            return pointerScreen
        }
        return frontScreen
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
