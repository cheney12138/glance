import AppKit
import GlanceCore
import SwiftUI

/// 自动隐藏模式下的「纯净裸图标探头（Peek Icon）」与「极细静态微光边线（Edge Beacon）」控制器。
///
/// 视觉原则（用户 2026-12-01 实机拍板：不要包灰壳、不要粗黄条，保留原生 macOS 的「清凉又显眼」）：
/// - 探头是**无外框、无底壳的纯净 App 图标本体**（自带通透柔影），直接从停靠屏边优雅滑出；
/// - 出现瞬间向屏幕内侧**克制轻探 2 下**（`8pt → 0 → 5pt → 0`），并在图标背后同步荡开
///   **2 圈同图标主色（`IconTint`）的清凉柔光涟漪**，随后安静停驻约 **2.5 秒** 自动滑回屏外；
/// - 悬停暂停收回，左键点击直达该 App，右键静默忽略；
/// - 收回后若仍有待处理提醒，仅在屏边留一条极细静态微光边线（不闪烁、鼠标穿透），激活应用后自动淡出。
@MainActor
final class DockPeekChipController {
    private static let peekAutoDismissSeconds: TimeInterval = 2.6
    private static let hoverLeaveDismissSeconds: TimeInterval = 0.55
    /// 足够容纳 2 圈柔光涟漪（约 1.6× 图标）与 8pt 内探位移的透明画布呼吸区，绝不裁切光晕与阴影
    private static let canvasPad: CGFloat = 46
    private static let edgeGap: CGFloat = 10

    var onActivateApp: ((_ bundleID: String, _ pid: pid_t?) -> Void)?
    var onDismissAttention: ((_ bundleID: String) -> Void)?
    var onPeekDidHide: (() -> Void)?

    private var peekPanel: DockFloatingPanel?
    private var peekHostingView: ClickThroughHostingView<DockPeekIconView>?
    private var peekModel = DockPeekIconModel()
    private var peekDismissWork: DispatchWorkItem?
    private var peekHideFinalizeWork: DispatchWorkItem?
    private var peekRightClickMonitor: Any?
    private var peekShowGeneration: UInt64 = 0
    private var isPeekHovering = false
    private var peekPosition: DockPosition = .bottom
    private var peekScreen: NSScreen?
    private var peekIconHitRect: CGRect?
    /// 当前正在展示或异步取图待展示的探头 bundleID（便于在应用已激活/启动完成时立即收口）。
    private(set) var currentPeekBundleID: String?

    private var beaconPanel: DockFloatingPanel?
    private var beaconModel = DockEdgeBeaconModel()
    private var isBeaconShowing = false

    var isPeekVisible: Bool { peekPanel?.isVisible == true && (peekPanel?.alphaValue ?? 0) > 0.01 }

