import AppKit
import CoreGraphics
import Foundation
import GlanceCore

struct StageFillResult {
    let filledCount: Int
    let alreadyFullCount: Int
    let unminimizedCount: Int
    let skippedCount: Int
    let undoEntries: [StageFrameUndoEntry]
}

@MainActor
enum StageLayoutExecutor {
    /// 批量应用自由排窗布局：
    /// 1. 展平初始切分树并回调 `onWillCommit` 通知避让守卫暂停；
    /// 2. 最小化入槽窗先单窗还原；
    /// 3. Pass 1 按 PID 分组并发调用 `WindowFocuser.moveBatchWithAchievedFrames` 收集实测 frame；
    /// 4. 若触发最小尺寸超出，执行单轮 `rebalancing` 与 Pass 2（仅调整偏离 >1.5pt 的窗口，绝不死循环）；
    /// 5. 回调 `onFinalFramesResolved` 上报最终实际落点；
    /// 6. 对非入槽可见普通窗执行专注清场最小化，返回撤销清单；
    /// 7. 按 `slotIndex` 逆序抬升非主槽并聚焦主槽（`bounds` 使用最终实际落点）；
    /// 8. 配对回调 `onDidCommit`。
    static func applyLayout(
        tree: StageSplitTree,
        gap: CGFloat,
        slotAssignments: [UUID: StageWindowItem],
        usableFrame: CGRect,
        focusClearItems: [StageWindowItem],
        onWillCommit: ((Set<CGWindowID>) -> Void)? = nil,
        onDidCommit: ((Set<CGWindowID>) -> Void)? = nil,
        onFinalFramesResolved: (([UUID: CGRect]) -> Void)? = nil
    ) async -> [StageClearUndoEntry] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let initialSlots = tree.flatten(in: usableFrame, gap: gap)
        var validTargets: [(slotID: UUID, slotIndex: Int, item: StageWindowItem, targetRect: CGRect)] = []
        validTargets.reserveCapacity(initialSlots.count)
        for slot in initialSlots {
            guard let item = slotAssignments[slot.id], item.pid != ownPID else { continue }
            validTargets.append((slotID: slot.id, slotIndex: slot.index, item: item, targetRect: slot.pixelRect))
        }

        let placedWIDs = Set(validTargets.map(\.item.wid))
        let clearCandidates = focusClearItems.filter {
            !$0.isMinimized && $0.pid != ownPID && !placedWIDs.contains($0.wid)
        }
        let allWIDs = placedWIDs.union(clearCandidates.map(\.wid))

        onWillCommit?(allWIDs)
        defer { onDidCommit?(allWIDs) }

        // 先单窗还原最小化的入槽窗口（后台按 PID 并发），留出短暂同步间隙让 WindowServer 接管可移动状态。
        let minimizedTargets = validTargets.filter { $0.item.isMinimized }.map(\.item.record)
        let unminimizedWIDs = await WindowFocuser.unminimizeBatch(minimizedTargets)
        if !unminimizedWIDs.isEmpty {
            try? await Task.sleep(nanoseconds: 60_000_000)
        }

