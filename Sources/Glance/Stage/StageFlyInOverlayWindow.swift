import AppKit
import CoreGraphics
import QuartzCore
import SwiftUI

/// 单张 GPU 飞入代理卡的几何与图标规格。
struct StageFlyInCardSpec {
    let slotID: UUID
    let slotIndex: Int
    /// 起始矩形（以 `screen.frame` 为原点的顶左 SwiftUI 坐标，来自 `stageOverlayRoot` PreferenceKey）
    let startRectInScreenTopLeft: CGRect
    /// 目标矩形（全局 Quartz 顶左坐标，来自 `StageSlotRect.pixelRect`）
    let targetRectQuartz: CGRect
    let pid: pid_t
    let bundleID: String?
}

/// 120Hz Render-Server 纯 `CALayer`「各槽独立飞入」浮窗：
/// - 全程零 `NSVisualEffectView` 动态缩放、零无 `shadowPath` 动态阴影、100% Core Animation 合成；
/// - 前半程实心磨砂遮盖后台 AX 搬窗与二轮再平衡，后半程顺滑融化透出桌面真实窗口；
/// - 支持 `retarget(finalRectsQuartz:)` 在飞行途中平滑续接二轮再平衡修正后的精确落点。
@MainActor
final class StageFlyInOverlayWindow: NSPanel {
    private let canvasView = StageFlyInCanvasView()
    private var generation: UInt64 = 0
    private var cleanupWorkItem: DispatchWorkItem?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        animationBehavior = .none
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false

        canvasView.autoresizingMask = [.width, .height]
        contentView = canvasView
    }

    func play(specs: [StageFlyInCardSpec], on screen: NSScreen) {
        cleanupWorkItem?.cancel()
        cleanupWorkItem = nil
        generation &+= 1
        let gen = generation

        guard !specs.isEmpty else {
            cancel()
            return
        }

        setFrame(screen.frame, display: true)
        alphaValue = 1.0
        orderFrontRegardless()

        let scale = backingScaleFactor > 0 ? backingScaleFactor : screen.backingScaleFactor
        let primaryHeight = WindowEnumerator.primaryScreenHeight()
        let maxDelay = canvasView.play(
            specs: specs,
            screenFrame: screen.frame,
            primaryHeight: primaryHeight,
            backingScale: max(1, scale)
        )

        let cleanupDelay = MotionPolicy.reduced ? 0.16 : (maxDelay + 0.34)
        scheduleCleanup(after: cleanupDelay)
    }

    func retarget(finalRectsQuartz: [UUID: CGRect]) {
        guard !finalRectsQuartz.isEmpty, isVisible else { return }
        let primaryHeight = WindowEnumerator.primaryScreenHeight()
        let didRetarget = canvasView.retarget(
            finalRectsQuartz: finalRectsQuartz,
            primaryHeight: primaryHeight
        )
        if didRetarget {
            scheduleCleanup(after: 0.28)
        }
    }

    private func scheduleCleanup(after delay: TimeInterval) {
        cleanupWorkItem?.cancel()
        let gen = generation
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen else { return }
                self.cleanupWorkItem = nil
                self.canvasView.clear()
                self.orderOut(nil)
            }
        }
        cleanupWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func cancel() {
        cleanupWorkItem?.cancel()
        cleanupWorkItem = nil
        generation &+= 1
        canvasView.clear()
        orderOut(nil)
    }
}

// MARK: - 纯 Core Animation 渲染画布

private final class StageFlyInCanvasView: NSView {
    private static let sheenHeight: CGFloat = 26
    private static let opacityDuration: CFTimeInterval = 0.29
    private static let retargetThreshold: CGFloat = 3.0

    private final class CardEntry {
        let slotID: UUID
        let cardLayer: CALayer
        let sheenLayer: CAGradientLayer
        let tintLayer: CAGradientLayer?
        let iconLayer: CALayer
        var targetRectLocal: CGRect

        init(
            slotID: UUID,
            cardLayer: CALayer,
            sheenLayer: CAGradientLayer,
            tintLayer: CAGradientLayer?,
            iconLayer: CALayer,
            targetRectLocal: CGRect
        ) {
            self.slotID = slotID
            self.cardLayer = cardLayer
            self.sheenLayer = sheenLayer
            self.tintLayer = tintLayer
            self.iconLayer = iconLayer
            self.targetRectLocal = targetRectLocal
        }
    }