    deinit {
        peekDismissWork?.cancel()
        peekHideFinalizeWork?.cancel()
        if let monitor = peekRightClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    // MARK: - 公开入口

    func showPeek(
        bundleID: String,
        kind: DockAttentionKind,
        badgeLabel: String?,
        position: DockPosition,
        screen: NSScreen
    ) {
        guard !DockFullscreenProbe.isScreenInFullscreen(screen) else { return }

        hideBeacon(animated: false)
        peekShowGeneration &+= 1
        let gen = peekShowGeneration
        currentPeekBundleID = bundleID

        let runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        let pid = runningApp?.processIdentifier
        let appName = runningApp?.localizedName
            ?? Self.appDisplayName(forBundleID: bundleID)
            ?? bundleID

        // ★ 2026-12-01 病例（内探/涟漪时图标变成白纸）：
        //   绝不把 `IconProvider` 的占位白纸或未经固化的 `NSISIconImageRep` 塞进探头视图与 `IconTint`。
        //   已缓存时 0ms 同步上屏；未缓存时先在后台固化 256px 真位图（约 2–15ms）再优雅滑出。
        IconProvider.resolveArtForBundle(pid: pid, bundleID: bundleID) { [weak self] resolvedArt in
            guard let self, self.peekShowGeneration == gen else { return }
            guard !DockFullscreenProbe.isScreenInFullscreen(screen) else {
                self.currentPeekBundleID = nil
                return
            }
            let artImage: NSImage
            let artFill: CGFloat
            let tintColor: NSColor?
            if let resolvedArt {
                artImage = resolvedArt.image
                artFill = resolvedArt.fill
                tintColor = IconTint.color(for: resolvedArt.image, key: "peek:\(bundleID)")
            } else {
                // 极端兜底（应用已卸载/无任何图标资源）：固化通用包图标，不写进 IconTint 缓存
                artImage = IconProvider.crispImage(from: NSWorkspace.shared.icon(for: .applicationBundle))
                artFill = 1.0
                tintColor = nil
            }
            self.presentPeek(
                bundleID: bundleID,
                pid: pid,
                appName: appName,
                artImage: artImage,
                artFill: artFill,
                tintColor: tintColor,
                kind: kind,
                position: position,
                screen: screen
            )
        }
    }

    private func presentPeek(
        bundleID: String,
        pid: pid_t?,
        appName: String,
        artImage: NSImage,
        artFill: CGFloat,
        tintColor: NSColor?,
        kind: DockAttentionKind,
        position: DockPosition,
        screen: NSScreen
    ) {
        let iconSide = min(max(Keys.dockIconSizePt, 46), 60)

        peekModel.bundleID = bundleID
        peekModel.pid = pid
        peekModel.appName = appName
        peekModel.icon = artImage
        peekModel.iconFill = artFill
        peekModel.tintColor = tintColor
        peekModel.kind = kind
        peekModel.position = position
        peekModel.iconSide = iconSide
        peekModel.pulseEpoch &+= 1

        peekPosition = position
        peekScreen = screen
        isPeekHovering = false
        peekDismissWork?.cancel()
        peekHideFinalizeWork?.cancel()

        let panel = ensurePeekPanel()
        let iconRect = Self.peekIconRect(iconSide: iconSide, position: position, screen: screen)
        peekIconHitRect = iconRect

        peekHostingView?.pad = Self.canvasPad
        let targetFrame = iconRect.insetBy(dx: -Self.canvasPad, dy: -Self.canvasPad)
        let offFrame = Self.peekOffScreenFrame(onScreenFrame: targetFrame, iconSide: iconSide, position: position)

        let alreadyVisible = panel.isVisible && panel.alphaValue > 0.1
        if !alreadyVisible {
            panel.setFrame(offFrame, display: false)
            panel.alphaValue = 0
        }
        // 上屏前同步强制布局与重绘，避免复用的 peekPanel 闪出上一次残留的旧图标帧缓冲
        panel.contentView?.needsLayout = true
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        CATransaction.flush()

        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()
        installRightClickMonitor()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = alreadyVisible ? 0.18 : 0.24
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1
        }

        schedulePeekAutoDismiss(after: Self.peekAutoDismissSeconds)
    }

    func hidePeek(animated: Bool = true) {
        peekShowGeneration &+= 1
        currentPeekBundleID = nil
        peekDismissWork?.cancel()
        peekDismissWork = nil
        peekHideFinalizeWork?.cancel()
        peekHideFinalizeWork = nil
        removeRightClickMonitor()
        isPeekHovering = false

        guard let panel = peekPanel, panel.isVisible else {
            clearPeekModelPayload()
            return
        }
        panel.ignoresMouseEvents = true

        guard animated, let screen = peekScreen else {
            panel.alphaValue = 0
            panel.orderOut(nil)
            peekIconHitRect = nil
            clearPeekModelPayload()
            return
        }

        let iconRect = Self.peekIconRect(iconSide: peekModel.iconSide, position: peekPosition, screen: screen)
        let onFrame = iconRect.insetBy(dx: -Self.canvasPad, dy: -Self.canvasPad)
        let offFrame = Self.peekOffScreenFrame(onScreenFrame: onFrame, iconSide: peekModel.iconSide, position: peekPosition)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(offFrame, display: true)
            panel.animator().alphaValue = 0
        }

