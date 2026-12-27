import AppKit
import GlanceCore
import SwiftUI

extension DockController {
    // MARK: - 应用与废纸篓右键菜单入口

    func presentRunningAppContextMenu(for snapshot: AppGroup, at screenPoint: CGPoint) {
        guard isVisible, !isExitingStrip else {
            clearContextMenuState()
            return
        }

        // 若派发那一拍内该应用已退出/移除，立即释放锁避免幽灵菜单。
        guard let group = groups.first(where: { $0.pid == snapshot.pid }) else {
            clearContextMenuState()
            return
        }

        let pid = group.pid
        let isNegativePID = pid <= 0
        let launchingSet = Set(launchingBundleIDsInOrder().map { $0.lowercased() })
        let isLaunching = isNegativePID || isLaunchingPlaceholderGroup(group, launchingSet: launchingSet)

        let runningApp: NSRunningApplication? = isNegativePID ? nil : NSRunningApplication(processIdentifier: pid)
        let bundleID = group.bundleID
        let isFinder = (bundleID == "com.apple.finder")
        let isSelf = (!isNegativePID && pid == ProcessInfo.processInfo.processIdentifier)
            || (bundleID != nil && bundleID == Bundle.main.bundleIdentifier)
        let bundleURL: URL? = runningApp?.bundleURL
            ?? bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        let isHidden = runningApp?.isHidden ?? false

        let state: DockAppContextMenuPolicy.AppState
        if isLaunching {
            state = .launching
        } else {
            let currentScreenWindows = group.windows.count
            let minimizedOnCurrentScreen = group.windows.filter(\.isMinimized).count
            let otherScreenWindows = countOtherScreenWindows(for: group)
            if currentScreenWindows == 0 && otherScreenWindows == 0 {
                state = .windowlessRunning(isHidden: isHidden)
            } else {
                state = .running(
                    currentScreenWindows: currentScreenWindows,
                    minimizedOnCurrentScreen: minimizedOnCurrentScreen,
                    otherScreenWindows: otherScreenWindows,
                    isHidden: isHidden
                )
            }
        }

        let input = DockAppContextMenuPolicy.Input(
            appName: group.appName,
            bundleID: bundleID,
            isFinder: isFinder,
            isSelf: isSelf,
            canRevealInFinder: bundleURL != nil,
            canHideFromLaunchables: false,
            state: state
        )
        let entries = DockAppContextMenuPolicy.build(for: input)
        let capturedWindows = group.windows
        let capturedScreen = activeScreen

        presentAppBubbleMenu(
            entries: entries,
            runningAnchorPID: pid,
            launchAnchorID: nil,
            at: screenPoint
        ) { [weak self] action in
            self?.executeRunningAppAction(
                action,
                pid: pid,
                windows: capturedWindows,
                isFinder: isFinder,
                isSelf: isSelf,
                bundleURL: bundleURL,
                contextScreen: capturedScreen
            )
        }
    }

