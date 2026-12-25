import Foundation
import GlanceCore

/// 原生 Dock（`com.apple.dock`）的自动隐藏接管与四重恢复守卫（见 ADR-0018）。
///
/// 职责边界：
/// - 只读写 `com.apple.dock` 的 `autohide` 与 `autohide-delay`，接管/恢复决策全部委托给 `GlanceCore.DockTakeoverPlan`；
/// - 接管前将用户原始偏好持久化快照写入 `UserDefaults.standard`（键 `Keys.dockSavedSnapshot`），
///   并在 `~/Library/Application Support/Glance/dock-takeover.marker` 落脏标记文件；
/// - 只有变更真正落盘且与当前系统值存在实际差异时，才调 `/usr/bin/killall Dock` 重载一次；
/// - `restoreIfNeeded()` 为 `nonisolated`，供正常退出与信号源直接调用；未捕获异常走
///   `emergencyRestoreOnCrash()`（不阻塞等锁，崩溃时也能保证原生 Dock 被救回来）。
@MainActor
enum NativeDockTakeover {
    private nonisolated static let dockDomain = "com.apple.dock" as CFString
    private nonisolated static let autohideKey = "autohide" as CFString
    private nonisolated static let autohideDelayKey = "autohide-delay" as CFString
    private nonisolated static let autohideTimeModifierKey = "autohide-time-modifier" as CFString
    private nonisolated static let launchAnimKey = "launchanim" as CFString
    private nonisolated static let noBouncingKey = "no-bouncing" as CFString
    private nonisolated static let orientationKey = "orientation" as CFString
    private nonisolated static let doubleEqualityTolerance = 0.0001
    private nonisolated static let lock = NSLock()
    /// 本进程正处于短时自重启交接（如三指驱动自愈 1s 后拉起新实例）：
    /// 退出时跳过还原原生 Dock（保留标记与原始快照），由新实例无缝命中快路径，
    /// 彻底避免 1 秒内连续两次 `killall Dock` 令顶部菜单栏闪一下 ✓
    private nonisolated(unsafe) static var suppressRestoreForSelfRelaunch = false

    /// 供短时自重启路径（仅确认新实例 helper 已成功拉起后）调用：退出时保留接管态不触发 `killall Dock`。
    nonisolated static func markSelfRelaunching() {
        lock.lock()
        suppressRestoreForSelfRelaunch = true
        lock.unlock()
        NativeGestureTakeover.markSelfRelaunching()
    }

    // MARK: - 公开入口

    /// 按开关状态幂等应用或归还原生 Dock 接管。
    static func apply(enabled: Bool, glancePosition: DockPosition = Keys.currentDockPosition) {
        lock.lock()
        defer { lock.unlock() }
        if enabled {
            // ★ 交互式入口（设置页开关 / 滑杆 / 分级重算）⇒ **不等** Dock 重载：
            //   这条路径跑在主线程上，`waitUntilExit()` 会把 UI 卡住几百毫秒（滑杆拖动时更明显）。
            //   killall 已经 spawn 出去了，重载与我们无关 ✓
            applyTakeoverLocked(glancePosition: glancePosition, waitForExit: false)
        } else {
            restoreLocked(forceDefaultIfMissing: false, waitForExit: false)
        }
    }

    /// 刷新系统偏好缓存并核查接管态是否发生漂移；仅在真实漂移时才重新接管并重载原生 Dock。
    static func verifyAndReapplyIfNeeded(glancePosition: DockPosition = Keys.currentDockPosition) {
        lock.lock()
        defer { lock.unlock() }
        _ = CFPreferencesAppSynchronize(dockDomain)
        let mutations = DockTakeoverPlan.takeoverMutations(glancePosition: glancePosition)
        let snapshot = loadSnapshotLocked()
        let needsSnapshotUpgrade = snapshot.map {
            $0.capturedBounceKeys != true || $0.capturedOrientationKey != true || $0.capturedTimeModifierKey != true
        } ?? false
        guard !markerExistsLocked() || !hasRawSnapshotLocked() || needsSnapshotUpgrade || mutations.contains(where: needsWriteLocked) else {
            return
        }
        applyTakeoverLocked(glancePosition: glancePosition, waitForExit: false)
    }

