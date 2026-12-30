import AppKit
import GlanceCore
import SwiftUI

extension DockController {
    // MARK: - 交互动作

    func hoverApp(at index: Int?) {
        guard isVisible, !showingLaunchSegment else { return }
        guard let index, groups.indices.contains(index) else {
            if hoveredAppIndex != nil {
                hoveredAppIndex = nil
                Haptics.cancelPending()
            }
            if selectedWindowIndex != 0 { selectedWindowIndex = 0 }
            if isSideChipStackExpanded { isSideChipStackExpanded = false }
            hideTray()
            return
        }

        let changed = hoveredAppIndex != index
        if changed {
            hoveredAppIndex = index
            if selectedWindowIndex != 0 { selectedWindowIndex = 0 }
            if isSideChipStackExpanded { isSideChipStackExpanded = false }
            Haptics.fire(.hoverAppRow, trace: "程序坞App")
        }

        let group = groups[index]
        guard !group.windows.isEmpty else {
            hideTray()
            return
        }

        if changed, let first = group.windows.first, !first.isMinimized {
            // 悬停即后台预热目标窗的 AXUIElement，点击瞬间跳过 50~150ms 的 kAXWindowsAttribute 扫描 ✓
            WindowFocuser.prewarmAXElement(pid: first.pid, wid: first.wid)
        }

        // 0ms 回填已有热帧；若有冷窗既无热帧又无快照，立即零延迟补拍（仅补缺失窗，避免停在 App 图标兜底）
        prefillCachedLiveFrames(for: group)
        let coldWindows = group.windows.filter {
            !$0.isMinimized
                && LivePreviewPool.shared.box(for: $0.wid).image == nil
                && Snapshotter.shared.cache[$0.wid] == nil
        }
        if !coldWindows.isEmpty {
            Snapshotter.shared.precapture(coldWindows, onlyMissing: true)
        }
        if let screen = activeScreen {
            updateTray(for: index, on: screen, syncLive: false)
        }
        scheduleLiveCaptureAfterHoverSettle(for: group, appIndex: index)
    }

    func expandSideChipStack() {
        guard isVisible,
              position.isVertical,
              WindowLayout.current == .rail,
              !isSideChipStackExpanded,
              let group = activeHoveredGroup,
              group.windows.count > 1 else {
            return
        }
        // 快路径：侧边多窗托盘已按展开高度预分配 `trayPanel` 与 `trayContentSize`，
        // 展开瞬间零 `setFrame`、零 `updateTray`、零 `syncLivePreview`，纯 GPU 弹簧滑出 ✓
        if let expandedRect = expandedSideTrayContentRect {
            currentTrayContentRect = expandedRect
            isSideChipStackExpanded = true
            syncPanelMousePassthrough()
            return
        }
        guard let appIdx = hoveredAppIndex, let screen = activeScreen else { return }
        let anchoredTopY = currentTrayContentRect?.maxY
        isSideChipStackExpanded = true
        updateTray(for: appIdx, on: screen, anchoredTopY: anchoredTopY, syncLive: false)
    }

    func hoverWindow(at index: Int) {
        guard let group = activeHoveredGroup, !group.windows.isEmpty else {
            if selectedWindowIndex != 0 { selectedWindowIndex = 0 }
            return
        }
        let next = min(max(index, 0), group.windows.count - 1)
        if selectedWindowIndex != next {
            selectedWindowIndex = next
            Haptics.fire(.hoverPreviewThumb, trace: "程序坞窗口")
            let target = group.windows[next]
            if !target.isMinimized {
                WindowFocuser.prewarmAXElement(pid: target.pid, wid: target.wid)
            }
            // 底部轨道槽宽随当前卡宽变化：在包络内只更新落点与交互命中区，零 `trayPanel.setFrame`；
            // 侧边轨道尺寸在组内恒定，无需动布局（芯片纹丝不动）✓
            if WindowLayout.current == .rail,
               !position.isVertical,
               let appIdx = hoveredAppIndex,
               let screen = activeScreen {
                if !updateBottomRailPlacementInEnvelope(for: appIdx, group: group, on: screen) {
                    updateTray(for: appIdx, on: screen)
                }
            } else {
                syncLivePreview(for: group)
            }
        }
    }

