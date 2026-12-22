import Foundation

/// Dock 应用提醒类型：区分「启动中」与「需要关注 / 新消息」。
public enum DockAttentionKind: String, Equatable, Sendable {
    /// 应用正在启动：使用柔和呼吸脉冲，进程就绪或超时自动结束。
    case launching
    /// 应用需要关注（未读角标新增/增大、后台弹窗等）：有限轻唤后转静驻。
    case attention
}

/// 提醒衰减阶段（解决 macOS 原生图标「无限弹跳」的烦人痛点）。
public enum DockAttentionPhase: Equatable, Sendable {
    /// 轻唤期（仅持续 ~1.8s，常驻做 2 次轻探，自动隐藏弹出单图标毛玻璃探头约 2.5s）。
    case pulsing
    /// 静驻期（彻底停止动画，仅保留克制的静态徽记 / 极细静态边线）。
    case quietHold
}

/// 单个应用当前的 Dock 提醒状态。
public struct DockAppAttention: Equatable, Sendable {
    public let bundleID: String
    public let kind: DockAttentionKind
    public let phase: DockAttentionPhase
    /// 来自原生 Dock AX 树的角标文案（如 `"3"` / `"!"` / `"•"`），无角标时为 `nil`。
    public let badgeLabel: String?
    /// 脉冲递增代数：同一应用再次收到新消息时递增，以重新触发一次有限轻唤。
    public let pulseToken: Int
    public let startedAt: TimeInterval

    public init(
        bundleID: String,
        kind: DockAttentionKind,
        phase: DockAttentionPhase,
        badgeLabel: String?,
        pulseToken: Int,
        startedAt: TimeInterval
    ) {
        self.bundleID = bundleID
        self.kind = kind
        self.phase = phase
        self.badgeLabel = badgeLabel
        self.pulseToken = pulseToken
        self.startedAt = startedAt
    }
}

/// Dock 应用提醒与衰减纯状态机（无 AppKit/Timer 依赖，由外部时钟驱动，便于 100% 确定性单测）。
public struct DockAttentionTracker: Equatable, Sendable {
    /// 轻唤期时长（秒）：到期后自动降为 `quietHold`，绝不无限弹跳。
    public static let pulseDuration: TimeInterval = 1.8
    /// 启动中呼吸最长时长（秒）：兜底部分应用未及时回传 `didLaunch` 的情况（重型 IDE/Electron 冷启动可达 8~15s）。
    public static let launchingMaxDuration: TimeInterval = 18.0
    /// 进程 `didFinishLaunching` 后的无可见常规窗口兜底收口时长（秒）：放宽至 8.0s，兼容微信/IDEA 等首窗延后数秒才上屏的重型应用。
    public static let postDidLaunchWindowlessFallbackSeconds: TimeInterval = 8.0
    /// 外部非角标提醒在静驻态的最长保留时长（秒），防止被忽略的提醒长期滞留把 Dock 染成一片彩色。
    public static let externalQuietHoldMaxDuration: TimeInterval = 120.0
    /// 同一应用连续外部提醒的最小冷却间隔（秒），防高频重复弹窗轰炸。
    public static let externalCooldown: TimeInterval = 4.0

    public private(set) var states: [String: DockAppAttention] = [:]
    public private(set) var lastSeenBadges: [String: String] = [:]
    public private(set) var isPrimed: Bool = false

    private var nextPulseToken: Int = 0
    private var lastExternalPulseAt: [String: TimeInterval] = [:]

    public init() {}

    /// 是否有任意应用处于静驻待处理态（用于自动隐藏模式下的极细静态微光边线）。
    public var hasQuietHold: Bool {
        states.values.contains { $0.kind == .attention && $0.phase == .quietHold }
    }

    /// 最近一个进入静驻待处理态的 bundleID（供边线按主色渲染）。
    public var mostRecentQuietHoldBundleID: String? {
        states.values
            .filter { $0.kind == .attention && $0.phase == .quietHold }
            .max { a, b in
                if a.startedAt != b.startedAt { return a.startedAt < b.startedAt }
                return a.pulseToken < b.pulseToken
            }?
            .bundleID
    }

