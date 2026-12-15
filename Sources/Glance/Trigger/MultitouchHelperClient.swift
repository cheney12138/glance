import Foundation
import Darwin
import GlanceCore

/// 主进程侧的多点触控辅助进程管理器。
///
/// 负责拉起并监控 `--multitouch-helper` 子进程，从 stdout 管道流式解码 `GMT1` 触控帧、
/// 转发 stderr 诊断日志，并在必要时执行 `<50ms` 无阻塞 `SIGKILL` 热重启或异常退出退避自愈。
final class MultitouchHelperClient {
    var onFrame: ((_ deviceKey: UInt64, _ isBuiltIn: Bool, _ timestamp: Double, _ contacts: [TapRound.Contact]) -> Void)?
    var onDeviceSummary: ((_ total: Int, _ builtIn: Int, _ external: Int) -> Void)?
    var onHeartbeat: ((_ uptimeSec: Double) -> Void)?
    var onFallbackToInProcess: ((_ reason: String) -> Void)?

    private let queue = DispatchQueue(label: "glance.tap.helper.client", qos: .userInteractive)
    private let stateLock = NSLock()
    private var _isRunning = false
    private var _childPID: pid_t?
    private var _desiredRunning = false
    private var _stopping = false

    private var isStopping: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _stopping
    }

    private var isDesiredRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _desiredRunning
    }

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    var childPID: pid_t? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _childPID
    }

    // 以下状态仅在 `queue` 上读写。
    private var started = false
    private var generation: UInt64 = 0
    private var process: Process?
    private var launchedAt: CFAbsoluteTime = 0
    private var stdinPipe: Pipe?
    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var pendingRestartWork: DispatchWorkItem?
    private var decoder = MultitouchStreamDecoder()
    private var restartPolicy = MultitouchHelperRestartPolicy()
    private var stderrBuffer = Data()
    private var stdoutReadBuffer = [UInt8](repeating: 0, count: 8192)
    private var stderrReadBuffer = [UInt8](repeating: 0, count: 4096)

    deinit {
        pendingRestartWork?.cancel()
        stdoutSource?.cancel()
        stderrSource?.cancel()
        try? stdinPipe?.fileHandleForWriting.close()
        if let proc = process, proc.isRunning, proc.processIdentifier > 0 {
            Darwin.kill(proc.processIdentifier, SIGTERM)
        }
    }

    /// 幂等启动辅助子进程。
    func start() {
        stateLock.lock()
        _desiredRunning = true
        stateLock.unlock()
        queue.async { [weak self] in
            guard let self, self.isDesiredRunning, !self.started else { return }
            self.stateLock.lock()
            self._stopping = false
            self.stateLock.unlock()
            self.started = true
            self.restartPolicy.reset()
            self.spawnLocked(reason: "启动")
        }
    }

    /// 立即热重启辅助子进程：先推进代数、关闭管道并 `SIGKILL` 旧进程，零等待直接拉起新进程。
    func restart(reason: String) {
        queue.async { [weak self] in
            guard let self, self.started else { return }
            self.pendingRestartWork?.cancel()
            self.pendingRestartWork = nil
            self.generation &+= 1
            self.teardownChildLocked(killImmediately: true)
            self.decoder.reset()
            self.stderrBuffer.removeAll(keepingCapacity: false)
            self.spawnLocked(reason: reason)
        }
    }

    /// 停止辅助子进程并清理全部管道与定时器。
    func stop() {
        // 先置停止标志再同步发 SIGTERM：既杜绝与 start()/terminationHandler 竞态，又确保 applicationWillTerminate 返回前即通知子进程退出。
        stateLock.lock()
        _desiredRunning = false
        _stopping = true
        let pid = _childPID
        stateLock.unlock()
        if let pid, pid > 0 {
            Darwin.kill(pid, SIGTERM)
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.started = false
            self.generation &+= 1
            self.pendingRestartWork?.cancel()
            self.pendingRestartWork = nil
            self.teardownChildLocked(killImmediately: false)
            self.decoder.reset()
            self.stderrBuffer.removeAll(keepingCapacity: false)
        }
    }

    // MARK: - 内部生命周期（仅在 `queue` 上执行）

    private func spawnLocked(reason: String) {
        guard started else { return }
        guard let executableURL = Bundle.main.executableURL else {
            started = false
            updatePublishedState(running: false, pid: nil)
            glog("[指点按·辅助] ⚠️ 无法定位主程序路径，降级回进程内模式")
            onFallbackToInProcess?("无法定位可执行文件路径")
            return
        }

        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = [MultitouchHelperMain.flag]

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let myGen = generation
        proc.terminationHandler = { [weak self] terminated in
            self?.queue.async {
                guard let self, !self.isStopping, myGen == self.generation, self.started else { return }
                self.handleUnexpectedTerminationLocked(process: terminated, myGen: myGen)
            }
        }

        do {
            try proc.run()
        } catch {
            try? inPipe.fileHandleForReading.close()
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForWriting.close()
            glog("[指点按·辅助] ⚠️ 启动子进程失败(\(reason))：\(error.localizedDescription)")
            handleExitDecisionLocked(
                statusDescription: "启动失败: \(error.localizedDescription)",
                aliveSeconds: 0,
                myGen: myGen
            )
            return
        }

        // 启动后立刻在父进程关闭子进程端句柄，确保子进程死亡时父进程能立刻收到 EOF。
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        process = proc
        stdinPipe = inPipe
        launchedAt = CFAbsoluteTimeGetCurrent()
        updatePublishedState(running: true, pid: proc.processIdentifier)

        setupStdoutReaderLocked(handle: outPipe.fileHandleForReading, generation: myGen)
        setupStderrReaderLocked(handle: errPipe.fileHandleForReading, generation: myGen)

        glog("[指点按·辅助] 已启动子进程 pid=\(proc.processIdentifier)(\(reason))")
    }

    private func teardownChildLocked(killImmediately: Bool) {
        stdoutSource?.cancel()
        stdoutSource = nil
        stderrSource?.cancel()
        stderrSource = nil

        try? stdinPipe?.fileHandleForWriting.close()
        stdinPipe = nil

        if let proc = process {
            let pid = proc.processIdentifier
            if proc.isRunning, pid > 0 {
                Darwin.kill(pid, killImmediately ? SIGKILL : SIGTERM)
            }
            process = nil
        }
        updatePublishedState(running: false, pid: nil)
    }

    private func setupStdoutReaderLocked(handle: FileHandle, generation myGen: UInt64) {
        let fd = handle.fileDescriptor
        setNonBlocking(fd)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        var closed = false
        let closeOnce = {
            if !closed {
                closed = true
                try? handle.close()
            }
        }

        source.setEventHandler { [weak self] in
            guard let self, myGen == self.generation else { return }
            while true {
                let cap = self.stdoutReadBuffer.count
                let n = self.stdoutReadBuffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.read(fd, base, cap)
                }
                if n > 0 {
                    let chunk = Data(self.stdoutReadBuffer[0..<n])
                    let prevDiscarded = self.decoder.discardedBytes
                    let messages = self.decoder.append(chunk)
                    if self.decoder.discardedBytes > prevDiscarded {
                        glog("[指点按·辅助] ⚠️ 协议流丢弃 \(self.decoder.discardedBytes - prevDiscarded) 字节异常数据")
                    }
                    for msg in messages {
                        switch msg {
                        case let .frame(deviceKey, isBuiltIn, timestamp, contacts):
                            self.onFrame?(deviceKey, isBuiltIn, timestamp, contacts)
                        case let .deviceSummary(total, builtIn, external):
                            self.onDeviceSummary?(total, builtIn, external)
                        case let .heartbeat(uptimeSec):
                            self.onHeartbeat?(uptimeSec)
                        }
                    }
                } else if n == 0 {
                    self.stdoutSource?.cancel()
                    self.stdoutSource = nil
                    return
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                } else {
                    self.stdoutSource?.cancel()
                    self.stdoutSource = nil
                    return
                }
            }
        }

        source.setCancelHandler {
            closeOnce()
        }

        stdoutSource = source
        source.resume()
    }

    private func setupStderrReaderLocked(handle: FileHandle, generation myGen: UInt64) {
        let fd = handle.fileDescriptor
        setNonBlocking(fd)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        var closed = false
        let closeOnce = {
            if !closed {
                closed = true
                try? handle.close()
            }
        }

        source.setEventHandler { [weak self] in
            guard let self, myGen == self.generation else { return }
            while true {
                let cap = self.stderrReadBuffer.count
                let n = self.stderrReadBuffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.read(fd, base, cap)
                }
                if n > 0 {
                    self.stderrBuffer.append(contentsOf: self.stderrReadBuffer[0..<n])
                    self.flushStderrLinesLocked(flushPartial: false)
                } else if n == 0 {
                    self.flushStderrLinesLocked(flushPartial: true)
                    self.stderrSource?.cancel()
                    self.stderrSource = nil
                    return
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                } else {
                    self.flushStderrLinesLocked(flushPartial: true)
                    self.stderrSource?.cancel()
                    self.stderrSource = nil
                    return
                }
            }
        }

        source.setCancelHandler {
            closeOnce()
        }

        stderrSource = source
        source.resume()
    }

    private func flushStderrLinesLocked(flushPartial: Bool) {
        let newline = UInt8(ascii: "\n")
        while let idx = stderrBuffer.firstIndex(of: newline) {
            let lineData = stderrBuffer[stderrBuffer.startIndex..<idx]
            stderrBuffer.removeSubrange(stderrBuffer.startIndex...idx)
            logNonEmptyStderrData(lineData)
        }
        if flushPartial && !stderrBuffer.isEmpty {
            let trailing = stderrBuffer
            stderrBuffer.removeAll(keepingCapacity: false)
            logNonEmptyStderrData(trailing)
        }
    }

    private func logNonEmptyStderrData<D: DataProtocol>(_ data: D) {
        let raw = String(decoding: data, as: UTF8.self)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        glog("[指点按·辅助] \(trimmed)")
    }

    private func handleUnexpectedTerminationLocked(process terminated: Process, myGen: UInt64) {
        let alive = max(0, CFAbsoluteTimeGetCurrent() - launchedAt)
        let code = terminated.terminationStatus
        let statusDesc = terminated.terminationReason == .uncaughtSignal
            ? "signal \(code)"
            : "code \(code)"
        teardownChildLocked(killImmediately: false)
        decoder.reset()
        stderrBuffer.removeAll(keepingCapacity: false)
        handleExitDecisionLocked(statusDescription: statusDesc, aliveSeconds: alive, myGen: myGen)
    }

    private func handleExitDecisionLocked(statusDescription: String, aliveSeconds: Double, myGen: UInt64) {
        restartPolicy.recordHealthySession(aliveSeconds: aliveSeconds)
        switch restartPolicy.recordExitAndDecide(at: CFAbsoluteTimeGetCurrent()) {
        case .restart(let delay):
            glog(String(format: "[指点按·辅助] ⚠️ 子进程意外退出(%@, 存活 %.1fs) ⇒ %.2fs 后自愈重启",
                        statusDescription, aliveSeconds, delay))
            let work = DispatchWorkItem { [weak self] in
                guard let self, myGen == self.generation, self.started else { return }
                self.pendingRestartWork = nil
                self.spawnLocked(reason: "辅助进程异常退出自愈")
            }
            pendingRestartWork = work
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        case .fallbackInProcess:
            started = false
            updatePublishedState(running: false, pid: nil)
            glog("[指点按·辅助] ⚠️ 子进程短时重启超限(\(statusDescription)) ⇒ 降级回进程内 MultitouchSupport")
            onFallbackToInProcess?("辅助进程短时重启超限")
        }
    }

    private func updatePublishedState(running: Bool, pid: pid_t?) {
        stateLock.lock()
        _isRunning = running
        _childPID = pid
        stateLock.unlock()
    }

    private func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }
}
