import AppKit
import GlanceCore
import SwiftUI
import UniformTypeIdentifiers

/// 底部一体式玻璃窗口托盘：
/// - 顶行统一控制条：左侧本屏窗口信息与按 App 图标筛选条（多应用时自动展示），右侧条件「全部还原」、收起其他窗口、双屏互换、保存版式与主按钮「应用到桌面 ⌘↩」；
/// - 中段发丝分割线；
/// - 下行横向真实缩略卡条带（外层订阅快照缓存 + 卡片 `Equatable` 防止无关重绘）。
struct StageBottomPoolView: View {
    private struct PoolAppFilter: Identifiable, Equatable {
        let id: pid_t
        let pid: pid_t
        let bundleID: String?
        let appName: String
        let count: Int
    }

    @ObservedObject var controller: StageController
    let maxTrayWidth: CGFloat
    let iconEpoch: Int

    @FocusState private var isSaveFieldFocused: Bool

    var body: some View {
        let clampedMax = max(560, maxTrayWidth)
        let undoShortcut = controller.undoClearShortcutDisplay
        let slotIndexByWID = makeSlotIndexByWID()
        let appFilters = makeAppFilters()
        let displayedWindows = controller.filteredPoolWindows
        let showDoubleClickTip = controller.showPoolDoubleClickTip
            && !controller.showOuterEdgeTip
            && !controller.isCommittingFlyIn
            && !controller.isShowingSavePrompt
            && !displayedWindows.isEmpty

        StageGlassSurface(
            cornerRadius: StageMetrics.poolTrayRadius,
            epoch: controller.glassEpoch
        ) {
            VStack(alignment: .leading, spacing: 10) {
                topControlBar(
                    clampedMax: clampedMax,
                    undoShortcut: undoShortcut,
                    appFilters: appFilters,
                    displayedCount: displayedWindows.count
                )

                Rectangle()
                    .fill(StageColors.hairline)
                    .frame(height: 0.5)

                StagePoolCardStripView(
                    windows: displayedWindows,
                    slotIndexByWID: slotIndexByWID,
                    iconEpoch: iconEpoch,
                    onClickWindow: { wid in
                        controller.handlePoolWindowTap(wid)
                    }
                )
            }
            .padding(.horizontal, StageMetrics.poolTrayPadX)
            .padding(.vertical, StageMetrics.poolTrayPadY)
        }
        .frame(maxWidth: clampedMax)
        .overlay(alignment: .topLeading) {
            StagePoolDoubleClickOnboardingBubble {
                withAnimation(StageMetrics.quickFade) {
                    controller.dismissPoolDoubleClickTip()
                }
            }
            .fixedSize()
            .scaleEffect(showDoubleClickTip ? 1.0 : 0.96, anchor: .bottomLeading)
            .opacity(showDoubleClickTip ? 1.0 : 0.0)
            .offset(
                x: StageMetrics.poolTrayPadX + 2,
                y: showDoubleClickTip ? -44 : -40
            )
            .animation(StageMetrics.quickFade, value: showDoubleClickTip)
            .allowsHitTesting(showDoubleClickTip)
        }
    }

    private func makeAppFilters() -> [PoolAppFilter] {
        var order: [pid_t] = []
        var counts: [pid_t: Int] = [:]
        var meta: [pid_t: (bundleID: String?, appName: String)] = [:]
        for item in controller.poolWindows {
            if counts[item.pid] == nil {
                order.append(item.pid)
                meta[item.pid] = (item.bundleID, item.appName)
            }
            counts[item.pid, default: 0] += 1
        }
        return order.compactMap { pid in
            guard let info = meta[pid], let count = counts[pid] else { return nil }
            return PoolAppFilter(
                id: pid,
                pid: pid,
                bundleID: info.bundleID,
                appName: info.appName,
                count: count
            )
        }
    }

    private func makeSlotIndexByWID() -> [CGWindowID: Int] {
        var result: [CGWindowID: Int] = [:]
        result.reserveCapacity(controller.assignments.count)
        for slot in controller.slots {
            if let wid = controller.assignments[slot.id] {
                result[wid] = slot.index
            }
        }
        return result
    }

    private enum SecondaryUtilityAction: Hashable {
        case restoreAll
        case fillAll
        case swapDual
        case saveTemplate
    }

    // MARK: - 顶行：统一控制条