    /// 供退出 / 信号守卫调用的兜底恢复：若存在脏标记或备份快照，立即还原并清理标记与快照。
    ///
    /// 这里**必须** `waitForExit: true`：调用点（`willTerminate` / 信号源）之后进程立刻就走，
    /// 不等 `killall Dock` 完成，重载可能连同进程一起消失 ⇒ 原生 Dock 留在接管态 ✗
    /// （崩溃处理器用的是另一个入口 `emergencyRestoreOnCrash()`：它不能阻塞等锁，见下）
    nonisolated static func restoreIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        if suppressRestoreForSelfRelaunch {
            glog("[Dock接管] 自重启交接：跳过退出期还原与 killall Dock（保留原值快照由新实例无缝承接 ✓）")
            return
        }
        guard markerExistsLocked() || hasRawSnapshotLocked() else { return }
        restoreLocked(forceDefaultIfMissing: false, waitForExit: true)
    }

    /// **崩溃专用**兜底恢复：未捕获异常处理器调用。
    ///
    /// 与 `restoreIfNeeded()` 的唯一区别是**绝不阻塞**：
    /// - 崩溃可能正好发生在**别人持锁的那一瞬间**（`apply` / `restore` 的执行体中段）⇒ 若这里
    ///   `lock.lock()`，崩溃处理器会永久卡在等锁上，原生 Dock 就再也救不回来了 ✗
    /// - 所以先 `try()`：拿到锁走完整恢复（有快照就还原用户原值）；没拿到锁就走**无锁硬恢复**，
    ///   直接把两个键钉回「原生默认」（`autohide = false`、删掉 `autohide-delay`）——
    ///   宁可丢掉用户的原始快照细节，也不能让 Dock 一直不自动隐藏 ✓
    nonisolated static func emergencyRestoreOnCrash() {
        if lock.try() {
            defer { lock.unlock() }
            restoreLocked(forceDefaultIfMissing: false, waitForExit: false)
            return
        }

        glog("[Dock接管] 崩溃兜底未取到锁（崩溃发生在持锁瞬间），改走无锁硬恢复")
        CFPreferencesSetAppValue(autohideKey, kCFBooleanFalse, dockDomain)
        CFPreferencesSetAppValue(autohideDelayKey, nil, dockDomain)
        CFPreferencesSetAppValue(autohideTimeModifierKey, nil, dockDomain)
        CFPreferencesSetAppValue(launchAnimKey, nil, dockDomain)
        CFPreferencesSetAppValue(noBouncingKey, nil, dockDomain)
        _ = CFPreferencesAppSynchronize(dockDomain)
        reloadDockProcess(waitForExit: false)
    }

    /// 启动自愈：若上次退出遗留了脏标记（如被 SIGKILL 强杀），打印日志并按当前开关决定恢复或重同步。
    static func recoverDirtyTakeoverOnLaunchIfNeeded() {
        lock.lock()
        defer { lock.unlock() }

        let hasMarker = markerExistsLocked()
        let dockEnabled = Keys.isDockEnabled

        if hasMarker {
            glog("[Dock接管] 检测到上次遗留的脏标记（可能被强杀），当前 dock.enabled=\(dockEnabled)")
            if dockEnabled {
                applyTakeoverLocked(glancePosition: Keys.currentDockPosition, waitForExit: false)
            } else {
                restoreLocked(forceDefaultIfMissing: false, waitForExit: false)
            }
            return
        }

        if !dockEnabled && hasRawSnapshotLocked() {
            glog("[Dock接管] 发现残留原生 Dock 快照且功能已关闭，执行恢复")
            restoreLocked(forceDefaultIfMissing: false, waitForExit: false)
        }
    }

    /// 供设置页应急按钮调用：强制恢复原生 Dock 并将 `Keys.dockEnabled` 置为 `false`。
    static func forceRestoreNativeDock() {
        UserDefaults.standard.set(false, forKey: Keys.dockEnabled)
        lock.lock()
        defer { lock.unlock() }
        // 设置页按钮 ⇒ 交互式路径，不等 Dock 重载（同 `apply(enabled:)`）
        restoreLocked(forceDefaultIfMissing: true, waitForExit: false)
    }

    /// 当原生 Dock 绕过 `autohide-delay` 弹出并卡在屏边时，确保接管偏好无漂移并强制重载 Dock 使其立刻退回屏外。
    static func forceRehideStuckDock(glancePosition: DockPosition = Keys.currentDockPosition) {
        lock.lock()
        defer { lock.unlock() }
        _ = CFPreferencesAppSynchronize(dockDomain)
        let mutations = DockTakeoverPlan.takeoverMutations(glancePosition: glancePosition)
        var changed = false
        for mutation in mutations where needsWriteLocked(mutation) {
            switch mutation {
            case .setBool(let key, let value):
                CFPreferencesSetAppValue(key as CFString, value ? kCFBooleanTrue : kCFBooleanFalse, dockDomain)
            case .setDouble(let key, let value):
                CFPreferencesSetAppValue(key as CFString, NSNumber(value: value), dockDomain)
            case .setString(let key, let value):
                CFPreferencesSetAppValue(key as CFString, value as CFString, dockDomain)
            case .remove(let key):
                CFPreferencesSetAppValue(key as CFString, nil, dockDomain)
            }
            changed = true
        }
        if changed {
            _ = CFPreferencesAppSynchronize(dockDomain)
        }
        glog("[Dock接管] 强制自愈收起异常弹出/卡住的原生 Dock (parked=\(DockTakeoverPlan.parkedNativeOrientation(for: glancePosition)))")
        reloadDockProcess(waitForExit: false)
    }

    // MARK: - 内部实现（需在 lock 内调用）

    private nonisolated static func applyTakeoverLocked(glancePosition: DockPosition, waitForExit: Bool) {
        let mutations = DockTakeoverPlan.takeoverMutations(glancePosition: glancePosition)

        // ★ 2026-11-25 病例（滑杆拖一下就读一次盘 / 同步一次 CFPreferences）：
        //   设置页拖动图标/预览速度滑杆会**高频**回调到 `apply(enabled: true)`，而原实现每次都
        //   `CFPreferencesAppSynchronize` + `writeMarkerLocked()`（原子写一个新文件）。
        //   ⇒ 快路径：脏标记在 + 完整快照在 + 偏好已经是接管值 ⇒ 没有任何事要做，直接早退：
        //     零 `CFPreferencesAppSynchronize`、零磁盘写、零 `killall Dock` ✓
        if markerExistsLocked(),
           let existing = loadSnapshotLocked(),
           existing.capturedBounceKeys == true,
           existing.capturedOrientationKey == true,
           existing.capturedTimeModifierKey == true,
           !mutations.contains(where: needsWriteLocked) {
            return
        }

        _ = CFPreferencesAppSynchronize(dockDomain)
        let currentAutohide = readDockAutohideLocked()
        let currentDelay = readDockAutohideDelayLocked()
        let currentTimeModifier = readDockAutohideTimeModifierLocked()
        let currentLaunchAnim = readDockLaunchAnimLocked()
        let currentNoBouncing = readDockNoBouncingLocked()
        let currentOrientation = readDockOrientationLocked()

        // 仅在尚未保存原始快照、且当前系统值不是“我们接管态”时才记录快照，防二次接管覆盖原始值。
        // 若存在旧快照（未记录 bounce 键、orientation 键或 time-modifier 键），在覆盖前把当前系统对应原值补进快照。
        if !hasRawSnapshotLocked(),
           !DockTakeoverPlan.looksLikeOurTakeover(autohide: currentAutohide, autohideDelay: currentDelay) {
            let snapshot = DockPreferencesSnapshot(
                autohide: currentAutohide,
                autohideDelay: currentDelay,
                launchAnim: currentLaunchAnim,
                noBouncing: currentNoBouncing,
                capturedBounceKeys: true,
                orientation: currentOrientation,
                capturedOrientationKey: true,
                autohideTimeModifier: currentTimeModifier,
                capturedTimeModifierKey: true
            )
            saveSnapshotLocked(snapshot)
        } else if let existing = loadSnapshotLocked(),
                  existing.capturedBounceKeys != true || existing.capturedOrientationKey != true || existing.capturedTimeModifierKey != true {
            let upgraded = DockPreferencesSnapshot(
                autohide: existing.autohide,
                autohideDelay: existing.autohideDelay,
                launchAnim: existing.capturedBounceKeys == true ? existing.launchAnim : currentLaunchAnim,
                noBouncing: existing.capturedBounceKeys == true ? existing.noBouncing : currentNoBouncing,
                capturedBounceKeys: true,
                orientation: existing.capturedOrientationKey == true ? existing.orientation : currentOrientation,
                capturedOrientationKey: true,
                autohideTimeModifier: existing.capturedTimeModifierKey == true ? existing.autohideTimeModifier : currentTimeModifier,
                capturedTimeModifierKey: true
            )
            saveSnapshotLocked(upgraded)
        }

        writeMarkerLocked()

        if applyMutationsAndReloadIfChangedLocked(mutations, waitForExit: waitForExit) {
            glog("[Dock接管] 已应用接管并重载原生 Dock (parked=\(DockTakeoverPlan.parkedNativeOrientation(for: glancePosition)))")
        }
    }

    /// 只读判据：这条 mutation **会不会**真的改变当前值。零写入、零同步（同步只发生在真的有改动后）✓
    private nonisolated static func needsWriteLocked(_ mutation: DockPreferenceMutation) -> Bool {
        switch mutation {
        case .setBool(let key, let value):
            return readBoolLocked(key: key as CFString) != value
        case .setDouble(let key, let value):
            let current = readDoubleLocked(key: key as CFString)
            return current.map { abs($0 - value) >= doubleEqualityTolerance } ?? true
        case .setString(let key, let value):
            return readStringLocked(key: key as CFString) != value
        case .remove(let key):
            return CFPreferencesCopyAppValue(key as CFString, dockDomain) != nil
        }
    }

    private nonisolated static func restoreLocked(forceDefaultIfMissing: Bool, waitForExit: Bool) {
        _ = CFPreferencesAppSynchronize(dockDomain)
        let currentAutohide = readDockAutohideLocked()
        let currentDelay = readDockAutohideDelayLocked()
        let snapshot = loadSnapshotLocked()

        let mutations: [DockPreferenceMutation]?
        if let snapshot {
            mutations = DockTakeoverPlan.restoreMutations(from: snapshot)
        } else if forceDefaultIfMissing
                    || DockTakeoverPlan.looksLikeOurTakeover(autohide: currentAutohide, autohideDelay: currentDelay) {
            let fallback = DockPreferencesSnapshot(
                autohide: false,
                autohideDelay: nil,
                launchAnim: nil,
                noBouncing: nil,
                capturedBounceKeys: true,
                orientation: nil,
                capturedOrientationKey: nil,
                autohideTimeModifier: nil,
                capturedTimeModifierKey: true
            )
            mutations = DockTakeoverPlan.restoreMutations(from: fallback)
        } else {
            mutations = nil
        }

        var didReload = false
        if let mutations {
            didReload = applyMutationsAndReloadIfChangedLocked(mutations, waitForExit: waitForExit)
        }

        UserDefaults.standard.removeObject(forKey: Keys.dockSavedSnapshot)
        deleteMarkerLocked()
        if didReload {
            glog("[Dock接管] 已归还原生 Dock 偏好")
        }
    }

    @discardableResult
    private nonisolated static func applyMutationsAndReloadIfChangedLocked(_ mutations: [DockPreferenceMutation],
                                                                         waitForExit: Bool) -> Bool {
        var changed = false

        // 只有真正需要写的那些才 set（判据与上面的快路径同一份，见 `needsWriteLocked`）
        for mutation in mutations where needsWriteLocked(mutation) {
            switch mutation {
            case .setBool(let key, let value):
                CFPreferencesSetAppValue(key as CFString, value ? kCFBooleanTrue : kCFBooleanFalse, dockDomain)

            case .setDouble(let key, let value):
                CFPreferencesSetAppValue(key as CFString, NSNumber(value: value), dockDomain)

            case .setString(let key, let value):
                CFPreferencesSetAppValue(key as CFString, value as CFString, dockDomain)

            case .remove(let key):
                CFPreferencesSetAppValue(key as CFString, nil, dockDomain)
            }
            changed = true
        }

        guard changed else { return false }
        guard CFPreferencesAppSynchronize(dockDomain) else {
            glog("[Dock接管] 写入 com.apple.dock 偏好同步失败，跳过重载")
            return false
        }
        reloadDockProcess(waitForExit: waitForExit)
        return true
    }

    /// 重载原生 Dock。
    ///
    /// `waitForExit` 的语义是**调用点要不要等这件事做完**：
    /// - `true`：退出 / 信号 / 崩溃前的恢复。调用点之后进程立刻消失，不等就可能把重载一起带走；
    /// - `false`：交互式入口（设置页开关、滑杆）与崩溃兜底。这些路径跑在**主线程**或**崩溃线程**上，
    ///   `waitUntilExit()` 会把它们卡住（崩溃线程尤其致命：卡在那里 = 崩溃处理器永不返回）⇒ fire-and-forget。
    ///
    /// 异步路径挂 `terminationHandler`：若 `killall Dock` 因 Dock 正处于上次退出的重启间隙而扑空（非 0 退出码），
    /// 0.7s 后最多补发一次重试，确保新拉起的 Dock 进程读取到最新偏好。
    /// 供同层接管器（如 `NativeGestureTakeover`）复用的原生 Dock 重载入口，避免重复实现 `killall Dock` 与重试逻辑。
    nonisolated static func reloadDockProcessIfNeeded(waitForExit: Bool) {
        reloadDockProcess(waitForExit: waitForExit)
    }

    private nonisolated static func reloadDockProcess(waitForExit: Bool, allowRetry: Bool = true) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        task.arguments = ["Dock"]
        if !waitForExit {
            task.terminationHandler = { finishedTask in
                guard finishedTask.terminationStatus != 0 else { return }
                if allowRetry {
                    glog("[Dock接管] killall Dock 退出码 \(finishedTask.terminationStatus)，0.7s 后重试一次")
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.7) {
                        reloadDockProcess(waitForExit: false, allowRetry: false)
                    }
                } else {
                    glog("[Dock接管] 重试 killall Dock 仍返回退出码 \(finishedTask.terminationStatus)")
                }
            }
        }
        do {
            try task.run()
        } catch {
            glog("[Dock接管] 无法执行 killall Dock: \(error.localizedDescription)")
            return
        }
        guard waitForExit else { return }
        task.waitUntilExit()
        if task.terminationStatus != 0 {
            glog("[Dock接管] killall Dock 退出码 \(task.terminationStatus)")
        }
    }

    // MARK: - 偏好读写

    private nonisolated static func readDockAutohideLocked() -> Bool? {
        readBoolLocked(key: autohideKey)
    }

    private nonisolated static func readDockAutohideDelayLocked() -> Double? {
        readDoubleLocked(key: autohideDelayKey)
    }

    private nonisolated static func readDockAutohideTimeModifierLocked() -> Double? {
        readDoubleLocked(key: autohideTimeModifierKey)
    }

    private nonisolated static func readDockLaunchAnimLocked() -> Bool? {
        readBoolLocked(key: launchAnimKey)
    }

    private nonisolated static func readDockNoBouncingLocked() -> Bool? {
        readBoolLocked(key: noBouncingKey)
    }

    private nonisolated static func readDockOrientationLocked() -> String? {
        readStringLocked(key: orientationKey)
    }

    private nonisolated static func readBoolLocked(key: CFString) -> Bool? {
        guard let raw = CFPreferencesCopyAppValue(key, dockDomain) else { return nil }
        if let value = raw as? Bool { return value }
        if let number = raw as? NSNumber { return number.boolValue }
        return nil
    }

    private nonisolated static func readDoubleLocked(key: CFString) -> Double? {
        guard let raw = CFPreferencesCopyAppValue(key, dockDomain) else { return nil }
        if let number = raw as? NSNumber { return number.doubleValue }
        return nil
    }

    private nonisolated static func readStringLocked(key: CFString) -> String? {
        CFPreferencesCopyAppValue(key, dockDomain) as? String
    }

    // MARK: - 快照与脏标记

    private nonisolated static func hasRawSnapshotLocked() -> Bool {
        UserDefaults.standard.object(forKey: Keys.dockSavedSnapshot) != nil
    }

    private nonisolated static func saveSnapshotLocked(_ snapshot: DockPreferencesSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: Keys.dockSavedSnapshot)
    }

    private nonisolated static func loadSnapshotLocked() -> DockPreferencesSnapshot? {
        guard let raw = UserDefaults.standard.object(forKey: Keys.dockSavedSnapshot) else { return nil }
        let data: Data?
        if let rawData = raw as? Data {
            data = rawData
        } else if let rawString = raw as? String {
            data = rawString.data(using: .utf8)
        } else {
            data = nil
        }
        guard let data else { return nil }
        return try? JSONDecoder().decode(DockPreferencesSnapshot.self, from: data)
    }

    private nonisolated static var markerURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base
            .appendingPathComponent("Glance", isDirectory: true)
            .appendingPathComponent("dock-takeover.marker")
    }

    private nonisolated static func markerExistsLocked() -> Bool {
        FileManager.default.fileExists(atPath: markerURL.path)
    }

    private nonisolated static func writeMarkerLocked() {
        let url = markerURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try? Data("dock-takeover".utf8).write(to: url, options: .atomic)
    }

    private nonisolated static func deleteMarkerLocked() {
        try? FileManager.default.removeItem(at: markerURL)
    }
}
