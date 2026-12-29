import CoreGraphics
import Foundation

public enum NativeDockEdgeSide: String, Equatable, Sendable {
    case left
    case right
    case bottom
}

public struct ParkedDockEdge: Equatable, Sendable {
    public let side: NativeDockEdgeSide
    /// Quartz global coordinate of the outermost edge (`minX` for left, `maxX` for right, `maxY` for bottom).
    public let coordinate: CGFloat
    /// Display bounds (Quartz coordinates) owning this edge.
    public let displayFrame: CGRect

    public init(side: NativeDockEdgeSide, coordinate: CGFloat, displayFrame: CGRect) {
        self.side = side
        self.coordinate = coordinate
        self.displayFrame = displayFrame
    }
}

public enum NativeDockPointerAction: Equatable, Sendable {
    case passThrough
    case swallow
    case clamp(safePoint: CGPoint, zeroDeltaX: Bool, zeroDeltaY: Bool)
}

public enum NativeDockAutoHideDecision: Equatable, Sendable {
    /// `autohide == true` 正常，可清除手动放行标记并继续巡检是否卡住。
    case healthy
    /// 用户通过 `⌥⌘D` 主动放行，暂不干预。
    case allowManualEscape
    /// 未经 `⌥⌘D` 却出现 `autohide == false`（非预期漂移），需立即恢复自动隐藏。
    case restoreAutoHide
}

/// 原生 Dock 避让边缘防触发与卡死自愈纯策略（Quartz 全局坐标系，不触碰系统事件/AX）。
public enum NativeDockGuardPolicy {
    public static let edgeTriggerZonePt: CGFloat = 1.0
    public static let safeInwardOffsetPt: CGFloat = 1.5
    public static let tangentialThresholdPt: Double = 0.5
    public static let intrusionThresholdPt: CGFloat = 6.0
    public static let minIntrusionDurationSeconds: Double = 0.18
    public static let recoveryCooldownSeconds: Double = 5.0
    public static let manualToggleGraceSeconds: Double = 1.5

    public static func parkedEdge(orientation: String, displayFrames: [CGRect]) -> ParkedDockEdge? {
        guard !displayFrames.isEmpty else { return nil }
        switch orientation {
        case NativeDockEdgeSide.left.rawValue:
            guard let frame = displayFrames.min(by: { $0.minX < $1.minX }) else { return nil }
            return ParkedDockEdge(side: .left, coordinate: frame.minX, displayFrame: frame)
        case NativeDockEdgeSide.right.rawValue:
            guard let frame = displayFrames.max(by: { $0.maxX < $1.maxX }) else { return nil }
            return ParkedDockEdge(side: .right, coordinate: frame.maxX, displayFrame: frame)
        case NativeDockEdgeSide.bottom.rawValue:
            guard let frame = displayFrames.max(by: { $0.maxY < $1.maxY }) else { return nil }
            return ParkedDockEdge(side: .bottom, coordinate: frame.maxY, displayFrame: frame)
        default:
            return nil
        }
    }

    public static func isNearParkedEdge(location: CGPoint, edge: ParkedDockEdge, thresholdPt: CGFloat = 6.0) -> Bool {
        switch edge.side {
        case .left:
            location.y >= edge.displayFrame.minY
                && location.y <= edge.displayFrame.maxY
                && location.x <= edge.coordinate + thresholdPt
        case .right:
            location.y >= edge.displayFrame.minY
                && location.y <= edge.displayFrame.maxY
                && location.x >= edge.coordinate - thresholdPt
        case .bottom:
            location.x >= edge.displayFrame.minX
                && location.x <= edge.displayFrame.maxX
                && location.y >= edge.coordinate - thresholdPt
        }
    }

    public static func evaluatePointerEvent(
        location: CGPoint,
        deltaX: Double,
        deltaY: Double,
        edge: ParkedDockEdge
    ) -> NativeDockPointerAction {
        let inTriggerZone: Bool
        let outwardDelta: Double
        let tangential: Double
        let safePoint: CGPoint
        let zeroDeltaX: Bool
        let zeroDeltaY: Bool

        switch edge.side {
        case .left:
            inTriggerZone = location.y >= edge.displayFrame.minY
                && location.y <= edge.displayFrame.maxY
                && location.x <= edge.coordinate + edgeTriggerZonePt
            outwardDelta = -deltaX
            tangential = abs(deltaY)
            safePoint = CGPoint(x: edge.coordinate + safeInwardOffsetPt, y: location.y)
            zeroDeltaX = true
            zeroDeltaY = false
        case .right:
            inTriggerZone = location.y >= edge.displayFrame.minY
                && location.y <= edge.displayFrame.maxY
                && location.x >= edge.coordinate - edgeTriggerZonePt
            outwardDelta = deltaX
            tangential = abs(deltaY)
            safePoint = CGPoint(x: edge.coordinate - safeInwardOffsetPt, y: location.y)
            zeroDeltaX = true
            zeroDeltaY = false
        case .bottom:
            inTriggerZone = location.x >= edge.displayFrame.minX
                && location.x <= edge.displayFrame.maxX
                && location.y >= edge.coordinate - edgeTriggerZonePt
            outwardDelta = deltaY
            tangential = abs(deltaX)
            safePoint = CGPoint(x: location.x, y: edge.coordinate - safeInwardOffsetPt)
            zeroDeltaX = false
            zeroDeltaY = true
        }

        guard inTriggerZone else {
            return .passThrough
        }

        if outwardDelta < -0.01 {
            return .passThrough
        }

        if outwardDelta > 0 && tangential < tangentialThresholdPt {
            return .swallow
        }

        return .clamp(safePoint: safePoint, zeroDeltaX: zeroDeltaX, zeroDeltaY: zeroDeltaY)
    }

