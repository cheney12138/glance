import Foundation

/// Multitouch helper 与主进程之间通信的线缆消息。
public enum MultitouchWireMessage: Equatable {
    case frame(deviceKey: UInt64, isBuiltIn: Bool, timestamp: Double, contacts: [TapRound.Contact])
    case deviceSummary(total: Int, builtIn: Int, external: Int)
    case heartbeat(uptimeSec: Double)
}

/// 线缆编解码器（协议版本 `GMT1`）。
public enum MultitouchWireCodec {
    /// ASCII "GMT1" = [0x47, 0x4D, 0x54, 0x31]
    public static let magic: UInt32 = 0x474D5431
    public static let magicBytes: [UInt8] = [0x47, 0x4D, 0x54, 0x31]
    public static let headerSize: Int = 7
    public static let maxPayloadBytes: Int = 4096
    public static let maxContactsPerFrame: Int = 32

    fileprivate static let kindFrame: UInt8 = 0x01
    fileprivate static let kindDeviceSummary: UInt8 = 0x02
    fileprivate static let kindHeartbeat: UInt8 = 0x03

    fileprivate static let frameHeaderBytes: Int = 18
    fileprivate static let contactRecordBytes: Int = 32
    fileprivate static let deviceSummaryPayloadBytes: Int = 6
    fileprivate static let heartbeatPayloadBytes: Int = 8

    public static func encode(_ message: MultitouchWireMessage) -> Data {
        switch message {
        case let .frame(deviceKey, isBuiltIn, timestamp, contacts):
            let clampedCount = min(contacts.count, maxContactsPerFrame)
            let payloadLen = frameHeaderBytes + contactRecordBytes * clampedCount
            var data = Data()
            data.reserveCapacity(headerSize + payloadLen)

            data.append(contentsOf: magicBytes)
            data.append(kindFrame)
            appendUInt16LE(UInt16(payloadLen), to: &data)

            appendUInt64LE(deviceKey, to: &data)
            data.append(isBuiltIn ? 1 : 0)
            appendUInt64LE(timestamp.bitPattern, to: &data)
            data.append(UInt8(clampedCount))

            for contact in contacts.prefix(clampedCount) {
                appendUInt32LE(UInt32(bitPattern: contact.id), to: &data)
                appendUInt32LE(Float(contact.normalized.x).bitPattern, to: &data)
                appendUInt32LE(Float(contact.normalized.y).bitPattern, to: &data)
                appendUInt32LE(Float(contact.absolute.x).bitPattern, to: &data)
                appendUInt32LE(Float(contact.absolute.y).bitPattern, to: &data)
                appendUInt32LE(contact.size.bitPattern, to: &data)
                appendUInt32LE(contact.majorAxis.bitPattern, to: &data)
                appendUInt32LE(UInt32(bitPattern: contact.state), to: &data)
            }
            return data

        case let .deviceSummary(total, builtIn, external):
            var data = Data()
            data.reserveCapacity(headerSize + deviceSummaryPayloadBytes)

            data.append(contentsOf: magicBytes)
            data.append(kindDeviceSummary)
            appendUInt16LE(UInt16(deviceSummaryPayloadBytes), to: &data)

            appendUInt16LE(clampUInt16(total), to: &data)
            appendUInt16LE(clampUInt16(builtIn), to: &data)
            appendUInt16LE(clampUInt16(external), to: &data)
            return data

        case let .heartbeat(uptimeSec):
            var data = Data()
            data.reserveCapacity(headerSize + heartbeatPayloadBytes)

            data.append(contentsOf: magicBytes)
            data.append(kindHeartbeat)
            appendUInt16LE(UInt16(heartbeatPayloadBytes), to: &data)

            appendUInt64LE(uptimeSec.bitPattern, to: &data)
            return data
        }
    }

    private static func clampUInt16(_ value: Int) -> UInt16 {
        UInt16(min(max(0, value), Int(UInt16.max)))
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    private static func appendUInt64LE(_ value: UInt64, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 24))
        data.append(UInt8(truncatingIfNeeded: value >> 32))
        data.append(UInt8(truncatingIfNeeded: value >> 40))
        data.append(UInt8(truncatingIfNeeded: value >> 48))
        data.append(UInt8(truncatingIfNeeded: value >> 56))
    }
}

/// 增量流式解码器：支持分片、粘包、坏字节丢弃与魔数重同步。
public struct MultitouchStreamDecoder {
    public private(set) var discardedBytes: Int = 0
    private var buffer: [UInt8] = []

    public init() {}

