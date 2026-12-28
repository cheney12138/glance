import AppKit
import Darwin
import GlanceCore
import QuartzCore

/// 帧间隔探针 —— 只在 `GLANCE_TRACE=1` 时挂上。
///
/// 为什么需要它:输入管线的毛病全在毫秒级,肉眼只能说出"有点掉帧";
/// 有 P50/P95/max + 长帧占比,才能分清两件完全不同的事:
///   · **每帧都慢**(P50 就 >16.7ms)→ 渲染/合成重(玻璃、阴影、全屏重绘)
///   · **偶发长帧**(P50 正常、max 大)→ 某一次回调里干了重活(枚举、截图、改窗框)
/// 这两种病的药方相反,先量再治。
final class FrameProbe: NSObject {
    static let shared = FrameProbe()

    /// 判定用的刷新率。**原来写死 60Hz(1.5/60 = 25ms)** ——
    /// 2026-09-15 用户问"跟我外接显示器刷新率有关系吗",顺势发现:在 120Hz 屏(如 ProMotion 的 XDR)上,
    /// 12–25ms 的卡顿会被这阈值**漏掉** ✗。改成按面板所在屏的实际刷新率判定:
    /// 60Hz → 25ms 算长帧;120Hz → 12.5ms 就算。
    /// **屏幕标称**刷新率 —— 只作两用:样本不足时的回落值 ✓ + 汇总行里的语境 ✓
    private var nominalFps: Double = 60
    /// 长帧阈值:**按实测节拍算**(纯函数在 `GlanceCore.FrameBudgetPolicy`,有单测 ✓)
    ///
    /// ⚠️ 2026-09-22 事故:原来是 `1.5 / 屏幕标称` ⇒ 内建 120Hz **标称**120,而接了外接屏之后
    ///    App 实际只拿到 60Hz 的节拍(§18 已知环境项)⇒ 每一帧 16.7ms 都 > 12.5ms 阈值
    ///    ⇒ 汇总打出「**长帧 661(99%)**」✗ —— **量尺自己说谎,而且说得很响**。
    ///    口径改正:节拍要**量出来**(低分位,既不被长帧抬高、也不被偶发快帧带跑)✓
    private var longFrame: Double { FrameBudgetPolicy.longFrameThreshold(intervals: intervals, nominalFps: nominalFps) }
    /// 实测节拍(ms),给汇总行做语境
    private var cadenceMs: Double { FrameBudgetPolicy.cadence(intervals: intervals, nominalFps: nominalFps) * 1000 }
    private var link: CADisplayLink?
    private var intervals: [Double] = []
    private var last: CFTimeInterval = 0
    private var label = ""
    /// 本轮探针开跑时的进程时刻(ms)—— 长帧直方图的事件对时锚点
    private var startUptimeMs: Double = 0
    private var preCAObserver: CFRunLoopObserver?
    private var postCAObserver: CFRunLoopObserver?
    private var runLoopWakeAt: CFTimeInterval = 0
    private var runLoopWakeCpu: Double = 0
    private var preCAEndAt: CFTimeInterval = 0
    private var maxBusyWall: Double = 0
    private var maxBusyPreCA: Double = 0
    private var maxBusyCA: Double = 0
    private var maxBusyCpu: Double = 0

