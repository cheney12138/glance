import AppKit
import Sparkle

/// 「检查更新…」的全部内容:Sparkle 的标准控制器 + 一条菜单项。
///
/// 为什么用 Sparkle 而不是自己写:Federação —— macOS 上更新这件事有既定做法(appcast + EdDSA 签名 +
/// 替换 .app 的辅助进程),自己写必然在"签名校验、半途失败、权限提升、退场时机"上翻车。
/// 关键点:Sparkle 的安全性独立于 Apple 开发者账号 —— 它用 **EdDSA(Ed25519)** 自己签,
/// 公钥在 `Info.plist` 的 `SUPublicEDKey`,私钥在开发机钥匙串(账号 `glance`)。
/// 所以不需要 99 美元那份账号;代价只有一个:**首次安装**的 DMG 仍会被浏览器打上 quarantine
/// (见 README 的 Updating),而 Sparkle 自己下载的更新不会。
///
/// 自动检查默认开(`SUEnableAutomaticChecks`),周期 24h(Sparkle 默认);关掉它的入口留给设置页,
/// 现在先只暴露"手动检查"这一项 —— 有开关才谈得上打扰,没开关就不必先教用户。
enum UpdateChecker {
    private static let updaterDelegate = UpdaterLifecycleDelegate()
    private static let userDriverDelegate = GentleUpdateReminderDelegate()
    private static let controller = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: updaterDelegate,
        userDriverDelegate: userDriverDelegate
    )

    /// 冷启动空闲后拉起 Sparkle 24h 自动检查器（`static let` 惰性初始化，不显式触碰则永远不跑后台检查）。
    static func start() {
        _ = controller
    }

    static func checkForUpdates() {
        controller.checkForUpdates(nil)
        bringAlertWindowToFrontSoon()
    }

    /// LSUIElement 后台应用在 macOS 14+ 下单次 activate 可能被压在前台应用背面，补一拍显式置顶。
    fileprivate static func bringAlertWindowToFrontSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            for window in NSApp.windows where window.isVisible {
                let cls = NSStringFromClass(type(of: window))
                let wcCls = window.windowController.map { NSStringFromClass(type(of: $0)) } ?? ""
                if wcCls.contains("SUUpdateAlert") || wcCls.contains("SUStatusController") || cls.contains("Sparkle") {
                    NSApp.activate(ignoringOtherApps: true)
                    window.makeKeyAndOrderFront(nil)
                    window.orderFrontRegardless()
                }
            }
        }
    }
}

/// Sparkle 更新生命周期代理：
/// 在自动更新完成校验并即将终止旧实例、拉起新版本前，标记为自重启无缝交接，
/// 避免旧版退出还原 + 新版启动接管在半秒内连续两次 `killall Dock` 触发多屏壁纸丢失。
private final class UpdaterLifecycleDelegate: NSObject, SPUUpdaterDelegate {
    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        NativeDockTakeover.markSelfRelaunching()
    }
}

/// 后台菜单栏应用（`LSUIElement`）的更新弹窗代理：
/// 1. 声明 `supportsGentleScheduledUpdateReminders = true`，消除 Sparkle 后台应用告警；
/// 2. 后台定时查到新版本时（启动满 3s 后 Sparkle 默认不激活后台应用，窗会藏在别的应用后面），
///    等切换器/Dock 托盘不在台上时主动走 `checkForUpdates()`（内部调 `showUpdateInFocus`）弹到最前，交由用户确认。
private final class GentleUpdateReminderDelegate: NSObject, SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        guard immediateFocus else { return false }
        return MainActor.assumeIsolated { !PanelStageProbe.isVisible() }
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        if handleShowingUpdate {
            UpdateChecker.bringAlertWindowToFrontSoon()
            return
        }
        MainActor.assumeIsolated {
            Self.presentScheduledUpdateWhenIdle()
        }
    }

    @MainActor
    private static func presentScheduledUpdateWhenIdle() {
        if PanelStageProbe.isVisible() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                Self.presentScheduledUpdateWhenIdle()
            }
            return
        }
        UpdateChecker.checkForUpdates()
    }
}
