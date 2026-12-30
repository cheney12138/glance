import AppKit
import GlanceCore
import SwiftUI

/// 滑动托底（用户口中的"白色滑块"）—— **独立一块，方便调试与修改**。
///
/// 2026-09-22 从 `PanelView` 里拆出来（那里内联了 40 行、夹在 500 行视图中间 ⇒ 改一个数
/// 得先找半天 ✗）。现在**凡是托底的事都在这一个文件里**：几何 / 视觉 / 动效 / 落点数学。
///
/// 2026-12-30 升级为纯 GPU Render-Server 驱动（`CALayer` + `CASpringAnimation` + `evenOdd` 中空阴影遮罩），
/// 与程序坞 `DockPuckHostView` 同构：
/// - 撤掉在 `RingGlassSurface` 内二次嵌套的 `.glassEffect(.clear)` 与 SwiftUI 逐帧 `.offset` + 双层离屏 `.shadow`，
///   滑移全程交由 WindowServer 60/120Hz 独立推进（`0.00 ms/frame` 主线程开销），连按 Tab / 悬停横扫从 GPU `presentation()` 无缝接力；
/// - 外圈双层阴影通过 `evenOdd` 遮罩镂空舌头内部并补齐半透明衰减系数，保持与原版一致的亮白通透（浅色）与高稳态烟熏玻璃（深色）；
/// - 严格保留三条既有契约：`visible` 换环当帧显隐零淡出、`animation == nil` 时瞬时落位零飞入、
///   以及 `animationValue` 不变而 `offsetX` 随退出槽收拢变化时实时紧贴跟位。
struct Puck: View {
    /// 启动环（实感亮玻璃）vs 未启动环（稍轻透的冷雾玻璃）—— 共享同一套 GPU 玻璃滑块实现，
    /// 以后调整滑块几何/弧面内影/受光唇/阴影，**只改这一个视图**即可同步生效。
    enum Style: Equatable {
        case running
        case launch

        var palette: PanelColors.PuckPalette {
            switch self {
            case .running: return PanelColors.puckPaletteRunning
            case .launch:  return PanelColors.puckPaletteLaunch
            }
        }
    }

    /// 材质档位（默认主环 `.running`）
    var style: Style = .running
    /// 目标格的横坐标（条带内容坐标系；用 `Self.offsetX(appIndex:)` 算）
    let offsetX: CGFloat
    /// 入场升起量（与"选中那一格"同源同值 ⇒ 两者永远同步）
    let entryRise: CGFloat
    /// 是否可见（换环时当帧显隐，不做动画）
    let visible: Bool
    /// 滑的动效（`PanelController.selectionAnimation(PanelMotion.slide)`；开局第一帧给 nil）
    let animation: Animation?
    /// 动效的**观察值** = 当前选中格（值一变就重跑弹簧）
    let animationValue: Int

    /// 第 `appIndex` 格的落点 X。**唯一来源在 `RingGrid`**（与命中/图标中心同一个算式 ✓）
    static func offsetX(appIndex: Int) -> CGFloat {
        RingGrid.puckOffsetX(appIndex: appIndex,
                             icon: PanelMetrics.icon,
                             gap: PanelMetrics.iconGap)
    }

    var body: some View {
        let iconSize = PanelMetrics.icon
        let puckHeight = PanelMetrics.puckHeight
        let cornerRadius = PanelMetrics.rPuck
        let bleed = max(puckHeight - iconSize, 0) * 0.5 + 28
        PanelPuckRepresentable(
            style: style,
            iconSize: iconSize,
            puckHeight: puckHeight,
            cornerRadius: cornerRadius,
            offsetX: offsetX,
            entryRise: entryRise,
            visible: visible,
            isAnimated: animation != nil,
            animationValue: animationValue,
            bleed: bleed
        )
        .padding(-bleed)
        .allowsHitTesting(false)
    }
}

private struct PanelPuckRepresentable: NSViewRepresentable {
    let style: Puck.Style
    let iconSize: CGFloat
    let puckHeight: CGFloat
    let cornerRadius: CGFloat
    let offsetX: CGFloat
    let entryRise: CGFloat
    let visible: Bool
    let isAnimated: Bool
    let animationValue: Int
    let bleed: CGFloat

    func makeNSView(context: Context) -> PanelPuckHostView {
        let view = PanelPuckHostView(frame: .zero)
        view.update(
            style: style,
            iconSize: iconSize,
            puckHeight: puckHeight,
            cornerRadius: cornerRadius,
            offsetX: offsetX,
            entryRise: entryRise,
            visible: visible,
            isAnimated: isAnimated,
            animationValue: animationValue,
            bleed: bleed,
            isInitial: true
        )
        return view
    }

