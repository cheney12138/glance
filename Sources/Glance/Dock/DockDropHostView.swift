import AppKit
import Foundation

struct DockDragContext {
    let screenPoint: CGPoint
    let urls: [URL]
    let pasteboardChangeCount: Int
    let sourceOperationMask: NSDragOperation
}

/// 包裹程序坞视图的原生拖放宿主视图（见 ADR-0018）。
///
/// 使用 AppKit 原生 `NSDraggingDestination` 接收跨应用文件拖拽，避免 SwiftUI `.onDrop` 在
/// 无焦点悬浮 `NSPanel` 上的偶发漏收；保持 `wantsLayer = false` 以免影响毛玻璃与圆角合成。
final class DockDropHostView: NSView {
    var onDragUpdated: ((DockDragContext) -> NSDragOperation)?
    var onDragExited: (() -> Void)?
    var onPerformDrop: ((DockDragContext) -> Bool)?

    private let hostedContentView: NSView
    private var cachedPasteboardChangeCount: Int = -1
    private var cachedFileURLs: [URL] = []

    init(contentView: NSView) {
        self.hostedContentView = contentView
        super.init(frame: contentView.bounds)
        wantsLayer = false
        contentView.frame = bounds
        contentView.autoresizingMask = [.width, .height]
        addSubview(contentView)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = (superview != nil) ? convert(point, from: superview) : point
        return hostedContentView.hitTest(local)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func wantsPeriodicDraggingUpdates() -> Bool {
        true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        forwardDragUpdate(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        forwardDragUpdate(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        resetDragCache()
        onDragExited?()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        resetDragCache()
        onDragExited?()
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !extractFileURLs(from: sender).urls.isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let context = makeDragContext(from: sender)
        resetDragCache()
        let handled = onPerformDrop?(context) ?? false
        onDragExited?()
        return handled
    }

    // MARK: - 辅助

    private func forwardDragUpdate(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let onDragUpdated else { return [] }
        return onDragUpdated(makeDragContext(from: sender))
    }

    private func makeDragContext(from sender: NSDraggingInfo) -> DockDragContext {
        let extracted = extractFileURLs(from: sender)
        return DockDragContext(
            screenPoint: screenPoint(for: sender),
            urls: extracted.urls,
            pasteboardChangeCount: extracted.changeCount,
            sourceOperationMask: sender.draggingSourceOperationMask
        )
    }

    private func extractFileURLs(from sender: NSDraggingInfo) -> (changeCount: Int, urls: [URL]) {
        let pasteboard = sender.draggingPasteboard
        let changeCount = pasteboard.changeCount
        if changeCount != cachedPasteboardChangeCount {
            cachedPasteboardChangeCount = changeCount
            cachedFileURLs = pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL] ?? []
        }
        return (changeCount, cachedFileURLs)
    }

    private func resetDragCache() {
        cachedPasteboardChangeCount = -1
        cachedFileURLs = []
    }

    private func screenPoint(for sender: NSDraggingInfo) -> CGPoint {
        window?.convertPoint(toScreen: sender.draggingLocation) ?? NSEvent.mouseLocation
    }
}