    /// 当前最优先应在自动隐藏边缘探出展示的 bundleID：
    /// 优先最近启动中的 `.launching` 应用（直到应用真正打开前，收起 Dock 后仍应继续探出），
    /// 其次处于 `.pulsing` 轻唤期的 `.attention` 应用。
    public var activePeekCandidateBundleID: String? {
        if let launching = states.values
            .filter({ $0.kind == .launching })
            .max(by: { a, b in
                if a.startedAt != b.startedAt { return a.startedAt < b.startedAt }
                return a.pulseToken < b.pulseToken
            }) {
            return launching.bundleID
        }
        return states.values
            .filter({ $0.kind == .attention && $0.phase == .pulsing })
            .max(by: { a, b in
                if a.startedAt != b.startedAt { return a.startedAt < b.startedAt }
                return a.pulseToken < b.pulseToken
            })?
            .bundleID
    }

    /// 记录应用正在启动。
    @discardableResult
    public mutating func noteLaunching(bundleID: String, now: TimeInterval) -> Bool {
        guard !bundleID.isEmpty else { return false }
        // 若该应用已有未处理的 attention，不覆盖掉提醒态
        if let existing = states[bundleID], existing.kind == .attention {
            return false
        }
        nextPulseToken &+= 1
        states[bundleID] = DockAppAttention(
            bundleID: bundleID,
            kind: .launching,
            phase: .pulsing,
            badgeLabel: lastSeenBadges[bundleID],
            pulseToken: nextPulseToken,
            startedAt: now
        )
        return true
    }

    /// 应用启动完成：仅清理 `.launching`，不影响 `.attention`。
    public mutating func noteLaunched(bundleID: String) {
        guard let existing = states[bundleID], existing.kind == .launching else { return }
        states.removeValue(forKey: bundleID)
    }

    /// 判定 `.launching` 是否应结束：
    /// - 只要已出现可见常规窗口，立刻收口；
    /// - 若进程已 `isFinishedLaunching` 且距 `didFinishLaunching` 满 `postDidLaunchWindowlessFallbackSeconds`（8s），
    ///   作为无窗口常规应用的兜底收口；
    /// - 严禁仅凭 `frontmostApplication == bundleID`（无可见窗口）提前掐断（2026-12-21 微信冷启病例）。
    public static func shouldFinishLaunching(
        hasVisibleStandardWindow: Bool,
        didFinishLaunchingElapsed: TimeInterval?,
        isFinishedLaunchingProcess: Bool
    ) -> Bool {
        if hasVisibleStandardWindow {
            return true
        }
        if isFinishedLaunchingProcess,
           let elapsed = didFinishLaunchingElapsed,
           elapsed >= postDidLaunchWindowlessFallbackSeconds {
            return true
        }
        return false
    }

    /// 同步一次来自系统原生 Dock AX 树的角标快照（`bundleID -> AXStatusLabel`）。
    /// - Returns: 本次触发新轻唤脉冲的 `bundleID` 列表（按字母稳定排序）。
    @discardableResult
    public mutating func syncBadgeSnapshot(
        _ rawBadges: [String: String],
        activeBundleID: String?,
        now: TimeInterval
    ) -> [String] {
        // 清洗空白文案
        var badges: [String: String] = [:]
        badges.reserveCapacity(rawBadges.count)
        for (bid, label) in rawBadges {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !bid.isEmpty, !trimmed.isEmpty {
                badges[bid] = trimmed
            }
        }

        // 首次冷启动采样只建立基线，绝不把开机前就存在的历史未读角标当成新提醒弹一遍
        if !isPrimed {
            isPrimed = true
            lastSeenBadges = badges
            return []
        }

        var newlyPulsed: [String] = []

        // 1. 检查新增或增大的角标
        for (bid, newLabel) in badges {
            let oldLabel = lastSeenBadges[bid]
            let increased = Self.didBadgeIncrease(from: oldLabel, to: newLabel)

            if increased && bid != activeBundleID {
                nextPulseToken &+= 1
                states[bid] = DockAppAttention(
                    bundleID: bid,
                    kind: .attention,
                    phase: .pulsing,
                    badgeLabel: newLabel,
                    pulseToken: nextPulseToken,
                    startedAt: now
                )
                newlyPulsed.append(bid)
            } else if let existing = states[bid], existing.badgeLabel != newLabel {
                // 角标文本变更但未增大（如 "5" → "3"）：静默更新文案，不重新跳动
                states[bid] = DockAppAttention(
                    bundleID: existing.bundleID,
                    kind: existing.kind,
                    phase: existing.phase,
                    badgeLabel: newLabel,
                    pulseToken: existing.pulseToken,
                    startedAt: existing.startedAt
                )
            }
        }

        // 2. 角标彻底清零（例如用户在手机端已读微信消息）→ 若当前是由角标驱动的 attention，一并清零
        for (bid, oldLabel) in lastSeenBadges where !oldLabel.isEmpty && badges[bid] == nil {
            if let existing = states[bid], existing.kind == .attention {
                states.removeValue(forKey: bid)
            }
        }

        lastSeenBadges = badges
        return newlyPulsed.sorted()
    }