    private func topControlBar(
        clampedMax: CGFloat,
        undoShortcut: String,
        appFilters: [PoolAppFilter],
        displayedCount: Int
    ) -> some View {
        let showAppFilter = appFilters.count >= 2
        let isFiltering = controller.filterAppPID != nil && displayedCount < controller.poolWindows.count
        let showKeyHints = !showAppFilter && clampedMax >= 920 && !controller.isShowingSavePrompt
        let trayButtonPadX: CGFloat = clampedMax < 1180 ? 9 : 10
        let utilityActions = visibleUtilityActions()

        return HStack(spacing: 8) {
            // 左侧信息区
            HStack(spacing: 6) {
                Text("本屏窗口")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(StageColors.textPrimary)
                    .lineLimit(1)

                if isFiltering {
                    HStack(spacing: 1) {
                        Text("\(displayedCount)")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.accentColor)
                        Text("/\(controller.poolWindows.count)")
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(StageColors.textSecondary)
                    }
                    .monospacedDigit()
                } else {
                    Text("\(controller.poolWindows.count)")
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(StageColors.textSecondary)
                }

                if showKeyHints {
                    Rectangle()
                        .fill(StageColors.hairline)
                        .frame(width: 1, height: 12)
                        .padding(.horizontal, 4)

                    keycapHint("V", label: "竖切")
                    keycapHint("H", label: "横切")
                    keycapHint("Esc", label: "退出")
                }
            }
            .fixedSize(horizontal: true, vertical: false)

            // 中段：按 App 图标筛选条（弹性占满呼吸区，零额外垂直高度开销）
            if showAppFilter {
                Rectangle()
                    .fill(StageColors.hairline)
                    .frame(width: 1, height: 14)

                appFilterRail(appFilters: appFilters, isFiltering: isFiltering)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 12)
            }

