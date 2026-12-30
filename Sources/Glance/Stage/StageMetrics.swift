import AppKit
import GlanceCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 拖拽负载协议

enum StageDragPayload {
    static let slotPrefix = "slot:"
    static let windowPrefix = "win:"

    static func encodeSlot(_ id: UUID) -> String {
        "\(slotPrefix)\(id.uuidString)"
    }

    static func encodeWindow(_ wid: CGWindowID) -> String {
        "\(windowPrefix)\(wid)"
    }

    enum Decoded: Equatable {
        case slot(UUID)
        case window(CGWindowID)
    }

    static func decode(_ raw: String) -> Decoded? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(slotPrefix) {
            let uuidString = String(trimmed.dropFirst(slotPrefix.count))
            guard let id = UUID(uuidString: uuidString) else { return nil }
            return .slot(id)
        }
        if trimmed.hasPrefix(windowPrefix) {
            let numString = String(trimmed.dropFirst(windowPrefix.count))
            guard let wid = UInt32(numString) else { return nil }
            return .window(CGWindowID(wid))
        }
        return nil
    }

    static func load(from providers: [NSItemProvider], completion: @escaping (Decoded?) -> Void) {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else {
            completion(nil)
            return
        }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            let text = object as? String
            let decoded = text.flatMap(Self.decode)
            DispatchQueue.main.async {
                completion(decoded)
            }
        }
    }
}

// MARK: - 度量与动效常数

enum StageMetrics {
    // 面板与容器共心嵌套圆角（4pt 网格：外框圆角 - 内边距 = 内组件圆角）
    static let topBarRadius: CGFloat = 14
    static let topBarItemRadius: CGFloat = 8
    static let controlRadius: CGFloat = 8
    static let keycapRadius: CGFloat = 5
    static let canvasRadius: CGFloat = 20
    static let canvasInnerRadius: CGFloat = 12
    static let slotRadius: CGFloat = 12
    static let poolTrayRadius: CGFloat = 20
    static let poolCardRadius: CGFloat = 10
    static let toastRadius: CGFloat = 16
    static let pillRadius: CGFloat = 999

    // 间距与呼吸留白（严格 4pt 网格）
    static let screenEdgeMargin: CGFloat = 24
    static let stackSpacing: CGFloat = 12
    static let canvasBezelPadding: CGFloat = 8
    static let poolCardWidth: CGFloat = 152
    static let poolCardHeight: CGFloat = 92
    static let poolCardSpacing: CGFloat = 8
    static let poolTrayPadX: CGFloat = 12
    static let poolTrayPadY: CGFloat = 10

    // 黄金三层画布占比（放大画布成为视觉主角）
    static let canvasWidthFraction: CGFloat = 0.86
    static let canvasHeightFraction: CGFloat = 0.72
    static let verticalChromeReserve: CGFloat = 264
    static let minCanvasWidth: CGFloat = 480
    static let minCanvasHeight: CGFloat = 280

    // 分割线命中与把手尺寸
    static let dividerHitBand: CGFloat = 18
    static let dividerPillThicknessIdle: CGFloat = 4
    static let dividerPillThicknessActive: CGFloat = 5
    static let dividerPillLengthIdle: CGFloat = 34
    static let dividerPillLengthHover: CGFloat = 42
    static let dividerPillLengthDrag: CGFloat = 50

    // 模板微缩略图尺寸
    static let templateGlyphSize = CGSize(width: 18, height: 12)

    // 统一动效（同源 Glance PanelMotion 临界阻尼弹簧）
    static var selectAnimation: Animation? {
        MotionPolicy.animation(PanelMotion.select)
    }

    static var liquidMorphSpring: Animation? {
        MotionPolicy.animation(.spring(response: 0.34, dampingFraction: 0.78))
    }

    /// 仅中间窗口/徽标使用的纯 Z 轴景深浮现弹簧（零上下滑移，顶底栏与其他组件保持原地稳固）。
    static func entranceMorphAnimation(index: Int) -> Animation? {
        let clampedIndex = max(0, min(index, 5))
        return MotionPolicy.animation(
            .spring(response: 0.34, dampingFraction: 0.88).delay(Double(clampedIndex) * 0.012)
        )
    }

    /// 退场时中间窗口轻柔退回景深（与窗口淡出同步）。
    static var depthExitAnimation: Animation? {
        MotionPolicy.animation(.easeOut(duration: 0.14))
    }

    static var slideAnimation: Animation? {
        MotionPolicy.animation(PanelMotion.slide)
    }

    static var hoverAnimation: Animation? {
        MotionPolicy.animation(.spring(response: 0.18, dampingFraction: 1.0))
    }

    static var quickFade: Animation? {
        MotionPolicy.animation(.easeOut(duration: 0.16))
    }