    func toggleLaunchSegment() {
        guard isVisible else { return }
        let toLaunch = (segmentFlipAngle != 0) ? !segmentFlipTarget : !showingLaunchSegment
        Haptics.fire(.ringSwap, trace: "程序坞换段")

        hoveredAppIndex = nil
        hoveredLaunchIndex = nil
        hoveredTailToggle = false
        hoveredTrash = false
        if activeAppDrop != nil { activeAppDrop = nil }
        lastAppDropHapticTarget = nil
        if isDragHoveringTailToggle { isDragHoveringTailToggle = false }
        tailToggleSpringLoadWork?.cancel()
        tailToggleSpringLoadWork = nil
        selectedWindowIndex = 0
        isSideChipStackExpanded = false
        hideTray()

        if toLaunch {
            let unlaunched = DockAppsProvider.launchables(excluding: effectiveRunningSet())
            if let displayID = activeDisplayID,
               let screen = activeScreen ?? Self.screen(for: displayID) {
                let unfiltered = currentUnfilteredGroups(for: displayID, on: screen)
                launchables = applyWindowlessPartition(ordered: unfiltered, unlaunched: unlaunched).launchables
            } else {
                launchables = unlaunched
            }
        } else {
            syncRunningSlotsImmediately()
        }

        stripMorphGeneration &+= 1
        stripMorphStartWork?.cancel()
        stripMorphStartWork = nil
        stripMorphFinishWork?.cancel()
        stripMorphFinishWork = nil
        stripMorphTargetWindowFrame = nil

        segmentFlipGeneration &+= 1
        segmentFlipMidWork?.cancel()
        segmentFlipMidWork = nil
        segmentFlipFinishWork?.cancel()
        segmentFlipFinishWork = nil

        guard !DebugFlags.noSegmentAnim,
              hasRevealedInSession,
              !isEnteringStrip,
              !isExitingStrip,
              let panel = stripPanel,
              let screen = activeScreen else {
            segmentFlipTarget = toLaunch
            if segmentFlipAngle != 0 {
                var instant = Transaction()
                instant.disablesAnimations = true
                withTransaction(instant) {
                    segmentFlipAngle = 0
                }
            }
            showingLaunchSegment = toLaunch
            if let screen = activeScreen {
                layoutAndShowStrip(on: screen)
                pollHover()
            }
            return
        }

        let targetItemCount = toLaunch ? launchables.count : groups.count
        let hasToggle = !launchables.isEmpty || toLaunch
        let hasTrash = showsTrashButton
        let targetMetrics = DockMetrics.fitted(
            visibleSize: screen.visibleFrame.size,
            position: position,
            itemCount: targetItemCount,
            hasToggle: hasToggle,
            hasTrash: hasTrash,
            trayWindows: activeHoveredGroup?.windows ?? [],
            layout: WindowLayout.current,
            sideStackExpanded: isSideChipStackExpanded
        )
        let targetContentSize = targetMetrics.stripContentSize(
            itemCount: targetItemCount,
            position: position,
            hasToggle: hasToggle,
            hasTrash: hasTrash
        )
        let targetContentRect = DockLayoutGeometry.stripContentRect(
            contentSize: targetContentSize,
            position: position,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame
        )
        let targetWindowFrame = targetContentRect.insetBy(
            dx: -targetMetrics.shadowPadStrip,
            dy: -targetMetrics.shadowPadStrip
        )

        let oldWindowFrame = panel.frame
        let envW = max(oldWindowFrame.width, targetWindowFrame.width)
        let envH = max(oldWindowFrame.height, targetWindowFrame.height)
        let envelopeFrame: CGRect
        switch position {
        case .bottom:
            envelopeFrame = CGRect(
                x: targetWindowFrame.midX - envW / 2,
                y: targetWindowFrame.minY,
                width: envW,
                height: envH
            )
        case .left:
            envelopeFrame = CGRect(
                x: targetWindowFrame.minX,
                y: targetWindowFrame.midY - envH / 2,
                width: envW,
                height: envH
            )
        case .right:
            envelopeFrame = CGRect(
                x: targetWindowFrame.maxX - envW,
                y: targetWindowFrame.midY - envH / 2,
                width: envW,
                height: envH
            )
        }

        stripMorphTargetWindowFrame = targetWindowFrame
        panel.setFrame(envelopeFrame, display: true)
        panel.orderFrontRegardless()
        updateStripContentRect(targetContentRect, preserveShrinkCorridor: hasRevealedInSession)
        syncPanelMousePassthrough()
        if isShowingPersistentStrip { syncWindowReserveGuard() }

        let flipGen = segmentFlipGeneration
        segmentFlipTarget = toLaunch
        let halfSec = MotionPolicy.reduced
            ? 0.08
            : max(0.04, Double(DebugFlags.ringFlipDurationMs) / 2000)
        let isExpanding = position.isVertical
            ? (targetContentSize.height > stripContentSize.height)
            : (targetContentSize.width > stripContentSize.width)
        let glassDuration = isExpanding ? max(0.20, halfSec * 2.1) : max(0.22, halfSec * 2.4)
        let glassCurve: Animation = isExpanding
            ? .easeOut(duration: glassDuration)
            : .easeInOut(duration: glassDuration)
        let sign: Double = toLaunch ? 1 : -1

        withAnimation(MotionPolicy.animation(.easeIn(duration: halfSec), reduced: halfSec)) {
            segmentFlipAngle = sign * PanelMetrics.ringFlipLimit
        }
        withAnimation(MotionPolicy.animation(glassCurve, reduced: 0.16)) {
            stripContentSize = targetContentSize
        }

        let midWork = DispatchWorkItem { [weak self] in
            guard let self,
                  flipGen == self.segmentFlipGeneration,
                  self.isVisible,
                  !self.isExitingStrip else { return }
            self.segmentFlipMidWork = nil
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                self.showingLaunchSegment = toLaunch
                self.metrics = targetMetrics
                self.stripHostingView?.pad = targetMetrics.shadowPadStrip
                self.segmentFlipAngle = -sign * PanelMetrics.ringFlipLimit
            }
            withAnimation(MotionPolicy.animation(.easeOut(duration: halfSec), reduced: halfSec)) {
                self.segmentFlipAngle = 0
            }
            if isTraceEnabled {
                let targetName = toLaunch ? "未启动环(\(self.launchables.count))" : "运行环(\(self.groups.count))"
                glog("[Dock] 切换段 → \(targetName) · 缩窗保活=\(self.stripShrinkKeepAliveRect != nil)")
            }
        }
        segmentFlipMidWork = midWork
        DispatchQueue.main.asyncAfter(deadline: .now() + halfSec, execute: midWork)

