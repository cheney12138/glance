import SwiftUI
import AppKit
import Combine
import GlanceCore

// MARK: - 状态栏图标 + 居中浮窗控制器

/// 接管状态栏图标与快捷设置浮窗的锚定和生命周期。
///
/// 为什么不直接用 SwiftUI `MenuBarExtra(.window)`：
/// SwiftUI 内部把浮窗按状态栏图标的**左缘对齐并向右展开**（和旧式 `NSMenu` 一样），
/// 当图标位于菜单栏中右侧时，整块弹窗会往右伸出去盖住控制中心与时钟。
/// 改由 `NSStatusItem` + 无边框 `NSPanel` 接管后：
///   1. 水平优先**正居中**在状态栏图标正下方，靠近右缘时自动向左收，永不向右溢出；
///   2. `mouseDown` 即开即关，状态栏按钮高亮态与 `Esc` / 窗外点击 / 失焦收口完全可控；
///   3. macOS 26+ 原生 `NSGlassEffectView(.regular)`，macOS 14–25 自动回退 `.popover` 毛玻璃。
@MainActor
final class StatusBarPopoverController: NSObject {
    private let statusItem: NSStatusItem
    private let permissions: PermissionMonitor
    private let onOpenPermissions: () -> Void
    private let onOpenCheatSheet: () -> Void
    private let onOpenSettings: () -> Void
    private let onCheckForUpdates: () -> Void
    private let onDockConfigChanged: () -> Void
    private let onQuit: () -> Void

    private var panel: KeyablePopoverPanel?
    private var hostingView: PopoverHostingView<QuickSettingsPopover>?
    private var globalMouseMonitor: Any?
    private var localEventMonitor: Any?
    private var resignKeyObserver: NSObjectProtocol?
    private var resignActiveObserver: NSObjectProtocol?
    private var cancellables: Set<AnyCancellable> = []
    private var lastClosedAt: TimeInterval = 0

    private let popoverWidth: CGFloat = 246
    private let cornerRadius: CGFloat = 16
    /// 四周透明阴影呼吸区（配合 radius=10, y=4 的高斯投影，底部 48pt / 左右 40pt / 顶部 32pt 确保拖尾完全衰减到 0，
    /// 绝不被窗口边界裁出淡灰横线；外缘在 `PopoverHostingView.hitTest` 中放行穿透）。
    private let shadowInsets = NSEdgeInsets(top: 32, left: 40, bottom: 48, right: 40)

