import AppKit
import GlanceCore
import SwiftUI

/// 快捷键速查卡（轻量独立纸面窗，与设置/权限窗同源 `SettingsTheme`）。
///
/// 纪律：
/// - 所有键帽均从真实配置读取（触发键、送窗键、功能开关），绝不硬写死；
/// - 一屏 3 栏扫完，按 `Esc` / `?` / 红灯即关。
struct ShortcutCheatSheetView: View {
    var onOpenSettings: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var trigger = TriggerConfig.load()
    @State private var moveWindow = TriggerConfig.loadMoveWindow()
    @State private var moveAppWindows = TriggerConfig.loadMoveAppWindows()
    @State private var stageToggle = TriggerConfig.loadStageToggle()
    @State private var stageUndoClear = TriggerConfig.loadStageUndoClear()
    @State private var stageQuickApply = (UserDefaults.standard.object(forKey: Keys.stageQuickApplyEnabled) as? Bool) ?? KeyDefaults.stageQuickApplyEnabled
    @State private var digitPicksApp = Keys.digitPicksApp
    @State private var graveTakeover = (UserDefaults.standard.object(forKey: Keys.triggerTakeoverGraveCyclesWindows) as? Bool) ?? KeyDefaults.takeoverGraveCyclesWindows
    @State private var tabEntersLaunch = (UserDefaults.standard.object(forKey: Keys.panelTabEntersLaunchSection) as? Bool) ?? KeyDefaults.tabEntersLaunchSection
    @State private var windowlessMode: WindowlessDisplayMode = Keys.windowlessDisplayMode
    @State private var threeFinger = (UserDefaults.standard.object(forKey: Keys.pointerThreeFingerTapPanel) as? Bool) ?? KeyDefaults.threeFingerTapPanel
    @State private var threeFingerDoubleTap = (UserDefaults.standard.object(forKey: Keys.pointerThreeFingerDoubleTapSwitch) as? Bool) ?? KeyDefaults.threeFingerDoubleTapSwitch
    @State private var fourFinger = (UserDefaults.standard.object(forKey: Keys.pointerFourFingerTapLaunchRing) as? Bool) ?? KeyDefaults.fourFingerTapLaunchRing
    @State private var doubleOption = (UserDefaults.standard.object(forKey: Keys.pointerDoubleOptionJumps) as? Bool) ?? KeyDefaults.doubleOptionJumps
    @State private var keyMonitor: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 顶栏（0…39pt 给系统原生红绿灯让位，78pt 起步避开 12…68pt 灯组）
            HStack(spacing: 10) {
                Text("快捷键速查")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                Spacer()
                Text("按 Esc 关闭")
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsTheme.ink2)
                if let onOpenSettings {
                    Button("调整设置") {
                        dismiss()
                        onOpenSettings()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(SettingsTheme.beam)
                    .padding(.leading, 6)
                }
            }
            .padding(.leading, 78)
            .padding(.trailing, 18)
            .frame(height: SettingsMetrics.prismTop)

