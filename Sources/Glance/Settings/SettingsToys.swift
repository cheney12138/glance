import SwiftUI
import AppKit
import GlanceCore

// MARK: - 外观区实时交互预览条（响应颜色外观 / 高光效果 / App 间距）

/// 嵌在「外观」组底部的 1:1 比例微缩切换器舞台：
/// 严格复用 `PanelTokens.swift`（`puckPaletteRunning`、`ringGlass*`、`PanelElevation`、`PanelMotion`）真实设计 Token，
/// 鼠标划过小图标，1:1.25 竖向液态玻璃舌头实时滑行跟随；拖动「App 间距」、切「颜色外观」或拨动「高光效果」当场还原真环观感。
struct AppearanceRingToy: View {
    let clearance: Double
    let sheen: Bool
    let appearance: String

    @Environment(\.colorScheme) private var systemScheme
    @State private var selectedIndex = 2
    @State private var hoveredIndex: Int?

    private struct TileSpec: Identifiable {
        let id: Int
        let symbol: String
        let topColor: Color
        let bottomColor: Color
        let glowColor: Color
    }

    /// 严格按 `PanelTokens.swift` 在目标外观（浅 / 深）下解析出的实色快照，确保「颜色外观」强制切换时 100% 同步真实 Token。
    private struct ResolvedTokens {
        let isDark: Bool
        let ringTop: Color
        let ringBottom: Color
        let ringLip: Color
        let ringBorder: Color
        let ringBelly: Color
        let ringContactShadow: Color
        let ringLiftShadow: Color
        let puckTop: Color
        let puckBottom: Color
        let puckDome: Color
        let puckLip: Color
        let puckBorder: Color
        let puckBelly: Color
        let puckContactShadow: Color
        let puckLiftShadow: Color
        let iconShadow: Color

        static func resolve(isDark: Bool) -> ResolvedTokens {
            let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            let palette = PanelColors.puckPaletteRunning
            let puckLiftSpec = PanelElevation.puck.shadow
            let iconSpec = PanelElevation.icon.shadow

            var ringTop = Color.clear
            var ringBottom = Color.clear
            var ringLip = Color.clear
            var ringBorder = Color.clear
            var ringBelly = Color.clear
            var ringContactShadow = Color.clear
            var ringLiftShadow = Color.clear
            var puckTop = Color.clear
            var puckBottom = Color.clear
            var puckDome = Color.clear
            var puckLip = Color.clear
            var puckBorder = Color.clear
            var puckBelly = Color.clear
            var puckContactShadow = Color.clear

            let resolveColor: (Color) -> Color = { color in
                if let resolved = NSColor(color).usingColorSpace(.sRGB) {
                    return Color(nsColor: resolved)
                }
                return color
            }

            let work = {
                ringTop = resolveColor(PanelColors.ringGlassTop)
                ringBottom = resolveColor(PanelColors.ringGlassBottom)
                ringLip = resolveColor(PanelColors.ringGlassLip)
                ringBorder = resolveColor(PanelColors.ringGlassBorder)
                ringBelly = resolveColor(PanelColors.ringGlassBellyShadow)
                ringContactShadow = resolveColor(PanelColors.ringGlassContactShadow)
                ringLiftShadow = resolveColor(PanelColors.ringGlassLiftShadowCompact)
                puckTop = resolveColor(palette.top)
                puckBottom = resolveColor(palette.bottom)
                puckDome = resolveColor(PanelColors.puckLegacyDome)
                puckLip = resolveColor(palette.lip)
                puckBorder = resolveColor(palette.border)
                puckBelly = resolveColor(palette.bellyShadow)
                puckContactShadow = resolveColor(PanelColors.puckContactShadow)
            }
            if let appearance {
                appearance.performAsCurrentDrawingAppearance(work)
            } else {
                work()
            }

            return ResolvedTokens(
                isDark: isDark,
                ringTop: ringTop,
                ringBottom: ringBottom,
                ringLip: ringLip,
                ringBorder: ringBorder,
                ringBelly: ringBelly,
                ringContactShadow: ringContactShadow,
                ringLiftShadow: ringLiftShadow,
                puckTop: puckTop,
                puckBottom: puckBottom,
                puckDome: puckDome,
                puckLip: puckLip,
                puckBorder: puckBorder,
                puckBelly: puckBelly,
                puckContactShadow: puckContactShadow,
                puckLiftShadow: Color.black.opacity(isDark ? puckLiftSpec.dark : puckLiftSpec.light),
                iconShadow: Color.black.opacity(isDark ? iconSpec.dark : iconSpec.light)
            )
        }
    }

