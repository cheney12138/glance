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

        public init(
            activationDy: Double = 0.035,
            fullSpanDy: Double = 0.16,
            commitProgress: Double = 0.42,
            commitVelocity: Double = 0.65,
            dismissDy: Double = -0.055,
            verticalDominanceRatio: Double = 1.5,
            staleTimeout: Double = 1.2
        ) {
            self.activationDy = activationDy
            self.fullSpanDy = fullSpanDy
            self.commitProgress = commitProgress
            self.commitVelocity = commitVelocity
            self.dismissDy = dismissDy
            self.verticalDominanceRatio = verticalDominanceRatio
            self.staleTimeout = staleTimeout
        }
    }

    public let policy: Policy
    public private(set) var isClaimed: Bool = false

    private var anchors: [Int32: (x: Double, y: Double)] = [:]
    private var isSwipingOpen: Bool = false
    private var isSwipingExpose: Bool = false
    private var suppressedHorizontal: Bool = false
    private var dismissFiredThisRound: Bool = false

    private var lastFrameTime: Double?
    private var lastProgress: Double = 0
    private var lastMotionTime: Double?
    private var lastMedianDy: Double = 0
    private var smoothedVy: Double = 0
    private var hasVelocitySample: Bool = false

    public init(policy: Policy = Policy()) {
        self.policy = policy
    }

    public mutating func reset() {
        isClaimed = false
        anchors.removeAll(keepingCapacity: true)
        isSwipingOpen = false
        isSwipingExpose = false
        suppressedHorizontal = false
        dismissFiredThisRound = false
        lastFrameTime = nil
        lastProgress = 0
        lastMotionTime = nil
        lastMedianDy = 0
        smoothedVy = 0
        hasVelocitySample = false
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
        lastFrameTime = time

        // 仅保留在板（state 1–4）且非掌缘的活跃手指。
        let active = contacts.filter {
            $0.state >= 1 && $0.state <= 4 && $0.majorAxis < 22 && $0.size < 4.5
        }

        if active.isEmpty {
            if isSwipingOpen {
                let verdict: StageSwipeEvent = shouldCommitOpen() ? .commitOpen : .cancelOpen
                reset()
                return verdict
            }
            if isSwipingExpose {
                let verdict: StageSwipeEvent = shouldCommitOpen() ? .commitOpenExpose : .cancelOpenExpose
                reset()
                return verdict
            }
            reset()
            return .none
        }

        // 指数量骤降（抬手收尾）或超出目标指型时收口当前跟手态。
        if active.count != requiredFingers {
            if isSwipingOpen {
                let verdict: StageSwipeEvent = shouldCommitOpen() ? .commitOpen : .cancelOpen
                reset()
                return verdict
            }
            if isSwipingExpose {
                let verdict: StageSwipeEvent = shouldCommitOpen() ? .commitOpenExpose : .cancelOpenExpose
                reset()
                return verdict
            }
            // 仍保留当前已知锚点以应对瞬间多一指/少一指抖动，但不启动识别。
            return .none
        }

        // 更新锚点：仅首次见到的触点 id 记录起点。
        let activeIDs = Set(active.map(\.id))
        anchors = anchors.filter { activeIDs.contains($0.key) }
        for contact in active where anchors[contact.id] == nil {
            anchors[contact.id] = (x: contact.normalized.x, y: contact.normalized.y)
        }

        guard !suppressedHorizontal, !dismissFiredThisRound else {
            return .none
        }

        var dxs: [Double] = []
        var dys: [Double] = []
        dxs.reserveCapacity(active.count)
        dys.reserveCapacity(active.count)

        for contact in active {
            guard let anchor = anchors[contact.id] else { continue }
            dxs.append(contact.normalized.x - anchor.x)
            dys.append(contact.normalized.y - anchor.y)
        }

        guard dxs.count == requiredFingers, dys.count == requiredFingers else {
            return .none
        }

        let medianDx = Self.median(dxs)
        let medianDy = Self.median(dys)

        // 一旦本轮已进入跟手状态，即便主线程首帧开窗把 overlayMode 翻转为对应形态，
        // 也必须继续留在粘滞跟手分支直至抬手收口，绝不可落入关闭分支吞掉后续跟手进度。
        if isSwipingOpen {
            updateVelocity(medianDy: medianDy, directionSign: 1.0, time: time)
            let progress = Self.clamp((medianDy - policy.activationDy) / policy.fullSpanDy, min: 0, max: 1)
            lastProgress = progress
            return .interactiveProgress(progress)
        }

        if isSwipingExpose {
            let downDy = -medianDy
            updateVelocity(medianDy: medianDy, directionSign: -1.0, time: time)
            let progress = Self.clamp((downDy - policy.activationDy) / policy.fullSpanDy, min: 0, max: 1)
            lastProgress = progress
            return .interactiveExposeProgress(progress)
        }

        switch overlayMode {
        case .none:
            // 尚未认领前，横向位移先突破阈值 ⇒ 本轮彻底屏蔽（让给切 Space）。
            if abs(medianDx) >= 0.04 && abs(medianDx) > abs(medianDy) {
                suppressedHorizontal = true
                return .none
            }

            if allowSwipeUp,
               medianDy >= policy.activationDy,
               abs(medianDy) >= policy.verticalDominanceRatio * abs(medianDx) {
                isSwipingOpen = true
                isClaimed = true
                updateVelocity(medianDy: medianDy, directionSign: 1.0, time: time)
                let progress = Self.clamp((medianDy - policy.activationDy) / policy.fullSpanDy, min: 0, max: 1)
                lastProgress = progress
                return .interactiveProgress(progress)
            }

            if allowSwipeDown,
               medianDy <= -policy.activationDy,
               abs(medianDy) >= policy.verticalDominanceRatio * abs(medianDx) {
                isSwipingExpose = true
                isClaimed = true
                let downDy = -medianDy
                updateVelocity(medianDy: medianDy, directionSign: -1.0, time: time)
                let progress = Self.clamp((downDy - policy.activationDy) / policy.fullSpanDy, min: 0, max: 1)
                lastProgress = progress
                return .interactiveExposeProgress(progress)
            }

            // 记录起手前的参考样本，确保跨过 activationDy 那一拍即可估出同向初速度。
            lastMedianDy = medianDy
            lastMotionTime = time
            return .none

        case .workbench:
            guard medianDy <= policy.dismissDy,
                  abs(medianDy) >= policy.verticalDominanceRatio * abs(medianDx) else {
                return .none
            }
            isClaimed = true
            dismissFiredThisRound = true
            return .commitDismiss

        case .appExpose:
            guard medianDy >= -policy.dismissDy,
                  abs(medianDy) >= policy.verticalDominanceRatio * abs(medianDx) else {
                return .none
            }
            isClaimed = true
            dismissFiredThisRound = true
            return .commitDismiss
        }
    }

    private func shouldCommitOpen() -> Bool {
        lastProgress >= policy.commitProgress || smoothedVy >= policy.commitVelocity
    }

    private mutating func updateVelocity(medianDy: Double, directionSign: Double, time: Double) {
        if let prevTime = lastMotionTime {
            let dt = time - prevTime
            if dt > 0.001 {
                let instVy = (medianDy - lastMedianDy) * directionSign / dt
                if hasVelocitySample {
                    smoothedVy = 0.4 * instVy + 0.6 * smoothedVy
                } else {
                    smoothedVy = instVy
                    hasVelocitySample = true
                }
            }
        }
        lastMedianDy = medianDy
        lastMotionTime = time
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