        // Pass 1：按 PID 分组并发执行，同 PID 内串行（单次扫描 kAXWindowsAttribute）。
        let grouped = Dictionary(grouping: validTargets, by: { $0.item.pid })
        var achievedByWID: [CGWindowID: CGRect] = [:]
        achievedByWID.reserveCapacity(validTargets.count)
        await withTaskGroup(of: [CGWindowID: CGRect].self) { group in
            for (pid, targets) in grouped {
                let requests = targets.map { target in
                    let record = WindowRecord(
                        wid: target.item.record.wid,
                        pid: target.item.record.pid,
                        ownerName: target.item.record.ownerName,
                        title: target.item.record.title,
                        bounds: target.item.record.bounds,
                        isMinimized: false
                    )
                    let isFullScreenSingleSlot = validTargets.count == 1
                        && abs(target.targetRect.width - usableFrame.width) <= 2
                        && abs(target.targetRect.height - usableFrame.height) <= 2
                    let planned = ScreenMovePolicy.PlannedFrame(
                        frame: target.targetRect,
                        resize: true,
                        intent: isFullScreenSingleSlot ? .fillScreen : .preserveTiledProportion
                    )
                    return WindowFocuser.WindowMoveRequest(
                        window: record,
                        planned: planned,
                        targetVisible: usableFrame,
                        overflowRule: .keepLeft
                    )
                }
                group.addTask { @MainActor in
                    await WindowFocuser.moveBatchWithAchievedFrames(
                        pid: pid,
                        requests: requests,
                        settleDelayMs: 55
                    )
                }
            }
            for await batchAchieved in group {
                for (wid, rect) in batchAchieved {
                    achievedByWID[wid] = rect
                }
            }
        }

        // 实测约束再平衡 + Pass 2（仅在出现最小尺寸超出时触发，最多 1 轮，绝不死循环）。
        var finalTargets = validTargets
        var achievedSizes: [UUID: CGSize] = [:]
        achievedSizes.reserveCapacity(validTargets.count)
        for target in validTargets {
            if let achieved = achievedByWID[target.item.wid] {
                achievedSizes[target.slotID] = achieved.size
            }
        }

        if let rebalancedTree = tree.rebalancing(achievedSizes: achievedSizes, in: usableFrame, gap: gap) {
            let rebalancedSlots = rebalancedTree.flatten(in: usableFrame, gap: gap)
            let rebalancedRectBySlotID = Dictionary(uniqueKeysWithValues: rebalancedSlots.map { ($0.id, $0.pixelRect) })
            finalTargets = validTargets.map { target in
                let nextRect = rebalancedRectBySlotID[target.slotID] ?? target.targetRect
                return (slotID: target.slotID, slotIndex: target.slotIndex, item: target.item, targetRect: nextRect)
            }

            var pass2Requests: [WindowFocuser.WindowMoveRequest] = []
            for target in finalTargets {
                guard let achieved = achievedByWID[target.item.wid] else { continue }
                let rect = target.targetRect
                let needsAdjust = abs(achieved.minX - rect.minX) > 1.5
                    || abs(achieved.minY - rect.minY) > 1.5
                    || abs(achieved.width - rect.width) > 1.5
                    || abs(achieved.height - rect.height) > 1.5
                guard needsAdjust else { continue }

                let record = WindowRecord(
                    wid: target.item.record.wid,
                    pid: target.item.record.pid,
                    ownerName: target.item.record.ownerName,
                    title: target.item.record.title,
                    bounds: achieved,
                    isMinimized: false
                )
                let planned = ScreenMovePolicy.PlannedFrame(
                    frame: rect,
                    resize: true,
                    intent: .preserveTiledProportion
                )
                pass2Requests.append(WindowFocuser.WindowMoveRequest(
                    window: record,
                    planned: planned,
                    targetVisible: usableFrame,
                    overflowRule: .keepLeft
                ))
            }

            if !pass2Requests.isEmpty {
                let pass2Grouped = Dictionary(grouping: pass2Requests, by: { $0.window.pid })
                await withTaskGroup(of: [CGWindowID: CGRect].self) { group in
                    for (pid, requests) in pass2Grouped {
                        group.addTask { @MainActor in
                            await WindowFocuser.moveBatchWithAchievedFrames(
                                pid: pid,
                                requests: requests,
                                settleDelayMs: 30
                            )
                        }
                    }
                    for await batchAchieved in group {
                        for (wid, rect) in batchAchieved {
                            achievedByWID[wid] = rect
                        }
                    }
                }
                glog("[Stage] 实测约束再平衡: 调整 \(pass2Requests.count) 窗（消除最小尺寸重叠）")
            }
        }

