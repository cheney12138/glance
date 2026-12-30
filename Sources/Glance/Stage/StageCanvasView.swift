import AppKit
import GlanceCore
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// 上报每个槽位卡片在 `stageOverlayRoot` 顶左坐标系中的实时矩形，供 GPU 飞入浮窗零偏移起飞。
struct StageSlotFramesPreferenceKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// Stage 1 核心排窗画布：
/// - 居中液态玻璃画框（按语境屏真实纵横比等比缩放）；
/// - 槽位卡片支持真实缩略图预览、选中与 `⇧`-多选高亮、悬停微工具条、原生拖拽入槽与槽间互换；
/// - 120Hz 零延迟共享分割线拖拽（磁吸、`⌥` 自由微调、比例实时读数胶囊与最小尺寸琥珀色极限提醒）。
struct StageCanvasView: View {
    @ObservedObject var controller: StageController
    let entranceAnimator: StageEntranceAnimator
    let containerSize: CGSize
    let iconEpoch: Int

    var body: some View {
        let outerSize = StageMetrics.canvasOuterSize(
            in: containerSize,
            aspectRatio: controller.screenAspectRatio
        )
        let innerSize = CGSize(
            width: max(120, outerSize.width - StageMetrics.canvasBezelPadding * 2),
            height: max(80, outerSize.height - StageMetrics.canvasBezelPadding * 2)
        )
        let previewGap = StageMetrics.previewGap(
            for: controller.gapPreset,
            canvasInnerWidth: innerSize.width,
            usableWidth: controller.usableFrame.width
        )
        let canvasBounds = CGRect(origin: .zero, size: innerSize)
        let canvasSlots = controller.tree.flatten(in: canvasBounds, gap: previewGap)
        let canvasDividers = controller.tree.dividers(in: canvasBounds, gap: previewGap)
        let isDraggingDivider = controller.activeDraggingDividerID != nil

        StageGlassSurface(
            cornerRadius: StageMetrics.canvasRadius,
            epoch: controller.glassEpoch,
            useLiveGlass: false
        ) {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: StageMetrics.canvasInnerRadius, style: .continuous)
                    .fill(StageColors.canvasWellFill)
                    .frame(width: innerSize.width, height: innerSize.height)
                    .contentShape(RoundedRectangle(cornerRadius: StageMetrics.canvasInnerRadius, style: .continuous))
                    .onTapGesture {}

                ForEach(canvasSlots, id: \.index) { slot in
                    let isSelected = controller.selectedSlotID == slot.id
                    let isMultiSelected = controller.multiSelectedSlotIDs.contains(slot.id)
                    let item = controller.assignments[slot.id].flatMap { controller.windowItem(for: $0) }
                    let canSplitV = controller.canSplit(slot.id, axis: .vertical)
                    let canSplitH = controller.canSplit(slot.id, axis: .horizontal)
                    let canMerge = controller.canMergeSelected && (isSelected || isMultiSelected)
                    let canDelete = controller.canDelete(slot.id)
                    let targetW = max(20, slot.pixelRect.width)
                    let targetH = max(20, slot.pixelRect.height)

                    StageSlotCardView(
                        slot: slot,
                        entranceAnimator: entranceAnimator,
                        item: item,
                        isSelected: isSelected,
                        isMultiSelected: isMultiSelected,
                        isDraggingDivider: isDraggingDivider,
                        canSplitV: canSplitV,
                        canSplitH: canSplitH,
                        canMerge: canMerge,
                        canDelete: canDelete,
                        iconEpoch: iconEpoch,
                        onSelect: { extend in
                            withAnimation(StageMetrics.selectAnimation) {
                                controller.selectSlot(slot.id, extendSelection: extend)
                            }
                        },
                        onSplit: { axis in
                            withAnimation(StageMetrics.slideAnimation) {
                                controller.splitSlot(slot.id, axis: axis)
                            }
                        },
                        onMerge: {
                            withAnimation(StageMetrics.slideAnimation) {
                                controller.mergeSelectedSlots()
                            }
                        },
                        onDelete: {
                            withAnimation(StageMetrics.slideAnimation) {
                                controller.deleteSlot(slot.id)
                            }
                        },
                        onClear: {
                            withAnimation(StageMetrics.selectAnimation) {
                                controller.clearSlotAssignment(slot.id)
                            }
                        },
                        onAssignWindow: { wid in
                            withAnimation(StageMetrics.selectAnimation) {
                                controller.assignWindow(wid, to: slot.id)
                            }
                        },
                        onSwapSlot: { sourceID in
                            withAnimation(StageMetrics.selectAnimation) {
                                controller.swapSlots(sourceID, slot.id)
                            }
                        }
                    )
                    .frame(
                        width: targetW,
                        height: targetH
                    )
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: StageSlotFramesPreferenceKey.self,
                                value: [slot.id: proxy.frame(in: .named("stageOverlayRoot"))]
                            )
                        }
                    )
                    // 槽位框架与分割线首帧即稳态就位，仅在用户主动分栏/合并/删除/换模板时通过显式 withAnimation 过渡，
                    // 杜绝唤出工作台、双屏切换或显存回收恢复时从左侧展开。
                    .opacity(controller.isCommittingFlyIn && item != nil ? 0 : 1)
                    .position(
                        x: slot.pixelRect.midX,
                        y: slot.pixelRect.midY
                    )
                }

                StageDividerOverlay(
                    controller: controller,
                    dividers: canvasDividers,
                    canvasInnerSize: innerSize,
                    previewGap: previewGap
                )
            }
            .frame(width: innerSize.width, height: innerSize.height)
            .coordinateSpace(name: "stageCanvasInner")
            .padding(StageMetrics.canvasBezelPadding)
            .background {
                RoundedRectangle(cornerRadius: StageMetrics.canvasRadius, style: .continuous)
                    .fill(Color.clear)
                    .contentShape(RoundedRectangle(cornerRadius: StageMetrics.canvasRadius, style: .continuous))
                    .onTapGesture {}
            }
        }
        .frame(width: outerSize.width, height: outerSize.height)
        .overlay(alignment: .topLeading) {
            StageCanvasOuterEdgeOverlay(
                controller: controller,
                outerSize: outerSize,
                innerSize: innerSize,
                isDraggingDivider: isDraggingDivider
            )
        }
    }
}

// MARK: - 单个槽位卡片

private struct StageSlotCardView: View {
    let slot: StageSlotRect
    let entranceAnimator: StageEntranceAnimator
    let item: StageWindowItem?
    let isSelected: Bool
    let isMultiSelected: Bool
    let isDraggingDivider: Bool
    let canSplitV: Bool
    let canSplitH: Bool
    let canMerge: Bool
    let canDelete: Bool
    let iconEpoch: Int
    let onSelect: (Bool) -> Void
    let onSplit: (StageSplitAxis) -> Void
    let onMerge: () -> Void
    let onDelete: () -> Void
    let onClear: () -> Void
    let onAssignWindow: (CGWindowID) -> Void
    let onSwapSlot: (UUID) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false
    @State private var isDropTargeted = false

    private var showToolbar: Bool {
        !isDraggingDivider && (isHovered || isSelected)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StageMetrics.slotRadius, style: .continuous)
        let slotW = max(20, slot.pixelRect.width)
        let stackHeaderVertically = slotW < 255

