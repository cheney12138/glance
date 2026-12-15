import Foundation

/// 触控板硬件来源类型：区分 MacBook 内建触控板与外接蓝牙/USB Magic Trackpad。
public enum TrackpadKind: String, CaseIterable, Sendable {
    case builtIn
    case external

    public var label: String {
        switch self {
        case .builtIn:  return "内建触控板"
        case .external: return "外接触控板"
        }
    }
}

/// 多指点按判定灵敏度预设：在基础 `TapRound.Policy` 上按设备特征收紧或放宽位移与面积门槛。
public enum TapSensitivity: String, CaseIterable, Sendable {
    case strict
    case balanced
    case sensitive

    public var label: String {
        switch self {
        case .strict:    return "稳健"
        case .balanced:  return "标准"
        case .sensitive: return "灵敏"
        }
    }

    public func applying(to base: TapRound.Policy) -> TapRound.Policy {
        switch self {
        case .balanced:
            return base
        case .strict:
            var p = base
            p.maxMove = min(base.maxMove, 0.036)
            p.maxAbsoluteMove = min(base.maxAbsoluteMove, 1.8)
            p.minContactSize = base.minContactSize > 0 ? max(base.minContactSize, 0.75) : 0
            return p
        case .sensitive:
            var p = base
            p.maxMove = max(base.maxMove, 0.068)
            p.maxAbsoluteMove = max(base.maxAbsoluteMove, 3.4)
            p.minContactSize = base.minContactSize > 0 ? min(base.minContactSize, 0.35) : 0
            return p
        }
    }
}

/// 触控板分设备配置的键值、默认值、活跃设备追踪与纯决策入口。
public enum TrackpadProfileStore {
    // MARK: - 键名（单一来源）

    public static let perDeviceEnabledKey = "trackpad.perDeviceProfileEnabled"
    public static let builtInHapticStrengthKey = "haptic.strength.builtIn"
    public static let externalHapticStrengthKey = "haptic.strength.external"
    public static let builtInSensitivityKey = "tap.sensitivity.builtIn"
    public static let externalSensitivityKey = "tap.sensitivity.external"

    // MARK: - 出厂默认值

    public static let perDeviceEnabledDefault = false
    public static let builtInHapticStrengthDefault: HapticStrength = .medium
    public static let externalHapticStrengthDefault: HapticStrength = .strong
    public static let sensitivityDefault: TapSensitivity = .balanced

    // MARK: - 运行时活跃设备追踪（线程安全）

    /// 活跃触控板在内建/外接之间切换时在主线程发出，供设置页与快捷弹窗实时刷新当前目标设备。
    public static let activeKindDidChangeNotification = Notification.Name("Glance.TrackpadProfileStore.activeKindDidChange")

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _lastActiveKind: TrackpadKind?
    nonisolated(unsafe) private static var _observedKinds: Set<TrackpadKind> = []

    public static var lastActiveKind: TrackpadKind? {
        lock.lock()
        defer { lock.unlock() }
        return _lastActiveKind
    }

    public static var observedKinds: Set<TrackpadKind> {
        lock.lock()
        defer { lock.unlock() }
        return _observedKinds
    }

    public static func recordActive(_ kind: TrackpadKind) {
        lock.lock()
        let changed = (_lastActiveKind != kind)
        _lastActiveKind = kind
        _observedKinds.insert(kind)
        lock.unlock()
        if changed {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: activeKindDidChangeNotification, object: nil)
            }
        }
    }

    public static func resetObservedForTesting() {
        lock.lock()
        defer { lock.unlock() }
        _lastActiveKind = nil
        _observedKinds = []
    }

    // MARK: - UserDefaults 读取

    public static var isPerDeviceEnabled: Bool {
        UserDefaults.standard.object(forKey: perDeviceEnabledKey) as? Bool ?? perDeviceEnabledDefault
    }

    public static func hapticStrength(for kind: TrackpadKind) -> HapticStrength {
        switch kind {
        case .builtIn:
            return HapticStrength(rawValue: UserDefaults.standard.string(forKey: builtInHapticStrengthKey) ?? "")
                ?? builtInHapticStrengthDefault
        case .external:
            return HapticStrength(rawValue: UserDefaults.standard.string(forKey: externalHapticStrengthKey) ?? "")
                ?? externalHapticStrengthDefault
        }
    }

    public static func sensitivity(for kind: TrackpadKind) -> TapSensitivity {
        switch kind {
        case .builtIn:
            return TapSensitivity(rawValue: UserDefaults.standard.string(forKey: builtInSensitivityKey) ?? "")
                ?? sensitivityDefault
        case .external:
            return TapSensitivity(rawValue: UserDefaults.standard.string(forKey: externalSensitivityKey) ?? "")
                ?? sensitivityDefault
        }
    }

    // MARK: - 纯决策函数与便捷重载

    public static func effectiveHapticStrength(
        for kind: TrackpadKind?,
        perDeviceEnabled: Bool,
        global: HapticStrength,
        builtIn: HapticStrength,
        external: HapticStrength
    ) -> HapticStrength {
        guard perDeviceEnabled, let kind else { return global }
        switch kind {
        case .builtIn:  return builtIn
        case .external: return external
        }
    }

    public static func effectiveHapticStrength(for kind: TrackpadKind? = lastActiveKind) -> HapticStrength {
        effectiveHapticStrength(
            for: kind,
            perDeviceEnabled: isPerDeviceEnabled,
            global: HapticPolicy.strength,
            builtIn: hapticStrength(for: .builtIn),
            external: hapticStrength(for: .external)
        )
    }

    public static func effectiveTapPolicy(
        base: TapRound.Policy,
        kind: TrackpadKind?,
        perDeviceEnabled: Bool,
        builtIn: TapSensitivity,
        external: TapSensitivity
    ) -> TapRound.Policy {
        guard perDeviceEnabled, let kind else { return base }
        switch kind {
        case .builtIn:  return builtIn.applying(to: base)
        case .external: return external.applying(to: base)
        }
    }

    public static func effectiveTapPolicy(base: TapRound.Policy, kind: TrackpadKind?) -> TapRound.Policy {
        effectiveTapPolicy(
            base: base,
            kind: kind,
            perDeviceEnabled: isPerDeviceEnabled,
            builtIn: sensitivity(for: .builtIn),
            external: sensitivity(for: .external)
        )
    }
}
