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
    private static let peekAutoDismissSeconds: TimeInterval = 2.4
    private static let hoverLeaveDismissSeconds: TimeInterval = 0.55
    private static let attentionBounceDuration: TimeInterval = 2.0 * DockLaunchMotion.cycleDuration
    /// 足够容纳 2 圈柔光涟漪（约 1.56× 图标）与弹跳位移的透明画布呼吸区，绝不裁切光晕与阴影
    private static let canvasPad: CGFloat = 48
    private static let edgeGap: CGFloat = 8

    var onActivateApp: ((_ bundleID: String, _ pid: pid_t?) -> Void)?
    var onDismissAttention: ((_ bundleID: String) -> Void)?
    var onPeekDidHide: (() -> Void)?

    private var peekPanel: DockFloatingPanel?
    private var peekHostingView: ClickThroughHostingView<DockPeekIconView>?
    private var peekModel = DockPeekIconModel()
    private var peekDismissWork: DispatchWorkItem?
    private var peekBounceStopWork: DispatchWorkItem?
    private var peekAnimTimer: Timer?
    private var peekRightClickMonitor: Any?
    private var peekShowGeneration: UInt64 = 0
    private var isPeekHovering = false
    private var peekPosition: DockPosition = .bottom
    private var peekScreen: NSScreen?
    private var peekIconHitRect: CGRect?
    private var peekTargetIconRect: CGRect?
    /// 当前正在展示或异步取图待展示的探头 bundleID（便于在应用已激活/启动完成时立即收口）。
    private(set) var currentPeekBundleID: String?
    /// 是否正在执行「唤起 Dock → 回落原槽位」的无缝接力过渡。
    private(set) var isHandingOff = false
    /// 是否正在播放退场滑出动画（用于区分活跃停驻态与退场途中重唤同一 App）。
    private var isExitingPeek = false
    private var handoffCompletion: (() -> Void)?

    private var beaconPanel: DockFloatingPanel?
    private var beaconModel = DockEdgeBeaconModel()
    private var isBeaconShowing = false

    var isPeekVisible: Bool { peekPanel?.isVisible == true && (peekPanel?.alphaValue ?? 0) > 0.01 }

    /// 当前探头在屏幕上的实时图标矩形（含入场途中位置），供唤起 Dock 时校验与目标槽位的主轴偏差。
    var currentPeekIconRect: CGRect? {
        if let panel = peekPanel, panel.isVisible, panel.alphaValue > 0.01 {
            return panel.frame.insetBy(dx: Self.canvasPad, dy: Self.canvasPad)
        }
        return peekTargetIconRect
    }

    /// 探头是否正在指定屏幕与停靠边可见（防跨屏误接力飞越显示器）。
    func isPeekVisible(on screen: NSScreen, position: DockPosition) -> Bool {
        guard isPeekVisible, peekPosition == position, let current = peekScreen else {
            return false
        }
        return Self.displayID(of: current) == Self.displayID(of: screen)
    }

    deinit {
        peekAnimTimer?.invalidate()
        peekDismissWork?.cancel()
        peekBounceStopWork?.cancel()
        if let monitor = peekRightClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    // MARK: - 公开入口

    func showPeek(
        bundleID: String,
        kind: DockAttentionKind,
        startedAt: TimeInterval,
        badgeLabel: String?,
        slotIconRect: CGRect?,
        position: DockPosition,
        screen: NSScreen
    ) {
        guard !DockFullscreenProbe.isScreenInFullscreen(screen) else {
            if isTraceEnabled {
                glog("[Dock提醒] 跳过屏边探头（当前屏全屏）: \(bundleID)")
            }
            return
        }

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
                if isTraceEnabled {
                    glog("[Dock提醒] 跳过屏边探头（当前屏全屏）: \(bundleID)")
                }
                self.currentPeekBundleID = nil
                return
            }
            let artImage: NSImage
            let artFill: CGFloat
            let tintColor: NSColor?
            if let resolvedArt {
                artImage = resolvedArt.image
                artFill = resolvedArt.fill
                tintColor = IconTint.color(for: resolvedArt.image, key: IconTint.key(bundleID: bundleID))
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
                startedAt: startedAt,
                slotIconRect: slotIconRect,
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
        startedAt: TimeInterval,
        slotIconRect: CGRect?,
        position: DockPosition,
        screen: NSScreen
    ) {
        let iconSide = slotIconRect?.width ?? min(max(Keys.dockIconSizePt, 46), 64)
        let defaultAmplitude = max(14, iconSide * 0.25)
        let iconRect = Self.peekBaseIconRect(
            iconSide: iconSide,
            slotIconRect: slotIconRect,
            position: position,
            screen: screen
        )
        let targetFrame = iconRect.insetBy(dx: -Self.canvasPad, dy: -Self.canvasPad)

        let panel = ensurePeekPanel()
        let isSameActivePeek = panel.isVisible
            && (panel.alphaValue > 0.01 || peekAnimTimer != nil)
            && peekModel.bundleID == bundleID
            && !isHandingOff
            && !isExitingPeek

        isHandingOff = false
        isExitingPeek = false
        handoffCompletion = nil
        peekModel.isVisible = true
        peekModel.isHandingOff = false
        peekModel.bundleID = bundleID
        peekModel.pid = pid
        peekModel.appName = appName
        peekModel.icon = artImage
        peekModel.iconFill = artFill
        peekModel.tintColor = tintColor
        let kindChanged = peekModel.kind != kind
        peekModel.kind = kind
        peekModel.startedAt = startedAt
        peekModel.position = position
        peekModel.iconSide = iconSide
        peekModel.hopAmplitude = defaultAmplitude
        peekModel.targetHopAmplitude = defaultAmplitude
        syncPeekBounceState()

        if isSameActivePeek {
            let needsMove = (peekTargetIconRect.map { !Self.rectIsClose($0, iconRect) } ?? true)
                || peekPosition != position
                || peekScreen !== screen
            peekPosition = position
            peekScreen = screen
            peekIconHitRect = iconRect
            peekTargetIconRect = iconRect
            if kind == .launching {
                peekDismissWork?.cancel()
                peekDismissWork = nil
            } else if kindChanged || (!isPeekHovering && peekDismissWork == nil) {
                schedulePeekAutoDismiss(after: Self.peekAutoDismissSeconds)
            }
            if needsMove {
                animatePeek(
                    from: panel.frame,
                    to: targetFrame,
                    fromAlpha: panel.alphaValue,
                    toAlpha: 1,
                    duration: 0.18,
                    mode: .reposition
                )
            }
            return
        }

        peekModel.pulseEpoch &+= 1
        peekPosition = position
        peekScreen = screen
        isPeekHovering = false
        peekDismissWork?.cancel()
        peekDismissWork = nil

        peekIconHitRect = iconRect
        peekTargetIconRect = iconRect

        peekHostingView?.pad = Self.canvasPad
        let offFrame = Self.peekOffScreenFrame(onScreenFrame: targetFrame, iconSide: iconSide, position: position)

        let alreadyVisible = panel.isVisible && panel.alphaValue > 0.05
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
        if isTraceEnabled {
            glog("[Dock提醒] 展示屏边探头: \(bundleID) kind=\(kind.rawValue)")
        }

        animatePeek(
            from: panel.frame,
            to: targetFrame,
            fromAlpha: panel.alphaValue,
            toAlpha: 1,
            duration: alreadyVisible ? 0.20 : 0.26,
            mode: .enter
        )

        if kind == .attention {
            schedulePeekAutoDismiss(after: Self.peekAutoDismissSeconds)
        }
    }

    func hidePeek(animated: Bool = true) {
        peekShowGeneration &+= 1
        currentPeekBundleID = nil
        isHandingOff = false
        handoffCompletion = nil
        peekModel.isHandingOff = false
        peekDismissWork?.cancel()
        peekDismissWork = nil
        stopPeekAnimation()
        removeRightClickMonitor()
        isPeekHovering = false

        guard let panel = peekPanel, panel.isVisible else {
            peekIconHitRect = nil
            peekTargetIconRect = nil
            clearPeekModelPayload()
            return
        }
        panel.ignoresMouseEvents = true

        guard animated, let screen = peekScreen else {
            panel.alphaValue = 0
            panel.orderOut(nil)
            peekIconHitRect = nil
            peekTargetIconRect = nil
            clearPeekModelPayload()
            return
        }

        let iconRect = peekTargetIconRect ?? Self.peekBaseIconRect(
            iconSide: peekModel.iconSide,
            slotIconRect: nil,
            position: peekPosition,
            screen: screen
        )
        let onFrame = iconRect.insetBy(dx: -Self.canvasPad, dy: -Self.canvasPad)
        let offFrame = Self.peekOffScreenFrame(onScreenFrame: onFrame, iconSide: peekModel.iconSide, position: peekPosition)

        isExitingPeek = true
        animatePeek(
            from: panel.frame,
            to: offFrame,
            fromAlpha: panel.alphaValue,
            toAlpha: 0,
            duration: 0.20,
            mode: .exit
        ) { [weak self] in
            guard let self, let panel = self.peekPanel else { return }
            self.isExitingPeek = false
            panel.alphaValue = 0
            panel.orderOut(nil)
            self.peekIconHitRect = nil
            self.peekTargetIconRect = nil
            self.clearPeekModelPayload()
            self.onPeekDidHide?()
        }
    }

    /// 用户贴边唤起 Dock 时，让正在弹跳的探头在 `duration` 内平滑回落到它在 Dock 条带内的精确槽位 `targetIconRect`，
    /// 到位瞬间无缝交接给条带内的真实 `DockRunningIconCell`（消除硬切消失与位置跳变）。
    func handoffIntoDockSlot(
        targetIconRect: CGRect,
        inStripHopAmplitude: CGFloat,
        duration: TimeInterval = 0.20,
        onCompleted: @escaping () -> Void
    ) {
        peekShowGeneration &+= 1
        peekDismissWork?.cancel()
        peekDismissWork = nil
        stopPeekAnimation()
        removeRightClickMonitor()
        isPeekHovering = false
        currentPeekBundleID = nil
        peekIconHitRect = nil
        peekTargetIconRect = nil

        guard let panel = peekPanel, panel.isVisible, panel.alphaValue > 0.01 else {
            isHandingOff = false
            handoffCompletion = nil
            peekModel.isHandingOff = false
            hidePeek(animated: false)
            onCompleted()
            return
        }

        isHandingOff = true
        isExitingPeek = false
        handoffCompletion = onCompleted
        peekModel.isHandingOff = true
        panel.ignoresMouseEvents = true
        peekModel.targetHopAmplitude = inStripHopAmplitude

        let startHop = peekModel.hopAmplitude
        let startSide = peekModel.iconSide
        let targetSide = targetIconRect.width
        let startFrame = panel.frame
        let targetFrame = targetIconRect.insetBy(dx: -Self.canvasPad, dy: -Self.canvasPad)

        animatePeek(
            from: startFrame,
            to: targetFrame,
            fromAlpha: 1,
            toAlpha: 1,
            duration: max(duration, 0.01),
            mode: .handoff(
                startHopAmplitude: startHop,
                targetHopAmplitude: inStripHopAmplitude,
                startIconSide: startSide,
                targetIconSide: targetSide
            )
        ) { [weak self] in
            self?.finishHandoff()
        }
    }

    /// 接力途中若真实枚举微调了条带高度/位置（仍在原地容差内），平滑修正终点框，避免落空瞬移。
    func retargetHandoff(
        to targetIconRect: CGRect,
        inStripHopAmplitude: CGFloat,
        duration: TimeInterval = 0.14
    ) {
        guard isHandingOff, let panel = peekPanel, panel.isVisible else { return }
        peekModel.targetHopAmplitude = inStripHopAmplitude
        let targetFrame = targetIconRect.insetBy(dx: -Self.canvasPad, dy: -Self.canvasPad)
        animatePeek(
            from: panel.frame,
            to: targetFrame,
            fromAlpha: panel.alphaValue,
            toAlpha: 1,
            duration: max(duration, 0.01),
            mode: .handoff(
                startHopAmplitude: peekModel.hopAmplitude,
                targetHopAmplitude: inStripHopAmplitude,
                startIconSide: peekModel.iconSide,
                targetIconSide: targetIconRect.width
            )
        ) { [weak self] in
            self?.finishHandoff()
        }
    }

    /// 立即中止在途接力（用于真枚举到达后目标槽位大幅迁移或消失时），同步释放隐藏占位并收走探头。
    func cancelHandoff() {
        guard isHandingOff else {
            hidePeek(animated: false)
            return
        }
        stopPeekAnimation()
        finishHandoff()
    }

    /// 目标槽位与当前探头主轴偏差过大时，原地极快微缩淡出探头（零主轴斜飞），让条带内真槽位直接优雅接管。
    func dismissForRelocatedDockSlot(duration: TimeInterval = 0.09) {
        peekShowGeneration &+= 1
        currentPeekBundleID = nil
        isHandingOff = false
        handoffCompletion = nil
        peekModel.isHandingOff = false
        peekDismissWork?.cancel()
        peekDismissWork = nil
        stopPeekAnimation()
        removeRightClickMonitor()
        isPeekHovering = false
        peekIconHitRect = nil
        peekTargetIconRect = nil

        guard let panel = peekPanel, panel.isVisible, panel.alphaValue > 0.01 else {
            peekPanel?.alphaValue = 0
            peekPanel?.orderOut(nil)
            clearPeekModelPayload()
            return
        }
        panel.ignoresMouseEvents = true
        let tuck: CGFloat = 10
        let endFrame: CGRect
        switch peekPosition {
        case .right:  endFrame = panel.frame.offsetBy(dx: tuck, dy: 0)
        case .left:   endFrame = panel.frame.offsetBy(dx: -tuck, dy: 0)
        case .bottom: endFrame = panel.frame.offsetBy(dx: 0, dy: -tuck)
        }
        animatePeek(
            from: panel.frame,
            to: endFrame,
            fromAlpha: panel.alphaValue,
            toAlpha: 0,
            duration: max(duration, 0.01),
            mode: .exit
        ) { [weak self] in
            guard let self, let panel = self.peekPanel else { return }
            panel.alphaValue = 0
            panel.orderOut(nil)
            self.clearPeekModelPayload()
        }
    }

    private func finishHandoff() {
        let completion = handoffCompletion
        handoffCompletion = nil
        isHandingOff = false
        peekModel.isHandingOff = false
        completion?()
        if let panel = peekPanel {
            panel.alphaValue = 0
            panel.orderOut(nil)
        }
        clearPeekModelPayload()
        CATransaction.flush()
    }

    /// 探头完全退场后立即清空模型载荷并同步刷新宿主树，立即卸载 `TimelineView`，杜绝后台 120Hz 空转与残影。
    private func clearPeekModelPayload() {
        peekBounceStopWork?.cancel()
        peekBounceStopWork = nil
        peekModel.isVisible = false
        peekModel.isAnimating = false
        peekModel.bundleID = ""
        peekModel.pid = nil
        peekModel.appName = ""
        peekModel.icon = NSImage()
        peekModel.tintColor = nil
        if let panel = peekPanel, !panel.isVisible {
            panel.contentView?.needsLayout = true
            panel.contentView?.layoutSubtreeIfNeeded()
        }
    }

    private func syncPeekBounceState() {
        peekBounceStopWork?.cancel()
        peekBounceStopWork = nil
        guard peekModel.isVisible, !peekModel.bundleID.isEmpty else {
            peekModel.isAnimating = false
            return
        }
        if peekModel.kind == .launching {
            peekModel.isAnimating = true
            return
        }
        let elapsed = max(0, Date.timeIntervalSinceReferenceDate - peekModel.startedAt)
        let remaining = Self.attentionBounceDuration - elapsed
        guard remaining > 0 else {
            peekModel.isAnimating = false
            return
        }
        peekModel.isAnimating = true
        let gen = peekShowGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.peekShowGeneration == gen else { return }
            self.peekBounceStopWork = nil
            self.peekModel.isAnimating = false
        }
        peekBounceStopWork = work
        // 多留 1 帧余量确保最后一次采样已自然落回 .rest，随后立即卸载 TimelineView 驱动器
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining + 0.016, execute: work)
    }

    func syncBeacon(
        shouldShow: Bool,
        accentBundleID: String?,
        slotIconRect: CGRect? = nil,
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
                tint = IconTint.color(for: cached.image, key: IconTint.key(bundleID: bid))
            } else if let url = app?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                let crisp = IconProvider.crispImage(from: NSWorkspace.shared.icon(forFile: url.path))
                tint = IconTint.color(for: crisp, key: IconTint.key(bundleID: bid))
            }
        }

        beaconModel.position = position
        beaconModel.tintColor = tint

        let panel = ensureBeaconPanel()
        let frame = Self.beaconFrame(position: position, slotIconRect: slotIconRect, screen: screen)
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
        } else if peekModel.kind == .attention {
            schedulePeekAutoDismiss(after: Self.hoverLeaveDismissSeconds)
        }
    }

    private func schedulePeekAutoDismiss(after seconds: TimeInterval) {
        peekDismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isPeekHovering, self.peekModel.kind == .attention else { return }
            self.hidePeek(animated: true)
        }
        peekDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    // MARK: - 120Hz 帧驱动进出场与接力

    private enum PeekAnimMode {
        case enter
        case exit
        case reposition
        case handoff(
            startHopAmplitude: CGFloat,
            targetHopAmplitude: CGFloat,
            startIconSide: CGFloat,
            targetIconSide: CGFloat
        )
    }

    private func animatePeek(
        from startFrame: CGRect,
        to targetFrame: CGRect,
        fromAlpha: CGFloat,
        toAlpha: CGFloat,
        duration: TimeInterval,
        mode: PeekAnimMode,
        completion: (() -> Void)? = nil
    ) {
        stopPeekAnimation()
        let startedAt = CFAbsoluteTimeGetCurrent()
        let safeDuration = max(duration, 0.01)

        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let panel = self.peekPanel else {
                    self?.stopPeekAnimation()
                    return
                }
                let elapsed = CFAbsoluteTimeGetCurrent() - startedAt
                let rawT = min(max(elapsed / safeDuration, 0), 1)
                let eased: CGFloat
                let alpha: CGFloat

                switch mode {
                case .enter:
                    eased = CGFloat(1.0 - pow(1.0 - rawT, 3.6))
                    let alphaT = CGFloat(min(1.0, rawT * 2.4))
                    alpha = fromAlpha + (toAlpha - fromAlpha) * alphaT
                case .exit:
                    eased = CGFloat(pow(rawT, 1.65))
                    alpha = fromAlpha + (toAlpha - fromAlpha) * CGFloat(rawT)
                case .reposition:
                    eased = CGFloat(1.0 - pow(1.0 - rawT, 3.2))
                    alpha = fromAlpha + (toAlpha - fromAlpha) * eased
                case .handoff(let startHop, let targetHop, let startSide, let targetSide):
                    eased = CGFloat(1.0 - pow(1.0 - rawT, 3.4))
                    alpha = 1
                    self.peekModel.hopAmplitude = startHop + (targetHop - startHop) * eased
                    self.peekModel.iconSide = startSide + (targetSide - startSide) * eased
                }

                let frame = CGRect(
                    x: startFrame.origin.x + (targetFrame.origin.x - startFrame.origin.x) * eased,
                    y: startFrame.origin.y + (targetFrame.origin.y - startFrame.origin.y) * eased,
                    width: startFrame.width + (targetFrame.width - startFrame.width) * eased,
                    height: startFrame.height + (targetFrame.height - startFrame.height) * eased
                )
                if abs(panel.frame.width - frame.width) > 0.5 || abs(panel.frame.height - frame.height) > 0.5 {
                    panel.setFrame(frame, display: false)
                } else {
                    panel.setFrameOrigin(frame.origin)
                }
                panel.alphaValue = alpha

                if rawT >= 1 {
                    self.stopPeekAnimation()
                    completion?()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        peekAnimTimer = timer
    }

    private func stopPeekAnimation() {
        peekAnimTimer?.invalidate()
        peekAnimTimer = nil
        isExitingPeek = false
    }

    // MARK: - 几何计算

    private static func rectIsClose(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 0.5) -> Bool {
        abs(a.minX - b.minX) < tolerance
            && abs(a.minY - b.minY) < tolerance
            && abs(a.width - b.width) < tolerance
            && abs(a.height - b.height) < tolerance
    }

    private static func peekBaseIconRect(
        iconSide: CGFloat,
        slotIconRect: CGRect?,
        position: DockPosition,
        screen: NSScreen
    ) -> CGRect {
        let sf = screen.frame
        let vf = screen.visibleFrame
        let cornerPad: CGFloat = 12
        switch position {
        case .right:
            let rawY = slotIconRect?.minY ?? (sf.midY - iconSide / 2)
            let minY = vf.minY + cornerPad
            let maxY = max(minY, vf.maxY - cornerPad - iconSide)
            return CGRect(
                x: (sf.maxX - edgeGap - iconSide).rounded(),
                y: min(max(rawY, minY), maxY).rounded(),
                width: iconSide,
                height: iconSide
            )
        case .left:
            let rawY = slotIconRect?.minY ?? (sf.midY - iconSide / 2)
            let minY = vf.minY + cornerPad
            let maxY = max(minY, vf.maxY - cornerPad - iconSide)
            return CGRect(
                x: (sf.minX + edgeGap).rounded(),
                y: min(max(rawY, minY), maxY).rounded(),
                width: iconSide,
                height: iconSide
            )
        case .bottom:
            let rawX = slotIconRect?.minX ?? (sf.midX - iconSide / 2)
            let minX = vf.minX + cornerPad
            let maxX = max(minX, vf.maxX - cornerPad - iconSide)
            return CGRect(
                x: min(max(rawX, minX), maxX).rounded(),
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

    private static func beaconFrame(
        position: DockPosition,
        slotIconRect: CGRect?,
        screen: NSScreen
    ) -> CGRect {
        let sf = screen.frame
        let vf = screen.visibleFrame
        let pad: CGFloat = 10
        let cornerPad: CGFloat = 12
        let thickness: CGFloat = 2.5
        let length: CGFloat = 36

        switch position {
        case .right:
            let w = thickness + pad * 2
            let h = length + pad * 2
            let rawY = (slotIconRect?.midY ?? sf.midY) - h / 2
            let minY = vf.minY + cornerPad - pad
            let maxY = max(minY, vf.maxY - cornerPad + pad - h)
            return CGRect(
                x: (sf.maxX - thickness - 2 - pad).rounded(),
                y: min(max(rawY, minY), maxY).rounded(),
                width: w,
                height: h
            )
        case .left:
            let w = thickness + pad * 2
            let h = length + pad * 2
            let rawY = (slotIconRect?.midY ?? sf.midY) - h / 2
            let minY = vf.minY + cornerPad - pad
            let maxY = max(minY, vf.maxY - cornerPad + pad - h)
            return CGRect(
                x: (sf.minX + 2 - pad).rounded(),
                y: min(max(rawY, minY), maxY).rounded(),
                width: w,
                height: h
            )
        case .bottom:
            let w = length + pad * 2
            let h = thickness + pad * 2
            let rawX = (slotIconRect?.midX ?? sf.midX) - w / 2
            let minX = vf.minX + cornerPad - pad
            let maxX = max(minX, vf.maxX - cornerPad + pad - w)
            return CGRect(
                x: min(max(rawX, minX), maxX).rounded(),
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

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

// MARK: - 视图模型与 SwiftUI 视图

@MainActor
private final class DockPeekIconModel: ObservableObject {
    @Published var isVisible: Bool = false
    @Published var isAnimating: Bool = false
    @Published var bundleID: String = ""
    @Published var pid: pid_t?
    @Published var appName: String = ""
    @Published var icon: NSImage = NSImage()
    @Published var iconFill: CGFloat = 1.0
    @Published var tintColor: NSColor?
    @Published var kind: DockAttentionKind = .attention
    @Published var startedAt: TimeInterval = 0
    @Published var position: DockPosition = .bottom
    @Published var iconSide: CGFloat = 54
    @Published var hopAmplitude: CGFloat = 14
    var targetHopAmplitude: CGFloat = 14
    @Published var isHandingOff: Bool = false
    @Published var pulseEpoch: Int = 0
}

@MainActor
private final class DockEdgeBeaconModel: ObservableObject {
    @Published var position: DockPosition = .bottom
    @Published var tintColor: NSColor?
}

/// 纯净裸图标探头：零外框底壳，仅 App 图标本体 + 120Hz 抛物线弹跳 + 两圈同图标主色清凉柔光涟漪。
private struct DockPeekIconView: View {
    @ObservedObject var model: DockPeekIconModel
    let canvasPad: CGFloat
    let onHoverChanged: (Bool) -> Void
    let onLeftClick: () -> Void

    @State private var hovered = false

    private var rippleColor: Color {
        Color(nsColor: model.tintColor ?? NSColor(srgbRed: 0.48, green: 0.78, blue: 1.0, alpha: 1))
    }

    var body: some View {
        let isVisible = model.isVisible && !model.bundleID.isEmpty
        Group {
            if !isVisible {
                Color.clear
                    .allowsHitTesting(false)
            } else if model.isAnimating {
                TimelineView(.animation(minimumInterval: 1.0 / 120.0)) { context in
                    let elapsed = max(0, context.date.timeIntervalSinceReferenceDate - model.startedAt)
                    let sample = DockLaunchMotion.sample(
                        elapsed: elapsed,
                        maxCycles: model.kind == .launching ? nil : 2
                    )
                    renderContent(sample: sample)
                }
            } else {
                // 隐藏或有限轻唤结束后严禁挂载 TimelineView，保持严格 0Hz 开销
                renderContent(sample: .rest)
            }
        }
        .padding(canvasPad)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(MotionPolicy.animation(PanelMotion.select), value: hovered)
        .focusEffectDisabled(true)
        .onChange(of: model.isVisible) { _, visible in
            if !visible {
                hovered = false
            }
        }
    }

    @ViewBuilder
    private func renderContent(sample: DockLaunchMotion.Sample) -> some View {
        let side = model.iconSide
        let drawSide = side * model.iconFill
        let squircleRadius = side * 0.225
        let effectiveHovered = hovered && !model.isHandingOff
        let hoverScale: CGFloat = effectiveHovered ? 1.06 : 1.0
        let totalShift = CGFloat(sample.hop) * model.hopAmplitude + (effectiveHovered ? 4.0 : 0)
        let offsetX: CGFloat = model.position == .left ? totalShift : (model.position == .right ? -totalShift : 0)
        let offsetY: CGFloat = model.position == .bottom ? -totalShift : 0
        let scaleX: CGFloat = (model.position.isVertical ? CGFloat(sample.normalScale) : CGFloat(sample.tangentScale)) * hoverScale
        let scaleY: CGFloat = (model.position.isVertical ? CGFloat(sample.tangentScale) : CGFloat(sample.normalScale)) * hoverScale
        let helpText = "\(model.appName)（点击打开 · 右键忽略）"

        ZStack {
            rippleRing(
                progress: sample.ripple1Progress,
                opacity: sample.ripple1Opacity,
                side: side,
                radius: squircleRadius
            )
            rippleRing(
                progress: sample.ripple2Progress,
                opacity: sample.ripple2Opacity,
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
                .scaleEffect(x: scaleX, y: scaleY)
                .shadow(color: Color.black.opacity(0.24), radius: 10, y: 4)
                .shadow(color: rippleColor.opacity(effectiveHovered ? 0.30 : 0.16), radius: 8)
                .contentShape(RoundedRectangle(cornerRadius: squircleRadius, style: .continuous))
                .onHover { isOver in
                    hovered = isOver
                    onHoverChanged(isOver)
                }
                .onTapGesture {
                    onLeftClick()
                }
                .help(Text(verbatim: helpText))
        }
        .offset(x: offsetX, y: offsetY)
    }

    @ViewBuilder
    private func rippleRing(progress: Double, opacity: Double, side: CGFloat, radius: CGFloat) -> some View {
        if opacity > 0.005 {
            let p = CGFloat(min(max(progress, 0), 1))
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            shape
                .strokeBorder(rippleColor.opacity(0.75), lineWidth: max(2.2 - 1.4 * p, 0.7))
                .background(
                    shape.fill(rippleColor.opacity(0.14 * Double(1 - p)))
                )
                .frame(width: side, height: side)
                .scaleEffect(0.94 + 0.56 * p)
                .opacity(opacity * 0.90)
                .allowsHitTesting(false)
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