        ZStack {
            if let item {
                filledContent(item: item, shape: shape)
            } else {
                emptyContent(shape: shape)
            }

            // 拖拽落点柔和吸光洗色
            if isDropTargeted {
                shape
                    .fill(Color.accentColor.opacity(0.16))
                    .allowsHitTesting(false)
            }

            // 选中 / 多选 / 拖入高亮描边
            selectionRing(shape: shape)

            // 左上角槽号与占比微标 + 右上角悬停微工具条（窄槽自动双行叠排，绝不撑破槽位边界）
            VStack(alignment: .leading, spacing: 6) {
                if stackHeaderVertically {
                    slotIndexBadge

                    slotMicroToolbar
                        .opacity(showToolbar ? 1.0 : 0.0)
                        .scaleEffect(showToolbar ? 1.0 : 0.94, anchor: .topLeading)
                        .allowsHitTesting(showToolbar)
                } else {
                    HStack(alignment: .top, spacing: 6) {
                        slotIndexBadge

                        Spacer(minLength: 4)

                        slotMicroToolbar
                            .opacity(showToolbar ? 1.0 : 0.0)
                            .scaleEffect(showToolbar ? 1.0 : 0.94, anchor: .topTrailing)
                            .allowsHitTesting(showToolbar)
                    }
                }

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(shape)
        .scaleEffect(isDropTargeted ? 1.012 : 1.0)
        .contentShape(shape)
        .onTapGesture {
            let extend = NSEvent.modifierFlags.contains(.shift)
            onSelect(extend)
        }
        .onHover { hovering in
            withAnimation(StageMetrics.hoverAnimation) {
                isHovered = hovering
            }
        }
        .modifier(StageSlotDragModifier(item: item, slotID: slot.id))
        .onDrop(of: [.plainText], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        .animation(StageMetrics.hoverAnimation, value: isDropTargeted)
        .animation(StageMetrics.quickFade, value: showToolbar)
    }

    // MARK: - 已入槽窗口内容（清透蓝图卡：高清居中 App 图标 + 极淡主色微晕 + 应用名/窗口标题）

    private func filledContent(item: StageWindowItem, shape: RoundedRectangle) -> some View {
        let _ = iconEpoch
        let art = IconProvider.art(for: item.pid, bundleID: item.bundleID)
        let slotW = max(20, slot.pixelRect.width)
        let slotH = max(20, slot.pixelRect.height)
        let targetSlotSize = CGSize(width: slotW, height: slotH)
        let targetIconSize = StageCALayerEmblemHostView.iconSize(for: targetSlotSize)
        let hasDistinctTitle = !item.title.isEmpty && item.title != item.appName

        return ZStack {
            shape
                .fill(isSelected ? StageColors.slotBlueprintSelectedBg : StageColors.slotBlueprintBg)

            // 仅在暗色模式保留极淡的暗底主色微晕；浅色模式保持纯净柔和冷纸白底
            if colorScheme == .dark {
                let tintNS = IconTint.color(for: art.smallImage, key: IconTint.key(bundleID: item.bundleID, pid: item.pid))
                let tintColor = tintNS.map(Color.init(nsColor:)) ?? Color.accentColor
                RadialGradient(
                    colors: [
                        tintColor.opacity(0.08),
                        tintColor.opacity(0.0),
                    ],
                    center: .center,
                    startRadius: 4,
                    endRadius: max(targetIconSize * 1.9, 96)
                )
                .allowsHitTesting(false)
            }

            StageSlotAppEmblemView(
                entranceAnimator: entranceAnimator,
                slotIndex: slot.index,
                isDraggingDivider: isDraggingDivider,
                artImage: art.image,
                targetIconSize: targetIconSize,
                appName: item.appName,
                windowTitle: hasDistinctTitle ? item.title : nil,
                isMinimized: item.isMinimized,
                fallbackSlotSize: targetSlotSize
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(
            shape.strokeBorder(StageColors.slotCardBorder, lineWidth: 0.65)
                .allowsHitTesting(false)
        )
    }

    // MARK: - 空槽位内容

    private func emptyContent(shape: RoundedRectangle) -> some View {
        ZStack {
            shape
                .fill(StageColors.slotEmptyFill)

            shape
                .strokeBorder(
                    isSelected ? Color.accentColor.opacity(0.55) : StageColors.slotEmptyBorder,
                    style: StrokeStyle(lineWidth: 1.2, dash: [6, 5])
                )

            VStack(spacing: 7) {
                Image(systemName: "plus.square.dashed")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(isSelected ? Color.accentColor.opacity(0.88) : StageColors.textSecondary.opacity(0.76))

                if slot.pixelRect.width >= 130 && slot.pixelRect.height >= 90 {
                    Text("点击下方窗口或拖入此处")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isSelected ? StageColors.textPrimary : StageColors.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                }
            }
            .allowsHitTesting(false)
        }
    }

    // MARK: - 选中 / 多选环

    @ViewBuilder
    private func selectionRing(shape: RoundedRectangle) -> some View {
        if isDropTargeted {
            shape
                .strokeBorder(Color.accentColor, lineWidth: 2.2)
                .allowsHitTesting(false)
        } else if isSelected {
            ZStack {
                shape
                    .strokeBorder(Color.accentColor.opacity(0.92), lineWidth: 1.5)
                shape
                    .inset(by: 1.5)
                    .strokeBorder(Color.accentColor.opacity(0.14), lineWidth: 1.0)
            }
            .allowsHitTesting(false)
        } else if isMultiSelected {
            shape
                .strokeBorder(
                    StageColors.multiSelectCyan.opacity(0.9),
                    style: StrokeStyle(lineWidth: 1.75, dash: [6, 4])
                )
                .allowsHitTesting(false)
        }
    }

    // MARK: - 左上角槽号微标

    private var slotIndexBadge: some View {
        let label = "\(slot.index + 1) · \(slot.widthPercent)% × \(slot.heightPercent)%"
        let badgeShape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return Text(label)
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(isSelected ? .white : StageColors.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                badgeShape
                    .fill(isSelected ? Color.accentColor : StageColors.microBadgeBg)
            )
            .overlay(
                badgeShape
                    .strokeBorder(
                        isSelected ? Color.clear : StageColors.slotCardBorder,
                        lineWidth: 0.65
                    )
            )
            .lineLimit(1)
            .fixedSize()
            .allowsHitTesting(false)
    }

    // MARK: - 右上角悬停微工具条

    private var slotMicroToolbar: some View {
        let isCompact = slot.pixelRect.width < 195

        return HStack(spacing: 2) {
            SlotToolIconButton(
                systemImage: "rectangle.split.2x1",
                help: "左右竖切 (V)",
                isEnabled: canSplitV,
                isHighlighted: false
            ) {
                onSplit(.vertical)
            }

            SlotToolIconButton(
                systemImage: "rectangle.split.1x2",
                help: "上下横切 (H)",
                isEnabled: canSplitH,
                isHighlighted: false
            ) {
                onSplit(.horizontal)
            }

            if !isCompact || canMerge {
                SlotToolIconButton(
                    systemImage: "rectangle.compress.vertical",
                    help: canMerge ? "合并已选中的相邻槽位" : "按住 ⇧ 点选多个相邻槽位以合并",
                    isEnabled: canMerge,
                    isHighlighted: canMerge
                ) {
                    onMerge()
                }
            }

            SlotToolIconButton(
                systemImage: "trash",
                help: canDelete ? "删除此槽位（兄弟格自动补位）" : "至少保留一个槽位",
                isEnabled: canDelete,
                isHighlighted: false
            ) {
                onDelete()
            }

            if item != nil {
                Rectangle()
                    .fill(StageColors.hairline)
                    .frame(width: 0.5, height: 12)
                    .padding(.horizontal, 2)

                SlotToolIconButton(
                    systemImage: "xmark",
                    help: "移回窗口池，不关闭窗口",
                    isEnabled: true,
                    isHighlighted: false
                ) {
                    onClear()
                }
            }
        }
        .padding(.horizontal, 3)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: StageMetrics.controlRadius, style: .continuous)
                .fill(StageColors.slotMicroToolbarBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: StageMetrics.controlRadius, style: .continuous)
                .strokeBorder(StageColors.slotMicroToolbarBorder, lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.10), radius: 3, y: 1)
    }

    // MARK: - 拖拽处理

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard providers.contains(where: { $0.canLoadObject(ofClass: NSString.self) }) else {
            return false
        }
        StageDragPayload.load(from: providers) { decoded in
            guard let decoded else { return }
            switch decoded {
            case let .slot(sourceID):
                if sourceID != slot.id {
                    onSwapSlot(sourceID)
                }
            case let .window(wid):
                onAssignWindow(wid)
            }
        }
        return true
    }
}

/// 槽内居中 App 徽标叶子视图：独立订阅 `StageEntranceAnimator`，
/// 并将 Z 轴景深缩放与淡入完全交给原生 `CALayer` + `CASpringAnimation`（由 WindowServer GPU Render Server
/// 独立以原生 60/120Hz 合成，彻底脱离 4K `NSHostingView` 主线程刷新与非 key 面板节流）。
private struct StageSlotAppEmblemView: View {
    @ObservedObject var entranceAnimator: StageEntranceAnimator
    let slotIndex: Int
    let isDraggingDivider: Bool
    let artImage: NSImage
    let targetIconSize: CGFloat
    let appName: String
    let windowTitle: String?
    let isMinimized: Bool
    let fallbackSlotSize: CGSize

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        StageCALayerEmblemRepresentable(
            transition: entranceAnimator.transition,
            slotIndex: slotIndex,
            isDraggingDivider: isDraggingDivider,
            artImage: artImage,
            targetIconSize: targetIconSize,
            appName: appName,
            windowTitle: windowTitle,
            isMinimized: isMinimized,
            fallbackSlotSize: fallbackSlotSize,
            isDark: colorScheme == .dark
        )
        .allowsHitTesting(false)
    }
}

