import Foundation

/// 按前景 App 禁用多指手势的纯核判定（不依赖 AppKit，可在 `GlanceCoreTests` 全覆盖）。
public enum GestureAppFilter {
    /// 判断前景 App（bundle ID）是否命中多指手势黑名单（大小写无关、忽略首尾空白）。
    public static func isBlocked(frontmostBundleID: String?, blacklist: [String]) -> Bool {
        guard let raw = frontmostBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !blacklist.isEmpty else {
            return false
        }
        let target = raw.lowercased()
        return blacklist.contains { entry in
            let cleaned = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            return !cleaned.isEmpty && cleaned.lowercased() == target
        }
    }

    /// 规范化名单：去首尾空白、去空项、按大小写无关去重（保留首次出现顺序）。
    public static func normalized(_ list: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(list.count)
        for item in list {
            let cleaned = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            if seen.insert(cleaned.lowercased()).inserted {
                result.append(cleaned)
            }
        }
        return result
    }
}