            // 右侧统一操作区（高度 28pt、controlRadius = 8）
            HStack(spacing: 6) {
                StageFocusClearToggleButton(isOn: $controller.focusClearEnabled, undoShortcut: undoShortcut)

                if !utilityActions.isEmpty {
                    secondaryUtilityActionGroup(
                        actions: utilityActions,
                        undoShortcut: undoShortcut,
                        horizontalPadding: max(6, trayButtonPadX - 1)
                    )
                }

                if controller.isShowingSavePrompt {
                    inlineSaveTemplatePrompt
                }

                StageApplyPrimaryButton(
                    isEnabled: controller.canApplyToDesktop,
                    isApplying: controller.isApplying
                ) {
                    controller.applyToDesktop()
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .frame(height: 30)
    }

    private func visibleUtilityActions() -> [SecondaryUtilityAction] {
        var actions: [SecondaryUtilityAction] = []
        if controller.minimizedPoolCount > 0 {
            actions.append(.restoreAll)
        }
        if controller.canFillAllCurrentScreenWindows {
            actions.append(.fillAll)
        }
        if controller.hasMultipleScreens {
            actions.append(.swapDual)
        }
        if !controller.isShowingSavePrompt {
            actions.append(.saveTemplate)
        }
        return actions
    }

    private func secondaryUtilityActionGroup(
        actions: [SecondaryUtilityAction],
        undoShortcut: String,
        horizontalPadding: CGFloat
    ) -> some View {
        let wellShape = RoundedRectangle(cornerRadius: StageMetrics.controlRadius + 2, style: .continuous)

        return HStack(spacing: 2) {
            ForEach(Array(actions.enumerated()), id: \.element) { index, action in
                if index > 0 {
                    Rectangle()
                        .fill(StageColors.hairline)
                        .frame(width: 0.5, height: 12)
                }

                switch action {
                case .restoreAll:
                    StageRestoreAllButton(
                        count: controller.minimizedPoolCount,
                        allMinimized: !controller.poolWindows.isEmpty
                            && controller.minimizedPoolCount == controller.poolWindows.count,
                        undoShortcut: undoShortcut,
                        horizontalPadding: horizontalPadding
                    ) {
                        withAnimation(StageMetrics.selectAnimation) {
                            controller.restoreAllMinimizedWindows()
                        }
                    }

                case .fillAll:
                    StageTrayControlButton(
                        systemImage: "arrow.up.left.and.arrow.down.right",
                        title: "全部撑满",
                        help: "将本屏全部可见窗口一键撑满可用工作区（⌘F，6 秒内可恢复原位）",
                        horizontalPadding: horizontalPadding
                    ) {
                        controller.fillAllCurrentScreenWindows()
                    }

                case .swapDual:
                    StageTrayControlButton(
                        systemImage: "arrow.left.arrow.right",
                        title: "两屏互换",
                        help: "将左右两块屏幕上的已排窗口整屏对调",
                        horizontalPadding: horizontalPadding
                    ) {
                        controller.swapDualScreensNow()
                    }

                case .saveTemplate:
                    StageTrayControlButton(
                        systemImage: "plus",
                        title: "保存版式",
                        help: "将当前切分结构保存为本屏专属自定义版式",
                        horizontalPadding: horizontalPadding
                    ) {
                        withAnimation(StageMetrics.selectAnimation) {
                            controller.beginSaveTemplatePrompt()
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                            isSaveFieldFocused = true
                        }
                    }
                }
            }
        }
        .padding(2)
        .background(wellShape.fill(StageColors.subtleTrack))
        .overlay(
            wellShape
                .strokeBorder(StageColors.recessedTrackBorder, lineWidth: 0.5)
                .allowsHitTesting(false)
        )
    }

    private func appFilterRail(appFilters: [PoolAppFilter], isFiltering: Bool) -> some View {
        let activePID = isFiltering ? controller.filterAppPID : nil
        let wellShape = RoundedRectangle(cornerRadius: StageMetrics.controlRadius + 2, style: .continuous)

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                if isFiltering {
                    StagePoolFilterAllButton {
                        withAnimation(StageMetrics.hoverAnimation) {
                            controller.clearFilterApp()
                        }
                    }
                }

                ForEach(appFilters) { app in
                    StagePoolAppFilterChip(
                        pid: app.pid,
                        bundleID: app.bundleID,
                        appName: app.appName,
                        count: app.count,
                        isSelected: activePID == app.pid,
                        isDimmed: activePID != nil && activePID != app.pid,
                        iconEpoch: iconEpoch
                    ) {
                        withAnimation(StageMetrics.liquidMorphSpring) {
                            controller.toggleFilterApp(app.pid)
                        }
                    }
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: StageLiquidItemFrameKey<pid_t>.self,
                                value: [app.pid: proxy.frame(in: .named("stage.appFilterTrack"))]
                            )
                        }
                    )
                }
            }
            .coordinateSpace(name: "stage.appFilterTrack")
            .backgroundPreferenceValue(StageLiquidItemFrameKey<pid_t>.self) { frames in
                StageLiquidSlidingPill(
                    targetRect: activePID.flatMap { frames[$0] },
                    cornerRadius: StageMetrics.controlRadius,
                    fillOpacity: 0.16,
                    borderOpacity: 0.46,
                    showShadow: false
                )
            }
            .padding(2)
            .background(wellShape.fill(StageColors.subtleTrack))
            .overlay(
                wellShape
                    .strokeBorder(StageColors.recessedTrackBorder, lineWidth: 0.5)
                    .allowsHitTesting(false)
            )
        }
        .frame(height: 28)
    }

    private func keycapHint(_ key: String, label: String) -> some View {
        HStack(spacing: 4) {
            StageKeycap(text: key)
            Text(label)
                .font(.system(size: 10.5, weight: .regular))
                .foregroundStyle(StageColors.textSecondary)
                .lineLimit(1)
        }
        .padding(.trailing, 4)
    }

    private var inlineSaveTemplatePrompt: some View {
        let shape = RoundedRectangle(cornerRadius: StageMetrics.controlRadius, style: .continuous)
        let innerShape = RoundedRectangle(cornerRadius: max(4, StageMetrics.controlRadius - 2), style: .continuous)

        return HStack(spacing: 5) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.accentColor)

            TextField("输入版式名称", text: $controller.draftTemplateName)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(StageColors.textPrimary)
                .frame(width: 124)
                .focused($isSaveFieldFocused)
                .onSubmit {
                    commitSave()
                }
                .onExitCommand {
                    withAnimation(StageMetrics.selectAnimation) {
                        controller.cancelSaveTemplatePrompt()
                    }
                }

            Button("保存") {
                commitSave()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .background(innerShape.fill(Color.accentColor))
            .opacity(canCommitDraftName ? 1.0 : 0.45)
            .disabled(!canCommitDraftName)

            Button {
                withAnimation(StageMetrics.selectAnimation) {
                    controller.cancelSaveTemplatePrompt()
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(StageColors.textSecondary)
                    .frame(width: 20, height: 20)
                    .contentShape(innerShape)
            }
            .buttonStyle(.plain)
            .help("取消")
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(height: 28)
        .background(shape.fill(StageColors.subtleTrack))
        .overlay(shape.strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 0.85))
    }

    private var canCommitDraftName: Bool {
        !controller.draftTemplateName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func commitSave() {
        guard canCommitDraftName else { return }
        withAnimation(StageMetrics.selectAnimation) {
            controller.commitSaveTemplate()
        }
    }
}