private struct StageCALayerEmblemRepresentable: NSViewRepresentable {
    let transition: StageDepthTransition
    let slotIndex: Int
    let isDraggingDivider: Bool
    let artImage: NSImage
    let targetIconSize: CGFloat
    let appName: String
    let windowTitle: String?
    let isMinimized: Bool
    let fallbackSlotSize: CGSize
    let isDark: Bool

    func makeNSView(context: Context) -> StageCALayerEmblemHostView {
        let view = StageCALayerEmblemHostView(frame: NSRect(origin: .zero, size: fallbackSlotSize))
        view.apply(
            transition: transition,
            slotIndex: slotIndex,
            isDraggingDivider: isDraggingDivider,
            artImage: artImage,
            targetIconSize: targetIconSize,
            appName: appName,
            windowTitle: windowTitle,
            isMinimized: isMinimized,
            fallbackSlotSize: fallbackSlotSize,
            isDark: isDark,
            isInitialMount: true
        )
        return view
    }

    func updateNSView(_ nsView: StageCALayerEmblemHostView, context: Context) {
        nsView.apply(
            transition: transition,
            slotIndex: slotIndex,
            isDraggingDivider: isDraggingDivider,
            artImage: artImage,
            targetIconSize: targetIconSize,
            appName: appName,
            windowTitle: windowTitle,
            isMinimized: isMinimized,
            fallbackSlotSize: fallbackSlotSize,
            isDark: isDark,
            isInitialMount: false
        )
    }
}

/// 纯 GPU Render-Server 驱动的槽内 App 徽标容器：
/// - 静态内容（App 图标 + 柔影、应用名、窗口标题、已最小化胶囊）由轻量 AppKit 视图/图层承载；
/// - 景深进退场直接向 `animatedContainer.layer` 提交 `CASpringAnimation` / `CABasicAnimation`，
///   零主线程帧推进、零 SwiftUI `ViewGraph` 节流、零 `makeKey()` 卡顿抢占。
private final class StageCALayerEmblemHostView: NSView {
    private static let preEnterScale: CGFloat = 0.86
    private static let preEnterOpacity: Float = 0.65
    private static let exitingScale: CGFloat = 0.94
    private static let animTransformKey = "stage.emblem.depthTransform"
    private static let animOpacityKey = "stage.emblem.depthOpacity"
    /// 对应 SwiftUI `.spring(response: 0.34, dampingFraction: 0.88)`:
    /// `ωn = 2π / 0.34 ≈ 18.48`, `stiffness = ωn² ≈ 341.5`, `damping = 2ζωn ≈ 32.52`。
    private static let springStiffness: CGFloat = 341.5
    private static let springDamping: CGFloat = 32.52

    private final class PassThroughNSView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private let animatedContainer = PassThroughNSView(frame: .zero)
    private let iconView = PassThroughNSView(frame: .zero)
    private let iconLayer = CALayer()
    private let appNameLabel = NSTextField(labelWithString: "")
    private let windowTitleLabel = NSTextField(labelWithString: "")
    private let minimizedPill = PassThroughNSView(frame: .zero)
    private let minimizedLabel = NSTextField(labelWithString: "已最小化")

    private struct ResampledIconKey: Hashable {
        let imageID: ObjectIdentifier
        let pixelSize: Int
    }
    /// 图标高质量重采样内存缓存（上限 64 条）：切换内置模板时各槽位尺寸在固定几档间来回切，
    /// 命中 O(1) 缓存可彻底消除点击当帧 2–4 次同步 CPU `CGContext` 缩放尖峰。
    private static var resampledIconCache: [ResampledIconKey: CGImage] = [:]
    private static var resampledIconOrder: [ResampledIconKey] = []
    private static let resampledIconCacheLimit = 64

    private struct TextMeasureKey: Equatable {
        let appName: String
        let nameFontSize: CGFloat
        let windowTitle: String?
        let titleMaxLines: Int
        let isMinimized: Bool
        let widthBucket: Int
    }

    static func iconSize(for size: CGSize) -> CGFloat {
        min(max(min(size.width, size.height) * 0.26, 36), 74)
    }

    private var isViewConfigured: Bool = false
    private var lastArtImage: NSImage?
    private weak var lastRenderedArtImage: NSImage?
    private var lastRenderedIconPixelSize: Int = 0
    private var lastTargetIconSize: CGFloat = 0
    private var lastAppName: String = ""
    private var lastRawWindowTitle: String? = nil
    private var lastAppliedNameFontSize: CGFloat = 0
    private var lastAppliedWindowTitle: String? = nil
    private var lastAppliedTitleMaxLines: Int = 0
    private var lastAppliedTitleVisible: Bool? = nil
    private var lastIsMinimized: Bool = false
    private var lastIsDark: Bool? = nil
    private var lastLayoutSize: CGSize = .zero
    private var lastTransitionToken: UInt64? = nil
    private var currentPhase: StageDepthPhase = .presented
    private var lastTextMeasureKey: TextMeasureKey? = nil
    private var cachedNameH: CGFloat = 18
    private var cachedTitleH: CGFloat = 0
    private var cachedPillSize: CGSize = .zero

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        animatedContainer.wantsLayer = true
        animatedContainer.layer?.masksToBounds = false
        addSubview(animatedContainer)

        iconLayer.contentsGravity = .resizeAspect
        iconLayer.minificationFilter = .trilinear
        iconLayer.magnificationFilter = .linear
        iconLayer.masksToBounds = false
        iconLayer.shadowColor = NSColor.black.cgColor
        iconLayer.shadowOpacity = 0.12
        iconLayer.shadowRadius = 8
        iconLayer.shadowOffset = CGSize(width: 0, height: -4)
        iconView.layer = iconLayer
        iconView.wantsLayer = true
        animatedContainer.addSubview(iconView)

        appNameLabel.alignment = .center
        appNameLabel.maximumNumberOfLines = 1
        appNameLabel.lineBreakMode = .byTruncatingTail
        appNameLabel.usesSingleLineMode = true
        appNameLabel.cell?.truncatesLastVisibleLine = true
        appNameLabel.isSelectable = false
        appNameLabel.drawsBackground = false
        animatedContainer.addSubview(appNameLabel)

        windowTitleLabel.alignment = .center
        windowTitleLabel.isSelectable = false
        windowTitleLabel.drawsBackground = false
        windowTitleLabel.cell?.truncatesLastVisibleLine = true
        animatedContainer.addSubview(windowTitleLabel)

