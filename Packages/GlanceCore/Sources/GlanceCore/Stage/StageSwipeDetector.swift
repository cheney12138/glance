import Foundation

/// 上滑呼出 / 下滑收起自由排窗工作台的识别事件。
public enum StageSwipeEvent: Equatable, Sendable {
    case none
    /// `0.0 ... 1.0` 跟手展开进度；此时 `isClaimed == true`，调用方应抑制 `TapRound` 轻点判卷。
    case interactiveProgress(Double)
    /// 手指松开且满足行程或速度阈值，锁定展开工作台。
    case commitOpen
    /// 手指松开但未达阈值，取消展开并回弹。
    case cancelOpen
    /// `0.0 ... 1.0` 向下滑呼出「当前 App 聚焦窗格」的跟手展开进度。
    case interactiveExposeProgress(Double)
    /// 手指松开且满足行程或速度阈值，锁定展开「当前 App 聚焦窗格」。
    case commitOpenExpose
    /// 手指松开但未达阈值，取消展开「当前 App 聚焦窗格」并回弹。
    case cancelOpenExpose
    /// 工作台或聚焦窗格已展开时检测到干净的反向滑动手势，快速收起。
    case commitDismiss
}

/// 自由排窗工作台的纯状态机上滑/下滑检测器，直接消费 `TapRound.Contact`。
///
/// 坐标语义：macOS `MultitouchSupport` 中 `normalized.y` **向上增大**（0 = 底缘，1 = 顶缘），
/// 故上滑 `dy > 0`、下滑 `dy < 0`。
public struct StageSwipeDetector: Sendable {
    public struct Policy: Equatable, Sendable {
        public var activationDy: Double
        public var fullSpanDy: Double
        public var commitProgress: Double
        public var commitVelocity: Double
        public var dismissDy: Double
        public var verticalDominanceRatio: Double
        public var staleTimeout: Double
        /// 扁平触点/边缘掌缘分界上限（本机 10.9 万行实测：真指 max=13.2，非拒触点 max=14.0，掌缘 p50=15.2–16.9）。
        public var maxMajorAxis: Float
        /// 明确掌缘主轴下限（`majorAxis >= palmMajorAxis` 或 `size >= maxContactSize` 直接剔除）。
        public var palmMajorAxis: Float
        /// 掌缘面积上限。
        public var maxContactSize: Float
        /// 幽灵底噪面积下限（对齐 `TapRound.Policy.ghostContactFloor = 0.08`，严格大于 `>`）。
        public var minContactSize: Float
        /// 全员同向推进门：起手/收起时位移最小的那一根手指也必须同向移动至少该绝对行程（防止 1 指搭板 + 3 指滑骗过中位数）。
        public var minFingerTravel: Double
        /// 全员同向推进比例门：最慢手指至少走完中位数行程的该比例（防搭板指微颤跟着蹭动）。
        public var minFingerRatio: Double
        /// 非满指状态的锚点保留容抖窗口：超过该时长仍非 `requiredFingers`（如单指常驻搭板），清空锚点与速度采样。
        public var anchorRetentionGap: Double
        /// ID 抖动续接时间窗（对齐 `TapRound.Policy.carryWindow = 0.06`）。
        public var carryWindow: Double
        /// ID 抖动续接空间门禁（对齐 `TapRound.Policy.carryRadius = 0.05`）。
        public var carryRadius: Double
        /// 帧间隔上限（对齐 `TapRound.Policy.maxFrameGap = 0.12`）：超过后空闲态清空锚点/速度，粘滞态跳过速度更新。
        public var maxFrameGap: Double
        /// 粘滞跟手期非目标指数量的短暂容抖窗口（避免单帧触点闪断直接截断跟手）。
        public var stickyCountGrace: Double
        /// 满指落齐前已有手指滑动超过该行程 ⇒ 判定为拖拽中蹭指，屏蔽本轮激活。
        public var preFullDragThreshold: Double
        /// 抬手时速度样本新鲜度上限：超过该时长未更新位移则视为停顿取消，不再用陈年速度提交。
        public var velocityStaleTimeout: Double

