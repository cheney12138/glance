import AppKit
import Carbon.HIToolbox
import CoreGraphics
import GlanceCore

// MARK: - 三指点按唤起面板(钉住,不散场)

/// 三指点按 = 唤起面板,并且**这一局不散场**(没有键可松 ⇒ 一直留着,直到选一个/Esc/点外面)。
///
/// 为什么必须借私有框架:触控板的**原始触摸**不在 CGEvent 里 —— 三指点按既不是 `.gesture`,
/// 也不是鼠标事件;系统把它当"查词/拖移"的手势自己消费掉了。能看到"现在几根手指、按了多久"的
/// 唯一地方是 `/System/Library/PrivateFrameworks/MultitouchSupport.framework`
/// (MiddleClick 一类工具同一条路)。
///
/// ⚠️ 本机**三指拖移是开着的**(`TrackpadThreeFingerDrag = 1`,2026-09-17 实测),所以判据必须
/// 和拖移分得开。这里只用两条:**恰好三指** + **按下到抬起 ≤ 0.30s** —— 拖移天然要按住一段时间,
/// 点按天然是一碰就走。
/// 刻意**不看触摸坐标**:那个结构体的字段布局是反推来的,一旦猜错,位移永远算成离谱的大值,
/// 结果是"这个功能永远不触发" ✗。少一个判据,换来一个不会因为布局猜错而死掉的探针。
/// 代价:三指**快速**甩一下(拖移起手,<0.3s)会误开面板 —— 代价只是面板开了一下,点外面就散。
///
/// **失败即关门**:框架/符号/设备任一取不到 ⇒ 记一行日志、功能静默不可用,绝不拖垮 App。
/// 历史名字:它最早只认三指;T91 起 **3 与 4 指都归它判卷** ——
/// 按 maxTouches(这一整次按压里出现过的最大手指数)分派:3 = 唤起,4 = 唤起并直接进未启动环。
/// (改名的收益抵不过这轮的风险 ⇒ 名字保留,但这里写明它的真实职责。)
final class ThreeFingerTap {
    static let shared = ThreeFingerTap()
    private init() {}

    /// 设置项。**默认关**(新开关一律默认对齐 macOS:macOS 没有这个功能)。
    /// UserDefaults 直读 ⇒ 设置里一改立刻生效,不用重启(与 DoubleOptionTap 同一套约定)。
    static let defaultsKey = Keys.pointerThreeFingerTapPanel
    private var enabled: Bool {
        UserDefaults.standard.object(forKey: Self.defaultsKey) as? Bool ?? KeyDefaults.threeFingerTapPanel
    }

    static let defaultsKeyDoubleTap = Keys.pointerThreeFingerDoubleTapSwitch
    private var doubleTapEnabled: Bool {
        enabled && (UserDefaults.standard.object(forKey: Self.defaultsKeyDoubleTap) as? Bool ?? KeyDefaults.threeFingerDoubleTapSwitch)
    }

    /// 供组装根判断当前是否启用了「三指双击快速切换」（决定是否启用短延迟上屏以实现零闪屏快切）
    var isDoubleTapEnabled: Bool { doubleTapEnabled }

    /// 四指轻点(T91)= **直接进未启动环**。与三指那条同一条纪律:**默认关**
    /// (默认对齐 macOS:macOS 没有这个功能),而且**区分"没写过"与"写成 false"** ——
    /// `object(forKey:) as? Bool ?? false`:取不到 = 没写过 = 关,取到 false = 用户关掉了。
    /// (本机实测:系统没有占用"四指轻点"—— `TrackpadFourFingerTapGesture` 这个键根本不存在;
    ///  四指只有横扫/竖扫/捏合。见 design/入口槽-底部形态实验台.html 的记账。)
    static let defaultsKeyFour = Keys.pointerFourFingerTapLaunchRing
    private var enabledFour: Bool {
        UserDefaults.standard.object(forKey: Self.defaultsKeyFour) as? Bool ?? KeyDefaults.fourFingerTapLaunchRing
    }

    var onFire: (() -> Void)?
    /// 询问当前是否允许三指双击直接确认切换（主线程调用）
    var canConfirmDoubleTap: (() -> Bool)?
    /// 三指双击确认快速切回上一个应用（主线程调用）
    var onDoubleTapConfirm: (() -> Void)?
    /// 四指的落点:唤起 + 直接切到未启动环。接线在 GlanceApp,与 onFire 并排
    var onFireFour: (() -> Void)?
    /// 检测到未被 Stage 认领的多指系统滑动手势（如切桌面 / 调度中心）时触发（主线程调用，已节流）。
    var onSystemGestureActivity: (() -> Void)?

    // MARK: 自由排窗工作台上滑/下滑手势接线（由 App 层装配，不反向依赖 StageController）
    var isStageSwipeEnabled: (() -> Bool)?
    var isStageAppExposeSwipeEnabled: (() -> Bool)?
    var stageOverlayMode: (() -> StageOverlayMode)?
    var isStageVisible: (() -> Bool)?
    var stageSwipeRequiredFingers: (() -> Int)?
    /// 开启 Stage 上滑/下滑前的上下文拦截检查（主线程调用，返回非 nil 字符串表示拦截原因）。
    var shouldBlockStageSwipeOpen: (() -> String?)?
    var onStageSwipeEvent: ((StageSwipeEvent) -> Void)?

    /// 缓存 Stage 上滑/下滑配置，避免 120Hz 后台触控帧反复调用 `CFPreferencesCopyAppValue` / `UserDefaults`。
    /// 锁顺序严格独立，严禁在持有 `feedLock` 时获取 `stageConfigLock`。
    private struct StageSwipeConfig {
        var enabled: Bool = false
        var appExposeEnabled: Bool = false
        var requiredFingers: Int = 4
    }
    private let stageConfigLock = NSLock()
    private var cachedStageSwipeConfig = StageSwipeConfig()

    /// 在主线程安全刷新自由排窗工作台上滑/下滑配置缓存（启动、开关变更与唤醒时调用）。
    func refreshStageSwipeConfig() {
        feedLock.lock()
        let enabledCheck = isStageSwipeEnabled
        let appExposeEnabledCheck = isStageAppExposeSwipeEnabled
        let fingersCheck = stageSwipeRequiredFingers
        feedLock.unlock()

        let enabled = enabledCheck?() ?? false
        let appExposeEnabled = appExposeEnabledCheck?() ?? false
        let fingers = fingersCheck?() ?? NativeGestureTakeover.effectiveFingerCount()

        stageConfigLock.lock()
        cachedStageSwipeConfig = StageSwipeConfig(
            enabled: enabled,
            appExposeEnabled: appExposeEnabled,
            requiredFingers: fingers
        )
        stageConfigLock.unlock()
    }

    private func stageSwipeConfigSnapshot() -> (enabled: Bool, appExposeEnabled: Bool, requiredFingers: Int) {
        stageConfigLock.lock()
        defer { stageConfigLock.unlock() }
        return (
            cachedStageSwipeConfig.enabled,
            cachedStageSwipeConfig.appExposeEnabled,
            cachedStageSwipeConfig.requiredFingers
        )
    }

    // MARK: 拖移证据(2026-09-23 实锤后加,规格文档表二"一票否决"✓)
    //
    // 三指拖移被系统消费时会**合成 leftMouseDown**("按住左键移动" —— 这正是文字能被
    // 选中的机制),而真轻点不合成任何鼠标事件。误触实锤(日志 `[27900ms] 三指 237ms
    // 位移 norm=0.0251 size=0.6 → 唤起`):快速选词在**接触期间**就完成了拖移,抬手后
    // 没有 dragged 事件 ⇒ 事后撤销(`cancelIfDragStarted`)抓不到 ✗
    // ⇒ 判卷这一刻必须问:**这轮按压期间系统按下过鼠标没有**。
    // 采集口 = HotkeyTapCenter **已有的** `mouseTap`(`.listenOnly` + leftMouseDown,
    // 全天候在线)⇒ 零新框架 ✓。窗口 1.5s 的取舍记账见规格文档表二 ✓。
    private let dragEvidenceLock = NSLock()
    private var lastDragEvidenceAt: CFAbsoluteTime = 0
    private var lastMagnifyGestureAt: CFAbsoluteTime = 0
    static let dragEvidenceWindow: CFAbsoluteTime = 1.5
    static let stageSwipePostMouseUpCooldown: CFAbsoluteTime = 0.18
    static let stageSwipePostMagnifyCooldown: CFAbsoluteTime = 0.45

    /// HotkeyTapCenter 的 mouseTap(主线程)调:**≥2 指在板时**看到鼠标按下 ⇒ 记一笔证据。
    /// 物理点按(拇指按键)时若 ≥2 指搭在板上也会记 —— 那种时刻本就不该唤起面板,方向一致 ✓
    func noteMouseDownWhileTouching() {
        guard currentMaxTouching() >= 2 else { return }
        dragEvidenceLock.lock(); defer { dragEvidenceLock.unlock() }
        lastDragEvidenceAt = CFAbsoluteTimeGetCurrent()
    }

    /// contactFrame(MT 回调线程)判卷前取证据。写在主线程、读在回调线程 ⇒ 锁保护 ✓
    private func dragEvidencePending() -> Bool {
        dragEvidenceLock.lock(); defer { dragEvidenceLock.unlock() }
        guard lastDragEvidenceAt > 0 else { return false }
        return CFAbsoluteTimeGetCurrent() - lastDragEvidenceAt < Self.dragEvidenceWindow
    }

    /// 收到物理触控板系统 `.magnify` 缩放手势时置短冷却窗；若 Stage 跟手开启恰好已抢跑，立刻撤回取消。
    private func noteSystemMagnifyGesture() {
        let now = CFAbsoluteTimeGetCurrent()
        dragEvidenceLock.lock()
        lastMagnifyGestureAt = now
        dragEvidenceLock.unlock()

        let cancelIfOpen: () -> Void = { [weak self] in
            guard let self, self.stageOpenRoundActive else { return }
            self.feedLock.lock()
            let openKind = self.activeStageSwipeOpenKind ?? self.stageOpenKindOnMain
            let handler = self.onStageSwipeEvent
            self.feedLock.unlock()
            guard let openKind else { return }
            self.stageOpenBlockedThisRound = true
            self.stageOpenBlockedAt = now
            self.stageOpenRoundActive = false
            self.stageOpenKindOnMain = nil
            let cancelEvent: StageSwipeEvent = (openKind == .workbench) ? .cancelOpen : .cancelOpenExpose
            glog("[Stage手势] 检测到系统缩放手势(.magnify) ⇒ 立刻撤回本次开启(\(Self.stageSwipeEventLabel(cancelEvent)))")
            handler?(cancelEvent)
        }
        if Thread.isMainThread {
            cancelIfOpen()
        } else {
            DispatchQueue.main.async(execute: cancelIfOpen)
        }
    }

    private func activeMagnifyEvidenceForStageSwipe() -> Bool {
        dragEvidenceLock.lock(); defer { dragEvidenceLock.unlock() }
        guard lastMagnifyGestureAt > 0 else { return false }
        let dt = CFAbsoluteTimeGetCurrent() - lastMagnifyGestureAt
        return dt >= 0 && dt <= Self.stageSwipePostMagnifyCooldown
    }

    /// Stage 上滑/下滑开启专用的拖拽检测：仅在拖拽仍在进行（鼠标未抬起且未超安全 TTL）
    /// 或刚抬起 ≤ 0.18s 的极短冷却窗口内拦截，避免拖完窗 300ms+ 后的正常四指上下滑被误拦。
    private func activeDragEvidenceForStageSwipe() -> Bool {
        dragEvidenceLock.lock(); defer { dragEvidenceLock.unlock() }
        guard lastDragEvidenceAt > 0 else { return false }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastDragEvidenceAt < Self.dragEvidenceWindow else { return false }
        if lastSystemMouseUpAt <= lastDragEvidenceAt {
            return true
        }
        return now - lastSystemMouseUpAt <= Self.stageSwipePostMouseUpCooldown
    }

    // MARK: 拖后宽限(2026-09-25,用户裁定「任何时候三指都应该是唤起手势」)
    //
    // 刚拖完(鼠标刚抬起)的一小窗里,系统会抢着把下一发三指认成拖移 —— 那一下"点击/小拖"
    // 反正收不回来,面板照给(判卷见 `TapRound.judge` 的 postDragGrace)。
    // 与"快速选词"的区分点:**前序拖拽** —— 选词的按压开始前没有刚抬起的鼠标,
    // 拖完边框再点的那一发有 ✓。所以记的是**鼠标抬起**时刻,不是按下。
    private var lastSystemMouseUpAt: CFAbsoluteTime = 0
    /// 拖后宽限的窗口:鼠标抬起多久之内的下一发按压算"刚拖完"
    static let postDragGraceWindow: CFAbsoluteTime = 0.8

    /// HotkeyTapCenter 的 mouseTap(主线程)调:左键抬起 ⇒ 记一笔(不设手指数门禁,
    /// 拖边框/拖窗口都是单指操作,抬起时板上根本没有第二根手指 ✓)
    func noteMouseUp() {
        dragEvidenceLock.lock(); defer { dragEvidenceLock.unlock() }
        lastSystemMouseUpAt = CFAbsoluteTimeGetCurrent()
    }

    /// contactFrame(回调线程)判卷前问:这轮按压是不是"刚拖完"开始的
    /// (鼠标抬起 < 按压起点 < +0.8s;`pressStart` = now − 整轮时长 ✓)
    private func postDragGracePending(pressStart: Double) -> Bool {
        dragEvidenceLock.lock(); defer { dragEvidenceLock.unlock() }
        guard lastSystemMouseUpAt > 0 else { return false }
        let gap = pressStart - lastSystemMouseUpAt
        return gap > 0 && gap < Self.postDragGraceWindow
    }

    // MARK: 私有框架的接口(反推布局,只读 state 一个字段)

    private struct MTPoint { var x: Float = 0; var y: Float = 0 }
    private struct MTVector { var pos = MTPoint(); var vel = MTPoint() }
    private struct Finger {
        var frame: Int32 = 0
        var timestamp: Double = 0
        var identifier: Int32 = 0
        var state: Int32 = 0        // 4 = 正在触摸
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

    /// 首参是 `MTDeviceRef`(64 位指针;此前写成 `Int32` 并忽略,导致双触控板共用同一账本 ✗)。
    private typealias ContactCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32

