import Foundation

/// 程序坞主条带按系统原生 Dock（`com.apple.dock` `persistent-apps`）顺序对齐的纯函数策略。
///
/// 排序规则：
///   1. Finder（`com.apple.finder`，大小写不敏感）固定排在首位（rank 0）；
///   2. 原生 `persistent-apps` 固定应用按出现顺序分配 rank 1…N（先按 bundleID 匹配，未命中才按规范化路径兜底）；
///   3. 未固定在原生 Dock 的临时运行应用排在固定区之后：
///      - `ordered` / `orderedIndices` 保持输入相对顺序；
///      - `mergeAlwaysOnNativeOrder` 对临时区复用 `DockAlwaysOnPolicy.mergeStableOrder`，保持既有位置稳定并将新应用追加在末尾。
public enum DockOrderPolicy {
    public static let finderBundleID = "com.apple.finder"
    /// 是否默认按系统原生 Dock 顺序排列程序坞主条带的 UserDefaults 键名（与 `Keys.dockFollowNativeOrder` 互指）。
    public static let followNativeOrderKey = "dock.followNativeOrder"
    /// 出厂默认开启：让系统原生 Dock 用户无痛过渡；关闭即可切回与 ⌘Tab 一致的最近活跃顺序（与 `KeyDefaults.dockFollowNativeOrder` 互指）。
    public static let followNativeOrderDefault = true

