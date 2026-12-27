import Foundation

/// 拖拽内容到 Dock 废纸篓时的投放动作分类。
public enum DockTrashDropAction: Equatable, Sendable {
    case none
    case recycle(fileCount: Int)
    case eject(volumeCount: Int)
}

/// 拖拽项的纯域描述符（不依赖 AppKit / NSPasteboard）。
public struct DockTrashDropDescriptor: Equatable, Sendable {
    public let isEjectableVolume: Bool
    public let isInsideTrash: Bool
    public let isLocalFile: Bool
    public let isVolume: Bool

    public init(
        isEjectableVolume: Bool,
        isInsideTrash: Bool,
        isLocalFile: Bool,
        isVolume: Bool = false
    ) {
        self.isEjectableVolume = isEjectableVolume
        self.isInsideTrash = isInsideTrash
        self.isLocalFile = isLocalFile
        self.isVolume = isVolume
    }
}

/// Dock 废纸篓相关的纯域策略、提示文案与状态规约器。
public enum DockTrashPolicy {
    public static let showTrashKey = "dock.showTrash"
    public static let showTrashDefault = true
    public static let fileDragDwellDuration: Double = 0.08

    /// 纯投放分类：
    /// - 忽略 `!isLocalFile || isInsideTrash` 的项；
    /// - 若无有效项，返回 `.none`；
    /// - 若所有有效项均为可推出卷，返回 `.eject(volumeCount:)`；
    /// - 否则仅对非卷项执行移入废纸篓（混合拖拽不误推磁盘）。
    public static func classifyDrop(_ items: [DockTrashDropDescriptor]) -> DockTrashDropAction {
        let valid = items.filter {
            $0.isLocalFile && !$0.isInsideTrash && !($0.isVolume && !$0.isEjectableVolume)
        }
        guard !valid.isEmpty else { return .none }

        if valid.allSatisfy(\.isEjectableVolume) {
            return .eject(volumeCount: valid.count)
        }

        let recyclable = valid.filter { !$0.isEjectableVolume }
        guard !recyclable.isEmpty else { return .none }
        return .recycle(fileCount: recyclable.count)
    }

    /// 废纸篓图标 tooltip 文案。
    public static func tooltipText(
        itemCount: Int?,
        isFull: Bool,
        dropAction: DockTrashDropAction
    ) -> String {
        switch dropAction {
        case .recycle(let count):
            return count > 1 ? "松手移入废纸篓（\(count) 项）" : "松手移入废纸篓"
        case .eject(let count):
            return count > 1 ? "松手推出磁盘（\(count) 项）" : "松手推出磁盘"
        case .none:
            if let count = itemCount, count > 0 {
                return "废纸篓 · \(count) 项"
            }
            if isFull {
                return "废纸篓"
            }
            return "废纸篓（空）"
        }
    }

    /// 废纸篓状态规约器：兼容真实目录计数与无读取权限（TCC 受限）下的乐观回退。
    public struct StateReducer: Equatable, Sendable {
        public private(set) var isFull: Bool
        public private(set) var itemCount: Int?
        public private(set) var hasReadAccess: Bool

        public init(isFull: Bool = false, itemCount: Int? = nil, hasReadAccess: Bool = false) {
            self.isFull = isFull
            self.itemCount = itemCount
            self.hasReadAccess = hasReadAccess
        }

        public mutating func applyDirectoryScan(itemCount: Int) {
            let clamped = max(0, itemCount)
            hasReadAccess = true
            self.itemCount = clamped
            isFull = clamped > 0
        }

        public mutating func applyAccessDenied() {
            hasReadAccess = false
            itemCount = nil
        }

        public mutating func applyOptimisticRecycle(count: Int) {
            guard count > 0 else { return }
            isFull = true
            if hasReadAccess, let current = itemCount {
                itemCount = current + count
            } else if !hasReadAccess {
                itemCount = nil
            }
        }

        public mutating func applyOptimisticEmpty() {
            isFull = false
            itemCount = hasReadAccess ? 0 : nil
        }
    }
}