    init(
        permissions: PermissionMonitor,
        onOpenPermissions: @escaping () -> Void,
        onOpenCheatSheet: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onCheckForUpdates: @escaping () -> Void,
        onDockConfigChanged: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.permissions = permissions
        self.onOpenPermissions = onOpenPermissions
        self.onOpenCheatSheet = onOpenCheatSheet
        self.onOpenSettings = onOpenSettings
        self.onCheckForUpdates = onCheckForUpdates
        self.onDockConfigChanged = onDockConfigChanged
        self.onQuit = onQuit
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        configureStatusButton()
        bindPermissions()
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleStatusBarClick(_:))
        button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        updateStatusIcon(allGranted: permissions.allGranted)
    }

    private func bindPermissions() {
        permissions.$accessibilityGranted
            .combineLatest(permissions.$screenCaptureGranted)
            .receive(on: RunLoop.main)
            .sink { [weak self] ax, sc in
                guard let self else { return }
                self.updateStatusIcon(allGranted: ax && sc)
                if let panel = self.panel, panel.isVisible, let button = self.statusItem.button {
                    self.positionPanel(panel, relativeTo: button)
                }
            }
            .store(in: &cancellables)
    }

    private func updateStatusIcon(allGranted: Bool) {
        guard let button = statusItem.button else { return }
        let image: NSImage?
        if allGranted {
            image = NSImage(named: "MenuBarIcon")
        } else {
            image = NSImage(systemSymbolName: "exclamationmark.triangle",
                            accessibilityDescription: "Glance 需要授权")
        }
        image?.isTemplate = true
        button.image = image
        button.toolTip = allGranted ? "Glance" : "Glance（需要授权）"
    }

    @objc private func handleStatusBarClick(_ sender: AnyObject?) {
        if let panel, panel.isVisible {
            close()
            return
        }
        // 防止 didResignKey 刚在同一拍关窗后 mouseDown 又立刻弹回来
        if ProcessInfo.processInfo.systemUptime - lastClosedAt < 0.15 {
            return
        }
        open()
    }

    func open() {
        guard let button = statusItem.button else { return }
        let panel = ensurePanel()
        positionPanel(panel, relativeTo: button)

        let animate = !MotionPolicy.reduced
        panel.alphaValue = animate ? 0.01 : 1
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        button.highlight(true)
        DispatchQueue.main.async { [weak self] in
            if self?.panel?.isVisible == true {
                self?.statusItem.button?.highlight(true)
            }
        }

        if animate {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.11
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
        installDismissMonitors(for: panel)
    }

    func close() {
        removeDismissMonitors()
        statusItem.button?.highlight(false)
        guard let panel, panel.isVisible else { return }
        lastClosedAt = ProcessInfo.processInfo.systemUptime
        panel.orderOut(nil)
    }

    private func ensurePanel() -> KeyablePopoverPanel {
        if let panel { return panel }

        let rootView = QuickSettingsPopover(
            permissions: permissions,
            cornerRadius: cornerRadius,
            shadowInsets: EdgeInsets(
                top: shadowInsets.top,
                leading: shadowInsets.left,
                bottom: shadowInsets.bottom,
                trailing: shadowInsets.right
            ),
            onRequestClose: { [weak self] in self?.close() },
            onOpenPermissions: onOpenPermissions,
            onOpenCheatSheet: onOpenCheatSheet,
            onOpenSettings: onOpenSettings,
            onCheckForUpdates: onCheckForUpdates,
            onDockConfigChanged: onDockConfigChanged,
            onQuit: onQuit
        )
        let hosting = PopoverHostingView(rootView: rootView)
        hosting.shadowInsets = shadowInsets
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.autoresizingMask = [.width, .height]
        self.hostingView = hosting

        let panel = KeyablePopoverPanel(
            contentRect: NSRect(x: 0, y: 0,
                                width: popoverWidth + shadowInsets.left + shadowInsets.right,
                                height: 220 + shadowInsets.top + shadowInsets.bottom),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // 阴影由 SwiftUI 层贴着 16pt 连续圆角绘制，消除四角方影
        // 紧贴菜单栏（layer 24）之下：既压在全部普通/浮动/全屏窗口之上，又绝不把上沿阴影糊到菜单栏或挡住状态栏点击
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = hosting
        self.panel = panel
        return panel
    }

    private func positionPanel(_ panel: NSPanel, relativeTo button: NSStatusBarButton) {
        guard let buttonWindow = button.window, let hostingView else { return }
        let buttonInWindow = button.convert(button.bounds, to: nil)
        let buttonOnScreen = buttonWindow.convertToScreen(buttonInWindow)
        let screenFrame = (buttonWindow.screen ?? NSScreen.main)?.visibleFrame ?? .zero

        // 固定内容宽 246pt + 四周 shadowInsets，精确测量整体尺寸
        hostingView.layoutSubtreeIfNeeded()
        let totalWidth = popoverWidth + shadowInsets.left + shadowInsets.right
        let verticalPad = shadowInsets.top + shadowInsets.bottom
        let totalHeight = max(120 + verticalPad, ceil(hostingView.fittingSize.height))
        let cardHeight = totalHeight - verticalPad

        let margin: CGFloat = 8
        // 按「可见玻璃卡片」计算居中与防溢出，再扣除 shadowInsets 得到窗口原点；
        // 刘海屏上 buttonOnScreen.minY 可能略高于菜单栏底边，取两者较小值保证紧贴菜单栏下方 6pt。
        let anchorTopY = min(buttonOnScreen.minY, screenFrame.maxY)
        let cardDesiredX = buttonOnScreen.midX - popoverWidth / 2
        let cardClampedX = min(max(cardDesiredX, screenFrame.minX + margin),
                               screenFrame.maxX - popoverWidth - margin)
        let cardOriginY = anchorTopY - cardHeight - 6

        let panelFrame = NSRect(
            x: round(cardClampedX - shadowInsets.left),
            y: round(cardOriginY - shadowInsets.bottom),
            width: totalWidth,
            height: totalHeight
        )
        panel.setFrame(panelFrame, display: true)
        hostingView.frame = NSRect(origin: .zero, size: panelFrame.size)
    }

    private func installDismissMonitors(for panel: NSPanel) {
        removeDismissMonitors()

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.close()
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { // Esc
                    self.close()
                    return nil
                }
                return event
            }
            if event.window === panel {
                let cardRect = NSRect(
                    x: self.shadowInsets.left,
                    y: self.shadowInsets.bottom,
                    width: panel.frame.width - self.shadowInsets.left - self.shadowInsets.right,
                    height: panel.frame.height - self.shadowInsets.top - self.shadowInsets.bottom
                )
                if !cardRect.contains(event.locationInWindow) {
                    self.close()
                }
                return event
            }
            if event.window !== self.statusItem.button?.window {
                self.close()
            }
            return event
        }

        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.close()
            }
        }

        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.close()
            }
        }
    }

    private func removeDismissMonitors() {
        if let m = globalMouseMonitor { NSEvent.removeMonitor(m); globalMouseMonitor = nil }
        if let m = localEventMonitor { NSEvent.removeMonitor(m); localEventMonitor = nil }
        if let o = resignKeyObserver { NotificationCenter.default.removeObserver(o); resignKeyObserver = nil }
        if let o = resignActiveObserver { NotificationCenter.default.removeObserver(o); resignActiveObserver = nil }
    }
}