    public static func isDockIntruding(
        dockListFrame: CGRect,
        displayFrames: [CGRect],
        orientation: String
    ) -> Bool {
        guard dockListFrame.width > 1, dockListFrame.height > 1, !displayFrames.isEmpty else {
            return false
        }

        for screen in displayFrames {
            let inter = dockListFrame.intersection(screen)
            if inter.isNull || inter.isEmpty {
                continue
            }
            switch orientation {
            case NativeDockEdgeSide.left.rawValue, NativeDockEdgeSide.right.rawValue:
                if inter.width > intrusionThresholdPt && inter.height > 20 {
                    return true
                }
            case NativeDockEdgeSide.bottom.rawValue:
                if inter.height > intrusionThresholdPt && inter.width > 20 {
                    return true
                }
            default:
                continue
            }
        }
        return false
    }

    /// 判定 `CoreDockGetRect` 返回的原生 Dock 矩形是否侵入任意屏幕（先与 `displayFrames` 求交再按阈值判定，避免屏外非零矩形误杀）。
    public static func isCoreDockRectIntruding(
        rect: CGRect,
        displayFrames: [CGRect],
        orientation: String
    ) -> Bool {
        guard !rect.isNull, !rect.isInfinite, rect.width > 1, rect.height > 1, !displayFrames.isEmpty else {
            return false
        }
        return isDockIntruding(
            dockListFrame: rect,
            displayFrames: displayFrames,
            orientation: orientation
        )
    }

    public static func shouldRecoverStuckDock(
        autohideEnabled: Bool,
        inMissionControl: Bool,
        isIntruding: Bool,
        consecutiveIntrusionCount: Int,
        now: Double,
        lastRecoveryAt: Double?,
        cooldownSeconds: Double = recoveryCooldownSeconds,
        firstIntrusionAt: Double? = nil,
        minIntrusionDurationSeconds: Double = minIntrusionDurationSeconds
    ) -> Bool {
        guard autohideEnabled, !inMissionControl, isIntruding, consecutiveIntrusionCount >= 2 else {
            return false
        }
        if let firstIntrusionAt {
            guard now >= firstIntrusionAt, (now - firstIntrusionAt) >= minIntrusionDurationSeconds else {
                return false
            }
        }
        if let lastRecoveryAt, now >= lastRecoveryAt, now - lastRecoveryAt < cooldownSeconds {
            return false
        }
        return true
    }

    public static func isExposeOrLaunchpadAXIdentifier(_ value: String) -> Bool {
        value.localizedCaseInsensitiveContains("MissionControl")
            || value.localizedCaseInsensitiveContains("Expose")
            || value.localizedCaseInsensitiveContains("Launchpad")
    }

    public static func isMissionControlWindow(
        name: String,
        layer: Int,
        bounds: CGRect,
        displayFrames: [CGRect]
    ) -> Bool {
        guard (17...23).contains(layer) else {
            return false
        }
        if name.localizedCaseInsensitiveContains("Mission Control")
            || name.localizedCaseInsensitiveContains("Spaces")
            || name.localizedCaseInsensitiveContains("Exposé")
            || name.localizedCaseInsensitiveContains("Expose")
            || name.localizedCaseInsensitiveContains("调度中心")
            || name.localizedCaseInsensitiveContains("Launchpad")
            || name.localizedCaseInsensitiveContains("启动台") {
            return true
        }
        guard name != "Dock", !displayFrames.isEmpty, bounds.width > 0, bounds.height > 0 else {
            return false
        }
        let hostArea = displayFrames
            .first {
                let inter = $0.intersection(bounds)
                return !inter.isNull && !inter.isEmpty
            }
            .map { $0.width * $0.height }
            ?? displayFrames.map { $0.width * $0.height }.min()
            ?? 1
        return bounds.width * bounds.height >= hostArea * 0.45
    }

    public static func evaluateAutoHideState(
        autohideEnabled: Bool,
        manualEscapeActive: Bool,
        now: Double,
        lastManualToggleAt: Double?
    ) -> NativeDockAutoHideDecision {
        if autohideEnabled {
            return .healthy
        }
        if manualEscapeActive {
            return .allowManualEscape
        }
        if let lastManualToggleAt, now >= lastManualToggleAt, (now - lastManualToggleAt) < manualToggleGraceSeconds {
            return .allowManualEscape
        }
        return .restoreAutoHide
    }

    /// 判定是否为系统原生程序坞开关快捷键 `⌥⌘D`（ANSI D keyCode = 2，仅 Command + Option）。
    public static func isNativeDockToggleShortcut(
        keyCode: UInt16,
        command: Bool,
        option: Bool,
        control: Bool,
        shift: Bool
    ) -> Bool {
        keyCode == 2 && command && option && !control && !shift
    }

    /// 判定是否为调度中心 / 应用 Exposé 快捷键（`F3` / `⌥F3` keyCode = 160 或 99，不含 Command/Control/Shift；或 `⌃↑` = 126 / `⌃↓` = 125 仅 Control）。
    public static func isMissionControlShortcut(
        keyCode: UInt16,
        command: Bool,
        option: Bool,
        control: Bool,
        shift: Bool
    ) -> Bool {
        if (keyCode == 160 || keyCode == 99) && !command && !control && !shift {
            return true
        }
        if (keyCode == 126 || keyCode == 125) && control && !command && !option && !shift {
            return true
        }
        return false
    }
}