        public init(
            activationDy: Double = 0.035,
            fullSpanDy: Double = 0.16,
            commitProgress: Double = 0.42,
            commitVelocity: Double = 0.65,
            dismissDy: Double = -0.055,
            verticalDominanceRatio: Double = 1.5,
            staleTimeout: Double = 1.2,
            maxMajorAxis: Float = 14.5,
            maxContactSize: Float = 4.5,
            minContactSize: Float = 0.08,
            minFingerTravel: Double = 0.012,
            minFingerRatio: Double = 0.30,
            anchorRetentionGap: Double = 0.08,
            palmMajorAxis: Float = 22.0,
            carryWindow: Double = 0.06,
            carryRadius: Double = 0.05,
            maxFrameGap: Double = 0.12,
            stickyCountGrace: Double = 0.025,
            preFullDragThreshold: Double = 0.04,
            velocityStaleTimeout: Double = 0.08
        ) {
            self.activationDy = activationDy
            self.fullSpanDy = fullSpanDy
            self.commitProgress = commitProgress
            self.commitVelocity = commitVelocity
            self.dismissDy = dismissDy
            self.verticalDominanceRatio = verticalDominanceRatio
            self.staleTimeout = staleTimeout
            self.maxMajorAxis = maxMajorAxis
            self.palmMajorAxis = palmMajorAxis
            self.maxContactSize = maxContactSize
            self.minContactSize = minContactSize
            self.minFingerTravel = minFingerTravel
            self.minFingerRatio = minFingerRatio
            self.anchorRetentionGap = anchorRetentionGap
            self.carryWindow = carryWindow
            self.carryRadius = carryRadius
            self.maxFrameGap = maxFrameGap
            self.stickyCountGrace = stickyCountGrace
            self.preFullDragThreshold = preFullDragThreshold
            self.velocityStaleTimeout = velocityStaleTimeout
        }
    }

    private struct Track: Equatable, Sendable {
        var id: Int32
        var anchorX: Double
        var anchorY: Double
        var lastX: Double
        var lastY: Double
        var landedAt: Double
        var lastSeen: Double
        var reachedSolidTouch: Bool
        var preFullCountMaxTravel: Double
    }

    public let policy: Policy
    public private(set) var isClaimed: Bool = false

    private var tracks: [Track] = []
    private var isSwipingOpen: Bool = false
    private var isSwipingExpose: Bool = false
    private var suppressedHorizontal: Bool = false
    private var suppressedMidDrag: Bool = false
    private var dismissFiredThisRound: Bool = false
    private var roundTerminated: Bool = false
    private var nonRequiredSince: Double?
    private var stickyMismatchSince: Double?

    private var lastFrameTime: Double?
    private var lastProgress: Double = 0
    private var lastMotionTime: Double?
    private var lastMedianDy: Double = 0
    /// 有符号平滑竖直速度（正 = 上滑，负 = 下滑）。
    private var signedSmoothedVy: Double = 0
    private var velocitySampleCount: Int = 0

    public init(policy: Policy = Policy()) {
        self.policy = policy
    }

    public mutating func reset() {
        isClaimed = false
        tracks.removeAll(keepingCapacity: true)
        isSwipingOpen = false
        isSwipingExpose = false
        suppressedHorizontal = false
        suppressedMidDrag = false
        dismissFiredThisRound = false
        roundTerminated = false
        nonRequiredSince = nil
        stickyMismatchSince = nil
        lastFrameTime = nil
        lastProgress = 0
        lastMotionTime = nil
        lastMedianDy = 0
        signedSmoothedVy = 0
        velocitySampleCount = 0
    }

    /// 仅清空锚点与速度采样，绝不清除本轮级屏蔽位（`suppressedHorizontal` / `dismissFiredThisRound` /
    /// `roundTerminated` / `suppressedMidDrag`），也不会让 `isClaimed` 处于失步脏状态。
    private mutating func resetIdleTracking() {
        tracks.removeAll(keepingCapacity: true)
        lastMotionTime = nil
        lastMedianDy = 0
        signedSmoothedVy = 0
        velocitySampleCount = 0
    }

