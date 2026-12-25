import CoreGraphics
import Foundation
import GlanceCore

enum StageExposeScope: Equatable {
    case currentScreen
    case allScreens
}

struct StageWindowItem: Identifiable, Equatable {
    let id: CGWindowID       // == record.wid
    let record: WindowRecord
    let appName: String
    let bundleID: String?
    let isMinimized: Bool
    let screenName: String?

    init(
        id: CGWindowID,
        record: WindowRecord,
        appName: String,
        bundleID: String?,
        isMinimized: Bool,
        screenName: String? = nil
    ) {
        self.id = id
        self.record = record
        self.appName = appName
        self.bundleID = bundleID
        self.isMinimized = isMinimized
        self.screenName = screenName
    }

    var wid: CGWindowID { record.wid }
    var pid: pid_t { record.pid }
    var title: String { record.title }

    func withMinimized(_ minimized: Bool) -> StageWindowItem {
        StageWindowItem(
            id: id,
            record: WindowRecord(
                wid: record.wid,
                pid: record.pid,
                ownerName: record.ownerName,
                title: record.title,
                bounds: record.bounds,
                isMinimized: minimized
            ),
            appName: appName,
            bundleID: bundleID,
            isMinimized: minimized,
            screenName: screenName
        )
    }

    func withBounds(_ bounds: CGRect, screenName: String? = nil, isMinimized: Bool? = nil) -> StageWindowItem {
        let nextMin = isMinimized ?? self.isMinimized
        return StageWindowItem(
            id: id,
            record: WindowRecord(
                wid: record.wid,
                pid: record.pid,
                ownerName: record.ownerName,
                title: record.title,
                bounds: bounds,
                isMinimized: nextMin
            ),
            appName: appName,
            bundleID: bundleID,
            isMinimized: nextMin,
            screenName: screenName ?? self.screenName
        )
    }

    static func == (lhs: StageWindowItem, rhs: StageWindowItem) -> Bool {
        lhs.id == rhs.id
            && lhs.appName == rhs.appName
            && lhs.bundleID == rhs.bundleID
            && lhs.isMinimized == rhs.isMinimized
            && lhs.screenName == rhs.screenName
            && lhs.record.pid == rhs.record.pid
            && lhs.record.ownerName == rhs.record.ownerName
            && lhs.record.title == rhs.record.title
            && lhs.record.bounds == rhs.record.bounds
            && lhs.record.isMinimized == rhs.record.isMinimized
    }
}

struct StageBannerMessage: Equatable, Identifiable {
    let id: UUID
    let text: String
    let isWarning: Bool

    init(id: UUID = UUID(), text: String, isWarning: Bool = false) {
        self.id = id
        self.text = text
        self.isWarning = isWarning
    }
}

enum StageUndoKind: Equatable {
    case focusClear
    case fillScreen(scopeLabel: String?)
}

struct StageUndoBannerState: Equatable {
    let kind: StageUndoKind
    let count: Int
    let shortcutDisplay: String

    init(kind: StageUndoKind = .focusClear, count: Int, shortcutDisplay: String) {
        self.kind = kind
        self.count = count
        self.shortcutDisplay = shortcutDisplay
    }

    var iconName: String {
        switch kind {
        case .focusClear:
            return "square.stack.3d.down.forward"
        case .fillScreen:
            return "arrow.up.left.and.arrow.down.right"
        }
    }

    var messageText: String {
        switch kind {
        case .focusClear:
            return "已收起 \(count) 扇杂窗"
        case .fillScreen(let scopeLabel):
            if let scopeLabel, !scopeLabel.isEmpty {
                if scopeLabel == "本屏" {
                    return "已撑满本屏 \(count) 扇窗口"
                }
                let startsWithASCIIAlnum = scopeLabel.unicodeScalars.first.map {
                    $0.isASCII && CharacterSet.alphanumerics.contains($0)
                } ?? false
                let prefix = startsWithASCIIAlnum ? "已撑满 " : "已撑满"
                if count == 1 {
                    return "\(prefix)\(scopeLabel)"
                }
                return "\(prefix)\(scopeLabel) \(count) 扇窗口"
            }
            return "已撑满 \(count) 扇窗口"
        }
    }

    var actionLabel: String {
        switch kind {
        case .focusClear:
            return "撤销"
        case .fillScreen:
            return "恢复原位"
        }
    }
}

struct StageClearUndoEntry {
    let record: WindowRecord
}

struct StageFrameUndoEntry {
    let record: WindowRecord
    let targetVisible: CGRect
    let displayKey: String
}

enum StageUndoPayload {
    case focusClear([StageClearUndoEntry])
    case restoreFrames([StageFrameUndoEntry])

    var count: Int {
        switch self {
        case .focusClear(let entries): return entries.count
        case .restoreFrames(let entries): return entries.count
        }
    }
}
