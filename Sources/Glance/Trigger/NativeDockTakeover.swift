import AppKit
import Darwin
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
    private nonisolated static let digDurationKey = "digduration-duration" as CFString
    private nonisolated static let launchAnimKey = "launchanim" as CFString
    private nonisolated static let noBouncingKey = "no-bouncing" as CFString
    private nonisolated static let orientationKey = "orientation" as CFString
    private nonisolated static let doubleEqualityTolerance = 0.0001
    private nonisolated static let lock = NSLock()
    /// 异步重载冷却锁与合并状态：独立于 `lock`，且 `reloadLock` 内部绝不反向获取 `lock`（无死锁）。
    private nonisolated static let reloadCooldownSeconds: CFAbsoluteTime = 1.5
    /// 系统 `Dock.app` 刚启动后的冷静窗口：跨进程保护（如用户手动退出后立刻重开 Glance），
    /// 避免在 `Dock.app` 尚未完成多屏 `WallpaperAgent` 绑定时二次击杀导致副屏/内建屏壁纸黑底。
    private nonisolated static let dockFreshLaunchSettleSeconds: CFAbsoluteTime = 2.0
    private nonisolated static let reloadLock = NSLock()
    private nonisolated(unsafe) static var lastReloadTimestamp: CFAbsoluteTime = 0
    private nonisolated(unsafe) static var pendingCoalescedReload: DispatchWorkItem?
    private nonisolated(unsafe) static var pendingReloadGeneration: UInt64 = 0
    /// 自重启标记短 TTL（秒）：超时自动失效，避免标记永驻导致后续真正退出漏还原原生 Dock。
    private nonisolated static let selfRelaunchTTLSeconds: CFAbsoluteTime = 10.0
    /// 本进程正处于短时自重启交接（如三指驱动自愈 1s 后拉起新实例）：
    /// 退出时在短 TTL 内跳过还原原生 Dock（保留标记与原始快照），由新实例无缝命中快路径，
    /// 彻底避免 1 秒内连续两次 `killall Dock` 令顶部菜单栏闪一下 ✓
    private nonisolated(unsafe) static var selfRelaunchMarkedAt: CFAbsoluteTime = 0

    /// 供短时自重启路径（仅确认新实例 helper 已成功拉起后）调用：退出时保留接管态不触发 `killall Dock`（10s TTL 自动失效）。
    nonisolated static func markSelfRelaunching() {
        lock.lock()
        selfRelaunchMarkedAt = CFAbsoluteTimeGetCurrent()
        lock.unlock()
        NativeGestureTakeover.markSelfRelaunching()
    }

    /// 清除自重启跳过还原标记，并级联清理手势接管标记。
    nonisolated static func clearSelfRelaunching() {
        lock.lock()
        selfRelaunchMarkedAt = 0
        lock.unlock()
        NativeGestureTakeover.clearSelfRelaunching()
    }

    // MARK: - 公开入口

    /// 按开关状态幂等应用或归还原生 Dock 接管。
    /// - Returns: `true` 表示本次确实触发（或合并调度）了 Dock 重载；否则返回 `false`。
    @discardableResult
    static func apply(enabled: Bool, glancePosition: DockPosition = Keys.currentDockPosition) -> Bool {
        let shouldReload: Bool
        lock.lock()
        if enabled {
            shouldReload = applyTakeoverLocked(glancePosition: glancePosition)
        } else {
            shouldReload = restoreLocked(forceDefaultIfMissing: false)
        }
        lock.unlock()
        // ★ 交互式入口（设置页开关 / 滑杆 / 分级重算）⇒ 锁外触发且**不等** Dock 重载：
        //   既避免主线程被 `waitUntilExit()` 卡住，也避免持 `lock` 调 `proc_pidinfo`。
        if shouldReload {
            reloadDockProcess(waitForExit: false)
        }
        return shouldReload
    }

    /// 刷新系统偏好缓存并核查接管态是否发生漂移；仅在真实漂移时才重新接管并重载原生 Dock。
    /// - Returns: `true` 表示本次确实触发（或合并调度）了 Dock 重载；否则返回 `false`。
    @discardableResult
    static func verifyAndReapplyIfNeeded(glancePosition: DockPosition = Keys.currentDockPosition) -> Bool {
        let shouldReload: Bool
        lock.lock()
        _ = CFPreferencesAppSynchronize(dockDomain)
        let mutations = DockTakeoverPlan.takeoverMutations(glancePosition: glancePosition)
        let snapshot = loadSnapshotLocked()
        let needsSnapshotUpgrade = snapshot.map {
            $0.capturedBounceKeys != true
                || $0.capturedOrientationKey != true
                || $0.capturedTimeModifierKey != true
                || $0.capturedDigDurationKey != true
        } ?? false
        guard !markerExistsLocked() || !hasRawSnapshotLocked() || needsSnapshotUpgrade || mutations.contains(where: needsWriteLocked) else {
            lock.unlock()
            return false
        }
        shouldReload = applyTakeoverLocked(glancePosition: glancePosition)
        lock.unlock()
        if shouldReload {
            reloadDockProcess(waitForExit: false)
        }
        return shouldReload
    }

    /// 供退出 / 信号守卫调用的兜底恢复：若存在脏标记或备份快照，立即还原并清理标记与快照。
    ///
    /// 这里**必须** `waitForExit: true`：调用点（`willTerminate` / 信号源）之后进程立刻就走，
    /// 不等 `killall Dock` 完成，重载可能连同进程一起消失 ⇒ 原生 Dock 留在接管态 ✗
    /// （崩溃处理器用的是另一个入口 `emergencyRestoreOnCrash()`：它不能阻塞等锁，见下）
    /// - Returns: `true` 表示本次确实同步执行了 `killall Dock`；否则返回 `false`。
    @discardableResult
    nonisolated static func restoreIfNeeded() -> Bool {
        let shouldReload: Bool
        lock.lock()
        let markedAt = selfRelaunchMarkedAt
        if markedAt > 0 {
            let elapsed = CFAbsoluteTimeGetCurrent() - markedAt
            if elapsed >= 0 && elapsed < selfRelaunchTTLSeconds {
                lock.unlock()
                glog("[Dock接管] 自重启交接：跳过退出期还原与 killall Dock（保留原值快照由新实例无缝承接 ✓）")
                return false
            }
            selfRelaunchMarkedAt = 0
        }
        guard markerExistsLocked() || hasRawSnapshotLocked() else {
            lock.unlock()
            return false
        }
        shouldReload = restoreLocked(forceDefaultIfMissing: false)
        lock.unlock()
        // 锁外执行 `proc_pidinfo` / 短休眠 / `killall Dock`，避免阻塞 `markSelfRelaunching` 或崩溃兜底抢锁。
        if shouldReload {
            reloadDockProcess(waitForExit: true)
        }
        return shouldReload
    }

    /// **崩溃专用**兜底恢复：未捕获异常处理器调用。
    ///
    /// 与 `restoreIfNeeded()` 的唯一区别是**绝不阻塞**：
    /// - 崩溃可能正好发生在**别人持锁的那一瞬间**（`apply` / `restore` 的执行体中段）⇒ 若这里
    ///   `lock.lock()`，崩溃处理器会永久卡在等锁上，原生 Dock 就再也救不回来了 ✗
    /// - 所以先 `try()`：拿到锁走完整恢复（有快照就还原用户原值）；没拿到锁就走**无锁硬恢复**，
    ///   直接把各键钉回「原生默认」（`autohide = false`、删掉其余接管键）——
    ///   宁可丢掉用户的原始快照细节，也不能让 Dock 一直不自动隐藏 ✓
    /// - 崩溃路径统一绕过 `reloadLock` 冷却锁，保证崩溃兜底绝对不死锁。
    /// - Returns: `true` 表示本次已触发 `killall Dock`；否则返回 `false`。
    @discardableResult
    nonisolated static func emergencyRestoreOnCrash() -> Bool {
        if lock.try() {
            let shouldReload = restoreLocked(forceDefaultIfMissing: false)
            lock.unlock()
            if shouldReload {
                reloadDockProcess(waitForExit: false, bypassCooldown: true)
            }
            return shouldReload
        }

        glog("[Dock接管] 崩溃兜底未取到锁（崩溃发生在持锁瞬间），改走无锁硬恢复")
        CFPreferencesSetAppValue(autohideKey, kCFBooleanFalse, dockDomain)
        CFPreferencesSetAppValue(autohideDelayKey, nil, dockDomain)
        CFPreferencesSetAppValue(autohideTimeModifierKey, nil, dockDomain)
        CFPreferencesSetAppValue(digDurationKey, nil, dockDomain)
        CFPreferencesSetAppValue(launchAnimKey, nil, dockDomain)
        CFPreferencesSetAppValue(noBouncingKey, nil, dockDomain)
        CFPreferencesSetAppValue(orientationKey, nil, dockDomain)
        _ = CFPreferencesAppSynchronize(dockDomain)
        reloadDockProcess(waitForExit: false, bypassCooldown: true)
        return true
    }

    /// 启动自愈：若上次退出遗留了脏标记（如被 SIGKILL 强杀），打印日志并按当前开关与权限决定恢复或重同步。
    /// 当缺少权限时一律归还原生 Dock，绝不在无权时重新接管。
    /// - Returns: `true` 表示本次确实触发（或合并调度）了 Dock 重载；否则返回 `false`。
    @discardableResult
    static func recoverDirtyTakeoverOnLaunchIfNeeded(permissionsGranted: Bool = true) -> Bool {
        let shouldReload: Bool
        lock.lock()

        let hasMarker = markerExistsLocked()
        let dockEnabled = Keys.isDockEnabled

        if hasMarker {
            if dockEnabled && permissionsGranted {
                shouldReload = applyTakeoverLocked(glancePosition: Keys.currentDockPosition)
            } else {
                shouldReload = restoreLocked(forceDefaultIfMissing: false)
            }
            lock.unlock()
            glog("[Dock接管] 检测到上次遗留的脏标记（可能被强杀），当前 dock.enabled=\(dockEnabled) permissionsGranted=\(permissionsGranted)")
            if shouldReload {
                reloadDockProcess(waitForExit: false)
            }
            return shouldReload
        }

        if (!dockEnabled || !permissionsGranted) && hasRawSnapshotLocked() {
            shouldReload = restoreLocked(forceDefaultIfMissing: false)
            lock.unlock()
            glog("[Dock接管] 发现残留原生 Dock 快照（dock.enabled=\(dockEnabled) permissionsGranted=\(permissionsGranted)），执行恢复")
            if shouldReload {
                reloadDockProcess(waitForExit: false)
            }
            return shouldReload
        }
        lock.unlock()
        return false
    }

    /// 供设置页应急按钮调用：强制恢复原生 Dock 并将 `Keys.dockEnabled` 置为 `false`。
    static func forceRestoreNativeDock() {
        UserDefaults.standard.set(false, forKey: Keys.dockEnabled)
        lock.lock()
        let shouldReload = restoreLocked(forceDefaultIfMissing: true)
        lock.unlock()
        // 设置页按钮 ⇒ 锁外触发且不等 Dock 重载（同 `apply(enabled:)`）
        if shouldReload {
            reloadDockProcess(waitForExit: false)
        }
    }

    /// 当原生 Dock 绕过 `autohide-delay` 弹出并卡在屏边时，确保接管偏好无漂移并强制重载 Dock 使其立刻退回屏外。
    static func forceRehideStuckDock(glancePosition: DockPosition = Keys.currentDockPosition) {
        lock.lock()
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
        lock.unlock()
        glog("[Dock接管] 强制自愈收起异常弹出/卡住的原生 Dock (parked=\(DockTakeoverPlan.parkedNativeOrientation(for: glancePosition)))")
        reloadDockProcess(waitForExit: false)
    }

    // MARK: - 内部实现（需在 lock 内调用；返回 true 表示需由调用方在释放 lock 后调 reloadDockProcess）

    private nonisolated static func applyTakeoverLocked(glancePosition: DockPosition) -> Bool {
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
           existing.capturedDigDurationKey == true,
           !mutations.contains(where: needsWriteLocked) {
            return false
        }

        _ = CFPreferencesAppSynchronize(dockDomain)
        let currentAutohide = readDockAutohideLocked()
        let currentDelay = readDockAutohideDelayLocked()
        let currentTimeModifier = readDockAutohideTimeModifierLocked()
        let currentDigDuration = readDockDigDurationLocked()
        let currentLaunchAnim = readDockLaunchAnimLocked()
        let currentNoBouncing = readDockNoBouncingLocked()
        let currentOrientation = readDockOrientationLocked()

        // 仅在尚未保存原始快照、且当前系统值不是“我们接管态”时才记录快照，防二次接管覆盖原始值。
        // 若存在旧快照（未记录 bounce 键、orientation 键、time-modifier 键或 digduration 键），在覆盖前把当前系统对应原值补进快照。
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
                capturedTimeModifierKey: true,
                digDuration: currentDigDuration,
                capturedDigDurationKey: true
            )
            saveSnapshotLocked(snapshot)
        } else if let existing = loadSnapshotLocked(),
                  existing.capturedBounceKeys != true
                    || existing.capturedOrientationKey != true
                    || existing.capturedTimeModifierKey != true
                    || existing.capturedDigDurationKey != true {
            let upgraded = DockPreferencesSnapshot(
                autohide: existing.autohide,
                autohideDelay: existing.autohideDelay,
                launchAnim: existing.capturedBounceKeys == true ? existing.launchAnim : currentLaunchAnim,
                noBouncing: existing.capturedBounceKeys == true ? existing.noBouncing : currentNoBouncing,
                capturedBounceKeys: true,
                orientation: existing.capturedOrientationKey == true ? existing.orientation : currentOrientation,
                capturedOrientationKey: true,
                autohideTimeModifier: existing.capturedTimeModifierKey == true ? existing.autohideTimeModifier : currentTimeModifier,
                capturedTimeModifierKey: true,
                digDuration: existing.capturedDigDurationKey == true ? existing.digDuration : currentDigDuration,
                capturedDigDurationKey: true
            )
            saveSnapshotLocked(upgraded)
        }

        writeMarkerLocked()

        if applyMutationsIfChangedLocked(mutations) {
            glog("[Dock接管] 已应用接管并重载原生 Dock (parked=\(DockTakeoverPlan.parkedNativeOrientation(for: glancePosition)))")
            return true
        }
        return false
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

    private nonisolated static func restoreLocked(forceDefaultIfMissing: Bool) -> Bool {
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
                capturedOrientationKey: true,
                autohideTimeModifier: nil,
                capturedTimeModifierKey: true,
                digDuration: nil,
                capturedDigDurationKey: true
            )
            mutations = DockTakeoverPlan.restoreMutations(from: fallback)
        } else {
            mutations = nil
        }

        var shouldReload = false
        if let mutations {
            shouldReload = applyMutationsIfChangedLocked(mutations)
        }

        UserDefaults.standard.removeObject(forKey: Keys.dockSavedSnapshot)
        deleteMarkerLocked()
        if shouldReload {
            glog("[Dock接管] 已归还原生 Dock 偏好")
        }
        return shouldReload
    }

    private nonisolated static func applyMutationsIfChangedLocked(_ mutations: [DockPreferenceMutation]) -> Bool {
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
        return true
    }

    /// 重载原生 Dock。
    ///
    /// `waitForExit` 的语义是**调用点要不要等这件事做完**：
    /// - `true`：退出 / 信号前的恢复。取消挂起的异步合并任务并立刻同步执行，不等就可能把重载一起带走；
    /// - `false`：交互式入口（设置页开关、滑杆）与崩溃兜底。这些路径跑在**主线程**或**崩溃线程**上，
    ///   `waitUntilExit()` 会把它们卡住（崩溃线程尤其致命：卡在那里 = 崩溃处理器永不返回）⇒ fire-and-forget；
    ///   且距上次 `killall Dock` 不足 1.5s 时自动合并并延迟到冷却期满再执行一次，防止连续双杀触发多屏壁纸竞态。
    ///
    /// 异步路径挂 `terminationHandler`：若 `killall Dock` 因 Dock 正处于上次退出的重启间隙而扑空（非 0 退出码），
    /// 0.7s 后最多补发一次重试（绕过冷却窗口），确保新拉起的 Dock 进程读取到最新偏好。
    /// 供同层接管器（如 `NativeGestureTakeover`）复用的原生 Dock 重载入口，避免重复实现 `killall Dock` 与重试逻辑。
    nonisolated static func reloadDockProcessIfNeeded(waitForExit: Bool, bypassCooldown: Bool = false) {
        reloadDockProcess(waitForExit: waitForExit, bypassCooldown: bypassCooldown)
    }

    private nonisolated static func reloadDockProcess(waitForExit: Bool,
                                                      allowRetry: Bool = true,
                                                      bypassCooldown: Bool = false) {
        if bypassCooldown {
            spawnKillallDock(waitForExit: waitForExit, allowRetry: allowRetry)
            return
        }

        if waitForExit {
            let dockSettleRemaining = dockFreshLaunchSettleRemaining()
            if dockSettleRemaining > 0 {
                let sleepDuration = min(dockSettleRemaining, dockFreshLaunchSettleSeconds)
                glog(String(format: "[Dock接管] 退出前系统 Dock 刚启动，短暂等待 %.2fs 后再执行 killall Dock",
                            sleepDuration))
                Thread.sleep(forTimeInterval: sleepDuration)
            }
            reloadLock.lock()
            pendingReloadGeneration &+= 1
            pendingCoalescedReload?.cancel()
            pendingCoalescedReload = nil
            lastReloadTimestamp = CFAbsoluteTimeGetCurrent()
            reloadLock.unlock()
            spawnKillallDock(waitForExit: true, allowRetry: allowRetry)
            return
        }

        // 异步路径：综合进程内 1.5s 冷却与跨进程 Dock 2.0s 启动冷静期（重试 allowRetry == false 绕过冷却，避免扑空后额外多等）
        if allowRetry {
            // 在 reloadLock 之外查询系统 Dock 进程启动时间，避免持锁调 LaunchServices/AppKit
            let dockSettleRemaining = dockFreshLaunchSettleRemaining()
            reloadLock.lock()
            let now = CFAbsoluteTimeGetCurrent()
            let elapsed = now - lastReloadTimestamp
            let inProcessRemaining: TimeInterval = (lastReloadTimestamp > 0 && elapsed < reloadCooldownSeconds)
                ? (reloadCooldownSeconds - elapsed)
                : 0
            let requiredDelay = max(inProcessRemaining, dockSettleRemaining)
            if requiredDelay > 0 {
                let delay = max(requiredDelay, 0.05)
                pendingReloadGeneration &+= 1
                let generation = pendingReloadGeneration
                pendingCoalescedReload?.cancel()
                let workItem = DispatchWorkItem {
                    reloadLock.lock()
                    guard pendingReloadGeneration == generation else {
                        reloadLock.unlock()
                        return
                    }
                    pendingCoalescedReload = nil
                    lastReloadTimestamp = CFAbsoluteTimeGetCurrent()
                    reloadLock.unlock()
                    spawnKillallDock(waitForExit: false, allowRetry: true)
                }
                pendingCoalescedReload = workItem
                reloadLock.unlock()
                if dockSettleRemaining > inProcessRemaining {
                    glog(String(format: "[Dock接管] 系统 Dock 刚重启，延迟 %.2fs 待多屏壁纸挂载后再执行一次 killall Dock",
                                delay))
                } else {
                    glog(String(format: "[Dock接管] 距上次重载 %.2fs (< %.1fs)，合并延迟 %.2fs 后执行一次 killall Dock",
                                elapsed, reloadCooldownSeconds, delay))
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: workItem)
                return
            }
            pendingReloadGeneration &+= 1
            pendingCoalescedReload?.cancel()
            pendingCoalescedReload = nil
            lastReloadTimestamp = now
            reloadLock.unlock()
        }

        spawnKillallDock(waitForExit: false, allowRetry: allowRetry)
    }

    /// 检查系统 `Dock.app` 实际启动时长，返回距离 2.0s 冷静期还需等待的秒数（跨进程生效）。
    /// 实测 `com.apple.dock`（LaunchAgent）的 `NSRunningApplication.launchDate` 恒为 `nil`，
    /// 因此通过 `proc_pidinfo(PROC_PIDTBSDINFO)` 读取内核进程启动时间戳；读取失败时保守返回冷静期上限，绝不 fail-open。
    private nonisolated static func dockFreshLaunchSettleRemaining() -> TimeInterval {
        let docks = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
        guard !docks.isEmpty else {
            // Dock 正处于被杀后尚未拉起的空窗期：留足冷静期待其完整启动并绑定多屏壁纸
            return dockFreshLaunchSettleSeconds
        }
        let startTimes = docks.compactMap { processStartTimeSeconds(pid: $0.processIdentifier) }
        guard let newestStartTime = startTimes.max() else {
            return dockFreshLaunchSettleSeconds
        }
        let uptime = Date().timeIntervalSince1970 - newestStartTime
        if uptime < 0 {
            return dockFreshLaunchSettleSeconds
        }
        guard uptime < dockFreshLaunchSettleSeconds else {
            return 0
        }
        return dockFreshLaunchSettleSeconds - uptime
    }

    private nonisolated static func processStartTimeSeconds(pid: pid_t) -> TimeInterval? {
        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let bytesWritten = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize)
        guard bytesWritten == expectedSize, info.pbi_start_tvsec > 0 else {
            return nil
        }
        return TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000.0
    }

    private nonisolated static func spawnKillallDock(waitForExit: Bool, allowRetry: Bool) {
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

    private nonisolated static func readDockDigDurationLocked() -> Double? {
        readDoubleLocked(key: digDurationKey)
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