    /// 按语境屏尺寸与纵横比计算画布外框尺寸。
    static func canvasOuterSize(in container: CGSize, aspectRatio: CGFloat) -> CGSize {
        let safeAspect = max(0.75, min(4.2, aspectRatio.isFinite ? aspectRatio : 16.0 / 10.0))
        let maxW = max(minCanvasWidth, (container.width - screenEdgeMargin * 2) * canvasWidthFraction)
        let fractionMaxH = (container.height - screenEdgeMargin * 2) * canvasHeightFraction
        let budgetMaxH = max(minCanvasHeight, container.height - verticalChromeReserve)
        let maxH = max(minCanvasHeight, min(fractionMaxH, budgetMaxH))
        let innerMaxW = max(200, maxW - canvasBezelPadding * 2)
        let innerMaxH = max(140, maxH - canvasBezelPadding * 2)

        let fitW: CGFloat
        let fitH: CGFloat
        if innerMaxW / innerMaxH > safeAspect {
            fitH = innerMaxH
            fitW = fitH * safeAspect
        } else {
            fitW = innerMaxW
            fitH = fitW / safeAspect
        }
        return CGSize(
            width: (fitW + canvasBezelPadding * 2).rounded(),
            height: (fitH + canvasBezelPadding * 2).rounded()
        )
    }

    /// 底部一体化活窗托盘最大宽度：与画布形成克制的视觉呼应，避免 94% 贴边巨条喧宾夺主。
    static func poolTrayMaxWidth(in containerWidth: CGFloat, canvasOuterWidth: CGFloat) -> CGFloat {
        let maxAllowed = max(560, containerWidth - screenEdgeMargin * 2)
        let ideal = max(canvasOuterWidth + 160, containerWidth * 0.78)
        return min(maxAllowed, max(620, ideal)).rounded()
    }

    /// 将桌面真实间隙按画布缩放比例映射为预览画布像素间隙。
    static func previewGap(for preset: StageGapPreset, canvasInnerWidth: CGFloat, usableWidth: CGFloat) -> CGFloat {
        guard preset != .none else { return 0 }
        let ratio = canvasInnerWidth / max(usableWidth, 1)
        let scaled = (preset.points * ratio).rounded()
        return max(preset == .cozy ? 4 : 7, min(12, scaled))
    }
}

// MARK: - 动态色板（与 PanelColors 同源，避免离屏 colorScheme 滞后）

enum StageColors {
    private static func dynamic(_ light: NSColor, _ dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }

    private static func white(_ alpha: CGFloat) -> NSColor {
        NSColor(white: 1, alpha: alpha)
    }

    private static func ink(_ alpha: CGFloat) -> NSColor {
        NSColor(srgbRed: 22 / 255, green: 22 / 255, blue: 28 / 255, alpha: alpha)
    }

