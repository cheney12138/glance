import AppKit
import GlanceCore
import SwiftUI

/// 快捷键速查卡（独立纸面窗，与设置窗同源 `SettingsTheme`）。
///
/// 设计契约：
/// - 一屏 2×2 等高卡片全览（不设冗余分页，打开 2 秒扫完、按 `Esc` / `/` / `?` 即关）；
/// - 只收录高频与不容易靠直觉猜到的快捷操作；
/// - 全部键位、手势指型与开关状态收口到单一 `SheetConfig: Equatable`，实时同步真实配置。
struct ShortcutCheatSheetView: View {
    var onOpenSettings: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    private struct SheetConfig: Equatable {
        var triggerDisplay: String
        var moveWindowDisplay: String
        var moveAppWindowsDisplay: String
        var stageToggleDisplay: String
        var stageUndoClearDisplay: String
        var stageQuickApply: Bool
        var stageTakeoverMissionControl: Bool
        var stageTakeoverAppExpose: Bool
        var stageSwipeFingerLabel: String
        var dockEnabled: Bool
        var graveTakeover: Bool
        var tabEntersLaunch: Bool
        var windowlessMode: WindowlessDisplayMode
        var threeFinger: Bool
        var threeFingerDoubleTap: Bool
        var doubleOption: Bool
        var scrollMovesSelection: Bool

        static func load(cachedThreeFingerDrag: Bool) -> SheetConfig {
            let ud = UserDefaults.standard
            let fingerLabel: String = {
                if cachedThreeFingerDrag { return "四指" }
                switch StagePolicy.swipeFingers(from: ud) {
                case .three: return "三指"
                case .four:  return "四指"
                case .auto:  return "三/四指"
                }
            }()
            return SheetConfig(
                triggerDisplay: TriggerConfig.load().display,
                moveWindowDisplay: TriggerConfig.loadMoveWindow().display,
                moveAppWindowsDisplay: TriggerConfig.loadMoveAppWindows().display,
                stageToggleDisplay: TriggerConfig.loadStageToggle().display,
                stageUndoClearDisplay: TriggerConfig.loadStageUndoClear().display,
                stageQuickApply: (ud.object(forKey: Keys.stageQuickApplyEnabled) as? Bool) ?? KeyDefaults.stageQuickApplyEnabled,
                stageTakeoverMissionControl: StagePolicy.isTakeoverEnabled(from: ud),
                stageTakeoverAppExpose: StagePolicy.isAppExposeTakeoverEnabled(from: ud),
                stageSwipeFingerLabel: fingerLabel,
                dockEnabled: (ud.object(forKey: Keys.dockEnabled) as? Bool) ?? KeyDefaults.dockEnabled,
                graveTakeover: (ud.object(forKey: Keys.triggerTakeoverGraveCyclesWindows) as? Bool) ?? KeyDefaults.takeoverGraveCyclesWindows,
                tabEntersLaunch: (ud.object(forKey: Keys.panelTabEntersLaunchSection) as? Bool) ?? KeyDefaults.tabEntersLaunchSection,
                windowlessMode: Keys.windowlessDisplayMode,
                threeFinger: (ud.object(forKey: Keys.pointerThreeFingerTapPanel) as? Bool) ?? KeyDefaults.threeFingerTapPanel,
                threeFingerDoubleTap: (ud.object(forKey: Keys.pointerThreeFingerDoubleTapSwitch) as? Bool) ?? KeyDefaults.threeFingerDoubleTapSwitch,
                doubleOption: (ud.object(forKey: Keys.pointerDoubleOptionJumps) as? Bool) ?? KeyDefaults.doubleOptionJumps,
                scrollMovesSelection: (ud.object(forKey: Keys.switchScrollMovesSelection) as? Bool) ?? true
            )
        }
    }

    @State private var cachedThreeFingerDrag: Bool = false
    @State private var config: SheetConfig = .load(cachedThreeFingerDrag: false)
    @State private var keyMonitor: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topBar

            SettingsTheme.prism
                .frame(height: SettingsMetrics.prismHeight)
                .opacity(SettingsMetrics.prismOpacity)

