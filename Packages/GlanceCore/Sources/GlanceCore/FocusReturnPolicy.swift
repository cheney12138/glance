import Foundation

/// 窗口关闭自动切焦（`FocusReturnOnWindowClose`）的纯领域状态机与判别规则。
///
/// 集中解决 Chrome 等应用退出原生全屏时反复误切焦的 5 个叠加根因：
/// 1. 切 Space 时将已确认窗口继承到 `transitionCandidateWIDs`，首拍 AX 兜底返回空集合时不误取消补探针；
/// 2. 通过 `filterTrustedOnScreenWIDs` 过滤 AX 不认的全屏临时覆层窗，避免快路径把它当成唯一在屏窗；
/// 3. 被拦截/忽略的探针（含 `hasReturnTarget == false`、弹窗、Space 保护期、鼠标按下等）绝不提前清空追踪状态；
/// 4. 全屏态及退出全屏保护期内拉长防抖并强制走一次二次确认，避开刘海屏全屏退出动画窗口期；
/// 5. 快路径只并入、不缩窄 `knownRealWIDs`，防止临时窗挤掉主窗缓存。
public enum FocusReturnPolicy {
    public static let axDebounceInterval: TimeInterval = 0.02
    public static let inputDebounceInterval: TimeInterval = 0.09
    public static let fullscreenSettleInterval: TimeInterval = 1.15
    public static let fullscreenReconfirmInterval: TimeInterval = 0.45
    public static let recentFullscreenGraceSeconds: TimeInterval = 3.0
    public static let spaceChangeGraceSeconds: TimeInterval = 1.0
    public static let restoreCooldownSeconds: TimeInterval = 0.45

    public struct TrackingState: Equatable, Sendable {
        public var hadVisibleWindow: Bool
        public var hadFullscreenWindow: Bool
        public var knownRealWIDs: Set<UInt32>
        public var transitionCandidateWIDs: Set<UInt32>
        public var lastFullscreenSeenAt: TimeInterval
        public var pendingFullscreenReconfirm: Bool

        public init(
            hadVisibleWindow: Bool = false,
            hadFullscreenWindow: Bool = false,
            knownRealWIDs: Set<UInt32> = [],
            transitionCandidateWIDs: Set<UInt32> = [],
            lastFullscreenSeenAt: TimeInterval = 0,
            pendingFullscreenReconfirm: Bool = false
        ) {
            self.hadVisibleWindow = hadVisibleWindow
            self.hadFullscreenWindow = hadFullscreenWindow
            self.knownRealWIDs = knownRealWIDs
            self.transitionCandidateWIDs = transitionCandidateWIDs
            self.lastFullscreenSeenAt = lastFullscreenSeenAt
            self.pendingFullscreenReconfirm = pendingFullscreenReconfirm
        }

        public var liveSpaceCandidateWIDs: Set<UInt32> {
            knownRealWIDs.union(transitionCandidateWIDs)
        }
    }

    public enum TriggerKind: Equatable, Sendable {
        case axNotification
        case userInput
    }

    public struct ProbeFacts: Equatable, Sendable {
        public let hasVisibleNormalWindow: Bool
        public let hasFullscreenEvidence: Bool
        public let verifiedRealWIDs: Set<UInt32>
        public let isFastPath: Bool
        public let hasPopupOrModal: Bool

        public init(
            hasVisibleNormalWindow: Bool,
            hasFullscreenEvidence: Bool,
            verifiedRealWIDs: Set<UInt32>,
            isFastPath: Bool,
            hasPopupOrModal: Bool
        ) {
            self.hasVisibleNormalWindow = hasVisibleNormalWindow
            self.hasFullscreenEvidence = hasFullscreenEvidence
            self.verifiedRealWIDs = verifiedRealWIDs
            self.isFastPath = isFastPath
            self.hasPopupOrModal = hasPopupOrModal
        }
    }

    public enum ProbeAction: Equatable, Sendable {
        case keepCurrent(cancelActivationProbes: Bool)
        case ignore
        case scheduleFullscreenReconfirm(delay: TimeInterval)
        case returnFocus
    }

    public static func filterTrustedOnScreenWIDs(
        cgNormalWIDs: Set<UInt32>,
        axRealWIDs: Set<UInt32>,
        axGhosts: Set<UInt32>,
        axMinimized: Set<UInt32>,
        axAvailable: Bool
    ) -> Set<UInt32> {
        guard !cgNormalWIDs.isEmpty else { return [] }
        guard axAvailable else { return cgNormalWIDs }

        let withoutExcluded = cgNormalWIDs
            .subtracting(axGhosts)
            .subtracting(axMinimized)

        if !axRealWIDs.isEmpty {
            return withoutExcluded.intersection(axRealWIDs)
        }
        return withoutExcluded
    }