    /// 外部非角标提醒入口（如后台应用弹出新提醒窗/登录退出窗）。
    @discardableResult
    public mutating func noteExternalAttention(
        bundleID: String,
        activeBundleID: String?,
        now: TimeInterval
    ) -> Bool {
        guard !bundleID.isEmpty, bundleID != activeBundleID else { return false }
        if let last = lastExternalPulseAt[bundleID], now - last < Self.externalCooldown {
            return false
        }
        lastExternalPulseAt[bundleID] = now
        nextPulseToken &+= 1
        states[bundleID] = DockAppAttention(
            bundleID: bundleID,
            kind: .attention,
            phase: .pulsing,
            badgeLabel: lastSeenBadges[bundleID],
            pulseToken: nextPulseToken,
            startedAt: now
        )
        return true
    }

    /// 用户切换到该应用：立即清除其轻唤与静驻状态（保留 `lastSeenBadges` 基线，防止切走后误复发）。
    public mutating func noteActivated(bundleID: String, hasVisibleStandardWindow: Bool = true) {
        if states[bundleID]?.kind == .launching && !hasVisibleStandardWindow {
            return
        }
        states.removeValue(forKey: bundleID)
    }

    /// 用户手动忽略（如右键消除）：清除其提醒状态，保留 `lastSeenBadges` 基线。
    public mutating func dismiss(bundleID: String) {
        states.removeValue(forKey: bundleID)
    }

    /// 时钟推进：到期后自动把 `.pulsing` 降为 `.quietHold`，把超时 `.launching` 清理掉。
    /// - Returns: 是否有任意状态发生变更。
    @discardableResult
    public mutating func tick(now: TimeInterval) -> Bool {
        var changed = false
        for (bid, item) in states {
            let elapsed = now - item.startedAt
            switch item.kind {
            case .launching:
                if elapsed >= Self.launchingMaxDuration {
                    states.removeValue(forKey: bid)
                    changed = true
                }
            case .attention:
                if item.phase == .pulsing && elapsed >= Self.pulseDuration {
                    states[bid] = DockAppAttention(
                        bundleID: item.bundleID,
                        kind: .attention,
                        phase: .quietHold,
                        badgeLabel: item.badgeLabel,
                        pulseToken: item.pulseToken,
                        startedAt: item.startedAt
                    )
                    changed = true
                } else if item.phase == .quietHold,
                          item.badgeLabel == nil,
                          elapsed >= Self.pulseDuration + Self.externalQuietHoldMaxDuration {
                    states.removeValue(forKey: bid)
                    changed = true
                }
            }
        }
        return changed
    }

    /// 判定角标是否属于「值得轻唤一次的新提醒」：
    /// - 从无到有（`nil` → 非空）：是；
    /// - 两侧均为纯数字：仅当数值严格变大（如 `2` → `3`）才触发，未读数减少（`5` → `3`）不打扰；
    /// - 含非数字文案（如 `"•"`、`"!"`、`"99+"`）：文本变化时触发。
    public static func didBadgeIncrease(from old: String?, to new: String) -> Bool {
        guard !new.isEmpty else { return false }
        guard let old, !old.isEmpty else { return true }
        if old == new { return false }
        if let oldInt = Int(old), let newInt = Int(new) {
            return newInt > oldInt
        }
        return true
    }
}

/// 120Hz 锁相物理弹跳与双涟漪纯函数采样器（无 AppKit/SwiftUI 依赖，确保周期首尾连续无跳变）。
public enum DockLaunchMotion {
    /// 单拍完整周期（秒）：主抛物线跃起 0.56s + 液态缓冲微回弹 0.24s + 呼吸停驻 0.28s = 1.08s
    public static let cycleDuration: TimeInterval = 1.08

