import AppKit
import GlanceCore
import SwiftUI

/// Dock 窗口预览托盘视图（严格遵循全局 `WindowLayout.current`：`.row` 卡片行 / `.rail` 芯片轨道）。
struct DockTrayView: View {
    @ObservedObject var controller: DockController
    /// 不在根视图直接 `@ObservedObject` 订阅 `Snapshotter`：避免后台任意缩略图落账
    /// 在芯片叠卡展开动画期间触发整个 `DockTrayView` 与 `DockSideChipStack` 重算 ✓
    let snapshotter: Snapshotter

    private var m: DockMetrics { controller.metrics }

    private var group: AppGroup? { controller.activeHoveredGroup }
    private var windows: [WindowRecord] { group?.windows ?? [] }

    private var selIndex: Int {
        guard !windows.isEmpty else { return 0 }
        return min(max(controller.selectedWindowIndex, 0), windows.count - 1)
    }

    private var useFluidRail: Bool {
        WindowLayout.current == .rail && controller.isFluidEnvelopeActive
    }

    private var useRail: Bool {
        WindowLayout.current == .rail && windows.count > 1
    }

    var body: some View {
        // 与 Cmd+Tab 预览托盘同口径（2026-09-21 裁定）：撤掉最外层玻璃背板，
        // 只保留悬浮窗口卡自身阴影与芯片胶囊，避免厚重灰壳盖在卡片外。
        Group {
            if useFluidRail {
                fluidRailBody
                    .id(controller.glassEpoch)
                    .frame(
                        width: max(controller.trayEnvelopeSize.width, 1),
                        height: max(controller.trayEnvelopeSize.height, 1),
                        alignment: .topLeading
                    )
            } else {
                let traySize = controller.trayContentSize
                trayBody
                    .id(controller.glassEpoch)
                    .padding(.top, m.trayPadTop)
                    .padding(.horizontal, m.trayPadX)
                    .padding(.bottom, m.trayPadBottom)
                    .frame(
                        width: traySize.width,
                        height: traySize.height,
                        alignment: controller.position.isVertical ? .top : .center
                    )
            }
        }
        .padding(m.shadowPadPop)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusEffectDisabled(true)
    }

    @ViewBuilder
    private var fluidRailBody: some View {
        if controller.position.isVertical {
            DockSideFluidRailHost(controller: controller, snapshotter: snapshotter)
        } else {
            DockBottomFluidRailHost(controller: controller, snapshotter: snapshotter)
        }
    }

    @ViewBuilder
    private var trayBody: some View {
        if windows.isEmpty {
            EmptyView()
        } else if useRail {
            if controller.position.isVertical {
                sideRailLayout
            } else {
                railLayout
            }
        } else {
            if controller.position.isVertical {
                sideColumnCardLayout
            } else {
                rowLayout
            }
        }
    }

    /// 侧边程序坞贴边对齐方向：右侧程序坞靠右贴边、左侧程序坞靠左贴边。
    private var sideHorizontalAlignment: HorizontalAlignment {
        controller.position == .right ? .trailing : .leading
    }

    // MARK: - `.row` 卡片行（底部横向） / 竖排卡片列（侧边纵向）

    private var rowLayout: some View {
        let widen: CGFloat = (WindowLayout.current == .rail && windows.count == 1)
            ? PanelMetrics.soloWiden
            : 1
        let widths = windows.map { m.thumbSize(real: $0.bounds.size, aspect: $0.aspect, widen: widen).width }
        let (rows, cols) = m.trayRowLayout(widths: widths, maxWidth: controller.trayAvailableSize.width)
        let rowsSafe = max(rows, 1)
        let colsSafe = max(cols, 1)

        return VStack(alignment: .leading, spacing: m.trayRowGap) {
            ForEach(0..<rowsSafe, id: \.self) { row in
                HStack(alignment: .bottom, spacing: m.thumbGap) {
                    let start = row * colsSafe
                    let end = min(start + colsSafe, windows.count)
                    ForEach(start..<end, id: \.self) { index in
                        let window = windows[index]
                        let box = m.thumbSize(real: window.bounds.size, aspect: window.aspect, widen: widen)
                        DockThumbCard(
                            window: window,
                            bundleID: group?.bundleID,
                            snapshotter: snapshotter,
                            liveBox: LivePreviewPool.shared.box(for: window.wid),
                            screenScale: controller.screenScale,
                            box: box,
                            metrics: m,
                            selected: index == selIndex,
                            showsChip: true,
                            sessionToken: controller.glassEpoch,
                            allowOpticalGhost: windows.count == 1,
                            opticalAnchor: .bottom
                        )
                        .onHover { inside in
                            if inside {
                                controller.hoverWindow(at: index)
                            }
                        }
                        .onTapGesture {
                            controller.confirmWindow(window)
                        }
                    }
                }
            }
        }
    }

