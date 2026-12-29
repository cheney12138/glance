import AppKit
import GlanceCore   // `ScreenMovePolicy.PlannedFrame` / `reconcileAchievedOrigin` / `hasConverged`（落点与约束判据在领域层 ✓）
import ApplicationServices
import Carbon

// ─────────────────────────────────────────────────────────────────────────────
// ADR-0002 圈禁区:全 App 唯一允许出现私有 API 的文件。
// 圈禁物:_SLPSSetFrontProcessWithOptions / SLPSPostEventRecordTo / _AXUIElementGetWindow
// 规则:其余模块只许调 focus(window:) 这一个公开入口;任何私有问题(符号消失、
// 行为改变、系统版本抽风)只许在这个文件内处理。
// ─────────────────────────────────────────────────────────────────────────────

/// 私有 SLPS 符号(dlsym 动态加载——SkyLight 是私有框架无法进 SDK 链接期;
/// DockDoor 同款路线。符号缺席 = 系统版本抽风,优雅降级,不崩)
private typealias SLPSSetFrontProcessFn = @convention(c) (
    UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32
) -> CGError
private typealias SLPSPostEventFn = @convention(c) (
    UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>
) -> CGError
private typealias CGSMainConnectionIDFn = @convention(c) () -> UInt32
private typealias CGSCopySpacesForWindowsFn = @convention(c) (UInt32, Int32, CFArray) -> Unmanaged<CFArray>?
private typealias CGSGetActiveSpaceFn = @convention(c) (UInt32) -> UInt64
private typealias CGSSpaceGetTypeFn = @convention(c) (UInt32, UInt64) -> Int32

private enum SLPS {
    /// _SLPSSetFrontProcessWithOptions:前置进程 + 只前置指定窗口
    /// (wid 传进去 = 只 raise 这一扇,不会级联拉起同 App 其他窗——本产品存在的理由)
    static let setFrontProcess: SLPSSetFrontProcessFn? = lookup("_SLPSSetFrontProcessWithOptions")
    /// SLPSPostEventRecordTo:向 WindowServer 投递一条合成事件记录
    static let postEventRecord: SLPSPostEventFn? = lookup("SLPSPostEventRecordTo")
    /// 窗口所属 Space 查询（ADR-0002 圈禁区）：用于区分「跨 Space 全屏过渡动画中的真窗（仍挂在某活 Space）」
    /// 与「已销毁或 orderOut: 的窗口（所属 Space 集合为空）」。符号缺席时安全降级返回 nil。
    static let mainConnectionID: CGSMainConnectionIDFn? = lookup("CGSMainConnectionID")
    static let copySpacesForWindows: CGSCopySpacesForWindowsFn? = lookup("CGSCopySpacesForWindows")
    static let activeSpace: CGSGetActiveSpaceFn? = lookup("CGSGetActiveSpace")
    static let spaceGetType: CGSSpaceGetTypeFn? = lookup("CGSSpaceGetType")
    /// `kCGSSpaceFullscreen`
    static let fullscreenSpaceType: Int32 = 4

    private static func lookup<T>(_ name: String, as: T.Type = T.self) -> T? {
        guard let sym = dlsym(dlopen(nil, RTLD_LAZY), name) else { return nil }
        return unsafeBitCast(sym, to: T.self)
    }
}

/// AX 元素 → CGWindowID(单向桥,alt-tab README:没有反向查询,只能枚举比对)
@_silgen_name("_AXUIElementGetWindow") @discardableResult
private func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Carbon 的 GetProcessForPID 被标记 Swift 不可用,但符号真实存在于系统库,
/// @_silgen_name 重新声明绕开可用性标记(alt-tab 走 bridging header 殊途同归)
@_silgen_name("GetProcessForPID")
private func getProcessForPID(_ pid: pid_t, _ psn: UnsafeMutablePointer<ProcessSerialNumber>) -> OSErr

@MainActor
enum WindowFocuser {
    /// SLPSMode.allWindows: 仅在确认系统全屏只有目标这一扇可见窗时与 userGenerated 合用，
    /// 让 WindowServer 在 t=0ms 直接抬升该窗 Z 序，跳过跨进程 AX IPC 排队，且绝不级联拉起多窗 App 的其他窗 ✓
    private static let modeAllWindows: UInt32 = 0x100
    /// SLPSMode.userGenerated:把这次前置标记为用户发起,防止被系统抑制
    private static let modeUserGenerated: UInt32 = 0x200

    /// 降级只警告一次(ADR-0002:首次降级弹一次告警,之后静默)
    private static var degradedWarned = false
    /// 聚焦代号:每次 `focus(window:)` 自增,用于取消过期的延迟核验与重试(绝不抢走用户新切的 App ✓)
    private static var focusEpoch: UInt64 = 0
    /// 专用高优串行切焦队列：把 CGWindowList + SLPS + makeKeyWindow（实测 20–62ms 同步 IPC）
    /// 移出主线程，让主线程在 1ms 内把 `orderOut` 立即刷新给 WindowServer，同时并行零延迟切焦 ✓
    private static let focusQueue = DispatchQueue(label: "com.cheney12138.glance.focus", qos: .userInteractive)
    /// 专用高优串行搬窗队列：把跨屏搬窗的全部 AX 读写卸载出 `@MainActor`，避免卡顿主线程与事件 tap。
    private nonisolated static let moveQueue = DispatchQueue(label: "com.cheney12138.glance.move", qos: .userInteractive)
    private static let focusEpochLock = NSLock()
    private nonisolated(unsafe) static var latestFocusEpoch: UInt64 = 0
    private nonisolated(unsafe) static var latestCompletedRaiseEpoch: UInt64 = 0
    /// 后台 AX raise 独立超时(秒):覆盖全仓 0.5s 全局短超时,避免 Chrome/Electron 收到激活重绘时被 500ms 一刀切超时
    private static let raiseMessagingTimeout: Float = 1.2

    // MARK: - AX 窗口元素缓存（消掉多窗 App 每次点击重扫 kAXWindowsAttribute 的 50~150ms IPC）

    private struct CachedAXWindow {
        let pid: pid_t
        let element: AXUIElement
        let cachedAt: CFAbsoluteTime
    }
    private static let axCacheLock = NSLock()
    private static let axCacheTTL: CFAbsoluteTime = 60
    private static let axCacheLimit = 64
    private nonisolated(unsafe) static var axElementCache: [CGWindowID: CachedAXWindow] = [:]
    private nonisolated(unsafe) static var axPrewarmInFlight: Set<CGWindowID> = []

    /// 判断给定窗口 ID 集合中，是否仍有至少一扇挂在某个活 Space（含当前 Space、其他桌面、原生全屏及过渡/系统 Space）上。
    /// - 跨 Space 全屏进出动画期间，窗口虽暂离当前 Space 的 `.optionOnScreenOnly` 与 `kAXWindowsAttribute`，
    ///   但仍归属其原/目标 Space（返回 `true`）；
    /// - 真正被关闭或 `orderOut:`（如微信 `⌘W`）的窗口会脱离全部 Space（包括 `0xF` 掩码，已在 macOS 26 实测确认严格返回 `[]` / `false`）。
    /// 私有符号若在未来系统版本不可用，安全降级返回 `false`。
    nonisolated static func anyWindowHasLiveSpace(_ wids: Set<CGWindowID>) -> Bool {
        guard !wids.isEmpty,
              let connFn = SLPS.mainConnectionID,
              let spacesFn = SLPS.copySpacesForWindows else { return false }
        let conn = connFn()
        // 0xF = kCGSSpaceIncludesCurrent (0x1) | kCGSSpaceIncludesOthers (0x2) | kCGSSpaceIncludesUser (0x4) | kCGSSpaceIncludesOS (0x8)
        let arr = wids.map { NSNumber(value: $0) } as CFArray
        guard let spaces = spacesFn(conn, 0xF, arr)?.takeRetainedValue() as? [Any] else { return false }
        return !spaces.isEmpty
    }

    /// 判断当前活跃 Space 是否为系统原生全屏 Space（`kCGSSpaceFullscreen == 4`）。
    /// 私有符号若在未来系统版本不可用或返回异常，安全降级返回 `false`。
    nonisolated static func isActiveSpaceFullscreen() -> Bool {
        guard let connFn = SLPS.mainConnectionID,
              let activeSpaceFn = SLPS.activeSpace,
              let spaceTypeFn = SLPS.spaceGetType else { return false }
        let conn = connFn()
        let sid = activeSpaceFn(conn)
        guard sid != 0 else { return false }
        return spaceTypeFn(conn, sid) == SLPS.fullscreenSpaceType
    }

    /// 判断给定窗口 ID 集合中，是否仍有至少一扇位于系统原生全屏 Space（`kCGSSpaceFullscreen == 4`）上。
    /// 仅命中原生全屏 Space，绝不误伤普通桌面 Space 的隐藏辅助窗；私有符号不可用时安全降级返回 `false`。
    nonisolated static func anyWindowOnFullscreenSpace(_ wids: Set<CGWindowID>) -> Bool {
        guard !wids.isEmpty,
              let connFn = SLPS.mainConnectionID,
              let spacesFn = SLPS.copySpacesForWindows,
              let spaceTypeFn = SLPS.spaceGetType else { return false }
        let conn = connFn()
        // 0x7 = kCGSSpaceIncludesCurrent (0x1) | kCGSSpaceIncludesOthers (0x2) | kCGSSpaceIncludesUser (0x4)
        let arr = wids.map { NSNumber(value: $0) } as CFArray
        guard let spaces = spacesFn(conn, 0x7, arr)?.takeRetainedValue() as? [NSNumber] else { return false }
        return spaces.contains { spaceTypeFn(conn, $0.uint64Value) == SLPS.fullscreenSpaceType }
    }

    /// 悬停预热目标窗的 `AXUIElement`（Dock hover / 切选窗时后台提前做完 `kAXWindowsAttribute` 扫描），
    /// 点击瞬间 `raiseWithinApp` 直接发 1 条 `kAXRaiseAction` IPC，跳过整套窗口枚举 ✓
    nonisolated static func prewarmAXElement(pid: pid_t, wid: CGWindowID) {
        guard wid != 0, pid != getpid() else { return }
        if cachedAXElement(pid: pid, wid: wid) != nil { return }
        axCacheLock.lock()
        let inserted = axPrewarmInFlight.insert(wid).inserted
        axCacheLock.unlock()
        guard inserted else { return }
        DispatchQueue.global(qos: .utility).async {
            defer {
                axCacheLock.lock()
                axPrewarmInFlight.remove(wid)
                axCacheLock.unlock()
            }
            _ = axWindowElement(pid: pid, wid: wid, timeout: 0.5)
        }
    }

