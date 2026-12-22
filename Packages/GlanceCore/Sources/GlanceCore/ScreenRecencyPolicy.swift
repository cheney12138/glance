import Foundation

/// 按屏最近使用（MRU）探测与补录的纯核决策状态机。
///
/// 解决「激活先于开窗 / 菜单栏浮窗先激活后开设置窗」导致 `ScreenRecency` 丢录、
/// 以及多屏应用因指针位置或后台 AX 噪声引发跨屏污染的问题。
public enum ScreenRecencyPolicy {

    /// 激活瞬间未见 layer-0 窗时挂出的渐进式补探延迟（秒）。
    public static let delayedProbeDelays: [TimeInterval] = [0.05, 0.15, 0.35, 0.70]

    /// 同一前台应用连续 AX 窗口通知的合并防抖窗口（秒）。
    public static let axCoalesceDelay: TimeInterval = 0.06

    public struct ActivationState: Equatable, Sendable {
        public var generation: UInt64
        public var pid: Int32
        public var recordedScreen: String?

        public init(generation: UInt64 = 0, pid: Int32 = 0, recordedScreen: String? = nil) {
            self.generation = generation
            self.pid = pid
            self.recordedScreen = recordedScreen
        }
    }

    public enum ProbeTrigger: Equatable, Sendable {
        case immediateActivation
        case delayedRetry
        case frontmostWindowChanged
    }

    public enum ResolutionAction: Equatable, Sendable {
        case ignore
        case scheduleDelayedProbes
        case record(screenName: String, isDelayedWindowAppearance: Bool)
    }

    /// 推进激活代次并重置当前激活的落账屏。
    @discardableResult
    public static func beginActivation(pid: Int32, state: inout ActivationState) -> UInt64 {
        state.generation &+= 1
        state.pid = pid
        state.recordedScreen = nil
        return state.generation
    }

    /// 同步显式落账（面板/Dock 切换、双击 ⌥、送窗、关窗回焦等），防止旧代次补探反超覆盖。
    public static func markExplicitRecord(pid: Int32, screenName: String, state: inout ActivationState) {
        if state.pid != pid {
            state.generation &+= 1
            state.pid = pid
        }
        state.recordedScreen = screenName
    }

    /// 根据当前探测事实裁决本次按屏 MRU 行为。
    public static func resolveProbe(
        trigger: ProbeTrigger,
        generation: UInt64,
        pid: Int32,
        frontWindowScreen: String?,
        ownedScreens: [String],
        pointerScreen: String?,
        state: inout ActivationState
    ) -> ResolutionAction {
        guard state.generation == generation, state.pid == pid else {
            return .ignore
        }
        if trigger == .delayedRetry, state.recordedScreen != nil {
            return .ignore
        }
        guard let frontWindowScreen else {
            return trigger == .immediateActivation ? .scheduleDelayedProbes : .ignore
        }

        let targetScreen: String
        if state.recordedScreen == nil {
            // 首次落账（激活当下、延迟补探或弹窗后首次开出普通窗）：多屏有窗时优先指针所在屏
            if ownedScreens.count > 1,
               let pointerScreen,
               ownedScreens.contains(pointerScreen) {
                targetScreen = pointerScreen
            } else {
                targetScreen = frontWindowScreen
            }
        } else {
            // 已落账后再收到 AX 前窗变化：只认实际最前窗所在屏，绝不因指针飘到别屏把后台噪声记过去
            if frontWindowScreen == state.recordedScreen {
                return .ignore
            }
            targetScreen = frontWindowScreen
        }

        let wasUnrecorded = (state.recordedScreen == nil)
        state.recordedScreen = targetScreen
        let isDelayedAppearance = wasUnrecorded && trigger != .immediateActivation
        return .record(screenName: targetScreen, isDelayedWindowAppearance: isDelayedAppearance)
    }

    /// `WindowEnumerator.orderByMRU` 枚举兜底：判断当前前台应用是否应在本屏补录至首位。
    public static func shouldBackfillFrontmost(
        pid: Int32,
        screenName: String,
        currentRank: Int?,
        state: ActivationState
    ) -> Bool {
        if currentRank == 0 {
            return false
        }
        if state.pid == pid {
            if let recorded = state.recordedScreen {
                return recorded == screenName
            }
            return true
        }
        return currentRank == nil
    }
}