        minimizedPill.wantsLayer = true
        minimizedPill.layer?.cornerRadius = 5
        minimizedPill.layer?.cornerCurve = .continuous
        minimizedPill.layer?.masksToBounds = true
        minimizedLabel.font = .systemFont(ofSize: 10, weight: .medium)
        minimizedLabel.alignment = .center
        minimizedLabel.maximumNumberOfLines = 1
        minimizedLabel.usesSingleLineMode = true
        minimizedLabel.isSelectable = false
        minimizedLabel.drawsBackground = false
        minimizedPill.addSubview(minimizedLabel)
        animatedContainer.addSubview(minimizedPill)
        isViewConfigured = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingScale()
        updateAppearanceColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScale()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard isViewConfigured else { return }
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }
        if lastLayoutSize != size {
            layoutAnimatedContent(in: size)
        }
    }

    override func layout() {
        super.layout()
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }
        if lastLayoutSize != size {
            layoutAnimatedContent(in: size)
        }
    }

    func apply(
        transition: StageDepthTransition,
        slotIndex: Int,
        isDraggingDivider: Bool,
        artImage: NSImage,
        targetIconSize: CGFloat,
        appName: String,
        windowTitle: String?,
        isMinimized: Bool,
        fallbackSlotSize: CGSize,
        isDark: Bool,
        isInitialMount: Bool
    ) {
        var needsContentLayout = isInitialMount
        var needsIconRefresh = isInitialMount

        if artImage !== lastArtImage {
            lastArtImage = artImage
            needsIconRefresh = true
        }

        if abs(targetIconSize - lastTargetIconSize) >= 0.25 {
            lastTargetIconSize = targetIconSize
            needsIconRefresh = true
        }

        if appName != lastAppName || isInitialMount {
            lastAppName = appName
            appNameLabel.stringValue = appName
            needsContentLayout = true
        }

        if windowTitle != lastRawWindowTitle || isInitialMount {
            lastRawWindowTitle = windowTitle
            needsContentLayout = true
        }

        if isMinimized != lastIsMinimized || isInitialMount {
            lastIsMinimized = isMinimized
            minimizedPill.isHidden = !isMinimized
            needsContentLayout = true
        }

        if lastIsDark != isDark {
            lastIsDark = isDark
            updateAppearanceColors()
        }

        updateBackingScale()
        if needsIconRefresh {
            refreshIconContentsIfNeeded()
        }

        // 切模板 / 分栏等 SwiftUI `withAnimation` 首帧（t=0）会立刻把终态 `fallbackSlotSize`
        // 传入 `updateNSView`，而此时 `bounds.size` 仍处于上一状态的动画起点；
        // 必须始终优先按实时插值的 `bounds.size` 排版，避免 t=0 先按终态尺寸在旧 bounds 内
        // 跳到角落/顶边、下一帧 `layout()` 再拉回中心的抖动。
        let effectiveSize: CGSize
        if bounds.size.width > 1 && bounds.size.height > 1 {
            effectiveSize = bounds.size
        } else if fallbackSlotSize.width > 1 && fallbackSlotSize.height > 1 {
            effectiveSize = fallbackSlotSize
        } else {
            effectiveSize = CGSize(width: max(20, frame.width), height: max(20, frame.height))
        }
        if needsContentLayout || lastLayoutSize != effectiveSize {
            layoutAnimatedContent(in: effectiveSize)
        }

        if isDraggingDivider {
            currentPhase = .presented
            lastTransitionToken = transition.token
            snapLayerState(scale: 1.0, opacity: 1.0, in: effectiveSize)
            return
        }

        if isInitialMount || lastTransitionToken != transition.token {
            let previousPhase = currentPhase
            currentPhase = transition.phase
            lastTransitionToken = transition.token
            applyPhaseTransition(
                from: previousPhase,
                to: transition.phase,
                animated: !isInitialMount && transition.animated && !MotionPolicy.reduced,
                slotIndex: slotIndex,
                size: effectiveSize
            )
        }
    }

    private func updateBackingScale() {
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        if iconLayer.contentsScale != scale {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            iconLayer.contentsScale = scale
            animatedContainer.layer?.contentsScale = scale
            CATransaction.commit()
            refreshIconContentsIfNeeded()
        }
    }

    /// 用 CoreGraphics `.high` 高质量重采样到目标物理像素尺寸，消除 256px 源图经默认双线性缩放产生的边缘锐化与锯齿。
    private func refreshIconContentsIfNeeded() {
        guard let artImage = lastArtImage else { return }
        let scale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        let targetPx = max(32, Int((max(24, lastTargetIconSize) * scale).rounded()))
        if lastRenderedArtImage === artImage,
           lastRenderedIconPixelSize == targetPx,
           iconLayer.contents != nil {
            return
        }
        lastRenderedArtImage = artImage
        lastRenderedIconPixelSize = targetPx

        let resolvedContents: Any
        if let src = artImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            if src.width == targetPx && src.height == targetPx {
                resolvedContents = src
            } else {
                let cacheKey = ResampledIconKey(imageID: ObjectIdentifier(artImage), pixelSize: targetPx)
                if let cached = Self.resampledIconCache[cacheKey] {
                    resolvedContents = cached
                } else if let resampled = Self.resampleIcon(src, targetPixelSize: targetPx) {
                    if Self.resampledIconOrder.count >= Self.resampledIconCacheLimit {
                        let evicted = Self.resampledIconOrder.removeFirst()
                        Self.resampledIconCache.removeValue(forKey: evicted)
                    }
                    Self.resampledIconCache[cacheKey] = resampled
                    Self.resampledIconOrder.append(cacheKey)
                    resolvedContents = resampled
                } else {
                    resolvedContents = src
                }
            }
        } else {
            resolvedContents = artImage
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        iconLayer.contents = resolvedContents
        CATransaction.commit()
    }

    private static func resampleIcon(_ source: CGImage, targetPixelSize: Int) -> CGImage? {
        let size = max(1, targetPixelSize)
        let colorSpace = (source.colorSpace?.model == .rgb ? source.colorSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard let colorSpace,
              let ctx = CGContext(
                  data: nil,
                  width: size,
                  height: size,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: size, height: size))
        return ctx.makeImage()
    }

    private func updateAppearanceColors() {
        let dark = lastIsDark ?? (effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        let primaryNS = dark
            ? NSColor(white: 1, alpha: 0.95)
            : NSColor(srgbRed: 22 / 255, green: 22 / 255, blue: 28 / 255, alpha: 0.92)
        let secondaryNS = dark
            ? NSColor(white: 1, alpha: 0.62)
            : NSColor(srgbRed: 22 / 255, green: 22 / 255, blue: 28 / 255, alpha: 0.56)
        let trackCG = (dark ? NSColor(white: 1, alpha: 0.08) : NSColor.black.withAlphaComponent(0.07)).cgColor

        appNameLabel.textColor = primaryNS
        windowTitleLabel.textColor = secondaryNS
        minimizedLabel.textColor = secondaryNS
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        minimizedPill.layer?.backgroundColor = trackCG
        CATransaction.commit()
    }

    private func layoutAnimatedContent(in size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        lastLayoutSize = size

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let layer = animatedContainer.layer
        var hasActiveAnim = (layer?.animation(forKey: Self.animTransformKey) != nil)
        let sizeChanged = animatedContainer.frame.size != size
        if hasActiveAnim && sizeChanged && currentPhase == .presented {
            // 开场 0.34s 景深弹簧尚未落定时若立刻切布局/分栏改变槽位尺寸，
            // 直接收口景深变换，避免基于旧尺寸计算的 `centeredScale` 与新尺寸打架。
            layer?.removeAnimation(forKey: Self.animTransformKey)
            layer?.removeAnimation(forKey: Self.animOpacityKey)
            layer?.transform = CATransform3DIdentity
            layer?.opacity = 1.0
            hasActiveAnim = false
        }
        if !hasActiveAnim {
            layer?.transform = CATransform3DIdentity
        }
        if sizeChanged || animatedContainer.frame.origin != .zero {
            animatedContainer.frame = CGRect(origin: .zero, size: size)
        }

        let topPad: CGFloat = 20
        let bottomPad: CGFloat = 10
        let textW = max(40, min(size.width - 24, size.width * 0.82))
        let iconSz = Self.iconSize(for: size)
        let pxScale = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        @inline(__always) func snap(_ value: CGFloat) -> CGFloat {
            (value * pxScale).rounded() / pxScale
        }

        let nameFontSize: CGFloat = size.height >= 150 ? 14 : 12.5
        if abs(nameFontSize - lastAppliedNameFontSize) >= 0.1 {
            lastAppliedNameFontSize = nameFontSize
            appNameLabel.font = .systemFont(ofSize: nameFontSize, weight: .semibold)
        }

        let showTitle = size.height >= 112 && size.width >= 120
        let effectiveTitle: String? = showTitle ? lastRawWindowTitle : nil
        let titleMaxLines = size.height >= 180 ? 2 : 1
        let titleVisible = (effectiveTitle != nil)
        if lastAppliedTitleVisible != titleVisible
            || lastAppliedWindowTitle != effectiveTitle
            || (titleVisible && lastAppliedTitleMaxLines != titleMaxLines) {
            lastAppliedTitleVisible = titleVisible
            lastAppliedWindowTitle = effectiveTitle
            if let effectiveTitle {
                lastAppliedTitleMaxLines = titleMaxLines
                windowTitleLabel.isHidden = false
                windowTitleLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
                windowTitleLabel.maximumNumberOfLines = titleMaxLines
                windowTitleLabel.usesSingleLineMode = (titleMaxLines == 1)
                windowTitleLabel.lineBreakMode = titleMaxLines == 1 ? .byTruncatingMiddle : .byWordWrapping
                windowTitleLabel.stringValue = effectiveTitle
            } else {
                windowTitleLabel.isHidden = true
                windowTitleLabel.stringValue = ""
            }
        }

        let measureKey = TextMeasureKey(
            appName: lastAppName,
            nameFontSize: nameFontSize,
            windowTitle: effectiveTitle,
            titleMaxLines: titleMaxLines,
            isMinimized: minimizedPill.isHidden ? false : lastIsMinimized,
            widthBucket: Int((textW / 12.0).rounded())
        )
        if lastTextMeasureKey != measureKey {
            lastTextMeasureKey = measureKey
            let nameSize = appNameLabel.sizeThatFits(NSSize(width: textW, height: 24))
            cachedNameH = ceil(max(15, min(22, nameSize.height)))

            if !windowTitleLabel.isHidden {
                let measured = windowTitleLabel.sizeThatFits(NSSize(width: textW, height: titleMaxLines == 2 ? 36 : 18))
                cachedTitleH = ceil(min(titleMaxLines == 2 ? 32 : 16, max(13, measured.height)))
            } else {
                cachedTitleH = 0
            }

            if !minimizedPill.isHidden {
                let labelSize = minimizedLabel.sizeThatFits(NSSize(width: textW, height: 18))
                cachedPillSize = CGSize(width: ceil(labelSize.width) + 14, height: ceil(labelSize.height) + 4)
            } else {
                cachedPillSize = .zero
            }
        }
        let nameH = cachedNameH
        let titleH = cachedTitleH
        let pillSize = cachedPillSize
        let snappedIconSz = snap(iconSz)
        let snappedTextW = snap(textW)

        var totalH = snappedIconSz + 8 + nameH
        if titleH > 0 { totalH += 3 + titleH }
        if pillSize.height > 0 { totalH += 8 + pillSize.height }

        let availH = max(0, size.height - topPad - bottomPad)
        let stackBottomY = bottomPad + (availH - totalH) * 0.5
        let stackTopY = stackBottomY + totalH
        let midX = size.width * 0.5

        // 非翻转坐标：从上往下依次摆放 图标 → 应用名 → 窗口标题 → 已最小化胶囊
        var cursorTop = stackTopY

        let iconBottom = snap(cursorTop - snappedIconSz)
        iconView.frame = CGRect(
            x: snap(midX - snappedIconSz * 0.5),
            y: iconBottom,
            width: snappedIconSz,
            height: snappedIconSz
        )
        cursorTop = iconBottom - 8

        let nameBottom = snap(cursorTop - nameH)
        appNameLabel.frame = CGRect(
            x: snap(midX - snappedTextW * 0.5),
            y: nameBottom,
            width: snappedTextW,
            height: nameH
        )
        cursorTop = nameBottom

        if titleH > 0 {
            cursorTop -= 3
            let titleBottom = snap(cursorTop - titleH)
            windowTitleLabel.frame = CGRect(
                x: snap(midX - snappedTextW * 0.5),
                y: titleBottom,
                width: snappedTextW,
                height: titleH
            )
            cursorTop = titleBottom
        }

        if pillSize.height > 0 {
            cursorTop -= 8
            let pillBottom = snap(cursorTop - pillSize.height)
            minimizedPill.frame = CGRect(
                x: snap(midX - pillSize.width * 0.5),
                y: pillBottom,
                width: pillSize.width,
                height: pillSize.height
            )
            minimizedLabel.frame = CGRect(
                x: 7,
                y: 2,
                width: max(0, pillSize.width - 14),
                height: max(0, pillSize.height - 4)
            )
        }

        if !hasActiveAnim {
            let anchor = layer?.anchorPoint ?? .zero
            switch currentPhase {
            case .preEnter:
                layer?.transform = Self.centeredScale(Self.preEnterScale, in: size, anchorPoint: anchor)
                layer?.opacity = Self.preEnterOpacity
            case .presented:
                layer?.transform = CATransform3DIdentity
                layer?.opacity = 1.0
            case .exiting:
                layer?.transform = Self.centeredScale(Self.exitingScale, in: size, anchorPoint: anchor)
                layer?.opacity = 0.0
            }
        }
        CATransaction.commit()
    }

    private func applyPhaseTransition(
        from previous: StageDepthPhase,
        to next: StageDepthPhase,
        animated: Bool,
        slotIndex: Int,
        size: CGSize
    ) {
        guard let layer = animatedContainer.layer else { return }

        switch next {
        case .preEnter:
            snapLayerState(scale: Self.preEnterScale, opacity: Self.preEnterOpacity, in: size)

        case .presented:
            guard animated else {
                snapLayerState(scale: 1.0, opacity: 1.0, in: size)
                return
            }
            let fromTransform: CATransform3D = {
                if previous == .preEnter {
                    return Self.centeredScale(Self.preEnterScale, in: size, anchorPoint: layer.anchorPoint)
                }
                return layer.presentation()?.transform ?? layer.transform
            }()
            let fromOpacity: Float = {
                if previous == .preEnter {
                    return Self.preEnterOpacity
                }
                return layer.presentation()?.opacity ?? layer.opacity
            }()
            let toTransform = CATransform3DIdentity
            let toOpacity: Float = 1.0
            let delay = Double(max(0, min(slotIndex, 5))) * 0.012
            let beginTime = delay > 0 ? (layer.convertTime(CACurrentMediaTime(), from: nil) + delay) : 0

            let transformAnim = CASpringAnimation(keyPath: "transform")
            transformAnim.mass = 1.0
            transformAnim.stiffness = Self.springStiffness
            transformAnim.damping = Self.springDamping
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
            opacityAnim.stiffness = Self.springStiffness
            opacityAnim.damping = Self.springDamping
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
            layer.removeAnimation(forKey: Self.animTransformKey)
            layer.removeAnimation(forKey: Self.animOpacityKey)
            layer.transform = toTransform
            layer.opacity = toOpacity
            CATransaction.commit()

            layer.add(transformAnim, forKey: Self.animTransformKey)
            layer.add(opacityAnim, forKey: Self.animOpacityKey)

        case .exiting:
            guard animated else {
                snapLayerState(scale: Self.exitingScale, opacity: 0.0, in: size)
                return
            }
            let fromTransform = layer.presentation()?.transform ?? layer.transform
            let fromOpacity = layer.presentation()?.opacity ?? layer.opacity
            let toTransform = Self.centeredScale(Self.exitingScale, in: size, anchorPoint: layer.anchorPoint)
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
            layer.removeAnimation(forKey: Self.animTransformKey)
            layer.removeAnimation(forKey: Self.animOpacityKey)
            layer.transform = toTransform
            layer.opacity = toOpacity
            CATransaction.commit()

            layer.add(transformAnim, forKey: Self.animTransformKey)
            layer.add(opacityAnim, forKey: Self.animOpacityKey)
        }
    }

    private func snapLayerState(scale: CGFloat, opacity: Float, in size: CGSize) {
        guard let layer = animatedContainer.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: Self.animTransformKey)
        layer.removeAnimation(forKey: Self.animOpacityKey)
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

/// 仅对已入槽卡片挂载 `.onDrag`，空槽不触发无意义拖拽影。
private struct StageSlotDragModifier: ViewModifier {
    let item: StageWindowItem?
    let slotID: UUID

    func body(content: Content) -> some View {
        if item != nil {
            content.onDrag {
                NSItemProvider(object: StageDragPayload.encodeSlot(slotID) as NSString)
            }
        } else {
            content
        }
    }
}

private struct SlotToolIconButton: View {
    let systemImage: String
    let help: String
    let isEnabled: Bool
    let isHighlighted: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let buttonShape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(foregroundColor)
                .frame(width: 24, height: 22)
                .background(
                    buttonShape
                        .fill(backgroundColor)
                )
                .contentShape(buttonShape)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.34)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(help)
    }

    private var foregroundColor: Color {
        if isHighlighted { return StageColors.multiSelectCyan }
        return isHovered ? StageColors.textPrimary : StageColors.textSecondary
    }

    private var backgroundColor: Color {
        if isHighlighted { return StageColors.multiSelectCyan.opacity(0.20) }
        return isHovered ? StageColors.pillHoverBg : Color.clear
    }
}