            SheetOverviewGrid(config: config)
                .equatable()
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(width: 820, height: 456, alignment: .top)
        }
        .frame(width: 820, height: 498)
        .background {
            SettingsWindowChrome().frame(width: 0, height: 0)
            SettingsTheme.paper
        }
        .ignoresSafeArea(.container, edges: .top)
        .focusEffectDisabled(!SettingsTheme.showsFocusRing)
        .onAppear {
            cachedThreeFingerDrag = Self.readTrackpadThreeFingerDragEnabled()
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

    // MARK: - 顶栏

    private var topBar: some View {
        HStack(spacing: 12) {
            Text("快捷键速查")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(SettingsTheme.ink)

            Spacer()

            HStack(spacing: 4) {
                SheetKeycap(text: "Esc")
                Text("关闭")
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsTheme.ink2)
            }

            if let onOpenSettings {
                Rectangle()
                    .fill(SettingsTheme.hairline)
                    .frame(width: 1, height: 12)

                Button {
                    dismiss()
                    onOpenSettings()
                } label: {
                    Text("调整设置")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SettingsTheme.beam)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                }
                .buttonStyle(SettingsButtonStyle(cornerRadius: 6))
            }
        }
        .padding(.leading, 78)
        .padding(.trailing, 16)
        .frame(height: 40)
    }

    // MARK: - 一屏 2×2 速查网格（上行 6+6，下行 5+5）

    private struct SheetOverviewGrid: View, Equatable {
        let config: SheetConfig

        private var secondaryAreaName: String {
            config.windowlessMode == .secondSegment ? "无窗与未启动区" : "未启动区"
        }

        private var stageUpSwipeLabel: String { "\(config.stageSwipeFingerLabel)上滑" }
        private var stageDownSwipeLabel: String { "\(config.stageSwipeFingerLabel)下滑" }

        var body: some View {
            VStack(spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    SheetSectionCard(
                        title: "切换面板",
                        icon: "rectangle.stack",
                        rows: [
                            .init("唤起 / 切换应用", tokens: [.key(config.triggerDisplay), .slash, .key("⇧" + config.triggerDisplay)]),
                            .init("同应用窗口切换", tokens: [.key(config.graveTakeover ? "⌘`" : "`")]),
                            .init(
                                "进出\(secondaryAreaName)",
                                tokens: config.tabEntersLaunch
                                    ? [.key("↓"), .slash, .key("↑"), .slash, .key("Tab")]
                                    : [.key("↓"), .slash, .key("↑")]
                            ),
                            .init("退出 / 关窗 / 最小化 / 隐藏", tokens: [.key("⌘Q"), .key("⌘W"), .key("⌘M"), .key("⌘H")]),
                            .init("窗口全屏切换", tokens: [.key("⌘F")]),
                            .init("面板内横移选中应用", tokens: [.gesture("双指滑动", icon: "hand.draw")], mutedNote: config.scrollMovesSelection ? nil : "未开启"),
                        ]
                    )

                    SheetSectionCard(
                        title: "自由排窗工作台",
                        icon: "rectangle.split.2x2",
                        rows: [
                            .init(
                                "打开 / 关闭工作台",
                                tokens: config.stageTakeoverMissionControl
                                    ? [.key(config.stageToggleDisplay), .slash, .gesture(stageUpSwipeLabel, icon: "arrow.up")]
                                    : [.key(config.stageToggleDisplay)],
                                mutedNote: config.stageTakeoverMissionControl ? nil : "上滑未开"
                            ),
                            .init("竖切 / 横切 / 合并格子", tokens: [.key("V"), .key("H"), .key("X")]),
                            .init("拖分割线时临时关闭磁吸", tokens: [.key("⌥"), .plus, .gesture("拖动", icon: "arrow.left.and.right")]),
                            .init("底栏打开窗口并关闭工作台", tokens: [.gesture("双击窗口卡", icon: "cursorarrow.click.2")]),
                            .init("应用排布 / 全部撑满", tokens: [.key("⌘↩"), .slash, .key("⌘F")]),
                            .init(
                                "还原收起窗 / 快捷套用版式",
                                tokens: [.key(config.stageUndoClearDisplay), .slash, .key("⌃⌥1–9")],
                                mutedNote: config.stageQuickApply ? nil : "快捷套用未开"
                            ),
                        ]
                    )
                }

                HStack(alignment: .top, spacing: 12) {
                    SheetSectionCard(
                        title: "应用聚焦窗格",
                        icon: "square.grid.2x2",
                        rows: [
                            .init(
                                "唤起当前应用聚焦",
                                tokens: [.gesture(stageDownSwipeLabel, icon: "arrow.down")],
                                mutedNote: config.stageTakeoverAppExpose ? nil : "未开启"
                            ),
                            .init("当前应用窗口一键并排", tokens: [.key("⌘T")]),
                            .init("撑满全部 / 撑满并聚焦", tokens: [.key("⌘F"), .slash, .key("⌘⇧F")]),
                            .init("关窗 / 最小化 / 送去另一屏", tokens: [.key("⌘W"), .key("⌘M"), .key("⌘⇧M")]),
                            .init("呼出系统原生调度中心", tokens: [.key("⌥F3")]),
                        ]
                    )

                    SheetSectionCard(
                        title: "程序坞、手势与多屏",
                        icon: "dock.rectangle",
                        rows: [
                            .init("跨屏送单窗 / 送应用全部窗", tokens: [.key(config.moveWindowDisplay), .slash, .key(config.moveAppWindowsDisplay)]),
                            .init("指针与焦点跳到下一屏", tokens: [.gesture("双击 ⌥", icon: "display.2")], mutedNote: config.doubleOption ? nil : "未开启"),
                            .init(
                                "三指唤面板 / 三指双击快切",
                                tokens: [.gesture("三指轻点", icon: "hand.tap"), .slash, .gesture("双击", icon: "hand.tap")],
                                mutedNote: config.threeFinger ? (config.threeFingerDoubleTap ? nil : "双击未开") : "未开启"
                            ),
                            .init(
                                "程序坞右键 · 切跨屏关窗 / 强退",
                                tokens: [.gesture("右键", icon: "contextualmenu.and.cursorarrow"), .plus, .key("⌥")],
                                mutedNote: config.dockEnabled ? nil : "未开启"
                            ),
                            .init(
                                "拖文件强制打开 / 临时系统坞",
                                tokens: [.key("⌘⌥"), .plus, .gesture("拖入", icon: "doc.on.doc"), .slash, .key("⌥⌘D")],
                                mutedNote: config.dockEnabled ? nil : "程序坞未开"
                            ),
                        ]
                    )
                }
            }
        }
    }

    // MARK: - 配置同步与按键监听

    private func reloadFromDefaults() {
        let next = SheetConfig.load(cachedThreeFingerDrag: cachedThreeFingerDrag)
        if config != next {
            config = next
        }
    }

    private static func readTrackpadThreeFingerDragEnabled() -> Bool {
        let domains = [
            "com.apple.AppleMultitouchTrackpad",
            "com.apple.driver.AppleBluetoothMultitouch.trackpad",
        ]
        for domain in domains {
            _ = CFPreferencesAppSynchronize(domain as CFString)
            guard let raw = CFPreferencesCopyAppValue("TrackpadThreeFingerDrag" as CFString, domain as CFString) else {
                continue
            }
            if let boolVal = raw as? Bool {
                if boolVal { return true }
            } else if let numVal = raw as? NSNumber {
                if numVal.intValue == 1 { return true }
            }
        }
        return false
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

// MARK: - 速查卡数据与组件（4pt 栅格、零离屏阴影实体键帽、左说明右对齐）

private enum SheetToken: Equatable, Identifiable {
    case key(String)
    case gesture(String, icon: String)
    case slash
    case plus

    var id: String {
        switch self {
        case .key(let s):            return "k:\(s)"
        case .gesture(let s, let i): return "g:\(s):\(i)"
        case .slash:                 return "sep:/"
        case .plus:                  return "sep:+"
        }
    }
}

private struct SheetRow: Equatable, Identifiable {
    let id: String
    let label: String
    let tokens: [SheetToken]
    let mutedNote: String?

    init(_ label: String, tokens: [SheetToken], mutedNote: String? = nil) {
        self.id = label
        self.label = label
        self.tokens = tokens
        self.mutedNote = mutedNote
    }
}

private enum CheatSheetPalette {
    static let cardSurface = dynamic(
        NSColor(white: 1.0, alpha: 0.70),
        NSColor(white: 1.0, alpha: 0.045)
    )
    static let keycapSurface = dynamic(
        NSColor(white: 1.0, alpha: 0.92),
        NSColor(white: 1.0, alpha: 0.11)
    )
    static let keycapBorder = dynamic(
        NSColor(srgbRed: 0x16 / 255.0, green: 0x17 / 255.0, blue: 0x1C / 255.0, alpha: 0.14),
        NSColor(white: 1.0, alpha: 0.15)
    )
    /// 1pt 纯矢量底棱（替代高斯 `.shadow`，实体键帽更利落且零离屏渲染开销）
    static let keycapBottomBevel = dynamic(
        NSColor(srgbRed: 0x16 / 255.0, green: 0x17 / 255.0, blue: 0x1C / 255.0, alpha: 0.10),
        NSColor(white: 0.0, alpha: 0.34)
    )
    static let gestureSurface = dynamic(
        NSColor(srgbRed: 0x16 / 255.0, green: 0x17 / 255.0, blue: 0x1C / 255.0, alpha: 0.045),
        NSColor(white: 1.0, alpha: 0.065)
    )
    static let gestureBorder = dynamic(
        NSColor(srgbRed: 0x16 / 255.0, green: 0x17 / 255.0, blue: 0x1C / 255.0, alpha: 0.09),
        NSColor(white: 1.0, alpha: 0.10)
    )

    private static func dynamic(_ light: NSColor, _ dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }
}

private struct SheetSectionCard: View, Equatable {
    let title: String
    let icon: String
    let rows: [SheetRow]

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SettingsTheme.ink2)
                    .frame(width: 16, alignment: .center)

                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)

                Spacer(minLength: 4)
            }
            .padding(.bottom, 8)

            Rectangle()
                .fill(SettingsTheme.hairline)
                .frame(height: 0.5)
                .padding(.bottom, 4)

            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                    SheetRowView(row: row)
                    if idx < rows.count - 1 {
                        Rectangle()
                            .fill(SettingsTheme.hairline.opacity(0.55))
                            .frame(height: 0.5)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(cardShape.fill(CheatSheetPalette.cardSurface))
        .overlay(
            cardShape
                .strokeBorder(SettingsTheme.hairline, lineWidth: 1)
                .allowsHitTesting(false)
        )
    }
}