/// 无边框但可成为 key 的浮窗面板（AppKit 无边框窗口 `canBecomeKey` 默认为 false，不覆写则滑杆/Esc 不响应；
/// 同时放行 `constrainFrameRect`，避免顶部 32pt 透明阴影呼吸区被系统往菜单栏下方硬顶出大片空隙）。
private final class KeyablePopoverPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// 阴影呼吸区点击穿透宿主视图：可见卡片外一律返回 nil，事件透传给底层窗口或菜单栏。
private final class PopoverHostingView<Content: View>: NSHostingView<Content> {
    var shadowInsets = NSEdgeInsets()

    override func hitTest(_ point: NSPoint) -> NSView? {
        let cardRect = NSRect(
            x: shadowInsets.left,
            y: shadowInsets.bottom,
            width: bounds.width - shadowInsets.left - shadowInsets.right,
            height: bounds.height - shadowInsets.top - shadowInsets.bottom
        )
        guard cardRect.contains(point) else { return nil }
        return super.hitTest(point)
    }
}

// MARK: - 快捷设置弹窗视图

/// 菜单栏快捷设置弹窗（紧凑 Control Center 网格布局，宽 246pt）。
///
/// 布局结构（10pt 边距，6pt 间距）：
/// - 极简品牌点缀头：左侧 Glance 考拉 Logo + 名称，右侧精巧版本号胶囊（不占高度、无廉价色带）
/// - 条件警示槽（仅 `!permissions.allGranted` 时出现；权限齐备 0pt 隐藏）
/// - 顶部 3×1 开关阵：保持面板 / 芯片轨道 / 替代程序坞（蓝底图标即开启态）
/// - 悬停触感单行复合卡：左侧总开关 + 右侧「关 / 轻 / 中 / 强」四段药丸（任意档位随时可点）
/// - 实时预览滑杆卡：与 `LivePreviewPool.tiers` 同梯子的 7 档精巧胶囊滑条
/// - 底部 1×4 辅助动作坞：速查 / 设置 / 更新 / 退出（执行即收起弹窗；退出仅 hover 显红）
struct QuickSettingsPopover: View {
    @ObservedObject var permissions: PermissionMonitor
    let cornerRadius: CGFloat
    let shadowInsets: EdgeInsets
    let onRequestClose: () -> Void
    let onOpenPermissions: () -> Void
    let onOpenCheatSheet: () -> Void
    let onOpenSettings: () -> Void
    let onCheckForUpdates: () -> Void
    let onDockConfigChanged: () -> Void
    let onQuit: () -> Void

    @Environment(\.displayScale) private var displayScale

    @AppStorage(Keys.panelPinOnRelease) private var pin = KeyDefaults.pinOnRelease
    @AppStorage(Keys.panelWindowLayout) private var windowLayoutRaw = KeyDefaults.windowLayout
    @AppStorage(Keys.dockEnabled) private var dockEnabled = KeyDefaults.dockEnabled
    @AppStorage(Keys.hapticEnabled) private var haptic = HapticPolicy.enabledDefault
    @AppStorage(Keys.hapticStrength) private var strengthRaw = HapticStrength.medium.rawValue
    @AppStorage(Keys.trackpadPerDeviceEnabled) private var trackpadPerDeviceEnabled = KeyDefaults.trackpadPerDeviceEnabled
    @AppStorage(Keys.hapticStrengthBuiltIn) private var builtInStrengthRaw = KeyDefaults.hapticStrengthBuiltIn
    @AppStorage(Keys.hapticStrengthExternal) private var externalStrengthRaw = KeyDefaults.hapticStrengthExternal
    @AppStorage(Keys.livePreviewTier) private var livePreviewTierRaw = "0"

