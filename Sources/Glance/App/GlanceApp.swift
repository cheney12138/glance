import SwiftUI
import GlanceCore

/// 冷启动装配兜底代理：macOS SwiftUI `MenuBarExtra.label.onAppear` 在重启后常延迟到
/// 点击菜单栏图标或开窗时才触发，导致权限刷新、热键/Dock 装配全部滞后。
/// 通过 `NSApplicationDelegate.applicationDidFinishLaunching` 与 `.onAppear` 双入口
/// 驱动同一个幂等装配方法（谁先到谁跑，只跑一次）。
@MainActor
final class GlanceAppDelegate: NSObject, NSApplicationDelegate {
    var onDidFinishLaunching: (() -> Void)? {
        didSet {
            guard didFinishLaunching, !didTrigger, onDidFinishLaunching != nil else { return }
            Task { @MainActor [weak self] in
                self?.triggerIfNeeded()
            }
        }
    }
    var onReopen: (() -> Void)?
    var onWillTerminate: (() -> Void)?

    private var didFinishLaunching = false
    private var didTrigger = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        didFinishLaunching = true
        triggerIfNeeded()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        onReopen?()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
        ThreeFingerTap.shared.stop(reason: "应用退出")
        NativeDockGuard.shared.stop()
    }

    private func triggerIfNeeded() {
        guard didFinishLaunching, !didTrigger, let onDidFinishLaunching else { return }
        didTrigger = true
        onDidFinishLaunching()
    }
}

@MainActor
private final class LaunchGate {
    var didSetup = false
    var didScheduleWarmup = false
    var interactionArbiter: InteractionArbiter?
    var statusBarController: StatusBarPopoverController?
    var wakeObservers: [NSObjectProtocol] = []
    var wakeVerifyWorkItem: DispatchWorkItem?
    var sleepTrimObservers: [NSObjectProtocol] = []
    var memoryPressureSource: DispatchSourceMemoryPressure?
    var reopenObserver: NSObjectProtocol?
    var stageGestureTakeoverObserver: NSObjectProtocol?
    var didBecomeActiveObserver: NSObjectProtocol?
    var userDefaultsObserver: NSObjectProtocol?
    var stageSyncWorkItem: DispatchWorkItem?
    var isSyncingStageGestureTakeover = false
    var lastStageGesturePrefs: (mc: Bool, expose: Bool, fingers: StageSwipeFingers)?

    func stopSystemListeners() {
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in sleepTrimObservers { wsCenter.removeObserver(token) }
        sleepTrimObservers.removeAll()
        for token in wakeObservers { wsCenter.removeObserver(token) }
        wakeObservers.removeAll()
        wakeVerifyWorkItem?.cancel()
        wakeVerifyWorkItem = nil
        stageSyncWorkItem?.cancel()
        stageSyncWorkItem = nil
        if let reopenObserver {
            DistributedNotificationCenter.default().removeObserver(reopenObserver)
            self.reopenObserver = nil
        }
        if let stageGestureTakeoverObserver {
            NotificationCenter.default.removeObserver(stageGestureTakeoverObserver)
            self.stageGestureTakeoverObserver = nil
        }
        if let didBecomeActiveObserver {
            NotificationCenter.default.removeObserver(didBecomeActiveObserver)
            self.didBecomeActiveObserver = nil
        }
        if let userDefaultsObserver {
            NotificationCenter.default.removeObserver(userDefaultsObserver)
            self.userDefaultsObserver = nil
        }
    }
}

// Glance 入口。T1 范围:菜单栏图标 + 设置占位 + 退出。
// T2 追加:权限门禁——缺权限时启动即弹引导窗,菜单栏图标带警示态,菜单第一行实时报门禁。
// 结构备忘:MenuBarExtra 取代 AppDelegate+StatusBarController;T9 设置面板同样走 openWindow。
// Glance 入口由 `main.swift` 早分支分派，保证 `--multitouch-helper` 子进程不触及 AppKit/SwiftUI。
struct GlanceApp: App {
    @NSApplicationDelegateAdaptor(GlanceAppDelegate.self) private var appDelegate
    private let launchGate = LaunchGate()
    /// 碰一下那个全局 let:惰性初始化只在被访问时才跑,而它必须在任何 print 之前生效
    init() {
        // ★ 快照与 live/静帧"三源一把尺"的接线(依赖倒置 ✓):Snapshotter(Inventory 层)
        //   不许认识 Design 的尺寸 token ⇒ 组装根把"卡片盒像素"公式递进去 ✓
        //   ⚠️ 必须在启动首扫(0.8s)之前 —— init 里接线,天然赶在前面 ✓
        snapshotBoxProvider = { w in
            let aspect = w.bounds.width / max(w.bounds.height, 1)
            let pt = PanelMetrics.thumbSize(real: w.bounds.size, aspect: aspect)
            return CGSize(width: pt.width * PanelScreen.scale, height: pt.height * PanelScreen.scale)
        }
        // 预拍要知道"面板或 Dock 托盘在不在台上"(避免重型预拍与前台预览抢 GPU)
        PanelStageProbe.isVisible = { [weak panelController, weak dockController] in
            (panelController?.isStageActive ?? false) || (dockController?.isTrayVisible ?? false)
        }
        _ = stdoutIsLineBuffered
        mirrorStdoutToLogFileIfTracing()   // trace 时把 stdout 落到 ~/Library/Logs/Glance/trace.log
        // ★ 重型开关**开机自报**(2026-09-21 第二次"量具改变被测物"后加的)：
        //   `dumpSources` 被上轮实验留在 ON 上,之后每次 hover 都在往磁盘写 PNG ⇒
        //   用户报"又掉帧了",量到的长帧里有一部分是**量具自己**。⇒ 不允许静默开着。
        DebugFlags.reportHeavySwitchesIfNeeded()
        // 外观要在任何窗/面板画出来之前摆好(面板取的全是按外观解析的动态色)
        AppearancePreference.apply()
        // AX 超时也在此刻定死:它是进程级设置,晚一步就有一次无上限的跨进程等待
        AXWindowList.installGlobalMessagingTimeout()
        // **最先跑**:两个实例会抢同一组 ⌘Tab 并画出叠在一起的面板(见 SingleInstanceGuard 的病例),
        // 而且必须在 NativeHotkeys / 事件 tap 之前拦住,退出时系统状态才是一行没动
        SingleInstanceGuard.enforce()

        // 卡死现场的唯一见证者(默认关 ✓;要抓卡死时:
        //   defaults write com.cheney12138.macswitcher debug.mainThreadWatchdog -bool true)
        MainThreadWatchdog.shared.start()
        // "在跑的 App"名单的后台刷新钩子(2026-10-09):工作区启动/退出 ⇒ 刷一次缓存 ✓
        // 为什么必须及时:用户从启动环里启动一个 App 后,**下一局**它就该从环里消失 ✓
        DockAppsProvider.startObservingRunningApps()
        // ★ 调试开关**只随启动参数生效**(2026-09-19 病例:自动化测试用 defaults 把
        //   pinPanelOnRelease 留成 ON 后忘了复位 ⇒ 用户实报「点空白关不掉面板」——
        //   钉住模式下"面板外点击不免死"本来就是设计)。普通启动一律清掉:
        //   要钉住,用 `open --args -debug.pinPanelOnRelease 1`,进程死了开关自动失效
        // ★ 2026-09-22 改:「保持面板打开」已是**用户设置**(`panel.pinOnRelease`)⇒
        //   不再清它(清掉 = 设置里那一行**永远存不住** ✗ —— 这正是它以前的病)。
        //   这里只清**旧的调试键**(历史上被自动化测试留成 ON 过,不清会残留 ✓);
        //   要临时钉住仍可走启动参数 `-debug.pinPanelOnRelease 1` ✓
        UserDefaults.standard.removeObject(forKey: Keys.debugPinPanelOnRelease)
        Keys.migrateOnboardingForLegacyUserIfNeeded()
    }

