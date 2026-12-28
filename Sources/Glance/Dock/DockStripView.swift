import AppKit
import GlanceCore
import SwiftUI

/// Dock 条带主视图（支持 `bottom` 横向与 `left` / `right` 纵向自适应布局）。
struct DockStripView: View {
    @ObservedObject var controller: DockController

    private var m: DockMetrics { controller.metrics }
    private var isVertical: Bool { controller.position.isVertical }

    /// 包络窗框下玻璃壳贴哪条边。
    ///
    /// 增删动效期间窗框被撑成「新旧目标的外包络」（比内容大），靠这条对齐保证玻璃壳
    /// **贴死屏边、0 漂移**；平日窗框恰好等于 内容 + 2×pad，对齐值不影响任何像素 ✓
    private var stripAlignment: Alignment {
        switch controller.position {
        case .bottom: return .bottom
        case .left: return .leading
        case .right: return .trailing
        }
    }

    var body: some View {
        let stripSize = controller.stripContentSize
        let corner = m.rPanel

        RingGlassSurface(
            cornerRadius: corner,
            size: stripSize,
            epoch: controller.glassEpoch
        ) {
            stripContent
        }
        .overlay {
            launchNameTooltipOverlay(stripSize: stripSize)
        }
        .padding(m.shadowPadStrip)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: stripAlignment)
        .focusEffectDisabled(true)
    }

    // MARK: - 主条带内容

    @ViewBuilder
    private var stripContent: some View {
        let reducedMotion = MotionPolicy.reduced
        if isVertical {
            VStack(spacing: 0) {
                itemsStrip
                    .frame(maxHeight: .infinity, alignment: .center)
                    .modifier(DockSegmentFlipEffect(
                        angle: controller.segmentFlipAngle,
                        isVertical: true,
                        reduced: reducedMotion
                    ))
                if controller.showsTailToggleButton || controller.showsTrashButton {
                    tailToolsSection
                }
            }
            .padding(.vertical, m.rowPadX)
            .padding(.horizontal, m.rowPadY)
        } else {
            HStack(spacing: 0) {
                itemsStrip
                    .frame(maxWidth: .infinity, alignment: .center)
                    .modifier(DockSegmentFlipEffect(
                        angle: controller.segmentFlipAngle,
                        isVertical: false,
                        reduced: reducedMotion
                    ))
                if controller.showsTailToggleButton || controller.showsTrashButton {
                    tailToolsSection
                }
            }
            .padding(.horizontal, m.rowPadX)
            .padding(.vertical, m.rowPadY)
        }
    }

    @ViewBuilder
    private var itemsStrip: some View {
        if controller.showingLaunchSegment {
            launchItemsStrip
        } else {
            runningItemsStrip
        }
    }

    @ViewBuilder
    private var runningItemsStrip: some View {
        if controller.runningSlots.isEmpty {
            emptyStateLabel("无本屏窗口")
        } else {
            // ★ 渲染**槽位表**而不是 `groups`：退出的 App 还要在原槽位收拢一下才消失。
            //   动效全程参数驱动（`progress` 0…1）—— 不用 `.transition`：系统开着「减弱动态效果」时
            //   SwiftUI 会把过渡直接吞掉，而 App 自己放行的弹簧（MotionPolicy）管得住参数动画 ✓
            let cells = ForEach(controller.runningSlots) { slot in
                let p = min(max(slot.progress, 0), 1)
                let iconScale = 0.22 + 0.78 * p
                let drop = (1 - p) * 10
                let dropX: CGFloat = controller.position == .left
                    ? -drop
                    : (controller.position == .right ? drop : 0)
                let dropY: CGFloat = controller.position == .bottom ? drop : 0

                let bundleID = slot.group.bundleID
                let isHiddenForHandoff = (bundleID != nil && bundleID == controller.handoffHiddenBundleID)
                let activePID = controller.contextMenuRunningPID ?? controller.appDropRunningPID ?? controller.hoveredAppPID
                let isDropTarget = !slot.isExiting && controller.appDropRunningPID == slot.pid
                DockRunningIconCell(
                    group: slot.group,
                    position: controller.position,
                    metrics: m,
                    selected: !slot.isExiting && activePID == slot.pid,
                    // ★★ 2026-11-25 根因 C:后台图标落账的"令牌"。
                    //   本格子是纯值参数子视图 ⇒ 不递这个会变的值,SwiftUI 就会跳过 `body`,
                    //   真 logo 落了账也画不上屏,只能等 hover / 重开程序坞才变出来 ✗
                    iconRevision: controller.iconRevision,
                    attention: bundleID.flatMap { controller.attentionByBundleID[$0] },
                    badgeLabel: bundleID.flatMap { controller.badgesByBundleID[$0] },
                    isDropTarget: isDropTarget
                )
                // 占位随 `progress` 伸缩：玻璃壳同时长缩，两边的总宽始终对得上 ✓
                .frame(
                    width: isVertical ? m.icon : m.pitch * slot.progress,
                    height: isVertical ? m.pitch * slot.progress : m.icon
                )
                // ⚠️ 命中区必须在 `.scaleEffect` / `.offset` **之前**装配：
                //   否则命中矩形会跟着收缩中的图标变小、变偏，动画期间点哪都点不中 ✗
                .contentShape(Rectangle())
                .onTapGesture {
                    // 只认 PID：动画期间同一个下标可能对应幽灵槽 / 新 App，按下标点会点错 ✗
                    controller.confirmApp(pid: slot.pid)
                }
                .allowsHitTesting(!slot.isExiting)
                .help(slot.group.appName)
                .scaleEffect(iconScale)
                .offset(x: dropX, y: dropY)
                .opacity(isHiddenForHandoff ? 0 : Double(p))
            }

            axisStack(cells)
                .background(alignment: .topLeading) {
                    runningPuck
                }
        }
    }

    @ViewBuilder
    private var launchItemsStrip: some View {
        if controller.launchables.isEmpty {
            emptyStateLabel("无后台或未启动")
        } else {
            let activeLaunchIndex = controller.contextMenuLaunchID.flatMap { id in
                controller.launchables.firstIndex { $0.id == id }
            } ?? controller.appDropLaunchID.flatMap { id in
                controller.launchables.firstIndex { $0.id == id }
            } ?? controller.hoveredLaunchIndex
            let cells = ForEach(Array(controller.launchables.enumerated()), id: \.element.id) { index, app in
                let showLeadingSeparator = index > 0
                    && !app.isWindowlessRunning
                    && controller.launchables[index - 1].isWindowlessRunning
                DockLaunchIconCell(
                    app: app,
                    position: controller.position,
                    metrics: m,
                    hovered: activeLaunchIndex == index,
                    showLeadingSeparator: showLeadingSeparator,
                    isDropTarget: controller.appDropLaunchID == app.id
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    controller.launchApp(app)
                }
                .help(app.isWindowlessRunning ? "\(app.name) · 后台无窗" : app.name)
            }

            axisStack(cells)
                .background(alignment: .topLeading) {
                    launchPuck
                }
        }
    }

    @ViewBuilder
    private func axisStack<Content: View>(_ content: Content) -> some View {
        if isVertical {
            VStack(spacing: 0) {
                content
            }
            .padding(.vertical, -m.iconGap / 2)
        } else {
            HStack(spacing: 0) {
                content
            }
            .padding(.horizontal, -m.iconGap / 2)
        }
    }

    @ViewBuilder
    private func emptyStateLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: max(11, 12 * m.scale), weight: .medium))
            .foregroundStyle(PanelColors.txt2)
            .lineLimit(1)
            .frame(
                width: isVertical ? m.icon : m.emptyStripBodySpan,
                height: isVertical ? m.emptyStripBodySpan : m.icon
            )
    }

    // MARK: - 滑动托底

    private var runningPuck: some View {
        let slots = controller.runningSlots
        let targetPID = controller.contextMenuRunningPID ?? controller.appDropRunningPID ?? controller.hoveredAppPID
        let hoveredIdx = slots.firstIndex { !$0.isExiting && $0.pid == targetPID }
        // 偏移量 = 前面每一格**当前**占位的累加（不是下标 × pitch）：
        // 左侧有 App 正在退出、槽位正在收拢时，右侧选中的托底会跟着一起滑过去；
        // 无悬停时传 `nil`（绝不归零到第 0 格），避免下次悬停时从第一个 App 横穿飞过来 ✓
        let targetOffset: CGFloat? = hoveredIdx.map { idx in
            slots.prefix(idx).reduce(CGFloat.zero) { $0 + $1.progress } * m.pitch
        }

        return DockPuck(
            style: .running,
            position: controller.position,
            metrics: m,
            targetOffsetAlongAxis: targetOffset
        )
        .allowsHitTesting(false)
    }

    private var launchPuck: some View {
        let hoveredIdx = controller.contextMenuLaunchID.flatMap { id in
            controller.launchables.firstIndex { $0.id == id }
        } ?? controller.appDropLaunchID.flatMap { id in
            controller.launchables.firstIndex { $0.id == id }
        } ?? controller.hoveredLaunchIndex
        let targetOffset: CGFloat? = if let idx = hoveredIdx, !controller.launchables.isEmpty {
            CGFloat(idx) * m.pitch
        } else {
            nil
        }
        let isHoveringWindowless: Bool = if let idx = hoveredIdx, controller.launchables.indices.contains(idx) {
            controller.launchables[idx].isWindowlessRunning
        } else {
            false
        }
        return DockPuck(
            style: isHoveringWindowless ? .running : .launch,
            position: controller.position,
            metrics: m,
            targetOffsetAlongAxis: targetOffset
        )
        .allowsHitTesting(false)
    }

    // MARK: - 环尾工具区（分隔线 + 可选 2×2 入口 + 可选废纸篓，不随段切换翻牌）

    @ViewBuilder
    private var tailToolsSection: some View {
        let divider = Rectangle()
            .fill(PanelColors.entrySeparator)
            .frame(
                width: isVertical ? m.toggleDividerLength : m.toggleDividerThickness,
                height: isVertical ? m.toggleDividerThickness : m.toggleDividerLength
            )

        let trashTile = DockTrashTile(
            trashService: controller.trashService,
            tileSize: m.trashTileSize(for: controller.position),
            hovered: controller.hoveredTrash,
            dropAction: controller.trashDropAction
        )

        if isVertical {
            VStack(spacing: 0) {
                divider
                    .padding(.bottom, m.toggleGap)
                if controller.showsTailToggleButton {
                    tailToggleButton
                    if controller.showsTrashButton {
                        Color.clear.frame(width: 0, height: m.tailItemGap)
                    }
                }
                if controller.showsTrashButton {
                    trashTile
                }
            }
            .padding(.top, m.toggleGap)
            .frame(width: m.icon)
        } else {
            HStack(spacing: 0) {
                divider
                    .padding(.trailing, m.toggleGap)
                if controller.showsTailToggleButton {
                    tailToggleButton
                    if controller.showsTrashButton {
                        Color.clear.frame(width: m.tailItemGap, height: 0)
                    }
                }
                if controller.showsTrashButton {
                    trashTile
                }
            }
            .padding(.leading, m.toggleGap)
            .frame(height: m.icon)
        }
    }

    @ViewBuilder
    private var tailToggleButton: some View {
        let windowlessCount = controller.launchables.filter(\.isWindowlessRunning).count
        let hint: String = {
            if controller.segmentFlipTarget {
                return "返回正在运行的应用"
            }
            if windowlessCount > 0 {
                return "查看后台无窗应用（\(windowlessCount)）与未启动的常用应用"
            }
            return "查看未启动的常用应用"
        }()

        Button(action: { controller.toggleLaunchSegment() }) {
            DockLauncherFolderTile(
                size: m.toggleButtonSize,
                showingLaunchSegment: controller.segmentFlipTarget,
                hovered: controller.hoveredTailToggle || controller.isDragHoveringTailToggle,
                previewApps: Array(controller.launchables.prefix(4)),
                windowlessCount: windowlessCount,
                isSpringLoadActive: controller.isDragHoveringTailToggle
            )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled(true)
        .help(hint)
    }

    // MARK: - 未启动段 App 名称、拖放反馈与废纸篓提示胶囊

    private func tooltipCapsule(_ text: String, maxWidth: CGFloat) -> some View {
        DockTooltipCapsule(
            text: text,
            fontSize: max(11, 12 * m.scale),
            maxWidth: maxWidth
        )
    }

    @ViewBuilder
    private func launchNameTooltipOverlay(stripSize: CGSize) -> some View {
        if controller.showsTrashButton,
           (controller.hoveredTrash || controller.trashDropAction != .none || controller.trashDropFeedbackMessage != nil) {
            let centerAlongAxis = controller.trashCenterAlongAxis(in: stripSize)
            positionTooltip(
                DockTrashTooltipPill(
                    trashService: controller.trashService,
                    dropAction: controller.trashDropAction,
                    feedbackMessage: controller.trashDropFeedbackMessage,
                    fontSize: max(11, 12 * m.scale),
                    maxWidth: isVertical ? 94 : 220,
                    isVertical: isVertical
                ),
                centerAlongAxis: centerAlongAxis,
                stripSize: stripSize
            )
        } else if let drop = controller.activeAppDrop,
                  let text = DockAppFileDropPolicy.tooltipText(
                      appName: drop.appName,
                      decision: drop.decision,
                      compact: isVertical
                  ),
                  let center = controller.appDropCenterAlongAxis(in: stripSize) {
            positionTooltip(
                tooltipCapsule(text, maxWidth: isVertical ? 94 : 240),
                centerAlongAxis: center,
                stripSize: stripSize
            )
        } else if controller.isDragHoveringTailToggle && controller.showsTailToggleButton {
            let text = DockAppFileDropPolicy.springLoadTooltipText(
                showingLaunchSegment: controller.showingLaunchSegment,
                compact: isVertical
            )
            positionTooltip(
                tooltipCapsule(text, maxWidth: isVertical ? 94 : 220),
                centerAlongAxis: controller.tailToggleCenterAlongAxis(in: stripSize),
                stripSize: stripSize
            )
        } else if controller.showingLaunchSegment,
                  let idx = controller.hoveredLaunchIndex,
                  controller.launchables.indices.contains(idx) {
            let app = controller.launchables[idx]
            let centerAlongAxis = m.rowPadX + CGFloat(idx) * m.pitch + m.icon / 2
            let text = app.isWindowlessRunning ? "\(app.name) · 后台无窗" : app.name
            positionTooltip(
                tooltipCapsule(text, maxWidth: isVertical ? 94 : 180),
                centerAlongAxis: centerAlongAxis,
                stripSize: stripSize
            )
        }
    }

    @ViewBuilder
    private func positionTooltip<V: View>(_ pill: V, centerAlongAxis: CGFloat, stripSize: CGSize) -> some View {
        switch controller.position {
        case .bottom:
            pill
                .position(x: centerAlongAxis, y: -18)
        case .left:
            pill
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .offset(x: stripSize.width + 10, y: centerAlongAxis - stripSize.height / 2)
        case .right:
            pill
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .offset(x: -(stripSize.width + 10), y: centerAlongAxis - stripSize.height / 2)
        }
    }
}

