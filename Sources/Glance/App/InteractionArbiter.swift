import CoreGraphics
import Foundation
import GlanceCore

/// 统一交互仲裁器（App 装配层）：
///
/// 集中管理 ⌘Tab 切换器面板、替代程序坞（自动隐藏 / 常驻托盘 / 单图标探头）、边缘传感器、
/// 热键状态机与「关闭最后窗口自动归还焦点」之间的互斥让路与活跃态判定，
/// 消除此前散落在 `GlanceApp` 里的零散胶水闭包与可重入关闭回路。
@MainActor
final class InteractionArbiter {
    private let hotkeys: HotkeyTapCenter
    private let panelController: PanelController
    private let dockController: DockController
    private let dockEdgeSensor: DockEdgeSensor
    private let stageController: StageController

    /// 重入保护：防止 `dockEdgeSensor.onCloseDock -> dockController.dismiss -> onDidDismiss -> notifyDockClosedExternally`
    /// 形成无意义的二次重入。
    private var isClosingDockFromSensor = false

    init(
        hotkeys: HotkeyTapCenter,
        panelController: PanelController,
        dockController: DockController,
        dockEdgeSensor: DockEdgeSensor,
        stageController: StageController
    ) {
        self.hotkeys = hotkeys
        self.panelController = panelController
        self.dockController = dockController
        self.dockEdgeSensor = dockEdgeSensor
        self.stageController = stageController
    }

    /// 是否有任何预览舞台在台上（供 `Snapshotter` 预拍门禁退让，覆盖 ⌘Tab、Dock 托盘与自由排窗工作台）。
    var isPreviewStageBusy: Bool {
        panelController.isStageActive
            || dockController.isTrayVisible
            || stageController.isInteractiveOverlayVisible
    }

    /// 是否有任何前景交互在进行（供 `FocusReturnOnWindowClose` 抑制中途抢焦）。
    var isAnyInteractionBusy: Bool {
        panelController.isVisible
            || dockController.isInteractionActive
            || stageController.isInteractiveOverlayVisible
            || stageController.isApplyingLayout
            || hotkeys.state == .navigating
            || MoveFocusedWindowToNextScreen.isInFlight
    }

    /// 边缘传感器是否应被抑制（切换器面板、导航热键或自由排窗工作台活跃时禁止误触程序坞）。
    var isDockEdgeSuppressed: Bool {
        panelController.isVisible
            || stageController.isInteractiveOverlayVisible
            || stageController.isApplyingLayout
            || hotkeys.state == .navigating
    }

    /// 将所有跨子系统互斥、感知与让路钩子统一接入本仲裁器（幂等，在启动装配时调一次）。
    func wireAll() {
        PanelStageProbe.isVisible = { [weak self] in
            self?.isPreviewStageBusy ?? false
        }
        FocusReturnOnWindowClose.shared.isInteractionBusy = { [weak self] in
            self?.isAnyInteractionBusy ?? false
        }
        dockController.isReserveGuardSuppressed = { [weak stageController] in
            MoveFocusedWindowToNextScreen.isInFlight || (stageController?.isApplyingLayout ?? false)
        }
        MoveFocusedWindowToNextScreen.onWillMoveWindows = { [weak dockController] _, wids in
            dockController?.suppressReserveGuardDuringExternalMove(wids: wids)
        }
        MoveFocusedWindowToNextScreen.onDidMoveWindows = { [weak dockController] _, wids in
            dockController?.suppressReserveGuardDuringExternalMove(wids: wids)
        }

        stageController.reservedVisibleFrameProvider = { [weak dockController] screen in
            dockController?.reservedQuartzVisibleFrame(for: screen)
        }
        stageController.onWillOpen = { [weak self] in
            self?.yieldSwitcherAndDockForStage()
        }
        stageController.onWillCommitWindows = { [weak dockController] wids in
            dockController?.suppressReserveGuardDuringExternalMove(wids: wids)
        }
        stageController.onDidCommitWindows = { [weak dockController] wids in
            dockController?.suppressReserveGuardDuringExternalMove(wids: wids)
        }
        stageController.onKeyboardCaptureChanged = { [weak hotkeys] active in
            hotkeys?.setStageKeyboardActive(active)
        }
        hotkeys.onStageKeyDown = { [weak stageController] keyCode, flags in
            stageController?.handleGlobalKeyDown(keyCode: keyCode, cgFlags: flags) ?? false
        }
        NativeDockGuard.shared.onMissionControlShortcut = { [weak stageController, weak dockController] in
            stageController?.dismiss()
            dockController?.notifySpaceTransitionHint()
        }
        ThreeFingerTap.shared.onSystemGestureActivity = { [weak dockController] in
            dockController?.notifySpaceTransitionHint()
        }

        dockController.onWillOpen = { [weak self] in
            self?.yieldSwitcherForDock()
        }
        panelController.onUserLaunchedApp = { [weak dockController] bundleID, displayID in
            dockController?.notifyUserLaunched(bundleID: bundleID, preferredDisplayID: displayID)
        }
        dockController.onDidDismiss = { [weak self] in
            guard let self, !self.isClosingDockFromSensor else { return }
            self.dockEdgeSensor.notifyDockClosedExternally()
        }
        dockController.onAlwaysOnDisplayStateChanged = { [weak self] ignoredDisplayID in
            guard let self else { return }
            self.dockEdgeSensor.ignoredDisplayID = ignoredDisplayID
            // 进入全屏避让 / 关闭常驻时同步复位边缘传感器，避免空转 50ms 轮询或卡死在 .open 状态
            if ignoredDisplayID == nil {
                self.dockEdgeSensor.notifyDockClosedExternally()
            }
        }

        dockEdgeSensor.onOpenDock = { [weak self] displayID in
            self?.handleEdgeOpenDock(on: displayID)
        }
        dockEdgeSensor.onCloseDock = { [weak self] in
            self?.handleEdgeCloseDock()
        }
        dockEdgeSensor.onEdgePrewarm = { [weak self] displayID in
            self?.dockController.prewarm(on: displayID)
        }
        dockEdgeSensor.isSuppressed = { [weak self] in
            self?.isDockEdgeSuppressed ?? false
        }
        dockEdgeSensor.isPointerInsideDockSurface = { [weak self] point in
            self?.dockController.isPointInInteractiveRegion(point) ?? false
        }
    }

