import Foundation
import Darwin
import IOKit
import GlanceCore

/// 无头触控辅助进程入口（`--multitouch-helper`）。
///
/// 隔离 `MultitouchSupport` 私有框架的 `MTDeviceStop` 卡死与驱动投递假死风险：
/// 仅依赖 `Foundation` / `Darwin` / `GlanceCore`，不初始化 `NSApplication`、`AppKit` 或 `SwiftUI`。
/// 通过 `STDOUT_FILENO` 输出 `GMT1` 二进制帧，所有诊断信息仅写入 `STDERR_FILENO`。
enum MultitouchHelperMain {
    static let flag = "--multitouch-helper"

    private static let frameworkPath = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"

    // MARK: - MultitouchSupport 原始结构体与 C 符号签名

    private struct MTPoint { var x: Float = 0; var y: Float = 0 }
    private struct MTVector { var pos = MTPoint(); var vel = MTPoint() }
    private struct Finger {
        var frame: Int32 = 0
        var timestamp: Double = 0
        var identifier: Int32 = 0
        var state: Int32 = 0
        var fingerId: Int32 = 0
        var handId: Int32 = 0
        var normalized = MTVector()
        var size: Float = 0
        var zero1: Int32 = 0
        var angle: Float = 0
        var majorAxis: Float = 0
        var minorAxis: Float = 0
        var absolute = MTVector()
        var zero2: Int32 = 0
        var zero3: Int32 = 0
    }

    private typealias ContactCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias CreateList = @convention(c) () -> CFMutableArray?
    private typealias Register = @convention(c) (UnsafeMutableRawPointer, ContactCallback) -> Void
    private typealias StartDevice = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
    private typealias GetDeviceID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    private typealias IsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool

    // MARK: - 进程状态（仅本文件内使用）

    private static let stateLock = NSLock()
    private static var devIDByPtr: [UInt: UInt64] = [:]
    private static var devBuiltInByID: [UInt64: Bool] = [:]
    private static var attachedDeviceIDs: Set<UInt64> = []
    private static var retainedDeviceArrays: [CFMutableArray] = []

    private static var createListFn: CreateList?
    private static var registerFn: Register?
    private static var startFn: StartDevice?
    private static var getDeviceIDFn: GetDeviceID?
    private static var isBuiltInFn: IsBuiltIn?

    private static var ioNotifyPort: IONotificationPortRef?
    private static var ioIterators: [io_iterator_t] = []
    private static var hotplugDebounceTimer: CFRunLoopTimer?
    private static let hotplugDebounceSeconds: CFAbsoluteTime = 0.5

    private static let writeLock = NSLock()
    private static var heartbeatTimer: DispatchSourceTimer?
    private static var parentExitSource: DispatchSourceProcess?

    static func run() -> Never {
        // 1. 信号隔离：忽略 SIGPIPE（改由 write 返回错误自杀），SIGTERM / SIGINT 立即退出。
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM) { _ in Darwin._exit(0) }
        signal(SIGINT) { _ in Darwin._exit(0) }

        // 2. 在触及 MultitouchSupport 之前先安装双通道父进程死亡守卫，杜绝孤儿残留。
        installParentDeathGuards()

        // 3. 动态加载 MultitouchSupport（仅写入 stderr，绝不污染 stdout 协议流）。
        guard let lib = dlopen(frameworkPath, RTLD_NOW),
              let symList = dlsym(lib, "MTDeviceCreateList"),
              let symRegister = dlsym(lib, "MTRegisterContactFrameCallback"),
              let symStart = dlsym(lib, "MTDeviceStart") else {
            logStderr("无法加载 MultitouchSupport 或缺少必要符号")
            Darwin._exit(1)
        }

        createListFn = unsafeBitCast(symList, to: CreateList.self)
        registerFn = unsafeBitCast(symRegister, to: Register.self)
        startFn = unsafeBitCast(symStart, to: StartDevice.self)
        getDeviceIDFn = dlsym(lib, "MTDeviceGetDeviceID").map { unsafeBitCast($0, to: GetDeviceID.self) }
        isBuiltInFn = dlsym(lib, "MTDeviceIsBuiltIn").map { unsafeBitCast($0, to: IsBuiltIn.self) }

        // 4. 首次枚举并挂载全部多点触控设备（按硬件 ID 去重），并发送设备摘要与首帧心跳。
        rescanAndAttachDevices(isInitial: true)
        writePacket(MultitouchWireCodec.encode(.heartbeat(
            uptimeSec: ProcessInfo.processInfo.systemUptime
        )))

        // 5. 注册 IOKit 热插拔监听（AppleMultitouchDevice / AppleMultitouchHIDEventDriver，0.5s 防抖）。
        installIOKitHotplugNotifications()

