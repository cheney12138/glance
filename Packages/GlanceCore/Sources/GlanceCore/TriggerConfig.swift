import CoreGraphics
import Foundation

/// 触发键配置(纯类型 + 纯解析,无 AppKit —— 所以它能进 `GlanceCore` 被单测)。
/// 读写口径只有一处:`UserDefaults` 的两个键 + `trigger.takeoverSystemSwitcher` 这个显式接管开关。
///
/// ⇧ 被永久征用为"反向"语义,不许当触发修饰键
public struct TriggerConfig: Equatable {
    public var keyCode: Int64
    public var modifierMask: CGEventFlags
    public var modifierKeyCodes: Set<Int64>
    public var modifierSymbol: String // ⌥ ⌘ ⌃
    public var keyName: String

    public init(keyCode: Int64, modifierMask: CGEventFlags, modifierKeyCodes: Set<Int64>,
                modifierSymbol: String, keyName: String) {
        self.keyCode = keyCode
        self.modifierMask = modifierMask
        self.modifierKeyCodes = modifierKeyCodes
        self.modifierSymbol = modifierSymbol
        self.keyName = keyName
    }

    public var display: String { modifierSymbol + keyName }

    public static let `default` = TriggerConfig(
        keyCode: 0x30, modifierMask: .maskAlternate,
        modifierKeyCodes: [0x3A, 0x3D], modifierSymbol: "⌥", keyName: "Tab"
    )

    /// "接管系统切换器(⌘Tab)"是否由用户**在设置里显式开启**。默认 false。
    ///
    /// 这是本文件里唯一有权改动系统 symbolic hotkey 的开关(见 `NativeSwitcherHotkeys.plan`):
    /// 默认触发键是 ⌥Tab,一行系统设置都不碰。旧版本把"接管"记在触发键上(键 = ⌘Tab 就算接管),
    /// 那条口径已废 —— 见 `HotkeyTapCenter.normalizeLegacyTakeoverState`。
    public static var takeoverEnabled: Bool { takeoverEnabled(in: .standard) }
    public static func takeoverEnabled(in d: UserDefaults) -> Bool {
        d.bool(forKey: "trigger.takeoverSystemSwitcher")
    }

    public static func setTakeover(_ on: Bool) { setTakeover(on, in: .standard) }
    public static func setTakeover(_ on: Bool, in d: UserDefaults) {
        d.set(on, forKey: "trigger.takeoverSystemSwitcher")
    }

    /// **No globals**(参考实现 AltTab #5653 的教训:kernel 不许读全局状态,依赖一律显式传入 ——
    /// 否则它就没法被单测,而单测正是这类"读配置拼值"的逻辑唯一能钉住的地方)。
    public static func load() -> TriggerConfig { load(from: .standard) }

    public static func load(from d: UserDefaults) -> TriggerConfig {
        load(from: d, keyCodeKey: "trigger.keyCode", modifierKey: "trigger.modifier", fallback: .default)
    }

    /// **跨屏送窗**的快捷键（脱面板的全局动作 ✓，ADR-0016）。
    /// 默认 **⌘⇧M**（用户 2026-09-22 口径:「快捷键用 cmd + shift默认」）——
    /// 出厂默认值就写在这里一处 ✓（`Keys` 只管键名，不抄默认值 ✗）
    public static func loadMoveWindow(from d: UserDefaults = .standard) -> TriggerConfig {
        load(from: d, keyCodeKey: "moveWindow.keyCode", modifierKey: "moveWindow.modifier", fallback: moveWindowDefault)
    }

    public static let moveWindowDefault = TriggerConfig(
        keyCode: 0x2E, modifierMask: [.maskCommand, .maskShift],       // M = "move" ✓
        modifierKeyCodes: [0x37, 0x36, 0x38, 0x3C], modifierSymbol: "⌘⇧", keyName: "M"
    )

    /// **跨屏送出当前 App 全部可见窗口**的快捷键（默认 **⌘⌥⇧M**）。
    public static func loadMoveAppWindows(from d: UserDefaults = .standard) -> TriggerConfig {
        load(from: d, keyCodeKey: "moveAppWindows.keyCode", modifierKey: "moveAppWindows.modifier", fallback: moveAppWindowsDefault)
    }

