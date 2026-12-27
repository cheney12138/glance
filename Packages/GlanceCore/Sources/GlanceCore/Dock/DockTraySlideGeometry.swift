import CoreGraphics
import Foundation

/// Dock Tier-2 滑轨流体视口（Sliding Fluid Aperture）的纯几何计算：
/// 在 `.rail` 模式下为整次悬停会话一次性算出包络所有运行中应用分组托盘矩形的
/// 联合窗口（Envelope），并把 AppKit 屏幕坐标（左下原点、Y 向上）的当前活动托盘矩形
/// 精确映射为 SwiftUI 画布局部坐标（左上原点、Y 向下）。
public enum DockTraySlideGeometry {

    /// 整次 Dock 悬停会话共享的包络窗口几何方案（AppKit 全局屏幕坐标，左下原点）。
    public struct EnvelopePlan: Equatable, Sendable {
        /// 所有候选分组托盘内容矩形的并集（不含阴影外扩）。
        public let envelopeContentRect: CGRect
        /// 外扩 `shadowPad` 并对齐像素边界后的 `NSPanel` 目标窗口矩形（尺寸保证非负且为整数）。
        public let envelopeWindowFrame: CGRect

        public init(envelopeContentRect: CGRect, envelopeWindowFrame: CGRect) {
            self.envelopeContentRect = envelopeContentRect
            self.envelopeWindowFrame = envelopeWindowFrame
        }
    }

    /// 当前活动分组托盘在包络画布内的精确落点（同时提供 AppKit 屏幕坐标与 SwiftUI 局部坐标）。
    public struct PlacementInEnvelope: Equatable, Sendable {
        /// 活动分组实际可交互内容区在屏幕上的全局矩形（用于 `currentTrayContentRect` 与鼠标穿透判定）。
        public let contentRectInScreen: CGRect
        /// 活动分组内容区左上角在 SwiftUI 包络画布（左上原点、Y 向下）内的局部坐标。
        public let swiftUIOrigin: CGPoint
        /// 活动分组内容区中心在 SwiftUI 包络画布内的 X 坐标。
        public let swiftUICenterX: CGFloat
        /// 活动分组内容区中心在 SwiftUI 包络画布内的 Y 坐标。
        public let swiftUICenterY: CGFloat

        public init(
            contentRectInScreen: CGRect,
            swiftUIOrigin: CGPoint,
            swiftUICenterX: CGFloat,
            swiftUICenterY: CGFloat
        ) {
            self.contentRectInScreen = contentRectInScreen
            self.swiftUIOrigin = swiftUIOrigin
            self.swiftUICenterX = swiftUICenterX
            self.swiftUICenterY = swiftUICenterY
        }
    }

    /// 计算包络所有非空候选分组托盘矩形的联合区域及对应窗口 frame。
    /// 若 `groupContentRects` 为空或不包含任何合法正尺寸矩形，返回 `nil`。
    public static func envelope(
        for groupContentRects: [CGRect],
        shadowPad: CGFloat
    ) -> EnvelopePlan? {
        let validRects = groupContentRects.filter(isValidNonEmptyRect)
        guard let first = validRects.first else { return nil }

        var unionRect = first
        for rect in validRects.dropFirst() {
            unionRect = unionRect.union(rect)
        }

        let pad = shadowPad.isFinite ? max(0, shadowPad) : 0
        let rawWindowFrame = unionRect.insetBy(dx: -pad, dy: -pad)
        let integralFrame = rawWindowFrame.integral
        let windowFrame = CGRect(
            x: integralFrame.origin.x,
            y: integralFrame.origin.y,
            width: max(0, integralFrame.size.width),
            height: max(0, integralFrame.size.height)
        )
        return EnvelopePlan(
            envelopeContentRect: unionRect,
            envelopeWindowFrame: windowFrame
        )
    }

    /// 将 AppKit 屏幕坐标（Y 向上）的活动托盘矩形转换为 `envelopeContentRect` 内的 SwiftUI 局部坐标（Y 向下）。
    ///
    /// 坐标系映射：AppKit 的 `envelopeContentRect.maxY` 对应 SwiftUI 的 `y = 0`，
    /// 因此 `swiftUIOrigin.x = active.minX - envelope.minX`，`swiftUIOrigin.y = envelope.maxY - active.maxY`。
    public static func placement(
        of activeContentRect: CGRect,
        inside envelopeContentRect: CGRect
    ) -> PlacementInEnvelope {
        let active = activeContentRect.standardized
        let envelope = envelopeContentRect.standardized

        let originX = active.minX - envelope.minX
        let originY = envelope.maxY - active.maxY
        let origin = CGPoint(x: originX, y: originY)

        return PlacementInEnvelope(
            contentRectInScreen: active,
            swiftUIOrigin: origin,
            swiftUICenterX: originX + active.width / 2,
            swiftUICenterY: originY + active.height / 2
        )
    }

    /// 侧边程序坞单窗/多窗共用的芯片宽度公式：`min(max(cardW, 68 * trayScale), 264 * trayScale)`。
    /// 按当前选中预览卡的实际宽度 1:1 自适应（对齐 ⌘Tab 与底部单窗，覆盖微信登录窗等竖窗至 21:9 宽窗），
    /// 仅对极窄细条窗保底图标+标题+蓝点最小可读宽度。
    public static func sideChipWidth(forCardWidth cardWidth: CGFloat, trayScale: CGFloat) -> CGFloat {
        let scale = trayScale.isFinite ? max(0, trayScale) : 1
        let cardW = cardWidth.isFinite ? cardWidth : 0
        return min(max(cardW, 68 * scale), 264 * scale)
    }

    private static func isValidNonEmptyRect(_ rect: CGRect) -> Bool {
        !rect.isNull
            && !rect.isInfinite
            && rect.origin.x.isFinite
            && rect.origin.y.isFinite
            && rect.size.width.isFinite
            && rect.size.height.isFinite
            && rect.size.width > 0
            && rect.size.height > 0
    }
}