    /// 侧边程序坞卡片模式：单列竖排优先，超出屏高时均衡扩第 2/3 列，避免横穿正文。
    private var sideColumnCardLayout: some View {
        // 侧边单窗与多窗同为「上预览卡 + 下芯片」竖排结构，不乘 soloWiden，避免单/多窗切换时卡片缩放跳位 ✓
        let widen: CGFloat = 1
        let cardBoxes = windows.map { w -> CGSize in
            let box = m.thumbSize(real: w.bounds.size, aspect: w.aspect, widen: widen)
            let itemW = max(box.width, m.sideChipWidth(forCardWidth: box.width))
            return CGSize(width: itemW, height: box.height + m.chipGap + m.chipH)
        }
        let grid = m.verticalCardColumns(cardSizes: cardBoxes, maxHeight: controller.trayAvailableSize.height)
        let colsSafe = max(grid.cols, 1)
        let rowsPerCol = max(grid.rowsPerCol, 1)

        return HStack(alignment: .top, spacing: m.thumbGap) {
            ForEach(0..<colsSafe, id: \.self) { col in
                // 右侧程序坞将主列（第 0 列）放在最靠右贴近程序坞的位置，溢出列往左延展
                let logicalCol = controller.position == .right ? (colsSafe - 1 - col) : col
                let start = logicalCol * rowsPerCol
                let end = min(start + rowsPerCol, windows.count)
                if start < end {
                    VStack(alignment: sideHorizontalAlignment, spacing: m.trayRowGap) {
                        ForEach(start..<end, id: \.self) { index in
                            let window = windows[index]
                            let box = m.thumbSize(real: window.bounds.size, aspect: window.aspect, widen: widen)
                            DockThumbCard(
                                window: window,
                                bundleID: group?.bundleID,
                                snapshotter: snapshotter,
                                liveBox: LivePreviewPool.shared.box(for: window.wid),
                                screenScale: controller.screenScale,
                                box: box,
                                metrics: m,
                                selected: index == selIndex,
                                showsChip: true,
                                chipWidthOverride: m.sideChipWidth(forCardWidth: box.width),
                                horizontalAlignment: .center,
                                sessionToken: controller.glassEpoch,
                                allowOpticalGhost: windows.count == 1,
                                opticalAnchor: .bottom
                            )
                            .onHover { inside in
                                if inside {
                                    controller.hoverWindow(at: index)
                                }
                            }
                            .onTapGesture {
                                controller.confirmWindow(window)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - `.rail` 芯片轨道（非包络兜底：底部左卡右轨 / 侧边上卡下轨）

    /// 底部程序坞：左大预览卡 + 右芯片列（居中对齐，对齐 Cmd+Tab `ChipRailGroup`）。
    private var railLayout: some View {
        let sizes = windows.map { m.thumbSize(real: $0.bounds.size, aspect: $0.aspect) }
        let selectedWindow = windows[selIndex]
        let selectedBox = sizes[selIndex]
        let slotW = selectedBox.width
        let slotH = selectedBox.height
        let railH = max(slotH, m.chipRailStep)

        return HStack(alignment: .center, spacing: m.thumbGap) {
            DockThumbCard(
                window: selectedWindow,
                bundleID: group?.bundleID,
                snapshotter: snapshotter,
                liveBox: LivePreviewPool.shared.box(for: selectedWindow.wid),
                screenScale: controller.screenScale,
                box: selectedBox,
                metrics: m,
                selected: true,
                showsChip: false,
                sessionToken: controller.glassEpoch,
                allowOpticalGhost: true,
                opticalAnchor: .center
            )
            .frame(width: slotW, height: slotH, alignment: .center)
            .contentShape(Rectangle())
            .onTapGesture {
                controller.confirmWindow(selectedWindow)
            }

            DockChipRail(
                windows: windows,
                bundleID: group?.bundleID,
                selectedIndex: selIndex,
                laneWidth: m.chipRailWidth,
                railHeight: railH,
                verticalAlignment: .center,
                metrics: m,
                onHoverChip: { controller.hoverWindow(at: $0) },
                onTapChip: {
                    guard windows.indices.contains($0) else { return }
                    controller.confirmWindow(windows[$0])
                }
            )
        }
    }

    /// 侧边程序坞：上大预览卡与下方芯片叠卡统一贴近程序坞边缘对齐（右侧靠右、左侧靠左），
    /// 保证宽窗/窄窗与多窗切换时贴边间距恒定不飘移。
    private var sideRailLayout: some View {
        let expanded = controller.isSideChipStackExpanded
        let geom = m.sideRailGeometry(
            windows: windows,
            maxHeight: controller.trayAvailableSize.height,
            expanded: expanded
        )
        let selectedWindow = windows[selIndex]
        let selectedBox = geom.cardSizes[selIndex]
        let chipW = m.sideChipWidth(forCardWidth: selectedBox.width)
        let pairW = max(selectedBox.width, chipW)
        let isRight = (controller.position == .right)

        return VStack(alignment: .center, spacing: geom.sectionGap) {
            DockThumbCard(
                window: selectedWindow,
                bundleID: group?.bundleID,
                snapshotter: snapshotter,
                liveBox: LivePreviewPool.shared.box(for: selectedWindow.wid),
                screenScale: controller.screenScale,
                box: selectedBox,
                metrics: m,
                selected: true,
                showsChip: false,
                sessionToken: controller.glassEpoch,
                allowOpticalGhost: true,
                opticalAnchor: .bottom
            )
            .frame(
                width: pairW,
                height: geom.slotHeight,
                alignment: .bottom
            )
            .contentShape(Rectangle())
            .onTapGesture {
                controller.confirmWindow(selectedWindow)
            }

            DockSideChipStack(
                windows: windows,
                bundleID: group?.bundleID,
                selectedIndex: selIndex,
                geom: geom,
                chipWidthOverride: chipW,
                metrics: m,
                expanded: expanded,
                onExpand: { controller.expandSideChipStack() },
                onHoverChip: { controller.hoverWindow(at: $0) },
                onTapChip: {
                    guard windows.indices.contains($0) else { return }
                    controller.confirmWindow(windows[$0])
                },
                onTapSelected: { controller.confirmWindow(selectedWindow) }
            )
        }
        .frame(width: geom.columnWidth, alignment: isRight ? .topTrailing : .topLeading)
    }
}

// MARK: - `.rail` Tier-2 滑轨流体视口（底部 Dock）

private struct BottomSlideSyncKey: Equatable {
    let traySlideEpoch: Int
    let wids: [CGWindowID]
    let selectedIndex: Int
    let targetCenterX: CGFloat
    let targetContentSize: CGSize
}

private struct DockBottomFluidRailHost: View {
    @ObservedObject var controller: DockController
    let snapshotter: Snapshotter

    @State private var isInitialized = false
    @State private var lastAppliedEpoch = -1
    @State private var cachedRailWindows: [WindowRecord] = []
    @State private var cachedRailBundleID: String? = nil
    @State private var cachedMultiWindows: [WindowRecord] = []
    @State private var cachedMultiBundleID: String? = nil
    @State private var cachedMultiSelected: Int = 0
    @State private var cachedMultiRailHeight: CGFloat = 0
    @State private var wasEmpty = true

    private var m: DockMetrics { controller.metrics }
    private var liveGroup: AppGroup? { controller.activeHoveredGroup }
    private var liveWindows: [WindowRecord] { liveGroup?.windows ?? [] }

    private var syncKey: BottomSlideSyncKey {
        BottomSlideSyncKey(
            traySlideEpoch: controller.traySlideEpoch,
            wids: liveWindows.map(\.wid),
            selectedIndex: controller.selectedWindowIndex,
            targetCenterX: controller.trayTargetOriginInEnvelope.x + controller.trayTargetContentSize.width / 2,
            targetContentSize: controller.trayTargetContentSize
        )
    }

    var body: some View {
        let isRailEmpty = liveWindows.isEmpty
        let activeWindows = isRailEmpty ? cachedRailWindows : liveWindows
        let activeBundleID = isRailEmpty ? cachedRailBundleID : liveGroup?.bundleID
        let activeSelIndex = activeWindows.isEmpty ? 0 : min(max(controller.selectedWindowIndex, 0), activeWindows.count - 1)

        Group {
            if !activeWindows.isEmpty {
                let multi = !isRailEmpty && activeWindows.count > 1
                let activeWin = activeWindows[activeSelIndex]
                let widen: CGFloat = activeWindows.count == 1 ? PanelMetrics.soloWiden : 1
                let selBox = m.thumbSize(real: activeWin.bounds.size, aspect: activeWin.aspect, widen: widen)
                let railH = max(selBox.height, m.chipRailStep)
                let liveCenterX = controller.trayTargetOriginInEnvelope.x + controller.trayTargetContentSize.width / 2

                let epochAligned = isInitialized && (lastAppliedEpoch == controller.traySlideEpoch)
                let canAnimateMorph = epochAligned && !wasEmpty && !isRailEmpty
                let effectiveAnim: Animation? = canAnimateMorph ? PanelMotion.fluidMorphAnimation : nil

                let displayRailWindows = multi ? activeWindows : cachedMultiWindows
                let displayRailBundleID = multi ? activeBundleID : cachedMultiBundleID
                let displayRailSelected = multi
                    ? activeSelIndex
                    : min(max(cachedMultiSelected, 0), max(cachedMultiWindows.count - 1, 0))
                let displayRailHeight = multi
                    ? railH
                    : (cachedMultiRailHeight > 0 ? cachedMultiRailHeight : railH)

                DockBottomFluidTrayContainer(
                    trayCenterX: liveCenterX,
                    selBox: selBox,
                    envelopeSize: controller.trayEnvelopeSize,
                    metrics: m,
                    railHeight: displayRailHeight,
                    isMultiActive: multi,
                    isHidden: isRailEmpty,
                    animateSlide: canAnimateMorph,
                    snapEpoch: controller.traySlideEpoch,
                    soloChip: {
                        DockWindowChipView(
                            window: activeWin,
                            bundleID: activeBundleID,
                            metrics: m,
                            width: nil,
                            isActive: true,
                            includesShadow: !isRailEmpty
                        )
                    },
                    card: { cardRect in
                        DockApertureCardLeaf(
                            window: activeWin,
                            bundleID: activeBundleID,
                            snapshotter: snapshotter,
                            liveBox: LivePreviewPool.shared.box(for: activeWin.wid),
                            screenScale: controller.screenScale,
                            canvasSize: controller.trayEnvelopeSize,
                            targetRect: cardRect,
                            cornerRadius: m.rThumb,
                            trayScale: m.trayScale,
                            isHidden: isRailEmpty,
                            animateMorph: canAnimateMorph,
                            morphAnim: effectiveAnim,
                            snapEpoch: controller.traySlideEpoch,
                            onTap: { controller.confirmWindow(activeWin) }
                        )
                    },
                    rail: {
                        DockChipRail(
                            windows: displayRailWindows,
                            bundleID: displayRailBundleID,
                            selectedIndex: displayRailSelected,
                            laneWidth: m.chipRailWidth,
                            railHeight: displayRailHeight,
                            verticalAlignment: .center,
                            collapsed: !multi,
                            suppressSelectionAnimation: !multi,
                            metrics: m,
                            onHoverChip: { controller.hoverWindow(at: $0) },
                            onTapChip: { idx in
                                guard displayRailWindows.indices.contains(idx) else { return }
                                controller.confirmWindow(displayRailWindows[idx])
                            }
                        )
                    }
                )
                .transaction { $0.animation = nil }
                .opacity(isRailEmpty ? 0 : 1)
                .allowsHitTesting(!isRailEmpty)
            }
        }
        .onAppear {
            wasEmpty = liveWindows.isEmpty
            if !liveWindows.isEmpty {
                cachedRailWindows = liveWindows
                cachedRailBundleID = liveGroup?.bundleID
            }
            syncSlide()
        }
        .onChange(of: syncKey) { _, _ in
            wasEmpty = liveWindows.isEmpty
            if !liveWindows.isEmpty {
                cachedRailWindows = liveWindows
                cachedRailBundleID = liveGroup?.bundleID
            }
            syncSlide()
        }
    }

    private func syncSlide() {
        lastAppliedEpoch = controller.traySlideEpoch
        let curWindows = liveWindows
        guard !curWindows.isEmpty else { return }
        let multi = curWindows.count > 1
        let selIdx = min(max(controller.selectedWindowIndex, 0), curWindows.count - 1)
        let selWin = curWindows[selIdx]
        let widen: CGFloat = curWindows.count == 1 ? PanelMetrics.soloWiden : 1
        let targetBox = m.thumbSize(real: selWin.bounds.size, aspect: selWin.aspect, widen: widen)

        if multi {
            cachedMultiWindows = curWindows
            cachedMultiBundleID = liveGroup?.bundleID
            cachedMultiSelected = selIdx
            cachedMultiRailHeight = max(targetBox.height, m.chipRailStep)
        }
        isInitialized = true
    }
}

private struct DockBottomFluidTrayContainer<SoloChip: View, Card: View, Rail: View>: View {
    let trayCenterX: CGFloat
    let selBox: CGSize
    let envelopeSize: CGSize
    let metrics: DockMetrics
    let railHeight: CGFloat
    let isMultiActive: Bool
    let isHidden: Bool
    let animateSlide: Bool
    let snapEpoch: Int
    @ViewBuilder let soloChip: () -> SoloChip
    @ViewBuilder let card: (_ cardRect: CGRect) -> Card
    @ViewBuilder let rail: () -> Rail

    var body: some View {
        let railW = metrics.chipRailWidth
        let railGap = metrics.thumbGap
        let chipBlockH = metrics.chipGap + metrics.chipH
        let padB = metrics.trayPadBottom
        let multi = isMultiActive && !isHidden
        let envMidX = envelopeSize.width / 2
        let layout = RailSoloMorphPolicy.bottomLayout(
            canvasSize: envelopeSize,
            trayCenterX: trayCenterX,
            selBox: selBox,
            railWidth: railW,
            railGap: railGap,
            railHeight: railHeight,
            chipBlockHeight: chipBlockH,
            bottomPadding: padB,
            isMultiActive: multi
        )
        let soloChipRect = CGRect(
            x: envMidX + layout.soloChipOffsetX - selBox.width / 2,
            y: envelopeSize.height + layout.soloChipOffsetY - metrics.chipH,
            width: selBox.width,
            height: metrics.chipH
        )
        let railRect = CGRect(
            x: envMidX + layout.railOffsetX - railW / 2,
            y: envelopeSize.height + layout.railOffsetY - railHeight,
            width: railW,
            height: railHeight
        )

        ZStack(alignment: .topLeading) {
            Color.clear
                .frame(width: envelopeSize.width, height: envelopeSize.height)

            FluidSlideHost(
                canvasSize: envelopeSize,
                targetRect: soloChipRect,
                targetOpacity: multi ? 0 : 1,
                isInteractive: !multi && !isHidden,
                animate: animateSlide,
                snapEpoch: snapEpoch,
                horizontalAnchor: .center,
                morphsWidth: true
            ) {
                soloChip()
            }
            .frame(width: envelopeSize.width, height: envelopeSize.height)

            FluidSlideHost(
                canvasSize: envelopeSize,
                targetRect: railRect,
                targetOpacity: multi ? 1 : 0,
                targetScaleX: multi ? 1 : RailSoloMorphPolicy.collapsedRailScaleX,
                isInteractive: multi && !isHidden,
                animate: animateSlide,
                snapEpoch: snapEpoch
            ) {
                rail()
                    .frame(width: railW, height: railHeight, alignment: .topLeading)
            }
            .frame(width: envelopeSize.width, height: envelopeSize.height)

            card(layout.cardRect)
        }
        .frame(width: envelopeSize.width, height: envelopeSize.height, alignment: .topLeading)
    }
}

// MARK: - `.rail` Tier-2 滑轨流体视口（侧边 Left / Right Dock）

private struct SideSlideSyncKey: Equatable {
    let traySlideEpoch: Int
    let wids: [CGWindowID]
    let selectedIndex: Int
    let targetTopY: CGFloat
    let targetContentSize: CGSize
}

private struct DockSideFluidRailHost: View {
    @ObservedObject var controller: DockController
    let snapshotter: Snapshotter

    @State private var isInitialized = false
    @State private var lastAppliedEpoch = -1
    @State private var cachedRailWindows: [WindowRecord] = []
    @State private var cachedRailBundleID: String? = nil
    @State private var wasEmpty = true

    private var m: DockMetrics { controller.metrics }
    private var liveGroup: AppGroup? { controller.activeHoveredGroup }
    private var liveWindows: [WindowRecord] { liveGroup?.windows ?? [] }

    private var syncKey: SideSlideSyncKey {
        SideSlideSyncKey(
            traySlideEpoch: controller.traySlideEpoch,
            wids: liveWindows.map(\.wid),
            selectedIndex: controller.selectedWindowIndex,
            targetTopY: controller.trayTargetOriginInEnvelope.y,
            targetContentSize: controller.trayTargetContentSize
        )
    }

    var body: some View {
        let isRailEmpty = liveWindows.isEmpty
        let activeWindows = isRailEmpty ? cachedRailWindows : liveWindows
        let activeBundleID = isRailEmpty ? cachedRailBundleID : liveGroup?.bundleID
        let activeSelIndex = activeWindows.isEmpty ? 0 : min(max(controller.selectedWindowIndex, 0), activeWindows.count - 1)

        Group {
            if !activeWindows.isEmpty {
                let multi = activeWindows.count > 1
                let activeWin = activeWindows[activeSelIndex]
                let expanded = controller.isSideChipStackExpanded
                let multiGeom: DockMetrics.SideRailGeometry? = multi
                    ? m.sideRailGeometry(
                        windows: activeWindows,
                        maxHeight: controller.trayAvailableSize.height,
                        expanded: expanded
                    )
                    : nil
                let selBox = multiGeom?.cardSizes[activeSelIndex]
                    ?? m.thumbSize(real: activeWin.bounds.size, aspect: activeWin.aspect)
                // 芯片宽始终跟随当前选中窗口卡宽自适应（单窗/多窗同口径），避免窄窗下挂着整组最宽芯片向左凸出
                let liveSideChipW = DockTraySlideGeometry.sideChipWidth(
                    forCardWidth: selBox.width,
                    trayScale: m.trayScale
                )
                let liveSlotH = multiGeom?.slotHeight ?? selBox.height
                let liveColW = multiGeom?.columnWidth ?? max(selBox.width, liveSideChipW)
                let liveTopY = controller.trayTargetOriginInEnvelope.y

                let epochAligned = isInitialized && (lastAppliedEpoch == controller.traySlideEpoch)
                let canAnimateMorph = epochAligned && !wasEmpty && !isRailEmpty
                let effectiveAnim: Animation? = canAnimateMorph ? PanelMotion.fluidMorphAnimation : nil

                let chipSectionH = multi ? (multiGeom?.expandedListHeight ?? m.chipH) : m.chipH

                DockSideFluidTrayContainer(
                    trayTopY: liveTopY,
                    selBox: selBox,
                    sideChipWidth: liveSideChipW,
                    expandedHitWidth: (multi && expanded) ? multiGeom?.chipWidth : nil,
                    chipSectionHeight: chipSectionH,
                    cardSlotHeight: liveSlotH,
                    columnWidth: liveColW,
                    envelopeSize: controller.trayEnvelopeSize,
                    position: controller.position,
                    metrics: m,
                    isHidden: isRailEmpty,
                    animateSlide: canAnimateMorph,
                    snapEpoch: controller.traySlideEpoch,
                    card: { cardRect in
                        DockApertureCardLeaf(
                            window: activeWin,
                            bundleID: activeBundleID,
                            snapshotter: snapshotter,
                            liveBox: LivePreviewPool.shared.box(for: activeWin.wid),
                            screenScale: controller.screenScale,
                            canvasSize: controller.trayEnvelopeSize,
                            targetRect: cardRect,
                            cornerRadius: m.rThumb,
                            trayScale: m.trayScale,
                            isHidden: isRailEmpty,
                            animateMorph: canAnimateMorph,
                            morphAnim: effectiveAnim,
                            snapEpoch: controller.traySlideEpoch,
                            canvasAnchorTop: true,
                            onTap: { controller.confirmWindow(activeWin) }
                        )
                    },
                    chipSection: {
                        ZStack(alignment: .top) {
                            if let geom = multiGeom, multi {
                                DockSideChipStack(
                                    windows: activeWindows,
                                    bundleID: activeBundleID,
                                    selectedIndex: activeSelIndex,
                                    geom: geom,
                                    fillAvailableWidth: true,
                                    metrics: m,
                                    expanded: expanded,
                                    onExpand: { controller.expandSideChipStack() },
                                    onHoverChip: { controller.hoverWindow(at: $0) },
                                    onTapChip: { idx in
                                        guard activeWindows.indices.contains(idx) else { return }
                                        controller.confirmWindow(activeWindows[idx])
                                    },
                                    onTapSelected: { controller.confirmWindow(activeWin) }
                                )
                                .transition(.identity)
                            } else {
                                DockWindowChipView(
                                    window: activeWin,
                                    bundleID: activeBundleID,
                                    metrics: m,
                                    width: nil,
                                    isActive: true
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    controller.confirmWindow(activeWin)
                                }
                                .transition(.identity)
                            }
                        }
                    }
                )
                .transaction { $0.animation = nil }
                .opacity(isRailEmpty ? 0 : 1)
                .allowsHitTesting(!isRailEmpty)
            }
        }
        .onAppear {
            wasEmpty = liveWindows.isEmpty
            if !liveWindows.isEmpty {
                cachedRailWindows = liveWindows
                cachedRailBundleID = liveGroup?.bundleID
            }
            syncSlide()
        }
        .onChange(of: syncKey) { _, _ in
            wasEmpty = liveWindows.isEmpty
            if !liveWindows.isEmpty {
                cachedRailWindows = liveWindows
                cachedRailBundleID = liveGroup?.bundleID
            }
            syncSlide()
        }
    }

    private func syncSlide() {
        lastAppliedEpoch = controller.traySlideEpoch
        guard !liveWindows.isEmpty else { return }
        isInitialized = true
    }
}

private struct DockSideFluidTrayContainer<Card: View, ChipSection: View>: View {
    let trayTopY: CGFloat
    let selBox: CGSize
    let sideChipWidth: CGFloat
    let expandedHitWidth: CGFloat?
    let chipSectionHeight: CGFloat
    let cardSlotHeight: CGFloat
    let columnWidth: CGFloat
    let envelopeSize: CGSize
    let position: DockPosition
    let metrics: DockMetrics
    let isHidden: Bool
    let animateSlide: Bool
    let snapEpoch: Int
    @ViewBuilder let card: (_ cardRect: CGRect) -> Card
    @ViewBuilder let chipSection: () -> ChipSection

    var body: some View {
        let curSideChipWidth = max(sideChipWidth, 1)
        let isRight = (position == .right)
        let cardBottomY = trayTopY + metrics.trayPadTop + max(cardSlotHeight, 1)
        // 外包络贴齐程序坞基准边（右侧靠右、左侧靠左），内部预览卡与芯片严格水平互居中：
        // 正常窗口与常见竖窗（如微信登录窗）卡宽与芯片宽 1:1 相等，同时贴边且严丝合缝；
        // 极窄细条窗触发最小芯片宽保底时，预览卡也居中落在芯片正上方，绝不偏边凸出。
        let pairWidth = max(selBox.width, curSideChipWidth)
        let pairMinX = isRight ? (envelopeSize.width - metrics.trayPadX - pairWidth) : metrics.trayPadX
        let cardMinX = pairMinX + (pairWidth - selBox.width) / 2
        let cardRect = CGRect(
            x: cardMinX,
            y: cardBottomY - selBox.height,
            width: selBox.width,
            height: selBox.height
        )

        let chipTopY = cardBottomY + metrics.chipGap
        let chipMinX = pairMinX + (pairWidth - curSideChipWidth) / 2
        let chipRect = CGRect(
            x: chipMinX,
            y: chipTopY,
            width: curSideChipWidth,
            height: max(chipSectionHeight, metrics.chipH)
        )

        // 卡片与芯片区共享同一条 Core Animation `makeSpring` 弹簧曲线，连切/折返 100% 锁相，
        // 且芯片 `Text` 隔离在独立 `NSHostingView` 中原地更新，彻底杜绝新标题脱离胶囊悬空出现 ✓
        ZStack(alignment: .topLeading) {
            Color.clear
                .frame(width: envelopeSize.width, height: envelopeSize.height)

            FluidSlideHost(
                canvasSize: envelopeSize,
                targetRect: chipRect,
                isInteractive: !isHidden,
                animate: animateSlide,
                snapEpoch: snapEpoch,
                canvasAnchorTop: true,
                horizontalAnchor: isRight ? .trailing : .leading,
                morphsWidth: true,
                hitWidth: expandedHitWidth
            ) {
                chipSection()
            }
            .frame(width: envelopeSize.width, height: envelopeSize.height)

            card(cardRect)
        }
        .frame(width: envelopeSize.width, height: envelopeSize.height, alignment: .topLeading)
    }
}

/// Dock `.rail` 模式下仅观察单窗口快照与实时帧的叶子视图，
/// 将位置滑行、几何形变、投影路径与比例裁剪全数卸载至 GPU Render Server 固定画布 `FluidApertureCardView`。
private struct DockApertureCardLeaf: View {
    let window: WindowRecord
    let bundleID: String?
    @ObservedObject var snapshotter: Snapshotter
    @ObservedObject var liveBox: LiveFrameBox
    let screenScale: CGFloat
    let canvasSize: CGSize
    let targetRect: CGRect
    let cornerRadius: CGFloat
    let trayScale: CGFloat
    let isHidden: Bool
    let animateMorph: Bool
    let morphAnim: Animation?
    let snapEpoch: Int
    var canvasAnchorTop: Bool = false
    let onTap: () -> Void

    private static let visualScale: CGFloat = 1.02

    var body: some View {
        let liveFrame: CGImage? = (!isHidden && !window.isMinimized && LivePreviewPool.enabled)
            ? liveBox.image
            : nil
        let staticCG: CGImage? = (liveFrame == nil && !isHidden && !window.isMinimized)
            ? snapshotter.cache[window.wid]?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            : nil
        let fallbackIcon: NSImage? = (!isHidden && staticCG == nil && liveFrame == nil)
            ? IconProvider.art(for: window.pid, bundleID: bundleID).image
            : nil
        let vw = targetRect.width * Self.visualScale
        let vh = targetRect.height * Self.visualScale
        let visualRect = CGRect(
            x: targetRect.midX - vw / 2,
            y: targetRect.maxY - vh,
            width: vw,
            height: vh
        )

        ZStack(alignment: .topLeading) {
            FluidApertureCardView(
                canvasSize: canvasSize,
                targetRect: targetRect,
                visualScale: Self.visualScale,
                cornerRadius: cornerRadius,
                shadowLevel: .thumbLift,
                isHidden: isHidden,
                isMinimized: window.isMinimized,
                isActive: true,
                animateMorph: animateMorph,
                snapEpoch: snapEpoch,
                staticImage: staticCG,
                liveFrame: liveFrame,
                fallbackIcon: fallbackIcon,
                contentScale: screenScale,
                canvasAnchorTop: canvasAnchorTop
            )
            .frame(width: canvasSize.width, height: canvasSize.height)
            .allowsHitTesting(false)

            if !isHidden {
                Color.clear
                    .frame(width: max(visualRect.width, 1), height: max(visualRect.height, 1))
                    .contentShape(Rectangle())
                    .onTapGesture { onTap() }
                    .offset(x: visualRect.minX, y: visualRect.minY)
                    .animation(morphAnim, value: visualRect)
            }

            if !isHidden, window.isMinimized {
                ZStack(alignment: .topTrailing) {
                    Color.clear.frame(width: 1, height: 1)
                    HStack(spacing: 4) {
                        Image(systemName: "minus.circle.fill")
                            .font(.system(size: max(9, 10 * trayScale), weight: .semibold))
                            .foregroundStyle(PanelColors.tlMin)
                        Text("最小化")
                            .font(.system(size: max(9.5, 10.5 * trayScale), weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.92))
                    }
                    .fixedSize()
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.black.opacity(0.55))
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                            )
                    )
                    .padding(8)
                    .allowsHitTesting(false)
                }
                .frame(width: 1, height: 1, alignment: .topTrailing)
                .offset(x: visualRect.maxX, y: visualRect.minY)
                .animation(morphAnim, value: visualRect)
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height, alignment: .topLeading)
    }
}

// MARK: - 窗口缩略图卡片

private struct DockThumbCard: View {
    let window: WindowRecord
    let bundleID: String?
    @ObservedObject var snapshotter: Snapshotter
    @ObservedObject var liveBox: LiveFrameBox
    let screenScale: CGFloat
    let box: CGSize
    let metrics: DockMetrics
    let selected: Bool
    let showsChip: Bool
    /// 侧边程序坞单窗芯片与多窗叠卡芯片共用同一自适应宽度；底部模式传 nil 维持与卡片等宽。
    var chipWidthOverride: CGFloat? = nil
    /// 卡片与下方芯片的水平对齐方式：底部模式居中，侧边程序坞贴近程序坞边缘对齐。
    var horizontalAlignment: HorizontalAlignment = .center
    var isHidden: Bool = false
    var sessionToken: Int = 0
    var allowOpticalGhost: Bool = true
    var opticalAnchor: UnitPoint = .center

    @State private var hovered = false

    private var image: NSImage? {
        window.isMinimized ? nil : snapshotter.cache[window.wid]
    }

    private var isActive: Bool { selected || hovered }

    private var liveFrame: CGImage? {
        guard !window.isMinimized else { return nil }
        return LivePreviewPool.enabled ? liveBox.image : nil
    }

    var body: some View {
        VStack(alignment: horizontalAlignment, spacing: metrics.chipGap) {
            previewSurface
            if showsChip {
                DockWindowChipView(
                    window: window,
                    bundleID: bundleID,
                    metrics: metrics,
                    width: chipWidthOverride ?? box.width,
                    isActive: isActive,
                    includesShadow: true
                )
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            hovered = inside
        }
    }

    private var screenshotContent: some View {
        let fillW = box.width + 6
        let fillH = box.height + 6
        return ZStack {
            if let liveFrame {
                Image(decorative: liveFrame, scale: screenScale)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: fillW, height: fillH)
                    .clipped()
            } else if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: fillW, height: fillH)
                    .clipped()
            } else {
                ZStack {
                    Rectangle().fill(PanelColors.thumbBg)
                    Image(nsImage: IconProvider.art(for: window.pid, bundleID: bundleID).image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(
                            width: min(box.width, box.height) * 0.36,
                            height: min(box.width, box.height) * 0.36
                        )
                        .opacity(0.35)
                }
                .frame(width: box.width, height: box.height)
            }
        }
        .opacity(isActive ? 1.0 : 0.86)
        .saturation(window.isMinimized ? 0 : (isActive ? 1.0 : 0.90))
        .brightness(window.isMinimized ? -0.05 : 0)
    }

    @ViewBuilder
    private var minimizedBadge: some View {
        if window.isMinimized {
            HStack(spacing: 4) {
                Image(systemName: "minus.circle.fill")
                    .font(.system(size: max(9, 10 * metrics.trayScale), weight: .semibold))
                    .foregroundStyle(PanelColors.tlMin)
                Text("最小化")
                    .font(.system(size: max(9.5, 10.5 * metrics.trayScale), weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.92))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.black.opacity(0.55))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                    )
            )
            .padding(8)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var previewSurface: some View {
        let cardShape = RoundedRectangle(cornerRadius: metrics.rThumb, style: .continuous)

        screenshotContent
            .frame(width: box.width, height: box.height)
            .clipped()
            .overlay(alignment: .topTrailing) {
                minimizedBadge
            }
            // 对齐 Cmd+Tab 托盘 2026-10-20 裁定：预览卡不画描边（任何亮线/细框在深色下都会读成丑边框），
            // 厚度与选中层次只靠底层静态形状的 `.elevation` 阴影承担。
            .background(PanelColors.thumbBg)
            .clipShape(cardShape)
            .background {
                cardShape
                    .fill(PanelColors.thumbBg)
                    .elevation(isActive ? .thumbLift : .thumb)
            }
            .cardOpticalSwap(
                box: box,
                wid: window.wid,
                sessionToken: sessionToken,
                cornerRadius: metrics.rThumb,
                anchor: opticalAnchor,
                isHidden: false,
                isMinimized: window.isMinimized,
                allowGhost: allowOpticalGhost,
                shadowLevel: isActive ? .thumbLift : .thumb,
                imageForWindow: { targetWID, _ in
                    if LivePreviewPool.enabled, let live = LivePreviewPool.shared.box(for: targetWID).image {
                        return live
                    }
                    return snapshotter.cache[targetWID]?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                }
            )
            .scaleEffect(isActive ? 1.02 : 0.98, anchor: .bottom)
            .animation(MotionPolicy.animation(.easeOut(duration: 0.14)), value: isActive)
    }
}

private struct DockWindowChipView: View {
    let window: WindowRecord
    let bundleID: String?
    let metrics: DockMetrics
    let width: CGFloat?
    let isActive: Bool
    var includesShadow: Bool = true

    private var displayTitle: String {
        let raw = WindowTitle.display(raw: window.title, bundleID: bundleID)
        return WindowTitle.middleTruncate(raw, limit: metrics.titleCharLimit)
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(nsImage: IconProvider.art(for: window.pid, bundleID: bundleID).smallImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: metrics.chipIcon, height: metrics.chipIcon)
                .clipShape(RoundedRectangle(cornerRadius: metrics.chipIcon * 0.30, style: .continuous))
                .saturation(window.isMinimized ? 0 : (isActive ? 1 : 0.65))
                .opacity(window.isMinimized ? (isActive ? 0.60 : 0.46) : 1)

            Text(displayTitle)
                .font(.system(size: metrics.titleSize, weight: .regular))
                .foregroundStyle(PanelColors.thumbTitle)
                .opacity(window.isMinimized ? (isActive ? 0.88 : 0.66) : 1)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transaction { $0.animation = nil }

            if window.isMinimized {
                Image(systemName: "minus.circle")
                    .font(.system(size: max(metrics.titleSize - 2, 9.5), weight: .medium))
                    .foregroundStyle(PanelColors.tlMin.opacity(isActive ? 0.95 : 0.75))
            }

            Circle()
                .fill(isActive ? PanelColors.chipDotOn : Color.clear)
                .frame(width: metrics.chipDot, height: metrics.chipDot)
                .overlay(
                    Circle()
                        .strokeBorder(PanelColors.chipDotOff, lineWidth: PanelMetrics.hairline)
                        .opacity(isActive ? 0 : 1)
                )
        }
        .padding(.leading, 6)
        .padding(.trailing, 10)
        .padding(.vertical, 3)
        .frame(
            minWidth: width,
            maxWidth: width ?? .infinity,
            minHeight: metrics.chipH,
            maxHeight: metrics.chipH
        )
        .background(Capsule(style: .continuous).fill(PanelColors.chipBg))
        .shadow(color: .black.opacity(includesShadow && isActive ? 0.10 : 0), radius: 3, y: 1)
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    isActive ? PanelColors.chipBorder : PanelColors.chipBorderOff,
                    style: StrokeStyle(
                        lineWidth: PanelMetrics.hairline,
                        dash: window.isMinimized ? [3.5, 2.5] : []
                    )
                )
        )
    }
}

// MARK: - `.rail` 右侧芯片轨道

private struct DockChipRail: View {
    let windows: [WindowRecord]
    let bundleID: String?
    let selectedIndex: Int
    let laneWidth: CGFloat
    let railHeight: CGFloat
    var verticalAlignment: Alignment = .center
    var collapsed: Bool = false
    var suppressSelectionAnimation: Bool = false
    let metrics: DockMetrics
    let onHoverChip: (Int) -> Void
    let onTapChip: (Int) -> Void