    public static let moveAppWindowsDefault = TriggerConfig(
        keyCode: 0x2E,
        modifierMask: [.maskCommand, .maskAlternate, .maskShift],
        modifierKeyCodes: [0x37, 0x36, 0x3A, 0x3D, 0x38, 0x3C],
        modifierSymbol: "⌘⌥⇧",
        keyName: "M"
    )

    // MARK: - Stage 1 自由排窗工作台快捷键

    public static let defaultStageToggle = TriggerConfig(
        keyCode: Int64(StagePolicy.toggleKeyCodeDefault),
        modifierMask: [.maskControl, .maskAlternate],
        modifierKeyCodes: [0x3B, 0x3E, 0x3A, 0x3D],
        modifierSymbol: "⌃⌥",
        keyName: keyName(of: Int64(StagePolicy.toggleKeyCodeDefault))
    )

    public static let defaultStageUndoClear = TriggerConfig(
        keyCode: Int64(StagePolicy.undoClearKeyCodeDefault),
        modifierMask: [.maskControl, .maskAlternate],
        modifierKeyCodes: [0x3B, 0x3E, 0x3A, 0x3D],
        modifierSymbol: "⌃⌥",
        keyName: keyName(of: Int64(StagePolicy.undoClearKeyCodeDefault))
    )

    public static func loadStageToggle(from d: UserDefaults = .standard) -> TriggerConfig {
        load(
            from: d,
            keyCodeKey: StagePolicy.toggleKeyCodeKey,
            modifierKey: StagePolicy.toggleModifierKey,
            fallback: defaultStageToggle
        )
    }

    public static func loadStageUndoClear(from d: UserDefaults = .standard) -> TriggerConfig {
        load(
            from: d,
            keyCodeKey: StagePolicy.undoClearKeyCodeKey,
            modifierKey: StagePolicy.undoClearModifierKey,
            fallback: defaultStageUndoClear
        )
    }

    /// 数字键 1–9 的 ANSI 键码（按顺序 1..9），供快速应用排窗模板。
    public static let stageQuickApplyKeyCodes: [Int] = [18, 19, 20, 21, 23, 22, 26, 28, 25]

    private static func load(
        from d: UserDefaults,
        keyCodeKey: String,
        modifierKey: String,
        fallback: TriggerConfig
    ) -> TriggerConfig {
        guard d.object(forKey: keyCodeKey) != nil,
              let mod = d.string(forKey: modifierKey) else { return fallback }
        return make(keyCode: Int64(d.integer(forKey: keyCodeKey)), modifier: mod) ?? fallback
    }

    private static let modifierSpecs: [String: (mask: CGEventFlags, keyCodes: Set<Int64>, symbol: String)] = [
        "command": (.maskCommand, [0x37, 0x36], "⌘"),
        "control": (.maskControl, [0x3B, 0x3E], "⌃"),
        "option": (.maskAlternate, [0x3A, 0x3D], "⌥"),
        "commandShift": ([.maskCommand, .maskShift], [0x37, 0x36, 0x38, 0x3C], "⌘⇧"),
        "commandOptionShift": ([.maskCommand, .maskAlternate, .maskShift], [0x37, 0x36, 0x3A, 0x3D, 0x38, 0x3C], "⌘⌥⇧"),
        "commandControlShift": ([.maskCommand, .maskControl, .maskShift], [0x37, 0x36, 0x3B, 0x3E, 0x38, 0x3C], "⌘⌃⇧"),
        "commandOption": ([.maskCommand, .maskAlternate], [0x37, 0x36, 0x3A, 0x3D], "⌘⌥"),
        "commandControl": ([.maskCommand, .maskControl], [0x37, 0x36, 0x3B, 0x3E], "⌘⌃"),
        "controlOption": ([.maskControl, .maskAlternate], [0x3B, 0x3E, 0x3A, 0x3D], "⌃⌥"),
        "ctrl+opt": ([.maskControl, .maskAlternate], [0x3B, 0x3E, 0x3A, 0x3D], "⌃⌥"),
        "controlShift": ([.maskControl, .maskShift], [0x3B, 0x3E, 0x38, 0x3C], "⌃⇧"),
        "optionShift": ([.maskAlternate, .maskShift], [0x3A, 0x3D, 0x38, 0x3C], "⌥⇧"),
    ]