    @State private var lastNonZeroFps: Int = {
        let cur = LivePreviewPool.tierFps
        return cur > 0 ? cur : 15
    }()
    @State private var hoveringHapticToggle = false
    @State private var hoveringBrandLogo = false
    @State private var brandBoopScale: CGFloat = 1.0
    @State private var activeTrackpadKind: TrackpadKind = TrackpadProfileStore.lastActiveKind ?? .builtIn

    private static let brandLogoSize: CGFloat = 20
    @MainActor private static var brandLogoCache: [Int: CGImage] = [:]

    private static var appVersion: String { AppBuildIdentity.displayVersion }

    /// 16-bit 线性光逐级半采样（512 → 256 → 128 → 64 → 目标像素）预烘品牌小标。
    ///
    /// 病例（2026-12-15 用户反馈 20×20pt logo 锐化很严重）：
    /// `AboutLogo@2x` 为 512×512px，SwiftUI `Image("AboutLogo").resizable().interpolation(.high)`
    /// 在 Metal/CA 单层纹理上直接做 12.8× 下采样且无 mipmap，触发奈奎斯特混叠与三次滤波负瓣振铃
    /// （实测截图拉普拉斯均值 28.37，几乎等同单步双线性 27.83），考拉耳朵与眼镜出现刺眼白边和锯齿。
    /// 改在 16-bit `linearSRGB` 空间逐级折半预烘为 1:1 物理像素位图后，拉普拉斯均值降至 ~15.4，
    /// 静止态 1:1 像素对齐零二次重采样，hover 微缩放（1.07×）仅走温和双线性，边缘自然柔和。
    @MainActor
    private static func downsampledBrandLogo(pixels: Int) -> CGImage? {
        if let cached = brandLogoCache[pixels] { return cached }
        guard let raw = NSImage(named: NSImage.Name("AboutLogo")) else { return nil }
        var proposed = NSRect(x: 0, y: 0, width: 256, height: 256)
        let hints: [NSImageRep.HintKey: Any] = [.ctm: AffineTransform(scale: 2)]
        guard var current = raw.cgImage(forProposedRect: &proposed, context: nil, hints: hints)
            ?? raw.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        guard let linearCS = CGColorSpace(name: CGColorSpace.linearSRGB),
              let srgbCS = CGColorSpace(name: CGColorSpace.sRGB) else {
            return current
        }
        let linearBitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue

        if let liftCtx = CGContext(
            data: nil, width: current.width, height: current.height,
            bitsPerComponent: 16, bytesPerRow: 0,
            space: linearCS, bitmapInfo: linearBitmapInfo
        ) {
            liftCtx.draw(current, in: CGRect(x: 0, y: 0, width: current.width, height: current.height))
            if let lifted = liftCtx.makeImage() { current = lifted }
        }

        while current.width > pixels * 2 {
            let next = max(pixels, current.width / 2)
            guard let stepCtx = CGContext(
                data: nil, width: next, height: next,
                bitsPerComponent: 16, bytesPerRow: 0,
                space: linearCS, bitmapInfo: linearBitmapInfo
            ) else { break }
            stepCtx.interpolationQuality = .medium
            stepCtx.draw(current, in: CGRect(x: 0, y: 0, width: next, height: next))
            guard let stepped = stepCtx.makeImage() else { break }
            current = stepped
        }

        guard let outCtx = CGContext(
            data: nil, width: pixels, height: pixels,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: srgbCS, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        outCtx.interpolationQuality = .medium
        outCtx.draw(current, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        guard let final = outCtx.makeImage() else { return nil }
        brandLogoCache[pixels] = final
        return final
    }

    private var isChipRail: Bool { windowLayoutRaw == WindowLayout.rail.rawValue }
    private var currentStrength: HapticStrength {
        if trackpadPerDeviceEnabled {
            let raw = activeTrackpadKind == .builtIn ? builtInStrengthRaw : externalStrengthRaw
            let fallback: HapticStrength = activeTrackpadKind == .builtIn
                ? TrackpadProfileStore.builtInHapticStrengthDefault
                : TrackpadProfileStore.externalHapticStrengthDefault
            return HapticStrength(rawValue: raw) ?? fallback
        }
        return HapticStrength(rawValue: strengthRaw) ?? .medium
    }
    private var hapticToggleHelp: String {
        if trackpadPerDeviceEnabled {
            return haptic
                ? "点击关闭悬停触感（当前设备：\(activeTrackpadKind.label)「\(currentStrength.label)」档）"
                : "点击开启悬停触感（恢复\(activeTrackpadKind.label)「\(currentStrength.label)」档）"
        }
        return haptic ? "点击关闭悬停触感" : "点击开启悬停触感（恢复「\(currentStrength.label)」档）"
    }
    private var currentFps: Int { max(0, Int(livePreviewTierRaw) ?? 0) }

    private var missingPermissionTitle: String {
        switch (permissions.accessibilityGranted, permissions.screenCaptureGranted) {
        case (false, false): return "需要辅助功能与录屏权限"
        case (false, true):  return "需要辅助功能权限"
        case (true, false):  return "需要屏幕录制权限"
        case (true, true):   return permissions.statusLine
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let cardContent = VStack(spacing: 6) {
            brandHeader

            if !permissions.allGranted {
                permissionBanner
            }

            // 顶部 3×1 紧凑开关阵
            HStack(spacing: 6) {
                QuickCompactTile(
                    title: "保持面板",
                    systemImage: pin ? "pin.fill" : "pin",
                    isOn: pin,
                    help: "松开快捷键后保持面板打开"
                ) {
                    pin.toggle()
                }

                QuickCompactTile(
                    title: "芯片轨道",
                    systemImage: isChipRail ? "sidebar.right" : "square.grid.2x2",
                    isOn: isChipRail,
                    help: isChipRail ? "当前：芯片轨道（点击切回卡片行）" : "当前：卡片行（点击切为芯片轨道）"
                ) {
                    windowLayoutRaw = (isChipRail ? WindowLayout.row : WindowLayout.rail).rawValue
                }

                QuickCompactTile(
                    title: "替代程序坞",
                    systemImage: "dock.rectangle",
                    isOn: dockEnabled,
                    help: dockEnabled && !permissions.allGranted ? "替代系统程序坞（待授权后生效）" : "隐藏并替代系统原生程序坞"
                ) {
                    dockEnabled.toggle()
                    onDockConfigChanged()
                }
            }

            // 悬停触感单行复合卡（关 / 轻 / 中 / 强 四段随时可点，零置灰死锁）
            hapticCard

            // 实时预览紧凑胶囊滑杆卡
            livePreviewCard

            // 发丝分割线：参数调节区 vs 辅助动作坞
            Rectangle()
                .fill(SettingsTheme.hairline)
                .frame(height: 0.5)
                .padding(.vertical, 2)

            // 底部 1×4 辅助动作坞
            HStack(spacing: 4) {
                QuickAuxButton(title: "速查", systemImage: "command", help: "快捷键速查…") {
                    performAndClose(onOpenCheatSheet)
                }
                QuickAuxButton(title: "设置", systemImage: "gearshape", help: "打开 Glance 设置…") {
                    performAndClose(onOpenSettings)
                }
                QuickAuxButton(title: "更新", systemImage: "arrow.triangle.2.circlepath", help: "检查更新…") {
                    performAndClose(onCheckForUpdates)
                }
                QuickAuxButton(title: "退出", systemImage: "power", isDestructive: true, help: "退出 Glance") {
                    performAndClose(onQuit)
                }
            }
        }
        .padding(10)
        .frame(width: 246)
        .fixedSize(horizontal: false, vertical: true)

        Group {
            if #available(macOS 26.0, *) {
                cardContent
                    .glassEffect(.regular, in: shape)
            } else {
                cardContent
                    .background(PopoverLegacyBackdrop(cornerRadius: cornerRadius))
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
            }
        }
        .shadow(color: PanelColors.ringGlassContactShadow, radius: 1.8, x: 0, y: 1)
        .shadow(color: PanelColors.ringGlassLiftShadowCompact, radius: 10, x: 0, y: 4)
        .padding(shadowInsets)
        .focusEffectDisabled(!SettingsTheme.showsFocusRing)
        .onAppear {
            if currentFps > 0 { lastNonZeroFps = currentFps }
            activeTrackpadKind = TrackpadProfileStore.lastActiveKind ?? .builtIn
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            activeTrackpadKind = TrackpadProfileStore.lastActiveKind ?? .builtIn
        }
        .onReceive(NotificationCenter.default.publisher(for: TrackpadProfileStore.activeKindDidChangeNotification)) { _ in
            activeTrackpadKind = TrackpadProfileStore.lastActiveKind ?? .builtIn
        }
    }

    // MARK: - 极简品牌点缀头（考拉 Logo + 名称 + 轻版本号胶囊）

    @ViewBuilder
    private var brandLogoImage: some View {
        let scale = max(1, displayScale)
        let pixels = max(20, Int((Self.brandLogoSize * scale).rounded()))
        if let cg = Self.downsampledBrandLogo(pixels: pixels) {
            Image(decorative: cg, scale: scale)
                .frame(width: Self.brandLogoSize, height: Self.brandLogoSize)
        } else {
            Image("AboutLogo")
                .resizable()
                .interpolation(.medium)
                .frame(width: Self.brandLogoSize, height: Self.brandLogoSize)
        }
    }

    private var brandHeader: some View {
        HStack(spacing: 7) {
            brandLogoImage
                .shadow(color: .black.opacity(hoveringBrandLogo ? 0.16 : 0.10), radius: hoveringBrandLogo ? 2.5 : 1.5, y: hoveringBrandLogo ? 1 : 0.75)
                .scaleEffect(brandBoopScale * (hoveringBrandLogo ? 1.07 : 1.0))
                .onHover { over in
                    withAnimation(MotionPolicy.animation(.easeOut(duration: 0.14))) {
                        hoveringBrandLogo = over
                    }
                }
                .onTapGesture {
                    withAnimation(MotionPolicy.animation(.spring(response: 0.18, dampingFraction: 0.55))) {
                        brandBoopScale = 0.88
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        withAnimation(MotionPolicy.animation(.spring(response: 0.28, dampingFraction: 0.55))) {
                            brandBoopScale = 1.0
                        }
                    }
                }

            Text("Glance")
                .font(.system(size: 12.5, weight: .semibold))
                .tracking(-0.15)
                .foregroundStyle(SettingsTheme.ink)

            Spacer(minLength: 4)

            if !Self.appVersion.isEmpty {
                let isDev = AppBuildIdentity.isLocalDevBuild
                Text("v\(Self.appVersion)")
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(isDev ? Color.orange : SettingsTheme.ink2)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isDev ? Color.orange.opacity(0.11) : Color.primary.opacity(0.055))
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(isDev ? Color.orange.opacity(0.32) : SettingsTheme.hairline, lineWidth: 0.5)
                            )
                    )
            }
        }
        .padding(.horizontal, 2)
        .padding(.top, 1)
        .padding(.bottom, 2)
    }

    // MARK: - 顶部条件权限警示条（缺权才出现）

    private var permissionBanner: some View {
        Button {
            performAndClose(onOpenPermissions)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(missingPermissionTitle)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(SettingsTheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("去授权 ›")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.orange)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.orange.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.24), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(QuickPressScaleStyle(scale: 0.985))
    }

    // MARK: - 悬停触感 + 关/轻/中/强复合卡

    private var hapticCard: some View {
        HStack(spacing: 6) {
            Button {
                haptic.toggle()
                if haptic {
                    let previewKind = trackpadPerDeviceEnabled ? activeTrackpadKind : nil
                    DispatchQueue.main.async { Haptics.fire(.hoverAppRow, deviceKind: previewKind, trace: "快捷设置试震") }
                }
            } label: {
                HStack(spacing: 7) {
                    QuickIconBadge(systemImage: "waveform", isOn: haptic, size: 24, iconSize: 11)
                    Text("悬停触感")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(haptic ? SettingsTheme.ink : SettingsTheme.ink2)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(QuickPressScaleStyle(scale: 0.98))
            .onHover { hoveringHapticToggle = $0 }
            .help(hapticToggleHelp)

            HStack(spacing: 1.5) {
                hapticPillOption(label: "关", selected: !haptic) {
                    haptic = false
                }
                ForEach(HapticStrength.allCases, id: \.self) { level in
                    hapticPillOption(label: level.label, selected: haptic && currentStrength == level) {
                        setStrength(level)
                        haptic = true
                        let previewKind = trackpadPerDeviceEnabled ? activeTrackpadKind : nil
                        DispatchQueue.main.async { Haptics.fire(.hoverAppRow, deviceKind: previewKind, trace: "快捷设置切换强度试震") }
                    }
                }
            }
            .padding(2)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6.5)
        .background(QuickTileSurface(isOn: haptic, hovered: hoveringHapticToggle))
        .animation(MotionPolicy.animation(SettingsMotion.hover), value: hoveringHapticToggle)
        .animation(MotionPolicy.animation(SettingsMotion.tint), value: haptic)
    }

    private func setStrength(_ level: HapticStrength) {
        if trackpadPerDeviceEnabled {
            switch activeTrackpadKind {
            case .builtIn: builtInStrengthRaw = level.rawValue
            case .external: externalStrengthRaw = level.rawValue
            }
        } else {
            strengthRaw = level.rawValue
        }
    }

    private func hapticPillOption(label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? SettingsTheme.ink : SettingsTheme.ink2)
                .frame(width: 22, height: 20)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                            .shadow(color: .black.opacity(0.10), radius: 1, y: 0.5)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(QuickPressScaleStyle(scale: 0.94))
    }

    // MARK: - 实时预览紧凑胶囊滑杆卡

    private var livePreviewCard: some View {
        let active = currentFps > 0
        return VStack(spacing: 7) {
            HStack(spacing: 6) {
                Button {
                    if currentFps > 0 {
                        lastNonZeroFps = currentFps
                        applyLivePreviewFps(0)
                    } else {
                        applyLivePreviewFps(lastNonZeroFps)
                    }
                } label: {
                    HStack(spacing: 7) {
                        QuickIconBadge(
                            systemImage: active ? "play.rectangle.fill" : "play.rectangle",
                            isOn: active,
                            size: 20,
                            iconSize: 10
                        )
                        Text("实时预览")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(SettingsTheme.ink)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(QuickPressScaleStyle(scale: 0.97))

                Spacer(minLength: 4)

                Text(LivePreviewPool.tierLabel(currentFps))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(active ? SettingsTheme.beam : SettingsTheme.ink2)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(MotionPolicy.animation(SettingsMotion.status), value: currentFps)
            }

            CapsuleTierSlider(
                tiers: LivePreviewPool.tiers,
                value: currentFps,
                onChange: applyLivePreviewFps
            )
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7.5)
        .background(QuickTileSurface(isOn: false, hovered: false))
    }

    private func applyLivePreviewFps(_ fps: Int) {
        let snapped = LivePreviewPool.tiers.min(by: { abs($0 - fps) < abs($1 - fps) }) ?? 0
        guard snapped != currentFps else { return }
        if snapped > 0 { lastNonZeroFps = snapped }
        livePreviewTierRaw = String(snapped)
        LivePreviewPool.shared.tierChanged()
    }

    private func performAndClose(_ action: @escaping () -> Void) {
        onRequestClose()
        DispatchQueue.main.async {
            action()
        }
    }
}

// MARK: - 子组件

/// macOS 14–25 降级毛玻璃背景（macOS 26+ 走原生 `.glassEffect(.regular, in: shape)`）。
private struct PopoverLegacyBackdrop: NSViewRepresentable {
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let vfx = NSVisualEffectView()
        vfx.material = .popover
        vfx.state = .active
        vfx.blendingMode = .behindWindow
        vfx.wantsLayer = true
        vfx.layer?.cornerRadius = cornerRadius
        vfx.layer?.cornerCurve = .continuous
        vfx.layer?.masksToBounds = true
        return vfx
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.layer?.cornerRadius != cornerRadius {
            nsView.layer?.cornerRadius = cornerRadius
        }
    }
}

private struct QuickTileSurface: View {
    let isOn: Bool
    let hovered: Bool

    var body: some View {
        let fill: Color = isOn
            ? SettingsTheme.beam.opacity(hovered ? 0.14 : 0.10)
            : Color.primary.opacity(hovered ? 0.075 : 0.045)
        let border: Color = isOn
            ? SettingsTheme.beam.opacity(0.16)
            : Color.primary.opacity(0.055)

        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(fill)
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(border, lineWidth: 0.5)
            )
    }
}