    /// 与 Cmd+Tab `ChipRailGroup` 完全同款的芯片切换动效状态：
    /// 仅对起点（`selFrom`）与终点（`selectedIndex`）两枚芯片交叉淡入/缩放，
    /// 避免中间路过的芯片产生涟漪，且换 App 时当拍就位不乱滑。
    @State private var selFrom: Int = 0
    @State private var selF: CGFloat = 0
    @State private var selAnimGate: Bool = false

    private var fits: Bool {
        let totalH = CGFloat(windows.count) * metrics.chipH
            + CGFloat(max(windows.count - 1, 0)) * metrics.chipRailGap
        return totalH <= railHeight + 0.5
    }

    var body: some View {
        let smallIcon = windows.first.map { IconProvider.art(for: $0.pid, bundleID: bundleID).smallImage }
        let content = VStack(spacing: metrics.chipRailGap) {
            ForEach(Array(windows.enumerated()), id: \.element.wid) { index, window in
                railChip(window: window, index: index, smallIcon: smallIcon)
                    .transition(.identity)
            }
        }
        .frame(width: laneWidth)

        Group {
            if fits {
                content
                    .frame(width: laneWidth, height: railHeight, alignment: verticalAlignment)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    content
                }
                .frame(width: laneWidth, height: railHeight)
            }
        }
        .onAppear {
            snapSelection()
        }
        .onChange(of: selectedIndex) { old, new in
            if collapsed || suppressSelectionAnimation {
                snapSelection()
                return
            }
            // 起点同拍写好，避免跨格跳选（如 3→1）时中间芯片闪亮一帧
            selFrom = old
            DispatchQueue.main.async {
                selAnimGate = true
                selF = CGFloat(new)
                DispatchQueue.main.async { selAnimGate = false }
            }
        }
        .onChange(of: collapsed) { _, isCollapsed in
            if !isCollapsed {
                snapSelection()
            }
        }
        .onChange(of: bundleID) { _, _ in
            snapSelection()
        }
        .onChange(of: windows.map(\.wid)) { _, _ in
            snapSelection()
        }
    }