    // MARK: T91 表二:手势的**位移**判据(先量后定,规格见 design/gesture-session-spec.md)
    //
    // 为什么要有它:2026-09-17 用户实测「四指**上下滑也会唤出环**」—— 判据里刻意没有坐标
    // (怕反推的结构体布局猜错、整个探针当场死掉),代价就是"滑"和"点"分不开。
    // 现在这个代价已经付过,改用位移判据;**阈值不猜,先量**:这一步只记账,不改行为。
    //
    // 同时量两套坐标(normalized 与 absolute)—— 反推布局若错,其中一套会给出荒唐值,
    // 一眼就能看出来该信哪一套。
    // ⚠️ 第一版量错了(记在这里,别再犯):量的是"所有触摸点的**包围盒**" —— 而轻点也有 3–4 根
    // 手指**张在**触控板上,包围盒天生就大(实测 abs≈50–66 = 手指之间的张开距离),
    // 于是"点"和"滑"分不开。正确的量是:**每根手指离开它落点时走了多远**(按 fingerId 跟踪)。
    /// T91 表二:**3 与 4 指都要过"位移"这一关**。阈值来自实测:
    ///   真轻点   norm≈0.002–0.007(2026-09-18 又量一轮:0.0023–0.0060,口径不变)
    ///   三指拖移 norm≈0.11–0.30(短拖)  0.13–0.55(长拖/滑动)
    /// ★ 2026-09-18 从 0.08 收窄到 0.03(用户实报「操作着操作着就出现了」):
    ///   0.08 时代,"短拖"(拖一下窗、小距离选字,位移 0.05–0.08)会压线判成轻点唤起面板
    ///   —— 正是"容易误触"的真身。0.03 对真轻点仍有 **4 倍**余量,0.05+ 的拖动全拒。
    ///   (LumaRing 的 TapRecognizer 用 0.025/0.035,同一量级 —— 佐证这个量级是对的。)
    ///
    /// ⚠️ 病例(别再犯):第一版**只给四指**加,理由写的是"三指的横扫/竖扫在系统里都是关的"——
    /// **漏查了一个键**:`TrackpadThreeFingerDrag = 1`(**三指拖移开着**,用户天天在用:拖窗、选字)。
    /// 于是"拖窗"的那种快速三指被我们判成了轻点 ⇒ 用户实报「三指滑动改坏了」。
    /// 教训:查"系统占用了什么手势"时,要把**拖移(Drag)**和**轻扫(Swipe)**两类键都过一遍。
    /// 阈值**只有一处**(`TapRound.Policy`)✓ —— App 侧不再抄第二份 ✗
    static var maxMove: Float { TapRound.Policy.standard.maxMove }
    static var maxDuration: Double { TapRound.Policy.standard.maxDuration }

    private var started = false
    /// 当前是否由 `--multitouch-helper` 独立子进程承接多点触控采集。
    private var usingHelperProcess = false
    private var helperCallbacksConfigured = false
    private let helperClient = MultitouchHelperClient()
    /// 供顶层诊断采集器读取多指通道是否在线。
    var isDiagnosticActive: Bool {
        feedLock.lock()
        defer { feedLock.unlock() }
        return started
    }
    /// 睡醒/屏变化的重挂只装一次 ✓
    private var observing = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []
    /// 真硬件触控板活动监听（滚动/压感/手势；仅用于 MT 投递死亡检测，彻底排除外接鼠与跨屏键鼠软件误判 ✓）
    private var trackpadActivityMonitor: Any?
    /// 上次挂设备的时刻(久闲后的第一次唤起会用它做自愈判据 ✓)
    private var lastAttachAt: CFAbsoluteTime = 0
    /// 辅助进程最近一次重挂的原因（用于 `onDeviceSummary` 到来时更新 `reviveAttachAt`）
    private var pendingHelperReviveReason: String?
    /// 辅助进程最近一次收到心跳的时间戳（受 `attachStateLock` 保护）
    private var lastHelperHeartbeatAt: CFAbsoluteTime = 0
    /// 低频心跳看门狗定时器（15s 周期 / 3s leeway，休眠期间暂停，受 `attachStateLock` 保护）
    private var heartbeatWatchdogTimer: DispatchSourceTimer?
    private static let heartbeatWatchdogIntervalSeconds: Int = 15
    private static let heartbeatTimeoutSeconds: CFAbsoluteTime = 10.0
    /// 系统是否处于睡眠中（受 `attachStateLock` 保护，防止休眠唤醒瞬间误判心跳超时）
    private var systemIsSleeping = false
    /// `deviceSummary(total: 0)` 退避重连状态（受 `attachStateLock` 保护）
    private var zeroDeviceRetryCount = 0
    private var zeroDeviceRetryWork: DispatchWorkItem?
    private static let zeroDeviceRetryDelays: [TimeInterval] = [5.0, 15.0, 30.0, 60.0]
    /// 上次发起"投递死亡"重挂的时刻(独立冷却 60s,不被睡醒/屏变/补挂阻塞 ✓)
    private var lastDeadReviveAttemptAt: CFAbsoluteTime = 0

    /// **重挂设备的专用串行队列**(2026-10-09 病例:app 卡死 · 99% CPU · 连 ⌘Tab 都没了 ✗)
    ///
    /// 采样铁证(用户实报「什么都没干, 又卡死了」,pid 13277):
    ///   `HotkeyTap.handleMouse → ThreeFingerTap.reviveIfFramesDead() → attachDevices(reason:)`
    ///   `→ MTDeviceStop → usleep → __semwait_signal`
    ///   —— 3 秒采样的 **2527 个样本全停在最后那一行** ✗(不是慢,是**不返回** ✓)
    /// ⇒ `MTDeviceStop` 在"已成死挂"的设备句柄上会长时间不返回 ✗,而它原来跑在
    ///   **主线程的事件回调里** ⇒ 主线程整个卡住 ⇒ 面板/热键/⌘Tab 全哑、CPU 100% ✓
    ///   ⚠️ 在 CGEventTap 回调里阻塞是最坏的一处:回调不返回,**系统键盘投递都会排队** ✗
    /// ⇒ 凡 `MT*` 这类平台调用**一律挪到这条队列**;主线程只投递意图 ✓
    ///   (它只碰 `attachedDevices`/`lastAttachAt`,与喂帧路径不共享状态 ⇒ 不需要 `feedLock` ✓)
    private let attachQueueLock = NSLock()
    private var attachQueue = DispatchQueue(label: "glance.tap.attach")
    private let attachStateLock = NSLock()
    private var attachInFlight = false
    /// 这一条重挂是什么时候投递的 + 它属于哪一代(卡死换队列时用 ✓)
    private var attachStartedAt: CFAbsoluteTime = 0
    private var attachGeneration = 0
    /// 卡多久算"楔住" ⇒ 弃用旧队列、换新队列重试 ✓
    ///
    /// ★★ 2026-10-09 病例(用户:「三指又无法唤起了…用内建触摸板就会出现」):
    ///   日志铁证:`[5769682ms] 重挂开始(点击但 17s 无帧(投递死亡))` 之后 ——
    ///   ① **再没有一句「挂载」**(= `MTDeviceStop` 至今没返回 ✗)
    ///   ② 之后的 2459 条事件里**没有一条来自触点层** ⇒ 触投递一直是死的 ✗
    ///   ③ `attachInFlight` 就此**永远为 true** ⇒ 久闲/睡醒/屏变化全都被丢掉 ⇒ 再也回不来 ✗
    ///   (上一版把平台调用挪出主线程是对的 ✓ —— app 不再卡死 ✓;但它把"卡住"变成了"静默死" ✗)
    /// ⇒ 加一个"楔住"判据:超过这个秒数仍没有完成 ⇒ 换一条新串行队列重试 ✓
    ///   (旧的卡在那条队列上无害 —— 反正它永远不返回 ✓;新队列仍保"一次只跑一个" ✓)
    /// ⚠️ 记账(已知风险):重试仍是**先拆后挂** ✓;若那条卡死的调用只是"半途"(拆到一半),
    ///   新一次可能对某个设备**重复注册**(症状 = 手指数翻倍 ✗)。权衡:比"永久静默"可接受 ✓
    ///   —— 若真出现"手指数翻倍",先看日志里那两句 `重挂开始/⚠️ 卡住`,再定是否改成"只 register" ✓
    static let attachWedgeSeconds: CFAbsoluteTime = 6