        let finalize = DispatchWorkItem { [weak self] in
            guard let self, let panel = self.peekPanel, panel.alphaValue <= 0.02 else { return }
            panel.orderOut(nil)
            self.peekIconHitRect = nil
            self.clearPeekModelPayload()
            self.onPeekDidHide?()
        }
        peekHideFinalizeWork = finalize
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: finalize)
    }

    /// 探头完全退场后立即清空模型载荷并刷新离屏缓冲，杜绝下次复用时残影出旧应用图标。
    private func clearPeekModelPayload() {
        peekModel.bundleID = ""
        peekModel.pid = nil
        peekModel.appName = ""
        peekModel.icon = NSImage()
        peekModel.tintColor = nil
        if let panel = peekPanel, !panel.isVisible {
            panel.contentView?.needsLayout = true
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
        }
    }

    func syncBeacon(
        shouldShow: Bool,
        accentBundleID: String?,
        position: DockPosition,
        screen: NSScreen?
    ) {
        guard shouldShow,
              !isPeekVisible,
              let screen,
              !DockFullscreenProbe.isScreenInFullscreen(screen) else {
            hideBeacon(animated: true)
            return
        }

        var tint: NSColor?
        if let bid = accentBundleID {
            let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first
            if let cached = IconProvider.cachedArt(for: app?.processIdentifier, bundleID: bid) {
                tint = IconTint.color(for: cached.image, key: "peek:\(bid)")
            } else if let url = app?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                let crisp = IconProvider.crispImage(from: NSWorkspace.shared.icon(forFile: url.path))
                tint = IconTint.color(for: crisp, key: "peek:\(bid)")
            }
        }

        beaconModel.position = position
        beaconModel.tintColor = tint

        let panel = ensureBeaconPanel()
        let frame = Self.beaconFrame(position: position, screen: screen)
        panel.setFrame(frame, display: true)
        panel.ignoresMouseEvents = true

        if !isBeaconShowing {
            isBeaconShowing = true
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        } else if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    func hideBeacon(animated: Bool) {
        guard isBeaconShowing, let panel = beaconPanel else { return }
        isBeaconShowing = false
        guard animated else {
            panel.alphaValue = 0
            panel.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isBeaconShowing else { return }
                self.beaconPanel?.orderOut(nil)
            }
        }
    }

    func hideAll() {
        hidePeek(animated: false)
        hideBeacon(animated: false)
    }

    // MARK: - 面板装配

    private func ensurePeekPanel() -> DockFloatingPanel {
        if let panel = peekPanel { return panel }
        let panel = DockFloatingPanel(level: .popUpMenu)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let root = DockPeekIconView(
            model: peekModel,
            canvasPad: Self.canvasPad,
            onHoverChanged: { [weak self] hovering in
                self?.handlePeekHover(hovering)
            },
            onLeftClick: { [weak self] in
                guard let self else { return }
                let bid = self.peekModel.bundleID
                let pid = self.peekModel.pid
                self.hidePeek(animated: false)
                self.onActivateApp?(bid, pid)
            }
        )
        let hosting = ClickThroughHostingView(rootView: root)
        hosting.pad = Self.canvasPad
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        panel.contentMinSize = .zero
        peekPanel = panel
        peekHostingView = hosting
        return panel
    }

    private func ensureBeaconPanel() -> DockFloatingPanel {
        if let panel = beaconPanel { return panel }
        let panel = DockFloatingPanel(level: .statusBar)
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]
        panel.ignoresMouseEvents = true

        let host = NSHostingView(rootView: DockEdgeBeaconView(model: beaconModel))
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        beaconPanel = panel
        return panel
    }

    private func installRightClickMonitor() {
        guard peekRightClickMonitor == nil else { return }
        peekRightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] event in
            guard let self,
                  self.isPeekVisible,
                  let rect = self.peekIconHitRect,
                  rect.insetBy(dx: -8, dy: -8).contains(NSEvent.mouseLocation) else {
                return event
            }
            let bid = self.peekModel.bundleID
            self.hidePeek(animated: true)
            self.onDismissAttention?(bid)
            return nil
        }
    }

    private func removeRightClickMonitor() {
        if let monitor = peekRightClickMonitor {
            NSEvent.removeMonitor(monitor)
            peekRightClickMonitor = nil
        }
    }

    private func handlePeekHover(_ hovering: Bool) {
        isPeekHovering = hovering
        if hovering {
            peekDismissWork?.cancel()
            peekDismissWork = nil
        } else {
            schedulePeekAutoDismiss(after: Self.hoverLeaveDismissSeconds)
        }
    }

    private func schedulePeekAutoDismiss(after seconds: TimeInterval) {
        peekDismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isPeekHovering else { return }
            self.hidePeek(animated: true)
        }
        peekDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    // MARK: - 几何计算

    private static func peekIconRect(
        iconSide: CGFloat,
        position: DockPosition,
        screen: NSScreen
    ) -> CGRect {
        let sf = screen.frame
        switch position {
        case .right:
            return CGRect(
                x: (sf.maxX - edgeGap - iconSide).rounded(),
                y: (sf.midY - iconSide / 2).rounded(),
                width: iconSide,
                height: iconSide
            )
        case .left:
            return CGRect(
                x: (sf.minX + edgeGap).rounded(),
                y: (sf.midY - iconSide / 2).rounded(),
                width: iconSide,
                height: iconSide
            )
        case .bottom:
            return CGRect(
                x: (sf.midX - iconSide / 2).rounded(),
                y: (sf.minY + edgeGap).rounded(),
                width: iconSide,
                height: iconSide
            )
        }
    }

    private static func peekOffScreenFrame(
        onScreenFrame: CGRect,
        iconSide: CGFloat,
        position: DockPosition
    ) -> CGRect {
        let shift = iconSide + edgeGap + 18
        switch position {
        case .right:  return onScreenFrame.offsetBy(dx: shift, dy: 0)
        case .left:   return onScreenFrame.offsetBy(dx: -shift, dy: 0)
        case .bottom: return onScreenFrame.offsetBy(dx: 0, dy: -shift)
        }
    }

    private static func beaconFrame(position: DockPosition, screen: NSScreen) -> CGRect {
        let sf = screen.frame
        let pad: CGFloat = 10
        let thickness: CGFloat = 2.5
        let length: CGFloat = 36

        switch position {
        case .right:
            let w = thickness + pad * 2
            let h = length + pad * 2
            return CGRect(
                x: (sf.maxX - thickness - 2 - pad).rounded(),
                y: (sf.midY - h / 2).rounded(),
                width: w,
                height: h
            )
        case .left:
            let w = thickness + pad * 2
            let h = length + pad * 2
            return CGRect(
                x: (sf.minX + 2 - pad).rounded(),
                y: (sf.midY - h / 2).rounded(),
                width: w,
                height: h
            )
        case .bottom:
            let w = length + pad * 2
            let h = thickness + pad * 2
            return CGRect(
                x: (sf.midX - w / 2).rounded(),
                y: (sf.minY + 2 - pad).rounded(),
                width: w,
                height: h
            )
        }
    }

    private static func appDisplayName(forBundleID bundleID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

// MARK: - 视图模型与 SwiftUI 视图

@MainActor
private final class DockPeekIconModel: ObservableObject {
    @Published var bundleID: String = ""
    @Published var pid: pid_t?
    @Published var appName: String = ""
    @Published var icon: NSImage = NSImage()
    @Published var iconFill: CGFloat = 1.0
    @Published var tintColor: NSColor?
    @Published var kind: DockAttentionKind = .attention
    @Published var position: DockPosition = .bottom
    @Published var iconSide: CGFloat = 54
    @Published var pulseEpoch: Int = 0
}

@MainActor
private final class DockEdgeBeaconModel: ObservableObject {
    @Published var position: DockPosition = .bottom
    @Published var tintColor: NSColor?
}

/// 纯净裸图标探头：零外框底壳，仅 App 图标本体 + 两次清脆内探 + 两圈同图标主色清凉柔光涟漪。
private struct DockPeekIconView: View {
    @ObservedObject var model: DockPeekIconModel
    let canvasPad: CGFloat
    let onHoverChanged: (Bool) -> Void
    let onLeftClick: () -> Void

    @State private var hovered = false
    @State private var nudge: CGFloat = 0
    @State private var breathe = false
    @State private var ripple1Active = false
    @State private var ripple1Progress: CGFloat = 0
    @State private var ripple2Active = false
    @State private var ripple2Progress: CGFloat = 0
    @State private var motionGeneration = 0

    private var rippleColor: Color {
        Color(nsColor: model.tintColor ?? NSColor(srgbRed: 0.48, green: 0.78, blue: 1.0, alpha: 1))
    }

    var body: some View {
        let side = model.iconSide
        let drawSide = side * model.iconFill
        let squircleRadius = side * 0.225

        let totalShift = nudge + (hovered ? 4.0 : 0)
        let offsetX: CGFloat = model.position == .left ? totalShift : (model.position == .right ? -totalShift : 0)
        let offsetY: CGFloat = model.position == .bottom ? -totalShift : 0

        ZStack {
            // 两圈同图标主色的清凉柔光涟漪（贴合 macOS 图标超椭圆轮廓向外柔和扩散淡出）
            rippleRing(
                active: ripple1Active,
                progress: ripple1Progress,
                side: side,
                radius: squircleRadius
            )
            rippleRing(
                active: ripple2Active,
                progress: ripple2Progress,
                side: side,
                radius: squircleRadius
            )

            Image(nsImage: model.icon)
                .renderingMode(.original)
                .resizable()
                .interpolation(.high)
                .antialiased(true)
                .aspectRatio(contentMode: .fit)
                .frame(width: drawSide, height: drawSide)
                .frame(width: side, height: side)
                .scaleEffect(model.kind == .launching ? (breathe ? 1.04 : 0.93) : (hovered ? 1.08 : 1.0))
                .opacity(model.kind == .launching ? (breathe ? 1.0 : 0.82) : 1.0)
                .shadow(color: Color.black.opacity(0.24), radius: 10, y: 4)
                .shadow(color: rippleColor.opacity(hovered ? 0.30 : 0.16), radius: 8)
                .contentShape(RoundedRectangle(cornerRadius: squircleRadius, style: .continuous))
                .onHover { isOver in
                    hovered = isOver
                    onHoverChanged(isOver)
                }
                .onTapGesture {
                    onLeftClick()
                }
                .help("\(model.appName)（点击打开 · 右键忽略）")
        }
        .offset(x: offsetX, y: offsetY)
        .padding(canvasPad)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(MotionPolicy.animation(PanelMotion.select), value: hovered)
        .animation(
            model.kind == .launching
                ? .easeInOut(duration: 0.72).repeatForever(autoreverses: true)
                : .default,
            value: breathe
        )
        .focusEffectDisabled(true)
        .onAppear { triggerMotion() }
        .onChange(of: model.pulseEpoch) { _, _ in triggerMotion() }
    }

    @ViewBuilder
    private func rippleRing(active: Bool, progress: CGFloat, side: CGFloat, radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        shape
            .strokeBorder(rippleColor.opacity(0.75), lineWidth: max(2.2 - 1.4 * progress, 0.7))
            .background(
                shape.fill(rippleColor.opacity(0.14 * Double(1 - progress)))
            )
            .frame(width: side, height: side)
            .scaleEffect(0.96 + 0.54 * progress)
            .opacity(active ? Double(1 - progress) * 0.90 : 0)
            .allowsHitTesting(false)
    }

    private func triggerMotion() {
        motionGeneration &+= 1
        let gen = motionGeneration
        ripple1Active = false
        ripple1Progress = 0
        ripple2Active = false
        ripple2Progress = 0

        if model.kind == .launching {
            nudge = 0
            breathe = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                guard motionGeneration == gen else { return }
                breathe = true
            }
            return
        }

        breathe = false
        let springUp = MotionPolicy.animation(.spring(response: 0.22, dampingFraction: 0.56))
        let springDown = MotionPolicy.animation(.spring(response: 0.26, dampingFraction: 0.72))

        // 第 1 下内探 + 第 1 圈涟漪（入场滑出后立刻衔接）
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            guard motionGeneration == gen else { return }
            withAnimation(springUp) { nudge = 9.0 }
            ripple1Active = true
            ripple1Progress = 0
            DispatchQueue.main.async {
                guard motionGeneration == gen else { return }
                withAnimation(.easeOut(duration: 0.80)) { ripple1Progress = 1 }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) {
            guard motionGeneration == gen else { return }
            withAnimation(springDown) { nudge = 0 }
        }

        // 第 2 下轻探 + 第 2 圈涟漪
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.62) {
            guard motionGeneration == gen else { return }
            withAnimation(springUp) { nudge = 5.5 }
            ripple2Active = true
            ripple2Progress = 0
            DispatchQueue.main.async {
                guard motionGeneration == gen else { return }
                withAnimation(.easeOut(duration: 0.85)) { ripple2Progress = 1 }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.84) {
            guard motionGeneration == gen else { return }
            withAnimation(springDown) { nudge = 0 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.55) {
            guard motionGeneration == gen else { return }
            ripple1Active = false
            ripple2Active = false
        }
    }
}

/// 极细静态微光边线：自动隐藏模式下提醒收回后的安静停驻标记（绝不闪烁、鼠标穿透）。
private struct DockEdgeBeaconView: View {
    @ObservedObject var model: DockEdgeBeaconModel

    private var accentColor: Color {
        Color(nsColor: model.tintColor ?? NSColor(srgbRed: 0.55, green: 0.80, blue: 1.0, alpha: 1))
    }

    var body: some View {
        let isVertical = model.position.isVertical
        Capsule()
            .fill(
                LinearGradient(
                    colors: [
                        accentColor.opacity(0.35),
                        accentColor.opacity(0.82),
                        accentColor.opacity(0.35),
                    ],
                    startPoint: isVertical ? .top : .leading,
                    endPoint: isVertical ? .bottom : .trailing
                )
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.38), lineWidth: 0.5)
            )
            .frame(width: isVertical ? 2.5 : 36, height: isVertical ? 36 : 2.5)
            .shadow(color: accentColor.opacity(0.42), radius: 3)
            .padding(10)
    }
}