    private func snapSelection() {
        selAnimGate = false
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            selFrom = selectedIndex
            selF = CGFloat(selectedIndex)
        }
    }

    private func railChip(window: WindowRecord, index: Int, smallIcon: NSImage?) -> some View {
        let span = CGFloat(selectedIndex - selFrom)
        let p: CGFloat = span == 0 ? 1 : min(max((selF - CGFloat(selFrom)) / span, 0), 1)
        let em: CGFloat = index == selectedIndex ? p
            : (index == selFrom ? 1 - p : 0)

        return DockRailChipView(
            window: window,
            bundleID: bundleID,
            smallIcon: smallIcon ?? IconProvider.art(for: window.pid, bundleID: bundleID).smallImage,
            width: laneWidth,
            metrics: metrics,
            em: em
        )
        .scaleEffect(0.964 + 0.036 * em)
        .animation(
            selAnimGate
                ? MotionPolicy.animation(.spring(response: 0.30, dampingFraction: 1.0))
                : nil,
            value: selF
        )
        .contentShape(Rectangle())
        .onHover { inside in
            if inside {
                onHoverChip(index)
            }
        }
        .onTapGesture {
            onHoverChip(index)
            onTapChip(index)
        }
    }
}

/// 芯片轨道单枚胶囊芯片视图（供 `DockChipRail` 与 `DockSideChipStack` 共用）。
///
/// 性能纪律（2026-12-04 侧边叠卡展开掉帧修复）：
/// - 阴影严格挂在底层纯色 `Capsule` 上（走 CoreAnimation 硬件 `shadowPath` 快路），绝不挂在整棵
///   `HStack + Image + Text + overlay` 复合子树上做每帧离屏光栅化模糊，且不逐帧改 `shadowRadius/y`；
/// - 单层 `Text` + 单层 `Circle` + 固定视图结构（无 `if collapse > 0.001` 动画期增删节点），
///   由外层一次性查好 `smallIcon` 透传，避免 5~10 枚芯片重复查表。
private struct DockRailChipView: View {
    let window: WindowRecord
    let bundleID: String?
    let smallIcon: NSImage
    let width: CGFloat?
    let metrics: DockMetrics
    let em: CGFloat
    var contentOpacity: CGFloat = 1
    /// 叠卡收起态纵深（0=顶层、1=中层、2=底层；非叠卡场景为 nil）。
    var stackDepth: Int? = nil
    /// 叠卡收起权重：`1` = 完全收起（启用实色分层与接触阴影），`0` = 展开态（回到常规胶囊材质）。
    var stackCollapse: CGFloat = 0

