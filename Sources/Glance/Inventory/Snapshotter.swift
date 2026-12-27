import AppKit
import ScreenCaptureKit

/// 预截(brand-spec「展开层 0ms」的前提):面板出现那一刻,截图必须已在手。
/// 时序:begin 先拍全部组,T6 面板只读 cache。
///
/// **为什么整类不能是 @MainActor**(2026-09-14 掉帧实评的根因):
/// 这里是 `SCShareableContent` 全系统窗枚举 + 逐窗截图 + 建 NSImage 的场所,而
/// `Task { await … }` 从主线程上下文发出去后**仍然跑在主 actor 上**——本来以为是"异步的",
/// 实际上是:每一次选中变化都在主线程上排一遍全系统窗枚举。指针横扫 12 个图标 = 12 遍。
/// 现在拍图全程离开主线程,回主线程只做一次发布。
@MainActor
final class Snapshotter: ObservableObject {
    static let shared = Snapshotter()
    private init() {}

    /// cache 与面板同呼吸:新一轮枚举必须清场,否则展开层会显示"昨天的窗"(T5 实机现形 19/13)
    @Published private(set) var cache: [CGWindowID: NSImage] = [:]
    /// 每张图**写入的时刻**(`precapture` 靠它判断"还新不新")
    private var cacheAt: [CGWindowID: CFAbsoluteTime] = [:]
    /// 预览图的保鲜期。超过就重拍 —— 与 `ThumbnailRefresher` 的"激活即重拍"互补:
    /// 那一条管"正在用的 App",这一条兜"没被激活但已经放很久"的窗。
    private static let cacheTTL: CFAbsoluteTime = 60
    /// 缓存硬上界（字节 + 条数）：常态 28 MB / 48 张，保证多屏大户也有 0ms 热命中；
    /// 空闲 180s 或休眠收到 12 MB / 20 张，内存压力 `.warning` 收到 8 MB / 16 张，`.critical` 全清。
    private static let maxCacheBytes = 28 * 1024 * 1024
    private static let maxCacheEntries = 48
    private static let warningCacheBytes = 8 * 1024 * 1024
    private static let warningCacheEntries = 16
    private static let sleepCacheBytes = 12 * 1024 * 1024
    private static let sleepCacheEntries = 20
    private static let idleCacheBytes = 12 * 1024 * 1024
    private static let idleCacheEntries = 20
    private static let idleTrimDelay: TimeInterval = 180
    private static let maxEverCaptured = 512
    private var idleTrimWork: DispatchWorkItem?

    /// 会期世代:`clear()` 一次 = 上一局的图全部作废。
    ///
    /// **不要再加"批次世代"**(2026-09-14 真 bug):曾经让新一批拍图把旧一批标记作废,
    /// 结果横扫几个组之后,被作废那几批的图**永远不会写进 cache** —— 回到那些组就是
    /// "截图中…"一直空着。图是按 `wid` 存的,后来拍的同一扇窗只会更新、不会盖错,
    /// 作废批次没有意义。
    private var session = 0

    /// cache **跨会话保活**(2026-09-14 用户实评:"用 alt tab 不会看到\"截图中…\",永远秒开" ——
    /// 延迟就是体验)。曾经的 `clear()` 让每开一局都从零重拍:拍图是串行的,还没轮到你看的那一扇,
    /// 卡片就先显示占位符 —— 那一下就是"败体验"的真身。
    /// AltTab 的做法也是这个:缩略图缓存保活 + 后台刷新,UI 永远先出图。
    ///
    /// 所以开局只做**剪枝**,不清场:留着的图仍能立即上屏,新图回来再覆盖。
    /// 曾经成功拍到过的 window id(只增不减;`prune` 不动它)。见 `precapture` 的 missLost 分账。
    private var everCaptured: Set<CGWindowID> = []

    /// 缓存的字节量(粗账:按 `bytesPerRow × height` 随写入/剪枝增量维护,O(1) 读取,
    /// 不再在每次唤起面板时于主线程遍历所有 `NSImage` 调 `cgImage(forProposedRect:)`).
    /// 用途:LumaRing 式懒加载("非热组不预截")的**先量后议**(2026-09-16 用户问,裁决:内存是
    /// 懒加载唯一真值,交互不动)—— 账挂在 `[唤起]` 行天天可见,有数才有"值不值得省"的裁决
    private var cacheBytes: [CGWindowID: Int] = [:]
    private(set) var cacheMemoryBytes: Int = 0

