import Foundation
import GlanceCore

/// 系统调度中心上滑手势接管与四重恢复守卫（对标 `NativeDockTakeover`）。
///
/// 职责边界：
/// - 接管/还原决策全部委托给 `GlanceCore.StageGestureTakeoverPlan`；
/// - 硬红线：**永远不写入或删除 `TrackpadThreeFingerDrag`**；三指拖移开启时死守 4 指，绝不碰三指竖滑键；
/// - 接管前将用户原始偏好持久化快照写入 `UserDefaults.standard`（键 `StagePolicy.savedGestureSnapshotKey`），
///   并在 `~/Library/Application Support/Glance/stage-gesture-takeover.marker` 落脏标记文件；
/// - 变更真正落盘且与当前系统值存在差异时，同步全部 3 个域，并按 `reloadDock` 参数决定是否重载原生 Dock；
/// - `restoreIfNeeded(reloadDock:)` 为 `nonisolated`，供正常退出与信号源直接调用；未捕获异常走
///   `emergencyRestoreOnCrash()`（使用 `lock.try()` 绝不阻塞死锁）。
@MainActor
enum NativeGestureTakeover {
    private nonisolated static let builtInDomain = StagePrefDomain.builtInTrackpad.rawValue as CFString
    private nonisolated static let bluetoothDomain = StagePrefDomain.bluetoothTrackpad.rawValue as CFString
    private nonisolated static let dockDomain = StagePrefDomain.dock.rawValue as CFString
    private nonisolated static let allDomains: [CFString] = [builtInDomain, bluetoothDomain, dockDomain]

    private nonisolated static let threeFingerDragKey = StageGestureTakeoverPlan.threeFingerDragKey as CFString
    private nonisolated static let threeFingerVertKey = StageGestureTakeoverPlan.threeFingerVertKey as CFString
    private nonisolated static let fourFingerVertKey = StageGestureTakeoverPlan.fourFingerVertKey as CFString
    private nonisolated static let dockMissionControlGestureKey = StageGestureTakeoverPlan.dockMissionControlGestureKey as CFString
    private nonisolated static let dockAppExposeGestureKey = StageGestureTakeoverPlan.dockAppExposeGestureKey as CFString

    private nonisolated static let lock = NSLock()
    /// 本进程正处于短时自重启交接：退出时跳过还原与 `killall Dock`，由新实例无缝承接接管态。
    private nonisolated(unsafe) static var suppressRestoreForSelfRelaunch = false
    /// 当前激活接管的指型（0 = 未接管，3 或 4 = 当前接管指型），供崩溃兜底无锁路径精确恢复。
    private nonisolated(unsafe) static var activeTargetFingers: Int = 0

    /// 供短时自重启路径调用：退出时保留接管态不触发 `killall Dock`。
    nonisolated static func markSelfRelaunching() {
        lock.lock()
        suppressRestoreForSelfRelaunch = true
        lock.unlock()
    }

    // MARK: - 系统手势状态读取

    /// 读取内建与蓝牙触控板两个域的 `TrackpadThreeFingerDrag`（任一为 true / 1 即返回 true）。
    nonisolated static func isThreeFingerDragEnabled() -> Bool {
        let builtIn = readBool(domain: builtInDomain, key: threeFingerDragKey) ?? false
        let bluetooth = readBool(domain: bluetoothDomain, key: threeFingerDragKey) ?? false
        return builtIn || bluetooth
    }

    /// 计算当前应接管与识别的指型（三指拖移开启时强制返回 4）。
    nonisolated static func effectiveFingerCount() -> Int {
        StageGestureTakeoverPlan.effectiveFingerCount(
            preference: StagePolicy.swipeFingers(),
            threeFingerDragEnabled: isThreeFingerDragEnabled()
        )
    }

    /// 显式同步内建与蓝牙触控板偏好域，确保外部（如系统设置）修改 `TrackpadThreeFingerDrag` 后立即可见。
    nonisolated static func synchronizeTrackpadDomains() {
        _ = CFPreferencesAppSynchronize(builtInDomain)
        _ = CFPreferencesAppSynchronize(bluetoothDomain)
    }

    // MARK: - 公开入口