// MARK: - 下行：横向活窗缩略卡条带（独立隔离 Snapshotter.shared 订阅，避免单张冷窗回填重绘顶行控制条与玻璃框）

private struct StagePoolCardStripView: View {
    @ObservedObject private var snapshotter = Snapshotter.shared
    let windows: [StageWindowItem]
    let slotIndexByWID: [CGWindowID: Int]
    let iconEpoch: Int
    let onClickWindow: (CGWindowID) -> Void

    var body: some View {
        if windows.isEmpty {
            HStack(spacing: 7) {
                Image(systemName: "square.stack")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(StageColors.textSecondary.opacity(0.8))
                Text("当前屏幕暂无可排布窗口 · 仍可编辑并保存版式")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(StageColors.textSecondary)
            }
            .frame(maxWidth: .infinity, minHeight: 54)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                if windows.count > 28 {
                    LazyHStack(spacing: StageMetrics.poolCardSpacing) {
                        poolCardForEach
                    }
                    .padding(.vertical, 2)
                    .padding(.horizontal, 1)
                } else {
                    HStack(spacing: StageMetrics.poolCardSpacing) {
                        poolCardForEach
                    }
                    .padding(.vertical, 2)
                    .padding(.horizontal, 1)
                }
            }
            .frame(height: StageMetrics.poolCardHeight + 4)
            .mask {
                if windows.count >= 6 {
                    HStack(spacing: 0) {
                        Rectangle().fill(.black)
                        LinearGradient(
                            colors: [.black, .black.opacity(0.18)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 28)
                    }
                } else {
                    Rectangle().fill(.black)
                }
            }
        }
    }

    @ViewBuilder
    private var poolCardForEach: some View {
        ForEach(windows) { item in
            let wid = item.wid
            StagePoolCardView(
                item: item,
                assignedSlotIndex: slotIndexByWID[wid],
                snapshotImage: snapshotter.cache[wid],
                iconEpoch: iconEpoch,
                onTap: {
                    onClickWindow(wid)
                }
            )
            .equatable()
        }
    }
}

// MARK: - 顶行 App 图标筛选芯片

private struct StagePoolFilterAllButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StageMetrics.controlRadius, style: .continuous)

        Button(action: action) {
            Text("全部")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isHovered ? StageColors.textPrimary : StageColors.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(shape.fill(isHovered ? StageColors.pillHoverBg : Color.clear))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("清除应用筛选，显示当前屏全部窗口")
    }
}

private struct StagePoolAppFilterChip: View {
    let pid: pid_t
    let bundleID: String?
    let appName: String
    let count: Int
    let isSelected: Bool
    let isDimmed: Bool
    let iconEpoch: Int
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StageMetrics.controlRadius, style: .continuous)

        Button(action: action) {
            HStack(spacing: 4) {
                StageAppIcon(
                    pid: pid,
                    bundleID: bundleID,
                    size: 18,
                    iconEpoch: iconEpoch
                )
                .opacity(iconOpacity)

                if count > 1 {
                    Text("\(count)")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? StageColors.textPrimary : StageColors.textSecondary)
                        .opacity(isDimmed && !isHovered ? 0.62 : 1.0)
                }
            }
            .padding(.leading, count > 1 ? 5 : 4)
            .padding(.trailing, count > 1 ? 6 : 4)
            .frame(height: 24)
            .background(shape.fill(backgroundColor))
            .overlay(shape.strokeBorder(borderColor, lineWidth: 0.75))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(isSelected ? "\(appName)（\(count) 个窗口）· 再次点击显示全部" : "\(appName)（\(count) 个窗口）· 点击筛选")
    }

    private var iconOpacity: Double {
        if isSelected { return 1.0 }
        if isDimmed { return isHovered ? 0.92 : 0.48 }
        return 1.0
    }

    private var backgroundColor: Color {
        if isSelected {
            return Color.clear
        }
        return isHovered ? StageColors.pillHoverBg : Color.clear
    }

    private var borderColor: Color {
        if isSelected {
            return Color.clear
        }
        return isHovered ? StageColors.hairline.opacity(0.75) : Color.clear
    }
}