        // 6. 每 2s 周期性心跳，辅助主进程观测通道存活。
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler {
            writePacket(MultitouchWireCodec.encode(.heartbeat(
                uptimeSec: ProcessInfo.processInfo.systemUptime
            )))
        }
        heartbeatTimer = timer
        timer.resume()

        // 7. 常驻 RunLoop：挂载低频保活定时器，确保 0 设备时也零 CPU 挂起等待。
        let keepAlive = CFRunLoopTimerCreate(
            kCFAllocatorDefault,
            CFAbsoluteTimeGetCurrent() + 60,
            60,
            0,
            0,
            { _, _ in },
            nil
        )
        if let keepAlive {
            CFRunLoopAddTimer(CFRunLoopGetCurrent(), keepAlive, .commonModes)
        }
        while true {
            CFRunLoopRun()
        }
    }

    // MARK: - 设备扫描与 IOKit 热插拔

    private static func rescanAndAttachDevices(isInitial: Bool) {
        guard let createList = createListFn,
              let register = registerFn,
              let start = startFn else { return }

        var currentIDs = Set<UInt64>()
        var added = 0
        var pruned = 0
        var total = 0
        var builtInCount = 0
        var externalCount = 0

        if let devices = createList() {
            var retainedThisArray = false
            let count = CFArrayGetCount(devices)
            for i in 0..<count {
                guard let raw = CFArrayGetValueAtIndex(devices, i) else { continue }
                let ptr = UnsafeMutableRawPointer(mutating: raw)
                let devID = resolveDeviceID(of: ptr, getDeviceID: getDeviceIDFn)
                guard currentIDs.insert(devID).inserted else { continue }

                stateLock.lock()
                let alreadyAttached = attachedDeviceIDs.contains(devID)
                stateLock.unlock()
                if alreadyAttached { continue }

                let builtIn = isBuiltInFn?(ptr) ?? true
                stateLock.lock()
                devIDByPtr[UInt(bitPattern: ptr)] = devID
                devBuiltInByID[devID] = builtIn
                attachedDeviceIDs.insert(devID)
                if !retainedThisArray {
                    retainedDeviceArrays.append(devices)
                    retainedThisArray = true
                }
                stateLock.unlock()

                register(ptr, contactCallback)
                start(ptr, 0)
                added += 1
            }
        }

        // 清理已从设备列表消失的旧硬件 ID（不调用可能阻塞的 MTDeviceStop），以便蓝牙重连后可重新补挂。
        stateLock.lock()
        let vanishedIDs = attachedDeviceIDs.subtracting(currentIDs)
        if !vanishedIDs.isEmpty {
            attachedDeviceIDs.subtract(vanishedIDs)
            for id in vanishedIDs {
                devBuiltInByID.removeValue(forKey: id)
            }
            devIDByPtr = devIDByPtr.filter { !vanishedIDs.contains($0.value) }
            pruned = vanishedIDs.count
        }
        total = attachedDeviceIDs.count
        for id in attachedDeviceIDs {
            if devBuiltInByID[id] ?? true {
                builtInCount += 1
            } else {
                externalCount += 1
            }
        }
        stateLock.unlock()

        if isInitial || added > 0 || pruned > 0 {
            if !isInitial {
                logStderr("热插拔重扫完成：新增 \(added) · 移除 \(pruned) · 当前总计 \(total)(内建 \(builtInCount) · 外接 \(externalCount))")
            }
            writePacket(MultitouchWireCodec.encode(.deviceSummary(
                total: total,
                builtIn: builtInCount,
                external: externalCount
            )))
        }
    }

    private static func installIOKitHotplugNotifications() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            logStderr("无法创建 IOKit 热插拔通知端口")
            return
        }
        ioNotifyPort = port
        let rlSource = IONotificationPortGetRunLoopSource(port).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetCurrent(), rlSource, .commonModes)

        let classes = ["AppleMultitouchDevice", "AppleMultitouchHIDEventDriver"]
        let notificationTypes = [kIOMatchedNotification, kIOTerminatedNotification]

        for className in classes {
            for notifType in notificationTypes {
                guard let matching = IOServiceMatching(className) else { continue }
                var iterator: io_iterator_t = 0
                let kr = IOServiceAddMatchingNotification(
                    port,
                    notifType,
                    matching,
                    ioHotplugCallback,
                    nil,
                    &iterator
                )
                if kr == KERN_SUCCESS {
                    // 必须立刻排空初始迭代器，后续插入/重连/拔出事件才会继续触发回调。
                    drainIterator(iterator)
                    ioIterators.append(iterator)
                } else {
                    logStderr("注册 IOKit 通知失败(\(className), \(notifType)): kern=\(kr)")
                }
            }
        }
    }

    private static let ioHotplugCallback: IOServiceMatchingCallback = { _, iterator in
        drainIterator(iterator)
        scheduleHotplugRescan()
    }

    private static func drainIterator(_ iterator: io_iterator_t) {
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            IOObjectRelease(service)
        }
    }

    private static func scheduleHotplugRescan() {
        if let existing = hotplugDebounceTimer {
            CFRunLoopTimerInvalidate(existing)
            hotplugDebounceTimer = nil
        }
        let fireDate = CFAbsoluteTimeGetCurrent() + hotplugDebounceSeconds
        let timer = CFRunLoopTimerCreate(
            kCFAllocatorDefault,
            fireDate,
            0,
            0,
            0,
            { timerRef, _ in
                if let timerRef {
                    CFRunLoopTimerInvalidate(timerRef)
                }
                MultitouchHelperMain.hotplugDebounceTimer = nil
                MultitouchHelperMain.rescanAndAttachDevices(isInitial: false)
            },
            nil
        )
        if let timer {
            hotplugDebounceTimer = timer
            CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .commonModes)
        }
    }

    // MARK: - 双通道父进程死亡守卫

    private static func installParentDeathGuards() {
        let parentPID = getppid()
        if parentPID <= 1 {
            Darwin._exit(0)
        }

        // 守卫 A：DispatchSource.makeProcessSource（底层即 kqueue EVFILT_PROC / NOTE_EXIT）监听父进程退出。
        let procSource = DispatchSource.makeProcessSource(
            identifier: parentPID,
            eventMask: .exit,
            queue: DispatchQueue.global(qos: .userInitiated)
        )
        procSource.setEventHandler {
            Darwin._exit(0)
        }
        parentExitSource = procSource
        procSource.resume()
        if getppid() != parentPID || getppid() <= 1 {
            Darwin._exit(0)
        }

        // 守卫 B：独立线程阻塞读取 STDIN_FILENO，管道对端关闭即 EOF 自杀。
        Thread.detachNewThread {
            var buf = [UInt8](repeating: 0, count: 64)
            while true {
                let n = Darwin.read(STDIN_FILENO, &buf, buf.count)
                if n == 0 {
                    Darwin._exit(0)
                }
                if n < 0 && errno != EINTR {
                    Darwin._exit(0)
                }
            }
        }
    }

    // MARK: - 帧回调与二进制管道写入

    private static let contactCallback: ContactCallback = { device, data, nFingers, timestamp, _ in
        let ptrKey = UInt(bitPattern: device)
        stateLock.lock()
        let devKey = devIDByPtr[ptrKey] ?? UInt64(ptrKey)
        let builtIn = devBuiltInByID[devKey] ?? true
        stateLock.unlock()

        let count = max(0, min(Int(nFingers), MultitouchWireCodec.maxContactsPerFrame))
        var contacts: [TapRound.Contact] = []
        if let data, count > 0 {
            contacts.reserveCapacity(count)
            let fingerPtr = data.assumingMemoryBound(to: Finger.self)
            for i in 0..<count {
                let f = fingerPtr[i]
                contacts.append(TapRound.Contact(
                    id: f.identifier,
                    normalized: TapRound.Point(Double(f.normalized.pos.x), Double(f.normalized.pos.y)),
                    absolute: TapRound.Point(Double(f.absolute.pos.x), Double(f.absolute.pos.y)),
                    size: f.size,
                    majorAxis: f.majorAxis,
                    state: f.state
                ))
            }
        }

        let encoded = MultitouchWireCodec.encode(.frame(
            deviceKey: devKey,
            isBuiltIn: builtIn,
            timestamp: timestamp,
            contacts: contacts
        ))
        writePacket(encoded)
        return 0
    }

    private static func resolveDeviceID(of ptr: UnsafeMutableRawPointer, getDeviceID: GetDeviceID?) -> UInt64 {
        if let getDeviceID {
            var id: UInt64 = 0
            if getDeviceID(ptr, &id) == 0, id != 0 {
                return id
            }
        }
        return UInt64(UInt(bitPattern: ptr))
    }

    private static func writePacket(_ data: Data) {
        writeLock.lock()
        defer { writeLock.unlock() }
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            let total = rawBuf.count
            while offset < total {
                let written = Darwin.write(STDOUT_FILENO, base.advanced(by: offset), total - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    // 写管道失败（EPIPE / EBADF 等）：父进程已关闭或管道异常，立即退出。
                    Darwin._exit(0)
                }
            }
        }
    }

    private static func logStderr(_ message: String) {
        let line = message.hasSuffix("\n") ? message : "\(message)\n"
        fputs(line, stderr)
        fflush(stderr)
    }
}