    /// ★★ 2026-10-10 病例(用户「三指突然无法唤起了」):上一版那条"楔住重试"变成了**无限循环** ✗
    /// ```
    /// 880411ms  重挂开始(点击但 3s 无帧(投递死亡))
    /// 951934ms  ⚠️ 上一次重挂卡住 ≥6s ⇒ 换新队列重试 ✓   ← 之后**永远等不到"挂载"** ✗
    /// 985552ms  ⚠️ 重试 … → 又卡住 ✗                    ← 6 秒一轮,连了 **60+** 次 ✗✗
    /// ```
    /// ⇒ 两个病:① `MTDeviceStop` 在这台机器上**每次都不返回**(不是偶发 ✓)⇒ 重试的那条路
    ///      必然重蹈覆辙 ✗;② 无限重试 ⇒ 攒了一堆卡死线程、日志刷屏,而触控**一次都没回来** ✗
    /// ⇒ 口径:① 重试**有预算**(连试 3 次就停,不再自动试 ✓,并明确告诉用户怎么恢复 ✓);
    ///          ② 重试**只走轻量路**:不再调 `MTDeviceStop` ✗,只把当前设备重新
    ///             `register + start`(它不碰那个卡死的调用 ✓)—— 成功就重置预算 ✓
    private var attachWedgeRetries = 0
    static let attachWedgeMaxRetries = 3
    /// 上一次重挂**走到头**(register+start 都成功)的时刻 —— 保留用于诊断 ✓
    private var attachSucceededAt: CFAbsoluteTime = 0
    /// 上一次专门为"投递死亡"发起重挂并走到头的时刻 —— **必须晚于 `lastFrameAt`** 才说明重挂真的失败 ✓
    private var reviveAttachAt: CFAbsoluteTime = 0
    /// 进程启动时刻 —— 冷启动 60s 内绝不自动重启，防打转 ✓
    private let launchedAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    /// 在可见窗口打开期间是否已记录过一次"暂缓自动重启"提示
    private var deferredRelaunchNotice = false
    /// 点击后延迟 0.35s 复查：避免从键盘回到触控板刚按下那一拍误判“无帧”而狂调 `MTDeviceStart` ✓
    private var reviveVerifyWork: DispatchWorkItem?
    /// 最近一次"睡醒 / 屏参数变化"的时刻 —— 判"投递已死"时先让驱动缓一缓(见 `reviveIfFramesDead`)
    private var lastWakeAt: CFAbsoluteTime = 0
    /// **MT 投递整体已死**(2026-10-11 病例,见 `reviveIfFramesDead` 里的那段)
    private var mtDeliveryDead = false
    /// ★★ 2026-10-14:「MT 投递整体已死」时**自动重启自己** ✓
    ///
    /// 为什么需要它(用户原话:「那用户不是也会出现这个问题? 那还做个屁功能」✓):
    ///   · 这个状态是**系统那一侧**卡住(Multitouch 驱动),App 怎么 register/start 都唤不回帧 ✗
    ///   · 2026-10-14 试过"换 IOHID 共享直读"⇒ 本机实测**收不到任何多点报文** ✗
    ///     (厂商页 0xFF00 的 8 个接口全挂上,8 秒 0 包;要收就得 seize ⇒ 系统失去触控板 ✗✗)
    ///     ⇒ 报告在 `docs/手势-输入源-IOHID-可行性.md` ✓
    ///   · 只剩一条路:**重开进程**(唯一被验证有效的恢复手段 = 重启 Glance ✓)
    ///     ⇒ 那就让 App 自己重启,别把这件事丢给用户 ✓
    ///
    /// 做法:用一个**游离的 shell** 先睡 1 秒再拉起新实例,然后本进程干净退出 ✓
    ///   (不能先 open 再退出:本仓有单实例闸 ⇒ 新实例会被老实例挤掉 ✗;
    ///    也不能用强杀:会跳过"归还原生热键"✓)
    /// 防打转:滚动窗口内最多自动重启 3 次。
    ///
    /// ★★ 2026-10-23(用户第三次报「三指又失灵了」):原来是"10 分钟最多一次" ——
    ///   实测**一次重启就能救回**(日志:重启后 6s 就又有触点帧了 ✓),
    ///   但那次机会如果已经被上一条命用完,本次就**沉默地放弃**,用户只觉得"又失灵了"✗
    ///   ⇒ 改成滚动窗口内最多 3 次;真的连续 3 次都救不回(驱动彻底卡死)才停手,
    ///     并且**明确写出**怎么人工恢复 ✓
    static func autoRelaunchIfNeeded(reason: String) {
        let key = "tap.autoRelaunchLog"
        let now = Date().timeIntervalSince1970
        var log = (UserDefaults.standard.array(forKey: key) as? [Double] ?? [])
            .filter { now - $0 < 600 }          // 只留 10 分钟内的
        if log.count >= 3 {
            glog("[指点按] ⚠️ 10 分钟内已自动重启 3 次仍救不回 ⇒ **三指暂时不可用**"
                 + "(多触点驱动卡死,系统侧问题)。恢复办法:重启 Glance,仍不行就合盖再开 / 重启系统 ✓")
            return
        }
        log.append(now)
        UserDefaults.standard.set(log, forKey: key)
        let path = Bundle.main.bundlePath
        let oldPID = ProcessInfo.processInfo.processIdentifier
        glog("[指点按] ⇒ 自动重启 Glance(\(reason)):等待旧进程退出(pid=\(oldPID))后拉起新实例 ✓")
        let t = Process()
        t.executableURL = URL(fileURLWithPath: "/bin/sh")
        t.arguments = [
            "-c",
            "pid=$1; app=$2; i=0; while kill -0 \"$pid\" 2>/dev/null && [ $i -lt 40 ]; do sleep 0.1; i=$((i+1)); done; /usr/bin/open -n \"$app\"",
            "glance-relaunch",
            String(oldPID),
            path
        ]
        do {
            try t.run()
            // 仅在自重启 helper 确实已启动后，才在退出期保留原生 Dock 接管态，避免 1 秒内连续两次 killall Dock 闪菜单栏 ✓
            NativeDockTakeover.markSelfRelaunching()
        } catch {
            glog("[指点按] ⚠️ 无法拉起自重启 helper：\(error.localizedDescription)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NSApp.terminate(nil)     // 干净退出:原生热键归还会照常跑 ✓
        }
    }

    /// 上一个**触点帧**的时刻 —— "久闲后自愈"的判据 ✓(回调线程写、主线程读,只当一个时间戳用 ✓)
    private var lastFrameAt: CFAbsoluteTime = 0

    /// **久闲之后第一次按触发键 ⇒ 把设备重挂一遍**(不依赖"有帧进来" ✓)。
    ///
    /// 病例(2026-09-25 用户实报):合盖一夜后**三指/四指全哑**,而 ⌘Tab 照常 ✓
    /// 自愈为什么没生效:原来那条"账本 1.0s 未收口"的补丁住在**喂帧路径**里 ✗
    /// ⇒ 回调死了 ⇒ **一帧都不来** ⇒ 它永远不会被触发 ✓(他记的"卡 40 多小时"是账本卡住,
    ///   那是另一半;这一半是"根本没帧" ✓)
    /// 判据:距上一帧 > `debug.tapReattachIdleMin` 分钟(默认 30 ✓ 设 0 = 关 ✓)
    ///   —— 正常使用中永不成立(滑动/打字时帧一直在 ✓),只有"长时间没碰触控板"才会 ✓
    func recoverIfStale() {
        let idleMin = DebugFlags.tapReattachIdleMin
        guard idleMin > 0 else { return }
        // ⚠️ 判据只看"距上次**挂载**多久" ✗ 不要看"距上一帧":
        //   第一次实现用 lastFrameAt —— 实机一测**不触发** ✗ 因为**鼠标设备也在吐帧**
        //   (设备列表里不只有触控板 ✓)⇒ 时间戳被一路刷新 ⇒ 永远不到 30 分钟 ✓
        //   改成只看挂载时刻:久闲后的第一发触发键重挂一次(注册是亚毫秒级 ✓ 很便宜 ✓)
        let now = CFAbsoluteTimeGetCurrent()
        attachStateLock.lock()
        let since = lastAttachAt
        attachStateLock.unlock()
        let age = now - since
        guard age > Double(idleMin) * 60 else { return }
        feedLock.lock()
        let frameAt = lastFrameAt
        feedLock.unlock()
        // 此刻触控板仍在正常吐帧 ⇒ 通道活得好好的，不必白拆活句柄 ✓
        guard frameAt == 0 || now - frameAt > 5.0 else { return }
        attachDevices(reason: String(format: "久闲 %.0f 分钟后自愈", age / 60))
    }

    /// **真硬件触控板活动（滚动/压感/手势）但久无触摸帧 ⇒ 投递死亡铁证,当场重挂**。
    /// ★★ 2026-11-28 病例修复（外接鼠 / 跨屏键鼠共享工具频繁误杀自重启 + 菜单栏黑闪）：
    ///   旧版挂在 `HotkeyTap.handleMouse(.leftMouseDown)` 上，错误假设「鼠标设备也吐 MT 帧」✗——
    ///   只有 Apple Magic Mouse 吐 MT 帧；普通外接鼠（Logitech/Razer 等）与跨屏键鼠软件（Synergy/Deskflow/
    ///   ShareMouse 等）的左键点击**零 MT 帧**，只要此前碰过或掌缘蹭过一次 MacBook 触控板，随后用外接鼠点几下就会被判
    ///   「MT 投递整体已死」并强行自重启（一晚误重启 25 次，每次退出/重启触发 `killall Dock` 令菜单栏闪黑）。
    ///   ⇒ 现仅由 `trackpadActivityMonitor` 确认是**真物理触控板硬件事件**（精密触控滚动 / Force Touch 压感 /
    ///      触控板手势，且 `eventSourceUnixProcessID == 0`）时才调用，对外接鼠与跨屏键鼠 0 误伤 ✓；
    ///      同时不再依赖 `frameAt > 0`（合盖启动后开盖首次用触控板也能兜底），且与睡醒/屏变/解锁重挂解耦冷却 ✓。
    func reviveIfFramesDead() {
        let stageCfg = stageSwipeConfigSnapshot()
        let stageEnabled = stageCfg.enabled || stageCfg.appExposeEnabled
        guard isDiagnosticActive, enabled || enabledFour || stageEnabled else { return }
        let now = CFAbsoluteTimeGetCurrent()
        feedLock.lock()
        let frameAt = lastFrameAt
        let revivedAt = reviveAttachAt
        let alreadyDead = mtDeliveryDead
        let alreadyNoticed = deferredRelaunchNotice
        feedLock.unlock()
        let silence = now - frameAt
        // ★★ 2026-10-11 病例(用户「三指又死机了」):今天这局把它走完了 ——
        //   ```
        //   31516506ms  重挂开始(点击但 106s 无帧(投递死亡))
        //   31566395ms  ⚠️ 卡住 ≥6s ⇒ 换新队列重试 ✓
        //   31566395ms  挂载 2 个设备(… · **轻量路(不拆旧 ✓)**)   ← 重挂**成功**了 ✓
        //               ✗ 但之后 **15 小时零触点帧** ⇒ 每几十秒白重试一轮 ✗✗
        //   ```
        //   ⇒ 结论:**多触点驱动那一侧卡住时,App 怎么 register/start 都唤不回帧** ✗
        //     上一版只认"重挂卡住",认不出"重挂成功却没帧" ⇒ 既救不了、又刷了 15 小时日志 ✗
        //   口径:重挂成功过、而 3s 内仍一条触点帧都没有 ⇒ 判"MT 投递整体已死" ⇒ **停手** ✓
        //     (不再投递重挂 —— 免得攒线程与刷屏 ✓;真恢复了(又有帧)会自动把旗标放下 ✓)
        // ★★ 2026-10-20(用户:「怎么有时候莫名其妙地自己重启」):判"投递已死"加两道刹车。
        //   ① **睡醒/换屏后的宽限 15s**:驱动醒来要缓几拍才吐帧,原来 3s 就宣判 ⇒ 一开盖就重启 ✗
        //   ② 静默阈值 3s → **8s**:真死的时候不会差这几秒 ✓
        // ★★ 2026-11-22 修复(用户实报「在设置面板里操作好像会崩溃,重启了好几次了」):
        //   收紧口径:① 必须是本次静默**之后**实际执行过投递死亡重挂(`reviveAttachAt >= lastFrameAt`)
        //   且重挂完成 ≥3s 仍无任何新帧;② 本 App 在前台或任一可见窗口打开期间,**绝不**自动重启,
        //   启动后 60s 内也不自动重启 ✓。
        // ★★ 2026-11-22 二修:
        //   ① 判"窗口打开"显式排除状态栏窗口(`.statusBar` / `NSStatusBarWindow`),只认前台交互/设置引导/切换面板;
        //   ② 触控板活动若距上一帧 > 5s,先延后 0.35s 复查:只要这次操作本身带来了触点帧就不做无谓重挂 ✓。
        let wakeGrace = now - lastWakeAt
        if revivedAt > 0, revivedAt >= frameAt, now - revivedAt >= 3.0,
           silence > 8.0, wakeGrace > 15 {
            if isUsingHelperProcess() {
                feedLock.lock()
                let shouldLog = !mtDeliveryDead
                mtDeliveryDead = true
                reviveAttachAt = 0
                feedLock.unlock()
                if shouldLog {
                    glog("[指点按] ⚠️ 辅助进程重挂后 ≥3s 仍无触点帧（不重启主进程，60s 冷却后随下次触控板活动继续重试）")
                }
                return
            }
            let uiOpen = Self.hasInteractiveWindowOpen()
            if uiOpen {
                if !alreadyNoticed {
                    feedLock.lock()
                    deferredRelaunchNotice = true
                    feedLock.unlock()
                    glog("[指点按] ⚠️ 重挂已成功但仍无触点帧,因当前有窗口打开(设置/引导/面板),暂缓自动重启以免打断操作")
                }
                return
            }
            if now - launchedAt < 60 { return }
            if !alreadyDead {
                feedLock.lock()
                mtDeliveryDead = true
                feedLock.unlock()
                glog("[指点按] ⚠️ 重挂已成功(register+start ✓)但 3s 内仍无任何触点帧"
                     + " ⇒ **MT 投递整体已死**(多触点驱动那一侧卡住,App 救不了)"
                     + " ⇒ 停止重试 + **自动重启自己**(用户不再需要手动重启 ✓)")
                Self.autoRelaunchIfNeeded(reason: "MT 投递整体已死")
            }
            return
        }
        // 睡醒/拔屏/解锁后给驱动 5s 缓冲，避免刚完成系统重挂立刻叠加第二次重挂 ✓
        guard wakeGrace > 5.0 else { return }
        attachStateLock.lock()
        let sinceDeadRevive = lastDeadReviveAttemptAt
        attachStateLock.unlock()
        guard silence > 5.0, now - sinceDeadRevive > 60, reviveVerifyWork == nil else { return }
        let triggeredAt = now
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reviveVerifyWork = nil
            self.feedLock.lock()
            let latestFrameAt = self.lastFrameAt
            self.feedLock.unlock()
            // 这次触控板活动前后确实收到了新帧 ⇒ 只是静默了一会儿,无需重挂 ✓
            guard latestFrameAt < triggeredAt - 0.15 else { return }
            let now2 = CFAbsoluteTimeGetCurrent()
            let verifiedSilence = now2 - latestFrameAt
            self.attachStateLock.lock()
            let sinceLast = self.lastDeadReviveAttemptAt
            guard verifiedSilence > 5.0, now2 - sinceLast > 60 else {
                self.attachStateLock.unlock()
                return
            }
            self.lastDeadReviveAttemptAt = now2
            self.attachStateLock.unlock()
            let silenceText = latestFrameAt > 0 ? String(format: "%.0fs静默", verifiedSilence) : "启动至今无帧"
            DiagnosticRingBuffer.shared.recordThreeFingerRevive()
            self.attachDevices(reason: "触控板操作后仍无帧(\(silenceText)·投递死亡)")
        }
        reviveVerifyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    /// 仅当真正有设置/引导/速查/权限/面板窗口可见或本 App 激活时才算"正在操作 UI"(排除常驻 `NSStatusBarWindow`) ✓
    private static func hasInteractiveWindowOpen() -> Bool {
        MainActor.assumeIsolated {
            if NSApp.isActive { return true }
            return NSApp.windows.contains { w in
                guard w.isVisible, w.alphaValue > 0.01 else { return false }
                if w.level == .statusBar { return false }
                let cls = String(describing: type(of: w))
                if cls.contains("StatusBar") || cls.contains("MenuBar") { return false }
                return w.canBecomeMain || (w is NSPanel && w.frame.width > 10 && w.frame.height > 10)
            }
        }
    }
    /// **按多点设备硬件 ID (`MTDeviceGetDeviceID`) 独立维护的按压账本**(2026-11-20 病例修复):
    /// 内建触控板 + 外接 Magic Trackpad 同时挂着时,原来所有设备共用同一个 `press`:
    /// A 板上压着物品/掌缘/幽灵触点(日志铁证:major≈16.1–17.4)会永久污染共享账本、每秒触发
    /// 1.0s 未收口,导致在 B 板上干净三指/四指点按也全被拒成「触点太大」,且双设备帧交错会把
    /// 单次点按拆成间隔 15ms 的连续多次判卷 ✗。按硬件 ID 分账后两块板彻底隔离、互不污染 ✓。
    private var presses: [UInt64: Press] = [:]
    /// 按设备隔离的自由排窗工作台上滑/下滑状态机（key = `String(deviceKey)`）。
    private var stageSwipeDetectors: [String: StageSwipeDetector] = [:]
    /// 当前轮已被 Stage 上滑/下滑认领的设备集合，抬手前持续抑制 `TapRound` 判卷，防止误发轻点。
    private var stageSwipeSuppressedDevices: Set<String> = []
    /// 当前持有活跃 Stage 手势的设备 key（多触控板并发时禁止竞争设备抢占/打断）。
    private var activeStageSwipeDeviceKey: String?
    /// 当前正在进行的 Stage 跟手开启方向（用于断连/剪枝/停用时精准补发 `.cancelOpen` / `.cancelOpenExpose`）。
    private enum StageOpenKind {
        case workbench
        case expose
    }
    private var activeStageSwipeOpenKind: StageOpenKind?
    /// 非 Stage 多指系统手势起手锚点（按设备隔离）与节流时间戳（受 `feedLock` 保护）。
    private var gestureMotionAnchors: [String: (count: Int, avgX: Double, avgY: Double)] = [:]
    private var lastEarlySystemGestureNotifyAt: CFAbsoluteTime = 0
    private static let earlySystemGestureMoveThreshold: Double = 0.035
    private static let earlySystemGestureThrottleSeconds: CFAbsoluteTime = 0.4
    /// 每个设备最近一次收帧时间，用于清理已断开/超时的陈旧设备状态。
    private var lastDeviceFrameAt: [String: CFAbsoluteTime] = [:]
    private var lastPrunedDevicesAt: CFAbsoluteTime = 0
    /// 随 `resetSwipeAndPressStateLocked()` 递增，供主线程排空时无竞态复位拦截标记。
    private var stageStateEpoch: UInt64 = 0
    /// 跨线程 Stage 上滑/下滑事件的严格 FIFO 队列（仅连续同类跟手进度在队尾原地合并），统一由单一主线程排空闭包消费。
    private var pendingStageEvents: [StageSwipeEvent] = []
    private var stageEventDrainScheduled = false
    /// 主线程专属：本轮 Stage 开启手势是否被上下文守卫拦截 / 拦截时刻 / 是否已通过守卫进入活跃开启轮次。
    private var stageOpenBlockedThisRound = false
    private var stageOpenBlockedAt: CFAbsoluteTime = 0
    private var stageOpenRoundActive = false
    private var stageOpenKindOnMain: StageOpenKind?
    private var lastDrainedStageEpoch: UInt64 = 0
    /// 把 `MTDeviceRef` 指针映射到稳定硬件 `Multitouch ID`,避免 120Hz 热路径每帧跨 C 查 ID
    private var devIDByPtr: [UInt: UInt64] = [:]
    /// 把硬件 `Multitouch ID` 映射到触控板类型（内建 / 外接），同受 `feedLock` 保护
    private var devKindByID: [UInt64: TrackpadKind] = [:]
    /// MT 回调的**串行闸**(2026-09-25 病例:进程 297% CPU 卡死):
    /// MultitouchSupport **每个设备一条回调线程**(`mt_ThreadedMTEntry`)—— 设备列表里
    /// 不只有内建板(鼠标设备也在 ✓ 外接板/睡醒后重建的设备同理)⇒ 同一时刻**两条线程**
    /// 同时进 `contactFrame`,`presses` 字典与内嵌账本必须串行读写。
    /// ⇒ 回调整段进锁:喂帧、判卷 + 清账必须同一临界区 ✓
    let feedLock = NSLock()

    /// 跨所有已见设备取当前最大在板手指数(主线程 mouseTap 采集拖移证据用,锁保护且不嵌套 `dragEvidenceLock`)
    func currentMaxTouching() -> Int {
        feedLock.lock()
        defer { feedLock.unlock() }
        return presses.values.reduce(0) { max($0, $1.lastTouching) }
    }

    /// 查指定设备当前在板手指数(250ms 拖拽撤销只看**触发那一块板**,不受另一块板搭掌影响 ✓)
    func touchingCount(for deviceKey: UInt64) -> Int {
        feedLock.lock()
        defer { feedLock.unlock() }
        return presses[deviceKey]?.lastTouching ?? 0
    }
    /// 三指/四指冷却防抖与三指双击状态机（仅在主线程 `DispatchQueue.main.async` 中读写）
    private var doubleTapMatcher = ThreeFingerDoubleTapMatcher()

    /// 显式取消当前挂起的三指首击（例如拖拽误触撤销或会话结束时）
    func resetDoubleTapPending() {
        if Thread.isMainThread {
            doubleTapMatcher.cancelPending()
        } else {
            DispatchQueue.main.async {
                self.doubleTapMatcher.cancelPending()
            }
        }
    }

    /// **一次按压**的账本 —— 判卷本身已经搬到 `GlanceCore.TapRound` ✓。
    ///
    /// ## 为什么搬（2026-09-22）
    ///
    /// 同一个"**账本生命周期没写清楚**"的病犯了**四次**:11 指 · 幽灵触点 · 单指数成三指 · 拖拽误判。
    /// 每次只能靠用户"用手指数"/事后翻日志来发现 ✗ —— 因为判卷是**纯逻辑**,
    /// 却被埋在 `dlopen` 回调的 `mutating` 字段里,没有一处能断言 ✓。
    /// ⇒ 照 ADR-0015 的三条判据(纯 + 常改 + 曾经错过,全占)抽成 `TapRound` + 单测 ✓
    ///
    /// 这里只留**基础设施**该干的事:
    /// 把 `MultitouchSupport` 的原始 struct 解码成 `TapRound.Contact`、把"卡死自愈"翻译成一行日志。
    /// **一行判断都不做** ✓
    struct Press {
        typealias Outcome = TapRound.Outcome
        /// 阈值唯一来源(`TapRound.Policy`)✓
        static var policy: TapRound.Policy { .standard }
        static var maxMove: Float { policy.maxMove }
        static var maxDuration: Double { policy.maxDuration }

        private var tracker: TapRound.Tracker = {
            var t = TapRound.Tracker()
            // ⚠️ 三个档位(时长下限 / 重量门 / 位移上限)由 `DebugFlags.tapPolicy` **一处拼装** ✓
            //   —— 这里**不要**再逐条赋值 ✗:我先写的是"先设 minDuration、再整体覆盖 policy",
            //   顺序一颠倒就把时长档位冲掉了(自己刚踩过 ✓);一处拼装从构造上没这个坑 ✓
            // 各自的病例:
            //   · 时长下限(默认 30ms):「三指静置 60ms 后抬起」被判成点按 ⇒ 面板自己弹出来 ✗
            //   · 重量门(默认 0.6):很轻地搭一下不是点按(见 Policy.minContactSize 的病例 ✓)
            //   · 位移上限(默认 0.05,2026-09-24 从 0.03 放宽):手指自然漂移不算滑动 ✓
            t.policy = DebugFlags.tapPolicy
            return t
        }()
        private var lastSnapshot = TapRound.Snapshot()
        /// 此刻在板上的真手指数(最近一帧的 feed 结果)。给**拖移证据**的采集口用:
        /// mouseTap(主线程)问"现在板上有没有 ≥2 指" ⇒ 有才记证据 ✓
        /// (MT 回调线程写、主线程读 —— 与本结构其它标量同一条纪律:单字读写,不拆不绕 ✓)
        private(set) var lastTouching = 0

        /// 🔬 几何账一行(只用于诊断;开关 `debug.tapGeometry` ✓)
        /// 三个量的意义与病例见 `TapRound.Snapshot` 里"几何账"那段 ✓
        var geometryLine: String {
            let s = lastSnapshot
            let st = s.statesSeen.sorted().map(String.init).joined(separator: "/")
            return String(format: "%d 指[state %@] %.0fms norm=%.4f abs=%.1fpt · 峰值 %.2f/s · 抬手 %.2f/s · 方向抖 %d · size %.1f major %.1f",
                          s.fingerCount, st, s.held * 1000, s.normalizedMove, s.absoluteMove,
                          s.peakSpeed, s.liftSpeed, s.dirFlips, s.maxSize, s.maxMajorAxis)
        }

        /// 量尺(进日志):本轮见过的 state 档
        var statesSeen: [Int32] { lastSnapshot.statesSeen }
        /// 整轮时长(给"按压起点 = now − heldTotal"用,拖后宽限的判据之一 ✓)
        var heldTotal: Double { lastSnapshot.heldTotal }
        var pressFired: Bool { tracker.hasFired }

        /// 按触控板类型实时刷新判卷策略，确保设置页调整灵敏度后无需重启立即生效
        mutating func applyPolicy(for kind: TrackpadKind) {
            tracker.policy = TrackpadProfileStore.effectiveTapPolicy(base: DebugFlags.tapPolicy, kind: kind)
        }

        /// 喂一帧（由辅助进程或进程内解码共用）,返回"此刻在板上的真手指数"(0 = 全部离开 ⇒ 调用方去判卷 ✓)
        mutating func feed(contacts: [TapRound.Contact], now: Double = CFAbsoluteTimeGetCurrent()) -> Int {
            let stale = tracker.resetIfStuck(now: now)
            if stale > 0 {
                glog(String(format: "[指点按] 账本 %.1fs 未收口 ⇒ 强制重置(丢帧/幽灵触点自愈)", stale))
            }
            let n = tracker.feed(TapRound.Frame(contacts: contacts, time: now))
            lastTouching = n
            // 只在抬手帧(n == 0)拍快照:120Hz 活跃帧上没人读 lastSnapshot,省掉每帧 sorted/filter 分配 ✓
            if n == 0 {
                lastSnapshot = tracker.snapshot(now: now)
            }
            return n
        }

        /// 喂一帧原始 MultitouchSupport 触点缓冲区,解码后复用 `feed(contacts:now:)`
        mutating func feed(nFingers: Int, data: UnsafeMutableRawPointer?) -> Int {
            var contacts: [TapRound.Contact] = []
            let count = max(0, min(nFingers, MultitouchWireCodec.maxContactsPerFrame))
            if let data, count > 0 {
                contacts.reserveCapacity(count)
                let ptr = data.assumingMemoryBound(to: Finger.self)
                for i in 0..<count {
                    let f = ptr[i]
                    contacts.append(TapRound.Contact(
                        id: f.identifier,
                        normalized: TapRound.Point(Double(f.normalized.pos.x), Double(f.normalized.pos.y)),
                        absolute: TapRound.Point(Double(f.absolute.pos.x), Double(f.absolute.pos.y)),
                        size: f.size, majorAxis: f.majorAxis, state: f.state))
                }
            }
            return feed(contacts: contacts, now: CFAbsoluteTimeGetCurrent())
        }

        /// 判卷(**先判卷,再 `endRound()`** —— 顺序反了就是拿空账本判 ✗)。
        /// `dragEvidence` = 这轮按压期间系统按下过鼠标(见 ThreeFingerTap 拖移证据那段 ✓)
        /// `postDragGrace` = 按压开始前刚拖完(拖后宽限,见 ThreeFingerTap 同名牌段 ✓)
        func judge(dragEvidence: Bool = false, postDragGrace: Bool = false) -> Outcome {
            tracker.judge(now: CFAbsoluteTimeGetCurrent(),
                          dragEvidence: dragEvidence, postDragGrace: postDragGrace)
        }

        mutating func endRound() {
            tracker.endRound()
            lastSnapshot = TapRound.Snapshot()
            lastTouching = 0
            didPrewarm = false
        }

        /// 本轮是否已投递过"截图裁决预热"(见 `contactFrame` 里的按下预热段)
        private(set) var didPrewarm = false
        mutating func markPrewarmed() { didPrewarm = true }

        /// 标记"本轮已生效"(按压触发那条路用;抬手不再按点按重复计)
        mutating func markFired() { tracker.markFired() }
    }
    private func isUsingHelperProcess() -> Bool {
        attachStateLock.lock()
        defer { attachStateLock.unlock() }
        return usingHelperProcess
    }

    private func setUsingHelperProcess(_ value: Bool) {
        attachStateLock.lock()
        usingHelperProcess = value
        attachStateLock.unlock()
    }

    private func startHeartbeatWatchdogLocked() {
        heartbeatWatchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        let interval = Self.heartbeatWatchdogIntervalSeconds
        timer.schedule(
            deadline: .now() + .seconds(interval),
            repeating: .seconds(interval),
            leeway: .seconds(3)
        )
        timer.setEventHandler { [weak self] in
            self?.checkHelperHeartbeat()
        }
        heartbeatWatchdogTimer = timer
        timer.resume()
    }

    private func stopHeartbeatWatchdogLocked() {
        heartbeatWatchdogTimer?.cancel()
        heartbeatWatchdogTimer = nil
    }

    private func checkHelperHeartbeat() {
        guard isDiagnosticActive else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let shouldRestart: Bool
        attachStateLock.lock()
        if !usingHelperProcess || systemIsSleeping {
            shouldRestart = false
        } else if now - lastWakeAt < 15.0 {
            shouldRestart = false
        } else if lastHelperHeartbeatAt > 0 && now - lastHelperHeartbeatAt > Self.heartbeatTimeoutSeconds {
            // 先重置基准，避免在重启完成前重复触发
            lastHelperHeartbeatAt = now
            shouldRestart = true
        } else {
            shouldRestart = false
        }
        attachStateLock.unlock()

        guard shouldRestart else { return }
        glog(String(format: "[指点按·辅助] ⚠️ 心跳超时（>%.0fs 未收到心跳且未休眠）⇒ 自动热重启", Self.heartbeatTimeoutSeconds))
        let cancelEvent: StageSwipeEvent?
        feedLock.lock()
        cancelEvent = resetSwipeAndPressStateLocked()
        feedLock.unlock()
        emitStageCancelOnMain(cancelEvent)
        helperClient.restart(reason: "心跳超时")
    }

    private func scheduleZeroDeviceRetryIfNeeded() {
        let delay: TimeInterval?
        let attempt: Int
        attachStateLock.lock()
        guard usingHelperProcess else {
            attachStateLock.unlock()
            return
        }
        zeroDeviceRetryWork?.cancel()
        zeroDeviceRetryWork = nil
        guard zeroDeviceRetryCount < Self.zeroDeviceRetryDelays.count else {
            attachStateLock.unlock()
            return
        }
        delay = Self.zeroDeviceRetryDelays[zeroDeviceRetryCount]
        zeroDeviceRetryCount += 1
        attempt = zeroDeviceRetryCount
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.attachStateLock.lock()
            self.zeroDeviceRetryWork = nil
            let shouldRetry = self.usingHelperProcess && !self.systemIsSleeping
            self.attachStateLock.unlock()
            guard shouldRetry, self.isDiagnosticActive else { return }
            self.attachDevices(reason: "0设备退避重试 #\(attempt)")
        }
        zeroDeviceRetryWork = work
        attachStateLock.unlock()
        if let delay {
            glog(String(format: "[指点按] 当前未发现触控设备，%.0fs 后安排第 %d 次退避重连", delay, attempt))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func cancelZeroDeviceRetryLocked() {
        zeroDeviceRetryWork?.cancel()
        zeroDeviceRetryWork = nil
        zeroDeviceRetryCount = 0
    }

    func start() {
        feedLock.lock()
        if started {
            feedLock.unlock()
            return
        }
        started = true
        feedLock.unlock()
        refreshStageSwipeConfig()
        if !DebugFlags.multitouchInProcess {
            configureHelperCallbacksIfNeeded()
            let now = CFAbsoluteTimeGetCurrent()
            attachStateLock.lock()
            usingHelperProcess = true
            lastAttachAt = now
            lastHelperHeartbeatAt = now
            pendingHelperReviveReason = nil
            systemIsSleeping = false
            cancelZeroDeviceRetryLocked()
            startHeartbeatWatchdogLocked()
            attachStateLock.unlock()
            helperClient.start()
            observeWakeAndScreenChanges()
            return
        }
        setUsingHelperProcess(false)
        guard Self.loadFramework() else { return }
        attachDevices(reason: "启动")
        observeWakeAndScreenChanges()
    }

    private func configureHelperCallbacksIfNeeded() {
        guard !helperCallbacksConfigured else { return }
        helperCallbacksConfigured = true
        helperClient.onFrame = { [weak self] deviceKey, isBuiltIn, _, contacts in
            guard let self else { return }
            let kind: TrackpadKind = isBuiltIn ? .builtIn : .external
            self.handleContactFrame(deviceKey: deviceKey, kind: kind, contacts: contacts)
        }
        helperClient.onHeartbeat = { [weak self] _ in
            guard let self else { return }
            self.attachStateLock.lock()
            self.lastHelperHeartbeatAt = CFAbsoluteTimeGetCurrent()
            self.attachStateLock.unlock()
        }
        helperClient.onDeviceSummary = { [weak self] total, builtIn, external in
            guard let self else { return }
            let completedAt = CFAbsoluteTimeGetCurrent()
            self.attachStateLock.lock()
            self.lastAttachAt = completedAt
            self.attachSucceededAt = completedAt
            let reviveReason = self.pendingHelperReviveReason
            self.pendingHelperReviveReason = nil
            if total > 0 {
                self.cancelZeroDeviceRetryLocked()
            }
            self.attachStateLock.unlock()
            if let reviveReason,
               reviveReason.contains("投递死亡") || reviveReason.contains("重试") {
                self.feedLock.lock()
                self.reviveAttachAt = completedAt
                self.feedLock.unlock()
            }
            if total == 0 {
                let cancelEvent: StageSwipeEvent?
                self.feedLock.lock()
                cancelEvent = self.resetSwipeAndPressStateLocked()
                self.feedLock.unlock()
                self.emitStageCancelOnMain(cancelEvent)
                self.scheduleZeroDeviceRetryIfNeeded()
            }
            let stageCfg = self.stageSwipeConfigSnapshot()
            glog("[指点按] 辅助进程挂载 \(total) 个设备(内建 \(builtIn) · 外接 \(external)) · 三指=\(self.enabled ? "开" : "关")"
                 + " · 四指=\(self.enabledFour ? "开" : "关") · Stage上滑=\(stageCfg.enabled ? "开" : "关") · Exposé下滑=\(stageCfg.appExposeEnabled ? "开" : "关")")
        }
        helperClient.onFallbackToInProcess = { [weak self] reason in
            DispatchQueue.main.async {
                guard let self, self.isDiagnosticActive, self.isUsingHelperProcess() else { return }
                glog("[指点按] ⚠️ 辅助进程降级(\(reason)) ⇒ 回退为进程内 MultitouchSupport")
                self.attachStateLock.lock()
                self.usingHelperProcess = false
                self.stopHeartbeatWatchdogLocked()
                self.cancelZeroDeviceRetryLocked()
                self.attachStateLock.unlock()
                guard Self.loadFramework() else { return }
                self.attachDevices(reason: "辅助进程降级")
            }
        }
    }

    /// 权限门禁的另一半(2026-11-09):三指/四指走 MultitouchSupport 私有框架回调,
    /// **不需要辅助功能权限** ⇒ HotkeyTapCenter 的门禁拆不到它。缺权状态下唤起也是残的
    /// (面板能上屏 —— 录屏权限还在 —— 但聚焦全被拒,用户实报「能唤起但打不开窗」)。
    /// 全拆:注销回调 + 停设备 + 标记未启动(权限恢复后 start() 重新幂等装配)。
    /// ⚠️ 本机 MTDeviceStop 永不返回的病例(2026-10-13):拆设备要挪到后台队列,
    /// 不能堵主线程;unregister 回调本身是安全的。
    /// 须在持有 `feedLock` 时调用：彻底清空按压账本、Stage 手势状态机、设备归属与待排空队列。
    /// 若清空前正处于活跃的 Stage 开启轮次，返回对应 `.cancelOpen` / `.cancelOpenExpose` 供调用方解锁后补发。
    @discardableResult
    private func resetSwipeAndPressStateLocked() -> StageSwipeEvent? {
        let cancelEvent: StageSwipeEvent?
        switch activeStageSwipeOpenKind {
        case .workbench:
            cancelEvent = .cancelOpen
        case .expose:
            cancelEvent = .cancelOpenExpose
        case nil:
            cancelEvent = nil
        }
        presses.removeAll()
        stageSwipeDetectors.removeAll()
        stageSwipeSuppressedDevices.removeAll()
        pendingStageEvents.removeAll()
        stageEventDrainScheduled = false
        activeStageSwipeDeviceKey = nil
        activeStageSwipeOpenKind = nil
        gestureMotionAnchors.removeAll()
        lastDeviceFrameAt.removeAll()
        lastPrunedDevicesAt = 0
        stageStateEpoch &+= 1
        return cancelEvent
    }

    private func emitStageCancelOnMain(_ event: StageSwipeEvent?) {
        guard let event else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let wasActive = self.stageOpenRoundActive
            self.stageOpenBlockedThisRound = false
            self.stageOpenBlockedAt = 0
            self.stageOpenRoundActive = false
            self.stageOpenKindOnMain = nil
            guard wasActive else { return }
            self.feedLock.lock()
            let handler = self.onStageSwipeEvent
            self.feedLock.unlock()
            handler?(event)
        }
    }

    func stop(reason: String = "权限门禁(授权被删,唤起也是残的)") {
        let cancelEvent: StageSwipeEvent?
        feedLock.lock()
        guard started else {
            feedLock.unlock()
            return
        }
        started = false
        cancelEvent = resetSwipeAndPressStateLocked()
        devIDByPtr.removeAll()
        devKindByID.removeAll()
        feedLock.unlock()
        emitStageCancelOnMain(cancelEvent)
        glog("[指点按] 拆 Multitouch 通道(\(reason))")
        DispatchQueue.main.async { [weak self] in
            self?.doubleTapMatcher.cancelPending()
        }
        reviveVerifyWork?.cancel()
        reviveVerifyWork = nil
        removeWakeAndScreenObservers()

        attachStateLock.lock()
        stopHeartbeatWatchdogLocked()
        cancelZeroDeviceRetryLocked()
        let wasHelper = usingHelperProcess
        usingHelperProcess = false
        pendingHelperReviveReason = nil
        lastHelperHeartbeatAt = 0
        systemIsSleeping = false
        let devices = attachedDevices
        attachedDevices = []
        let keptArrays = retainedDeviceArrays
        retainedDeviceArrays = []
        attachStateLock.unlock()

        if wasHelper {
            helperClient.stop()
            return
        }
        let unregister = Self.symbols?.unregister
        let stopDevice = Self.symbols?.stop
        DispatchQueue.global(qos: .utility).async {
            // 持有 retainedDeviceArrays 直到注销与停止结束，防止 MTDeviceRef 悬垂
            withExtendedLifetime(keptArrays) {
                for d in devices {
                    unregister?(d.ptr, Self.contactFrame)
                    stopDevice?(d.ptr)   // 可能不返回:后台队列里慢慢等,不堵主线程 ✓
                }
            }
        }
    }

    /// 载 MultitouchSupport 并把符号拿好(只做一次 ✓;拿不到就永久降级 ✓)
    private typealias CreateList = @convention(c) () -> CFMutableArray?
    private typealias Register = @convention(c) (UnsafeMutableRawPointer, ContactCallback) -> Void
    private typealias Unregister = @convention(c) (UnsafeMutableRawPointer, ContactCallback) -> Void
    private typealias StartDevice = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
    private typealias StopDevice = @convention(c) (UnsafeMutableRawPointer) -> Void
    private typealias GetDeviceID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    private typealias IsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool

    private static var symbols: (list: CreateList, register: Register, unregister: Unregister?,
                                 start: StartDevice, stop: StopDevice?, getID: GetDeviceID?,
                                 isBuiltIn: IsBuiltIn?)?

    private static func loadFramework() -> Bool {
        guard symbols == nil else { return true }
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let lib = dlopen(path, RTLD_NOW),
              let symList = dlsym(lib, "MTDeviceCreateList"),
              let symRegister = dlsym(lib, "MTRegisterContactFrameCallback"),
              let symStart = dlsym(lib, "MTDeviceStart") else {
            glog("[指点按] 取不到 MultitouchSupport ⇒ 该手势不可用(其余照常)")
            return false
        }
        symbols = (unsafeBitCast(symList, to: CreateList.self),
                   unsafeBitCast(symRegister, to: Register.self),
                   dlsym(lib, "MTUnregisterContactFrameCallback").map { unsafeBitCast($0, to: Unregister.self) },
                   unsafeBitCast(symStart, to: StartDevice.self),
                   dlsym(lib, "MTDeviceStop").map { unsafeBitCast($0, to: StopDevice.self) },
                   dlsym(lib, "MTDeviceGetDeviceID").map { unsafeBitCast($0, to: GetDeviceID.self) },
                   dlsym(lib, "MTDeviceIsBuiltIn").map { unsafeBitCast($0, to: IsBuiltIn.self) })
        return true
    }

    /// 取物理设备的稳定硬件 ID(`Multitouch ID`);符号不可用时退回指针值
    private static func deviceID(of p: UnsafeMutableRawPointer?) -> UInt64 {
        if let p, let getID = symbols?.getID {
            var id: UInt64 = 0
            if getID(p, &id) == 0, id != 0 { return id }
        }
        return UInt64(UInt(bitPattern: p))
    }

    /// 判别设备属于内建还是外接触控板；符号不可用时回退 `.builtIn`
    private static func trackpadKind(of p: UnsafeMutableRawPointer?) -> TrackpadKind {
        if let p, let isBuiltIn = symbols?.isBuiltIn {
            return isBuiltIn(p) ? .builtIn : .external
        }
        return .builtIn
    }

    /// **把当前设备重新挂一遍**(可重复调用 ✓)。
    ///
    /// 病例(2026-09-25 用户实报):**另一台机器合盖一夜**,早上打开 ⇒ 三指/四指都唤不起来,
    /// 而 ⌘Tab 照常响 ✓ 他说"以前修过、当时卡了 40 多小时"⇒ 那是**账本**卡住(自愈住在喂帧路径里 ✓)。
    /// 这一早的是**另一半**:`start()` 里有 `guard !started` ⇒ 整个进程**只挂一次设备** ✗
    /// ⇒ 睡醒后 Multitouch 的回调常常就死了 ⇒ **一帧都不来** ⇒ 账本自愈**永远不会触发** ✗
    /// ⇒ 三指/四指彻底静默,而 ⌘Tab 走 Carbon 热键(另一套机制)⇒ 照常 ✓ 现象与之一字不差 ✓
    /// 所以:睡醒 / 屏参数变化 / **久闲后的第一次唤起** 都重挂一遍 ✓(重挂幂等、很便宜 ✓)
    ///
    /// ★★ 2026-10-08 病例(放假合盖十几天,三指/四指又哑):采样抓到 **16 条** `mt_ThreadedMTEntry` ——
    ///   原来"重挂" = `stop + register + start`,**从不注销回调** ⇒ 每次睡醒/屏参数变化
    ///   就多生一条设备线程 ✗;而且合盖多日之后,旧的注册在 multitouchd 那边已成死挂,
    ///   光 register 不 unregister ⇒ **一帧都不来**(睡醒后的日志里"已挂载"照打、
    ///   触点判定 0 行 = 投递全灭 ✓)。
    ///   ⇒ 重挂改成**先拆后挂**:旧把手逐个 `MTUnregisterContactFrameCallback + MTDeviceStop`,
    ///   再从新列表注册启动 —— 线程不堆积 ✓ 死挂清掉重来 ✓
    private var attachedDevices: [(ptr: UnsafeMutableRawPointer, id: UInt64)] = []
    /// 保留每次 `MTDeviceCreateList()` 返回的 `CFMutableArray`，防止设备指针在回调期间悬垂（受 `attachStateLock` 保护）
    private var retainedDeviceArrays: [CFMutableArray] = []

    private func attachDevices(reason: String) {
        guard isDiagnosticActive else { return }
        if isUsingHelperProcess() {
            let now = CFAbsoluteTimeGetCurrent()
            feedLock.lock()
            let frameAt = lastFrameAt
            feedLock.unlock()
            let recentlyActive = frameAt > 0 && (now - frameAt) <= 5.0
            if reason.hasPrefix("睡醒补挂"), frameAt > lastWakeAt {
                return
            }
            if (reason == "息屏唤醒" || reason == "会话解锁" || reason == "屏参数变化" || reason.hasPrefix("久闲"))
                && recentlyActive {
                return
            }
            let isDeadRevive = reason.contains("投递死亡")
            attachStateLock.lock()
            pendingHelperReviveReason = isDeadRevive ? reason : nil
            lastAttachAt = now
            lastHelperHeartbeatAt = now
            attachStateLock.unlock()
            let cancelEvent: StageSwipeEvent?
            feedLock.lock()
            cancelEvent = resetSwipeAndPressStateLocked()
            feedLock.unlock()
            emitStageCancelOnMain(cancelEvent)
            glog("[指点按] 辅助进程热重启(\(reason))")
            helperClient.restart(reason: reason)
            return
        }
        attachStateLock.lock()
        var wedged = false
        var gen = attachGeneration
        // ★★ 2026-10-13 用户点头要做(他今天实报"三指又失效了"✓,日志抓到根因):
        //   本机 `MTDeviceStop` **永不返回** ✗ ⇒ 只要走"先拆后挂"就会把多触点驱动那侧卡死 ✓
        //   而唤醒/插拔屏/刷新率切换都会发"屏参数变化"⇒ 频繁触发 ⇒ 用户会觉得"三指时不时就废了"✓
        //   ⇒ **自愈一律先走轻量路**(只 register+start、不碰 MTDeviceStop ✓)
        //     只有"启动"那一次走完整路(那时没有旧设备要拆,拆也没意义 ✓)
        //   代价照实说:轻量路在"真的需要重建"时可能救不回来(那时还有楔住重试 + 预算 + 提示重启 ✓),
        //     但这比"每次都必然卡死"好得多 ✓
        var light = (reason != "启动")
        if attachInFlight {
            // 上一次还没回来:没超过"楔住"阈值就照旧丢掉这一次(不堆积 ✓);超了 ⇒ 换新队列重试 ✓
            guard CFAbsoluteTimeGetCurrent() - attachStartedAt >= Self.attachWedgeSeconds else {
                attachStateLock.unlock(); return
            }
            // ⚠️ 预算用尽 ⇒ **停止自动重试**(否则就是 2026-10-10 那个 60+ 次的循环 ✗)
            guard attachWedgeRetries < Self.attachWedgeMaxRetries else {
                attachInFlight = false          // 别把旗标挂着(否则以后连"睡醒自愈"都进不来 ✗)
                attachStateLock.unlock()
                glog("[指点按] ⚠️ 重挂已连续卡住 \(Self.attachWedgeMaxRetries) 次 ⇒ **放弃自动重试**"
                     + "(触控投递已死;重启 Glance 即可恢复 ✓ —— 不要再点/滑了,徒增日志 ✓)")
                return
            }
            attachWedgeRetries += 1
            wedged = true
            light = true                    // 轻量路:不碰 MTDeviceStop ✗(它就是卡住的那个 ✓)
            gen += 1
            attachGeneration = gen
            attachQueueLock.lock()
            attachQueue = DispatchQueue(label: "glance.tap.attach.\(gen)")
            attachQueueLock.unlock()
        }
        attachInFlight = true
        attachStartedAt = CFAbsoluteTimeGetCurrent()
        attachStateLock.unlock()
        if wedged {
            glog(String(format: "[指点按] ⚠️ 上一次重挂卡住 ≥%.0fs(MTDeviceStop 不返回)⇒ 换新队列重试 ✓",
                        Self.attachWedgeSeconds))
        }
        // ⚠️ 这一行是给"下次卡死"留的判据:**只见"重挂开始"、不见"挂载"= 卡在那个 C 调用里** ✓
        glog("[指点按] 重挂开始(\(reason))")
        attachQueueLock.lock()
        let q = attachQueue                             // 取快照:永远投到"这一代"的队列上 ✓
        attachQueueLock.unlock()
        q.async { [weak self] in
            self?.performAttach(reason: reason, light: light)
            self?.attachStateLock.lock()
            // 只有"当前这一代"才能清旗标(旧代哪天回来了也不许清别人正在跑的那面 ✗)
            if gen == self?.attachGeneration { self?.attachInFlight = false }
            self?.attachStateLock.unlock()
        }
    }

    /// 真正的重挂(只许在 `attachQueue` 上跑 ✓ —— 见上面那条卡死病例)
    private func performAttach(reason: String, light: Bool = false) {
        guard let sym = Self.symbols else { return }
        // 先拆(上一轮的把手还活着 —— 它们的列表从未释放,指针有效 ✓)
        // ⚠️ 轻量路(楔住重试)跳过整段"先拆":`MTUnregister…`/`MTDeviceStop` 正是卡死的调用 ✗
        //   那些把手已经死了 ⇒ 直接丢掉引用、重新 register+start 一遍 ✓
        attachStateLock.lock()
        let existingSnapshot = attachedDevices
        let previousArrays = light ? [] : retainedDeviceArrays
        if !light {
            attachedDevices.removeAll()
            retainedDeviceArrays.removeAll()
        }
        attachStateLock.unlock()
        let detached = existingSnapshot.count
        if !light {
            withExtendedLifetime(previousArrays) {
                for d in existingSnapshot {
                    sym.unregister?(d.ptr, Self.contactFrame)
                    sym.stop?(d.ptr)
                }
            }
            feedLock.lock()
            devIDByPtr.removeAll()
            devKindByID.removeAll()
            feedLock.unlock()
        }
        guard let devices = sym.list() else { return }
        let count = CFArrayGetCount(devices)
        let isDeadRevive = reason.contains("投递死亡") || reason.contains("重试")
        let isSystemRecovery = reason == "睡醒" || reason == "息屏唤醒" || reason == "会话解锁"
            || reason == "屏参数变化" || reason.hasPrefix("久闲")
        feedLock.lock()
        let recentFrameAt = lastFrameAt
        feedLock.unlock()
        let recentlyActive = recentFrameAt > 0 && (CFAbsoluteTimeGetCurrent() - recentFrameAt) <= 5.0
        // ★★ 2026-11-28 补漏(拔双屏 / 合盖切屏 / 锁屏久闲):
        //   2026-11-20 按硬件 ID 去重后，睡醒/屏变/久闲对同 ID 内建板直接 `continue` 跳过(本次新增 0)，
        //   若旧句柄已在合盖/拔屏/锁屏期间失效则彻底无法静默自愈 ✗。
        //   ⇒ 改为：系统态恢复事件(`睡醒`/`息屏唤醒`/`会话解锁`/`屏参数变化`/`久闲`)在触控板静默(>5s 或无帧)时，
        //      执行非阻塞 `unregister(old)` + 重新 `register/start(new)`(绝不碰会卡死的 `MTDeviceStop`)；
        //      而 1.5s/4s/9s 睡醒补挂或触控板正在活跃吐帧时继续跳过，既不撕活句柄、也不堆叠回调线程 ✓。
        let shouldRefreshExisting = isDeadRevive || (isSystemRecovery && !recentlyActive)
        var added = 0
        var seenIDs = Set<UInt64>()
        var retainedThisArray = false
        if !light || shouldRefreshExisting {
            let cancelEvent: StageSwipeEvent?
            feedLock.lock()
            cancelEvent = resetSwipeAndPressStateLocked()
            feedLock.unlock()
            emitStageCancelOnMain(cancelEvent)
        }
        for i in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(devices, i) else { continue }
            let p = UnsafeMutableRawPointer(mutating: raw)
            let devID = Self.deviceID(of: p)
            guard seenIDs.insert(devID).inserted else { continue }
            let devKind = Self.trackpadKind(of: p)
            if light {
                attachStateLock.lock()
                let hasSameID = attachedDevices.contains(where: { $0.id == devID })
                let oldMatches = (hasSameID && shouldRefreshExisting) ? attachedDevices.filter { $0.id == devID } : []
                if !oldMatches.isEmpty {
                    attachedDevices.removeAll { $0.id == devID }
                }
                attachStateLock.unlock()
                if hasSameID && !shouldRefreshExisting { continue }
                for old in oldMatches {
                    sym.unregister?(old.ptr, Self.contactFrame)
                    feedLock.lock()
                    devIDByPtr.removeValue(forKey: UInt(bitPattern: old.ptr))
                    feedLock.unlock()
                }
            }
            attachStateLock.lock()
            if !retainedThisArray {
                retainedDeviceArrays.append(devices)
                retainedThisArray = true
            }
            attachedDevices.append((ptr: p, id: devID))
            attachStateLock.unlock()
            sym.register(p, Self.contactFrame)
            sym.start(p, 0)
            feedLock.lock()
            devIDByPtr[UInt(bitPattern: p)] = devID
            devKindByID[devID] = devKind
            feedLock.unlock()
            added += 1
        }
        let completedAt = CFAbsoluteTimeGetCurrent()
        attachStateLock.lock()
        let attached = attachedDevices.count
        if added > 0 {
            lastAttachAt = completedAt
            attachSucceededAt = completedAt
        }
        // 这一趟真的走到头了 ⇒ 清掉"楔住"预算(下一次死投递可以从头试 ✓)
        attachWedgeRetries = 0
        attachStateLock.unlock()
        if isDeadRevive {
            feedLock.lock()
            reviveAttachAt = completedAt
            feedLock.unlock()
        }
        let stageCfg = stageSwipeConfigSnapshot()
        glog("[指点按] 挂载 \(attached) 个设备(列表 \(count) · 本次新增 \(added))(\(reason)\(light ? " · 轻量路(不拆旧 ✓)" : ""),拆旧 \(detached))· 三指=\(enabled ? "开" : "关")"
             + " · 四指=\(enabledFour ? "开" : "关") · Stage上滑=\(stageCfg.enabled ? "开" : "关") · Exposé下滑=\(stageCfg.appExposeEnabled ? "开" : "关")")
    }