    public mutating func append(_ chunk: Data) -> [MultitouchWireMessage] {
        if !chunk.isEmpty {
            buffer.append(contentsOf: chunk)
        }
        guard !buffer.isEmpty else { return [] }

        var messages: [MultitouchWireMessage] = []
        var cursor = 0
        let count = buffer.count

        while cursor < count {
            let remaining = count - cursor

            // 扫描到魔数起点 0x47 ('G')
            if buffer[cursor] != MultitouchWireCodec.magicBytes[0] {
                cursor += 1
                discardedBytes += 1
                continue
            }

            // 不足 4 字节时，只有当已读前缀与 "GMT1" 一致才继续等待后续分片
            if remaining < 4 {
                if hasPartialMagicPrefix(at: cursor, length: remaining) {
                    break
                } else {
                    cursor += 1
                    discardedBytes += 1
                    continue
                }
            }

            // 检查完整 4 字节魔数
            guard matchesMagic(at: cursor) else {
                cursor += 1
                discardedBytes += 1
                continue
            }

            // 等待完整帧头（7 字节）
            if remaining < MultitouchWireCodec.headerSize {
                break
            }

            let kind = buffer[cursor + 4]
            let payloadLen = Int(readUInt16LE(at: cursor + 5))

            guard isValidHeader(kind: kind, payloadLen: payloadLen) else {
                // 伪造/损坏帧头：跳过当前魔数首字节并继续向后搜索
                cursor += 1
                discardedBytes += 1
                continue
            }

            let totalFrameBytes = MultitouchWireCodec.headerSize + payloadLen
            if remaining < totalFrameBytes {
                break
            }

            let payloadStart = cursor + MultitouchWireCodec.headerSize
            if let message = decodePayload(kind: kind, payloadLen: payloadLen, at: payloadStart) {
                messages.append(message)
                cursor += totalFrameBytes
            } else {
                // 载荷校验失败（例如 contactCount 与 payloadLen 不符）：跳过首字节重同步
                cursor += 1
                discardedBytes += 1
            }
        }

        if cursor == count {
            buffer.removeAll(keepingCapacity: true)
        } else if cursor > 0 {
            buffer.removeFirst(cursor)
        }

        return messages
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        discardedBytes = 0
    }

    private func hasPartialMagicPrefix(at offset: Int, length: Int) -> Bool {
        for i in 0..<length {
            if buffer[offset + i] != MultitouchWireCodec.magicBytes[i] {
                return false
            }
        }
        return true
    }

    private func matchesMagic(at offset: Int) -> Bool {
        buffer[offset] == MultitouchWireCodec.magicBytes[0]
            && buffer[offset + 1] == MultitouchWireCodec.magicBytes[1]
            && buffer[offset + 2] == MultitouchWireCodec.magicBytes[2]
            && buffer[offset + 3] == MultitouchWireCodec.magicBytes[3]
    }

    private func isValidHeader(kind: UInt8, payloadLen: Int) -> Bool {
        guard payloadLen <= MultitouchWireCodec.maxPayloadBytes else { return false }
        switch kind {
        case MultitouchWireCodec.kindFrame:
            let headerBytes = MultitouchWireCodec.frameHeaderBytes
            return payloadLen >= headerBytes
                && (payloadLen - headerBytes) % MultitouchWireCodec.contactRecordBytes == 0
        case MultitouchWireCodec.kindDeviceSummary:
            return payloadLen == MultitouchWireCodec.deviceSummaryPayloadBytes
        case MultitouchWireCodec.kindHeartbeat:
            return payloadLen == MultitouchWireCodec.heartbeatPayloadBytes
        default:
            return false
        }
    }