    var body: some View {
        let title = WindowTitle.middleTruncate(
            WindowTitle.display(raw: window.title, bundleID: bundleID),
            limit: metrics.titleCharLimit
        )
        let isOn = em >= 0.5
        let collapse = stackDepth != nil ? min(max(stackCollapse, 0), 1) : 0
        let depth = stackDepth ?? 0
        let showMinimizedDash = window.isMinimized && (depth == 0 || collapse < 0.85)
        let baseShadowColor: Color = isOn
            ? .black.opacity(0.14)
            : .black.opacity(0.08)

        HStack(spacing: 6) {
            Image(nsImage: smallIcon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: metrics.chipIcon, height: metrics.chipIcon)
                .clipShape(RoundedRectangle(cornerRadius: metrics.chipIcon * 0.30, style: .continuous))
                .saturation(window.isMinimized ? 0 : (isOn ? 1.0 : 0.68))
                .opacity(window.isMinimized ? (isOn ? 0.60 : 0.46) : (isOn ? 1.0 : 0.86))

            Text(title)
                .font(.system(size: metrics.titleSize, weight: .regular))
                .foregroundStyle(isOn ? PanelColors.chipFgOn : PanelColors.chipFgOff)
                .opacity(window.isMinimized ? (isOn ? 0.90 : 0.66) : 1)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transaction { $0.animation = nil }

            if window.isMinimized {
                Image(systemName: "minus.circle")
                    .font(.system(size: max(metrics.titleSize - 2, 9.5), weight: .medium))
                    .foregroundStyle(PanelColors.tlMin.opacity(isOn ? 0.95 : 0.75))
            }

            Circle()
                .fill(isOn ? PanelColors.chipDotOn : Color.clear)
                .overlay(
                    Circle()
                        .strokeBorder(isOn ? Color.clear : PanelColors.chipDotOff, lineWidth: PanelMetrics.hairline)
                )
                .frame(width: metrics.chipDot, height: metrics.chipDot)
        }
        .opacity(contentOpacity)
        .padding(.leading, 5)
        .padding(.trailing, 8)
        .frame(
            minWidth: width,
            maxWidth: width ?? .infinity,
            minHeight: metrics.chipH,
            maxHeight: metrics.chipH,
            alignment: .center
        )
        .background {
            ZStack {
                // 阴影只挂在纯色几何 Capsule 上，CoreAnimation 直走硬件 shadowPath（零离屏子树模糊）✓
                Capsule(style: .continuous)
                    .fill(window.isMinimized ? PanelColors.chipBg.opacity(isOn ? 0.94 : 0.82) : PanelColors.chipBg)
                    .shadow(color: baseShadowColor, radius: 3.5, y: 1.5)
                if let depth = stackDepth {
                    Capsule(style: .continuous)
                        .fill(PanelColors.chipStackBg(depth: depth))
                        .opacity(collapse)
                }
            }
        }
        .overlay {
            ZStack {
                Capsule(style: .continuous)
                    .strokeBorder(
                        PanelColors.chipBorder,
                        style: StrokeStyle(
                            lineWidth: PanelMetrics.hairline,
                            dash: showMinimizedDash ? [3.5, 2.5] : []
                        )
                    )
                    .opacity(1 - collapse)
                if let depth = stackDepth {
                    Capsule(style: .continuous)
                        .strokeBorder(
                            PanelColors.chipStackBorder(depth: depth),
                            style: StrokeStyle(
                                lineWidth: PanelMetrics.hairline,
                                dash: showMinimizedDash ? [3.5, 2.5] : []
                            )
                        )
                        .opacity(collapse)
                }
            }
        }
    }
}