    func presentLaunchableAppContextMenu(for snapshot: DockAppsProvider.LaunchableApp, at screenPoint: CGPoint) {
        guard isVisible, !isExitingStrip else {
            clearContextMenuState()
            return
        }

        guard let app = launchables.first(where: { $0.id == snapshot.id }) else {
            clearContextMenuState()
            return
        }

        let canonicalBundleID = resolveCanonicalBundleID(for: app)
        let isFinder = (canonicalBundleID == "com.apple.finder")
        let capturedScreen = activeScreen

        if let rawPID = app.runningPID {
            let isNegativePID = rawPID <= 0
            let runningApp: NSRunningApplication? = isNegativePID ? nil : NSRunningApplication(processIdentifier: rawPID)
            let isSelf = (!isNegativePID && rawPID == ProcessInfo.processInfo.processIdentifier)
                || (canonicalBundleID != nil && canonicalBundleID == Bundle.main.bundleIdentifier)
            let bundleURL: URL? = runningApp?.bundleURL
                ?? (!app.path.isEmpty ? URL(fileURLWithPath: app.path) : nil)
                ?? canonicalBundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
            let isHidden = runningApp?.isHidden ?? false
            let state: DockAppContextMenuPolicy.AppState = isNegativePID
                ? .launching
                : .windowlessRunning(isHidden: isHidden)

            let input = DockAppContextMenuPolicy.Input(
                appName: app.name,
                bundleID: canonicalBundleID,
                isFinder: isFinder,
                isSelf: isSelf,
                canRevealInFinder: bundleURL != nil,
                canHideFromLaunchables: false,
                state: state
            )
            let entries = DockAppContextMenuPolicy.build(for: input)

            presentAppBubbleMenu(
                entries: entries,
                runningAnchorPID: nil,
                launchAnchorID: app.id,
                at: screenPoint
            ) { [weak self] action in
                self?.executeRunningAppAction(
                    action,
                    pid: rawPID,
                    windows: [],
                    isFinder: isFinder,
                    isSelf: isSelf,
                    bundleURL: bundleURL,
                    contextScreen: capturedScreen
                )
            }
            return
        }

        let appURL: URL? = !app.path.isEmpty
            ? URL(fileURLWithPath: app.path)
            : canonicalBundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        let canRevealInFinder = appURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let isSelf = (canonicalBundleID != nil && canonicalBundleID == Bundle.main.bundleIdentifier)

        let input = DockAppContextMenuPolicy.Input(
            appName: app.name,
            bundleID: canonicalBundleID,
            isFinder: isFinder,
            isSelf: isSelf,
            canRevealInFinder: canRevealInFinder,
            canHideFromLaunchables: canonicalBundleID != nil,
            state: .unlaunched
        )
        let entries = DockAppContextMenuPolicy.build(for: input)

        presentAppBubbleMenu(
            entries: entries,
            runningAnchorPID: nil,
            launchAnchorID: app.id,
            at: screenPoint
        ) { [weak self] action in
            self?.executeLaunchableAppAction(
                action,
                app: app,
                bundleID: canonicalBundleID,
                appURL: appURL
            )
        }
    }

    func presentTrashContextMenu(at screenPoint: CGPoint) {
        guard isVisible, !isExitingStrip, showsTrashButton else {
            clearContextMenuState()
            return
        }

        let isEmpty = trashService.isKnownEmpty
        let rows: [DockBubbleMenuModel.Row] = [
            .header(id: "trash-header", text: isEmpty ? "废纸篓 · 空" : "废纸篓"),
            .action(
                id: "trash-open",
                primary: DockBubbleMenuModel.ActionOption(
                    id: "trash-open-p",
                    title: "在访达中打开",
                    isDestructive: false,
                    isEnabled: true,
                    isAlternateBadge: false
                ),
                alternate: nil
            ),
            .action(
                id: "trash-empty",
                primary: DockBubbleMenuModel.ActionOption(
                    id: "trash-empty-p",
                    title: "清倒废纸篓…",
                    isDestructive: true,
                    isEnabled: !isEmpty,
                    isAlternateBadge: false
                ),
                alternate: nil
            ),
            .separator(id: "trash-sep"),
            .action(
                id: "trash-hide",
                primary: DockBubbleMenuModel.ActionOption(
                    id: "trash-hide-p",
                    title: "在程序坞中隐藏废纸篓",
                    isDestructive: false,
                    isEnabled: true,
                    isAlternateBadge: false
                ),
                alternate: nil
            )
        ]

        let handlers: [Int: (primary: () -> Void, alternate: (() -> Void)?)] = [
            1: (primary: { [weak self] in self?.openTrashInFinder() }, alternate: nil),
            2: (primary: { [weak self] in self?.emptyTrashFromMenu() }, alternate: nil),
            4: (primary: { [weak self] in self?.hideTrashFromMenu() }, alternate: nil)
        ]

        presentBubbleMenu(
            rows: rows,
            handlers: handlers,
            runningAnchorPID: nil,
            launchAnchorID: nil,
            trashAnchor: true,
            at: screenPoint
        )
    }

    // MARK: - 液态玻璃气泡菜单构建、交互与动效

    private func ensureContextMenuPanel() -> DockFloatingPanel {
        if let existing = contextMenuPanel { return existing }
        let menuLevel = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
        let panel = DockFloatingPanel(level: menuLevel)
        let hosting = ClickThroughHostingView(rootView: DockContextMenuView(model: contextMenuModel))
        hosting.pad = DockContextMenuLayout.Metrics.standard.shadowPad
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        panel.contentMinSize = .zero
        contextMenuPanel = panel
        contextMenuHostingView = hosting
        return panel
    }