    func noteWake() {
        let now = CFAbsoluteTimeGetCurrent()
        lastWakeAt = now
        attachStateLock.lock()
        systemIsSleeping = false
        lastHelperHeartbeatAt = now
        zeroDeviceRetryCount = 0
        attachStateLock.unlock()
    }

    /// 睡醒 / 息屏唤醒 / 解锁 / 屏参数变化 ⇒ 重挂(这些正是"设备回调会死"的时刻 ✓)
    private func observeWakeAndScreenChanges() {
        let install = { [weak self] in
            guard let self, !self.observing else { return }
            self.observing = true
            let c = NSWorkspace.shared.notificationCenter
            let sleepObs = c.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.attachStateLock.lock()
                self.systemIsSleeping = true
                self.attachStateLock.unlock()
            }
            let wakeObs = c.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.noteWake()
                // ★ 醒来那一刻设备列表常常还没登记全(实测:睡前 2 个 ⇒ 醒来只挂到 1 个)⇒ 补挂几次。
                //   首次(0s)静默时刷新内建板旧句柄；后续补挂(1.5/4/9s)仅补新面孔，无副作用 ✓
                for delay in [0.0, 1.5, 4.0, 9.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.attachDevices(reason: delay == 0 ? "睡醒" : "睡醒补挂 \(Int(delay))s")
                    }
                }
            }
            let screenWakeObs = c.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.noteWake()
                self.attachDevices(reason: "息屏唤醒")
            }
            let sessionObs = c.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.noteWake()
                self.attachDevices(reason: "会话解锁")
            }
            self.workspaceObservers = [sleepObs, wakeObs, screenWakeObs, sessionObs]
            let screenParamsObs = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                self.noteWake()
                self.attachDevices(reason: "屏参数变化")
            }
            self.appObservers = [screenParamsObs]
            let trackpadMask: NSEvent.EventTypeMask = [
                .scrollWheel, .pressure, .beginGesture, .magnify, .smartMagnify, .rotate, .swipe
            ]
            self.trackpadActivityMonitor = NSEvent.addGlobalMonitorForEvents(matching: trackpadMask) { [weak self] event in
                guard let self, Self.isPhysicalTrackpadActivity(event) else { return }
                if event.type == .magnify {
                    self.noteSystemMagnifyGesture()
                }
                self.reviveIfFramesDead()
            }
        }
        if Thread.isMainThread {
            install()
        } else {
            DispatchQueue.main.async(execute: install)
        }
    }

    private func removeWakeAndScreenObservers() {
        let remove = { [weak self] in
            guard let self else { return }
            let wsCenter = NSWorkspace.shared.notificationCenter
            for obs in self.workspaceObservers {
                wsCenter.removeObserver(obs)
            }
            self.workspaceObservers.removeAll()
            let defaultCenter = NotificationCenter.default
            for obs in self.appObservers {
                defaultCenter.removeObserver(obs)
            }
            self.appObservers.removeAll()
            if let monitor = self.trackpadActivityMonitor {
                NSEvent.removeMonitor(monitor)
                self.trackpadActivityMonitor = nil
            }
            self.observing = false
        }
        if Thread.isMainThread {
            remove()
        } else {
            DispatchQueue.main.async(execute: remove)
        }
    }

    /// 仅放行"必来自物理触控板/Apple 触控表面"的硬件事件，彻底排除非 Apple 外接鼠标与跨屏键鼠软件 ✓
    private static func isPhysicalTrackpadActivity(_ event: NSEvent) -> Bool {
        if let cg = event.cgEvent,
           cg.getIntegerValueField(.eventSourceUnixProcessID) != 0 {
            return false   // 跨屏键鼠/软件注入事件一律忽略 ✓
        }
        switch event.type {
        case .scrollWheel:
            return event.hasPreciseScrollingDeltas
                && (event.phase == .began || event.phase == .changed)
        case .pressure:
            return event.stage >= 1
        case .beginGesture, .magnify, .smartMagnify, .rotate, .swipe:
            return true
        default:
            return false
        }
    }

    /// **起拖就撤销这次唤起**(2026-09-22 用户实报「我三指拖拽窗口边框, 也唤起了面板。
    /// 已经是拖拽了, 怎么还能唤起呢」)。
    ///
    /// ★ 为什么不再调阈值(这是同类病的**第三次** ⇒ 按"修到第三次就怀疑设计"的规矩停手):
    ///   前两次都在收 `maxMove`(0.08 → 0.03 ✓),因为真实的**长拖**位移大、拒得掉 ✓;
    ///   但这次这条在手指数据上**与轻点完全一致** ✗ ——
    ///   `TrackpadThreeFingerDrag = 1`(三指拖移开着 ✓)时,**起拖那一拍本身就是一次干净的三指轻点** ✓
    ///   (带动移锁定时更是如此:轻点起拖、拖完再轻点放下 ⇒ 两次都是"完美轻点" ✗)。
    ///   手指分不出来 ⇒ 换个**手指之外**的证据:系统真在拖东西时,**鼠标键是按下状态** ✓
    ///   (三指拖移在系统里就是"按住左键移动指针" ✓)。
    ///
    /// 口径:生效之后 0.3s 内只要看到按键按下 ⇒ **撤销这次唤起**(面板收起 ✓)。
    ///   ⇒ 观感从"拖窗时面板一直挂着"✗ 变成"闪一下"✓(用户原话:点按误触我能理解 ✓);
    ///     代价诚实说:真轻点唤起后 0.3s 内如果**恰好**有拖拽在进行,这次唤起会被收掉 ✗。
    @MainActor
    static var activeDragCancelCleanup: (() -> Void)?

    @MainActor
    static func cancelActiveDragWatch() {
        activeDragCancelCleanup?()
        activeDragCancelCleanup = nil
    }

    @MainActor
    static func cancelIfDragStarted(reason: String, deviceKey: UInt64) {
        // 判据演进(2026-09-22,用户三次实报"拖拽误触"):
        //   ① `pressedMouseButtons != 0` —— **错的信号** ✗(物理按键;三指拖移是系统**合成**的拖动 ⇒ 恒为 0)
        //   ② 250ms 内指针位移 > 15pt —— 抓到了一部分 ✓,但**窗口太短** ✗:
        //      带"拖移锁定"的用法是「轻点起拖 → 停一下 → 再拖」⇒ 移动发生在 250ms **之后** ✗
        //   ③ 现在:**直接盯"系统在拖"这件事** —— 装一个短命全局监听收 `leftMouseDragged` ✓
        //      (三指拖移在系统里就是拖动 ⇒ 一定有 dragged 事件 ✓),窗口给 1.2s ✓;
        //      同时保留指针位移这条当兜底(便宜 ✓,窗口也拉长到 0.8s ✓)
        cancelActiveDragWatch()
        let mask: NSEvent.EventTypeMask = [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        var monitor: Any?
        var fired = false
        var driftWork: DispatchWorkItem?
        var cleanupWork: DispatchWorkItem?
        activeDragCancelCleanup = {
            fired = true
            driftWork?.cancel()
            driftWork = nil
            cleanupWork?.cancel()
            cleanupWork = nil
            if let m = monitor { NSEvent.removeMonitor(m) }
            monitor = nil
        }
        func cancelOnce(how: String) {
            guard !fired else { return }
            fired = true
            glog("[指点按] ⚠️ \(reason) 之后系统在拖拽(\(how)) ⇒ **撤销这次唤起(拖拽误触)**")
            driftWork?.cancel()
            driftWork = nil
            cleanupWork?.cancel()
            cleanupWork = nil
            if let m = monitor { NSEvent.removeMonitor(m) }
            monitor = nil
            activeDragCancelCleanup = nil
            DiagnosticRingBuffer.shared.recordThreeFingerDragCancel()
            onDragMisfire?()
        }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { _ in
            DispatchQueue.main.async { cancelOnce(how: "收到拖拽事件") }
        }
        // ★ 提前到 **250ms 这一拍**(2026-09-23 用户「又复现误触了」):
        //   拖移在接触期间就开始了,但系统合成的拖拽事件要 1s 后才交出来 ✗
        //   那段"面板已经弹出来"的空窗,正是用户看到的东西 ✓
        //   判据在 `GlanceCore.TapUndoPolicy`(纯函数 + 单测 ✓):位移够大 **且 手指还在板上** ✓
        //   ⇒ hover 选 App(手已离板)不会被误撤 —— 那正是这条逻辑以前被否掉的原因 ✓
        let p0 = NSEvent.mouseLocation
        let policy = DebugFlags.tapUndoPolicy
        let dWork = DispatchWorkItem {
            guard !fired else { return }
            let p1 = NSEvent.mouseLocation
            let drift = ((p1.x - p0.x) * (p1.x - p0.x) + (p1.y - p0.y) * (p1.y - p0.y)).squareRoot()
            let fingers = ThreeFingerTap.shared.touchingCount(for: deviceKey)
            switch policy.verdict(drift: drift, sinceFire: 0.25, fingersDown: fingers) {
            case .undo(let why):
                cancelOnce(how: why)
            case .keep(let why):
                if isTraceEnabled, drift >= 8 {
                    glog("[指点按] 生效后 250ms 指针动了 \(Int(drift))pt,但**不撤**:\(why)")
                }
            }
        }
        driftWork = dWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: dWork)
        // ⚠️ 2026-09-22 **删掉两条"指针位移"兜底** ✗ —— 它们误伤了**钉住的一局**:
        //   病例(用户实报):「三指唤起之后, 怎么 hover 选择 app 面板就会消失啊。不是说此局维持吗」✓
        //   hover 选 App 就是**挪指针**(动辄几百 pt ✗),与拖拽在"指针"这个量上完全分不出来 ✗
        //   ⇒ 真信号只能是"**系统在拖东西**"(= `*MouseDragged` 事件 ✓,hover 不会产生它 ✓),
        //     而不是"指针动了" ✗。位移那两条留在 `logPostFirePointerDrift`(只记日志 ✓)以便继续取证 ✓
        // 1.2s 后收工(不留监听 ✓)
        let cWork = DispatchWorkItem {
            if !fired, let m = monitor { NSEvent.removeMonitor(m) }
            monitor = nil
            if !fired { activeDragCancelCleanup = nil }
        }
        cleanupWork = cWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: cWork)
    }

    /// 撤销唤起(由 App 层装配到面板:收面板 ✓)
    static var onDragMisfire: (() -> Void)?

    /// **生效后的事后归因**(2026-09-22 用户实报「三指划词的时候好像又误触了」)——
    /// 生效之后 250ms 再看一眼指针有没有**继续移动**:
    ///   · 几乎没动 ⇒ 真是一次轻点 ✓
    ///   · 又挪了 8pt 以上 ⇒ 这一发其实是**划词/拖选的开头** ✗(手指还在板上滑,人是在选文字)
    /// 它**只记日志、不改行为** ✓ —— 先把"哪些生效其实是误触"变成可数的数,
    /// 再决定要不要"发现拖选就撤掉面板"(那是行为改动,得先问用户 ✓)。
    @MainActor
    static func logPostFirePointerDrift(_ what: String) {
        let p0 = NSEvent.mouseLocation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            let p1 = NSEvent.mouseLocation
            let dist = ((p1.x - p0.x) * (p1.x - p0.x) + (p1.y - p0.y) * (p1.y - p0.y)).squareRoot()
            if dist > 8 {
                glog(String(format: "[指点按] ⚠️ %@ 生效后 250ms 指针又移动 %.0fpt ⇒ 这一发**像是划词/拖选的开头**",
                            what, dist))
            }
        }
    }

    /// **截图会话里,手势也要让权**(2026-09-22 用户实报后加)。
    ///
    /// 病例:用户「我刚才截图, 然后好像误触唤起启动环了」—— 日志铁证:
    ///   `[指点按] 四指 75ms 位移 norm=0.0028 abs=0.3 → 唤起并直接进未启动环(钉住)` ✗
    ///   手指/掌缘压在触控板上,被读成"干净的四指轻点"(位移 0.3pt ✓ 时长 75ms ✓ 全都过闸)。
    /// 结构缺口:键盘那条早就让权了(`captureSessionTookOver(keyCode:)` ⇒ 截图时放行导航键 ✓),
    ///   而**手势这条(MultitouchSupport)从来没问过截图会话** ✗ ⇒ 截图时照样唤起 ✓
    /// ⇒ 这里把同一套判据接到手势的两个生效点上(点按 + 四指按压)✓
    @MainActor
    static func stageSwipeBlockReasonForCapture() -> String? {
        let capture = CaptureSessionProbe.verdict()
        guard capture.isCapture else { return nil }
        return "截图会话中(\(capture.reason))"
    }

    @MainActor
    private static func gestureBlockedByCapture(_ what: String) -> Bool {
        let capture = CaptureSessionProbe.verdict()
        guard capture.isCapture else { return false }
        glog("[T32] 截图会话里忽略手势(\(what)):\(capture.reason)")
        return true
    }

    @MainActor
    static func stageSwipeBlockReasonForFrontmostApp() -> String? {
        let list = UserDefaults.standard.stringArray(forKey: Keys.pointerGestureBlacklist)
            ?? KeyDefaults.gestureBlacklist
        guard !list.isEmpty else { return nil }
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard GestureAppFilter.isBlocked(frontmostBundleID: bundleID, blacklist: list) else {
            return nil
        }
        return "前台应用在手势黑名单(\(bundleID ?? "unknown"))"
    }

    /// 前景 App 命中多指手势黑名单时放行给该 App（如 Figma / 游戏 / 远程桌面）。
    @MainActor
    private static func gestureBlockedByFrontmostApp(_ what: String) -> Bool {
        let list = UserDefaults.standard.stringArray(forKey: Keys.pointerGestureBlacklist)
            ?? KeyDefaults.gestureBlacklist
        guard !list.isEmpty else { return false }
        let front = NSWorkspace.shared.frontmostApplication
        let bundleID = front?.bundleIdentifier
        guard GestureAppFilter.isBlocked(frontmostBundleID: bundleID, blacklist: list) else {
            return false
        }
        glog("[指点按] 前景 App 在手势黑名单内(\(bundleID ?? "unknown")) → 忽略\(what)")
        return true
    }

    private static func hasActiveSwipeFinger(_ contacts: [TapRound.Contact]) -> Bool {
        let policy = StageSwipeDetector.Policy()
        return contacts.contains {
            $0.state >= 1 && $0.state <= 4
                && $0.majorAxis < policy.maxMajorAxis
                && $0.size < policy.maxContactSize
                && $0.size > policy.minContactSize
        }
    }

    private static func stageSwipeEventLabel(_ event: StageSwipeEvent) -> String {
        switch event {
        case .none: return "none"
        case .interactiveProgress(let p): return String(format: "workbenchProgress(%.2f)", p)
        case .commitOpen: return "commitOpen"
        case .cancelOpen: return "cancelOpen"
        case .interactiveExposeProgress(let p): return String(format: "exposeProgress(%.2f)", p)
        case .commitOpenExpose: return "commitOpenExpose"
        case .cancelOpenExpose: return "cancelOpenExpose"
        case .commitDismiss: return "commitDismiss"
        }
    }

    /// C 回调:主线程之外也可能被调 ⇒ 解码触点数组后交给统一的 `handleContactFrame`。
    private static let contactFrame: ContactCallback = { device, data, nFingers, _, _ in
        let tap = ThreeFingerTap.shared
        let ptrKey = UInt(bitPattern: device)
        tap.feedLock.lock()
        let devKey = tap.devIDByPtr[ptrKey] ?? ThreeFingerTap.deviceID(of: device)
        let kind = tap.devKindByID[devKey] ?? ThreeFingerTap.trackpadKind(of: device)
        tap.devKindByID[devKey] = kind
        tap.feedLock.unlock()

        var contacts: [TapRound.Contact] = []
        let count = max(0, min(Int(nFingers), MultitouchWireCodec.maxContactsPerFrame))
        if let data, count > 0 {
            contacts.reserveCapacity(count)
            let ptr = data.assumingMemoryBound(to: Finger.self)
            for i in 0..<count {
                let f = ptr[i]
                contacts.append(TapRound.Contact(
                    id: f.identifier,
                    normalized: TapRound.Point(Double(f.normalized.pos.x), Double(f.normalized.pos.y)),
                    absolute: TapRound.Point(Double(f.absolute.pos.x), Double(f.absolute.pos.y)),
                    size: f.size, majorAxis: f.majorAxis, state: f.state))
            }
        }
        tap.handleContactFrame(deviceKey: devKey, kind: kind, contacts: contacts)
        return 0
    }

    /// 统一的触点帧处理入口（进程内回调与 `--multitouch-helper` 管道帧共用）。
    /// ⚠️ "主线程之外"不是一条线程,是**每个设备一条**(见 `feedLock` 的病例)⇒ 整段进锁 ✓
    private func handleContactFrame(deviceKey devKey: UInt64, kind: TrackpadKind, contacts: [TapRound.Contact]) {
        feedLock.lock()
        guard started else {
            feedLock.unlock()
            return
        }
        let stageOverlayModeCheck = stageOverlayMode
        let stageVisibleCheck = isStageVisible
        feedLock.unlock()

        let stageConfig = stageSwipeConfigSnapshot()
        let overlayMode: StageOverlayMode = stageOverlayModeCheck?() ?? ((stageVisibleCheck?() ?? false) ? .workbench : .none)
        let stageActive = stageConfig.enabled || stageConfig.appExposeEnabled || overlayMode != .none
        let stageRequiredFingers = stageActive ? stageConfig.requiredFingers : 0

        let frameTime = CFAbsoluteTimeGetCurrent()
        let detectorKey = String(devKey)
        var shouldScheduleStageDrain = false
        var stageClaimLog: String?
        var shouldNotifyEarlySystemGesture = false

        feedLock.lock()
        guard started else {
            feedLock.unlock()
            return
        }
        lastDeviceFrameAt[detectorKey] = frameTime
        if frameTime - lastPrunedDevicesAt >= 1.0 {
            lastPrunedDevicesAt = frameTime
            let staleKeys = lastDeviceFrameAt.compactMap { key, lastAt in
                (key != detectorKey && frameTime - lastAt > 3.0) ? key : nil
            }
            var didPruneStageState = false
            var emittedPruneCancel = false
            for key in staleKeys {
                lastDeviceFrameAt.removeValue(forKey: key)
                gestureMotionAnchors.removeValue(forKey: key)
                let prunedDetector = stageSwipeDetectors.removeValue(forKey: key)
                if prunedDetector != nil {
                    didPruneStageState = true
                }
                stageSwipeSuppressedDevices.remove(key)
                if let devID = UInt64(key) {
                    presses.removeValue(forKey: devID)
                }
                if activeStageSwipeDeviceKey == key {
                    if let openKind = activeStageSwipeOpenKind {
                        let cancelEvent: StageSwipeEvent = (openKind == .workbench) ? .cancelOpen : .cancelOpenExpose
                        pendingStageEvents.append(cancelEvent)
                        if !stageEventDrainScheduled {
                            stageEventDrainScheduled = true
                            shouldScheduleStageDrain = true
                        }
                        activeStageSwipeOpenKind = nil
                        emittedPruneCancel = true
                    }
                    activeStageSwipeDeviceKey = nil
                    didPruneStageState = true
                }
            }
            if didPruneStageState && !emittedPruneCancel {
                stageStateEpoch &+= 1
            }
        }
        if !contacts.isEmpty {
            TrackpadProfileStore.recordActive(kind)
            presses[devKey, default: Press()].applyPolicy(for: kind)
        }
        lastFrameAt = frameTime   // 给"久闲后自愈"当判据 ✓
        reviveAttachAt = 0
        // 帧又来了 ⇒ 说明投递活着 ⇒ 把"已判死 / 暂缓重启"的旗标放下(下次再死可以再判一次 ✓)
        if mtDeliveryDead { mtDeliveryDead = false }
        if deferredRelaunchNotice { deferredRelaunchNotice = false }

        var skipTapRound = false
        if stageActive {
            let hasActiveFinger = Self.hasActiveSwipeFinger(contacts)
            var detector = stageSwipeDetectors[detectorKey] ?? StageSwipeDetector()
            let wasClaimed = detector.isClaimed
            let swipeEvent = detector.feed(
                contacts: contacts,
                time: frameTime,
                requiredFingers: stageRequiredFingers,
                overlayMode: overlayMode,
                allowSwipeUp: stageConfig.enabled,
                allowSwipeDown: stageConfig.appExposeEnabled
            )
            stageSwipeDetectors[detectorKey] = detector

            // 丢抬手帧 / staleTimeout 静默复位：detector 从 claimed 回到未 claimed 且未发终态事件 ⇒ 补发取消事件并复位拦截态
            if wasClaimed && !detector.isClaimed && swipeEvent == .none {
                if activeStageSwipeDeviceKey == detectorKey {
                    if let openKind = activeStageSwipeOpenKind {
                        let cancelEvent: StageSwipeEvent = (openKind == .workbench) ? .cancelOpen : .cancelOpenExpose
                        pendingStageEvents.append(cancelEvent)
                        activeStageSwipeOpenKind = nil
                    } else {
                        stageStateEpoch &+= 1
                    }
                    activeStageSwipeDeviceKey = nil
                } else {
                    stageStateEpoch &+= 1
                }
            }

            var eventToEnqueue: StageSwipeEvent = .none
            if swipeEvent != .none {
                let isTerminal: Bool
                switch swipeEvent {
                case .commitOpen, .cancelOpen, .commitOpenExpose, .cancelOpenExpose, .commitDismiss:
                    isTerminal = true
                case .interactiveProgress, .interactiveExposeProgress, .none:
                    isTerminal = false
                }

                if let owner = activeStageSwipeDeviceKey, owner != detectorKey {
                    // 另一块触控板正持有活跃 Stage 手势，忽略竞争设备输出
                    eventToEnqueue = .none
                } else {
                    if activeStageSwipeDeviceKey == nil {
                        let activeContacts = contacts.filter { $0.state >= 1 && $0.state <= 4 }
                        let maxMajor = activeContacts.map(\.majorAxis).max() ?? 0
                        let minSize = activeContacts.map(\.size).min() ?? 0
                        stageClaimLog = String(
                            format: "[Stage手势] 认领设备=%@ 事件=%@ 指=%d maxMajor=%.1f minSize=%.2f",
                            detectorKey, Self.stageSwipeEventLabel(swipeEvent),
                            activeContacts.count, maxMajor, minSize
                        )
                        if !isTerminal {
                            activeStageSwipeDeviceKey = detectorKey
                        }
                    } else if isTerminal {
                        activeStageSwipeDeviceKey = nil
                    }
                    eventToEnqueue = swipeEvent
                }
            }

            if detector.isClaimed {
                stageSwipeSuppressedDevices.insert(detectorKey)
                presses[devKey]?.endRound()
                skipTapRound = true
            } else if swipeEvent != .none {
                if hasActiveFinger {
                    stageSwipeSuppressedDevices.insert(detectorKey)
                } else {
                    stageSwipeSuppressedDevices.remove(detectorKey)
                }
                presses[devKey]?.endRound()
                skipTapRound = true
            } else if stageSwipeSuppressedDevices.contains(detectorKey) {
                if !hasActiveFinger {
                    stageSwipeSuppressedDevices.remove(detectorKey)
                    if activeStageSwipeDeviceKey == detectorKey {
                        activeStageSwipeDeviceKey = nil
                    }
                    presses[devKey]?.endRound()
                }
                skipTapRound = true
            } else if activeStageSwipeDeviceKey == detectorKey && !hasActiveFinger {
                activeStageSwipeDeviceKey = nil
            }

            switch eventToEnqueue {
            case .none:
                break
            case .interactiveProgress:
                activeStageSwipeOpenKind = .workbench
                if case .interactiveProgress = pendingStageEvents.last {
                    pendingStageEvents[pendingStageEvents.count - 1] = eventToEnqueue
                } else {
                    pendingStageEvents.append(eventToEnqueue)
                }
            case .interactiveExposeProgress:
                activeStageSwipeOpenKind = .expose
                if case .interactiveExposeProgress = pendingStageEvents.last {
                    pendingStageEvents[pendingStageEvents.count - 1] = eventToEnqueue
                } else {
                    pendingStageEvents.append(eventToEnqueue)
                }
            case .commitOpen, .cancelOpen, .commitOpenExpose, .cancelOpenExpose, .commitDismiss:
                activeStageSwipeOpenKind = nil
                pendingStageEvents.append(eventToEnqueue)
            }
            if !stageEventDrainScheduled && !pendingStageEvents.isEmpty {
                stageEventDrainScheduled = true
                shouldScheduleStageDrain = true
            }
        } else if !stageSwipeDetectors.isEmpty
                    || !stageSwipeSuppressedDevices.isEmpty
                    || !pendingStageEvents.isEmpty
                    || activeStageSwipeDeviceKey != nil
                    || activeStageSwipeOpenKind != nil {
            if let openKind = activeStageSwipeOpenKind {
                let cancelEvent: StageSwipeEvent = (openKind == .workbench) ? .cancelOpen : .cancelOpenExpose
                stageSwipeDetectors.removeAll()
                stageSwipeSuppressedDevices.removeAll()
                pendingStageEvents = [cancelEvent]
                activeStageSwipeDeviceKey = nil
                activeStageSwipeOpenKind = nil
                if !stageEventDrainScheduled {
                    stageEventDrainScheduled = true
                    shouldScheduleStageDrain = true
                }
            } else {
                stageSwipeDetectors.removeAll()
                stageSwipeSuppressedDevices.removeAll()
                pendingStageEvents.removeAll()
                stageEventDrainScheduled = false
                activeStageSwipeDeviceKey = nil
                stageStateEpoch &+= 1
            }
        }

        if skipTapRound {
            gestureMotionAnchors.removeValue(forKey: detectorKey)
            feedLock.unlock()
            if let stageClaimLog { glog(stageClaimLog) }
            dispatchStageSwipeOutputs(scheduleDrain: shouldScheduleStageDrain)
            return
        }

        // 未被 Stage 认领的 ≥3 指 / 5 指滑动起手阶段：位移超阈值即节流通知 NativeDockGuard，
        // 不再等待 TapRound 抬手通过时长/重量门。
        let activeForSystemGesture = contacts.filter {
            $0.state >= 1 && $0.state <= 4 && $0.size > 0.08 && $0.majorAxis < 22.0
        }
        if activeForSystemGesture.count >= 3 {
            let invCount = 1.0 / Double(activeForSystemGesture.count)
            var sumX = 0.0
            var sumY = 0.0
            for c in activeForSystemGesture {
                sumX += c.normalized.x
                sumY += c.normalized.y
            }
            let avgX = sumX * invCount
            let avgY = sumY * invCount
            if let anchor = gestureMotionAnchors[detectorKey], anchor.count == activeForSystemGesture.count {
                let move = hypot(avgX - anchor.avgX, avgY - anchor.avgY)
                if move >= Self.earlySystemGestureMoveThreshold,
                   frameTime - lastEarlySystemGestureNotifyAt >= Self.earlySystemGestureThrottleSeconds {
                    lastEarlySystemGestureNotifyAt = frameTime
                    shouldNotifyEarlySystemGesture = true
                }
            } else {
                gestureMotionAnchors[detectorKey] = (activeForSystemGesture.count, avgX, avgY)
            }
        } else {
            gestureMotionAnchors.removeValue(forKey: detectorKey)
        }

        let touching = presses[devKey, default: Press()].feed(contacts: contacts)
        if touching > 0 {
            // ★★ 2026-11-25 唤起延迟修复(根因与线程纪律见 `CaptureSessionProbe.prewarmAsync` 的头注):
            //   三指轻点从**按下**到**抬手**天然有 50–180ms 的窗口 —— 趁这段时间把截图裁决的证据
            //   在**后台**采好,抬手判卷那一步就稳定命中热缓存 ⇒ 不再在主线程同步查窗口服务器
            //   (原先那一下是 5–40ms 的偶发卡顿,正好压在"抬手 → 面板上屏"那一拍上)✓
            // ⚠️ 每轮**只投一次**:触控帧 ~120Hz,不设闸门会把后台队列刷爆 ✓
            //   (`prewarmAsync` 自己也有一道节流,这里是第二道:按"哪一轮"记,而不是按帧)✓
            if touching >= 3, presses[devKey]?.didPrewarm == false {
                presses[devKey]?.markPrewarmed()
                CaptureSessionProbe.prewarmAsync()   // 只投递,不阻塞(feedLock 在外层持有;两把锁不交叉)✓
            }
            // ⚠️ 2026-09-22 这里原本有一条"**中途开火**":四指齐压满 0.25s 就当场生效(不必抬手)✗
            //   四指下滑的前 0.25s 与"四指按住"完全一样 ⇒ 拖/滑被误判(用户实报三次 ✓)。
            //   照 LumaRing 的做法:**只在全部手指离开那一帧判**(见下面的 `judge()` ✓)——
            //   "按住"这个意图改由时长窗口 `pressHoldRange` 在抬手时认领 ✓
            //   (LumaRing 的原文只剩一句:`if (!activeCount) { fire = matched && ... }` ✓)
            feedLock.unlock()
            if shouldNotifyEarlySystemGesture {
                NativeDockGuard.shared.notifySystemGesture(reason: "多指系统手势")
                DispatchQueue.main.async {
                    ThreeFingerTap.shared.onSystemGestureActivity?()
                }
            }
            if let stageClaimLog { glog(stageClaimLog) }
            dispatchStageSwipeOutputs(scheduleDrain: shouldScheduleStageDrain)
            return
        }
        // ★ **抬手帧**(全部手指都离开)⇒ 判卷 —— 照 LumaRing:只有这一帧才可能 fire ✓
        //   ⚠️ 恢复记录(2026-09-22):我删"中途开火"那一块时,**把这一段一起切掉了** ✗
        //      ⇒ `judge()` 一夜之间没有任何调用点 ⇒ 三指点按彻底不生效 ✗
        //      (只靠"构建通过"发现不了 —— 教训:**删块之后必须回读调用点** ✓)
        // ⚠️ 2026-09-22 撤掉"确认静默 70ms 候选"✗(它建立在**错前提**上):
        //   那版以为"抬手后会有 70ms 安静" ✓,实测这台触控板**几乎每帧都有触点**
        //   (休息的手指/幽灵触点)⇒ 候选**永远**被作废 ⇒ 判卷一次都没跑 ⇒ 手势全灭 ✗
        //   (用户实报「你治好什么了, 手势不生效了... 确实不会误触了」——
        //    "不误触"是因为**什么都不触发** ✗,日志:开火 0 / 不动作 0 / 账本 1.0s 未收口)
        //   ⇒ 恢复"抬手帧当场判" ✓;单指误触由**起点清 id**那条真修复挡着 ✓
        let evidence = dragEvidencePending()
        // 拖后宽限:按压起点 = 此刻 − 整轮时长;鼠标刚抬起 + 本轮被系统抢过(证据)⇒ 宽门 ✓
        let now0 = CFAbsoluteTimeGetCurrent()
        let heldTotal = presses[devKey]?.heldTotal ?? 0
        let grace = evidence && postDragGracePending(pressStart: now0 - heldTotal)
        presses[devKey]?.applyPolicy(for: kind)
        let outcome = presses[devKey]?.judge(dragEvidence: evidence, postDragGrace: grace) ?? .rejected("")   // 先判卷(要用账本 ✓)
        // 🔬 几何账(默认关 ✓):给"滑动尾巴 vs 点按"找新判据 —— 老两个量(时长/位移)分不开 ✗
        if DebugFlags.tapGeometry, let line = presses[devKey]?.geometryLine { glog("[几何] \(line) → \(outcome)") }
        // 仅开火路径消费 `states`;同时省掉空抬手帧的数组排序与无意义主线程派发 ✓
        let states: String
        switch outcome {
        case .fireThree, .fireFour:
            states = (presses[devKey]?.statesSeen ?? []).map(String.init).joined(separator: "/")
        case .slide, .rejected:
            states = ""
        }
        presses[devKey]?.endRound()          // 再清账(id 跨轮累计 ⇒ 手指数算成 11 ✗)
        feedLock.unlock()
        if shouldNotifyEarlySystemGesture {
            NativeDockGuard.shared.notifySystemGesture(reason: "多指系统手势")
            DispatchQueue.main.async {
                ThreeFingerTap.shared.onSystemGestureActivity?()
            }
        }
        if let stageClaimLog { glog(stageClaimLog) }
        dispatchStageSwipeOutputs(scheduleDrain: shouldScheduleStageDrain)
        if case .rejected(let reason) = outcome, reason.isEmpty {
            return
        }
        let graceNote = grace ? "(拖后宽限)" : ""
        DispatchQueue.main.async {
            let tap = ThreeFingerTap.shared
            guard tap.isDiagnosticActive else { return }
            let now = CFAbsoluteTimeGetCurrent()
            switch outcome {
            case let .fireThree(held, norm, absMove, maxSize, maxMajor):
                // 开关关闭 / 截图会话 / 前台应用黑名单：必须先于冷却状态机、触感与拖拽撤销监听拦截。
                guard tap.enabled else { return }
                if ThreeFingerTap.gestureBlockedByCapture("三指点按")
                    || ThreeFingerTap.gestureBlockedByFrontmostApp("三指点按") {
                    tap.doubleTapMatcher.cancelPending()
                    return
                }
                let canConfirm = tap.canConfirmDoubleTap?() ?? false
                switch tap.doubleTapMatcher.handleThreeFingerTap(
                    at: now,
                    deviceKey: devKey,
                    doubleTapEnabled: tap.doubleTapEnabled,
                    canConfirmPendingSession: canConfirm
                ) {
                case .debounced(let since):
                    glog(String(format: "[指点按] 三指 %.0fms → 防抖(距上次 %.2fs),不重复动作", held, since))
                    return
                case .fireDoubleTapConfirm(let interval):
                    ThreeFingerTap.cancelActiveDragWatch()
                    tap.onDoubleTapConfirm?()
                    glog(String(format: "[指点按] 三指双击 %.0fms(间隔 %.0fms) → 快速切换上一应用", held, interval * 1000))
                    Haptics.fire(.summonThreeFinger)
                case .fireSingleTap:
                    DiagnosticRingBuffer.shared.recordThreeFingerFire(fourFinger: false)
                    tap.onFire?()
                    // ★ 2026-11-25:日志**挪到唤起之后** —— `glog` 是同步 stdout 写(可能几毫秒),
                    //   放在 `onFire?()` 之前会直接拖慢面板首帧。判卷本身已经在上面了(不影响可观测性)✓
                    glog(String(format: "[指点按] 三指 %.0fms[state %@] 位移 norm=%.4f abs=%.1f size=%.1f major=%.1f → 唤起(钉住)%@",
                                held, states, norm, absMove, maxSize, maxMajor, graceNote))
                    Haptics.fire(.summonThreeFinger)
                    ThreeFingerTap.logPostFirePointerDrift("三指点按")
                    ThreeFingerTap.cancelIfDragStarted(reason: "三指点按", deviceKey: devKey)
                }
            case let .fireFour(held, norm, absMove, maxSize, maxMajor):
                // 开关关闭 / 截图会话 / 前台应用黑名单：必须先于冷却状态机与触感拦截。
                guard tap.enabledFour else { return }
                if ThreeFingerTap.gestureBlockedByCapture("四指点按")
                    || ThreeFingerTap.gestureBlockedByFrontmostApp("四指点按") { return }
                guard tap.doubleTapMatcher.handleFourFingerTap(at: now) else {
                    glog(String(format: "[指点按] 四指 %.0fms → 防抖冷却中,不重复动作", held))
                    return
                }
                DiagnosticRingBuffer.shared.recordThreeFingerFire(fourFinger: true)
                tap.onFireFour?()
                // ★ 2026-11-25:同三指那一支 —— 日志让位给唤起首帧 ✓
                glog(String(format: "[指点按] 四指 %.0fms[state %@] 位移 norm=%.4f abs=%.1f size=%.1f major=%.1f → 唤起并直接进未启动环(钉住)%@",
                            held, states, norm, absMove, maxSize, maxMajor, graceNote))
                Haptics.fire(.summonFourFinger)
                ThreeFingerTap.logPostFirePointerDrift("四指点按")
                // (四指**轻点**不挂"拖拽撤销":轻点之后拖东西是正当用法 ✓ 见上面的长注 ✓)
            case let .slide(norm):
                glog(String(format: "[指点按] 滑动(位移 norm=%.3f > %.2f)→ 让给系统,不动作",
                            norm, ThreeFingerTap.maxMove))
                NativeDockGuard.shared.notifySystemGesture(reason: "多指滑动")
                tap.onSystemGestureActivity?()
            case let .rejected(reason):
                if !reason.isEmpty { glog("[指点按] \(reason)") }
            }
        }
    }

    private func stageSwipeOpenBlockReason(externalCheck: (() -> String?)?) -> String? {
        if activeMagnifyEvidenceForStageSwipe() {
            return "系统缩放手势中"
        }
        if activeDragEvidenceForStageSwipe() {
            return "拖拽进行中"
        }
        if NSEvent.pressedMouseButtons != 0 {
            return "鼠标按键按住"
        }
        if !NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            return "修饰键按住"
        }
        return externalCheck?()
    }

    /// 主线程按严格 FIFO 队列排空 Stage 上滑/下滑事件（仅队尾连续同类进度合并），杜绝跨轮次乱序。
    private func dispatchStageSwipeOutputs(scheduleDrain: Bool) {
        guard scheduleDrain else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.feedLock.lock()
            let batch = self.pendingStageEvents
            self.pendingStageEvents.removeAll(keepingCapacity: true)
            self.stageEventDrainScheduled = false
            let handler = self.onStageSwipeEvent
            let blockCheck = self.shouldBlockStageSwipeOpen
            let overlayModeCheck = self.stageOverlayMode
            let visibleCheck = self.isStageVisible
            let active = self.started
            let epoch = self.stageStateEpoch
            self.feedLock.unlock()

            if epoch != self.lastDrainedStageEpoch {
                self.lastDrainedStageEpoch = epoch
                self.stageOpenBlockedThisRound = false
                self.stageOpenBlockedAt = 0
                self.stageOpenRoundActive = false
                self.stageOpenKindOnMain = nil
            }
            guard active, !batch.isEmpty else { return }

            let staleTimeout = StageSwipeDetector.Policy().staleTimeout
            for ev in batch {
                switch ev {
                case .none:
                    continue
                case .commitDismiss:
                    // 收起已展开的 Stage 覆层永远不可拦截
                    self.stageOpenBlockedThisRound = false
                    self.stageOpenBlockedAt = 0
                    self.stageOpenRoundActive = false
                    self.stageOpenKindOnMain = nil
                    handler?(ev)
                case .interactiveProgress, .interactiveExposeProgress:
                    let now = CFAbsoluteTimeGetCurrent()
                    if self.stageOpenBlockedThisRound {
                        if self.stageOpenBlockedAt > 0 && now - self.stageOpenBlockedAt > staleTimeout {
                            self.stageOpenBlockedThisRound = false
                            self.stageOpenBlockedAt = 0
                            self.stageOpenRoundActive = false
                            self.stageOpenKindOnMain = nil
                        } else {
                            continue
                        }
                    }
                    let currentMode: StageOverlayMode = overlayModeCheck?()
                        ?? ((visibleCheck?() ?? false) ? .workbench : .none)
                    if !self.stageOpenRoundActive && currentMode == .none {
                        if let reason = self.stageSwipeOpenBlockReason(externalCheck: blockCheck) {
                            self.stageOpenBlockedThisRound = true
                            self.stageOpenBlockedAt = now
                            self.stageOpenRoundActive = false
                            self.stageOpenKindOnMain = nil
                            glog("[Stage手势] 拦截开启: \(reason)")
                            continue
                        }
                        self.stageOpenRoundActive = true
                    }
                    if case .interactiveProgress = ev {
                        self.stageOpenKindOnMain = .workbench
                    } else {
                        self.stageOpenKindOnMain = .expose
                    }
                    handler?(ev)
                case .commitOpen, .cancelOpen, .commitOpenExpose, .cancelOpenExpose:
                    let wasBlocked = self.stageOpenBlockedThisRound
                    self.stageOpenBlockedThisRound = false
                    self.stageOpenBlockedAt = 0
                    self.stageOpenRoundActive = false
                    self.stageOpenKindOnMain = nil
                    if !wasBlocked {
                        // 若系统 `.magnify` 恰好晚到并撞在提交排队瞬间，强转为取消而非锁死打开。
                        if self.activeMagnifyEvidenceForStageSwipe() {
                            switch ev {
                            case .commitOpen:
                                glog("[Stage手势] 提交瞬间命中系统缩放手势(.magnify) ⇒ 转为 cancelOpen")
                                handler?(.cancelOpen)
                            case .commitOpenExpose:
                                glog("[Stage手势] 提交瞬间命中系统缩放手势(.magnify) ⇒ 转为 cancelOpenExpose")
                                handler?(.cancelOpenExpose)
                            default:
                                handler?(ev)
                            }
                        } else {
                            handler?(ev)
                        }
                    }
                }
            }
        }
    }
}