        // 回报最终实际落点（优先采用 AX 实测 frame，回退目标 rect）。
        var finalFramesBySlotID: [UUID: CGRect] = [:]
        finalFramesBySlotID.reserveCapacity(finalTargets.count)
        for target in finalTargets {
            finalFramesBySlotID[target.slotID] = achievedByWID[target.item.wid] ?? target.targetRect
        }
        onFinalFramesResolved?(finalFramesBySlotID)

        // 专注清场：后台按 PID 并发最小化，仅对受理成功的窗口记录撤销条目（保持 clearCandidates 顺序）。
        let minimizedWIDs = await WindowFocuser.minimizeBatch(clearCandidates.map(\.record))
        var undoEntries: [StageClearUndoEntry] = []
        undoEntries.reserveCapacity(minimizedWIDs.count)
        for item in clearCandidates where minimizedWIDs.contains(item.wid) {
            undoEntries.append(StageClearUndoEntry(record: item.record))
        }

        // 按 slotIndex 逆序逐窗真实抬升：非主槽走 raiseOnly（不被 focusEpoch 取消、不调 App 级 activate），
        // 最后对主槽（slotIndex == 0）调用 focus 置顶并获得键盘焦点。
        let orderedTargets = finalTargets.sorted(by: { $0.slotIndex > $1.slotIndex })
        for (idx, target) in orderedTargets.enumerated() {
            let resolvedBounds = finalFramesBySlotID[target.slotID] ?? target.targetRect
            let record = WindowRecord(
                wid: target.item.record.wid,
                pid: target.item.record.pid,
                ownerName: target.item.record.ownerName,
                title: target.item.record.title,
                bounds: resolvedBounds,
                isMinimized: false
            )
            let isPrimary = (target.slotIndex == 0) || (idx == orderedTargets.count - 1)
            if isPrimary {
                WindowFocuser.focus(window: record)
            } else {
                await WindowFocuser.raiseOnly(window: record)
            }
        }