    /// 读取「跟随系统程序坞顺序」开关（未写过时走 `followNativeOrderDefault`）。
    public static func isFollowNativeOrderEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: followNativeOrderKey) as? Bool ?? followNativeOrderDefault
    }

    public struct SortItem: Equatable, Sendable {
        public let bundleID: String?
        public let bundlePath: String?

        public init(bundleID: String?, bundlePath: String? = nil) {
            self.bundleID = bundleID
            self.bundlePath = bundlePath
        }
    }

    /// 返回按原生 Dock 顺序重排后的下标序列（对应 `items` 的原始索引）。
    public static func orderedIndices(
        items: [SortItem],
        pinnedApps: [DockApps.PinnedApp]
    ) -> [Int] {
        let lookup = RankLookup(pinnedApps: pinnedApps)
        var pinned: [(rank: Int, index: Int)] = []
        var unpinned: [Int] = []
        pinned.reserveCapacity(items.count)
        unpinned.reserveCapacity(items.count)

        for (index, item) in items.enumerated() {
            if let rank = lookup.rank(bundleID: item.bundleID, bundlePath: { item.bundlePath }) {
                pinned.append((rank: rank, index: index))
            } else {
                unpinned.append(index)
            }
        }

        pinned.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.index < rhs.index
        }

        var result: [Int] = []
        result.reserveCapacity(items.count)
        result.append(contentsOf: pinned.map(\.index))
        result.append(contentsOf: unpinned)
        return result
    }

    /// 便捷泛型排序入口：返回重排后的数组。
    /// 注意：`bundlePath` 闭包仅在 `bundleID` 未命中 Finder 且未命中 `pinnedApps` 时按需调用（避免热路径无谓查 bundleURL）。
    public static func ordered<T>(
        _ items: [T],
        pinnedApps: [DockApps.PinnedApp],
        bundleID: (T) -> String?,
        bundlePath: (T) -> String? = { _ in nil }
    ) -> [T] {
        let lookup = RankLookup(pinnedApps: pinnedApps)
        var pinned: [(rank: Int, index: Int, item: T)] = []
        var unpinned: [T] = []
        pinned.reserveCapacity(items.count)
        unpinned.reserveCapacity(items.count)

        for (index, item) in items.enumerated() {
            let bid = bundleID(item)
            if let rank = lookup.rank(bundleID: bid, bundlePath: { bundlePath(item) }) {
                pinned.append((rank: rank, index: index, item: item))
            } else {
                unpinned.append(item)
            }
        }

        pinned.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.index < rhs.index
        }

        var result: [T] = []
        result.reserveCapacity(items.count)
        result.append(contentsOf: pinned.map(\.item))
        result.append(contentsOf: unpinned)
        return result
    }

    /// 合并常驻模式顺序（兼顾原生 Dock 对齐与尾部临时应用稳定追加）：
    /// - 固定区（Finder + `persistent-apps`）：始终严格按系统原生 Dock 顺序落位；
    /// - 临时区（未固定在原生 Dock 的运行应用）：沿用 `DockAlwaysOnPolicy.mergeStableOrder` 保持既有位置稳定，新开临时应用追加在尾部。
    /// 注意：先按 `id` 去重（保留首次出现），并仅在 `bundleID` 未命中固定区时才按需调用 `bundlePath`。
    public static func mergeAlwaysOnNativeOrder<T, ID: Hashable>(
        existingIDs: [ID],
        fresh: [T],
        pinnedApps: [DockApps.PinnedApp],
        id: (T) -> ID,
        bundleID: (T) -> String?,
        bundlePath: (T) -> String? = { _ in nil }
    ) -> [T] {
        let lookup = RankLookup(pinnedApps: pinnedApps)

        // 先记录 existingIDs 中每个 ID 的首次出现位置（供同 rank 固定项稳定保序）
        var existingPosition: [ID: Int] = [:]
        existingPosition.reserveCapacity(existingIDs.count)
        for (pos, existingID) in existingIDs.enumerated() where existingPosition[existingID] == nil {
            existingPosition[existingID] = pos
        }

        // 先按 id 去重（保留首次出现），再按是否命中固定区分桶
        var seenIDs = Set<ID>()
        seenIDs.reserveCapacity(fresh.count)

        var pinned: [(rank: Int, existingOrder: Int, freshIndex: Int, item: T)] = []
        var freshUnpinnedIDs: [ID] = []
        var unpinnedItemByID: [ID: T] = [:]

        for (freshIndex, item) in fresh.enumerated() {
            let itemID = id(item)
            guard seenIDs.insert(itemID).inserted else { continue }

            let bid = bundleID(item)
            if let rank = lookup.rank(bundleID: bid, bundlePath: { bundlePath(item) }) {
                pinned.append((
                    rank: rank,
                    existingOrder: existingPosition[itemID] ?? Int.max,
                    freshIndex: freshIndex,
                    item: item
                ))
            } else {
                freshUnpinnedIDs.append(itemID)
                unpinnedItemByID[itemID] = item
            }
        }

        pinned.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.existingOrder != rhs.existingOrder { return lhs.existingOrder < rhs.existingOrder }
            return lhs.freshIndex < rhs.freshIndex
        }

        let existingUnpinnedIDs = existingIDs.filter { unpinnedItemByID[$0] != nil }
        let mergedUnpinnedIDs = DockAlwaysOnPolicy.mergeStableOrder(
            existingIDs: existingUnpinnedIDs,
            freshIDs: freshUnpinnedIDs
        )

        var result: [T] = []
        result.reserveCapacity(pinned.count + mergedUnpinnedIDs.count)
        result.append(contentsOf: pinned.map(\.item))
        for unpinnedID in mergedUnpinnedIDs {
            if let item = unpinnedItemByID[unpinnedID] {
                result.append(item)
            }
        }
        return result
    }

    // MARK: - Internal

    private struct RankLookup {
        let rankByBundleID: [String: Int]
        let rankByPath: [String: Int]

        init(pinnedApps: [DockApps.PinnedApp]) {
            var byBundleID: [String: Int] = [:]
            var byPath: [String: Int] = [:]
            byBundleID.reserveCapacity(pinnedApps.count)
            byPath.reserveCapacity(pinnedApps.count)

            var nextRank = 1
            for app in pinnedApps {
                let bid = DockOrderPolicy.normalizeBundleID(app.bundleID)
                if bid == DockOrderPolicy.finderBundleID {
                    continue
                }
                let rank = nextRank
                nextRank += 1

                if let bid, byBundleID[bid] == nil {
                    byBundleID[bid] = rank
                }
                if let path = DockOrderPolicy.normalizePath(app.path), byPath[path] == nil {
                    byPath[path] = rank
                }
            }

            self.rankByBundleID = byBundleID
            self.rankByPath = byPath
        }

        func rank(bundleID: String?, bundlePath: () -> String?) -> Int? {
            if let bid = DockOrderPolicy.normalizeBundleID(bundleID) {
                if bid == DockOrderPolicy.finderBundleID {
                    return 0
                }
                if let exactRank = rankByBundleID[bid] {
                    return exactRank
                }
            }
            if let path = DockOrderPolicy.normalizePath(bundlePath()),
               let pathRank = rankByPath[path] {
                return pathRank
            }
            return nil
        }
    }

    private static func normalizeBundleID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func normalizePath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        let lowered = trimmed.lowercased()
        return lowered.isEmpty ? nil : lowered
    }
}