    private let rootLayer = CALayer()
    private var entries: [UUID: CardEntry] = [:]
    private var activeScreenFrame: CGRect = .zero

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        rootLayer.masksToBounds = false
        layer = rootLayer
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func clear() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        entries.removeAll(keepingCapacity: false)
        CATransaction.commit()
    }

    @discardableResult
    func play(
        specs: [StageFlyInCardSpec],
        screenFrame: CGRect,
        primaryHeight: CGFloat,
        backingScale: CGFloat
    ) -> TimeInterval {
        clear()
        activeScreenFrame = screenFrame

        let sorted = specs.sorted { $0.slotIndex < $1.slotIndex }
        let isDark = isDarkAppearance()
        let cardBgColor = resolveCGColor(
            StageColors.slotBlueprintBg,
            fallback: isDark
                ? NSColor(srgbRed: 30 / 255, green: 31.5 / 255, blue: 34 / 255, alpha: 0.84)
                : NSColor(srgbRed: 244 / 255, green: 245.5 / 255, blue: 248 / 255, alpha: 0.88)
        )
        let cardBorderColor = resolveCGColor(
            StageColors.slotCardBorder,
            fallback: isDark
                ? NSColor(white: 1.0, alpha: 0.14)
                : NSColor(srgbRed: 22 / 255, green: 22 / 255, blue: 28 / 255, alpha: 0.12)
        )
        let sheenTopAlpha: CGFloat = isDark ? 0.14 : 0.30
        let sheenColors: [CGColor] = [
            NSColor(white: 1.0, alpha: sheenTopAlpha).cgColor,
            NSColor(white: 1.0, alpha: 0.0).cgColor,
        ]
        let now = CACurrentMediaTime()
        let reduced = MotionPolicy.reduced
        var maxDelay: TimeInterval = 0

        for (orderIdx, spec) in sorted.enumerated() {
            let startRect = Self.localRect(
                fromScreenTopLeft: spec.startRectInScreenTopLeft,
                screenHeight: screenFrame.height
            )
            let endRect = Self.localRect(
                fromQuartz: spec.targetRectQuartz,
                screenFrame: screenFrame,
                primaryHeight: primaryHeight
            )

            let startBounds = CGRect(x: 0, y: 0, width: startRect.width, height: startRect.height)
            let endBounds = CGRect(x: 0, y: 0, width: endRect.width, height: endRect.height)
            let startCenter = CGPoint(x: startRect.midX, y: startRect.midY)
            let endCenter = CGPoint(x: endRect.midX, y: endRect.midY)

            let iconSize = min(max(min(startRect.width, startRect.height) * 0.26, 36), 74)
            let art = IconProvider.art(for: spec.pid, bundleID: spec.bundleID)
            let tintNS = IconTint.color(for: art.smallImage, key: IconTint.key(bundleID: spec.bundleID, pid: spec.pid))
                ?? NSColor.controlAccentColor
            let tintBaseCG = tintNS.usingColorSpace(.sRGB)?.cgColor ?? tintNS.cgColor

            let cardLayer = CALayer()
            cardLayer.cornerRadius = StageMetrics.slotRadius
            cardLayer.cornerCurve = .continuous
            cardLayer.masksToBounds = true
            cardLayer.backgroundColor = cardBgColor
            cardLayer.borderColor = cardBorderColor
            cardLayer.borderWidth = 0.75
            cardLayer.contentsScale = backingScale

            // 顶缘轻受光层（非翻转坐标系下 y = height 为顶边）
            let sheenLayer = CAGradientLayer()
            sheenLayer.colors = sheenColors
            sheenLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
            sheenLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
            sheenLayer.contentsScale = backingScale

            // 仅暗色模式叠加极轻 App 主色微晕；浅色模式不创建该层避免白底色渍感与冗余合成开销
            let tintAlpha: CGFloat = isDark ? 0.10 : 0.0
            let tintLayer: CAGradientLayer?
            if tintAlpha > 0.001 {
                let tintRadius = max(iconSize * 1.9, 96)
                let tintDiameter = tintRadius * 2
                let layer = CAGradientLayer()
                layer.type = .radial
                layer.colors = [
                    tintBaseCG.copy(alpha: tintAlpha) ?? tintBaseCG,
                    tintBaseCG.copy(alpha: 0.0) ?? tintBaseCG,
                ]
                layer.startPoint = CGPoint(x: 0.5, y: 0.5)
                layer.endPoint = CGPoint(x: 1.0, y: 1.0)
                layer.bounds = CGRect(x: 0, y: 0, width: tintDiameter, height: tintDiameter)
                layer.contentsScale = backingScale
                cardLayer.addSublayer(layer)
                tintLayer = layer
            } else {
                tintLayer = nil
            }

            // 高清居中 App 图标（独立 position 跟踪卡片中心，杜绝宽高比变形）
            let iconLayer = CALayer()
            iconLayer.bounds = CGRect(x: 0, y: 0, width: iconSize, height: iconSize)
            iconLayer.contentsGravity = .resizeAspect
            iconLayer.contentsScale = backingScale
            iconLayer.contents = art.image.cgImage(forProposedRect: nil, context: nil, hints: nil) ?? art.image

            cardLayer.addSublayer(sheenLayer)
            cardLayer.addSublayer(iconLayer)
            rootLayer.addSublayer(cardLayer)

            let entry = CardEntry(
                slotID: spec.slotID,
                cardLayer: cardLayer,
                sheenLayer: sheenLayer,
                tintLayer: tintLayer,
                iconLayer: iconLayer,
                targetRectLocal: endRect
            )
            entries[spec.slotID] = entry

            let startSheenBounds = CGRect(x: 0, y: 0, width: startRect.width, height: Self.sheenHeight)
            let endSheenBounds = CGRect(x: 0, y: 0, width: endRect.width, height: Self.sheenHeight)
            let startSheenPos = CGPoint(x: startRect.width / 2, y: startRect.height - Self.sheenHeight / 2)
            let endSheenPos = CGPoint(x: endRect.width / 2, y: endRect.height - Self.sheenHeight / 2)
            let startInnerCenter = CGPoint(x: startRect.width / 2, y: startRect.height / 2)
            let endInnerCenter = CGPoint(x: endRect.width / 2, y: endRect.height / 2)

            if reduced {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cardLayer.bounds = endBounds
                cardLayer.position = endCenter
                sheenLayer.bounds = endSheenBounds
                sheenLayer.position = endSheenPos
                tintLayer?.position = endInnerCenter
                iconLayer.position = endInnerCenter
                iconLayer.transform = CATransform3DIdentity
                cardLayer.opacity = 1.0
                CATransaction.commit()

                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = Float(1.0)
                fade.toValue = Float(0.0)
                fade.duration = 0.12
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                fade.fillMode = .forwards
                fade.isRemovedOnCompletion = false

                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cardLayer.opacity = 0.0
                CATransaction.commit()
                cardLayer.add(fade, forKey: "stage.flyIn.reducedFade")
                continue
            }

            let delay = min(0.08, Double(orderIdx) * 0.020)
            maxDelay = max(maxDelay, delay)
            let beginTime = now + delay
            let endIconTransform = CATransform3DMakeScale(1.14, 1.14, 1.0)

            // 1. 先提交初始值
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cardLayer.bounds = startBounds
            cardLayer.position = startCenter
            cardLayer.opacity = 1.0
            sheenLayer.bounds = startSheenBounds
            sheenLayer.position = startSheenPos
            tintLayer?.position = startInnerCenter
            iconLayer.position = startInnerCenter
            iconLayer.transform = CATransform3DIdentity
            CATransaction.commit()

            // 2. 构建轻快近临界阻尼（ζ ≈ 0.84）物理弹簧动画
            let cardPos = makeSpring(keyPath: "position", from: NSValue(point: startCenter), to: NSValue(point: endCenter), beginTime: beginTime, stiffness: 340, damping: 31)
            let cardBnd = makeSpring(keyPath: "bounds", from: NSValue(rect: startBounds), to: NSValue(rect: endBounds), beginTime: beginTime, stiffness: 340, damping: 31)
            let sheenBnd = makeSpring(keyPath: "bounds", from: NSValue(rect: startSheenBounds), to: NSValue(rect: endSheenBounds), beginTime: beginTime, stiffness: 340, damping: 31)
            let sheenPos = makeSpring(keyPath: "position", from: NSValue(point: startSheenPos), to: NSValue(point: endSheenPos), beginTime: beginTime, stiffness: 340, damping: 31)
            let tintPos = tintLayer != nil
                ? makeSpring(keyPath: "position", from: NSValue(point: startInnerCenter), to: NSValue(point: endInnerCenter), beginTime: beginTime, stiffness: 340, damping: 31)
                : nil
            let iconPos = makeSpring(keyPath: "position", from: NSValue(point: startInnerCenter), to: NSValue(point: endInnerCenter), beginTime: beginTime, stiffness: 340, damping: 31)
            let iconScale = makeSpring(keyPath: "transform", from: NSValue(caTransform3D: CATransform3DIdentity), to: NSValue(caTransform3D: endIconTransform), beginTime: beginTime, stiffness: 340, damping: 31)

            // 3. 交叉淡出曲线：前半程实心遮盖搬窗与再平衡，后半程融化透出真窗
            let opacityAnim = CAKeyframeAnimation(keyPath: "opacity")
            opacityAnim.values = [1.0, 1.0, 0.78, 0.0]
            opacityAnim.keyTimes = [0.0, 0.50, 0.74, 1.0]
            opacityAnim.timingFunctions = [
                CAMediaTimingFunction(name: .linear),
                CAMediaTimingFunction(name: .easeIn),
                CAMediaTimingFunction(name: .easeOut),
            ]
            opacityAnim.duration = Self.opacityDuration
            opacityAnim.beginTime = beginTime
            opacityAnim.fillMode = .both
            opacityAnim.isRemovedOnCompletion = false

            // 4. 提交终点 model 值（fillMode = .both 保证延迟期间停留在起点）
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cardLayer.bounds = endBounds
            cardLayer.position = endCenter
            cardLayer.opacity = 0.0
            sheenLayer.bounds = endSheenBounds
            sheenLayer.position = endSheenPos
            tintLayer?.position = endInnerCenter
            iconLayer.position = endInnerCenter
            iconLayer.transform = endIconTransform
            CATransaction.commit()

            cardLayer.add(cardPos, forKey: "stage.flyIn.position")
            cardLayer.add(cardBnd, forKey: "stage.flyIn.bounds")
            cardLayer.add(opacityAnim, forKey: "stage.flyIn.opacity")
            sheenLayer.add(sheenBnd, forKey: "stage.flyIn.bounds")
            sheenLayer.add(sheenPos, forKey: "stage.flyIn.position")
            if let tintLayer, let tintPos {
                tintLayer.add(tintPos, forKey: "stage.flyIn.position")
            }
            iconLayer.add(iconPos, forKey: "stage.flyIn.position")
            iconLayer.add(iconScale, forKey: "stage.flyIn.transform")
        }

        return maxDelay
    }

    @discardableResult
    func retarget(finalRectsQuartz: [UUID: CGRect], primaryHeight: CGFloat) -> Bool {
        guard !entries.isEmpty, !MotionPolicy.reduced else { return false }

        var didRetarget = false
        for (slotID, quartzRect) in finalRectsQuartz {
            guard let entry = entries[slotID] else { continue }
            let newTarget = Self.localRect(
                fromQuartz: quartzRect,
                screenFrame: activeScreenFrame,
                primaryHeight: primaryHeight
            )
            let old = entry.targetRectLocal
            let delta = max(
                abs(newTarget.minX - old.minX),
                abs(newTarget.minY - old.minY),
                abs(newTarget.width - old.width),
                abs(newTarget.height - old.height)
            )
            guard delta > Self.retargetThreshold else { continue }
            didRetarget = true
            entry.targetRectLocal = newTarget

            let presentationCard = entry.cardLayer.presentation()
            let curCard = presentationCard ?? entry.cardLayer
            let curSheen = entry.sheenLayer.presentation() ?? entry.sheenLayer
            let curTint = entry.tintLayer.map { $0.presentation() ?? $0 }
            let curIcon = entry.iconLayer.presentation() ?? entry.iconLayer

            let fromCardPos = curCard.position
            let fromCardBounds = curCard.bounds
            let fromSheenBounds = curSheen.bounds
            let fromSheenPos = curSheen.position
            let fromTintPos = curTint?.position
            let fromIconPos = curIcon.position
            let currentOpacity = max(0.0, min(1.0, presentationCard?.opacity ?? 1.0))

            let toCardPos = CGPoint(x: newTarget.midX, y: newTarget.midY)
            let toCardBounds = CGRect(x: 0, y: 0, width: newTarget.width, height: newTarget.height)
            let toSheenBounds = CGRect(x: 0, y: 0, width: newTarget.width, height: Self.sheenHeight)
            let toSheenPos = CGPoint(x: newTarget.width / 2, y: newTarget.height - Self.sheenHeight / 2)
            let toInnerCenter = CGPoint(x: newTarget.width / 2, y: newTarget.height / 2)

            let cardPos = makeSpring(keyPath: "position", from: NSValue(point: fromCardPos), to: NSValue(point: toCardPos), beginTime: 0, stiffness: 380, damping: 34)
            let cardBnd = makeSpring(keyPath: "bounds", from: NSValue(rect: fromCardBounds), to: NSValue(rect: toCardBounds), beginTime: 0, stiffness: 380, damping: 34)
            let sheenBnd = makeSpring(keyPath: "bounds", from: NSValue(rect: fromSheenBounds), to: NSValue(rect: toSheenBounds), beginTime: 0, stiffness: 380, damping: 34)
            let sheenPos = makeSpring(keyPath: "position", from: NSValue(point: fromSheenPos), to: NSValue(point: toSheenPos), beginTime: 0, stiffness: 380, damping: 34)
            let tintPos = fromTintPos.map {
                makeSpring(keyPath: "position", from: NSValue(point: $0), to: NSValue(point: toInnerCenter), beginTime: 0, stiffness: 380, damping: 34)
            }
            let iconPos = makeSpring(keyPath: "position", from: NSValue(point: fromIconPos), to: NSValue(point: toInnerCenter), beginTime: 0, stiffness: 380, damping: 34)

            // 续接淡出尾段：严格单调非增，绝不将已接近全透的卡片反向拉亮造成闪回
            let opacityTail = CAKeyframeAnimation(keyPath: "opacity")
            if currentOpacity > 0.08 {
                opacityTail.values = [currentOpacity, currentOpacity, 0.0]
                opacityTail.keyTimes = [0.0, 0.25, 1.0]
                opacityTail.timingFunctions = [
                    CAMediaTimingFunction(name: .linear),
                    CAMediaTimingFunction(name: .easeOut),
                ]
                opacityTail.duration = 0.24
            } else {
                opacityTail.values = [currentOpacity, 0.0]
                opacityTail.keyTimes = [0.0, 1.0]
                opacityTail.timingFunctions = [
                    CAMediaTimingFunction(name: .easeOut),
                ]
                opacityTail.duration = 0.08
            }
            opacityTail.fillMode = .both
            opacityTail.isRemovedOnCompletion = false

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            entry.cardLayer.position = toCardPos
            entry.cardLayer.bounds = toCardBounds
            entry.cardLayer.opacity = 0.0
            entry.sheenLayer.bounds = toSheenBounds
            entry.sheenLayer.position = toSheenPos
            entry.tintLayer?.position = toInnerCenter
            entry.iconLayer.position = toInnerCenter
            CATransaction.commit()

            entry.cardLayer.add(cardPos, forKey: "stage.flyIn.position")
            entry.cardLayer.add(cardBnd, forKey: "stage.flyIn.bounds")
            entry.cardLayer.add(opacityTail, forKey: "stage.flyIn.opacity")
            entry.sheenLayer.add(sheenBnd, forKey: "stage.flyIn.bounds")
            entry.sheenLayer.add(sheenPos, forKey: "stage.flyIn.position")
            if let tintLayer = entry.tintLayer, let tintPos {
                tintLayer.add(tintPos, forKey: "stage.flyIn.position")
            }
            entry.iconLayer.add(iconPos, forKey: "stage.flyIn.position")
        }

        return didRetarget
    }

    // MARK: - 坐标换算与弹簧工厂

    static func localRect(fromScreenTopLeft r: CGRect, screenHeight: CGFloat) -> CGRect {
        CGRect(
            x: r.minX,
            y: screenHeight - r.maxY,
            width: max(1, r.width),
            height: max(1, r.height)
        )
    }

    static func localRect(fromQuartz q: CGRect, screenFrame: CGRect, primaryHeight: CGFloat) -> CGRect {
        let appKitY = primaryHeight - q.maxY
        return CGRect(
            x: q.minX - screenFrame.minX,
            y: appKitY - screenFrame.minY,
            width: max(1, q.width),
            height: max(1, q.height)
        )
    }

    private func makeSpring(
        keyPath: String,
        from: Any,
        to: Any,
        beginTime: CFTimeInterval,
        stiffness: CGFloat,
        damping: CGFloat
    ) -> CASpringAnimation {
        let anim = CASpringAnimation(keyPath: keyPath)
        anim.mass = 1.0
        anim.stiffness = stiffness
        anim.damping = damping
        anim.initialVelocity = 0
        anim.fromValue = from
        anim.toValue = to
        anim.duration = anim.settlingDuration
        if beginTime > 0 {
            anim.beginTime = beginTime
        }
        anim.fillMode = .both
        anim.isRemovedOnCompletion = false
        return anim
    }

    private func isDarkAppearance() -> Bool {
        effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    private func resolveCGColor(_ color: Color, fallback: NSColor) -> CGColor {
        var resolved = fallback.usingColorSpace(.sRGB)?.cgColor ?? fallback.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let ns = NSColor(color)
            resolved = ns.usingColorSpace(.sRGB)?.cgColor ?? ns.cgColor
        }
        return resolved
    }
}
