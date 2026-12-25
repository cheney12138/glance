import CoreGraphics
import Foundation

/// 二叉切分树节点。
///
/// 坐标约定（顶左原点归一化平面 `[0, 1] × [0, 1]`，与 SwiftUI / `CGWindowList` / `AXUIElement` 一致）：
/// - `.vertical`：`first` 位于左侧（较小 X），`second` 位于右侧（较大 X）；
/// - `.horizontal`：`first` 位于上方（较小 Y），`second` 位于下方（较大 Y）。
public indirect enum StageSplitNode: Codable, Equatable, Sendable {
    case leaf(id: UUID)
    case split(id: UUID, axis: StageSplitAxis, ratio: Double, first: StageSplitNode, second: StageSplitNode)

    public var leafIDs: [UUID] {
        switch self {
        case let .leaf(id):
            return [id]
        case let .split(_, _, _, first, second):
            return first.leafIDs + second.leafIDs
        }
    }

    public var leafCount: Int {
        switch self {
        case .leaf:
            return 1
        case let .split(_, _, _, first, second):
            return first.leafCount + second.leafCount
        }
    }

    public var maxDepth: Int {
        switch self {
        case .leaf:
            return 0
        case let .split(_, _, _, first, second):
            return 1 + max(first.maxDepth, second.maxDepth)
        }
    }

    public var allNodeIDs: Set<UUID> {
        switch self {
        case let .leaf(id):
            return [id]
        case let .split(id, _, _, first, second):
            return Set([id]).union(first.allNodeIDs).union(second.allNodeIDs)
        }
    }
}

/// 自由排窗工作台的二叉切分树模型（纯值类型、像素级整点切分、零 1pt 漂移）。
public struct StageSplitTree: Codable, Equatable, Sendable {
    public var root: StageSplitNode

    public init(root: StageSplitNode) {
        self.root = root
    }

    /// 稳定前序遍历的所有叶子 ID。
    public var leafIDs: [UUID] { root.leafIDs }

    /// 叶子总数。
    public var leafCount: Int { root.leafCount }

    /// 树的最大深度（单叶为 0，每下潜一层 split +1）。
    public var maxDepth: Int { root.maxDepth }

    // MARK: - 切分

    public func canSplit(leafID: UUID, axis: StageSplitAxis, in usableFrame: CGRect, gap: CGFloat = 0) -> Bool {
        guard leafCount < StagePolicy.maxSlots else { return false }
        guard let info = findLeafInfo(leafID: leafID, in: root, rect: Self.unitRect, depth: 0) else {
            return false
        }
        guard info.depth < StagePolicy.maxDepth else { return false }

        let minW = Self.minScreenNormalizedWidth(in: usableFrame)
        let minH = Self.minScreenNormalizedHeight(in: usableFrame)
        let safeGap = max(0, gap.rounded())
        let eps = 1e-9

        if safeGap > 0,
           let slot = flatten(in: usableFrame, gap: safeGap).first(where: { $0.id == leafID }) {
            let roundedOuter = Self.roundedFrame(usableFrame)
            let pixelEps: CGFloat = 1e-6
            switch axis {
            case .vertical:
                let physMinW = usableFrame.width >= 2 * StagePolicy.minPhysicalWidth ? StagePolicy.minPhysicalWidth : 0
                let minHalfW = max(CGFloat(minW) * roundedOuter.width, physMinW)
                let halfW = (slot.pixelRect.width - safeGap) * 0.5
                return halfW + pixelEps >= minHalfW
            case .horizontal:
                let physMinH = usableFrame.height >= 2 * StagePolicy.minPhysicalHeight ? StagePolicy.minPhysicalHeight : 0
                let minHalfH = max(CGFloat(minH) * roundedOuter.height, physMinH)
                let halfH = (slot.pixelRect.height - safeGap) * 0.5
                return halfH + pixelEps >= minHalfH
            }
        }

        switch axis {
        case .vertical:
            return info.rect.width * 0.5 + eps >= minW
        case .horizontal:
            return info.rect.height * 0.5 + eps >= minH
        }
    }

    /// 将指定叶子一分为二：原叶 ID 保留在 `first`，新建 `newLeafID` 放到 `second`。
    public func splitting(
        leafID: UUID,
        axis: StageSplitAxis,
        ratio: Double = 0.5,
        in usableFrame: CGRect,
        gap: CGFloat = 0
    ) -> (tree: StageSplitTree, newLeafID: UUID)? {
        guard canSplit(leafID: leafID, axis: axis, in: usableFrame, gap: gap) else { return nil }
        let newLeafID = UUID()
        let splitID = UUID()
        let clampedInput = ratio.isFinite ? min(0.95, max(0.05, ratio)) : 0.5

        var didSplit = false
        let newRoot = replaceLeaf(in: root, targetID: leafID) {
            didSplit = true
            return .split(
                id: splitID,
                axis: axis,
                ratio: clampedInput,
                first: .leaf(id: leafID),
                second: .leaf(id: newLeafID)
            )
        }
        guard didSplit else { return nil }

        // 按新树自身合法边界夹紧一次，确保结果比例始终合法。
        let tempTree = StageSplitTree(root: newRoot)
        let bounds = tempTree.ratioBounds(for: splitID, in: usableFrame)
        let safeRatio = min(bounds.upperBound, max(bounds.lowerBound, clampedInput))
        let finalRoot = replaceSplitRatio(in: newRoot, splitID: splitID, ratio: safeRatio)
        return (StageSplitTree(root: finalRoot), newLeafID)
    }