    @StateObject private var permissions = PermissionMonitor()
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    private let hotkeys = HotkeyTapCenter()
    private let panelController = PanelController()
    private let dockController = DockController()
    private let dockEdgeSensor = DockEdgeSensor()
    private let stageController = StageController()

    var body: some Scene {
        let _ = {
            appDelegate.onDidFinishLaunching = {
                performLaunchSetupIfNeeded()
            }
            appDelegate.onReopen = {
                showSettings()
            }
            appDelegate.onWillTerminate = { [launchGate, stageController] in
                if stageController.isVisible || stageController.isInteractiveOverlayVisible {
                    stageController.dismiss()
                }
                launchGate.stopSystemListeners()
            }
        }()

        // 占位空场景：保留 MenuBarExtra 作为首 Scene，防止 SwiftUI 冷启动自动弹出
        // 第一个 Window("Glance 权限")；真实状态栏图标与居中浮窗由 StatusBarPopoverController 管理。
        MenuBarExtra(isInserted: .constant(false)) {
            EmptyView()
        } label: {
            EmptyView()
        }

        Window("Glance 权限", id: "permissions") {
            if permissions.allGranted && !Keys.onboardingCompleted {
                OnboardingView {
                    dismissWindow(id: "permissions")
                    permissionWindowShown = false
                }
            } else {
                PermissionGuideView(monitor: permissions)
            }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        // 权限窗与设置窗同一张纸(纸色当窗口底,红绿灯浮在左上角) —— 两窗一个语言 ✓
        .windowStyle(.hiddenTitleBar)
        // ★ 权限门禁拆离（AX 与录屏解耦）：
        //   · AX/事件/接管类子系统（热键、双击 ⌥、关窗归还焦点、僵尸清理、三指手势、Dock 接管、FrontmostAXHub）
        //     仅以 `accessibilityGranted` 为准 —— 仅撤回录屏权限时绝不粗暴拆掉热键并 `killall Dock`；
        //   · 撤回 AX 权限时对称关停全部监听与接管，恢复时对称重启并刷新 FrontmostAXHub 观察者；
        //   · 权限引导窗与预拍仍以 `allGranted` 驱动。
        .onChange(of: permissions.accessibilityGranted) { _, granted in
            let gestureNeedsDockReload: Bool
            if granted {
                hotkeys.start()
                DoubleOptionTap.shared.start()
                FocusReturnOnWindowClose.shared.start()
                ZombieAppReaper.shared.start()
                gestureNeedsDockReload = syncStageGestureTakeover(permissionsGranted: true, reloadDock: false)
                ThreeFingerTap.shared.start()
                if permissions.allGranted { scheduleWarmup() }
            } else {
                hotkeys.closePermissionGate()
                DoubleOptionTap.shared.stop()
                FocusReturnOnWindowClose.shared.stop()
                ZombieAppReaper.shared.stop()
                gestureNeedsDockReload = syncStageGestureTakeover(permissionsGranted: false, reloadDock: false)
                if stageController.isVisible || stageController.isInteractiveOverlayVisible {
                    stageController.dismiss()
                }
            }
            let dockReloaded = syncDockSubsystem(permissionsGranted: granted)
            if granted {
                FrontmostAXHub.shared.refreshFrontmostObserver()
            }
            if gestureNeedsDockReload && !dockReloaded {
                NativeDockTakeover.reloadDockProcessIfNeeded(waitForExit: false)
            }
        }
        .onChange(of: permissions.allGranted) { _, granted in
            if granted {
                scheduleWarmup()
                if self.permissionWindowShown && Keys.onboardingCompleted {
                    dismissWindow(id: "permissions")
                    self.permissionWindowShown = false
                }
            } else if permissions.hasCheckedSinceLaunch {
                showPermissions()
            }
        }
        // ★ 冷启动 TCC 暖机复核落定那一拍收口：复核期间若一直缺 AX 权限，accessibilityGranted false→false
        //   不会触发上面的 onChange，必须在这里对称关停监听并还原原生 Dock 与原生手势接管。
        .onChange(of: permissions.isLaunchRechecking) { _, rechecking in
            guard !rechecking, !permissions.accessibilityGranted else { return }
            hotkeys.closePermissionGate()
            DoubleOptionTap.shared.stop()
            FocusReturnOnWindowClose.shared.stop()
            ZombieAppReaper.shared.stop()
            let gestureNeedsDockReload = syncStageGestureTakeover(permissionsGranted: false, reloadDock: false)
            let dockReloaded = syncDockSubsystem(permissionsGranted: false)
            if gestureNeedsDockReload && !dockReloaded {
                NativeDockTakeover.reloadDockProcessIfNeeded(waitForExit: false)
            }
        }
        // 冷启动缺权:首次 refresh 后 launchGuideNeeded 翻 true ⇒ 这里弹
        .onChange(of: permissions.launchGuideNeeded) { _, needed in
            if needed { showPermissions() }
        }

        Window("Glance 设置", id: "settings") {
            SettingsView(
                store: SettingsStore.shared,
                permissions: permissions,
                buildDiagnosticsJSON: { [permissions, hotkeys] in
                    DiagnosticCollector.buildJSON(permissions: permissions, hotkeys: hotkeys)
                },
                onOpenCheatSheet: { showCheatSheet() },
                onOpenOnboarding: { showOnboarding() },
                onDockConfigChanged: {
                    syncDockSubsystem(permissionsGranted: permissions.accessibilityGranted, dismissIfVisible: true)
                },
                onDockTrashConfigChanged: {
                    let enabled = permissions.accessibilityGranted && Keys.isDockEnabled && Keys.isDockShowTrash
                    dockController.setTrashMonitoringEnabled(enabled)
                    dockController.reloadTrashConfiguration()
                },
                onDockSortOrderConfigChanged: {
                    dockController.reloadSortOrderConfiguration()
                },
                onRestoreNativeDock: {
                    restoreNativeDockManually()
                }
            )
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        // 设置窗是"一张纸":标题栏交给窗内的构图(demo 的红绿灯直接浮在纸的左上角,
        // 棱镜边压在它们下面)。窗口标题仍在 Window 菜单里,窗口照旧可拖、可关。
        .windowStyle(.hiddenTitleBar)

        Window("快捷键速查", id: "cheatsheet") {
            ShortcutCheatSheetView(onOpenSettings: { showSettings() })
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .windowStyle(.hiddenTitleBar)

        Window("快速上手", id: "onboarding") {
            OnboardingView {
                dismissWindow(id: "onboarding")
            }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .windowStyle(.hiddenTitleBar)
    }

    /// LSUIElement 应用的窗口不会自动到前台。macOS 14 起 activate 降级为"请求",
    /// 且零窗 agent 的激活请求会被压制(实机现形:首次点设置躺在后面,二次正常)。
    /// 所以开窗后补一剂:再激活 + 显式 makeKeyAndOrderFront + orderFrontRegardless。
    ///
    /// 注意(2026-11-22 修复):`CursorScreenAnchor.center` 必须在开窗前(复用旧窗时)与首帧上屏前
    /// (新建窗时由 `SettingsWindowChrome` 在 `alpha = 0` 下完成),绝不能放在 `asyncAfter(0.1)` 里 ——
    /// 否则窗会先在右上角/旧位闪现 0.1s,再当场“往左位移跑一下”。
    private func showWindow(id: String) {
        NSApp.activate(ignoringOtherApps: true)
        if let existing = NSApp.windows.first(where: { $0.identifier?.rawValue == id }) {
            if !existing.isVisible { existing.alphaValue = 0 }
            CursorScreenAnchor.center(existing)
        }
        openWindow(id: id)
        DispatchQueue.main.async {
            guard let w = NSApp.windows.first(where: { $0.identifier?.rawValue == id }) else { return }
            CursorScreenAnchor.center(w)
            w.alphaValue = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            guard let w = NSApp.windows.first(where: { $0.identifier?.rawValue == id }) else { return }
            NSApp.activate(ignoringOtherApps: true)
            if w.alphaValue < 1 {
                CursorScreenAnchor.center(w)
                w.alphaValue = 1
            }
            w.makeKeyAndOrderFront(nil)
            w.orderFrontRegardless()
        }
    }

    private func showPermissions() {
        showWindow(id: "permissions")
        permissionWindowShown = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { Snapshotter.shared.precaptureOwnWindows() }
    }
    /// 权限窗当前是否由我们弹出(收窗判断用;用户手动关了窗也无妨 —— dismissWindow 对不存在的窗是安全的)
    @State private var permissionWindowShown = false
    private func showSettings() {
        showWindow(id: "settings")
        // 设置窗是**打开时才建**的,冷启动预热拍不到它 —— 它入环后的第一眼不该是「截图中…」
        // (2026-09-18 用户实报)。窗建好、渲染落定(0.6s)后立刻把自己的普通图层窗拍进缓存;
        // 此后关面板预拍会持续保鲜。悬浮面板是 popUpMenu 图层,不在名单里
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { Snapshotter.shared.precaptureOwnWindows() }
    }

    private func showCheatSheet() {
        showWindow(id: "cheatsheet")
    }

    private func showOnboarding() {
        showWindow(id: "onboarding")
    }

    /// 幂等冷启动装配：由 `GlanceAppDelegate.applicationDidFinishLaunching` 与
    /// `MenuBarExtra.label.onAppear` 双入口触发（谁先到谁跑，只执行一次）。
    private func performLaunchSetupIfNeeded() {
        guard !launchGate.didSetup else { return }
        launchGate.didSetup = true

        launchGate.statusBarController = StatusBarPopoverController(
            permissions: permissions,
            onOpenPermissions: { showPermissions() },
            onOpenCheatSheet: { showCheatSheet() },
            onOpenSettings: { showSettings() },
            onCheckForUpdates: { UpdateChecker.checkForUpdates() },
            onDockConfigChanged: {
                syncDockSubsystem(permissionsGranted: permissions.accessibilityGranted, dismissIfVisible: true)
            },
            onQuit: { NSApplication.shared.terminate(nil) }
        )

        launchGate.reopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: .glanceReopenSettings,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                showSettings()
            }
        }

        // 恢复守卫 + 启动自愈要先装:上一次运行如果被 SIGKILL,原生 ⌘Tab 会一直死着
        // (见 NativeSwitcherHotkeys),这件事与权限是否齐备无关
        NativeHotkeyGuards.install()
        NativeHotkeyGuards.recoverDirtyExitOnLaunch()
        let axReadyNow = AXIsProcessTrusted()
        // 先于 Dock 恢复运行；若 Dock 同时开启且 AX 就绪，合并为单次 killall Dock 避免双闪
        // 注意：缺权冷启动传入 permissionsGranted: false，避免“先接管 killall Dock 后回滚”双重闪烁。
        var pendingDockReloadFromGesture = NativeGestureTakeover.recoverDirtyTakeoverOnLaunchIfNeeded(
            reloadDock: !Keys.isDockEnabled,
            permissionsGranted: axReadyNow
        )
        let launchMcEnabled = StagePolicy.isTakeoverEnabled()
        let launchExposeEnabled = StagePolicy.isAppExposeTakeoverEnabled()
        launchGate.lastStageGesturePrefs = (launchMcEnabled, launchExposeEnabled, StagePolicy.swipeFingers())
        if axReadyNow && (launchMcEnabled || launchExposeEnabled) {
            pendingDockReloadFromGesture = NativeGestureTakeover.apply(
                missionControlEnabled: launchMcEnabled,
                appExposeEnabled: launchExposeEnabled,
                reloadDock: !Keys.isDockEnabled
            ) || pendingDockReloadFromGesture
        }
        let dockDidReloadOnLaunch = NativeDockTakeover.recoverDirtyTakeoverOnLaunchIfNeeded(
            permissionsGranted: axReadyNow
        )
        launchGate.stageGestureTakeoverObserver = NotificationCenter.default.addObserver(
            forName: .glanceStageGestureTakeoverDidChange,
            object: nil,
            queue: .main
        ) { [permissions] _ in
            Task { @MainActor in
                let mcEnabled = StagePolicy.isTakeoverEnabled()
                let exposeEnabled = StagePolicy.isAppExposeTakeoverEnabled()
                syncStageGestureTakeover(permissionsGranted: permissions.accessibilityGranted)
                if (mcEnabled || exposeEnabled) && permissions.accessibilityGranted {
                    ThreeFingerTap.shared.start()
                }
            }
        }
        launchGate.didBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [permissions] _ in
            Task { @MainActor in
                syncStageGestureTakeover(permissionsGranted: permissions.accessibilityGranted)
            }
        }
        launchGate.userDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [launchGate, permissions] _ in
            Task { @MainActor in
                guard !launchGate.isSyncingStageGestureTakeover else { return }
                let current = (
                    mc: StagePolicy.isTakeoverEnabled(),
                    expose: StagePolicy.isAppExposeTakeoverEnabled(),
                    fingers: StagePolicy.swipeFingers()
                )
                if let prev = launchGate.lastStageGesturePrefs,
                   prev.mc == current.mc,
                   prev.expose == current.expose,
                   prev.fingers == current.fingers {
                    return
                }
                launchGate.stageSyncWorkItem?.cancel()
                let item = DispatchWorkItem {
                    MainActor.assumeIsolated {
                        syncStageGestureTakeover(permissionsGranted: permissions.accessibilityGranted)
                        if (StagePolicy.isTakeoverEnabled() || StagePolicy.isAppExposeTakeoverEnabled())
                            && permissions.accessibilityGranted {
                            ThreeFingerTap.shared.start()
                        }
                    }
                }
                launchGate.stageSyncWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: item)
            }
        }
        permissions.refresh()
        // ★ 弹窗决策帄到 onChange(见权限 Window 的注释):这里只记读数供对账
        glog("[权限] 启动读数 AX=\(permissions.accessibilityGranted) 录屏=\(permissions.screenCaptureGranted)")
        MruEvidence.shared.start()
        // ★★ 2026-11-25 根因 A:「新打开的 App 进环/程序坞后先显示白纸图标,要等一会才有真 logo」
        //   原来只有 `PanelController.warmIconsInBackground` 在**启动那一刻**给当时的在跑 App 预热,
        //   之后新拉起的 App 没人管 ⇒ 首次被画到必然 cache miss ⇒ 先白纸 ✗
        //   ⇒ 挂系统「App 已启动」通知,新 App 一落地就后台解析好那枚图标(幂等,只注册一次)✓
        IconProvider.startObservingLaunches()
        // ★ 按屏的"最近用过"账簿(2026-09-22 用户实报后加:落点被全局 MRU 跨屏污染 ✗)
        ScreenRecency.shared.start()
        // 缩略图保温:App 激活时就把它那几扇窗拍好(AltTab 的取法,见 ThumbnailRefresher)
        ThumbnailRefresher.shared.start()
        // 僵尸查看器自动退出:预览 / QuickTime / 文本编辑关光全部窗口并切走后自动安静退出
        if permissions.accessibilityGranted {
            ZombieAppReaper.shared.start()
            // 关闭最后可见窗口后自动把焦点还给上一个有窗应用（解决微信等 0 窗霸焦问题）
            // 活跃态门禁由 InteractionArbiter 统一接管（见下方 arbiter.wireAll()）
            FocusReturnOnWindowClose.shared.start()
        }
        // ★ ⌘` 接管:App 层把「Trigger 的钩子」与「App 层的循环器」接起来 ✓
        //   (Trigger 不许反向依赖 App 层 ⇒ 只能在 App 层装配,见 SameAppScreenCycler 头注 ✓)
        hotkeys.onSameAppScreenCycle = { forward in
            Task { @MainActor in SameAppScreenCycler.step(forward: forward) }
        }
        // ★ 2026-10-26 复原(用户:「去看之前 ⌘` 覆盖系统级是什么语义、怎么实现的」):
        //   ⌘` 的接管语义 = **只在当前屏内循环同一个 App 的窗口**,实现就是
        //   `SameAppScreenCycler.step`(带屏隔离,见 ScreenScopedSwitching.swift)。
        //   我上一版自己造了"开局 + moveWindow + 定时确认"一套 ⇒ 语义跑偏 ✗
        //   ⇒ 回到既有实现,⌘` 正向、⌘⇧` 反向,两条都走同一个入口 ✓
        hotkeys.onRaisePreview = { forward in
            Task { @MainActor in SameAppScreenCycler.step(forward: forward) }
        }
        // ⌘` 新语义(2026-10-27):唤起"只有窗口"的一局(托盘 / 芯片轨道,**没有环**),
        // 默认先切一扇;松手才真正切窗(确认由触发层的 `.confirm` 发下来)✓
        hotkeys.onWindowsSession = { [weak panelController] forward in
            yieldDockForSwitcher(reason: "切换器唤起互斥")
            return panelController?.beginWindows(reverse: !forward) ?? false
        }
        hotkeys.onAction = { [weak panelController] a in
            switch a {
            case .begin, .beginReverse:
                yieldDockForSwitcher(reason: "切换器唤起互斥")
            default:
                break
            }
            panelController?.handle(a)
        }
        hotkeys.onCmdClick = { point in CmdClickFix.handle(point: point) }
        // 双击 ⌥ 把指针送到下一块屏（仅"旁观"事件流，绝不吞键）。默认关，
        // 开关 key: pointer.doubleOptionJumps(触发键 2026-09-17 由 ⌃ 改 ⌥:与 IDEA 冲突)
        if permissions.accessibilityGranted {
            DoubleOptionTap.shared.start()
        }
        // ★ 双击 ⌥ 的"跳屏 + 落焦"整件事在 App 层(Trigger 只报"发生了" ✓)
        DoubleOptionTap.shared.onJumpToNextDisplay = { DoubleOptionJump.jumpToNextDisplay() }
        // 跨屏送窗(ADR-0016):走**独立注册的快捷键**(默认 ⌘⇧M,可在设置里录 ✓)；
        // 面板打开时若选中了有效 App 组，按 ⌘⇧M 或 ⌘⌥⇧M 均整组送该 App 的全部可见窗到下一屏，并乐观收缩面板；
        // 面板未打开时：⌘⇧M 送当前落焦单窗，⌘⌥⇧M 送前台 App 在当前屏的全部可见窗 ✓
        let moveSelectedPanelGroupOr: (@escaping @MainActor () async -> Void) -> Void = { [weak panelController] fallback in
            Task { @MainActor in
                if panelController?.isVisible == true {
                    if let target = panelController?.selectedAppGroupForScreenMove() {
                        var dispatchedWIDs: Set<CGWindowID>?
                        await MoveFocusedWindowToNextScreen.runForAppGroup(
                            pid: target.pid,
                            appName: target.appName,
                            windows: target.windows,
                            sourceScreen: target.screen,
                            onDispatched: { movedWIDs in
                                dispatchedWIDs = movedWIDs
                                panelController?.applyOptimisticAppGroupMoved(pid: target.pid, movedWIDs: movedWIDs)
                            }
                        )
                        if let dispatchedWIDs {
                            panelController?.reconcileAfterScreenMove(movedWIDs: dispatchedWIDs)
                        }
                    }
                    return
                }
                await fallback()
                panelController?.invalidateWarmScreenCaches()
            }
        }
        hotkeys.onMoveWindowToNextScreen = {
            moveSelectedPanelGroupOr { await MoveFocusedWindowToNextScreen.run() }
        }
        hotkeys.onMoveAppWindowsToNextScreen = {
            moveSelectedPanelGroupOr { _ = await MoveFocusedWindowToNextScreen.runForFrontmostApp() }
        }
        // ★ 常驻程序坞 + 跨屏送窗的**留白**接线(ADR-0018):目标屏若有常驻条带占位,
        //   "撑满屏幕"要按 `DockController` 算出的剩余可见区算,
        //   否则窗口正好压在条带上(底部那条被遮)。没占位 ⇒ 返回 nil ⇒ 退回系统可见区 ✓
        MoveFocusedWindowToNextScreen.reservedVisibleFrameProvider = { [weak dockController] screen in
            dockController?.reservedQuartzVisibleFrame(for: screen)
        }
        // 三指点按 = 唤起面板且**这一局不散场**(见 ThreeFingerTap:原始触摸只在私有框架里)。
        // 默认关;开着三指拖移也能共存 —— 判据是"恰好三指且 ≤0.3s"
        ThreeFingerTap.shared.onFire = { [weak panelController] in
            yieldDockForSwitcher(reason: "三指唤起互斥")
            if ThreeFingerTap.shared.isDoubleTapEnabled {
                panelController?.armThreeFingerDoubleTapRevealDelay(ms: 165)
            }
            if hotkeys.beginPinnedSession() {
                panelController?.markThreeFingerSingleTapSession()
            } else {
                panelController?.clearPendingRevealDelayOverride()
            }
        }
        ThreeFingerTap.shared.canConfirmDoubleTap = { [weak panelController] in
            panelController?.canConfirmThreeFingerDoubleTap ?? false
        }
        ThreeFingerTap.shared.onDoubleTapConfirm = { [weak panelController] in
            panelController?.confirmThreeFingerDoubleTap()
        }
        // ★ 三指/四指轻点与"三指起拖"分不开(拖移锁定时更是如此 ✗)⇒
        //   生效后 0.3s 若系统真在拖拽,就撤销这次唤起(见 cancelIfDragStarted ✓)
        ThreeFingerTap.onDragMisfire = { [weak panelController] in
            ThreeFingerTap.shared.resetDoubleTapPending()
            panelController?.dismissAfterGestureMisfire()
        }
        // 四指轻点(T91)= **唤起并直接进未启动环**。同一枚检测器,手指越多越具体:
        // 三指 = 打开这个工具;四指 = 跳过已启动的,直接看没启动的。
        // 走控制器自己的入口(闸都在它手里:launchables 空 / 已经在未启动环里 ⇒ 安静不动)
        ThreeFingerTap.shared.onFireFour = { [weak panelController] in
            yieldDockForSwitcher(reason: "四指唤起互斥")
            hotkeys.beginPinnedSession()
            panelController?.invalidateThreeFingerDoubleTapSession()
            panelController?.requestLaunchRing()   // ⚠️ 只记意图:此刻 launchables 还是上一局的
        }
        // ★ 自由排窗工作台（Stage 1）手势、逃生口与快捷键装配
        stageController.onShowNativeMissionControlEscape = {
            NativeDockGuard.shared.notifySystemGesture(reason: "Stage 逃生口进原生调度中心")
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Mission Control.app"))
        }
        ThreeFingerTap.shared.isStageSwipeEnabled = { StagePolicy.isTakeoverEnabled() }
        ThreeFingerTap.shared.isStageAppExposeSwipeEnabled = { StagePolicy.isAppExposeTakeoverEnabled() }
        ThreeFingerTap.shared.stageOverlayMode = { [weak stageController] in
            stageController?.overlayModeNonisolated ?? .none
        }
        ThreeFingerTap.shared.isStageVisible = { [weak stageController] in
            stageController?.isInteractiveOverlayVisibleNonisolated ?? false
        }
        ThreeFingerTap.shared.stageSwipeRequiredFingers = { NativeGestureTakeover.effectiveFingerCount() }
        ThreeFingerTap.shared.shouldBlockStageSwipeOpen = { [weak panelController] in
            MainActor.assumeIsolated {
                if let reason = ThreeFingerTap.stageSwipeBlockReasonForCapture() {
                    return reason
                }
                if let reason = ThreeFingerTap.stageSwipeBlockReasonForFrontmostApp() {
                    return reason
                }
                if panelController?.isStageActive == true {
                    return "切换器面板开启中"
                }
                return nil
            }
        }
        ThreeFingerTap.shared.onStageSwipeEvent = { [weak stageController] event in
            stageController?.handleSwipeEvent(event)
        }
        ThreeFingerTap.shared.refreshStageSwipeConfig()
        hotkeys.onStageToggle = { [weak stageController] in
            stageController?.toggle()
        }
        hotkeys.onStageUndoClear = { [weak stageController] in
            stageController?.undoFocusClear()
        }
        hotkeys.onStageQuickApply = { [weak stageController] idx in
            stageController?.quickApplyTemplate(atOneBasedIndex: idx)
        }
        // ★ 门禁(2026-11-09 用户实报「没给权限三指也能唤起」):三指/四指走
        //   MultitouchSupport,**不需要辅助功能权限** —— 启动就缺权时不能装它。
        //   Trigger 禁引 PermissionMonitor ⇒ 由 App 层在这里决定装不装。
        //   权限齐了之后的重装走 onChange(of: permissions.accessibilityGranted) 的 granted 分支 ✓
        if permissions.accessibilityGranted { ThreeFingerTap.shared.start() }
        hotkeys.onScroll = { [weak panelController] e in panelController?.handleScrollEvent(e) }
        // T91 表一 ⑤:别处的键盘输入 ⇒ 钉住的那一局自己收("牛皮糖")
        hotkeys.onElsewhereInput = { [weak panelController] in
            panelController?.dismissForOutsideInput()
        }
        panelController.onSessionEnd = { [weak hotkeys] in
            hotkeys?.endSession()
            ZombieAppReaper.shared.sweepSoon(delay: 0.15)
        }
        panelController.isPinnedSession = { [weak hotkeys] in
            hotkeys?.isPinnedSession ?? false
        }
        panelController.onOpenCheatSheet = { showCheatSheet() }
        // 独立程序坞、自由排窗工作台与切换器面板、边缘传感器、焦点归还的跨子系统互斥统一交由 InteractionArbiter 仲裁（ADR-0018）
        let arbiter = InteractionArbiter(
            hotkeys: hotkeys,
            panelController: panelController,
            dockController: dockController,
            dockEdgeSensor: dockEdgeSensor,
            stageController: stageController
        )
        launchGate.interactionArbiter = arbiter
        arbiter.wireAll()
        DoubleOptionJump.isInteractionBusy = { [weak arbiter] in
            arbiter?.isAnyInteractionBusy ?? false
        }
        ZombieAppReaper.shared.isInteractionBusy = { [weak arbiter] in
            arbiter?.isAnyInteractionBusy ?? false
        }
        if permissions.accessibilityGranted { hotkeys.start() }
        if permissions.allGranted { scheduleWarmup() }
        let dockReloaded = syncDockSubsystem(permissionsGranted: permissions.accessibilityGranted)
        if permissions.accessibilityGranted {
            FrontmostAXHub.shared.refreshFrontmostObserver()
        }
        if pendingDockReloadFromGesture && !dockDidReloadOnLaunch && !dockReloaded {
            NativeDockTakeover.reloadDockProcessIfNeeded(waitForExit: false)
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        launchGate.wakeObservers = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
        ].map { name in
            wsCenter.addObserver(forName: name, object: nil, queue: .main) { [launchGate, permissions] _ in
                Task { @MainActor in
                    NativeGestureTakeover.synchronizeTrackpadDomains()
                    ThreeFingerTap.shared.refreshStageSwipeConfig()
                    launchGate.wakeVerifyWorkItem?.cancel()
                    let item = DispatchWorkItem {
                        MainActor.assumeIsolated {
                            guard permissions.accessibilityGranted else { return }
                            let gestureNeedsDockReload = syncStageGestureTakeover(permissionsGranted: true, reloadDock: false)
                            let dockReloaded = Keys.isDockEnabled
                                ? NativeDockTakeover.verifyAndReapplyIfNeeded(glancePosition: Keys.currentDockPosition)
                                : false
                            if gestureNeedsDockReload && !dockReloaded {
                                NativeDockTakeover.reloadDockProcessIfNeeded(waitForExit: false)
                            }
                        }
                    }
                    launchGate.wakeVerifyWorkItem = item
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
                }
            }
        }
        // 系统休眠 / 熄屏温和瘦身：仅在面板/托盘不可见时释放过期快照与已退出 PID 图标，保留热图供唤醒秒开
        launchGate.sleepTrimObservers = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
        ].map { name in
            wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak stageController, weak dockController] _ in
                Task { @MainActor in
                    guard !PanelStageProbe.isVisible() else { return }
                    Snapshotter.shared.trimForSleep()
                    LivePreviewPool.shared.trimRetainedFrames(reason: "系统休眠")
                    ImageCacheRegistry.trimAll(keepingFraction: 0.25)
                    stageController?.trimForIdleOrSleep(critical: false)
                    dockController?.reclaimIdleBackingStores(includeAutoHideStrip: true)
                    IconProvider.reapTerminatedPIDs()
                    DockAppsProvider.trimIconCache(keepingActiveCandidates: true)
                }
            }
        }
        // 系统内存压力监听：.warning 按热保留瘦身，.critical 全量释放可重建图像与色板缓存
        let pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressureSource.setEventHandler { [weak pressureSource, weak stageController, weak dockController] in
            guard let source = pressureSource else { return }
            let isCritical = source.data.contains(.critical)
            Task { @MainActor in
                let beforeMB = Double(Snapshotter.shared.cacheMemoryBytes) / 1_048_576.0
                Snapshotter.shared.trimForMemoryPressure(critical: isCritical)
                LivePreviewPool.shared.trimRetainedFrames(reason: isCritical ? "内存临界压力" : "内存警告压力")
                stageController?.trimForIdleOrSleep(critical: isCritical)
                dockController?.reclaimIdleBackingStores(includeAutoHideStrip: true)
                if isCritical {
                    ImageCacheRegistry.resetAll()
                    IconTint.reset()
                } else {
                    ImageCacheRegistry.trimAll(keepingFraction: 0.5)
                }
                IconProvider.trimCaches(critical: isCritical)
                DockAppsProvider.trimIconCache(keepingActiveCandidates: !isCritical)
                let afterMB = Double(Snapshotter.shared.cacheMemoryBytes) / 1_048_576.0
                glog(String(format: "[内存] 系统内存压力(%@) ⇒ 快照缓存 %.1fMB → %.1fMB，已同步瘦身图片/图标缓存",
                            isCritical ? "critical" : "warning", beforeMB, afterMB))
            }
        }
        pressureSource.resume()
        launchGate.memoryPressureSource = pressureSource
        // 冷启动 +4s 空闲后拉起 Sparkle 24h 自动检查器：避开首局预热与冷扫屏，且不受 TCC 门禁影响
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            UpdateChecker.start()
        }
    }

    /// 切换器（⌘Tab / ⌘` / 三指 / 四指）唤起时与程序坞的互斥策略，委托给 `InteractionArbiter`。
    private func yieldDockForSwitcher(reason: String) {
        if let arbiter = launchGate.interactionArbiter {
            arbiter.yieldDockForSwitcher(reason: reason)
            return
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

    /// 同步原生调度中心/Exposé 手势接管与 ThreeFingerTap 缓存配置（防 UserDefaults 自触发死循环，尊重冷启动 TCC 复核期）。
    /// - Returns: `true` 表示写入了新偏好且因 `reloadDock == false` 待合并重载 Dock；否则返回 `false`。
    @discardableResult
    private func syncStageGestureTakeover(permissionsGranted: Bool, reloadDock: Bool = true) -> Bool {
        if !permissionsGranted && permissions.isLaunchRechecking {
            return false
        }
        launchGate.isSyncingStageGestureTakeover = true
        defer { launchGate.isSyncingStageGestureTakeover = false }

        let mcEnabled = StagePolicy.isTakeoverEnabled()
        let exposeEnabled = StagePolicy.isAppExposeTakeoverEnabled()
        launchGate.lastStageGesturePrefs = (mcEnabled, exposeEnabled, StagePolicy.swipeFingers())

        let needsDockReload: Bool
        if permissionsGranted && (mcEnabled || exposeEnabled) {
            needsDockReload = NativeGestureTakeover.apply(
                missionControlEnabled: mcEnabled,
                appExposeEnabled: exposeEnabled,
                reloadDock: reloadDock
            )
        } else {
            needsDockReload = NativeGestureTakeover.apply(
                missionControlEnabled: false,
                appExposeEnabled: false,
                reloadDock: reloadDock
            )
            NativeGestureTakeover.synchronizeTrackpadDomains()
        }
        ThreeFingerTap.shared.refreshStageSwipeConfig()
        return needsDockReload
    }

    /// 同步原生程序坞接管与边缘传感器（权限缺失或开关关闭时立即停传感器并归还原生程序坞）。
    /// - Returns: `true` 表示本次已通过 `NativeDockTakeover.apply` 触发（或合并调度）了 `killall Dock`；否则返回 `false`。
    @discardableResult
    private func syncDockSubsystem(permissionsGranted: Bool, dismissIfVisible: Bool = false) -> Bool {
        let shouldRun = permissionsGranted && Keys.isDockEnabled
        // ★ 审查 P2:冷启动 TCC 暖机复核还在途(+0.35s / +1.0s)时,`permissionsGranted == false`
        //   很可能是**假阴性** —— 重启后前 1s 内 AX / 录屏探测偶发返回 false。
        //   此时**绝不能**下 `NativeDockTakeover.apply(enabled: false)`:它不是空操作,
        //   它会把上一次真接管写下的快照还原(autohide 改回 + `killall Dock` 一次);
        //   等复核落定"其实权限是齐的",又 `apply(enabled: true)` 再改回来 + `killall Dock` 第二次
        //   ⇒ 冷启动原生 Dock 被连根拔两遍(用户看到 Dock 闪两次 / 桌面跳一下)✗
        //   ⇒ 这一拍只停**自家**传感器与面板(纯本进程状态,可逆、无系统副作用),
        //     原生 Dock 原样**保持不动**,等复核落定后由
        //     `onChange(of: permissions.allGranted)` / `onChange(of: permissions.isLaunchRechecking)` 收口 ✓
        if !shouldRun && permissions.isLaunchRechecking {
            dockEdgeSensor.stop()
            dockEdgeSensor.ignoredDisplayID = nil
            NativeDockGuard.shared.stop()
            dockController.setTrashMonitoringEnabled(false)
            if dockController.isAlwaysOnActive {
                dockController.setAlwaysOnMode(false)
            } else if dockController.isVisible {
                dockController.dismiss(reason: "权限待复核")
            }
            return false
        }
        if shouldRun {
            let didReload = NativeDockTakeover.apply(enabled: true, glancePosition: Keys.currentDockPosition)
            NativeDockGuard.shared.start(glancePosition: Keys.currentDockPosition)
            dockController.setAttentionMonitoringEnabled(Keys.isDockAttentionEnabled)
            dockController.setTrashMonitoringEnabled(Keys.isDockShowTrash)
            let trashDidRelayoutPersistent = (dockController.showsTrashButton != Keys.isDockShowTrash)
                && dockController.isShowingPersistentStrip
            dockController.reloadTrashConfiguration()
            if Keys.isDockAlwaysOn {
                if dockController.isAlwaysOnActive {
                    if !trashDidRelayoutPersistent {
                        dockController.reloadAlwaysOnLayoutIfNeeded()
                    }
                } else {
                    dockController.setAlwaysOnMode(true)
                }
            } else {
                if dockController.isAlwaysOnActive {
                    dockController.setAlwaysOnMode(false)
                } else if dismissIfVisible && dockController.isVisible {
                    dockController.dismiss(reason: "程序坞配置变更")
                }
                dockEdgeSensor.ignoredDisplayID = nil
            }
            dockEdgeSensor.start()
            dockEdgeSensor.reloadConfiguration()
            return didReload
        } else {
            dockEdgeSensor.stop()
            dockEdgeSensor.ignoredDisplayID = nil
            NativeDockGuard.shared.stop()
            dockController.setAttentionMonitoringEnabled(false)
            dockController.setTrashMonitoringEnabled(false)
            if dockController.isAlwaysOnActive {
                dockController.setAlwaysOnMode(false)
            } else if dockController.isVisible {
                dockController.dismiss(reason: permissionsGranted ? "关闭替代程序坞" : "权限收回")
            }
            return NativeDockTakeover.apply(enabled: false)
        }
    }

    /// 设置页应急还原按钮：停传感器、收起面板并强制恢复系统原生程序坞。
    private func restoreNativeDockManually() {
        dockEdgeSensor.stop()
        dockEdgeSensor.ignoredDisplayID = nil
        NativeDockGuard.shared.stop()
        dockController.setTrashMonitoringEnabled(false)
        if dockController.isAlwaysOnActive {
            dockController.setAlwaysOnMode(false)
        } else if dockController.isVisible {
            dockController.dismiss(reason: "手动还原系统程序坞")
        }
        NativeDockTakeover.forceRestoreNativeDock()
    }

    /// 冷启动预热(T86):启动后空闲 2.5s 干两件没人看的事 ——
    /// ① 语境屏枚举 + 预截一遍:把冷枚举管线(T85 实测 256ms:CGWindowList / AX 首连 / SCK 全是
    ///    第一次)与空缓存整个暖掉,首局唤起直接吃热路径(实测上屏 353ms → 84ms);
    /// ② 两块面板窗(NSPanel + SwiftUI hosting)先建好但不显示:首局"开窗 80ms"(T85 实测)
    ///    不占唤起那一拍。
    /// 权限齐了才发:预截没有屏幕录制权限只会白失败;权限中途补齐走 onChange 那条路,同样能到这。
    ///
    /// ★ 2026-09-18 拆成两笔(用户实报「白光又出现了」—— 日志:启动后 1.6s 就唤起,
    /// `[唤起] 缓存 0.0MB/0 张、按键→上屏 264ms`,而 `[保温]` 2538ms 才跑):
    /// 两件事的"贵"差一个量级,不该绑在同一个 2.5s 上 ——
    ///   · 两块面板窗构建 + 首帧合成预热 = 便宜(几十 ms)⇒ 提前到 **0.15s**(2026-11-14 审查:0.6s 的空窗里撞唤起 = 裸奔窗);
    ///   · 冷枚举扫屏 + 全量预截 = 贵(百 ms 级,AX/CGWindowList/SCK 全是第一次)⇒ 仍等 2.5s。
    /// 这样"启动后立刻唤起"也有预热过的合成器与建好的窗口,冷启动的白光没有可乘之机
    /// (扫屏还没跑只影响"第一眼有没有图",那是另一件事,不闪)。
    private func scheduleWarmup() {
        guard !launchGate.didScheduleWarmup else { return }
        launchGate.didScheduleWarmup = true
        // 2026-11-14 审查:0.6 → 0.15。保温(建窗+首帧+图标解码)只花几十 ms,
        //   晚 0.45s 的窗口里用户若按下 ⌥⇥,撞上的是"同步建窗 ~80ms"的裸奔窗(按下没动静然后突然出来)。
        //   扫屏(coldStartSweep)仍留 2.5s —— 那一支才是真贵的(百 ms 级 AX/CGWindowList/SCK)。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [panelController] in
            panelController.prewarmPanels()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [stageController] in
            stageController.prewarmOverlayIfNeeded()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            ThumbnailRefresher.shared.coldStartSweep()   // 这一支用不到 panelController ⇒ 别写 capture ✗
        }
        // 诊断钩子(自动化复现用,平时不生效):`open … --args -debug.autoOpenSettings 1`
        // 启动后自动开一次设置窗 —— 复现"设置窗关闭后 Glance 仍在环里"的病例
        if DebugFlags.autoOpenSettings {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { showSettings() }
        }
        // 🔬 AX 探针(2026-09-19,CatDesk 关窗不出现病例):defaults write debug.axprobePid
        // <pid> 后重启,借本 App 的辅助功能权限查目标进程 AX 眼里的窗口账 ——
        // 判别「CG 全量清单有窗但 onscreen=false」到底是"别屏 Space 的窗"还是"orderOut 的窗"
        if let pidStr = DebugFlags.axprobePid,
           let pid = pid_t(pidStr) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let app = AXUIElementCreateApplication(pid)
                var value: CFTypeRef?
                let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
                print("[AX探针] pid=\(pid) err=\(err.rawValue)")
                if err == .success, let ws = value as? [AXUIElement] {
                    print("[AX探针] AX 窗口数 \(ws.count)")
                    for w in ws {
                        var t: CFTypeRef?
                        AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t)
                        print("[AX探针]   - \(t as? String ?? "(无题)")")
                    }
                }
            }
        }
    }
}
