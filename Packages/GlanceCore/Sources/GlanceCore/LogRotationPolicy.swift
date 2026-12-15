import Foundation

/// `trace.log` 体积轮转纯策略（启动期与运行期共用，保留一份历史现场 `trace.prev.log`）。
public enum LogRotationPolicy {
    /// 单文件轮转上限（5 MB）
    public static let defaultMaxBytes: Int64 = 5_000_000
    /// 运行期每写入多少行做一次体积检查（避免每行 `stat` 系统调用）
    public static let checkIntervalWrites: Int = 256
    public static let primaryFilename = "trace.log"
    public static let backupFilename = "trace.prev.log"

    /// 判断主日志文件是否达到轮转上限。
    public static func shouldRotate(fileSize: Int64, maxBytes: Int64 = defaultMaxBytes) -> Bool {
        maxBytes > 0 && fileSize >= maxBytes
    }

    /// 当 `primaryURL` 存在且体积 `>= maxBytes` 时，将其轮转为 `backupURL`（覆盖旧备份）。
    /// 返回 `true` 表示确实执行了轮转，调用方应重新 `freopen` 主日志路径。
    @discardableResult
    public static func rotateIfNeeded(
        primaryURL: URL,
        backupURL: URL,
        maxBytes: Int64 = defaultMaxBytes,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let attrs = try? fileManager.attributesOfItem(atPath: primaryURL.path),
              let rawSize = attrs[.size] as? NSNumber else {
            return false
        }
        guard shouldRotate(fileSize: rawSize.int64Value, maxBytes: maxBytes) else {
            return false
        }
        if fileManager.fileExists(atPath: backupURL.path) {
            try? fileManager.removeItem(at: backupURL)
        }
        do {
            try fileManager.moveItem(at: primaryURL, to: backupURL)
            return true
        } catch {
            // 极端情况下 move 失败（如权限/锁竞争），退回删除主文件避免无限膨胀
            try? fileManager.removeItem(at: primaryURL)
            return true
        }
    }
}
