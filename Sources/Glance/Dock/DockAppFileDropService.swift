import AppKit
import CoreServices
import Foundation
import GlanceCore

/// 程序坞应用图标拖放服务（LS 接受度判定、会话级缓存与文件打开执行）。
///
/// 缓存键仅包含 `standardizedAppPath`，值保存与拖拽 URL 列表一一对应的 `LSCanURLAcceptURL` 结果，
/// **不缓存 `isForceOpen`（`⌘⌥`）**，因此拖拽途中按下/松开强制打开修饰键可零延迟实时切换。
@MainActor
final class DockAppFileDropService {
    private var cachedSessionToken: Int = -1
    private var acceptanceCache: [String: [Bool]] = [:]

    func resetSessionCache() {
        cachedSessionToken = -1
        acceptanceCache.removeAll(keepingCapacity: false)
    }

    func evaluate(
        urls: [URL],
        dragSessionToken: Int,
        targetAppURL: URL,
        isTargetSelf: Bool,
        isForceOpen: Bool
    ) -> (decision: DockAppFileDropDecision, acceptedURLs: [URL]) {
        if dragSessionToken != cachedSessionToken {
            cachedSessionToken = dragSessionToken
            acceptanceCache.removeAll(keepingCapacity: true)
        }

        let targetPath = targetAppURL.standardizedFileURL.resolvingSymlinksInPath().path
        let perURLAccepted: [Bool]
        if isTargetSelf {
            perURLAccepted = Array(repeating: false, count: urls.count)
        } else if let cached = acceptanceCache[targetPath], cached.count == urls.count {
            perURLAccepted = cached
        } else {
            let computed: [Bool] = urls.map { url in
                guard url.isFileURL else { return false }
                var accepts: DarwinBoolean = false
                let status = LSCanURLAcceptURL(
                    url as CFURL,
                    targetAppURL as CFURL,
                    [.editor, .viewer, .shell],
                    .acceptDefault,
                    &accepts
                )
                return status == noErr && accepts.boolValue
            }
            acceptanceCache[targetPath] = computed
            perURLAccepted = computed
        }

        let items: [DockAppFileDropItem] = urls.enumerated().map { idx, url in
            let isLocal = url.isFileURL
            let isTargetAppItself = isLocal
                && url.standardizedFileURL.resolvingSymlinksInPath().path == targetPath
            return DockAppFileDropItem(
                isLocalFile: isLocal,
                isTargetAppItself: isTargetAppItself,
                isAcceptedByApp: perURLAccepted[idx]
            )
        }

        let decision = DockAppFileDropPolicy.evaluate(
            items: items,
            isTargetSelf: isTargetSelf,
            isForceOpen: isForceOpen
        )
        guard case .open(let acceptedIndices, _, _) = decision else {
            return (.rejected, [])
        }
        return (decision, acceptedIndices.map { urls[$0] })
    }

    func openFiles(
        _ urls: [URL],
        withApplicationAt appURL: URL,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.addsToRecentItems = true
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: config) { _, error in
            Task { @MainActor in
                if let error {
                    completion(.failure(error))
                } else {
                    completion(.success(()))
                }
            }
        }
    }
}