// MARK: - 120Hz 共享分割线覆盖层

private struct StageDividerOverlay: View {
    @ObservedObject var controller: StageController
    let dividers: [StageDividerHandle]
    let canvasInnerSize: CGSize
    let previewGap: CGFloat

    var body: some View {
        ForEach(dividers) { divider in
            StageDividerHandleView(
                controller: controller,
                divider: divider,
                canvasInnerSize: canvasInnerSize,
                previewGap: previewGap
            )
        }

        // 实时比例读数胶囊直接置于画布坐标系内，避免 .overlay 双重偏移
        if let activeID = controller.activeDraggingDividerID,
           let readout = controller.draggingDividerReadout,
           let activeDivider = dividers.first(where: { $0.id == activeID }) {
            let pos = readoutPosition(for: activeDivider, in: canvasInnerSize)
            StageDividerReadoutPill(
                text: readout,
                hitLimit: controller.draggingDividerHitLimit
            )
            .fixedSize()
            .position(x: pos.x, y: pos.y)
            .allowsHitTesting(false)
            .zIndex(10)
        }
    }

    private func readoutPosition(for divider: StageDividerHandle, in size: CGSize) -> CGPoint {
        let centerX = divider.pixelLine.midX
        let centerY = divider.pixelLine.midY
        if divider.axis == .vertical {
            let clampedY = max(24, min(size.height - 24, centerY - 34))
            let clampedX = max(52, min(size.width - 52, centerX))
            return CGPoint(x: clampedX, y: clampedY)
        } else {
            let clampedY = max(24, min(size.height - 24, centerY - 28))
            let clampedX = max(52, min(size.width - 52, centerX))
            return CGPoint(x: clampedX, y: clampedY)
        }
    }
}