private struct QuickIconBadge: View {
    let systemImage: String
    let isOn: Bool
    var size: CGFloat = 24
    var iconSize: CGFloat = 11

    var body: some View {
        ZStack {
            Circle()
                .fill(isOn ? SettingsTheme.beam : Color.primary.opacity(0.08))
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(isOn ? Color.white : SettingsTheme.ink2)
        }
        .frame(width: size, height: size)
        .animation(MotionPolicy.animation(SettingsMotion.tint), value: isOn)
    }
}

/// 紧凑纵向开关方格（3×1 顶排专用：图标在上 + 标题在下）
private struct QuickCompactTile: View {
    let title: String
    let systemImage: String
    let isOn: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                QuickIconBadge(systemImage: systemImage, isOn: isOn, size: 24, iconSize: 11)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isOn ? SettingsTheme.ink : SettingsTheme.ink2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(QuickTileButtonStyle(isOn: isOn))
        .help(help)
    }
}

private struct QuickTileButtonStyle: ButtonStyle {
    let isOn: Bool

    func makeBody(configuration: Configuration) -> some View {
        TileBody(configuration: configuration, isOn: isOn)
    }

    private struct TileBody: View {
        let configuration: Configuration
        let isOn: Bool
        @State private var hovering = false

        var body: some View {
            configuration.label
                .background(QuickTileSurface(isOn: isOn, hovered: hovering))
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .scaleEffect(configuration.isPressed ? 0.965 : 1)
                .animation(MotionPolicy.animation(SettingsMotion.hover), value: hovering)
                .animation(MotionPolicy.animation(SettingsMotion.tint), value: isOn)
                .animation(MotionPolicy.animation(SettingsMotion.press), value: configuration.isPressed)
                .onHover { hovering = $0 }
        }
    }
}