private struct SheetRowView: View {
    let row: SheetRow

    var body: some View {
        let isMuted = row.mutedNote != nil

        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                Text(row.label)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(isMuted ? SettingsTheme.ink2 : SettingsTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let note = row.mutedNote {
                    Text(note)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(SettingsTheme.ink2.opacity(0.75))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                ForEach(Array(row.tokens.enumerated()), id: \.offset) { _, token in
                    switch token {
                    case .key(let text):
                        SheetKeycap(text: text, muted: isMuted)
                    case .gesture(let text, let icon):
                        SheetGestureBadge(text: text, icon: icon, muted: isMuted)
                    case .slash:
                        Text("/")
                            .font(.system(size: 10.5, weight: .regular))
                            .foregroundStyle(SettingsTheme.ink2.opacity(0.65))
                    case .plus:
                        Text("+")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(SettingsTheme.ink2.opacity(0.75))
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
        }
        .frame(height: 27)
    }
}

private struct SheetKeycap: View {
    let text: String
    var muted: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)

        Text(text)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(muted ? SettingsTheme.ink2 : SettingsTheme.ink)
            .padding(.horizontal, 6)
            .frame(minWidth: 22, minHeight: 20)
            .background {
                ZStack {
                    shape
                        .fill(CheatSheetPalette.keycapBottomBevel)
                        .offset(y: 1)
                    shape
                        .fill(CheatSheetPalette.keycapSurface)
                }
            }
            .overlay(
                shape
                    .strokeBorder(CheatSheetPalette.keycapBorder, lineWidth: 0.75)
                    .allowsHitTesting(false)
            )
            .opacity(muted ? 0.72 : 1.0)
    }
}

private struct SheetGestureBadge: View {
    let text: String
    let icon: String
    var muted: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(SettingsTheme.ink2)

            Text(text)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(muted ? SettingsTheme.ink2 : SettingsTheme.ink)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .frame(minHeight: 20)
        .background(shape.fill(CheatSheetPalette.gestureSurface))
        .overlay(
            shape
                .strokeBorder(CheatSheetPalette.gestureBorder, lineWidth: 0.75)
                .allowsHitTesting(false)
        )
        .opacity(muted ? 0.72 : 1.0)
    }
}