    private let tiles: [TileSpec] = [
        .init(id: 0, symbol: "terminal.fill", topColor: Color(red: 0.24, green: 0.27, blue: 0.34), bottomColor: Color(red: 0.13, green: 0.15, blue: 0.20), glowColor: Color(red: 0.38, green: 0.72, blue: 0.98)),
        .init(id: 1, symbol: "safari.fill", topColor: Color(red: 0.20, green: 0.58, blue: 0.96), bottomColor: Color(red: 0.10, green: 0.36, blue: 0.84), glowColor: Color(red: 0.28, green: 0.66, blue: 1.0)),
        .init(id: 2, symbol: "message.fill", topColor: Color(red: 0.24, green: 0.82, blue: 0.38), bottomColor: Color(red: 0.12, green: 0.64, blue: 0.24), glowColor: Color(red: 0.28, green: 0.84, blue: 0.44)),
        .init(id: 3, symbol: "doc.text.fill", topColor: Color(red: 0.96, green: 0.62, blue: 0.22), bottomColor: Color(red: 0.82, green: 0.41, blue: 0.12), glowColor: Color(red: 1.0, green: 0.68, blue: 0.28)),
        .init(id: 4, symbol: "music.note", topColor: Color(red: 0.95, green: 0.30, blue: 0.45), bottomColor: Color(red: 0.75, green: 0.16, blue: 0.32), glowColor: Color(red: 1.0, green: 0.38, blue: 0.54)),
    ]

    // 与真实 `PanelMetrics` 同比例缩微（ratio = 36 / 88 ≈ 0.409）：
    // · 图标 36pt，舌头宽 36pt × 高 46pt（竖向修长舌头，r = 9.8pt）
    // · 选中放大 1.14×、上浮 -3.4pt，下方自然露出晶亮舌头下巴
    private static let iconSize: CGFloat = 36
    private static let puckHeight: CGFloat = 46
    private static let puckRadius: CGFloat = 9.8
    private static let iconRadius: CGFloat = 8.1
    private static let iconLift: CGFloat = 3.4
    private static let rowPadX: CGFloat = 13
    private static let rowPadY: CGFloat = 11
    private static let ringRadius: CGFloat = 16

    private var activeIndex: Int { hoveredIndex ?? selectedIndex }

    private var effectiveDark: Bool {
        if appearance == AppearancePreference.dark { return true }
        if appearance == AppearancePreference.light { return false }
        return systemScheme == .dark
    }

    /// 真实 `iconGap = iconClearance + selectionOverflow` 按缩微比例等比映射，拖动滑杆整环均匀伸缩。
    private var scaledGap: CGFloat {
        let selectionOverflow = Self.iconSize * (PanelMetrics.iconScale - 1) * 0.5
        return CGFloat(clearance) * 0.41 + selectionOverflow
    }

    private var pitch: CGFloat { Self.iconSize + scaledGap }

    private var ringWidth: CGFloat {
        let count = CGFloat(tiles.count)
        return Self.rowPadX * 2 + count * Self.iconSize + max(0, count - 1) * scaledGap
    }

    private var ringHeight: CGFloat {
        Self.rowPadY * 2 + Self.iconSize
    }

    var body: some View {
        let tokens = ResolvedTokens.resolve(isDark: effectiveDark)
        let activeTile = tiles[min(max(activeIndex, 0), tiles.count - 1)]

        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("手感预览")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                Text(hoveredIndex != nil ? "指针跟随 · 间距 \(Int(clearance)) pt" : "划过图标 · 间距 \(Int(clearance)) pt")
                    .font(.system(size: 10.5))
                    .foregroundStyle(SettingsTheme.ink2)
                    .monospacedDigit()
            }

            Spacer(minLength: 8)