private struct QuickAuxButton: View {
    let title: String
    let systemImage: String
    var isDestructive: Bool = false
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .medium))
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
        }
        .buttonStyle(QuickAuxButtonStyle(isDestructive: isDestructive))
        .help(help)
    }
}

private struct QuickAuxButtonStyle: ButtonStyle {
    let isDestructive: Bool

    func makeBody(configuration: Configuration) -> some View {
        AuxBody(configuration: configuration, isDestructive: isDestructive)
    }

    private struct AuxBody: View {
        let configuration: Configuration
        let isDestructive: Bool
        @State private var hovering = false

        private var fgColor: Color {
            if isDestructive && hovering { return .red }
            return hovering ? SettingsTheme.ink : SettingsTheme.ink2
        }

        private var bgColor: Color {
            if isDestructive && hovering { return Color.red.opacity(0.11) }
            return hovering ? Color.primary.opacity(0.07) : .clear
        }

        var body: some View {
            configuration.label
                .foregroundStyle(fgColor)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(bgColor)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .scaleEffect(configuration.isPressed ? 0.95 : 1)
                .animation(MotionPolicy.animation(SettingsMotion.hover), value: hovering)
                .animation(MotionPolicy.animation(SettingsMotion.press), value: configuration.isPressed)
                .onHover { hovering = $0 }
        }
    }
}

