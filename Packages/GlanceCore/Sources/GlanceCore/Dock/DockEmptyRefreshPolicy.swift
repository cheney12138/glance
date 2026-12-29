import Foundation

/// 程序坞条带在后台窗口刷新返回空名单时的裁决结果。
public enum DockEmptyRefreshDecision: Equatable, Sendable {
    /// 确认落地本次名单（含非空名单，或已确认稳定的空名单）。
    case commit
    /// 疑似切桌面（Space 滑动动画 / 触控板多指不松手拖切）导致的瞬时读空：
    /// 保留当前条带与缓存，按给定秒数延迟复检，避免环内闪出「无本屏窗口」。
    case deferAndRecheck(delay: Double)
}

/// 程序坞空名单抗抖策略（纯值规则，零 AppKit 依赖）。
///
/// 病例（2026-12-29 录屏实证 `Snapcut_2026-12-29_14-13-02.mp4`）：
/// 侧边悬停唤出自动隐藏程序坞后不移开指针直接切换桌面（如切入全屏 IDEA Space），
/// 在 macOS Space 滑动动画（~450–650ms）或触控板多指拖切中途，`CGWindowList(.optionOnScreenOnly)`
/// 会出现短暂的零窗空窗期；此时 0.45s 窗口巡检或切桌面通知若立刻把空结果落盘，条带会先缩成
/// 「无本屏窗口」并把空列表写进新鲜缓存，直到下一拍才把目标 Space 的应用刷出来。
public enum DockEmptyRefreshPolicy {
    /// 收到 Space 切换通知或触控板多指切桌面手势信号后的过渡宽限期（秒）。
    /// 高于 `ThreeFingerTap.earlySystemGestureThrottleSeconds`（0.40s），保证触控板不松手拖切全程持续命中宽限。
    public static let spaceTransitionGraceSeconds: Double = 0.50
    /// 过渡宽限期内的快速复检间隔（秒）。
    public static let transitionRecheckDelay: Double = 0.14
    /// 尚未收到 Space 通知、但旧窗仍挂在活 Space 上时的复检间隔（秒）。
    public static let liveSpaceRecheckDelay: Double = 0.18
    /// 未收到显式 Space 通知（如键盘 `⌃←/⌃→` 动画刚开始）时，连续读空达到该次数才确认真为空
    /// （3 × 0.18s ≈ 0.54s，完整覆盖典型 Space 滑动动画）。
    public static let requiredLiveSpaceConfirmations: Int = 3
    /// 过渡宽限期内最多连续延后次数（25 × 0.14s ≈ 3.5s，既兜住长按拖切也保证活性不永久卡死）。
    public static let maxTransitionDeferrals: Int = 25
    /// 刚走出 Space 过渡宽限期后的收口确认次数（确保真正切进空桌面后能及时落地「无本屏窗口」）。
    public static let postTransitionConfirmations: Int = 2
    /// 判定「刚走出 Space 过渡宽限期」的附带尾窗（秒）。
    public static let postTransitionWindowSeconds: Double = 1.0
    /// 切桌面后 `activeSpaceDidChange` 触发可见条带刷新的极短合并延迟（秒，替代常规 0.12s / 0.25s 防抖）。
    public static let spaceChangeFastRefreshDelay: Double = 0.02
    /// 首帧 `open(on:)` 在过渡期内拿到空结果时的最多重试次数（避免刚切桌面贴边唤出立刻闪空）。
    public static let maxOpenEmptyRetries: Int = 2

    /// 裁决可见条带（自动隐藏 / 常驻）在收到一轮后台刷新名单时，是否允许立即落地。
    ///
    /// - Parameters:
    ///   - currentIsNonEmpty: 当前条带是否正在展示至少一个运行中的应用。
    ///   - newIsEmpty: 本轮过滤分流后的主条带名单是否为空。
    ///   - consecutiveEmptyCount: 在本轮之前已连续收到的空名单次数（从 0 开始计数；落地或非空时归零）。
    ///   - now: 当前单调时间（`CFAbsoluteTime`）。
    ///   - lastSpaceTransitionAt: 最近一次 `activeSpaceDidChange` 或多指系统手势信号的时刻（无记录传 0）。
    ///   - previousWindowsHaveLiveSpace: 当前条带原有窗口中是否仍有至少一扇挂在某个活 Space 上
    ///     （`WindowFocuser.anyWindowHasLiveSpace`；真正 `⌘W` 关窗 / `orderOut:` 为 `false`）。
    public static func evaluate(
        currentIsNonEmpty: Bool,
        newIsEmpty: Bool,
        consecutiveEmptyCount: Int,
        now: Double,
        lastSpaceTransitionAt: Double,
        previousWindowsHaveLiveSpace: Bool
    ) -> DockEmptyRefreshDecision {
        guard currentIsNonEmpty, newIsEmpty else {
            return .commit
        }

        let inSpaceTransitionGrace = isInSpaceTransitionGrace(
            now: now,
            lastSpaceTransitionAt: lastSpaceTransitionAt
        )
        if inSpaceTransitionGrace {
            if consecutiveEmptyCount < maxTransitionDeferrals {
                return .deferAndRecheck(delay: transitionRecheckDelay)
            }
            return .commit
        }

        if previousWindowsHaveLiveSpace {
            let recentlyTransitioned = lastSpaceTransitionAt > 0
                && (now - lastSpaceTransitionAt) < (spaceTransitionGraceSeconds + postTransitionWindowSeconds)
            let required = recentlyTransitioned
                ? postTransitionConfirmations
                : requiredLiveSpaceConfirmations
            if consecutiveEmptyCount < required {
                return .deferAndRecheck(delay: liveSpaceRecheckDelay)
            }
            return .commit
        }

        // 既不在 Space 过渡宽限内，旧窗也已脱离全部活 Space（如 ⌘W 关掉最后一扇窗）⇒ 立即落地空态，零延迟 ✓
        return .commit
    }

    /// 是否处于切桌面 / 多指手势过渡宽限期内。
    public static func isInSpaceTransitionGrace(
        now: Double,
        lastSpaceTransitionAt: Double
    ) -> Bool {
        lastSpaceTransitionAt > 0 && (now - lastSpaceTransitionAt) < spaceTransitionGraceSeconds
    }

    /// 后台缓存刷新 / 预热拿到空名单时，是否应拒绝写入「干净空缓存」（防止过渡期污染缓存，导致下次贴边 0ms 闪空）。
    public static func shouldRejectEmptyCacheWrite(
        newIsEmpty: Bool,
        now: Double,
        lastSpaceTransitionAt: Double
    ) -> Bool {
        guard newIsEmpty else { return false }
        return isInSpaceTransitionGrace(now: now, lastSpaceTransitionAt: lastSpaceTransitionAt)
    }

    /// 首帧 `open(on:)` 在尚未上屏前拿到空枚举结果时，是否应先快速复检一次再决定展示空态。
    public static func shouldRetryInitialEmptyOpen(
        newIsEmpty: Bool,
        retryCount: Int,
        now: Double,
        lastSpaceTransitionAt: Double,
        previousCachedWindowsHaveLiveSpace: Bool
    ) -> Bool {
        guard newIsEmpty, retryCount < maxOpenEmptyRetries else { return false }
        if isInSpaceTransitionGrace(now: now, lastSpaceTransitionAt: lastSpaceTransitionAt) {
            return true
        }
        return retryCount == 0 && previousCachedWindowsHaveLiveSpace
    }
}