    /// 切换器（⌘Tab / ⌘` / 三指 / 四指）唤起前，按当前运行态让程序坞与自由排窗工作台退让。
    func yieldDockForSwitcher(reason: String, dismissStage: Bool = true) {
        if dismissStage && stageController.isInteractiveOverlayVisible {
            stageController.dismiss()
        }
        let effectiveMode: DockDisplayMode = dockController.isAlwaysOnActive
            ? Keys.currentDockDisplayMode
            : .autoHide
        if DockAlwaysOnPolicy.shouldDismissStripForSwitcher(
            mode: effectiveMode,
            isHiddenForFullscreen: dockController.isHiddenForFullscreen
        ) {
            if dockController.isVisible {
                dockController.dismiss(reason: reason)
            }
        } else {
            dockController.dismissTrayOnly(reason: reason)
        }
    }

    /// 自由排窗工作台唤起前，收起 ⌘Tab 面板并让程序坞按既有策略退让。
    private func yieldSwitcherAndDockForStage() {
        if panelController.isVisible {
            panelController.handle(.cancel)
        }
        yieldDockForSwitcher(reason: "自由排窗工作台唤起互斥", dismissStage: false)
    }

    /// 程序坞唤起前，若 ⌘Tab 面板或自由排窗工作台正开着则让位收起。
    private func yieldSwitcherForDock() {
        if stageController.isInteractiveOverlayVisible {
            stageController.dismiss()
        }
        if panelController.isVisible {
            panelController.handle(.cancel)
        }
    }

    private func handleEdgeOpenDock(on displayID: CGDirectDisplayID) {
        if dockController.isAlwaysOnActive {
            if dockController.isHiddenForFullscreen && dockController.alwaysOnDisplayID == displayID {
                dockController.open(on: displayID)
                if dockController.isVisible {
                    dockEdgeSensor.notifyDockOpened(displayID: displayID)
                }
            } else {
                dockController.moveAlwaysOn(to: displayID)
                if dockController.isShowingPersistentStrip {
                    dockEdgeSensor.notifyDockClosedExternally()
                }
            }
            return
        }
        dockController.open(on: displayID)
        if dockController.isVisible {
            dockEdgeSensor.notifyDockOpened(displayID: displayID)
        }
    }

    private func handleEdgeCloseDock() {
        guard !dockController.isAlwaysOnActive || dockController.isHiddenForFullscreen else { return }
        isClosingDockFromSensor = true
        defer { isClosingDockFromSensor = false }
        dockController.dismiss(reason: "鼠标移出程序坞交互区")
    }
}