    private func presentAppBubbleMenu(
        entries: [DockAppContextMenuPolicy.Entry],
        runningAnchorPID: pid_t?,
        launchAnchorID: String?,
        at screenPoint: CGPoint,
        onAction: @escaping (DockAppContextMenuPolicy.Action) -> Void
    ) {
        var rows: [DockBubbleMenuModel.Row] = []
        var handlers: [Int: (primary: () -> Void, alternate: (() -> Void)?)] = [:]

        for entry in entries {
            switch entry {
            case .header(let headerTitle, let subtitle):
                let formatted = subtitle.map { "\(headerTitle) · \($0)" } ?? headerTitle
                rows.append(.header(id: "header-\(rows.count)", text: formatted))

            case .separator:
                guard let last = rows.last, last.layoutKind != .separator else { continue }
                rows.append(.separator(id: "sep-\(rows.count)"))

            case .item(let item):
                if item.isOptionAlternate {
                    guard let lastIndex = rows.indices.last,
                          case .action(let rowID, let primary, nil) = rows[lastIndex] else {
                        continue
                    }
                    let alt = DockBubbleMenuModel.ActionOption(
                        id: "opt-\(lastIndex)-a",
                        title: item.title,
                        isDestructive: item.isDestructive,
                        isEnabled: true,
                        isAlternateBadge: true
                    )
                    rows[lastIndex] = .action(id: rowID, primary: primary, alternate: alt)
                    if var pair = handlers[lastIndex] {
                        pair.alternate = { onAction(item.action) }
                        handlers[lastIndex] = pair
                    }
                } else {
                    let rowIndex = rows.count
                    let primary = DockBubbleMenuModel.ActionOption(
                        id: "opt-\(rowIndex)-p",
                        title: item.title,
                        isDestructive: item.isDestructive,
                        isEnabled: true,
                        isAlternateBadge: false
                    )
                    rows.append(.action(id: "action-\(rowIndex)", primary: primary, alternate: nil))
                    handlers[rowIndex] = (primary: { onAction(item.action) }, alternate: nil)
                }
            }
        }

        while let last = rows.last, last.layoutKind == .separator {
            rows.removeLast()
        }

        presentBubbleMenu(
            rows: rows,
            handlers: handlers,
            runningAnchorPID: runningAnchorPID,
            launchAnchorID: launchAnchorID,
            trashAnchor: false,
            at: screenPoint
        )
    }