    public mutating func feed(
        contacts: [TapRound.Contact],
        time: Double,
        requiredFingers: Int,
        stageVisible: Bool
    ) -> StageSwipeEvent {
        feed(
            contacts: contacts,
            time: time,
            requiredFingers: requiredFingers,
            overlayMode: stageVisible ? .workbench : .none,
            allowSwipeUp: true,
            allowSwipeDown: false
        )
    }

    public mutating func feed(
        contacts: [TapRound.Contact],
        time: Double,
        requiredFingers: Int,
        overlayMode: StageOverlayMode,
        allowSwipeUp: Bool = true,
        allowSwipeDown: Bool = false
    ) -> StageSwipeEvent {
        // 丢抬手帧或时钟回退自愈，防止状态机永久卡死。
        if let prevTime = lastFrameTime, (time - prevTime > policy.staleTimeout || time < prevTime) {
            reset()
        }
        let isLargeGap = lastFrameTime.map { time - $0 > policy.maxFrameGap } ?? false
        lastFrameTime = time

        // 两级掌缘 + 幽灵底噪过滤：
        // 1) 剔除离板触点、幽灵底噪（size <= minContactSize）和明确掌缘（majorAxis >= palmMajorAxis || size >= maxContactSize）。
        let nonGhostNonPalm = contacts.filter {
            $0.state >= 1 && $0.state <= 4
                && $0.size > policy.minContactSize
                && $0.size < policy.maxContactSize
                && $0.majorAxis < policy.palmMajorAxis
        }
        // 2) 分离干净手指与边界扁平触点（14.5 <= majorAxis < 22.0）。
        let active = nonGhostNonPalm.filter { $0.majorAxis < policy.maxMajorAxis }
        let hasBorderlineContact = active.count != nonGhostNonPalm.count

        if active.isEmpty {
            if isSwipingOpen || isSwipingExpose {
                return finishSticky(at: time, markRoundTerminated: false)
            }
            reset()
            return .none
        }

        let isSticky = isSwipingOpen || isSwipingExpose

        // 空闲态遇到 > maxFrameGap 的丢帧断层：清掉旧锚点与速度，保留轮级屏蔽位，防断层跳变误触发。
        if isLargeGap && !isSticky {
            resetIdleTracking()
            nonRequiredSince = nil
        }

        let activeTracks: [Track]
        if isSticky {
            if active.count != requiredFingers {
                // 仍按 carry 窗口保留失联轨迹（避免单帧闪断回来后锚点重置）。
                _ = matchAndUpdateTracks(active: active, time: time, isSticky: true)
                if let since = stickyMismatchSince {
                    if time - since >= policy.stickyCountGrace {
                        return finishSticky(at: time, markRoundTerminated: true)
                    }
                } else {
                    stickyMismatchSince = time
                }
                return .none
            }
            stickyMismatchSince = nil
            activeTracks = matchAndUpdateTracks(active: active, time: time, isSticky: true)
        } else {
            // 空闲态：从 >= 2 指开始建轨（避免快速 4 指轻甩时小指晚 15–30ms 落板丢失前三指前半程位移）。
            let matchedIdleTracks: [Track]
            if active.count >= 2 {
                matchedIdleTracks = matchAndUpdateTracks(active: active, time: time, isSticky: false)
                if active.count < requiredFingers {
                    for idx in tracks.indices where tracks[idx].reachedSolidTouch {
                        let travel = hypot(tracks[idx].lastX - tracks[idx].anchorX, tracks[idx].lastY - tracks[idx].anchorY)
                        if travel >= policy.preFullDragThreshold {
                            suppressedMidDrag = true
                        }
                        if travel > tracks[idx].preFullCountMaxTravel {
                            tracks[idx].preFullCountMaxTravel = travel
                        }
                    }
                }
            } else {
                tracks.removeAll(keepingCapacity: true)
                matchedIdleTracks = []
            }

            if active.count != requiredFingers {
                if let since = nonRequiredSince {
                    if time - since >= policy.anchorRetentionGap {
                        resetIdleTracking()
                    }
                } else {
                    nonRequiredSince = time
                }
                return .none
            }
            nonRequiredSince = nil
            activeTracks = matchedIdleTracks
        }

        guard activeTracks.count == requiredFingers else {
            return .none
        }

        // 一旦进入粘滞态，即便主线程首帧开窗把 overlayMode 翻转为对应形态，也必须留在粘滞分支直至抬手/收口。
        if isSwipingOpen || isSwipingExpose {
            var dys: [Double] = []
            dys.reserveCapacity(active.count)
            for (contact, track) in zip(active, activeTracks) {
                dys.append(contact.normalized.y - track.anchorY)
            }
            let medianDy = Self.median(dys)
            if isLargeGap {
                lastMedianDy = medianDy
                lastMotionTime = time
                signedSmoothedVy = 0
                velocitySampleCount = 0
            } else {
                updateVelocity(medianDy: medianDy, time: time)
            }
            if isSwipingOpen {
                let progress = Self.clamp((medianDy - policy.activationDy) / policy.fullSpanDy, min: 0, max: 1)
                lastProgress = progress
                return .interactiveProgress(progress)
            } else {
                let downDy = -medianDy
                let progress = Self.clamp((downDy - policy.activationDy) / policy.fullSpanDy, min: 0, max: 1)
                lastProgress = progress
                return .interactiveExposeProgress(progress)
            }
        }

        guard !suppressedHorizontal, !dismissFiredThisRound, !roundTerminated, !suppressedMidDrag else {
            return .none
        }

        // 满指落齐前已有手指拖拽 >= preFullDragThreshold ⇒ 屏蔽本轮（防 3 指拖拽中蹭下第 4 指误触发）。
        if activeTracks.contains(where: { $0.preFullCountMaxTravel >= policy.preFullDragThreshold }) {
            suppressedMidDrag = true
            return .none
        }

        // 3 指模式遇到边界扁平触点（14.5 <= majorAxis < 22.0）：阻止「4 指中有 1 指偏平」退化为 3 指触发。
        if requiredFingers == 3 && hasBorderlineContact {
            return .none
        }

        // 实体触控确认：所有目标指必须至少达到过 state >= 3（已在转换时刷新锚点，避免锁定悬空噪声坐标）。
        guard activeTracks.allSatisfy(\.reachedSolidTouch) else {
            return .none
        }

        var dxs: [Double] = []
        var dys: [Double] = []
        dxs.reserveCapacity(active.count)
        dys.reserveCapacity(active.count)

        for (contact, track) in zip(active, activeTracks) {
            dxs.append(contact.normalized.x - track.anchorX)
            dys.append(contact.normalized.y - track.anchorY)
        }

        let medianDx = Self.median(dxs)
        let medianDy = Self.median(dys)
        let medianAbsDx = Self.median(dxs.map(abs))
        let dxSpread = (dxs.max() ?? 0) - (dxs.min() ?? 0)

        // 横向位移先突破阈值 ⇒ 本轮彻底屏蔽（让给切 Space），覆盖所有空闲态模式。
        if abs(medianDx) >= 0.035 && abs(medianDx) > abs(medianDy) {
            suppressedHorizontal = true
            return .none
        }

        switch overlayMode {
        case .none:
            if allowSwipeUp,
               medianDy >= policy.activationDy,
               isVerticallyDominant(medianDx: medianDx, medianAbsDx: medianAbsDx, dxSpread: dxSpread, medianDy: medianDy),
               allFingersMovingTogether(dys, medianDy: medianDy, directionSign: 1.0) {
                isSwipingOpen = true
                isClaimed = true
                updateVelocity(medianDy: medianDy, time: time)
                let progress = Self.clamp((medianDy - policy.activationDy) / policy.fullSpanDy, min: 0, max: 1)
                lastProgress = progress
                return .interactiveProgress(progress)
            }

            if allowSwipeDown,
               medianDy <= -policy.activationDy,
               isVerticallyDominant(medianDx: medianDx, medianAbsDx: medianAbsDx, dxSpread: dxSpread, medianDy: medianDy),
               allFingersMovingTogether(dys, medianDy: medianDy, directionSign: -1.0) {
                isSwipingExpose = true
                isClaimed = true
                let downDy = -medianDy
                updateVelocity(medianDy: medianDy, time: time)
                let progress = Self.clamp((downDy - policy.activationDy) / policy.fullSpanDy, min: 0, max: 1)
                lastProgress = progress
                return .interactiveExposeProgress(progress)
            }

            // 记录起手前的速度样本，让真实高速轻甩在跨过 activationDy 那一拍即可平滑累积初速度。
            updateVelocity(medianDy: medianDy, time: time)
            return .none

        case .workbench:
            guard medianDy <= policy.dismissDy,
                  isVerticallyDominant(medianDx: medianDx, medianAbsDx: medianAbsDx, dxSpread: dxSpread, medianDy: medianDy),
                  allFingersMovingTogether(dys, medianDy: medianDy, directionSign: -1.0) else {
                return .none
            }
            isClaimed = true
            dismissFiredThisRound = true
            return .commitDismiss

        case .appExpose:
            guard medianDy >= -policy.dismissDy,
                  isVerticallyDominant(medianDx: medianDx, medianAbsDx: medianAbsDx, dxSpread: dxSpread, medianDy: medianDy),
                  allFingersMovingTogether(dys, medianDy: medianDy, directionSign: 1.0) else {
                return .none
            }
            isClaimed = true
            dismissFiredThisRound = true
            return .commitDismiss
        }
    }

