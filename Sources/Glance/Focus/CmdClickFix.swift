import AppKit

/// ⌘+click 补焦(T7.5,二期功能因用户实机被咬提前)。
/// Q9 冻结语义:
///   ①只响应 ⌘+左键,普通点击一概不碰
///   ②只对非前台 App 的窗口动手
///   ③复用 WindowFocuser 的单窗聚焦(ADR-0002 收口,不加新私有面)
///   ④自家面板打开期间挂起(由触发层的 navigating 状态保证)
///   ⑤绝不吞事件:原点击照常送达;在事件监听回调中尽快发起补焦(激活先行,不阻塞事件流)
@MainActor
enum CmdClickFix {
    static func handle(point: CGPoint) {
        // CGEvent.location 与 CGWindowList bounds 同为 Quartz 全局坐标,直接可比
        guard let infos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

        // 列表按 z 序由前到后。只解析"光标正下第一扇候选窗",命中即定案,
        // 绝不穿透过它再往下看(穿透已实机现形:对着前台 IDEA 的弹窗点击,
        // 焦点被送给了更下面的 Xcode —— T7.5 验收复盘)
        for info in infos {
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.05,
                  let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.contains(point)
            else { continue }

            if pid == ownPID || pid == frontPID { return } // 自家窗/前台窗:收兵,不穿透

            let owner = info[kCGWindowOwnerName as String] as? String ?? "(未知应用)"
            let title = (info[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "(无标题)"
            let record = WindowRecord(wid: wid, pid: pid, ownerName: owner, title: title, bounds: bounds)
            print("[T7.5] ⌘+click 补焦: \(owner) — \(title)")

            // 监听回调内立即发起聚焦(不吞事件;实际激活/抬窗按 WindowFocuser 内部调度完成)。
            WindowFocuser.focus(window: record)
            return
        }
    }
}