/// 侧边程序坞 macOS 通知式芯片叠卡：
/// - 采用参数驱动（`fan: 0 → 1`）逐枚弹簧滑出，不走 `.transition`（规避系统 `reduceMotion` 吃掉过渡动画，见 `PanelMotion.swift` 2026-10-08 消元结论）；
/// - 收起态同一批真芯片叠在顶层芯片后方（露最多 2 层 94%/88% 宽底边），悬停叠卡区时各芯片按轻微错峰弹簧从后方滑出展开。
private struct DockSideChipStack: View {
    let windows: [WindowRecord]
    let bundleID: String?
    let selectedIndex: Int
    let geom: DockMetrics.SideRailGeometry
    var chipWidthOverride: CGFloat? = nil
    var fillAvailableWidth: Bool = false
    let metrics: DockMetrics
    let expanded: Bool
    let onExpand: () -> Void
    let onHoverChip: (Int) -> Void
    let onTapChip: (Int) -> Void
    let onTapSelected: () -> Void

    @State private var fan: CGFloat = 0
    @State private var selFrom: Int = 0
    @State private var selF: CGFloat = 0
    @State private var selAnimGate: Bool = false

    private var effectiveChipWidth: CGFloat {
        chipWidthOverride ?? geom.chipWidth
    }