            // 直接呈现真实比例的微缩液态玻璃环，不再套多余外框
            miniRing(tokens: tokens, activeTile: activeTile)
                .animation(MotionPolicy.animation(PanelMotion.slide), value: clearance)
                .animation(MotionPolicy.animation(SettingsMotion.tint), value: sheen)
                .animation(MotionPolicy.animation(SettingsMotion.tint), value: effectiveDark)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(SettingsTheme.tabRail)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(SettingsTheme.hairline, lineWidth: SettingsMetrics.hairline)
                )
        )
        .padding(.bottom, 6)
    }

    /// 1:1 对齐 `RingGlassSurface` + `PuckView` + `PanelView.IconCell` 的微缩主环。
    private func miniRing(tokens: ResolvedTokens, activeTile: TileSpec) -> some View {
        let ringShape = RoundedRectangle(cornerRadius: Self.ringRadius, style: .continuous)
        let activeCenterX = Self.rowPadX + CGFloat(activeIndex) * pitch + Self.iconSize * 0.5

        return HStack(spacing: 0) {
            ForEach(tiles) { tile in
                miniIconCell(tile: tile, selected: tile.id == activeIndex, tokens: tokens)
            }
        }
        .background(alignment: .leading) {
            // 舌头固定与第 i 颗图标零误差同轴（x = scaledGap/2 + i * pitch），且不撑高 HStack 的 36pt 基准高
            miniPuck(tokens: tokens)
                .offset(x: scaledGap * 0.5 + CGFloat(activeIndex) * pitch)
                .animation(MotionPolicy.animation(PanelMotion.slide), value: activeIndex)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, Self.rowPadX - scaledGap * 0.5)
        .padding(.vertical, Self.rowPadY)
        .background {
            ZStack {
                // 1) 环玻璃晶面渐变（`PanelColors.ringGlassTop` → `ringGlassBottom`）
                ringShape
                    .fill(
                        LinearGradient(
                            colors: [tokens.ringTop, tokens.ringBottom],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                // 2) 选中图标本色柔光晕染（与 `SheenOverlay` 同源，高光开关关闭时淡出）
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                activeTile.glowColor.opacity(tokens.isDark ? 0.36 : 0.28),
                                activeTile.glowColor.opacity(0.0),
                            ],
                            center: .center,
                            startRadius: 3,
                            endRadius: 40
                        )
                    )
                    .frame(width: 80, height: 80)
                    .position(x: activeCenterX, y: ringHeight * 0.5)
                    .opacity(sheen ? 1 : 0)
                    .animation(MotionPolicy.animation(PanelMotion.slide), value: activeIndex)
                    .allowsHitTesting(false)

                // 3) 环底弧微内影（`ringGlassBellyShadow`）
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    LinearGradient(
                        colors: [.clear, tokens.ringBelly],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 6)
                }
                .clipShape(ringShape)
                .allowsHitTesting(false)

                // 4) 环顶渐隐受光唇（`ringGlassLip`）+ 外折光发丝边（`ringGlassBorder`）
                ringShape
                    .strokeBorder(tokens.ringLip, lineWidth: 0.75)
                    .mask(
                        LinearGradient(
                            colors: [.black, .clear],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
                    .allowsHitTesting(false)

                ringShape
                    .strokeBorder(tokens.ringBorder, lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
            .clipShape(ringShape)
            .shadow(color: tokens.ringContactShadow, radius: 1.5, y: 0.8)
            .shadow(color: tokens.ringLiftShadow, radius: 6, y: 3)
        }
        .frame(width: ringWidth, height: ringHeight)
    }

    /// 5 层光学结构微缩舌头（完全对齐 `PuckView.swift` 与 `PanelColors.puckPaletteRunning`）：
    /// 竖向修长胶囊体 + 晶面渐变 + 上半弧柔穹高光 + 底弧内影 + 0.75pt 折光边 + 上缘渐隐受光唇 + 双层紧贴/抬升投影。
    private func miniPuck(tokens: ResolvedTokens) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.puckRadius, style: .continuous)

        return ZStack {
            // 1) 晶面渐变底（浅色纯净透白 / 深色高稳态烟熏黑曜）+ 双层外投影
            shape
                .fill(
                    LinearGradient(
                        colors: [tokens.puckTop, tokens.puckBottom],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .shadow(color: tokens.puckContactShadow, radius: 1.3, y: 0.7)
                .shadow(color: tokens.puckLiftShadow, radius: 4.2, y: 2.8)

            // 2) 上半弧柔光穹顶（无桌面透射时补足晶面立体透亮感）
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [tokens.puckDome, .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: Self.puckHeight * 0.44)
                Spacer(minLength: 0)
            }
            .clipShape(shape)

            // 3) 底弧厚度内影（`palette.bellyShadow`）
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                LinearGradient(
                    colors: [.clear, tokens.puckBelly],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 5)
            }
            .clipShape(shape)

            // 4) 0.75pt 全周折光细边（`palette.border`）
            shape
                .strokeBorder(tokens.puckBorder, lineWidth: 0.75)

            // 5) 上半弧渐隐受光唇（`palette.lip` 仅亮在顶唇，非整圈硬白框）
            shape
                .strokeBorder(tokens.puckLip, lineWidth: 0.9)
                .mask(
                    LinearGradient(
                        colors: [.black, .clear],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
        }
        .frame(width: Self.iconSize, height: Self.puckHeight)
    }

    private func miniIconCell(tile: TileSpec, selected: Bool, tokens: ResolvedTokens) -> some View {
        let iconShape = RoundedRectangle(cornerRadius: Self.iconRadius, style: .continuous)

        return ZStack {
            iconShape
                .fill(
                    LinearGradient(
                        colors: [tile.topColor, tile.bottomColor],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    iconShape
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.32), .clear],
                                startPoint: .top,
                                endPoint: .center
                            ),
                            lineWidth: 0.5
                        )
                )
                .overlay(
                    Image(systemName: tile.symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                )
                .frame(width: Self.iconSize, height: Self.iconSize)
                .scaleEffect(selected ? PanelMetrics.iconScale : 1.0)
                .offset(y: selected ? -Self.iconLift : 0)
                .shadow(
                    color: selected ? tokens.iconShadow : Color.black.opacity(tokens.isDark ? 0.24 : 0.10),
                    radius: selected ? 3.5 : 1.4,
                    y: selected ? 3.0 : 1.0
                )
                .animation(MotionPolicy.animation(PanelMotion.select), value: selected)
        }
        .frame(width: pitch, height: Self.iconSize)
        .contentShape(Rectangle())
        .onHover { over in
            if over {
                hoveredIndex = tile.id
                selectedIndex = tile.id
            } else if hoveredIndex == tile.id {
                hoveredIndex = nil
            }
        }
        .onTapGesture {
            selectedIndex = tile.id
        }
    }
}

