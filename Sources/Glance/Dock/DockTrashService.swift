import AppKit
import Carbon
import Darwin
import Foundation
import GlanceCore

/// 后台 `kqueue` 监听 `~/.Trash` 目录变更（零轮询，200ms 防抖）。
///
/// 隔离在独立 `Sendable` 盒内，可变状态由 `NSLock` 同步，支持 `stop()` / `deinit` 同步取消
/// `DispatchSource` 与防抖任务，确保析构时不泄漏 `O_EVTONLY` 文件描述符且 fd 仅在 `cancelHandler` 关闭一次。
private final class DockTrashDirectoryWatcher: @unchecked Sendable {
    private let queue: DispatchQueue
    private let directoryPath: String
    private let debounceInterval: TimeInterval
    private let onChange: @Sendable () -> Void

    private let lock = NSLock()
    private var isActive = false
    private var source: DispatchSourceFileSystemObject?
    private var debounceItem: DispatchWorkItem?

    init(
        queue: DispatchQueue,
        directoryPath: String,
        debounceInterval: TimeInterval = 0.2,
        onChange: @escaping @Sendable () -> Void
    ) {
        self.queue = queue
        self.directoryPath = directoryPath
        self.debounceInterval = debounceInterval
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    func start() {
        lock.lock()
        guard !isActive else {
            lock.unlock()
            return
        }
        isActive = true
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillActive = self.isActive
            self.lock.unlock()
            guard stillActive else { return }

            let fd = open(self.directoryPath, O_EVTONLY)
            guard fd >= 0 else {
                // TCC 拒绝或目录尚不存在时不忙重试，保留卷挂载监听与主动刷新通道
                return
            }

            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .delete, .rename, .extend, .attrib],
                queue: self.queue
            )
            source.setEventHandler { [weak self] in
                self?.scheduleDebouncedChange()
            }
            source.setCancelHandler {
                close(fd)
            }

            let shouldCancelImmediately: Bool
            self.lock.lock()
            if self.isActive {
                self.source = source
                shouldCancelImmediately = false
            } else {
                shouldCancelImmediately = true
            }
            self.lock.unlock()

            source.resume()
            if shouldCancelImmediately {
                source.cancel()
            }
        }
    }

    func stop() {
        let pendingDebounce: DispatchWorkItem?
        let activeSource: DispatchSourceFileSystemObject?
        lock.lock()
        isActive = false
        pendingDebounce = debounceItem
        debounceItem = nil
        activeSource = source
        source = nil
        lock.unlock()

        pendingDebounce?.cancel()
        activeSource?.cancel()
    }

    private func scheduleDebouncedChange() {
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = self.isActive
            self.lock.unlock()
            guard active else { return }
            self.onChange()
        }

        let previous: DispatchWorkItem?
        lock.lock()
        guard isActive else {
            lock.unlock()
            return
        }
        previous = debounceItem
        debounceItem = item
        lock.unlock()

        previous?.cancel()
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: item)
    }
}

/// 程序坞废纸篓状态监听、拖入丢弃/推出、确认清倒与右键在访达中打开服务（见 ADR-0018）。
///
/// 设计要点：
/// - 零轮询：使用 `kqueue`（`DispatchSource.makeFileSystemObjectSource` + `O_EVTONLY`）监听 `~/.Trash`，
///   配合 200ms 防抖与外置卷挂载/卸载通知刷新状态；
/// - 优雅降级：若无 `~/.Trash` 读取权限（TCC），单次记录日志后进入只写/未知态，绝不反复弹窗或重试；
///   拖入丢弃/推出外置磁盘、右键打开与确认清倒均保持 100% 可用；
/// - 安全红线：清倒操作绝不静默删文件，必须先弹出原生二次确认框且默认焦点在「取消」。
@MainActor
final class DockTrashService: ObservableObject {
    @Published private(set) var isFull: Bool = false
    @Published private(set) var itemCount: Int? = nil
    @Published private(set) var hasReadAccess: Bool = false

    var isKnownEmpty: Bool {
        hasReadAccess && !isFull && (itemCount ?? 0) == 0
    }

