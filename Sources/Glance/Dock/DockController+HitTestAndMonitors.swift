import AppKit
import GlanceCore
import SwiftUI

extension DockController {
    // MARK: - 监听与兜底收起

    func installMonitors() {
        removeMonitors()

        outsideLocalClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            guard self.isVisible else { return event }

            if self.isContextMenuOpen {
                let loc = NSEvent.mouseLocation
                if event.type == .leftMouseDown,
                   self.handleContextMenuLeftClick(at: loc) {
                    return nil
                }
                if event.type == .rightMouseDown,
                   self.handleStripRightMouseDown(at: loc) {
                    return nil
                }
                self.dismissContextMenu(animated: true, resyncHover: true)
                if self.isShowingPersistentStrip {
                    if self.currentStripContentRect?.contains(loc) == true {
                        return nil
                    }
                    return event
                }
                if self.isClickOutside(loc) {
                    self.dismiss(reason: "面板外点击(本地)")
                }
                return nil
            }

            // 常驻态：条带**绝不因点击而消失**。只有「托盘开着 / 处于未启动段」才把临时交互收掉，
            // 且**外部点击一律放行**（return event）—— 不能把用户对别处的点击吃掉 ✓
            if self.isShowingPersistentStrip {
                let loc = NSEvent.mouseLocation
                if event.type == .rightMouseDown,
                   self.handleStripRightMouseDown(at: loc) {
                    return nil
                }
                if event.type == .leftMouseDown,
                   !(self.currentStripContentRect?.contains(loc) ?? false),
                   let idx = self.expandedSideChipHitIndex(at: loc),
                   let group = self.activeHoveredGroup,
                   group.windows.indices.contains(idx) {
                    self.hoverWindow(at: idx)
                    self.confirmWindow(group.windows[idx])
                    return nil
                }
                if event.type == .leftMouseDown,
                   self.handleStripMouseDown(at: loc) {
                    return nil
                }
                // 托盘内的点击交给 SwiftUI（卡片 / 芯片自己处理）
                if let trayRect = self.currentTrayContentRect,
                   self.trayPanel?.isVisible == true,
                   trayRect.contains(loc) {
                    return event
                }
                _ = self.endPersistentInteractionIfNeeded()
                return event
            }

            let loc = NSEvent.mouseLocation
            if event.type == .rightMouseDown,
               self.handleStripRightMouseDown(at: loc) {
                return nil
            }
            if self.isClickOutside(loc) {
                self.dismiss(reason: "面板外点击(本地)")
                return nil
            }
            // 条带左键点击直接走几何命中分发（与 60Hz hover 同源），彻底杜绝非激活 NSPanel 内
            // SwiftUI `.onTapGesture` 因托盘弹出/重绘或 key 焦点切换被吞导致“有窗 App 点击没反应”。
            // 展开态侧边芯片同理：先按几何确认命中窗口，事件消费掉（不回给 SwiftUI），
            // 避免 `.onTapGesture` 偶尔也能收到而同一次 `confirmWindow` 被跑两遍。
            if event.type == .leftMouseDown,
               !(self.currentStripContentRect?.contains(loc) ?? false),
               let idx = self.expandedSideChipHitIndex(at: loc),
               let group = self.activeHoveredGroup,
               group.windows.indices.contains(idx) {
                self.hoverWindow(at: idx)
                self.confirmWindow(group.windows[idx])
                return nil
            }
            if event.type == .leftMouseDown,
               self.handleStripMouseDown(at: loc) {
                return nil
            }
            return event
        }

        outsideGlobalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            guard let self else { return }
            // 零空闲 Task：常驻态且没有可收的临时交互（托盘没开、也不在未启动段）⇒ 连 Task 都不分配 ✓
            // 全局点击监听每次点屏都会回调，空闲时每一下都排一个 Task 很贵（P3 续航）✓
            if Thread.isMainThread, !MainActor.assumeIsolated({ self.needsGlobalInteractionHandling }) {
                return
            }
            Task { @MainActor [weak self] in
                guard let self, self.isVisible else { return }
                let loc = NSEvent.mouseLocation
                if self.isContextMenuOpen {
                    if !(self.currentContextMenuContentRect?.contains(loc) ?? false) {
                        self.dismissContextMenu(animated: true, resyncHover: false)
                        if !self.isShowingPersistentStrip && self.isClickOutside(loc) {
                            self.dismiss(reason: "面板外点击(全局)")
                        }
                    }
                    return
                }
                if self.isShowingPersistentStrip {
                    guard !self.isPointInInteractiveRegion(loc, includeShrinkKeepAlive: false) else { return }
                    _ = self.endPersistentInteractionIfNeeded()
                    return
                }
                if self.isClickOutside(loc) {
                    self.dismiss(reason: "面板外点击(全局)")
                }
            }
        }

        escGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard event.keyCode == 53 else { return }
            guard let self else { return }
            // 同上：没东西可收时（常驻空闲）连 Task 都不排 ✓
            if Thread.isMainThread, !MainActor.assumeIsolated({ self.needsGlobalInteractionHandling }) {
                return
            }
            Task { @MainActor [weak self] in
                guard let self, self.isVisible else { return }
                if self.isContextMenuOpen {
                    self.dismissContextMenu(animated: true, resyncHover: true)
                    return
                }
                if self.isShowingPersistentStrip {
                    _ = self.endPersistentInteractionIfNeeded()
                    return
                }
                self.dismiss(reason: "Esc(全局)")
            }
        }

        escLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            if let self, self.isContextMenuOpen {
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self.dismissContextMenu(animated: true, resyncHover: true) }
                } else {
                    Task { @MainActor in self.dismissContextMenu(animated: true, resyncHover: true) }
                }
                return nil
            }
            if let self, self.isShowingPersistentStrip {
                // 常驻态 Esc 只收托盘/未启动段；没东西可收就把 Esc 还给前台 App ✓
                var consumed = false
                if Thread.isMainThread {
                    consumed = MainActor.assumeIsolated { self.endPersistentInteractionIfNeeded() }
                } else {
                    Task { @MainActor in _ = self.endPersistentInteractionIfNeeded() }
                }
                return consumed ? nil : event
            }
            Task { @MainActor [weak self] in
                guard let self, self.isVisible else { return }
                self.dismiss(reason: "Esc(本地)")
            }
            return nil
        }
    }

    /// 常驻态「点击/按键落到交互区外」：只在托盘开着或处于未启动段时收一下，返回是否真做了事。
    /// **绝不动常驻条带**（ADR-0018 方案 A）✓
    private func endPersistentInteractionIfNeeded() -> Bool {
        guard isShowingPersistentStrip, isVisible else { return false }
        let trayOpen = trayPanel?.isVisible == true
        guard trayOpen || showingLaunchSegment else { return false }
        endAlwaysOnInteraction(exitLaunchSegment: true)
        return true
    }

    /// 全局点击 / 全局 Esc 监听的主线程零 Task 预判：这一击/这一键**有没有可能让我们做任何事**。
    ///
    /// 判据与 `endPersistentInteractionIfNeeded` 完全同源：常驻态下只有「托盘开着 / 未启动段」
    /// 才可能被收（条带本身绝不动）；自动隐藏态一律返回 `true`（要跑完整的 dismiss 逻辑）。
    private var needsGlobalInteractionHandling: Bool {
        guard isVisible else { return false }
        if isContextMenuOpen { return true }
        guard isShowingPersistentStrip else { return true }
        return trayPanel?.isVisible == true || showingLaunchSegment
    }

    func removeMonitors() {
        if let m = outsideLocalClickMonitor { NSEvent.removeMonitor(m) }
        outsideLocalClickMonitor = nil
        if let m = outsideGlobalClickMonitor { NSEvent.removeMonitor(m) }
        outsideGlobalClickMonitor = nil
        if let m = escGlobalMonitor { NSEvent.removeMonitor(m) }
        escGlobalMonitor = nil
        if let m = escLocalMonitor { NSEvent.removeMonitor(m) }
        escLocalMonitor = nil
    }

    private func isClickOutside(_ point: CGPoint) -> Bool {
        let trayRect = (trayPanel?.isVisible == true) ? currentTrayContentRect : nil
        return OutsideClickRule.isOutside(
            point: point,
            panelContent: currentStripContentRect,
            trayContent: trayRect
        )
    }

    func startClickGateTimerIfNeeded() {
        // hoverPollTimer 已经以 60Hz 调用 syncPanelMousePassthrough，禁止并行再起第二个 60Hz Timer 争抢 ignoresMouseEvents
        guard hoverPollTimer == nil else { return }
        guard clickGateTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateStripClickGate()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        clickGateTimer = timer
    }

    func stopClickGateTimer() {
        clickGateTimer?.invalidate()
        clickGateTimer = nil
    }

    /// 精确点击穿透门（2026-11-25 实机病例：`shadowPadStrip = 108pt` 透明呼吸区拦截环外点击）：
    /// - 仅当面板可见、非退场且**指针真正落在玻璃内容区内**时，才允许对应 NSPanel 接收鼠标事件；
    /// - 指针在内容区外（含 108pt / 96pt 阴影呼吸区、增删动效包络余量、环与窗口间的缝隙）时，
    ///   一律置 `ignoresMouseEvents = true`，让 WindowServer 直接把点击/滚动透传给底层 App，零像素误伤 ✓
    /// - 当鼠标位于托盘内容区内且不在条带内容区内时，条带自然保持 `true`、托盘为 `false`，不互挡 ✓
    func syncPanelMousePassthrough(at mouse: CGPoint = NSEvent.mouseLocation) {
        if isFileDragHoveringStrip && NSEvent.pressedMouseButtons == 0 {
            handleStripFileDragExited()
            return
        }
        guard isVisible, !isExitingStrip else {
            if stripPanel?.ignoresMouseEvents == false { stripPanel?.ignoresMouseEvents = true }
            if trayPanel?.ignoresMouseEvents == false { trayPanel?.ignoresMouseEvents = true }
            if contextMenuPanel?.ignoresMouseEvents == false { contextMenuPanel?.ignoresMouseEvents = true }
            return
        }
        let inStrip = (stripPanel?.isVisible == true) && (currentStripContentRect?.contains(mouse) ?? false)
        let inTray = (trayPanel?.isVisible == true) && (currentTrayContentRect?.contains(mouse) ?? false)
        let inContextMenu = isContextMenuOpen
            && (contextMenuPanel?.isVisible == true)
            && (currentContextMenuContentRect?.contains(mouse) ?? false)
        let dragNearStrip = (NSEvent.pressedMouseButtons != 0)
            && (currentStripContentRect?.insetBy(dx: -28, dy: -28).contains(mouse) ?? false)
        let stripShouldIgnore = !(inStrip || isFileDragHoveringStrip || dragNearStrip)
        let trayShouldIgnore = !inTray
        let contextMenuShouldIgnore = !inContextMenu
        if stripPanel?.ignoresMouseEvents != stripShouldIgnore {
            stripPanel?.ignoresMouseEvents = stripShouldIgnore
        }
        if trayPanel?.ignoresMouseEvents != trayShouldIgnore {
            trayPanel?.ignoresMouseEvents = trayShouldIgnore
        }
        if contextMenuPanel?.ignoresMouseEvents != contextMenuShouldIgnore {
            contextMenuPanel?.ignoresMouseEvents = contextMenuShouldIgnore
        }
    }

    private func updateStripClickGate() {
        guard hoverPollTimer == nil else {
            stopClickGateTimer()
            return
        }
        syncPanelMousePassthrough()
    }

    // MARK: - 60Hz 几何 Hover 轮询（非激活 NSPanel 的 .onHover 在帧移动/淡入后会失灵）

    func startHoverPolling() {
        stopClickGateTimer()
        guard hoverPollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollHover()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverPollTimer = timer
    }

    func stopHoverPolling() {
        hoverPollTimer?.invalidate()
        hoverPollTimer = nil
        if isVisible, !isExitingStrip, trayPanel?.isVisible == true {
            startClickGateTimerIfNeeded()
        }
    }

    private enum StripHitTarget: Equatable {
        case none
        case tailToggle
        case trash
        case runningApp(Int)
        case launchApp(Int)
    }

    /// 废纸篓图标中心沿条带主轴的偏移（SwiftUI 与 AppKit 主轴同口径：距首端/顶端距离）。
    func trashCenterAlongAxis(in stripSize: CGSize) -> CGFloat {
        let mainLength = position.isVertical ? stripSize.height : stripSize.width
        return mainLength - metrics.rowPadX - metrics.trashAxisSpan(for: position) / 2
    }

    /// 与 `pollHover` 与 `handleStripMouseDown` 共用的条带几何命中计算（唯一来源）。
    private func stripHitTarget(at mouse: CGPoint) -> StripHitTarget {
        guard let stripRect = currentStripContentRect,
              stripRect.contains(mouse) else {
            return .none
        }
        let m = metrics
        // position.isVertical 时 AppKit Y 轴向上、第 0 格在 stripRect.maxY - rowPadX 向下排；
        // bottom 时第 0 格在 stripRect.minX + rowPadX 向右排。
        let offset = position.isVertical
            ? (stripRect.maxY - mouse.y)
            : (mouse.x - stripRect.minX)

        let itemCount = showingLaunchSegment ? launchables.count : groups.count
        let isMorphing = !showingLaunchSegment
            && !runningSlots.isEmpty
            && runningSlots.contains { $0.progress < 0.999 || $0.isExiting }
        let itemsSpan: CGFloat = if isMorphing {
            max(0, runningSlots.reduce(CGFloat.zero) { $0 + $1.progress } * m.pitch - m.iconGap)
        } else if itemCount > 0 {
            CGFloat(itemCount) * m.icon + CGFloat(max(itemCount - 1, 0)) * m.iconGap
        } else {
            m.emptyStripBodySpan
        }

        let hasToggle = showsTailToggleButton
        let hasTrash = showsTrashButton
        if hasToggle || hasTrash {
            let tailStart = m.rowPadX + itemsSpan + m.toggleGap + m.toggleDividerThickness + m.toggleGap
            var cursor = tailStart
            if hasToggle {
                let toggleEnd = cursor + m.toggleButtonSize
                if offset >= cursor && offset <= toggleEnd {
                    return .tailToggle
                }
                cursor = toggleEnd + m.tailItemGap
            }
            if hasTrash {
                let mainLength = position.isVertical ? stripRect.height : stripRect.width
                let trashStart = cursor - (hasToggle ? m.tailItemGap * 0.5 : 0)
                let trashEnd = mainLength
                if offset >= trashStart && offset <= trashEnd {
                    return .trash
                }
            }
        }

        if itemCount > 0 {
            let cellsStart = m.rowPadX - m.iconGap / 2
            let cellsEnd = m.rowPadX + itemsSpan + m.iconGap / 2
            if offset >= cellsStart && offset < cellsEnd {
                let rawIndex = Int(floor((offset - cellsStart) / m.pitch))
                let idx = min(max(rawIndex, 0), itemCount - 1)
                return showingLaunchSegment ? .launchApp(idx) : .runningApp(idx)
            }
        }

        return .none
    }

    /// 侧边芯片叠卡展开后的几何命中（60Hz hover 轮询与点击分发共用的唯一来源）。
    /// 为什么要有它：`DockFloatingPanel` 是非激活 NSPanel（`canBecomeKey = false`），展开时
    /// `trayPanel.setFrame` 刚改过窗口高度，AppKit/SwiftUI 的 `.onHover` tracking area 会滞后甚至丢事件
    /// ⇒ 展开后 hover 芯片压不动、点不动。这里按与 `DockSideChipStack` 完全同源的几何直接算命中。
    private func expandedSideChipHitIndex(at mouse: CGPoint) -> Int? {
        guard isVisible,
              isSideChipStackExpanded,
              position.isVertical,
              WindowLayout.current == .rail,
              let group = activeHoveredGroup,
              group.windows.count > 1,
              let trayRect = currentTrayContentRect,
              trayRect.contains(mouse) else {
            return nil
        }
        let m = metrics
        let count = group.windows.count
        let naturalListH = CGFloat(count) * m.chipH + CGFloat(max(count - 1, 0)) * m.chipRailGap
        // 可滚动情形（芯片总高超出展开高度）交给 SwiftUI 的 `ScrollView` + `.onTapGesture` 自己处理：
        // 滚动偏移不在几何模型里，硬算必然错位，这里直接放弃兜底。
        let geom = m.sideRailGeometry(
            windows: group.windows,
            maxHeight: trayAvailableSize.height,
            expanded: true
        )
        guard naturalListH <= geom.expandedListHeight + 0.5 else { return nil }

        // AppKit 全局坐标 Y 轴向上：芯片列第 0 枚胶囊的上沿 = 托盘内容顶边
        // 往下 `trayPadTop`（内边距）+ `slotHeight`（预览卡槽）+ `sectionGap`（卡与芯片列间距）；
        // 水平方向保持组内稳定的展开列芯片宽 `geom.chipWidth`，避免切到窄窗时横向命中带骤缩甩出指针产生吸附/失灵感。
        let chipsTopY = trayRect.maxY - m.trayPadTop - geom.slotHeight - geom.sectionGap
        let hitChipW = geom.chipWidth
        let chipMinX: CGFloat = position == .right
            ? (trayRect.maxX - m.trayPadX - hitChipW)
            : (trayRect.minX + m.trayPadX)
        guard mouse.x >= chipMinX, mouse.x <= chipMinX + hitChipW else { return nil }

        let dy = chipsTopY - mouse.y
        guard dy >= 0, dy < naturalListH else { return nil }
        let rawIndex = Int(dy / m.chipRailStep)
        // 只吃「芯片胶囊自身高度 + 半个间距」的范围，芯片列下方的留白不算命中
        let inChip = dy - CGFloat(rawIndex) * m.chipRailStep
        guard inChip <= m.chipH + m.chipRailGap / 2 else { return nil }
        return min(max(rawIndex, 0), count - 1)
    }

    private func handleStripRightMouseDown(at loc: CGPoint) -> Bool {
        switch stripHitTarget(at: loc) {
        case .trash:
            presentTrashContextMenu(at: loc)
            return true
        case .runningApp(let idx):
            guard groups.indices.contains(idx) else { return false }
            let group = groups[idx]
            presentRunningAppContextMenu(for: group, at: loc)
            return true
        case .launchApp(let idx):
            guard launchables.indices.contains(idx) else { return false }
            let app = launchables[idx]
            presentLaunchableAppContextMenu(for: app, at: loc)
            return true
        case .tailToggle, .none:
            return false
        }
    }

    private func handleStripMouseDown(at mouse: CGPoint) -> Bool {
        guard !isExitingStrip else { return false }
        // 若指针落在托盘内容区内（不重叠条带），放行给托盘视图处理卡片/芯片点击
        if trayPanel?.isVisible == true,
           let trayRect = currentTrayContentRect,
           trayRect.contains(mouse),
           !(currentStripContentRect?.contains(mouse) ?? false) {
            return false
        }
        switch stripHitTarget(at: mouse) {
        case .tailToggle:
            toggleLaunchSegment()
            return true
        case .trash:
            // 废纸篓仅支持拖拽丢弃/推盘与右键菜单，禁用左键点击以避免反复冷建访达窗口的延迟与焦点牵连
            return true
        case .runningApp(let idx):
            confirmApp(at: idx)
            return true
        case .launchApp(let idx):
            if launchables.indices.contains(idx) {
                launchApp(launchables[idx])
                return true
            }
            return false
        case .none:
            return false
        }
    }

    func pollHover() {
        guard isVisible, !isExitingStrip else { return }
        let mouse = NSEvent.mouseLocation
        if isContextMenuOpen {
            alwaysOnLeaveStartedAt = nil
            syncPanelMousePassthrough(at: mouse)
            pollContextMenuHover(at: mouse)
            return
        }
        if isFileDragHoveringStrip && NSEvent.pressedMouseButtons == 0 {
            handleStripFileDragExited()
        }
        if isFileDragHoveringStrip {
            alwaysOnLeaveStartedAt = nil
            syncPanelMousePassthrough(at: mouse)
            return
        }
        syncPanelMousePassthrough(at: mouse)
        if stripShrinkKeepAliveRect != nil,
           (currentStripContentRect?.contains(mouse) == true)
            || (trayPanel?.isVisible == true && currentTrayContentRect?.contains(mouse) == true) {
            stripShrinkKeepAliveRect = nil
        }
        let now = CFAbsoluteTimeGetCurrent()
        let previousMousePoint = lastMousePoint
        lastMousePoint = mouse

        // 常驻态：只有「指针真在条带内容区内」或「托盘开着且指针在交互区内」才算**活跃交互**；
        // 仅仅停在条带外那圈 8pt 近场环里不算 —— 否则近场环就变成“60Hz 永动机”✗（P3 续航）
        // 离区超过 0.26s ⇒ 收托盘、清 hover、停定时器与直播流，退回真正的 0Hz 空闲（条带本身不动）✓
        // 宽限期内**冻结 hover 状态**（别把托盘提前抡掉）：0.26s 正是 `DockTriggerMachine` 的离区宽限。
        if isShowingPersistentStrip {
            let trayOpen = trayPanel?.isVisible == true
            let insideStrip = currentStripContentRect?.contains(mouse) ?? false
            let activeInteraction = insideStrip || (trayOpen && isPointInInteractiveRegion(mouse))

            if activeInteraction {
                alwaysOnLeaveStartedAt = nil
            } else {
                if alwaysOnLeaveStartedAt == nil {
                    alwaysOnLeaveStartedAt = now
                }
                if let startedAt = alwaysOnLeaveStartedAt, now - startedAt >= Self.alwaysOnLeaveGrace {
                    endAlwaysOnInteraction(exitLaunchSegment: false)
                    return
                }
                // 指针已在条带外：托盘没开、也不在未启动段、没有任何 hover 目标
                // ⇒ 没什么可等的，立刻停掉 60Hz 轮询，真正退回 0Hz（指针再靠近会由近场监听唤醒）✓
                if !trayOpen, !showingLaunchSegment, hoveredAppIndex == nil,
                   hoveredLaunchIndex == nil, !hoveredTailToggle, !hoveredTrash,
                   !isContextMenuOpen, !isFileDragHoveringStrip {
                    stopHoverPolling()
                }
                return
            }
        }

        // 指针本帧是否真的在「朝托盘方向推进」：纯沿条带横向/纵向平移或停住都不算推进，
        // 避免斜向起手后再沿条带慢滑时把宽限无限续命。
        let isAdvancing: Bool = previousMousePoint.map { previous in
            switch position {
            case .bottom: return (mouse.y - previous.y) >= 0.4
            case .left:   return (mouse.x - previous.x) >= 0.4
            case .right:  return (previous.x - mouse.x) >= 0.4
            }
        } ?? true

        // 若指针正落在 currentTrayContentRect 内，保持当前 hoveredAppIndex 不变（绝不清空托盘）
        if trayPanel?.isVisible == true,
           let trayRect = currentTrayContentRect,
           trayRect.contains(mouse) {
            // 已经进托盘 ⇒ 上一段「斜向移入」判定结束，清掉宽限态避免跨段残留
            if diagonalHoldStartedAt != nil || lastSafeAnchorPoint != nil {
                resetDiagonalGuard()
            }
            if hoveredTailToggle { hoveredTailToggle = false }
            if hoveredTrash { hoveredTrash = false }
            if hoveredLaunchIndex != nil { hoveredLaunchIndex = nil }
            // 侧边芯片叠卡几何兜底触发：防止非激活 NSPanel 内 SwiftUI .onHover 漏触发；
            // 仅当指针落入下方芯片叠卡区时展开，停在上方预览卡时不展开、展开后回上方也不收起。
            if position.isVertical,
               WindowLayout.current == .rail,
               !isSideChipStackExpanded,
               let group = activeHoveredGroup,
               group.windows.count > 1 {
                let geom = metrics.sideRailGeometry(
                    windows: group.windows,
                    maxHeight: trayAvailableSize.height,
                    expanded: isSideChipStackExpanded
                )
                let stackBandH = metrics.trayPadBottom + geom.collapsedListHeight + geom.sectionGap * 0.5
                let selIdx = min(max(selectedWindowIndex, 0), max(geom.cardSizes.count - 1, 0))
                let activeChipW = geom.cardSizes.indices.contains(selIdx)
                    ? metrics.sideChipWidth(forCardWidth: geom.cardSizes[selIdx].width)
                    : geom.chipWidth
                let stackMinX: CGFloat = position == .right
                    ? (trayRect.maxX - metrics.trayPadX - activeChipW)
                    : (trayRect.minX + metrics.trayPadX)
                if mouse.y <= trayRect.minY + stackBandH,
                   mouse.x >= stackMinX - 8,
                   mouse.x <= stackMinX + activeChipW + 8 {
                    expandSideChipStack()
                }
            }
            // 展开态芯片几何兜底：非激活 NSPanel 内 SwiftUI `.onHover` 在 `setFrame` 撑高后
            // 会滞后/丢事件 ⇒ 60Hz 轮询自己按几何算「鼠标压在第几枚芯片上」，命中即切选中窗。
            if let idx = expandedSideChipHitIndex(at: mouse) {
                hoverWindow(at: idx)
            }
            return
        }

        // Safe-Triangle 防误串：托盘在场、且已有一个被 hover 的图标时，从它斜向移往托盘途中
        // 压到隔壁图标不立刻抢切（详见 `shouldHoldDiagonalApproach`）。
        let trayApproachRect = (trayPanel?.isVisible == true) ? currentTrayContentRect : nil
        let canHoldForTray = (trayApproachRect != nil) && (hoveredAppIndex != nil)

        switch stripHitTarget(at: mouse) {
        case .tailToggle:
            if hoveredLaunchIndex != nil { hoveredLaunchIndex = nil }
            if hoveredTrash { hoveredTrash = false }
            if !hoveredTailToggle {
                if canHoldForTray,
                   let trayRect = trayApproachRect,
                   shouldHoldDiagonalApproach(at: mouse, trayRect: trayRect, now: now, isAdvancing: isAdvancing) {
                    return
                }
                hoveredTailToggle = true
                Haptics.fire(.hoverAppRow, trace: "程序坞未启动入口")
                diagonalHoldStartedAt = nil
            }
        case .trash:
            if hoveredLaunchIndex != nil { hoveredLaunchIndex = nil }
            if hoveredTailToggle { hoveredTailToggle = false }
            if !hoveredTrash {
                if canHoldForTray,
                   let trayRect = trayApproachRect,
                   shouldHoldDiagonalApproach(at: mouse, trayRect: trayRect, now: now, isAdvancing: isAdvancing) {
                    return
                }
                hoverApp(at: nil)
                hoveredTrash = true
                Haptics.fire(.hoverAppRow, trace: "程序坞废纸篓")
                diagonalHoldStartedAt = nil
            }
        case .runningApp(let idx):
            if hoveredTailToggle { hoveredTailToggle = false }
            if hoveredTrash { hoveredTrash = false }
            if hoveredAppIndex != idx {
                if canHoldForTray,
                   let trayRect = trayApproachRect,
                   shouldHoldDiagonalApproach(at: mouse, trayRect: trayRect, now: now, isAdvancing: isAdvancing) {
                    // 宽限期内保持当前图标与托盘不动（绝不切格）
                    return
                }
                hoverApp(at: idx)
                lastSafeAnchorPoint = mouse
                diagonalHoldStartedAt = nil
            } else {
                // 指针就压在「当前 hovered 图标自身」上 ⇒ 这个位置是斜向移入的合法起点
                lastSafeAnchorPoint = mouse
            }
        case .launchApp(let idx):
            if hoveredTailToggle { hoveredTailToggle = false }
            if hoveredTrash { hoveredTrash = false }
            if hoveredLaunchIndex != idx {
                hoveredLaunchIndex = idx
                Haptics.fire(.hoverAppRow, trace: "程序坞未启动App")
            }
        case .none:
            if hoveredTailToggle { hoveredTailToggle = false }
            if hoveredTrash { hoveredTrash = false }
            if hoveredLaunchIndex != nil { hoveredLaunchIndex = nil }
        }
    }

    // MARK: - 外部文件拖拽投放

    private struct ResolvedAppDropTarget {
        let target: DockAppDropState.Target
        let appName: String
        let appURL: URL
        let bundleID: String?
        let runningPID: pid_t?
        let isSelf: Bool
    }

    private func preferredAppDropOperation(for sourceMask: NSDragOperation) -> NSDragOperation {
        if sourceMask.contains(.generic) { return .generic }
        if sourceMask.contains(.copy) { return .copy }
        return sourceMask
    }

    private func resolveRunningAppDropTarget(at index: Int) -> ResolvedAppDropTarget? {
        guard groups.indices.contains(index) else { return nil }
        let group = groups[index]
        let pid = group.pid
        let runningApp: NSRunningApplication? = pid > 0 ? NSRunningApplication(processIdentifier: pid) : nil
        let bundleID = group.bundleID ?? runningApp?.bundleIdentifier
        let appURL = runningApp?.bundleURL
            ?? bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        guard let appURL else { return nil }
        let isSelf = (pid > 0 && pid == ProcessInfo.processInfo.processIdentifier)
            || (bundleID != nil && bundleID == Bundle.main.bundleIdentifier)
        return ResolvedAppDropTarget(
            target: .running(pid: pid),
            appName: group.appName,
            appURL: appURL,
            bundleID: bundleID,
            runningPID: pid > 0 ? pid : nil,
            isSelf: isSelf
        )
    }

    private func resolveLaunchableAppDropTarget(at index: Int) -> ResolvedAppDropTarget? {
        guard launchables.indices.contains(index) else { return nil }
        let app = launchables[index]
        let runningApp: NSRunningApplication? = (app.runningPID ?? 0) > 0
            ? NSRunningApplication(processIdentifier: app.runningPID!)
            : nil
        let canonicalBundleID: String? = app.bundleID
            ?? runningApp?.bundleIdentifier
            ?? (!app.path.isEmpty ? Bundle(path: app.path)?.bundleIdentifier : nil)
            ?? (!app.id.hasPrefix("running-") && !app.id.hasPrefix("/") ? app.id : nil)
        let appURL: URL? = runningApp?.bundleURL
            ?? (!app.path.isEmpty ? URL(fileURLWithPath: app.path) : nil)
            ?? canonicalBundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        guard let appURL else { return nil }
        let isSelf = ((app.runningPID ?? 0) > 0 && app.runningPID == ProcessInfo.processInfo.processIdentifier)
            || (canonicalBundleID != nil && canonicalBundleID == Bundle.main.bundleIdentifier)
        return ResolvedAppDropTarget(
            target: .launchable(id: app.id),
            appName: app.name,
            appURL: appURL,
            bundleID: canonicalBundleID,
            runningPID: (app.runningPID ?? 0) > 0 ? app.runningPID : nil,
            isSelf: isSelf
        )
    }

    private func clearTrashDragHighlightOnly() {
        if trashDropAction != .none { trashDropAction = .none }
        if hoveredTrash { hoveredTrash = false }
        lastTrashDropHapticAction = .none
    }

    private func clearTailToggleSpringLoad(resetVisited: Bool) {
        if isDragHoveringTailToggle { isDragHoveringTailToggle = false }
        if hoveredTailToggle { hoveredTailToggle = false }
        tailToggleSpringLoadWork?.cancel()
        tailToggleSpringLoadWork = nil
        if resetVisited { tailToggleSpringLoadedThisVisit = false }
    }

    func handleStripFileDragUpdated(_ context: DockDragContext) -> NSDragOperation {
        guard isVisible, !isExitingStrip else {
            if isFileDragHoveringStrip {
                handleStripFileDragExited()
            }
            return []
        }
        if isContextMenuOpen {
            clearContextMenuState()
        }
        guard let stripRect = currentStripContentRect, stripRect.contains(context.screenPoint) else {
            if isFileDragHoveringStrip { isFileDragHoveringStrip = false }
            clearTrashDragHighlightOnly()
            clearAppFileDropState(resetCache: false)
            if hoveredTailToggle { hoveredTailToggle = false }
            syncPanelMousePassthrough(at: context.screenPoint)
            return []
        }
        guard !context.urls.isEmpty else {
            clearTrashDragHighlightOnly()
            clearAppFileDropState(resetCache: false)
            if hoveredTailToggle { hoveredTailToggle = false }
            return []
        }
        isFileDragHoveringStrip = true
        alwaysOnLeaveStartedAt = nil
        stripPanel?.ignoresMouseEvents = false
        if hoveredAppIndex != nil { hoverApp(at: nil) }
        if trayPanel?.isVisible == true { hideTray() }

        switch stripHitTarget(at: context.screenPoint) {
        case .trash:
            guard showsTrashButton else {
                clearTrashDragHighlightOnly()
                clearAppFileDropState(resetCache: false)
                if hoveredTailToggle { hoveredTailToggle = false }
                return []
            }
            clearAppFileDropState(resetCache: false)
            if hoveredTailToggle { hoveredTailToggle = false }
            let (action, _) = trashService.classifyDraggedURLs(context.urls)
            guard action != .none else {
                clearTrashDragHighlightOnly()
                return []
            }
            if hoveredLaunchIndex != nil { hoveredLaunchIndex = nil }
            if !hoveredTrash { hoveredTrash = true }
            if lastTrashDropHapticAction != action {
                lastTrashDropHapticAction = action
                Haptics.fire(.hoverAppRow, trace: "废纸篓拖拽悬停")
            }
            if trashDropAction != action {
                trashDropAction = action
            }
            if case .eject = action {
                return .generic
            }
            return .move

        case .runningApp(let idx):
            clearTrashDragHighlightOnly()
            clearTailToggleSpringLoad(resetVisited: true)
            guard let resolved = resolveRunningAppDropTarget(at: idx) else {
                if activeAppDrop != nil { activeAppDrop = nil }
                lastAppDropHapticTarget = nil
                return []
            }
            return evaluateAppDropHover(resolved: resolved, context: context)

        case .launchApp(let idx):
            clearTrashDragHighlightOnly()
            clearTailToggleSpringLoad(resetVisited: true)
            guard let resolved = resolveLaunchableAppDropTarget(at: idx) else {
                if activeAppDrop != nil { activeAppDrop = nil }
                lastAppDropHapticTarget = nil
                return []
            }
            return evaluateAppDropHover(resolved: resolved, context: context)

        case .tailToggle:
            guard showsTailToggleButton else {
                clearTrashDragHighlightOnly()
                clearAppFileDropState(resetCache: false)
                if hoveredTailToggle { hoveredTailToggle = false }
                return []
            }
            clearTrashDragHighlightOnly()
            if activeAppDrop != nil { activeAppDrop = nil }
            lastAppDropHapticTarget = nil
            if hoveredLaunchIndex != nil { hoveredLaunchIndex = nil }
            if !tailToggleSpringLoadedThisVisit {
                if !isDragHoveringTailToggle {
                    isDragHoveringTailToggle = true
                    hoveredTailToggle = true
                    Haptics.fire(.hoverAppRow, trace: "拖拽悬停2x2切换")
                }
            } else {
                if isDragHoveringTailToggle { isDragHoveringTailToggle = false }
                if !hoveredTailToggle { hoveredTailToggle = true }
            }
            if !tailToggleSpringLoadedThisVisit && tailToggleSpringLoadWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.tailToggleSpringLoadWork = nil
                        guard self.isVisible,
                              !self.isExitingStrip,
                              self.isFileDragHoveringStrip,
                              self.isDragHoveringTailToggle else { return }
                        self.tailToggleSpringLoadedThisVisit = true
                        self.toggleLaunchSegment()
                    }
                }
                tailToggleSpringLoadWork = work
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + DockAppFileDropPolicy.tailToggleSpringLoadDelay,
                    execute: work
                )
            }
            return []

        case .none:
            clearTrashDragHighlightOnly()
            clearAppFileDropState(resetCache: false)
            if hoveredTailToggle { hoveredTailToggle = false }
            return []
        }
    }

    private func evaluateAppDropHover(
        resolved: ResolvedAppDropTarget,
        context: DockDragContext
    ) -> NSDragOperation {
        let isForceOpen = NSEvent.modifierFlags.contains([.command, .option])
        let (decision, _) = appFileDropService.evaluate(
            urls: context.urls,
            dragSessionToken: context.pasteboardChangeCount,
            targetAppURL: resolved.appURL,
            isTargetSelf: resolved.isSelf,
            isForceOpen: isForceOpen
        )
        guard decision.isAccepted else {
            if activeAppDrop != nil { activeAppDrop = nil }
            lastAppDropHapticTarget = nil
            return []
        }
        let state = DockAppDropState(
            target: resolved.target,
            appName: resolved.appName,
            appURL: resolved.appURL,
            bundleID: resolved.bundleID,
            runningPID: resolved.runningPID,
            decision: decision
        )
        if hoveredLaunchIndex != nil { hoveredLaunchIndex = nil }
        if hoveredTailToggle { hoveredTailToggle = false }
        if hoveredTrash { hoveredTrash = false }
        if activeAppDrop != state {
            activeAppDrop = state
        }
        if lastAppDropHapticTarget != state.target {
            lastAppDropHapticTarget = state.target
            Haptics.fire(.hoverAppRow, trace: "应用图标拖拽悬停")
        }
        return preferredAppDropOperation(for: context.sourceOperationMask)
    }

    func handleStripFileDragExited() {
        isFileDragHoveringStrip = false
        clearTrashDragHighlightOnly()
        clearAppFileDropState(resetCache: true)
        if hoveredTailToggle { hoveredTailToggle = false }
        syncPanelMousePassthrough()
    }

    func handleStripFileDrop(_ context: DockDragContext) -> Bool {
        let target = stripHitTarget(at: context.screenPoint)
        isFileDragHoveringStrip = false

        switch target {
        case .trash:
            clearAppFileDropState(resetCache: true)
            guard isVisible, !isExitingStrip, showsTrashButton else {
                clearTrashDragHighlightOnly()
                syncPanelMousePassthrough()
                return false
            }

            let (action, _) = trashService.classifyDraggedURLs(context.urls)
            clearTrashDragHighlightOnly()
            syncPanelMousePassthrough()

            guard action != .none else { return false }

            trashService.performDrop(urls: context.urls) { [weak self] result in
                guard let self else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch result {
                    case .success:
                        Haptics.fire(.hoverPreviewThumb, trace: "废纸篓投放")
                    case .failure(let error):
                        glog("[程序坞废纸篓] 投放失败: \(error.localizedDescription)")
                        if self.isVisible {
                            self.showTrashFeedback("无法完成操作：\(error.localizedDescription)")
                        } else {
                            DispatchQueue.main.async {
                                let alert = NSAlert()
                                alert.alertStyle = .warning
                                alert.messageText = "无法完成废纸篓操作"
                                alert.informativeText = error.localizedDescription
                                alert.addButton(withTitle: "好")
                                alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
                                NSApp.activate(ignoringOtherApps: true)
                                alert.runModal()
                            }
                        }
                    }
                }
            }
            return true

        case .runningApp(let idx):
            guard isVisible, !isExitingStrip, let resolved = resolveRunningAppDropTarget(at: idx) else {
                clearTrashDragHighlightOnly()
                clearAppFileDropState(resetCache: true)
                syncPanelMousePassthrough()
                return false
            }
            return performAppDrop(resolved: resolved, context: context)

        case .launchApp(let idx):
            guard isVisible, !isExitingStrip, let resolved = resolveLaunchableAppDropTarget(at: idx) else {
                clearTrashDragHighlightOnly()
                clearAppFileDropState(resetCache: true)
                syncPanelMousePassthrough()
                return false
            }
            return performAppDrop(resolved: resolved, context: context)

        case .tailToggle, .none:
            clearTrashDragHighlightOnly()
            clearAppFileDropState(resetCache: true)
            if hoveredTailToggle { hoveredTailToggle = false }
            syncPanelMousePassthrough()
            return false
        }
    }

    private func performAppDrop(
        resolved: ResolvedAppDropTarget,
        context: DockDragContext
    ) -> Bool {
        let isForceOpen = NSEvent.modifierFlags.contains([.command, .option])
        let (_, acceptedURLs) = appFileDropService.evaluate(
            urls: context.urls,
            dragSessionToken: context.pasteboardChangeCount,
            targetAppURL: resolved.appURL,
            isTargetSelf: resolved.isSelf,
            isForceOpen: isForceOpen
        )
        clearTrashDragHighlightOnly()
        clearAppFileDropState(resetCache: true)
        syncPanelMousePassthrough()

        guard !acceptedURLs.isEmpty else { return false }

        Haptics.fire(.hoverPreviewThumb, trace: "应用图标文件投放")
        if resolved.runningPID == nil, let bundleID = resolved.bundleID {
            notifyUserLaunched(bundleID: bundleID, preferredDisplayID: activeDisplayID)
        }
        let appName = resolved.appName
        appFileDropService.openFiles(acceptedURLs, withApplicationAt: resolved.appURL) { result in
            if case .failure(let error) = result {
                glog("[程序坞拖放] 用 \(appName) 打开文件失败: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "无法用「\(appName)」打开项目"
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: "好")
                    alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
            }
        }

        if !isShowingPersistentStrip && isVisible {
            dismiss(reason: "拖放文件到应用打开")
        } else if isShowingPersistentStrip {
            endAlwaysOnInteraction(exitLaunchSegment: true)
        }
        return true
    }

    // MARK: - Safe-Triangle 防误串（斜向移入托盘不误切隔壁图标）

    /// 返回 true 表示「本帧不要切图标」：指针正沿 triangle 斜向推进到当前托盘里。
    ///
    /// 三条分支：
    /// - 不在 triangle 内（纯沿条带横扫 / 远离托盘 / 偏出锥区）⇒ 立刻返回 false，调用方保持 0ms 瞬时切格；
    /// - 刚进宽限 ⇒ 记时，本帧不切；
    /// - 已超 `diagonalHoldGraceLimit` 且指针停住 ⇒ 用户真的停在隔壁图标上，放行切格并清宽限态。
    private func shouldHoldDiagonalApproach(
        at point: CGPoint,
        trayRect: CGRect,
        now: CFAbsoluteTime,
        isAdvancing: Bool
    ) -> Bool {
        guard let anchor = lastSafeAnchorPoint,
              DockLayoutGeometry.isPointInTrayApproachTriangle(
                point: point,
                anchor: anchor,
                trayRect: trayRect,
                position: position
              ) else {
            diagonalHoldStartedAt = nil
            return false
        }

        if diagonalHoldStartedAt == nil {
            diagonalHoldStartedAt = now
        }
        guard let startedAt = diagonalHoldStartedAt else { return false }
        let elapsed = now - startedAt
        // 还在斜向推进 ⇒ 一直保持；已经停住 ⇒ 只给 0.18s 宽限
        if isAdvancing || elapsed <= Self.diagonalHoldGraceLimit {
            return true
        }
        diagonalHoldStartedAt = nil
        return false
    }

    /// 重置 Safe-Triangle 防误串状态（开局 / 收局 / 收起托盘 / 进出托盘段时调用，避免跨局残留 anchor）。
    func resetDiagonalGuard() {
        lastSafeAnchorPoint = nil
        diagonalHoldStartedAt = nil
        lastMousePoint = nil
    }
}