    /// 键 + 修饰键名 ⇒ 配置（**唯一一处**解析修饰键名 ✓；送窗与触发键共用 ✓）
    public static func make(keyCode: Int64, modifier: String) -> TriggerConfig? {
        guard let spec = modifierSpecs[modifier] else { return nil }
        return TriggerConfig(
            keyCode: keyCode,
            modifierMask: spec.mask,
            modifierKeyCodes: spec.keyCodes,
            modifierSymbol: spec.symbol,
            keyName: keyName(of: keyCode)
        )
    }

    /// 展示用的键名(够用即可,不追求全键盘表)
    public static func keyName(of keyCode: Int64) -> String {
        switch keyCode {
        case 0x30: return "Tab"
        case 0x31: return "Space"
        case 0x24: return "↩"
        default:
            if let name = [
                0x00: "A", 0x01: "S", 0x02: "D", 0x03: "F", 0x04: "H", 0x05: "G",
                0x06: "Z", 0x07: "X", 0x08: "C", 0x09: "V", 0x0B: "B", 0x0C: "Q",
                0x0D: "W", 0x0E: "E", 0x0F: "R", 0x10: "Y", 0x11: "T", 0x12: "1",
                0x13: "2", 0x14: "3", 0x15: "4", 0x16: "6", 0x17: "5", 0x18: "=",
                0x19: "9", 0x1A: "7", 0x1B: "-", 0x1C: "8", 0x1D: "0", 0x1E: "]",
                0x1F: "O", 0x20: "U", 0x21: "[", 0x22: "I", 0x23: "P", 0x25: "L",
                0x26: "J", 0x27: "'", 0x28: "K", 0x29: ";", 0x2A: "\\", 0x2B: ",",
                0x2C: "/", 0x2D: "N", 0x2E: "M", 0x2F: ".", 0x32: "`",
            ][Int(keyCode)] { return name }
            return "键\(keyCode)"
        }
    }
}

/// Carbon 热键(`RegisterEventHotKey`)与 `CGEventTap`(`flagsChanged`)双通道汇流的会话裁决规则。
///
/// 病例(2026-12-02 `trace.log` 实证):
/// 用户超快点按 `⌘Tab`(按下 Tab 到松开 ⌘ 仅 4ms)时,`flagsTap` 的 Mach port 先于 Carbon 事件分发器
/// 3ms 送达 `flagsChanged(down=false)`,状态机从 `armed` 退回 `idle`;3ms 后 `kEventHotKeyPressed`
/// 才到达主循环。若盲目进入 `.navigating` 等待下一次修饰键释放,因物理 `⌘` 早已抬起,后续再无释放事件,
/// 面板将被迫上屏悬停满 3s 闲置超时且不切焦。
public enum HotkeySessionRule {
    public enum OpenVerdict: Equatable {
        /// 触发修饰键仍处于按住态,或开启了「松开保持面板打开」:正常进入 `.navigating` 等后续确认。
        case enterNavigating
        /// 触发修饰键在热键回调落地前已物理松开,且未开启钉住:当拍连发 `begin` + `confirm` 静默快切,状态保持 `.idle`。
        case immediateFastSwitch
    }

    /// 裁决首次触发键(`kEventHotKeyPressed`,非导航态)到达时的分支。
    public static func decideOnHotKeyOpen(
        modifierCurrentlyHeld: Bool,
        pinOnRelease: Bool
    ) -> OpenVerdict {
        if modifierCurrentlyHeld || pinOnRelease {
            return .enterNavigating
        }
        return .immediateFastSwitch
    }

    /// 已处于 `.navigating` 时(如 `kEventHotKeyReleased` 到达或 `flagsTap` 超时重开对账),
    /// 若本局属于「按住触发、松开确认」(`!pinOnRelease && !pinnedSession`),但物理触发修饰键已松开,
    /// 则说明释放事件早于热键或落在 tap 停用窗内,应立即补发确认收场。
    public static func shouldReconcileConfirmWhileNavigating(
        isNavigating: Bool,
        modifierCurrentlyHeld: Bool,
        pinOnRelease: Bool,
        pinnedSession: Bool
    ) -> Bool {
        guard isNavigating, !pinOnRelease, !pinnedSession else { return false }
        return !modifierCurrentlyHeld
    }
}
