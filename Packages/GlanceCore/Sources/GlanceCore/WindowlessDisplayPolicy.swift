import Foundation

/// 无窗应用（进程在跑但全系统无可见窗口）在切换环与程序坞中的展示方式。
public enum WindowlessDisplayMode: String, CaseIterable, Equatable, Sendable {
    /// 显示在主环尾部（既有默认行为）
    case mainRing
    /// 主环仅保留有窗应用；无窗应用置顶收纳至第二段头部（与未启动应用分区共存）
    case secondSegment
    /// 主环与第二段均隐藏无窗应用
    case hidden

    public var label: String {
        switch self {
        case .mainRing:      return "显示在主环"
        case .secondSegment: return "移至第二段"
        case .hidden:        return "完全隐藏"
        }
    }
}

/// 无窗应用分流与 0 窗兜底纯策略（GlanceCore 纯核，无 AppKit/SwiftUI 依赖）。
public enum WindowlessDisplayPolicy {
    public static let modeKey = "ring.windowlessMode"
    public static let dockSyncKey = "dock.syncWindowlessMode"
    public static let modeDefault: WindowlessDisplayMode = .mainRing
    public static let dockSyncDefault: Bool = true

    public struct PartitionResult: Equatable, Sendable {
        /// 留在主环 / 主条带的原始下标（严格保序）
        public let primaryIndices: [Int]
        /// 下沉至第二段头部的无窗应用原始下标（严格保序）
        public let secondaryIndices: [Int]

        public init(primaryIndices: [Int], secondaryIndices: [Int]) {
            self.primaryIndices = primaryIndices
            self.secondaryIndices = secondaryIndices
        }
    }

    public static func mode(from defaults: UserDefaults = .standard) -> WindowlessDisplayMode {
        let raw = defaults.string(forKey: modeKey) ?? modeDefault.rawValue
        return WindowlessDisplayMode(rawValue: raw) ?? modeDefault
    }

    public static func dockSync(from defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: dockSyncKey) as? Bool ?? dockSyncDefault
    }

    /// 按模式将运行中的应用列表分为主段（primary）与下沉至第二段头部（secondary）。
    ///
    /// - Parameters:
    ///   - hasWindows: 每个条目当前是否持有 ≥1 扇窗口（含已收录最小化窗）。
    ///   - sessionPinned: 每个条目是否因本局正在关末窗/启动中动效而被钉留在主段（默认全 false）。
    ///   - mode: 当前无窗应用展示模式。
    ///   - applyToTarget: 目标容器是否应用该策略（如程序坞关闭「同步收纳」时传 `false`）。
    public static func partition(
        hasWindows: [Bool],
        sessionPinned: [Bool] = [],
        mode: WindowlessDisplayMode,
        applyToTarget: Bool = true
    ) -> PartitionResult {
        guard applyToTarget, mode != .mainRing else {
            return PartitionResult(primaryIndices: Array(hasWindows.indices), secondaryIndices: [])
        }

        var primary: [Int] = []
        var secondary: [Int] = []
        primary.reserveCapacity(hasWindows.count)

        for idx in hasWindows.indices {
            let pinned = idx < sessionPinned.count ? sessionPinned[idx] : false
            if hasWindows[idx] || pinned {
                primary.append(idx)
            } else if mode == .secondSegment {
                secondary.append(idx)
            }
        }

        return PartitionResult(primaryIndices: primary, secondaryIndices: secondary)
    }

    /// 主环无条目时是否应自动直落第二段（防止全屏关光窗口后唤起面板失联）。
    public static func shouldAutoEnterSecondSegment(
        primaryCount: Int,
        secondaryCount: Int,
        hasWindowlessInSecondSegment: Bool,
        pendingLaunchRing: Bool
    ) -> Bool {
        guard primaryCount == 0, secondaryCount > 0 else { return false }
        return pendingLaunchRing || hasWindowlessInSecondSegment
    }
}