// MARK: - 活窗池缩略卡（静态 6 层预烘焙为单张 GPU 纹理，120Hz 横滑零离屏阴影与滤镜风暴）

private struct StagePoolCardVisual: View, Equatable {
    let item: StageWindowItem
    let snapshotImage: NSImage?
    let iconEpoch: Int

    static func == (lhs: StagePoolCardVisual, rhs: StagePoolCardVisual) -> Bool {
        lhs.item == rhs.item
            && lhs.snapshotImage === rhs.snapshotImage
            && lhs.iconEpoch == rhs.iconEpoch
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StageMetrics.poolCardRadius, style: .continuous)

        ZStack(alignment: .bottomLeading) {
            Group {
                if let snapshotImage {
                    Image(nsImage: snapshotImage)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFill()
                        .frame(width: StageMetrics.poolCardWidth, height: StageMetrics.poolCardHeight)
                        .clipped()
                } else {
                    ZStack {
                        StageColors.slotFilledBg
                        StageAppIcon(
                            pid: item.pid,
                            bundleID: item.bundleID,
                            size: 30,
                            iconEpoch: iconEpoch
                        )
                        .opacity(0.72)
                    }
                    .frame(width: StageMetrics.poolCardWidth, height: StageMetrics.poolCardHeight)
                }
            }
            .opacity(item.isMinimized ? 0.62 : 1.0)
            .saturation(item.isMinimized ? 0.65 : 1.0)

            // 底部护底渐变
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: Color(nsColor: StageColors.cardScrimMid), location: 0.42),
                    .init(color: Color(nsColor: StageColors.cardScrimBottom), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 42)

            // 底部图标 + 标题
            HStack(spacing: 5) {
                StageAppIcon(
                    pid: item.pid,
                    bundleID: item.bundleID,
                    size: 13.5,
                    iconEpoch: iconEpoch
                )

                Text(cardTitle)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(StageColors.textOnCard)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5.5)
        }
        .frame(width: StageMetrics.poolCardWidth, height: StageMetrics.poolCardHeight)
        .background(StageColors.slotFilledBg)
        .clipShape(shape)
        .drawingGroup(opaque: false)
    }

    private var cardTitle: String {
        if !item.title.isEmpty && item.title != item.appName {
            return "\(item.appName) · \(item.title)"
        }
        return item.appName
    }
}

private struct StagePoolCardView: View, Equatable {
    let item: StageWindowItem
    let assignedSlotIndex: Int?
    let snapshotImage: NSImage?
    let iconEpoch: Int
    let onTap: () -> Void

    @State private var isHovered = false

    static func == (lhs: StagePoolCardView, rhs: StagePoolCardView) -> Bool {
        lhs.item == rhs.item
            && lhs.assignedSlotIndex == rhs.assignedSlotIndex
            && lhs.snapshotImage === rhs.snapshotImage
            && lhs.iconEpoch == rhs.iconEpoch
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StageMetrics.poolCardRadius, style: .continuous)
        let badgeShape = RoundedRectangle(cornerRadius: 5, style: .continuous)