    private static func currentThreadCpuSeconds() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000_000.0
    }

    private var enabled: Bool { isTraceEnabled }

    func start(on view: NSView, label: String) {
        guard enabled, link == nil, #available(macOS 14.0, *) else { return }
        self.label = label
        startUptimeMs = glanceUptimeMs()
        // 面板在哪块屏上,就按哪块屏的节拍判定(`maximumFramesPerSecond`,macOS 12+)
        nominalFps = Double((view.window?.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? 60)
        last = 0
        runLoopWakeAt = 0
        runLoopWakeCpu = 0
        preCAEndAt = 0
        maxBusyWall = 0
        maxBusyPreCA = 0
        maxBusyCA = 0
        maxBusyCpu = 0
        intervals.removeAll(keepingCapacity: true)
        // order = 1_500_000（早于 CoreAnimation `CA::Transaction::commit` 的 2_000_000）用来切分「事件/Swift 代码」与「CA 提交」
        let preObs = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            CFRunLoopActivity.beforeWaiting.rawValue,
            true,
            1_500_000
        ) { [weak self] _, _ in
            guard let self, self.runLoopWakeAt > 0 else { return }
            self.preCAEndAt = CACurrentMediaTime()
        }
        if let preObs {
            CFRunLoopAddObserver(CFRunLoopGetMain(), preObs, .commonModes)
            preCAObserver = preObs
        }
        let activities: CFRunLoopActivity = [.afterWaiting, .beforeWaiting]
        // order = 3_000_000（晚于 CoreAnimation `CA::Transaction::commit` 的 2_000_000），完整覆盖 SwiftUI 布局与提交耗时
        let obs = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, activities.rawValue, true, 3_000_000) { [weak self] _, activity in
            guard let self else { return }
            if activity.contains(.afterWaiting) {
                self.runLoopWakeAt = CACurrentMediaTime()
                self.runLoopWakeCpu = Self.currentThreadCpuSeconds()
                self.preCAEndAt = 0
            } else if activity.contains(.beforeWaiting), self.runLoopWakeAt > 0 {
                let now = CACurrentMediaTime()
                let cpuNow = Self.currentThreadCpuSeconds()
                let totalWall = max(0, now - self.runLoopWakeAt)
                let totalCpu = max(0, cpuNow - self.runLoopWakeCpu)
                let preWall = self.preCAEndAt > 0 ? max(0, self.preCAEndAt - self.runLoopWakeAt) : totalWall
                let caWall = self.preCAEndAt > 0 ? max(0, now - self.preCAEndAt) : 0
                if totalWall > self.maxBusyWall {
                    self.maxBusyWall = totalWall
                    self.maxBusyPreCA = preWall
                    self.maxBusyCA = caWall
                    self.maxBusyCpu = totalCpu
                }
                self.runLoopWakeAt = 0
                self.runLoopWakeCpu = 0
                self.preCAEndAt = 0
            }
        }
        if let obs {
            CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
            postCAObserver = obs
        }
        let l = view.displayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
    }

    /// 面板退场时收工,直接打一行结论(不给"跑完还得自己翻日志"的负担)
    func stop() {
        guard link != nil else { return }
        link?.invalidate()
        link = nil
        if let obs = preCAObserver {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), obs, .commonModes)
            preCAObserver = nil
        }
        if let obs = postCAObserver {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), obs, .commonModes)
            postCAObserver = nil
        }
        runLoopWakeAt = 0
        runLoopWakeCpu = 0
        preCAEndAt = 0
        maxBusyWall = 0
        maxBusyPreCA = 0
        maxBusyCA = 0
        maxBusyCpu = 0
        guard enabled, intervals.count > 5 else { intervals.removeAll(); return }
        // ★★ 2026-09-24 病例(用户实报「点空白处关面板响应很慢、指针 loading」):
        //   `longFrame`/`cadenceMs` 是**计算属性**,每取一次 = suffix(240)+filter+sorted 一套;
        //   原来直接写进下面 filter / for 的**逐元素条件**里 ⇒ 每帧各重算两遍 ⇒
        //   n 帧 = 2n 次"240 帧排序+数组分配",Debug 下 ≈0.7ms/帧 ⇒
        //   3324 帧那一局关面板时主线程同步卡 **2.37s**( BeachBall 就是它)✗
        //   ⇒ 各算一次存本地,闭包里只读常量 ✓。日志铁证:空窗时长 ≈ 帧数 × 0.7ms 线性。
        let threshold = longFrame
        let pace = cadenceMs
        let sorted = intervals.sorted()
        let pick = { (q: Double) -> Double in
            sorted[min(Int(Double(sorted.count) * q), sorted.count - 1)] * 1000
        }
        let long = intervals.filter { $0 > threshold }.count
        // **抖动**(2026-09-15 加):`长帧` 只回答"有没有打到一帧",分不清两种完全不同的观感 ——
        //   · 稳定 16.7ms(在高刷屏上"没打到 8.3ms",但节奏均匀 → 看着顺 ✓)
        //   · 忽 8.3 忽 16.7(judder → 肉眼明显抖 ✗)
        // 用户看到的"抖"永远是后者,所以补一个"偏离中位的幅度"(P90),单位 ms。
        let medv = sorted[sorted.count / 2]
        let jitter = intervals.map { abs($0 - medv) }.sorted()[min(Int(Double(intervals.count) * 0.9), intervals.count - 1)] * 1000
        // **长帧落在进程时间的哪些秒**(2026-09-19 改直方图):只报"有几帧"没法判断它是不是
        // 落在入场那 0.2s 里、还是均匀铺在整个滚动期 —— 前者是开场布局的账,后者是滚动路径
        // 的账。按秒聚堆,并给出探针起点的进程时刻(glanceUptimeMs 口径),可与
        // `[保温]` / `[T5]` 等事件流水逐秒对时
        var elapsed: TimeInterval = 0
        var bySecond: [Int: (count: Int, worst: Double)] = [:]
        for interval in intervals {
            if interval > threshold {
                let sec = Int(elapsed)
                let old = bySecond[sec] ?? (0, 0)
                bySecond[sec] = (old.count + 1, max(old.worst, interval * 1000))
            }
            elapsed += interval
        }
        let where_ = bySecond.isEmpty ? "" : " @" + bySecond.sorted { $0.key < $1.key }
            .map { pair -> String in
                String(format: "%d-%ds×%d(max %.0fms)", pair.key, pair.key + 1, pair.value.count, pair.value.worst)
            }
            .joined(separator: " ")
        // 判定基准**总是**标出来(带实测节拍)—— 读日志的人才知道这行是按多少毫秒的口径判的 ✓
        // 标称与实测差得远(>30%)时**大声说**:那就是"屏幕标称 120 但 App 只有 60"那种环境项 ✓
        let nominalMs = 1000 / max(nominalFps, 1)
        let mismatch = abs(pace - nominalMs) / nominalMs > 0.3
        let judge = String(format: " [按实测节拍 %.1fms 判定:>%.1fms%@]",
                           pace, threshold * 1000,
                           mismatch ? String(format: ";屏幕标称 %.0fHz ✗ 与实测不符", nominalFps) : "")
        // ★ 量尺自带语境（2026-09-21）：把**当前打开的重型开关**写进汇总行。
        //   为什么：A/B 对照时我们俩上一次就因为这个白跑一轮 —— 日志是**多进程交错追加**的，
        //   而时间戳是“进程内相对时间”⇒ 两趟之间**切不开**，只能看聚合值 ✗。
        //   现在每行汇总自带“我当时开着什么”⇒ 单行即可判定，不用重启当分界。
        let heavy = DebugFlags.heavySwitches.filter { $0.isOn }.map { $0.name.replacingOccurrences(of: "debug.", with: "") }
        let ctx = heavy.isEmpty ? "重型开关:无" : "重型开关:" + heavy.joined(separator: ",")
        DiagnosticRingBuffer.shared.attachFrameMetrics(
            frames: sorted.count,
            p50Ms: pick(0.5),
            p95Ms: pick(0.95),
            maxFrameMs: (sorted.last ?? 0) * 1000,
            longFramePct: Double(long) / Double(sorted.count) * 100
        )
        print(String(format: "[帧] %@ 共 %d 帧 | P50 %.1fms · P95 %.1fms · max %.1fms | 长帧 %d(%.0f%%) %@| 探针起点=%.0fms%@",
                     label, sorted.count, pick(0.5), pick(0.95), (sorted.last ?? 0) * 1000,
                     long, Double(long) / Double(sorted.count) * 100, where_, startUptimeMs, judge))
        print("[帧]   ↳语境 \(ctx)")
        if jitter > 1.5 { print(String(format: "[帧]   ↳节奏抖动 ±%.1fms(P90,中位 %.1fms)—— 均匀的慢看不出,忽快忽慢才是肉眼里的卡", jitter, medv * 1000)) }
        intervals.removeAll()
    }

    /// **选中变更打点**(2026-09-21):指针 hover **与键盘 Tab/←→** 换选中那一刻都记一下。
    /// 为什么需要它:整局帧账会把"偶尔那几下"冲淡(实测整局长帧只有 1%),而用户感觉到的
    /// 恰恰是"换选中那一下" ⇒ 要看的是**含那一下的几拍**,不是平均值。
    /// ⚠️ 教训(2026-09-21):这个点最初**只打在指针 hover**上 ⇒ 用户报的复现是
    ///   「tab 切到大象那一拍掉帧」⇒ 后面几轮量到的长帧全是指针那一路的,压根没量到他报的那一下 ✗
    ///   ⇒ 量尺要覆盖**用户实际的复现路径**,不是我们以为的那条。
    static var lastHoverMark: CFTimeInterval = 0

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        defer { last = now }
        guard last > 0 else {
            maxBusyWall = 0
            maxBusyPreCA = 0
            maxBusyCA = 0
            maxBusyCpu = 0
            return
        }
        let dt = now - last
        intervals.append(dt)
        // ★ 归因计数:**每一拍都取走**(不然计数会跨拍累积 —— 2026-09-21 实测把自己骗了一次:
        //   日志里出现"直播新帧 8",而 10fps 的一扇窗**不可能**在一拍里交 8 张 ⇒
        //   那是我自己攒出来的 ✗。现在:每拍取走、只在悬停窗口里打印。
        let live = MainActor.assumeIsolated { LivePreviewPool.shared.takeIngested() }
        var frameBusy = maxBusyWall
        var framePreCA = maxBusyPreCA
        var frameCA = maxBusyCA
        var frameCpu = maxBusyCpu
        if runLoopWakeAt > 0 {
            let curWall = max(0, now - runLoopWakeAt)
            if curWall > frameBusy {
                frameBusy = curWall
                framePreCA = curWall
                frameCA = 0
                frameCpu = max(0, Self.currentThreadCpuSeconds() - runLoopWakeCpu)
            }
        }
        maxBusyWall = 0
        maxBusyPreCA = 0
        maxBusyCA = 0
        maxBusyCpu = 0
        // 悬停后 320ms 内的每一拍都单独记一行（覆盖 260ms 退场/滑动弹簧）⇒ hover 的真实代价(含 SwiftUI 重建卡片/取图/布局/绘制)
        let sinceHover = now - Self.lastHoverMark
        if Self.lastHoverMark > 0, sinceHover < 0.32 {
            let busySuffix = dt * 1000 >= 22.0
                ? String(format: " · 主线程忙 %.1fms(前 %.1f · CA %.1f · CPU %.1f)",
                         frameBusy * 1000, framePreCA * 1000, frameCA * 1000, frameCpu * 1000)
                : ""
            // 读法:`+33.2ms (悬停后 8ms · 直播新帧 2)` ⇒ 这一拍确实在换卡面图 ✓;
            //       `… 直播新帧 0` 却慢 ⇒ 与收帧无关,去查布局/阴影/玻璃/重绘。
            glog(String(format: "[悬停拍] +%.1fms (悬停后 %.0fms · 直播新帧 %d)%@",
                        dt * 1000, sinceHover * 1000, live, busySuffix))
        }
    }
}