// MARK: - 图标单元格

private struct DockRunningIconCell: View {
    let group: AppGroup
    let position: DockPosition
    let metrics: DockMetrics
    let selected: Bool
    /// **图标版本号**(2026-11-25 根因 C):本身不被读,只用来保证"后台图标落账"以后
    /// 这个纯值参数子视图真的重算一次 `body`(否则会死死卡着占位白纸 ✓)
    let iconRevision: Int
    let attention: DockAppAttention?
    let badgeLabel: String?
    var isDropTarget: Bool = false

    /// 与启动环 `PanelView` 对齐的计数点脉冲（选中瞬间弹到 1.35 再回弹）与发牌动效（窗数变更逐个弹出）
    @State private var pop = false
    @State private var dealing = false

    private func popOnce() {
        pop = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { pop = false }
    }

    var body: some View {
        let art = IconProvider.art(for: group.pid, bundleID: group.bundleID)
        let isLaunching = (attention?.kind == .launching)
        let hasAttentionHold = (attention?.kind == .attention)
        let isAnimatingAttention = isLaunching || (attention?.kind == .attention && attention?.phase == .pulsing)
        let tintNS: NSColor? = (isAnimatingAttention || hasAttentionHold || isDropTarget)
            ? IconTint.color(for: art.image, key: IconTint.key(bundleID: group.bundleID, pid: group.pid))
            : nil
        let attentionColor = Color(nsColor: tintNS ?? NSColor(srgbRed: 0.50, green: 0.80, blue: 1.0, alpha: 1))
        let dropGlowColor = tintNS.map(Color.init(nsColor:)) ?? Color.white

        if isAnimatingAttention {
            TimelineView(.animation(minimumInterval: 1.0 / 120.0)) { context in
                let elapsed = max(0, context.date.timeIntervalSinceReferenceDate - (attention?.startedAt ?? 0))
                let sample = DockLaunchMotion.sample(
                    elapsed: elapsed,
                    maxCycles: isLaunching ? nil : 2
                )
                renderCell(
                    sample: sample,
                    art: art,
                    attentionColor: attentionColor,
                    dropGlowColor: dropGlowColor,
                    isLaunching: isLaunching,
                    hasAttentionHold: hasAttentionHold,
                    isAnimatingAttention: true
                )
            }
        } else {
            // 空闲/静驻态严禁挂载 `TimelineView`，保持常驻与空闲 Dock 严格 0Hz 开销
            renderCell(
                sample: .rest,
                art: art,
                attentionColor: attentionColor,
                dropGlowColor: dropGlowColor,
                isLaunching: false,
                hasAttentionHold: hasAttentionHold,
                isAnimatingAttention: false
            )
        }
    }

