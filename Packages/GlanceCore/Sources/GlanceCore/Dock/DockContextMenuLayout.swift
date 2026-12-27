import CoreGraphics
import Foundation

/// 程序坞右键液态玻璃气泡菜单的纯几何排版与命中计算（无 AppKit / SwiftUI 依赖，ADR-0002）。
public enum DockContextMenuLayout {
    public enum RowKind: Equatable, Sendable {
        case header
        case action
        case separator
    }

    public struct Metrics: Equatable, Sendable {
        public let padX: CGFloat
        public let padY: CGFloat
        public let headerHeight: CGFloat
        public let rowHeight: CGFloat
        public let rowGap: CGFloat
        public let separatorHeight: CGFloat
        public let minWidth: CGFloat
        public let maxWidth: CGFloat
        public let stripGap: CGFloat
        public let screenInset: CGFloat
        public let shadowPad: CGFloat

        public init(
            padX: CGFloat = 6,
            padY: CGFloat = 6,
            headerHeight: CGFloat = 24,
            rowHeight: CGFloat = 28,
            rowGap: CGFloat = 2,
            separatorHeight: CGFloat = 9,
            minWidth: CGFloat = 204,
            maxWidth: CGFloat = 264,
            stripGap: CGFloat = 10,
            screenInset: CGFloat = 10,
            shadowPad: CGFloat = 36
        ) {
            self.padX = padX
            self.padY = padY
            self.headerHeight = headerHeight
            self.rowHeight = rowHeight
            self.rowGap = rowGap
            self.separatorHeight = separatorHeight
            self.minWidth = minWidth
            self.maxWidth = maxWidth
            self.stripGap = stripGap
            self.screenInset = screenInset
            self.shadowPad = shadowPad
        }

        public static let standard = Metrics()
    }

    public struct RowFrame: Equatable, Sendable {
        public let rowIndex: Int
        public let kind: RowKind
        public let minY: CGFloat
        public let maxY: CGFloat
        public var height: CGFloat { maxY - minY }

        public init(rowIndex: Int, kind: RowKind, minY: CGFloat, maxY: CGFloat) {
            self.rowIndex = rowIndex
            self.kind = kind
            self.minY = minY
            self.maxY = maxY
        }
    }

    public struct Placement: Equatable, Sendable {
        public let contentRect: CGRect
        public let panelFrame: CGRect
        public let anchorX: CGFloat
        public let anchorY: CGFloat
        public let initialOffsetX: CGFloat
        public let initialOffsetY: CGFloat
        public let rowFrames: [RowFrame]

        public init(
            contentRect: CGRect,
            panelFrame: CGRect,
            anchorX: CGFloat,
            anchorY: CGFloat,
            initialOffsetX: CGFloat,
            initialOffsetY: CGFloat,
            rowFrames: [RowFrame]
        ) {
            self.contentRect = contentRect
            self.panelFrame = panelFrame
            self.anchorX = anchorX
            self.anchorY = anchorY
            self.initialOffsetX = initialOffsetX
            self.initialOffsetY = initialOffsetY
            self.rowFrames = rowFrames
        }
    }

    /// 计算各行的自顶向下纵坐标区间与菜单总高度。
    /// `rowGap` 仅插在两个连续 `.action` 行之间，标题 → 操作行与分隔线 ↔ 操作行保持紧凑。
    public static func layoutRows(
        _ rows: [RowKind],
        metrics: Metrics = .standard
    ) -> (height: CGFloat, frames: [RowFrame]) {
        var y = metrics.padY
        var frames: [RowFrame] = []
        frames.reserveCapacity(rows.count)

        for (index, kind) in rows.enumerated() {
            if index > 0 && rows[index - 1] == .action && kind == .action {
                y += metrics.rowGap
            }

            let rowHeight: CGFloat
            switch kind {
            case .header:
                rowHeight = metrics.headerHeight
            case .action:
                rowHeight = metrics.rowHeight
            case .separator:
                rowHeight = metrics.separatorHeight
            }

            frames.append(RowFrame(rowIndex: index, kind: kind, minY: y, maxY: y + rowHeight))
            y += rowHeight
        }

        return (height: y + metrics.padY, frames: frames)
    }