    func prune(keeping liveWindows: Set<CGWindowID>) {
        // ⚠️ 2026-09-15:原来这里**无条件** `session &+= 1` —— 而这个函数在每次列表刷新时都会被调用,
        // 于是"开局发出去的预拍"经常在飞回来的路上被判成"上一局",整批丢掉 ✗。
        // 日志证据:每局都要重拍十几扇窗,而且**永远是「无图」、零个「过期」** ——
        // 图不是过期,是压根没留下来。现在只有**真的有窗口消失**才作废在途批次。
        let removed = cache.keys.contains { !liveWindows.contains($0) }
        if removed {
            session &+= 1
            // 出声(2026-09-15):日志显示 miss 绝大多数是"曾拍到过"(= 拍到又被丢)✗,
            // 而作废在途批次的入口就是这个计数器。它每次加一都打一行,好和"无图"对齐时间;
            // 只在 trace 下打,平时不占日志预算。
            if isTraceEnabled { glog("[保温] 在途批次作废(窗口集合变了,session → \(session))") }
            cache = cache.filter { liveWindows.contains($0.key) }
            cacheAt = cacheAt.filter { liveWindows.contains($0.key) }
            cacheBytes = cacheBytes.filter { liveWindows.contains($0.key) }
            cacheMemoryBytes = cacheBytes.values.reduce(0, +)
        }
        if everCaptured.count > Self.maxEverCaptured {
            everCaptured.formIntersection(liveWindows)
        }
        if removed || liveWindows.isEmpty {
            Task { await failedOnce.reset() } // 窗口列表变了或全量失效时,失败记录重来(权限也可能刚修好)
        }
    }

    /// 淘汰最旧写入的快照直到满足字节与条数双上界（`protected` 指定本次刚写入的 wid，避免刚拍完就被踢）
    @MainActor
    private func evictIfNeeded(maxBytes: Int, maxEntries: Int, protecting protectedWID: CGWindowID? = nil) {
        guard cacheMemoryBytes > maxBytes || cache.count > maxEntries else { return }
        let candidates = cache.keys
            .filter { $0 != protectedWID }
            .sorted { (cacheAt[$0] ?? 0) < (cacheAt[$1] ?? 0) }
        var removedAny = false
        for wid in candidates {
            guard cacheMemoryBytes > maxBytes || cache.count > maxEntries else { break }
            cache.removeValue(forKey: wid)
            cacheAt.removeValue(forKey: wid)
            if let b = cacheBytes.removeValue(forKey: wid) {
                cacheMemoryBytes -= b
            }
            removedAny = true
        }
        if removedAny && cacheMemoryBytes < 0 {
            cacheMemoryBytes = cacheBytes.values.reduce(0, +)
        }
    }

    /// 移除超过保鲜期的陈旧快照（用于休眠 / `.warning` 内存压力瘦身）
    @MainActor
    private func evictStaleEntries(olderThan ttl: CFAbsoluteTime) {
        let now = CFAbsoluteTimeGetCurrent()
        let stale = cache.keys.filter { now - (cacheAt[$0] ?? 0) > ttl }
        guard !stale.isEmpty else { return }
        for wid in stale {
            cache.removeValue(forKey: wid)
            cacheAt.removeValue(forKey: wid)
            if let b = cacheBytes.removeValue(forKey: wid) {
                cacheMemoryBytes -= b
            }
        }
        if cacheMemoryBytes < 0 {
            cacheMemoryBytes = cacheBytes.values.reduce(0, +)
        }
    }

    @MainActor
    private func cancelIdleTrim() {
        idleTrimWork?.cancel()
        idleTrimWork = nil
    }