    public struct Sample: Equatable, Sendable {
        /// 法向内跃归一化高度 `0...1`
        public let hop: Double
        /// 法向（垂直屏边方向）形变倍率
        public let normalScale: Double
        /// 切向（平行屏边方向）形变倍率
        public let tangentScale: Double
        /// 主涟漪扩散进度 `0...1` 与不透明度 `0...1`
        public let ripple1Progress: Double
        public let ripple1Opacity: Double
        /// 次级回声涟漪扩散进度 `0...1` 与不透明度 `0...1`
        public let ripple2Progress: Double
        public let ripple2Opacity: Double

        public static let rest = Sample(
            hop: 0,
            normalScale: 1,
            tangentScale: 1,
            ripple1Progress: 0,
            ripple1Opacity: 0,
            ripple2Progress: 0,
            ripple2Opacity: 0
        )

        public init(
            hop: Double,
            normalScale: Double,
            tangentScale: Double,
            ripple1Progress: Double,
            ripple1Opacity: Double,
            ripple2Progress: Double,
            ripple2Opacity: Double
        ) {
            self.hop = hop
            self.normalScale = normalScale
            self.tangentScale = tangentScale
            self.ripple1Progress = ripple1Progress
            self.ripple1Opacity = ripple1Opacity
            self.ripple2Progress = ripple2Progress
            self.ripple2Opacity = ripple2Opacity
        }
    }

    public static func sample(elapsed: TimeInterval, maxCycles: Int? = nil) -> Sample {
        let e = max(0, elapsed)
        if let maxCycles, maxCycles <= 0 || e >= Double(maxCycles) * cycleDuration {
            return .rest
        }

        let t = e.truncatingRemainder(dividingBy: cycleDuration)

        let rawHop: Double
        if t < 0.56 {
            let u = t / 0.56
            rawHop = pow(sin(.pi * u), 0.90)
        } else if t < 0.80 {
            let v = (t - 0.56) / 0.24
            rawHop = 0.18 * sin(.pi * v)
        } else {
            rawHop = 0
        }

        // 首拍起跑柔化：使第 0 帧零突跳
        let hop: Double
        if e < 0.09 {
            let r = e / 0.09
            let smoothstep = r * r * (3 - 2 * r)
            hop = rawHop * smoothstep
        } else {
            hop = rawHop
        }

        // 落地液态缓冲形变（边界精确归零）
        let impact: Double
        if t >= 0.46 && t <= 0.66 {
            let w = (t - 0.56) / 0.10
            impact = pow(1 - w * w, 2)
        } else {
            impact = 0
        }
        let normalScale = 1.0 + 0.042 * hop - 0.032 * impact
        let tangentScale = 1.0 + 0.020 * hop + 0.026 * impact

        // 主涟漪
        let ripple1Progress: Double
        let ripple1Opacity: Double
        if t >= 0.02 && t < 0.88 {
            let r1 = (t - 0.02) / 0.86
            ripple1Progress = 1.0 - pow(1.0 - r1, 2.3)
            let fadeIn1 = min(r1 / 0.14, 1.0)
            let fadeOut1 = pow(1.0 - r1, 1.75)
            ripple1Opacity = fadeIn1 * fadeOut1
        } else {
            ripple1Progress = 0
            ripple1Opacity = 0
        }

        // 次级回声涟漪
        let ripple2Progress: Double
        let ripple2Opacity: Double
        if t >= 0.24 && t < 1.04 {
            let r2 = (t - 0.24) / 0.80
            ripple2Progress = 1.0 - pow(1.0 - r2, 2.3)
            let fadeIn2 = min(r2 / 0.15, 1.0)
            let fadeOut2 = pow(1.0 - r2, 1.80)
            ripple2Opacity = 0.76 * fadeIn2 * fadeOut2
        } else {
            ripple2Progress = 0
            ripple2Opacity = 0
        }

        return Sample(
            hop: hop,
            normalScale: normalScale,
            tangentScale: tangentScale,
            ripple1Progress: ripple1Progress,
            ripple1Opacity: ripple1Opacity,
            ripple2Progress: ripple2Progress,
            ripple2Opacity: ripple2Opacity
        )
    }
}