// MARK: - 实时预览板式小图景（芯片轨道 vs 多张预览卡）

/// 点击即可在「芯片轨道」与「多张预览卡」之间切换，同时以微缩示意呼应下方的帧率状态。
struct TrayLayoutToy: View {
    @Binding var useChipRail: Bool
    let fps: Int

    @State private var selectedChip = 0
    /// 版式切换的入场系数(2026-11-25):0.35 → 1。参数驱动 ⇒ 系统开着「减弱动态效果」也照演 ✓
    @State private var layoutReveal: Double = 1
    @Namespace private var chipNS

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(fps > 0 ? Color.green : SettingsTheme.ink2.opacity(0.45))
                        .frame(width: 6, height: 6)
                    Text(useChipRail ? "芯片轨道模式" : "多卡平铺模式")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SettingsTheme.ink)
                }
                Text(fps > 0 ? "实况预览 \(fps) fps · 点击切换版式" : "静态快照模式 · 点击切换版式")
                    .font(.system(size: 10.5))
                    .foregroundStyle(SettingsTheme.ink2)
                    .monospacedDigit()
            }

            Spacer(minLength: 8)

            Group {
                if useChipRail {
                    HStack(spacing: 6) {
                        miniWindowCard(active: true, width: 52, height: 34)
                        VStack(spacing: 3) {
                            ForEach(0..<3, id: \.self) { i in
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(i == selectedChip ? SettingsTheme.beam.opacity(0.85) : SettingsTheme.trackOff.opacity(0.65))
                                    .frame(width: 28, height: 7)
                                    .matchedGeometryEffect(id: "miniWin\(i)", in: chipNS)
                            }
                        }
                    }
                } else {
                    HStack(spacing: 5) {
                        ForEach(0..<3, id: \.self) { i in
                            miniWindowCard(active: i == selectedChip, width: 28, height: 30)
                                .matchedGeometryEffect(id: "miniWin\(i)", in: chipNS)
                        }
                    }
                }
            }
            .opacity(layoutReveal)
            .scaleEffect(0.97 + 0.03 * layoutReveal)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(SettingsTheme.puck)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(SettingsTheme.hairline, lineWidth: SettingsMetrics.hairline)
                    )
            )
            .contentShape(Rectangle())
            .onTapGesture { swapLayout() }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(SettingsTheme.tabRail)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(SettingsTheme.hairline, lineWidth: SettingsMetrics.hairline)
                )
        )
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    /// 版式切换(2026-11-25:原来只是一条 `useChipRail.toggle()`,而 if/else 两分支的内容替换
    /// 压根没过渡 —— 小图景"叭"地就换了 ✗)。两件事分开做:
    /// ① 版式换过去仍旧走 `SettingsMotion.puck` —— `matchedGeometryEffect` 的卡片位移靠这个事务
    ///   (放进禁用动画的事务里,卡片会瞬间跳过去 ✗);
    /// ② 再叠一层"入场":当拍把示意图压暗缩小(禁动画),下一拍用 `SettingsMotion.contentSwap` 收回。
    ///   全程不靠 `.transition` —— 系统「减弱动态效果」会把过渡抹成瞬切,参数动画不受影响 ✓
    private func swapLayout() {
        withAnimation(MotionPolicy.animation(SettingsMotion.puck)) { useChipRail.toggle() }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) { layoutReveal = 0.35 }
        DispatchQueue.main.async {
            withAnimation(MotionPolicy.animation(SettingsMotion.contentSwap)) { layoutReveal = 1 }
        }
    }

    private func miniWindowCard(active: Bool, width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(active ? SettingsTheme.beam.opacity(0.18) : SettingsTheme.keyBg)
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(active ? SettingsTheme.beam.opacity(0.75) : SettingsTheme.hairline,
                                  lineWidth: active ? 1.2 : SettingsMetrics.hairline)
            )
            .overlay(alignment: .topLeading) {
                HStack(spacing: 2) {
                    Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 3, height: 3)
                    Circle().fill(Color(red: 0.99, green: 0.74, blue: 0.18)).frame(width: 3, height: 3)
                    Circle().fill(Color(red: 0.16, green: 0.78, blue: 0.25)).frame(width: 3, height: 3)
                }
                .padding(4)
            }
            .frame(width: width, height: height)
    }
}