    private static func slate(_ level: CGFloat, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: level / 255, green: (level + 1.5) / 255, blue: (level + 4) / 255, alpha: alpha)
    }

    static let backdropVeilCenter = dynamic(
        NSColor(srgbRed: 234 / 255, green: 238 / 255, blue: 244 / 255, alpha: 0.74),
        NSColor(srgbRed: 16 / 255, green: 18 / 255, blue: 24 / 255, alpha: 0.72)
    )
    static let backdropVeilEdge = dynamic(
        NSColor(srgbRed: 218 / 255, green: 224 / 255, blue: 234 / 255, alpha: 0.85),
        NSColor(srgbRed: 10 / 255, green: 12 / 255, blue: 17 / 255, alpha: 0.85)
    )

    static let canvasWellFill = dynamic(ink(0.08), slate(12, alpha: 0.44))

    static let slotFilledBg = PanelColors.thumbBg
    static let slotBlueprintBg = dynamic(slate(244, alpha: 0.88), slate(24, alpha: 0.86))
    static let slotBlueprintSelectedBg = dynamic(white(0.96), slate(32, alpha: 0.90))
    static let slotEmptyFill = dynamic(white(0.42), slate(30, alpha: 0.38))
    static let slotEmptyBorder = dynamic(ink(0.20), white(0.14))
    static let slotCardBorder = dynamic(ink(0.11), white(0.06))

    static let glassFillTop = dynamic(white(0.64), slate(30, alpha: 0.66))
    static let glassFillBottom = dynamic(white(0.52), slate(20, alpha: 0.58))
    static let canvasFrameFillTop = dynamic(white(0.76), slate(26, alpha: 0.78))
    static let canvasFrameFillBottom = dynamic(white(0.66), slate(18, alpha: 0.72))

    /// Stage 专属玻璃边线与顶唇（深色大幅收轻，避免复用主环 `white(0.24)` + 原生 `.glassEffect(.regular)`
    /// 叠出多层亮白线框；逻辑同 `PopoverGlassBackdrop` 2026-12-22 病例）。
    static let glassBorder = dynamic(NSColor.black.withAlphaComponent(0.09), white(0.08))
    static let glassLiveLip = dynamic(white(0.36), NSColor.clear)
    static let glassFrameLip = dynamic(white(0.36), white(0.045))

    /// 中性液态玻璃滑块令牌（顶栏内置布局 / 缝隙三段 / 筛选 / 聚焦屏域共用，取代高饱和蓝 + 0.36 乳白雾）：
    /// 仅「应用到桌面 ⌘↩」与选中画布槽保留系统强调蓝，避免深色顶栏出现廉价塑料蓝块。
    static let liquidPillTop = dynamic(white(0.92), white(0.15))
    static let liquidPillBottom = dynamic(white(0.78), white(0.09))
    static let liquidPillLip = dynamic(white(0.95), white(0.16))
    static let liquidPillBorder = dynamic(ink(0.09), white(0.10))
    static let liquidPillShadow = dynamic(
        NSColor.black.withAlphaComponent(0.10),
        NSColor.black.withAlphaComponent(0.28)
    )

    static let hairline = dynamic(ink(0.11), white(0.08))
    static let subtleTrack = dynamic(NSColor.black.withAlphaComponent(0.07),
                                     white(0.065))
    static let recessedTrackBorder = dynamic(ink(0.055), white(0.045))
    static let switchTrackOff = dynamic(ink(0.16), white(0.15))
    static let pillHoverBg = dynamic(NSColor.black.withAlphaComponent(0.06),
                                     white(0.08))

    static let microBadgeBg = dynamic(ink(0.055), white(0.07))
    static let microBadgeBorder = dynamic(ink(0.09), white(0.07))
    static let slotMicroToolbarBg = dynamic(white(0.76), white(0.07))
    static let slotMicroToolbarBorder = dynamic(ink(0.09), white(0.08))
    static let exposeCapsuleBg = Color(nsColor: NSColor(srgbRed: 18 / 255, green: 20 / 255, blue: 26 / 255, alpha: 0.68))
    static let exposeCapsuleBorder = Color.white.opacity(0.14)

    static let keycapBg = dynamic(ink(0.06), white(0.08))
    static let keycapBorder = dynamic(ink(0.12), white(0.09))

    static let dividerPillIdle = dynamic(ink(0.30), white(0.42))
    static let dividerPillActive = dynamic(ink(0.62), white(0.88))
    static let dividerPillBorder = dynamic(white(0.50), NSColor.black.withAlphaComponent(0.25))

    static let cardScrimBottom = NSColor.black.withAlphaComponent(0.68)
    static let cardScrimMid = NSColor.black.withAlphaComponent(0.22)

    static let poolCardBorder = dynamic(ink(0.10), white(0.07))
    static let poolCardHoverBorder = dynamic(ink(0.20), white(0.20))

    static let textPrimary = PanelColors.txt1
    static let textSecondary = PanelColors.txt2
    static let textOnCard = Color.white.opacity(0.94)

    /// 最小尺寸极限提醒色（琥珀 `#FF9F0A`）
    static let limitAmber = Color(red: 1.0, green: 159.0 / 255.0, blue: 10.0 / 255.0)
    /// ⇧-多选待合并槽的青蓝高亮
    static let multiSelectCyan = Color(red: 50.0 / 255.0, green: 173.0 / 255.0, blue: 230.0 / 255.0)
}

// MARK: - 自适应液态玻璃容器（同源 Glance RingGlassSurface）

/// 自适应内容尺寸的液态玻璃表面：
/// - `useLiveGlass == true`（默认）：
///   - macOS 26+：复用原生 `.glassEffect(.regular, in: shape)` + 稳态渐变 + 顶受光唇 + 底弧内影 + 折光边 + 双层外投影；
///   - macOS 14–25：回退 `NSVisualEffectView(.hudWindow)` + 同源稳态玻璃与光学补偿层。
/// - `useLiveGlass == false`：使用同源纯 GPU `StageFrostedFrameBackdrop`（零 `.glassEffect`、零 `NSVisualEffectView`），
///   专用于内部已被大面积不透明内容盖住的画布外框，消除 4K 无效实时玻璃过绘。
struct StageGlassSurface<Content: View>: View {
    let cornerRadius: CGFloat
    var epoch: Int = 0
    var compactShadow: Bool = false
    var useLiveGlass: Bool = true
    var overrideBorderColor: Color? = nil
    var tintOverlay: Color? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        if !useLiveGlass {
            content()
                .background {
                    StageFrostedFrameBackdrop(
                        cornerRadius: cornerRadius,
                        compactShadow: compactShadow,
                        overrideBorderColor: overrideBorderColor,
                        tintOverlay: tintOverlay
                    )
                    .equatable()
                }
        } else if #available(macOS 26.0, *) {
            content()
                .background {
                    StageGlassBackdrop(
                        cornerRadius: cornerRadius,
                        compactShadow: compactShadow,
                        overrideBorderColor: overrideBorderColor,
                        tintOverlay: tintOverlay,
                        epoch: epoch
                    )
                    .equatable()
                }
        } else {
            content()
                .background {
                    StageGlassLegacyBackdrop(
                        cornerRadius: cornerRadius,
                        compactShadow: compactShadow,
                        overrideBorderColor: overrideBorderColor,
                        tintOverlay: tintOverlay,
                        epoch: epoch
                    )
                    .equatable()
                }
                .clipShape(shape)
        }
    }
}