    @ViewBuilder
    private func renderCell(
        sample: DockLaunchMotion.Sample,
        art: IconProvider.Art,
        attentionColor: Color,
        dropGlowColor: Color,
        isLaunching: Bool,
        hasAttentionHold: Bool,
        isAnimatingAttention: Bool
    ) -> some View {
        let baseLift: CGFloat = isDropTarget
            ? metrics.iconLift * 1.15
            : (selected ? metrics.iconLift : 0)
        let inStripHop = metrics.icon * 0.18
        let hopShift = CGFloat(sample.hop) * inStripHop * (selected ? 0.22 : 1.0)
        let totalShift = baseLift + hopShift
        let liftX: CGFloat = position == .left ? totalShift : (position == .right ? -totalShift : 0)
        let liftY: CGFloat = position == .bottom ? -totalShift : 0

        let dotAlignment: Alignment = {
            switch position {
            case .bottom: return .bottom
            case .left: return .leading
            case .right: return .trailing
            }
        }()

        let drawSide = metrics.icon * art.fill
        let squircleRadius = metrics.icon * 0.225
        let dropScale = min(metrics.iconScale * 1.05, 1.16)
        let scaleX: CGFloat = isDropTarget
            ? dropScale
            : (selected
                ? metrics.iconScale
                : (isAnimatingAttention
                    ? (position.isVertical ? CGFloat(sample.normalScale) : CGFloat(sample.tangentScale))
                    : 1.0))
        let scaleY: CGFloat = isDropTarget
            ? dropScale
            : (selected
                ? metrics.iconScale
                : (isAnimatingAttention
                    ? (position.isVertical ? CGFloat(sample.tangentScale) : CGFloat(sample.normalScale))
                    : 1.0))

        Image(nsImage: art.image)
            .renderingMode(.original)
            .resizable()
            .interpolation(.high)
            .antialiased(true)
            .aspectRatio(contentMode: .fit)
            .frame(width: drawSide, height: drawSide)
            // ⚠️ 关键：先收回到 `metrics.icon` 逻辑格框，再挂 `.overlay(alignment: dotAlignment) { windowDots }`，
            // 否则 `drawSide > metrics.icon` 会把计数点锚点推到舌头滑块外缘！
            .frame(width: metrics.icon, height: metrics.icon)
            .background {
                ZStack {
                    if isAnimatingAttention {
                        stripRippleRing(
                            progress: sample.ripple1Progress,
                            opacity: sample.ripple1Opacity,
                            color: attentionColor,
                            side: metrics.icon,
                            radius: squircleRadius
                        )
                        stripRippleRing(
                            progress: sample.ripple2Progress,
                            opacity: sample.ripple2Opacity,
                            color: attentionColor,
                            side: metrics.icon,
                            radius: squircleRadius
                        )
                    }
                    if isDropTarget {
                        // 无硬边框：用图标自身提纯主色在底层投出柔和光学晕染，融入液态玻璃托底
                        RoundedRectangle(cornerRadius: squircleRadius, style: .continuous)
                            .fill(dropGlowColor.opacity(0.42))
                            .frame(width: metrics.icon * 0.92, height: metrics.icon * 0.92)
                            .blur(radius: max(8, metrics.icon * 0.18))
                            .transition(.opacity)
                            .allowsHitTesting(false)
                    }
                }
            }
            // 与主面板一致：不在正常图标本体叠加选中提亮/未选压暗滤镜，保持原生清晰色彩与丝滑上浮
            .scaleEffect(x: scaleX, y: scaleY)
            .offset(x: liftX, y: liftY)
            .elevation(.icon, active: selected || isDropTarget)
            .overlay(alignment: dotAlignment) {
                windowDots(accentColor: (hasAttentionHold || isLaunching) ? attentionColor : nil)
            }
            .contentShape(Rectangle())
            .animation(MotionPolicy.animation(PanelMotion.select), value: selected)
            .animation(MotionPolicy.animation(PanelMotion.select), value: isDropTarget)
    }

