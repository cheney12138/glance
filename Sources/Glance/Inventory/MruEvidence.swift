import AppKit

/// MRU 证据(ADR-0003):前台 App 激活序列。窗口级严格时序不做。
/// 排序语义:见过的按激活序;没见过的**首次露面时登记到队尾**(2026-10-14 病例修复 ✓):
/// 原来按"原输入序"接尾部 —— 而输入是 `Array(byPID.keys)` = 字典序 ✗,
/// 环里窗一开一关哈希布局就变 ⇒ 没被激活过的 App 位置跟着字典序乱跳 ✗✗
/// (用户实报「app 从左到右按最近使用倒序,有时候位置乱跳」✓)
@MainActor
final class MruEvidence {
    static let shared = MruEvidence()
    private init() {}

    private static let defaultsKey = "mru.globalBundleOrder"
    private static let maxEntries = 120

    private(set) var order: [pid_t] = []
    private var bundleOrder: [String] = []
    private var started = false
    private let persistQueue = DispatchQueue(label: "com.cheney12138.glance.mru.persist", qos: .utility)

    func start() {
        guard !started else { return }
        started = true
        loadPersistedOrder()
        if let front = NSWorkspace.shared.frontmostApplication {
            bump(front.processIdentifier, bundleID: front.bundleIdentifier)
        }
        // 每启动一个 App / 每次前台切换都算一次证据
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.processIdentifier
                let bid = app.bundleIdentifier
                Task { @MainActor in MruEvidence.shared.bump(pid, bundleID: bid) }
            }
        }
    }

    func bump(_ pid: pid_t, bundleID: String? = nil) {
        guard pid > 0 else { return }
        order.removeAll { $0 == pid }
        order.insert(pid, at: 0)
        if order.count > Self.maxEntries {
            order.removeLast(order.count - Self.maxEntries)
        }
        let bid = bundleID ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        if let bid, !bid.isEmpty {
            if bundleOrder.first != bid {
                bundleOrder.removeAll { $0 == bid }
                bundleOrder.insert(bid, at: 0)
                if bundleOrder.count > Self.maxEntries {
                    bundleOrder.removeLast(bundleOrder.count - Self.maxEntries)
                }
                let snapshot = bundleOrder
                persistQueue.async {
                    UserDefaults.standard.set(snapshot, forKey: Self.defaultsKey)
                }
            }
        }
    }

    func ordered(pids: [pid_t]) -> [pid_t] {
        let pidSet = Set(pids)
        let known = order.filter { pidSet.contains($0) }
        let knownSet = Set(known)
        let fresh = pids.filter { !knownSet.contains($0) }
        // ★ 首次露面即按输入 Z 序登记到队尾（最久未用端），与激活时前插的 MRU 语义对齐；
        //   超限时必须 `removeLast` 裁队尾（2026-12-03 修复：旧写法 `removeFirst` 会把最近常用 App 裁掉 ✗）
        if !fresh.isEmpty {
            order.append(contentsOf: fresh)
            if order.count > Self.maxEntries {
                order.removeLast(order.count - Self.maxEntries)
            }
        }
        return known + fresh
    }

    private func loadPersistedOrder() {
        guard let saved = UserDefaults.standard.stringArray(forKey: Self.defaultsKey), !saved.isEmpty else { return }
        bundleOrder = Array(saved.prefix(Self.maxEntries))
        let running = NSWorkspace.shared.runningApplications
        var pidsByBundle: [String: [pid_t]] = [:]
        for app in running where !app.isTerminated {
            guard let bid = app.bundleIdentifier, !bid.isEmpty else { continue }
            pidsByBundle[bid, default: []].append(app.processIdentifier)
        }
        var seeded: [pid_t] = []
        var seen = Set<pid_t>()
        for bid in bundleOrder {
            for pid in pidsByBundle[bid] ?? [] where seen.insert(pid).inserted {
                seeded.append(pid)
            }
        }
        order = Array(seeded.prefix(Self.maxEntries))
    }
}