        glog("[Stage] 应用排布完成: 入槽 \(finalTargets.count) 窗 · 清场 \(undoEntries.count)/\(clearCandidates.count) 窗")
        return undoEntries
    }

    /// 一键还原给定最小化窗口列表，并按逆序真实抬升至台前（首扇获焦）。
    static func restoreMinimizedWindows(
        items: [StageWindowItem],
        onWillCommit: ((Set<CGWindowID>) -> Void)? = nil,
        onDidCommit: ((Set<CGWindowID>) -> Void)? = nil
    ) async -> (restored: Int, skipped: Int) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let candidates = items.filter { $0.pid != ownPID }
        let allWIDs = Set(candidates.map(\.wid))
        onWillCommit?(allWIDs)
        defer { onDidCommit?(allWIDs) }

        let restoredWIDs = await WindowFocuser.unminimizeBatch(candidates.map(\.record))
        var restoredRecords: [WindowRecord] = []
        restoredRecords.reserveCapacity(restoredWIDs.count)
        var skipped = 0

        for item in candidates {
            if restoredWIDs.contains(item.wid) {
                restoredRecords.append(WindowRecord(
                    wid: item.record.wid,
                    pid: item.record.pid,
                    ownerName: item.record.ownerName,
                    title: item.record.title,
                    bounds: item.record.bounds,
                    isMinimized: false
                ))
            } else {
                skipped += 1
            }
        }

        if !restoredRecords.isEmpty {
            try? await Task.sleep(nanoseconds: 70_000_000)
            for record in restoredRecords.dropFirst().reversed() {
                await WindowFocuser.raiseOnly(window: record)
            }
            WindowFocuser.focus(window: restoredRecords[0])
        }

        glog("[Stage] 全部还原最小化完成: 恢复 \(restoredRecords.count) 窗 · 跳过 \(skipped) 窗")
        return (restoredRecords.count, skipped)
    }

    /// 撤销专注清场：逐扇调用单窗 `unminimize`（若 CGWindowID 变化返回 `false` 计入 `skipped`），
    /// 并按逆序将所有成功恢复的窗口抬升至台前，最后对最后一扇成功恢复的窗口补发单窗 `focus`。
    static func undoFocusClear(
        entries: [StageClearUndoEntry],
        onWillCommit: ((Set<CGWindowID>) -> Void)? = nil,
        onDidCommit: ((Set<CGWindowID>) -> Void)? = nil
    ) async -> (restored: Int, skipped: Int) {
        let allWIDs = Set(entries.map(\.record.wid))
        onWillCommit?(allWIDs)
        defer { onDidCommit?(allWIDs) }

        let restoredWIDs = await WindowFocuser.unminimizeBatch(entries.map(\.record))
        var restoredRecords: [WindowRecord] = []
        restoredRecords.reserveCapacity(restoredWIDs.count)
        var skipped = 0

        for entry in entries {
            if restoredWIDs.contains(entry.record.wid) {
                restoredRecords.append(WindowRecord(
                    wid: entry.record.wid,
                    pid: entry.record.pid,
                    ownerName: entry.record.ownerName,
                    title: entry.record.title,
                    bounds: entry.record.bounds,
                    isMinimized: false
                ))
            } else {
                skipped += 1
            }
        }

        if let lastRestored = restoredRecords.last {
            try? await Task.sleep(nanoseconds: 60_000_000)
            for record in restoredRecords.dropLast().reversed() {
                await WindowFocuser.raiseOnly(window: record)
            }
            WindowFocuser.focus(window: lastRestored)
        }

        glog("[Stage] 撤销清场完成: 恢复 \(restoredRecords.count) 窗 · 跳过 \(skipped) 窗")
        return (restoredRecords.count, skipped)
    }

    /// 两屏整屏原子互换：任一屏处于原生全屏 Space 则拒绝；双边按相对比例互换搬运，全程不调 App 级激活。
    static func swapScreens(
        screenA: NSScreen,
        screenB: NSScreen,
        usableFrameProvider: (NSScreen) -> CGRect,
        onWillCommit: ((Set<CGWindowID>) -> Void)? = nil,
        onDidCommit: ((Set<CGWindowID>) -> Void)? = nil
    ) async -> (swappedCount: Int, errorMessage: String?) {
        let ownPID = ProcessInfo.processInfo.processIdentifier

        let windowsA = WindowEnumerator.enumerate(owning: screenA, includeMinimized: false)
            .flatMap(\.windows)
            .filter { !$0.isMinimized && $0.pid != ownPID && $0.bounds.width > 1 && $0.bounds.height > 1 }
        let windowsB = WindowEnumerator.enumerate(owning: screenB, includeMinimized: false)
            .flatMap(\.windows)
            .filter { !$0.isMinimized && $0.pid != ownPID && $0.bounds.width > 1 && $0.bounds.height > 1 }

        let widsA = Set(windowsA.map(\.wid))
        let widsB = Set(windowsB.map(\.wid))

        if WindowFocuser.anyWindowOnFullscreenSpace(widsA)
            || WindowFocuser.anyWindowOnFullscreenSpace(widsB) {
            return (0, "目标屏处于全屏桌面，无法整屏互换")
        }

        if windowsA.isEmpty && windowsB.isEmpty {
            return (0, "两块屏幕均暂无可互换窗口")
        }

        let usableA = usableFrameProvider(screenA)
        let usableB = usableFrameProvider(screenB)

        var requests: [WindowFocuser.WindowMoveRequest] = []
        requests.reserveCapacity(windowsA.count + windowsB.count)

        for w in windowsA {
            let planned = ScreenMovePolicy.planFrame(
                current: w.bounds,
                source: usableA,
                target: usableB,
                placement: .adaptive,
                landing: .relative,
                fillMinRatio: 0.5
            )
            requests.append(WindowFocuser.WindowMoveRequest(
                window: w,
                planned: planned,
                targetVisible: usableB,
                overflowRule: .keepLeft
            ))
        }

        for w in windowsB {
            let planned = ScreenMovePolicy.planFrame(
                current: w.bounds,
                source: usableB,
                target: usableA,
                placement: .adaptive,
                landing: .relative,
                fillMinRatio: 0.5
            )
            requests.append(WindowFocuser.WindowMoveRequest(
                window: w,
                planned: planned,
                targetVisible: usableA,
                overflowRule: .keepLeft
            ))
        }

        let allWIDs = widsA.union(widsB)
        onWillCommit?(allWIDs)
        defer { onDidCommit?(allWIDs) }

        let byPID = Dictionary(grouping: requests, by: { $0.window.pid })
        var totalMoved = 0
        await withTaskGroup(of: Int.self) { group in
            for (pid, pidRequests) in byPID {
                group.addTask { @MainActor in
                    await WindowFocuser.moveBatch(pid: pid, requests: pidRequests)
                }
            }
            for await count in group {
                totalMoved += count
            }
        }

        glog("[Stage] 双屏互换完成: \(screenA.localizedName) ⇄ \(screenB.localizedName) · 成功 \(totalMoved)/\(requests.count) 窗")
        return (totalMoved, nil)
    }

    /// 一键撑满给定窗口列表至各自目标工作区；批量模式（`focusWindowID == nil`）保持原有 Z 序不抢焦点，
    /// 单窗聚焦模式（`focusWindowID != nil`）允许先还原已最小化目标窗并在结尾聚焦。
    static func fillWindows(
        targets: [(item: StageWindowItem, targetUsableFrame: CGRect, displayKey: String)],
        focusWindowID: CGWindowID? = nil,
        tolerance: CGFloat = 4.0,
        onWillCommit: ((Set<CGWindowID>) -> Void)? = nil,
        onDidCommit: ((Set<CGWindowID>) -> Void)? = nil
    ) async -> StageFillResult {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var candidates: [(item: StageWindowItem, targetUsableFrame: CGRect, displayKey: String)] = []
        candidates.reserveCapacity(targets.count)
        var skippedCount = 0
        var alreadyFullCount = 0

        for target in targets {
            guard target.item.pid != ownPID,
                  target.targetUsableFrame.width > 1,
                  target.targetUsableFrame.height > 1 else {
                skippedCount += 1
                continue
            }
            if target.item.isMinimized && focusWindowID != target.item.wid {
                skippedCount += 1
                continue
            }
            candidates.append(target)
        }

        guard !candidates.isEmpty else {
            glog("[Stage] 一键撑满跳过: 无有效候选窗 (skipped=\(skippedCount))")
            return StageFillResult(
                filledCount: 0,
                alreadyFullCount: 0,
                unminimizedCount: 0,
                skippedCount: skippedCount,
                undoEntries: []
            )
        }

        // 跳过原生全屏 Space 窗口：先用全集快查，命中后再逐窗过滤。
        let allCandidateWIDs = Set(candidates.map(\.item.wid))
        if WindowFocuser.anyWindowOnFullscreenSpace(allCandidateWIDs) {
            var filtered: [(item: StageWindowItem, targetUsableFrame: CGRect, displayKey: String)] = []
            filtered.reserveCapacity(candidates.count)
            for candidate in candidates {
                if WindowFocuser.anyWindowOnFullscreenSpace([candidate.item.wid]) {
                    skippedCount += 1
                } else {
                    filtered.append(candidate)
                }
            }
            candidates = filtered
        }

        var focusCandidate: (item: StageWindowItem, targetUsableFrame: CGRect, displayKey: String)? = nil
        if let focusWindowID {
            focusCandidate = candidates.first(where: { $0.item.wid == focusWindowID })
        }

        var toFill: [(item: StageWindowItem, targetUsableFrame: CGRect, displayKey: String)] = []
        toFill.reserveCapacity(candidates.count)
        for candidate in candidates {
            if !candidate.item.isMinimized
                && StagePolicy.isFrameFilled(
                    candidate.item.record.bounds,
                    in: candidate.targetUsableFrame,
                    tolerance: tolerance
                ) {
                alreadyFullCount += 1
                continue
            }
            toFill.append(candidate)
        }

        let commitWIDs = Set(toFill.map(\.item.wid)).union(focusCandidate.map { Set([$0.item.wid]) } ?? [])
        if !commitWIDs.isEmpty {
            onWillCommit?(commitWIDs)
        }
        defer {
            if !commitWIDs.isEmpty {
                onDidCommit?(commitWIDs)
            }
        }

        // 单窗聚焦模式下允许已最小化窗口先还原。
        let minimizedRecords = toFill.filter { $0.item.isMinimized }.map(\.item.record)
        var unminimizedWIDs: Set<CGWindowID> = []
        if !minimizedRecords.isEmpty {
            unminimizedWIDs = await WindowFocuser.unminimizeBatch(minimizedRecords)
            if !unminimizedWIDs.isEmpty {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            var stillMovable: [(item: StageWindowItem, targetUsableFrame: CGRect, displayKey: String)] = []
            stillMovable.reserveCapacity(toFill.count)
            for entry in toFill {
                if entry.item.isMinimized && !unminimizedWIDs.contains(entry.item.wid) {
                    skippedCount += 1
                    if focusCandidate?.item.wid == entry.item.wid {
                        focusCandidate = nil
                    }
                } else {
                    stillMovable.append(entry)
                }
            }
            toFill = stillMovable
        }

        var achievedByWID: [CGWindowID: CGRect] = [:]
        achievedByWID.reserveCapacity(toFill.count)
        if !toFill.isEmpty {
            let grouped = Dictionary(grouping: toFill, by: { $0.item.pid })
            await withTaskGroup(of: [CGWindowID: CGRect].self) { group in
                for (pid, pidTargets) in grouped {
                    let requests = pidTargets.map { entry in
                        let record = WindowRecord(
                            wid: entry.item.record.wid,
                            pid: entry.item.record.pid,
                            ownerName: entry.item.record.ownerName,
                            title: entry.item.record.title,
                            bounds: entry.item.record.bounds,
                            isMinimized: false
                        )
                        let planned = ScreenMovePolicy.PlannedFrame(
                            frame: entry.targetUsableFrame,
                            resize: true,
                            intent: .fillScreen
                        )
                        return WindowFocuser.WindowMoveRequest(
                            window: record,
                            planned: planned,
                            targetVisible: entry.targetUsableFrame,
                            overflowRule: .keepLeft
                        )
                    }
                    group.addTask { @MainActor in
                        await WindowFocuser.moveBatchWithAchievedFrames(
                            pid: pid,
                            requests: requests,
                            settleDelayMs: 50
                        )
                    }
                }
                for await batchAchieved in group {
                    for (wid, rect) in batchAchieved {
                        achievedByWID[wid] = rect
                    }
                }
            }
        }

        let unminimizedCount = unminimizedWIDs.count
        var filledCount = 0
        var undoEntries: [StageFrameUndoEntry] = []
        undoEntries.reserveCapacity(toFill.count)

        for entry in toFill {
            let wasMinimized = entry.item.isMinimized
            let wasUnminimized = wasMinimized && unminimizedWIDs.contains(entry.item.wid)
            let original = entry.item.record.bounds
            if let achieved = achievedByWID[entry.item.wid] {
                let moved = abs(achieved.minX - original.minX) > 1.5
                    || abs(achieved.minY - original.minY) > 1.5
                    || abs(achieved.width - original.width) > 1.5
                    || abs(achieved.height - original.height) > 1.5
                if moved {
                    filledCount += 1
                    if original.width > 1 && original.height > 1 {
                        undoEntries.append(StageFrameUndoEntry(
                            record: entry.item.record,
                            targetVisible: entry.targetUsableFrame,
                            displayKey: entry.displayKey
                        ))
                    }
                } else if !wasUnminimized {
                    skippedCount += 1
                }
            } else if !wasUnminimized {
                skippedCount += 1
            }
        }

        if let focusWindowID, let focusTarget = focusCandidate {
            let resolvedBounds = achievedByWID[focusWindowID] ?? focusTarget.item.record.bounds
            let focusRecord = WindowRecord(
                wid: focusTarget.item.record.wid,
                pid: focusTarget.item.record.pid,
                ownerName: focusTarget.item.record.ownerName,
                title: focusTarget.item.record.title,
                bounds: resolvedBounds,
                isMinimized: false
            )
            WindowFocuser.focus(window: focusRecord)
        }

        glog("[Stage] 一键撑满完成: 成功 \(filledCount) · 已撑满 \(alreadyFullCount) · 还原 \(unminimizedCount) · 跳过 \(skippedCount) · 聚焦=\(focusWindowID != nil)")
        return StageFillResult(
            filledCount: filledCount,
            alreadyFullCount: alreadyFullCount,
            unminimizedCount: unminimizedCount,
            skippedCount: skippedCount,
            undoEntries: undoEntries
        )
    }

    /// 恢复窗口撑满前原位与尺寸；全程不抢焦点、不改 Z 序。
    static func restoreWindowFrames(
        entries: [StageFrameUndoEntry],
        onWillCommit: ((Set<CGWindowID>) -> Void)? = nil,
        onDidCommit: ((Set<CGWindowID>) -> Void)? = nil
    ) async -> (restored: Int, skipped: Int) {
        guard !entries.isEmpty else { return (0, 0) }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let validEntries = entries.filter { $0.record.pid != ownPID }
        var skipped = entries.count - validEntries.count
        guard !validEntries.isEmpty else { return (0, skipped) }

        let allWIDs = Set(validEntries.map(\.record.wid))
        onWillCommit?(allWIDs)
        defer { onDidCommit?(allWIDs) }

        let grouped = Dictionary(grouping: validEntries, by: { $0.record.pid })
        var achievedByWID: [CGWindowID: CGRect] = [:]
        achievedByWID.reserveCapacity(validEntries.count)
        await withTaskGroup(of: [CGWindowID: CGRect].self) { group in
            for (pid, pidEntries) in grouped {
                let requests = pidEntries.map { entry in
                    let record = WindowRecord(
                        wid: entry.record.wid,
                        pid: entry.record.pid,
                        ownerName: entry.record.ownerName,
                        title: entry.record.title,
                        bounds: entry.record.bounds,
                        isMinimized: false
                    )
                    let planned = ScreenMovePolicy.PlannedFrame(
                        frame: entry.record.bounds,
                        resize: true,
                        intent: .exactFrame
                    )
                    return WindowFocuser.WindowMoveRequest(
                        window: record,
                        planned: planned,
                        targetVisible: entry.targetVisible,
                        overflowRule: .keepLeft
                    )
                }
                group.addTask { @MainActor in
                    await WindowFocuser.moveBatchWithAchievedFrames(
                        pid: pid,
                        requests: requests,
                        settleDelayMs: 50
                    )
                }
            }
            for await batchAchieved in group {
                for (wid, rect) in batchAchieved {
                    achievedByWID[wid] = rect
                }
            }
        }

        var restored = 0
        for entry in validEntries {
            if achievedByWID[entry.record.wid] != nil {
                restored += 1
            } else {
                skipped += 1
            }
        }

        glog("[Stage] 恢复原位完成: 恢复 \(restored) 窗 · 跳过 \(skipped) 窗")
        return (restored, skipped)
    }
}