    // MARK: - 画布外框增栏（包裹根节点）

    public func canWrapRoot(
        edge: StageOuterEdge,
        in usableFrame: CGRect,
        gap: CGFloat = 0
    ) -> Bool {
        guard leafCount < StagePolicy.maxSlots else { return false }
        guard maxDepth < StagePolicy.maxDepth else { return false }

        let minW = Self.minScreenNormalizedWidth(in: usableFrame)
        let minH = Self.minScreenNormalizedHeight(in: usableFrame)
        let axis = edge.axis
        let requiredMinTotal: Double
        switch axis {
        case .horizontal:
            requiredMinTotal = Self.requiredMinHeight(of: root, minScreenH: minH) + minH
        case .vertical:
            requiredMinTotal = Self.requiredMinWidth(of: root, minScreenW: minW) + minW
        }

        let eps = 1e-9
        guard requiredMinTotal <= 1.0 + eps else { return false }

        let safeGap = max(0, gap.rounded())
        if safeGap > 0, usableFrame.width > 1, usableFrame.height > 1 {
            let roundedOuter = Self.roundedFrame(usableFrame)
            let outerSpan = axis == .horizontal ? roundedOuter.height : roundedOuter.width
            let gapCount = Self.maxGapCount(of: root, axis: axis) + 1
            let pixelEps: CGFloat = 1e-6
            guard CGFloat(requiredMinTotal) * outerSpan + CGFloat(gapCount) * safeGap <= outerSpan + pixelEps else {
                return false
            }
        }

        return true
    }

    public func wrappingRoot(
        edge: StageOuterEdge,
        newBandFraction: Double = 0.30,
        in usableFrame: CGRect,
        gap: CGFloat = 0
    ) -> (tree: StageSplitTree, newLeafID: UUID)? {
        guard canWrapRoot(edge: edge, in: usableFrame, gap: gap) else { return nil }

        let clampedBand = newBandFraction.isFinite ? min(0.50, max(0.15, newBandFraction)) : 0.30
        let rawRatio = edge.insertsAsFirst ? clampedBand : (1.0 - clampedBand)
        let newLeafID = UUID()
        let splitID = UUID()
        let newLeaf = StageSplitNode.leaf(id: newLeafID)
        let newRoot: StageSplitNode = edge.insertsAsFirst
            ? .split(id: splitID, axis: edge.axis, ratio: rawRatio, first: newLeaf, second: root)
            : .split(id: splitID, axis: edge.axis, ratio: rawRatio, first: root, second: newLeaf)

        let tempTree = StageSplitTree(root: newRoot)
        let bounds = tempTree.ratioBounds(for: splitID, in: usableFrame)
        let safeRatio = min(bounds.upperBound, max(bounds.lowerBound, rawRatio))
        let finalRoot = replaceSplitRatio(in: newRoot, splitID: splitID, ratio: safeRatio)
        return (StageSplitTree(root: finalRoot), newLeafID)
    }

    // MARK: - 删除（兄弟子树上移塌缩）

    public func canDelete(leafID: UUID) -> Bool {
        leafCount > 1 && leafIDs.contains(leafID)
    }

    public func deleting(leafID: UUID) -> StageSplitTree? {
        guard canDelete(leafID: leafID) else { return nil }
        guard let newRoot = deleteLeaf(in: root, targetID: leafID) else { return nil }
        return StageSplitTree(root: newRoot)
    }

    // MARK: - 合并（支持子树精确折叠与齐缝跨树矩形重结合）

    public func canMerge(leafIDs targetSet: Set<UUID>) -> Bool {
        merging(leafIDs: targetSet) != nil
    }

    public func merging(leafIDs targetSet: Set<UUID>) -> (tree: StageSplitTree, survivorID: UUID)? {
        guard targetSet.count >= 2 else { return nil }
        let orderedLeaves = root.leafIDs
        let existing = Set(orderedLeaves)
        guard targetSet.isSubset(of: existing) else { return nil }
        guard let survivorID = orderedLeaves.first(where: { targetSet.contains($0) }) else {
            return nil
        }

        // 1) 直接命中某个内部 split 子树的全部叶子 ⇒ 折叠为单叶。
        if let collapsed = collapseExactSubtree(in: root, targetSet: targetSet, survivorID: survivorID) {
            return (StageSplitTree(root: collapsed), survivorID)
        }

        // 2) 齐缝跨树矩形合并（例如 2×2 先竖切再各横切后，选中左上 + 右上）：
        //    当目标集合恰好构成某个 split 子树内的完整矩形时，尝试按对齐轴旋转重结合后折叠。
        if let rotated = rotateAndCollapse(in: root, targetSet: targetSet, survivorID: survivorID) {
            return (StageSplitTree(root: rotated), survivorID)
        }

        return nil
    }

    // MARK: - 比例边界与磁吸

    public func ratioBounds(for splitID: UUID, in usableFrame: CGRect) -> ClosedRange<Double> {
        let minW = Self.minScreenNormalizedWidth(in: usableFrame)
        let minH = Self.minScreenNormalizedHeight(in: usableFrame)
        guard let match = findSplitInfo(splitID: splitID, in: root, rect: Self.unitRect) else {
            return 0.1...0.9
        }
        return Self.computeRatioBounds(
            axis: match.axis,
            first: match.first,
            second: match.second,
            parentRect: match.rect,
            minScreenW: minW,
            minScreenH: minH
        )
    }

