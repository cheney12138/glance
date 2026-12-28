import AppKit
import Darwin
import GlanceCore

/// 一扇被枚举出来的窗的最小事实。
struct WindowRecord: Sendable {
    let wid: CGWindowID
    let pid: pid_t
    let ownerName: String
    let title: String
    let bounds: CGRect
    /// 该窗是否处于最小化状态（仅在 `Keys.includeMinimized` 开启时才可能为 true）
    let isMinimized: Bool

    init(wid: CGWindowID, pid: pid_t, ownerName: String, title: String, bounds: CGRect,
         isMinimized: Bool = false) {
        self.wid = wid
        self.pid = pid
        self.ownerName = ownerName
        self.title = title
        self.bounds = bounds
        self.isMinimized = isMinimized
    }

    /// 窗口宽高比(横窗 >1,竖窗 <1)。卡片自适应宽度(T88)与出图高度推导共用这一个口径 ——
    /// 两边各算各的必然漂(截图的高就是按它推的)。
    var aspect: CGFloat { bounds.width / max(bounds.height, 1) }
}

/// 一个 App 与其本屏窗的聚合(CONTEXT.md「本屏窗」)。
/// `bundleID` 给预览卡标题用:终端要 tab 名、编辑器要工程名,两条规则不同(GlanceCore.WindowTitle)
struct AppGroup {
    let pid: pid_t
    let appName: String
    let bundleID: String?
    var windows: [WindowRecord]
}

/// 窗口枚举:只认 CONTEXT.md 三个定义。
///   本屏窗   = 归属屏恰为语境屏(几何交占比最大)且占比 ≥20%
///   不可见窗 = 没 ordered-in 的一律不要(.optionOnScreenOnly 天然排除最小化/⌘H 隐藏)
///   排序     = MRU 证据(ADR-0003)
/// 幽灵窗日志去重用的锁与上次内容(见 `WindowEnumerator.logGhostOnce`)。
/// 文件级:枚举在后台线程跑,碰不到 actor 状态。
private let ghostLogLock = NSLock()
nonisolated(unsafe) private var seenGhostLines: Set<String> = []

/// **善后期退役**(2026-09-19 用户裁定:「窗口关掉了,再次唤醒时没有任何间隔,
/// APP 就应该在这儿」):无窗应用**立即入环**,不设时限。
///
/// 原 T90 的 10s 善后期防的是「⌘Q 后窗已关、进程还在善后 → 无窗分支把它挂回条带尾部诈尸
/// 一次」。退役后这条老病的看门换了分工:
///   · 面板自己 Q → `PanelController.quitPIDs`(先记后杀)+ `verifyQuit` 复核,原样承担;
///   · 外部 ⌘Q → 死亡间隙只有 1~3s 且自愈(下次枚举自然消失),期间若恰逢唤起,
///     环里短暂出现一个无点条目、确认激活无效果 —— 接受。
/// (曾想用 `willTerminateApplicationNotification` 事件替代时间窗 —— AppKit **没有**这个
/// 通知,T90 老注释是对的,此处记档防再犯。)
///
/// **无窗应用的"落屏记忆"快照**(2026-09-19 用户问句:「窗口上次关闭在哪个屏幕,再次唤起
/// 就在哪个屏幕」):App 确认后恢复的窗会回到它自己记住的屏 —— 我们把这份记忆也抄一份:
/// 每次枚举,有可见窗的 App 记下"此刻活在哪块屏"(按 bundleID 持久化,跨重启有效);
/// 它变成无窗后,**只回最后活跃的那块屏**的环,不再全屏撒。
/// (落屏探针实测:开新窗型 App 跟随激活语境,恢复型 App 回记忆屏 —— 两类都与
/// lastScreen 语义吻合。)键 = bundleID(pid 跨 App 重启不稳);屏名跨会话基本稳定。
nonisolated(unsafe) private var lastScreenByBundle: [String: String]? = nil
private let lastScreenLock = NSLock()
private let lastScreenDefaultsKey = "ring.lastScreenByBundle"

/// 读快照(惰性装载一次;坏档当空表,下次写回覆盖)
private func loadLastScreensIfNeeded() {
    lastScreenLock.lock()
    defer { lastScreenLock.unlock() }
    guard lastScreenByBundle == nil else { return }
    let raw = UserDefaults.standard.dictionary(forKey: lastScreenDefaultsKey) as? [String: String]
    lastScreenByBundle = raw ?? [:]
}

/// 记/查快照的统一出入口(调用方持锁由这里管)
private func updateLastScreen(bundleID: String?, screenName: String) {
    guard let bundleID, !bundleID.isEmpty else { return }
    loadLastScreensIfNeeded()
    lastScreenLock.lock()
    defer { lastScreenLock.unlock() }
    guard lastScreenByBundle?[bundleID] != screenName else { return }
    lastScreenByBundle![bundleID] = screenName
    UserDefaults.standard.set(lastScreenByBundle, forKey: lastScreenDefaultsKey)
}

private func lastScreen(ofBundle bundleID: String?) -> String? {
    guard let bundleID, !bundleID.isEmpty else { return nil }
    loadLastScreensIfNeeded()
    lastScreenLock.lock()
    defer { lastScreenLock.unlock() }
    return lastScreenByBundle?[bundleID]
}

/// 单趟极速可见窗口快照：同时携带高层覆盖窗基线与 App Exposé 缩窗信号，
/// 避免 Stage 打开瞬间重复调用 `CGWindowListCopyWindowInfo`。
struct FastVisibleSnapshot {
    let groups: [AppGroup]
    let highLayerWIDs: Set<CGWindowID>
    let shrunkGhostCount: Int
    let alivePIDs: Set<pid_t>
}

@MainActor
enum WindowEnumerator {
    /// `nonisolated`:它被 `ownsByContextScreen`(nonisolated ✓)读 ⇒ 必须显式声明,
    /// 否则 Swift 6 语言模式下是**错误** ✗(现在是警告 ✓)
    nonisolated private static let ownershipThreshold: CGFloat = 0.2