private struct StageDividerHandleView: View {
    @ObservedObject var controller: StageController
    let divider: StageDividerHandle
    let canvasInnerSize: CGSize
    let previewGap: CGFloat

    @State private var isHovered = false

    private var isDragging: Bool {
        controller.activeDraggingDividerID == divider.id
    }

    var body: some View {
        let isVertical = divider.axis == .vertical
        let centerX = divider.pixelLine.midX
        let centerY = divider.pixelLine.midY
        let hitW = isVertical ? max(StageMetrics.dividerHitBand, divider.pixelLine.width) : max(24, divider.pixelLine.width)
        let hitH = isVertical ? max(24, divider.pixelLine.height) : max(StageMetrics.dividerHitBand, divider.pixelLine.height)

        let pillLength: CGFloat = {
            if isDragging { return StageMetrics.dividerPillLengthDrag }
            if isHovered { return StageMetrics.dividerPillLengthHover }
            return StageMetrics.dividerPillLengthIdle
        }()
        let pillThickness: CGFloat = (isDragging || isHovered)
            ? StageMetrics.dividerPillThicknessActive
            : StageMetrics.dividerPillThicknessIdle
        let maxSpan = isVertical ? max(16, hitH - 12) : max(16, hitW - 12)
        let clampedLength = min(pillLength, maxSpan)

        ZStack {
            // 透明宽敞命中热区
            Color.clear
                .frame(width: hitW, height: hitH)
                .contentShape(Rectangle())

            // 精致液态玻璃胶囊把手
            Capsule(style: .continuous)
                .fill(handleFillColor)
                .frame(
                    width: isVertical ? pillThickness : clampedLength,
                    height: isVertical ? clampedLength : pillThickness
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(handleBorderColor, lineWidth: 0.65)
                )
                .shadow(
                    color: handleShadowColor,
                    radius: isDragging ? 7 : 3,
                    y: isDragging ? 2 : 1
                )
                .animation(StageMetrics.hoverAnimation, value: isHovered)
                .animation(StageMetrics.hoverAnimation, value: isDragging)
        }
        .position(x: centerX, y: centerY)
        .stageCursor(isVertical ? .resizeLeftRight : .resizeUpDown, forceActive: isDragging)
        .onHover { hovering in
            isHovered = hovering
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named("stageCanvasInner"))
                .onChanged { value in
                    if controller.activeDraggingDividerID != divider.id {
                        controller.beginDividerDrag(divider.id)
                    }
                    let rawRatio = computeRawRatio(at: value.location)
                    let optionHeld = NSEvent.modifierFlags.contains(.option)
                    controller.updateDividerDrag(divider.id, rawRatio: rawRatio, optionHeld: optionHeld)
                }
                .onEnded { _ in
                    controller.endDividerDrag(divider.id)
                }
        )
    }

    private var handleFillColor: Color {
        if isDragging && controller.draggingDividerHitLimit {
            return StageColors.limitAmber
        }
        if isDragging {
            return Color.accentColor
        }
        return isHovered ? StageColors.dividerPillActive : StageColors.dividerPillIdle
    }

    private var handleBorderColor: Color {
        if isDragging && controller.draggingDividerHitLimit {
            return Color.white.opacity(0.65)
        }
        return StageColors.dividerPillBorder
    }

    private var handleShadowColor: Color {
        if isDragging && controller.draggingDividerHitLimit {
            return StageColors.limitAmber.opacity(0.45)
        }
        if isDragging {
            return Color.accentColor.opacity(0.45)
        }
        return Color.black.opacity(0.24)
    }

    /// 将画布坐标精确反解为当前 split 节点的父矩形 `rawRatio`（含 `previewGap` 居中修正，外圈 `outerInset = 0` 四边贴满）。
    private func computeRawRatio(at location: CGPoint) -> Double {
        let usableW = max(1, canvasInnerSize.width)
        let usableH = max(1, canvasInnerSize.height)
        let parent = divider.parentNormalizedRect

        switch divider.axis {
        case .vertical:
            let parentMin = parent.minX * usableW
            let parentSpan = max(1, parent.width * usableW)
            return Double((location.x - parentMin - previewGap * 0.5) / max(1, parentSpan - previewGap))
        case .horizontal:
            let parentMin = parent.minY * usableH
            let parentSpan = max(1, parent.height * usableH)
            return Double((location.y - parentMin - previewGap * 0.5) / max(1, parentSpan - previewGap))
        }
    }
}

private struct StageDividerReadoutPill: View {
    let text: String
    let hitLimit: Bool