private struct StageFrostedFrameBackdrop: View, Equatable {
    let cornerRadius: CGFloat
    let compactShadow: Bool
    let overrideBorderColor: Color?
    let tintOverlay: Color?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let liftShadow = compactShadow ? PanelColors.ringGlassLiftShadowCompact : PanelColors.ringGlassLiftShadow
        let liftRadius: CGFloat = compactShadow ? 8 : 14
        let liftY: CGFloat = compactShadow ? 3 : 6

        shape
            .fill(LinearGradient(
                colors: [StageColors.canvasFrameFillTop, StageColors.canvasFrameFillBottom],
                startPoint: .top,
                endPoint: .bottom
            ))
            .overlay {
                if let tintOverlay {
                    shape.fill(tintOverlay)
                }
            }
            .overlay(
                shape.strokeBorder(
                    LinearGradient(colors: [StageColors.glassFrameLip, .clear], startPoint: .top, endPoint: .center),
                    lineWidth: 0.75
                )
            )
            .overlay(alignment: .bottom) {
                LinearGradient(
                    colors: [.clear, PanelColors.ringGlassBellyShadow.opacity(0.55)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 6)
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(overrideBorderColor ?? StageColors.glassBorder, lineWidth: 0.65))
            .allowsHitTesting(false)
            .shadow(color: PanelColors.ringGlassContactShadow, radius: 1.8, x: 0, y: 1)
            .shadow(color: liftShadow, radius: liftRadius, x: 0, y: liftY)
    }
}

@available(macOS 26.0, *)
private struct StageGlassBackdrop: View, Equatable {
    let cornerRadius: CGFloat
    let compactShadow: Bool
    let overrideBorderColor: Color?
    let tintOverlay: Color?
    let epoch: Int

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let liftShadow = compactShadow ? PanelColors.ringGlassLiftShadowCompact : PanelColors.ringGlassLiftShadow
        let liftRadius: CGFloat = compactShadow ? 8 : 14
        let liftY: CGFloat = compactShadow ? 3 : 6

        shape
            .fill(LinearGradient(
                colors: [StageColors.glassFillTop, StageColors.glassFillBottom],
                startPoint: .top,
                endPoint: .bottom
            ))
            .overlay {
                if let tintOverlay {
                    shape.fill(tintOverlay)
                }
            }
            .overlay(
                shape.strokeBorder(
                    LinearGradient(colors: [StageColors.glassLiveLip, .clear], startPoint: .top, endPoint: .center),
                    lineWidth: 0.75
                )
            )
            .overlay(alignment: .bottom) {
                LinearGradient(
                    colors: [.clear, PanelColors.ringGlassBellyShadow.opacity(0.55)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 6)
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(overrideBorderColor ?? StageColors.glassBorder, lineWidth: 0.5))
            .allowsHitTesting(false)
            .glassEffect(.regular, in: shape)
            .shadow(color: PanelColors.ringGlassContactShadow, radius: 1.8, x: 0, y: 1)
            .shadow(color: liftShadow, radius: liftRadius, x: 0, y: liftY)
    }
}

private struct StageGlassLegacyBackdrop: View, Equatable {
    let cornerRadius: CGFloat
    let compactShadow: Bool
    let overrideBorderColor: Color?
    let tintOverlay: Color?
    let epoch: Int

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let liftShadow = compactShadow ? PanelColors.ringGlassLiftShadowCompact : PanelColors.ringGlassLiftShadow
        let liftRadius: CGFloat = compactShadow ? 8 : 14
        let liftY: CGFloat = compactShadow ? 3 : 6

        let fresnel = LinearGradient(
            stops: [
                .init(color: PanelColors.puckLegacyFresnelPeak, location: 0.0),
                .init(color: PanelColors.puckLegacyFresnelMid, location: 0.34),
                .init(color: PanelColors.puckLegacyFresnelMid, location: 0.66),
                .init(color: PanelColors.puckLegacyFresnelPeak, location: 1.0),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )

        ZStack {
            StageHudBlurView(cornerRadius: cornerRadius)
                .id(epoch)
            shape
                .fill(LinearGradient(
                    colors: [StageColors.glassFillTop, StageColors.glassFillBottom],
                    startPoint: .top,
                    endPoint: .bottom
                ))
            if let tintOverlay {
                shape.fill(tintOverlay)
            }
            VStack(spacing: 0) {
                LinearGradient(colors: [PanelColors.puckLegacyDome, .clear],
                               startPoint: .top,
                               endPoint: .bottom)
                    .frame(height: 18)
                Spacer(minLength: 0)
            }
            shape
                .inset(by: 1.0)
                .strokeBorder(PanelColors.puckLegacyInnerCaustic, lineWidth: 1.2)
                .blur(radius: 0.7)
            shape.strokeBorder(fresnel, lineWidth: 1.0)
            shape.strokeBorder(overrideBorderColor ?? StageColors.glassBorder, lineWidth: 0.65)
        }
        .clipShape(shape)
        .allowsHitTesting(false)
        .shadow(color: PanelColors.ringGlassContactShadow, radius: 1.8, x: 0, y: 1)
        .shadow(color: liftShadow, radius: liftRadius, x: 0, y: liftY)
    }
}