    @MainActor
    private func scheduleIdleTrim() {
        cancelIdleTrim()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.idleTrimWork = nil
                self.evictStaleEntries(olderThan: Self.cacheTTL)
                self.evictIfNeeded(maxBytes: Self.idleCacheBytes, maxEntries: Self.idleCacheEntries)
                Task { await shareable.clear() }
            }
        }
        idleTrimWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleTrimDelay, execute: work)
    }

    /// 系统内存压力瘦身（主线程调用）
    @MainActor
    func trimForMemoryPressure(critical: Bool) {
        Task { await shareable.clear() }
        if critical {
            cancelIdleTrim()
            prune(keeping: [])
            everCaptured.removeAll()
        } else {
            evictStaleEntries(olderThan: Self.cacheTTL)
            evictIfNeeded(maxBytes: Self.warningCacheBytes, maxEntries: Self.warningCacheEntries)
        }
    }

    /// 休眠 / 熄屏时温和瘦身：清掉过期截图与 `SCShareableContent` 引用，保留热图供唤醒秒开
    @MainActor
    func trimForSleep() {
        cancelIdleTrim()
        Task { await shareable.clear() }
        evictStaleEntries(olderThan: Self.cacheTTL)
        evictIfNeeded(maxBytes: Self.sleepCacheBytes, maxEntries: Self.sleepCacheEntries)
    }

    /// 全量保活剪枝(T87 v3):按**系统当前所有在屏窗** reap,而不是只按面板的语境屏。
    ///
    /// 为什么要改:面板是单屏语境的,但用户会**换屏** —— 旧剪枝在每次开局把别屏窗的图
    /// 全扔了,于是"外接 → 内建"一换屏,内建全空,卡片闪"截图中…"(2026-09-17 用户实测)。
    /// sweep 明明拍过那些窗,是剪枝亲手扔的。
    ///
    /// 为什么可以**整个挪后台**:死窗的缓存条目本来就不会被展示(窗不在本局枚举里,
    /// 就没有那张卡片),开局剪枝真正服务的只有两件 —— ① 内存回收;② 作废打到死窗上的
    /// 在途批次。两件都不要求同步。这里的存活清单用 bare CGWindowList(**不过 AX 准入**,
    /// 毫秒级):多保一张"AX 不认的幽灵窗"的图只是几 MB 内存,会在它关闭时被正常 reap。
    func reapAlive() {
        Task.detached(priority: .userInitiated) {
            guard let infos = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
            ) as? [[String: Any]] else { return }
            var alive: Set<CGWindowID> = []
            for info in infos {
                // ★ 不再按 pid 排除自家窗(2026-09-18):设置窗口进环后,它的缓存条目曾被这里
                // 当"死窗"剪掉 ⇒ 每次唤起都闪「截图中…」。悬浮面板是 popUpMenu 图层(≠0),
                // 下面那道 layer 过滤天然挡住,不需要 pid 特判
                guard let wid = info[kCGWindowNumber as String] as? CGWindowID,
                      let layer = info[kCGWindowLayer as String] as? Int, layer == 0
                else { continue }
                alive.insert(wid)
            }
            let aliveSet = alive // 值捕获:别把 var 提进并发闭包(Swift 6 会拒)
            await MainActor.run { self.prune(keeping: aliveSet) }
        }
    }

    /// 同一扇窗的失败只报第一次(访达等 SCK 截不了的窗会屡败屡试;现拍风暴期曾刷屏)
    private let failedOnce = FailureLog()

    /// 拍下本进程自己的普通图层窗(设置/权限窗口)。**窗刚建好、渲染落定后调用** ——
    /// 这些窗是打开时才建的,冷启动预热拍不到,不补这一拍的话,它们入环后的第一眼
    /// 就是「截图中…」(2026-09-18 用户实报)。悬浮面板是 popUpMenu 图层,天然不在名单里
    func precaptureOwnWindows() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        Task.detached(priority: .userInitiated) {
            guard let infos = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
            ) as? [[String: Any]] else { return }
            let records: [WindowRecord] = infos.compactMap { info in
                guard let wid = info[kCGWindowNumber as String] as? CGWindowID,
                      let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == ownPID,
                      let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                      let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict),
                      bounds.width > 1, bounds.height > 1
                else { return nil }
                let title = (info[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "(无标题)"
                return WindowRecord(wid: wid, pid: pid, ownerName: "Glance",
                                    title: title, bounds: bounds)
            }
            guard !records.isEmpty else { return }
            await MainActor.run { Snapshotter.shared.precapture(records, force: true) }
        }
    }

    /// 对一批窗做预截。**不阻塞调用方**(内部自管任务):调用方是主线程上的选中变化热点。
    ///
    /// **数组顺序就是抓图顺序**:调用方把"正在显示的那一组"放前面 —— 卡片要等的是自己那一张,
    /// 它先到,面板看上去就是秒显(共 30 扇窗时串行拍完要一两秒,先后顺序就是体验)。
    ///
    /// `attempt` 是回填重试的轮次:没拍到的窗隔一会儿再试,上限 3 轮。
    /// 照 AltTab 的口径——**UI 先出来、缩略图异步补**,而不是"没拍到就永远空着":
    /// 实测"截图中…"绝大多数是**瞬时**失败(窗口刚创建、正在动画、SCK 忙),不是永久失败。
    /// `force` = 无视缓存与新鲜度,一律重拍。
    /// `maxAge` = 自定义新鲜度(秒),nil 用 `cacheTTL`。**失焦拍**(T86)给 2s:
    /// 2s 内拍过的(快速来回切)不重复拍,又不像 60s TTL 那样把"刚切走"当"还很新"。
    ///
    /// 用在**用户正在看的那一组**上(面板里选中的那个 App、激活的那个 App):
    /// 应用**内部**的画面变化(换主题、切文件、编辑内容)系统**不发任何事件** ——
    /// 没有激活、没有窗口变化、AX 也不动,所以"事件驱动刷新"对这类变化天然无效。
    /// 唯一能抓住它的时机就是"这一组被显示出来"的这一刻。
    /// 病例(2026-09-15):用户把 IDE 换成浅色主题,唤起两次卡片仍是深色
    /// —— 上一版给缓存加了 60s TTL,把这条"显示即重拍"也一起跳过了。
    nonisolated private static func logPermissionSkip(windows: Int) {
        if permissionSkipLogged { return }
        permissionSkipLogged = true
        print("[T5] 屏幕录制权限未授权,后台截图停摆(每批跳过;弹窗只留给权限引导窗)")
    }

    func precapture(_ windows: [WindowRecord], attempt: Int = 1, force: Bool = false, maxAge: Double? = nil, onlyMissing: Bool = false) {
        var windows = windows.filter { !$0.isMinimized }
        guard !windows.isEmpty else { return }
        // ★★ 2026-10-14 **这道闸重立**(用户定稿的三层降级:「app图标兑底 → 快照 → live,
        //   层层降级,任何场景都不显示异常」✓):
        //   原闸(S5)挂在 `LivePreviewPool.enabled` 上 ✗ —— live 一开,快照采集**整个报废**:
        //   启动首扫当场被拒(日志铁证:1676ms 首扫 20 窗 → [T5] 让位 ✓),cache 永远是空 ⇒
        //   卡片只剩 live 帧和 App 图标两级 ✗✗ —— 而且那句"面板关着照常采"是 S5' 时代的
        //   谎话,代码早就不是那个意思 ✗(为此排查了三轮:接线 ✓/保温 ✓ 全是在给一个空缓存绕圈 ✓)
        //   ⇒ 新闸只保留真正的顾虑(不与入场抢 WindowServer ✓):
        //     · 面板关着 ⇒ 照常采(快照层的主要货源 ✓,反正内部还有 TTL 过滤 ✓)
        //     · 面板在台上 ⇒ 只采"从没拍到过"的窗(冷窗/新窗 ✓,通常 1–2 扇 ≤60ms ✓);
        //       TTL 到期重拍那种全量让位 ✓(652ms 长帧那个病例不再回来 ✓)
        if PanelStageProbe.isVisible() {
            let cold = windows.filter { cache[$0.wid] == nil }
            if cold.isEmpty {
                logLiveSkipOnce()
                return
            }
            windows = cold
        }
        // ★ **录屏权限预检**(2026-09-19 用户实报「怎么老是弹录屏授权」):后台 sweep(5s 开窗拍)
        // 触发 SCK 时,若权限缺失/失效(重签名、系统更新都会让 TCC 记录失效),macOS 就弹授权框
        // —— 用户被骚扰,而弹窗本该只属于权限引导流程。`CGPreflightScreenCaptureAccess`
        // **不弹窗**地查权限:没授权就整个批次跳过(引导窗负责催授权,这里只管安静)。
        guard CGPreflightScreenCaptureAccess() else {
            Self.logPermissionSkip(windows: windows.count)
            return
        }
        // **缓存命中就不重拍**(2026-09-15 修):以前这里把整批目标原样丢给 ScreenCaptureKit,
        // 于是每次唤起都在后台重拍十几扇窗(每扇 26–52ms 的 GPU/WindowServer 活)——
        // 与入场上浮抢资源,而且缓存本来就是为了"不用重拍"才存在的(T25 的本意)。
        // 实机证据:`[T5] 预截回填 10/10 窗` 每局必现。
        //
        // 新鲜度怎么保证:① `ThumbnailRefresher` 在 App 激活时重拍它的窗(切过去就是新的);
        // ② 这里再兜一道 TTL —— 超过 `cacheTTL` 的照样重拍。窗口尺寸/内容都是低频变化,
        // 一分钟的预览图足够准,而"每次唤起十几发截屏"是实打实的代价。
        let now = CFAbsoluteTimeGetCurrent()
        // 为什么这一批要拍?**分清两种原因**(2026-09-15):「要拍 10 窗」每局都出现,
        // 但"整块作废"那条日志从没打过 ——
        // 说明图不是被删的,而是"压根没存进去"或"过期了"。这两种原因对应完全不同的修法,
        // 所以直接量出来,不再靠推理(本次会话已经因为推理翻过两次车)。
        var missNoEntry = 0, missExpired = 0, missLost = 0
        // ★ onlyMissing(2026-10-14):面板在台上的补拍只认"缓存里真没有"的冷窗 ✓
        //   (病例:maxAge:2 的本意是"只补新窗",实际语义成了"图超 2s 就重拍" ✗✗
        //    ⇒ 面板开着期间每 1.5s 一轮 18 连拍 ✗✗✗ = 用户实报的掉帧 ✗)
        let tail = force || onlyMissing
        let stale = tail ? windows.filter { !onlyMissing || cache[$0.wid] == nil } : windows.filter { w in
            guard cache[w.wid] != nil else {
                missNoEntry += 1
                if everCaptured.contains(w.wid) { missLost += 1 }   // 拍到过却没留下来 = 真丢了
                return true
            }
            if now - (cacheAt[w.wid] ?? 0) > (maxAge ?? Self.cacheTTL) { missExpired += 1; return true }  // 太老
            return false
        }
        guard !stale.isEmpty else {
            // (全部命中不再打账:它曾是"缓存生效"的证据,但每次移动指针都来一行太吵;
            //  缺图那一侧仍然无条件上报,见下面的 else)
            return
        }
        let batch = stale
        let current = session
        if isTraceEnabled { glog("[批次] 发单 force=\(force) maxAge=\(maxAge.map { String($0) } ?? "TTL") 批=\(current) 窗数=\(batch.count)") }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            // **逐窗拍、逐张回主**(T86):整批拍完一次性合并 = 一批图同时到的爆发,
            // 是 T76 之前掉帧的真身(整批合并曾量到 140.7ms 长帧)。现在每拍完一张就回主
            // 落一张账,单次合并不到 1ms,十张图分十拍落地,不再有可观测的合并峰值。
            var missing: [WindowRecord] = []
            var captured = 0
            do {
                let content = try await shareable.current()
                let byID = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
                for w in batch {
                    if Task.isCancelled { break }
                    // 后台 TTL 保温批次进行途中若用户唤起了面板，立即跳过已有旧图的窗口，把 WindowServer 合成带宽全让给首帧 ✓
                    if !onlyMissing {
                        let yieldToStage = await MainActor.run {
                            PanelStageProbe.isVisible() && self.cache[w.wid] != nil
                        }
                        if yieldToStage { continue }
                    }
                    guard let scWindow = byID[w.wid] else {
                        missing.append(w)
                        await self.failedOnce.noteOnce(w.wid, "[T5] \(w.ownerName) wid=\(w.wid) 不在 SCShareableContent 清单里,待回填")
                        continue
                    }
                    let (image, reason) = await Self.captureImage(of: scWindow, w)
                    guard let image else {
                        missing.append(w)
                        await self.failedOnce.noteOnce(w.wid, "[T5] \(w.ownerName) wid=\(w.wid) 截屏失败: \(reason ?? "未知")(待回填)")
                        continue
                    }
                    captured += 1
                    // ★★ 2026-10-20:静帧**当场转成 sRGB**再进缓存。
                    //   病例(日志实证):`SCScreenshotManager` 回来的 CGImage **没有色彩空间标签**,
                    //   而 SCK 实时帧带 sRGB ⇒ 同一扇窗的两张图被合成器解释两次 ⇒ 切源那一下
                    //   亮度跳 ~10~12%(用户:「多张卡片时从第一张往后依次闪」——每张卡的切片时刻不同)✗
                    //   ⚠️ 只在 `CardImageCache` 那一层转是不够的:缓存**没算好之前**卡片会先拿
                    //   `Image(nsImage:)` 兜底,而那份是未管理的 ⇒ 还是会闪一下 ✗
                    //   ⇒ 在**源头**统一:缓存里的每一张静帧都已经是 sRGB ✓
                    let sourced = SnapshotColorSpace.toSRGB(image) ?? image
                    let bytes = sourced.bytesPerRow * sourced.height
                    let nsImage = NSImage(cgImage: sourced,
                                          size: NSSize(width: sourced.width, height: sourced.height))
                    await self.publish(wid: w.wid, image: nsImage, bytes: bytes, batch: current, first: captured == 1, batchSize: batch.count)
                }
            } catch {
                await self.failedOnce.note("[T5] SCShareableContent 获取失败: \(error.localizedDescription)(屏幕录制权限?)")
                missing = batch
            }
            if isTraceEnabled {
                // 规模计数:掉帧若随"外接屏 App 多"来,这一行是第一个证人 ——
                // 它会告诉我们**这一批实际拍了多少扇窗**(缓存命中后本该远小于窗口总数)
                let why = force ? "强制"
                    : "无图 \(missNoEntry)\(missLost > 0 ? "(其中 \(missLost) 曾拍到过)" : "") / 过期 \(missExpired)"
                print("[T5] 预截 要拍 \(batch.count) 窗(\(why))→ 回填 \(captured) 窗"
                      + (missing.isEmpty ? "" : "(缺 \(missing.count),第 \(attempt) 轮)"))
            } else if !missing.isEmpty {
                // 没拍到就**不打折地报**,不靠 GLANCE_TRACE:面板上空一个卡片就是用户看得见的毛病,
                // 日志必须自己说清是"没拍到"还是"清单里没有"(之前就因为静默吃了一次盲改的苦)
                print("[T5] 预截缺 \(missing.count)/\(batch.count) 窗(第 \(attempt) 轮):"
                      + missing.map { "\($0.ownerName)#\($0.wid)" }.joined(separator: ", "))
            }
            guard !missing.isEmpty, attempt < 3 else { return }
            try? await Task.sleep(nanoseconds: UInt64(250_000_000) * UInt64(attempt))
            let pending = missing // 值捕获:别把 var 提进并发闭包(Swift 6 会拒)
            await MainActor.run {
                guard current == self.session else {
                    if isTraceEnabled { glog("[批次] 作废 批=\(current) 现=\(self.session)(窗口集合变了,回填丢弃)") }
                    return
                }
                self.precapture(pending, attempt: attempt + 1, force: force, maxAge: maxAge, onlyMissing: onlyMissing)
            }
        }
    }

    /// 单张图落账(主线程)。`batch` = 发单时的会期号,只挡"上一局的图":
    /// 本会期里飞在半路的批次一律允许回填。
    @MainActor
    private func publish(wid: CGWindowID, image: NSImage, bytes: Int, batch: Int, first: Bool, batchSize: Int) {
        guard batch == session else { return }
        cache[wid] = image
        let oldBytes = cacheBytes[wid] ?? 0
        cacheBytes[wid] = bytes
        cacheMemoryBytes += bytes - oldBytes
        // "曾经拍到过"的账:prune 时不清,用来区分两种"无图"——
        //   从来没拍到过(SCK 不给 / 键不匹配)vs 拍到过但没留下来(丢了)
        if everCaptured.count >= Self.maxEverCaptured {
            everCaptured.formIntersection(cache.keys)
        }
        everCaptured.insert(wid)
        cacheAt[wid] = CFAbsoluteTimeGetCurrent()
        evictIfNeeded(maxBytes: Self.maxCacheBytes, maxEntries: Self.maxCacheEntries, protecting: wid)
        scheduleIdleTrim()
        // 首图上屏时刻(相对按键):trace 下单独一行。逐张合并后它量的是
        // 第一张图落地的时刻,比旧的整批合并时刻更贴近用户第一次看见图的那一拍
        if first { SessionMarks.noteFirstThumb(batchSize) }
        if isTraceEnabled { glog("[批次] 回填 wid=\(wid) 批=\(batch) ✓") }
    }


    /// 专供聚焦窗格大卡的临时高清现拍通道（不污染切换器小图缓存，不受面板可见跳过限制，退场由调用方立刻释放）：
    /// 按窗口真实宽高比缩放到 `maxLongSidePx`（且不超过真窗 Retina 物理像素），单张拍完立刻通过 `onEach` 回填主线程。
    func captureHiResBatch(
        _ windows: [WindowRecord],
        backingScale: CGFloat = 2.0,
        maxLongSidePx: CGFloat = 1600,
        onEach: @escaping @MainActor (CGWindowID, NSImage) -> Void
    ) -> Task<Void, Never> {
        guard CGPreflightScreenCaptureAccess() else {
            Self.logPermissionSkip(windows: windows.count)
            return Task {}
        }
        let targets = Array(windows.prefix(12))
        let overflow = Array(windows.dropFirst(12))
        if !overflow.isEmpty {
            precapture(overflow, onlyMissing: true)
        }
        let scale = max(1.0, backingScale)
        let capPx = max(320, maxLongSidePx)
        let maxConcurrency = 3
        return Task.detached(priority: .userInitiated) {
            guard !targets.isEmpty, !Task.isCancelled else { return }
            guard let content = try? await shareable.current() else { return }
            guard !Task.isCancelled else { return }
            let byID = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })

            let resolved: [(WindowRecord, SCWindow, CGSize)] = targets.compactMap { w in
                guard let scWindow = byID[w.wid] else { return nil }
                let nativeW = max(2, w.bounds.width * scale)
                let nativeH = max(2, w.bounds.height * scale)
                let longSide = max(nativeW, nativeH)
                let ratio = longSide > capPx ? (capPx / longSide) : 1.0
                let targetPx = CGSize(
                    width: max(2, (nativeW * ratio).rounded()),
                    height: max(2, (nativeH * ratio).rounded())
                )
                return (w, scWindow, targetPx)
            }
            guard !resolved.isEmpty, !Task.isCancelled else { return }

            await withTaskGroup(of: Void.self) { group in
                var nextIndex = 0
                func enqueueNext() {
                    guard !Task.isCancelled, nextIndex < resolved.count else { return }
                    let (w, scWindow, targetPx) = resolved[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        guard !Task.isCancelled else { return }
                        let (image, _) = await Self.captureImage(of: scWindow, w, targetPixelSize: targetPx)
                        guard let image, !Task.isCancelled else { return }
                        let sourced = SnapshotColorSpace.toSRGB(image) ?? image
                        let nsImage = NSImage(
                            cgImage: sourced,
                            size: NSSize(
                                width: CGFloat(sourced.width) / scale,
                                height: CGFloat(sourced.height) / scale
                            )
                        )
                        await onEach(w.wid, nsImage)
                    }
                }
                for _ in 0..<min(maxConcurrency, resolved.count) {
                    enqueueNext()
                }
                while await group.next() != nil {
                    enqueueNext()
                }
            }
        }
    }

    /// 单窗抓图。
    ///
    /// **macOS 26 走新 API `captureScreenshot`**(AltTab 的结论,不是我们的偏好):旧的
    /// `captureImage` 在 26 上每次调用都要起一个短命 capture stream,WindowServer 内存会漏,
    /// 成批调用还会把 replayd 卡死(alt-tab-macos#5786 / #5861);新 API 没有这层 churn。
    /// 14/15 没有新 API,沿用旧的。
    private nonisolated static func captureImage(of scWindow: SCWindow,
                                                 _ w: WindowRecord,
                                                 targetPixelSize: CGSize? = nil) async -> (CGImage?, String?) {
        // ★★ 2026-10-14 **三源一把尺**(用户要求"彻底解决 live 接入闪烁"✓):
        //   出图规格与 live/静帧(PreviewPanelView 池起流处)**完全同一套**:
        //   同一尺寸公式(卡片盒 × 屏幕scale,由注入闭包供给 ✓)、同一批 flags、同一个 API
        //   (SCScreenshotManager.captureImage + SCStreamConfiguration)⇒ 三源逐像素一致 ✓
        //   当年闪烁的根源(用户:「快照切换到 live 时非常轻微的闪烁」✗):
        //     ① `trimTransparentEdges` 改变图的宽高比 ⇒ 卡片 resizable 拉伸时内容
        //        位置/缩放与 live 差一点 ⇒ 换源那一下"轻微位移" ✗(S2'' 抖动的同族病 ✓)
        //     ② `scalesToFit` 两边不一致(快照 true / live false)✗
        //     ③ 26 上走 captureScreenshot(sdrImage),色彩处理与 live 不同 ✗
        //   ⚠️ trim 退役的代价:真有全透明衬边的自绘窗,快照边缘透出卡底色 ——
        //      但 live/静帧本来就这样 ✓ ⇒ 三方一致,谁也不"换源位移" ✓
        //      (2026-09-17 微信"大灰边"的真凶是**窗口影子**,ignoreShadowsSingleWindow 已治 ✓)
        // 卡片盒由**组装根注入**(依赖倒置 ✓):Inventory 不许直接认识 Design 层的尺寸 token ✗,
        //   而"三源一把尺"又必须用同一公式 ⇒ App 启动时把闭包递进来 ✓(GlanceApp.init 接线 ✓)
        //   没接线的安全网:真窗 × 主屏 scale —— 比例仍与真窗一致 ✓(不闪 ✓),只是没过卡片帽 ✗
        let px: CGSize
        if let targetPixelSize {
            px = targetPixelSize
        } else if let box = snapshotBoxProvider?(w) {
            px = box
        } else {
            let s = NSScreen.main.map { $0.backingScaleFactor } ?? 2
            px = CGSize(width: w.bounds.width * s, height: w.bounds.height * s)
        }
        let aspect = w.bounds.width / max(w.bounds.height, 1)
        let pxW = max(2, Int(px.width.rounded()))
        let pxH = max(2, Int(px.height.rounded()))
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        // 🔬 取证(保留):实得尺寸 vs 请求 —— 比例不符 ⇒ 子窗口/多余内容被拍进来 ✓
        var capturedSize: (Int, Int)?
        defer {
            if isTraceEnabled {
                let got = capturedSize.map { "\($0.0)x\($0.1)" } ?? "nil"
                glog(String(format: "[拍照] wid=%u 窗 %.0fx%.0f(比例 %.2f) 请求 %dx%d 实得 %@",
                            w.wid, w.bounds.width, w.bounds.height, aspect, pxW, pxH, got))
            }
        }
        // ★★ 2026-10-15 事故修正:26+ 必须走 captureScreenshot ✗✗
        //   病例(用户,弹窗瀑布):把 26 分支删掉、"统一"成 captureImage 之后,每 1.5s 一轮
        //   18 连拍 = 每拍一个短命 capture stream ✗(仓档:alt-tab #5786/#5861,26 上旧 API
        //   每次 anew 一个 stream ✗)⇒ macOS 26.5 的「绕过无痕窗口选择器」权限门
        //   **每个 stream 起来都要一次授权** ⇒ 桌面弹窗叠了几十层 ✗✗✗
        //   教训:「同一把尺子」= 同一套**参数**(取景/尺寸/flags ✓),不是同一个**函数** ✗
        //   26 的新 API 是系统要求 ✗ 不能为了一致性省掉分支 ✗
        if #available(macOS 26.0, *) {
            let cfg = SCScreenshotConfiguration()
            cfg.width = pxW
            cfg.height = pxH
            cfg.showsCursor = false
            cfg.ignoreShadows = true                 // 与 live 的 ignoreShadowsSingleWindow 同义 ✓
            cfg.includeChildWindows = false          // 同一把尺子的 flags ✓
            return await withCheckedContinuation { (cont: CheckedContinuation<(CGImage?, String?), Never>) in
                let once = Once()
                SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: cfg) { output, error in
                    guard once.claim() else { return }
                    if let error {
                        cont.resume(returning: (nil, error.localizedDescription))
                    } else if let img = output?.sdrImage {
                        capturedSize = (img.width, img.height)
                        cont.resume(returning: (img, nil))
                    } else {
                        cont.resume(returning: (nil, nil))
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) {
                    guard once.claim() else { return }
                    cont.resume(returning: (nil, "SCK 回调超时(1.2s 未回)"))
                }
            }
        }
        let config = SCStreamConfiguration()
        config.width = pxW
        config.height = pxH
        config.showsCursor = false
        config.scalesToFit = false                 // 与 live 一致(同一把尺子连 flag 一起同源 ✓)
        config.ignoreShadowsSingleWindow = true    // 与 live 一致 ✓(影子才是"大灰边"真凶 ✓)
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        return await withCheckedContinuation { (cont: CheckedContinuation<(CGImage?, String?), Never>) in
            // **超时兜底**(2026-09-14 实机病;原 26 分支有、<26 没有 ⇒ 顺手补齐 ✓):
            // SCK 的回调可能永远不回来 ⇒ 整批拍图卡死。一次性旗票保证恰好 resume 一次 ✓
            let once = Once()
            Task {
                do {
                    let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    guard once.claim() else { return }
                    capturedSize = (img.width, img.height)
                    cont.resume(returning: (img, nil))
                } catch {
                    guard once.claim() else { return }
                    cont.resume(returning: (nil, error.localizedDescription))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) {
                guard once.claim() else { return }
                cont.resume(returning: (nil, "SCK 回调超时(1.2s 未回)"))
            }
        }
    }
}

