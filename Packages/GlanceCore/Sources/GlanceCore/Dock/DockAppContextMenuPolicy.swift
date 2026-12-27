import Foundation

/// Dock 应用图标右键菜单的纯域策略：根据应用运行状态、跨屏窗口计数与身份标志生成菜单条目序列。
///
/// 不依赖 AppKit / SwiftUI；由 App 层的 `DockController+ContextMenu` 将 `[Entry]` 映射为 `NSMenu`。
public enum DockAppContextMenuPolicy {
    public enum AppState: Equatable, Sendable {
        case running(
            currentScreenWindows: Int,
            minimizedOnCurrentScreen: Int,
            otherScreenWindows: Int,
            isHidden: Bool
        )
        case launching
        case windowlessRunning(isHidden: Bool)
        case unlaunched
    }

    public struct Input: Equatable, Sendable {
        public let appName: String
        public let bundleID: String?
        public let isFinder: Bool
        public let isSelf: Bool
        public let canRevealInFinder: Bool
        public let canHideFromLaunchables: Bool
        public let state: AppState

        public init(
            appName: String,
            bundleID: String?,
            isFinder: Bool,
            isSelf: Bool,
            canRevealInFinder: Bool,
            canHideFromLaunchables: Bool,
            state: AppState
        ) {
            self.appName = appName
            self.bundleID = bundleID
            self.isFinder = isFinder
            self.isSelf = isSelf
            self.canRevealInFinder = canRevealInFinder
            self.canHideFromLaunchables = canHideFromLaunchables
            self.state = state
        }
    }

    public enum Action: Equatable, Sendable {
        case showCurrentScreenWindows
        case minimizeCurrentScreenWindows
        case unminimizeCurrentScreenWindows
        case closeCurrentScreenWindows
        case closeAllScreenWindows
        case openWindowlessApp
        case launchApp
        case newFinderWindow
        case hideApp
        case unhideApp
        case hideOtherApps
        case revealInFinder
        case hideFromLaunchables
        case quitApp
        case forceQuitApp
        case relaunchFinder
    }

    public struct Item: Equatable, Sendable {
        public let title: String
        public let action: Action
        public let isDestructive: Bool
        public let isOptionAlternate: Bool

        public init(
            title: String,
            action: Action,
            isDestructive: Bool = false,
            isOptionAlternate: Bool = false
        ) {
            self.title = title
            self.action = action
            self.isDestructive = isDestructive
            self.isOptionAlternate = isOptionAlternate
        }
    }

    public enum Entry: Equatable, Sendable {
        case header(title: String, subtitle: String?)
        case separator
        case item(Item)
    }

    public static func build(for input: Input) -> [Entry] {
        switch input.state {
        case .running(
            let rawCurrent,
            let rawMinimized,
            let rawOther,
            let isHidden
        ):
            return buildRunning(
                input: input,
                currentScreenWindows: max(0, rawCurrent),
                rawMinimized: rawMinimized,
                otherScreenWindows: max(0, rawOther),
                isHidden: isHidden
            )

        case .launching:
            var entries: [Entry] = [
                .header(title: input.appName, subtitle: "正在启动…"),
            ]
            if input.canRevealInFinder {
                entries.append(.separator)
                entries.append(.item(Item(title: "在访达中显示", action: .revealInFinder)))
            }
            return entries

        case .windowlessRunning(let isHidden):
            var entries: [Entry] = [
                .header(title: input.appName, subtitle: "后台运行中"),
                input.isFinder
                    ? .item(Item(title: "新建访达窗口", action: .newFinderWindow))
                    : .item(Item(title: "打开窗口", action: .openWindowlessApp)),
                .separator,
            ]
            appendAppActions(
                into: &entries,
                input: input,
                isHidden: isHidden,
                includeNewFinderWindow: false
            )
            entries.append(.separator)
            appendExitSection(into: &entries, input: input)
            return entries

        case .unlaunched:
            var entries: [Entry] = [
                .header(title: input.appName, subtitle: "未启动"),
                .item(Item(title: "打开", action: .launchApp)),
            ]
            if input.canRevealInFinder || input.canHideFromLaunchables {
                entries.append(.separator)
                if input.canRevealInFinder {
                    entries.append(.item(Item(title: "在访达中显示", action: .revealInFinder)))
                }
                if input.canHideFromLaunchables {
                    entries.append(.item(Item(title: "从常用列表隐藏", action: .hideFromLaunchables)))
                }
            }
            return entries
        }
    }