// MARK: - 物理感键帽簇（快捷键页）

/// 把 `"Tab / ⇧ Tab"`、`松开 ⌘ / Esc`、`Q / W / M` 拆成有立体底边的物理键帽，
/// 一眼分清组合键与各自独立的热键；保留 `KeyChip` 在可录制按钮处的契约。
struct KeyCapCluster: View {
    let spec: String

    var body: some View {
        let parts = spec.components(separatedBy: " / ")
        HStack(spacing: 5) {
            ForEach(Array(parts.enumerated()), id: \.offset) { idx, part in
                if idx > 0 {
                    Text("/")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(SettingsTheme.ink2.opacity(0.65))
                }
                Text(part)
                    .font(SettingsFont.key)
                    .foregroundStyle(SettingsTheme.ink.opacity(0.85))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        ZStack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(SettingsTheme.hairline)
                                .offset(y: 1.5)
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(SettingsTheme.keyBg)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(SettingsTheme.puckLip.opacity(0.7), lineWidth: 0.5)
                                )
                        }
                    )
            }
        }
    }
}

// MARK: - 「关于」互动考拉英雄区

/// 居中呈现 Glance 考拉图标、棱镜微光圈与版本/标语；轻拍考拉会弹跳眨眼并冒出一句小纸条。
struct KoalaAboutHero: View {
    let version: String
    let build: String

    @State private var hovered = false
    @State private var boopScale: CGFloat = 1.0
    @State private var boopTilt: Double = 0
    @State private var patCount = 0
    @State private var noteText: String?
    /// 小纸条的"在场"标志(2026-11-25)。纸条与标语**两层常驻**在一个 ZStack 里,
    /// 出场只改 opacity/scale 这两个参数 —— 不再用 `.transition`
    /// (本机 `reduceMotion = 1`,框架会把过渡抹成瞬切 ⇒ 轻拍考拉几乎没反馈 ✗)
    @State private var noteVisible = false
    @State private var hideNoteWork: DispatchWorkItem?