    func updateNSView(_ nsView: PanelPuckHostView, context: Context) {
        nsView.update(
            style: style,
            iconSize: iconSize,
            puckHeight: puckHeight,
            cornerRadius: cornerRadius,
            offsetX: offsetX,
            entryRise: entryRise,
            visible: visible,
            isAnimated: isAnimated,
            animationValue: animationValue,
            bleed: bleed,
            isInitial: false
        )
    }
}

private final class PanelPuckHostView: NSView {
    private static let shadowBleed: CGFloat = 28

    private let rootLayer = CALayer()
    private let puckGroupLayer = CALayer()
    private let shadowContainerLayer = CALayer()
    private let shadowKnockoutMask = CAShapeLayer()
    private let liftShadowLayer = CALayer()
    private let contactShadowLayer = CALayer()
    private let surfaceLayer = CAGradientLayer()
    private let legacyDomeLayer: CAGradientLayer?
    private let lipLayer = CALayer()
    private let lipMaskLayer = CAGradientLayer()
    private let bellyLayer = CAGradientLayer()

    private var currentStyle: Puck.Style = .running
    private var lastAppliedStyle: Puck.Style? = nil
    private var lastDark: Bool? = nil
    private var lastAppliedGain: CGFloat = -1
    private var lastScale: CGFloat = 0