    private var naturalListHeight: CGFloat {
        CGFloat(windows.count) * metrics.chipH
            + CGFloat(max(windows.count - 1, 0)) * metrics.chipRailGap
    }

    private var needsScroll: Bool {
        naturalListHeight > geom.expandedListHeight + 0.5
    }

    private func stackRank(for index: Int) -> Int {
        if index == selectedIndex { return 0 }
        return index < selectedIndex ? (index + 1) : index
    }

    var body: some View {
        let smallIcon = windows.first.map { IconProvider.art(for: $0.pid, bundleID: bundleID).smallImage }
        let chipW = effectiveChipWidth
        let targetW: CGFloat? = fillAvailableWidth ? nil : chipW
        let scrollActive = needsScroll
        let deck = ZStack(alignment: .top) {
            ForEach(Array(windows.enumerated()), id: \.element.wid) { index, window in
                stackedChip(
                    window: window,
                    index: index,
                    smallIcon: smallIcon,
                    chipWidth: targetW,
                    enableSwiftUIHover: scrollActive
                )
                .transition(.identity)
            }

            // 常驻命中罩层（不走 `if !expanded` 增删视图树），展开瞬间只切 `allowsHitTesting` ✓
            Color.clear
                .frame(
                    minWidth: targetW,
                    maxWidth: targetW ?? .infinity,
                    minHeight: geom.collapsedListHeight,
                    maxHeight: geom.collapsedListHeight
                )
                .contentShape(Rectangle())
                .onHover { inside in
                    if !expanded, inside {
                        onExpand()
                    }
                }
                .onTapGesture {
                    guard !expanded else { return }
                    onTapSelected()
                }
                .allowsHitTesting(!expanded)
                .zIndex(Double(windows.count + 2))
        }
        // 高度恒定在展开目标高度（外层托盘 `NSPanel` 已预分配），展开瞬间零布局重算 ✓
        .frame(
            minWidth: targetW,
            maxWidth: targetW ?? .infinity,
            minHeight: scrollActive ? naturalListHeight : geom.expandedListHeight,
            maxHeight: scrollActive ? naturalListHeight : geom.expandedListHeight,
            alignment: .top
        )

        Group {
            if scrollActive {
                ScrollView(.vertical, showsIndicators: false) {
                    deck
                }
                .scrollDisabled(!expanded)
                .frame(
                    minWidth: targetW,
                    maxWidth: targetW ?? .infinity,
                    minHeight: geom.expandedListHeight,
                    maxHeight: geom.expandedListHeight,
                    alignment: .top
                )
            } else {
                deck
            }
        }
        .onAppear {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                fan = expanded ? 1 : 0
                selAnimGate = false
                selFrom = selectedIndex
                selF = CGFloat(selectedIndex)
            }
        }
        .onChange(of: expanded) { _, nowExpanded in
            if nowExpanded {
                // 托盘 `NSPanel` 已按展开高度预分配，第 0 帧直接起跑弹簧（零 `async` 延迟、零二次重绘）✓
                fan = 1
            } else {
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    fan = 0
                }
            }
        }
        .onChange(of: selectedIndex) { old, new in
            selFrom = old
            DispatchQueue.main.async {
                selAnimGate = true
                selF = CGFloat(new)
                DispatchQueue.main.async { selAnimGate = false }
            }
        }
        .onChange(of: bundleID) { _, _ in
            snapStackState()
        }
        .onChange(of: windows.map(\.wid)) { _, _ in
            snapStackState()
        }
    }

    private func snapStackState() {
        selAnimGate = false
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            fan = expanded ? 1 : 0
            selFrom = selectedIndex
            selF = CGFloat(selectedIndex)
        }
    }

    private func stackedChip(
        window: WindowRecord,
        index: Int,
        smallIcon: NSImage?,
        chipWidth: CGFloat?,
        enableSwiftUIHover: Bool
    ) -> some View {
        let rank = stackRank(for: index)
        let clampedRank = min(rank, geom.peekLayers)

        // 展开态下复用与 Cmd+Tab / 底部轨道同款的选中高亮插值
        let span = CGFloat(selectedIndex - selFrom)
        let p: CGFloat = span == 0 ? 1 : min(max((selF - CGFloat(selFrom)) / span, 0), 1)
        let expandedEm: CGFloat = index == selectedIndex ? p
            : (index == selFrom ? 1 - p : 0)
        let collapsedEm: CGFloat = rank == 0 ? 1 : 0
        let em = collapsedEm + (expandedEm - collapsedEm) * fan

        // 收起态（fan=0）叠在顶层芯片后方；展开态（fan=1）滑落至完整列表槽位
        let collapsedY = CGFloat(clampedRank) * geom.peekStep
        let expandedY = CGFloat(index) * metrics.chipRailStep
        let offsetY = collapsedY + (expandedY - collapsedY) * fan

        let collapsedScaleX = 1.0 - 0.06 * CGFloat(clampedRank)
        let collapsedScaleY = 1.0 - 0.02 * CGFloat(clampedRank)
        let expandedScale = 0.964 + 0.036 * expandedEm
        let scaleX = collapsedScaleX + (expandedScale - collapsedScaleX) * fan
        let scaleY = collapsedScaleY + (expandedScale - collapsedScaleY) * fan

        // 可见的 3 层叠卡（rank 0/1/2）收起态一律保持 1.0 不透明，避免低 alpha 透底重影与浅壁纸发灰倒置；
        // 第 4 枚起（rank >= 3）在收起态完全隐藏，展开时随 `fan: 0 → 1` 淡入。
        let collapsedOpacity: CGFloat = rank <= geom.peekLayers ? 1.0 : 0.0
        let opacity = collapsedOpacity + (1.0 - collapsedOpacity) * fan

        let collapsedContentOpacity: CGFloat = rank == 0 ? 1.0 : 0.0
        let contentOpacity = collapsedContentOpacity + (1.0 - collapsedContentOpacity) * fan

        // 轻微错峰弹簧（顶层响应略快、后层顺次跟进），复刻 macOS 通知叠卡展开的流动感
        let fanSpring = MotionPolicy.animation(
            .spring(response: 0.28 + Double(min(rank, 5)) * 0.024, dampingFraction: 0.86)
        )
        let selSpring = MotionPolicy.animation(.spring(response: 0.28, dampingFraction: 1.0))

        let baseChip = DockRailChipView(
            window: window,
            bundleID: bundleID,
            smallIcon: smallIcon ?? IconProvider.art(for: window.pid, bundleID: bundleID).smallImage,
            width: chipWidth,
            metrics: metrics,
            em: em,
            contentOpacity: contentOpacity,
            stackDepth: clampedRank,
            stackCollapse: 1 - fan
        )
        // 命中层必须挂在 `.scaleEffect` / `.offset` **之前**（2026-11-25 修）
        .contentShape(Rectangle())

        return Group {
            if enableSwiftUIHover {
                baseChip
                    .onHover { inside in
                        if expanded, inside {
                            onHoverChip(index)
                        }
                    }
            } else {
                // 非滚动场景由 60Hz `expandedSideChipHitIndex` 统一接管 hover，避免宽度形变期重建 `NSTrackingArea`
                baseChip
            }
        }
        .onTapGesture {
            guard expanded else { return }
            onHoverChip(index)
            onTapChip(index)
        }
        .allowsHitTesting(expanded)
        .scaleEffect(x: scaleX, y: scaleY, anchor: .top)
        .offset(y: offsetY)
        .opacity(opacity)
        .zIndex(Double(windows.count - rank))
        .animation(fanSpring, value: fan)
        .animation(selAnimGate ? selSpring : nil, value: selF)
        .transaction { tx in
            if tx.disablesAnimations {
                tx.animation = nil
            }
        }
    }
}