    /// 移植 `TapRound` 的「同 ID 优先 + 升序空间门禁 carry」匹配策略；
    /// 空闲态每帧剪枝所有缺席触点（防停靠指陈年锚点），粘滞态按 `carryWindow` 容忍单帧闪断。
    private mutating func matchAndUpdateTracks(
        active: [TapRound.Contact],
        time: Double,
        isSticky: Bool
    ) -> [Track] {
        var claimedTracks = Set<Int>()
        var matchedTrackForActive = [Int?](repeating: nil, count: active.count)

        // ① 同 ID 优先认领。
        for (ci, contact) in active.enumerated() {
            if let ti = tracks.indices.first(where: { !claimedTracks.contains($0) && tracks[$0].id == contact.id }) {
                claimedTracks.insert(ti)
                matchedTrackForActive[ci] = ti
            }
        }

        // ② 剩余触点与剩余在 carryWindow 内的轨迹按 ID 升序一一配对，距离仅作门禁。
        let unmatchedContactIndices = active.indices
            .filter { matchedTrackForActive[$0] == nil }
            .sorted { active[$0].id < active[$1].id }
        let eligibleTrackIndices = tracks.indices
            .filter { !claimedTracks.contains($0) && time - tracks[$0].lastSeen <= policy.carryWindow }
            .sorted { tracks[$0].id < tracks[$1].id }

        for (ci, ti) in zip(unmatchedContactIndices, eligibleTrackIndices) {
            let contact = active[ci]
            let dist = hypot(contact.normalized.x - tracks[ti].lastX, contact.normalized.y - tracks[ti].lastY)
            guard dist <= policy.carryRadius else { continue }
            claimedTracks.insert(ti)
            matchedTrackForActive[ci] = ti
        }

        // ③ 原地更新已匹配轨迹或新建轨迹，同步收集与 `active` 严格对齐的快照。
        var keptIndices = Set<Int>()
        var result: [Track] = []
        result.reserveCapacity(active.count)

        for (ci, contact) in active.enumerated() {
            let ti: Int
            if let existing = matchedTrackForActive[ci] {
                ti = existing
                tracks[ti].id = contact.id
                tracks[ti].lastX = contact.normalized.x
                tracks[ti].lastY = contact.normalized.y
                tracks[ti].lastSeen = time
                // 空闲态首次从 state 1/2 转为实体触控（state >= 3）时刷新锚点，丢弃悬空轻擦噪声位移。
                if !isSticky && !tracks[ti].reachedSolidTouch && contact.state >= 3 {
                    tracks[ti].reachedSolidTouch = true
                    tracks[ti].anchorX = contact.normalized.x
                    tracks[ti].anchorY = contact.normalized.y
                    tracks[ti].preFullCountMaxTravel = 0
                }
            } else {
                let newTrack = Track(
                    id: contact.id,
                    anchorX: contact.normalized.x,
                    anchorY: contact.normalized.y,
                    lastX: contact.normalized.x,
                    lastY: contact.normalized.y,
                    landedAt: time,
                    lastSeen: time,
                    reachedSolidTouch: contact.state >= 3,
                    preFullCountMaxTravel: 0
                )
                tracks.append(newTrack)
                ti = tracks.count - 1
            }
            keptIndices.insert(ti)
            result.append(tracks[ti])
        }

        // ④ 剪枝：空闲态每帧丢弃所有本帧未出现的轨迹；粘滞态仅保留 carryWindow 内的轨迹防闪断丢锚。
        var nextTracks: [Track] = []
        nextTracks.reserveCapacity(tracks.count)
        for idx in tracks.indices {
            if keptIndices.contains(idx) || (isSticky && time - tracks[idx].lastSeen <= policy.carryWindow) {
                nextTracks.append(tracks[idx])
            }
        }
        tracks = nextTracks
        return result
    }

