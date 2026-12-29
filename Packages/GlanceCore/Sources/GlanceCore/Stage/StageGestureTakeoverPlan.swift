import Foundation

/// 系统调度中心上滑手势接管涉及的偏好域。
public enum StagePrefDomain: String, Codable, Sendable, Equatable {
    case builtInTrackpad = "com.apple.AppleMultitouchTrackpad"
    case bluetoothTrackpad = "com.apple.driver.AppleBluetoothMultitouch.trackpad"
    case dock = "com.apple.dock"
}

/// 单步偏好变更指令（纯数据描述，便于单测接管与精确还原语义）。
public enum StagePrefMutation: Equatable, Sendable {
    case setInt(domain: StagePrefDomain, key: String, value: Int)
    case setBool(domain: StagePrefDomain, key: String, value: Bool)
    case remove(domain: StagePrefDomain, key: String)
}

/// 接管系统调度中心上滑手势前的原始快照，严格区分 `nil`（未写过）与显式值。
public struct StageGestureSnapshot: Codable, Equatable, Sendable {
    public let builtInThreeFingerVert: Int?
    public let builtInFourFingerVert: Int?
    public let bluetoothThreeFingerVert: Int?
    public let bluetoothFourFingerVert: Int?
    public let dockShowMissionControlGesture: Bool?
    /// 接管时实际命中的手势指型（3 或 4），还原时只动自己动过的键。
    public let capturedTargetFingers: Int
    public let dockShowAppExposeGesture: Bool?
    /// 快照是否曾采集过 `showAppExposeGestureEnabled`；区分旧快照从未动过该键与接管时原值为 `nil`。
    public let capturedAppExposeKey: Bool

    public init(
        builtInThreeFingerVert: Int?,
        builtInFourFingerVert: Int?,
        bluetoothThreeFingerVert: Int?,
        bluetoothFourFingerVert: Int?,
        dockShowMissionControlGesture: Bool?,
        capturedTargetFingers: Int,
        dockShowAppExposeGesture: Bool? = nil,
        capturedAppExposeKey: Bool = false
    ) {
        self.builtInThreeFingerVert = builtInThreeFingerVert
        self.builtInFourFingerVert = builtInFourFingerVert
        self.bluetoothThreeFingerVert = bluetoothThreeFingerVert
        self.bluetoothFourFingerVert = bluetoothFourFingerVert
        self.dockShowMissionControlGesture = dockShowMissionControlGesture
        self.capturedTargetFingers = capturedTargetFingers
        self.dockShowAppExposeGesture = dockShowAppExposeGesture
        self.capturedAppExposeKey = capturedAppExposeKey
    }

    private enum CodingKeys: String, CodingKey {
        case builtInThreeFingerVert
        case builtInFourFingerVert
        case bluetoothThreeFingerVert
        case bluetoothFourFingerVert
        case dockShowMissionControlGesture
        case capturedTargetFingers
        case dockShowAppExposeGesture
        case capturedAppExposeKey
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        builtInThreeFingerVert = try container.decodeIfPresent(Int.self, forKey: .builtInThreeFingerVert)
        builtInFourFingerVert = try container.decodeIfPresent(Int.self, forKey: .builtInFourFingerVert)
        bluetoothThreeFingerVert = try container.decodeIfPresent(Int.self, forKey: .bluetoothThreeFingerVert)
        bluetoothFourFingerVert = try container.decodeIfPresent(Int.self, forKey: .bluetoothFourFingerVert)
        dockShowMissionControlGesture = try container.decodeIfPresent(Bool.self, forKey: .dockShowMissionControlGesture)
        capturedTargetFingers = try container.decode(Int.self, forKey: .capturedTargetFingers)
        dockShowAppExposeGesture = try container.decodeIfPresent(Bool.self, forKey: .dockShowAppExposeGesture)
        capturedAppExposeKey = try container.decodeIfPresent(Bool.self, forKey: .capturedAppExposeKey) ?? false
    }
}

/// 系统调度中心上滑手势接管与精确还原计划（纯逻辑，不触碰真实系统偏好）。
///
/// 硬红线：**永远不写入或删除 `TrackpadThreeFingerDrag`**；三指拖移开启时死守 4 指，绝不碰三指键。
public enum StageGestureTakeoverPlan {
    public static let threeFingerVertKey = "TrackpadThreeFingerVertSwipeGesture"
    public static let fourFingerVertKey = "TrackpadFourFingerVertSwipeGesture"
    public static let threeFingerDragKey = "TrackpadThreeFingerDrag"
    public static let dockMissionControlGestureKey = "showMissionControlGestureEnabled"
    public static let dockAppExposeGestureKey = "showAppExposeGestureEnabled"

    /// 决定接管与识别应使用的指型：三指拖移开启时强制返回 `4`。
    public static func effectiveFingerCount(
        preference: StageSwipeFingers,
        threeFingerDragEnabled: Bool
    ) -> Int {
        if threeFingerDragEnabled {
            return 4
        }
        switch preference {
        case .auto, .three:
            return 3
        case .four:
            return 4
        }
    }

