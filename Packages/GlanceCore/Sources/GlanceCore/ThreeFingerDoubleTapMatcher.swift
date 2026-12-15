/// 「三指双击快切」纯逻辑状态机（无 AppKit / SwiftUI 依赖，可直接在 `GlanceCore` 中单测）。
///
/// 语义约定：
/// - 第 1 次三指轻点照常以 `.fireSingleTap` 唤起面板（零额外等待延迟），并登记为挂起首击。
/// - 若在 `[minInterval, maxInterval]` 窗内由同一触控板再次三指轻点且当前会话允许确认，
///   则判定为 `.fireDoubleTapConfirm(interval:)`，由上层直接确认切走。
/// - 低于 `minInterval` 的高频回弹被 `.debounced` 吞掉，同时**保留** `pendingFirstTap`，避免单次硬件回弹破坏双击；
///   超出 `maxInterval`、切到四指、会话已改选/关闭或显式取消时清空挂起状态。
public struct ThreeFingerDoubleTapMatcher: Equatable {
    public struct Policy: Equatable {
        /// 过滤硬件回弹的最短间隔（秒）；小于该值视为同一次点按的抖动。
        public var minInterval: Double
        /// 认定为同一组双击的最大间隔（秒）。
        public var maxInterval: Double
        /// 普通单击之后再次单击/四指的冷却时间（秒）。
        public var singleTapCooldown: Double
        /// 完成一次双击确认之后再次触发的冷却时间（秒）。
        public var postDoubleTapCooldown: Double

        public init(
            minInterval: Double = 0.09,
            maxInterval: Double = 0.42,
            singleTapCooldown: Double = 0.35,
            postDoubleTapCooldown: Double = 0.35
        ) {
            self.minInterval = minInterval
            self.maxInterval = maxInterval
            self.singleTapCooldown = singleTapCooldown
            self.postDoubleTapCooldown = postDoubleTapCooldown
        }

        public static let standard = Policy()
    }

    public enum Decision: Equatable {
        case fireSingleTap
        case fireDoubleTapConfirm(interval: Double)
        case debounced(sinceLast: Double)
    }

    private struct PendingTap: Equatable {
        var time: Double
        var deviceKey: UInt64
    }

    public var policy: Policy

    private var lastActionAt: Double = 0
    private var lastActionWasDoubleTap: Bool = false
    private var pendingFirstTap: PendingTap? = nil

    public init(policy: Policy = .standard) {
        self.policy = policy
    }

    public var hasPendingFirstTap: Bool {
        pendingFirstTap != nil
    }

    /// 裁决一次三指轻点事件：唤起单击、确认双击快切或防抖抑制。
    public mutating func handleThreeFingerTap(
        at now: Double,
        deviceKey: UInt64,
        doubleTapEnabled: Bool,
        canConfirmPendingSession: Bool
    ) -> Decision {
        if doubleTapEnabled && canConfirmPendingSession,
           let pending = pendingFirstTap,
           pending.deviceKey == deviceKey {
            let dt = now - pending.time
            if dt < policy.minInterval {
                return .debounced(sinceLast: max(dt, 0))
            }
            if dt <= policy.maxInterval {
                pendingFirstTap = nil
                lastActionAt = now
                lastActionWasDoubleTap = true
                return .fireDoubleTapConfirm(interval: dt)
            }
            pendingFirstTap = nil
        }

        if !doubleTapEnabled || !canConfirmPendingSession {
            pendingFirstTap = nil
        }

        let cooldown = lastActionWasDoubleTap ? policy.postDoubleTapCooldown : policy.singleTapCooldown
        if lastActionAt > 0 && now - lastActionAt <= cooldown {
            return .debounced(sinceLast: max(now - lastActionAt, 0))
        }

        lastActionAt = now
        lastActionWasDoubleTap = false
        pendingFirstTap = doubleTapEnabled ? PendingTap(time: now, deviceKey: deviceKey) : nil
        return .fireSingleTap
    }

    /// 裁决一次四指轻点事件：立即清空挂起的三指首击并受冷却时间约束。
    public mutating func handleFourFingerTap(at now: Double) -> Bool {
        pendingFirstTap = nil

        let cooldown = lastActionWasDoubleTap ? policy.postDoubleTapCooldown : policy.singleTapCooldown
        if lastActionAt > 0 && now - lastActionAt <= cooldown {
            return false
        }

        lastActionAt = now
        lastActionWasDoubleTap = false
        return true
    }

    /// 显式取消当前挂起的三指首击。
    public mutating func cancelPending() {
        pendingFirstTap = nil
    }
}