private struct StageHudBlurView: NSViewRepresentable {
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.layer?.cornerRadius != cornerRadius {
            nsView.layer?.cornerRadius = cornerRadius
        }
    }
}

// MARK: - 通用图标与微缩略图组件

/// 轻量 App 图标：小尺寸走 `smallImage`（零主线程 XPC），大尺寸走 `image`，并监听后台图标补齐通知。
struct StageAppIcon: View {
    let pid: pid_t
    let bundleID: String?
    let size: CGFloat
    var iconEpoch: Int = 0

    var body: some View {
        let _ = iconEpoch
        let art = IconProvider.art(for: pid, bundleID: bundleID)
        let nsImage = size <= 28 ? art.smallImage : art.image
        Image(nsImage: nsImage)
            .resizable()
            .renderingMode(.original)
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }
}

/// 根据 `StageSplitTree` 实时绘制的 `18×12pt` 模板几何微缩略图。
struct StageTemplateMiniGlyph: View {
    let tree: StageSplitTree
    let isActive: Bool
    var size: CGSize = StageMetrics.templateGlyphSize

    var body: some View {
        let slots = tree.flatten(in: CGRect(origin: .zero, size: size), gap: 1.5)
        ZStack(alignment: .topLeading) {
            ForEach(slots) { slot in
                RoundedRectangle(cornerRadius: 1.8, style: .continuous)
                    .fill(isActive ? StageColors.textPrimary.opacity(0.92) : StageColors.textSecondary.opacity(0.55))
                    .frame(
                        width: max(2, slot.pixelRect.width),
                        height: max(2, slot.pixelRect.height)
                    )
                    .offset(x: slot.pixelRect.minX, y: slot.pixelRect.minY)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

/// 统一键帽签名组件：用于快捷键提示、槽位序号徽标与底部操作栏键帽。
struct StageKeycap: View {
    let text: String
    var inverted: Bool = false

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(inverted ? Color.white.opacity(0.92) : StageColors.textSecondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: StageMetrics.keycapRadius, style: .continuous)
                    .fill(inverted ? Color.white.opacity(0.20) : StageColors.keycapBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: StageMetrics.keycapRadius, style: .continuous)
                    .strokeBorder(inverted ? Color.white.opacity(0.26) : StageColors.keycapBorder, lineWidth: 0.65)
            )
            .fixedSize()
    }
}

// MARK: - 悬停光标辅助

private final class StageCursorRectNSView: NSView {
    var cursor: NSCursor?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if let cursor {
            addCursorRect(bounds, cursor: cursor)
        }
    }
}

private struct StageCursorRectView: NSViewRepresentable {
    let cursor: NSCursor?
    let forceActive: Bool

    final class Coordinator {
        var wasForceActive = false
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> StageCursorRectNSView {
        let view = StageCursorRectNSView()
        view.cursor = cursor
        if forceActive, let cursor {
            cursor.set()
            context.coordinator.wasForceActive = true
        }
        return view
    }

    func updateNSView(_ nsView: StageCursorRectNSView, context: Context) {
        if nsView.cursor !== cursor {
            nsView.cursor = cursor
            nsView.window?.invalidateCursorRects(for: nsView)
        }

        let wasActive = context.coordinator.wasForceActive
        if forceActive && !wasActive {
            cursor?.set()
        } else if !forceActive && wasActive {
            let isInside = nsView.window.map { window in
                let point = nsView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                return nsView.bounds.contains(point)
            } ?? false
            if isInside {
                cursor?.set()
                nsView.window?.invalidateCursorRects(for: nsView)
            } else {
                NSCursor.arrow.set()
            }
        }
        context.coordinator.wasForceActive = forceActive
    }

    static func dismantleNSView(_ nsView: StageCursorRectNSView, coordinator: Coordinator) {
        if coordinator.wasForceActive {
            NSCursor.arrow.set()
        }
    }
}

private struct StageCursorModifier: ViewModifier {
    let cursor: NSCursor?
    let forceActive: Bool