    private func decodePayload(kind: UInt8, payloadLen: Int, at start: Int) -> MultitouchWireMessage? {
        switch kind {
        case MultitouchWireCodec.kindFrame:
            let contactCount = Int(buffer[start + 17])
            let expectedLen = MultitouchWireCodec.frameHeaderBytes
                + contactCount * MultitouchWireCodec.contactRecordBytes
            guard expectedLen == payloadLen,
                  contactCount <= MultitouchWireCodec.maxContactsPerFrame else {
                return nil
            }

            let deviceKey = readUInt64LE(at: start)
            let isBuiltIn = (buffer[start + 8] & 0x01) != 0
            let timestamp = Double(bitPattern: readUInt64LE(at: start + 9))

            var contacts: [TapRound.Contact] = []
            contacts.reserveCapacity(contactCount)
            var recordOffset = start + MultitouchWireCodec.frameHeaderBytes

            for _ in 0..<contactCount {
                let id = Int32(bitPattern: readUInt32LE(at: recordOffset))
                let normX = Double(Float(bitPattern: readUInt32LE(at: recordOffset + 4)))
                let normY = Double(Float(bitPattern: readUInt32LE(at: recordOffset + 8)))
                let absX = Double(Float(bitPattern: readUInt32LE(at: recordOffset + 12)))
                let absY = Double(Float(bitPattern: readUInt32LE(at: recordOffset + 16)))
                let size = Float(bitPattern: readUInt32LE(at: recordOffset + 20))
                let majorAxis = Float(bitPattern: readUInt32LE(at: recordOffset + 24))
                let state = Int32(bitPattern: readUInt32LE(at: recordOffset + 28))

                contacts.append(
                    TapRound.Contact(
                        id: id,
                        normalized: TapRound.Point(normX, normY),
                        absolute: TapRound.Point(absX, absY),
                        size: size,
                        majorAxis: majorAxis,
                        state: state
                    )
                )
                recordOffset += MultitouchWireCodec.contactRecordBytes
            }

            return .frame(
                deviceKey: deviceKey,
                isBuiltIn: isBuiltIn,
                timestamp: timestamp,
                contacts: contacts
            )

        case MultitouchWireCodec.kindDeviceSummary:
            let total = Int(readUInt16LE(at: start))
            let builtIn = Int(readUInt16LE(at: start + 2))
            let external = Int(readUInt16LE(at: start + 4))
            return .deviceSummary(total: total, builtIn: builtIn, external: external)

        case MultitouchWireCodec.kindHeartbeat:
            let uptimeSec = Double(bitPattern: readUInt64LE(at: start))
            return .heartbeat(uptimeSec: uptimeSec)

        default:
            return nil
        }
    }

    private func readUInt16LE(at offset: Int) -> UInt16 {
        UInt16(buffer[offset])
            | (UInt16(buffer[offset + 1]) << 8)
    }

    private func readUInt32LE(at offset: Int) -> UInt32 {
        UInt32(buffer[offset])
            | (UInt32(buffer[offset + 1]) << 8)
            | (UInt32(buffer[offset + 2]) << 16)
            | (UInt32(buffer[offset + 3]) << 24)
    }

    private func readUInt64LE(at offset: Int) -> UInt64 {
        UInt64(buffer[offset])
            | (UInt64(buffer[offset + 1]) << 8)
            | (UInt64(buffer[offset + 2]) << 16)
            | (UInt64(buffer[offset + 3]) << 24)
            | (UInt64(buffer[offset + 4]) << 32)
            | (UInt64(buffer[offset + 5]) << 40)
            | (UInt64(buffer[offset + 6]) << 48)
            | (UInt64(buffer[offset + 7]) << 56)
    }
}

/// Helper 进程崩溃后的退避重启与熔断策略。
public struct MultitouchHelperRestartPolicy: Equatable {
    public var windowSeconds: Double
    public var maxRestartsInWindow: Int
    public var baseBackoffSeconds: Double
    public var maxBackoffSeconds: Double

    public enum Decision: Equatable {
        case restart(delaySeconds: Double)
        case fallbackInProcess
    }

    private var restartTimestamps: [Double] = []

    public init(
        windowSeconds: Double = 60,
        maxRestartsInWindow: Int = 5,
        baseBackoffSeconds: Double = 0.05,
        maxBackoffSeconds: Double = 2.0
    ) {
        self.windowSeconds = windowSeconds
        self.maxRestartsInWindow = maxRestartsInWindow
        self.baseBackoffSeconds = baseBackoffSeconds
        self.maxBackoffSeconds = maxBackoffSeconds
    }

    public var recentRestartCount: Int { restartTimestamps.count }

    public mutating func recordExitAndDecide(at now: Double) -> Decision {
        restartTimestamps.removeAll { ts in
            (now - ts) >= windowSeconds || ts > now
        }

        if restartTimestamps.count >= maxRestartsInWindow {
            return .fallbackInProcess
        }

        let attempt = restartTimestamps.count
        restartTimestamps.append(now)
        let delay = min(maxBackoffSeconds, baseBackoffSeconds * pow(2.0, Double(attempt)))
        return .restart(delaySeconds: delay)
    }

    public mutating func recordHealthySession(aliveSeconds: Double, minimumHealthySeconds: Double = 30) {
        if aliveSeconds >= minimumHealthySeconds {
            restartTimestamps.removeAll()
        }
    }

    public mutating func reset() {
        restartTimestamps.removeAll()
    }
}