        StagePoolCardVisual(
            item: item,
            snapshotImage: snapshotImage,
            iconEpoch: iconEpoch
        )
        .equatable()
        // 槽号/最小化微标放在 `.drawingGroup` 之外：切换模板或换槽时零离屏 Metal 纹理重烘
        .overlay(alignment: .topLeading) {
            if let slotIndex = assignedSlotIndex {
                Text("槽 \(slotIndex + 1)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badgeShape.fill(Color.accentColor.opacity(0.94)))
                    .padding(6)
                    .allowsHitTesting(false)
            } else if item.isMinimized {
                Text("已最小化")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(badgeShape.fill(Color.black.opacity(0.58)))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .overlay(
            shape
                .fill(Color.white.opacity(isHovered ? 0.08 : 0))
                .allowsHitTesting(false)
        )
        .overlay(
            shape
                .strokeBorder(
                    borderColor,
                    lineWidth: assignedSlotIndex != nil ? 1.5 : 0.65
                )
                .allowsHitTesting(false)
        )
        .contentShape(shape)
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture {
            onTap()
        }
        .onDrag {
            NSItemProvider(object: StageDragPayload.encodeWindow(item.wid) as NSString)
        }
        .help(tooltipText)
    }

    private var tooltipText: String {
        let base = item.title.isEmpty ? item.appName : "\(item.appName) — \(item.title)"
        return item.isMinimized ? "\(base)（已最小化）· 双击打开" : "\(base) · 双击打开"
    }

    private var borderColor: Color {
        if assignedSlotIndex != nil {
            return Color.accentColor.opacity(0.90)
        }
        return isHovered ? StageColors.poolCardHoverBorder : StageColors.poolCardBorder
    }
}

// MARK: - 顶行统一控制条按钮组件（独立开关/主按钮 height: 28，收拢胶囊内按钮 height: 24）

private struct StageRestoreAllButton: View {
    let count: Int
    let allMinimized: Bool
    let undoShortcut: String
    var horizontalPadding: CGFloat = 9
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StageMetrics.controlRadius, style: .continuous)

        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "arrow.uturn.up")
                    .font(.system(size: 10.5, weight: .semibold))
                Text("全部还原 \(count)")
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, horizontalPadding)
            .frame(height: 24)
            .background(shape.fill(backgroundColor))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(StageMetrics.hoverAnimation) {
                isHovered = hovering
            }
        }
        .help("一键还原当前屏全部已最小化窗口并提到台前（\(undoShortcut)）")
    }

    private var foregroundColor: Color {
        if allMinimized { return Color.accentColor }
        return isHovered ? StageColors.textPrimary : StageColors.textSecondary
    }

    private var backgroundColor: Color {
        if allMinimized {
            return Color.accentColor.opacity(isHovered ? 0.18 : 0.12)
        }
        return isHovered ? StageColors.pillHoverBg : Color.clear
    }
}

private struct StageFocusClearToggleButton: View {
    @Binding var isOn: Bool
    let undoShortcut: String
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StageMetrics.controlRadius, style: .continuous)

        Button {
            withAnimation(StageMetrics.selectAnimation) {
                isOn.toggle()
            }
        } label: {
            HStack(spacing: 7) {
                Text("收起其他窗口")
                    .font(.system(size: 11.5, weight: isOn ? .semibold : .medium))
                    .foregroundStyle(isOn ? StageColors.textPrimary : StageColors.textSecondary)

                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(isOn ? Color.accentColor : StageColors.switchTrackOff)
                        .frame(width: 24, height: 14)

                    Circle()
                        .fill(.white)
                        .frame(width: 10, height: 10)
                        .shadow(color: .black.opacity(0.24), radius: 1.2, y: 0.5)
                        .padding(2)
                }
                .animation(StageMetrics.selectAnimation, value: isOn)
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(
                shape.fill(
                    isOn
                        ? Color.accentColor.opacity(isHovered ? 0.16 : 0.11)
                        : (isHovered ? StageColors.pillHoverBg : StageColors.subtleTrack.opacity(0.60))
                )
            )
            .overlay(
                shape.strokeBorder(
                    isOn ? Color.accentColor.opacity(0.35) : StageColors.hairline.opacity(isHovered ? 0.9 : 0.65),
                    lineWidth: 0.5
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(StageMetrics.hoverAnimation) {
                isHovered = hovering
            }
        }
        .help("应用布局时，自动最小化当前屏未入槽的其他窗口（6 秒内可按 \(undoShortcut) 恢复）")
    }
}

private struct StageTrayControlButton: View {
    let systemImage: String
    let title: String
    let help: String
    var horizontalPadding: CGFloat = 9
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StageMetrics.controlRadius, style: .continuous)

        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(isHovered ? StageColors.textPrimary : StageColors.textSecondary)
            .padding(.horizontal, horizontalPadding)
            .frame(height: 24)
            .background(shape.fill(isHovered ? StageColors.pillHoverBg : Color.clear))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(StageMetrics.hoverAnimation) {
                isHovered = hovering
            }
        }
        .help(help)
    }
}