    static func enumerate(owning screen: NSScreen?, includeMinimized: Bool = Keys.includeMinimized) -> [AppGroup] {
        guard let screen else { return [] }
        return orderByMRU(rawGroups(on: screen, includeMinimized: includeMinimized), on: screen)
    }

    /// 极速枚举当前语境屏可见普通窗口（纯 CGWindowList + NSWorkspace，零跨进程 AX IPC，耗时 < 3ms）：
    /// 专供 Stage 四指上滑首帧零阻塞开窗；完整最小化窗口与 AX 精确准入由调用方在后台异步增量补齐。
    static func fastVisibleGroups(owning screen: NSScreen?) -> [AppGroup] {
        fastVisibleSnapshot(owning: screen).groups
    }

    /// 单趟扫描在屏窗口，同步产出本屏可见窗口组、他进程高层常驻窗集合与 App Exposé 缩窗计数。
    static func fastVisibleSnapshot(owning screen: NSScreen?) -> FastVisibleSnapshot {
        guard let screen else {
            return FastVisibleSnapshot(groups: [], highLayerWIDs: [], shrunkGhostCount: 0, alivePIDs: [])
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let infos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else {
            return FastVisibleSnapshot(groups: [], highLayerWIDs: [], shrunkGhostCount: 0, alivePIDs: [])
        }

        let screensSnapshot = NSScreen.screens
        let primaryHeight = primaryScreenHeight(in: screensSnapshot)
        let screenQuartzFrames = screensSnapshot.map { ($0, quartzFrame(of: $0, primaryHeight: primaryHeight)) }
        let runningApps = NSWorkspace.shared.runningApplications
        let appByPID = Dictionary(runningApps.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        let hiddenLowercased = Set(DockAppsProvider.ringBlacklist.map { $0.lowercased() })

        var byPID: [pid_t: AppGroup] = [:]
        var pidOrder: [pid_t] = []
        var highLayerWIDs = Set<CGWindowID>()
        var shrunkGhostCount = 0

        for info in infos {
            guard let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ownPID,
                  let layer = info[kCGWindowLayer as String] as? Int
            else { continue }

            if layer >= 20 {
                highLayerWIDs.insert(wid)
                continue
            }

            guard layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 1, bounds.height > 1
            else { continue }

            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            if alpha <= 0.05 { continue }

            let app = appByPID[pid]
            if bounds.width < 50 || bounds.height < 50 {
                // App Exposé 退出动画期系统会把其他 .regular 应用窗口暂缩到极小尺寸（如 27×6 / 46×10）。
                if app?.activationPolicy == .regular {
                    shrunkGhostCount += 1
                }
                continue
            }

            let owner = info[kCGWindowOwnerName as String] as? String ?? "(未知应用)"
            let bundleID = app?.bundleIdentifier ?? ""
            if app?.activationPolicy == .prohibited
                || Self.promptHostBundleIDs.contains(bundleID)
                || Self.promptHostNames.contains(owner)
                || (app.map { AutomatedAppFilter.isAutomatedApp($0) } ?? false) {
                continue
            }

            if !bundleID.isEmpty, hiddenLowercased.contains(bundleID.lowercased()) {
                continue
            }

            let area = bounds.width * bounds.height
            guard area > 0 else { continue }
            var bestScreen: NSScreen?
            var bestRatio: CGFloat = 0
            for (candidateScreen, candidateFrame) in screenQuartzFrames {
                let rect = bounds.intersection(candidateFrame)
                guard !rect.isNull else { continue }
                let ratio = (rect.width * rect.height) / area
                if ratio > bestRatio { (bestScreen, bestRatio) = (candidateScreen, ratio) }
            }
            guard bestScreen == screen && bestRatio >= ownershipThreshold else { continue }

            let title = (info[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "(无标题)"
            let record = WindowRecord(wid: wid, pid: pid, ownerName: owner, title: title, bounds: bounds)
            if byPID[pid] == nil {
                pidOrder.append(pid)
                byPID[pid] = AppGroup(pid: pid, appName: owner, bundleID: app?.bundleIdentifier, windows: [record])
            } else {
                byPID[pid]!.windows.append(record)
            }
        }

        return FastVisibleSnapshot(
            groups: orderByMRU(pidOrder.compactMap { byPID[$0] }, on: screen),
            highLayerWIDs: highLayerWIDs,
            shrunkGhostCount: shrunkGhostCount,
            alivePIDs: Set(appByPID.keys)
        )
    }

    /// 枚举里**与主线程无关**的那一半:CGWindowList 与 NSWorkspace 都是线程安全的读操作。
    /// 拆出来是为了能在后台跑 —— 这几十毫秒压在事件 tap 的回调里,系统会判回调超时把 tap 停用,
    /// 漏出去的那几颗 ⌘Tab 就是“用着用着变成原生切换器”的现场(实机量到 begin 后主线程被占 ~110ms)。
    /// 剩下的排序证据(`MruEvidence`)是主线程状态,由 `orderByMRU` 在主线程补上。
    nonisolated static func rawGroups(on screen: NSScreen, includeMinimized: Bool = Keys.includeMinimized) -> [AppGroup] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let infos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return [] }

        let screensSnapshot = NSScreen.screens
        let runningApps = NSWorkspace.shared.runningApplications
        let appByPID = Dictionary(runningApps.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        // ★ 切换器黑名单与系统权限提示框宿主**前置到 AX 查询之前**过滤（大小写无关匹配 bundleID）：
        //   病例(2026-12-02 trace 实证):`文枢` 已在 `ring.blacklist`，旧顺序却先串行调 2 遍 AX（各慢 150ms+），
        //   到函数末尾才丢弃，白白把每次 ⌘Tab 拖慢 150–300ms ✗
        let hiddenLowercased = Set(DockAppsProvider.ringBlacklist.map { $0.lowercased() })

        var candidates: [WindowRecord] = []
        var allOnScreenWindowedPIDs: Set<pid_t> = []
        var blacklistedFullscreenDetected = false

        for info in infos {
            guard let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0, // 只收普通 app 窗
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 1, bounds.height > 1
            else { continue }

            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            let owner = info[kCGWindowOwnerName as String] as? String ?? "(未知应用)"
            if alpha <= 0.05 || bounds.width < 50 || bounds.height < 50 {
                Self.logGhostOnce("\(owner) alpha=\(alpha) \(Int(bounds.width))x\(Int(bounds.height))")
                continue
            }

            allOnScreenWindowedPIDs.insert(pid)

            let app = appByPID[pid]
            let bundleID = app?.bundleIdentifier ?? ""
            let byPolicy = app?.activationPolicy == .prohibited
            let byBundle = Self.promptHostBundleIDs.contains(bundleID)
            let byName = Self.promptHostNames.contains(owner)
            let byAutomation = app.map { AutomatedAppFilter.isAutomatedApp($0) } ?? false
            if byPolicy || byBundle || byName || byAutomation {
                let why = byPolicy ? "无 Dock 图标的后台进程(activationPolicy=prohibited)"
                    : byAutomation ? "自动化/无头测试浏览器(Playwright/Puppeteer/WebDriver)"
                    : byBundle ? "系统提示框宿主(点名 bundle)"
                    : "系统提示框宿主(点名进程名)"
                let idText = bundleID.isEmpty ? "无 bundle id" : bundleID
                Self.logGhostOnce("\(owner)[\(idText)]:\(why) —— 不入面板")
                continue
            }

            if !bundleID.isEmpty, hiddenLowercased.contains(bundleID.lowercased()) {
                if Self.coversAnyScreen(bounds, screens: screensSnapshot) {
                    blacklistedFullscreenDetected = true
                }
                continue
            }

            let title = (info[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "(无标题)"
            candidates.append(WindowRecord(wid: wid, pid: pid, ownerName: owner, title: title, bounds: bounds))
        }

        let candidatesByPID = Dictionary(grouping: candidates, by: \.pid)
        var admissionPIDs = Set<pid_t>()
        for (pid, group) in candidatesByPID {
            let needsAX = group.contains { r in
                ownsByContextScreen(r.bounds, contextScreen: screen)
                    || Self.coversAnyScreen(r.bounds, screens: screensSnapshot)
            }
            if needsAX {
                admissionPIDs.insert(pid)
            }
        }

        var offScreenCandidates: [WindowRecord] = []
        var minimizedPIDs = Set<pid_t>()
        if includeMinimized,
           let allInfos = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            let onScreenWIDs = Set(candidates.map(\.wid))
            for info in allInfos {
                guard let wid = info[kCGWindowNumber as String] as? CGWindowID,
                      let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                      let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                      let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict),
                      bounds.width >= 50, bounds.height >= 50
                else { continue }
                let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
                if alpha <= 0.05 { continue }
                let app = appByPID[pid]
                // 仅 .regular 应用存在可最小化到程序坞的主窗口；
                // 病例：Vigil(pid=28840, policy=.accessory) 挂着关闭态 SwiftUI 设置窗，放进 minimizedPIDs 会导致每次 Stage 打开撞上 150–224ms AX 超时。
                guard app?.activationPolicy == .regular else { continue }
                let bundleID = app?.bundleIdentifier ?? ""
                let owner = info[kCGWindowOwnerName as String] as? String ?? "(未知应用)"
                if Self.promptHostBundleIDs.contains(bundleID)
                    || Self.promptHostNames.contains(owner)
                    || (app.map { AutomatedAppFilter.isAutomatedApp($0) } ?? false) {
                    continue
                }
                if !bundleID.isEmpty, hiddenLowercased.contains(bundleID.lowercased()) {
                    continue
                }
                let ownsScreen: Bool
                if ownsByContextScreen(bounds, contextScreen: screen) {
                    ownsScreen = true
                } else if !onScreenWIDs.contains(wid),
                          !screensSnapshot.contains(where: { ownsByContextScreen(bounds, contextScreen: $0) }),
                          let ls = lastScreen(ofBundle: app?.bundleIdentifier),
                          ls == screen.localizedName {
                    ownsScreen = true
                } else {
                    ownsScreen = false
                }
                guard ownsScreen else { continue }
                let title = (info[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "(无标题)"
                offScreenCandidates.append(WindowRecord(wid: wid, pid: pid, ownerName: owner,
                                                        title: title, bounds: bounds, isMinimized: true))
                minimizedPIDs.insert(pid)
            }
        }

        // ★★ 并发单趟 AX 检查（合并 admission + minimizedWIDs）：
        //   每个目标 PID 最多发 1 次 kAXWindowsAttribute，且跨进程并行执行，
        //   将原本串行叠加的 300–609ms 枚举尾延迟压到单进程上限以内。
        let inspectionsByPID = Self.parallelInspect(
            admissionPIDs: admissionPIDs,
            minimizedPIDs: minimizedPIDs
        )

        // 若某 App 在屏上的 CG 候选窗全被 AX 判定为纯空壳窗（admission.admitted 里一个都不命中），
        // 从 allOnScreenWindowedPIDs 移除：.regular 应用会自然落入下方无窗应用循环（点击走 focusWindowlessApp / reopen），
        // 而退回菜单栏的 .accessory 应用（如 YouTu）仍由 `.regular` 守卫排除在切换器外。
        for pid in admissionPIDs {
            guard let admission = inspectionsByPID[pid]?.admission else { continue }
            let hasAdmittedCandidate = candidatesByPID[pid]?.contains(where: { admission.admitted.contains($0.wid) }) ?? false
            if !hasAdmittedCandidate {
                allOnScreenWindowedPIDs.remove(pid)
            }
        }

        for (pid, group) in candidatesByPID where admissionPIDs.contains(pid) {
            guard let admission = inspectionsByPID[pid]?.admission else { continue }
            let dropped = group.filter { !admission.admitted.contains($0.wid) }
            if !dropped.isEmpty {
                Self.logGhostOnce("\(group.first?.ownerName ?? "?"):AX 不认 \(dropped.count)/\(group.count) 扇 — "
                      + dropped.map { "#\($0.wid)\"\($0.title)\"(\(admission.rejected[$0.wid] ?? "?"))" }
                                .joined(separator: ", "))
            }
        }

        // 按 candidates 原始 Z 序过滤，严格保持每个 App 内多窗口的前→后顺序
        var axFiltered: [WindowRecord] = []
        axFiltered.reserveCapacity(candidates.count)
        for r in candidates where admissionPIDs.contains(r.pid) {
            if let admission = inspectionsByPID[r.pid]?.admission {
                if admission.admitted.contains(r.wid) {
                    axFiltered.append(r)
                }
            } else {
                axFiltered.append(r)
            }
        }

        // 归属过滤:只留本屏窗
        let records = axFiltered.filter { ownsByContextScreen($0.bounds, contextScreen: screen) }
        var fullscreenActive = blacklistedFullscreenDetected
        if !fullscreenActive {
            for r in axFiltered where Self.coversAnyScreen(r.bounds, screens: screensSnapshot) {
                fullscreenActive = true
                break
            }
        }

        var byPID: [pid_t: AppGroup] = [:]
        var pidOrder: [pid_t] = []
        for r in records {
            if byPID[r.pid] == nil {
                pidOrder.append(r.pid)
                let app = appByPID[r.pid]
                byPID[r.pid] = AppGroup(pid: r.pid, appName: r.ownerName,
                                        bundleID: app?.bundleIdentifier,
                                        windows: [r])
            } else {
                byPID[r.pid]!.windows.append(r)
            }
        }

        var minimizedPIDsAdded: Set<pid_t> = []
        if includeMinimized, !offScreenCandidates.isEmpty {
            var minimizedOrder: [pid_t] = []
            var groupedMinimized: [pid_t: [WindowRecord]] = [:]
            for c in offScreenCandidates {
                if groupedMinimized[c.pid] == nil { minimizedOrder.append(c.pid) }
                groupedMinimized[c.pid, default: []].append(c)
            }
            for pid in minimizedOrder {
                guard let group = groupedMinimized[pid] else { continue }
                let minIDs = inspectionsByPID[pid]?.minimizedWIDs ?? []
                guard !minIDs.isEmpty else { continue }
                let verified = group.filter { minIDs.contains($0.wid) }
                guard !verified.isEmpty else { continue }
                let app = appByPID[pid]
                if var existing = byPID[pid] {
                    let existingWIDs = Set(existing.windows.map(\.wid))
                    let visiblePart = existing.windows.filter { !minIDs.contains($0.wid) }
                    var minimizedPart = existing.windows
                        .filter { minIDs.contains($0.wid) }
                        .map { WindowRecord(wid: $0.wid, pid: $0.pid, ownerName: $0.ownerName,
                                            title: $0.title, bounds: $0.bounds, isMinimized: true) }
                    minimizedPart.append(contentsOf: verified.filter { !existingWIDs.contains($0.wid) })
                    existing.windows = visiblePart + minimizedPart
                    byPID[pid] = existing
                } else {
                    pidOrder.append(pid)
                    byPID[pid] = AppGroup(pid: pid, appName: verified[0].ownerName,
                                          bundleID: app?.bundleIdentifier,
                                          windows: verified)
                }
                minimizedPIDsAdded.insert(pid)
            }
        }

        // **落屏记忆快照**(见文件头):有可见窗的 App 记下"此刻活在这块屏"。
        // 无窗后它只回这块屏的环(确认恢复的窗本来就会回它记住的屏,两边语义对齐)
        let screenName = screen.localizedName
        for g in byPID.values where !g.windows.isEmpty {
            updateLastScreen(bundleID: g.bundleID, screenName: screenName)
        }

        // 无窗应用(T15,用户拍板):全系统一扇可见窗都没有的已打开 App,
        // 不划分显示器分组,任何语境屏都展示;确认 = 激活该 App。
        // ★ **判定面随全屏状态切换**(2026-09-19,用户划线定案):
        //   · **无全屏**(常态):判定面 = 可见窗 —— 用户关掉某 App 的所有窗,它**立即**
        //     成为无窗应用入环(病例:CatDesk 关窗后不出现;其"关窗"实现为 orderOut,
        //     CGWindowList 全量清单里窗还活着,AX 也查无此窗 —— 系统层面与"被全屏
        //     挡住的窗"无法区分,只能靠全屏状态当判据)。
        //   · **有屏全屏**(fullscreenActive):判定面 = 全量窗清单(ghost 同款过滤)——
        //     被全屏挡住的别屏 App **不许**以无窗条目灌环(铁律:F2/F4,实测 14 → 2 的
        //     缩水与跨屏串场)。代价:全屏期间"关窗式无窗 App"暂时退环,全屏退出即回。
        //   (AX 探针实证:CatDesk 关窗后 AX 窗口数 = 0,但全量 CG 清单里窗仍在 ——
        //    AX 与 CG 在这一对场景里读数相同,分不出意图,故走状态开关。)
        var allWindowedPIDs: Set<pid_t> = []
        if fullscreenActive {
            if let allInfos = CGWindowListCopyWindowInfo([], kCGNullWindowID) as? [[String: Any]] {
                for info in allInfos {
                    guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                          let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                          let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                          let bounds = CGRect(dictionaryRepresentation: boundsDict),
                          bounds.width > 1, bounds.height > 1
                    else { continue }
                    // ★ 幽灵窗启发式必须与上方 candidates **同款**(2026-09-19 回归修复):
                    //   CatDesk 这类 App 关掉真窗后还挂着 alpha=0 的隐形辅助窗 —— 不过滤的话
                    //   它被全量清单算成"有窗",永远进不了无窗应用名单,从环里消失
                    //   (用户实报:关掉 CatDesk 的窗口后它不出现)
                    let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
                    if alpha <= 0.05 || bounds.width < 50 || bounds.height < 50 { continue }
                    allWindowedPIDs.insert(pid)
                }
            }
        } else {
            allWindowedPIDs = allOnScreenWindowedPIDs
        }
        allWindowedPIDs.formUnion(minimizedPIDsAdded)
        // 不划分显示器分组,任何语境屏都展示;确认 = 激活该 App。
        // ★ **立即入环**(2026-09-19 用户裁定):窗全关 = 马上是无窗应用,不设时限 ——
        //   防"⌘Q 诈尸"的分工见文件头(quitPIDs + 外部 ⌘Q 死亡间隙自愈)
        // ★ **只回最后活跃屏**(2026-09-19 用户问句):无窗 App 不再全屏撒 —— 快照里
        //   记着它最后活在哪块屏,就只进那块屏的环;从未有过窗的真·无窗应用(无快照)
        //   照旧任何语境屏都展示。有屏全屏时无窗条目整体退环(F2/F4 铁律,见上)
        let excludedSystemApps: Set<String> = ["com.apple.dock", "com.apple.controlcenter", "com.apple.notificationcenterui"]
        let contextScreenName = screen.localizedName
        let autoQuitZombies = Keys.autoQuitZombies
        let zombieBundles = autoQuitZombies ? Keys.zombieViewerBundleIDs : []
        for app in runningApps {
            guard app.activationPolicy == .regular,
                  app.processIdentifier != ownPID,
                  !allWindowedPIDs.contains(app.processIdentifier),
                  !excludedSystemApps.contains(app.bundleIdentifier ?? ""),
                  !AutomatedAppFilter.isAutomatedApp(app),
                  !app.isTerminated else { continue }
            if fullscreenActive { continue }                       // 全屏屏不收无窗条目(F2/F4)
            if autoQuitZombies, !app.isActive, let bid = app.bundleIdentifier, zombieBundles.contains(bid) {
                continue                                           // 僵尸查看器待后台自动退出期间不再占切换器位置 ✓
            }
            if let ls = lastScreen(ofBundle: app.bundleIdentifier), ls != contextScreenName {
                continue                                           // 有记忆但不是这块屏:不进
            }
            if byPID[app.processIdentifier] == nil {
                pidOrder.append(app.processIdentifier)
            }
            byPID[app.processIdentifier] = AppGroup(
                pid: app.processIdentifier,
                appName: app.localizedName ?? "(未知应用)",
                bundleID: app.bundleIdentifier,
                windows: []
            )
        }

        // **切换器黑名单**(2026-10-28):名单里的 App 即使在运行、有窗,也不进切换器。
        // 放在枚举**总口**:环/托盘/陈旧名单/⌘` 窗口局全走 `rawGroups` ⇒ 一处过滤,处处生效 ✓
        // (bundleID 取不到时按"不在名单"算 —— 名单存的是 bundle id,对不上就不冤枉人 ✓)
        // ★ 2026-12-03: 严格按 WindowServer Z 序（pidOrder）返回，禁用 `Array(byPID.values)` 哈希乱序 ✓
        let orderedGroups = pidOrder.compactMap { byPID[$0] }
        if hiddenLowercased.isEmpty { return orderedGroups }
        return orderedGroups.filter { group in
            guard let bid = group.bundleID else { return true }
            return !hiddenLowercased.contains(bid.lowercased())
        }
    }

    /// 一次性枚举**所有显示器**上的合法窗口(供 `ThumbnailRefresher.sweepAllScreens` 后台保温用)。
    /// 相比按每块屏循环调 `rawGroups(on:)`(双屏跑 2 遍 CGWindowList + AX + runningApplications),
    /// 单趟完成全系统枚举与 AX 过滤,在双屏/多屏下把保温枚举耗时直接减半 ✓。
    nonisolated static func allScreenWindows() -> [WindowRecord] {
        guard let infos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return [] }

        var candidates: [WindowRecord] = []
        for info in infos {
            guard let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 1, bounds.height > 1
            else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            if alpha <= 0.05 || bounds.width < 50 || bounds.height < 50 { continue }
            let title = (info[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "(无标题)"
            let owner = info[kCGWindowOwnerName as String] as? String ?? "(未知应用)"
            candidates.append(WindowRecord(wid: wid, pid: pid, ownerName: owner, title: title, bounds: bounds))
        }

        let screens = NSScreen.screens
        let runningApps = NSWorkspace.shared.runningApplications
        let appByPID = Dictionary(runningApps.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        let hiddenLowercased = Set(DockAppsProvider.ringBlacklist.map { $0.lowercased() })

        var validCandidates: [WindowRecord] = []
        validCandidates.reserveCapacity(candidates.count)
        var targetPIDs = Set<pid_t>()

        for r in candidates {
            let app = appByPID[r.pid]
            let bundleID = app?.bundleIdentifier ?? ""
            if app?.activationPolicy == .prohibited
                || Self.promptHostBundleIDs.contains(bundleID)
                || (app.map { AutomatedAppFilter.isAutomatedApp($0) } ?? false) { continue }
            if !bundleID.isEmpty, hiddenLowercased.contains(bundleID.lowercased()) { continue }
            if Self.promptHostNames.contains(r.ownerName) { continue }
            validCandidates.append(r)
            targetPIDs.insert(r.pid)
        }

        let inspectionsByPID = Self.parallelInspect(admissionPIDs: targetPIDs, minimizedPIDs: [])

        var result: [WindowRecord] = []
        result.reserveCapacity(validCandidates.count)
        for r in validCandidates {
            if let admission = inspectionsByPID[r.pid]?.admission, !admission.admitted.contains(r.wid) {
                continue
            }
            if screens.contains(where: { ownsByContextScreen(r.bounds, contextScreen: $0) }) {
                result.append(r)
            }
        }
        return result
    }

    nonisolated private static func parallelInspect(
        admissionPIDs: Set<pid_t>,
        minimizedPIDs: Set<pid_t>
    ) -> [pid_t: AXWindowList.Inspection] {
        let allPIDs = Array(admissionPIDs.union(minimizedPIDs))
        guard !allPIDs.isEmpty else { return [:] }
        if allPIDs.count == 1 {
            let pid = allPIDs[0]
            let item = AXWindowList.inspect(
                ofPID: pid,
                needAdmission: admissionPIDs.contains(pid),
                needMinimized: minimizedPIDs.contains(pid)
            )
            return [pid: item]
        }

        let count = allPIDs.count
        let buffer = UnsafeMutablePointer<AXWindowList.Inspection?>.allocate(capacity: count)
        buffer.initialize(repeating: nil, count: count)
        defer {
            buffer.deinitialize(count: count)
            buffer.deallocate()
        }

        DispatchQueue.concurrentPerform(iterations: count) { idx in
            let pid = allPIDs[idx]
            buffer[idx] = AXWindowList.inspect(
                ofPID: pid,
                needAdmission: admissionPIDs.contains(pid),
                needMinimized: minimizedPIDs.contains(pid)
            )
        }

        var map: [pid_t: AXWindowList.Inspection] = [:]
        map.reserveCapacity(count)
        for idx in 0..<count {
            if let item = buffer[idx] {
                map[allPIDs[idx]] = item
            }
        }
        return map
    }

    nonisolated private static func coversAnyScreen(_ bounds: CGRect, screens: [NSScreen]) -> Bool {
        screens.contains { s in
            bounds.width >= s.frame.width - 2 && bounds.height >= s.frame.height - 2
                && abs(bounds.midX - s.frame.midX) < 2 && abs(bounds.midY - s.frame.midY) < 2
        }
    }

    /// **已知的系统提示框宿主**。
    ///
    /// 病例(2026-09-15):用户报"要权限时那个系统弹窗也被识别到,没有 app 图标,是一个齿轮状空白"。
    /// 先在主路按 `activationPolicy == .prohibited`(无 Dock 图标)过滤 —— **没挡住** ✗:
    /// 从日志的 `[T6] 落点顺序` 里抓到它的名字是 `universalAccessAuthWarn`(辅助功能警告窗的宿主),
    /// 而这类提示框宿主的激活策略是 `.regular`(实测当前所有 layer0 窗口的归属,清一色 regular)。
    ///
    /// 所以规则是"通用规则 + 点名":通用规则(激活策略)管"没有 Dock 图标的后台进程",
    /// 这里点名管"有 Dock 图标身份、但本质是系统提示框"的那几个。
    /// **这份名单为什么可以存在**:它只收系统提示框宿主(极小),而且名单外的任何闯入者
    /// 会**直接出现在 `[T6] 落点顺序` 那一行里**(App 名一目了然)—— 维护成本几乎为零。
    /// 为什么还需要**按进程名**点名(2026-09-16 追加,用户报"这种权限弹窗还是出现了"):
    /// 录屏许可提示窗的宿主进程叫 `universalAccessAuthWarn`,但它的 `bundleIdentifier` **取不到**
    /// (bundle-less 的 XPC 小进程,按需拉起;提示窗关掉后进程就没了,连 find 都找不到)
    /// ⇒ 上报名单里的 "com.apple.universalAccessAuthWarn" **永远匹配不上**,弹窗照旧混进面板。
    /// 日志实证(它真的进了面板,而且能被操作):
    ///   `[T6] 选中(指针 hover): [10/10] universalAccessAuthWarn(共 1 窗)`
    ///   `[T7] 已聚焦: universalAccessAuthWarn — 录屏`
    /// 所以除 bundle id 之外**再按进程名点名** —— 提示框宿主多为无 bundle 的 XPC 小进程,
    /// 进程名才是可靠标识。名单仍然只收系统提示框宿主,闯入者照样会在 `[T6] 落点顺序` 里现形。
    nonisolated static let promptHostNames: Set<String> = [
        "universalAccessAuthWarn",      // 录屏 / 辅助功能许可提示(本次实证)
        "UserNotificationCenter",       // 通用通知 / 权限提示
        "CoreServicesUIAgent",          // "xxx 想打开…" 之类
        "tccd",                         // TCC 本体(某些系统版本直接由它出窗)
        "ScreenCaptureApprovalUI",      // 录屏许可确认
    ]

    nonisolated static let promptHostBundleIDs: Set<String> = [
        "com.apple.universalAccessAuthWarn",   // 辅助功能警告(本次实测抓到)
        "com.apple.UserNotificationCenter",    // 通用通知 / 权限提示
        "com.apple.CoreServicesUIAgent",       // "xxx 想打开…" 之类
        "com.apple.tccd",                      // TCC 本体(某些系统版本直接由它出窗)
        "com.apple.ScreenCaptureApprovalUI",   // 录屏许可确认
    ]

    /// 幽灵窗日志**同一条只记一次**(2026-09-15):它每局枚举都会重印,而内容几乎永远一样
    /// (CatDesk 的空壳窗、Chrome 的查找条)—— 一天上千行,把真信号淹了。
    /// 只在**内容变化**时打:新出现的幽灵窗仍然一眼可见,重复的不再刷屏。
    /// 被 `nonisolated` 的枚举路径调用(枚举跑后台),所以状态放文件级全局 + 加锁 ——
    /// 挂在 `@MainActor` 的 enum 上是编译不过的,这不是绕路,是它本来就跨线程。
    nonisolated private static func logGhostOnce(_ line: String) {
        ghostLogLock.lock()
        defer { ghostLogLock.unlock() }
        // ⚠️ 原来只跟"上一条"比 —— 而两条幽灵窗日志是**交替**出现的
        // (CatDesk 的空壳窗 / Chrome 的查找条),于是每局都把两条重印一遍 ✗
        // (2026-09-15 实测:一份日志里同两条各出现 7 次)。改成"见过的就不再印"。
        guard !seenGhostLines.contains(line) else { return }
        seenGhostLines.insert(line)
        print("[幽灵窗滤除] \(line)")
    }

    /// 排序(主线程状态,必须在主线程调用)。
    ///
    /// ★★ 2026-09-22 病例(用户实报):「我在内建屏操作完之后, 回来外接屏直接选中默认选中 Chrome 了,
    ///    但我外接屏本来就停留在 Chrome 的。应该是 Chrome 的上一个 —— ghostty」。
    ///    真因:App 集合是**按屏**的(ADR-0008 ✓),排序却用**全局** MRU ✗
    ///    ⇒ 在另一块屏上用过别的 App,这块屏的"上一个"就变了 ✗(落点跳到错误的人身上)。
    ///    口径:**先按"这块屏上最近用过"排**(`ScreenRecency` ✓),
    ///    没有本屏记录的再按全局 MRU 补 ✓ —— 两条都是**证据**,不是重排 ✓。
    ///    ⚠️ 必须保住"**第一格 = 当前 App**"(落点规则靠它 ✓):所以前台 App 显式提前 ✓
    /// 这批 App 里**最靠前**的那个 pid —— 按 `CGWindowList` 的普通窗顺序(前→后 ✓)。
    ///
    /// 为什么不用 `NSWorkspace.frontmostApplication`(2026-09-22 病例):
    ///   面板在场时它可能报的是**我们自己**(面板是 key 窗 ✓),或干脆是 nil ⇒
    ///   "第一格 = 当前 App"这条不变量就会悄悄失效 ✗(用户截图里第一格是别的 App ✗)
    /// 窗口表是我们唯一自己掌握顺序的证据 ✓(排除自己 ✓:面板那扇窗永远在最前 ✗)
    /// **最近被激活**的那个 App(在这些 pid 里) —— 排序与落点都用它当"当前 App"。
    ///
    /// ★★ 2026-10-19 病例(用户实报「之前 app 按使用时间倒序,现在体感不是这样」):
    ///   旧口径 `frontmostPID` 取的是**窗口堆叠序里第一个普通窗** ⇒ 只要有 App 挂着
    ///   **常驻浮窗**(飞象那种聊天浮窗压在最上面),它就会被当成"当前 App"顶到第一格 ✗
    ///   实测日志对得上:
    ///   ```
    ///   [4438974] 落点顺序 [飞象 | Ghostty | Chrome | …]   ← 那一段用户一直在 Ghostty
    ///   [4439037] 已聚焦: Ghostty                        ← 落点 index 1 = Ghostty = 自己 ✗
    ///   ```
    ///   ⇒ 一是**排序**被带歪(飞象排到了最近用过的 Ghostty 前面),
    ///     二是**落点**落到自己身上(按 ⌘Tab 等于没切换)✗
    ///   现在:先问 `MruEvidence`(它记的是**激活通知**序列 = 真·最近用过的 App ✓),
    ///   问不到才退回窗口堆叠序(新 App 刚起来、还没激活过的那种)✓
    static func recentlyActivePID(of pids: Set<pid_t>) -> pid_t? {
        if let pid = MruEvidence.shared.order.first(where: { pids.contains($0) }) { return pid }
        return frontmostPID(of: pids)
    }

    static func frontmostPID(of pids: Set<pid_t>) -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else { return nil }
        let mine = ProcessInfo.processInfo.processIdentifier
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != mine,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let wd = b["Width"], let h = b["Height"], wd > 60, h > 60 else { continue }
            if pids.contains(pid) { return pid }
        }
        return nil
    }

    static func orderByMRU(_ groups: [AppGroup], on screen: NSScreen) -> [AppGroup] {
        var byPID: [pid_t: AppGroup] = [:]
        var pids: [pid_t] = []
        pids.reserveCapacity(groups.count)
        for g in groups where byPID[g.pid] == nil {
            byPID[g.pid] = g
            pids.append(g.pid)
        }
        // 若系统当前前台 App 正在本屏名单里但本次激活尚未在本屏落账（含已有旧排位的延迟开窗/菜单栏应用），
        // 同步补录到本屏首位，避免切走后跌回旧排位或环尾 ✓
        if let active = NSWorkspace.shared.frontmostApplication,
           let activeGroup = byPID[active.processIdentifier],
           ScreenRecency.shared.shouldBackfillFrontmost(pid: activeGroup.pid, bundleID: activeGroup.bundleID, on: screen) {
            ScreenRecency.shared.record(pid: activeGroup.pid, bundleID: activeGroup.bundleID, on: screen)
        }
        func rank(_ pid: pid_t) -> Int? {
            ScreenRecency.shared.rank(of: pid, bundleID: byPID[pid]?.bundleID, on: screen)
        }
        let local = pids.filter { rank($0) != nil }
            .sorted { (rank($0) ?? .max) < (rank($1) ?? .max) }
        let rest = MruEvidence.shared.ordered(pids: pids.filter { rank($0) == nil })
        var ordered = (local + rest).compactMap { byPID[$0] }
        // 前台 App 必须在第一格(原设计:第一眼与原生一致 ✓,落点规则也认这一条 ✓)
        // ⚠️ 2026-10-19:这里必须用 `recentlyActivePID`(激活序列),不能再用窗口堆叠序(见它的病例)
        if let front = recentlyActivePID(of: Set(pids)),
           let i = ordered.firstIndex(where: { $0.pid == front }), i != 0 {
            let g = ordered.remove(at: i)
            ordered.insert(g, at: 0)
        }
        return ordered
    }

    /// 归属判定:与所有屏求几何交集,占比最大的屏是归属屏;必须正好是语境屏且占比达标。
    ///
    /// 坐标系注意:CGWindowList 的 bounds 是 Quartz 坐标(主屏左上原点),
    /// NSScreen.frame 是 AppKit 坐标(主屏左下原点),Y 轴反向。
    /// 交集前必须统一,否则外接屏恒无交集(T4 双屏实机现形)。
    /// `nonisolated`:归属判定要跟着枚举一起下后台(见 `rawGroups`);`NSScreen.screens` 是快照式读取。
    /// 从 private 放开为 internal:落焦要复用同一套「本屏窗」判定,不复制规则。
    nonisolated static func ownsByContextScreen(_ bounds: CGRect, contextScreen: NSScreen) -> Bool {
        let area = bounds.width * bounds.height
        guard area > 0 else { return false }
        let screens = NSScreen.screens
        let primaryHeight = primaryScreenHeight(in: screens)
        var bestScreen: NSScreen?
        var bestRatio: CGFloat = 0
        for s in screens {
            let rect = bounds.intersection(quartzFrame(of: s, primaryHeight: primaryHeight))
            guard !rect.isNull else { continue }
            let ratio = (rect.width * rect.height) / area
            if ratio > bestRatio { (bestScreen, bestRatio) = (s, ratio) }
        }
        return bestScreen == contextScreen && bestRatio >= ownershipThreshold
    }

    /// 取给定屏幕快照的主屏高度（优先 `origin == .zero` 的主屏，兜底首屏）。
    nonisolated static func primaryScreenHeight(in screens: [NSScreen] = NSScreen.screens) -> CGFloat {
        let primary = screens.first(where: { $0.frame.origin == .zero }) ?? screens.first
        return primary?.frame.height ?? 0
    }

    /// NSScreen.visibleFrame(AppKit) → Quartz 坐标（传入同一批屏幕快照的 `primaryHeight` 避免重复取快照）。
    nonisolated static func quartzVisibleFrame(of screen: NSScreen, primaryHeight: CGFloat) -> CGRect {
        let f = screen.visibleFrame
        return CGRect(x: f.origin.x, y: primaryHeight - f.origin.y - f.height, width: f.width, height: f.height)
    }

    /// NSScreen.frame(AppKit) → Quartz 坐标（传入同一批屏幕快照的 `primaryHeight` 避免重复取快照）。
    nonisolated static func quartzFrame(of screen: NSScreen, primaryHeight: CGFloat) -> CGRect {
        let f = screen.frame
        return CGRect(x: f.origin.x, y: primaryHeight - f.origin.y - f.height, width: f.width, height: f.height)
    }

    /// NSScreen.frame(AppKit)→ Quartz 坐标。只需翻转 Y:qy = 主屏高 - y - 高
    /// 屏的**可见区**在 Quartz 全局坐标里（= 避开菜单栏与 Dock 的那块 ✓）。
    ///
    /// 与 `quartzFrame(of:)` 同一套换算（差一个"主屏高度"的翻转 ✓）——
    /// 用它的地方是"撑满屏幕"(ADR-0016):**必须**用可见区 ✗ 用整块屏会把窗口送到菜单栏底下,
    /// 连标题栏都抓不到 ✓
    nonisolated static func quartzVisibleFrame(of screen: NSScreen) -> CGRect {
        quartzVisibleFrame(of: screen, primaryHeight: primaryScreenHeight())
    }

    nonisolated static func quartzFrame(of screen: NSScreen) -> CGRect {
        quartzFrame(of: screen, primaryHeight: primaryScreenHeight())
    }
}

/// 自动化 / 无头测试浏览器识别器（薄壳，规则全在 `GlanceCore.AutomatedAppPolicy`）。
///
/// 先用零成本的 bundleID / bundleURL 快判（`Chrome for Testing`、`ms-playwright` 等 0μs 直接命中），
/// 再通过 `sysctl(KERN_PROCARGS2)` 读取进程 CLI 参数并按 `(pid, bundleID)` 缓存（每进程最多读一次，~20μs，无 XPC）。
enum AutomatedAppFilter {
    private struct CacheEntry {
        let bundleID: String
        let isAutomated: Bool
    }

    private nonisolated static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [pid_t: CacheEntry] = [:]

    nonisolated static func isAutomatedApp(_ app: NSRunningApplication) -> Bool {
        let bid = app.bundleIdentifier ?? ""
        let pid = app.processIdentifier
        if pid > 0 {
            lock.lock()
            if let hit = cache[pid], hit.bundleID == bid {
                lock.unlock()
                return hit.isAutomated
            }
            lock.unlock()
        }

        let path = app.bundleURL?.path
        if AutomatedAppPolicy.isAutomatedBundle(bundleID: bid, bundlePath: path) {
            if pid > 0 {
                lock.lock()
                if cache.count > 256 { cache.removeAll(keepingCapacity: true) }
                cache[pid] = CacheEntry(bundleID: bid, isAutomated: true)
                lock.unlock()
            }
            return true
        }
        guard pid > 0 else { return false }

        let args = processArguments(pid: pid)
        let automated = AutomatedAppPolicy.hasAutomatedArguments(args)
        // 若进程尚在 `exec` 过渡期导致 `args` 为空，不固化缓存，下次再复查
        if !args.isEmpty {
            lock.lock()
            if cache.count > 256 { cache.removeAll(keepingCapacity: true) }
            cache[pid] = CacheEntry(bundleID: bid, isAutomated: automated)
            lock.unlock()
        }
        return automated
    }

    private nonisolated static func processArguments(pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return [] }

        let argc: Int32 = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc > 0 else { return [] }

        var idx = MemoryLayout<Int32>.size
        // 跳过 exec_path 及其后的 NUL 填充
        while idx < size && buf[idx] != 0 { idx += 1 }
        while idx < size && buf[idx] == 0 { idx += 1 }

        var args: [String] = []
        args.reserveCapacity(Int(min(argc, 64)))
        while idx < size && args.count < Int(argc) {
            let start = idx
            while idx < size && buf[idx] != 0 { idx += 1 }
            if idx > start, let str = String(bytes: buf[start..<idx], encoding: .utf8) {
                args.append(str)
            }
            idx += 1
        }
        return args
    }
}
