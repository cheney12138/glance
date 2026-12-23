import Foundation

/// AX 窗口准入与纯空壳窗（pure ghost shell）判定纯核策略。
///
/// 背景病例（2026-12-23，Flutter 托盘应用 `YouTu` / `com.youtu.app`）：
/// 关掉最后一扇真窗后应用退回 `.accessory`，但在 CG/AX 侧仍留下一扇 `64×64 @(0,617)` 的空壳窗：
/// `role=AXWindow`、`subrole=AXDialog`、`main=0`、`modal=0`、`title=""`、`hasCloseButton=false`。
/// 旧逻辑把"全部被剔"无条件视为第二道安全阀放行，导致该幽灵窗留在 Dock/切换器里显示黑卡 `(无标题)` 且无法聚焦。
///
/// 这里把"正常拒收"和"全部为纯空壳窗"从安全阀 #2 中显式拆出：
///   · 至少一扇准入 → 正常返回 `admitted` 与 `rejectedWIDs`；
///   · 零扇准入且**全部**被拒窗口均为纯空壳窗 → 显式返回 `admitted = []`，不再触发安全阀 #2 放行；
///   · 零扇准入但存在任意非空壳窗（如无关闭按钮的 `AXStandardWindow`、主窗、有标题窗、模态窗、全屏窗）
///     → 返回 `nil`，保留安全阀 #2 救活自定义工具包 / 游戏 / 无边框窗。
public enum AXWindowAdmissionPolicy {
    public static let standardWindowSubrole = "AXStandardWindow"
    public static let dialogSubrole = "AXDialog"
    public static let unknownSubrole = "AXUnknown"

    public struct Candidate: Sendable, Equatable {
        public let wid: UInt32
        public let subrole: String?
        public let isMain: Bool
        public let isModal: Bool
        public let isFullscreen: Bool
        public let title: String
        public let hasCloseButton: Bool

        public init(
            wid: UInt32,
            subrole: String?,
            isMain: Bool,
            isModal: Bool,
            isFullscreen: Bool,
            title: String,
            hasCloseButton: Bool
        ) {
            self.wid = wid
            self.subrole = subrole
            self.isMain = isMain
            self.isModal = isModal
            self.isFullscreen = isFullscreen
            self.title = title
            self.hasCloseButton = hasCloseButton
        }
    }

    public struct Resolution: Sendable, Equatable {
        public let admitted: Set<UInt32>
        public let rejectedWIDs: Set<UInt32>

        public init(admitted: Set<UInt32>, rejectedWIDs: Set<UInt32>) {
            self.admitted = admitted
            self.rejectedWIDs = rejectedWIDs
        }
    }

    public static func isAdmitted(_ candidate: Candidate) -> Bool {
        let standard = (candidate.subrole == standardWindowSubrole)
        let dialogWithTitle = !standard
            && !candidate.isMain
            && candidate.subrole == dialogSubrole
            && !candidate.title.isEmpty
            && !candidate.isModal
        let kindOK = standard || candidate.isMain || dialogWithTitle
        return kindOK && candidate.hasCloseButton
    }

    public static func isPureGhostShell(_ candidate: Candidate) -> Bool {
        candidate.subrole != standardWindowSubrole
            && !candidate.isMain
            && !candidate.isFullscreen
            && !candidate.isModal
            && candidate.title.isEmpty
            && !candidate.hasCloseButton
    }

    public static func resolve(_ candidates: [Candidate]) -> Resolution? {
        guard !candidates.isEmpty else { return nil }

        var admitted = Set<UInt32>()
        var rejected: [Candidate] = []
        for candidate in candidates {
            if isAdmitted(candidate) {
                admitted.insert(candidate.wid)
            } else {
                rejected.append(candidate)
            }
        }

        if !admitted.isEmpty {
            return Resolution(admitted: admitted, rejectedWIDs: Set(rejected.map(\.wid)))
        }
        if rejected.allSatisfy(isPureGhostShell) {
            return Resolution(admitted: [], rejectedWIDs: Set(rejected.map(\.wid)))
        }
        return nil
    }
}