        let finishWork = DispatchWorkItem { [weak self] in
            guard let self, flipGen == self.segmentFlipGeneration else { return }
            self.segmentFlipMidWork = nil
            self.segmentFlipFinishWork = nil
            if let finalFrame = self.stripMorphTargetWindowFrame {
                self.stripPanel?.setFrame(finalFrame, display: false)
            }
            self.stripMorphTargetWindowFrame = nil
            self.pollHover()
        }
        segmentFlipFinishWork = finishWork
        DispatchQueue.main.asyncAfter(
            deadline: .now() + max(halfSec * 2, glassDuration) + 0.04,
            execute: finishWork
        )
    }

    /// 更新当前条带内容矩形，并在自动隐藏态条带缩短甩出指针时自动建立沿边过渡保活走廊。
    func updateStripContentRect(_ newRect: CGRect, preserveShrinkCorridor: Bool = true) {
        let previousBase: CGRect?
        if let existing = stripShrinkKeepAliveRect, let prev = currentStripContentRect {
            previousBase = existing.union(prev)
        } else {
            previousBase = stripShrinkKeepAliveRect ?? currentStripContentRect
        }
        currentStripContentRect = newRect
        guard preserveShrinkCorridor, !isShowingPersistentStrip, isVisible, !isExitingStrip else {
            stripShrinkKeepAliveRect = nil
            return
        }
        let mouse = NSEvent.mouseLocation
        if newRect.contains(mouse) {
            stripShrinkKeepAliveRect = nil
        } else if let previousBase {
            stripShrinkKeepAliveRect = DockLayoutGeometry.shrinkKeepAliveRect(
                previousStripRect: previousBase,
                newStripRect: newRect,
                pointer: mouse
            )
        } else {
            stripShrinkKeepAliveRect = nil
        }
    }

    /// 点击确认前 0ms 瞬收预览托盘与自动隐藏条带 + 延后拆 SCStream：
    /// 2026-11-27 实测（N=361）：Panel（先 orderOut + 0 并发停流）AX raise 中位 31–51ms / 零 500ms 尖峰；
    /// 旧版 Dock 留着 `.popUpMenu` 条带跑 120Hz `setFrameOrigin` 且在 t=0ms 并发 `SCStream.stopCapture()`，
    /// 令同 4 个 App 全部慢 2×（中位 58–97ms）且 Chrome P90 飙到 530ms、连带冻住主线程 510–532ms ✗。
    /// 现在在 `WindowFocuser.focus` 之前即刻：
    ///   ① 取消未落地的悬停起流/补拍，立刻落闸静音直播流并把 `stopCapture()` 推迟 250ms；
    ///   ② 自动隐藏态把托盘与条带双双 `orderOut(nil)`（切焦窗口内零可见 popUpMenu 窗、零主线程 WindowServer 动画 IPC）✓
    private func prepareInstantFocusHandoff() {
        liveCaptureDebounceWork?.cancel()
        liveCaptureDebounceWork = nil
        LivePreviewPool.shared.stopAll(reason: "程序坞确认切换", owner: .dock, deferStreamTeardown: 0.25)
        stopTrayAnimation()
        trayPanel?.alphaValue = 0
        trayPanel?.orderOut(nil)
        trayPanel?.ignoresMouseEvents = true
        if !isShowingPersistentStrip {
            stopStripAnimation()
            stripPanel?.alphaValue = 0
            stripPanel?.orderOut(nil)
            stripPanel?.ignoresMouseEvents = true
        }
    }

    func confirmWindow(_ window: WindowRecord) {
        let bid = groups.first(where: { $0.pid == window.pid })?.bundleID
        MruEvidence.shared.bump(window.pid, bundleID: bid)
        if let screen = activeScreen {
            ScreenRecency.shared.record(pid: window.pid, bundleID: bid, on: screen)
        }
        prepareInstantFocusHandoff()
        WindowFocuser.focus(window: window)
        if isShowingPersistentStrip {
            endAlwaysOnInteraction(exitLaunchSegment: true, deferStreamTeardown: 0.25)
        } else {
            dismiss(reason: "点击窗口确认", instantTrayHide: true)
        }
    }

    func confirmApp(at index: Int) {
        guard groups.indices.contains(index) else { return }
        let group = groups[index]
        let screen = activeScreen
        let targetWindow: WindowRecord?
        if !group.windows.isEmpty {
            let winIdx = (hoveredAppIndex == index && group.windows.indices.contains(selectedWindowIndex))
                ? selectedWindowIndex
                : 0
            targetWindow = group.windows[winIdx]
        } else {
            targetWindow = nil
        }

        // 先 0ms 清场（关窗 + 静音流且延后拆 SCStream），再立刻发 WindowServer 抬窗 ✓
        if group.pid > 0 {
            MruEvidence.shared.bump(group.pid, bundleID: group.bundleID)
            if let screen {
                ScreenRecency.shared.record(pid: group.pid, bundleID: group.bundleID, on: screen)
            }
        }
        prepareInstantFocusHandoff()
        if let targetWindow {
            WindowFocuser.focus(window: targetWindow)
        } else if group.pid <= 0 {
            if let bid = group.bundleID,
               let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                   .first(where: { !$0.isTerminated }) {
                app.activate(options: .activateAllWindows)
            } else if let bid = group.bundleID,
                      let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: config)
            }
        } else if let app = NSRunningApplication(processIdentifier: group.pid), app.bundleURL == nil {
            app.activate(options: .activateAllWindows)
        } else {
            WindowFocuser.focusWindowlessApp(pid: group.pid, contextScreen: screen)
        }

        if isShowingPersistentStrip {
            endAlwaysOnInteraction(exitLaunchSegment: true, deferStreamTeardown: 0.25)
        } else {
            dismiss(reason: "点击应用确认", instantTrayHide: true)
        }
    }

    /// 按 PID 确认（**渲染槽专用**：动画期间同一个下标可能对应正在退出的幽灵槽或新 App，
    /// 只有 PID 能保证不点错；也不存在「槽位下标越出 groups」的越界风险）✓
    func confirmApp(pid: pid_t) {
        guard let index = groups.firstIndex(where: { $0.pid == pid }) else { return }
        confirmApp(at: index)
    }

    func launchApp(_ app: DockAppsProvider.LaunchableApp) {
        if let pid = app.runningPID {
            let screen = activeScreen
            WindowFocuser.focusWindowlessApp(pid: pid, contextScreen: screen)
            if isShowingPersistentStrip {
                endAlwaysOnInteraction(exitLaunchSegment: true)
            } else {
                dismiss(reason: "唤起后台无窗应用(\(app.name))")
            }
            return
        }
        let bundleID = app.id.hasPrefix("/")
            ? (Bundle(path: app.path)?.bundleIdentifier ?? app.id)
            : app.id
        recordPreferredPeekDisplay(activeDisplayID, forBundleID: bundleID)
        attentionMonitor.notifyUserLaunched(bundleID: bundleID)
        DockAppsProvider.launch(at: app.path)
        if isShowingPersistentStrip {
            endAlwaysOnInteraction(exitLaunchSegment: true)
        } else {
            dismiss(reason: "启动未运行应用(\(app.name))")
        }
    }

    // MARK: - 布局与窗口装配

    private func buildStripPanelIfNeeded() {
        guard stripPanel == nil else { return }
        let panel = DockFloatingPanel(level: .popUpMenu)
        let hosting = ClickThroughHostingView(rootView: DockStripView(controller: self))
        hosting.pad = metrics.shadowPadStrip
        hosting.autoresizingMask = [.width, .height]
        let dropHost = DockDropHostView(contentView: hosting)
        dropHost.autoresizingMask = [.width, .height]
        dropHost.onDragUpdated = { [weak self] context in
            guard let self else { return [] }
            return MainActor.assumeIsolated {
                self.handleStripFileDragUpdated(context)
            }
        }
        dropHost.onDragExited = { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.handleStripFileDragExited()
            }
        }
        dropHost.onPerformDrop = { [weak self] context in
            guard let self else { return false }
            return MainActor.assumeIsolated {
                self.handleStripFileDrop(context)
            }
        }
        panel.contentView = dropHost
        panel.contentMinSize = .zero
        stripPanel = panel
        stripHostingView = hosting
        stripDropHostView = dropHost
    }

    private func buildTrayPanelIfNeeded() {
        guard trayPanel == nil else { return }
        let trayLevel = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)
        let panel = DockFloatingPanel(level: trayLevel)
        let hosting = ClickThroughHostingView(rootView: DockTrayView(controller: self, snapshotter: Snapshotter.shared))
        hosting.pad = metrics.shadowPadPop
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        panel.contentMinSize = .zero
        trayPanel = panel
        trayHostingView = hosting
    }

    func layoutAndShowStrip(on screen: NSScreen) {
        cancelStripIdleReclaim()
        buildStripPanelIfNeeded()
        // 常驻/老行为的窗口层级与 Space 归属在这里统一切换（两种运行态的唯一分叉点）✓
        applyPanelChrome()
        let effectiveLaunch = (segmentFlipMidWork != nil) ? segmentFlipTarget : showingLaunchSegment
        let itemCount = effectiveLaunch ? launchables.count : groups.count
        let hasToggle = !launchables.isEmpty || effectiveLaunch
        let hasTrash = showsTrashButton
        let trayWindows = activeHoveredGroup?.windows ?? []
        let updatedMetrics = DockMetrics.fitted(
            visibleSize: screen.visibleFrame.size,
            position: position,
            itemCount: itemCount,
            hasToggle: hasToggle,
            hasTrash: hasTrash,
            trayWindows: trayWindows,
            layout: WindowLayout.current,
            sideStackExpanded: isSideChipStackExpanded
        )

        let contentSize = updatedMetrics.stripContentSize(
            itemCount: itemCount,
            position: position,
            hasToggle: hasToggle,
            hasTrash: hasTrash
        )

        let contentRect = DockLayoutGeometry.stripContentRect(
            contentSize: contentSize,
            position: position,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame
        )

        let windowFrame = contentRect.insetBy(
            dx: -updatedMetrics.shadowPadStrip,
            dy: -updatedMetrics.shadowPadStrip
        )

        // ★ 增删/换段动效在途：几何由 `transitionVisibleStripGroups` 或 `toggleLaunchSegment` 自己驱动。
        //   只要这次算的落点就是它的目标 ⇒ 尺寸 / 窗框一步都不能动，否则整段动画被瞬间跳到终点 ✗
        if let morphTarget = stripMorphTargetWindowFrame,
           Self.frameIsClose(morphTarget, windowFrame) {
            if segmentFlipMidWork == nil {
                if metrics != updatedMetrics { metrics = updatedMetrics }
                stripHostingView?.pad = updatedMetrics.shadowPadStrip
            }
            syncPanelMousePassthrough()
            return
        }
        // 非 morph 路径（以及中途改了位置 / 尺寸 / 屏参而被放弃的那次 morph）：
        // 渲染槽立即同步成 `groups`（没有幽灵槽），再正常落位 ✓
        syncRunningSlotsImmediately()

        if metrics != updatedMetrics { metrics = updatedMetrics }
        if stripContentSize != contentSize { stripContentSize = contentSize }
        updateStripContentRect(contentRect, preserveShrinkCorridor: hasRevealedInSession)
        // 条带内容区变了 ⇒ 占位厚度跟着变（图标增减 / 位置切换 / 屏参变化都会走到这里）
        if isShowingPersistentStrip { syncWindowReserveGuard() }
        stripHostingView?.pad = updatedMetrics.shadowPadStrip

        guard let panel = stripPanel else { return }
        if !hasRevealedInSession {
            hasRevealedInSession = true
            let startFrame: CGRect
            let startAlpha: CGFloat
            if panel.isVisible, panel.alphaValue > 0.02,
               screen.frame.intersects(panel.frame) {
                // 同一块屏上从退场途中无缝接力滑回：只沿滑入轴继承当前位置，非滑入轴（侧边锁 Y / 底部锁 X）
                // 严格对齐新 `windowFrame`，防止名单增减改了高度后斜向滑入 ✓
                let resumeOrigin = position.isVertical
                    ? CGPoint(x: panel.frame.origin.x, y: windowFrame.origin.y)
                    : CGPoint(x: windowFrame.origin.x, y: panel.frame.origin.y)
                startFrame = CGRect(origin: resumeOrigin, size: windowFrame.size)
                startAlpha = panel.alphaValue
            } else {
                startFrame = offEdgeFrame(
                    for: windowFrame,
                    contentSize: contentSize,
                    position: position
                )
                startAlpha = 0
            }
            panel.setFrame(startFrame, display: true)
            panel.alphaValue = startAlpha
            panel.orderFrontRegardless()
            syncPanelMousePassthrough()
            animateStrip(
                from: startFrame,
                to: windowFrame,
                fromAlpha: startAlpha,
                toAlpha: 1,
                duration: 0.22,
                entering: true,
                generation: openGeneration,
                completion: nil
            )
        } else if isEnteringStrip {
            // ★★ 2026-11-27 实机病例（久置后贴边唤起，侧边 Dock 从斜上方滑出）：
            //   兜底/旧缓存先以较短条带起跑（AppKit 坐标系下短条带居中 `origin.y` 更高），
            //   20~50ms 后真枚举落地变高（`windowFrame.origin.y` 更低）；旧代码只改了
            //   `animTargetFrame` 和 `animStartFrame.size`，把 `animStartFrame.origin.y` 留在高处，
            //   于是 120Hz 插值把整条 Dock 从右上斜着拽到正右 ✗
            //   ⇒ 非滑入轴（侧边锁 Y、底部锁 X）同步钉死到 `windowFrame.origin`，并把当前窗框同步齐平，
            //     保证全程严格纯水平/纯垂直平移入场 ✓
            animTargetFrame = windowFrame
            animStartFrame.size = windowFrame.size
            if position.isVertical {
                animStartFrame.origin.y = windowFrame.origin.y
                let snappedOrigin = CGPoint(x: panel.frame.origin.x, y: windowFrame.origin.y)
                panel.setFrame(CGRect(origin: snappedOrigin, size: windowFrame.size), display: false)
            } else {
                animStartFrame.origin.x = windowFrame.origin.x
                let snappedOrigin = CGPoint(x: windowFrame.origin.x, y: panel.frame.origin.y)
                panel.setFrame(CGRect(origin: snappedOrigin, size: windowFrame.size), display: false)
            }
            syncPanelMousePassthrough()
        } else {
            panel.setFrame(windowFrame, display: true)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            syncPanelMousePassthrough()
        }
    }

    private struct TrayGroupLayout {
        let metrics: DockMetrics
        let availableSize: CGSize
        let panelLayoutRect: CGRect
        let activeContentRect: CGRect
        let expandedSideRect: CGRect?
        let targetContentSize: CGSize
    }

    func resetFluidEnvelopeState() {
        if isFluidEnvelopeActive { isFluidEnvelopeActive = false }
        if trayEnvelopeSize != .zero { trayEnvelopeSize = .zero }
        if trayTargetOriginInEnvelope != .zero { trayTargetOriginInEnvelope = .zero }
        if trayTargetContentSize != .zero { trayTargetContentSize = .zero }
        currentEnvelopeContentRect = nil
        lastEnvelopePosition = nil
        lastEnvelopeDisplayID = nil
        envelopeCache = nil
    }

    private func makeEnvelopeCacheKey(
        displayID: CGDirectDisplayID?,
        screen: NSScreen,
        stripRect: CGRect,
        shadowPadPop: CGFloat
    ) -> EnvelopeCacheKey {
        EnvelopeCacheKey(
            position: position,
            displayID: displayID,
            visibleFrame: screen.visibleFrame,
            screenFrame: screen.frame,
            stripRect: stripRect,
            stripContentSize: stripContentSize,
            isDockTrayCentered: Keys.isDockTrayCentered,
            showsTailToggleButton: showsTailToggleButton,
            showsTrashButton: showsTrashButton,
            preferredStripScale: DockMetrics.preferredStripScale,
            preferredTrayScale: DockMetrics.preferredTrayScale,
            iconClearance: UserDefaults.standard.object(forKey: Keys.panelIconClearance) as? Double,
            shadowPadPop: shadowPadPop,
            groups: groups.map { group in
                EnvelopeGroupSignature(
                    pid: group.pid,
                    windows: group.windows.map { win in
                        EnvelopeWindowSignature(
                            wid: win.wid,
                            width: Int(win.bounds.width.rounded()),
                            height: Int(win.bounds.height.rounded())
                        )
                    }
                )
            }
        )
    }

    private func applyFluidEnvelope(
        _ envelope: DockTraySlideGeometry.EnvelopePlan,
        activeLayout: TrayGroupLayout,
        wasVisible: Bool,
        wasFluidEnvelopeActive: Bool,
        displayID: CGDirectDisplayID?
    ) -> CGRect {
        let placement = DockTraySlideGeometry.placement(
            of: activeLayout.panelLayoutRect,
            inside: envelope.envelopeContentRect
        )
        let shouldSnapSlide = !wasVisible
            || !wasFluidEnvelopeActive
            || lastEnvelopePosition != position
            || lastEnvelopeDisplayID != displayID
        if shouldSnapSlide {
            traySlideEpoch &+= 1
        }
        lastEnvelopePosition = position
        lastEnvelopeDisplayID = displayID
        currentEnvelopeContentRect = envelope.envelopeContentRect
        if !isFluidEnvelopeActive { isFluidEnvelopeActive = true }
        if trayEnvelopeSize != envelope.envelopeContentRect.size {
            trayEnvelopeSize = envelope.envelopeContentRect.size
        }
        if trayTargetContentSize != activeLayout.targetContentSize {
            trayTargetContentSize = activeLayout.targetContentSize
        }
        if trayTargetOriginInEnvelope != placement.swiftUIOrigin {
            trayTargetOriginInEnvelope = placement.swiftUIOrigin
        }
        if trayContentSize != activeLayout.targetContentSize {
            trayContentSize = activeLayout.targetContentSize
        }
        return envelope.envelopeWindowFrame
    }

    private func updateBottomRailPlacementInEnvelope(
        for appIndex: Int,
        group: AppGroup,
        on screen: NSScreen
    ) -> Bool {
        guard isFluidEnvelopeActive,
              let envelopeContentRect = currentEnvelopeContentRect,
              let stripRect = currentStripContentRect,
              trayPanel?.isVisible == true else {
            return false
        }
        let avail = metrics.trayMaxAvailableSize(
            visibleSize: screen.visibleFrame.size,
            stripSize: stripContentSize,
            position: position
        )
        if trayAvailableSize != avail { trayAvailableSize = avail }
        let size = metrics.trayContentSize(
            windows: group.windows,
            layout: .rail,
            position: position,
            maxSize: avail,
            selectedIndex: selectedWindowIndex,
            sideStackExpanded: false
        )
        let anchor: CGFloat = Keys.isDockTrayCentered
            ? stripRect.midX
            : metrics.iconCenterAlongAxis(
                at: appIndex,
                itemCount: groups.count,
                stripRect: stripRect,
                position: position
            )
        let trayRect = DockLayoutGeometry.trayContentRect(
            traySize: size,
            stripRect: stripRect,
            anchorCenterAlongAxis: anchor,
            position: position,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame
        )
        let placement = DockTraySlideGeometry.placement(of: trayRect, inside: envelopeContentRect)
        currentTrayContentRect = trayRect
        if trayContentSize != size { trayContentSize = size }
        if trayTargetContentSize != size { trayTargetContentSize = size }
        if trayTargetOriginInEnvelope != placement.swiftUIOrigin {
            trayTargetOriginInEnvelope = placement.swiftUIOrigin
        }
        syncPanelMousePassthrough()
        syncLivePreview(for: group)
        return true
    }

    private func computeTrayGroupLayout(
        for group: AppGroup,
        at appIndex: Int,
        itemCount: Int,
        stripRect: CGRect,
        screen: NSScreen,
        layout: WindowLayout,
        selectedIndex: Int,
        sideStackExpanded: Bool,
        anchoredTopY: CGFloat?,
        forEnvelopeBounds: Bool
    ) -> TrayGroupLayout {
        let isSideMultiRail = position.isVertical && layout == .rail && group.windows.count > 1
        let groupMetrics = DockMetrics.fitted(
            visibleSize: screen.visibleFrame.size,
            position: position,
            itemCount: itemCount,
            hasToggle: showsTailToggleButton,
            hasTrash: showsTrashButton,
            trayWindows: group.windows,
            layout: layout,
            sideStackExpanded: isSideMultiRail ? true : sideStackExpanded
        )
        let avail = groupMetrics.trayMaxAvailableSize(
            visibleSize: screen.visibleFrame.size,
            stripSize: stripContentSize,
            position: position
        )
        let anchor: CGFloat = Keys.isDockTrayCentered
            ? (position.isVertical ? stripRect.midY : stripRect.midX)
            : groupMetrics.iconCenterAlongAxis(
                at: appIndex,
                itemCount: itemCount,
                stripRect: stripRect,
                position: position
            )

        if isSideMultiRail {
            // 侧边多窗芯片叠卡：一次性按「展开态」尺寸预分配 `trayPanel` 与 `trayContentSize`（顶部对齐），
            // 收起态把 `currentTrayContentRect` 限制在上方收起区，使下方透明余量 100% 透传给底层 App；
            // 悬停展开时无需 `setFrame` 重建 IOSurface，也不再把底边图标的预览卡猛拽上移 ✓
            let collapsedSize = groupMetrics.trayContentSize(
                windows: group.windows,
                layout: layout,
                position: position,
                maxSize: avail,
                selectedIndex: selectedIndex,
                sideStackExpanded: false
            )
            let expandedSize = groupMetrics.trayContentSize(
                windows: group.windows,
                layout: layout,
                position: position,
                maxSize: avail,
                selectedIndex: selectedIndex,
                sideStackExpanded: true
            )

            var baseCollapsedRect = DockLayoutGeometry.trayContentRect(
                traySize: collapsedSize,
                stripRect: stripRect,
                anchorCenterAlongAxis: anchor,
                position: position,
                screenFrame: screen.frame,
                visibleFrame: screen.visibleFrame
            )
            let pad: CGFloat = 12
            let collapsedGeom = groupMetrics.sideRailGeometry(
                windows: group.windows,
                maxHeight: avail.height,
                expanded: false
            )
            let extraTailH = max(0, collapsedGeom.listHeight - groupMetrics.chipH)
            if extraTailH > 0 {
                let minColY = screen.visibleFrame.minY + pad
                let maxColY = max(minColY, screen.visibleFrame.maxY - pad - collapsedSize.height)
                baseCollapsedRect.origin.y = min(max(baseCollapsedRect.origin.y - extraTailH / 2, minColY), maxColY)
            }

            let targetTopY = anchoredTopY ?? baseCollapsedRect.maxY
            let minExpY = screen.visibleFrame.minY + pad
            let maxExpY = max(minExpY, screen.visibleFrame.maxY - pad - expandedSize.height)
            let expandedOriginY = min(max(targetTopY - expandedSize.height, minExpY), maxExpY)
            let expandedRect = CGRect(
                x: baseCollapsedRect.minX,
                y: expandedOriginY,
                width: expandedSize.width,
                height: expandedSize.height
            )
            let collapsedRect = CGRect(
                x: expandedRect.minX,
                y: expandedRect.maxY - collapsedSize.height,
                width: collapsedSize.width,
                height: collapsedSize.height
            )
            return TrayGroupLayout(
                metrics: groupMetrics,
                availableSize: avail,
                panelLayoutRect: expandedRect,
                activeContentRect: sideStackExpanded ? expandedRect : collapsedRect,
                expandedSideRect: expandedRect,
                targetContentSize: expandedSize
            )
        }

        let size: CGSize
        if forEnvelopeBounds, layout == .rail, !position.isVertical, group.windows.count > 1 {
            size = groupMetrics.bottomRailEnvelopeContentSize(windows: group.windows)
        } else {
            size = groupMetrics.trayContentSize(
                windows: group.windows,
                layout: layout,
                position: position,
                maxSize: avail,
                selectedIndex: selectedIndex,
                sideStackExpanded: sideStackExpanded
            )
        }
        var trayRect = DockLayoutGeometry.trayContentRect(
            traySize: size,
            stripRect: stripRect,
            anchorCenterAlongAxis: anchor,
            position: position,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame
        )
        if let anchoredTopY {
            let pad: CGFloat = 12
            let minAllowedY = screen.visibleFrame.minY + pad
            let maxAllowedY = max(minAllowedY, screen.visibleFrame.maxY - pad - size.height)
            let desiredY = anchoredTopY - size.height
            trayRect.origin.y = min(max(desiredY, minAllowedY), maxAllowedY)
        }
        return TrayGroupLayout(
            metrics: groupMetrics,
            availableSize: avail,
            panelLayoutRect: trayRect,
            activeContentRect: trayRect,
            expandedSideRect: nil,
            targetContentSize: size
        )
    }

    func updateTray(
        for appIndex: Int,
        on screen: NSScreen,
        anchoredTopY: CGFloat? = nil,
        syncLive: Bool = true
    ) {
        guard groups.indices.contains(appIndex),
              let stripRect = currentStripContentRect else {
            hideTray()
            return
        }
        let group = groups[appIndex]
        guard !group.windows.isEmpty else {
            hideTray()
            return
        }

        cancelTrayIdleReclaim()
        let wasVisible = (trayPanel?.isVisible == true)
            && (currentTrayContentRect != nil)
            && !isExitingStrip
        let wasFluidEnvelopeActive = isFluidEnvelopeActive

        buildTrayPanelIfNeeded()
        applyPanelChrome()
        let layout = WindowLayout.current
        let itemCount = groups.count
        let activeLayout = computeTrayGroupLayout(
            for: group,
            at: appIndex,
            itemCount: itemCount,
            stripRect: stripRect,
            screen: screen,
            layout: layout,
            selectedIndex: selectedWindowIndex,
            sideStackExpanded: isSideChipStackExpanded,
            anchoredTopY: anchoredTopY,
            forEnvelopeBounds: false
        )
        let updatedMetrics = activeLayout.metrics
        if metrics != updatedMetrics { metrics = updatedMetrics }
        if trayAvailableSize != activeLayout.availableSize { trayAvailableSize = activeLayout.availableSize }
        expandedSideTrayContentRect = activeLayout.expandedSideRect
        currentTrayContentRect = activeLayout.activeContentRect

        let targetFrame: CGRect
        if layout == .rail {
            let currentDisplayID = activeDisplayID ?? Self.displayID(of: screen)
            let cacheKey: EnvelopeCacheKey? = anchoredTopY == nil
                ? makeEnvelopeCacheKey(
                    displayID: currentDisplayID,
                    screen: screen,
                    stripRect: stripRect,
                    shadowPadPop: updatedMetrics.shadowPadPop
                )
                : nil

            if let cacheKey,
               let cached = envelopeCache,
               cached.key == cacheKey,
               cached.plan.envelopeContentRect.insetBy(dx: -0.5, dy: -0.5).contains(activeLayout.panelLayoutRect) {
                targetFrame = applyFluidEnvelope(
                    cached.plan,
                    activeLayout: activeLayout,
                    wasVisible: wasVisible,
                    wasFluidEnvelopeActive: wasFluidEnvelopeActive,
                    displayID: currentDisplayID
                )
            } else {
                var groupRects: [CGRect] = []
                groupRects.reserveCapacity(groups.count)
                for (idx, candidate) in groups.enumerated() where !candidate.windows.isEmpty {
                    if idx == appIndex, !(!position.isVertical && candidate.windows.count > 1) {
                        groupRects.append(activeLayout.panelLayoutRect)
                    } else {
                        let candidateLayout = computeTrayGroupLayout(
                            for: candidate,
                            at: idx,
                            itemCount: itemCount,
                            stripRect: stripRect,
                            screen: screen,
                            layout: .rail,
                            selectedIndex: 0,
                            sideStackExpanded: false,
                            anchoredTopY: (idx == appIndex) ? anchoredTopY : nil,
                            forEnvelopeBounds: true
                        )
                        groupRects.append(candidateLayout.panelLayoutRect)
                    }
                }

                if let envelope = DockTraySlideGeometry.envelope(
                    for: groupRects,
                    shadowPad: updatedMetrics.shadowPadPop
                ) {
                    if let cacheKey {
                        envelopeCache = EnvelopeCache(key: cacheKey, plan: envelope)
                    } else {
                        envelopeCache = nil
                    }
                    targetFrame = applyFluidEnvelope(
                        envelope,
                        activeLayout: activeLayout,
                        wasVisible: wasVisible,
                        wasFluidEnvelopeActive: wasFluidEnvelopeActive,
                        displayID: currentDisplayID
                    )
                } else {
                    resetFluidEnvelopeState()
                    if trayContentSize != activeLayout.targetContentSize {
                        trayContentSize = activeLayout.targetContentSize
                    }
                    targetFrame = activeLayout.panelLayoutRect
                        .insetBy(dx: -updatedMetrics.shadowPadPop, dy: -updatedMetrics.shadowPadPop)
                        .integral
                }
            }
        } else {
            resetFluidEnvelopeState()
            if trayContentSize != activeLayout.targetContentSize {
                trayContentSize = activeLayout.targetContentSize
            }
            targetFrame = activeLayout.panelLayoutRect
                .insetBy(dx: -updatedMetrics.shadowPadPop, dy: -updatedMetrics.shadowPadPop)
                .integral
        }

        trayHostingView?.pad = updatedMetrics.shadowPadPop
        if let cur = trayPanel?.frame, !Self.frameIsClose(cur, targetFrame) {
            trayPanel?.setFrame(targetFrame, display: false)
        }
        if !wasVisible {
            stopTrayAnimation()
            trayPanel?.alphaValue = 0
            trayPanel?.orderFrontRegardless()
            animateTrayFadeIn(generation: openGeneration)
        } else if trayAnimTimer == nil {
            trayPanel?.alphaValue = 1
        }

        startClickGateTimerIfNeeded()
        syncPanelMousePassthrough()
        if syncLive {
            syncLivePreview(for: group)
        }
    }

    /// 0ms 回填已有热帧（不触发任何 SCStream / SCScreenshotManager 系统调用）。
    private func prefillCachedLiveFrames(for group: AppGroup) {
        guard LivePreviewPool.enabled else { return }
        for w in group.windows where !w.isMinimized && LivePreviewPool.shared.box(for: w.wid).image == nil {
            if let cached = LivePreviewPool.shared.cachedFrame(for: w.wid) {
                LivePreviewPool.shared.box(for: w.wid).image = cached
            }
        }
    }

    /// 指针在同一个 App 图标驻留满 90ms 后发起实时流与过期快照刷新：
    /// 既挡住快速扫过 3~5 个图标时的并发起流风暴（2026-12-01 实测 45ms 会瞬间轰出 9 条并发 SCStream），
    /// 又配合 `setAccepting(true, gateDelay: 0)` 省去原先多余的 200ms 流闸惩罚 ✓
    private func scheduleLiveCaptureAfterHoverSettle(for group: AppGroup, appIndex: Int) {
        liveCaptureDebounceWork?.cancel()
        let gen = openGeneration
        let pid = group.pid
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.openGeneration == gen,
                  self.isVisible,
                  !self.showingLaunchSegment,
                  self.hoveredAppIndex == appIndex,
                  self.groups.indices.contains(appIndex),
                  self.groups[appIndex].pid == pid else { return }
            let latestGroup = self.groups[appIndex]
            Snapshotter.shared.precapture(latestGroup.windows, force: false)
            self.syncLivePreview(for: latestGroup)
        }
        liveCaptureDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09, execute: work)
    }

    private func syncLivePreview(for group: AppGroup) {
        guard isVisible, !showingLaunchSegment else {
            LivePreviewPool.shared.stopAll(reason: "程序坞托盘隐藏", owner: .dock)
            return
        }
        guard LivePreviewPool.enabled else { return }
        let selIdx = group.windows.indices.contains(selectedWindowIndex) ? selectedWindowIndex : 0
        // `.rail` 模式（多窗）场上只展示选中窗一张预览卡，严格只为这一扇非最小化选中窗同步 Live 流
        let targetWindows: [WindowRecord]
        if WindowLayout.current == .rail, group.windows.count > 1 {
            targetWindows = group.windows.indices.contains(selIdx) ? [group.windows[selIdx]] : []
        } else {
            targetWindows = group.windows
        }
        // 回填缓存热帧，减少快照→实时首帧过渡闪烁
        for w in targetWindows where !w.isMinimized && LivePreviewPool.shared.box(for: w.wid).image == nil {
            if let cached = LivePreviewPool.shared.cachedFrame(for: w.wid) {
                LivePreviewPool.shared.box(for: w.wid).image = cached
            }
        }
        let items = targetWindows.filter { !$0.isMinimized }.map { w in
            (wid: w.wid, aspect: w.aspect, box: metrics.thumbSize(real: w.bounds.size, aspect: w.aspect))
        }
        if items.isEmpty {
            LivePreviewPool.shared.stopAll(reason: "程序坞当前组无可见窗", owner: .dock)
        } else {
            let selectedWid = group.windows.indices.contains(selIdx)
                ? group.windows[selIdx].wid
                : items.first?.wid
            // ★ 2026-11-25 病例（直播预览在同一局里永久失效）：
            //   本次会话里滑过**无窗 App**（如无窗的微信）/ 最小化窗 / 切到未启动段，都会走上面的
            //   `stopAll(...)`；而 `stopAll` 会把池子的全局闸门 `isAccepting` 落成 `false`
            //   （它假定「面板散场了」，见 `LivePreviewPool.isAccepting` 的病例）。
            //   托盘其实还开着，再悬停到**有窗** App 时 `sync(...)` 全部被闸门**静默丢弃** ⇒
            //   整局的直播预览再也起不来，必须重新唤起托盘才好 ✗
            //   ⇒ 每次重新 sync 之前先把闸门抬起来（`open()` 里那次只覆盖第一次）✓
            LivePreviewPool.shared.setAccepting(true, owner: .dock, gateDelay: 0)
            LivePreviewPool.shared.sync(items, selected: selectedWid, owner: .dock, scale: screenScale)
        }
    }

    func hideTray(deferStreamTeardown: TimeInterval = 0) {
        liveCaptureDebounceWork?.cancel()
        liveCaptureDebounceWork = nil
        stopClickGateTimer()
        stopTrayAnimation()
        LivePreviewPool.shared.stopAll(reason: "程序坞收起托盘", owner: .dock, deferStreamTeardown: deferStreamTeardown)
        trayPanel?.alphaValue = 0
        trayPanel?.orderOut(nil)
        trayPanel?.ignoresMouseEvents = true
        currentTrayContentRect = nil
        expandedSideTrayContentRect = nil
        if trayContentSize != .zero { trayContentSize = .zero }
        resetFluidEnvelopeState()
        if isSideChipStackExpanded { isSideChipStackExpanded = false }
        syncPanelMousePassthrough()
        // 托盘不在了 ⇒ 斜向移入的宽限态一并作废（`toggleLaunchSegment` 也经由此处清理）
        resetDiagonalGuard()
        if let panel = trayPanel, panel.frame.size != Self.tinyBackingRect.size {
            scheduleTrayIdleReclaim(after: 20)
        }
    }

    // MARK: - 120Hz 登/退场动画（无边框 NSPanel 不走 NSAnimationContext.animator）

    func offEdgeFrame(
        for targetFrame: CGRect,
        contentSize: CGSize,
        position: DockPosition
    ) -> CGRect {
        let travelMargin: CGFloat = 22
        switch position {
        case .bottom:
            return targetFrame.offsetBy(dx: 0, dy: -(contentSize.height + travelMargin))
        case .left:
            return targetFrame.offsetBy(dx: -(contentSize.width + travelMargin), dy: 0)
        case .right:
            return targetFrame.offsetBy(dx: contentSize.width + travelMargin, dy: 0)
        }
    }

    func animateStrip(
        from startFrame: CGRect,
        to targetFrame: CGRect,
        fromAlpha: CGFloat,
        toAlpha: CGFloat,
        duration: Double,
        entering: Bool,
        trayFadeOutFromAlpha: CGFloat? = nil,
        trayFadeOutDuration: Double = 0.10,
        generation: Int,
        completion: (() -> Void)?
    ) {
        stopStripAnimation()
        isEnteringStrip = entering
        isExitingStrip = !entering
        animStartFrame = startFrame
        animTargetFrame = targetFrame
        animStartAlpha = fromAlpha
        animTargetAlpha = toAlpha
        animDuration = max(duration, 0.01)
        animStartedAt = CFAbsoluteTimeGetCurrent()

        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.openGeneration == generation else {
                    self?.stopStripAnimation()
                    return
                }
                guard let panel = self.stripPanel else {
                    self.stopStripAnimation()
                    completion?()
                    return
                }
                let elapsed = CFAbsoluteTimeGetCurrent() - self.animStartedAt
                let rawT = min(max(elapsed / self.animDuration, 0), 1)
                let eased: CGFloat = entering
                    ? CGFloat(1.0 - pow(1.0 - rawT, 3.4)) // ease-out quartic：起手敏捷、落地柔顺
                    : CGFloat(pow(rawT, 1.55))            // 起手即动、收尾干脆

                let s = self.animStartFrame
                let e = self.animTargetFrame
                let origin = CGPoint(
                    x: s.origin.x + (e.origin.x - s.origin.x) * eased,
                    y: s.origin.y + (e.origin.y - s.origin.y) * eased
                )
                let currentSize = panel.frame.size
                if abs(currentSize.width - e.size.width) > 0.5 || abs(currentSize.height - e.size.height) > 0.5 {
                    panel.setFrame(CGRect(origin: origin, size: e.size), display: false)
                } else {
                    panel.setFrameOrigin(origin)
                }

                let alphaT: CGFloat = entering
                    ? CGFloat(min(1.0, rawT * 2.4))
                    : CGFloat(rawT)
                panel.alphaValue = self.animStartAlpha + (self.animTargetAlpha - self.animStartAlpha) * alphaT

                if let trayStartAlpha = trayFadeOutFromAlpha,
                   let tray = self.trayPanel,
                   tray.isVisible {
                    let trayT = min(max(elapsed / max(trayFadeOutDuration, 0.01), 0), 1)
                    if trayT >= 1 {
                        tray.alphaValue = 0
                        tray.orderOut(nil)
                        tray.ignoresMouseEvents = true
                    } else {
                        tray.alphaValue = trayStartAlpha * CGFloat(1.0 - trayT)
                    }
                }

                if rawT >= 1 {
                    self.stopStripAnimation()
                    completion?()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        stripAnimTimer = timer
    }

    func stopStripAnimation() {
        stripAnimTimer?.invalidate()
        stripAnimTimer = nil
        isEnteringStrip = false
        isExitingStrip = false
    }

    private func animateTrayFadeIn(generation: Int) {
        stopTrayAnimation()
        let startedAt = CFAbsoluteTimeGetCurrent()
        let duration: Double = 0.11
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.openGeneration == generation, self.isVisible,
                      let panel = self.trayPanel else {
                    self?.stopTrayAnimation()
                    return
                }
                let t = min(max((CFAbsoluteTimeGetCurrent() - startedAt) / duration, 0), 1)
                panel.alphaValue = CGFloat(1.0 - pow(1.0 - t, 2.2))
                if t >= 1 {
                    panel.alphaValue = 1
                    self.stopTrayAnimation()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        trayAnimTimer = timer
    }

    func stopTrayAnimation() {
        trayAnimTimer?.invalidate()
        trayAnimTimer = nil
    }
}
