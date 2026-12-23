import Foundation
import CoreGraphics

/// Pure, deterministic layout & spring policy for the 120Hz critically-damped morph
/// between `.rail` multi-window `ChipRailList` and the solo-window bottom chip.
///
/// Phase-locked with `PanelMotion.slide` (`response: 0.26, dampingFraction: 1.0`).
public enum RailSoloMorphPolicy {
    public struct BottomRailLayout: Sendable, Equatable {
        public let cardRect: CGRect
        public let soloChipOffsetX: CGFloat
        public let soloChipOffsetY: CGFloat
        public let railOffsetX: CGFloat
        public let railOffsetY: CGFloat

        public init(
            cardRect: CGRect,
            soloChipOffsetX: CGFloat,
            soloChipOffsetY: CGFloat,
            railOffsetX: CGFloat,
            railOffsetY: CGFloat
        ) {
            self.cardRect = cardRect
            self.soloChipOffsetX = soloChipOffsetX
            self.soloChipOffsetY = soloChipOffsetY
            self.railOffsetX = railOffsetX
            self.railOffsetY = railOffsetY
        }
    }

    public static let springResponse: Double = 0.26
    public static let springDamping: Double = 1.0
    public static let collapsedRailScaleX: CGFloat = 0.78
    public static let collapsedRailInsetFactor: CGFloat = 0.25
    public static let soloChipExitOffsetY: CGFloat = 4.0

    public static func bottomLayout(
        canvasSize: CGSize,
        trayCenterX: CGFloat,
        selBox: CGSize,
        railWidth: CGFloat,
        railGap: CGFloat,
        railHeight: CGFloat,
        chipBlockHeight: CGFloat,
        bottomPadding: CGFloat,
        isMultiActive: Bool
    ) -> BottomRailLayout {
        let envMidX = canvasSize.width / 2
        let soloChipOffsetX = trayCenterX - envMidX
        let soloChipOffsetY = -bottomPadding + (isMultiActive ? soloChipExitOffsetY : 0)
        let railCenterX = isMultiActive
            ? (trayCenterX + (selBox.width + railGap) / 2)
            : (trayCenterX + selBox.width / 2 - railWidth * collapsedRailInsetFactor)
        let railOffsetX = railCenterX - envMidX
        let railOffsetY = -bottomPadding
        let cardCenterX = isMultiActive
            ? (trayCenterX - (railWidth + railGap) / 2)
            : trayCenterX
        let cardBottomY = canvasSize.height - bottomPadding - (isMultiActive ? max(0, (railHeight - selBox.height) / 2) : chipBlockHeight)
        let cardRect = CGRect(
            x: cardCenterX - selBox.width / 2,
            y: cardBottomY - selBox.height,
            width: selBox.width,
            height: selBox.height
        )
        return BottomRailLayout(
            cardRect: cardRect,
            soloChipOffsetX: soloChipOffsetX,
            soloChipOffsetY: soloChipOffsetY,
            railOffsetX: railOffsetX,
            railOffsetY: railOffsetY
        )
    }
}