    private static func buildRunning(
        input: Input,
        currentScreenWindows: Int,
        rawMinimized: Int,
        otherScreenWindows: Int,
        isHidden: Bool
    ) -> [Entry] {
        let minimizedOnCurrentScreen = min(max(0, rawMinimized), currentScreenWindows)
        let total = currentScreenWindows + otherScreenWindows
        let visible = currentScreenWindows - minimizedOnCurrentScreen
        let allMinimized = currentScreenWindows > 0 && visible == 0
        let isCrossScreen = otherScreenWindows > 0

        let subtitle: String
        if currentScreenWindows == 0 && otherScreenWindows > 0 {
            subtitle = "其他屏幕 \(otherScreenWindows) 个窗口"
        } else if currentScreenWindows == 0 && otherScreenWindows == 0 {
            subtitle = "后台运行中"
        } else if isCrossScreen {
            subtitle = "本屏 \(currentScreenWindows) / 全部 \(total)"
        } else {
            subtitle = "\(currentScreenWindows) 个窗口"
        }

        var entries: [Entry] = [
            .header(title: input.appName, subtitle: subtitle),
        ]

        if currentScreenWindows > 0 {
            if !allMinimized {
                let showTitle = isCrossScreen
                    ? "显示本屏窗口"
                    : (currentScreenWindows == 1 ? "显示窗口" : "显示全部窗口")
                let minimizeTitle = isCrossScreen
                    ? "最小化本屏窗口"
                    : (currentScreenWindows == 1 ? "最小化窗口" : "最小化全部窗口")
                entries.append(.item(Item(title: showTitle, action: .showCurrentScreenWindows)))
                entries.append(.item(Item(title: minimizeTitle, action: .minimizeCurrentScreenWindows)))
            } else {
                let unminimizeTitle = currentScreenWindows == 1
                    ? "还原窗口"
                    : (isCrossScreen ? "还原本屏最小化" : "还原全部最小化")
                entries.append(.item(Item(title: unminimizeTitle, action: .unminimizeCurrentScreenWindows)))
            }

            let closeTitle: String
            if isCrossScreen {
                closeTitle = currentScreenWindows == 1
                    ? "关闭本屏窗口"
                    : "关闭本屏全部窗口 (\(currentScreenWindows))"
            } else {
                closeTitle = currentScreenWindows == 1
                    ? "关闭窗口"
                    : "关闭全部窗口 (\(currentScreenWindows))"
            }
            entries.append(.item(Item(
                title: closeTitle,
                action: .closeCurrentScreenWindows,
                isDestructive: true
            )))

            if isCrossScreen {
                entries.append(.item(Item(
                    title: "关闭所有屏幕窗口 (\(total))",
                    action: .closeAllScreenWindows,
                    isDestructive: true,
                    isOptionAlternate: true
                )))
            }
        } else if otherScreenWindows > 0 {
            entries.append(.item(Item(title: "聚焦应用", action: .openWindowlessApp)))
            entries.append(.item(Item(
                title: "关闭所有屏幕窗口 (\(otherScreenWindows))",
                action: .closeAllScreenWindows,
                isDestructive: true,
                isOptionAlternate: false
            )))
        } else {
            entries.append(
                input.isFinder
                    ? .item(Item(title: "新建访达窗口", action: .newFinderWindow))
                    : .item(Item(title: "打开窗口", action: .openWindowlessApp))
            )
        }

        entries.append(.separator)
        appendAppActions(
            into: &entries,
            input: input,
            isHidden: isHidden,
            includeNewFinderWindow: input.isFinder && (currentScreenWindows > 0 || otherScreenWindows > 0)
        )
        entries.append(.separator)
        appendExitSection(into: &entries, input: input)
        return entries
    }

    private static func appendAppActions(
        into entries: inout [Entry],
        input: Input,
        isHidden: Bool,
        includeNewFinderWindow: Bool
    ) {
        if includeNewFinderWindow {
            entries.append(.item(Item(title: "新建访达窗口", action: .newFinderWindow)))
        }
        entries.append(
            isHidden
                ? .item(Item(title: "显示", action: .unhideApp))
                : .item(Item(title: "隐藏", action: .hideApp))
        )
        entries.append(.item(Item(
            title: "隐藏其他",
            action: .hideOtherApps,
            isOptionAlternate: true
        )))
        if input.canRevealInFinder && !input.isFinder {
            entries.append(.item(Item(title: "在访达中显示", action: .revealInFinder)))
        }
    }

    private static func appendExitSection(
        into entries: inout [Entry],
        input: Input
    ) {
        if input.isFinder {
            entries.append(.item(Item(
                title: "重新开启访达",
                action: .relaunchFinder,
                isDestructive: false,
                isOptionAlternate: false
            )))
        } else {
            entries.append(.item(Item(title: "退出", action: .quitApp)))
            if !input.isSelf {
                entries.append(.item(Item(
                    title: "强制退出",
                    action: .forceQuitApp,
                    isDestructive: true,
                    isOptionAlternate: true
                )))
            }
        }
    }
}
