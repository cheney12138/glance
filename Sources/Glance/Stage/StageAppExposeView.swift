import AppKit
import GlanceCore
import SwiftUI

/// Glance 增强版「当前 App 聚焦窗格」（四指下滑呼出）：
/// - 与自由排窗工作台共享 `StageOverlayWindow` 与液态玻璃 token（4pt 网格、共心圆角、零 `.transition`、无蓝焦点环）；
/// - 顶栏浮岛：App 图标 + 名称 + 计数 + 多屏切换胶囊 + 全部还原 / 一键并排 / 自由排窗；
/// - 中央自适应大缩略图网格：独立观察 `Snapshotter.shared`，不拖累顶栏与底栏重绘；
/// - 底部极简快捷键提示胶囊。
struct StageAppExposeView: View {
    @ObservedObject var controller: StageController
    let containerSize: CGSize
    let iconEpoch: Int

    var body: some View {
        let windows = controller.displayedExposeWindows
        let hasOtherScreens = !controller.exposeOtherScreenWindows.isEmpty

        VStack(spacing: 16) {
            Spacer(minLength: 32)

            topBar(windows: windows, hasOtherScreens: hasOtherScreens)
                .zIndex(3)

            bannerSlot
                .zIndex(4)

            StageExposeGridView(
                hiResStore: controller.exposeHiResStore,
                entranceAnimator: controller.entranceAnimator,
                windows: windows,
                selectedWID: controller.exposeSelectedWID,
                contextScreenName: controller.contextScreenName,
                includeAllScreens: controller.exposeIncludeAllScreens,
                hasMultipleScreens: controller.hasMultipleScreens,
                containerSize: containerSize,
                glassEpoch: controller.glassEpoch,
                iconEpoch: iconEpoch,
                columns: controller.exposeGridColumnCount(for: windows.count),
                onFocus: { controller.focusExposeWindow($0) },
                onFillAndFocus: { controller.fillAndFocusExposeWindow($0) },
                onClose: { controller.closeExposeWindow($0) },
                onToggleMinimize: { controller.toggleMinimizeExposeWindow($0) },
                onMoveScreen: { controller.moveExposeWindowToNextScreen($0) },
                onOpenWorkbench: { controller.switchExposeToWorkbench() }
            )
            .zIndex(2)

            shortcutHintBar
                .zIndex(3)

            Spacer(minLength: 14)
        }
        .padding(.horizontal, StageMetrics.screenEdgeMargin)
        .padding(.vertical, 12)
        .frame(width: containerSize.width, height: containerSize.height)
        .focusEffectDisabled(true)
    }

    // MARK: - 顶栏浮岛