    /// 按双开关状态幂等应用或归还系统调度中心上滑 / 应用 Exposé 下滑手势接管。
    /// - Parameter reloadDock: `false` 时仅落盘 `CFPreferences` 不单独 `killall Dock`
    ///   （便于启动期与 `NativeDockTakeover` 合并为单次重载，避免菜单栏双闪）。
    /// - Returns: `true` 表示本次确实写入并同步了新偏好，但因 `reloadDock == false` 尚未重载 Dock；否则返回 `false`。
    @discardableResult
    static func apply(
        missionControlEnabled: Bool,
        appExposeEnabled: Bool,
        reloadDock: Bool = true
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if !missionControlEnabled && !appExposeEnabled {
            return restoreLocked(forceDefaultIfMissing: false, reloadDock: reloadDock, waitForExit: false)
        }
        return applyTakeoverLocked(
            missionControlEnabled: missionControlEnabled,
            appExposeEnabled: appExposeEnabled,
            reloadDock: reloadDock,
            waitForExit: false
        )
    }

    /// 兼容旧入口：按开关状态幂等应用或归还系统手势接管。
    @discardableResult
    static func apply(enabled: Bool, reloadDock: Bool = true) -> Bool {
        apply(
            missionControlEnabled: enabled,
            appExposeEnabled: enabled && StagePolicy.isAppExposeTakeoverEnabled(),
            reloadDock: reloadDock
        )
    }

    /// 启动自愈：若检测到残留 `.marker` 或功能已关闭却残留快照，按调度中心上滑与 Exposé 下滑开关决定重同步或恢复。
    /// - Returns: `true` 表示本次确实写入并同步了新偏好，但因 `reloadDock == false` 尚未重载 Dock；否则返回 `false`。
    @discardableResult
    static func recoverDirtyTakeoverOnLaunchIfNeeded(reloadDock: Bool = true) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let hasMarker = markerExistsLocked()
        let mcEnabled = StagePolicy.isTakeoverEnabled()
        let exposeEnabled = StagePolicy.isAppExposeTakeoverEnabled()
        let anyEnabled = mcEnabled || exposeEnabled

        if hasMarker {
            glog("[手势接管] 检测到上次遗留的脏标记（可能被强杀），当前 mc=\(mcEnabled), expose=\(exposeEnabled)")
            if anyEnabled {
                return applyTakeoverLocked(
                    missionControlEnabled: mcEnabled,
                    appExposeEnabled: exposeEnabled,
                    reloadDock: reloadDock,
                    waitForExit: false
                )
            } else {
                return restoreLocked(forceDefaultIfMissing: false, reloadDock: reloadDock, waitForExit: false)
            }
        }