// MARK: - 120Hz 调查:A/B 对比(临时诊断,2026-09-21)

/// **同一个 App、同一块屏**,只差"窗口是谁":
///   A. 我们面板(NSHostingView,SwiftUI)
///   B. 同一 App 里临时开的一扇普通 NSView 窗口(同样的 borderless+nonactivating+.popUpMenu 配置)
/// 背景(实验结论,见对话记录):同样的窗口配置在**独立测试 App** 里能拿到 **120Hz** ✓,
///   而我们面板的 display link 只有 **60Hz** ✗ ⇒ 差别在本 App 内部 ⇒ 这个 A/B 用来定性:
///   · A=60,B=120 ⇒ 问题在"面板这扇窗 / 这个视图" ✓;
///   · A=60,B=60  ⇒ 问题是 **App 级**的(某个全局设置 / 某个东西压着帧率)✓。
@MainActor
final class HzCompare {
    static let shared = HzCompare()
    private var window: NSWindow?
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var a: [Double] = []      // A:面板
    private var b: [Double] = []      // B:临时普通窗口
    private var started = false

    /// 只在调试键打开时做一次:`defaults write com.cheney12138.macswitcher debug.hzProbe -bool true`
    static var enabled: Bool { DebugFlags.hzProbe }

    /// 面板上屏后调一次。`panelView` = 面板的内容视图(hosting view)
    func run(panelView: NSView) {
        guard Self.enabled, !started, #available(macOS 14.0, *) else { return }
        started = true
        let screen = panelView.window?.screen ?? NSScreen.main
        glog("[Hz] A/B 开始:面板屏标称 maxFps=\(screen?.maximumFramesPerSecond ?? -1)"
             + " 本地化名=\(screen?.localizedName ?? "?") 共 \(NSScreen.screens.count) 块屏")

        // A:面板自己的 display link
        let la = panelView.displayLink(target: self, selector: #selector(tickA(_:)))
        la.add(to: .main, forMode: .common)
        aLink = la

        // B:同 App 里临时开一扇"普通 NSView"窗口(配置与面板一致)
        let r = NSRect(x: (screen?.frame.minX ?? 0) + 80, y: (screen?.frame.minY ?? 0) + 80,
                       width: 420, height: 300)
        let w = NSPanel(contentRect: r, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        w.isFloatingPanel = true
        w.level = .popUpMenu
        w.backgroundColor = .clear
        w.isOpaque = false
        w.hasShadow = false
        w.hidesOnDeactivate = false
        w.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 300))
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.15).cgColor
        w.contentView = v
        w.orderFrontRegardless()
        window = w
        let lb = v.displayLink(target: self, selector: #selector(tickB(_:)))
        lb.add(to: .main, forMode: .common)
        bLink = lb

        // 1.6s 后收摊 + 打印
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in self?.report() }
    }

    private var aLink: CADisplayLink?
    private var bLink: CADisplayLink?

    @objc private func tickA(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if last > 0 { a.append((now - last) * 1000) }
        last = now
    }
    @objc private func tickB(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if bLast > 0 { b.append((now - bLast) * 1000) }
        bLast = now
    }
    private var bLast: CFTimeInterval = 0

    private func report() {
        aLink?.invalidate(); bLink?.invalidate()
        aLink = nil; bLink = nil
        window?.orderOut(nil); window = nil
        func s(_ v: [Double]) -> String {
            guard !v.isEmpty else { return "无回调" }
            let x = v.sorted(); let p50 = x[x.count / 2]
            return String(format: "n=%d P50 %.1fms(≈%.0fHz) min %.1f max %.1f",
                          x.count, p50, p50 > 0 ? 1000 / p50 : 0, x.first!, x.last!)
        }
        glog("[Hz] A 面板(hostingView): \(s(a))")
        glog("[Hz] B 同 App 普通 NSView 窗: \(s(b))")
        glog("[Hz] 结论: \(a.isEmpty || b.isEmpty ? "样本不足" : "见上两行")")
    }
}


