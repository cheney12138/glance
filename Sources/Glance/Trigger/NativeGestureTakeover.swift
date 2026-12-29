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
    private nonisolated static let trackpadDomains: [CFString] = [builtInDomain, bluetoothDomain]
    private nonisolated static let activateSettingsPath = "/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings"
    private nonisolated static let selfRelaunchTTL: CFAbsoluteTime = 10.0
    private nonisolated static let activateSettingsTimeoutSeconds: CFAbsoluteTime = 1.5

    private nonisolated static let threeFingerDragKey = StageGestureTakeoverPlan.threeFingerDragKey as CFString
    private nonisolated static let threeFingerVertKey = StageGestureTakeoverPlan.threeFingerVertKey as CFString
    private nonisolated static let fourFingerVertKey = StageGestureTakeoverPlan.fourFingerVertKey as CFString
    private nonisolated static let dockMissionControlGestureKey = StageGestureTakeoverPlan.dockMissionControlGestureKey as CFString
    private nonisolated static let dockAppExposeGestureKey = StageGestureTakeoverPlan.dockAppExposeGestureKey as CFString

    private nonisolated enum CrashMask {
        static let threeFingerVert: Int32 = 1 << 0
        static let fourFingerVert: Int32 = 1 << 1
        static let missionControl: Int32 = 1 << 2
        static let appExpose: Int32 = 1 << 3
    }

    private nonisolated struct OpOutcome {
        var pendingDockReload: Bool = false
        var shouldActivateTrackpad: Bool = false
    }

    private nonisolated struct MarkerInfo {
        var fingers: Int
        var mc: Bool
        var expose: Bool
    }

    private nonisolated static let lock = NSLock()
    /// 本进程正处于短时自重启交接的时间戳（0 = 未标记；超过 `selfRelaunchTTL` 自动失效，防止更新取消后永久跳过还原）。
    private nonisolated(unsafe) static var selfRelaunchMarkedAt: CFAbsoluteTime = 0
    /// 本进程实际写入过的接管键位掩码（单字对齐 `Int32`，供无锁崩溃兜底路径精确恢复，绝不盲写未动过的键）。
    private nonisolated(unsafe) static var crashTouchedMask: Int32 = 0

    /// 供短时自重启路径调用：10s TTL 内退出时保留接管态不触发 `killall Dock`。
    nonisolated static func markSelfRelaunching() {
        lock.lock()
        selfRelaunchMarkedAt = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    /// 清除自重启交接标记（例如更新取消或已顺利完成交接时）。
    nonisolated static func clearSelfRelaunching() {
        lock.lock()
        selfRelaunchMarkedAt = 0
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
        let outcome: OpOutcome
        if !missionControlEnabled && !appExposeEnabled {
            outcome = restoreLocked(forceDefaultIfMissing: false, reloadDock: reloadDock, waitForExit: false)
        } else {
            outcome = applyTakeoverLocked(
                missionControlEnabled: missionControlEnabled,
                appExposeEnabled: appExposeEnabled,
                reloadDock: reloadDock,
                waitForExit: false
            )
        }
        lock.unlock()
        if outcome.shouldActivateTrackpad {
            notifyTrackpadSettingsActivated(waitForExit: false)
        }
        return outcome.pendingDockReload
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

    /// 启动自愈：若检测到残留 `.marker` 或功能已关闭/缺权却残留快照，按权限与双开关决定重同步或恢复。
    /// - Parameter permissionsGranted: 当为 `false`（缺权）且存在脏标记或快照时，一律归还原生手势，绝不在缺权时禁用系统手势。
    /// - Returns: `true` 表示本次确实写入并同步了新偏好，但因 `reloadDock == false` 尚未重载 Dock；否则返回 `false`。
    @discardableResult
    static func recoverDirtyTakeoverOnLaunchIfNeeded(
        reloadDock: Bool = true,
        permissionsGranted: Bool = true
    ) -> Bool {
        lock.lock()
        let hasMarker = markerExistsLocked()
        let hasSnapshot = hasRawSnapshotLocked()
        let mcEnabled = StagePolicy.isTakeoverEnabled()
        let exposeEnabled = StagePolicy.isAppExposeTakeoverEnabled()
        let anyEnabled = mcEnabled || exposeEnabled

        let outcome: OpOutcome
        if !permissionsGranted {
            if hasMarker || hasSnapshot {
                glog("[手势接管] 检测到残留接管状态且缺少必要权限，强制归还原生手势")
                outcome = restoreLocked(forceDefaultIfMissing: false, reloadDock: reloadDock, waitForExit: false)
            } else {
                outcome = OpOutcome()
            }
        } else if hasMarker {
            glog("[手势接管] 检测到上次遗留的脏标记（可能被强杀），当前 mc=\(mcEnabled), expose=\(exposeEnabled)")
            if anyEnabled {
                outcome = applyTakeoverLocked(
                    missionControlEnabled: mcEnabled,
                    appExposeEnabled: exposeEnabled,
                    reloadDock: reloadDock,
                    waitForExit: false
                )
            } else {
                outcome = restoreLocked(forceDefaultIfMissing: false, reloadDock: reloadDock, waitForExit: false)
            }
        } else if !anyEnabled && hasSnapshot {
            glog("[手势接管] 发现残留手势快照且功能已关闭，执行恢复")
            outcome = restoreLocked(forceDefaultIfMissing: false, reloadDock: reloadDock, waitForExit: false)
        } else if hasSnapshot && loadSnapshotLocked() == nil {
            glog("[手势接管] 发现损坏手势快照，执行安全兜底恢复")
            outcome = restoreLocked(forceDefaultIfMissing: true, reloadDock: reloadDock, waitForExit: false)
        } else {
            outcome = OpOutcome()
        }
        lock.unlock()
        if outcome.shouldActivateTrackpad {
            notifyTrackpadSettingsActivated(waitForExit: false)
        }
        return outcome.pendingDockReload
    }

    /// 供正常退出 / 信号退出守卫调用的兜底恢复（`waitForExit: true`，支持 10s TTL 自重启交接跳过）。
    /// - Returns: `true` 表示本次确实写入并同步了偏好，但因 `reloadDock == false` 尚未重载 Dock；否则返回 `false`。
    @discardableResult
    nonisolated static func restoreIfNeeded(reloadDock: Bool = true) -> Bool {
        lock.lock()
        let markedAt = selfRelaunchMarkedAt
        if markedAt > 0 {
            let age = CFAbsoluteTimeGetCurrent() - markedAt
            if age >= 0 && age <= selfRelaunchTTL {
                lock.unlock()
                glog("[手势接管] 自重启交接：跳过退出期还原与 killall Dock（保留原值快照由新实例无缝承接 ✓）")
                return false
            }
            selfRelaunchMarkedAt = 0
            glog(String(format: "[手势接管] 自重启交接标记已超时（%.1fs > %.0fs），按正常退出还原", age, selfRelaunchTTL))
        }
        guard markerExistsLocked() || hasRawSnapshotLocked() else {
            lock.unlock()
            return false
        }
        let outcome = restoreLocked(forceDefaultIfMissing: false, reloadDock: reloadDock, waitForExit: true)
        lock.unlock()
        if outcome.shouldActivateTrackpad {
            notifyTrackpadSettingsActivated(waitForExit: true)
        }
        return outcome.pendingDockReload
    }

    /// **崩溃专用**兜底恢复：未捕获异常处理器调用，使用 `lock.try()` 绝不阻塞死锁。
    /// 拿不到锁时走无锁硬恢复：仅读原子标志位 `crashTouchedMask` 精准恢复本进程实际改过的键，
    /// 不盲写未启用键、不调 `glog`，同步全部 3 个域，并按 `reloadDock` 决定是否异步 `killall Dock`（绕过冷却锁）。
    /// - Returns: `true` 表示本次确实写入并同步了偏好，但因 `reloadDock == false` 尚未重载 Dock；否则返回 `false`。
    @discardableResult
    nonisolated static func emergencyRestoreOnCrash(reloadDock: Bool = true) -> Bool {
        if lock.try() {
            defer { lock.unlock() }
            guard markerExistsLocked() || hasRawSnapshotLocked() else { return false }
            let outcome = restoreLocked(
                forceDefaultIfMissing: false,
                reloadDock: reloadDock,
                waitForExit: false,
                bypassCooldown: true,
                isCrash: true
            )
            return outcome.pendingDockReload
        }

        let mask = crashTouchedMask
        guard mask != 0 else { return false }

        if (mask & CrashMask.threeFingerVert) != 0 && !isThreeFingerDragEnabled() {
            CFPreferencesSetAppValue(threeFingerVertKey, NSNumber(value: 2), builtInDomain)
            CFPreferencesSetAppValue(threeFingerVertKey, NSNumber(value: 2), bluetoothDomain)
        }
        if (mask & CrashMask.fourFingerVert) != 0 {
            CFPreferencesSetAppValue(fourFingerVertKey, NSNumber(value: 2), builtInDomain)
            CFPreferencesSetAppValue(fourFingerVertKey, NSNumber(value: 2), bluetoothDomain)
        }
        if (mask & CrashMask.missionControl) != 0 {
            CFPreferencesSetAppValue(dockMissionControlGestureKey, kCFBooleanTrue, dockDomain)
        }
        if (mask & CrashMask.appExpose) != 0 {
            CFPreferencesSetAppValue(dockAppExposeGestureKey, kCFBooleanTrue, dockDomain)
        }
        synchronizeAllDomains()
        if reloadDock {
            NativeDockTakeover.reloadDockProcessIfNeeded(waitForExit: false, bypassCooldown: true)
        }
        return !reloadDock
    }

    // MARK: - 内部实现（需在 lock 内调用）

    private nonisolated static func activeMask(
        targetFingers: Int,
        missionControlEnabled: Bool,
        appExposeEnabled: Bool
    ) -> Int32 {
        var mask: Int32 = 0
        if missionControlEnabled {
            mask |= CrashMask.missionControl
        }
        if appExposeEnabled {
            mask |= CrashMask.appExpose
        }
        if missionControlEnabled && appExposeEnabled {
            mask |= (targetFingers == 3 ? CrashMask.threeFingerVert : CrashMask.fourFingerVert)
        }
        return mask
    }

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

    private nonisolated static func applyTakeoverLocked(
        missionControlEnabled: Bool,
        appExposeEnabled: Bool,
        reloadDock: Bool,
        waitForExit: Bool
    ) -> OpOutcome {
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
        let desiredMask = activeMask(
            targetFingers: targetFingers,
            missionControlEnabled: missionControlEnabled,
            appExposeEnabled: appExposeEnabled
        )

        // 快路径：脏标记在 + 快照存在 + 目标指型一致 + 所需的 Exposé 键已采集 + 偏好已是目标值 ⇒ 零写入、零同步、零重载。
        if markerExistsLocked(),
           let existing = existingSnapshot,
           existing.capturedTargetFingers == targetFingers,
           (!appExposeEnabled || existing.capturedAppExposeKey),
           !initialMutations.contains(where: needsWriteLocked) {
            crashTouchedMask = desiredMask
            return OpOutcome()
        }

        var combinedChanged = false
        var trackpadChanged = false

        // 若存在原始快照但无法解码（损坏），先按脏标记指型安全 fallback 恢复，同步成功后再清理坏快照。
        if hasRawSnapshotLocked() && loadSnapshotLocked() == nil {
            let fallbackMutations = fallbackRestoreMutationsLocked()
            let fallbackResult = applyMutationsDetailedLocked(fallbackMutations)
            combinedChanged = combinedChanged || fallbackResult.changed
            trackpadChanged = trackpadChanged || fallbackResult.trackpadChanged
            guard synchronizeAllDomains() else {
                glog("[手势接管] 损坏快照兜底恢复同步失败，保留旧快照与脏标记并跳过本次接管")
                return OpOutcome()
            }
            UserDefaults.standard.removeObject(forKey: StagePolicy.savedGestureSnapshotKey)
        }

        // 若指型发生变化（如用户在系统设置中开关了三指拖移或切换了偏好），先精确还原旧指型键并同步成功后再删旧快照。
        if let existing = loadSnapshotLocked(), existing.capturedTargetFingers != targetFingers {
            let rollbackMutations = StageGestureTakeoverPlan.restoreMutations(from: existing)
            let rollbackResult = applyMutationsDetailedLocked(rollbackMutations)
            combinedChanged = combinedChanged || rollbackResult.changed
            trackpadChanged = trackpadChanged || rollbackResult.trackpadChanged
            guard synchronizeAllDomains() else {
                glog("[手势接管] 切换指型回滚旧快照同步失败，保留旧快照与脏标记并跳过本次接管")
                return OpOutcome()
            }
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

        // 写入前先并入可能动过的键位，防止写入中途崩溃漏恢复；同步成功后收敛为精确目标态。
        let prevMarker = readMarkerInfoLocked()
        let unionMC = missionControlEnabled || (prevMarker?.mc ?? false)
        let unionExpose = appExposeEnabled || (prevMarker?.expose ?? false)
        crashTouchedMask |= desiredMask
        writeMarkerLocked(fingers: targetFingers, mc: unionMC, expose: unionExpose)

        // 刚新建的快照从未被我们清零过 vertKey，因此单侧开启时无需额外追加还原指令。
        let desiredMutations = computeDesiredMutations(
            targetFingers: targetFingers,
            missionControlEnabled: missionControlEnabled,
            appExposeEnabled: appExposeEnabled,
            snapshot: didCreateFreshSnapshot ? nil : effectiveSnapshot
        )
        let applyResult = applyMutationsDetailedLocked(desiredMutations)
        combinedChanged = combinedChanged || applyResult.changed
        trackpadChanged = trackpadChanged || applyResult.trackpadChanged

        guard combinedChanged else {
            crashTouchedMask = desiredMask
            writeMarkerLocked(fingers: targetFingers, mc: missionControlEnabled, expose: appExposeEnabled)
            return OpOutcome()
        }
        guard synchronizeAllDomains() else {
            glog("[手势接管] 写入系统手势偏好同步失败，跳过重载 Dock 与激活设置")
            return OpOutcome()
        }
        crashTouchedMask = desiredMask
        writeMarkerLocked(fingers: targetFingers, mc: missionControlEnabled, expose: appExposeEnabled)
        if reloadDock {
            NativeDockTakeover.reloadDockProcessIfNeeded(waitForExit: waitForExit)
        }
        glog("[手势接管] 已应用系统手势接管 (mc=\(missionControlEnabled), expose=\(appExposeEnabled), targetFingers=\(targetFingers), reloadDock=\(reloadDock), trackpadChanged=\(trackpadChanged))")
        return OpOutcome(pendingDockReload: !reloadDock, shouldActivateTrackpad: trackpadChanged)
    }

    private nonisolated static func restoreLocked(
        forceDefaultIfMissing: Bool,
        reloadDock: Bool,
        waitForExit: Bool,
        bypassCooldown: Bool = false,
        isCrash: Bool = false
    ) -> OpOutcome {
        synchronizeAllDomains()
        let snapshot = loadSnapshotLocked()
        let hasCorruptedSnapshot = (snapshot == nil && hasRawSnapshotLocked())

        let mutations: [StagePrefMutation]?
        if let snapshot {
            mutations = StageGestureTakeoverPlan.restoreMutations(from: snapshot)
        } else if forceDefaultIfMissing || markerExistsLocked() || hasCorruptedSnapshot {
            mutations = fallbackRestoreMutationsLocked()
        } else {
            mutations = nil
        }

        var changed = false
        var trackpadChanged = false
        if let mutations {
            let result = applyMutationsDetailedLocked(mutations)
            changed = result.changed
            trackpadChanged = result.trackpadChanged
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
            crashTouchedMask = 0
        }

        if changed && syncOK {
            if reloadDock {
                NativeDockTakeover.reloadDockProcessIfNeeded(waitForExit: waitForExit, bypassCooldown: bypassCooldown)
            }
            glog("[手势接管] 已归还调度中心上滑手势偏好 (reloadDock=\(reloadDock), trackpadChanged=\(trackpadChanged))")
            return OpOutcome(
                pendingDockReload: !reloadDock,
                shouldActivateTrackpad: trackpadChanged && !isCrash
            )
        }
        return OpOutcome()
    }

    private nonisolated static func fallbackRestoreMutationsLocked() -> [StagePrefMutation] {
        let markerInfo = readMarkerInfoLocked()
        let fallbackFingers = (markerInfo?.fingers == 3) ? 3 : 4
        let guardThreeFingerDrag = (fallbackFingers == 3 && isThreeFingerDragEnabled())

        var mutations: [StagePrefMutation]
        if let info = markerInfo {
            mutations = []
            if info.mc && info.expose && !guardThreeFingerDrag {
                mutations.append(contentsOf: StageGestureTakeoverPlan.restoreVertSwipeMutations(
                    from: nil,
                    fallbackFingers: fallbackFingers
                ))
            }
            if info.mc {
                mutations.append(.setBool(domain: .dock, key: StageGestureTakeoverPlan.dockMissionControlGestureKey, value: true))
            }
            if info.expose {
                mutations.append(.setBool(domain: .dock, key: StageGestureTakeoverPlan.dockAppExposeGestureKey, value: true))
            }
            if mutations.isEmpty {
                mutations = StageGestureTakeoverPlan.restoreMutations(from: nil, fallbackFingers: fallbackFingers)
            }
        } else {
            mutations = StageGestureTakeoverPlan.restoreMutations(from: nil, fallbackFingers: fallbackFingers)
        }

        if guardThreeFingerDrag {
            mutations.removeAll { mutation in
                switch mutation {
                case let .setInt(_, key, _), let .setBool(_, key, _), let .remove(_, key):
                    return key == StageGestureTakeoverPlan.threeFingerVertKey
                }
            }
        }
        return mutations
    }

    private nonisolated static func applyMutationsDetailedLocked(
        _ mutations: [StagePrefMutation]
    ) -> (changed: Bool, trackpadChanged: Bool) {
        var changed = false
        var trackpadChanged = false
        for mutation in mutations where needsWriteLocked(mutation) {
            switch mutation {
            case let .setInt(domain, key, value):
                CFPreferencesSetAppValue(key as CFString, NSNumber(value: value), domain.rawValue as CFString)
                if domain == .builtInTrackpad || domain == .bluetoothTrackpad {
                    trackpadChanged = true
                }
                if value == 0 && key == StageGestureTakeoverPlan.threeFingerVertKey {
                    crashTouchedMask |= CrashMask.threeFingerVert
                } else if value == 0 && key == StageGestureTakeoverPlan.fourFingerVertKey {
                    crashTouchedMask |= CrashMask.fourFingerVert
                }
            case let .setBool(domain, key, value):
                CFPreferencesSetAppValue(key as CFString, value ? kCFBooleanTrue : kCFBooleanFalse, domain.rawValue as CFString)
                if domain == .builtInTrackpad || domain == .bluetoothTrackpad {
                    trackpadChanged = true
                }
                if !value && key == StageGestureTakeoverPlan.dockMissionControlGestureKey {
                    crashTouchedMask |= CrashMask.missionControl
                } else if !value && key == StageGestureTakeoverPlan.dockAppExposeGestureKey {
                    crashTouchedMask |= CrashMask.appExpose
                }
            case let .remove(domain, key):
                CFPreferencesSetAppValue(key as CFString, nil, domain.rawValue as CFString)
                if domain == .builtInTrackpad || domain == .bluetoothTrackpad {
                    trackpadChanged = true
                }
            }
            changed = true
        }
        return (changed, trackpadChanged)
    }

    private nonisolated static func notifyTrackpadSettingsActivated(waitForExit: Bool) {
        guard FileManager.default.isExecutableFile(atPath: activateSettingsPath) else { return }
        if waitForExit {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: activateSettingsPath)
            process.arguments = ["-u"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let semaphore = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in semaphore.signal() }
            do {
                try process.run()
                if semaphore.wait(timeout: .now() + activateSettingsTimeoutSeconds) == .timedOut,
                   process.isRunning {
                    process.terminate()
                }
            } catch {
                // 偏好本身已同步落盘，激活失败不阻断退出
            }
            return
        }

        let path = activateSettingsPath
        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["-u"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                // 偏好本身已同步落盘，激活失败不阻断主流程
            }
        }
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

    private nonisolated static func readMarkerInfoLocked() -> MarkerInfo? {
        guard let data = try? Data(contentsOf: markerURL),
              let raw = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if raw == "3" || raw == "4" {
            return MarkerInfo(fingers: Int(raw) ?? 4, mc: true, expose: true)
        }
        var fingers: Int?
        var mc: Bool?
        var expose: Bool?
        for part in raw.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = String(kv[0]).trimmingCharacters(in: .whitespaces)
            let value = String(kv[1]).trimmingCharacters(in: .whitespaces)
            switch key {
            case "fingers":
                if let f = Int(value), f == 3 || f == 4 { fingers = f }
            case "mc":
                mc = (value == "1" || value == "true")
            case "expose":
                expose = (value == "1" || value == "true")
            default:
                break
            }
        }
        guard let resolvedFingers = fingers else { return nil }
        return MarkerInfo(
            fingers: resolvedFingers,
            mc: mc ?? true,
            expose: expose ?? true
        )
    }

    private nonisolated static func writeMarkerLocked(fingers: Int, mc: Bool, expose: Bool) {
        let url = markerURL
        let normalizedFingers = (fingers == 3) ? 3 : 4
        let payload = "fingers=\(normalizedFingers);mc=\(mc ? 1 : 0);expose=\(expose ? 1 : 0)"
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? Data(payload.utf8).write(to: url, options: .atomic)
    }

    private nonisolated static func deleteMarkerLocked() {
        try? FileManager.default.removeItem(at: markerURL)
    }
}
