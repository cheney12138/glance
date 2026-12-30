import AppKit
import GlanceCore
import SwiftUI

extension DockController {
    // MARK: - 常驻模式（ADR-0018 方案 A：悬浮常驻 + 全屏自动避让）

    /// 开关常驻模式。
    ///
    /// - Parameters:
    ///   - enabled: `true` = 常驻（条带停在屏边）；`false` = 回到自动隐藏（老行为）。
    ///   - preferredDisplayID: 想停在哪个屏；不传则依次回退「上次常驻屏 → 鼠标所在屏 → `NSScreen.main`」。
    ///
    /// 两种运行态在这里切换，**窗口层级/collectionBehavior/定时器策略**全部跟着 `isShowingPersistentStrip` 走
    /// （详见 `applyPanelChrome()` 与 `installAlwaysOnNearFieldMonitors()`）。
    func setAlwaysOnMode(_ enabled: Bool, preferredDisplayID: CGDirectDisplayID? = nil) {
        if enabled {
            cancelPendingPeekSlotResolve()
            handoffHiddenBundleID = nil
            peekChipController.hideAll()
            activateAlwaysOn(preferredDisplayID: preferredDisplayID)
        } else {
            deactivateAlwaysOn()
            resumePeekOrBeaconIfNeeded()
        }
    }