/// 主线程心跳(只在主线程写,看门狗只读 ⇒ 一个 Int 的读写,不需要锁 ✓ 只用于"进没进"判断)
nonisolated(unsafe) private var heartbeat = 0
/// 已经就"这一次卡死"报过没(报一次就够,别刷屏 ✓)
nonisolated(unsafe) private var reportedStall = false

final class MainThreadWatchdog {
    static let shared = MainThreadWatchdog()
    private var ticking = false

    /// 起(幂等 ✓)。`stallSeconds` 之内没心跳就报一次 ✓
    func start(stallSeconds: Double = 4) {
        guard DebugFlags.mainThreadWatchdog, !ticking else { return }
        ticking = true
        // ① 主线程心跳:1s 一次(主线程一卡,这个定时器就停 ⇒ 心跳停 = 信号 ✓)
        let t = Timer(timeInterval: 1, repeats: true) { _ in heartbeat &+= 1 }
        t.tolerance = 0.25
        RunLoop.main.add(t, forMode: .common)
        glog("[诊断] 主线程看门狗:开(每秒一次心跳、不落盘;连续 \(Int(stallSeconds))s 没心跳才写一行 ✓)")
        // ② 看门狗线程:自己跑,主线程卡死也与它无关 ✓
        let thread = Thread {
            var last = heartbeat
            var still = 0.0
            while true {
                Thread.sleep(forTimeInterval: 1)
                if heartbeat == last {
                    still += 1
                    if still >= stallSeconds, !reportedStall {
                        reportedStall = true
                        DiagnosticRingBuffer.shared.recordWatchdogStall(seconds: still)
                        let pid = ProcessInfo.processInfo.processIdentifier
                        // ⚠️ 这一行**必须**走 glog:后台线程写文件不受主线程卡死影响 ✓
                        glog(String(format: "[卡死] 主线程 ≥%.0fs 没心跳(后台线程仍在跑)⇒ "
                                    + "立刻 `sample %d 3 -file /tmp/glance-hang.txt` 抓现场 ✓", still, pid))
                        // ★ **当场把栈抓下来**(2026-10-09 加):以前这里只写一句"请你去 sample"✗
                        //   —— 现场是**稍纵即逝**的(今天那三秒栈,是靠用户手快才抓到 ✓)
                        //   `sample` 是独立进程:主线程卡死不影响它;**不等**它结束(看门狗继续看着 ✓)
                        let sp = Process()
                        sp.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                        sp.arguments = ["\(pid)", "3", "-file", "/tmp/glance-hang.txt"]
                        try? sp.run()
                        // 落一个标记文件(万一日志通道也不通,至少有东西可查 ✓)
                        try? "\(Date()) 主线程卡住 \(still)s · pid \(pid)"
                            .write(toFile: "/tmp/glance-hang-marker.txt", atomically: true, encoding: .utf8)
                    }
                } else {
                    if still >= stallSeconds {
                        glog("[卡死] 主线程恢复(卡了约 \(Int(still))s)✓")
                        reportedStall = false
                    }
                    last = heartbeat
                    still = 0
                }
            }
        }
        thread.name = "glance-main-watchdog"
        thread.stackSize = 256 * 1024
        thread.start()
    }
}
