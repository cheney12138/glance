import AppKit
import ApplicationServices
import GlanceCore

/// `_AXUIElementGetWindow`(未公开符号):拿一个 AX 元素对应的窗口 id。
/// 这是 AX 里最便宜的一次调用(不直接跨进程读属性,AppKit 内部就有答案),AltTab 也用它
/// 在 CGWindowList 与 AXWindows 之间对号入座。
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement,
                                   _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

/// "这扇 CG 窗配不配进切换列表"的**AX 侧证据**。
///
/// 病例(2026-09-14 用户实机):Chrome 只有一扇真窗,面板里却是两张卡片 —— 多出来那张标题"(无标题)"、
/// 快照一片空白,而且它**不是幽灵窗**:实测是 Chrome 的「在页面中查找」浮条,
/// `415×84`、`role=AXWindow`、**`subrole=AXUnknown`**、**`main=0`**、CG 侧标题为空。
/// 只查 alpha/尺寸/层级的"廉价启发式"永远拦不住它。
///
/// 判据抄 AltTab 的 `WindowAdmissionResolver.resolve()`,按公开字段能表达的部分落地:
///   · `subrole == AXStandardWindow`        → 常规窗口,收;
///   · `isMain == true`                     → App 的"主窗",收(它是对 surface 的事实,
///     不是"谁在前台",App 退到后台也仍为 true —— AltTab 跨 Chrome/TextEdit/ChatGPT 实测过);
///   · `subrole == AXDialog` 且**有标题**    → 对话框,收(无标题对话框 = 拿不准,不收);
///   · 其余(浮条/HUD/未知工具包)           → 不收。
///
/// 两道**安全阀**(比"多收一个浮条"重要得多):
///   1. AX 没话说(读不到 AXWindows)→ **不过滤**;
///   2. 按上面的规则会把该 App 的窗**全部**剔掉 → **不过滤**(自定义工具包的 App 就靠这条活下来)。
///
/// 2026-12-23 例外病例(Flutter 托盘应用 `YouTu` / `com.youtu.app`):
/// 关掉最后一扇真窗后退回 `.accessory`,但残留一扇 `64×64 @(0,617)` 的纯空壳窗
/// (`role=AXWindow`、`subrole=AXDialog`、`main=0`、`modal=0`、`title=""`、`hasCloseButton=false`)。
/// 若仍无条件走安全阀 #2 放行,它会长期霸占切换器并显示黑卡 `(无标题)`。
/// 现委托 `GlanceCore.AXWindowAdmissionPolicy.resolve(_:)` 判定:仅当被拒集合**全部**为纯空壳窗时
/// 显式返回 `admitted = []`,其余情况仍严格保留安全阀 #2。
enum AXWindowList {
    struct Admission: Sendable {
        let admitted: Set<CGWindowID>
        /// wid → "为什么被剔"(subrole/main/title),写进日志便于复核
        let rejected: [CGWindowID: String]
    }

    struct Inspection: Sendable {
        let admission: Admission?
        let minimizedWIDs: Set<CGWindowID>
    }

    /// 枚举路径的 AX 超时(2026-10-27)
    ///
    /// 病例(用户:「现在唤起面板有延迟」):最近 200 次唤起里 5 次 ~600ms,
    /// 全部是 `枚举 530–548ms` —— 正好撞上全局 AX 超时(0.5s):
    /// 某个 App 不响应 AX 时,枚举会一直等满 0.5s,而那一局又没有"陈旧名单"可先上屏 ⇒
    /// 面板就干等这半秒 ✗
    /// ⇒ 枚举这一路把超时压到 **0.15s**(拿不到 AX 时本来就有"不过滤"的降级,不影响正确性),
    ///   并把超过 50ms 的 pid 点名叫出来,下次直接知道是谁在拖 ✓
    /// ⚠️ 用户动作那一侧(`WindowFocuser`)仍用 0.5s,那里超时太短会误伤真实操作 ✗
    static let enumerationTimeout: Float = 0.15
    static var slowCalls: [(pid: pid_t, ms: Double)] = []