    @ViewBuilder
    private func stripRippleRing(
        progress: Double,
        opacity: Double,
        color: Color,
        side: CGFloat,
        radius: CGFloat
    ) -> some View {
        if opacity > 0.005 {
            let p = CGFloat(min(max(progress, 0), 1))
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            shape
                .strokeBorder(color.opacity(0.76), lineWidth: max(2.0 - 1.2 * p, 0.7))
                .background(shape.fill(color.opacity(0.14 * Double(1 - p))))
                .frame(width: side, height: side)
                .scaleEffect(0.94 + 0.48 * p)
                .opacity(opacity * 0.88)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func windowDots(accentColor: Color?) -> some View {
        let activeCount = group.windows.filter { !$0.isMinimized }.count
        let minimizedCount = group.windows.count - activeCount
        if activeCount + minimizedCount > 0 || accentColor != nil {
            let items = DockWindowDotsLayout.marks(
                activeCount: max(activeCount, (activeCount + minimizedCount == 0 && accentColor != nil) ? 1 : 0),
                minimizedCount: minimizedCount,
                available: metrics.icon,
                metrics: metrics.tally
            )
            let isSide = position.isVertical
            // 物理 90° 对称：
            // · bottom：图标上浮，计数点水平排布在底部滑块舌头内；
            // · left  ：图标右浮，计数点竖直排布在左侧（靠屏边）滑块舌头内；
            // · right ：图标左浮，计数点竖直排布在右侧（靠屏边）滑块舌头内。
            let edgeShift = metrics.dotBottom - (selected ? metrics.dotLift : 0)
            let dotOffsetX: CGFloat = {
                switch position {
                case .bottom: return 0
                case .left: return -edgeShift
                case .right: return edgeShift
                }
            }()
            let dotOffsetY: CGFloat = position == .bottom ? edgeShift : 0

            let dotFill = accentColor ?? PanelColors.dot
            let marksContent = ForEach(Array(items.entries.enumerated()), id: \.offset) { idx, entry in
                Group {
                    switch entry.mark {
                    case .dot:
                        if entry.minimized {
                            Circle()
                                .strokeBorder(dotFill.opacity(0.75), lineWidth: 1)
                                .frame(width: items.sizes.dot, height: items.sizes.dot)
                        } else {
                            Circle()
                                .fill(dotFill)
                                .frame(width: items.sizes.dot, height: items.sizes.dot)
                                .shadow(color: accentColor?.opacity(0.70) ?? .clear, radius: accentColor == nil ? 0 : 3)
                        }
                    case .dash:
                        let dashW = isSide ? (metrics.dashHeight * items.sizes.scale) : items.sizes.dashWidth
                        let dashH = isSide ? items.sizes.dashWidth : (metrics.dashHeight * items.sizes.scale)
                        if entry.minimized {
                            Capsule()
                                .strokeBorder(dotFill.opacity(0.75), lineWidth: 1)
                                .frame(width: dashW, height: dashH)
                        } else {
                            Capsule()
                                .fill(dotFill)
                                .frame(width: dashW, height: dashH)
                                .shadow(color: accentColor?.opacity(0.70) ?? .clear, radius: accentColor == nil ? 0 : 3)
                        }
                    }
                }
                .scaleEffect(dealing ? 0.01 : 1)
                .opacity(dealing ? 0 : 1)
                .animation(
                    dealing ? nil : .timingCurve(0.3, 0.9, 0.35, 1.2, duration: 0.18).delay(Double(idx) * 0.036),
                    value: dealing
                )
            }

            Group {
                if isSide {
                    VStack(spacing: items.sizes.gap) { marksContent }
                } else {
                    HStack(spacing: items.sizes.gap) { marksContent }
                }
            }
            .opacity(0.85)
            // 与启动环一致的选中脉冲（只动 scale，不偏位置）
            .scaleEffect(pop ? 1.35 : 1)
            .animation(
                pop
                    ? MotionPolicy.animation(.spring(response: 0.14, dampingFraction: 0.55))
                    : MotionPolicy.animation(.spring(response: 0.30, dampingFraction: 0.45)),
                value: pop
            )
            .offset(x: dotOffsetX, y: dotOffsetY)
            .animation(MotionPolicy.animation(PanelMotion.select), value: selected)
            .onChange(of: selected) { _, isSelected in
                guard isSelected else { return }
                popOnce()
            }
            .onAppear {
                guard selected else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
                    if selected { popOnce() }
                }
            }
            .onChange(of: group.windows.count) { _, _ in
                dealing = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { dealing = false }
            }
        }
    }
}

/// 未启动 / 第二段图标格：与 Cmd+Tab 未启动环（`PanelView.launchRingCell`）保持 100% 同款视觉语义 ——
/// 后台无窗运行应用保持 100% 满彩并在外缘绘制空心运行微环；未启动应用呈休眠态（降饱和 0.38、压暗 -0.07），
/// 悬停唤醒回满彩并上浮放大。紧跟无窗应用之后的首个未启动应用前绘制零布局尺寸发丝分隔线。
private struct DockLaunchIconCell: View {
    let app: DockAppsProvider.LaunchableApp
    let position: DockPosition
    let metrics: DockMetrics
    let hovered: Bool
    let showLeadingSeparator: Bool
    var isDropTarget: Bool = false