private struct StageApplyPrimaryButton: View {
    let isEnabled: Bool
    let isApplying: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StageMetrics.controlRadius, style: .continuous)

        Button(action: action) {
            HStack(spacing: 6) {
                if isApplying {
                    ProgressView()
                        .controlSize(.small)
                        .colorScheme(.dark)
                        .scaleEffect(0.72)
                }

                Text("应用到桌面")
                    .font(.system(size: 12, weight: .semibold))

                StageKeycap(text: "⌘↩", inverted: true)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 13)
            .frame(height: 28)
            .background {
                shape
                    .fill(Color.accentColor.opacity(isHovered && isEnabled ? 0.92 : 1.0))
                    .overlay(
                        shape.strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.24), .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.5
                        )
                    )
            }
            .shadow(
                color: Color.black.opacity(isEnabled ? 0.14 : 0.0),
                radius: 4,
                y: 2
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled || isApplying)
        .opacity(isEnabled ? 1.0 : 0.42)
        .onHover { hovering in
            withAnimation(StageMetrics.hoverAnimation) {
                isHovered = hovering
            }
        }
        .help("将画布上的窗口按当前版式与间距应用到桌面（⌘↩）")
    }
}

// MARK: - 首次底部窗口池「双击打开」引导气泡

/// 一体式带向下指向箭头的气泡轮廓（单条闭合路径，描边与填充在箭头根部零接缝）。
private struct StagePoolBubbleShape: Shape {
    var cornerRadius: CGFloat = 15
    var arrowOffsetX: CGFloat = 52
    var arrowWidth: CGFloat = 12
    var arrowHeight: CGFloat = 6

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let bodyH = max(0, h - arrowHeight)
        let r = min(cornerRadius, bodyH * 0.5, w * 0.5)
        let arrowHalf = arrowWidth * 0.5
        let minArrowX = r + arrowHalf + 4
        let maxArrowX = max(minArrowX, w - r - arrowHalf - 4)
        let ax = min(max(arrowOffsetX, minArrowX), maxArrowX)

        var p = Path()
        p.move(to: CGPoint(x: r, y: 0))
        p.addArc(
            tangent1End: CGPoint(x: w, y: 0),
            tangent2End: CGPoint(x: w, y: r),
            radius: r
        )
        p.addArc(
            tangent1End: CGPoint(x: w, y: bodyH),
            tangent2End: CGPoint(x: w - r, y: bodyH),
            radius: r
        )
        p.addLine(to: CGPoint(x: ax + arrowHalf, y: bodyH))
        p.addQuadCurve(
            to: CGPoint(x: ax + 1.2, y: h - 0.8),
            control: CGPoint(x: ax + 3.2, y: bodyH + 0.4)
        )
        p.addQuadCurve(
            to: CGPoint(x: ax - 1.2, y: h - 0.8),
            control: CGPoint(x: ax, y: h + 0.4)
        )
        p.addQuadCurve(
            to: CGPoint(x: ax - arrowHalf, y: bodyH),
            control: CGPoint(x: ax - 3.2, y: bodyH + 0.4)
        )
        p.addArc(
            tangent1End: CGPoint(x: 0, y: bodyH),
            tangent2End: CGPoint(x: 0, y: bodyH - r),
            radius: r
        )
        p.addArc(
            tangent1End: CGPoint(x: 0, y: 0),
            tangent2End: CGPoint(x: r, y: 0),
            radius: r
        )
        p.closeSubpath()
        return p
    }
}

private struct StagePoolDoubleClickOnboardingBubble: View {
    let onDismiss: () -> Void

    private static let arrowHeight: CGFloat = 6

    var body: some View {
        let bubbleShape = StagePoolBubbleShape(
            cornerRadius: 15,
            arrowOffsetX: 52,
            arrowWidth: 12,
            arrowHeight: Self.arrowHeight
        )

        HStack(spacing: 8) {
            Image(systemName: "cursorarrow.click.2")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            Text("双击下方窗口，可直接打开并关闭工作台")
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
        .padding(.bottom, Self.arrowHeight)
        .background(bubbleShape.fill(.regularMaterial))
        .overlay(
            bubbleShape
                .stroke(StageColors.hairline, lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 3)
    }
}