        if !anyEnabled && hasRawSnapshotLocked() {
            glog("[手势接管] 发现残留手势快照且功能已关闭，执行恢复")
            return restoreLocked(forceDefaultIfMissing: false, reloadDock: reloadDock, waitForExit: false)
        }
        return false
    }

    /// 供正常退出 / 信号退出守卫调用的兜底恢复（`waitForExit: true`，支持自重启交接跳过）。
    /// - Returns: `true` 表示本次确实写入并同步了偏好，但因 `reloadDock == false` 尚未重载 Dock；否则返回 `false`。
    @discardableResult
    nonisolated static func restoreIfNeeded(reloadDock: Bool = true) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if suppressRestoreForSelfRelaunch {
            glog("[手势接管] 自重启交接：跳过退出期还原与 killall Dock（保留原值快照由新实例无缝承接 ✓）")
            return false
        }
        guard markerExistsLocked() || hasRawSnapshotLocked() else { return false }
        return restoreLocked(forceDefaultIfMissing: false, reloadDock: reloadDock, waitForExit: true)
    }

    /// **崩溃专用**兜底恢复：未捕获异常处理器调用，使用 `lock.try()` 绝不阻塞死锁。
    /// 拿不到锁时走无锁硬恢复：仅在确有激活接管（3 或 4 指）时精准恢复对应竖滑键与 Dock 手势键，
    /// 同步全部 3 个域，并按 `reloadDock` 决定是否异步 `killall Dock`（绕过冷却锁）。
    /// - Returns: `true` 表示本次确实写入并同步了偏好，但因 `reloadDock == false` 尚未重载 Dock；否则返回 `false`。
    @discardableResult
    nonisolated static func emergencyRestoreOnCrash(reloadDock: Bool = true) -> Bool {
        if lock.try() {
            defer { lock.unlock() }
            guard markerExistsLocked() || hasRawSnapshotLocked() else { return false }
            return restoreLocked(forceDefaultIfMissing: false, reloadDock: reloadDock, waitForExit: false, bypassCooldown: true)
        }

        let fingers = activeTargetFingers
        guard fingers == 3 || fingers == 4 else { return false }

        glog("[手势接管] 崩溃兜底未取到锁（崩溃发生在持锁瞬间），改走无锁硬恢复 (targetFingers=\(fingers))")
        if fingers == 3 && !isThreeFingerDragEnabled() {
            CFPreferencesSetAppValue(threeFingerVertKey, NSNumber(value: 2), builtInDomain)
            CFPreferencesSetAppValue(threeFingerVertKey, NSNumber(value: 2), bluetoothDomain)
        } else if fingers == 4 {
            CFPreferencesSetAppValue(fourFingerVertKey, NSNumber(value: 2), builtInDomain)
            CFPreferencesSetAppValue(fourFingerVertKey, NSNumber(value: 2), bluetoothDomain)
        }
        CFPreferencesSetAppValue(dockMissionControlGestureKey, kCFBooleanTrue, dockDomain)
        CFPreferencesSetAppValue(dockAppExposeGestureKey, kCFBooleanTrue, dockDomain)
        synchronizeAllDomains()
        if reloadDock {
            NativeDockTakeover.reloadDockProcessIfNeeded(waitForExit: false, bypassCooldown: true)
        }
        return !reloadDock
    }

    // MARK: - 内部实现（需在 lock 内调用）

    private nonisolated static func computeDesiredMutations(
        targetFingers: Int,
        missionControlEnabled: Bool,
        appExposeEnabled: Bool,
        snapshot: StageGestureSnapshot?
    ) -> [StagePrefMutation] {
        var mutations = StageGestureTakeoverPlan.takeoverMutations(
            targetFingers: targetFingers,
            takeoverMissionControl: missionControlEnabled,
            takeoverAppExpose: appExposeEnabled
        )
        if let snapshot {
            // 从「双向全开」退回单侧时，精确还原此前被清零的共享 vertKey，让另一方向原生手势立刻恢复。
            if missionControlEnabled != appExposeEnabled {
                mutations.append(contentsOf: StageGestureTakeoverPlan.restoreVertSwipeMutations(from: snapshot))
            }
            if !missionControlEnabled {
                mutations.append(
                    StageGestureTakeoverPlan.restoreDockGestureMutation(
                        key: StageGestureTakeoverPlan.dockMissionControlGestureKey,
                        originalValue: snapshot.dockShowMissionControlGesture,
                        defaultWhenSnapshotNil: true,
                        hasSnapshot: true
                    )
                )
            }
            if !appExposeEnabled, snapshot.capturedAppExposeKey {
                mutations.append(
                    StageGestureTakeoverPlan.restoreDockGestureMutation(
                        key: StageGestureTakeoverPlan.dockAppExposeGestureKey,
                        originalValue: snapshot.dockShowAppExposeGesture,
                        defaultWhenSnapshotNil: true,
                        hasSnapshot: true
                    )
                )
            }
        }
        return mutations
    }

    @discardableResult
    private nonisolated static func applyTakeoverLocked(
        missionControlEnabled: Bool,
        appExposeEnabled: Bool,
        reloadDock: Bool,
        waitForExit: Bool
    ) -> Bool {
        // 先同步全部域再读 TrackpadThreeFingerDrag 与当前偏好值，避免命中过期 cfprefsd 缓存。
        synchronizeAllDomains()

        let targetFingers = effectiveFingerCount()
        let existingSnapshot = loadSnapshotLocked()
        let initialMutations = computeDesiredMutations(
            targetFingers: targetFingers,
            missionControlEnabled: missionControlEnabled,
            appExposeEnabled: appExposeEnabled,
            snapshot: existingSnapshot
        )

        // 快路径：脏标记在 + 快照存在 + 目标指型一致 + 所需的 Exposé 键已采集 + 偏好已是目标值 ⇒ 零写入、零同步、零重载。
        if markerExistsLocked(),
           let existing = existingSnapshot,
           existing.capturedTargetFingers == targetFingers,
           (!appExposeEnabled || existing.capturedAppExposeKey),
           !initialMutations.contains(where: needsWriteLocked) {
            activeTargetFingers = targetFingers
            return false
        }

        var combinedChanged = false

        // 若指型发生变化（如用户在系统设置中开关了三指拖移或切换了偏好），先精确还原旧指型键并同步再重新快照。
        if let existing = loadSnapshotLocked(), existing.capturedTargetFingers != targetFingers {
            let rollbackMutations = StageGestureTakeoverPlan.restoreMutations(from: existing)
            combinedChanged = applyMutationsLocked(rollbackMutations) || combinedChanged
            synchronizeAllDomains()
            UserDefaults.standard.removeObject(forKey: StagePolicy.savedGestureSnapshotKey)
        }

        var didCreateFreshSnapshot = false
        var effectiveSnapshot = loadSnapshotLocked()
        if let existing = effectiveSnapshot {
            // 升级旧快照：首次接管 Exposé 前先采集系统原值，确保退出或关闭时能精确还原。
            if !existing.capturedAppExposeKey && appExposeEnabled {
                let upgraded = StageGestureSnapshot(
                    builtInThreeFingerVert: existing.builtInThreeFingerVert,
                    builtInFourFingerVert: existing.builtInFourFingerVert,
                    bluetoothThreeFingerVert: existing.bluetoothThreeFingerVert,
                    bluetoothFourFingerVert: existing.bluetoothFourFingerVert,
                    dockShowMissionControlGesture: existing.dockShowMissionControlGesture,
                    capturedTargetFingers: existing.capturedTargetFingers,
                    dockShowAppExposeGesture: readBool(domain: dockDomain, key: dockAppExposeGestureKey),
                    capturedAppExposeKey: true
                )
                saveSnapshotLocked(upgraded)
                effectiveSnapshot = upgraded
            }
        } else {
            let snapshot = StageGestureSnapshot(
                builtInThreeFingerVert: readInt(domain: builtInDomain, key: threeFingerVertKey),
                builtInFourFingerVert: readInt(domain: builtInDomain, key: fourFingerVertKey),
                bluetoothThreeFingerVert: readInt(domain: bluetoothDomain, key: threeFingerVertKey),
                bluetoothFourFingerVert: readInt(domain: bluetoothDomain, key: fourFingerVertKey),
                dockShowMissionControlGesture: readBool(domain: dockDomain, key: dockMissionControlGestureKey),
                capturedTargetFingers: targetFingers,
                dockShowAppExposeGesture: readBool(domain: dockDomain, key: dockAppExposeGestureKey),
                capturedAppExposeKey: true
            )
            saveSnapshotLocked(snapshot)
            effectiveSnapshot = snapshot
            didCreateFreshSnapshot = true
        }

        activeTargetFingers = targetFingers
        writeMarkerLocked()

        // 刚新建的快照从未被我们清零过 vertKey，因此单侧开启时无需额外追加还原指令。
        let desiredMutations = computeDesiredMutations(
            targetFingers: targetFingers,
            missionControlEnabled: missionControlEnabled,
            appExposeEnabled: appExposeEnabled,
            snapshot: didCreateFreshSnapshot ? nil : effectiveSnapshot
        )
        combinedChanged = applyMutationsLocked(desiredMutations) || combinedChanged

        guard combinedChanged else { return false }
        guard synchronizeAllDomains() else {
            glog("[手势接管] 写入系统手势偏好同步失败，跳过重载 Dock")
            return false
        }
        if reloadDock {
            NativeDockTakeover.reloadDockProcessIfNeeded(waitForExit: waitForExit)
        }
        glog("[手势接管] 已应用系统手势接管 (mc=\(missionControlEnabled), expose=\(appExposeEnabled), targetFingers=\(targetFingers), reloadDock=\(reloadDock))")
        return !reloadDock
    }

    @discardableResult
    private nonisolated static func restoreLocked(forceDefaultIfMissing: Bool,
                                                  reloadDock: Bool,
                                                  waitForExit: Bool,
                                                  bypassCooldown: Bool = false) -> Bool {
        synchronizeAllDomains()
        let snapshot = loadSnapshotLocked()

        let mutations: [StagePrefMutation]?
        if let snapshot {
            mutations = StageGestureTakeoverPlan.restoreMutations(from: snapshot)
        } else if forceDefaultIfMissing || markerExistsLocked() {
            mutations = StageGestureTakeoverPlan.restoreMutations(from: nil)
        } else {
            mutations = nil
        }

        var changed = false
        if let mutations {
            changed = applyMutationsLocked(mutations)
        }

        var syncOK = true
        if changed {
            syncOK = synchronizeAllDomains()
            if !syncOK {
                glog("[手势接管] 恢复系统手势偏好同步失败，保留快照与脏标记并跳过重载 Dock")
            }
        }

        if !changed || syncOK {
            if hasRawSnapshotLocked() {
                UserDefaults.standard.removeObject(forKey: StagePolicy.savedGestureSnapshotKey)
            }
            deleteMarkerLocked()
            activeTargetFingers = 0
        }

        if changed && syncOK {
            if reloadDock {
                NativeDockTakeover.reloadDockProcessIfNeeded(waitForExit: waitForExit, bypassCooldown: bypassCooldown)
            }
            glog("[手势接管] 已归还调度中心上滑手势偏好 (reloadDock=\(reloadDock))")
            return !reloadDock
        }
        return false
    }

    private nonisolated static func applyMutationsLocked(_ mutations: [StagePrefMutation]) -> Bool {
        var changed = false
        for mutation in mutations where needsWriteLocked(mutation) {
            switch mutation {
            case let .setInt(domain, key, value):
                CFPreferencesSetAppValue(key as CFString, NSNumber(value: value), domain.rawValue as CFString)
            case let .setBool(domain, key, value):
                CFPreferencesSetAppValue(key as CFString, value ? kCFBooleanTrue : kCFBooleanFalse, domain.rawValue as CFString)
            case let .remove(domain, key):
                CFPreferencesSetAppValue(key as CFString, nil, domain.rawValue as CFString)
            }
            changed = true
        }
        return changed
    }

    private nonisolated static func needsWriteLocked(_ mutation: StagePrefMutation) -> Bool {
        switch mutation {
        case let .setInt(domain, key, value):
            return readInt(domain: domain.rawValue as CFString, key: key as CFString) != value
        case let .setBool(domain, key, value):
            return readBool(domain: domain.rawValue as CFString, key: key as CFString) != value
        case let .remove(domain, key):
            return CFPreferencesCopyAppValue(key as CFString, domain.rawValue as CFString) != nil
        }
    }

    @discardableResult
    private nonisolated static func synchronizeAllDomains() -> Bool {
        var ok = true
        for domain in allDomains {
            if !CFPreferencesAppSynchronize(domain) {
                ok = false
            }
        }
        return ok
    }

    // MARK: - 偏好读写

    private nonisolated static func readBool(domain: CFString, key: CFString) -> Bool? {
        guard let raw = CFPreferencesCopyAppValue(key, domain) else { return nil }
        if let value = raw as? Bool { return value }
        if let number = raw as? NSNumber { return number.boolValue }
        return nil
    }

    private nonisolated static func readInt(domain: CFString, key: CFString) -> Int? {
        guard let raw = CFPreferencesCopyAppValue(key, domain) else { return nil }
        if let value = raw as? Int { return value }
        if let number = raw as? NSNumber { return number.intValue }
        return nil
    }

    // MARK: - 快照与脏标记

    private nonisolated static func hasRawSnapshotLocked() -> Bool {
        UserDefaults.standard.object(forKey: StagePolicy.savedGestureSnapshotKey) != nil
    }

    private nonisolated static func saveSnapshotLocked(_ snapshot: StageGestureSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: StagePolicy.savedGestureSnapshotKey)
    }

    private nonisolated static func loadSnapshotLocked() -> StageGestureSnapshot? {
        guard let raw = UserDefaults.standard.object(forKey: StagePolicy.savedGestureSnapshotKey) else {
            return nil
        }
        let data: Data?
        if let rawData = raw as? Data {
            data = rawData
        } else if let rawString = raw as? String {
            data = rawString.data(using: .utf8)
        } else {
            data = nil
        }
        guard let data else { return nil }
        return try? JSONDecoder().decode(StageGestureSnapshot.self, from: data)
    }

    private nonisolated static var markerURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base
            .appendingPathComponent("Glance", isDirectory: true)
            .appendingPathComponent("stage-gesture-takeover.marker")
    }

    private nonisolated static func markerExistsLocked() -> Bool {
        FileManager.default.fileExists(atPath: markerURL.path)
    }

    private nonisolated static func writeMarkerLocked() {
        let url = markerURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? Data("stage-gesture-takeover".utf8).write(to: url, options: .atomic)
    }

    private nonisolated static func deleteMarkerLocked() {
        try? FileManager.default.removeItem(at: markerURL)
    }
}