    private mutating func finishSticky(at time: Double, markRoundTerminated: Bool) -> StageSwipeEvent {
        let verdict: StageSwipeEvent
        if isSwipingOpen {
            verdict = shouldCommitOpen(at: time, directionSign: 1.0) ? .commitOpen : .cancelOpen
        } else {
            verdict = shouldCommitOpen(at: time, directionSign: -1.0) ? .commitOpenExpose : .cancelOpenExpose
        }

        if markRoundTerminated {
            isClaimed = false
            tracks.removeAll(keepingCapacity: true)
            isSwipingOpen = false
            isSwipingExpose = false
            roundTerminated = true
            nonRequiredSince = nil
            stickyMismatchSince = nil
            lastProgress = 0
            lastMotionTime = nil
            lastMedianDy = 0
            signedSmoothedVy = 0
            velocitySampleCount = 0
        } else {
            reset()
        }
        return verdict
    }

    /// 竖直主导判定：同时约束 `medianAbsDx` 与横向张开跨度 `dxSpread`，拦住对称张开/捏合/扭腕。
    private func isVerticallyDominant(
        medianDx: Double,
        medianAbsDx: Double,
        dxSpread: Double,
        medianDy: Double
    ) -> Bool {
        let absDy = abs(medianDy)
        guard absDy >= policy.verticalDominanceRatio * max(abs(medianDx), medianAbsDx) else {
            return false
        }
        return dxSpread <= max(0.045, absDy * 1.15)
    }

