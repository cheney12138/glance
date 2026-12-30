import CoreGraphics
import Foundation

/// 自由排窗切分轴：
/// - `.vertical`：左右切分（竖向分割线 `|`，拆出 `first`=左 / `second`=右）；
/// - `.horizontal`：上下切分（横向分割线 `—`，拆出 `first`=上 / `second`=下）。
public enum StageSplitAxis: String, Codable, Sendable, Equatable {
    case vertical
    case horizontal
}

/// 窗口间距档位（pt）。
public enum StageGapPreset: Int, CaseIterable, Codable, Sendable, Equatable {
    case none = 0
    case cozy = 6
    case spacious = 10

    public var points: CGFloat { CGFloat(rawValue) }

    public var label: String {
        switch self {
        case .none: return "无缝 0pt"
        case .cozy: return "舒适 6pt"
        case .spacious: return "宽松 10pt"
        }
    }

    public static let defaultPreset: StageGapPreset = .none
}

/// 上滑呼出自由排窗工作台的触控板指型偏好。
public enum StageSwipeFingers: String, CaseIterable, Codable, Sendable, Equatable {
    case auto
    case three
    case four
}

/// Stage 垂直手势共享浮层的当前呈现形态。
public enum StageOverlayMode: Equatable, Sendable {
    case none
    case workbench
    case appExpose
}

/// 方向键在格网间走格的方向（基于屏幕顶左原点坐标：X 向右增大，Y 向下增大）。
public enum StageNavDirection: Sendable, Equatable {
    case left
    case right
    case up
    case down
}

/// 画布外框增栏方向：将当前整棵切分树作为一侧包进新的根节点（形成贯穿整张画布的通栏或通列）。
public enum StageOuterEdge: String, CaseIterable, Sendable, Equatable {
    case top
    case bottom
    case left
    case right

    public var axis: StageSplitAxis {
        switch self {
        case .top, .bottom: return .horizontal
        case .left, .right: return .vertical
        }
    }

    /// `true` 表示新通栏作为 `first`（顶部 / 左侧），旧整棵树作为 `second`；
    /// `false` 表示旧整棵树作为 `first`，新通栏作为 `second`（底部 / 右侧）。
    public var insertsAsFirst: Bool {
        switch self {
        case .top, .left: return true
        case .bottom, .right: return false
        }
    }
}

/// Stage 1 自由排窗工作台的键名、出厂默认值、几何约束与 UserDefaults 读取入口。
public enum StagePolicy {
    // MARK: - UserDefaults 键名与出厂默认值

    public static let takeoverKey = "stage.takeoverMissionControlSwipe"
    public static let takeoverDefault = false

    public static let takeoverAppExposeKey = "stage.takeoverAppExposeSwipe"
    public static let takeoverAppExposeDefault = true

    public static let swipeFingersKey = "stage.swipeFingers"
    public static let swipeFingersDefault = StageSwipeFingers.auto.rawValue

    public static let gapPresetKey = "stage.gapPreset"
    public static let gapPresetDefault = StageGapPreset.none.rawValue

    public static let focusClearDefaultKey = "stage.focusClearDefault"
    public static let focusClearDefault = false

    public static let toggleKeyCodeKey = "stage.toggleKeyCode"
    public static let toggleKeyCodeDefault = 36 // ANSI Return

    public static let toggleModifierKey = "stage.toggleModifier"
    public static let toggleModifierDefault = "ctrl+opt"

    public static let undoClearKeyCodeKey = "stage.undoClearKeyCode"
    public static let undoClearKeyCodeDefault = 6 // ANSI Z

    public static let undoClearModifierKey = "stage.undoClearModifier"
    public static let undoClearModifierDefault = "ctrl+opt"

    public static let quickApplyEnabledKey = "stage.quickApplyEnabled"
    public static let quickApplyEnabledDefault = true

    public static let outerEdgeTipSeenKey = "stage.outerEdgeTipSeen"
    public static let outerEdgeTipSeenDefault = false

    public static let poolDoubleClickTipSeenKey = "stage.poolDoubleClickTipSeen"
    public static let poolDoubleClickTipSeenDefault = false

    public static let savedGestureSnapshotKey = "stage.nativeGestureSnapshot"
    public static let savedTemplatesKey = "stage.savedTemplates.v1"

    // MARK: - 几何与磁吸常量

    public static let minNormalizedWidth: Double = 0.15
    public static let minNormalizedHeight: Double = 0.18
    public static let minPhysicalWidth: CGFloat = 300
    public static let minPhysicalHeight: CGFloat = 200
    public static let maxDepth: Int = 4
    public static let maxSlots: Int = 10
    public static let snapRatios: [Double] = [0.25, 1.0 / 3.0, 0.5, 2.0 / 3.0, 0.75]
    public static let snapMagnetTolerance: Double = 0.015

    // MARK: - 读取辅助（依赖显式注入，便于纯核单测）

    public static func isTakeoverEnabled(from d: UserDefaults = .standard) -> Bool {
        d.object(forKey: takeoverKey) != nil ? d.bool(forKey: takeoverKey) : takeoverDefault
    }