    private var lastPuckSize: CGSize = .zero
    private var lastCornerRadius: CGFloat = -1
    private var lastVisible: Bool = false
    private var lastAnimationValue: Int? = nil
    private var lastTargetPosition: CGPoint = .zero
    private var hasPositioned: Bool = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        if #available(macOS 26.0, *) {
            self.legacyDomeLayer = nil
        } else {
            let dome = CAGradientLayer()
            dome.startPoint = CGPoint(x: 0.5, y: 0.0)
            dome.endPoint = CGPoint(x: 0.5, y: 1.0)
            self.legacyDomeLayer = dome
        }
        super.init(frame: frameRect)

        rootLayer.masksToBounds = false
        rootLayer.isGeometryFlipped = true
        layer = rootLayer
        wantsLayer = true
        clipsToBounds = false

        puckGroupLayer.masksToBounds = false
        puckGroupLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        puckGroupLayer.allowsGroupOpacity = false
        puckGroupLayer.opacity = 0

        shadowContainerLayer.masksToBounds = false
        shadowContainerLayer.backgroundColor = nil
        shadowKnockoutMask.fillRule = .evenOdd
        shadowKnockoutMask.fillColor = NSColor.black.cgColor
        shadowContainerLayer.mask = shadowKnockoutMask

        liftShadowLayer.masksToBounds = false
        liftShadowLayer.backgroundColor = nil

        contactShadowLayer.masksToBounds = false
        contactShadowLayer.backgroundColor = nil

        surfaceLayer.cornerCurve = .continuous
        surfaceLayer.masksToBounds = true
        surfaceLayer.borderWidth = 0.75
        surfaceLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        surfaceLayer.endPoint = CGPoint(x: 0.5, y: 1.0)

        bellyLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        bellyLayer.endPoint = CGPoint(x: 0.5, y: 1.0)

        lipLayer.cornerCurve = .continuous
        lipLayer.borderWidth = 1.0
        lipLayer.backgroundColor = nil

        lipMaskLayer.colors = [NSColor.black.cgColor, NSColor.clear.cgColor]
        lipMaskLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        lipMaskLayer.endPoint = CGPoint(x: 0.5, y: 0.5)
        lipLayer.mask = lipMaskLayer

        if let legacyDomeLayer {
            surfaceLayer.addSublayer(legacyDomeLayer)
        }
        surfaceLayer.addSublayer(bellyLayer)
        surfaceLayer.addSublayer(lipLayer)

        shadowContainerLayer.addSublayer(liftShadowLayer)
        shadowContainerLayer.addSublayer(contactShadowLayer)
        puckGroupLayer.addSublayer(shadowContainerLayer)
        puckGroupLayer.addSublayer(surfaceLayer)
        rootLayer.addSublayer(puckGroupLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncScaleIfNeeded()
        applyColors(force: true)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncScaleIfNeeded()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors(force: true)
    }

    private func syncScaleIfNeeded() {
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        guard abs(scale - lastScale) > 0.01 else { return }
        lastScale = scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.contentsScale = scale
        puckGroupLayer.contentsScale = scale
        shadowContainerLayer.contentsScale = scale
        shadowKnockoutMask.contentsScale = scale
        liftShadowLayer.contentsScale = scale
        contactShadowLayer.contentsScale = scale
        surfaceLayer.contentsScale = scale
        legacyDomeLayer?.contentsScale = scale
        lipLayer.contentsScale = scale
        lipMaskLayer.contentsScale = scale
        bellyLayer.contentsScale = scale
        CATransaction.commit()
    }

    private func applyColors(force: Bool = false) {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let gain = CGFloat(DebugFlags.puckBrightness)
        guard force
            || lastDark != isDark
            || lastAppliedStyle != currentStyle
            || abs(lastAppliedGain - gain) > 0.001 else {
            return
        }
        lastDark = isDark
        lastAppliedStyle = currentStyle
        lastAppliedGain = gain

        let palette = currentStyle.palette
        var topCG = NSColor.white.cgColor
        var bottomCG = NSColor.white.cgColor
        var lipCG = NSColor.white.cgColor
        var borderCG = NSColor.white.cgColor
        var bellyCG = NSColor.clear.cgColor
        var domeCG = NSColor.clear.cgColor
        var contactShadowColor = NSColor.black.cgColor
        var contactShadowAlpha: Float = isDark ? 0.30 : 0.16

        effectiveAppearance.performAsCurrentDrawingAppearance {
            topCG = NSColor(palette.top).cgColor
            bottomCG = NSColor(palette.bottom).cgColor
            lipCG = NSColor(palette.lip).cgColor
            borderCG = NSColor(palette.border).cgColor
            bellyCG = NSColor(palette.bellyShadow).cgColor
            if legacyDomeLayer != nil {
                domeCG = NSColor(PanelColors.puckLegacyDome).cgColor
            }
            if let resolved = NSColor(PanelColors.puckContactShadow).usingColorSpace(.sRGB) {
                contactShadowAlpha = Float(resolved.alphaComponent)
                contactShadowColor = resolved.withAlphaComponent(1).cgColor
            }
        }

        let liftSpec = PanelElevation.puck.shadow
        let bodyShadowFactor: Float = {
            let base: Float = isDark ? 0.72 : 0.65
            return currentStyle == .launch ? base * 0.80 : base
        }()
        let liftAlpha = Float(isDark ? liftSpec.dark : liftSpec.light) * bodyShadowFactor
        let attenuatedContactAlpha = contactShadowAlpha * bodyShadowFactor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaceLayer.colors = [topCG, bottomCG]
        surfaceLayer.borderColor = borderCG
        lipLayer.borderColor = lipCG
        bellyLayer.colors = [NSColor.clear.cgColor, bellyCG]
        legacyDomeLayer?.colors = [domeCG, NSColor.clear.cgColor]

        contactShadowLayer.shadowColor = contactShadowColor
        contactShadowLayer.shadowOpacity = attenuatedContactAlpha
        contactShadowLayer.shadowRadius = 1.8
        contactShadowLayer.shadowOffset = CGSize(width: 0, height: 1.0)

        liftShadowLayer.shadowColor = NSColor.black.cgColor
        liftShadowLayer.shadowOpacity = liftAlpha
        liftShadowLayer.shadowRadius = liftSpec.radius
        liftShadowLayer.shadowOffset = CGSize(width: 0, height: liftSpec.y)
        CATransaction.commit()
    }

    @discardableResult
    private func syncGeometry(size: CGSize, cornerRadius: CGFloat) -> Bool {
        let clampedR = min(max(cornerRadius, 0), min(size.width, size.height) * 0.5)
        let sizeChanged = abs(size.width - lastPuckSize.width) > 0.25
            || abs(size.height - lastPuckSize.height) > 0.25
        let radiusChanged = abs(clampedR - lastCornerRadius) > 0.25
        guard sizeChanged || radiusChanged else { return false }

        lastPuckSize = size
        lastCornerRadius = clampedR
        let bounds = CGRect(origin: .zero, size: size)
        let shadowPath = CGPath(roundedRect: bounds, cornerWidth: clampedR, cornerHeight: clampedR, transform: nil)
        let bleed = Self.shadowBleed
        let shadowContainerFrame = CGRect(
            x: -bleed,
            y: -bleed,
            width: size.width + bleed * 2,
            height: size.height + bleed * 2
        )
        let shadowContainerBounds = CGRect(origin: .zero, size: shadowContainerFrame.size)
        let innerRect = CGRect(origin: CGPoint(x: bleed, y: bleed), size: size)
        let knockoutPath = CGMutablePath()
        knockoutPath.addRect(shadowContainerBounds)
        knockoutPath.addRoundedRect(in: innerRect, cornerWidth: clampedR, cornerHeight: clampedR)
        let bellyH = min(8.0, size.height)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        puckGroupLayer.bounds = bounds
        shadowContainerLayer.frame = shadowContainerFrame
        shadowKnockoutMask.frame = shadowContainerBounds
        shadowKnockoutMask.path = knockoutPath
        liftShadowLayer.frame = innerRect
        liftShadowLayer.shadowPath = shadowPath
        contactShadowLayer.frame = innerRect
        contactShadowLayer.shadowPath = shadowPath
        surfaceLayer.frame = bounds
        surfaceLayer.cornerRadius = clampedR
        legacyDomeLayer?.frame = CGRect(x: 0, y: 0, width: size.width, height: size.height * 0.44)
        lipLayer.frame = bounds
        lipLayer.cornerRadius = clampedR
        lipMaskLayer.frame = bounds
        bellyLayer.frame = CGRect(x: 0, y: size.height - bellyH, width: size.width, height: bellyH)
        CATransaction.commit()
        return true
    }

    private static func makeSlideSpring(from: CGPoint, to: CGPoint) -> CASpringAnimation {
        let spec = PanelMotion.slideSpring
        let omega = 2.0 * Double.pi / max(spec.response, 0.01)
        let anim = CASpringAnimation(keyPath: "position")
        anim.mass = 1.0
        anim.stiffness = CGFloat(omega * omega)
        anim.damping = CGFloat(2.0 * spec.dampingFraction * omega)
        anim.initialVelocity = 0
        anim.fromValue = NSValue(point: from)
        anim.toValue = NSValue(point: to)
        anim.duration = anim.settlingDuration
        anim.isRemovedOnCompletion = true
        return anim
    }

    func update(
        style: Puck.Style,
        iconSize: CGFloat,
        puckHeight: CGFloat,
        cornerRadius: CGFloat,
        offsetX: CGFloat,
        entryRise: CGFloat,
        visible: Bool,
        isAnimated: Bool,
        animationValue: Int,
        bleed: CGFloat,
        isInitial: Bool
    ) {
        syncScaleIfNeeded()
        currentStyle = style
        applyColors(force: lastDark == nil)

        let puckSize = CGSize(width: iconSize, height: puckHeight)
        let geometryChanged = syncGeometry(size: puckSize, cornerRadius: cornerRadius)

        let targetPos = CGPoint(
            x: bleed + offsetX + iconSize * 0.5,
            y: bleed + iconSize * 0.5 + entryRise
        )
        let wasVisible = lastVisible
        let prevAnimValue = lastAnimationValue
        lastVisible = visible
        lastAnimationValue = animationValue

        // 严格遵守契约：`visible` 换环显隐必须当帧生效，绝不做淡出动画
        if !visible {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            puckGroupLayer.removeAnimation(forKey: "puckPos")
            puckGroupLayer.position = targetPos
            puckGroupLayer.opacity = 0
            CATransaction.commit()
            lastTargetPosition = targetPos
            hasPositioned = true
            return
        }

        let posChanged = !hasPositioned
            || hypot(targetPos.x - lastTargetPosition.x, targetPos.y - lastTargetPosition.y) > 0.25
        let animValueChanged = (prevAnimValue != nil && prevAnimValue != animationValue)
        let shouldAnimateSlide = isAnimated
            && !isInitial
            && hasPositioned
            && wasVisible
            && animValueChanged
            && !geometryChanged
            && posChanged

        if shouldAnimateSlide {
            let fromPos = puckGroupLayer.presentation()?.position ?? puckGroupLayer.position
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            puckGroupLayer.position = targetPos
            puckGroupLayer.opacity = 1
            CATransaction.commit()

            if MotionPolicy.reduced {
                let anim = CABasicAnimation(keyPath: "position")
                anim.fromValue = NSValue(point: fromPos)
                anim.toValue = NSValue(point: targetPos)
                anim.duration = 0.16
                anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                anim.isRemovedOnCompletion = true
                puckGroupLayer.add(anim, forKey: "puckPos")
            } else {
                puckGroupLayer.add(Self.makeSlideSpring(from: fromPos, to: targetPos), forKey: "puckPos")
            }
        } else if posChanged || !wasVisible || isInitial || geometryChanged {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            puckGroupLayer.removeAnimation(forKey: "puckPos")
            puckGroupLayer.position = targetPos
            puckGroupLayer.opacity = 1
            CATransaction.commit()
        }

        lastTargetPosition = targetPos
        hasPositioned = true
    }
}