    /// 单趟跨进程拉取 `kAXWindowsAttribute`，按需同时计算在屏准入(`Admission`)与最小化窗口集合(`minimizedWIDs`)，
    /// 避免 `includeMinimized` 开启时对同一慢进程重复发起两轮 AX IPC。
    static func inspect(
        ofPID pid: pid_t,
        needAdmission: Bool,
        needMinimized: Bool
    ) -> Inspection {
        guard needAdmission || needMinimized else {
            return Inspection(admission: nil, minimizedWIDs: [])
        }
        // 严禁在后台并发线程对 Glance 自身 PID 发起 AX IPC（2026-12-22 死锁病例）：
        // 同进程 AX 会被 HIServices 短接在后台线程同步访问 AppKit/SwiftUI；自家层 0 窗口仅有设置/权限等真窗，跳过即可 ✓
        guard pid != getpid() else {
            return Inspection(admission: nil, minimizedWIDs: [])
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, enumerationTimeout)
        let t0 = CFAbsoluteTimeGetCurrent()
        defer {
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            if ms > 50 {
                DiagnosticRingBuffer.shared.recordAXSlow(ms: ms)
                let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"
                glog(String(format: "[AX] 慢 %.0fms pid=%d %@", ms, pid, name))
            }
        }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement], !windows.isEmpty else {
            return Inspection(admission: nil, minimizedWIDs: [])
        }

        var policyCandidates: [AXWindowAdmissionPolicy.Candidate] = []
        var rejected: [CGWindowID: String] = [:]
        var minimizedWIDs = Set<CGWindowID>()

        for window in windows {
            var wid: CGWindowID = 0
            guard _AXUIElementGetWindow(window, &wid) == .success, wid != 0 else { continue }

            if needMinimized, bool(window, kAXMinimizedAttribute) == true {
                minimizedWIDs.insert(wid)
            }

            guard needAdmission else { continue }
            // ★ 短路求值(2026-11-20 性能修复):常规窗口(`AXStandardWindow`)占 95%+,
            //   不再无条件拉取 main / title / modal 三次多余跨进程 AX IPC(5 次 → 2 次 IPC,语义完全等价 ✓)。
            let subrole = string(window, kAXSubroleAttribute)
            let standard = subrole == kAXStandardWindowSubrole
            var isMain = false
            var title: String?
            var isModal: Bool?
            var isFullscreen = false
            var dialogWithTitle = false
            if !standard {
                isMain = (bool(window, kAXMainAttribute) ?? false)
                if !isMain, subrole == kAXDialogSubrole {
                    let t = string(window, kAXTitleAttribute) ?? ""
                    title = t
                    if !t.isEmpty {
                        // ⚠️ 2026-09-17 收窄:模态对话框**不进面板**(保留非模态有标题 AXDialog,如 Ghostty)。
                        let modalValue = bool(window, kAXModalAttribute)
                        isModal = modalValue
                        dialogWithTitle = !(modalValue ?? false)
                    }
                }
            }
            let kindOK = standard || isMain || dialogWithTitle
            // ⭐ 判据落在"**有没有关闭按钮**"上(2026-09-17,当日第三次才找对)。
            //   NSAlert 一类的确认框没有关闭按钮,真窗都有;仅在 kindOK 时查,未过类型门直接省掉这次 IPC ✓。
            let hasClose = kindOK ? hasCloseButton(window) : false
            let resolvedTitle: String
            if kindOK && hasClose {
                resolvedTitle = title ?? ""
            } else {
                resolvedTitle = title ?? (string(window, kAXTitleAttribute) ?? "")
                // 仅对潜在纯空壳窗（非标准、非主窗、无标题、无关闭按钮）惰性补查 modal 与 AXFullScreen，
                // 保证常规窗与有标题对话框零额外跨进程 IPC ✓。
                if !standard && !isMain && resolvedTitle.isEmpty && !hasClose {
                    if isModal == nil {
                        isModal = bool(window, kAXModalAttribute)
                    }
                    isFullscreen = bool(window, "AXFullScreen") ?? false
                }
                rejected[wid] = "subrole=\(subrole ?? "-") main=\(isMain) title=\"\(resolvedTitle)\""
            }
            policyCandidates.append(AXWindowAdmissionPolicy.Candidate(
                wid: wid,
                subrole: subrole,
                isMain: isMain,
                isModal: isModal ?? false,
                isFullscreen: isFullscreen,
                title: resolvedTitle,
                hasCloseButton: hasClose
            ))
        }