    public func settingRatio(
        splitID: UUID,
        to rawRatio: Double,
        magnetEnabled: Bool,
        in usableFrame: CGRect
    ) -> (tree: StageSplitTree, appliedRatio: Double, didSnap: Bool, hitLimit: Bool) {
        let bounds = ratioBounds(for: splitID, in: usableFrame)
        let finiteRaw = rawRatio.isFinite ? rawRatio : 0.5
        let clamped = min(bounds.upperBound, max(bounds.lowerBound, finiteRaw))
        let hitLimit = finiteRaw < bounds.lowerBound || finiteRaw > bounds.upperBound

        var applied = clamped
        var didSnap = false

        if magnetEnabled && !hitLimit {
            var bestCandidate: Double?
            var bestDistance = StagePolicy.snapMagnetTolerance + 1e-12
            for anchor in StagePolicy.snapRatios where bounds.contains(anchor) {
                let dist = abs(clamped - anchor)
                if dist <= StagePolicy.snapMagnetTolerance && dist < bestDistance {
                    bestDistance = dist
                    bestCandidate = anchor
                }
            }
            if let snap = bestCandidate {
                applied = snap
                didSnap = true
            }
        }

        let newRoot = replaceSplitRatio(in: root, splitID: splitID, ratio: applied)
        return (StageSplitTree(root: newRoot), applied, didSnap, hitLimit)
    }

    /// 沿祖先链找最近的可调 split 节点（优先 `.vertical`，次选 `.horizontal`），
    /// 正 `delta` 始终扩大目标叶子，负 `delta` 缩小目标叶子。
    public func nudgingAdjacentDivider(
        for leafID: UUID,
        delta: Double,
        in usableFrame: CGRect
    ) -> StageSplitTree? {
        guard let ancestors = ancestorSplits(for: leafID, in: root) else { return nil }
        let chosen = ancestors.reversed().first(where: { $0.axis == .vertical })
            ?? ancestors.reversed().first(where: { $0.axis == .horizontal })
        guard let target = chosen else { return nil }

        let rawNext = target.isFirstChild ? (target.ratio + delta) : (target.ratio - delta)
        let result = settingRatio(
            splitID: target.splitID,
            to: rawNext,
            magnetEnabled: false,
            in: usableFrame
        )
        return result.tree
    }

    // MARK: - 像素级整点展平与分割线句柄

    /// 将切分树展平为整点像素矩形数组（按 `leafIDs` 前序编号 `0...`）：
    /// - 默认 `outerInset == 0`：四条外屏边严格贴齐 `usableFrame` 的 `minX / minY / maxX / maxY`，
    ///   `gap` 仅作用于相邻窗口之间的共享分割缝隙；
    /// - 当 `outerInset > 0` 时，外部四周额外留出 `outerInset`；
    /// - 内部每个 split 用 `splitX = (rect.minX + (rect.width - gap) * ratio).rounded()` 计算，
    ///   严格保证 `first.width + gap + second.width == rect.width`（纵向同理），零 1pt 漂移。
    public func flatten(in usableFrame: CGRect, gap: CGFloat, outerInset: CGFloat = 0) -> [StageSlotRect] {
        let safeGap = max(0, gap.rounded())
        let safeInset = max(0, outerInset.rounded())
        let outer = Self.roundedFrame(usableFrame)
        let inner = CGRect(
            x: outer.minX + safeInset,
            y: outer.minY + safeInset,
            width: max(0, outer.width - 2 * safeInset),
            height: max(0, outer.height - 2 * safeInset)
        )

        var slots: [StageSlotRect] = []
        collectSlots(
            node: root,
            normRect: Self.unitRect,
            pixelRect: inner,
            gap: safeGap,
            into: &slots
        )
        return slots
    }

    /// 提取所有内部 split 节点对应的精确共享边线与安全比例范围。
    public func dividers(in usableFrame: CGRect, gap: CGFloat, outerInset: CGFloat = 0) -> [StageDividerHandle] {
        let safeGap = max(0, gap.rounded())
        let safeInset = max(0, outerInset.rounded())
        let outer = Self.roundedFrame(usableFrame)
        let inner = CGRect(
            x: outer.minX + safeInset,
            y: outer.minY + safeInset,
            width: max(0, outer.width - 2 * safeInset),
            height: max(0, outer.height - 2 * safeInset)
        )
        let minW = Self.minScreenNormalizedWidth(in: usableFrame)
        let minH = Self.minScreenNormalizedHeight(in: usableFrame)

        var result: [StageDividerHandle] = []
        collectDividers(
            node: root,
            normRect: Self.unitRect,
            pixelRect: inner,
            gap: safeGap,
            minScreenW: minW,
            minScreenH: minH,
            into: &result
        )
        return result
    }