    nonisolated private static func cachedAXElement(pid: pid_t, wid: CGWindowID) -> AXUIElement? {
        axCacheLock.lock()
        defer { axCacheLock.unlock() }
        guard let entry = axElementCache[wid] else { return nil }
        let now = CFAbsoluteTimeGetCurrent()
        guard entry.pid == pid, now - entry.cachedAt <= axCacheTTL else {
            axElementCache.removeValue(forKey: wid)
            return nil
        }
        return entry.element
    }

    nonisolated private static func storeAXElement(_ element: AXUIElement, pid: pid_t, wid: CGWindowID) {
        axCacheLock.lock()
        defer { axCacheLock.unlock() }
        let now = CFAbsoluteTimeGetCurrent()
        axElementCache[wid] = CachedAXWindow(pid: pid, element: element, cachedAt: now)
        if axElementCache.count > axCacheLimit {
            // 先清过期项，仍超上限则踢最旧的一批
            axElementCache = axElementCache.filter { now - $0.value.cachedAt <= axCacheTTL }
            if axElementCache.count > axCacheLimit {
                let oldest = axElementCache.sorted { $0.value.cachedAt < $1.value.cachedAt }
                for (oldWID, _) in oldest.prefix(axElementCache.count - axCacheLimit) {
                    axElementCache.removeValue(forKey: oldWID)
                }
            }
        }
    }

    nonisolated private static func evictAXElement(wid: CGWindowID) {
        axCacheLock.lock()
        defer { axCacheLock.unlock() }
        axElementCache.removeValue(forKey: wid)
    }

    /// 确认语义的唯一生效动作:聚焦这扇窗,世界其余部分纹丝不动。
    /// 三步(与 alt-tab 收敛同一处实):
    ///   1. _SLPS 前置该窗所在进程 + 该窗
    ///   2. 合成 mouse-down 让它成 key 窗
    ///   3. AX raise 补 App 内 z 序(失败无害,第三步是锦上添花)
    /// 降级:前两步任一异常 → NSRunningApplication.activate(级联拉起,但功能还在)
    /// ★★ 2026-10-08 病例(用户实报「我只要选中了 Glance 之后, 再选中别的 App 也无法唤起了」):
    ///
    /// macOS 14 起激活是**协作式**的:当前活跃的那个 App 不主动让位,别人发来的激活/前置请求
    /// 只会被**压着** ✗(公共 `activate` 降级为"请求"是同一件事的另一面,见 `showWindow` 头注 ✓)。
    /// 用户打开 Glance 设置窗 ⇒ **Glance 变成活跃 App** ⇒ 从此我们再前置任何别的 App:
    ///   · `_SLPSSetFrontProcessWithOptions` 返回 `.success`(私有 API 的"成功谎言"✓)
    ///   · 0.5s 核验也报"已聚焦"(前台确实换了 ✓)
    ///   · 而屏幕上**纹丝不动** ✗(别的 App 的窗口根本没被抬起来 ✓)
    /// ⇒ 处方:动手前置**之前**,只要我们自己正活跃 ⇒ 先把激活**让给目标 App** ✓
    ///   (macOS 14 新增的 `yieldActivation(to:)`,官方给的正是这个场景 ✓)
    private static func yieldActivationIfWeAreActive(pid: pid_t) {
        guard #available(macOS 14.0, *), NSApp.isActive,
              let target = NSRunningApplication(processIdentifier: pid),
              target.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        NSApp.yieldActivation(to: target)   // API 在 NSApplication 上(macOS 14+)✓
        glog("[T7] 让出激活 ⇒ \(target.localizedName ?? "?")(我们自己正活跃)")
    }

    static func focus(window w: WindowRecord) {
        if w.isMinimized {
            let unminimized = unminimize(window: w)
            glog("[T7] 单窗还原最小化: \(w.ownerName) — \(w.title) (\(unminimized ? "已受理" : "未找到 AX 窗"))")
            if unminimized {
                let target = WindowRecord(wid: w.wid, pid: w.pid, ownerName: w.ownerName,
                                          title: w.title, bounds: w.bounds, isMinimized: false)
                focusEpoch &+= 1
                let expectedEpoch = focusEpoch
                focusEpochLock.lock()
                latestFocusEpoch = expectedEpoch
                focusEpochLock.unlock()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                    guard Self.focusEpoch == expectedEpoch else { return }
                    Self.focus(window: target)
                }
                return
            }
        }
        // ★★ 2026-10-08 另一半病例(用户原话里的前半句):「**设置面板还是换不起来**」——
        //   目标是我们**自己的窗**(设置/权限)时,上面那套"让位给对方"用不上(不能让位给自己 ✗),
        //   而 `_SLPSSetFrontProcessWithOptions` 对自家进程也照样是"成功谎言" ✗
        //   ⇒ 自家窗走 **AppKit 公开配方**:`activate(ignoringOtherApps:)` + `makeKeyAndOrderFront`
        //     (与 `GlanceApp.showWindow` 完全同一套 —— 那句注释早写着"LSUIElement 的窗不会自动到前台"✓)
        if w.pid == getpid() {
            focusOwnWindow(w)
            return
        }
        focusEpoch &+= 1
        let epoch = focusEpoch
        focusEpochLock.lock()
        latestFocusEpoch = epoch
        focusEpochLock.unlock()
        let beforePID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let beforeName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"

