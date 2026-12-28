import CoreGraphics
import Foundation

/// 程序坞图标尺寸单一真源（纯核，无 AppKit/SwiftUI）。
public enum DockIconSizePolicy {
    public static let minPt: Double = 20
    public static let maxPt: Double = 96
    public static let defaultPt: Double = 56
    public static let baseIconSizePt: Double = 88

    public static var minScale: CGFloat { CGFloat(minPt / baseIconSizePt) }

    public static func clampPt(_ value: Double) -> Double {
        min(max(value, minPt), maxPt)
    }

    public static func clampPt(_ value: CGFloat) -> CGFloat {
        CGFloat(clampPt(Double(value)))
    }
}