    var body: some View {
        let shape = Capsule(style: .continuous)

        HStack(spacing: 4) {
            if hitLimit {
                Image(systemName: "arrow.left.and.right.to.line")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(StageColors.limitAmber)
            }
            Text(text)
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(hitLimit ? StageColors.limitAmber : StageColors.textPrimary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background {
            shape
                .fill(.regularMaterial)
                .overlay {
                    if hitLimit {
                        shape.fill(StageColors.limitAmber.opacity(0.14))
                    }
                }
        }
        .overlay(
            shape.strokeBorder(
                hitLimit ? StageColors.limitAmber : StageColors.hairline,
                lineWidth: 0.75
            )
        )
        .shadow(color: Color.black.opacity(0.16), radius: 5, x: 0, y: 2)
    }
}

// MARK: - 画布外框四边增通栏 / 通列覆盖层（悬停微胶囊 + 拖拽停靠预览带）

private struct StageCanvasOuterEdgeOverlay: View {
    @ObservedObject var controller: StageController
    let outerSize: CGSize
    let innerSize: CGSize
    let isDraggingDivider: Bool

    @State private var activeOuterEdges: Set<StageOuterEdge> = []

    private var canWrapAnyEdge: Bool {
        StageOuterEdge.allCases.contains(where: { controller.canWrapRoot(edge: $0) })
    }

    private var showTip: Bool {
        controller.showOuterEdgeTip
            && !isDraggingDivider
            && !controller.isCommittingFlyIn
            && activeOuterEdges.isEmpty
            && canWrapAnyEdge
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(StageOuterEdge.allCases, id: \.self) { edge in
                let isEnabled = !isDraggingDivider
                    && !controller.isCommittingFlyIn
                    && controller.canWrapRoot(edge: edge)

                StageOuterEdgeSensorView(
                    edge: edge,
                    outerSize: outerSize,
                    innerSize: innerSize,
                    bezel: StageMetrics.canvasBezelPadding,
                    isEnabled: isEnabled,
                    highlightForTip: showTip && edge == .bottom,
                    onActiveChanged: { active in
                        if active {
                            activeOuterEdges.insert(edge)
                        } else {
                            activeOuterEdges.remove(edge)
                        }
                    },
                    onWrap: {
                        withAnimation(StageMetrics.slideAnimation) {
                            _ = controller.wrapRoot(edge: edge)
                        }
                    },
                    onWrapAssignWindow: { wid in
                        withAnimation(StageMetrics.slideAnimation) {
                            _ = controller.wrapRoot(edge: edge, assigningWindow: wid)
                        }
                    },
                    onWrapMovingSlot: { sourceID in
                        withAnimation(StageMetrics.slideAnimation) {
                            controller.wrapRootMovingSlot(sourceID, to: edge)
                        }
                    }
                )
            }

            // 首次使用轻引导 Tip（画布底部内侧水平居中，不挡槽卡 App 图标与底栏）
            StageOuterEdgeOnboardingTip {
                withAnimation(StageMetrics.quickFade) {
                    controller.dismissOuterEdgeTip()
                }
            }
            .fixedSize()
            .scaleEffect(showTip ? 1.0 : 0.96)
            .opacity(showTip ? 1.0 : 0.0)
            .animation(StageMetrics.quickFade, value: showTip)
            .allowsHitTesting(showTip)
            .padding(.bottom, 22)
            .frame(width: outerSize.width, height: outerSize.height, alignment: .bottom)
        }
        .frame(width: outerSize.width, height: outerSize.height, alignment: .topLeading)
    }
}

private struct StageOuterEdgeSensorView: View {
    let edge: StageOuterEdge
    let outerSize: CGSize
    let innerSize: CGSize
    let bezel: CGFloat
    let isEnabled: Bool
    let highlightForTip: Bool
    let onActiveChanged: (Bool) -> Void
    let onWrap: () -> Void
    let onWrapAssignWindow: (CGWindowID) -> Void
    let onWrapMovingSlot: (UUID) -> Void

    @State private var isBandHovered = false
    @State private var isPillHovered = false
    @State private var isDropTargeted = false

    private var isHovered: Bool {
        isBandHovered || isPillHovered
    }

    private var showHoverCue: Bool {
        isEnabled && isHovered && !isDropTargeted
    }

    private var showDropPreview: Bool {
        isEnabled && isDropTargeted
    }

    private var showRestingHandle: Bool {
        isEnabled && !showHoverCue && !showDropPreview
    }

    private var isActive: Bool {
        showHoverCue || showDropPreview
    }

    private var isHorizontalBand: Bool {
        edge == .top || edge == .bottom
    }

    private var sensorSize: CGSize {
        switch edge {
        case .top, .bottom:
            return CGSize(width: min(innerSize.width * 0.62, 420), height: 18)
        case .left, .right:
            return CGSize(width: 18, height: min(innerSize.height * 0.56, 300))
        }
    }

    private var sensorCenter: CGPoint {
        switch edge {
        case .top:
            return CGPoint(x: outerSize.width * 0.5, y: 9)
        case .bottom:
            return CGPoint(x: outerSize.width * 0.5, y: outerSize.height - 9)
        case .left:
            return CGPoint(x: 9, y: outerSize.height * 0.5)
        case .right:
            return CGPoint(x: outerSize.width - 9, y: outerSize.height * 0.5)
        }
    }

    private var restingHandleSize: CGSize {
        isHorizontalBand ? CGSize(width: 28, height: 3.5) : CGSize(width: 3.5, height: 28)
    }

    private var restingHandleCenter: CGPoint {
        switch edge {
        case .top:
            return CGPoint(x: outerSize.width * 0.5, y: 4)
        case .bottom:
            return CGPoint(x: outerSize.width * 0.5, y: outerSize.height - 4)
        case .left:
            return CGPoint(x: 4, y: outerSize.height * 0.5)
        case .right:
            return CGPoint(x: outerSize.width - 4, y: outerSize.height * 0.5)
        }
    }

    private var restingHandleColor: Color {
        if highlightForTip && edge == .bottom {
            return Color.accentColor.opacity(0.60)
        }
        return StageColors.dividerPillIdle.opacity(0.45)
    }

    private var glowLineSize: CGSize {
        if isHorizontalBand {
            return CGSize(width: max(24, innerSize.width - 12), height: 2.5)
        } else {
            return CGSize(width: 2.5, height: max(24, innerSize.height - 12))
        }
    }

    private var glowLineCenter: CGPoint {
        switch edge {
        case .top:
            return CGPoint(x: bezel + innerSize.width * 0.5, y: bezel + 1.5)
        case .bottom:
            return CGPoint(x: bezel + innerSize.width * 0.5, y: bezel + innerSize.height - 1.5)
        case .left:
            return CGPoint(x: bezel + 1.5, y: bezel + innerSize.height * 0.5)
        case .right:
            return CGPoint(x: bezel + innerSize.width - 1.5, y: bezel + innerSize.height * 0.5)
        }
    }

    private var dropPreviewSize: CGSize {
        switch edge {
        case .top, .bottom:
            return CGSize(width: innerSize.width, height: max(36, innerSize.height * 0.26))
        case .left, .right:
            return CGSize(width: max(48, innerSize.width * 0.26), height: innerSize.height)
        }
    }

    private var dropPreviewCenter: CGPoint {
        let size = dropPreviewSize
        switch edge {
        case .top:
            return CGPoint(x: bezel + innerSize.width * 0.5, y: bezel + size.height * 0.5)
        case .bottom:
            return CGPoint(x: bezel + innerSize.width * 0.5, y: bezel + innerSize.height - size.height * 0.5)
        case .left:
            return CGPoint(x: bezel + size.width * 0.5, y: bezel + innerSize.height * 0.5)
        case .right:
            return CGPoint(x: bezel + innerSize.width - size.width * 0.5, y: bezel + innerSize.height * 0.5)
        }
    }