    /// 是否接管系统应用 Exposé 下滑手势：
    /// 显式写入过时按用户值；未写入过时，若已开启调度中心上滑接管则协同默认开启，否则关闭（不无故触碰系统偏好）。
    public static func isAppExposeTakeoverEnabled(from d: UserDefaults = .standard) -> Bool {
        if d.object(forKey: takeoverAppExposeKey) != nil {
            return d.bool(forKey: takeoverAppExposeKey)
        }
        return isTakeoverEnabled(from: d) ? takeoverAppExposeDefault : false
    }

    public static func swipeFingers(from d: UserDefaults = .standard) -> StageSwipeFingers {
        guard let raw = d.string(forKey: swipeFingersKey),
              let value = StageSwipeFingers(rawValue: raw) else {
            return StageSwipeFingers(rawValue: swipeFingersDefault) ?? .auto
        }
        return value
    }

    public static func gapPreset(from d: UserDefaults = .standard) -> StageGapPreset {
        guard d.object(forKey: gapPresetKey) != nil,
              let preset = StageGapPreset(rawValue: d.integer(forKey: gapPresetKey)) else {
            return StageGapPreset(rawValue: gapPresetDefault) ?? .defaultPreset
        }
        return preset
    }

    public static func focusClearDefault(from d: UserDefaults = .standard) -> Bool {
        d.object(forKey: focusClearDefaultKey) != nil
            ? d.bool(forKey: focusClearDefaultKey)
            : focusClearDefault
    }

    public static func isQuickApplyEnabled(from d: UserDefaults = .standard) -> Bool {
        d.object(forKey: quickApplyEnabledKey) != nil
            ? d.bool(forKey: quickApplyEnabledKey)
            : quickApplyEnabledDefault
    }

    public static func hasSeenOuterEdgeTip(from d: UserDefaults = .standard) -> Bool {
        d.object(forKey: outerEdgeTipSeenKey) != nil
            ? d.bool(forKey: outerEdgeTipSeenKey)
            : outerEdgeTipSeenDefault
    }

    public static func hasSeenPoolDoubleClickTip(from d: UserDefaults = .standard) -> Bool {
        d.object(forKey: poolDoubleClickTipSeenKey) != nil
            ? d.bool(forKey: poolDoubleClickTipSeenKey)
            : poolDoubleClickTipSeenDefault
    }

    /// 判断窗口当前 Quartz 坐标框是否已贴合目标工作区（各边与尺寸误差均不超过 `tolerance` pt）。
    public static func isFrameFilled(
        _ bounds: CGRect,
        in usableFrame: CGRect,
        tolerance: CGFloat = 4.0
    ) -> Bool {
        guard usableFrame.width > 1, usableFrame.height > 1 else { return false }
        return abs(bounds.minX - usableFrame.minX) <= tolerance
            && abs(bounds.minY - usableFrame.minY) <= tolerance
            && abs(bounds.width - usableFrame.width) <= tolerance
            && abs(bounds.height - usableFrame.height) <= tolerance
    }
}

/// 按显示器区分自定义模板与上次选中模板的稳定键。
public struct StageDisplayProfileKey: Hashable, Codable, Sendable {
    public let id: String

    public init(id: String) {
        self.id = id
    }

    /// UUID 非空（去空白后）优先使用 UUID；否则回退为 `v{vendor}-m{model}-{w}x{h}`。
    public static func make(
        uuid: String?,
        vendor: UInt32,
        model: UInt32,
        logicalWidth: Int,
        logicalHeight: Int
    ) -> StageDisplayProfileKey {
        if let trimmed = uuid?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return StageDisplayProfileKey(id: trimmed)
        }
        return StageDisplayProfileKey(id: "v\(vendor)-m\(model)-\(logicalWidth)x\(logicalHeight)")
    }
}

/// 二叉切分树展平后的单个槽位几何结果。
public struct StageSlotRect: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let index: Int
    public let normalizedRect: CGRect
    public let pixelRect: CGRect

    public init(id: UUID, index: Int, normalizedRect: CGRect, pixelRect: CGRect) {
        self.id = id
        self.index = index
        self.normalizedRect = normalizedRect
        self.pixelRect = pixelRect
    }

    public var widthPercent: Int {
        min(100, max(1, Int((normalizedRect.width * 100.0).rounded())))
    }

    public var heightPercent: Int {
        min(100, max(1, Int((normalizedRect.height * 100.0).rounded())))
    }
}

/// 二叉切分树内部 split 节点对应的可拖拽分割线句柄。
public struct StageDividerHandle: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let axis: StageSplitAxis
    public let ratio: Double
    public let parentNormalizedRect: CGRect
    public let normalizedLine: CGRect
    public let pixelLine: CGRect
    public let minRatio: Double
    public let maxRatio: Double

    public init(
        id: UUID,
        axis: StageSplitAxis,
        ratio: Double,
        parentNormalizedRect: CGRect,
        normalizedLine: CGRect,
        pixelLine: CGRect,
        minRatio: Double,
        maxRatio: Double
    ) {
        self.id = id
        self.axis = axis
        self.ratio = ratio
        self.parentNormalizedRect = parentNormalizedRect
        self.normalizedLine = normalizedLine
        self.pixelLine = pixelLine
        self.minRatio = minRatio
        self.maxRatio = maxRatio
    }

    public var firstPercent: Int {
        min(99, max(1, Int((ratio * 100.0).rounded())))
    }

    public var secondPercent: Int {
        100 - firstPercent
    }
}