/// 录屏权限未授权的跳过账:**每进程只喊一次**(sweep 5s 一轮,不设闸就刷屏)
nonisolated(unsafe) private var permissionSkipLogged = false

/// 快照"台上让位"的跳过账:同样**每进程只喊一次**(sweep/激活拍都指向 precapture,
/// 不设闸就每 1.5s 一行 ✗)。这一行是"台上那会儿快照为什么没更新"的答案,得留个字据 ✓
/// (2026-10-14 改口径:台上时只拒"全量重拍",冷窗/新窗照采 ✓;完全没冷窗可采时才走到这 ✓)
nonisolated(unsafe) private var liveSkipLogged = false

/// 卡片盒(像素)公式,由组装根(GlanceApp.init ✓)注入 —— 见 captureImage 里的说明 ✓
/// ⚠️ 必须在第一次预拍(启动首扫 0.8s ✓)之前接线 ✓
nonisolated(unsafe) var snapshotBoxProvider: ((WindowRecord) -> CGSize)?
private func logLiveSkipOnce() {
    guard !liveSkipLogged else { return }
    liveSkipLogged = true
    print("[T5] 面板在台上 ⇒ 快照只采冷窗/新窗,全量重拍让位(不与入场抢 WindowServer)")
}

/// `SCShareableContent` 的短命缓存:这个枚举**很贵**(要跟 WindowServer 打一轮),
/// AltTab 也是缓存复用同一份。1 秒新鲜度对"缩略图"这件事完全够。
private let shareable = ShareableCache()