    private func topBar(windows: [StageWindowItem], hasOtherScreens: Bool) -> some View {
        let totalCount = controller.exposeWindows.count + controller.exposeOtherScreenWindows.count
        let minimizedCount = controller.exposeMinimizedCount
        let maxTopBarWidth = max(560, containerSize.width - StageMetrics.screenEdgeMargin * 2)

        return StageGlassSurface(cornerRadius: StageMetrics.topBarRadius, epoch: controller.glassEpoch) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    if let pid = controller.exposeAppPID {
                        StageAppIcon(
                            pid: pid,
                            bundleID: controller.exposeAppBundleID,
                            size: 24,
                            iconEpoch: iconEpoch
                        )
                        .fixedSize()
                    } else {
                        Image(systemName: "macwindow.on.rectangle")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(StageColors.textSecondary)
                            .frame(width: 24, height: 24)
                            .fixedSize()
                    }

                    Text(controller.exposeAppName.isEmpty ? "当前应用" : controller.exposeAppName)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(StageColors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    countBadge(windowCount: windows.count, minimizedCount: minimizedCount)
                        .fixedSize(horizontal: true, vertical: false)

                    if hasOtherScreens || controller.exposeIncludeAllScreens {
                        dividerLine
                            .fixedSize()

                        screenScopeControl(totalCount: totalCount)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.leading, 6)

                HStack(spacing: 8) {
                    secondaryActionCapsule(minimizedCount: minimizedCount)

                    if controller.canAutoTileExposeWindows {
                        StageExposePrimaryButton(
                            title: controller.exposeAutoTileLabel,
                            keycap: "⌘T",
                            action: { controller.autoTileExposeWindows() }
                        )
                    } else if controller.canFillExposeWindows {
                        StageExposePrimaryButton(
                            icon: "arrow.up.left.and.arrow.down.right",
                            title: controller.exposeFillLabel,
                            keycap: "⌘F",
                            action: { controller.fillAllExposeWindows() }
                        )
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
        }
        .frame(maxWidth: maxTopBarWidth)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func secondaryActionCapsule(minimizedCount: Int) -> some View {
        let capsuleShape = RoundedRectangle(cornerRadius: StageMetrics.topBarItemRadius + 2, style: .continuous)
        let showSecondaryFill = controller.canFillExposeWindows && controller.canAutoTileExposeWindows

        return HStack(spacing: 2) {
            if minimizedCount > 0 {
                StageExposeGhostButton(
                    title: "全部还原",
                    icon: "arrow.uturn.up",
                    tooltip: "还原当前列表中全部已最小化窗口",
                    action: { controller.restoreAllExposeMinimizedWindows() }
                )
                secondaryActionDivider
            }

            if showSecondaryFill {
                StageExposeGhostButton(
                    title: controller.exposeFillLabel,
                    icon: "arrow.up.left.and.arrow.down.right",
                    keycap: "⌘F",
                    tooltip: "将该应用当前列表可见窗口一键撑满工作区（⌘F，6 秒内可恢复原位）",
                    action: { controller.fillAllExposeWindows() }
                )
                secondaryActionDivider
            }

            StageExposeGhostButton(
                title: "自由排窗",
                icon: "square.grid.2x2",
                tooltip: "切入自由排窗工作台继续排布",
                action: { controller.switchExposeToWorkbench() }
            )
        }
        .padding(2)
        .background(
            capsuleShape
                .fill(StageColors.subtleTrack)
        )
        .overlay(
            capsuleShape
                .strokeBorder(StageColors.recessedTrackBorder, lineWidth: 0.5)
                .allowsHitTesting(false)
        )
    }

    private var secondaryActionDivider: some View {
        Rectangle()
            .fill(StageColors.hairline)
            .frame(width: 0.5, height: 12)
    }

    private func countBadge(windowCount: Int, minimizedCount: Int) -> some View {
        let text: String = minimizedCount > 0
            ? "\(windowCount) 扇窗口 · \(minimizedCount) 已最小化"
            : "\(windowCount) 扇窗口"

        return Text(text)
            .font(.system(size: 11.5, weight: .medium, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(StageColors.textSecondary)
    }

    private var dividerLine: some View {
        Rectangle()
            .fill(StageColors.hairline)
            .frame(width: 0.5, height: 16)
    }

    private func screenScopeControl(totalCount: Int) -> some View {
        let currentScope: StageExposeScope = controller.exposeIncludeAllScreens ? .allScreens : .currentScreen

        return HStack(spacing: 2) {
            scopeSegmentButton(
                title: "本屏",
                scope: .currentScreen,
                isActive: currentScope == .currentScreen,
                action: {
                    if controller.exposeIncludeAllScreens {
                        controller.toggleExposeAllScreens()
                    }
                }
            )
            scopeSegmentButton(
                title: "全部屏 \(totalCount)",
                scope: .allScreens,
                isActive: currentScope == .allScreens,
                action: {
                    if !controller.exposeIncludeAllScreens {
                        controller.toggleExposeAllScreens()
                    }
                }
            )
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: StageMetrics.topBarItemRadius + 2, style: .continuous)
                .fill(StageColors.subtleTrack)
        )
        .overlay(
            RoundedRectangle(cornerRadius: StageMetrics.topBarItemRadius + 2, style: .continuous)
                .strokeBorder(StageColors.recessedTrackBorder, lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .coordinateSpace(name: "stage.exposeScopeTrack")
        .backgroundPreferenceValue(StageLiquidItemFrameKey<StageExposeScope>.self) { frames in
            StageLiquidSlidingPill(
                targetRect: frames[currentScope],
                cornerRadius: StageMetrics.topBarItemRadius,
                fillOpacity: 0.16,
                borderOpacity: 0.44,
                showShadow: true
            )
        }
    }

    private func scopeSegmentButton(
        title: String,
        scope: StageExposeScope,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: isActive ? .semibold : .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(isActive ? StageColors.textPrimary : StageColors.textSecondary)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .contentShape(RoundedRectangle(cornerRadius: StageMetrics.topBarItemRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: StageLiquidItemFrameKey<StageExposeScope>.self,
                    value: [scope: proxy.frame(in: .named("stage.exposeScopeTrack"))]
                )
            }
        )
    }

    // MARK: - 轻提示浮条

    private var bannerSlot: some View {
        let banner = controller.bannerMessage
        return ZStack {
            if let banner {
                StageGlassSurface(
                    cornerRadius: StageMetrics.pillRadius,
                    epoch: controller.glassEpoch,
                    compactShadow: true,
                    overrideBorderColor: banner.isWarning ? StageColors.limitAmber.opacity(0.65) : nil,
                    tintOverlay: banner.isWarning ? StageColors.limitAmber.opacity(0.14) : nil
                ) {
                    HStack(spacing: 6) {
                        Image(systemName: banner.isWarning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(banner.isWarning ? StageColors.limitAmber : Color.accentColor)

                        Text(banner.text)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(StageColors.textPrimary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                }
                .fixedSize(horizontal: true, vertical: true)
                .id(banner.id)
                .allowsHitTesting(false)
            }
        }
        .frame(height: banner == nil ? 0 : 30)
        .opacity(banner == nil ? 0 : 1)
        .offset(y: banner == nil ? -4 : 0)
        .animation(StageMetrics.quickFade, value: banner?.id)
    }

    // MARK: - 底部快捷键提示胶囊

    private var shortcutHintBar: some View {
        let showAutoTile = controller.canAutoTileExposeWindows
        let showFill = controller.canFillExposeWindows
        let showFillSingle = containerSize.width >= 1000 && !controller.displayedExposeWindows.isEmpty
        let hasLayoutHints = showAutoTile || showFill || showFillSingle

        return StageGlassSurface(
            cornerRadius: StageMetrics.pillRadius,
            epoch: controller.glassEpoch,
            compactShadow: true
        ) {
            HStack(spacing: 12) {
                hintItem(key: "1–9 / ↩", label: "聚焦")

                hintSeparator

                HStack(spacing: 8) {
                    hintItem(key: "⌘W", label: "关窗")
                    hintItem(key: "⌘M", label: "最小化")
                    if controller.hasMultipleScreens {
                        hintItem(key: "⌘⇧M", label: "移屏")
                    }
                }

                if hasLayoutHints {
                    hintSeparator

                    HStack(spacing: 8) {
                        if showAutoTile {
                            hintItem(key: "⌘T", label: controller.exposeAutoTileLabel)
                        }
                        if showFill {
                            hintItem(key: "⌘F", label: controller.exposeFillLabel)
                        }
                        if showFillSingle {
                            hintItem(key: "⌘⇧F", label: "撑满此窗")
                        }
                    }
                }

                hintSeparator

                hintItem(key: "Esc / 上滑", label: "退出")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
        .fixedSize(horizontal: true, vertical: true)
        .allowsHitTesting(false)
    }

    private func hintItem(key: String, label: String) -> some View {
        HStack(spacing: 5) {
            StageKeycap(text: key)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(StageColors.textSecondary)
        }
    }

    private var hintSeparator: some View {
        Rectangle()
            .fill(StageColors.hairline)
            .frame(width: 0.5, height: 11)
    }
}

// MARK: - 中央自适应网格（独立隔离 Snapshotter.shared 订阅）

private struct StageExposeGridView: View {
    @ObservedObject private var snapshotter = Snapshotter.shared
    @ObservedObject var hiResStore: StageExposeHiResStore
    let entranceAnimator: StageEntranceAnimator
    let windows: [StageWindowItem]
    let selectedWID: CGWindowID?
    let contextScreenName: String
    let includeAllScreens: Bool
    let hasMultipleScreens: Bool
    let containerSize: CGSize
    let glassEpoch: Int
    let iconEpoch: Int
    let columns: Int
    let onFocus: (CGWindowID) -> Void
    let onFillAndFocus: (CGWindowID) -> Void
    let onClose: (CGWindowID) -> Void
    let onToggleMinimize: (CGWindowID) -> Void
    let onMoveScreen: (CGWindowID) -> Void
    let onOpenWorkbench: () -> Void

    var body: some View {
        if windows.isEmpty {
            emptyState
        } else {
            let spacing: CGFloat = windows.count <= 4 ? 20 : 16
            let availW = max(480, containerSize.width - StageMetrics.screenEdgeMargin * 2 - 48)
            let availH = max(260, containerSize.height - 236)
            let cardSize = computeCardSize(
                count: windows.count,
                columns: columns,
                availW: availW,
                availH: availH,
                spacing: spacing
            )
            let gridColumns = Array(
                repeating: GridItem(.fixed(cardSize.width), spacing: spacing),
                count: max(1, columns)
            )
            let gridContent = LazyVGrid(columns: gridColumns, spacing: spacing) {
                ForEach(Array(windows.enumerated()), id: \.element.id) { index, item in
                    let isSelected = selectedWID == item.wid
                    let isOtherScreen = includeAllScreens
                        && item.screenName != nil
                        && item.screenName != contextScreenName

                    StageExposeDepthCardWrapper(
                        entranceAnimator: entranceAnimator,
                        index: index,
                        cardSize: cardSize,
                        isSelected: isSelected
                    ) {
                        StageExposeCardView(
                            item: item,
                            index: index,
                            cardSize: cardSize,
                            snapshotImage: resolvedSnapshotImage(for: item),
                            isSelected: isSelected,
                            isOtherScreen: isOtherScreen,
                            hasMultipleScreens: hasMultipleScreens,
                            iconEpoch: iconEpoch,
                            onFocus: { onFocus(item.wid) },
                            onFillAndFocus: { onFillAndFocus(item.wid) },
                            onClose: { onClose(item.wid) },
                            onToggleMinimize: { onToggleMinimize(item.wid) },
                            onMoveScreen: { onMoveScreen(item.wid) }
                        )
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            if windows.count > 9 {
                ScrollView(.vertical, showsIndicators: false) {
                    gridContent
                        .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: availH)
            } else {
                VStack {
                    Spacer(minLength: 0)
                    gridContent
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: availH)
            }
        }
    }

    private var emptyState: some View {
        VStack {
            Spacer(minLength: 0)
            StageGlassSurface(
                cornerRadius: StageMetrics.toastRadius,
                epoch: glassEpoch,
                compactShadow: false
            ) {
                VStack(spacing: 12) {
                    Image(systemName: "macwindow.on.rectangle")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(StageColors.textSecondary.opacity(0.82))

                    Text("当前屏幕暂无可聚焦窗口")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(StageColors.textPrimary)

                    StageExposeLightButton(
                        title: "打开自由排窗",
                        icon: "square.grid.2x2",
                        tooltip: "切入自由排窗工作台",
                        action: onOpenWorkbench
                    )
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
            }
            .fixedSize(horizontal: true, vertical: true)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func resolvedSnapshotImage(for item: StageWindowItem) -> NSImage? {
        if let hiRes = hiResStore.image(for: item.wid, matchingWindowSize: item.record.bounds.size) {
            return hiRes
        }
        guard let fallback = snapshotter.cache[item.wid] else { return nil }
        let fw = fallback.size.width
        let fh = fallback.size.height
        let rw = item.record.bounds.width
        let rh = item.record.bounds.height
        guard fw > 1, fh > 1, rw > 1, rh > 1 else { return fallback }
        // 若旧低清缩略图宽高比与当前窗口偏离超过 6%（例如窗口刚被最大化/拖宽），
        // 放弃展示失配旧图，避免 `.scaledToFill()` 放大裁切顶栏后再被高清图替换时画面剧烈跳变。
        let fallbackAspect = fw / fh
        let liveAspect = rw / rh
        guard abs(fallbackAspect - liveAspect) / max(liveAspect, 0.01) <= 0.06 else {
            return nil
        }
        return fallback
    }

    private func computeCardSize(
        count: Int,
        columns: Int,
        availW: CGFloat,
        availH: CGFloat,
        spacing: CGFloat
    ) -> CGSize {
        let aspect: CGFloat
        if count == 1, let first = windows.first, first.record.bounds.height > 1 {
            let raw = first.record.bounds.width / first.record.bounds.height
            aspect = max(0.75, min(2.2, raw))
        } else {
            aspect = 16.0 / 10.0
        }
        let safeCols = max(1, columns)
        let maxTotalRows = count > 9 ? 3 : max(1, Int(ceil(Double(count) / Double(safeCols))))

        let rawWByWidth: CGFloat
        if count == 1 {
            rawWByWidth = min(820, containerSize.width * 0.56)
        } else {
            let totalGapX = spacing * CGFloat(safeCols - 1)
            let fraction: CGFloat = count == 2 ? 0.88 : (count == 4 ? 0.80 : 0.94)
            rawWByWidth = (availW * fraction - totalGapX) / CGFloat(safeCols)
        }

        let totalGapY = spacing * CGFloat(maxTotalRows - 1) + 20
        let maxHPerRow = max(140, (availH - totalGapY) / CGFloat(maxTotalRows))
        let rawWByHeight = maxHPerRow * aspect

        let finalW = max(210, min(rawWByWidth, rawWByHeight)).rounded()
        let finalH = max(132, (finalW / aspect).rounded())
        return CGSize(width: finalW, height: finalH)
    }
}

// MARK: - 中间窗口独立 GPU Z 轴景深壳（纯 CALayer + CASpringAnimation + 显式矢量 shadowPath）

private enum StageExposeDepthSpec {
    static let preEnterScale: CGFloat = 0.90
    static let preEnterOpacity: Float = 0.68
    static let exitingScale: CGFloat = 0.93
    static let cardCornerRadius: CGFloat = 14
    static let haloBleed: CGFloat = 4
    static let animTransformKey = "stage.expose.depthTransform"
    static let animOpacityKey = "stage.expose.depthOpacity"
    /// 对应 SwiftUI `.spring(response: 0.34, dampingFraction: 0.88)`:
    /// `ωn = 2π / 0.34 ≈ 18.48`, `stiffness = ωn² ≈ 341.5`, `damping = 2ζωn ≈ 32.52`。
    static let springStiffness: CGFloat = 341.5
    static let springDamping: CGFloat = 32.52
}

private struct StageExposeDepthCardWrapper<Content: View>: View {
    @ObservedObject var entranceAnimator: StageEntranceAnimator
    let index: Int
    let cardSize: CGSize
    let isSelected: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        let t = entranceAnimator.transition
        StageExposeDepthHostRepresentable(
            transition: t,
            index: index,
            cardSize: cardSize,
            isSelected: isSelected,
            content: content().padding(StageExposeDepthSpec.haloBleed)
        )
        .frame(width: cardSize.width, height: cardSize.height)
    }
}

private struct StageExposeDepthHostRepresentable<Content: View>: NSViewRepresentable {
    let transition: StageDepthTransition
    let index: Int
    let cardSize: CGSize
    let isSelected: Bool
    let content: Content

    func makeNSView(context: Context) -> StageExposeDepthHostView<Content> {
        let view = StageExposeDepthHostView(rootView: content)
        view.apply(
            rootView: content,
            transition: transition,
            index: index,
            cardSize: cardSize,
            isSelected: isSelected
        )
        return view
    }

    func updateNSView(_ nsView: StageExposeDepthHostView<Content>, context: Context) {
        nsView.apply(
            rootView: content,
            transition: transition,
            index: index,
            cardSize: cardSize,
            isSelected: isSelected
        )
    }
}

/// 纯 GPU Render-Server 驱动的聚焦窗口大卡容器：
/// - 景深进退场（`0.90 → 1.0 → 0.93`、`opacity 0.68 → 1.0 → 0.0`）直接向 `animatedContainer.layer`
///   提交 `CASpringAnimation` / `CABasicAnimation`，零主线程帧推进、零 SwiftUI `.compositingGroup()`
///   落位像素回弹，手势提交或后台枚举期间绝不中途冻结；
/// - 卡片外投影改由独立 `shadowView.layer` 的显式矢量 `shadowPath` 绘制，消除 SwiftUI 18pt
///   离屏模糊重绘；内嵌 `NSHostingView` 保留完整的悬停、点击、工具按钮与 tooltip 交互。
private final class StageExposeDepthHostView<Content: View>: NSView {
    private final class PassThroughNSView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private let animatedContainer = NSView(frame: .zero)
    private let shadowView = PassThroughNSView(frame: .zero)
    private let hostingView: NSHostingView<Content>

    private var lastCardSize: CGSize = .zero
    private var lastIsSelected: Bool? = nil
    private var lastScale: CGFloat = 0
    private var lastTransitionToken: UInt64? = nil
    private var currentPhase: StageDepthPhase = .presented

    override var isFlipped: Bool { false }

    init(rootView: Content) {
        self.hostingView = NSHostingView(rootView: rootView)
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false

        animatedContainer.wantsLayer = true
        animatedContainer.clipsToBounds = false
        animatedContainer.layer?.masksToBounds = false

        shadowView.wantsLayer = true
        shadowView.clipsToBounds = false
        shadowView.layer?.masksToBounds = false
        shadowView.layer?.backgroundColor = nil
        shadowView.layer?.shadowColor = NSColor.black.cgColor

        hostingView.wantsLayer = true
        hostingView.clipsToBounds = false
        hostingView.layer?.masksToBounds = false
        hostingView.sizingOptions = []

        animatedContainer.addSubview(shadowView)
        animatedContainer.addSubview(hostingView)
        addSubview(animatedContainer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncBackingScaleIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncBackingScaleIfNeeded()
    }

    private func syncBackingScaleIfNeeded() {
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        guard abs(scale - lastScale) > 0.01 else { return }
        lastScale = scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        animatedContainer.layer?.contentsScale = scale
        shadowView.layer?.contentsScale = scale
        CATransaction.commit()
    }

    func apply(
        rootView: Content,
        transition: StageDepthTransition,
        index: Int,
        cardSize: CGSize,
        isSelected: Bool
    ) {
        syncBackingScaleIfNeeded()
        hostingView.rootView = rootView

        let sizeChanged = abs(cardSize.width - lastCardSize.width) > 0.25
            || abs(cardSize.height - lastCardSize.height) > 0.25
        if sizeChanged {
            lastCardSize = cardSize
            layoutCardContainer(in: cardSize)
        }
        if lastIsSelected != isSelected || sizeChanged {
            lastIsSelected = isSelected
            applyShadow(isSelected: isSelected, size: cardSize)
        }

        let previousPhase = currentPhase
        currentPhase = transition.phase
        if lastTransitionToken == nil {
            lastTransitionToken = transition.token
            applyPhaseTransition(from: transition.phase, to: transition.phase, animated: false, index: index, size: cardSize)
        } else if lastTransitionToken != transition.token {
            lastTransitionToken = transition.token
            applyPhaseTransition(from: previousPhase, to: transition.phase, animated: transition.animated, index: index, size: cardSize)
        }
    }

    private func layoutCardContainer(in size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let containerLayer = animatedContainer.layer
        let hasActiveAnim = (containerLayer?.animation(forKey: StageExposeDepthSpec.animTransformKey) != nil)
        if hasActiveAnim && currentPhase == .presented {
            containerLayer?.removeAnimation(forKey: StageExposeDepthSpec.animTransformKey)
            containerLayer?.removeAnimation(forKey: StageExposeDepthSpec.animOpacityKey)
            containerLayer?.transform = CATransform3DIdentity
            containerLayer?.opacity = 1.0
        } else if !hasActiveAnim {
            containerLayer?.transform = CATransform3DIdentity
        }
        animatedContainer.frame = CGRect(origin: .zero, size: size)
        shadowView.frame = CGRect(origin: .zero, size: size)
        hostingView.frame = CGRect(
            x: -StageExposeDepthSpec.haloBleed,
            y: -StageExposeDepthSpec.haloBleed,
            width: size.width + StageExposeDepthSpec.haloBleed * 2,
            height: size.height + StageExposeDepthSpec.haloBleed * 2
        )
        if !hasActiveAnim {
            let anchor = containerLayer?.anchorPoint ?? .zero
            switch currentPhase {
            case .preEnter:
                containerLayer?.transform = Self.centeredScale(StageExposeDepthSpec.preEnterScale, in: size, anchorPoint: anchor)
                containerLayer?.opacity = StageExposeDepthSpec.preEnterOpacity
            case .presented:
                containerLayer?.transform = CATransform3DIdentity
                containerLayer?.opacity = 1.0
            case .exiting:
                containerLayer?.transform = Self.centeredScale(StageExposeDepthSpec.exitingScale, in: size, anchorPoint: anchor)
                containerLayer?.opacity = 0.0
            }
        }
        CATransaction.commit()
    }

    private func applyShadow(isSelected: Bool, size: CGSize) {
        guard let shadowLayer = shadowView.layer, size.width > 1, size.height > 1 else { return }
        let bounds = CGRect(origin: .zero, size: size)
        let r = min(StageExposeDepthSpec.cardCornerRadius, min(size.width, size.height) * 0.5)
        let path = CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowLayer.shadowPath = path
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = isSelected ? 0.34 : 0.20
        shadowLayer.shadowRadius = isSelected ? 18 : 10
        shadowLayer.shadowOffset = CGSize(width: 0, height: isSelected ? -10 : -5)
        CATransaction.commit()
    }

    private func applyPhaseTransition(
        from previous: StageDepthPhase,
        to next: StageDepthPhase,
        animated: Bool,
        index: Int,
        size: CGSize
    ) {
        guard let layer = animatedContainer.layer else { return }
        switch next {
        case .preEnter:
            snapLayerState(scale: StageExposeDepthSpec.preEnterScale, opacity: StageExposeDepthSpec.preEnterOpacity, in: size)

        case .presented:
            guard animated else {
                snapLayerState(scale: 1.0, opacity: 1.0, in: size)
                return
            }
            let fromTransform: CATransform3D = {
                if previous == .preEnter {
                    return Self.centeredScale(StageExposeDepthSpec.preEnterScale, in: size, anchorPoint: layer.anchorPoint)
                }
                return layer.presentation()?.transform ?? layer.transform
            }()
            let fromOpacity: Float = {
                if previous == .preEnter {
                    return StageExposeDepthSpec.preEnterOpacity
                }
                return layer.presentation()?.opacity ?? layer.opacity
            }()
            let toTransform = CATransform3DIdentity
            let toOpacity: Float = 1.0
            let delay = Double(max(0, min(index, 5))) * 0.012
            let beginTime = delay > 0 ? (layer.convertTime(CACurrentMediaTime(), from: nil) + delay) : 0

            let transformAnim = CASpringAnimation(keyPath: "transform")
            transformAnim.mass = 1.0
            transformAnim.stiffness = StageExposeDepthSpec.springStiffness
            transformAnim.damping = StageExposeDepthSpec.springDamping
            transformAnim.initialVelocity = 0
            transformAnim.fromValue = NSValue(caTransform3D: fromTransform)
            transformAnim.toValue = NSValue(caTransform3D: toTransform)
            transformAnim.duration = transformAnim.settlingDuration
            if beginTime > 0 {
                transformAnim.beginTime = beginTime
                transformAnim.fillMode = .backwards
            }
            transformAnim.isRemovedOnCompletion = true

            let opacityAnim = CASpringAnimation(keyPath: "opacity")
            opacityAnim.mass = 1.0
            opacityAnim.stiffness = StageExposeDepthSpec.springStiffness
            opacityAnim.damping = StageExposeDepthSpec.springDamping
            opacityAnim.initialVelocity = 0
            opacityAnim.fromValue = fromOpacity
            opacityAnim.toValue = toOpacity
            opacityAnim.duration = opacityAnim.settlingDuration
            if beginTime > 0 {
                opacityAnim.beginTime = beginTime
                opacityAnim.fillMode = .backwards
            }
            opacityAnim.isRemovedOnCompletion = true

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: StageExposeDepthSpec.animTransformKey)
            layer.removeAnimation(forKey: StageExposeDepthSpec.animOpacityKey)
            layer.transform = toTransform
            layer.opacity = toOpacity
            CATransaction.commit()

            layer.add(transformAnim, forKey: StageExposeDepthSpec.animTransformKey)
            layer.add(opacityAnim, forKey: StageExposeDepthSpec.animOpacityKey)

        case .exiting:
            guard animated else {
                snapLayerState(scale: StageExposeDepthSpec.exitingScale, opacity: 0.0, in: size)
                return
            }
            let fromTransform = layer.presentation()?.transform ?? layer.transform
            let fromOpacity = layer.presentation()?.opacity ?? layer.opacity
            let toTransform = Self.centeredScale(StageExposeDepthSpec.exitingScale, in: size, anchorPoint: layer.anchorPoint)
            let toOpacity: Float = 0.0

            let transformAnim = CABasicAnimation(keyPath: "transform")
            transformAnim.fromValue = NSValue(caTransform3D: fromTransform)
            transformAnim.toValue = NSValue(caTransform3D: toTransform)
            transformAnim.duration = 0.14
            transformAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            transformAnim.isRemovedOnCompletion = true

            let opacityAnim = CABasicAnimation(keyPath: "opacity")
            opacityAnim.fromValue = fromOpacity
            opacityAnim.toValue = toOpacity
            opacityAnim.duration = 0.14
            opacityAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            opacityAnim.isRemovedOnCompletion = true

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: StageExposeDepthSpec.animTransformKey)
            layer.removeAnimation(forKey: StageExposeDepthSpec.animOpacityKey)
            layer.transform = toTransform
            layer.opacity = toOpacity
            CATransaction.commit()

            layer.add(transformAnim, forKey: StageExposeDepthSpec.animTransformKey)
            layer.add(opacityAnim, forKey: StageExposeDepthSpec.animOpacityKey)
        }
    }

    private func snapLayerState(scale: CGFloat, opacity: Float, in size: CGSize) {
        guard let layer = animatedContainer.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: StageExposeDepthSpec.animTransformKey)
        layer.removeAnimation(forKey: StageExposeDepthSpec.animOpacityKey)
        layer.transform = scale == 1.0 ? CATransform3DIdentity : Self.centeredScale(scale, in: size, anchorPoint: layer.anchorPoint)
        layer.opacity = opacity
        CATransaction.commit()
    }

    private static func centeredScale(_ s: CGFloat, in size: CGSize, anchorPoint: CGPoint) -> CATransform3D {
        var t = CATransform3DMakeScale(s, s, 1.0)
        t.m41 = (0.5 - anchorPoint.x) * size.width * (1.0 - s)
        t.m42 = (0.5 - anchorPoint.y) * size.height * (1.0 - s)
        return t
    }
}

// MARK: - 单张窗口大缩略卡

private struct StageExposeCardView: View {
    let item: StageWindowItem
    let index: Int
    let cardSize: CGSize
    let snapshotImage: NSImage?
    let isSelected: Bool
    let isOtherScreen: Bool
    let hasMultipleScreens: Bool
    let iconEpoch: Int
    let onFocus: () -> Void
    let onFillAndFocus: () -> Void
    let onClose: () -> Void
    let onToggleMinimize: () -> Void
    let onMoveScreen: () -> Void

    @State private var isHovered = false

    private let cardRadius: CGFloat = 14

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
        let showActions = isHovered || isSelected
        let liftScale: CGFloat = isSelected ? 1.0 : (isHovered ? 1.004 : 1.0)

        ZStack(alignment: .bottomLeading) {
            previewContent
                .opacity(item.isMinimized ? 0.58 : 1.0)
                .saturation(item.isMinimized ? 0.65 : 1.0)

            // 底部护底渐变
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: Color(nsColor: StageColors.cardScrimMid), location: 0.45),
                    .init(color: Color(nsColor: StageColors.cardScrimBottom), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: min(64, cardSize.height * 0.34))
            .allowsHitTesting(false)

            // 顶行：左上序号与状态微标 + 右上快捷操作胶囊
            VStack {
                HStack(alignment: .top, spacing: 6) {
                    topLeftBadges
                    Spacer(minLength: 8)
                    topRightActions
                        .opacity(showActions ? 1.0 : 0.0)
                        .allowsHitTesting(showActions)
                }
                .padding(10)
                Spacer(minLength: 0)
            }

            // 底部标题与尺寸 / 异屏微标
            HStack(spacing: 8) {
                Text(displayTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(StageColors.textOnCard)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                if isOtherScreen, let screenName = item.screenName {
                    Text(screenName)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.black.opacity(0.50))
                        )
                } else if let dim = dimensionText {
                    Text(dim)
                        .font(.system(size: 10.5, weight: .regular, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.white.opacity(0.68))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .allowsHitTesting(false)
        }
        .frame(width: cardSize.width, height: cardSize.height)
        .background(StageColors.slotFilledBg)
        .clipShape(shape)
        .overlay(
            shape
                .fill(Color.white.opacity(isHovered && !isSelected ? 0.04 : 0))
                .allowsHitTesting(false)
        )
        .overlay(
            shape
                .strokeBorder(borderColor, lineWidth: isSelected ? 2.0 : 0.65)
                .allowsHitTesting(false)
        )
        .overlay {
            if isSelected {
                shape
                    .stroke(Color.accentColor.opacity(0.18), lineWidth: 3.0)
                    .allowsHitTesting(false)
            }
        }
        .scaleEffect(liftScale)
        .animation(StageMetrics.hoverAnimation, value: isHovered)
        .animation(StageMetrics.selectAnimation, value: isSelected)
        .contentShape(shape)
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture {
            onFocus()
        }
        .help(tooltipText)
    }

    @ViewBuilder
    private var previewContent: some View {
        if let snapshotImage {
            Image(nsImage: snapshotImage)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .frame(width: cardSize.width, height: cardSize.height)
                .clipped()
        } else {
            ZStack {
                LinearGradient(
                    colors: [
                        StageColors.slotFilledBg,
                        StageColors.canvasWellFill.opacity(0.85),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                VStack(spacing: 10) {
                    StageAppIcon(
                        pid: item.pid,
                        bundleID: item.bundleID,
                        size: min(56, cardSize.height * 0.26),
                        iconEpoch: iconEpoch
                    )
                    .opacity(0.86)
                }
            }
            .frame(width: cardSize.width, height: cardSize.height)
        }
    }

    private var topLeftBadges: some View {
        HStack(spacing: 5) {
            if index < 9 {
                Text("\(index + 1)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isSelected ? Color.accentColor : StageColors.exposeCapsuleBg)
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(isSelected ? Color.clear : StageColors.exposeCapsuleBorder, lineWidth: 0.5)
                    )
            }

            if item.isMinimized {
                Text("已最小化")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(StageColors.exposeCapsuleBg)
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(StageColors.exposeCapsuleBorder, lineWidth: 0.5)
                    )
            }
        }
    }

    private var topRightActions: some View {
        HStack(spacing: 2) {
            StageExposeMicroActionButton(
                icon: "arrow.up.left.and.arrow.down.right",
                tooltip: "撑满并聚焦此窗 (⌘⇧F)",
                isDestructive: false,
                action: onFillAndFocus
            )

            if hasMultipleScreens {
                StageExposeMicroActionButton(
                    icon: "arrow.left.arrow.right",
                    tooltip: "移到另一屏 (⌘⇧M)",
                    isDestructive: false,
                    action: onMoveScreen
                )
            }

            StageExposeMicroActionButton(
                icon: item.isMinimized ? "arrow.uturn.up" : "minus",
                tooltip: item.isMinimized ? "还原窗口 (⌘M)" : "最小化 (⌘M)",
                isDestructive: false,
                action: onToggleMinimize
            )

            StageExposeMicroActionButton(
                icon: "xmark",
                tooltip: "关闭窗口 (⌘W)",
                isDestructive: true,
                action: onClose
            )
        }
        .padding(3)
        .background(
            Capsule(style: .continuous)
                .fill(StageColors.exposeCapsuleBg)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(StageColors.exposeCapsuleBorder, lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.24), radius: 6, x: 0, y: 2)
    }

    private var displayTitle: String {
        let trimmed = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? item.appName : trimmed
    }

    private var dimensionText: String? {
        let w = Int(item.record.bounds.width.rounded())
        let h = Int(item.record.bounds.height.rounded())
        guard w > 0, h > 0 else { return nil }
        return "\(w)×\(h)"
    }

    private var borderColor: Color {
        if isSelected {
            return Color.accentColor
        }
        return isHovered ? StageColors.poolCardHoverBorder : StageColors.poolCardBorder
    }

    private var tooltipText: String {
        let base = displayTitle
        return item.isMinimized ? "\(base)（已最小化）" : base
    }
}

// MARK: - 轻按钮与主强调按钮（对齐 StageMetrics.controlRadius）

private struct StageExposeGhostButton: View {
    let title: String
    let icon: String
    var keycap: String? = nil
    let tooltip: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StageMetrics.topBarItemRadius, style: .continuous)

        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                if let keycap {
                    StageKeycap(text: keycap)
                }
            }
            .foregroundStyle(isHovered ? StageColors.textPrimary : StageColors.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(shape.fill(isHovered ? StageColors.pillHoverBg : .clear))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(StageMetrics.hoverAnimation) {
                isHovered = hovering
            }
        }
        .help(tooltip)
    }
}

private struct StageExposeLightButton: View {
    let title: String
    let icon: String
    var keycap: String? = nil
    let tooltip: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StageMetrics.controlRadius, style: .continuous)

        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                if let keycap {
                    StageKeycap(text: keycap)
                }
            }
            .foregroundStyle(isHovered ? StageColors.textPrimary : StageColors.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(shape.fill(isHovered ? StageColors.pillHoverBg : StageColors.subtleTrack.opacity(0.75)))
            .overlay(shape.strokeBorder(StageColors.hairline.opacity(isHovered ? 0.95 : 0.7), lineWidth: 0.75))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(StageMetrics.hoverAnimation) {
                isHovered = hovering
            }
        }
        .help(tooltip)
    }
}

private struct StageExposePrimaryButton: View {
    var icon: String = "rectangle.split.2x1"
    let title: String
    let keycap: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StageMetrics.controlRadius, style: .continuous)

        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                StageKeycap(text: keycap, inverted: true)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                shape.fill(Color.accentColor.opacity(isHovered ? 1.0 : 0.92))
            )
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.20), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.5
                )
                .allowsHitTesting(false)
            )
            .shadow(color: Color.black.opacity(0.18), radius: 4, x: 0, y: 1.5)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(StageMetrics.hoverAnimation) {
                isHovered = hovering
            }
        }
        .help("\(title)（\(keycap)）")
    }
}

private struct StageExposeMicroActionButton: View {
    let icon: String
    let tooltip: String
    let isDestructive: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(isHovered ? 1.0 : 0.88))
                .frame(width: 24, height: 22)
                .background(
                    Circle()
                        .fill(hoverFill)
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(StageMetrics.hoverAnimation) {
                isHovered = hovering
            }
        }
        .help(tooltip)
    }

    private var hoverFill: Color {
        guard isHovered else { return .clear }
        return isDestructive ? Color.red.opacity(0.86) : Color.white.opacity(0.20)
    }
}