    func body(content: Content) -> some View {
        content.background(
            StageCursorRectView(cursor: cursor, forceActive: forceActive)
        )
    }
}

extension View {
    func stageCursor(_ cursor: NSCursor?, forceActive: Bool = false) -> some View {
        modifier(StageCursorModifier(cursor: cursor, forceActive: forceActive))
    }
}

// MARK: - 常驻单实例液态形变滑块（零销毁重建、永不闪现、120Hz 体积守恒微拉伸）

struct StageLiquidItemFrameKey<ID: Hashable>: PreferenceKey {
    static var defaultValue: [ID: CGRect] { [:] }

    static func reduce(value: inout [ID: CGRect], nextValue: () -> [ID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// 常驻在轨道底层的纯 GPU Render-Server 液态玻璃滑块（`CALayer` + `CASpringAnimation`）：
/// - 靠 `PreferenceKey` 在同一布局帧获取目标精确 `CGRect`，彻底绕开 `.glassEffect` / `.popover` 下 `matchedGeometryEffect` 失效闪现；
/// - 滑行、宽窄弹性形变与投影路径全程由 WindowServer GPU Render-Server 以原生 60/120Hz 独立推进（`0.00 ms/frame` 主线程开销），
///   切模板时即使画布槽位正在排布，顶栏滑块也绝不掉帧或出现 `85ms` 中段卡顿；
/// - 首次出现及 `snapToken` 短窗口内原地瞬定，连点切模板时从当前 GPU `presentation()` 帧无缝接力。
struct StageLiquidSlidingPill: View {
    let targetRect: CGRect?
    let cornerRadius: CGFloat
    var fillOpacity: Double = 0.15
    var borderOpacity: Double = 0.44
    var showShadow: Bool = true
    /// 新会话呈现令牌：每次变化时在短窗口内瞬定就位，覆盖跨屏/回收恢复后 `PreferenceKey` 延迟 1 帧落地的坐标变化，
    /// 避免开场横向飞入，同时绝不吞掉用户随后主动点击时的液态弹性动画。
    var snapToken: UInt64 = 0

    var body: some View {
        StageLiquidPillRepresentable(
            targetRect: targetRect,
            cornerRadius: cornerRadius,
            showShadow: showShadow,
            snapToken: snapToken
        )
        .allowsHitTesting(false)
    }
}

private struct StageLiquidPillRepresentable: NSViewRepresentable {
    let targetRect: CGRect?
    let cornerRadius: CGFloat
    let showShadow: Bool
    let snapToken: UInt64

    func makeNSView(context: Context) -> StageLiquidPillHostView {
        let view = StageLiquidPillHostView(frame: .zero)
        view.update(
            targetRect: targetRect,
            cornerRadius: cornerRadius,
            showShadow: showShadow,
            snapToken: snapToken,
            isInitial: true
        )
        return view
    }

    func updateNSView(_ nsView: StageLiquidPillHostView, context: Context) {
        nsView.update(
            targetRect: targetRect,
            cornerRadius: cornerRadius,
            showShadow: showShadow,
            snapToken: snapToken,
            isInitial: false
        )
    }
}

private final class StageLiquidPillHostView: NSView {
    /// 对应 `response = 0.28s, dampingFraction = 0.86` 的硬件弹簧参数：
    /// `ω = 2π / 0.28 ≈ 22.44`, `stiffness = ω² ≈ 503.5`, `damping = 2ζω ≈ 38.60`。
    private static let springStiffness: CGFloat = 503.5
    private static let springDamping: CGFloat = 38.60

    private let rootLayer = CALayer()
    private let shadowLayer = CALayer()
    private let pillLayer = CAGradientLayer()
    private let lipLayer = CAGradientLayer()

    private var lastTargetRect: CGRect = .zero
    private var lastCornerRadius: CGFloat = 8
    private var lastShowShadow: Bool = true
    private var lastSnapToken: UInt64 = 0
    private var snapDeadline: CFAbsoluteTime = 0
    private var isVisible: Bool = false
    private var lastDark: Bool? = nil
    private var lastScale: CGFloat = 0

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        rootLayer.masksToBounds = false
        rootLayer.isGeometryFlipped = true
        layer = rootLayer
        wantsLayer = true
        clipsToBounds = false

        shadowLayer.masksToBounds = false
        shadowLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowRadius = 3.0
        shadowLayer.shadowOffset = CGSize(width: 0, height: 1.0)
        shadowLayer.opacity = 0

        pillLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        pillLayer.cornerCurve = .continuous
        pillLayer.masksToBounds = true
        pillLayer.borderWidth = 0.6
        pillLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        pillLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        pillLayer.opacity = 0

        lipLayer.anchorPoint = CGPoint(x: 0.5, y: 0.0)
        lipLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        lipLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        lipLayer.locations = [0.0, 0.14, 0.86, 1.0]
        pillLayer.addSublayer(lipLayer)

        rootLayer.addSublayer(shadowLayer)
        rootLayer.addSublayer(pillLayer)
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
        shadowLayer.contentsScale = scale
        pillLayer.contentsScale = scale
        lipLayer.contentsScale = scale
        CATransaction.commit()
    }

    private func applyColors(force: Bool = false) {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        guard force || lastDark != isDark else { return }
        lastDark = isDark

        let topCG: CGColor
        let bottomCG: CGColor
        let lipCG: CGColor
        let borderCG: CGColor
        let shadowAlpha: Float

        if isDark {
            topCG = NSColor(white: 1, alpha: 0.15).cgColor
            bottomCG = NSColor(white: 1, alpha: 0.09).cgColor
            lipCG = NSColor(white: 1, alpha: 0.18).cgColor
            borderCG = NSColor(white: 1, alpha: 0.10).cgColor
            shadowAlpha = 0.28
        } else {
            topCG = NSColor(white: 1, alpha: 0.92).cgColor
            bottomCG = NSColor(white: 1, alpha: 0.78).cgColor
            lipCG = NSColor(white: 1, alpha: 0.96).cgColor
            borderCG = NSColor(srgbRed: 22 / 255, green: 22 / 255, blue: 28 / 255, alpha: 0.09).cgColor
            shadowAlpha = 0.10
        }
        let clearLip = NSColor(white: 1, alpha: 0).cgColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.colors = [topCG, bottomCG]
        pillLayer.borderColor = borderCG
        lipLayer.colors = [clearLip, lipCG, lipCG, clearLip]
        shadowLayer.shadowOpacity = lastShowShadow ? shadowAlpha : 0
        CATransaction.commit()
    }

    private static func makeSpring(keyPath: String, from: Any, to: Any) -> CASpringAnimation {
        let anim = CASpringAnimation(keyPath: keyPath)
        anim.mass = 1.0
        anim.stiffness = springStiffness
        anim.damping = springDamping
        anim.initialVelocity = 0
        anim.fromValue = from
        anim.toValue = to
        anim.duration = anim.settlingDuration
        anim.isRemovedOnCompletion = true
        return anim
    }

    func update(
        targetRect: CGRect?,
        cornerRadius: CGFloat,
        showShadow: Bool,
        snapToken: UInt64,
        isInitial: Bool
    ) {
        syncScaleIfNeeded()
        if lastShowShadow != showShadow {
            lastShowShadow = showShadow
            applyColors(force: true)
        } else if lastDark == nil {
            applyColors(force: true)
        }

        if isInitial {
            lastSnapToken = snapToken
            snapDeadline = 0
        } else if snapToken != lastSnapToken {
            lastSnapToken = snapToken
            snapDeadline = CFAbsoluteTimeGetCurrent() + 0.12
        }

        let r = max(0, cornerRadius)
        let shouldSnap = isInitial || CFAbsoluteTimeGetCurrent() < snapDeadline

        guard let rect = targetRect, rect.width > 0.5, rect.height > 0.5 else {
            guard isVisible else { return }
            isVisible = false
            lastTargetRect = .zero
            if shouldSnap {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                pillLayer.removeAllAnimations()
                shadowLayer.removeAllAnimations()
                lipLayer.removeAllAnimations()
                pillLayer.opacity = 0
                shadowLayer.opacity = 0
                CATransaction.commit()
            } else {
                animateOpacity(to: 0, duration: 0.14)
            }
            return
        }

        let rectChanged = abs(rect.minX - lastTargetRect.minX) > 0.5
            || abs(rect.minY - lastTargetRect.minY) > 0.5
            || abs(rect.width - lastTargetRect.width) > 0.5
            || abs(rect.height - lastTargetRect.height) > 0.5
        let radiusChanged = abs(r - lastCornerRadius) > 0.25

        let targetPos = CGPoint(x: rect.midX, y: rect.midY)
        let targetBounds = CGRect(origin: .zero, size: rect.size)
        let clampedR = min(r, min(rect.width, rect.height) * 0.5)
        let targetPath = CGPath(roundedRect: targetBounds, cornerWidth: clampedR, cornerHeight: clampedR, transform: nil)
        let lipPos = CGPoint(x: rect.width * 0.5, y: 0.5)
        let lipBounds = CGRect(x: 0, y: 0, width: rect.width, height: 1.0)

        // 首次出现或处于会话切换瞬定窗内：原地落位（零从 (0,0) 飞入）
        if shouldSnap || !isVisible {
            let wasHidden = !isVisible
            isVisible = true
            lastTargetRect = rect
            lastCornerRadius = r

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pillLayer.removeAllAnimations()
            shadowLayer.removeAllAnimations()
            lipLayer.removeAllAnimations()
            pillLayer.position = targetPos
            pillLayer.bounds = targetBounds
            pillLayer.cornerRadius = clampedR
            shadowLayer.position = targetPos
            shadowLayer.bounds = targetBounds
            shadowLayer.shadowPath = targetPath
            lipLayer.position = lipPos
            lipLayer.bounds = lipBounds
            if shouldSnap || !wasHidden {
                pillLayer.opacity = 1
                shadowLayer.opacity = 1
            }
            CATransaction.commit()

            if wasHidden && !shouldSnap {
                animateOpacity(to: 1, duration: 0.14)
            }
            return
        }

        guard rectChanged || radiusChanged else { return }
        lastTargetRect = rect
        lastCornerRadius = r

        if MotionPolicy.reduced {
            let fromPos = pillLayer.presentation()?.position ?? pillLayer.position
            let fromBounds = pillLayer.presentation()?.bounds ?? pillLayer.bounds
            let fromPath = shadowLayer.presentation()?.shadowPath ?? shadowLayer.shadowPath ?? targetPath
            let fromLipPos = lipLayer.presentation()?.position ?? lipLayer.position
            let fromLipBounds = lipLayer.presentation()?.bounds ?? lipLayer.bounds

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pillLayer.position = targetPos
            pillLayer.bounds = targetBounds
            pillLayer.cornerRadius = clampedR
            shadowLayer.position = targetPos
            shadowLayer.bounds = targetBounds
            shadowLayer.shadowPath = targetPath
            lipLayer.position = lipPos
            lipLayer.bounds = lipBounds
            CATransaction.commit()

            let makeBasic: (String, Any, Any) -> CABasicAnimation = { keyPath, from, to in
                let a = CABasicAnimation(keyPath: keyPath)
                a.fromValue = from
                a.toValue = to
                a.duration = 0.14
                a.timingFunction = CAMediaTimingFunction(name: .easeOut)
                return a
            }
            pillLayer.add(makeBasic("position", NSValue(point: fromPos), NSValue(point: targetPos)), forKey: "pillPos")
            pillLayer.add(makeBasic("bounds", NSValue(rect: fromBounds), NSValue(rect: targetBounds)), forKey: "pillBounds")
            shadowLayer.add(makeBasic("position", NSValue(point: fromPos), NSValue(point: targetPos)), forKey: "pillPos")
            shadowLayer.add(makeBasic("bounds", NSValue(rect: fromBounds), NSValue(rect: targetBounds)), forKey: "pillBounds")
            shadowLayer.add(makeBasic("shadowPath", fromPath, targetPath), forKey: "pillPath")
            lipLayer.add(makeBasic("position", NSValue(point: fromLipPos), NSValue(point: lipPos)), forKey: "lipPos")
            lipLayer.add(makeBasic("bounds", NSValue(rect: fromLipBounds), NSValue(rect: lipBounds)), forKey: "lipBounds")
            return
        }

        let fromPos = pillLayer.presentation()?.position ?? pillLayer.position
        let fromBounds = pillLayer.presentation()?.bounds ?? pillLayer.bounds
        let fromPath = shadowLayer.presentation()?.shadowPath ?? shadowLayer.shadowPath ?? targetPath
        let fromLipPos = lipLayer.presentation()?.position ?? lipLayer.position
        let fromLipBounds = lipLayer.presentation()?.bounds ?? lipLayer.bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.position = targetPos
        pillLayer.bounds = targetBounds
        pillLayer.cornerRadius = clampedR
        shadowLayer.position = targetPos
        shadowLayer.bounds = targetBounds
        shadowLayer.shadowPath = targetPath
        lipLayer.position = lipPos
        lipLayer.bounds = lipBounds
        CATransaction.commit()

        pillLayer.add(Self.makeSpring(keyPath: "position", from: NSValue(point: fromPos), to: NSValue(point: targetPos)), forKey: "pillPos")
        pillLayer.add(Self.makeSpring(keyPath: "bounds", from: NSValue(rect: fromBounds), to: NSValue(rect: targetBounds)), forKey: "pillBounds")
        shadowLayer.add(Self.makeSpring(keyPath: "position", from: NSValue(point: fromPos), to: NSValue(point: targetPos)), forKey: "pillPos")
        shadowLayer.add(Self.makeSpring(keyPath: "bounds", from: NSValue(rect: fromBounds), to: NSValue(rect: targetBounds)), forKey: "pillBounds")
        shadowLayer.add(Self.makeSpring(keyPath: "shadowPath", from: fromPath, to: targetPath), forKey: "pillPath")
        lipLayer.add(Self.makeSpring(keyPath: "position", from: NSValue(point: fromLipPos), to: NSValue(point: lipPos)), forKey: "lipPos")
        lipLayer.add(Self.makeSpring(keyPath: "bounds", from: NSValue(rect: fromLipBounds), to: NSValue(rect: lipBounds)), forKey: "lipBounds")
    }

    private func animateOpacity(to value: Float, duration: CFTimeInterval) {
        let from = pillLayer.presentation()?.opacity ?? pillLayer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.opacity = value
        shadowLayer.opacity = value
        CATransaction.commit()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = value
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        pillLayer.add(fade, forKey: "pillOpacity")
        shadowLayer.add(fade, forKey: "pillOpacity")
    }
}