private actor ShareableCache {
    private var cached: SCShareableContent?
    private var at = Date.distantPast

    func current() async throws -> SCShareableContent {
        if let cached, Date().timeIntervalSince(at) < 1.0 { return cached }
        let fresh = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        cached = fresh
        at = Date()
        return fresh
    }

    func clear() {
        cached = nil
        at = Date.distantPast
    }
}

/// 一次性旗票:保证一段回调链里**恰好只有一个**能继续(超时与真回调抢同一个位置)
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// 日志门:同一扇窗的失败只报第一次(访达等 SCK 截不了的窗会屡败屡试)
private actor FailureLog {
    private var seen: Set<CGWindowID> = []

    func note(_ line: String) { print(line) }

    func noteOnce(_ wid: CGWindowID, _ line: String) {
        guard seen.insert(wid).inserted else { return }
        print(line)
    }

    func reset() { seen.removeAll() }
}


/// 静帧色彩空间归一(与 `CardImageCache` 同一条纪律:卡片上的每一路图都必须是 sRGB)
enum SnapshotColorSpace {
    static func toSRGB(_ img: CGImage) -> CGImage? {
        let bgraInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let formatMask = CGBitmapInfo.alphaInfoMask.rawValue | CGBitmapInfo.byteOrderMask.rawValue
        if img.colorSpace?.name == CGColorSpace.sRGB,
           (img.bitmapInfo.rawValue & formatMask) == bgraInfo {
            return img
        }
        let w = img.width, h = img.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: bgraInfo) else {
            return nil
        }
        ctx.interpolationQuality = .none
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}
