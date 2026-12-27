import Foundation

/// 拖拽文件到 Dock 应用图标时的纯判定结果。
public enum DockAppFileDropDecision: Equatable, Sendable {
    /// 拒绝接收（如拖到 Glance 自身、无有效本地文件、普通模式下所有文件均不被应用支持、或仅把目标应用自身拖给自己）。
    case rejected
    /// 允许打开：`acceptedIndices` 为入参列表中可打开项的下标（保持原序），`totalValidCount` 为有效本地文件总数（不含非文件 URL 及目标应用自身）。
    case open(acceptedIndices: [Int], totalValidCount: Int, isForced: Bool)

    public var isAccepted: Bool {
        if case .open = self { return true }
        return false
    }

    public var acceptedCount: Int {
        if case .open(let indices, _, _) = self { return indices.count }
        return 0
    }
}

/// 单个待拖入文件的纯域描述符（不依赖 AppKit / LaunchServices）。
public struct DockAppFileDropItem: Equatable, Sendable {
    public let isLocalFile: Bool
    /// 该文件是否与目标应用自身为同一 `.app` 路径（禁止把 App 自身拖给 App 自己打开）。
    public let isTargetAppItself: Bool
    /// LaunchServices 是否判定目标应用可打开此文件。
    public let isAcceptedByApp: Bool

    public init(
        isLocalFile: Bool,
        isTargetAppItself: Bool,
        isAcceptedByApp: Bool
    ) {
        self.isLocalFile = isLocalFile
        self.isTargetAppItself = isTargetAppItself
        self.isAcceptedByApp = isAcceptedByApp
    }
}

/// Dock 应用图标接收文件拖放的纯域策略、提示文案与 2×2 弹簧加载常量。
public enum DockAppFileDropPolicy {
    /// 拖着文件悬停在 2×2 切换按钮上的弹簧加载停留时长（秒）。
    public static let tailToggleSpringLoadDelay: Double = 0.45

    /// 评估一批待拖入文件是否允许交给目标 Dock 应用打开。
    public static func evaluate(
        items: [DockAppFileDropItem],
        isTargetSelf: Bool,
        isForceOpen: Bool
    ) -> DockAppFileDropDecision {
        guard !isTargetSelf else { return .rejected }

        let validIndices = items.indices.filter {
            items[$0].isLocalFile && !items[$0].isTargetAppItself
        }
        guard !validIndices.isEmpty else { return .rejected }

        if isForceOpen {
            return .open(
                acceptedIndices: validIndices,
                totalValidCount: validIndices.count,
                isForced: true
            )
        }

        let acceptedIndices = validIndices.filter { items[$0].isAcceptedByApp }
        guard !acceptedIndices.isEmpty else { return .rejected }

        return .open(
            acceptedIndices: acceptedIndices,
            totalValidCount: validIndices.count,
            isForced: false
        )
    }

    /// 拖放悬停在应用图标上的 tooltip 文案。
    public static func tooltipText(
        appName: String,
        decision: DockAppFileDropDecision,
        compact: Bool = false
    ) -> String? {
        guard case .open(let acceptedIndices, let totalValidCount, let isForced) = decision else {
            return nil
        }

        let matched = acceptedIndices.count
        guard matched > 0 else { return nil }

        let safeName = appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "此应用"
            : appName

        if compact {
            let verb = isForced ? "强制" : "打开"
            if totalValidCount <= 1 {
                return "\(verb) · \(safeName)"
            }
            if matched == totalValidCount {
                return "\(verb)(\(matched)) · \(safeName)"
            }
            return "\(verb)(\(matched)/\(totalValidCount)) · \(safeName)"
        }

        let prefix = isForced ? "强制用" : "用"
        if totalValidCount <= 1 {
            return "\(prefix) \(safeName) 打开"
        }
        if matched == totalValidCount {
            return "\(prefix) \(safeName) 打开（\(matched) 项）"
        }
        return "\(prefix) \(safeName) 打开（\(matched)/\(totalValidCount) 项）"
    }

    /// 拖着文件悬停在 2×2 切换按钮上的弹簧加载 tooltip 文案。
    public static func springLoadTooltipText(
        showingLaunchSegment: Bool,
        compact: Bool = false
    ) -> String {
        if compact {
            return showingLaunchSegment ? "返回运行中" : "展开未启动"
        }
        return showingLaunchSegment ? "保持悬停返回运行中应用" : "保持悬停查看未启动应用"
    }
}