    public static func isFullscreenProtected(
        state: TrackingState,
        activeSpaceIsFullscreen: Bool,
        now: TimeInterval
    ) -> Bool {
        if state.hadFullscreenWindow || activeSpaceIsFullscreen {
            return true
        }
        if state.lastFullscreenSeenAt > 0,
           (now - state.lastFullscreenSeenAt) < recentFullscreenGraceSeconds {
            return true
        }
        return false
    }

    public static func disappearanceDelay(
        for trigger: TriggerKind,
        state: TrackingState,
        activeSpaceIsFullscreen: Bool,
        now: TimeInterval
    ) -> TimeInterval {
        if isFullscreenProtected(
            state: state,
            activeSpaceIsFullscreen: activeSpaceIsFullscreen,
            now: now
        ) {
            return fullscreenSettleInterval
        }
        switch trigger {
        case .axNotification:
            return axDebounceInterval
        case .userInput:
            return inputDebounceInterval
        }
    }

    public static func applySpaceChanged(
        state: inout TrackingState,
        now: TimeInterval
    ) {
        if state.hadFullscreenWindow {
            state.lastFullscreenSeenAt = max(state.lastFullscreenSeenAt, now)
        }
        let inherited = state.knownRealWIDs.union(state.transitionCandidateWIDs)
        state.hadVisibleWindow = false
        state.hadFullscreenWindow = false
        state.knownRealWIDs.removeAll()
        state.pendingFullscreenReconfirm = false
        state.transitionCandidateWIDs = inherited
    }

    public static func shouldSkipActivationProbe(
        state: TrackingState,
        refreshFullscreenAfterVisible: Bool
    ) -> Bool {
        guard state.hadVisibleWindow, !state.knownRealWIDs.isEmpty else {
            return false
        }
        if refreshFullscreenAfterVisible && !state.hadFullscreenWindow {
            return false
        }
        return true
    }

    public static func reduceProbe(
        state: inout TrackingState,
        facts: ProbeFacts,
        allowReturnFocus: Bool,
        hasReturnTarget: Bool,
        isInteractionBusy: Bool,
        mouseButtonsPressed: Bool,
        activeSpaceIsFullscreen: Bool,
        now: TimeInterval,
        lastSpaceChangeAt: TimeInterval,
        lastRestoreAt: TimeInterval,
        refreshFullscreenAfterVisible: Bool
    ) -> ProbeAction {
        if facts.hasVisibleNormalWindow {
            state.pendingFullscreenReconfirm = false
            let isFS = facts.hasFullscreenEvidence || activeSpaceIsFullscreen
            state.hadFullscreenWindow = isFS
            if isFS {
                state.lastFullscreenSeenAt = max(state.lastFullscreenSeenAt, now)
            }
            if !facts.verifiedRealWIDs.isEmpty {
                if facts.isFastPath {
                    state.knownRealWIDs.formUnion(facts.verifiedRealWIDs)
                } else {
                    state.knownRealWIDs = facts.verifiedRealWIDs
                    state.transitionCandidateWIDs.removeAll()
                }
            }
            state.hadVisibleWindow = true
            let cancelProbes = shouldSkipActivationProbe(
                state: state,
                refreshFullscreenAfterVisible: refreshFullscreenAfterVisible
            )
            return .keepCurrent(cancelActivationProbes: cancelProbes)
        }

        if !allowReturnFocus
            || !state.hadVisibleWindow
            || !hasReturnTarget
            || facts.hasPopupOrModal
            || isInteractionBusy
            || mouseButtonsPressed {
            return .ignore
        }

        if lastSpaceChangeAt > 0, (now - lastSpaceChangeAt) < spaceChangeGraceSeconds {
            return .ignore
        }

        if lastRestoreAt > 0, (now - lastRestoreAt) < restoreCooldownSeconds {
            return .ignore
        }

        if isFullscreenProtected(
            state: state,
            activeSpaceIsFullscreen: activeSpaceIsFullscreen,
            now: now
        ) && !state.pendingFullscreenReconfirm {
            state.pendingFullscreenReconfirm = true
            return .scheduleFullscreenReconfirm(delay: fullscreenReconfirmInterval)
        }

        state.hadVisibleWindow = false
        state.hadFullscreenWindow = false
        state.knownRealWIDs.removeAll()
        state.transitionCandidateWIDs.removeAll()
        state.pendingFullscreenReconfirm = false
        return .returnFocus
    }
}