            SettingsTheme.prism
                .frame(height: SettingsMetrics.prismHeight)
                .opacity(SettingsMetrics.prismOpacity)

            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 20) {
                    column(title: "唤起与切窗", items: [
                        .init(key: trigger.display, label: "唤起 / 下一个 App"),
                        .init(key: "⇧" + trigger.display, label: "上一个 App"),
                        .init(key: "← / →", label: "跳到首 / 末格"),
                        .init(key: graveTakeover ? "⌘`" : "`", label: "同 App 窗口切换"),
                        .init(key: "1 – 9", label: "直选第 N 个 App", badge: digitPicksApp ? nil : "已关闭"),
                        .init(key: "⇧1 – 9", label: "直选当前 App 第 N 窗"),
                        .init(key: "↩ / ␣", label: "确认切换（钉住态）"),
                        .init(key: "Esc", label: "放弃并关闭面板"),
                    ])

                    Divider().overlay(SettingsTheme.hairline)

                    column(title: "双环与多屏", items: [
                        .init(key: "↓ / ↑", label: windowlessMode == .secondSegment ? "进 / 出第二段（无窗/未启动）" : "进 / 出未启动环"),
                        .init(key: "Tab", label: windowlessMode == .secondSegment ? "走到底进第二段" : "走到底进未启动环", badge: tabEntersLaunch ? nil : "已关闭"),
                        .init(key: moveWindow.display, label: "台前单窗 / 面板整组送去另一屏"),
                        .init(key: moveAppWindows.display, label: "台前应用全部窗送去另一屏"),
                        .init(key: "双击 ⌥", label: "指针与焦点跳到下一屏", badge: doubleOption ? nil : "已关闭"),
                        .init(key: "三指轻点", label: "唤起并保持面板打开", badge: threeFinger ? nil : "已关闭"),
                        .init(key: "三指双击", label: "快速切回上一个 App", badge: (threeFinger && threeFingerDoubleTap) ? nil : "已关闭"),
                        .init(key: "四指轻点", label: windowlessMode == .secondSegment ? "直接打开第二段" : "直接打开未启动环", badge: fourFinger ? nil : "已关闭"),
                        .init(key: "双指滑动", label: "在面板上横移选中"),
                    ])

                    Divider().overlay(SettingsTheme.hairline)

                    column(title: "窗口动作", items: [
                        .init(key: "⌘Q", label: "退出选中 App"),
                        .init(key: "⌘W", label: "关闭选中窗口"),
                        .init(key: "⌘M", label: "最小化选中窗口"),
                        .init(key: "⌘H", label: "隐藏选中 App"),
                        .init(key: "⌘F", label: "选中窗口进出全屏"),
                        .init(key: "⌘+点击", label: "单窗落焦（不级联拉起）"),
                        .init(key: "? / /", label: "打开本速查卡"),
                    ])
                }

                Divider().overlay(SettingsTheme.hairline)

                stageSection
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
        }
        .frame(width: 840)
        .background {
            SettingsWindowChrome().frame(width: 0, height: 0)
            SettingsTheme.paper
        }
        .ignoresSafeArea(.container, edges: .top)
        .focusEffectDisabled(!SettingsTheme.showsFocusRing)
        .onAppear {
            reloadFromDefaults()
            installKeyMonitor()
        }
        .onDisappear { removeKeyMonitor() }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            reloadFromDefaults()
        }
        .onReceive(NotificationCenter.default.publisher(for: .glanceWindowlessModeDidChange)) { _ in
            reloadFromDefaults()
        }
        .onReceive(NotificationCenter.default.publisher(for: .glanceStageHotkeysDidChange)) { _ in
            reloadFromDefaults()
        }
    }

    private struct Item: Identifiable {
        let id = UUID()
        let key: String
        let label: String
        var badge: String? = nil
    }

    private var stageSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(SettingsTheme.ink)
                    .frame(width: 3, height: 11)
                Text("自由排窗台")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(SettingsTheme.ink)
            }
            .padding(.bottom, 2)

            HStack(alignment: .top, spacing: 24) {
                itemList([
                    .init(key: stageToggle.display, label: "打开 / 关闭当前语境屏排窗工作台（或四指/三指上滑）"),
                    .init(key: "V / H / X", label: "工作台内竖切 / 横切 / 合并格子（⌫ 清空槽，[ / ] 调比例）"),
                    .init(key: "⌘↩ / Esc", label: "应用排布到桌面 / 放弃退出"),
                ])
                .frame(minWidth: 410, alignment: .leading)
                itemList([
                    .init(key: stageUndoClear.display, label: "还原排窗时收起的其他窗口"),
                    .init(key: "⌃⌥ 1–9", label: "按当前屏 MRU 快捷套用第 1–9 套版式", badge: stageQuickApply ? nil : "已关闭"),
                    .init(key: "⌥F3", label: "原生调度中心（管理多桌面 Spaces）"),
                ])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func itemList(_ items: [Item]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(items) { item in
                HStack(alignment: .center, spacing: 8) {
                    KeyChip(text: item.key)
                    Text(item.label)
                        .font(.system(size: 12))
                        .foregroundStyle(item.badge == nil ? SettingsTheme.ink : SettingsTheme.ink2)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let badge = item.badge {
                        Text(badge)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(SettingsTheme.ink2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(SettingsTheme.tabRail))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func column(title: String, items: [Item]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(SettingsTheme.ink)
                    .frame(width: 3, height: 11)
                Text(title)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(SettingsTheme.ink)
            }
            .padding(.bottom, 2)

            ForEach(items) { item in
                HStack(alignment: .center, spacing: 8) {
                    KeyChip(text: item.key)
                    Text(item.label)
                        .font(.system(size: 12))
                        .foregroundStyle(item.badge == nil ? SettingsTheme.ink : SettingsTheme.ink2)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let badge = item.badge {
                        Text(badge)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(SettingsTheme.ink2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(SettingsTheme.tabRail))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reloadFromDefaults() {
        let ud = UserDefaults.standard
        trigger = TriggerConfig.load()
        moveWindow = TriggerConfig.loadMoveWindow()
        moveAppWindows = TriggerConfig.loadMoveAppWindows()
        stageToggle = TriggerConfig.loadStageToggle()
        stageUndoClear = TriggerConfig.loadStageUndoClear()
        stageQuickApply = (ud.object(forKey: Keys.stageQuickApplyEnabled) as? Bool) ?? KeyDefaults.stageQuickApplyEnabled
        digitPicksApp = Keys.digitPicksApp
        graveTakeover = (ud.object(forKey: Keys.triggerTakeoverGraveCyclesWindows) as? Bool) ?? KeyDefaults.takeoverGraveCyclesWindows
        tabEntersLaunch = (ud.object(forKey: Keys.panelTabEntersLaunchSection) as? Bool) ?? KeyDefaults.tabEntersLaunchSection
        windowlessMode = Keys.windowlessDisplayMode
        threeFinger = (ud.object(forKey: Keys.pointerThreeFingerTapPanel) as? Bool) ?? KeyDefaults.threeFingerTapPanel
        threeFingerDoubleTap = (ud.object(forKey: Keys.pointerThreeFingerDoubleTapSwitch) as? Bool) ?? KeyDefaults.threeFingerDoubleTapSwitch
        fourFinger = (ud.object(forKey: Keys.pointerFourFingerTapLaunchRing) as? Bool) ?? KeyDefaults.fourFingerTapLaunchRing
        doubleOption = (ud.object(forKey: Keys.pointerDoubleOptionJumps) as? Bool) ?? KeyDefaults.doubleOptionJumps
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Esc (53) 或 / (44) 关闭速查窗
            if event.keyCode == 53 || event.keyCode == 44 {
                dismiss()
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }
}