private struct QuickPressScaleStyle: ButtonStyle {
    var scale: CGFloat = 0.97

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(MotionPolicy.animation(SettingsMotion.press), value: configuration.isPressed)
    }
}

/// 控制中心风格的精巧离散刻度胶囊滑条（单击跳转 + 拖拽吸附到 `tiers` 梯子）。
private struct CapsuleTierSlider: View {
    let tiers: [Int]
    let value: Int
    let onChange: (Int) -> Void

    private let trackHeight: CGFloat = 16
    private let knobSize: CGFloat = 12
    private let inset: CGFloat = 2

    private var activeIndex: Int {
        guard !tiers.isEmpty else { return 0 }
        return tiers.enumerated().min(by: { abs($0.element - value) < abs($1.element - value) })?.offset ?? 0
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let count = max(1, tiers.count)
            let span = max(1, count - 1)
            let edge = knobSize / 2 + inset
            let usable = max(0, w - edge * 2)
            let knobX = edge + usable * (CGFloat(activeIndex) / CGFloat(span))
            let fillW = activeIndex == 0 ? 0 : min(w, knobX + edge)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                    )

                if fillW > 0 {
                    Capsule()
                        .fill(SettingsTheme.beam)
                        .frame(width: fillW, height: trackHeight)
                }