        yieldActivationIfWeAreActive(pid: w.pid)   // ★ 见上:不让位的话后面全是"成功谎言" ✗
        var psn = ProcessSerialNumber()
        guard getProcessForPID(w.pid, &psn) == noErr else {
            degrade(w, reason: "GetProcessForPID 返回非 noErr")
            return
        }
        guard let setFront = SLPS.setFrontProcess else {
            degrade(w, reason: "私有符号 _SLPSSetFrontProcessWithOptions 不存在(系统版本抽风?)")
            return
        }
        let targetPSN = psn
        let pid = w.pid, wid = w.wid, owner = w.ownerName, title = w.title
        // ★★ 2026-12-15 根治「松手后面板延迟 40–80ms 才消失」：
        //   trace.log 实锤 130 局里 `isSingleVisibleWindowSystemWide` + `setFront` + `makeKeyWindow`
        //   合计在主线程同步阻塞 20–62ms，导致同拍 `orderOut` 迟迟无法随 RunLoop 提交给 WindowServer。
        //   现把纯 C/CG/SkyLight 切焦段卸载到 `.userInteractive` 串行队列与主线程并行推进：
        //   主线程 <1ms 返回 RunLoop 立即隐窗，后台同毫秒零延迟直抬目标窗 ✓
        focusQueue.async {
            focusEpochLock.lock()
            let currentEpoch = latestFocusEpoch
            focusEpochLock.unlock()
            guard epoch == currentEpoch else { return }

            // 隐藏态 App(⌘H)的缓存条目万一被点到,先 unhide 再前置,避免菜单栏换了却不出窗 ✓
            if let app = NSRunningApplication(processIdentifier: pid), app.isHidden {
                app.unhide()
            }
            var mutablePSN = targetPSN
            // ★★ 2026-11-27 三修（361 笔 trace.log 实测证据）：
            //   ① 二修传 `0x100 | 0x200`（0x300）配非零 `w.wid`，在 macOS 26 SkyLight 里仍按单窗 `kCPSUserGenerated`
            //      处理（focus-without-raise）：360 次「单窗SLPS直抬」里凡是后台 `kAXRaiseAction > 60ms`
            //      100% 触发 60ms Z 序未置顶 —— 证明 `0x300 + wid` 并未在 t=0ms 抬窗 ✗；
            //   ② `SLPSMode` 是互斥枚举（0x100 allWindows / 0x200 userGenerated / 0x400 noWindows）：
            //      确认全系统该进程仅有 `w.wid` 这一扇可见窗（零级联拉起风险）时，传 `(wid: 0, mode: 0x100)`
            //      走纯粹的 `allWindows` 直抬路，失败再退回 `(wid: w.wid, mode: 0x200)`；
            //      多窗 / 跨屏多窗 App 严格保持 `(wid: w.wid, mode: 0x200)` 单窗语义，走预缓存 AXUIElement 快路 ✓
            let singleWindowFastPath = isSingleVisibleWindowSystemWide(pid: pid, wid: wid)
            let primaryWid: CGWindowID = singleWindowFastPath ? 0 : wid
            let primaryMode: UInt32 = singleWindowFastPath ? modeAllWindows : modeUserGenerated
            let t0 = CFAbsoluteTimeGetCurrent()
            var frontErr = setFront(&mutablePSN, primaryWid, primaryMode)
            if singleWindowFastPath, frontErr != .success {
                frontErr = setFront(&mutablePSN, wid, modeUserGenerated)
            }
            guard frontErr == .success else {
                let rawErr = frontErr.rawValue
                DispatchQueue.main.async {
                    Self.degrade(w, reason: "_SLPSSetFrontProcessWithOptions err=\(rawErr)")
                }
                return
            }
            let t1 = CFAbsoluteTimeGetCurrent()
            makeKeyWindow(&mutablePSN, wid: wid)
            let t2 = CFAbsoluteTimeGetCurrent()
            // ★★ 2026-09-24:**AX raise 挪到后台**。
            // ★★ 2026-11-25 / 11-27:
            //   ① 后台 raise 独立设 1.2s 超时 + `.userInteractive` 优先级 + `AXUIElement` 缓存快路（命中跳过 kAXWindowsAttribute 扫描）；
            //   ② 失败时若仍在同一聚焦代号,0.12s 后补重试一次；
            //   ③ 0.06s 快检 + 0.18s 兜底核验(`verifyFronted`):应对 macOS 26 偶发“进程已前台且 AX 返回 success 但窗仍被压住”(AltTab #6064) ✓
            DispatchQueue.global(qos: .userInteractive).async {
                let t3 = CFAbsoluteTimeGetCurrent()
                let outcome = raiseWithinApp(pid: pid, wid: wid, timeout: Self.raiseMessagingTimeout)
                focusEpochLock.lock()
                if epoch > latestCompletedRaiseEpoch {
                    latestCompletedRaiseEpoch = epoch
                }
                focusEpochLock.unlock()
                if isTraceEnabled, (CFAbsoluteTimeGetCurrent() - t3) * 1000 >= 20 {
                    glog(String(format: "[T7] AX raise(后台) 用时 %.0fms ok=%@ cache=%@ @%@",
                                (CFAbsoluteTimeGetCurrent() - t3) * 1000,
                                outcome.raised ? "true" : "false",
                                outcome.cacheHit ? "hit" : "miss",
                                owner))
                }
                if !outcome.raised {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        guard epoch == Self.focusEpoch else { return }
                        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                        guard front == pid || front == beforePID else { return }
                        DispatchQueue.global(qos: .userInteractive).async {
                            _ = raiseWithinApp(pid: pid, wid: wid, timeout: Self.raiseMessagingTimeout)
                        }
                    }
                }
            }
            if isTraceEnabled, (t2 - t0) * 1000 >= 20 {
                glog(String(format: "[T7] 切焦段 %.0fms(设前台 %.0f · 补 key %.0f · mode=0x%X) @%@ —— 全程后台不堵隐窗 ✓",
                            (t2 - t0) * 1000, (t1 - t0) * 1000, (t2 - t1) * 1000, primaryMode, owner))
            }
            glog("[T7] 已聚焦\(singleWindowFastPath ? "(单窗SLPS-0x100)" : ""): \(owner) — \(title)")
            DispatchQueue.main.async {
                guard epoch == Self.focusEpoch else { return }
                Self.verifyFronted(w, beforePID: beforePID, beforeName: beforeName, epoch: epoch, singleWindowFastPath: singleWindowFastPath)
            }
        }
    }

    /// 仅抬升单扇窗口至桌面可见层（不递增/依赖 `focusEpoch`，不触发 App 级 `activate(allWindows)`）：
    /// 供多窗布局批量落位时逐窗真实抬升非主槽窗口，避免被后续主槽 `focus(window:)` 互相取消。
    static func raiseOnly(window w: WindowRecord) async {
        if w.pid == getpid() {
            ownWindow(wid: w.wid)?.orderFront(nil)
            return
        }
        var psn = ProcessSerialNumber()
        guard getProcessForPID(w.pid, &psn) == noErr else { return }
        let targetPSN = psn
        let pid = w.pid
        let wid = w.wid
        let setFront = SLPS.setFrontProcess
        let timeout = Self.raiseMessagingTimeout
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            focusQueue.async {
                var mutablePSN = targetPSN
                if let setFront {
                    _ = setFront(&mutablePSN, wid, modeUserGenerated)
                }
                DispatchQueue.global(qos: .userInteractive).async {
                    _ = raiseWithinApp(pid: pid, wid: wid, timeout: timeout)
                    continuation.resume()
                }
            }
        }
    }

    /// ★★ 聚焦**事后核验 + Z 序复核 + 降级补发**(2026-09-25 首建,2026-11-25 补齐 Z 序盲区,2026-11-27 补 60ms 快检)。
    ///
    /// 两条失败模式都要兜住:
    ///   1. 进程根本没前置(`front == beforePID != w.pid`)⇒ SLPS 静默失败 ⇒ 公共 `activate` 补一发;
    ///   2. 进程已前置(`front == w.pid`,MRU 已变第 1 位),但 `CGWindowList` Z 序里这扇窗仍被
    ///      其他进程的普通窗盖着(macOS 26 偶发首轮 raise 落在激活完成前被目标 App 静默吞掉,AltTab #6064)⇒
    ///      60ms 轻量 CG 快检发现即刻重发 SLPS + AX raise;180ms 做最终兜底 ✓
    /// 若期间用户又发了新切换(`epoch != focusEpoch`)或去了第三处(`front != w.pid && front != beforePID`)⇒ 绝不抢 ✓
    nonisolated private static func isInitialRaiseCompleted(epoch: UInt64) -> Bool {
        focusEpochLock.lock()
        let done = latestCompletedRaiseEpoch >= epoch
        focusEpochLock.unlock()
        return done
    }

    private static func recoverOccludedWindowZOrder(
        _ w: WindowRecord,
        singleWindowFastPath: Bool
    ) {
        guard isWindowOccludedOnScreen(wid: w.wid, pid: w.pid, bounds: w.bounds) else { return }
        DiagnosticRingBuffer.shared.recordSLPSVerifyFallback()
        glog("[T7] ⚠️ 窗口 Z 序核验未置顶(wid=\(w.wid)) ⇒ 进程已前台但窗被压住,补发 \(singleWindowFastPath ? "单窗全量" : "单窗隔离") SLPS + activate + AX raise @\(w.ownerName)")
        var psn = ProcessSerialNumber()
        if getProcessForPID(w.pid, &psn) == noErr {
            if let setFront = SLPS.setFrontProcess {
                if singleWindowFastPath {
                    if setFront(&psn, 0, modeAllWindows) != .success {
                        _ = setFront(&psn, w.wid, modeUserGenerated)
                    }
                } else {
                    // ★★ 2026-12-26 病例：多窗 App（如访达 6 窗）若首轮 AX raise 耗时略超 180ms（实测 192ms），
                    //   严禁在兜底里误发 modeAllWindows / .activateAllWindows，否则会把同 App 所有后台窗一锅端拉到前台 ✗
                    _ = setFront(&psn, w.wid, modeUserGenerated)
                }
            }
            makeKeyWindow(&psn, wid: w.wid)
        }
        if let app = NSRunningApplication(processIdentifier: w.pid) {
            if app.isHidden { app.unhide() }
            app.activate(options: singleWindowFastPath ? .activateAllWindows : [])
        }
        let pid = w.pid, wid = w.wid
        DispatchQueue.global(qos: .userInteractive).async {
            _ = raiseWithinApp(pid: pid, wid: wid, timeout: Self.raiseMessagingTimeout)
        }
    }

    private static func verifyFronted(
        _ w: WindowRecord,
        beforePID: pid_t?,
        beforeName: String,
        epoch: UInt64,
        singleWindowFastPath: Bool
    ) {
        // 60ms 快检：仅在进程已前置且窗口仍被别进程普通窗压住时补发一次 raise（已置顶 = 0 副作用、~0.4ms CG 查询）；
        // 多窗 App 首轮 AX raise 仍在途中时不在 60ms 叠发，避免往目标 App 单线程 AX 队列堆重复扫描。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            guard epoch == Self.focusEpoch else { return }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == w.pid else { return }
            guard singleWindowFastPath || isInitialRaiseCompleted(epoch: epoch) else { return }
            guard isWindowOccludedOnScreen(wid: w.wid, pid: w.pid, bounds: w.bounds) else { return }
            if isTraceEnabled {
                glog("[T7] ⚡ 60ms Z 序快检未置顶(wid=\(w.wid)) ⇒ 补发 SLPS + AX raise @\(w.ownerName)")
            }
            var psn = ProcessSerialNumber()
            if getProcessForPID(w.pid, &psn) == noErr, let setFront = SLPS.setFrontProcess {
                if singleWindowFastPath {
                    if setFront(&psn, 0, modeAllWindows) != .success {
                        _ = setFront(&psn, w.wid, modeUserGenerated)
                    }
                } else {
                    _ = setFront(&psn, w.wid, modeUserGenerated)
                }
            }
            let pid = w.pid, wid = w.wid
            DispatchQueue.global(qos: .userInteractive).async {
                _ = raiseWithinApp(pid: pid, wid: wid, timeout: Self.raiseMessagingTimeout)
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            guard epoch == Self.focusEpoch else { return }
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier

            if front != w.pid {
                guard let beforePID, front == beforePID else { return }    // 用户去了第三处 ⇒ 不抢
                DiagnosticRingBuffer.shared.recordSLPSVerifyFallback()
                glog("[T7] ⚠️ 聚焦核验:0.18s 后仍是 \(beforeName) 在前台 ⇒ "
                     + "SLPS 成功是谎言,降级 activate 补一发 @\(w.ownerName)")
                if let app = NSRunningApplication(processIdentifier: w.pid) {
                    if app.isHidden { app.unhide() }
                    app.activate(options: [])
                }
                let pid = w.pid, wid = w.wid
                DispatchQueue.global(qos: .userInteractive).async {
                    _ = raiseWithinApp(pid: pid, wid: wid, timeout: Self.raiseMessagingTimeout)
                }
                return
            }

            // 进程已是目标(MRU 已更新)⇒ 再核验一遍窗口 Z 序,防止"菜单栏变了、窗口还埋在下面"
            // 多窗 App 首轮 AX raise 仍在途中时（如冷窗 190ms），顺延 0.18s 再复核，不打断首轮抬窗
            if !singleWindowFastPath && !isInitialRaiseCompleted(epoch: epoch) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    guard epoch == Self.focusEpoch else { return }
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == w.pid else { return }
                    Self.recoverOccludedWindowZOrder(w, singleWindowFastPath: singleWindowFastPath)
                }
                return
            }
            Self.recoverOccludedWindowZOrder(w, singleWindowFastPath: singleWindowFastPath)
        }
    }

    /// 纯 CG 快速检查（~0.4ms）：目标进程全系统（含跨 Space）可见普通窗是否严格仅有 `wid` 这一扇。
    /// 仅在正向确认 `matchedCount == 1 && seenTarget` 时允许走 `modeAllWindows`（0x100）0ms 直抬，
    /// 跳过极小/零透明及脱离全部活 Space 的非真实窗；跨 Space 多窗、隐藏态或无法确认时一律返回 false，
    /// 绝不破坏“不级联拉起其他窗”的核心定位 ✓
    nonisolated private static func isSingleVisibleWindowSystemWide(pid: pid_t, wid: CGWindowID) -> Bool {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return false }

        let canProbeSpaces = SLPS.mainConnectionID != nil && SLPS.copySpacesForWindows != nil
        var matchedCount = 0
        var seenTarget = false
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == pid,
                  let num = info[kCGWindowNumber as String] as? Int,
                  let b = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: b),
                  rect.width > 60, rect.height > 60 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            guard alpha > 0.05 else { continue }
            let currentWID = CGWindowID(num)
            let isOnscreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
            // 仅排除不在任何活 Space 的已销毁/orderOut 幽灵窗；
            // 跨 Space 真实窗（含全屏 Space 与常规桌面）仍挂在活 Space 上，必须计入。
            if !isOnscreen && currentWID != wid && canProbeSpaces && !anyWindowHasLiveSpace([currentWID]) {
                continue
            }
            matchedCount += 1
            if currentWID == wid {
                guard isOnscreen else { return false }
                seenTarget = true
            }
            if matchedCount > 1 {
                return false
            }
        }
        return matchedCount == 1 && seenTarget
    }

    /// 只读 Z 序核验:在 `CGWindowList` 从前到后的普通层窗口里,目标窗 `wid` 是否被其他进程的
    /// 普通窗口明显遮挡(或根本不在在屏列表里)。纯 CoreGraphics 毫秒级查询,不碰 AX ✓
    nonisolated private static func isWindowOccludedOnScreen(
        wid: CGWindowID,
        pid: pid_t,
        bounds targetBounds: CGRect
    ) -> Bool {
        let targetArea = targetBounds.width * targetBounds.height
        guard targetArea > 0,
              let list = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
              ) as? [[String: Any]] else { return false }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID != ownPID,
                  let num = info[kCGWindowNumber as String] as? Int else { continue }
            let currentWID = CGWindowID(num)
            if currentWID == wid {
                // 在遇到它之前没碰见任何盖住它的别进程普通窗 ⇒ 已在最前 ✓
                return false
            }
            if ownerPID == pid { continue }
            guard let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0.01,
                  let b = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: b),
                  rect.width > 60, rect.height > 60 else { continue }
            let inter = rect.intersection(targetBounds)
            if !inter.isNull, !inter.isEmpty,
               (inter.width * inter.height) / targetArea >= 0.25 {
                return true
            }
        }
        // 在屏列表里未找到它：若目标窗仍挂在原生全屏 Space 上，或活跃 Space 处于全屏过渡期且窗口仍在活 Space 上，
        // 谨慎视作跨 Space 动画暂离，不再误判为被遮挡去反复补发 activate。
        if anyWindowOnFullscreenSpace([wid]) || (isActiveSpaceFullscreen() && anyWindowHasLiveSpace([wid])) {
            return false
        }
        // 其余情况(可能被隐藏或最小化没还出来)⇒ 视为未置顶
        return true
    }

    // MARK: - 私有区(以下不许被外部调用,也不许离开这个文件)

    /// macOS 14 之后公共 API 无法跨进程设 key 窗。向 WindowServer 投递配对的合成 mouse-down + mouse-up，
    /// 全局坐标（0x10）与窗内坐标（0x20）均落在内容区之外的 (300000, 300000)——对齐 AltTab WindowFocusEventSpecs：
    /// 成对 down/up 避免 Chromium/Electron/SDL 停留在悬空 mouse-down 状态，且离内容区落点永不误触任何控件 ✓
    nonisolated private static func makeKeyWindow(_ psn: inout ProcessSerialNumber, wid: CGWindowID) {
        guard let postEvent = SLPS.postEventRecord else { return }
        var mutableWid = wid
        var point = CGPoint(x: 300_000, y: 300_000)
        var bytes = [UInt8](repeating: 0, count: 0x100)
        bytes[0x04] = 0xF8 // 记录自身声明长度（0x100 缓冲区给 macOS 14.7.4+ 留安全零填充）
        bytes[0x3A] = 0x10 // 未文档化标志(yabai/Hammerspoon/AltTab 同值)
        memcpy(&bytes[0x10], &point, MemoryLayout<CGPoint>.size)
        memcpy(&bytes[0x20], &point, MemoryLayout<CGPoint>.size)
        memcpy(&bytes[0x3C], &mutableWid, MemoryLayout<CGWindowID>.size)
        bytes[0x08] = 0x01 // kCGEventLeftMouseDown
        _ = postEvent(&psn, &bytes)
        bytes[0x08] = 0x02 // kCGEventLeftMouseUp（配对闭合，防止目标 App 挂起 pending focus click）
        _ = postEvent(&psn, &bytes)
    }

    private static func ownWindow(wid: CGWindowID) -> NSWindow? {
        NSApp.windows.first { $0.windowNumber == Int(wid) }
    }

    /// 仅允许对 Glance 自家常规标准窗（设置 / 速查 / 引导）执行聚焦查询与跨屏搬运，
    /// 严禁误碰浮层面板（`GlancePanel` / `DockFloatingPanel` / `NSPopover` 均属 `NSPanel` 或非 `.normal` 层）。
    private static func isMovableOwnWindow(_ win: NSWindow) -> Bool {
        !(win is NSPanel)
            && win.windowNumber > 0
            && win.isVisible
            && !win.isMiniaturized
            && win.level == .normal
            && win.frame.width > 1
            && win.frame.height > 1
    }

    private static var primaryScreenHeight: CGFloat? {
        let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
        return primary?.frame.height
    }

    /// 聚焦**自家的窗**(设置/权限)—— 公开配方,不用私有 SLPS ✓
    private static func focusOwnWindow(_ w: WindowRecord) {
        NSApp.activate(ignoringOtherApps: true)
        if let target = ownWindow(wid: w.wid) {
            target.makeKeyAndOrderFront(nil)
            target.orderFrontRegardless()
        } else {
            glog("[T7] ⚠️ 自家的窗没找到(windowNumber=\(w.wid))⇒ 只激活了 App")
        }
        glog("[T7] 已聚焦(自家窗): \(w.ownerName) — \(w.title)")
    }

    /// AX raise:在 App 自己的窗口栈里把它顶到最上。优先走预缓存的 `AXUIElement`（1 次 IPC），
    /// 未命中或失效时自动淘汰并退回全量枚举，返回是否成功及是否命中缓存供诊断与重试。
    @discardableResult
    nonisolated private static func raiseWithinApp(
        pid: pid_t,
        wid: CGWindowID,
        timeout: Float? = nil
    ) -> (raised: Bool, cacheHit: Bool) {
        guard pid != getpid() else { return (false, false) }
        if let cached = cachedAXElement(pid: pid, wid: wid) {
            if let timeout {
                AXUIElementSetMessagingTimeout(cached, timeout)
            }
            defer {
                if timeout != nil {
                    AXUIElementSetMessagingTimeout(cached, 0)
                }
            }
            if AXUIElementPerformAction(cached, kAXRaiseAction as CFString) == .success {
                _ = AXUIElementSetAttributeValue(cached, kAXMainAttribute as CFString, kCFBooleanTrue)
                return (true, true)
            }
            // 缓存元素已失效（窗口重建/关闭）⇒ 淘汰并走慢路重找
            evictAXElement(wid: wid)
        }
        guard let element = axWindowElement(pid: pid, wid: wid, timeout: timeout) else {
            if isTraceEnabled { glog("[T7] ⚠️ AX raise 没找到窗口元素(wid=\(wid))⇒ 这一发没抬起来") }
            return (false, false)
        }
        if let timeout {
            AXUIElementSetMessagingTimeout(element, timeout)
        }
        defer {
            if timeout != nil {
                AXUIElementSetMessagingTimeout(element, 0)
            }
        }
        let err = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        if err != .success {
            evictAXElement(wid: wid)
            if isTraceEnabled { glog("[T7] ⚠️ AX raise 失败 err=\(err.rawValue) wid=\(wid)") }
            return (false, false)
        }
        _ = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
        return (true, false)
    }

    /// wid → AX 元素(唯一正统桥:枚举该 App 所有窗逐个比对,alt-tab 同法)
    nonisolated private static func axWindowElement(pid: pid_t, wid: CGWindowID, timeout: Float? = nil) -> AXUIElement? {
        guard pid != getpid() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        if let timeout {
            AXUIElementSetMessagingTimeout(app, timeout)
        }
        // ⚠️⚠️ 2026-09-24 **不要**在这里加短超时限制(踩过):
        //   我一度给它压了 80ms(为了"切换不等 AX")—— 但实测 AX raise 本身就要 **42–92ms**
        //   (忙的 App 更久)⇒ 80ms 正好把它们压超时 ⇒ `axWindowElement` 返回 nil
        //   ⇒ **raise 静默失败** ⇒ 用户看到的是「点击 App 唤不起来,而且个别 App 才这样」✗✗
        //   而"切换不等 AX"这件事**已经由后台分发解决了**(见 focus 里那段 ✓)⇒ 后台路径允许传 1.2s 覆写全局 0.5s ✓
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let elements = value as? [AXUIElement] else { return nil }
        for element in elements {
            var elementWid: CGWindowID = 0
            if _AXUIElementGetWindow(element, &elementWid) == .success, elementWid == wid {
                storeAXElement(element, pid: pid, wid: wid)
                return element
            }
        }
        return nil
    }

    // MARK: - T12 破坏性键盘操作(Q/W/M,公共 AX/NSRunningApplication,动作仍收口于此)

    /// W:关闭窗口——按它的关闭按钮(等价用户点红灯,尊重 App 的"是否保存"询问)。
    /// 后台 `.userInteractive` 队列执行，优先命中预缓存的 `AXUIElement`（跳过 `kAXWindowsAttribute` 扫描），
    /// 缓存失效时自动淘汰并退回枚举重找，避免主线程被目标 App 的 3 次同步 AX IPC 阻塞 ✓
    static func close(window w: WindowRecord) {
        let pid = w.pid
        let wid = w.wid
        let owner = w.ownerName
        // ★★ 2026-12-22 主线程永久死锁病例：
        //   在面板中对「Glance 设置」按 ⌘W 时，后台队列对自身 PID 调 `AXUIElementPerformAction(kAXPressAction)`，
        //   HIServices 将同进程 AX 短接在后台线程同步执行 `NSButton.performClick:` → `NSWindow.performClose:`，
        //   触发 SwiftUI 后台改图并抛出 `NSInternalInconsistencyException: nextEventMatchingMask should only be called from the Main Thread!`，
        //   异常被 HIServices 吞掉导致 SwiftUI `_MovableLockLock` 永久未解锁，主线程下一帧立即永久死锁。
        //   自家窗口改为下一拍在 `@MainActor` 原生关闭（且跳过 `performClick:` 80ms 嵌套事件循环），零自调用 AX IPC ✓
        if pid == ProcessInfo.processInfo.processIdentifier {
            let title = w.title
            DispatchQueue.main.async {
                guard let win = ownWindow(wid: wid) else { return }
                if win.delegate?.windowShouldClose?(win) ?? true {
                    win.close()
                }
                glog("[T12] 关闭自家窗口(主线程原生): \(title)")
            }
            return
        }
        DispatchQueue.global(qos: .userInteractive).async {
            let t0 = CFAbsoluteTimeGetCurrent()
            let outcome = closeWithinApp(pid: pid, wid: wid)
            if isTraceEnabled, (CFAbsoluteTimeGetCurrent() - t0) * 1000 >= 20 {
                glog(String(format: "[T12] AX close(后台) 用时 %.0fms ok=%@ cache=%@ @%@",
                            (CFAbsoluteTimeGetCurrent() - t0) * 1000,
                            outcome.closed ? "true" : "false",
                            outcome.cacheHit ? "hit" : "miss",
                            owner))
            }
        }
    }

    nonisolated private static func closeWithinApp(pid: pid_t, wid: CGWindowID) -> (closed: Bool, cacheHit: Bool) {
        func pressClose(on element: AXUIElement) -> Bool {
            var button: AnyObject?
            guard AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &button) == .success,
                  let closeButton = button as! AXUIElement? else { return false }
            return AXUIElementPerformAction(closeButton, kAXPressAction as CFString) == .success
        }

        if let cached = cachedAXElement(pid: pid, wid: wid) {
            if pressClose(on: cached) {
                evictAXElement(wid: wid)
                return (true, true)
            }
            evictAXElement(wid: wid)
        }
        guard let element = axWindowElement(pid: pid, wid: wid) else {
            return (false, false)
        }
        let ok = pressClose(on: element)
        evictAXElement(wid: wid)
        return (ok, false)
    }

    /// M:最小化窗口(进 Dock;被收走的窗按 CONTEXT.md 归"不可见窗",下次枚举自动消失)
    /// 最小化一扇窗。**返回值 = 系统受理了没有** ✓
    ///
    /// ⚠️ 这是个**同步的跨进程调用**:它会等到目标 App 真的把窗缩下去才返回 ✓
    /// (用户 2026-09-22 观察到的"遗照灰渲染有点延迟",问的正是「是在确认窗口真的缩小了吗」✓ ——
    ///  **是**,原来就是它:调用方把"记下已收纳"写在它**后面** ✗ ⇒ 图只能等 App 缩完才变灰 ✗)
    /// ⇒ 所以调用方要**先记后做**(与 `purgedWIDs`/`quitPIDs` 同一套 ✓),这里把结果交出去供回滚 ✓
    @discardableResult
    static func minimize(window w: WindowRecord) -> Bool {
        if w.pid == ProcessInfo.processInfo.processIdentifier {
            guard let win = ownWindow(wid: w.wid) else { return false }
            win.miniaturize(nil)
            return true
        }
        guard let element = axWindowElement(pid: w.pid, wid: w.wid) else { return false }
        return AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, true as CFBoolean) == .success
    }

    /// 单窗取消最小化：只把目标这一扇窗的 `kAXMinimized` 设为 `false`，绝不级联拉起同 App 其他最小化窗。
    @discardableResult
    static func unminimize(window w: WindowRecord) -> Bool {
        if w.pid == ProcessInfo.processInfo.processIdentifier {
            guard let win = ownWindow(wid: w.wid) else { return false }
            win.deminiaturize(nil)
            return true
        }
        guard let element = axWindowElement(pid: w.pid, wid: w.wid) else { return false }
        return AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, false as CFBoolean) == .success
    }

    /// 批量最小化：自家窗回到 `@MainActor` 执行 `miniaturize(nil)`；外部窗按 PID 并发派发至后台队列，
    /// 每个 PID 优先查缓存，未命中时单趟扫描一次 `kAXWindowsAttribute` 并逐个写入，
    /// 避免单个卡顿 App 阻塞主线程或其他 App。返回实际受理成功的 `CGWindowID` 集合。
    static func minimizeBatch(_ windows: [WindowRecord]) async -> Set<CGWindowID> {
        await setMinimizedBatch(windows, minimized: true)
    }

    /// 批量取消最小化（语义与并发隔离同 `minimizeBatch`）。返回实际受理成功的 `CGWindowID` 集合。
    static func unminimizeBatch(_ windows: [WindowRecord]) async -> Set<CGWindowID> {
        await setMinimizedBatch(windows, minimized: false)
    }

    private static func setMinimizedBatch(_ windows: [WindowRecord], minimized: Bool) async -> Set<CGWindowID> {
        guard !windows.isEmpty else { return [] }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var succeeded = Set<CGWindowID>()
        var ownWIDs: [CGWindowID] = []
        var seenOwn = Set<CGWindowID>()
        var externalByPID: [pid_t: [CGWindowID]] = [:]
        var seenExternal = Set<CGWindowID>()

        for w in windows {
            if w.pid == ownPID {
                if seenOwn.insert(w.wid).inserted {
                    ownWIDs.append(w.wid)
                }
            } else if seenExternal.insert(w.wid).inserted {
                externalByPID[w.pid, default: []].append(w.wid)
            }
        }

        if !ownWIDs.isEmpty {
            let ownSucceeded = await MainActor.run {
                var hits = Set<CGWindowID>()
                for wid in ownWIDs {
                    guard let win = ownWindow(wid: wid) else { continue }
                    if minimized {
                        win.miniaturize(nil)
                    } else {
                        win.deminiaturize(nil)
                    }
                    hits.insert(wid)
                }
                return hits
            }
            succeeded.formUnion(ownSucceeded)
        }

        guard !externalByPID.isEmpty else { return succeeded }

        await withTaskGroup(of: Set<CGWindowID>.self) { group in
            for (pid, wids) in externalByPID {
                group.addTask {
                    await runMinimizedBatchForPID(pid: pid, wids: wids, minimized: minimized)
                }
            }
            for await batchOK in group {
                succeeded.formUnion(batchOK)
            }
        }

        return succeeded
    }

    private nonisolated static func runMinimizedBatchForPID(
        pid: pid_t,
        wids: [CGWindowID],
        minimized: Bool
    ) async -> Set<CGWindowID> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = setMinimizedBatchForPID(pid: pid, wids: wids, minimized: minimized)
                continuation.resume(returning: ok)
            }
        }
    }

    private nonisolated static func setMinimizedBatchForPID(
        pid: pid_t,
        wids: [CGWindowID],
        minimized: Bool
    ) -> Set<CGWindowID> {
        let targetValue: CFBoolean = minimized ? kCFBooleanTrue : kCFBooleanFalse
        var succeeded = Set<CGWindowID>()
        var scanTargets = Set<CGWindowID>()

        for wid in wids {
            if let cached = cachedAXElement(pid: pid, wid: wid) {
                if AXUIElementSetAttributeValue(cached, kAXMinimizedAttribute as CFString, targetValue) == .success {
                    succeeded.insert(wid)
                } else {
                    evictAXElement(wid: wid)
                    scanTargets.insert(wid)
                }
            } else {
                scanTargets.insert(wid)
            }
        }

        if !scanTargets.isEmpty {
            let appEl = AXUIElementCreateApplication(pid)
            var windowsRef: CFTypeRef?
            var scanned: [CGWindowID: AXUIElement] = [:]
            if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let elements = windowsRef as? [AXUIElement] {
                for element in elements {
                    var elementWid: CGWindowID = 0
                    if _AXUIElementGetWindow(element, &elementWid) == .success, elementWid != 0 {
                        storeAXElement(element, pid: pid, wid: elementWid)
                        if scanTargets.contains(elementWid) {
                            scanned[elementWid] = element
                        }
                    }
                }
            }
            for wid in wids where scanTargets.contains(wid) {
                guard let element = scanned[wid] else { continue }
                if AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, targetValue) == .success {
                    succeeded.insert(wid)
                }
            }
        }

        return succeeded
    }

    /// 缩放(绿灯):按它的 zoom 按钮——绿灯是"缩放"不是"全屏",
    /// App 自己决定 content-fit;动作收口与红绿灯语义对齐(预览卡 T14)
    /// F:选中窗进出全屏(AltTab `toggleFullscreenWindowShortcut`,默认 F)。
    ///
    /// 与 Z(zoom,绿灯那颗"铺满")**不是一回事**:全屏会进出**独立的 Space** ——
    /// 所以调用方要重枚举(窗可能整扇离开当前语境屏),面板位置也得跟着重算。
    /// AX 没有公开常量,属性名是字符串 `AXFullScreen`(AltTab 同写法)。
    /// 不支持全屏的窗(某些面板/工具窗)读属性就失败 —— 静默返回,不做任何提示。
    static func toggleFullscreen(window w: WindowRecord) {
        if w.pid == ProcessInfo.processInfo.processIdentifier {
            guard let win = ownWindow(wid: w.wid),
                  win.collectionBehavior.contains(.fullScreenPrimary) || win.styleMask.contains(.fullScreen) else {
                return
            }
            win.toggleFullScreen(nil)
            return
        }
        guard let element = axWindowElement(pid: w.pid, wid: w.wid) else { return }
        var current: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXFullScreen" as CFString, &current) == .success else {
            print("[T29] 这扇窗不支持全屏,忽略")
            return
        }
        let isFullscreen = (current as? Bool) ?? false
        AXUIElementSetAttributeValue(element, "AXFullScreen" as CFString,
                                     (!isFullscreen) as CFBoolean)
    }

    /// 查询指定窗口是否处于 macOS 原生全屏（独立 Space）状态；属性不可读时返回 false。
    static func isFullScreen(pid: pid_t, wid: CGWindowID) -> Bool {
        if pid == ProcessInfo.processInfo.processIdentifier {
            return ownWindow(wid: wid)?.styleMask.contains(.fullScreen) ?? false
        }
        guard let element = axWindowElement(pid: pid, wid: wid) else { return false }
        var current: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXFullScreen" as CFString, &current) == .success else {
            return false
        }
        return (current as? Bool) ?? false
    }

    /// H:隐藏选中 App(AltTab `hideShowAppShortcut`,默认 H —— 他们那个是"隐藏/显示"切换)。
    ///
    /// 我们只能**单向隐藏**:本产品只列**在屏窗**(`.optionOnScreenOnly`),App 一隐藏,
    /// 它的窗立刻离屏,面板里也就再也找不到它 —— 这正是原生 ⌘H 的语义,
    /// 想唤回走 Dock 或另开一局。要做成"再按一次唤回",就得把隐藏窗也纳进枚举(那是 T30 候选)。
    /// 返回是否受理(hide() 是**异步**的:受理 ≠ 已经隐完,面板不能等它 —— 见 PanelController.optimisticRemoval)
    @discardableResult
    static func hideApp(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.hide()
    }

    struct WindowMoveRequest: Sendable {
        let window: WindowRecord
        let planned: ScreenMovePolicy.PlannedFrame
        let targetVisible: CGRect
        let overflowRule: ScreenMovePolicy.OverflowRule
    }

    private struct UncheckedAXRef<Value>: @unchecked Sendable {
        let value: Value
    }

    private struct Pass1MoveEntry: @unchecked Sendable {
        let request: WindowMoveRequest
        let element: AXUIElement
        let shouldResize: Bool
        let sizeSettable: Bool
        let frame0: CGRect?
        let writeOK: Bool
    }

    /// 跨屏搬窗（无闪烁一跳直达 + 不动点复核）：
    ///  1. 在专用 `.userInteractive` 串行队列 `moveQueue` 执行全部 AX 读写，绝不阻塞 `@MainActor`；
    ///  2. 按 PID 一次性扫描 `kAXWindowsAttribute` 建表（缺席时回查缓存），全程包裹 `AXEnhancedUserInterface` 开关；
    ///  3. Pass 1：`shouldResize` 时按 `setSize → setPosition → setSize` 预缩后落位再放开尺寸，否则 `setPosition`（混合 DPI 尺寸漂移时补齐尺寸与位置），并即时 0ms 回读按 `reconcileAchievedOrigin` 对齐原点；
    ///  4. Pass 2：单次共享 `settleDelayMs`（夹紧 `10...200` ms，默认 `60`）`asyncAfter` 复核（不阻塞线程），若已到位或按 `hasConverged` 收敛则 0 重试，仅在异步重排漂移时于目标屏原地至多修正 1 次；
    ///  5. 返回已定位窗口的实测 frame（`frameFinal` 优先，缺失时回退 `frame0`）。
    @discardableResult
    static func moveBatchWithAchievedFrames(
        pid: pid_t,
        requests: [WindowMoveRequest],
        settleDelayMs: Int = 60
    ) async -> [CGWindowID: CGRect] {
        guard !requests.isEmpty else { return [:] }
        let clampedDelayMs = min(200, max(10, settleDelayMs))
        // 自家窗口禁止走后台 `moveQueue` 自调用 AX（同 2026-12-22 死锁病例），直接主线程原生 `setFrame` ✓
        if pid == ProcessInfo.processInfo.processIdentifier {
            guard let primaryHeight = primaryScreenHeight else { return [:] }
            var achieved: [CGWindowID: CGRect] = [:]
            for req in requests {
                guard let win = ownWindow(wid: req.window.wid),
                      isMovableOwnWindow(win) else { continue }
                let q = req.planned.frame
                let allowResize = req.planned.resize && win.styleMask.contains(.resizable)
                let cocoaSize = allowResize ? q.size : win.frame.size
                // 非可调尺寸窗（如 `.windowResizability(.contentSize)` 的设置窗）保持原尺寸并在目标屏可见区内防出界
                let rawX = allowResize ? q.minX : (q.midX - cocoaSize.width / 2)
                let rawTopY = allowResize ? q.minY : (q.midY - cocoaSize.height / 2)
                let tv = req.targetVisible
                let clampedX = min(max(rawX, tv.minX), max(tv.minX, tv.maxX - cocoaSize.width))
                let clampedTopY = min(max(rawTopY, tv.minY), max(tv.minY, tv.maxY - cocoaSize.height))
                let cocoaOrigin = NSPoint(x: clampedX.rounded(), y: (primaryHeight - clampedTopY - cocoaSize.height).rounded())
                win.setFrame(NSRect(origin: cocoaOrigin, size: cocoaSize), display: true, animate: false)
                let finalCocoa = win.frame
                achieved[req.window.wid] = CGRect(
                    x: finalCocoa.origin.x,
                    y: primaryHeight - finalCocoa.origin.y - finalCocoa.height,
                    width: finalCocoa.width,
                    height: finalCocoa.height
                )
            }
            return achieved
        }
        return await withCheckedContinuation { continuation in
            moveQueue.async {
                performMoveBatchOnMoveQueue(
                    pid: pid,
                    requests: requests,
                    settleDelayMs: clampedDelayMs,
                    continuation: continuation
                )
            }
        }
    }

    @discardableResult
    static func moveBatch(pid: pid_t, requests: [WindowMoveRequest]) async -> Int {
        await moveBatchWithAchievedFrames(pid: pid, requests: requests).count
    }

    @discardableResult
    static func move(
        window w: WindowRecord,
        planned: ScreenMovePolicy.PlannedFrame,
        targetVisible: CGRect,
        overflowRule: ScreenMovePolicy.OverflowRule
    ) async -> Bool {
        let req = WindowMoveRequest(
            window: w,
            planned: planned,
            targetVisible: targetVisible,
            overflowRule: overflowRule
        )
        return await moveBatch(pid: w.pid, requests: [req]) > 0
    }

    @discardableResult
    static func move(window w: WindowRecord, to frame: CGRect, resize: Bool = false) async -> Bool {
        let intent: ScreenMovePolicy.SizingIntent = resize ? .fillScreen : .keepSize
        let planned = ScreenMovePolicy.PlannedFrame(frame: frame, resize: resize, intent: intent)
        return await move(
            window: w,
            planned: planned,
            targetVisible: frame,
            overflowRule: DebugFlags.moveOverflowRule
        )
    }

    nonisolated private static func performMoveBatchOnMoveQueue(
        pid: pid_t,
        requests: [WindowMoveRequest],
        settleDelayMs: Int = 60,
        continuation: CheckedContinuation<[CGWindowID: CGRect], Never>
    ) {
        let settleDelaySeconds = Double(min(200, max(10, settleDelayMs))) / 1000.0
        let appEl = AXUIElementCreateApplication(pid)
        var elementsByWID: [CGWindowID: AXUIElement] = [:]
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let elements = windowsRef as? [AXUIElement] {
            for element in elements {
                var elementWid: CGWindowID = 0
                if _AXUIElementGetWindow(element, &elementWid) == .success, elementWid != 0 {
                    elementsByWID[elementWid] = element
                    storeAXElement(element, pid: pid, wid: elementWid)
                }
            }
        }

        var resolved: [(request: WindowMoveRequest, element: AXUIElement)] = []
        resolved.reserveCapacity(requests.count)
        for req in requests {
            if let element = elementsByWID[req.window.wid] ?? cachedAXElement(pid: pid, wid: req.window.wid) {
                resolved.append((req, element))
            }
        }
        guard !resolved.isEmpty else {
            continuation.resume(returning: [:])
            return
        }

        var enhancedVal: CFTypeRef?
        let wasEnhanced: Bool
        if AXUIElementCopyAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, &enhancedVal) == .success,
           let enhancedVal {
            wasEnhanced = (enhancedVal as? Bool) == true || (enhancedVal as? NSNumber)?.boolValue == true
        } else {
            wasEnhanced = false
        }
        if wasEnhanced {
            _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }

        var entries: [Pass1MoveEntry] = []
        entries.reserveCapacity(resolved.count)

        for (req, element) in resolved {
            var sizeSettableFlag: DarwinBoolean = false
            let sizeAttrResult = AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &sizeSettableFlag)
            let sizeSettable = (sizeAttrResult == .success) && sizeSettableFlag.boolValue
            let shouldResize = req.planned.resize && sizeSettable

            var writeOK = false
            var frame0: CGRect?

            if shouldResize {
                // 先缩再挪再扩：在源屏预缩超界维度，跨屏瞬间不骑跨屏缝，落入目标屏后再放开尺寸。
                let s1 = setAXSize(req.planned.frame.size, on: element)
                let p1 = setAXPosition(req.planned.frame.origin, on: element)
                let s2 = setAXSize(req.planned.frame.size, on: element)
                writeOK = p1 && (s1 || s2)
                frame0 = readFrame(element)
            } else {
                var p1 = setAXPosition(req.planned.frame.origin, on: element)
                frame0 = readFrame(element)
                // 混合 DPI 跨屏只挪位时，系统可能重算逻辑尺寸；若偏离 >2pt 则补回目标尺寸并重钉原点。
                if sizeSettable,
                   req.planned.intent == .keepSize,
                   let f0 = frame0,
                   abs(f0.width - req.planned.frame.width) > 2 || abs(f0.height - req.planned.frame.height) > 2 {
                    _ = setAXSize(req.planned.frame.size, on: element)
                    p1 = setAXPosition(req.planned.frame.origin, on: element) || p1
                    frame0 = readFrame(element)
                }
                writeOK = p1
            }

            if let f0 = frame0 {
                let expectedOrigin = ScreenMovePolicy.reconcileAchievedOrigin(
                    planned: req.planned,
                    achieved: f0.size,
                    in: req.targetVisible,
                    overflowRule: req.overflowRule
                )
                if abs(f0.minX - expectedOrigin.x) > 2 || abs(f0.minY - expectedOrigin.y) > 2 {
                    _ = setAXPosition(expectedOrigin, on: element)
                    frame0 = readFrame(element) ?? f0
                }
            }

            entries.append(Pass1MoveEntry(
                request: req,
                element: element,
                shouldResize: shouldResize,
                sizeSettable: sizeSettable,
                frame0: frame0,
                writeOK: writeOK
            ))
        }

        let appBox = UncheckedAXRef(value: appEl)
        moveQueue.asyncAfter(deadline: .now() + settleDelaySeconds) {
            defer {
                if wasEnhanced {
                    _ = AXUIElementSetAttributeValue(appBox.value, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                }
            }

            var achievedFrames: [CGWindowID: CGRect] = [:]
            achievedFrames.reserveCapacity(entries.count)
            for entry in entries {
                let req = entry.request
                let element = entry.element
                let shouldResize = entry.shouldResize

                let frameFinal: CGRect?
                let settleNote: String

                if let f1 = readFrame(element) {
                    let expected1 = ScreenMovePolicy.reconcileAchievedOrigin(
                        planned: req.planned,
                        achieved: f1.size,
                        in: req.targetVisible,
                        overflowRule: req.overflowRule
                    )
                    let reached = abs(f1.minX - expected1.x) <= 2
                        && abs(f1.minY - expected1.y) <= 2
                        && (!shouldResize || (abs(f1.width - req.planned.frame.width) <= 2
                                               && abs(f1.height - req.planned.frame.height) <= 2))
                    if reached {
                        frameFinal = f1
                        settleNote = "60ms到位"
                    } else if let f0 = entry.frame0,
                              ScreenMovePolicy.hasConverged(first: f0, second: f1, tolerance: 1.5) {
                        if abs(f1.minX - expected1.x) > 2 || abs(f1.minY - expected1.y) > 2 {
                            _ = setAXPosition(expected1, on: element)
                            frameFinal = readFrame(element) ?? f1
                        } else {
                            frameFinal = f1
                        }
                        settleNote = "不动点收敛(0重试)"
                    } else {
                        if shouldResize || (entry.sizeSettable && req.planned.intent == .keepSize
                                            && (abs(f1.width - req.planned.frame.width) > 2
                                                || abs(f1.height - req.planned.frame.height) > 2)) {
                            _ = setAXSize(req.planned.frame.size, on: element)
                        }
                        let f2 = readFrame(element) ?? f1
                        let expected2 = ScreenMovePolicy.reconcileAchievedOrigin(
                            planned: req.planned,
                            achieved: f2.size,
                            in: req.targetVisible,
                            overflowRule: req.overflowRule
                        )
                        if abs(f2.minX - expected2.x) > 2 || abs(f2.minY - expected2.y) > 2 {
                            _ = setAXPosition(expected2, on: element)
                            frameFinal = readFrame(element) ?? f2
                        } else {
                            frameFinal = f2
                        }
                        settleNote = "异步漂移单次修正"
                    }
                } else {
                    frameFinal = nil
                    settleNote = "读回失败"
                }

                if let resolvedFrame = frameFinal ?? entry.frame0 {
                    achievedFrames[req.window.wid] = resolvedFrame
                }

                let modeTag = shouldResize ? "含尺寸" : "只挪位"
                var line = "[T33] 搬窗: \(req.window.title) [\(req.planned.intent.rawValue)] → 请求 \(Int(req.planned.frame.minX)),\(Int(req.planned.frame.minY)) \(Int(req.planned.frame.width))x\(Int(req.planned.frame.height))(\(modeTag))"
                if let final = frameFinal {
                    line += " · 实得 \(Int(final.minX)),\(Int(final.minY)) \(Int(final.width))x\(Int(final.height))"
                    if final.width > req.targetVisible.width + 2 {
                        let over = final.width - req.targetVisible.width
                        line += String(format: " · ⚠️ 塞不下(比屏宽 %.0fpt)⇒ 按「%@」对位",
                                       over, req.overflowRule.displayName)
                    }
                }
                line += " · \(settleNote)"
                glog(line)
            }

            continuation.resume(returning: achievedFrames)
        }
    }

    nonisolated private static func setAXPosition(_ p: CGPoint, on element: AXUIElement) -> Bool {
        var point = p
        guard let value = AXValueCreate(.cgPoint, &point) else { return false }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success
    }

    nonisolated private static func setAXSize(_ s: CGSize, on element: AXUIElement) -> Bool {
        var size = s
        guard let value = AXValueCreate(.cgSize, &size) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) == .success
    }

    /// 取某个 App 的**落焦窗**(`AXFocusedWindow` ⇒ `_AXUIElementGetWindow` 拿 wid ✓)
    ///
    /// 用它而不是"窗列表的第一扇":用户口径是"**当前落焦的 app** 上用的快捷键" ⇒
    /// 落焦的那扇窗才是对象 ✓;而且它天然**脱屏**(不必先猜它在哪块屏 ✓)
    static func focusedWindow(ofPID pid: pid_t) -> WindowRecord? {
        if pid == ProcessInfo.processInfo.processIdentifier {
            guard let win = NSApp.keyWindow ?? NSApp.mainWindow,
                  isMovableOwnWindow(win),
                  let primaryHeight = primaryScreenHeight else { return nil }
            let f = win.frame
            let quartzBounds = CGRect(x: f.origin.x, y: primaryHeight - f.origin.y - f.height,
                                      width: f.width, height: f.height)
            let owner = NSRunningApplication.current.localizedName ?? "Glance"
            return WindowRecord(wid: CGWindowID(win.windowNumber), pid: pid,
                                ownerName: owner, title: win.title, bounds: quartzBounds)
        }
        let app = AXUIElementCreateApplication(pid)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &ref) == .success,
              let ref else { return nil }
        let element = ref as! AXUIElement
        var wid: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &wid) == .success, wid != 0 else { return nil }
        var titleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef)
        let owner = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"
        return WindowRecord(wid: wid, pid: pid, ownerName: owner,
                            title: (titleRef as? String) ?? "", bounds: readFrame(element) ?? .zero)
    }

    /// **这个 App 现在还有缩在 Dock 里的窗吗**(nil = 问不到 ⇒ 调用方**不要**据此下结论 ✓)
    ///
    /// 为什么要问 AX 而不是记窗 id(2026-09-22 用户实报「已经从缩率态回来了, 图标没有消失」):
    ///   · 我原先只认"那扇窗的 id 又出现在屏上了" ⇒ 可**有些 App 还原时会换一个 window id** ✗
    ///     ⇒ 我记的那个 id 永远不会再出现 ⇒ 记号永远摘不掉 ✗
    ///   · 也踩过"唤起面板那条路根本不跑剪枝"(见 `finishBegin` ✓)
    /// AX 这条是**真相**:窗还在不在 Dock 里,系统自己知道 ✓(代价:每个被标记的 App 一次 IPC ✓
    /// 只有 1–2 个 App 有标记 ⇒ 可以忽略 ✓);问不到就返回 nil,宁可留着记号也不乱摘 ✓
    nonisolated static func hasMinimizedWindow(ofPID pid: pid_t) -> Bool? {
        if pid == getpid() {
            guard Thread.isMainThread else { return nil }
            return MainActor.assumeIsolated { NSApp.windows.contains(where: \.isMiniaturized) }
        }
        let app = AXUIElementCreateApplication(pid)
        // ⚠️ 这条查询会跑在**主线程**(唤起面板那一拍)⇒ 不能让它等全局的 0.5s 超时 ✗
        //    (全仓默认 0.5s 见 installGlobalMessagingTimeout ✓;一个卡死的 App 会把面板拖住 ✗)
        //    ⇒ 单独收紧到 0.2s:问不到就返回 nil,宁可留着记号也不卡界面 ✓
        AXUIElementSetMessagingTimeout(app, 0.2)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref) == .success,
              let list = ref as? [AXUIElement] else { return nil }
        for element in list {
            var m: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &m) == .success,
                  let b = m as? Bool else { continue }
            if b { return true }
        }
        return false   // 读到了窗表,但一个缩着的都没有 ⇐ 那就是回来了(或被关了)✓
    }

    /// 读一扇窗当前的 frame(AX 属性 → CGRect;读不到就 nil)
    nonisolated private static func readFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(posRef as! AXValue, .cgPoint, &origin)
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    static func zoom(window w: WindowRecord) {
        if w.pid == ProcessInfo.processInfo.processIdentifier {
            ownWindow(wid: w.wid)?.zoom(nil)
            return
        }
        guard let element = axWindowElement(pid: w.pid, wid: w.wid) else { return }
        var button: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXZoomButtonAttribute as CFString, &button) == .success,
              let zoomButton = button as! AXUIElement? else { return }
        AXUIElementPerformAction(zoomButton, kAXPressAction as CFString)
    }

    /// Q:退出整个 App(有未保存内容时 App 会自己弹询问,我们只管发辞呈)
    static func quitApp(pid: pid_t) {
        NSRunningApplication(processIdentifier: pid)?.terminate()
    }

    /// 把 App 带到前台(有窗的;与 focusWindowlessApp 同款两段式:openApplication 优先,
    /// 拿不到 bundleURL / 系统没接 ⇒ activate 兒底)。
    /// 用途:Q 被确认框拦下时(2026-11-14,用户:「原生 switcher 会直接唤起那个 APP,比我们做得好」)——
    /// 弹窗自己只会 orderFront,**不会把后台 App 激活到前台** ⇒ 不唤起的话确认框落在最底下 ✗
    static func activateApp(pid: pid_t) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        if let url = app.bundleURL {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { running, _ in
                if running == nil { app.activate(options: .activateAllWindows) }
            }
        } else {
            app.activate(options: .activateAllWindows)
        }
    }

    /// T15 无窗应用确认:alt-tab 的处方是"把它当启动一次"——activate 对无窗 App
    /// 在 macOS 14+ 会被系统当君子请求无视(T15 实机现形:选中后没反应)。
    /// openApplication 走不通才退回 activate(allWindows)。
    /// 曾尝试"落点跟随"(T16 轮询/T17 AX 诞生监听:窗口开错屏就挪正),
    /// 两路都有肉眼可感的闪烁,被拍板毙掉(docs/adr/0004)——
    /// 开窗位置交给 macOS 的窗口还原记忆,我们不再管。
    static func focusWindowlessApp(pid: pid_t, contextScreen: NSScreen? = nil) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        guard let url = app.bundleURL else {
            app.activate(options: .activateAllWindows)
            print("[T15] 无窗应用激活: \(app.localizedName ?? "?")(activate)")
            Self.logLandingProbe(pid: pid, name: app.localizedName ?? "?", contextScreen: contextScreen)
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { running, _ in
            if running == nil { app.activate(options: .activateAllWindows) }
        }
        print("[T15] 无窗应用激活: \(app.localizedName ?? "?")(openApplication)")
        Self.logLandingProbe(pid: pid, name: app.localizedName ?? "?", contextScreen: contextScreen)
    }

    /// 🔬 **落屏探针**(2026-09-19,用户问「无窗 App 能不能唤起到我唤起的那块屏」):
    /// 激活后分两拍(0.8s / 1.6s)枚举该 App 的可见窗,量它落在哪块屏、与语境屏是否一致
    /// —— 先量再改:命中率够了,openApplication 的原生语义就是答案;命中率差,
    /// 再考虑指针引导之类的增强。trace 门控,语境屏缺省时不量
    private static func logLandingProbe(pid: pid_t, name: String, contextScreen: NSScreen?) {
        guard isTraceEnabled, let contextScreen else { return }
        let contextName = contextScreen.localizedName   // macOS 26 上它已是 String(非可选)⇒ 别写 `?? "?"` ✗
        for delay in [0.8, 1.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                Task.detached(priority: .utility) {
                    guard let infos = CGWindowListCopyWindowInfo(
                        [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
                    ) as? [[String: Any]] else { return }
                    var lines: [String] = []
                    for info in infos {
                        guard let p = info[kCGWindowOwnerPID as String] as? pid_t, p == pid,
                              let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                              let b = info[kCGWindowBounds as String] as? NSDictionary,
                              let bounds = CGRect(dictionaryRepresentation: b),
                              bounds.width > 50, bounds.height > 50 else { continue }
                        let landed = NSScreen.screens
                            .first { s in
                                let inter = s.frame.intersection(bounds)
                                return !inter.isEmpty
                                    && inter.width * inter.height > 0.4 * bounds.width * bounds.height
                            }?
                            .localizedName ?? "?"
                        lines.append("\(Int(bounds.width))x\(Int(bounds.height))@\(landed)")
                    }
                    let verdict = lines.isEmpty ? "尚未开窗" : lines.joined(separator: " , ")
                    let hit = !lines.isEmpty && lines.contains { $0.hasSuffix("@\(contextName)") }
                    let mark = lines.isEmpty ? "" : hit ? " ✓" : " ✗"
                    await MainActor.run {
                        print("[落屏探针] +\(String(format: "%.1f", delay))s \(name): \(verdict)(语境=\(contextName))\(mark)")
                    }
                }
            }
        }
    }

    private static func degrade(_ w: WindowRecord, reason: String) {
        DiagnosticRingBuffer.shared.recordSLPSDegrade(code: reason)
        yieldActivationIfWeAreActive(pid: w.pid)   // 降级这条路同样要先让位 ✓
        NSRunningApplication(processIdentifier: w.pid)?.activate(options: [])
        if !degradedWarned {
            degradedWarned = true
            print("⚠️ [T7] 单窗聚焦降级为整 App 激活(\(reason))。若持续出现请巡检 WindowFocuser")
        }
        print("[T7] 降级聚焦: \(w.ownerName) — \(w.title)(\(reason))")
    }

    // MARK: - Dock App 右键菜单批量与生命周期操作

    nonisolated private static let finderBundleID = "com.apple.finder"
    private static let finderAppURL = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")

    /// 批量关闭指定窗口：自家窗口严格在 `@MainActor` 调用 `NSWindow.close()`（规避 2026-12-22 自调用 AX 死锁），
    /// 外部窗口按 PID 并发派发至 `.userInteractive` 后台队列，优先命中 AX 缓存，未命中时每个 PID 仅做一次
    /// `kAXWindowsAttribute` 扫描并按下 `kAXCloseButtonAttribute`（保留未保存文档确认框）。忽略 `pid <= 0`。
    @discardableResult
    static func closeBatch(_ windows: [WindowRecord]) async -> Set<CGWindowID> {
        guard !windows.isEmpty else { return [] }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var succeeded = Set<CGWindowID>()
        var ownWIDs: [CGWindowID] = []
        var seenOwn = Set<CGWindowID>()
        var externalByPID: [pid_t: [CGWindowID]] = [:]
        var seenExternal = Set<CGWindowID>()

        for w in windows {
            guard w.pid > 0 else { continue }
            if w.pid == ownPID {
                if seenOwn.insert(w.wid).inserted {
                    ownWIDs.append(w.wid)
                }
            } else if seenExternal.insert(w.wid).inserted {
                externalByPID[w.pid, default: []].append(w.wid)
            }
        }

        for wid in ownWIDs {
            guard let win = ownWindow(wid: wid) else { continue }
            if win.delegate?.windowShouldClose?(win) ?? true {
                win.close()
                succeeded.insert(wid)
            }
        }

        guard !externalByPID.isEmpty else { return succeeded }

        await withTaskGroup(of: Set<CGWindowID>.self) { group in
            for (pid, wids) in externalByPID {
                group.addTask {
                    await runCloseBatchForPID(pid: pid, wids: wids)
                }
            }
            for await batchOK in group {
                succeeded.formUnion(batchOK)
            }
        }

        return succeeded
    }

    /// 关闭指定进程的全部可关闭窗口（跨全部屏幕）。自家进程仅处理可见或最小化的标准可关闭 `NSWindow`
    /// （跳过 `NSPanel` / 无边框浮层）；外部进程在后台队列单次扫描 `kAXWindowsAttribute` 并逐个按关闭按钮。
    @discardableResult
    static func closeAllWindows(pid: pid_t) async -> Set<CGWindowID> {
        guard pid > 0 else { return [] }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if pid == ownPID {
            let candidates = NSApp.windows.filter { win in
                !(win is NSPanel)
                    && win.styleMask.contains(.closable)
                    && (win.isVisible || win.isMiniaturized)
                    && win.windowNumber > 0
            }
            var closed = Set<CGWindowID>()
            for win in candidates {
                let wid = CGWindowID(win.windowNumber)
                if win.delegate?.windowShouldClose?(win) ?? true {
                    win.close()
                    closed.insert(wid)
                }
            }
            return closed
        }

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInteractive).async {
                let ok = closeAllExternalWindows(pid: pid)
                continuation.resume(returning: ok)
            }
        }
    }

    /// 延迟检查刚发过关闭请求的窗口是否仍有任意一扇仍在屏显示（例如被「是否保存」表单拦下）；
    /// 仅在目标窗口仍 `kCGWindowIsOnscreen == true` 且 `layer == 0`、`alpha > 0.01` 时唤起该 App，
    /// 避免访达关闭后短暂残留的离屏/透明幽灵窗触发误抢焦。
    static func revealSurvivingWindowsIfNeeded(
        pid: pid_t,
        closedWIDs: Set<CGWindowID>,
        delayMs: Int = 350
    ) {
        guard pid > 0, !closedWIDs.isEmpty, pid != ProcessInfo.processInfo.processIdentifier else { return }
        let clampedDelayMs = min(max(delayMs, 150), 800)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(clampedDelayMs)) {
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
            guard let infos = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
            ) as? [[String: Any]] else { return }

            let hasSurvivor = infos.contains { info in
                guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                      ownerPID == pid,
                      let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                      layer == 0,
                      let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                      closedWIDs.contains(wid) else {
                    return false
                }
                let isOnscreen = (info[kCGWindowIsOnscreen as String] as? Bool)
                    ?? (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue
                    ?? false
                guard isOnscreen else { return false }
                let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
                return alpha > 0.01
            }

            if hasSurvivor {
                Task { @MainActor in
                    activateApp(pid: pid)
                }
            }
        }
    }

    /// 显示指定窗口集合（通常为当前屏幕窗口）：先批量还原其中已最小化的窗口，再按倒序抬升使 `windows[0]`
    /// 位于最前且其余窗口紧随其后，最后对 `windows[0]` 走 `focus(window:)` 获取焦点。
    /// 若集合为空，退回 `focusWindowlessApp(pid:)`。
    static func showWindows(_ windows: [WindowRecord], pid: pid_t) async {
        guard pid > 0 else { return }
        let targetWindows = windows.filter { $0.pid == pid }
        guard !targetWindows.isEmpty else {
            focusWindowlessApp(pid: pid)
            return
        }

        let minimized = targetWindows.filter(\.isMinimized)
        let unminimizedWIDs = minimized.isEmpty ? Set<CGWindowID>() : await unminimizeBatch(minimized)

        if pid == ProcessInfo.processInfo.processIdentifier {
            for w in targetWindows.reversed() {
                guard let win = ownWindow(wid: w.wid) else { continue }
                if win.isMiniaturized {
                    win.deminiaturize(nil)
                }
                win.orderFrontRegardless()
            }
            if let top = ownWindow(wid: targetWindows[0].wid) {
                top.makeKeyAndOrderFront(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        yieldActivationIfWeAreActive(pid: pid)
        if let app = NSRunningApplication(processIdentifier: pid), app.isHidden {
            _ = app.unhide()
        }

        for w in targetWindows.dropFirst().reversed() {
            await raiseOnly(window: w)
        }

        let first = targetWindows[0]
        let topRecord = WindowRecord(
            wid: first.wid,
            pid: first.pid,
            ownerName: first.ownerName,
            title: first.title,
            bounds: first.bounds,
            isMinimized: first.isMinimized && !unminimizedWIDs.contains(first.wid)
        )
        focus(window: topRecord)
    }

    /// 取消隐藏指定 App。
    @discardableResult
    static func unhideApp(pid: pid_t) -> Bool {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.unhide()
    }

    /// 隐藏除 `exceptPID` 与 Glance 自身外的全部常规（`.regular`）运行中 App。
    static func hideOtherApps(exceptPID: pid_t) {
        guard exceptPID > 0 else { return }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  app.processIdentifier != exceptPID,
                  app.processIdentifier != ownPID,
                  !app.isHidden,
                  !app.isTerminated else { continue }
            _ = app.hide()
        }
    }

    /// 强制退出指定 App（禁止强退 Glance 自身或访达）。
    @discardableResult
    static func forceQuitApp(pid: pid_t) -> Bool {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return false }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        guard app.bundleIdentifier != finderBundleID else { return false }
        return app.forceTerminate()
    }

    /// 重新开启访达：发 `terminate()` 交由 launchd 自动重启，1.0s 后若仍无运行中的访达则显式拉起。
    static func relaunchFinder() {
        let finders = NSRunningApplication.runningApplications(withBundleIdentifier: finderBundleID)
        if !finders.isEmpty {
            for finder in finders {
                _ = finder.terminate()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let alive = NSRunningApplication
                    .runningApplications(withBundleIdentifier: finderBundleID)
                    .contains { !$0.isTerminated }
                if !alive {
                    NSWorkspace.shared.openApplication(
                        at: finderAppURL,
                        configuration: NSWorkspace.OpenConfiguration()
                    )
                }
            }
        } else {
            NSWorkspace.shared.openApplication(
                at: finderAppURL,
                configuration: NSWorkspace.OpenConfiguration()
            )
        }
    }

    /// 零子进程新建访达窗口：后台队列发 `core/crel` (`kocl = 'brow'`) AppleEvent 给访达，
    /// 失败时回退主线程 `NSWorkspace.shared.open(homeDirectoryForCurrentUser)`。
    static func openNewFinderWindow() {
        DispatchQueue.global(qos: .userInitiated).async {
            let openedViaAppleEvent = sendNewFinderWindowAppleEvent()
            Task { @MainActor in
                if openedViaAppleEvent {
                    if let finder = NSRunningApplication
                        .runningApplications(withBundleIdentifier: finderBundleID)
                        .first {
                        if finder.isHidden { _ = finder.unhide() }
                        finder.activate(options: [])
                    }
                } else {
                    NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser)
                }
            }
        }
    }

    private nonisolated static func pressCloseButton(on element: AXUIElement) -> Bool {
        var button: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &button) == .success,
              let closeButton = button as! AXUIElement? else { return false }
        return AXUIElementPerformAction(closeButton, kAXPressAction as CFString) == .success
    }

    private nonisolated static func runCloseBatchForPID(
        pid: pid_t,
        wids: [CGWindowID]
    ) async -> Set<CGWindowID> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInteractive).async {
                let ok = closeBatchForPID(pid: pid, wids: wids)
                continuation.resume(returning: ok)
            }
        }
    }

    private nonisolated static func closeBatchForPID(
        pid: pid_t,
        wids: [CGWindowID]
    ) -> Set<CGWindowID> {
        guard pid > 0, pid != getpid() else { return [] }
        var succeeded = Set<CGWindowID>()
        var scanTargets = Set<CGWindowID>()

        for wid in wids {
            if let cached = cachedAXElement(pid: pid, wid: wid) {
                if pressCloseButton(on: cached) {
                    succeeded.insert(wid)
                    evictAXElement(wid: wid)
                } else {
                    evictAXElement(wid: wid)
                    scanTargets.insert(wid)
                }
            } else {
                scanTargets.insert(wid)
            }
        }

        if !scanTargets.isEmpty {
            let appEl = AXUIElementCreateApplication(pid)
            var windowsRef: CFTypeRef?
            var scanned: [CGWindowID: AXUIElement] = [:]
            if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let elements = windowsRef as? [AXUIElement] {
                for element in elements {
                    var elementWid: CGWindowID = 0
                    if _AXUIElementGetWindow(element, &elementWid) == .success,
                       elementWid != 0,
                       scanTargets.contains(elementWid) {
                        scanned[elementWid] = element
                    }
                }
            }
            for wid in wids where scanTargets.contains(wid) {
                guard let element = scanned[wid] else { continue }
                if pressCloseButton(on: element) {
                    succeeded.insert(wid)
                }
                evictAXElement(wid: wid)
            }
        }

        return succeeded
    }

    private nonisolated static func closeAllExternalWindows(pid: pid_t) -> Set<CGWindowID> {
        guard pid > 0, pid != getpid() else { return [] }
        let appEl = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let elements = windowsRef as? [AXUIElement] else {
            return []
        }
        var succeeded = Set<CGWindowID>()
        for element in elements {
            var elementWid: CGWindowID = 0
            guard _AXUIElementGetWindow(element, &elementWid) == .success, elementWid != 0 else {
                continue
            }
            if pressCloseButton(on: element) {
                succeeded.insert(elementWid)
            }
            evictAXElement(wid: elementWid)
        }
        return succeeded
    }

    private nonisolated static func sendNewFinderWindowAppleEvent() -> Bool {
        let coreSuiteCode: OSType = 0x636F7265     // 'core' (kAECoreSuite)
        let createElementCode: OSType = 0x6372656C // 'crel' (kAECreateElement)
        let objectClassKey: OSType = 0x6B6F636C    // 'kocl' (keyAEObjectClass)
        let finderWindowCode: OSType = 0x62726F77  // 'brow' (cFinderWindow)

        let targetDesc = NSAppleEventDescriptor(bundleIdentifier: finderBundleID)
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(coreSuiteCode),
            eventID: AEEventID(createElementCode),
            targetDescriptor: targetDesc,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setDescriptor(
            NSAppleEventDescriptor(typeCode: finderWindowCode),
            forKeyword: AEKeyword(objectClassKey)
        )
        guard let eventAEDesc = event.aeDesc else { return false }

        var reply = AEDesc()
        // AESendMessage timeout is in 1/60s ticks (120 ticks = 2.0s)
        let sendErr = AESendMessage(eventAEDesc, &reply, AESendMode(kAEWaitReply), 120)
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
            glog("[T12] AppleEvent 新建访达窗口失败 sendErr=\(sendErr) replyErr=\(replyErrorCode)，回退打开主目录")
            return false
        }
        return true
    }
}
