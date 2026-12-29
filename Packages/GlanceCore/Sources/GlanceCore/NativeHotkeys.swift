import CoreGraphics
import Carbon.HIToolbox
import Foundation

/// 原生切换器热键(system symbolic hotkey)的**知识 + 总开关** —— 本项目的"屏蔽 ⌘Tab"就在这里。
///
/// 为什么是私有 API 而不是拿事件 tap 吞键:见 `docs/adr/0005`(AltTab 走了多年的同一条路)。
/// **无 AppKit**:本文件只依赖 CoreGraphics/Carbon,所以能进 `GlanceCore` 被单测。
/// 恢复守卫(退出/信号/异常/启动自愈)需要 AppKit,留在 App 侧 `NativeHotkeyGuards`。
public enum NativeHotkeys {
    public enum Key: Int32, CaseIterable {
        case commandTab = 1
        /// 反向切换器。**关 ⌘⇥ 必须连它一起关**,否则原生反向那一发照旧会弹
        case commandShiftTab = 2
        /// ⌘`:系统"下一个窗口"(macOS 26.7.3 `CGSGetSymbolicHotKeyValue` 实测: 0x32, 0x100000, ch=96)
        case commandKeyAboveTab = 27
        /// ⌘⇧`:系统"上一个窗口"(macOS 26.7.3 实测: 0x32, 0x120000, ch=96)
        case commandShiftKeyAboveTab = 220
    }

    // MARK: - 纯计算(确定性,不依赖任何全局状态)

    /// 触发键是否与某条系统热键重叠(要不要动系统,先看这个)
    public static func overlapsNativeHotkey(_ trigger: TriggerConfig) -> Bool {
        guard trigger.modifierMask.contains(.maskCommand) else { return false }
        return trigger.keyCode == Int64(kVK_Tab) || trigger.keyCode == Int64(kVK_ANSI_Grave)
    }

    /// 按触发键配置与独立 `⌘\`` 接管开关算出该关/该开的原生热键。
    ///
    /// - `graveTakeover == true` 时，必禁用 `.commandKeyAboveTab`(27) 与 `.commandShiftKeyAboveTab`(220)；
    /// - `takeover && overlapsNativeHotkey(trigger)` 时，`⌘Tab` 禁用 1/2，`⌘\`` 禁用 27/220。
    ///
    /// 参考实现里这个 kernel 是被一个真实 bug 逼出来的(#5653):他们原来用 `.first { }` 遍历字典挑匹配,
    /// 而 **Swift 字典迭代顺序跨进程不稳定**,一个和弦同时匹配两个谓词时会随机丢一个 → 整个会话
    /// 原生 ⌘⇥ 没被关掉。这里的口径是"收集,不要挑":每条重叠都收进来,enable 取补集。
    public static func plan(
        for trigger: TriggerConfig,
        takeover: Bool,
        graveTakeover: Bool = false
    ) -> (disable: [Key], enable: [Key]) {
        var disable: Set<Key> = []
        if graveTakeover {
            disable.insert(.commandKeyAboveTab)
            disable.insert(.commandShiftKeyAboveTab)
        }
        if takeover, overlapsNativeHotkey(trigger) {
            let isCommand = trigger.modifierMask.contains(.maskCommand)
            if isCommand, trigger.keyCode == Int64(kVK_Tab) {
                disable.insert(.commandTab)
                disable.insert(.commandShiftTab) // 配对规则
            }
            if isCommand, trigger.keyCode == Int64(kVK_ANSI_Grave) {
                disable.insert(.commandKeyAboveTab)
                disable.insert(.commandShiftKeyAboveTab) // 配对规则
            }
        }
        let enable = Set(Key.allCases).subtracting(disable)
        return (disable.sorted { $0.rawValue < $1.rawValue }, enable.sorted { $0.rawValue < $1.rawValue })
    }

    // MARK: - 落地

    /// 应用配置:与触发键重叠或被 `graveTakeover` 接管的原生热键关掉,其余按原始快照还原(无快照回退 `true`)
    public static func apply(trigger: TriggerConfig, takeover: Bool, graveTakeover: Bool = false) {
        let (disable, enable) = plan(for: trigger, takeover: takeover, graveTakeover: graveTakeover)
        let inTakeover = FileManager.default.fileExists(atPath: takeoverMarkerURL().path)
        var snapshot = inTakeover ? loadTakeoverSnapshot() : [:]
        var snapshotChanged = false

        // 首次禁用某条热键前先备份其原始 enabled 状态，避免退出/关闭接管时破坏用户原本的配置
        for key in disable {
            let id = String(key.rawValue)
            if !inTakeover || snapshot[id] == nil {
                snapshot[id] = cgsIsEnabled(key)
                snapshotChanged = true
            }
        }
        if snapshotChanged, !disable.isEmpty {
            saveTakeoverSnapshot(snapshot)
        }

        for key in disable { _ = cgsSet(key, false) }
        for key in enable {
            let id = String(key.rawValue)
            let target = snapshot[id] ?? true
            _ = cgsSet(key, target)
            if snapshot.removeValue(forKey: id) != nil {
                snapshotChanged = true
            }
        }

        if disable.isEmpty {
            clearTakeoverSnapshot()
            clearTakeoverMarker()
        } else {
            if snapshotChanged {
                saveTakeoverSnapshot(snapshot)
            }
            markTakeoverActive()
        }
        print("[T13] 原生热键:关 \(disable.map(\.rawValue)) / 开 \(enable.map(\.rawValue))"
              + (disable.isEmpty ? "(未接管或触发键不重叠 —— 系统热键全部归还)" : ""))
    }