    var body: some View {
        let isVertical = position.isVertical
        let isWindowless = app.isWindowlessRunning
        let liftAmount: CGFloat = isDropTarget
            ? metrics.iconLift * 1.15
            : (hovered ? metrics.iconLift : 0)
        let liftX: CGFloat = position == .left ? liftAmount : (position == .right ? -liftAmount : 0)
        let liftY: CGFloat = position == .bottom ? -liftAmount : 0
        let drawSide = metrics.icon * app.fill

        let dotAlignment: Alignment = {
            switch position {
            case .bottom: return .bottom
            case .left: return .leading
            case .right: return .trailing
            }
        }()

        let ringSize = metrics.icon < 32 ? max(metrics.dot * 1.35, 3.8) : max(metrics.dot * 1.35, 5.5)
        // 蓝环以图标边缘到 Dock 外壳留白（rowPadY）的 0.46 处光学居中：
        // 既脱离图标投影留出清爽呼吸感，又保持明确归属不漂向壳边（.overlay 锚在内缘需补半个环径）。
        let ringBaseShift = metrics.rowPadY * 0.46 + ringSize * 0.5
        let edgeShift = ringBaseShift - (hovered ? metrics.dotLift : 0)
        let ringOffsetX: CGFloat = {
            switch position {
            case .bottom: return 0
            case .left: return -edgeShift
            case .right: return edgeShift
            }
        }()
        let ringOffsetY: CGFloat = position == .bottom ? edgeShift : 0

        let squircleRadius = metrics.icon * 0.225
        let dropGlowColor: Color = {
            guard isDropTarget else { return .clear }
            let tintKey = app.bundleID.map { IconTint.key(bundleID: $0, pid: app.runningPID) }
                ?? IconTint.launchKey(id: app.id)
            return IconTint.color(for: app.icon, key: tintKey).map(Color.init(nsColor:)) ?? .white
        }()
        let iconScale: CGFloat = isDropTarget
            ? min(metrics.iconScale * 1.05, 1.16)
            : (hovered ? metrics.iconScale : 1)

        Image(nsImage: app.icon)
            .renderingMode(.original)
            .resizable()
            .interpolation(.high)
            .antialiased(true)
            .aspectRatio(contentMode: .fit)
            .frame(width: drawSide, height: drawSide)
            .frame(width: metrics.icon, height: metrics.icon)
            .background {
                if isDropTarget {
                    RoundedRectangle(cornerRadius: squircleRadius, style: .continuous)
                        .fill(dropGlowColor.opacity(0.42))
                        .frame(width: metrics.icon * 0.92, height: metrics.icon * 0.92)
                        .blur(radius: max(8, metrics.icon * 0.18))
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .saturation((isWindowless || hovered || isDropTarget) ? 1.0 : 0.38)
            .brightness((isWindowless || hovered || isDropTarget) ? 0 : -0.07)
            .scaleEffect(iconScale)
            .offset(x: liftX, y: liftY)
            .elevation(.icon, active: hovered || isDropTarget)
            .overlay(alignment: dotAlignment) {
                if isWindowless {
                    Circle()
                        .strokeBorder(Color.accentColor.opacity(hovered ? 0.95 : 0.72), lineWidth: 1.35)
                        .frame(width: ringSize, height: ringSize)
                        .offset(x: ringOffsetX, y: ringOffsetY)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .animation(MotionPolicy.animation(PanelMotion.select), value: hovered)
            .animation(MotionPolicy.animation(PanelMotion.select), value: isDropTarget)
            .frame(
                width: isVertical ? metrics.icon : metrics.pitch,
                height: isVertical ? metrics.pitch : metrics.icon
            )
            .overlay(alignment: isVertical ? .top : .leading) {
                if showLeadingSeparator {
                    Rectangle()
                        .fill(PanelColors.entrySeparator)
                        .frame(
                            width: isVertical ? metrics.icon * 0.56 : 1,
                            height: isVertical ? 1 : metrics.icon * 0.56
                        )
                        .allowsHitTesting(false)
                }
            }
    }
}

// MARK: - 窗数记号排布（区分活动窗与最小化窗）

private enum DockWindowDotsLayout {
    struct Entry {
        let mark: WindowTally.Mark
        let minimized: Bool
    }

    static func marks(
        activeCount: Int,
        minimizedCount: Int,
        available: CGFloat,
        metrics: WindowTally.Metrics
    ) -> (entries: [Entry], sizes: WindowTally.Sizes) {
        var entries = WindowTally.marks(for: activeCount).map { Entry(mark: $0, minimized: false) }
            + WindowTally.marks(for: minimizedCount).map { Entry(mark: $0, minimized: true) }
        guard !entries.isEmpty, available > 0 else {
            return ([], WindowTally.Sizes(dot: metrics.dot, dashWidth: metrics.dashWidth, gap: metrics.gap, scale: 1))
        }

        func width(for items: [Entry], scale: CGFloat) -> CGFloat {
            let marksWidth = items.reduce(CGFloat.zero) {
                $0 + ($1.mark == .dash ? metrics.dashWidth : metrics.dot)
            }
            return marksWidth * scale + CGFloat(max(items.count - 1, 0)) * metrics.gap * scale
        }

        let natural = width(for: entries, scale: 1)
        let scale = min(1, max(metrics.minScale, available / max(natural, 1)))
        while entries.count > 1, width(for: entries, scale: scale) > available {
            entries.removeLast()
        }
        let sizes = WindowTally.Sizes(
            dot: metrics.dot * scale,
            dashWidth: metrics.dashWidth * scale,
            gap: metrics.gap * scale,
            scale: scale
        )
        return (entries, sizes)
    }
}

// MARK: - 废纸篓磁贴与动态提示胶囊（直接订阅 DockTrashService，零全条带重绘）

private struct DockTrashTile: View {
    @ObservedObject var trashService: DockTrashService
    let tileSize: CGSize
    let hovered: Bool
    let dropAction: DockTrashDropAction

    private var isDropActive: Bool { dropAction != .none }
    private var isEjecting: Bool {
        if case .eject = dropAction { return true }
        return false
    }

    var body: some View {
        let shortSide = min(tileSize.width, tileSize.height)
        let shape = RoundedRectangle(cornerRadius: shortSide * 0.28, style: .continuous)
        let glyphSize = shortSide < 24
            ? min(max(shortSide * 0.72, 11.0), 17.0)
            : min(max(shortSide * 0.57, 17.0), 32.0)
        let scale: CGFloat = isDropActive ? 1.10 : (hovered ? 1.07 : 1.0)
        let glyphColor: Color = if isDropActive {
            Color.accentColor
        } else if trashService.isFull || hovered {
            PanelColors.dockTrashGlyphFull
        } else {
            PanelColors.dockTrashGlyphEmpty
        }

        ZStack {
            // 方案 C（无底纯符号）：静息全透明无底框、不抢视觉重心；悬停柔和浮出微光底托，拖入平滑过渡到蓝色边框
            shape
                .fill(
                    isDropActive
                        ? Color.accentColor.opacity(0.16)
                        : (hovered ? PanelColors.dockTrashHoverFill : .clear)
                )
                .overlay(
                    shape
                        .strokeBorder(
                            Color.accentColor.opacity(isDropActive ? 0.70 : 0),
                            lineWidth: 1.5
                        )
                )

            DockTrashGlyph(
                side: glyphSize,
                color: glyphColor,
                isFull: trashService.isFull,
                lidOpen: hovered || isDropActive,
                isDropActive: isDropActive,
                isEjecting: isEjecting
            )
        }
        .frame(width: tileSize.width, height: tileSize.height)
        .scaleEffect(scale)
        .animation(MotionPolicy.animation(PanelMotion.select), value: hovered)
        .animation(MotionPolicy.animation(PanelMotion.select), value: isDropActive)
        .animation(MotionPolicy.animation(PanelMotion.select), value: isEjecting)
        .animation(MotionPolicy.animation(PanelMotion.select), value: trashService.isFull)
        .contentShape(shape)
        .accessibilityLabel("废纸篓")
    }
}

/// 方案 C 极简矢量废纸篓符号（24×24 几何坐标系，悬停/拖入时桶盖独立微微旋开，拖入外置盘切为蓝色推出符号）。
private struct DockTrashGlyph: View {
    let side: CGFloat
    let color: Color
    let isFull: Bool
    let lidOpen: Bool
    let isDropActive: Bool
    let isEjecting: Bool

    private var s: CGFloat { side / 24.0 }

    private func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: x * s, y: y * s)
    }

    var body: some View {
        ZStack {
            if isEjecting {
                Path { p in
                    p.move(to: pt(11.45, 5.6))
                    p.addQuadCurve(to: pt(12.55, 5.6), control: pt(12.0, 4.9))
                    p.addLine(to: pt(18.5, 13.4))
                    p.addCurve(to: pt(17.9, 14.6), control1: pt(18.9, 13.9), control2: pt(18.55, 14.6))
                    p.addLine(to: pt(6.1, 14.6))
                    p.addCurve(to: pt(5.5, 13.4), control1: pt(5.45, 14.6), control2: pt(5.1, 13.9))
                    p.closeSubpath()
                    p.addRoundedRect(
                        in: CGRect(x: 5.2 * s, y: 17.0 * s, width: 13.6 * s, height: 2.4 * s),
                        cornerSize: CGSize(width: 1.2 * s, height: 1.2 * s)
                    )
                }
                .fill(Color.accentColor)
            } else {
                // 满态内层克制折叠纸张轮廓（单色微提示，绝非彩色塑料纸团）
                Path { p in
                    p.move(to: pt(8.5, 9.2))
                    p.addLine(to: pt(10.3, 6.8))
                    p.addLine(to: pt(13.1, 8.1))
                    p.addLine(to: pt(15.4, 6.9))
                    p.addLine(to: pt(16.3, 9.2))
                }
                .stroke(
                    color.opacity(isFull ? 0.55 : 0),
                    style: StrokeStyle(lineWidth: 1.35 * s, lineCap: .round, lineJoin: .round)
                )

                // 独立桶盖组（悬停或拖入文件时绕左侧支点旋开 -16° 并微抬）
                ZStack {
                    Path { p in
                        p.move(to: pt(9.6, 6.2))
                        p.addLine(to: pt(9.6, 5.3))
                        p.addCurve(to: pt(10.9, 4.0), control1: pt(9.6, 4.58), control2: pt(10.18, 4.0))
                        p.addLine(to: pt(13.1, 4.0))
                        p.addCurve(to: pt(14.4, 5.3), control1: pt(13.82, 4.0), control2: pt(14.4, 4.58))
                        p.addLine(to: pt(14.4, 6.2))
                    }
                    .stroke(color, style: StrokeStyle(lineWidth: 1.55 * s, lineCap: .round, lineJoin: .round))

                    Path { p in
                        p.move(to: pt(5.4, 6.8))
                        p.addLine(to: pt(18.6, 6.8))
                    }
                    .stroke(color, style: StrokeStyle(lineWidth: 1.65 * s, lineCap: .round))
                }
                .frame(width: side, height: side)
                .rotationEffect(
                    .degrees(lidOpen ? -16 : 0),
                    anchor: UnitPoint(x: 8.0 / 24.0, y: 9.5 / 24.0)
                )
                .offset(y: lidOpen ? -1.2 * s : 0)

                // 桶身（微梯形圆角底 + 满态/拖入半透明填色）
                let bodyPath = Path { p in
                    p.move(to: pt(6.8, 8.6))
                    p.addLine(to: pt(7.6, 18.3))
                    p.addCurve(to: pt(10.2, 20.65), control1: pt(7.72, 19.65), control2: pt(8.85, 20.65))
                    p.addLine(to: pt(13.8, 20.65))
                    p.addCurve(to: pt(16.4, 18.3), control1: pt(15.15, 20.65), control2: pt(16.28, 19.65))
                    p.addLine(to: pt(17.2, 8.6))
                    p.closeSubpath()
                }
                bodyPath
                    .fill(color.opacity(isDropActive ? 0.24 : (isFull ? 0.16 : 0)))
                bodyPath
                    .stroke(color, style: StrokeStyle(lineWidth: 1.6 * s, lineCap: .round, lineJoin: .round))

                // 桶内双竖筋
                Path { p in
                    p.move(to: pt(10.4, 11.4))
                    p.addLine(to: pt(10.4, 17.4))
                    p.move(to: pt(13.6, 11.4))
                    p.addLine(to: pt(13.6, 17.4))
                }
                .stroke(
                    color.opacity((isFull || isDropActive) ? 0.88 : 0.52),
                    style: StrokeStyle(lineWidth: 1.45 * s, lineCap: .round)
                )
            }
        }
        .frame(width: side, height: side)
    }
}

private struct DockTooltipCapsule: View {
    let text: String
    let fontSize: CGFloat
    let maxWidth: CGFloat

    var body: some View {
        Text(text)
            .font(.system(size: fontSize, weight: .medium))
            .foregroundStyle(PanelColors.thumbTitle)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule(style: .continuous).fill(PanelColors.chipBg))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(PanelColors.chipBorder, lineWidth: PanelMetrics.hairline)
            )
            .shadow(color: .black.opacity(0.16), radius: 4, y: 2)
            .frame(maxWidth: maxWidth)
            .allowsHitTesting(false)
    }
}

private struct DockTrashTooltipPill: View {
    @ObservedObject var trashService: DockTrashService
    let dropAction: DockTrashDropAction
    let feedbackMessage: String?
    let fontSize: CGFloat
    let maxWidth: CGFloat
    let isVertical: Bool