    /// 要求全部 `requiredFingers` 根手指同向同步推进，杜绝「1 指静搭在板 + 3 指滑动」被 4 指中位数吞掉而误触发。
    private func allFingersMovingTogether(_ dys: [Double], medianDy: Double, directionSign: Double) -> Bool {
        let floor = max(policy.minFingerTravel, abs(medianDy) * policy.minFingerRatio)
        return dys.allSatisfy { $0 * directionSign >= floor }
    }

    private func shouldCommitOpen(at time: Double, directionSign: Double) -> Bool {
        if lastProgress >= policy.commitProgress {
            return true
        }
        guard velocitySampleCount >= 2,
              let lastTime = lastMotionTime,
              time - lastTime <= policy.velocityStaleTimeout else {
            return false
        }
        return signedSmoothedVy * directionSign >= policy.commitVelocity
    }

    private mutating func updateVelocity(medianDy: Double, time: Double) {
        if let prevTime = lastMotionTime {
            let dt = time - prevTime
            // 忽略 < 5ms 的合并帧尖刺，保留上一有效基准等下一帧累计完整 dt。
            if dt >= 0.005 {
                let instVy = (medianDy - lastMedianDy) / dt
                if velocitySampleCount > 0 {
                    signedSmoothedVy = 0.4 * instVy + 0.6 * signedSmoothedVy
                } else {
                    signedSmoothedVy = instVy
                }
                velocitySampleCount += 1
                lastMedianDy = medianDy
                lastMotionTime = time
            }
        } else {
            lastMedianDy = medianDy
            lastMotionTime = time
        }
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) * 0.5
        }
        return sorted[mid]
    }

    private static func clamp(_ value: Double, min lo: Double, max hi: Double) -> Double {
        Swift.min(hi, Swift.max(lo, value))
    }
}