    /// 计算菜单在屏幕坐标系（AppKit Y 向上）中的落点、阴影呼吸区窗口框以及弹簧展开锚点/初始偏移。
    public static func place(
        contentWidth: CGFloat,
        rows: [RowKind],
        anchorPoint: CGPoint,
        stripRect: CGRect,
        visibleFrame: CGRect,
        position: DockPosition,
        metrics: Metrics = .standard
    ) -> Placement {
        let width = min(max(contentWidth, metrics.minWidth), metrics.maxWidth)
        let (height, frames) = layoutRows(rows, metrics: metrics)

        // 避免极小 visibleFrame 时 `insetBy` 返回 CGRect.null。
        let safeMinX = min(visibleFrame.minX + metrics.screenInset, visibleFrame.midX)
        let safeMaxX = max(visibleFrame.maxX - metrics.screenInset, safeMinX)
        let safeMinY = min(visibleFrame.minY + metrics.screenInset, visibleFrame.midY)
        let safeMaxY = max(visibleFrame.maxY - metrics.screenInset, safeMinY)

        let contentRect: CGRect
        let anchorX: CGFloat
        let anchorY: CGFloat
        let initialOffsetX: CGFloat
        let initialOffsetY: CGFloat

        switch position {
        case .right:
            let x = clamp(stripRect.minX - metrics.stripGap - width, safeMinX, safeMaxX - width)
            let y = clamp(anchorPoint.y - height / 2, safeMinY, safeMaxY - height)
            contentRect = CGRect(x: x, y: y, width: width, height: height)
            anchorX = 1.0
            anchorY = clamp((contentRect.maxY - anchorPoint.y) / max(height, 1), 0.14, 0.86)
            initialOffsetX = 8
            initialOffsetY = 0

        case .left:
            let x = clamp(stripRect.maxX + metrics.stripGap, safeMinX, safeMaxX - width)
            let y = clamp(anchorPoint.y - height / 2, safeMinY, safeMaxY - height)
            contentRect = CGRect(x: x, y: y, width: width, height: height)
            anchorX = 0.0
            anchorY = clamp((contentRect.maxY - anchorPoint.y) / max(height, 1), 0.14, 0.86)
            initialOffsetX = -8
            initialOffsetY = 0

        case .bottom:
            let x = clamp(anchorPoint.x - width / 2, safeMinX, safeMaxX - width)
            let y = clamp(stripRect.maxY + metrics.stripGap, safeMinY, safeMaxY - height)
            contentRect = CGRect(x: x, y: y, width: width, height: height)
            anchorX = clamp((anchorPoint.x - contentRect.minX) / max(width, 1), 0.14, 0.86)
            anchorY = 1.0
            initialOffsetX = 0
            initialOffsetY = 8
        }

        let panelFrame = contentRect.insetBy(dx: -metrics.shadowPad, dy: -metrics.shadowPad)
        return Placement(
            contentRect: contentRect,
            panelFrame: panelFrame,
            anchorX: anchorX,
            anchorY: anchorY,
            initialOffsetX: initialOffsetX,
            initialOffsetY: initialOffsetY,
            rowFrames: frames
        )
    }

    /// 命中测试：返回屏幕点（AppKit Y 向上）所在的 `.action` 行索引；命中标题、分隔线、边距或菜单外返回 `nil`。
    public static func actionRowIndex(
        at screenPoint: CGPoint,
        in placement: Placement,
        metrics: Metrics = .standard
    ) -> Int? {
        guard placement.contentRect.contains(screenPoint) else { return nil }
        guard screenPoint.x >= placement.contentRect.minX + metrics.padX,
              screenPoint.x <= placement.contentRect.maxX - metrics.padX else {
            return nil
        }

        let localY = placement.contentRect.maxY - screenPoint.y
        for frame in placement.rowFrames where frame.kind == .action {
            if localY >= frame.minY && localY < frame.maxY {
                return frame.rowIndex
            }
        }
        return nil
    }

    private static func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
        lower <= upper ? min(max(value, lower), upper) : lower
    }
}