    var body: some View {
        let text: String = {
            if let feedbackMessage { return feedbackMessage }
            if isVertical {
                switch dropAction {
                case .recycle(let n):
                    return n > 1 ? "移入废纸篓(\(n))" : "移入废纸篓"
                case .eject(let n):
                    return n > 1 ? "推出磁盘(\(n))" : "推出磁盘"
                case .none:
                    break
                }
            }
            return DockTrashPolicy.tooltipText(
                itemCount: trashService.itemCount,
                isFull: trashService.isFull,
                dropAction: dropAction
            )
        }()
        DockTooltipCapsule(text: text, fontSize: fontSize, maxWidth: maxWidth)
    }
}

// MARK: - 环尾液态玻璃收纳文件夹图标（2×2 真实缩略图标网格 / 精致返回态）

private struct DockLauncherFolderTile: View {
    let size: CGFloat
    let showingLaunchSegment: Bool
    let hovered: Bool
    let previewApps: [DockAppsProvider.LaunchableApp]
    let windowlessCount: Int
    var isSpringLoadActive: Bool = false

    private var cornerRadius: CGFloat { size * 0.225 }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let pad = size < 30 ? max(size * 0.12, 2.0) : max(size * 0.135, 5.0)
        let cellGap = size < 30 ? max(size * 0.07, 1.0) : max(size * 0.065, 2.5)
        let miniSize = max((size - pad * 2 - cellGap) / 2, 4.0)
        let miniCorner = miniSize * 0.24

