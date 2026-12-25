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

                HStack(spacing: 6) {
                    if minimizedCount > 0 {
                        StageExposeLightButton(
                            title: "全部还原",
                            icon: "arrow.uturn.up",
                            tooltip: "还原当前列表中全部已最小化窗口",
                            action: { controller.restoreAllExposeMinimizedWindows() }
                        )
                    }

                    if controller.canFillExposeWindows {
                        if controller.canAutoTileExposeWindows {
                            StageExposeLightButton(
                                title: controller.exposeFillLabel,
                                icon: "arrow.up.left.and.arrow.down.right",
                                keycap: "⌘F",
                                tooltip: "将该应用当前列表可见窗口一键撑满工作区（⌘F，6 秒内可恢复原位）",
                                action: { controller.fillAllExposeWindows() }
                            )
                        } else {
                            StageExposePrimaryButton(
                                icon: "arrow.up.left.and.arrow.down.right",
                                title: controller.exposeFillLabel,
                                keycap: "⌘F",
                                action: { controller.fillAllExposeWindows() }
                            )
                        }
                    }

                    if controller.canAutoTileExposeWindows {
                        StageExposePrimaryButton(
                            title: controller.exposeAutoTileLabel,
                            keycap: "⌘T",
                            action: { controller.autoTileExposeWindows() }
                        )
                    }

                    StageExposeLightButton(
                        title: "自由排窗",
                        icon: "square.grid.2x2",
                        tooltip: "切入自由排窗工作台继续排布",
                        action: { controller.switchExposeToWorkbench() }
                    )
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
        }
        .frame(maxWidth: maxTopBarWidth)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func countBadge(windowCount: Int, minimizedCount: Int) -> some View {
        let text: String = minimizedCount > 0
            ? "\(windowCount) 扇窗口 · \(minimizedCount) 已最小化"
            : "\(windowCount) 扇窗口"

        return Text(text)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(StageColors.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(StageColors.microBadgeBg)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(StageColors.microBadgeBorder, lineWidth: 0.7)
            )
    }

    private var dividerLine: some View {
        Rectangle()
            .fill(StageColors.hairline)
            .frame(width: 1, height: 16)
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
        StageGlassSurface(
            cornerRadius: StageMetrics.pillRadius,
            epoch: controller.glassEpoch,
            compactShadow: true
        ) {
            HStack(spacing: 10) {
                hintItem(key: "1–9 / ↩", label: "聚焦")
                hintDot
                hintItem(key: "⌘W", label: "关窗")
                hintDot
                hintItem(key: "⌘M", label: "最小化")
                if controller.hasMultipleScreens {
                    hintDot
                    hintItem(key: "⌘⇧M", label: "移屏")
                }
                if controller.canAutoTileExposeWindows {
                    hintDot
                    hintItem(key: "⌘T", label: controller.exposeAutoTileLabel)
                }
                if controller.canFillExposeWindows {
                    hintDot
                    hintItem(key: "⌘F", label: controller.exposeFillLabel)
                }
                if containerSize.width >= 1000 && !controller.displayedExposeWindows.isEmpty {
                    hintDot
                    hintItem(key: "⌘⇧F", label: "撑满此窗")
                }
                hintDot
                hintItem(key: "Esc / 上滑", label: "退出")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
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

    private var hintDot: some View {
        Circle()
            .fill(StageColors.hairline.opacity(0.95))
            .frame(width: 3, height: 3)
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
                        index: index
                    ) {
                        StageExposeCardView(
                            item: item,
                            index: index,
                            cardSize: cardSize,
                            snapshotImage: hiResStore.images[item.wid] ?? snapshotter.cache[item.wid],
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

// MARK: - 中间窗口独立 Z 轴景深壳（仅包裹单卡，顶栏/底栏与背景零重绘零位移）

private struct StageExposeDepthCardWrapper<Content: View>: View {
    @ObservedObject var entranceAnimator: StageEntranceAnimator
    let index: Int
    @ViewBuilder let content: () -> Content

    var body: some View {
        let phase = entranceAnimator.phase
        let depthScale: CGFloat = {
            switch phase {
            case .preEnter: return 0.90
            case .presented: return 1.0
            case .exiting: return 0.93
            }
        }()
        let depthOpacity: Double = {
            switch phase {
            case .preEnter: return 0.68
            case .presented: return 1.0
            case .exiting: return 0.0
            }
        }()
        let anim: Animation? = {
            switch phase {
            case .preEnter: return nil
            case .presented: return StageMetrics.entranceMorphAnimation(index: index)
            case .exiting: return StageMetrics.depthExitAnimation
            }
        }()

        content()
            .compositingGroup()
            .scaleEffect(depthScale, anchor: .center)
            .opacity(depthOpacity)
            .animation(anim, value: phase)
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
        let liftScale: CGFloat = isSelected ? 1.012 : (isHovered ? 1.006 : 1.0)

        ZStack(alignment: .bottomLeading) {
            previewContent
                .opacity(item.isMinimized ? 0.72 : 1.0)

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
                .strokeBorder(borderColor, lineWidth: isSelected ? 2.0 : 0.9)
                .allowsHitTesting(false)
        )
        .shadow(
            color: Color.black.opacity(isSelected ? 0.28 : 0.16),
            radius: isSelected ? 18 : 10,
            x: 0,
            y: isSelected ? 10 : 5
        )
        .shadow(
            color: isSelected ? Color.accentColor.opacity(0.24) : .clear,
            radius: 10,
            x: 0,
            y: 2
        )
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
                            .fill(isSelected ? Color.accentColor.opacity(0.96) : Color.black.opacity(0.56))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color.white.opacity(isSelected ? 0.28 : 0.14), lineWidth: 0.65)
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
                            .fill(Color.black.opacity(0.58))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.65)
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
                .fill(Color.black.opacity(0.56))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.7)
        )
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
            return Color.accentColor.opacity(0.95)
        }
        return isHovered ? StageColors.poolCardHoverBorder : StageColors.poolCardBorder
    }

    private var tooltipText: String {
        let base = displayTitle
        return item.isMinimized ? "\(base)（已最小化）" : base
    }
}

// MARK: - 轻按钮与主强调按钮（对齐 StageMetrics.controlRadius）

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
                shape.strokeBorder(Color.white.opacity(0.24), lineWidth: 0.7)
            )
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