    /// 根据各槽位实测尺寸反推约束并再平衡整棵切分树（严格整点、零重叠、外边贴满）。
    /// - 当存在窗口因最小宽高约束超出规划槽位 `tolerance` 以上时，自顶向下按硬性下限调整相关 split 比例；
    /// - 若无需调整或结果与原树相同，返回 `nil`。
    public func rebalancing(
        achievedSizes: [UUID: CGSize],
        in usableFrame: CGRect,
        gap: CGFloat,
        outerInset: CGFloat = 0,
        tolerance: CGFloat = 2
    ) -> StageSplitTree? {
        let safeGap = max(0, gap.rounded())
        let safeInset = max(0, outerInset.rounded())
        let safeTolerance = max(0, tolerance)
        let outer = Self.roundedFrame(usableFrame)
        let inner = CGRect(
            x: outer.minX + safeInset,
            y: outer.minY + safeInset,
            width: max(0, outer.width - 2 * safeInset),
            height: max(0, outer.height - 2 * safeInset)
        )

        let slots = flatten(in: usableFrame, gap: gap, outerInset: outerInset)
        var widthFloors: [UUID: CGFloat] = [:]
        var heightFloors: [UUID: CGFloat] = [:]

        for slot in slots {
            guard let achieved = achievedSizes[slot.id],
                  achieved.width.isFinite,
                  achieved.height.isFinite else {
                continue
            }
            if achieved.width > slot.pixelRect.width + safeTolerance {
                widthFloors[slot.id] = achieved.width.rounded(.up)
            }
            if achieved.height > slot.pixelRect.height + safeTolerance {
                heightFloors[slot.id] = achieved.height.rounded(.up)
            }
        }

        guard !widthFloors.isEmpty || !heightFloors.isEmpty else {
            return nil
        }

        let occupiedIDs = Set(achievedSizes.keys)
        let initialSpanByID: [UUID: CGSize] = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, $0.pixelRect.size) })

        func hardMinSpan(of node: StageSplitNode, axis: StageSplitAxis) -> CGFloat {
            switch node {
            case let .leaf(id):
                return (axis == .vertical ? widthFloors[id] : heightFloors[id]) ?? 0
            case let .split(_, splitAxis, _, first, second):
                let reqFirst = hardMinSpan(of: first, axis: axis)
                let reqSecond = hardMinSpan(of: second, axis: axis)
                if splitAxis == axis {
                    if reqFirst > 0 && reqSecond > 0 {
                        return reqFirst + safeGap + reqSecond
                    }
                    // 仅单侧有硬下限时，另一侧子树仍占同轴分割线间距，不能漏算 safeGap。
                    if reqFirst > 0 || reqSecond > 0 {
                        return max(reqFirst, reqSecond) + safeGap
                    }
                    return 0
                }
                return max(reqFirst, reqSecond)
            }
        }

        func softMinSpan(of node: StageSplitNode, axis: StageSplitAxis) -> CGFloat {
            switch node {
            case let .leaf(id):
                guard occupiedIDs.contains(id), let initial = initialSpanByID[id] else {
                    return 0
                }
                let minPhysical = axis == .vertical ? StagePolicy.minPhysicalWidth : StagePolicy.minPhysicalHeight
                return min(axis == .vertical ? initial.width : initial.height, minPhysical)
            case let .split(_, splitAxis, _, first, second):
                let softFirst = softMinSpan(of: first, axis: axis)
                let softSecond = softMinSpan(of: second, axis: axis)
                if splitAxis == axis {
                    if softFirst > 0 && softSecond > 0 {
                        return softFirst + safeGap + softSecond
                    }
                    return max(softFirst, softSecond)
                }
                return max(softFirst, softSecond)
            }
        }

        func preferredMinSpan(of node: StageSplitNode, axis: StageSplitAxis) -> CGFloat {
            switch node {
            case let .leaf(id):
                let hard = (axis == .vertical ? widthFloors[id] : heightFloors[id]) ?? 0
                if hard > 0 { return hard }
                guard occupiedIDs.contains(id), let initial = initialSpanByID[id] else {
                    return 0
                }
                let minPhysical = axis == .vertical ? StagePolicy.minPhysicalWidth : StagePolicy.minPhysicalHeight
                return min(axis == .vertical ? initial.width : initial.height, minPhysical)
            case let .split(_, splitAxis, _, first, second):
                let prefFirst = preferredMinSpan(of: first, axis: axis)
                let prefSecond = preferredMinSpan(of: second, axis: axis)
                if splitAxis == axis {
                    if prefFirst > 0 && prefSecond > 0 {
                        return prefFirst + safeGap + prefSecond
                    }
                    if prefFirst > 0 || prefSecond > 0 {
                        let hasHard = hardMinSpan(of: first, axis: axis) > 0 || hardMinSpan(of: second, axis: axis) > 0
                        return max(prefFirst, prefSecond) + (hasHard ? safeGap : 0)
                    }
                    return 0
                }
                return max(prefFirst, prefSecond)
            }
        }

        func span(of rect: CGRect, axis: StageSplitAxis) -> CGFloat {
            axis == .vertical ? rect.width : rect.height
        }

        func rebalanceNode(_ node: StageSplitNode, pixelRect: CGRect) -> StageSplitNode {
            guard case let .split(id, axis, ratio, first, second) = node else {
                return node
            }

            let available = span(of: pixelRect, axis: axis) - safeGap
            guard available > 0 else {
                return node
            }

            let (curFirstRect, curSecondRect, _) = splitPixelRect(pixelRect, axis: axis, ratio: ratio, gap: safeGap)
            let reqFirst = hardMinSpan(of: first, axis: axis)
            let reqSecond = hardMinSpan(of: second, axis: axis)
            let softFirst = softMinSpan(of: first, axis: axis)
            let softSecond = softMinSpan(of: second, axis: axis)
            let prefFirst = reqFirst > 0 ? max(reqFirst, preferredMinSpan(of: first, axis: axis)) : softFirst
            let prefSecond = reqSecond > 0 ? max(reqSecond, preferredMinSpan(of: second, axis: axis)) : softSecond
            let curFirst = span(of: curFirstRect, axis: axis)
            let curSecond = span(of: curSecondRect, axis: axis)

            let needFirst = reqFirst > curFirst + 0.5 || (reqFirst > 0 && prefFirst > curFirst + 0.5)
            let needSecond = reqSecond > curSecond + 0.5 || (reqSecond > 0 && prefSecond > curSecond + 0.5)

            var nextRatio = ratio
            if needFirst || needSecond {
                if reqFirst + reqSecond <= available {
                    var targetFirst: CGFloat
                    if prefFirst + prefSecond <= available {
                        if needFirst && !needSecond {
                            targetFirst = min(prefFirst, available - prefSecond)
                        } else if needSecond && !needFirst {
                            targetFirst = max(prefFirst, available - prefSecond)
                        } else {
                            targetFirst = prefFirst
                        }
                    } else if needFirst && !needSecond {
                        let protectedSecond = max(reqSecond, softSecond)
                        if reqFirst + protectedSecond <= available {
                            let lower = reqFirst
                            let upper = available - protectedSecond
                            targetFirst = min(upper, max(lower, prefFirst))
                        } else {
                            targetFirst = reqFirst
                        }
                    } else if needSecond && !needFirst {
                        let protectedFirst = max(reqFirst, softFirst)
                        if protectedFirst + reqSecond <= available {
                            let lower = protectedFirst
                            let upper = available - reqSecond
                            targetFirst = max(lower, min(upper, available - prefSecond))
                        } else {
                            targetFirst = available - reqSecond
                        }
                    } else {
                        targetFirst = reqFirst
                    }

                    nextRatio = min(0.95, max(0.05, Double(targetFirst / available)))
                    let check = splitPixelRect(pixelRect, axis: axis, ratio: nextRatio, gap: safeGap)
                    let actualFirst = span(of: check.first, axis: axis)
                    let actualSecond = span(of: check.second, axis: axis)
                    if actualFirst < reqFirst {
                        targetFirst += reqFirst - actualFirst
                        nextRatio = min(0.95, max(0.05, Double(targetFirst / available)))
                    } else if actualSecond < reqSecond {
                        targetFirst -= reqSecond - actualSecond
                        nextRatio = min(0.95, max(0.05, Double(targetFirst / available)))
                    }
                } else {
                    let denom = reqFirst + reqSecond
                    if denom > 0 {
                        nextRatio = min(0.92, max(0.08, Double(reqFirst / denom)))
                    }
                }
            }

            let (nextFirstRect, nextSecondRect, _) = splitPixelRect(pixelRect, axis: axis, ratio: nextRatio, gap: safeGap)
            let updatedFirst = rebalanceNode(first, pixelRect: nextFirstRect)
            let updatedSecond = rebalanceNode(second, pixelRect: nextSecondRect)
            return .split(id: id, axis: axis, ratio: nextRatio, first: updatedFirst, second: updatedSecond)
        }

        let newRoot = rebalanceNode(root, pixelRect: inner)
        let newTree = StageSplitTree(root: newRoot)
        return newTree == self ? nil : newTree
    }

    // MARK: - 方向键走格

    /// 在无间隙归一化布局中，查找 `leafID` 沿 `direction` 最近的相邻叶子（优先有共边重叠的邻居）。
    public func neighborLeaf(
        from leafID: UUID,
        direction: StageNavDirection,
        in usableFrame: CGRect
    ) -> UUID? {
        let slots = flatten(in: usableFrame, gap: 0)
        guard let source = slots.first(where: { $0.id == leafID }) else { return nil }
        let s = source.normalizedRect
        let eps = 1e-6

        struct Candidate {
            let id: UUID
            let index: Int
            let hasOverlap: Bool
            let primaryDist: CGFloat
            let secondaryDist: CGFloat
        }

        var best: Candidate?

        for slot in slots where slot.id != leafID {
            let t = slot.normalizedRect
            let isInDirection: Bool
            let primaryDist: CGFloat
            let overlap: CGFloat
            let secondaryDist: CGFloat

            switch direction {
            case .left:
                isInDirection = t.midX < s.midX - eps && t.maxX <= s.minX + 0.01
                primaryDist = max(0, s.minX - t.maxX)
                overlap = min(s.maxY, t.maxY) - max(s.minY, t.minY)
                secondaryDist = abs(t.midY - s.midY)
            case .right:
                isInDirection = t.midX > s.midX + eps && t.minX >= s.maxX - 0.01
                primaryDist = max(0, t.minX - s.maxX)
                overlap = min(s.maxY, t.maxY) - max(s.minY, t.minY)
                secondaryDist = abs(t.midY - s.midY)
            case .up:
                isInDirection = t.midY < s.midY - eps && t.maxY <= s.minY + 0.01
                primaryDist = max(0, s.minY - t.maxY)
                overlap = min(s.maxX, t.maxX) - max(s.minX, t.minX)
                secondaryDist = abs(t.midX - s.midX)
            case .down:
                isInDirection = t.midY > s.midY + eps && t.minY >= s.maxY - 0.01
                primaryDist = max(0, t.minY - s.maxY)
                overlap = min(s.maxX, t.maxX) - max(s.minX, t.minX)
                secondaryDist = abs(t.midX - s.midX)
            }

            guard isInDirection else { continue }
            let candidate = Candidate(
                id: slot.id,
                index: slot.index,
                hasOverlap: overlap > eps,
                primaryDist: primaryDist,
                secondaryDist: secondaryDist
            )

            if let current = best {
                let isBetter: Bool
                if candidate.hasOverlap != current.hasOverlap {
                    isBetter = candidate.hasOverlap
                } else if abs(candidate.primaryDist - current.primaryDist) > 1e-6 {
                    isBetter = candidate.primaryDist < current.primaryDist
                } else if abs(candidate.secondaryDist - current.secondaryDist) > 1e-6 {
                    isBetter = candidate.secondaryDist < current.secondaryDist
                } else {
                    isBetter = candidate.index < current.index
                }
                if isBetter { best = candidate }
            } else {
                best = candidate
            }
        }

        return best?.id
    }

    // MARK: - 内部递归辅助

    private static let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    private static func roundedFrame(_ rect: CGRect) -> CGRect {
        let minX = rect.minX.rounded()
        let minY = rect.minY.rounded()
        let maxX = rect.maxX.rounded()
        let maxY = rect.maxY.rounded()
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    /// 屏宽/高足够大时同时兼顾物理下限与归一化下限；极小帧则退回归一化下限以免误锁。
    private static func minScreenNormalizedWidth(in usableFrame: CGRect) -> Double {
        guard usableFrame.width >= 2 * StagePolicy.minPhysicalWidth else {
            return StagePolicy.minNormalizedWidth
        }
        return max(StagePolicy.minNormalizedWidth, Double(StagePolicy.minPhysicalWidth / usableFrame.width))
    }

    private static func minScreenNormalizedHeight(in usableFrame: CGRect) -> Double {
        guard usableFrame.height >= 2 * StagePolicy.minPhysicalHeight else {
            return StagePolicy.minNormalizedHeight
        }
        return max(StagePolicy.minNormalizedHeight, Double(StagePolicy.minPhysicalHeight / usableFrame.height))
    }

    private static func requiredMinWidth(of node: StageSplitNode, minScreenW: Double) -> Double {
        switch node {
        case .leaf:
            return minScreenW
        case let .split(_, .vertical, _, first, second):
            return requiredMinWidth(of: first, minScreenW: minScreenW)
                + requiredMinWidth(of: second, minScreenW: minScreenW)
        case let .split(_, .horizontal, _, first, second):
            return max(
                requiredMinWidth(of: first, minScreenW: minScreenW),
                requiredMinWidth(of: second, minScreenW: minScreenW)
            )
        }
    }

    private static func requiredMinHeight(of node: StageSplitNode, minScreenH: Double) -> Double {
        switch node {
        case .leaf:
            return minScreenH
        case let .split(_, .horizontal, _, first, second):
            return requiredMinHeight(of: first, minScreenH: minScreenH)
                + requiredMinHeight(of: second, minScreenH: minScreenH)
        case let .split(_, .vertical, _, first, second):
            return max(
                requiredMinHeight(of: first, minScreenH: minScreenH),
                requiredMinHeight(of: second, minScreenH: minScreenH)
            )
        }
    }

    private static func maxGapCount(of node: StageSplitNode, axis: StageSplitAxis) -> Int {
        switch node {
        case .leaf:
            return 0
        case let .split(_, splitAxis, _, first, second):
            let firstCount = maxGapCount(of: first, axis: axis)
            let secondCount = maxGapCount(of: second, axis: axis)
            return splitAxis == axis ? (1 + firstCount + secondCount) : max(firstCount, secondCount)
        }
    }

    private static func computeRatioBounds(
        axis: StageSplitAxis,
        first: StageSplitNode,
        second: StageSplitNode,
        parentRect: CGRect,
        minScreenW: Double,
        minScreenH: Double
    ) -> ClosedRange<Double> {
        let minR: Double
        let maxR: Double
        switch axis {
        case .vertical:
            let pw = Double(parentRect.width)
            guard pw > 1e-6 else { return 0.5...0.5 }
            minR = requiredMinWidth(of: first, minScreenW: minScreenW) / pw
            maxR = 1.0 - (requiredMinWidth(of: second, minScreenW: minScreenW) / pw)
        case .horizontal:
            let ph = Double(parentRect.height)
            guard ph > 1e-6 else { return 0.5...0.5 }
            minR = requiredMinHeight(of: first, minScreenH: minScreenH) / ph
            maxR = 1.0 - (requiredMinHeight(of: second, minScreenH: minScreenH) / ph)
        }

        let lo = min(0.95, max(0.05, minR))
        let hi = max(0.05, min(0.95, maxR))
        if lo > hi {
            let mid = min(0.95, max(0.05, (lo + hi) * 0.5))
            return mid...mid
        }
        return lo...hi
    }

    private struct LeafInfo {
        let rect: CGRect
        let depth: Int
    }

    private func findLeafInfo(
        leafID: UUID,
        in node: StageSplitNode,
        rect: CGRect,
        depth: Int
    ) -> LeafInfo? {
        switch node {
        case let .leaf(id):
            return id == leafID ? LeafInfo(rect: rect, depth: depth) : nil
        case let .split(_, axis, ratio, first, second):
            let (firstRect, secondRect) = splitNormalizedRect(rect, axis: axis, ratio: ratio)
            if let hit = findLeafInfo(leafID: leafID, in: first, rect: firstRect, depth: depth + 1) {
                return hit
            }
            return findLeafInfo(leafID: leafID, in: second, rect: secondRect, depth: depth + 1)
        }
    }

    private struct SplitInfo {
        let axis: StageSplitAxis
        let first: StageSplitNode
        let second: StageSplitNode
        let rect: CGRect
    }

    private func findSplitInfo(
        splitID: UUID,
        in node: StageSplitNode,
        rect: CGRect
    ) -> SplitInfo? {
        switch node {
        case .leaf:
            return nil
        case let .split(id, axis, ratio, first, second):
            if id == splitID {
                return SplitInfo(axis: axis, first: first, second: second, rect: rect)
            }
            let (firstRect, secondRect) = splitNormalizedRect(rect, axis: axis, ratio: ratio)
            if let hit = findSplitInfo(splitID: splitID, in: first, rect: firstRect) {
                return hit
            }
            return findSplitInfo(splitID: splitID, in: second, rect: secondRect)
        }
    }

    private struct AncestorSplit {
        let splitID: UUID
        let axis: StageSplitAxis
        let ratio: Double
        let isFirstChild: Bool
    }

    private func ancestorSplits(for leafID: UUID, in node: StageSplitNode) -> [AncestorSplit]? {
        switch node {
        case let .leaf(id):
            return id == leafID ? [] : nil
        case let .split(id, axis, ratio, first, second):
            if let tail = ancestorSplits(for: leafID, in: first) {
                return [AncestorSplit(splitID: id, axis: axis, ratio: ratio, isFirstChild: true)] + tail
            }
            if let tail = ancestorSplits(for: leafID, in: second) {
                return [AncestorSplit(splitID: id, axis: axis, ratio: ratio, isFirstChild: false)] + tail
            }
            return nil
        }
    }

    private func replaceLeaf(
        in node: StageSplitNode,
        targetID: UUID,
        with replacement: () -> StageSplitNode
    ) -> StageSplitNode {
        switch node {
        case let .leaf(id):
            return id == targetID ? replacement() : node
        case let .split(id, axis, ratio, first, second):
            return .split(
                id: id,
                axis: axis,
                ratio: ratio,
                first: replaceLeaf(in: first, targetID: targetID, with: replacement),
                second: replaceLeaf(in: second, targetID: targetID, with: replacement)
            )
        }
    }

    private func replaceSplitRatio(
        in node: StageSplitNode,
        splitID: UUID,
        ratio: Double
    ) -> StageSplitNode {
        switch node {
        case .leaf:
            return node
        case let .split(id, axis, currentRatio, first, second):
            if id == splitID {
                return .split(id: id, axis: axis, ratio: ratio, first: first, second: second)
            }
            return .split(
                id: id,
                axis: axis,
                ratio: currentRatio,
                first: replaceSplitRatio(in: first, splitID: splitID, ratio: ratio),
                second: replaceSplitRatio(in: second, splitID: splitID, ratio: ratio)
            )
        }
    }

    private func deleteLeaf(in node: StageSplitNode, targetID: UUID) -> StageSplitNode? {
        switch node {
        case let .leaf(id):
            return id == targetID ? nil : node
        case let .split(id, axis, ratio, first, second):
            let newFirst = deleteLeaf(in: first, targetID: targetID)
            let newSecond = deleteLeaf(in: second, targetID: targetID)
            switch (newFirst, newSecond) {
            case (nil, let sibling?):
                return sibling
            case (let sibling?, nil):
                return sibling
            case (let f?, let s?):
                return .split(id: id, axis: axis, ratio: ratio, first: f, second: s)
            case (nil, nil):
                return nil
            }
        }
    }

    private func collapseExactSubtree(
        in node: StageSplitNode,
        targetSet: Set<UUID>,
        survivorID: UUID
    ) -> StageSplitNode? {
        switch node {
        case .leaf:
            return nil
        case let .split(id, axis, ratio, first, second):
            if Set(node.leafIDs) == targetSet {
                return .leaf(id: survivorID)
            }
            if let collapsedFirst = collapseExactSubtree(in: first, targetSet: targetSet, survivorID: survivorID) {
                return .split(id: id, axis: axis, ratio: ratio, first: collapsedFirst, second: second)
            }
            if let collapsedSecond = collapseExactSubtree(in: second, targetSet: targetSet, survivorID: survivorID) {
                return .split(id: id, axis: axis, ratio: ratio, first: first, second: collapsedSecond)
            }
            return nil
        }
    }

    private func rotateAndCollapse(
        in node: StageSplitNode,
        targetSet: Set<UUID>,
        survivorID: UUID
    ) -> StageSplitNode? {
        guard case let .split(id, axis, ratio, first, second) = node else {
            return nil
        }

        // 若两个子节点均为与当前轴正交且比例对齐的 split，可等价旋转轴向再检查是否命中完整矩形合并。
        if case let .split(fID, fAxis, fRatio, a, b) = first,
           case let .split(sID, sAxis, sRatio, c, d) = second,
           fAxis != axis, sAxis == fAxis, abs(fRatio - sRatio) <= 1e-4 {
            let rotatedFirst = StageSplitNode.split(id: fID, axis: axis, ratio: ratio, first: a, second: c)
            let rotatedSecond = StageSplitNode.split(id: sID, axis: axis, ratio: ratio, first: b, second: d)
            let rotated = StageSplitNode.split(
                id: id,
                axis: fAxis,
                ratio: fRatio,
                first: rotatedFirst,
                second: rotatedSecond
            )
            if let collapsed = collapseExactSubtree(in: rotated, targetSet: targetSet, survivorID: survivorID) {
                return collapsed
            }
        }

        if let collapsedFirst = rotateAndCollapse(in: first, targetSet: targetSet, survivorID: survivorID) {
            return .split(id: id, axis: axis, ratio: ratio, first: collapsedFirst, second: second)
        }
        if let collapsedSecond = rotateAndCollapse(in: second, targetSet: targetSet, survivorID: survivorID) {
            return .split(id: id, axis: axis, ratio: ratio, first: first, second: collapsedSecond)
        }
        return nil
    }

    private func splitNormalizedRect(
        _ rect: CGRect,
        axis: StageSplitAxis,
        ratio: Double
    ) -> (CGRect, CGRect) {
        let r = CGFloat(min(1, max(0, ratio)))
        switch axis {
        case .vertical:
            let w1 = rect.width * r
            return (
                CGRect(x: rect.minX, y: rect.minY, width: w1, height: rect.height),
                CGRect(x: rect.minX + w1, y: rect.minY, width: rect.width - w1, height: rect.height)
            )
        case .horizontal:
            let h1 = rect.height * r
            return (
                CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: h1),
                CGRect(x: rect.minX, y: rect.minY + h1, width: rect.width, height: rect.height - h1)
            )
        }
    }

    private func splitPixelRect(
        _ rect: CGRect,
        axis: StageSplitAxis,
        ratio: Double,
        gap: CGFloat
    ) -> (first: CGRect, second: CGRect, line: CGRect) {
        let r = CGFloat(min(1, max(0, ratio)))
        switch axis {
        case .vertical:
            let available = max(0, rect.width - gap)
            let rawSplitX = (rect.minX + available * r).rounded()
            let maxSplitX = max(rect.minX, rect.maxX - gap)
            let splitX = min(maxSplitX, max(rect.minX, rawSplitX))
            let first = CGRect(x: rect.minX, y: rect.minY, width: splitX - rect.minX, height: rect.height)
            let secondX = splitX + gap
            let second = CGRect(x: secondX, y: rect.minY, width: max(0, rect.maxX - secondX), height: rect.height)
            let line = CGRect(x: splitX, y: rect.minY, width: gap, height: rect.height)
            return (first, second, line)
        case .horizontal:
            let available = max(0, rect.height - gap)
            let rawSplitY = (rect.minY + available * r).rounded()
            let maxSplitY = max(rect.minY, rect.maxY - gap)
            let splitY = min(maxSplitY, max(rect.minY, rawSplitY))
            let first = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: splitY - rect.minY)
            let secondY = splitY + gap
            let second = CGRect(x: rect.minX, y: secondY, width: rect.width, height: max(0, rect.maxY - secondY))
            let line = CGRect(x: rect.minX, y: splitY, width: rect.width, height: gap)
            return (first, second, line)
        }
    }

    private func collectSlots(
        node: StageSplitNode,
        normRect: CGRect,
        pixelRect: CGRect,
        gap: CGFloat,
        into slots: inout [StageSlotRect]
    ) {
        switch node {
        case let .leaf(id):
            slots.append(
                StageSlotRect(
                    id: id,
                    index: slots.count,
                    normalizedRect: normRect,
                    pixelRect: pixelRect
                )
            )
        case let .split(_, axis, ratio, first, second):
            let (firstNorm, secondNorm) = splitNormalizedRect(normRect, axis: axis, ratio: ratio)
            let (firstPixel, secondPixel, _) = splitPixelRect(pixelRect, axis: axis, ratio: ratio, gap: gap)
            collectSlots(node: first, normRect: firstNorm, pixelRect: firstPixel, gap: gap, into: &slots)
            collectSlots(node: second, normRect: secondNorm, pixelRect: secondPixel, gap: gap, into: &slots)
        }
    }

    private func collectDividers(
        node: StageSplitNode,
        normRect: CGRect,
        pixelRect: CGRect,
        gap: CGFloat,
        minScreenW: Double,
        minScreenH: Double,
        into dividers: inout [StageDividerHandle]
    ) {
        guard case let .split(id, axis, ratio, first, second) = node else { return }

        let (firstNorm, secondNorm) = splitNormalizedRect(normRect, axis: axis, ratio: ratio)
        let (firstPixel, secondPixel, pixelLine) = splitPixelRect(pixelRect, axis: axis, ratio: ratio, gap: gap)
        let normLine: CGRect = switch axis {
        case .vertical:
            CGRect(x: firstNorm.maxX, y: normRect.minY, width: 0, height: normRect.height)
        case .horizontal:
            CGRect(x: normRect.minX, y: firstNorm.maxY, width: normRect.width, height: 0)
        }
        let bounds = Self.computeRatioBounds(
            axis: axis,
            first: first,
            second: second,
            parentRect: normRect,
            minScreenW: minScreenW,
            minScreenH: minScreenH
        )

        dividers.append(
            StageDividerHandle(
                id: id,
                axis: axis,
                ratio: ratio,
                parentNormalizedRect: normRect,
                normalizedLine: normLine,
                pixelLine: pixelLine,
                minRatio: bounds.lowerBound,
                maxRatio: bounds.upperBound
            )
        )

        collectDividers(
            node: first,
            normRect: firstNorm,
            pixelRect: firstPixel,
            gap: gap,
            minScreenW: minScreenW,
            minScreenH: minScreenH,
            into: &dividers
        )
        collectDividers(
            node: second,
            normRect: secondNorm,
            pixelRect: secondPixel,
            gap: gap,
            minScreenW: minScreenW,
            minScreenH: minScreenH,
            into: &dividers
        )
    }
}