        ZStack {
            // 通透的浅/深色磨砂液态玻璃壳，走 `PanelColors.dynamic` 动态色，与环同步换肤
            shape
                .fill(
                    LinearGradient(
                        colors: [
                            hovered ? PanelColors.dockFolderTopHover : PanelColors.dockFolderTop,
                            hovered ? PanelColors.dockFolderBottomHover : PanelColors.dockFolderBottom,
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    // 顶部高光棱线：模拟玻璃受光唇（弹簧加载悬停时自然提亮柔光唇，不加生硬蓝框）
                    shape
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    isSpringLoadActive
                                        ? Color.white.opacity(0.68)
                                        : (hovered ? PanelColors.dockFolderRimTopHover : PanelColors.dockFolderRimTop),
                                    isSpringLoadActive
                                        ? Color.white.opacity(0.20)
                                        : PanelColors.dockFolderRimBottom,
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: isSpringLoadActive ? 1.0 : 0.75
                        )
                )
                .shadow(
                    color: PanelColors.dockFolderShadow,
                    radius: (hovered || isSpringLoadActive) ? 7 : 4,
                    x: 0,
                    y: 2
                )

            ZStack {
                folderGlyph(pad: pad, cellGap: cellGap, miniSize: miniSize, miniCorner: miniCorner)
                    .opacity(showingLaunchSegment ? 0 : 1)
                    .scaleEffect(showingLaunchSegment ? 0.78 : 1.0)

                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: size < 30 ? max(size * 0.42, 8.5) : max(size * 0.36, 13.0), weight: .semibold))
                    .foregroundStyle(hovered ? PanelColors.dockFolderGlyphHover : PanelColors.dockFolderGlyph)
                    .opacity(showingLaunchSegment ? 1 : 0)
                    .scaleEffect(showingLaunchSegment ? 1.0 : 0.78)
            }
            .animation(MotionPolicy.animation(.easeInOut(duration: 0.20)), value: showingLaunchSegment)
        }
        .frame(width: size, height: size)
        .overlay(alignment: .topTrailing) {
            if windowlessCount > 0 && !showingLaunchSegment {
                let badgeSize = size < 30 ? max(size * 0.44, 9.5) : max(size * 0.30, 14.0)
                Text(windowlessCount > 9 ? "9+" : "\(windowlessCount)")
                    .font(.system(size: max(badgeSize * 0.64, size < 30 ? 7.0 : 9.0), weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, windowlessCount > 9 ? badgeSize * 0.24 : 0)
                    .frame(minWidth: badgeSize, minHeight: badgeSize)
                    .background(Capsule(style: .continuous).fill(Color.accentColor))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color.white.opacity(0.32), lineWidth: 0.6)
                    )
                    .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                    .offset(x: badgeSize * 0.22, y: -badgeSize * 0.22)
                    .allowsHitTesting(false)
            }
        }
        .scaleEffect(isSpringLoadActive ? 1.06 : (hovered ? 1.07 : 1.0))
        .animation(MotionPolicy.animation(PanelMotion.select), value: hovered)
        .animation(MotionPolicy.animation(PanelMotion.select), value: isSpringLoadActive)
        .contentShape(shape)
    }

    @ViewBuilder
    private func folderGlyph(pad: CGFloat, cellGap: CGFloat, miniSize: CGFloat, miniCorner: CGFloat) -> some View {
        if previewApps.isEmpty {
            // 极简四点阵列兜底
            let dot = size < 30 ? max(size * 0.14, 2.5) : max(size * 0.14, 5.0)
            VStack(spacing: cellGap * 1.4) {
                HStack(spacing: cellGap * 1.4) {
                    Circle().fill(Color.primary.opacity(0.32)).frame(width: dot, height: dot)
                    Circle().fill(Color.primary.opacity(0.32)).frame(width: dot, height: dot)
                }
                HStack(spacing: cellGap * 1.4) {
                    Circle().fill(Color.primary.opacity(0.32)).frame(width: dot, height: dot)
                    Circle().fill(Color.primary.opacity(0.32)).frame(width: dot, height: dot)
                }
            }
        } else {
            // 2×2 真实未启动 App 迷你图标预览（类似 macOS 文件夹 / App 资源库）
            VStack(spacing: cellGap) {
                ForEach(0..<2, id: \.self) { row in
                    HStack(spacing: cellGap) {
                        ForEach(0..<2, id: \.self) { col in
                            let idx = row * 2 + col
                            if idx < previewApps.count {
                                let app = previewApps[idx]
                                Image(nsImage: app.icon)
                                    .renderingMode(.original)
                                    .resizable()
                                    .interpolation(.high)
                                    .aspectRatio(contentMode: .fit)
                                    .frame(width: miniSize * app.fill, height: miniSize * app.fill)
                                    .frame(width: miniSize, height: miniSize)
                                    .clipShape(RoundedRectangle(cornerRadius: miniCorner, style: .continuous))
                                    // 后台无窗运行应用保持满彩；未启动应用保持休眠语义（降饱和 0.38、微压暗 -0.07），悬停唤醒
                                    .saturation((app.isWindowlessRunning || hovered) ? 1.0 : 0.38)
                                    .brightness((app.isWindowlessRunning || hovered) ? 0 : -0.07)
                                    .shadow(color: .black.opacity(0.10), radius: 1, y: 0.5)
                            } else {
                                Color.clear
                                    .frame(width: miniSize, height: miniSize)
                            }
                        }
                    }
                }
            }
            .padding(pad)
        }
    }
}