    private let queue = DispatchQueue(label: "com.glance.dock.trash", qos: .utility)
    private let actionQueue = DispatchQueue(label: "com.glance.dock.trash.action", qos: .userInteractive)
    private let trashURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".Trash", isDirectory: true)
    private var watcher: DockTrashDirectoryWatcher?
    private var reducer = DockTrashPolicy.StateReducer()

    private var isMonitoring = false
    private var isEmptyAlertPresented = false
    private var mountObserver: NSObjectProtocol?
    private var unmountObserver: NSObjectProtocol?
    private var delayedRefreshWorkItem: DispatchWorkItem?

    /// 每次乐观更新（丢弃/清倒）或发起新扫描时递增，丢弃晚到的旧扫描结果。
    private var stateRevision: Int = 0
    private var didLogAccessDenied = false
    private var didLogInitialScan = false

    private enum ScanOutcome: Sendable {
        case scanned(itemCount: Int)
        case accessDenied
    }

    deinit {
        watcher?.stop()
        if let mountObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(mountObserver)
        }
        if let unmountObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(unmountObserver)
        }
        delayedRefreshWorkItem?.cancel()
    }

    // MARK: - 生命周期与状态监听

    func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true

        let watcher = DockTrashDirectoryWatcher(
            queue: queue,
            directoryPath: trashURL.path,
            debounceInterval: 0.2
        ) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isMonitoring else { return }
                self.refreshNow()
            }
        }
        self.watcher = watcher
        watcher.start()

        let wsCenter = NSWorkspace.shared.notificationCenter
        mountObserver = wsCenter.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isMonitoring else { return }
                self.refreshNow()
            }
        }
        unmountObserver = wsCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isMonitoring else { return }
                self.refreshNow()
            }
        }

        refreshNow()
    }

    func stopMonitoring() {
        guard isMonitoring else { return }
        isMonitoring = false

        delayedRefreshWorkItem?.cancel()
        delayedRefreshWorkItem = nil

        watcher?.stop()
        watcher = nil

        let wsCenter = NSWorkspace.shared.notificationCenter
        if let mountObserver {
            wsCenter.removeObserver(mountObserver)
            self.mountObserver = nil
        }
        if let unmountObserver {
            wsCenter.removeObserver(unmountObserver)
            self.unmountObserver = nil
        }
    }

    func refreshNow() {
        stateRevision += 1
        let revision = stateRevision
        let localTrashURL = trashURL

        queue.async { [weak self] in
            let outcome = Self.scanTrashDirectories(localTrashURL: localTrashURL)
            Task { @MainActor [weak self] in
                self?.handleScanOutcome(outcome, revision: revision)
            }
        }
    }

    // MARK: - 交互动作

    /// 右键菜单「在访达中打开」与清倒失败回退：直接向访达发单条 `aevt/odoc → prop('trsh')` 并前置访达，
    /// 授权受限或异常时回退 `NSWorkspace.shared.open(~/.Trash)`。
    func openInFinder() {
        let fallbackURL = trashURL
        actionQueue.async {
            let openedViaAppleEvent = Self.openTrashViaAppleEvent()
            Task { @MainActor in
                if openedViaAppleEvent {
                    if let finder = NSRunningApplication
                        .runningApplications(withBundleIdentifier: "com.apple.finder")
                        .first {
                        if finder.isHidden { finder.unhide() }
                        finder.activate(options: [])
                    }
                } else {
                    NSWorkspace.shared.open(fallbackURL)
                }
            }
        }
    }

    private nonisolated static func openTrashViaAppleEvent() -> Bool {
        let targetDesc = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenDocuments),
            targetDescriptor: targetDesc,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )

        let propCode: OSType = 0x70726F70  // 'prop'
        let trashCode: OSType = 0x74727368 // 'trsh'
        let objSpec = NSAppleEventDescriptor.record()
        objSpec.setDescriptor(NSAppleEventDescriptor(typeCode: propCode), forKeyword: AEKeyword(keyAEDesiredClass))
        objSpec.setDescriptor(NSAppleEventDescriptor.null(), forKeyword: AEKeyword(keyAEContainer))
        objSpec.setDescriptor(NSAppleEventDescriptor(enumCode: propCode), forKeyword: AEKeyword(keyAEKeyForm))
        objSpec.setDescriptor(NSAppleEventDescriptor(typeCode: trashCode), forKeyword: AEKeyword(keyAEKeyData))
        guard let trashSpecifier = objSpec.coerce(toDescriptorType: DescType(typeObjectSpecifier)),
              let eventAEDesc = event.aeDesc else {
            return false
        }
        event.setDescriptor(trashSpecifier, forKeyword: AEKeyword(keyDirectObject))

        var reply = AEDesc()
        let sendErr = AESendMessage(eventAEDesc, &reply, AESendMode(kAEWaitReply), 2000)
        defer {
            AEDisposeDesc(&reply)
        }

        var replyErrorCode: Int32 = 0
        if sendErr == noErr && reply.descriptorType != DescType(typeNull) {
            var errorNumber: Int32 = 0
            var actualType: DescType = 0
            var actualSize: Int = 0
            let paramErr = AEGetParamPtr(
                &reply,
                AEKeyword(keyErrorNumber),
                DescType(typeSInt32),
                &actualType,
                &errorNumber,
                MemoryLayout<Int32>.size,
                &actualSize
            )
            if paramErr == noErr {
                replyErrorCode = errorNumber
            }
        }

        guard sendErr == noErr, replyErrorCode == 0 else {
            glog("[程序坞废纸篓] AppleEvent 打开废纸篓失败 sendErr=\(sendErr) replyErr=\(replyErrorCode)，回退 NSWorkspace")
            return false
        }
        return true
    }

    func emptyTrashWithConfirmation() {
        guard !isEmptyAlertPresented else { return }
        isEmptyAlertPresented = true
        defer { isEmptyAlertPresented = false }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确定要永久清倒废纸篓吗？"
        if let count = itemCount, count > 0 {
            alert.informativeText = "废纸篓中共有 \(count) 个项目，清倒后无法撤销。"
        } else {
            alert.informativeText = "废纸篓中的项目清倒后无法撤销。"
        }
        let cancelButton = alert.addButton(withTitle: "取消")
        cancelButton.keyEquivalent = "\u{1b}"
        let emptyButton = alert.addButton(withTitle: "清倒废纸篓")
        emptyButton.keyEquivalent = ""
        if #available(macOS 11.0, *) {
            emptyButton.hasDestructiveAction = true
        }
        alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
        NSApp.activate(ignoringOtherApps: true)

        guard alert.runModal() == .alertSecondButtonReturn else { return }

        queue.async { [weak self] in
            let emptied = Self.emptyTrashOnUtilityQueue()
            Task { @MainActor [weak self] in
                guard let self else { return }
                if emptied {
                    self.stateRevision += 1
                    self.reducer.applyOptimisticEmpty()
                    self.syncPublishedFromReducer()
                    self.scheduleDelayedRefresh(after: 0.4)
                } else {
                    self.openInFinder()
                }
            }
        }
    }

    // MARK: - 拖拽分类与执行

    func classifyDraggedURLs(_ urls: [URL]) -> (action: DockTrashDropAction, validURLs: [URL]) {
        guard !urls.isEmpty else { return (.none, []) }

        let normalizedTrashPath = trashURL.standardizedFileURL.path
        var descriptors: [DockTrashDropDescriptor] = []
        descriptors.reserveCapacity(urls.count)

        for url in urls {
            let isLocalFile = url.isFileURL
            let isInsideTrash: Bool
            let isVolume: Bool
            let isEjectableVolume: Bool

            if isLocalFile {
                let path = url.standardizedFileURL.path
                isInsideTrash = path == normalizedTrashPath
                    || path.hasPrefix(normalizedTrashPath + "/")
                    || path.contains("/.Trash/")
                    || path.contains("/.Trashes/")
                    || path.hasSuffix("/.Trash")
                    || path.hasSuffix("/.Trashes")

                let values = try? url.resourceValues(forKeys: [
                    .isVolumeKey,
                    .volumeIsEjectableKey,
                    .volumeIsRemovableKey,
                    .volumeIsInternalKey,
                ])
                isVolume = values?.isVolume == true
                if isVolume {
                    isEjectableVolume = (values?.volumeIsEjectable == true)
                        || (values?.volumeIsRemovable == true)
                        || (values?.volumeIsInternal == false)
                } else {
                    isEjectableVolume = false
                }
            } else {
                isInsideTrash = false
                isVolume = false
                isEjectableVolume = false
            }

            descriptors.append(DockTrashDropDescriptor(
                isEjectableVolume: isEjectableVolume,
                isInsideTrash: isInsideTrash,
                isLocalFile: isLocalFile,
                isVolume: isVolume
            ))
        }

        let action = DockTrashPolicy.classifyDrop(descriptors)
        let validURLs: [URL]
        switch action {
        case .none:
            validURLs = []
        case .eject:
            validURLs = zip(urls, descriptors).compactMap { url, desc in
                (desc.isLocalFile && !desc.isInsideTrash && desc.isEjectableVolume) ? url : nil
            }
        case .recycle:
            validURLs = zip(urls, descriptors).compactMap { url, desc in
                (desc.isLocalFile && !desc.isInsideTrash && !desc.isVolume && !desc.isEjectableVolume) ? url : nil
            }
        }
        return (action, validURLs)
    }

    func performDrop(
        urls: [URL],
        completion: @escaping (Result<DockTrashDropAction, Error>) -> Void
    ) {
        let (action, validURLs) = classifyDraggedURLs(urls)
        guard !validURLs.isEmpty else {
            completion(.success(.none))
            return
        }

        switch action {
        case .none:
            completion(.success(.none))

        case .recycle:
            let recycledCount = validURLs.count
            NSWorkspace.shared.recycle(validURLs) { [weak self] _, error in
                Task { @MainActor [weak self] in
                    if let error {
                        completion(.failure(error))
                        return
                    }
                    if let self {
                        self.stateRevision += 1
                        self.reducer.applyOptimisticRecycle(count: recycledCount)
                        self.syncPublishedFromReducer()
                        self.scheduleDelayedRefresh(after: 0.35)
                    }
                    completion(.success(.recycle(fileCount: recycledCount)))
                }
            }

        case .eject:
            let ejectCount = validURLs.count
            let urlsToEject = validURLs
            queue.async { [weak self] in
                var firstError: Error?
                for url in urlsToEject {
                    do {
                        try NSWorkspace.shared.unmountAndEjectDevice(at: url)
                    } catch {
                        if firstError == nil {
                            firstError = error
                        }
                    }
                }
                Task { @MainActor [weak self] in
                    self?.scheduleDelayedRefresh(after: 0.35)
                    if let firstError {
                        completion(.failure(firstError))
                    } else {
                        completion(.success(.eject(volumeCount: ejectCount)))
                    }
                }
            }
        }
    }

    // MARK: - 内部扫描与状态同步

    private func handleScanOutcome(_ outcome: ScanOutcome, revision: Int) {
        guard revision >= stateRevision else { return }

        switch outcome {
        case .scanned(let totalCount):
            reducer.applyDirectoryScan(itemCount: totalCount)
            syncPublishedFromReducer()
        case .accessDenied:
            reducer.applyAccessDenied()
            syncPublishedFromReducer()
            if !didLogAccessDenied {
                didLogAccessDenied = true
                glog("[程序坞废纸篓] 无 ~/.Trash 读取权限（TCC），已降级为只写/未知态")
            }
        }

        if !didLogInitialScan {
            didLogInitialScan = true
            let countDesc = itemCount.map(String.init) ?? "unknown"
            glog("[程序坞废纸篓] 监听启动 access=\(hasReadAccess ? "ok" : "denied") isFull=\(isFull) count=\(countDesc)")
        }
    }

    private func syncPublishedFromReducer() {
        if isFull != reducer.isFull {
            isFull = reducer.isFull
        }
        if itemCount != reducer.itemCount {
            itemCount = reducer.itemCount
        }
        if hasReadAccess != reducer.hasReadAccess {
            hasReadAccess = reducer.hasReadAccess
        }
    }

    private func scheduleDelayedRefresh(after delay: TimeInterval) {
        delayedRefreshWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
        delayedRefreshWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private nonisolated static let ignoredFilenames: Set<String> = [".DS_Store", ".localized"]

    private nonisolated static func scanTrashDirectories(localTrashURL: URL) -> ScanOutcome {
        let fm = FileManager.default
        var totalCount = 0

        do {
            let entries = try fm.contentsOfDirectory(
                at: localTrashURL,
                includingPropertiesForKeys: nil,
                options: []
            )
            totalCount += entries.reduce(into: 0) { count, url in
                if !ignoredFilenames.contains(url.lastPathComponent) {
                    count += 1
                }
            }
        } catch {
            if isPermissionError(error) {
                return .accessDenied
            }
            let nsError = error as NSError
            let isMissing = (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError)
                || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT))
            if !isMissing {
                return .accessDenied
            }
        }

        let uid = String(getuid())
        let mountedVolumes = fm.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeIsInternalKey, .volumeIsBrowsableKey],
            options: [.skipHiddenVolumes]
        ) ?? []

        for volumeURL in mountedVolumes {
            if volumeURL.standardizedFileURL.path == "/" { continue }
            let volumeTrashURL = volumeURL
                .appendingPathComponent(".Trashes", isDirectory: true)
                .appendingPathComponent(uid, isDirectory: true)
            guard let entries = try? fm.contentsOfDirectory(
                at: volumeTrashURL,
                includingPropertiesForKeys: nil,
                options: []
            ) else {
                continue
            }
            totalCount += entries.reduce(into: 0) { count, url in
                if !ignoredFilenames.contains(url.lastPathComponent) {
                    count += 1
                }
            }
        }

        return .scanned(itemCount: totalCount)
    }

    private nonisolated static func runOSAScript(_ script: String) -> (ok: Bool, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return (false, "", error.localizedDescription)
        }

        let group = DispatchGroup()
        var stdoutData = Data()
        var stderrData = Data()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.wait()
        process.waitUntilExit()

        let stdout = String(data: stdoutData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stderr = String(data: stderrData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (process.terminationStatus == 0, stdout, stderr)
    }

    private nonisolated static func emptyTrashOnUtilityQueue() -> Bool {
        let scriptSource = """
        tell application "Finder"
            empty trash
        end tell
        """
        let result = runOSAScript(scriptSource)
        if !result.ok {
            let reason = result.stderr.isEmpty ? "unknown" : result.stderr
            glog("[程序坞废纸篓] osascript 清倒废纸篓失败，回退打开废纸篓: \(reason)")
            return false
        }
        return true
    }

    private nonisolated static func isPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoPermissionError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain
            && (nsError.code == Int(EPERM) || nsError.code == Int(EACCES)) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isPermissionError(underlying)
        }
        return false
    }
}
