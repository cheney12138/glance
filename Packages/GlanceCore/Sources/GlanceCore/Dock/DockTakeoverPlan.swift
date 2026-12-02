import Foundation

/// 原生 Dock 偏好的持久化快照，精确区分未设置（`nil`）与显式布尔/浮点值。
public struct DockPreferencesSnapshot: Codable, Equatable, Sendable {
    public let autohide: Bool?
    public let autohideDelay: Double?
    public let launchAnim: Bool?
    public let noBouncing: Bool?
    /// 标记快照是否已捕获 `launchanim` / `no-bouncing`（区分 v1.3.0 旧快照与新版完整快照）
    public let capturedBounceKeys: Bool?

    public init(
        autohide: Bool?,
        autohideDelay: Double?,
        launchAnim: Bool? = nil,
        noBouncing: Bool? = nil,
        capturedBounceKeys: Bool? = true
    ) {
        self.autohide = autohide
        self.autohideDelay = autohideDelay
        self.launchAnim = launchAnim
        self.noBouncing = noBouncing
        self.capturedBounceKeys = capturedBounceKeys
    }
}

/// 对 `com.apple.dock` 偏好域的单步变更指令，便于在纯核中单测接管与恢复计划。
public enum DockPreferenceMutation: Equatable, Sendable {
    case setBool(String, Bool)
    case setDouble(String, Double)
    case remove(String)
}

/// 原生 Dock 接管与还原计划（纯逻辑，不触碰真实系统偏好）。
public enum DockTakeoverPlan {
    public static let hiddenAutohideDelay: Double = 1000.0

    private static let autohideKey = "autohide"
    private static let autohideDelayKey = "autohide-delay"
    private static let launchAnimKey = "launchanim"
    private static let noBouncingKey = "no-bouncing"
    private static let delayMatchTolerance: Double = 0.01

    /// 需要接管时应写入的变更清单：
    /// - `autohide = true` + `autohide-delay = 1000`：阻止鼠标贴边滑出原生程序坞；
    /// - `launchanim = false` + `no-bouncing = true`：阻止应用启动或请求关注时图标从屏边探头跳动。
    public static func takeoverMutations() -> [DockPreferenceMutation] {
        [
            .setBool(autohideKey, true),
            .setDouble(autohideDelayKey, hiddenAutohideDelay),
            .setBool(launchAnimKey, false),
            .setBool(noBouncingKey, true),
        ]
    }

    /// 归还原生 Dock 时应写入的恢复清单（精准还原 nil vs 显式值）
    public static func restoreMutations(from snapshot: DockPreferencesSnapshot) -> [DockPreferenceMutation] {
        let autohideMutation: DockPreferenceMutation = if let autohide = snapshot.autohide {
            .setBool(autohideKey, autohide)
        } else {
            .remove(autohideKey)
        }

        let delayMutation: DockPreferenceMutation = if let delay = snapshot.autohideDelay {
            .setDouble(autohideDelayKey, delay)
        } else {
            .remove(autohideDelayKey)
        }

        // 兼容 v1.3.0 旧快照（只记录了 autohide / autohide-delay，未写过 bounce 键）
        guard snapshot.capturedBounceKeys == true else {
            return [autohideMutation, delayMutation]
        }

        let launchAnimMutation: DockPreferenceMutation = if let launchAnim = snapshot.launchAnim {
            .setBool(launchAnimKey, launchAnim)
        } else {
            .remove(launchAnimKey)
        }

        let noBouncingMutation: DockPreferenceMutation = if let noBouncing = snapshot.noBouncing {
            .setBool(noBouncingKey, noBouncing)
        } else {
            .remove(noBouncingKey)
        }

        return [autohideMutation, delayMutation, launchAnimMutation, noBouncingMutation]
    }

    /// 判断当前读取到的系统值是否仍是“我们接管态”（防止二次覆盖原值快照！）
    public static func looksLikeOurTakeover(autohide: Bool?, autohideDelay: Double?) -> Bool {
        guard autohide == true, let autohideDelay else { return false }
        return abs(autohideDelay - hiddenAutohideDelay) < delayMatchTolerance
    }
}