        let admission: Admission?
        if needAdmission, let resolution = AXWindowAdmissionPolicy.resolve(policyCandidates) {
            admission = Admission(admitted: resolution.admitted, rejected: rejected)
        } else {
            admission = nil
        }
        return Inspection(admission: admission, minimizedWIDs: minimizedWIDs)
    }

    /// nil = AX 没话说,调用方不许过滤
    static func admission(ofPID pid: pid_t) -> Admission? {
        inspect(ofPID: pid, needAdmission: true, needMinimized: false).admission
    }

    /// 返回该进程在 AX 侧明确处于「已最小化（`kAXMinimized == true`）」的窗口 id 集合。
    /// 用来从非在屏 CGWindowList 里精准区分「最小化窗」与「其他 Space 的正常窗」，
    /// 绝不把别 Space 的窗误捞进当前屏。沿用 0.15s 枚举超时保护。
    static func minimizedWindowIDs(ofPID pid: pid_t) -> Set<CGWindowID> {
        inspect(ofPID: pid, needAdmission: false, needMinimized: true).minimizedWIDs
    }

    struct WindowPresence: Sendable {
        /// AX 明确认可的非最小化、非空壳真窗 ID（含原生全屏窗 `AXFullScreen == true`）
        let realWIDs: Set<CGWindowID>
        /// AX 明确处于原生全屏态（`AXFullScreen == true`）的窗口 ID
        let fullscreenWIDs: Set<CGWindowID>
        let ghosts: Set<CGWindowID>
        let minimized: Set<CGWindowID>
        /// 是否存在至少一扇非最小化、非空壳的真窗口
        let hasRealNonMinimizedWindow: Bool
        /// 是否存在处于系统原生全屏态（`AXFullScreen == true`）的窗口
        let hasFullscreenWindow: Bool
    }

    /// 一次性返回某进程在 AX 侧的窗口事实：真窗集合、全屏窗集合、空壳窗、已最小化窗、是否仍有非最小化真窗及是否处于全屏态。
    /// 若未授权或 `kAXWindowsAttribute` 查询失败/超时则返回 `nil`（调用方按保守语义处理）。
    static func windowPresence(ofPID pid: pid_t) -> WindowPresence? {
        guard pid != getpid(), AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, enumerationTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success else {
            return nil
        }
        let axWindows = (value as? [AXUIElement]) ?? []
        var realWIDs = Set<CGWindowID>()
        var fullscreenWIDs = Set<CGWindowID>()
        var ghosts = Set<CGWindowID>()
        var minimized = Set<CGWindowID>()
        var hasRealNonMinimizedWindow = false
        var hasFullscreenWindow = false
        for window in axWindows {
            var wid: CGWindowID = 0
            let hasWID = (_AXUIElementGetWindow(window, &wid) == .success && wid != 0)
            if bool(window, kAXMinimizedAttribute) == true {
                if hasWID { minimized.insert(wid) }
                continue
            }
            if bool(window, "AXFullScreen") == true {
                hasFullscreenWindow = true
                hasRealNonMinimizedWindow = true
                if hasWID {
                    fullscreenWIDs.insert(wid)
                    realWIDs.insert(wid)
                }
                continue
            }
            let subrole = string(window, kAXSubroleAttribute)
            let isMain = bool(window, kAXMainAttribute) ?? false
            let title = string(window, kAXTitleAttribute) ?? ""
            if subrole != kAXStandardWindowSubrole && !isMain && title.isEmpty {
                let hasClose = hasCloseButton(window)
                let isModal = hasClose ? false : (bool(window, kAXModalAttribute) ?? false)
                let candidate = AXWindowAdmissionPolicy.Candidate(
                    wid: wid,
                    subrole: subrole,
                    isMain: isMain,
                    isModal: isModal,
                    isFullscreen: false,
                    title: title,
                    hasCloseButton: hasClose
                )
                if AXWindowAdmissionPolicy.isPureGhostShell(candidate) {
                    if hasWID { ghosts.insert(wid) }
                    continue
                }
            }
            hasRealNonMinimizedWindow = true
            if hasWID { realWIDs.insert(wid) }
        }
        return WindowPresence(
            realWIDs: realWIDs,
            fullscreenWIDs: fullscreenWIDs,
            ghosts: ghosts,
            minimized: minimized,
            hasRealNonMinimizedWindow: hasRealNonMinimizedWindow,
            hasFullscreenWindow: hasFullscreenWindow
        )
    }

    /// 保守判定某进程是否已彻底“0 实窗”（专用于僵尸查看器自动退出，宁漏杀不误杀）：
    /// 1. 需要 AX 授权且 `kAXWindowsAttribute` 查询成功（失败/超时一律返回 false）；
    /// 2. 只要存在任一最小化窗、标准窗、弹窗/Sheet、主窗或有标题窗，即返回 false；
    /// 3. 全 Space `CGWindowList` 若存在未归入已知纯空壳窗（`AXWindowAdmissionPolicy.isPureGhostShell`）的普通图层窗（≥50×50 且可见），亦返回 false。
    static func hasZeroRealWindows(ofPID pid: pid_t) -> Bool {
        guard pid != getpid(), AXIsProcessTrusted() else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, enumerationTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success else {
            return false
        }
        let axWindows = (value as? [AXUIElement]) ?? []
        var ghostWIDs = Set<CGWindowID>()
        for window in axWindows {
            if bool(window, kAXMinimizedAttribute) == true { return false }
            let subrole = string(window, kAXSubroleAttribute)
            let isMain = bool(window, kAXMainAttribute) ?? false
            let title = string(window, kAXTitleAttribute) ?? ""
            let isGhost: Bool
            if subrole != kAXStandardWindowSubrole && !isMain && title.isEmpty {
                let hasClose = hasCloseButton(window)
                let isModal = hasClose ? false : (bool(window, kAXModalAttribute) ?? false)
                let isFullscreen = (hasClose || isModal) ? false : (bool(window, "AXFullScreen") ?? false)
                isGhost = AXWindowAdmissionPolicy.isPureGhostShell(AXWindowAdmissionPolicy.Candidate(
                    wid: 0,
                    subrole: subrole,
                    isMain: isMain,
                    isModal: isModal,
                    isFullscreen: isFullscreen,
                    title: title,
                    hasCloseButton: hasClose
                ))
            } else {
                isGhost = false
            }
            if !isGhost { return false }
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(window, &wid) == .success, wid != 0 {
                ghostWIDs.insert(wid)
            }
        }
        guard let allInfos = CGWindowListCopyWindowInfo([], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for info in allInfos {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid,
                  let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 50, bounds.height >= 50 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            if alpha <= 0.05 { continue }
            if !ghostWIDs.contains(wid) { return false }
        }
        return true
    }

    private static func hasCloseButton(_ element: AXUIElement) -> Bool {
        var closeRef: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &closeRef) == .success
            && closeRef != nil
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return (value as? NSNumber)?.boolValue
    }
}

extension AXWindowList {
    /// **全局 AX 消息超时**(借鉴 AltTab:`AXUIElementSetMessagingTimeout(systemWide, 1)`,
    /// 事件监听那个 app 元素他们另外压到 0.25s)。
    ///
    /// 为什么必须有这一行:AX 调用是跨进程同步 IPC,**默认没有上限** —— 对方进程卡住
    /// (IDE 全量索引、Adobe、Electron 大窗)时,调用方会一直等。而我们的
    /// `WindowFocuser.axWindowElement`(每扇窗一次 `_AXUIElementGetWindow`)、
    /// `minimize/close/zoom` 全在**主线程**上跑 → 表现就是"点了要等一会",严重时整个面板假死。
    ///
    /// 取值:AltTab 是全局 1s / app 元素 0.25s。我们取 **0.5s** —— 因为我们的 AX 调用
    /// 几乎全是"用户动作的当场回应"(主线程),宁可早一点放弃(超时后各调用点都有静默降级),
    /// 也不要 UI 冻住;真需要长跑的枚举本来就在后台线程,不受这条影响。
    static func installGlobalMessagingTimeout() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
    }
}