                // 刻度圆点
                ForEach(0..<count, id: \.self) { idx in
                    let dotX = edge + usable * (CGFloat(idx) / CGFloat(span))
                    let covered = activeIndex > 0 && idx < activeIndex
                    Circle()
                        .fill(covered ? Color.white.opacity(0.42) : Color.primary.opacity(0.20))
                        .frame(width: 2.5, height: 2.5)
                        .position(x: dotX, y: trackHeight / 2)
                }

                // 白色圆钮
                Circle()
                    .fill(Color.white)
                    .frame(width: knobSize, height: knobSize)
                    .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.5)
                    .position(x: knobX, y: trackHeight / 2)
            }
            .animation(MotionPolicy.animation(SettingsMotion.hover), value: activeIndex)
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard usable > 0, !tiers.isEmpty else { return }
                        let ratio = min(1, max(0, (drag.location.x - edge) / usable))
                        let idx = Int((ratio * CGFloat(span)).rounded())
                        onChange(tiers[min(tiers.count - 1, max(0, idx))])
                    }
            )
        }
        .frame(height: trackHeight)
        .accessibilityElement()
        .accessibilityLabel("实时预览帧率")
        .accessibilityValue(LivePreviewPool.tierLabel(value))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                if activeIndex + 1 < tiers.count { onChange(tiers[activeIndex + 1]) }
            case .decrement:
                if activeIndex - 1 >= 0 { onChange(tiers[activeIndex - 1]) }
            @unknown default:
                break
            }
        }
    }
}