    /// 生成接管指令列表；绝不触碰 `TrackpadThreeFingerDrag`。
    /// 仅当调度中心上滑与应用 Exposé 下滑同时接管时，才将共享 `vertKey` 置 `0`；
    /// 单开一侧时不动共享 `vertKey`，只关闭对应方向的 `com.apple.dock` 手势键，保留另一方向原生手势。
    public static func takeoverMutations(
        targetFingers: Int,
        takeoverMissionControl: Bool = true,
        takeoverAppExpose: Bool = false
    ) -> [StagePrefMutation] {
        guard takeoverMissionControl || takeoverAppExpose else {
            return []
        }
        var mutations: [StagePrefMutation] = []
        if takeoverMissionControl && takeoverAppExpose {
            let vertKey = targetFingers == 3 ? threeFingerVertKey : fourFingerVertKey
            mutations.append(.setInt(domain: .builtInTrackpad, key: vertKey, value: 0))
            mutations.append(.setInt(domain: .bluetoothTrackpad, key: vertKey, value: 0))
        }
        if takeoverMissionControl {
            mutations.append(.setBool(domain: .dock, key: dockMissionControlGestureKey, value: false))
        }
        if takeoverAppExpose {
            mutations.append(.setBool(domain: .dock, key: dockAppExposeGestureKey, value: false))
        }
        return mutations
    }

    /// 生成共享竖滑手势键（`vertKey`）的精确还原指令；绝不触碰 `TrackpadThreeFingerDrag`。
    /// - 有快照时按 `capturedTargetFingers` 还原内建/蓝牙两域原值（非 `nil` → `.setInt`，`nil` → `.remove`）；
    /// - 无快照时按 `fallbackFingers`（默认 `4`）恢复对应竖滑键为 `2`（仅当明确传入 `3` 时才恢复三指键，避免误伤）。
    public static func restoreVertSwipeMutations(
        from snapshot: StageGestureSnapshot?,
        fallbackFingers: Int = 4
    ) -> [StagePrefMutation] {
        guard let snapshot else {
            let vertKey = fallbackFingers == 3 ? threeFingerVertKey : fourFingerVertKey
            return [
                .setInt(domain: .builtInTrackpad, key: vertKey, value: 2),
                .setInt(domain: .bluetoothTrackpad, key: vertKey, value: 2),
            ]
        }

        if snapshot.capturedTargetFingers == 3 {
            return [
                restoreInt(domain: .builtInTrackpad, key: threeFingerVertKey, value: snapshot.builtInThreeFingerVert),
                restoreInt(domain: .bluetoothTrackpad, key: threeFingerVertKey, value: snapshot.bluetoothThreeFingerVert),
            ]
        }
        return [
            restoreInt(domain: .builtInTrackpad, key: fourFingerVertKey, value: snapshot.builtInFourFingerVert),
            restoreInt(domain: .bluetoothTrackpad, key: fourFingerVertKey, value: snapshot.bluetoothFourFingerVert),
        ]
    }

    /// 生成单个 Dock 手势键的精确恢复指令（便于单项接管/关闭时同步）。
    public static func restoreDockGestureMutation(
        key: String,
        originalValue: Bool?,
        defaultWhenSnapshotNil: Bool = true,
        hasSnapshot: Bool
    ) -> StagePrefMutation {
        if !hasSnapshot {
            return .setBool(domain: .dock, key: key, value: defaultWhenSnapshotNil)
        }
        if let originalValue {
            return .setBool(domain: .dock, key: key, value: originalValue)
        }
        return .remove(domain: .dock, key: key)
    }

    /// 生成恢复指令列表：
    /// - 有快照时严格按 `capturedTargetFingers` 只还原自己动过的指型键与 Dock 键（`nil` → `.remove`，有值 → 写回原值）；
    ///   旧快照（`capturedAppExposeKey == false`）不动 `showAppExposeGestureEnabled`。
    /// - 无快照时按 `fallbackFingers`（默认 `4`）与安全默认恢复（对应竖滑键 `2`、调度中心与应用 Exposé 手势开启 `true`）。
    public static func restoreMutations(
        from snapshot: StageGestureSnapshot?,
        fallbackFingers: Int = 4
    ) -> [StagePrefMutation] {
        var mutations = restoreVertSwipeMutations(from: snapshot, fallbackFingers: fallbackFingers)
        guard let snapshot else {
            mutations.append(.setBool(domain: .dock, key: dockMissionControlGestureKey, value: true))
            mutations.append(.setBool(domain: .dock, key: dockAppExposeGestureKey, value: true))
            return mutations
        }

        mutations.append(
            restoreDockGestureMutation(
                key: dockMissionControlGestureKey,
                originalValue: snapshot.dockShowMissionControlGesture,
                hasSnapshot: true
            )
        )

        if snapshot.capturedAppExposeKey {
            mutations.append(
                restoreDockGestureMutation(
                    key: dockAppExposeGestureKey,
                    originalValue: snapshot.dockShowAppExposeGesture,
                    hasSnapshot: true
                )
            )
        }

        return mutations
    }

    private static func restoreInt(
        domain: StagePrefDomain,
        key: String,
        value: Int?
    ) -> StagePrefMutation {
        if let value {
            return .setInt(domain: domain, key: key, value: value)
        }
        return .remove(domain: domain, key: key)
    }
}