    /// 全恢复。启动自愈、退出、崩溃兜底都走它（按快照还原，无快照时回退 `true`，并清除快照与标记）
    public static func restoreAll() {
        let snapshot = loadTakeoverSnapshot()
        for key in Key.allCases {
            let target = snapshot[String(key.rawValue)] ?? true
            _ = cgsSet(key, target)
        }
        clearTakeoverSnapshot()
        clearTakeoverMarker()
    }

    // MARK: - "脏退出"标记与原始状态快照(2026-09-15 病例:改工程名期间 Xcode Stop 把 ⌘Tab 留死)
    //
    // 关掉的是**系统级**热键,状态存在 WindowServer 里、跨进程退出持久化;而 SIGKILL(Xcode 的 Stop 按钮、
    // 强制退出)谁都拦不住 —— 那一次运行来不及走到恢复守卫,用户的 ⌘Tab 就一直死着,而且**看不出原因**。
    //
    // 无法阻止,但可以让它**可见**:接管期间落一个标记文件 + 原始 enabled 快照,恢复时删掉。下次启动时若标记还在,
    // 说明上次是被强杀带走的 —— 打一行说明,并顺手自愈(restoreAll)。

    /// 标记与快照文件所在目录(可注入,便于单测)
    public static var supportDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Glance", isDirectory: true)
    }()

    public static func takeoverMarkerURL(in directory: URL? = nil) -> URL {
        let dir = directory ?? supportDirectory
        return dir.appendingPathComponent("native-takeover.active")
    }

    public static func takeoverSnapshotURL(in directory: URL? = nil) -> URL {
        let dir = directory ?? supportDirectory
        return dir.appendingPathComponent("native-takeover-snapshot.json")
    }

    private static func loadTakeoverSnapshot(in directory: URL? = nil) -> [String: Bool] {
        let url = takeoverSnapshotURL(in: directory)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: Bool].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private static func saveTakeoverSnapshot(_ snapshot: [String: Bool], in directory: URL? = nil) {
        let url = takeoverSnapshotURL(in: directory)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private static func clearTakeoverSnapshot(in directory: URL? = nil) {
        try? FileManager.default.removeItem(at: takeoverSnapshotURL(in: directory))
    }

    /// 接管生效时落标记(写失败不致命:它只影响下次启动的一句提示)
    public static func markTakeoverActive() {
        let url = takeoverMarkerURL()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try? Data("takeover".utf8).write(to: url, options: .atomic)
    }

    public static func clearTakeoverMarker() {
        try? FileManager.default.removeItem(at: takeoverMarkerURL())
    }

    /// 读走标记:返回 true = 上次退出时原生热键正被接管(且没来得及还原)
    public static func consumeTakeoverMarker() -> Bool {
        let url = takeoverMarkerURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        try? FileManager.default.removeItem(at: url)
        return true
    }
}

/// 私有 SkyLight 符号。取值口径见 AltTab `src/macos/api-wrappers/SkyLight.framework.swift`;
/// 定位方式(他们的注释):用 `CGSGetSymbolicHotKeyValue` 把前几百个号遍历一遍就能看到全部。
@_silgen_name("CGSSetSymbolicHotKeyEnabled")
@discardableResult
private func CGSSetSymbolicHotKeyEnabled(_ hotKey: Int32, _ isEnabled: Bool) -> CGError

@_silgen_name("CGSIsSymbolicHotKeyEnabled")
private func CGSIsSymbolicHotKeyEnabled(_ hotKey: Int32) -> Bool

private func cgsSet(_ key: NativeHotkeys.Key, _ enabled: Bool) -> CGError {
    let error = CGSSetSymbolicHotKeyEnabled(key.rawValue, enabled)
    if error != .success {
        print("[T13] CGSSetSymbolicHotKeyEnabled 失败: key=\(key.rawValue) enabled=\(enabled) err=\(error.rawValue)")
    }
    return error
}

private func cgsIsEnabled(_ key: NativeHotkeys.Key) -> Bool {
    CGSIsSymbolicHotKeyEnabled(key.rawValue)
}