/// 段切换内容的 3D 翻牌效果（只转内容、绝不转玻璃壳，避免 macOS 26 `.glassEffect` 材质丢失；
/// 降级模式仅淡出淡入，不触发 3D 旋转）。
private struct DockSegmentFlipEffect: ViewModifier {
    let angle: Double
    let isVertical: Bool
    let reduced: Bool

    private var progress: Double {
        min(abs(angle) / PanelMetrics.ringFlipLimit, 1)
    }

    func body(content: Content) -> some View {
        if reduced {
            content
                .opacity(1 - progress)
        } else {
            content
                .rotation3DEffect(
                    .degrees(angle),
                    axis: isVertical ? (x: 0, y: 1, z: 0) : (x: 1, y: 0, z: 0),
                    anchor: .center,
                    perspective: 0.35
                )
                .scaleEffect(1 - 0.04 * progress)
                .opacity(1 - progress)
        }
    }
}

// MARK: - Dock 滑动托底（支持横/纵双轴，首次选中贴屏边入场，不从首格飞来）

private struct DockPuck: View {
    enum Style {
        case running
        case launch

        var palette: PanelColors.PuckPalette {
            switch self {
            case .running: return PanelColors.puckPaletteRunning
            case .launch: return PanelColors.puckPaletteLaunch
            }
        }
    }

    let style: Style
    let position: DockPosition
    let metrics: DockMetrics
    /// 目标格沿条带主轴的偏移；`nil` 表示当前未选中任何格。
    let targetOffsetAlongAxis: CGFloat?

    /// 主轴当前渲染偏移（首次出现时禁用动画瞬时落位，仅在相邻切换时平滑滑动）
    @State private var renderedAxisOffset: CGFloat = 0
    /// 贴屏边入场进度：`0` = 潜于屏边透明，`1` = 完整浮出归位（参数驱动，抗 system reduceMotion）
    @State private var enterProgress: CGFloat = 0

    private var isVertical: Bool { position.isVertical }
    private var visible: Bool { targetOffsetAlongAxis != nil }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: metrics.rPuck, style: .continuous)
        let w = isVertical ? metrics.puckHeight : metrics.icon
        let h = isVertical ? metrics.icon : metrics.puckHeight
        let p = min(max(enterProgress, 0), 1)
        let entryTravel = max(metrics.icon < 32 ? 7 : 12, metrics.iconLift * 2.2) * (1 - p)

        // 按 Dock 停靠边定向入场：bottom 从下往上、left 从左往右、right 从右往左
        let entryDX: CGFloat = {
            switch position {
            case .bottom: return 0
            case .left: return -entryTravel
            case .right: return entryTravel
            }
        }()
        let entryDY: CGFloat = position == .bottom ? entryTravel : 0

        let baseDX = isVertical ? (metrics.icon - metrics.puckHeight) / 2 : renderedAxisOffset
        let baseDY = isVertical ? renderedAxisOffset : (metrics.icon - metrics.puckHeight) / 2

        puckSurface(shape: shape)
            .frame(width: w, height: h)
            .scaleEffect(0.92 + 0.08 * p)
            .opacity(Double(p))
            .offset(x: baseDX + entryDX, y: baseDY + entryDY)
            .shadow(
                color: PanelColors.puckContactShadow.opacity(Double(p)),
                radius: 1.8 * p,
                y: 1 * p
            )
            .elevation(.puck, active: p > 0.5)
            .onAppear {
                if let initial = targetOffsetAlongAxis {
                    var snap = Transaction()
                    snap.disablesAnimations = true
                    withTransaction(snap) {
                        renderedAxisOffset = initial
                        enterProgress = 0
                    }
                    DispatchQueue.main.async {
                        guard targetOffsetAlongAxis != nil else { return }
                        withAnimation(MotionPolicy.animation(PanelMotion.select)) {
                            enterProgress = 1
                        }
                    }
                } else {
                    enterProgress = 0
                }
            }
            .onChange(of: targetOffsetAlongAxis) { oldValue, newValue in
                switch (oldValue, newValue) {
                case (nil, let target?):
                    // 首次选中：先跨帧无动画瞬时落位到目标格主轴坐标，再下一拍从贴屏边方向浮出入场，
                    // 避免 SwiftUI 合并同一 runloop 内的 transaction 导致滑块从旧格横穿飞来 ✓
                    var snap = Transaction()
                    snap.disablesAnimations = true
                    withTransaction(snap) {
                        renderedAxisOffset = target
                        enterProgress = 0
                    }
                    DispatchQueue.main.async {
                        guard targetOffsetAlongAxis != nil else { return }
                        withAnimation(MotionPolicy.animation(PanelMotion.select)) {
                            enterProgress = 1
                        }
                    }
                case (_?, let target?):
                    // 已在条带上连续滑动切换：保持浮出态，顺着主轴丝滑跟手滑过去 ✓
                    withAnimation(MotionPolicy.animation(PanelMotion.slide)) {
                        renderedAxisOffset = target
                        enterProgress = 1
                    }
                case (_?, nil):
                    // 移出无选中：原地向贴屏边轻沉淡出（不归零回第 0 格）✓
                    withAnimation(MotionPolicy.animation(.easeOut(duration: 0.14))) {
                        enterProgress = 0
                    }
                case (nil, nil):
                    break
                }
            }
    }

    @ViewBuilder
    private func puckSurface(shape: RoundedRectangle) -> some View {
        let p = style.palette
        let bodyLayer = shape
            .fill(LinearGradient(colors: [p.top, p.bottom], startPoint: .top, endPoint: .bottom))
            .overlay(
                shape
                    .strokeBorder(p.lip, lineWidth: 1)
                    .mask(LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .center))
            )
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [.clear, p.bellyShadow], startPoint: .top, endPoint: .bottom)
                    .frame(height: 8)
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(p.border, lineWidth: 0.75))

        if #available(macOS 26.0, *) {
            bodyLayer.glassEffect(visible ? .clear : .identity, in: shape)
        } else {
            bodyLayer
        }
    }
}