    private var actionPill: some View {
        StageOuterEdgeActionPill(
            title: edge.actionLabel,
            isHighlighted: isPillHovered,
            tooltip: edge.tooltip,
            onTap: {
                guard isEnabled else { return }
                onWrap()
            }
        )
        .fixedSize()
        .contentShape(Capsule(style: .continuous))
        .scaleEffect(showHoverCue ? 1.0 : 0.92)
        .opacity(showHoverCue ? 1.0 : 0.0)
        .onHover { hovering in
            guard isEnabled else {
                isPillHovered = false
                return
            }
            isPillHovered = hovering
        }
        .animation(StageMetrics.hoverAnimation, value: showHoverCue)
        .animation(StageMetrics.hoverAnimation, value: isPillHovered)
        .allowsHitTesting(showHoverCue)
    }

    var body: some View {
        let previewShape = RoundedRectangle(cornerRadius: StageMetrics.slotRadius, style: .continuous)
        let previewSize = dropPreviewSize

        ZStack(alignment: .topLeading) {
            // 0. 四边外框常驻极轻微柄（位于 8pt 玻璃外沿正中，悬停或拖拽时淡出让位）
            Capsule(style: .continuous)
                .fill(restingHandleColor)
                .frame(width: restingHandleSize.width, height: restingHandleSize.height)
                .opacity(showRestingHandle ? 1.0 : 0.0)
                .animation(StageMetrics.hoverAnimation, value: showRestingHandle)
                .animation(StageMetrics.quickFade, value: highlightForTip)
                .allowsHitTesting(false)
                .position(x: restingHandleCenter.x, y: restingHandleCenter.y)

            // 1. 纯悬停内沿 2.5pt 蓝色指示光带（传达作用范围为整张画布）
            Capsule(style: .continuous)
                .fill(Color.accentColor.opacity(0.85))
                .frame(width: glowLineSize.width, height: glowLineSize.height)
                .shadow(color: Color.accentColor.opacity(0.36), radius: 3, x: 0, y: 0)
                .opacity(showHoverCue ? 1.0 : 0.0)
                .animation(StageMetrics.hoverAnimation, value: showHoverCue)
                .allowsHitTesting(false)
                .position(x: glowLineCenter.x, y: glowLineCenter.y)

            // 2. 拖拽悬停整边通栏 / 通列停靠预览带（占内井 26%）
            ZStack {
                previewShape
                    .fill(Color.accentColor.opacity(0.16))
                previewShape
                    .strokeBorder(Color.accentColor.opacity(0.82), lineWidth: 1.5)
                StageOuterEdgeDropLabelPill(title: edge.dropLabel)
                    .fixedSize()
            }
            .frame(width: previewSize.width, height: previewSize.height)
            .scaleEffect(showDropPreview ? 1.0 : 0.985)
            .opacity(showDropPreview ? 1.0 : 0.0)
            .animation(StageMetrics.hoverAnimation, value: showDropPreview)
            .allowsHitTesting(false)
            .position(x: dropPreviewCenter.x, y: dropPreviewCenter.y)

            // 3. 外沿隐形感应带（严守 outerSize 内 0…18pt，不探出画布外框）
            Color.clear
                .frame(width: sensorSize.width, height: sensorSize.height)
                .contentShape(Rectangle())
                .onHover { hovering in
                    guard isEnabled else {
                        isBandHovered = false
                        return
                    }
                    isBandHovered = hovering
                }
                .onTapGesture {
                    guard isEnabled else { return }
                    onWrap()
                }
                .onDrop(of: [.plainText], isTargeted: $isDropTargeted) { providers in
                    handleDrop(providers)
                }
                .help(edge.tooltip)
                .allowsHitTesting(isEnabled)
                .position(x: sensorCenter.x, y: sensorCenter.y)

            // 4. 悬停轻玻璃动作胶囊（完全内收在 outerSize 内，与感应带重叠 6–8pt 零闪烁）
            if isHorizontalBand {
                actionPill
                    .position(
                        x: outerSize.width * 0.5,
                        y: edge == .top ? 22 : outerSize.height - 22
                    )
            } else {
                actionPill
                    .padding(edge == .left ? .leading : .trailing, 12)
                    .frame(
                        maxWidth: .infinity,
                        maxHeight: .infinity,
                        alignment: edge == .left ? .leading : .trailing
                    )
            }
        }
        .frame(width: outerSize.width, height: outerSize.height, alignment: .topLeading)
        .onChange(of: isActive) { _, active in
            onActiveChanged(active)
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled {
                isBandHovered = false
                isPillHovered = false
                isDropTargeted = false
            }
        }
        .onDisappear {
            onActiveChanged(false)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard isEnabled,
              providers.contains(where: { $0.canLoadObject(ofClass: NSString.self) }) else {
            return false
        }
        StageDragPayload.load(from: providers) { decoded in
            guard let decoded else { return }
            switch decoded {
            case let .window(wid):
                onWrapAssignWindow(wid)
            case let .slot(sourceID):
                onWrapMovingSlot(sourceID)
            }
        }
        return true
    }
}

private struct StageOuterEdgeOnboardingTip: View {
    let onDismiss: () -> Void

    var body: some View {
        let shape = Capsule(style: .continuous)

        HStack(spacing: 8) {
            Image(systemName: "plus.rectangle.on.rectangle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            Text("悬停画布四边或拖入窗口，可为整张布局加通栏 / 通列")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(StageColors.textPrimary)
                .lineLimit(1)

            Button(action: onDismiss) {
                Text("知道了")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .frame(height: 20)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.accentColor.opacity(0.12))
                    )
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 12)
        .padding(.trailing, 5)
        .frame(height: 30)
        .background(shape.fill(.regularMaterial))
        .overlay(shape.strokeBorder(StageColors.hairline, lineWidth: 0.5))
        .shadow(color: Color.black.opacity(0.16), radius: 6, x: 0, y: 2)
    }
}

private struct StageOuterEdgeActionPill: View {
    let title: String
    let isHighlighted: Bool
    let tooltip: String
    let onTap: () -> Void

    var body: some View {
        let shape = Capsule(style: .continuous)

        Button(action: onTap) {
            HStack(spacing: 4) {
                Image(systemName: "plus")
                    .font(.system(size: 9.5, weight: .bold))
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isHighlighted ? Color.accentColor : StageColors.textPrimary)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background {
                shape
                    .fill(.regularMaterial)
                    .overlay {
                        if isHighlighted {
                            shape.fill(Color.accentColor.opacity(0.10))
                        }
                    }
            }
            .overlay(
                shape.strokeBorder(
                    isHighlighted ? Color.accentColor.opacity(0.62) : StageColors.hairline,
                    lineWidth: 0.5
                )
            )
            .shadow(color: Color.black.opacity(0.16), radius: 5, x: 0, y: 2)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(tooltip)
    }
}

private struct StageOuterEdgeDropLabelPill: View {
    let title: String

    var body: some View {
        let shape = Capsule(style: .continuous)

        HStack(spacing: 4) {
            Image(systemName: "plus")
                .font(.system(size: 9.5, weight: .bold))
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 11)
        .frame(height: 26)
        .background {
            shape
                .fill(.regularMaterial)
                .overlay(shape.fill(Color.accentColor.opacity(0.10)))
        }
        .overlay(
            shape.strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.14), radius: 4, x: 0, y: 1.5)
    }
}

private extension StageOuterEdge {
    var actionLabel: String {
        switch self {
        case .top: return "顶部通栏"
        case .bottom: return "底部通栏"
        case .left: return "左侧通列"
        case .right: return "右侧通列"
        }
    }

    var dropLabel: String {
        switch self {
        case .top: return "松手放入顶部通栏"
        case .bottom: return "松手放入底部通栏"
        case .left: return "松手放入左侧通列"
        case .right: return "松手放入右侧通列"
        }
    }

    var tooltip: String {
        switch self {
        case .top: return "在整张布局顶部新增一通栏（或直接拖窗口卡片至此）"
        case .bottom: return "在整张布局底部新增一通栏（⇧H，或直接拖窗口卡片至此）"
        case .left: return "在整张布局左侧新增一通列（或直接拖窗口卡片至此）"
        case .right: return "在整张布局右侧新增一通列（⇧V，或直接拖窗口卡片至此）"
        }
    }
}