    private let whispers = [
        "耳朵里藏着正在排队的窗口。",
        "轻点 ⌘Tab 就能瞬间闪切，试试看！",
        "每一个窗口，都值得被单独看见。",
        "光透过玻璃的样子，刚刚好。",
        "按 ? 可以随时唤出快捷键速查。",
        "今天切窗也很顺滑吧。"
    ]

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                // 悬停/轻拍时考拉背后的柔色光晕（复用棱镜色板，克制点缀）
                Circle()
                    .fill(
                        AngularGradient(
                            colors: [
                                Color(red: 0.22, green: 0.74, blue: 0.97),
                                Color(red: 0.55, green: 0.49, blue: 0.96),
                                Color(red: 0.98, green: 0.56, blue: 0.35),
                                Color(red: 0.29, green: 0.87, blue: 0.50),
                                Color(red: 0.22, green: 0.74, blue: 0.97)
                            ],
                            center: .center
                        )
                    )
                    .frame(width: 118, height: 118)
                    .blur(radius: 22)
                    .opacity(hovered ? 0.32 : 0.12)
                    .scaleEffect(hovered ? 1.06 : 0.94)

                Image("AboutLogo")
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 108, height: 108)
                    .shadow(color: .black.opacity(hovered ? 0.20 : 0.14), radius: hovered ? 12 : 8, y: hovered ? 6 : 4)
                    .scaleEffect(boopScale * (hovered ? 1.04 : 1.0))
                    .rotationEffect(.degrees(boopTilt))
                    .onHover { over in
                        withAnimation(MotionPolicy.animation(SettingsMotion.puck)) { hovered = over }
                    }
                    .onTapGesture {
                        patKoala()
                    }
                    .help("点一下考拉")
            }

            VStack(spacing: 5) {
                HStack(spacing: 8) {
                    Text("Glance")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(SettingsTheme.ink)
                    let isDev = AppBuildIdentity.isLocalDevBuild
                    Text("v\(version) (\(build))")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(isDev ? Color.orange : SettingsTheme.ink2)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(
                            Capsule()
                                .fill(isDev ? Color.orange.opacity(0.11) : SettingsTheme.tabRail)
                                .overlay(
                                    Capsule().strokeBorder(
                                        isDev ? Color.orange.opacity(0.32) : SettingsTheme.hairline,
                                        lineWidth: SettingsMetrics.hairline
                                    )
                                )
                        )
                }

                // 纸条与标语同层常驻,靠 `noteVisible` 交叉淡入淡出(参数驱动,不靠 `.transition`)
                ZStack {
                    Text("每一个窗口，都值得被单独看见")
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsTheme.ink2)
                        .opacity(noteVisible ? 0 : 1)
                    if let noteText {
                        Text(noteText)
                            .font(.system(size: 11.5))
                            .foregroundStyle(SettingsTheme.beam)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .fill(SettingsTheme.beam.opacity(0.10))
                                    .overlay(Capsule().strokeBorder(SettingsTheme.beam.opacity(0.25), lineWidth: 0.75))
                            )
                            // 连着拍好几次时,新句子自己淡化换代(不硬跳)
                            .contentTransition(.opacity)
                            .opacity(noteVisible ? 1 : 0)
                            .scaleEffect(noteVisible ? 1 : 0.92)
                            .allowsHitTesting(false)
                    }
                }
                .animation(MotionPolicy.animation(SettingsMotion.status), value: noteText)
                .animation(MotionPolicy.animation(SettingsMotion.status), value: noteVisible)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private func patKoala() {
        patCount += 1
        let tiltDirection = patCount.isMultiple(of: 2) ? 4.5 : -4.5
        // 轻拍的弹跳收回 token(`SettingsMotion.press`):与全窗按钮同一根弹簧(0.18 / 0.72)
        if let anim = MotionPolicy.animation(SettingsMotion.press) {
            withAnimation(anim) {
                boopScale = 0.91
                boopTilt = tiltDirection
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
                withAnimation(anim) {
                    boopScale = 1.0
                    boopTilt = 0
                }
            }
        }
        let message = patCount >= 5 && patCount.isMultiple(of: 3)
            ? "被顺毛了 \(patCount) 次，心情很好 ✓"
            : whispers[(patCount - 1) % whispers.count]
        // 画面过渡归 `noteVisible` 的 `.animation(_, value:)` 管,这里只改数值
        noteText = message
        noteVisible = true
        hideNoteWork?.cancel()
        let work = DispatchWorkItem {
            noteVisible = false
            // 淡出走完再清文字:提前清会让纸条"啪"地消失(动画中途换内容 = 硬跳 ✗)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                guard !noteVisible else { return }
                noteText = nil
            }
        }
        hideNoteWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }
}