    private func presentBubbleMenu(
        rows: [DockBubbleMenuModel.Row],
        handlers: [Int: (primary: () -> Void, alternate: (() -> Void)?)],
        runningAnchorPID: pid_t?,
        launchAnchorID: String?,
        trashAnchor: Bool,
        at screenPoint: CGPoint
    ) {
        cancelContextMenuIdleReclaim()
        guard isVisible,
              !isExitingStrip,
              let stripRect = currentStripContentRect,
              let screen = activeScreen ?? activeDisplayID.flatMap(Self.screen(for:)) ?? Self.cursorScreen() else {
            clearContextMenuState()
            return
        }

        let headerFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let actionFont = NSFont.systemFont(ofSize: 13, weight: .medium)
        let horizontalPadding: CGFloat = 32
        var measuredWidth: CGFloat = 0

        for row in rows {
            switch row {
            case .header(_, let text):
                let w = (text as NSString).size(withAttributes: [.font: headerFont]).width + horizontalPadding
                measuredWidth = max(measuredWidth, w)
            case .separator:
                break
            case .action(_, let primary, let alternate):
                let primaryExtra: CGFloat = primary.isAlternateBadge ? 24 : 0
                let primaryW = (primary.title as NSString).size(withAttributes: [.font: actionFont]).width + primaryExtra + horizontalPadding
                measuredWidth = max(measuredWidth, primaryW)
                if let alternate {
                    let altExtra: CGFloat = alternate.isAlternateBadge ? 24 : 0
                    let altW = (alternate.title as NSString).size(withAttributes: [.font: actionFont]).width + altExtra + horizontalPadding
                    measuredWidth = max(measuredWidth, altW)
                }
            }
        }

        let metrics = DockContextMenuLayout.Metrics.standard
        let placement = DockContextMenuLayout.place(
            contentWidth: ceil(measuredWidth),
            rows: rows.map(\.layoutKind),
            anchorPoint: screenPoint,
            stripRect: stripRect,
            visibleFrame: screen.visibleFrame,
            position: position,
            metrics: metrics
        )

        contextMenuGeneration &+= 1
        let gen = contextMenuGeneration

        hoverApp(at: nil)
        hideTray()
        hoveredTailToggle = false
        hoveredLaunchIndex = nil
        hoveredTrash = trashAnchor
        contextMenuRunningPID = runningAnchorPID
        contextMenuLaunchID = launchAnchorID
        isContextMenuOpen = true
        alwaysOnLeaveStartedAt = nil

        currentContextMenuPlacement = placement
        contextMenuRowHandlers = handlers

        var resetTx = Transaction()
        resetTx.disablesAnimations = true
        withTransaction(resetTx) {
            contextMenuModel.rows = rows
            contextMenuModel.hoveredRowIndex = nil
            contextMenuModel.isOptionHeld = NSEvent.modifierFlags.contains(.option)
            contextMenuModel.menuSize = placement.contentRect.size
            contextMenuModel.shadowPad = metrics.shadowPad
            contextMenuModel.anchor = UnitPoint(x: placement.anchorX, y: placement.anchorY)
            contextMenuModel.scale = 0.24
            contextMenuModel.opacity = 1
            contextMenuModel.offset = CGSize(width: placement.initialOffsetX, height: placement.initialOffsetY)
            contextMenuModel.glassEpoch &+= 1
        }

        let panel = ensureContextMenuPanel()
        // 非零极小 alpha 让 WindowServer 立即分配并合成 macOS 26 `.glassEffect(.clear)` 首帧，
        // 避免 SwiftUI `.opacity` 组透明压平实时折光，也杜绝 alpha=0 被跳过合成。
        panel.alphaValue = 0.0005
        panel.setFrame(placement.panelFrame, display: true)
        contextMenuHostingView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        CATransaction.flush()
        panel.orderFrontRegardless()
        syncPanelMousePassthrough(at: screenPoint)

        startHoverPolling()
        installContextMenuOptionMonitors()
        Haptics.fire(.hoverAppRow, trace: "程序坞气泡菜单")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            guard let self, self.contextMenuGeneration == gen, self.isContextMenuOpen else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1.0
            }
            withAnimation(MotionPolicy.animation(.spring(response: 0.30, dampingFraction: 0.68), reduced: 0.14)) {
                self.contextMenuModel.scale = 1.0
                self.contextMenuModel.offset = .zero
            }
            self.pollContextMenuHover(at: NSEvent.mouseLocation)
        }
    }

    func pollContextMenuHover(at screenPoint: CGPoint) {
        guard isContextMenuOpen, let placement = currentContextMenuPlacement else { return }
        let optionHeld = contextMenuModel.isOptionHeld
        let rawIdx = DockContextMenuLayout.actionRowIndex(at: screenPoint, in: placement)
        let resolvedIdx: Int?
        if let rawIdx,
           contextMenuModel.rows.indices.contains(rawIdx),
           let option = contextMenuModel.rows[rawIdx].displayedOption(optionHeld: optionHeld),
           option.isEnabled {
            resolvedIdx = rawIdx
        } else {
            resolvedIdx = nil
        }
        if contextMenuModel.hoveredRowIndex != resolvedIdx {
            contextMenuModel.hoveredRowIndex = resolvedIdx
        }
    }

    func handleContextMenuLeftClick(at screenPoint: CGPoint) -> Bool {
        guard isContextMenuOpen,
              let placement = currentContextMenuPlacement,
              placement.contentRect.contains(screenPoint) else {
            return false
        }
        if let rowIdx = DockContextMenuLayout.actionRowIndex(at: screenPoint, in: placement),
           contextMenuModel.rows.indices.contains(rowIdx),
           let option = contextMenuModel.rows[rowIdx].displayedOption(optionHeld: contextMenuModel.isOptionHeld),
           option.isEnabled,
           let pair = contextMenuRowHandlers[rowIdx] {
            let handler = (contextMenuModel.isOptionHeld ? pair.alternate : nil) ?? pair.primary
            dismissContextMenu(animated: true, resyncHover: false)
            DispatchQueue.main.async {
                handler()
            }
        }
        return true
    }

    func dismissContextMenu(animated: Bool, resyncHover: Bool = false) {
        contextMenuGeneration &+= 1
        let gen = contextMenuGeneration

        removeContextMenuOptionMonitors()
        isContextMenuOpen = false
        contextMenuRunningPID = nil
        contextMenuLaunchID = nil
        hoveredTrash = false
        currentContextMenuPlacement = nil
        contextMenuRowHandlers.removeAll()
        contextMenuModel.hoveredRowIndex = nil
        alwaysOnLeaveStartedAt = nil
        contextMenuPanel?.ignoresMouseEvents = true

        if animated, let panel = contextMenuPanel, panel.isVisible {
            let anchor = contextMenuModel.anchor
            let dx: CGFloat = anchor.x == 1 ? 6 : (anchor.x == 0 ? -6 : 0)
            let dy: CGFloat = anchor.y == 1 ? 6 : 0
            let collapseOffset = CGSize(width: dx, height: dy)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.13
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0.0
            }
            withAnimation(MotionPolicy.animation(.easeIn(duration: 0.13), reduced: 0.09)) {
                contextMenuModel.scale = 0.56
                contextMenuModel.offset = collapseOffset
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                guard let self, self.contextMenuGeneration == gen else { return }
                self.contextMenuPanel?.orderOut(nil)
                if let panel = self.contextMenuPanel, panel.frame.size != Self.tinyBackingRect.size {
                    self.scheduleContextMenuIdleReclaim(after: 20)
                }
            }
        } else {
            var resetTx = Transaction()
            resetTx.disablesAnimations = true
            withTransaction(resetTx) {
                contextMenuModel.scale = 0.24
                contextMenuModel.offset = .zero
            }
            contextMenuPanel?.alphaValue = 0
            contextMenuPanel?.orderOut(nil)
            if let panel = contextMenuPanel, panel.frame.size != Self.tinyBackingRect.size {
                scheduleContextMenuIdleReclaim(after: 20)
            }
        }

        if resyncHover && isVisible && !isExitingStrip {
            pollHover()
        }
    }

    private func installContextMenuOptionMonitors() {
        removeContextMenuOptionMonitors()
        let handleFlags: (NSEvent) -> Void = { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.isContextMenuOpen else { return }
                let held = event.modifierFlags.contains(.option)
                if self.contextMenuModel.isOptionHeld != held {
                    self.contextMenuModel.isOptionHeld = held
                    self.pollContextMenuHover(at: NSEvent.mouseLocation)
                }
            }
        }
        optionFlagsLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged]) { event in
            handleFlags(event)
            return event
        }
        optionFlagsGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged]) { event in
            handleFlags(event)
        }
    }

    private func removeContextMenuOptionMonitors() {
        if let m = optionFlagsLocalMonitor { NSEvent.removeMonitor(m) }
        optionFlagsLocalMonitor = nil
        if let m = optionFlagsGlobalMonitor { NSEvent.removeMonitor(m) }
        optionFlagsGlobalMonitor = nil
    }

    // MARK: - 跨屏窗数零延迟统计

    private func countOtherScreenWindows(for group: AppGroup) -> Int {
        guard group.pid > 0, NSScreen.screens.count > 1 else { return 0 }
        let currentWIDs = Set(group.windows.map(\.wid))
        var otherWIDs = Set<CGWindowID>()

        for (displayID, orderedGroups) in lastOrderedGroupsByDisplay where displayID != activeDisplayID {
            for otherGroup in orderedGroups where otherGroup.pid == group.pid {
                for window in otherGroup.windows where window.wid != 0 && !currentWIDs.contains(window.wid) {
                    otherWIDs.insert(window.wid)
                }
            }
        }

        // 用 CGDisplayBounds（Quartz 左上原点）与 CGWindowBounds 同系求交，避免 AppKit Y 轴翻转误判；
        // 同时过滤离屏 / 透明 / 归属仍在当前屏的辅助窗，杜绝跨屏总数虚高。
        let displayBounds: [(id: CGDirectDisplayID, bounds: CGRect)] = NSScreen.screens.compactMap { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let displayID = CGDirectDisplayID(num.uint32Value)
            return (displayID, CGDisplayBounds(displayID))
        }

        if let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for entry in infoList {
                guard let ownerPID = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                      ownerPID == group.pid,
                      let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue,
                      layer == 0,
                      let isOnscreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue,
                      isOnscreen,
                      let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue,
                      alpha > 0.01,
                      let widValue = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                      widValue != 0 else {
                    continue
                }
                let wid = CGWindowID(widValue)
                guard !currentWIDs.contains(wid),
                      let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                      bounds.width > 50,
                      bounds.height > 50 else {
                    continue
                }
                var bestDisplayID: CGDirectDisplayID?
                var bestArea: CGFloat = 0
                for display in displayBounds {
                    let inter = bounds.intersection(display.bounds)
                    guard !inter.isNull, !inter.isEmpty else { continue }
                    let area = inter.width * inter.height
                    if area > bestArea {
                        bestArea = area
                        bestDisplayID = display.id
                    }
                }
                guard let primaryDisplayID = bestDisplayID,
                      primaryDisplayID != activeDisplayID else {
                    continue
                }
                otherWIDs.insert(wid)
            }
        }

        return otherWIDs.count
    }

    // MARK: - 动作执行

    private func executeRunningAppAction(
        _ action: DockAppContextMenuPolicy.Action,
        pid: pid_t,
        windows: [WindowRecord],
        isFinder: Bool,
        isSelf: Bool,
        bundleURL: URL?,
        contextScreen: NSScreen?
    ) {
        switch action {
        case .showCurrentScreenWindows:
            guard pid > 0 else { return }
            if !isShowingPersistentStrip && isVisible {
                dismiss(reason: "右键显示窗口")
            }
            Task { await WindowFocuser.showWindows(windows, pid: pid) }

        case .minimizeCurrentScreenWindows:
            guard pid > 0 else { return }
            let targets = windows.filter { !$0.isMinimized }
            guard !targets.isEmpty else { return }
            Task {
                _ = await WindowFocuser.minimizeBatch(targets)
                await MainActor.run { [weak self] in
                    self?.refreshAfterContextMenuAction(includeCandidates: false)
                }
            }

        case .unminimizeCurrentScreenWindows:
            guard pid > 0 else { return }
            let targets = windows.filter(\.isMinimized)
            guard !targets.isEmpty else { return }
            if !isShowingPersistentStrip && isVisible {
                dismiss(reason: "右键还原窗口")
            }
            Task {
                await WindowFocuser.showWindows(targets, pid: pid)
                await MainActor.run { [weak self] in
                    self?.refreshAfterContextMenuAction(includeCandidates: false)
                }
            }

        case .closeCurrentScreenWindows:
            guard pid > 0 else { return }
            let targets = windows
            guard !targets.isEmpty else { return }
            Task {
                let closed = await WindowFocuser.closeBatch(targets)
                WindowFocuser.revealSurvivingWindowsIfNeeded(pid: pid, closedWIDs: closed)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.optimisticallyRemoveClosedWindows(closed, forPID: pid)
                    self.refreshAfterContextMenuAction(includeCandidates: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                        self?.refreshAfterContextMenuAction(includeCandidates: false)
                    }
                }
            }

        case .closeAllScreenWindows:
            guard pid > 0 else { return }
            Task {
                let closed = await WindowFocuser.closeAllWindows(pid: pid)
                WindowFocuser.revealSurvivingWindowsIfNeeded(pid: pid, closedWIDs: closed)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.optimisticallyRemoveClosedWindows(closed, forPID: pid)
                    self.refreshAfterContextMenuAction(includeCandidates: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                        self?.refreshAfterContextMenuAction(includeCandidates: false)
                    }
                }
            }

        case .openWindowlessApp:
            guard pid > 0 else { return }
            if !isShowingPersistentStrip && isVisible {
                dismiss(reason: "右键打开无窗应用")
            }
            WindowFocuser.focusWindowlessApp(pid: pid, contextScreen: contextScreen ?? activeScreen)

        case .launchApp:
            guard pid > 0 else { return }
            if !isShowingPersistentStrip && isVisible {
                dismiss(reason: "右键打开应用")
            }
            WindowFocuser.focusWindowlessApp(pid: pid, contextScreen: contextScreen ?? activeScreen)

        case .newFinderWindow:
            if !isShowingPersistentStrip && isVisible {
                dismiss(reason: "右键新建访达窗口")
            }
            WindowFocuser.openNewFinderWindow()

        case .hideApp:
            guard pid > 0 else { return }
            _ = WindowFocuser.hideApp(pid: pid)
            refreshAfterContextMenuAction(includeCandidates: false)

        case .unhideApp:
            guard pid > 0 else { return }
            _ = WindowFocuser.unhideApp(pid: pid)
            WindowFocuser.activateApp(pid: pid)
            if !isShowingPersistentStrip && isVisible {
                dismiss(reason: "右键显示应用")
            }

        case .hideOtherApps:
            guard pid > 0 else { return }
            WindowFocuser.hideOtherApps(exceptPID: pid)
            refreshAfterContextMenuAction(includeCandidates: false)

        case .revealInFinder:
            guard let bundleURL else { return }
            if !isShowingPersistentStrip && isVisible {
                dismiss(reason: "右键在访达中显示")
            }
            NSWorkspace.shared.activateFileViewerSelecting([bundleURL])

        case .hideFromLaunchables:
            break

        case .quitApp:
            if isSelf {
                NSApp.terminate(nil)
                return
            }
            guard !isFinder, pid > 0 else { return }
            WindowFocuser.quitApp(pid: pid)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                if let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated {
                    WindowFocuser.activateApp(pid: pid)
                }
                self?.refreshAfterContextMenuAction(includeCandidates: true)
            }

        case .forceQuitApp:
            guard !isSelf, !isFinder, pid > 0 else { return }
            _ = WindowFocuser.forceQuitApp(pid: pid)
            prunePIDFromCache(pid)
            if isAlwaysOnActive {
                prunePIDFromAlwaysOnGroups(pid)
            } else {
                prunePIDFromVisibleAutoHideGroups(pid)
            }
            refreshAfterContextMenuAction(includeCandidates: true)

        case .relaunchFinder:
            WindowFocuser.relaunchFinder()
            refreshAfterContextMenuAction(includeCandidates: false)
        }
    }

    private func executeLaunchableAppAction(
        _ action: DockAppContextMenuPolicy.Action,
        app: DockAppsProvider.LaunchableApp,
        bundleID: String?,
        appURL: URL?
    ) {
        switch action {
        case .launchApp:
            launchApp(app)

        case .revealInFinder:
            let targetURL = appURL ?? (!app.path.isEmpty ? URL(fileURLWithPath: app.path) : nil)
            guard let targetURL else { return }
            if !isShowingPersistentStrip && isVisible {
                dismiss(reason: "右键在访达中显示")
            }
            NSWorkspace.shared.activateFileViewerSelecting([targetURL])

        case .hideFromLaunchables:
            guard let bundleID else { return }
            let currentWhitelist = DockAppsProvider.whitelist
            if currentWhitelist.contains(bundleID) {
                DockAppsProvider.setWhitelist(currentWhitelist.filter { $0 != bundleID })
            }
            var currentBlacklist = DockAppsProvider.blacklist
            if !currentBlacklist.contains(bundleID) {
                currentBlacklist.append(bundleID)
                DockAppsProvider.setBlacklist(currentBlacklist)
            }
            let oldHasToggle = showsTailToggleButton
            launchables.removeAll { $0.id == app.id }
            if isVisible && !isExitingStrip && (showingLaunchSegment || oldHasToggle != showsTailToggleButton) {
                if let screen = activeScreen ?? activeDisplayID.flatMap(Self.screen(for:)) {
                    layoutAndShowStrip(on: screen)
                }
            }

        default:
            break
        }
    }

    // MARK: - 乐观更新与刷新辅助

    private func optimisticallyRemoveClosedWindows(_ closed: Set<CGWindowID>, forPID pid: pid_t) {
        guard !closed.isEmpty, pid > 0 else { return }
        guard let idx = groups.firstIndex(where: { $0.pid == pid }) else { return }
        let remaining = groups[idx].windows.filter { !closed.contains($0.wid) }
        guard remaining.count != groups[idx].windows.count else { return }
        var updated = groups
        updated[idx].windows = remaining
        groups = updated
        refreshRunningSlotGroups()
    }

    private func refreshAfterContextMenuAction(includeCandidates: Bool) {
        if isShowingPersistentStrip {
            refreshAlwaysOnGroupsSoon(includeCandidates: includeCandidates)
        } else if isVisible && !isExitingStrip {
            refreshVisibleAutoHideGroupsSoon(includeCandidates: includeCandidates)
        }
    }

    private func resolveCanonicalBundleID(for app: DockAppsProvider.LaunchableApp) -> String? {
        if let bid = app.bundleID, !bid.isEmpty, bid.contains(".") {
            return bid
        }
        if !app.path.isEmpty,
           let bid = Bundle(path: app.path)?.bundleIdentifier,
           !bid.isEmpty,
           bid.contains(".") {
            return bid
        }
        if !app.id.hasPrefix("/"),
           !app.id.hasPrefix("running-"),
           app.id.contains(".") {
            return app.id
        }
        return nil
    }
}