    /// 把常驻条带换到另一块屏（贴边在其他屏驻留时由上层调用）。
    func moveAlwaysOn(to displayID: CGDirectDisplayID) {
        guard isAlwaysOnActive else { return }

        // 特例：本屏正在全屏避让 ⇒ 走既有 `open(on:)` 临时浮出（鼠标贴边唤起），
        // 离开后照常收起并回到「全屏隐藏」态 ✓
        if displayID == alwaysOnDisplayID, isHiddenForFullscreen {
            open(on: displayID)
            return
        }
        if displayID == alwaysOnDisplayID, isShowingPersistentStrip { return }
        guard let screen = Self.screen(for: displayID) else {
            glog("[Dock] 常驻换屏失败：未找到 displayID=\(displayID) 对应的 NSScreen")
            return
        }

        // 先把旧屏的临时交互（托盘 / hover / 未启动段）收干净，再原地换屏
        endAlwaysOnInteraction(exitLaunchSegment: true)
        alwaysOnRefreshWork?.cancel()
        alwaysOnRefreshWork = nil

        alwaysOnDisplayID = displayID
        activeScreen = screen
        activeDisplayID = displayID
        position = Keys.currentDockPosition
        glassEpoch &+= 1
        screenScale = screen.backingScaleFactor
        let unlaunched = DockAppsProvider.launchables(excluding: effectiveRunningSet())
        launchables = unlaunched

        if DockFullscreenProbe.isScreenInFullscreen(screen) {
            enterAlwaysOnFullscreenAvoidance()
            return
        }

        isHiddenForFullscreen = false
        isVisible = true
        hasRevealedInSession = true
        isExitingStrip = false
        installAlwaysOnNearFieldMonitors()
        installMonitors()
        applyPanelChrome()
        let baseGroups = filterAliveGroups(freshGroupsByDisplay[displayID]?.groups ?? [])
        let withLaunching = appendingLaunchingPlaceholders(to: baseGroups)
        let unfiltered: [AppGroup]
        if !withLaunching.isEmpty {
            unfiltered = mergeAlwaysOnStableOrder(fresh: withLaunching, displayID: displayID)
        } else {
            unfiltered = []
        }
        lastOrderedGroupsByDisplay[displayID] = unfiltered
        let partitioned = applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunched)
        groups = partitioned.groups
        launchables = partitioned.launchables
        layoutAndShowStrip(on: screen)
        onAlwaysOnDisplayStateChanged?(displayID)
        // 换屏后新屏的未启动名单/候选可能完全不同 ⇒ 必须重扫 candidates，且不空等 0.25s 防抖（P2）
        startAlwaysOnRefresh(includeCandidates: true)
    }

    /// 位置 / 图标尺寸 / 预览倍率等布局参数变更后调用：**原地**重算常驻条带，绝不把它收走。
    func reloadAlwaysOnLayoutIfNeeded() {
        guard isShowingPersistentStrip else { return }
        position = Keys.currentDockPosition
        endAlwaysOnInteraction(exitLaunchSegment: false)
        guard let screen = activeScreen
            ?? alwaysOnDisplayID.flatMap({ Self.screen(for: $0) })
            ?? NSScreen.main else { return }
        activeScreen = screen
        isVisible = true
        hasRevealedInSession = true
        relayoutAlwaysOnStripInPlace()
        refreshAlwaysOnGroupsSoon()
    }

    /// 只收托盘：退出未启动段、清 hover、停 60Hz 轮询与点击门，**常驻条带原样留在屏上**。
    ///
    /// 用途：⌘Tab / 三指切换器唤起时的互斥 —— 常驻条带不该跟着消失（方案 A 的硬约束）。
    func dismissTrayOnly(reason: String) {
        if isTraceEnabled { glog("[Dock] 仅收起托盘: \(reason)") }
        let persistent = isShowingPersistentStrip

        alwaysOnLeaveStartedAt = nil
        // 自动隐藏模式不走这里；万一上层误调，也**不能**把它的 60Hz hover 轮询停掉
        // （停掉就再也悬停不出来了，属于回归）。只有常驻态才退回 0Hz 空闲 ✓
        if persistent {
            stopHoverPolling()
            stopClickGateTimer()
        }
        hideTray()
        hoveredAppIndex = nil
        hoveredLaunchIndex = nil
        hoveredTailToggle = false
        clearTrashInteractionState()
        selectedWindowIndex = 0
        isSideChipStackExpanded = false
        resetDiagonalGuard()
        if showingLaunchSegment || segmentFlipTarget || segmentFlipAngle != 0 {
            showingLaunchSegment = false
        }
        resetSegmentFlipImmediately()

        // 暂存的名单在这一刻落地（交互已结束，可以重排了）
        flushPendingAlwaysOnGroups()

        if persistent { relayoutAlwaysOnStripInPlace() }
    }

    /// 落地交互期间暂存的未过滤名单（统一按当前无窗模式重新分流，避免切换模式后刷丢第二段头部）。
    private func flushPendingAlwaysOnGroups() {
        if let pending = pendingAlwaysOnGroups {
            pendingAlwaysOnGroups = nil
            let unlaunched = pendingAlwaysOnLaunchables ?? DockAppsProvider.launchables(excluding: effectiveRunningSet())
            pendingAlwaysOnLaunchables = nil
            let partitioned = applyWindowlessPartition(ordered: pending, unlaunched: unlaunched)
            transitionVisibleStripGroups(to: partitioned.groups, launchables: partitioned.launchables)
        } else if let pendingUnlaunched = pendingAlwaysOnLaunchables {
            pendingAlwaysOnLaunchables = nil
            if let displayID = alwaysOnDisplayID,
               let screen = activeScreen ?? Self.screen(for: displayID) {
                let unfiltered = currentUnfilteredGroups(for: displayID, on: screen)
                launchables = applyWindowlessPartition(ordered: unfiltered, unlaunched: pendingUnlaunched).launchables
            } else {
                launchables = pendingUnlaunched
            }
        }
    }

    // MARK: 常驻模式 · 内部实现

    private func activateAlwaysOn(preferredDisplayID: CGDirectDisplayID?) {
        guard let resolved = Self.resolveScreenAndDisplayID(
            preferred: preferredDisplayID ?? alwaysOnDisplayID
        ) else {
            glog("[Dock] 常驻模式开启失败：未找到可用屏幕")
            return
        }
        let screen = resolved.screen
        let displayID = resolved.displayID

        if isAlwaysOnActive {
            // 已经开着：换屏走 moveAlwaysOn，同屏只做「重读配置 + 重评全屏 + 原地重排」
            if displayID != alwaysOnDisplayID {
                moveAlwaysOn(to: displayID)
                return
            }
            position = Keys.currentDockPosition
            evaluateAlwaysOnFullscreen()
            if isShowingPersistentStrip {
                relayoutAlwaysOnStripInPlace()
                refreshAlwaysOnGroupsSoon(includeCandidates: true)
                onAlwaysOnDisplayStateChanged?(displayID)
            } else {
                onAlwaysOnDisplayStateChanged?(nil)
            }
            return
        }

        // 接管前先结束可能正在进行的自动隐藏会话（不播退场动画，直接换层级原地接管）
        stopStripAnimation()
        stopTrayAnimation()
        openFallbackWork?.cancel()
        openFallbackWork = nil
        autoHideRefreshWork?.cancel()
        autoHideRefreshWork = nil
        autoHideNeedsCandidatesRefresh = false
        removeMonitors()
        hideTray()
        stopHoverPolling()
        stopClickGateTimer()
        hoveredAppIndex = nil
        hoveredLaunchIndex = nil
        hoveredTailToggle = false
        clearTrashInteractionState()
        selectedWindowIndex = 0
        isSideChipStackExpanded = false
        showingLaunchSegment = false
        resetSegmentFlipImmediately()
        resetDiagonalGuard()
        openGeneration &+= 1

        isAlwaysOnActive = true
        alwaysOnDisplayID = displayID
        activeScreen = screen
        activeDisplayID = displayID
        position = Keys.currentDockPosition
        alwaysOnLeaveStartedAt = nil
        pendingAlwaysOnGroups = nil
        pendingAlwaysOnLaunchables = nil
        alwaysOnNeedsCandidatesRefresh = false
        glassEpoch &+= 1
        screenScale = screen.backingScaleFactor

        let unlaunched = DockAppsProvider.launchables(excluding: effectiveRunningSet())
        // 只用**本屏**的缓存开局（绝不把别的屏的名单先摆上去，也不能拿旧名单充数）；
        // 缓存缺失就先空着，紧接着的后台枚举很快就到 ✓
        // 缓存有料时走稳定槽位合并：换屏回来 / 重开常驻都不应该让图标挪位 ✓
        let baseGroups = filterAliveGroups(freshGroupsByDisplay[displayID]?.groups ?? [])
        let withLaunching = appendingLaunchingPlaceholders(to: baseGroups)
        let unfiltered: [AppGroup]
        if !withLaunching.isEmpty {
            unfiltered = mergeAlwaysOnStableOrder(fresh: withLaunching, displayID: displayID)
        } else {
            unfiltered = []
        }
        lastOrderedGroupsByDisplay[displayID] = unfiltered
        let partitioned = applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunched)
        groups = partitioned.groups
        launchables = partitioned.launchables

        if DockFullscreenProbe.isScreenInFullscreen(screen) {
            // 全屏：静默避让（不闪、不播动画），并放开该屏的贴边临时唤起
            enterAlwaysOnFullscreenAvoidance()
            return
        }

        isHiddenForFullscreen = false
        isVisible = true
        hasRevealedInSession = true
        isExitingStrip = false
        installAlwaysOnNearFieldMonitors()
        installMonitors()
        applyPanelChrome()
        layoutAndShowStrip(on: screen)
        startWindowWatch(interval: 1.0)
        onAlwaysOnDisplayStateChanged?(displayID)
        // 开局就要真实名单：直接起后台枚举（不走 0.25s 防抖，避免首屏「无本屏窗口」空一下）
        startAlwaysOnRefresh(includeCandidates: true)
    }

    private func deactivateAlwaysOn() {
        guard isAlwaysOnActive || alwaysOnDisplayID != nil || isHiddenForFullscreen else { return }

        windowReserveGuard.disable()
        // 保留 alwaysOnStableOrderByDisplay：切回自动隐藏再重新打开常驻时图标也不挪位；
        // 已经退出的 PID 会被 mergeStableOrder 按 fresh 集合自然淘汰 ✓
        alwaysOnLeaveStartedAt = nil
        alwaysOnRefreshWork?.cancel()
        alwaysOnRefreshWork = nil
        alwaysOnRefreshScheduledFireAt = 0
        alwaysOnRefreshPendingFollowUpDelay = nil
        autoHideRefreshWork?.cancel()
        autoHideRefreshWork = nil
        autoHideRefreshScheduledFireAt = 0
        autoHideRefreshPendingFollowUpDelay = nil
        autoHideNeedsCandidatesRefresh = false
        openEmptyRetryWork?.cancel()
        openEmptyRetryWork = nil
        openEmptyRetryCount = 0
        transientEmptyConfirmCount = 0
        alwaysOnEvaluateWork?.cancel()
        alwaysOnEvaluateWork = nil
        pendingAlwaysOnGroups = nil
        pendingAlwaysOnLaunchables = nil
        alwaysOnNeedsCandidatesRefresh = false
        removeAlwaysOnNearFieldMonitors()
        stopHoverPolling()
        stopWindowWatch()
        stopClickGateTimer()
        openFallbackWork?.cancel()
        openFallbackWork = nil
        openGeneration &+= 1

        isAlwaysOnActive = false
        isHiddenForFullscreen = false
        alwaysOnDisplayID = nil
        removeMonitors()
        hideTray()
        hidePanelsImmediately()
        isVisible = false
        activeScreen = nil
        activeDisplayID = nil
        currentStripContentRect = nil
        stripShrinkKeepAliveRect = nil
        groups = []
        syncRunningSlotsImmediately()
        hoveredAppIndex = nil
        hoveredLaunchIndex = nil
        hoveredTailToggle = false
        clearTrashInteractionState()
        selectedWindowIndex = 0
        isSideChipStackExpanded = false
        showingLaunchSegment = false
        resetSegmentFlipImmediately()
        hasRevealedInSession = false
        isEnteringStrip = false
        isExitingStrip = false
        glassEpoch &+= 1
        applyPanelChrome()
        scheduleCacheRefreshSoon(markDirty: false)
        onAlwaysOnDisplayStateChanged?(nil)
    }

    /// 把「上一轮的槽位顺序」与「这一轮扫到的集合」合并成**不跳变**的常驻顺序。
    ///
    /// 常驻条带每隔几秒就可能刷新一次（激活 App / 换屏 / 启退通知都能触发）——
    /// 每次都按新扫描结果重排，用户会看到图标自己挪位置 ✗。规则：**Finder 固定第 1，原生 Dock 固定应用按原生顺序，
    /// 其余未固定应用老的相对顺序尽量留着、退出的移除、新开的追加到末尾**（纯函数在核里：`DockOrderPolicy.mergeAlwaysOnNativeOrder` ✓）。
    ///
    /// - Parameter fallbackBase: 优先用它当「上一轮」（交互期间 `groups` 可能已局部更新）；
    ///   为空时用按屏记的 `alwaysOnStableOrderByDisplay` ✓
    func mergeAlwaysOnStableOrder(
        fresh: [AppGroup],
        displayID: CGDirectDisplayID,
        fallbackBase: [AppGroup]? = nil
    ) -> [AppGroup] {
        var freshRealPIDByLowerBundleID: [String: pid_t] = [:]
        for group in fresh where group.pid > 0 {
            if let bid = group.bundleID?.lowercased(), freshRealPIDByLowerBundleID[bid] == nil {
                freshRealPIDByLowerBundleID[bid] = group.pid
            }
        }

        var existingPIDs: [pid_t] = []
        if let fallbackBase, !fallbackBase.isEmpty {
            existingPIDs = fallbackBase.map { group in
                if group.pid < 0,
                   let bid = group.bundleID?.lowercased(),
                   let upgradedPID = freshRealPIDByLowerBundleID[bid] {
                    return upgradedPID
                }
                return group.pid
            }
        } else if let stored = alwaysOnStableOrderByDisplay[displayID], !stored.isEmpty {
            var syntheticToRealPID: [pid_t: pid_t] = [:]
            for bid in launchingBundleIDsInOrder() {
                if let upgradedPID = freshRealPIDByLowerBundleID[bid.lowercased()] {
                    syntheticToRealPID[Self.syntheticLaunchingPID(for: bid)] = upgradedPID
                }
            }
            existingPIDs = stored.map { syntheticToRealPID[$0] ?? $0 }
        }

        let merged: [AppGroup]
        if Keys.isDockFollowNativeOrder {
            merged = DockOrderPolicy.mergeAlwaysOnNativeOrder(
                existingIDs: existingPIDs,
                fresh: fresh,
                pinnedApps: DockAppsProvider.nativePinnedApps(),
                id: \.pid,
                bundleID: \.bundleID,
                bundlePath: Self.bundlePathForNativeSort
            )
        } else {
            let orderedPIDs = DockAlwaysOnPolicy.mergeStableOrder(
                existingIDs: existingPIDs,
                freshIDs: fresh.map(\.pid)
            )
            var byPID: [pid_t: AppGroup] = [:]
            byPID.reserveCapacity(fresh.count)
            for group in fresh where byPID[group.pid] == nil {
                byPID[group.pid] = group
            }
            merged = orderedPIDs.compactMap { byPID[$0] }
        }

        // 空名单（枚举暂时没料）不覆盖旧槽位，避免下一次扫描从零开始又跳一遍 ✓
        if !merged.isEmpty {
            alwaysOnStableOrderByDisplay[displayID] = merged.map(\.pid)
        }
        return merged
    }

    private struct InteractiveAppendResult {
        var groups: [AppGroup]
        var addedAny: Bool
        var upgradedPlaceholder: Bool
        var windowsChanged: Bool
        var hoveredWindowsChanged: Bool
    }

    private func buildInteractiveAppendedGroups(
        current: [AppGroup],
        source: [AppGroup]
    ) -> InteractiveAppendResult {
        guard !current.isEmpty else {
            return InteractiveAppendResult(
                groups: source,
                addedAny: !source.isEmpty,
                upgradedPlaceholder: false,
                windowsChanged: false,
                hoveredWindowsChanged: false
            )
        }

        var sourceByPID: [pid_t: AppGroup] = [:]
        var sourceByLowerBundleID: [String: AppGroup] = [:]
        sourceByPID.reserveCapacity(source.count)
        for group in source {
            if sourceByPID[group.pid] == nil {
                sourceByPID[group.pid] = group
            }
            if group.pid > 0,
               let bid = group.bundleID?.lowercased(),
               sourceByLowerBundleID[bid] == nil {
                sourceByLowerBundleID[bid] = group
            }
        }

        var updated: [AppGroup] = []
        updated.reserveCapacity(max(current.count, source.count))
        var upgradedPlaceholder = false
        var windowsChanged = false
        var hoveredWindowsChanged = false

        for (idx, existing) in current.enumerated() {
            if let fresh = sourceByPID[existing.pid] {
                if fresh.windows.count != existing.windows.count
                    || fresh.windows.map(\.wid) != existing.windows.map(\.wid) {
                    windowsChanged = true
                    if idx == hoveredAppIndex { hoveredWindowsChanged = true }
                }
                updated.append(fresh)
            } else if existing.pid < 0,
                      let bid = existing.bundleID?.lowercased(),
                      let fresh = sourceByLowerBundleID[bid],
                      fresh.pid > 0 {
                if fresh.windows.count != existing.windows.count
                    || fresh.windows.map(\.wid) != existing.windows.map(\.wid) {
                    windowsChanged = true
                    if idx == hoveredAppIndex { hoveredWindowsChanged = true }
                }
                updated.append(fresh)
                upgradedPlaceholder = true
            } else {
                // P1：交互期间保留鼠标底下已有槽位，待交互结束再收口
                updated.append(existing)
            }
        }

        let updatedPIDs = Set(updated.map(\.pid))
        let updatedBundleIDs = Set(updated.compactMap { $0.bundleID?.lowercased() })
        var addedAny = false
        for fresh in source where !updatedPIDs.contains(fresh.pid) {
            if let bid = fresh.bundleID?.lowercased(), updatedBundleIDs.contains(bid) {
                continue
            }
            updated.append(fresh)
            addedAny = true
        }

        return InteractiveAppendResult(
            groups: updated,
            addedAny: addedAny,
            upgradedPlaceholder: upgradedPlaceholder,
            windowsChanged: windowsChanged,
            hoveredWindowsChanged: hoveredWindowsChanged
        )
    }

    /// 后台刷来的新名单落地；交互期间不动已有图标顺序（防鼠标底下重排），仅把新启动 App 平滑追加到尾部。
    @discardableResult
    private func applyAlwaysOnGroups(
        _ ordered: [AppGroup],
        launchables newLaunchables: [DockAppsProvider.LaunchableApp],
        isBackgroundRefresh: Bool = false,
        displayID: CGDirectDisplayID? = nil,
        epochAtStart: Int = 0,
        sigWIDs: Set<CGWindowID>? = nil,
        previousWindowsHaveLiveSpace: Bool = false,
        pendingFollowUpDelay: TimeInterval? = nil
    ) -> Bool {
        guard isShowingPersistentStrip else { return false }
        let orderedWithLaunching = appendingLaunchingPlaceholders(to: ordered)
        let merged: [AppGroup]
        if let displayID = alwaysOnDisplayID {
            merged = mergeAlwaysOnStableOrder(
                fresh: orderedWithLaunching,
                displayID: displayID,
                fallbackBase: pendingAlwaysOnGroups
            )
        } else {
            merged = orderByNativeDockPreservingTail(orderedWithLaunching)
        }
        let partitioned = applyWindowlessPartition(ordered: merged, unlaunched: newLaunchables)

        if isBackgroundRefresh {
            let nowEnd = CFAbsoluteTimeGetCurrent()
            let decision = DockEmptyRefreshPolicy.evaluate(
                currentIsNonEmpty: !groups.isEmpty,
                newIsEmpty: partitioned.groups.isEmpty,
                consecutiveEmptyCount: transientEmptyConfirmCount,
                now: nowEnd,
                lastSpaceTransitionAt: lastSpaceTransitionAt,
                previousWindowsHaveLiveSpace: previousWindowsHaveLiveSpace
            )
            if case .deferAndRecheck(let retryDelay) = decision {
                transientEmptyConfirmCount += 1
                let delay = min(pendingFollowUpDelay ?? retryDelay, retryDelay)
                refreshAlwaysOnGroupsSoon(includeCandidates: false, delay: delay)
                return false
            }
            transientEmptyConfirmCount = 0
            if let sigWIDs {
                lastObservedLayer0WIDs = sigWIDs
            }
            if let displayID,
               epochAtStart == cacheEpoch,
               !DockEmptyRefreshPolicy.shouldRejectEmptyCacheWrite(
                   newIsEmpty: ordered.isEmpty,
                   now: nowEnd,
                   lastSpaceTransitionAt: lastSpaceTransitionAt
               ) {
                freshGroupsByDisplay[displayID] = CachedGroups(
                    groups: ordered,
                    updatedAt: nowEnd,
                    isFresh: true
                )
            }
        }

        if let displayID = alwaysOnDisplayID {
            lastOrderedGroupsByDisplay[displayID] = merged
        }

        let interacting = isInAlwaysOnInteraction
        if interacting {
            guard !showingLaunchSegment, !segmentFlipTarget, segmentFlipAngle == 0 else {
                pendingAlwaysOnGroups = merged
                pendingAlwaysOnLaunchables = newLaunchables
                return true
            }

            let hoveredPIDNow: pid_t? = hoveredAppIndex.flatMap {
                groups.indices.contains($0) ? groups[$0].pid : nil
            }
            let hoveredBundleNow: String? = hoveredAppIndex.flatMap {
                groups.indices.contains($0) ? groups[$0].bundleID?.lowercased() : nil
            }
            let result = buildInteractiveAppendedGroups(current: groups, source: partitioned.groups)
            let hasDeferredChanges = result.groups.map(\.pid) != partitioned.groups.map(\.pid)
            pendingAlwaysOnGroups = hasDeferredChanges ? merged : nil
            pendingAlwaysOnLaunchables = hasDeferredChanges ? newLaunchables : nil

            if result.addedAny || result.upgradedPlaceholder {
                transitionVisibleStripGroups(to: result.groups, launchables: partitioned.launchables)
                reconcileHoverAfterGroupsChange(
                    previousHoveredPID: hoveredPIDNow,
                    previousHoveredBundleID: hoveredBundleNow,
                    on: activeScreen
                )
                relayoutAlwaysOnStripInPlace()
                return true
            }

            let oldHasToggle = showsTailToggleButton
            let launchablesChanged = partitioned.launchables.map(\.id) != launchables.map(\.id)
            if launchablesChanged {
                launchables = partitioned.launchables
            }
            if result.windowsChanged {
                groups = result.groups
                refreshRunningSlotGroups()
            }
            if result.hoveredWindowsChanged, let idx = hoveredAppIndex, let screen = activeScreen {
                if groups[idx].windows.isEmpty {
                    hideTray()
                } else {
                    updateTray(for: idx, on: screen)
                }
            }
            if launchablesChanged && oldHasToggle != showsTailToggleButton {
                relayoutAlwaysOnStripInPlace()
            }
            return true
        }

        pendingAlwaysOnGroups = nil
        pendingAlwaysOnLaunchables = nil

        // 替换名单前先记下 hover 的 **PID**：稳定顺序下同一个下标可能换成别的 App，
        // 只有 PID 能跟着走 ✓（悬停的那格不该因为我们重排而变样 ✗）
        let hoveredPID: pid_t? = hoveredAppIndex.flatMap {
            groups.indices.contains($0) ? groups[$0].pid : nil
        }
        let hoveredBundle: String? = hoveredAppIndex.flatMap {
            groups.indices.contains($0) ? groups[$0].bundleID?.lowercased() : nil
        }
        // ★ 唯一落地点：真增删 App 时演弹簧伸缩；其余（纯 windows 变化 / 顺序没动）就地同步，不演 ✓
        transitionVisibleStripGroups(to: partitioned.groups, launchables: partitioned.launchables)
        reconcileHoverAfterGroupsChange(
            previousHoveredPID: hoveredPID,
            previousHoveredBundleID: hoveredBundle,
            on: activeScreen
        )
        relayoutAlwaysOnStripInPlace()
        return true
    }

    /// 收到启动状态瞬时变化时，立即在常驻条带上同步启动占位槽位（不等 0.25s 防抖枚举）。
    func syncAlwaysOnLaunchingPlaceholdersImmediately() {
        guard isShowingPersistentStrip else { return }
        let launchingSet = Set(launchingBundleIDsInOrder().map { $0.lowercased() })
        let unfilteredSource: [AppGroup] = pendingAlwaysOnGroups
            ?? alwaysOnDisplayID.flatMap { lastOrderedGroupsByDisplay[$0] }
            ?? groups
        let baseSource = unfilteredSource.filter { group in
            if group.pid > 0 { return true }
            guard let bid = group.bundleID?.lowercased() else { return false }
            return launchingSet.contains(bid)
        }
        let updated = appendingLaunchingPlaceholders(to: baseSource)
        let unlaunched = DockAppsProvider.launchables(excluding: effectiveRunningSet())
        let merged: [AppGroup]
        if let displayID = alwaysOnDisplayID {
            merged = mergeAlwaysOnStableOrder(
                fresh: updated,
                displayID: displayID,
                fallbackBase: pendingAlwaysOnGroups
            )
            lastOrderedGroupsByDisplay[displayID] = merged
        } else {
            merged = orderByNativeDockPreservingTail(updated)
        }
        let partitioned = applyWindowlessPartition(ordered: merged, unlaunched: unlaunched)

        if isInAlwaysOnInteraction {
            guard !showingLaunchSegment, !segmentFlipTarget, segmentFlipAngle == 0 else {
                pendingAlwaysOnGroups = merged
                pendingAlwaysOnLaunchables = unlaunched
                return
            }

            let hoveredPIDNow: pid_t? = hoveredAppIndex.flatMap {
                groups.indices.contains($0) ? groups[$0].pid : nil
            }
            let hoveredBundleNow: String? = hoveredAppIndex.flatMap {
                groups.indices.contains($0) ? groups[$0].bundleID?.lowercased() : nil
            }
            let result = buildInteractiveAppendedGroups(current: groups, source: partitioned.groups)
            let hasDeferredChanges = result.groups.map(\.pid) != partitioned.groups.map(\.pid)
            pendingAlwaysOnGroups = hasDeferredChanges ? merged : nil
            pendingAlwaysOnLaunchables = hasDeferredChanges ? unlaunched : nil

            if result.addedAny || result.upgradedPlaceholder {
                transitionVisibleStripGroups(to: result.groups, launchables: partitioned.launchables)
                reconcileHoverAfterGroupsChange(
                    previousHoveredPID: hoveredPIDNow,
                    previousHoveredBundleID: hoveredBundleNow,
                    on: activeScreen
                )
                relayoutAlwaysOnStripInPlace()
            }
            return
        }

        guard partitioned.groups.map(\.pid) != groups.map(\.pid)
            || partitioned.launchables.map(\.id) != launchables.map(\.id) else {
            launchables = partitioned.launchables
            return
        }
        applyAlwaysOnGroups(baseSource, launchables: unlaunched)
    }

    /// terminate / hide：立即从常驻名单里剪掉该 PID 并原地重排（hover 失效则安全重置）。
    func prunePIDFromAlwaysOnGroups(_ pid: pid_t) {
        pendingAlwaysOnGroups?.removeAll { $0.pid == pid }
        if let displayID = alwaysOnDisplayID {
            lastOrderedGroupsByDisplay[displayID]?.removeAll { $0.pid == pid }
        }
        let inGroups = groups.contains(where: { $0.pid == pid })
        let inLaunchables = launchables.contains(where: { $0.runningPID == pid })
        guard inGroups || inLaunchables else { return }
        transientEmptyConfirmCount = 0

        let oldHasToggle = showsTailToggleButton
        let prunedLaunchables = launchables.filter { $0.runningPID != pid }
        if !inGroups {
            launchables = prunedLaunchables
            if let displayID = alwaysOnDisplayID {
                alwaysOnStableOrderByDisplay[displayID]?.removeAll { $0 == pid }
            }
            if isShowingPersistentStrip && (showingLaunchSegment || oldHasToggle != showsTailToggleButton) {
                relayoutAlwaysOnStripInPlace()
            }
            return
        }

        let hoveredPID: pid_t? = hoveredAppIndex.flatMap { groups.indices.contains($0) ? groups[$0].pid : nil }
        var remaining = groups
        remaining.removeAll { $0.pid == pid }
        transitionVisibleStripGroups(to: remaining, launchables: prunedLaunchables)
        // 稳定槽位顺序同步剪掉，否则它会在下一次合并里“诈尸”般地占一个空位置 ✓
        if let displayID = alwaysOnDisplayID {
            alwaysOnStableOrderByDisplay[displayID]?.removeAll { $0 == pid }
        }

        reconcileHoverAfterGroupsChange(
            previousHoveredPID: hoveredPID,
            previousHoveredBundleID: nil,
            on: activeScreen
        )

        if isShowingPersistentStrip { relayoutAlwaysOnStripInPlace() }
    }

    private func relayoutAlwaysOnStripInPlace() {
        guard isShowingPersistentStrip, isVisible, !isExitingStrip, !isEnteringStrip,
              segmentFlipAngle == 0, segmentFlipMidWork == nil, segmentFlipFinishWork == nil else { return }
        guard let screen = activeScreen
            ?? alwaysOnDisplayID.flatMap({ Self.screen(for: $0) })
            ?? NSScreen.main else { return }
        activeScreen = screen
        if activeDisplayID == nil { activeDisplayID = alwaysOnDisplayID }
        hasRevealedInSession = true
        applyPanelChrome()
        layoutAndShowStrip(on: screen)
    }

    // MARK: 常驻条带 · App 加入/退出的丝滑伸缩

    /// 把渲染槽**立即**同步为 `groups`（全员 progress = 1、无幽灵槽），并取消在途 morph。
    ///
    /// 首屏开局 / 换屏 / 全屏进入退出 / 关常驻 / 未启动段 / dismiss 一律走这条 ——
    /// 动画只留给「可见条带已经稳稳在屏上」的增删（见 `shouldAnimateVisibleStripGroupChange`）✓
    func syncRunningSlotsImmediately() {
        stripMorphStartWork?.cancel()
        stripMorphStartWork = nil
        stripMorphFinishWork?.cancel()
        stripMorphFinishWork = nil
        stripMorphTargetWindowFrame = nil
        stripMorphGeneration &+= 1
        runningSlots = groups.map {
            RunningStripSlot(pid: $0.pid, group: $0, isExiting: false, progress: 1)
        }
    }

    /// 只有 `group.windows` 变了（PID 集合与顺序都没动）⇒ 原地换掉槽里的 group，
    /// **不碰** progress、不碰外框（计数点实时跟上，图标一个像素都不挪）✓
    func refreshRunningSlotGroups() {
        guard !runningSlots.isEmpty else { return }
        var byPID: [pid_t: AppGroup] = [:]
        for group in groups { byPID[group.pid] = group }
        var slots = runningSlots
        for idx in slots.indices {
            if let group = byPID[slots[idx].pid] { slots[idx].group = group }
        }
        runningSlots = slots
    }

    /// 这一次名单替换该不该演弹簧？
    ///
    /// 只给「可见条带已经稳稳在屏上」（自动隐藏或常驻）的增删演。首屏开局 / 换屏 / 全屏避让 / 关闭常驻 / 未启动段
    /// 都有自己整块滑入滑出的动画，再叠一层伸缩只会互相打架 ⇒ 一律走 `syncRunningSlotsImmediately` ✓
    private func isOnlySyntheticPIDUpgrade(from old: [AppGroup], to new: [AppGroup]) -> Bool {
        guard old.count == new.count, !old.isEmpty else { return false }
        return zip(old, new).allSatisfy { o, n in
            o.pid == n.pid
                || (o.pid < 0 && o.bundleID != nil && o.bundleID?.lowercased() == n.bundleID?.lowercased())
        }
    }

    private func shouldAnimateVisibleStripGroupChange(from old: [AppGroup], to new: [AppGroup]) -> Bool {
        guard isVisible, hasRevealedInSession,
              !showingLaunchSegment, !segmentFlipTarget, segmentFlipAngle == 0,
              !isEnteringStrip, !isExitingStrip else { return false }
        // 空态 ↔ 有项：玻璃壳该整块长 / 缩（老行为，零风险），不拉幽灵槽
        guard !old.isEmpty, !new.isEmpty else { return false }
        if isOnlySyntheticPIDUpgrade(from: old, to: new) {
            return false
        }
        return old.map(\.pid) != new.map(\.pid)
    }

    /// 两个窗框是否「同一个」（包络判定用；亚像素差异不算变化）
    static func frameIsClose(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 0.5) -> Bool {
        abs(a.minX - b.minX) < tolerance
            && abs(a.minY - b.minY) < tolerance
            && abs(a.width - b.width) < tolerance
            && abs(a.height - b.height) < tolerance
    }

    /// **可见条带名单替换的统一入口**（常驻态与自动隐藏态增删 / 暂存落地 / 实时刷新均走这里）。
    ///
    /// 增删 App 时演「玻璃壳与图标列同步弹簧伸缩」：
    ///   · 退出的 App 留在**原槽位**收拢（progress 1 → 0），收完才从槽位表里删；
    ///   · 新加入的 App 在目标槽位上从 0 长到 1；
    ///   · 外框**不逐帧 setFrame**（那会抖、还会把退出图标的投影裁掉）：先撑成「新旧目标的包络窗框」，
    ///     动画期间窗框一行代码不动，收尾那一刻再静默收紧到目标框（`display: false`，0 像素跳动）✓
    ///   · 绝不改 `glassEpoch`（macOS 26 的 `.glassEffect` 会整块重建 ⇒ 闪一下 ✗）
    func transitionVisibleStripGroups(
        to newGroups: [AppGroup],
        launchables newLaunchables: [DockAppsProvider.LaunchableApp]? = nil
    ) {
        let oldGroups = groups
        guard shouldAnimateVisibleStripGroupChange(from: oldGroups, to: newGroups) else {
            let oldHasToggle = showsTailToggleButton
            let pidsUnchanged = oldGroups.map(\.pid) == newGroups.map(\.pid)
            let syntheticUpgradeOnly = !pidsUnchanged && isOnlySyntheticPIDUpgrade(from: oldGroups, to: newGroups)
            groups = newGroups
            if let newLaunchables { launchables = newLaunchables }

            if (pidsUnchanged || syntheticUpgradeOnly),
               stripMorphTargetWindowFrame != nil,
               oldHasToggle == showsTailToggleButton,
               !showingLaunchSegment,
               !segmentFlipTarget,
               segmentFlipAngle == 0,
               hasRevealedInSession,
               !isEnteringStrip,
               !isExitingStrip {
                if syntheticUpgradeOnly {
                    var upgradeByLowerBundleID: [String: AppGroup] = [:]
                    var groupByPID: [pid_t: AppGroup] = [:]
                    for g in newGroups {
                        groupByPID[g.pid] = g
                        if let bid = g.bundleID?.lowercased(), upgradeByLowerBundleID[bid] == nil {
                            upgradeByLowerBundleID[bid] = g
                        }
                    }
                    runningSlots = runningSlots.map { slot in
                        if let exact = groupByPID[slot.pid] {
                            return RunningStripSlot(pid: exact.pid, group: exact, isExiting: slot.isExiting, progress: slot.progress)
                        }
                        if slot.pid < 0,
                           let bid = slot.group.bundleID?.lowercased(),
                           let upgraded = upgradeByLowerBundleID[bid] {
                            return RunningStripSlot(pid: upgraded.pid, group: upgraded, isExiting: slot.isExiting, progress: slot.progress)
                        }
                        return slot
                    }
                } else {
                    refreshRunningSlotGroups()
                }
                return
            }

            if segmentFlipAngle != 0 || segmentFlipMidWork != nil || segmentFlipFinishWork != nil {
                if !segmentFlipTarget {
                    runningSlots = groups.map {
                        RunningStripSlot(pid: $0.pid, group: $0, isExiting: false, progress: 1)
                    }
                }
                return
            }

            syncRunningSlotsImmediately()
            if isVisible, !isExitingStrip,
               let screen = activeScreen
                   ?? activeDisplayID.flatMap({ Self.screen(for: $0) })
                   ?? alwaysOnDisplayID.flatMap({ Self.screen(for: $0) }) {
                layoutAndShowStrip(on: screen)
            }
            return
        }

        // a) 起点快照（槽位表空则按老名单补一份全员展开的）
        resetSegmentFlipImmediately()
        let oldSlots: [RunningStripSlot] = runningSlots.isEmpty
            ? oldGroups.map { RunningStripSlot(pid: $0.pid, group: $0, isExiting: false, progress: 1) }
            : runningSlots
        let oldPIDs = Set(oldSlots.map(\.pid))
        let oldWindowFrame = stripPanel?.frame

        // b) 业务名单先落地（hover / 命中 / 托盘立刻按新名单算），并作废在途 morph
        groups = newGroups
        if let newLaunchables { launchables = newLaunchables }
        stripMorphGeneration &+= 1
        let morphGen = stripMorphGeneration
        stripMorphStartWork?.cancel()
        stripMorphStartWork = nil
        stripMorphFinishWork?.cancel()
        stripMorphFinishWork = nil
        stripMorphTargetWindowFrame = nil

        guard let screen = activeScreen
            ?? activeDisplayID.flatMap({ Self.screen(for: $0) })
            ?? alwaysOnDisplayID.flatMap({ Self.screen(for: $0) })
            ?? NSScreen.main,
            let panel = stripPanel else {
            syncRunningSlotsImmediately()
            return
        }
        activeScreen = screen

        // c) 目标布局（与 `layoutAndShowStrip` 同一口径：改一处必须改两处）
        let targetItemCount = newGroups.count
        let hasToggle = showsTailToggleButton
        let hasTrash = showsTrashButton
        let targetMetrics = DockMetrics.fitted(
            visibleSize: screen.visibleFrame.size,
            position: position,
            itemCount: targetItemCount,
            hasToggle: hasToggle,
            hasTrash: hasTrash,
            trayWindows: activeHoveredGroup?.windows ?? [],
            layout: WindowLayout.current,
            sideStackExpanded: isSideChipStackExpanded
        )
        let targetContentSize = targetMetrics.stripContentSize(
            itemCount: targetItemCount,
            position: position,
            hasToggle: hasToggle,
            hasTrash: hasTrash
        )
        let targetContentRect = DockLayoutGeometry.stripContentRect(
            contentSize: targetContentSize,
            position: position,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame
        )
        let targetWindowFrame = targetContentRect.insetBy(
            dx: -targetMetrics.shadowPadStrip,
            dy: -targetMetrics.shadowPadStrip
        )

        // d) 包络窗框：把新旧窗框一起包住（退出图标的收拢轨迹与投影都不会被窗框切掉），
        //    外侧那条边**严格钉死**在目标边（bottom⇒下 / left⇒左 / right⇒右），另一轴按目标居中 ✓
        let oldFrame = oldWindowFrame ?? targetWindowFrame
        let envW = max(oldFrame.width, targetWindowFrame.width)
        let envH = max(oldFrame.height, targetWindowFrame.height)
        let envelopeFrame: CGRect
        switch position {
        case .bottom:
            envelopeFrame = CGRect(
                x: targetWindowFrame.midX - envW / 2,
                y: targetWindowFrame.minY,
                width: envW,
                height: envH
            )
        case .left:
            envelopeFrame = CGRect(
                x: targetWindowFrame.minX,
                y: targetWindowFrame.midY - envH / 2,
                width: envW,
                height: envH
            )
        case .right:
            envelopeFrame = CGRect(
                x: targetWindowFrame.maxX - envW,
                y: targetWindowFrame.midY - envH / 2,
                width: envW,
                height: envH
            )
        }
        metrics = targetMetrics
        stripHostingView?.pad = targetMetrics.shadowPadStrip
        stripMorphTargetWindowFrame = targetWindowFrame
        panel.setFrame(envelopeFrame, display: true)   // 透明外圈无感知
        panel.orderFrontRegardless()
        updateStripContentRect(targetContentRect)
        syncPanelMousePassthrough()
        if isShowingPersistentStrip {
            syncWindowReserveGuard()
        }

        // e) 第 0 帧：老槽位原样留在老位置；负占位 PID 同 bundleID 升级为正 PID 时原地继承 progress = 1；
        //    真正新 App 在目标槽位上 progress = 0；退出的打上 isExiting
        var slotsByPID: [pid_t: RunningStripSlot] = [:]
        var syntheticSlotByLowerBundleID: [String: RunningStripSlot] = [:]
        for slot in oldSlots {
            slotsByPID[slot.pid] = slot
            if slot.pid < 0, let bid = slot.group.bundleID?.lowercased(), syntheticSlotByLowerBundleID[bid] == nil {
                syntheticSlotByLowerBundleID[bid] = slot
            }
        }
        let newPIDs = Set(newGroups.map(\.pid))
        var consumedSyntheticPIDs = Set<pid_t>()
        var initialSlots: [RunningStripSlot] = newGroups.map { group in
            if var kept = slotsByPID[group.pid] {
                // 正在退场的 PID 又重新出现（刚关的窗又开了）⇒ 取消退出标记，接着长回原位 ✓
                kept.group = group
                kept.isExiting = false
                return kept
            }
            if group.pid > 0,
               let bid = group.bundleID?.lowercased(),
               let upgradedFrom = syntheticSlotByLowerBundleID[bid] {
                consumedSyntheticPIDs.insert(upgradedFrom.pid)
                return RunningStripSlot(pid: group.pid, group: group, isExiting: false, progress: upgradedFrom.progress)
            }
            return RunningStripSlot(pid: group.pid, group: group, isExiting: false, progress: 0)
        }
        for (oldIndex, slot) in oldSlots.enumerated()
            where !newPIDs.contains(slot.pid) && !consumedSyntheticPIDs.contains(slot.pid) {
            var ghost = slot
            ghost.isExiting = true   // progress 保留当前值（通常 1）⇒ 从现在的姿态开始收，不跳
            initialSlots.insert(ghost, at: min(oldIndex, initialSlots.count))
        }
        // 此刻 `stripContentSize` **故意保持旧值**：它要和下一拍的槽位一起动（否则玻璃壳先跳一下 ✗）
        runningSlots = initialSlots

        // f) 目标帧：与第 0 帧**同元素顺序**，只把 progress 改到终点（幽灵槽收到 0）
        let animatedSlots = initialSlots.map { slot -> RunningStripSlot in
            var out = slot
            out.progress = slot.isExiting ? 0 : 1
            return out
        }

        // g) 跨过 SwiftUI 的首次提交再起跑（同一拍里连改两次 @Published，SwiftUI 只看最后一帧 ✗）
        let upgradedBundleIDs = Set(
            oldSlots.filter { consumedSyntheticPIDs.contains($0.pid) }
                .compactMap { $0.group.bundleID?.lowercased() }
        )
        let hasNewcomer = newGroups.contains { group in
            !oldPIDs.contains(group.pid)
                && !(group.bundleID.map { upgradedBundleIDs.contains($0.lowercased()) } ?? false)
        }
        let spring: Animation = hasNewcomer
            ? .spring(response: 0.30, dampingFraction: 0.78)   // 有新 App 长出来：稍微带点弹
            : .spring(response: 0.24, dampingFraction: 0.88)   // 纯退出：干脆收拢，别晃
        let startWork = DispatchWorkItem { [weak self] in
            guard let self, morphGen == self.stripMorphGeneration else { return }
            let anim = MotionPolicy.animation(spring, reduced: 0.16)
            withAnimation(anim) {
                self.stripContentSize = targetContentSize
                self.runningSlots = animatedSlots
            }
        }
        stripMorphStartWork = startWork
        DispatchQueue.main.async(execute: startWork)

        // h) 收尾：幽灵槽此刻 progress = 0 / opacity = 0，删掉是 0 视觉变化；窗框静默收紧到目标框
        let finishWork = DispatchWorkItem { [weak self] in
            guard let self, morphGen == self.stripMorphGeneration else { return }
            self.stripMorphFinishWork = nil
            self.runningSlots = self.runningSlots.filter { !$0.isExiting }
            if let finalFrame = self.stripMorphTargetWindowFrame {
                self.stripPanel?.setFrame(finalFrame, display: false)
            }
            self.stripMorphTargetWindowFrame = nil
        }
        stripMorphFinishWork = finishWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.36, execute: finishWork)
    }

    /// 常驻态「正在交互」（托盘 / 未启动段 / 60Hz 轮询 / **指针正压在条带内容区内**）。
    /// 此时后台名单只暂存不落地。
    ///
    /// 最后一条是 P1 的修复：点完图标后指针恰好停在原来那枚图标的位置，名单一重排，
    /// 屏上的图标就在鼠标底下换位（刚点过的那格突然变成别的 App）✗
    private var isInAlwaysOnInteraction: Bool {
        hoverPollTimer != nil
            || trayPanel?.isVisible == true
            || hoveredTrash
            || isContextMenuOpen
            || isFileDragHoveringStrip
            || trashDropAction != .none
            || activeAppDrop != nil
            || isDragHoveringTailToggle
            || showingLaunchSegment
            || segmentFlipTarget
            || segmentFlipAngle != 0
            || (currentStripContentRect?.contains(NSEvent.mouseLocation) ?? false)
    }

    // MARK: 常驻模式 · 全屏避让

    /// 某块屏被全屏应用占着吗？—— 常驻条带据此让位（方案 A 的核心约束）。
    private func evaluateAlwaysOnFullscreen() {
        guard isAlwaysOnActive else { return }
        guard let displayID = alwaysOnDisplayID,
              let screen = Self.screen(for: displayID) ?? activeScreen else { return }

        let inFullscreen = DockFullscreenProbe.isScreenInFullscreen(screen)
        if inFullscreen {
            if !isHiddenForFullscreen && isShowingPersistentStrip {
                enterAlwaysOnFullscreenAvoidance()
            }
        } else if isHiddenForFullscreen {
            restoreAlwaysOnStrip(on: screen)
        }
    }

    /// 全屏态变化事件来得密（激活 / 切空间 / 启动），合并到一次探针。
    func scheduleAlwaysOnFullscreenEvaluation(delay: Double = 0.10) {
        guard isAlwaysOnActive else { return }
        alwaysOnEvaluateWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.alwaysOnEvaluateWork = nil
            self.evaluateAlwaysOnFullscreen()
        }
        alwaysOnEvaluateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: 常驻模式 · 窗口边界避让（方案 1A）

    /// 当前常驻条带在 `screen` 上**占住的厚度**（含 4pt 余量，单位 pt）。
    ///
    /// 优先用已算出的内容区（真实布局）；布局还没跑过时用 `stripContentSize` + `edgeMargin` 推一份，
    /// 宁可多留 16pt 也不要把窗口放进条带底下 ✓
    /// 坐标一律 AppKit（`screen.frame` 与 `currentStripContentRect` 同系）✓
    private func currentAlwaysOnReservedThickness(on screen: NSScreen) -> CGFloat {
        let stripRect: CGRect
        if let current = currentStripContentRect {
            stripRect = current
        } else {
            stripRect = DockLayoutGeometry.stripContentRect(
                contentSize: stripContentSize,
                position: position,
                screenFrame: screen.frame,
                visibleFrame: screen.visibleFrame
            )
        }

        switch position {
        case .bottom:
            return max(0, stripRect.maxY - screen.frame.minY) + Self.reservedGap
        case .left:
            return max(0, stripRect.maxX - screen.frame.minX) + Self.reservedGap
        case .right:
            return max(0, screen.frame.maxX - stripRect.minX) + Self.reservedGap
        }
    }

    /// 把当前常驻状态同步给避让守卫：只有「条带真的在屏上」才装，否则立即全拆（不留空边）✓
    func syncWindowReserveGuard() {
        guard isShowingPersistentStrip,
              isVisible,
              let displayID = alwaysOnDisplayID,
              let screen = Self.screen(for: displayID) else {
            windowReserveGuard.disable()
            return
        }
        let thickness = currentAlwaysOnReservedThickness(on: screen)
        guard thickness > 0 else {
            windowReserveGuard.disable()
            return
        }
        windowReserveGuard.update(target: DockWindowReserveGuard.Target(
            displayID: displayID,
            screenFrameQuartz: WindowEnumerator.quartzFrame(of: screen),
            visibleFrameQuartz: WindowEnumerator.quartzVisibleFrame(of: screen),
            position: position,
            reservedThickness: thickness
        ))
    }

    /// 目标屏扣除常驻程序坞占位后的 **Quartz 可用可见区**；
    /// 仅当常驻条带此刻正显示在该屏上时返回非 nil（其余一律 `nil`：零副作用、不留空边）✓
    ///
    /// 调用方（App 层）用它把「送到某块屏 / 撑满某块屏」的目标矩形让出条带那一条带子。
    func reservedQuartzVisibleFrame(for screen: NSScreen) -> CGRect? {
        guard isShowingPersistentStrip,
              let hostDisplayID = alwaysOnDisplayID,
              Self.displayID(of: screen) == hostDisplayID else { return nil }
        let thickness = currentAlwaysOnReservedThickness(on: screen)
        guard thickness > 0 else { return nil }
        return DockAlwaysOnPolicy.usableFrame(
            visibleFrame: WindowEnumerator.quartzVisibleFrame(of: screen),
            screenFrame: WindowEnumerator.quartzFrame(of: screen),
            position: position,
            reservedThickness: thickness
        )
    }

    /// 进入全屏避让：静默收条带（常驻模式仍然开着，`alwaysOnDisplayID` 不清）。
    private func enterAlwaysOnFullscreenAvoidance() {
        // 全屏了就不再避让任何窗口（用户要的是「只看这一个」）⇒ 立刻整条卸载 ✓
        windowReserveGuard.disable()
        // 先置隐藏态，`endAlwaysOnInteraction` 里的原地重排才不会把条带又摆出来
        isHiddenForFullscreen = true
        pendingAlwaysOnGroups = nil
        pendingAlwaysOnLaunchables = nil
        endAlwaysOnInteraction(exitLaunchSegment: true)
        openFallbackWork?.cancel()
        openFallbackWork = nil
        openGeneration &+= 1

        isVisible = false
        activeScreen = nil
        activeDisplayID = nil
        currentStripContentRect = nil
        stripShrinkKeepAliveRect = nil
        groups = []
        // 全屏避让是静默收起：渲染槽同步清空，绝不能留个幽灵槽让下次回来先长一下 ✗
        syncRunningSlotsImmediately()
        hasRevealedInSession = false
        stopWindowWatch()
        removeAlwaysOnNearFieldMonitors()
        removeMonitors()
        hidePanelsImmediately()
        applyPanelChrome()
        // 该屏恢复贴边临时唤起能力（条带不在屏上了，不该再豁免）
        onAlwaysOnDisplayStateChanged?(nil)
    }

    /// 退出全屏：回到常驻条带（若此刻正好是贴边临时唤起，原地转成常驻，不闪一下）。
    private func restoreAlwaysOnStrip(on screen: NSScreen) {
        guard isAlwaysOnActive else { return }
        let resolvedDisplayID = alwaysOnDisplayID ?? Self.displayID(of: screen)
        alwaysOnDisplayID = resolvedDisplayID
        isHiddenForFullscreen = false
        activeScreen = screen
        activeDisplayID = resolvedDisplayID
        position = Keys.currentDockPosition
        alwaysOnLeaveStartedAt = nil
        installAlwaysOnNearFieldMonitors()
        installMonitors()
        // 退出全屏必须**先**把窗口层级 / collectionBehavior 切回常驻档：
        // 否则下面 `if isVisible` 那条提前退出会让条带停在「贴边临时唤起」档位上（P3）✗
        applyPanelChrome()

        if isVisible {
            // 全屏临时唤起的条带恰好开着 ⇒ 先收掉临时交互，再原地按常驻重排
            endAlwaysOnInteraction(exitLaunchSegment: true)
            startWindowWatch(interval: 1.0)
            onAlwaysOnDisplayStateChanged?(resolvedDisplayID)
            refreshAlwaysOnGroupsSoon()
            return
        }

        isVisible = true
        hasRevealedInSession = true
        glassEpoch &+= 1
        let unlaunched = DockAppsProvider.launchables(excluding: effectiveRunningSet())
        let baseGroups = filterAliveGroups(resolvedDisplayID.flatMap { freshGroupsByDisplay[$0]?.groups } ?? [])
        let withLaunching = appendingLaunchingPlaceholders(to: baseGroups)
        let unfiltered: [AppGroup]
        if let resolvedDisplayID, !withLaunching.isEmpty {
            unfiltered = mergeAlwaysOnStableOrder(fresh: withLaunching, displayID: resolvedDisplayID)
            lastOrderedGroupsByDisplay[resolvedDisplayID] = unfiltered
        } else {
            unfiltered = orderByNativeDockPreservingTail(withLaunching)
        }
        let partitioned = applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunched)
        groups = partitioned.groups
        launchables = partitioned.launchables
        applyPanelChrome()
        startWindowWatch(interval: 1.0)
        layoutAndShowStrip(on: screen)
        onAlwaysOnDisplayStateChanged?(resolvedDisplayID)
        refreshAlwaysOnGroupsSoon()
    }

    /// 休眠/锁屏回来：重查屏幕与全屏态，把常驻条带接回来（`isAlwaysOnActive` 一直没关）。
    func resyncAlwaysOnAfterWake() {
        guard isAlwaysOnActive else { return }
        guard let resolved = Self.resolveScreenAndDisplayID(preferred: alwaysOnDisplayID) else { return }
        let targetScreen = resolved.screen
        let targetDisplayID = resolved.displayID

        let displayChanged = targetDisplayID != alwaysOnDisplayID
        alwaysOnDisplayID = targetDisplayID
        activeScreen = targetScreen
        activeDisplayID = targetDisplayID

        if DockFullscreenProbe.isScreenInFullscreen(targetScreen) {
            if !isHiddenForFullscreen {
                enterAlwaysOnFullscreenAvoidance()
            } else if displayChanged {
                onAlwaysOnDisplayStateChanged?(nil)
            }
            return
        }
        if isHiddenForFullscreen {
            restoreAlwaysOnStrip(on: targetScreen)
            return
        }

        isVisible = true
        hasRevealedInSession = true
        installAlwaysOnNearFieldMonitors()
        if outsideLocalClickMonitor == nil { installMonitors() }
        relayoutAlwaysOnStripInPlace()
        refreshAlwaysOnGroupsSoon(includeCandidates: true)
        onAlwaysOnDisplayStateChanged?(targetDisplayID)
    }

    /// 屏参变化：常驻态只「重新解析目标屏 + 重评全屏 + 原地重排」，绝不 dismiss 掉常驻模式。
    func handleAlwaysOnScreenParametersChanged() {
        guard isAlwaysOnActive else { return }
        // ★★ 2026-11-25 实机病例（拔掉外接屏回到单屏内建屏，窗口避让彻底失效）：
        //   旧写法 `screen = displayID.flatMap(screen(for:)) ?? NSScreen.main` 把 `screen` 兜成了内建屏，
        //   却跳过 `if screen == nil`，导致 `alwaysOnDisplayID` 永久残留已拔掉的外接屏死 ID ⇒
        //   `syncWindowReserveGuard` 查 `Self.screen(for: displayID) == nil` 直接 `disable()` 整条卸载 ✗
        //   ⇒ 统一走 `resolveScreenAndDisplayID` 保证 `screen` 与 `displayID` 永远成对一致 ✓
        guard let resolved = Self.resolveScreenAndDisplayID(preferred: alwaysOnDisplayID) else { return }
        let targetScreen = resolved.screen
        let targetDisplayID = resolved.displayID

        alwaysOnDisplayID = targetDisplayID
        activeScreen = targetScreen
        activeDisplayID = targetDisplayID
        alwaysOnRefreshWork?.cancel()
        alwaysOnRefreshWork = nil
        alwaysOnRefreshScheduledFireAt = 0
        alwaysOnRefreshPendingFollowUpDelay = nil
        openEmptyRetryWork?.cancel()
        openEmptyRetryWork = nil
        openEmptyRetryCount = 0
        transientEmptyConfirmCount = 0
        position = Keys.currentDockPosition
        glassEpoch &+= 1
        screenScale = targetScreen.backingScaleFactor

        if isHiddenForFullscreen {
            // 全屏态可能已经变了（比如全屏 App 被拔掉的屏带走了）⇒ 重评一次，必要时由它恢复
            evaluateAlwaysOnFullscreen()
            return
        }

        isVisible = true
        hasRevealedInSession = true
        installAlwaysOnNearFieldMonitors()
        if outsideLocalClickMonitor == nil { installMonitors() }
        evaluateAlwaysOnFullscreen()
        // 重评后可能已转成全屏避让（它自己发过 `nil`）⇒ 这里不能再报 displayID，否则
        // `DockEdgeSensor.ignoredDisplayID` 会豁免一块根本没有条带的屏 ✗
        guard isShowingPersistentStrip else { return }
        relayoutAlwaysOnStripInPlace()
        refreshAlwaysOnGroupsSoon(includeCandidates: true)
        onAlwaysOnDisplayStateChanged?(targetDisplayID)
    }

    // MARK: 常驻模式 · 0Hz 空闲续航 + 交互收束

    /// 安装轻量「近场」指针监听（只判到边就唤醒 60Hz 轮询，空闲时 0 定时器）。
    ///
    /// 两个监听都是 **mouseMoved** 级量级：与 `DockEdgeSensor` 同一条纪律 ——
    /// 回调实测由主 run loop 派发，主线程直调 `assumeIsolated`，省掉每帧一个 `Task` 排队 ✓
    private func installAlwaysOnNearFieldMonitors() {
        guard alwaysOnMoveGlobalMonitor == nil, alwaysOnMoveLocalMonitor == nil else { return }

        alwaysOnMoveGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            guard let self else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.handleAlwaysOnPointerMoved() }
            } else {
                Task { @MainActor [weak self] in self?.handleAlwaysOnPointerMoved() }
            }
        }

        alwaysOnMoveLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            if let self {
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self.handleAlwaysOnPointerMoved() }
                } else {
                    Task { @MainActor [weak self] in self?.handleAlwaysOnPointerMoved() }
                }
            }
            return event
        }
    }

    private func removeAlwaysOnNearFieldMonitors() {
        if let monitor = alwaysOnMoveGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            alwaysOnMoveGlobalMonitor = nil
        }
        if let monitor = alwaysOnMoveLocalMonitor {
            NSEvent.removeMonitor(monitor)
            alwaysOnMoveLocalMonitor = nil
        }
    }

    /// 近场（条带外扩 8pt / 托盘外扩 12pt）：进到这里才唤醒 60Hz hover 轮询。
    ///
    /// 条带只留 8pt（而不是 24pt）：这圈只是「指针快到条带了」的唤醒带 —— 留太宽会让用户
    /// 在条带外面停住也算近场，60Hz 就永远停不下来 ✗（P3 续航）
    private func isPointInAlwaysOnNearField(_ point: CGPoint) -> Bool {
        if isContextMenuOpen || isFileDragHoveringStrip {
            return true
        }
        if let stripRect = currentStripContentRect,
           stripRect.insetBy(dx: -8, dy: -8).contains(point) {
            return true
        }
        if trayPanel?.isVisible == true,
           let trayRect = currentTrayContentRect,
           trayRect.insetBy(dx: -12, dy: -12).contains(point) {
            return true
        }
        return false
    }

    /// 指针动了一下：只有「常驻条带在屏上 + 正空闲 + 进入近场」才起 60Hz 轮询（其余 0 唤醒）。
    private func handleAlwaysOnPointerMoved() {
        guard isShowingPersistentStrip, isVisible, !isExitingStrip else { return }
        let mouse = NSEvent.mouseLocation
        // ★★ 2026-11-25 实机病例（108pt 透明呼吸区拦截环外点击）：
        //   必须在 `hoverPollTimer == nil` 之前以 120Hz 实时同步精确穿透门 ——
        //   指针刚离开玻璃本体 1 像素即立刻置 `ignoresMouseEvents = true`，环外/上方/缝隙 100% 透传给底层 App ✓
        syncPanelMousePassthrough(at: mouse)
        guard hoverPollTimer == nil else { return }

        // 交互期间暂存的名单：指针已彻底离开条带（托盘也没开着盖住指针）⇒ **立刻**落地并原地重排。
        // 这一条保证暂存名单一定会生效 —— 不能指望下一次进近场或某个事件把它捞回来（P1）✓
        if pendingAlwaysOnGroups != nil,
           !isContextMenuOpen,
           !isFileDragHoveringStrip,
           !(currentStripContentRect?.contains(mouse) ?? false),
           !(trayPanel?.isVisible == true && (currentTrayContentRect?.contains(mouse) ?? false)) {
            flushPendingAlwaysOnGroups()
            relayoutAlwaysOnStripInPlace()
        }

        guard isPointInAlwaysOnNearField(mouse) else { return }
        alwaysOnLeaveStartedAt = nil
        startHoverPolling()
        pollHover()
    }

    /// 收束一次常驻交互：收托盘、清 hover、停定时器与直播流，条带**原地不动**。
    ///
    /// - Parameter exitLaunchSegment: `true` = 顺手退出未启动段（确认/启动/换屏/休眠用）。
    func endAlwaysOnInteraction(exitLaunchSegment: Bool, deferStreamTeardown: TimeInterval = 0) {
        alwaysOnLeaveStartedAt = nil
        stopHoverPolling()
        stopClickGateTimer()
        hideTray(deferStreamTeardown: deferStreamTeardown)
        hoveredAppIndex = nil
        hoveredLaunchIndex = nil
        hoveredTailToggle = false
        clearTrashInteractionState()
        selectedWindowIndex = 0
        isSideChipStackExpanded = false
        stripShrinkKeepAliveRect = nil
        resetDiagonalGuard()
        if exitLaunchSegment {
            showingLaunchSegment = false
            resetSegmentFlipImmediately()
        }

        // 交互期间暂存的名单在这一刻正式落地并重排
        flushPendingAlwaysOnGroups()

        if isShowingPersistentStrip { relayoutAlwaysOnStripInPlace() }
    }

    /// 后台防抖（默认 0.25s，切桌面传极短延迟）刷新常驻条带名单；同屏同时只跑一个真实枚举（`alwaysOnRefreshInFlight` 去重）。
    ///
    /// - Parameter includeCandidates: 是否要重扫「Dock plist + LaunchServices」（这轮最重的两件活）。
    ///   切 App / 切 Space / 取消隐藏**不需要**（只刷窗口名单）；开关常驻、换屏、启/退 App、
    ///   屏参变化、休眠回插才需要 ✓
    ///   期间多次请求会合并：只要有一次要，下一轮就带上（`alwaysOnNeedsCandidatesRefresh`），
    ///   且慢防抖不会推迟已挂载的快刷新。
    func refreshAlwaysOnGroupsSoon(includeCandidates: Bool = false, delay: TimeInterval = 0.25) {
        guard isAlwaysOnActive, isShowingPersistentStrip else { return }
        if includeCandidates { alwaysOnNeedsCandidatesRefresh = true }
        if alwaysOnRefreshInFlight {
            alwaysOnRefreshPendingFollowUpDelay = min(alwaysOnRefreshPendingFollowUpDelay ?? .infinity, delay)
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        let targetFireAt = now + delay
        if alwaysOnRefreshWork != nil,
           alwaysOnRefreshScheduledFireAt > now,
           targetFireAt > alwaysOnRefreshScheduledFireAt {
            return
        }
        alwaysOnRefreshWork?.cancel()
        alwaysOnRefreshScheduledFireAt = targetFireAt
        let work = DispatchWorkItem { [weak self] in
            self?.startAlwaysOnRefresh()
        }
        alwaysOnRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func startAlwaysOnRefresh(includeCandidates: Bool = false) {
        alwaysOnRefreshWork = nil
        alwaysOnRefreshScheduledFireAt = 0
        guard isAlwaysOnActive, isShowingPersistentStrip,
              let displayID = alwaysOnDisplayID else { return }
        // 需求合并：期间攒下的 candidates 需求不能因为这一轮没显式传就丢掉
        let needsCandidates = includeCandidates || alwaysOnNeedsCandidatesRefresh
        alwaysOnNeedsCandidatesRefresh = false
        guard !alwaysOnRefreshInFlight else {
            // 在途期间又来请求 ⇒ 把 candidates 需求寄存到下一轮（等本轮落地后补跑）✓
            if needsCandidates { alwaysOnNeedsCandidatesRefresh = true }
            alwaysOnRefreshPendingFollowUpDelay = min(alwaysOnRefreshPendingFollowUpDelay ?? .infinity, 0.25)
            return
        }
        guard let screen = Self.screen(for: displayID) ?? activeScreen else { return }

        alwaysOnRefreshInFlight = true
        let epochAtStart = cacheEpoch
        let startedAt = CFAbsoluteTimeGetCurrent()
        let existingWIDs = Set(groups.flatMap { $0.windows.map(\.wid) })

        Task.detached(priority: .userInitiated) {
            let sigWIDs = Self.captureOnScreenLayer0WIDs()
            let raw = WindowEnumerator.rawGroups(on: screen, includeMinimized: true)
            let rawHasWindowed = raw.contains { !$0.windows.isEmpty }
            let previousWindowsHaveLiveSpace: Bool = (!rawHasWindowed && !existingWIDs.isEmpty)
                ? WindowFocuser.anyWindowHasLiveSpace(existingWIDs)
                : false
            // 只有真要的时候才碰 Dock plist / LaunchServices（同步 IO + Bundle 解析，很贵）；
            // 过渡期读空复检直接复用运行集缓存，避免 0.14s 重试期反复同步 com.apple.dock plist ✓
            let skipAuxiliaryScans = !needsCandidates && !rawHasWindowed && !existingWIDs.isEmpty
            let candidates = needsCandidates ? DockAppsProvider.computeCandidates() : nil
            if !needsCandidates && !skipAuxiliaryScans {
                _ = DockAppsProvider.refreshNativePinnedApps()
            }
            let running = skipAuxiliaryScans
                ? DockAppsProvider.runningSet()
                : DockAppsProvider.computeRunningSet()

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.alwaysOnRefreshInFlight = false
                let pendingFollowUp = self.alwaysOnRefreshPendingFollowUpDelay
                self.alwaysOnRefreshPendingFollowUpDelay = nil
                guard self.isAlwaysOnActive, self.alwaysOnDisplayID == displayID else { return }

                let targetScreen = Self.screen(for: displayID) ?? self.activeScreen ?? screen
                var ordered = WindowEnumerator.orderByMRU(raw, on: targetScreen)
                if epochAtStart != self.cacheEpoch {
                    let pruned = self.activePrunedPIDs(since: startedAt)
                    if !pruned.isEmpty {
                        ordered.removeAll { pruned.contains($0.pid) }
                    }
                }

                // 切桌面前的在途枚举晚到且返回空/全无窗 ⇒ 拒绝落盘，立刻补跑极短复检
                if startedAt < self.lastSpaceTransitionAt,
                   !ordered.contains(where: { !$0.windows.isEmpty }),
                   !self.groups.isEmpty {
                    let retryDelay = min(
                        pendingFollowUp ?? DockEmptyRefreshPolicy.spaceChangeFastRefreshDelay,
                        DockEmptyRefreshPolicy.spaceChangeFastRefreshDelay
                    )
                    self.refreshAlwaysOnGroupsSoon(includeCandidates: false, delay: retryDelay)
                    return
                }

                // 新冒出来的 App 先派后台预热图标（与 open 路径同一条纪律）
                IconProvider.prewarmMissing(for: ordered.map { (pid: $0.pid, bundleID: $0.bundleID) })
                // 本轮没重扫 candidates ⇒ 缓存原样留用（切 App 不该每次重扫 Dock plist / LaunchServices）
                if let candidates = candidates { DockAppsProvider.storeCandidates(candidates) }
                if !skipAuxiliaryScans {
                    DockAppsProvider.storeRunningSet(running)
                }
                let applied = self.applyAlwaysOnGroups(
                    ordered,
                    launchables: DockAppsProvider.launchables(excluding: self.effectiveRunningSet(base: running)),
                    isBackgroundRefresh: true,
                    displayID: displayID,
                    epochAtStart: epochAtStart,
                    sigWIDs: sigWIDs,
                    previousWindowsHaveLiveSpace: previousWindowsHaveLiveSpace,
                    pendingFollowUpDelay: pendingFollowUp
                )
                if applied, let pendingFollowUp {
                    self.refreshAlwaysOnGroupsSoon(includeCandidates: false, delay: pendingFollowUp)
                }
            }
        }
    }

    /// 窗口层级与 Space 归属：常驻 = dock 层级（20 / 托盘 21）+ 不参与全屏 Space；
    /// 老行为 = `.popUpMenu` / `.popUpMenu - 1` + `.fullScreenAuxiliary`（全屏临时唤起仍要浮在全屏上）。
    func applyPanelChrome() {
        let persistent = isShowingPersistentStrip
        let stripLevel: NSWindow.Level = persistent
            ? NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))
            : .popUpMenu
        let trayLevel = NSWindow.Level(
            rawValue: persistent
                ? stripLevel.rawValue + 1
                : NSWindow.Level.popUpMenu.rawValue - 1
        )
        let behavior: NSWindow.CollectionBehavior = persistent
            ? [.canJoinAllSpaces, .transient]
            : [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        if let stripPanel {
            if stripPanel.level != stripLevel {
                stripPanel.level = stripLevel
            }
            if stripPanel.collectionBehavior != behavior {
                stripPanel.collectionBehavior = behavior
            }
        }
        if let trayPanel {
            if trayPanel.level != trayLevel {
                trayPanel.level = trayLevel
            }
            if trayPanel.collectionBehavior != behavior {
                trayPanel.collectionBehavior = behavior
            }
        }
    }

    /// 无动画收起条带与托盘（换屏 / 全屏避让 / 关常驻用；绝不在这里清 `isAlwaysOnActive`）。
    private func hidePanelsImmediately() {
        stopStripAnimation()
        stopTrayAnimation()
        stripPanel?.alphaValue = 0
        stripPanel?.orderOut(nil)
        stripPanel?.ignoresMouseEvents = true
        trayPanel?.alphaValue = 0
        trayPanel?.orderOut(nil)
        trayPanel?.ignoresMouseEvents = true
        currentTrayContentRect = nil
        trayContentSize = .zero
        LivePreviewPool.shared.stopAll(reason: "常驻程序坞收起", owner: .dock)
    }

    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func cursorScreen() -> NSScreen? {
        let point = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
    }

    private static func cursorDisplayID() -> CGDirectDisplayID? {
        cursorScreen().flatMap(displayID(of:))
    }

    /// 把首选 `displayID` 解析为必然匹配的 `(screen, displayID)` 对：
    /// 若首选屏已拔出，同步回退 `screen` 与 `displayID`，杜绝 `activeScreen` 与 `alwaysOnDisplayID` 分裂。
    private static func resolveScreenAndDisplayID(
        preferred: CGDirectDisplayID?
    ) -> (screen: NSScreen, displayID: CGDirectDisplayID)? {
        if let preferred, let matched = screen(for: preferred) {
            return (matched, preferred)
        }
        let fallbackScreen = cursorScreen() ?? NSScreen.main ?? NSScreen.screens.first
        guard let fallbackScreen, let fallbackID = displayID(of: fallbackScreen) else {
            return nil
        }
        return (fallbackScreen, fallbackID)
    }

    func isPointInInteractiveRegion(_ point: CGPoint, includeShrinkKeepAlive: Bool = true) -> Bool {
        if isFileDragHoveringStrip { return true }
        if isContextMenuOpen, let menuRect = currentContextMenuContentRect, menuRect.contains(point) {
            return true
        }
        guard isVisible, let stripRect = currentStripContentRect else { return false }
        let trayRect = (trayPanel?.isVisible == true) ? currentTrayContentRect : nil
        return DockLayoutGeometry.isPointInInteractiveRegion(
            point: point,
            stripRect: stripRect,
            trayRect: trayRect,
            position: position,
            keepAliveRect: includeShrinkKeepAlive ? stripShrinkKeepAliveRect : nil
        )
    }
}
