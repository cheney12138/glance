import AppKit
import Carbon.HIToolbox
import CoreGraphics
import GlanceCore

/// 触发层(v1.13 架构,**不再靠吞键防原生切换器**)。
///
/// 四个部件,各司其职,越往下越有特权:
/// 1. **Carbon `RegisterEventHotKey`** —— 触发键(⌘Tab)与反向(⌘⇧Tab)的收键口。系统直接把和弦交给我们,
///    前台 App 收不到,所以**不需要吞**;原生那条已由 `NativeSwitcherHotkeys` 从系统注册表上关掉。
/// 2. **`flagsTap`**(`.cgSessionEventTap` + `.listenOnly` + `flagsChanged`)—— 只听修饰键的按下/释放,
///    撑起 hold 语义(按下 = 待命,松开 = 确认)。只读 tap 从根上不碰输入法:参考实现 #5766 的血案是
///    "一个常开的 HID keyDown tap 把第三方输入法搞坏了(越南语 EVKey)",之后他们就把主 tap 改成这个配置。
/// 3. **`mouseTap`**(`.listenOnly` + `leftMouseDown`)—— ⌘+点击补焦(T7.5)的耳朵,同样只听不吞。
/// 4. **`navTap`**(`.cghidEventTap` + `.defaultTap` + `keyDown`)—— **唯一有吞键权的那个**,而且
///    创建时是禁用的,只在导航态里打开(吞 Esc/←→/Q/W/M)。参考实现同一手法(`updateEscapeAbsorptionTap`):
///    能吞的窗口缩到最小,而且它被系统停用也不影响触发(触发走 Carbon,与它无关)。
///
/// 状态机不变:`idle ─触发→ navigating ─松修饰键→(确认)idle`,`Esc` = 放弃,
/// 导航期 Q/W/M = 破坏性操作(处决即散场)。
@MainActor
final class HotkeyTapCenter {

    /// ⌘` 接管:参数 = 是否向前(⇧ = 反向 ✓)。**由 App 层装配**(Trigger 不许反向依赖 App 层 ✗,
    /// 见 `Sources/Glance/App/SameAppScreenCycler.swift` 的头注 ✓)
    var onSameAppScreenCycle: ((Bool) -> Void)?
    /// ⌘` **单独**触发 ⇒ 把预览面板提上来(2026-10-23 用户:「强化一下 ⌘` 的功能,
    /// 单独触发的时候把预览窗口提上来,语义还是当前屏幕下的」)。
    /// 与 `onSameAppScreenCycle` 同一套装配纪律:Trigger 不反向依赖 App 层 ⇒ 走闭包钩子 ✓
    var onRaisePreview: ((Bool) -> Void)?


    enum State { case idle, armed, navigating }

    /// 导航期间的一次动作。T6 面板、T7 聚焦以后订阅这个出口,不直接碰事件层。
    enum Action {
        case begin            // 首次 ⌥+Tab:进入导航态(面板应出现)
        case beginReverse     // 首次 ⇧⌥+Tab:同上,但方向相反(落点判断要用,见 PanelController)
        case next             // Tab:图标层后移
        case prev             // ⇧Tab:图标层前移
        case firstGroup      // ←:跳到**最左**的 App
        case lastGroup       // →:跳到**最右**的 App
        /// ↓:把**整个环**换成"未启动的 App"(T91)。是**内容替换**,不是多长一行 ——
        /// 用户口径:「我想的是完全覆盖掉诶, 不是 2 行的概念」。
        case enterLaunchRing
        /// ↑:换回"已启动的 App 组"。与 ↓ 成对(有进有出,不用 Esc 也能回来)
        case leaveLaunchRing
        /// ` 循环窗口:在**当前 App 的窗口之间**循环 —— 与 ←/→ 是两件事
        /// (2026-09-15 分家:原先是同一个 case,导致两个键做同一件事)
        case cycleWindowPrev
        case cycleWindowNext
        /// 数字键:直接选中环上第 N 个 App(主环 = 已启动组,启动环 = 未启动 App)
        case pickApp(Int)
        /// ⇧+数字:直接选中当前 App 的第 N 扇窗(原数字键语义,2026-11-12 让位给 pickApp)
        case pickWindow(Int)
        case confirm          // ⌥ 释放:确认(聚焦选中窗)
        case cancel           // Esc:放弃
        case yieldToCapture   // 截图中按回车:关面板、不聚焦(回车的第一所有权在截图工具,见 CaptureSessionRule)
        case quitApp          // Q:退出选中 App(T12)
        case closeWindow      // W:关闭选中窗(T12)
        case minimizeWindow   // M:最小化选中窗(T12)
        case toggleFullscreen // F:选中窗进出全屏(T29,AltTab 同键)
        case hideApp          // H:隐藏选中 App(T29,AltTab 同键)
        case openCheatSheet   // ? / /:收起当前局并打开快捷键速查窗
    }

    private(set) var state: State = .idle
    /// T6 起由面板控制器赋值;T3 阶段默认为打印。
    var onAction: ((Action) -> Void)?
    /// 会话期间的滚动(由 navTap 转来)。面板是浮层 ⇒ 滚动**只该服务于面板**,
    /// 所以 navTap 那一发被吞掉,底下的 App 收不到。
    var onScroll: ((NSEvent) -> Void)?
    /// T91 表一 ⑤:导航期里出现"**不是我们键**"的那一发 = 用户开始做别的事。
    /// 面板那边据此收掉钉住的那一局(治"牛皮糖")。**只旁观,不吞键** —— 与 onScroll 同一纪律。
    var onElsewhereInput: (() -> Void)?
    /// T7.5:⌘+左键点击(Quartz 全局坐标)。导航态里挂起(Q9-④)
    var onCmdClick: ((CGPoint) -> Void)?
    /// **跨屏送窗**的快捷键(默认 ⌘⇧M,可在设置里录 ✓)—— 脱面板的全局动作(ADR-0016 ✓)。
    /// 与触发键同一套 Carbon 注册(不吞键盘事件流,也不依赖面板 ✓)
    var onMoveWindowToNextScreen: (() -> Void)?
    /// **整组跨屏送窗**（默认 ⌘⌥⇧M 全局，或在面板打开时按 ⌘⇧M / ⌘⌥⇧M 直接搬选中 App 组全部可见窗）。
    var onMoveAppWindowsToNextScreen: (() -> Void)?
    /// **自由排窗工作台**（Stage 1）开关快捷键。
    var onStageToggle: (() -> Void)?
    /// **撤销专注清场**快捷键。
    var onStageUndoClear: (() -> Void)?
    /// **快捷套用排窗模板**（参数 `1...9`）。
    var onStageQuickApply: ((Int) -> Void)?
    /// 自由排窗工作台（Stage 1）可见期间的全局按键拦截钩子；返回 `true` 表示由工作台吞掉，绝不漏给底层前台 App。
    var onStageKeyDown: ((_ keyCode: UInt16, _ flags: CGEventFlags) -> Bool)?

    private var flagsTap: CFMachPort?
    private var mouseTap: CFMachPort?
    private var navTap: CFMachPort?
    private var hotKeyRef: EventHotKeyRef?
    private var reverseHotKeyRef: EventHotKeyRef?
    private var graveForwardHotKeyRef: EventHotKeyRef?
    private var graveReverseHotKeyRef: EventHotKeyRef?
    /// 跨屏送窗(ADR-0016)的注册句柄
    private var moveWindowHotKeyRef: EventHotKeyRef?
    private var moveAppWindowsHotKeyRef: EventHotKeyRef?
    private var stageToggleHotKeyRef: EventHotKeyRef?
    private var stageUndoClearHotKeyRef: EventHotKeyRef?
    private var stageQuickApplyHotKeyRefs: [EventHotKeyRef] = []
    private var handlerRef: EventHandlerRef?
    private var appliedTrigger: TriggerConfig?
    private var appliedTakeover = false
    private var appliedGraveTakeover = false
    private var cachedGraveTakeoverEnabled = false
    /// 当前导航会话实际跟踪的修饰键（`⌘\`` 开局时为 `.maskCommand` / `[55, 54]`，主触发键开局时为 `config` 的修饰键）。
    private var activeSessionModifierMask: CGEventFlags?
    private var activeSessionModifierKeyCodes: Set<Int64>?
    private var appliedMoveWindow: TriggerConfig?
    private var appliedMoveAppWindows: TriggerConfig?
    private var appliedStageToggle: TriggerConfig?
    private var appliedStageUndoClear: TriggerConfig?
    private var appliedStageQuickApplyEnabled = false
    private var defaultsObserver: NSObjectProtocol?
    private var stageHotkeysObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var screenLockObserver: NSObjectProtocol?

    /// 自家 Carbon 热键的签名与 id(签名用来挡住别人的热键事件串门)
    private static let hotKeySignature = OSType(0x676C6E63) // 'glnc'
    private enum HotKeyId: UInt32 {
        case forward = 1
        case reverse = 2
        case moveWindow = 3
        case moveAppWindows = 4
        case graveForward = 5
        case graveReverse = 6
        case stageToggle = 10
        case stageUndoClear = 11
        case stageQuickApply1 = 21
        case stageQuickApply2 = 22
        case stageQuickApply3 = 23
        case stageQuickApply4 = 24
        case stageQuickApply5 = 25
        case stageQuickApply6 = 26
        case stageQuickApply7 = 27
        case stageQuickApply8 = 28
        case stageQuickApply9 = 29

        var stageQuickApplySlot: Int? {
            switch self {
            case .stageQuickApply1: return 1
            case .stageQuickApply2: return 2
            case .stageQuickApply3: return 3
            case .stageQuickApply4: return 4
            case .stageQuickApply5: return 5
            case .stageQuickApply6: return 6
            case .stageQuickApply7: return 7
            case .stageQuickApply8: return 8
            case .stageQuickApply9: return 9
            default: return nil
            }
        }

        var isStageHotKey: Bool {
            self == .stageToggle || self == .stageUndoClear || stageQuickApplySlot != nil
        }

        static func stageQuickApply(slot: Int) -> HotKeyId? {
            HotKeyId(rawValue: UInt32(20 + slot))
        }
    }

    /// 1…9:直接跳到**当前 App 的第 N 扇窗**(数字 = 跳,与 ` 的"走"并存,CONTEXT.md「走 / 跳」)。
    /// **主键盘与小键盘都收**:用户原话"有时候不想用小数字键盘选窗口"——
    /// 两种到达方式都要可用,别把口子封死(2026-09-15 的教训)。
    /// 只在会话内生效:navTap 只在导航态挂着,平时数字键照旧打字。
    private static let digitKeys: [Int64: Int] = [
        0x12: 1, 0x13: 2, 0x14: 3, 0x15: 4, 0x17: 5, 0x16: 6, 0x1A: 7, 0x1C: 8, 0x19: 9,  // 主键盘
        0x53: 1, 0x54: 2, 0x55: 3, 0x56: 4, 0x57: 5, 0x58: 6, 0x59: 7, 0x5B: 8, 0x5C: 9,  // 小键盘
    ]

    private static let keyLeft: Int64 = 0x7B
    private static let keyRight: Int64 = 0x7C

    /// ↓ / ↑(T91):**换环**。环里装的东西整体换掉 —— 下 = 未启动的 App,上 = 已启动的 App 组。
    /// 这两个键在导航期本来是空档(`←/→` 是首/末 App)。放进 navKeys = 会话期被我们吞掉,
    /// 底下的 App 收不到 —— 与其它导航键同一个约定。
    private static let keyDown: Int64 = 0x7D
    private static let keyUp: Int64 = 0x7E
    private static let keyEsc: Int64 = 0x35
    private static let keyReturn: Int64 = 0x24
    /// 空格(0x31)—— **确认**,与回车同一支(2026-09-22 用户要求:「有时候回车确认太麻烦了,
    /// 手还要移动到右边,新增一个空格确认的功能吧」)。
    /// ⚠️ 两条边界,写在这里免得以后被"优化"掉:
    ///   · **按住触发键(⌘)的那一局**,空格会组成 ⌘Space —— 那是系统 Spotlight 的热键,
    ///     可能**先于**我们的 tap 被系统收走 ⇒ 那一局空格不一定到得了我们手里(松 ⌘ 确认照旧有效 ✓);
    ///   · 三指唤起是**钉住**局(没有 ⌘),空格就是纯空格 ⇒ 一定会走到我们这里 ✓ 也正是用户的主用法 ✓。
    /// 既已进 `navKeys` ⇒ 导航期会被**吞掉**(底下的 App 收不到空格、不会翻页)✓ 与其它导航键同一约定 ✓。
    private static let keySpace: Int64 = 0x31
    private static let keyQ: Int64 = 0x0C
    private static let keyW: Int64 = 0x0D
    private static let keyM: Int64 = 0x2E
    private static let keyF: Int64 = 0x03
    private static let keyH: Int64 = 0x04
    /// `/` (`kVK_ANSI_Slash = 0x2C`): 导航态按 `?` (`⇧/`) 或 `/` 打开快捷键速查窗。
    /// 修饰键门禁天然放行当前触发修饰键（如按住 ⌘ 不松）与 ⇧，并吞掉按键不透传给底层 App。
    private static let keySlash: Int64 = 0x2C
    /// 导航期被吞的固定键:方向/Esc/Enter + Q/W/M 破坏性键盘操作(CONTEXT.md)+ 数字 1…9
    /// ⚠️ 唯一的例外是**截图会话里的回车**:那一发不吞(它是截图工具的"完成"),见 `handleReturn()`
    ///
    /// ⚠️ 数字**必须在这里登记**:`handleNavKey` 第一句就是
    /// `guard Self.navKeys.contains(keyCode) else { return false }` —— 这是一道**前置闸门**,
    /// 没登记就走不到后面的 switch(第一次加数字键时漏了这步,功能会**静默失效**:
    /// 按 2 不选中,还把 "2" 放行给底下的 App)。
    /// `Set([...])` 必须显式写:直接写数组字面量再 `.union` 会被推成 `[Int64]`(实测编译错)。
    private static let navKeys: Set<Int64> =
        Set([keyLeft, keyRight, keyDown, keyUp, keyEsc, keyReturn, keySpace, keyQ, keyW, keyM, keyF, keyH, keyGrave, keySlash])
            .union(digitKeys.keys)
    /// **⌘ + 动作键**(全匹配)⇒ 作用在"选中的那个 App / 那一扇窗"上。
    ///
    /// 病例(2026-09-21 用户实报「三指唤起后按 q/w/f/m/h 只会关面板」):用户按的是 **⌘Q/⌘W/⌘M/⌘H/⌘F**
    /// ⇒ 那一发带 ⌘ ⇒ 撞上"修饰键门禁"(`pinnedSession ? [] : config.modifierMask`)被当成"不是我们的键"放行 ✗
    /// ⇒ 而放行的副作用正是 `onElsewhereInput()` ⇒ **关面板,动作一个都没做** ✓。
    /// 为什么 ⌘Tab 唤起时正常:那是**按住触发键**的局(⌘ 本来就在 `config.modifierMask` 里,门禁放行它)✓;
    /// 三指唤起是"钉住"局(允许集为空)✗ ⇒ 差别就在这里。
    /// 用户口径:「那肯定是**全匹配**啊。快捷键还能模糊匹配吗。」⇒
    /// 判据 = 修饰键**恰好**是 ⌘(多一个 ⇧/⌃/⌥ 都不算):⌘⇧Q 是注销、⌃⌘W/⌥⌘W 是用户自己的热键 ✓
    /// ⇒ 一律放行,绝不动用户选中的窗(守住 2026-09-17「⌃⌘W 误杀」那次病例)✓。
    private static let cmdActionKeys: [Int64: Action] = [
        keyQ: .quitApp, keyW: .closeWindow, keyM: .minimizeWindow,
        keyF: .toggleFullscreen, keyH: .hideApp,
    ]
    
    /// `(kVK_ANSI_Grave = 0x32):全局接管走 Carbon RegisterEventHotKey + NativeHotkeys(27, 220)，
    /// 不再常开 `.cghidEventTap`(`navTap`)；会话期仍由 `navTap` 处理连按 `` ` `` 切换同 App 窗口。
    /// 默认**开**:由 `KeyDefaults.takeoverGraveCyclesWindows` / `KeyDefaults.graveCyclesWindows` 统一定义。
    private static let keyGrave: Int64 = 0x32
    /// ⌘` 的**新语义**(2026-10-27 用户口径):触发时直接唤起"只有窗口/轨道的托盘"(没有环),
    /// 默认先切一扇(预览下一次切换),**松手才真正切窗**;Esc / 点空白 = 放弃。
    /// 返回 `true` = 这一发我们接了(进入会话);`false` = **不接**(例如前台 App 只有 1 扇窗,
    /// 单窗不开盘，但 Carbon + CGS 27/220 已拦截，绝不漏给系统原生 ⌘` 跨屏抢焦)✓
    var onWindowsSession: ((Bool) -> Bool)?
    /// 接管系统 ⌘` 的开关(opt-in;`object(forKey:)` 区分"没写过"与"写成 false" ✓ —— 同 `Keys` 其它开关)
    private static var graveTakeoverEnabled: Bool {
        UserDefaults.standard.object(forKey: Keys.triggerTakeoverGraveCyclesWindows) as? Bool
            ?? KeyDefaults.takeoverGraveCyclesWindows
    }

    /// 「唤起即切换」(默认开 ✓;与设置面板同一个键、现读 ✓)
    private static var advanceOnOpen: Bool {
        UserDefaults.standard.object(forKey: Keys.switchAdvanceOnOpen) as? Bool ?? KeyDefaults.advanceOnOpen
    }

    private static var graveCyclesWindows: Bool {
        UserDefaults.standard.object(forKey: Keys.switchGraveCyclesWindows) as? Bool ?? KeyDefaults.graveCyclesWindows
    }
    /// 面板出现期间是否接管滚动(设置里的「双指滑动换组」,默认开)。
    /// 关掉时必须**放行**:设置里的说明写着"关闭后…照常交给底下的应用"。
    private static var scrollMovesSelection: Bool {
        UserDefaults.standard.object(forKey: Keys.switchScrollMovesSelection) as? Bool ?? true
    }

    /// 钉住开关:松 ⌥ 不关面板,状态机保持导航态,Enter 接手确认权(用户实评"还挺实用")
    // ★ 2026-09-22:从 `DebugFlags.pinPanelOnRelease`(调试键,每次启动被清 ✗)提升为**用户设置** ✓
    //   优先看启动参数(自动化测试用 ✓),否则看设置里那一行 ✓
    private var pinPanel: Bool { Keys.pinOnRelease }   // 唯一读取点(见 Keys.pinOnRelease)✓

    /// **三指点按起来的那一局**:没有键可松 ⇒ 松手语义整个不适用。
    /// 与上面的调试旋钮分开:`pinPanel` 是"按住也钉住"(调试),这个是"本来就没握住"。
    private var pinnedSession = false

    /// 当前这一局是不是**手势钉住**的(没有可松的键)。
    /// 只读出口:面板那边要据此区分"这里该不该等松手确认"(与 `state` 一起读)。
    var isPinnedSession: Bool { pinnedSession }


    // MARK: - 生命周期

    func start() {
        // 权限恢复后重装:门禁关过 = tap refs 还在但全部被禁 ⇒ 先拆干净再走标准装配
        // (不复用旧 tap:授权状态变化后旧 tap 的合法性不可信,重建最稳)
        if flagsTap != nil, !permissionGateOpen {
            teardownTaps()
        }
        guard flagsTap == nil else { return }
        permissionGateOpen = true   // 门禁重开(权限恢复后重装触发层时走这里)
        // ★ 重装 = 新生命周期:状态机可能还卡在上次门禁关闭前的 navigating
        //   (那时 flagsTap 已死,没有事件能把它拉回 idle)⇒ 先复位再对账 navTap,
        //   否则 updateNavTap 会按旧状态把吞键 tap 无条件拉起来 ✗
        pinnedSession = false
        state = .idle
        activeSessionModifierMask = nil
        activeSessionModifierKeyCodes = nil
        selfDisabledNavTapAt = 0   // 旧 tap 的回显不再来,时间戳复位
        // 脏退出标记消费与启动归还已收口至 `NativeHotkeyGuards.recoverDirtyExitOnLaunch()`（且撤权时 `closePermissionGate()` 已归还）；
        // 这里不再无条件 `restoreAll()`，避免无快照回退 `true` 覆写用户原本关闭的 1/2/27/220。
        normalizeLegacyTakeoverState()

        installEventHandler()
        flagsTap = makeTap(at: .cgSessionEventTap, options: .listenOnly, types: [.flagsChanged])
        // leftMouseUp 也在:拖后宽限要"鼠标刚抬起"的时刻(见 ThreeFingerTap 拖后宽限段 ✓)
        mouseTap = makeTap(at: .cgSessionEventTap, options: .listenOnly, types: [.leftMouseDown, .leftMouseUp])
        navTap = makeTap(at: .cghidEventTap, options: .defaultTap, types: [.keyDown, .scrollWheel])
        navTapFreshlyCreated = true
        guard flagsTap != nil else {
            print("[Glance] 触发层创建失败——辅助功能权限未就绪,触发层不工作")
            return
        }
        let initialTrigger = TriggerConfig.load()
        cachedGraveTakeoverEnabled = Self.graveTakeoverEnabled
        registerTrigger(initialTrigger)
        NativeHotkeys.apply(
            trigger: initialTrigger,
            takeover: TriggerConfig.takeoverEnabled,
            graveTakeover: cachedGraveTakeoverEnabled
        )
        observeTriggerChanges()
        observeLifecycleChanges()
        // ★ 2026-11-09 病例(用户实报「赋权之后 ⌘Tab 能唤起但 Tab 不能移动」):
        //   门禁重装后 navTap 是 **disabled 创建的**(makeTap 里 enable: options == .listenOnly,
        //   navTap 是 defaultTap ⇒ false),重装完必须立刻对账一次。
        //   ⚠️ 此时 permissionGateOpen 已在 start() 开头置回 true ✓
        updateNavTap()
        print("[Glance] 触发层上线(Carbon 热键 + 3 tap;只有会话期的 navTap 有吞键权)")
    }

    /// 归一历史状态:老版本把"接管"记在触发键上(键写成 ⌘Tab 就算接管),而现在的口径是
    /// **必须用户显式开过那个开关**。于是:没开过开关、却留着一条与系统热键重叠的触发键
    /// → 清掉它、回到 ⌥Tab,并把系统热键还回去。想接管,去设置里开那一个开关(它会同时把键写成 ⌘Tab)。
    private func normalizeLegacyTakeoverState() {
        guard !TriggerConfig.takeoverEnabled,
              NativeHotkeys.overlapsNativeHotkey(TriggerConfig.load()) else { return }
        UserDefaults.standard.removeObject(forKey: Keys.triggerKeyCode)
        UserDefaults.standard.removeObject(forKey: Keys.triggerModifier)
        print("[T13] 未开启「接管系统切换器」:触发键已归位到 ⌥Tab,系统热键一行没动")
    }

    /// 预留(设置面板录制改键、二期补焦):整体停/启输入管线
    func suspend() {
        for tap in [flagsTap, mouseTap, navTap].compactMap({ $0 }) {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
    }

    /// 拆掉全部 tap 并清空 refs(权限门禁关闭后重装前用:旧 tap 在授权变化后不可信)
    private func teardownTaps() {
        // ★ 2026-11-09 病例:授权被删后 tapEnable(含 disable)可能同步挂死主线程
        //   ⇒ 一律不调,直接 invalidate(本地,含停用语义)+ 摘 runLoop source ✓
        if let tap = flagsTap { CFMachPortInvalidate(tap) }
        if let tap = mouseTap { CFMachPortInvalidate(tap) }
        if let tap = navTap { CFMachPortInvalidate(tap) }
        for source in tapSources {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        tapSources = []
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let screenLockObserver {
            DistributedNotificationCenter.default().removeObserver(screenLockObserver)
            self.screenLockObserver = nil
        }
        flagsTap = nil
        mouseTap = nil
        navTap = nil
    }

    /// 权限门禁(2026-11-05 病例):辅助功能授权被删后,吞键 tap 的重开循环会冻死全系统事件。
    /// PermissionMonitor 权限从齐变缺时调用:拆掉全部 tap + 拒绝一切重开。
    /// 修复后 GlanceApp onChange 会走 start() 重装(权限恢复时)。
    private(set) var permissionGateOpen = true

    /// 供顶层诊断采集器读取各 CGEventTap 的实时启停态（只读，不暴露内部 port）。
    var diagnosticTapState: DiagnosticReport.TapState {
        DiagnosticReport.TapState(
            flags: flagsTap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false,
            mouse: mouseTap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false,
            nav: navTap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false
        )
    }

    /// 权限门禁:关上 = 拆 tap + 反注册热键 + 归还原生系统热键 + 任何重开调用都被拒
    func closePermissionGate() {
        permissionGateOpen = false
        // ★ 不 tapEnable(false) —— 2026-11-09 病例:授权被删后 tapEnable 可能同步 XPC
        //   挂死主线程(enable:true 铁证;false 是同一把锁的另一面,不赌)。直接 invalidate:
        //   本地操作,不走对账,且 invalidate 本身就含停用语义 ✓
        for tap in [flagsTap, mouseTap, navTap].compactMap({ $0 }) {
            CFMachPortInvalidate(tap)
        }
        teardownTaps()
        unregisterHotKeys()
        NativeHotkeys.restoreAll()
        // 复位会话状态(reviewer M1):门禁关后 flagsTap 死了,没有任何事件能把
        // 状态机拉回 idle ⇒ 卡死在 navigating 到下一次 start()。先置门禁再 setState
        // (C2 修后 setState→updateNavTap 已被守卫挡住,顺序只是防御性保险)
        pinnedSession = false
        setState(.idle)
        glog("[T13] 权限门禁关闭:全部 tap 已拆、Carbon 热键已反注册、原生热键已归还")
        // 另一半(2026-11-09 用户实报「没给权限三指还能唤起」):三指/四指走 MultitouchSupport
        // 私有框架,**不需要辅助功能权限** —— 门禁只拆 CGEvent tap 拆不到它。同层直呼,全拆。
        ThreeFingerTap.shared.stop()
    }

    func resume() {
        guard permissionGateOpen else {
            trace("[T13] resume 被门禁拒绝(权限未齐)")
            return
        }
        for tap in [flagsTap, mouseTap].compactMap({ $0 }) {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        updateNavTap()
    }

    /// 键盘路径之外的会话终结(鼠标点卡片确认/面板外点击放弃等):面板控制器每次
    /// dismiss 必须调这个,否则钉住模式下状态机永远卡在 navigating,⌥Tab 再也唤不醒
    /// ——实机现形:鼠标确认后 switcher 永久失能
    func endSession() { pinnedSession = false; setState(.idle) }

    /// 三指点按的入口:没有触发键的按下,所以直接进导航态。
    /// 已在跑就不重开(手势抖动不产生第二局;面板窗口复用,重开只会把状态搅乱)。
    @discardableResult
    func beginPinnedSession() -> Bool {
        // ⚠️ 2026-10-26 病例(用户实报「不唤起面板时 ⌘` 失灵」):
        //   触发键本身就是 ⌘ ⇒ 按下 ⌘` 的**第一拍**状态已经是 `.armed`(修饰键按住的待命态),
        //   而这里原来只放行 `.idle` ⇒ **什么都不做,但 ⌘` 已经被吞掉** = 完全失灵 ✗
        //   (日志:`[热键] tap 看见 \` state=armed takeover=true tapEnabled=true` 之后一行都没有)
        //   ⇒ `.armed` 也是合法起点 ✓
        guard state == .idle || state == .armed else { return false }
        pinnedSession = true
        setState(.navigating)
        emit(.begin)
        return true
    }

    // MARK: - Carbon 热键(触发键)

    private func installEventHandler() {
        guard handlerRef == nil else { return }
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        // GetEventDispatcherTarget:不需要辅助功能权限(AltTab 的注释:GetEventMonitorTarget /
        // GetApplicationEventTarget 也行,但那两个要权限)
        InstallEventHandler(GetEventDispatcherTarget(), hotKeyEventHandler, types.count, &types,
                            Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
    }

    private func registerTrigger(_ config: TriggerConfig) {
        unregisterHotKeys()
        hotKeyRef = registerHotKey(config, extras: [], id: .forward)
        reverseHotKeyRef = registerHotKey(config, extras: [.maskShift], id: .reverse)
        var registeredChords: [(Int64, CGEventFlags)] = [
            (config.keyCode, config.modifierMask),
            (config.keyCode, config.modifierMask.union(.maskShift)),
        ]
        let hasCollision: (TriggerConfig) -> Bool = { candidate in
            registeredChords.contains { $0.0 == candidate.keyCode && $0.1 == candidate.modifierMask }
        }
        // ★ ⌘` / ⌘⇧` 接管迁至 Carbon + NativeHotkeys(27, 220)，非会话期不再常开 navTap
        if cachedGraveTakeoverEnabled,
           let graveCfg = TriggerConfig.make(keyCode: Int64(kVK_ANSI_Grave), modifier: "command") {
            if hasCollision(graveCfg) {
                glog("[热键] ⌘` 接管与主触发键冲突，跳过 Carbon 注册")
            } else {
                graveForwardHotKeyRef = registerHotKey(graveCfg, extras: [], id: .graveForward)
                registeredChords.append((graveCfg.keyCode, graveCfg.modifierMask))
            }
            let graveShiftMask = graveCfg.modifierMask.union(.maskShift)
            if registeredChords.contains(where: { $0.0 == graveCfg.keyCode && $0.1 == graveShiftMask }) {
                glog("[热键] ⌘⇧` 接管与已注册热键冲突，跳过 Carbon 注册")
            } else {
                graveReverseHotKeyRef = registerHotKey(graveCfg, extras: [.maskShift], id: .graveReverse)
                registeredChords.append((graveCfg.keyCode, graveShiftMask))
            }
            glog("[热键] ⌘` / ⌘⇧` Carbon 接管注册完成 (forward=\(graveForwardHotKeyRef != nil) reverse=\(graveReverseHotKeyRef != nil))")
        }
        // ★ 跨屏送窗(ADR-0016):**独立**的和弦(默认 ⌘⇧M ✓),与触发键各注册各的 ✓
        let moveCfg = TriggerConfig.loadMoveWindow()
        if hasCollision(moveCfg) {
            glog("[热键] 送窗键 \(moveCfg.display) 与已注册热键冲突，跳过 Carbon 注册")
        } else {
            moveWindowHotKeyRef = registerHotKey(moveCfg, extras: [], id: .moveWindow)
            registeredChords.append((moveCfg.keyCode, moveCfg.modifierMask))
            glog("[热键] 送窗键注册 = \(moveCfg.display)")
        }
        let moveAllCfg = TriggerConfig.loadMoveAppWindows()
        if hasCollision(moveAllCfg) {
            glog("[热键] 整组送窗键 \(moveAllCfg.display) 与触发/单窗送窗键冲突，跳过 Carbon 注册")
        } else {
            moveAppWindowsHotKeyRef = registerHotKey(moveAllCfg, extras: [], id: .moveAppWindows)
            registeredChords.append((moveAllCfg.keyCode, moveAllCfg.modifierMask))
            glog("[热键] 整组送窗键注册 = \(moveAllCfg.display)")
        }
        // ★ 自由排窗工作台（Stage 1）：复用同一套 Carbon 热键通道，不干扰 navTap
        let stageToggleCfg = TriggerConfig.loadStageToggle()
        if hasCollision(stageToggleCfg) {
            glog("[热键] 自由排窗开关 \(stageToggleCfg.display) 与已注册热键冲突，跳过 Carbon 注册")
        } else {
            stageToggleHotKeyRef = registerHotKey(stageToggleCfg, extras: [], id: .stageToggle)
            registeredChords.append((stageToggleCfg.keyCode, stageToggleCfg.modifierMask))
            glog("[热键] 自由排窗开关注册 = \(stageToggleCfg.display)")
        }
        let stageUndoCfg = TriggerConfig.loadStageUndoClear()
        if hasCollision(stageUndoCfg) {
            glog("[热键] 撤销专注清场 \(stageUndoCfg.display) 与已注册热键冲突，跳过 Carbon 注册")
        } else {
            stageUndoClearHotKeyRef = registerHotKey(stageUndoCfg, extras: [], id: .stageUndoClear)
            registeredChords.append((stageUndoCfg.keyCode, stageUndoCfg.modifierMask))
            glog("[热键] 撤销专注清场注册 = \(stageUndoCfg.display)")
        }
        let stageQuickEnabled = StagePolicy.isQuickApplyEnabled()
        if stageQuickEnabled {
            for (index, kc) in TriggerConfig.stageQuickApplyKeyCodes.enumerated() {
                let slot = index + 1
                guard let id = HotKeyId.stageQuickApply(slot: slot),
                      let quickCfg = TriggerConfig.make(keyCode: Int64(kc), modifier: "ctrl+opt") else { continue }
                if hasCollision(quickCfg) {
                    glog("[热键] 快捷套用槽 \(slot) (\(quickCfg.display)) 与已注册热键冲突，跳过")
                    continue
                }
                if let ref = registerHotKey(quickCfg, extras: [], id: id) {
                    stageQuickApplyHotKeyRefs.append(ref)
                    registeredChords.append((quickCfg.keyCode, quickCfg.modifierMask))
                }
            }
            glog("[热键] 快捷套用 ⌃⌥1…9 注册 \(stageQuickApplyHotKeyRefs.count) 槽")
        }
        appliedTrigger = config
        appliedTakeover = TriggerConfig.takeoverEnabled
        appliedGraveTakeover = cachedGraveTakeoverEnabled
        appliedMoveWindow = moveCfg
        appliedMoveAppWindows = moveAllCfg
        appliedStageToggle = stageToggleCfg
        appliedStageUndoClear = stageUndoCfg
        appliedStageQuickApplyEnabled = stageQuickEnabled
        let take = NativeHotkeys.plan(
            for: config,
            takeover: appliedTakeover,
            graveTakeover: appliedGraveTakeover
        ).disable.isEmpty ? "否" : "是"
        print("[T13] 触发键注册:\(config.display)(+ ⇧ 反向);接管原生 = \(take)")
        // ★ 2026-09-22 加:这条原来只 print 到 stdout ⇒ trace.log 里**看不到** ✗
        //   病例:「单指单击怎么也唤起了」—— 我先要能确认"到底注册的是哪个和弦" ✓
        glog("[热键] 触发键注册 = \(config.display)(+⇧ 反向) · 接管原生 = \(take)")
    }

    private func registerHotKey(_ config: TriggerConfig, extras: CGEventFlags, id: HotKeyId) -> EventHotKeyRef? {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: id.rawValue)
        let status = RegisterEventHotKey(UInt32(config.keyCode),
                                        Self.carbonModifiers(config.modifierMask.union(extras)),
                                        hotKeyID, GetEventDispatcherTarget(), 0, &ref)
        if status != noErr {
            print("[T13] RegisterEventHotKey 失败 id=\(id.rawValue) status=\(status)(多半是这个组合已被系统/别的 App 占用)")
            return nil
        }
        return ref
    }

    private func unregisterHotKeys() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let reverseHotKeyRef { UnregisterEventHotKey(reverseHotKeyRef) }
        if let graveForwardHotKeyRef { UnregisterEventHotKey(graveForwardHotKeyRef) }
        if let graveReverseHotKeyRef { UnregisterEventHotKey(graveReverseHotKeyRef) }
        if let moveWindowHotKeyRef { UnregisterEventHotKey(moveWindowHotKeyRef) }
        if let moveAppWindowsHotKeyRef { UnregisterEventHotKey(moveAppWindowsHotKeyRef) }
        if let stageToggleHotKeyRef { UnregisterEventHotKey(stageToggleHotKeyRef) }
        if let stageUndoClearHotKeyRef { UnregisterEventHotKey(stageUndoClearHotKeyRef) }
        for ref in stageQuickApplyHotKeyRefs { UnregisterEventHotKey(ref) }
        hotKeyRef = nil
        reverseHotKeyRef = nil
        graveForwardHotKeyRef = nil
        graveReverseHotKeyRef = nil
        moveWindowHotKeyRef = nil
        moveAppWindowsHotKeyRef = nil
        stageToggleHotKeyRef = nil
        stageUndoClearHotKeyRef = nil
        stageQuickApplyHotKeyRefs.removeAll()
    }

    private static func carbonModifiers(_ flags: CGEventFlags) -> UInt32 {
        var mods: UInt32 = 0
        if flags.contains(.maskCommand) { mods |= UInt32(cmdKey) }
        if flags.contains(.maskAlternate) { mods |= UInt32(optionKey) }
        if flags.contains(.maskControl) { mods |= UInt32(controlKey) }
        if flags.contains(.maskShift) { mods |= UInt32(shiftKey) }
        return mods
    }

    /// 最近一次 `navTap` 处理掉触发键续按的时间戳（双保险去重，防 Secure Input 解除临界拍双跳）
    private var lastNavRepeatAt: CFAbsoluteTime = 0

    /// 实时查询会话/触发修饰键此刻是否仍处于物理按住态(会话合成态 ∪ 硬件 HID 态)。
    /// Carbon `RegisterEventHotKey` 与 `CGEventTap`(`flagsChanged`)分属两条独立事件通道:
    /// 超快点按(4ms 内松开 ⌘)时,`flagsChanged(down=false)` 会先于 `kEventHotKeyPressed` 到达主循环。
    private func isTriggerModifierCurrentlyHeld(mask overrideMask: CGEventFlags? = nil) -> Bool {
        let mask: CGEventFlags
        if let overrideMask {
            mask = overrideMask
        } else if state == .navigating, let activeMask = activeSessionModifierMask {
            mask = activeMask
        } else {
            mask = (appliedTrigger ?? TriggerConfig.load()).modifierMask
        }
        guard !mask.isEmpty else { return false }
        if CGEventSource.flagsState(.combinedSessionState).contains(mask) {
            return true
        }
        return CGEventSource.flagsState(.hidSystemState).contains(mask)
    }

    /// Carbon 热键事件回调(主线程,由主 runLoop 的事件分发器投递)
    fileprivate func handleHotKey(_ id: UInt32, pressed: Bool) {
        guard permissionGateOpen else { return }
        guard let hotKey = HotKeyId(rawValue: id) else { return }
        if !pressed {
            guard hotKey != .moveWindow && hotKey != .moveAppWindows && !hotKey.isStageHotKey else { return }
            let releaseHeld: Bool
            if hotKey == .graveForward || hotKey == .graveReverse {
                releaseHeld = isTriggerModifierCurrentlyHeld(mask: activeSessionModifierMask ?? .maskCommand)
            } else {
                releaseHeld = isTriggerModifierCurrentlyHeld()
            }
            if HotkeySessionRule.shouldReconcileConfirmWhileNavigating(
                isNavigating: state == .navigating,
                modifierCurrentlyHeld: releaseHeld,
                pinOnRelease: pinPanel,
                pinnedSession: pinnedSession
            ) {
                glog("[热键] Carbon 热键释放对账:修饰键已松开 ⇒ 立即确认收场")
                setState(.idle)
                emit(.confirm)
            }
            return
        }
        // 按下任意热键先标脏双击 ⌥ 状态，根治 `⌥Tab` 等热键与双击 `⌥` 撞车
        DoubleOptionTap.shared.markDirty()
        trace("hotkey \(hotKey) pressed state=\(state)")
        // ★ 送窗键(ADR-0016)与面板/会话状态**完全无关** ⇒ 在动状态机之前分派掉 ✓
        //   (它不该把 state 设成 navigating,也不该因为"正在导航"而被丢掉 ✗)
        if hotKey == .moveWindow {
            glog("[热键] \(TriggerConfig.loadMoveWindow().display) → 送窗")
            onMoveWindowToNextScreen?()
            return
        }
        if hotKey == .moveAppWindows {
            glog("[热键] \(TriggerConfig.loadMoveAppWindows().display) → 整组送窗")
            onMoveAppWindowsToNextScreen?()
            return
        }
        if hotKey == .stageToggle {
            glog("[热键] \(TriggerConfig.loadStageToggle().display) → 自由排窗开关")
            onStageToggle?()
            return
        }
        if hotKey == .stageUndoClear {
            glog("[热键] \(TriggerConfig.loadStageUndoClear().display) → 撤销专注清场")
            onStageUndoClear?()
            return
        }
        if let slot = hotKey.stageQuickApplySlot {
            glog("[热键] ⌃⌥\(slot) → 快捷套用排窗模板")
            onStageQuickApply?(slot)
            return
        }
        // ★ 久闲后的第一发触发键:先问一句"多指设备还活着吗"——
        //   合盖一夜后 Multitouch 回调会死,而自愈原来住在喂帧路径里(没帧 ⇒ 永远不触发 ✗)
        ThreeFingerTap.shared.recoverIfStale()
        // ★ ⌘` / ⌘⇧` 窗口切换局（Carbon + NativeHotkeys 27/220，零常开 navTap）
        if hotKey == .graveForward || hotKey == .graveReverse {
            let forward = hotKey == .graveForward
            if state == .navigating {
                let secure = IsSecureEventInputEnabled()
                let navDisabled = navTap.map { !CGEvent.tapIsEnabled(tap: $0) } ?? true
                if (secure || navDisabled), CFAbsoluteTimeGetCurrent() - lastNavRepeatAt > 0.04 {
                    DiagnosticRingBuffer.shared.recordSecureInputFallback()
                    glog("[热键] Carbon ⌘` 续按兜底 → \(forward ? "cycleWindowNext" : "cycleWindowPrev")(secure=\(secure) navDisabled=\(navDisabled))")
                    emit(forward ? .cycleWindowNext : .cycleWindowPrev)
                }
                if HotkeySessionRule.shouldReconcileConfirmWhileNavigating(
                    isNavigating: state == .navigating,
                    modifierCurrentlyHeld: isTriggerModifierCurrentlyHeld(),
                    pinOnRelease: pinPanel,
                    pinnedSession: pinnedSession
                ) {
                    glog("[热键] ⌘` 续按到达时修饰键已松开 ⇒ 立即确认收场")
                    setState(.idle)
                    emit(.confirm)
                }
                return
            }
            CaptureSessionProbe.prewarmAsync()
            pinnedSession = false
            let cmdHeld = isTriggerModifierCurrentlyHeld(mask: .maskCommand)
            if onWindowsSession?(forward) == true {
                if !cmdHeld && !pinPanel {
                    glog("[热键] ⌘` \(forward ? "正向" : "反向") 到达时 ⌘ 已松开 — 即刻快切兑现(进之前的状态=\(state))")
                    setState(.idle)
                    emit(.confirm)
                } else {
                    glog("[热键] ⌘` \(forward ? "正向" : "反向") 开窗口局 — 进之前的状态=\(state)")
                    activeSessionModifierMask = .maskCommand
                    activeSessionModifierKeyCodes = [55, 54]
                    setState(.navigating)
                }
            } else {
                glog("[热键] ⌘` \(forward ? "正向" : "反向") 单窗不开盘（已由 Carbon+CGS 27/220 拦截）")
            }
            return
        }
        // ★ 2026-11-21 病例(用户实报「重启后 ⌘Tab 能唤起但 Tab 无法移动」):
        //   实机铁证(`trace.log` 2204s→2522s + `ioreg`):Google Chrome(pid=1021) 占着 macOS
        //   Secure Event Input(`IsSecureEventInputEnabled() == true`),WindowServer 静默屏蔽全部
        //   `CGEventTap` 的 `keyDown`(`navTap` 0 回调、且不发 tapDisabled),但 Carbon `kEventHotKeyPressed`
        //   与 `flagsTap` 照常送达每一次续按(`2522554ms / 2522704ms / 2522854ms`)。
        //   旧版 `guard state != .navigating else { return }` 把这些续按全部丢掉 ⇒ 面板能开但按 Tab 不动 ✗。
        //   正常态(Secure Input 关且 navTap 活跃):`navTap` 吞掉 Tab 走 repeat 路径,Carbon 不重复动作;
        //   盲态(Secure Input 开 / navTap 未启用 / navTap 为空):`navTap` 必然收不到 keyDown,
        //   直接由 Carbon 兜底驱动 `.next` / `.prev`,并加 40ms 去重窗防临界双跳 ✓。
        if state == .navigating {
            let secure = IsSecureEventInputEnabled()
            let navDisabled = navTap.map { !CGEvent.tapIsEnabled(tap: $0) } ?? true
            if (secure || navDisabled), CFAbsoluteTimeGetCurrent() - lastNavRepeatAt > 0.04 {
                DiagnosticRingBuffer.shared.recordSecureInputFallback()
                glog("[热键] Carbon 续按兜底 → \(hotKey == .reverse ? "prev" : "next")(secure=\(secure) navDisabled=\(navDisabled))")
                emit(hotKey == .reverse ? .prev : .next)
            }
            if HotkeySessionRule.shouldReconcileConfirmWhileNavigating(
                isNavigating: state == .navigating,
                modifierCurrentlyHeld: isTriggerModifierCurrentlyHeld(),
                pinOnRelease: pinPanel,
                pinnedSession: pinnedSession
            ) {
                glog("[热键] 续按到达时修饰键已松开 ⇒ 立即确认收场")
                setState(.idle)
                emit(.confirm)
            }
            return
        }
        // 方向要传下去:「唤起即切换」开着时,正向落"上一个 App"、反向落"最后一个"
        CaptureSessionProbe.prewarmAsync()
        let forward = hotKey != .reverse
        let config = appliedTrigger ?? TriggerConfig.load()
        let modifierHeld = isTriggerModifierCurrentlyHeld(mask: config.modifierMask)
        pinnedSession = false
        switch HotkeySessionRule.decideOnHotKeyOpen(
            modifierCurrentlyHeld: modifierHeld,
            pinOnRelease: pinPanel
        ) {
        case .immediateFastSwitch:
            // ★ 2026-12-02 病例(`trace.log` 6132259ms→6132263ms→6132266ms 铁证):
            //   超快点按 ⌘Tab(4ms 内松开 ⌘)时,`flagsTap` 先送达 `flagsChanged(down=false)` 把状态从
            //   `armed` 复位回 `idle`,3ms 后 Carbon `kEventHotKeyPressed` 才进主循环。
            //   此时物理 ⌘ 早已抬起、后续再无释放事件到达;直接保持 `.idle` 并连发 `begin` + `confirm` 静默快切 ✓
            glog("[热键] \(forward ? "正向" : "反向") 触发键到达时修饰键已松开 — 即刻快切兑现(进之前的状态=\(state))")
            setState(.idle)
            emit(forward ? .begin : .beginReverse)
            emit(.confirm)
        case .enterNavigating:
            // ★ 热键开面板会**大声报一行**(手势那条另有日志);两条互斥出现 ⇒ 一眼知道是谁按的 ✓
            glog("[热键] \(forward ? "正向" : "反向") 触发键开面板 — 进之前的状态=\(state)")
            activeSessionModifierMask = config.modifierMask
            activeSessionModifierKeyCodes = config.modifierKeyCodes
            setState(.navigating)
            emit(forward ? .begin : .beginReverse)
        }
    }

    // MARK: - 事件 tap

    private func makeTap(at place: CGEventTapLocation, options: CGEventTapOptions, types: [CGEventType]) -> CFMachPort? {
        var mask: CGEventMask = 0
        for type in types { mask |= CGEventMask(1 << type.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: place,
            place: .headInsertEventTap,
            options: options,            // `.listenOnly` = 只读,永不吞键
            eventsOfInterest: mask,
            callback: hotkeyTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return nil }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        // navTap 是唯一有吞键权的那个:**创建后立刻禁用**,只在导航态打开
        CGEvent.tapEnable(tap: tap, enable: options == .listenOnly)
        // 存下 source(2026-11-05 reviewer H2:teardown 只 invalidate port 不摘 source
        // ⇒ 丢权→复权每个循环泄 3 个 source,永远挂在主 runloop 上)
        tapSources.append(source!)
        return tap
    }

    /// 与 taps 一一对应的 runLoop source(拆 tap 时要一并摘掉,见 teardownTaps)
    private var tapSources: [CFRunLoopSource] = []

    /// 唯一有吞键权的 tap 的开/关。参考实现 `updateEscapeAbsorptionTap` 同一手法:
    /// 先对账"系统说它开着没有",再决定要不要动 —— 盲目 enable 会让日志失去可信度。
    private func updateNavTap() {
        // ★ 权限门禁守卫(reviewer C2,2026-11-05 死机病例的另一半):Carbon 热键**不需要**
        //   辅助功能权限 ⇒ 门禁关着时按 ⌥Tab → setState(.navigating) → 这里会把吞键 tap
        //   重新拉起来 —— 无权 tap 吞导航键 = 用户按键凭空消失。门禁关 = 这里只许说不。
        guard permissionGateOpen else { return }
        guard let navTap else { return }
        // 非会话期 `.cghidEventTap` (`navTap`) 100% 关闭：⌘` 接管已迁至 Carbon + NativeHotkeys(27, 220)。
        // ★★ 2026-11-09 第二次死机病例:**CGEvent.tapEnable 本身在授权被删后会挂死主线程**。
        //   系统停的(权限出问题签名)一律走 closePermissionGate,不走 tapEnable。
        let shouldEnable = state == .navigating || stageKeyboardActive
        if CGEvent.tapIsEnabled(tap: navTap) != shouldEnable {
            if !shouldEnable {
                selfDisabledNavTapAt = CFAbsoluteTimeGetCurrent()   // 自己关的:0.15s 内回显不算警报
                CGEvent.tapEnable(tap: navTap, enable: false)
            } else if navTapFreshlyCreated {
                // ★ 初装 enable(start()/重装后第一次):tap 刚由 makeTap 建好(disabled),
                //   这次 enable 不是「重开系统停的 tap」,不触发关门 —— 否则启动即自杀
                //   (2026-11-09 病例:重装后 191ms 被自己的关门逻辑误杀 ✗)
                navTapFreshlyCreated = false
                selfDisabledNavTapAt = 0
                CGEvent.tapEnable(tap: navTap, enable: true)
            } else if !AXIsProcessTrusted() {
                glog("[T13] 系统 tap 停用 + AX 已无权 ⇒ 关门(不 tapEnable)")
                closePermissionGate()
                return
            } else {
                selfDisabledNavTapAt = 0
                CGEvent.tapEnable(tap: navTap, enable: true)
            }
            trace("[T13] 导航吞键 tap:\(shouldEnable ? "开" : "关")")
        }
    }

    /// 自己主动关闭 navTap 的时间戳（仅 `< 0.15s` 内的停用回显视为自己的噪音，绝不吞掉真实超时停用）
    private var selfDisabledNavTapAt: CFAbsoluteTime = 0
    private static let selfDisableEchoWindow: CFAbsoluteTime = 0.15
    /// navTap 刚创建(初装 enable 用,见 updateNavTap 的 freshlyCreated 分支)
    private var navTapFreshlyCreated = true

    /// 自由排窗工作台可见期是否接管 `navTap` 全局按键拦截。
    private var stageKeyboardActive = false

    /// 自由排窗工作台显隐切换时启停 `navTap` 全局按键拦截，确保 `.nonactivatingPanel` 下 `Esc`/快捷键 100% 必中。
    func setStageKeyboardActive(_ active: Bool) {
        guard stageKeyboardActive != active else { return }
        stageKeyboardActive = active
        updateNavTap()
    }

    private func setState(_ new: State) {
        guard state != new else { return }
        state = new
        if new == .idle {
            activeSessionModifierMask = nil
            activeSessionModifierKeyCodes = nil
        }
        updateNavTap()
    }

    /// 事件处理入口(主线程,source 挂在主 runLoop 上)。返回值 = 是否吞掉该事件。
    fileprivate func handle(_ event: CGEvent) -> Bool {
        switch event.type {
        case .flagsChanged: return handleFlags(event)
        case .leftMouseDown: return handleMouse(event)
        case .leftMouseUp:
            ThreeFingerTap.shared.noteMouseUp()   // 拖后宽限的"刚拖完"时刻(只听不吞 ✓)
            return false
        case .keyDown: return handleNavKey(event)
        case .scrollWheel:
            // ★★ 2026-09-22 事故(用户实报「触摸板双指滑动怎么失效了」,他正在工作 ✗):
            //   这一支原先**靠隐含前提**——"navTap 只在会话期开着" ⇒ 于是没写状态判断 ✗。
            //   给 ⌘` 接管让 navTap **常开**之后,它就变成**全系统吞滚动** ⇒ 双指滑动到处失效 ✗
            //   (用户设置里「滚动切换应用」是开的 ⇒ 正好踩中)。
            //   教训:凡"只有我能吞键"的 tap,**每一支都要自己带状态判断**,不许依赖 tap 的开合 ✗
            guard state == .navigating else { return false }   // 非会话期:滚动一律放行 ✓
            // 用户实报:「我滑动的时候, ghostty 的滚轮也跟着动了」——
            // 全局 NSEvent 监听只能旁观、不能拦,所以交给 navTap。
            // 返回 true = 吞掉。惯性事件也一并吞:只吞非惯性的话,甩动的尾巴会继续滚底下的 App。
            if let nse = NSEvent(cgEvent: event) { onScroll?(nse) }
            // ⚠️ 必须先看开关:设置里写的是"关闭后,滚轮与双指滑动照常交给底下的应用",
            // 无条件吞就会让那句说明变成假话(关掉后底下 App 依然滚不动)。
            // 设置项一旦承诺了行为,代码就得兑现 —— 否则不如不写那句说明。
            guard Self.scrollMovesSelection else { return false }   // false = 放行,不吞
            return true
        default: return false
        }
    }

    /// 只听修饰键:撑起 hold 语义。**这个 tap 永不吞键**(`.listenOnly`),返回 false
    private func handleFlags(_ event: CGEvent) -> Bool {
        let config = appliedTrigger ?? TriggerConfig.load()
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let trackedMask: CGEventFlags
        let trackedKeyCodes: Set<Int64>
        if state == .navigating,
           let activeMask = activeSessionModifierMask,
           let activeKeys = activeSessionModifierKeyCodes {
            trackedMask = activeMask
            trackedKeyCodes = activeKeys
        } else {
            trackedMask = config.modifierMask
            trackedKeyCodes = config.modifierKeyCodes
        }
        guard trackedKeyCodes.contains(keyCode) else { return false }
        let modifierDown = event.flags.contains(trackedMask)
        if Self.traceEnabled {
            let lagSuffix: String
            if event.timestamp > 0 {
                let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let lagMs = Double(Int64(nowNs) - Int64(event.timestamp)) / 1_000_000.0
                lagSuffix = String(format: " hidLag=%.1fms", lagMs)
            } else {
                lagSuffix = ""
            }
            trace("flagsChanged kc=\(keyCode) down=\(modifierDown) state=\(state)\(lagSuffix)")
        }
        switch (state, modifierDown) {
        case (.idle, true):
            setState(.armed) // 裸按触发修饰键只待命,什么都不发生
        case (.armed, false):
            setState(.idle)  // 待命期放手:恢复原状
        case (.navigating, false):
            // 钉住:松手不确认、不退出导航态——面板与它的"脑子"一起钉住,
            // 否则面板还在台上、状态机已经下班,Tabs/Esc 全漏给前台 App(实机现形)
            if pinPanel || pinnedSession { break }
            setState(.idle)
            emit(.confirm)
        default:
            break
        }
        return false
    }

    /// ⌘+点击补焦的耳朵。**只听不吞**:事件本身照常送到前台 App
    private func handleMouse(_ event: CGEvent) -> Bool {
        // 拖移证据(2026-09-23,规格文档表二"一票否决"):≥2 指在板时出现鼠标按下 =
        // 三指拖移被系统消费的签名(合成拖动就是"按住左键移动" ✓)。真轻点不产生
        // 任何鼠标事件 ⇒ 不会误记 ✓。方法内部自带手指数门禁,平时零开销 ✓
        ThreeFingerTap.shared.noteMouseDownWhileTouching()
        // ⚠️ 2026-11-28: 不再在 `leftMouseDown` 里调 `reviveIfFramesDead()`！
        //   外接普通鼠与跨屏键鼠共享工具的左键点击均无 MT 帧，曾导致一晚误判自重启 25 次 + 菜单栏黑闪；
        //   投递死亡检测已收口到 `ThreeFingerTap` 自己的真硬件触控板滚动监听（`hasPreciseScrollingDeltas` + active phase + `sourcePID == 0`）✓
        if event.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl]) == [.maskCommand],
           state != .navigating {
            onCmdClick?(event.location)
        }
        return false
    }

    /// 导航期的固定键(唯一会吞键的地方)。触发键本身不在这里 —— 它走 Carbon,前台 App 本来就收不到
    private func handleNavKey(_ event: CGEvent) -> Bool {
        // 🔬 键账(2026-09-21 用户实报「三指唤起后按 q/w/f/m/h 只会关面板,而 cmd-tab 唤起时正常」):
        //   把 tap 看见的**每一颗会话期按键**都记下来(带状态与修饰键)⇒ 一眼能分清是
        //   ① 键根本没被看见(navTap 没开/会话已结束)还是 ② 看见了但下游没做事。
        let __kc = event.getIntegerValueField(.keyboardEventKeycode)
        if stageKeyboardActive, onStageKeyDown?(UInt16(__kc), event.flags) == true {
            return true
        }
        // ★ 2026-09-22:面板没开时若 tap 看见 ⌘Tab ⇒ 记一行。配合上面的 `[热键]` 日志可判定:
        //   两行都有 = 真的有人按了 ⌘Tab ✓;只有 `[热键]` 那行 = **Carbon 幽灵事件**(要另查)✗
        if __kc == 48, state != .navigating,
           event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]) == [.maskCommand] {
            glog("[热键] tap 看见 ⌘Tab(面板没开)")
        }
        if isTraceEnabled, state == .navigating {
            glog("[键账] kc=\(__kc) state=\(state) pinned=\(pinnedSession) mods=\(event.flags.rawValue)")
        }
        guard state == .navigating else { return false } // 理论上不会(会话期才开),守一道
        let keyCode = __kc
        let config = TriggerConfig.load()
        // 触发键在导航期 = **循环移动**(开头那一发由 Carbon 负责,见 `handleHotKey`)
        if keyCode == config.keyCode {
            lastNavRepeatAt = CFAbsoluteTimeGetCurrent()
            trace("trigger repeat kc=\(keyCode) shift=\(event.flags.contains(.maskShift))")
            emit(event.flags.contains(.maskShift) ? .prev : .next)
            return true
        }
        // ★★ 修饰键门禁(2026-09-17 病例,严重):导航键原来**只看 keycode** ——
        // 于是用户在自己 App 里按 ⌃⌘W(他自己的热键)被我们当成「W = 关窗」,
        // **把选中的那个窗杀了**;⌘W / ⌘Q / ⌘H / ⌘1… 同理,全会被抢。
        // 用户原话:「qwer fh 都得是全匹配的快捷键才能生效」—— 说的就是这件事。
        //
        // 判据:除了**触发键本身那个修饰键**(只在"按住触发键"的那一局里才该出现)之外,
        // 不许再夹 ⌘/⌃/⌥(⇧ 始终允许:我们自己的 ⇧` / ⇧Tab 要用它)。
        // 夹了 ⇒ 这不是我们的键 ⇒ 原样交给 App;钉住的那一局还算"用户在做别的事"(表一 ⑤)。
        // ★ 全匹配的 ⌘ 动作键(见 cmdActionKeys 的病例):先于"修饰键门禁"判定。
        //   修饰键集合**必须恰好等于** {⌘} —— 多一个都算别人的快捷键 ⇒ 放行走下面的门禁。
        let modSet = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        let moveCfg = TriggerConfig.loadMoveWindow()
        let moveAllCfg = TriggerConfig.loadMoveAppWindows()
        if (keyCode == moveCfg.keyCode && modSet == moveCfg.modifierMask)
            || (keyCode == moveAllCfg.keyCode && modSet == moveAllCfg.modifierMask) {
            trace("navKey(moveAppGroup) kc=\(keyCode)")
            onMoveAppWindowsToNextScreen?()
            return true
        }
        if modSet == [.maskCommand], let act = Self.cmdActionKeys[keyCode] {
            trace("navKey(cmd) kc=\(keyCode)")
            emit(act)
            return true
        }
        let sessionModMask = activeSessionModifierMask ?? config.modifierMask
        let allowedMods: CGEventFlags = pinnedSession ? [] : sessionModMask
        let extraMods = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate])
        if !extraMods.subtracting(allowedMods).isEmpty {
            if pinnedSession { onElsewhereInput?() }
            return false   // 不吞:让 App 收到它自己的快捷键
        }
        guard Self.navKeys.contains(keyCode) else {
            // T91 表一 ⑤:别的键 ⇒ 用户在做别的事。**只认钉住的局**:
            // 按住触发键的那一局,松手本来就会结束(不该被一个无关键打断)。
            if pinnedSession { onElsewhereInput?() }
            return false   // 照旧放行,不吞
        }
        // ★ 2026-11-24 修复(用户实报「三指唤起时单独按 q 就退出了,期望是 cmd q/w/h/m」):
        //   三指/四指钉住态(`pinnedSession`)或松开触发修饰键(`pinOnRelease`)下，
        //   Q/W/M/F/H 只认 ⌘+键(已在上方 cmdActionKeys 处理)或正在按住触发修饰键(如 ⌥Tab 按住 ⌥)；
        //   绝不认裸按的 q/w/m/f/h —— 在钉住态视同"打别的字",关面板并放行 ✓。
        if Self.cmdActionKeys[keyCode] != nil {
            let holdingTriggerMod = !pinnedSession && !sessionModMask.isEmpty && modSet == sessionModMask
            guard holdingTriggerMod else {
                if pinnedSession { onElsewhereInput?() }
                return false
            }
        }
        // ★ 截图会话:整套导航键让权(T32)。放在 trace 之前 —— 这一支的整条路都与面板无关了
        if captureSessionTookOver(keyCode: keyCode) { return false }
        trace("navKey kc=\(keyCode)")
        switch keyCode {
        case Self.keyReturn: setState(.idle); emit(.confirm) // 钉住模式的确认键
        case Self.keySpace: setState(.idle); emit(.confirm)  // 空格 = 同一个动作(见 keySpace 的两条边界)
        case Self.keyEsc: setState(.idle); emit(.cancel)
        case Self.keySlash:
            pinnedSession = false
            setState(.idle)
            emit(.openCheatSheet)
        case Self.keyQ: emit(.quitApp)
        case Self.keyW: emit(.closeWindow)
        case Self.keyM: emit(.minimizeWindow)
        case Self.keyF: emit(.toggleFullscreen)
        case Self.keyH: emit(.hideApp)
        case Self.keyLeft: emit(.firstGroup)
        case Self.keyRight: emit(.lastGroup)
        case Self.keyDown: emit(.enterLaunchRing)   // ↓ 换环:未启动的 App
        case Self.keyUp: emit(.leaveLaunchRing)    // ↑ 换回:已启动的 App 组
        case Self.keyGrave:
            // 开关关着就**放行**(return false = 不吞),让系统那条 ⌘` 照旧工作
            guard Self.graveCyclesWindows else { return false }
            // ⇧` = 反向,与触发键的 ⇧ 反向约定一致
            emit(event.flags.contains(.maskShift) ? .cycleWindowPrev : .cycleWindowNext)
        default:
            if let n = Self.digitKeys[keyCode] {
                // ★ 2026-11-12(用户:「按数字键选中的app」):**裸数字 = 选 App**
                //   (主环选第 N 个组 / 启动环选第 N 个未启动 App);
                //   原来的「数字 = 选当前 App 的第 N 扇窗」**不废**,挪到 ⇧+数字
                //   (2026-09-15 用户要求的功能,别丢 ✓ 两套语义同一批键,靠修饰键分家 ✓)
                //   开关关着 ⇒ 裸数字吞但 no-op:会话期导航键本就独占键盘(与 Tab 同一套约定 ✓)
                if event.flags.contains(.maskShift) {
                    emit(.pickWindow(n - 1))
                } else if Keys.digitPicksApp {
                    emit(.pickApp(n - 1))
                }
                return true
            }
            break
        }
        return true
    }

    /// 截图会话里的**让权**(T32)。返回 true = "这一颗已经被截图会话接管",调用方直接放行(不吞)。
    ///
    /// 病例(2026-09-14 用户实报):「在截图的情况下,我按回车会同时触发截图的复制和选中的逻辑」。
    /// 一次击键被两个主人收下:截图工具的取景框自己也在收回车(Return = 完成/复制),
    /// 而 navTap 是**后装**的 tap,排在同一颗事件的后半段 —— 它照样看见、照样确认了一次,
    /// 于是用户眼里就是"截图拷走了,App 也被拉起来了"。
    ///
    /// 裁决只有一条:**屏幕上正等着"完成"的那一刻,键盘归截图工具**。于是:
    ///   · **一律不吞** —— 吞了,截图工具的"完成/复制"(Esc 取消、方向键微调选区)就都没了;
    ///   · **一律不动选中** —— 此刻方向键是"微调选区",不是"换一扇窗";Q/W/M 更是不能乱动;
    ///   · **只有回车多走一步:把面板关掉**(用户口径:"如果是截图,按回车之后不要触发打开某一个 APP,
    ///     glance 面板应该直接关闭")。它也**不聚焦** —— 打开 App 是副作用,用户要的是把区域拷走。
    ///
    /// 判据在核里(`GlanceCore.CaptureSessionRule`,可单测),证据由 `CaptureSessionProbe` 采集。
    private func captureSessionTookOver(keyCode: Int64) -> Bool {
        let capture = CaptureSessionProbe.verdict()
        guard capture.isCapture else { return false }
        if keyCode == Self.keyReturn {
            print("[T32] 回车落在截图会话里:\(capture.reason)→ 只关面板、不聚焦,这一颗放行给截图工具")
            setState(.idle)
            emit(.yieldToCapture)
        } else {
            trace("截图会话里放行 kc=\(keyCode):\(capture.reason)")
        }
        return true
    }

    private func emit(_ action: Action) {
        trace("  → emit \(action)")
        if let onAction { onAction(action) } else { print("[T3] \(Self.describe(action))") }
    }

    // MARK: - tap 被系统停用时

    /// 返回 true = 吞掉这一颗。**我们吞不吞都不影响"⌘Tab 归谁"** —— 触发走 Carbon,
    /// 与这个 tap 的生死无关(v1.13 之前不是这样:那时吞键就是防线本身)。所以照参考实现
    /// 原样放行,只把状态说清楚,免得日志引发误判。
    fileprivate func handleTapDisabled(_ type: CGEventType) -> Bool {
        let byTimeout = type == .tapDisabledByTimeout
        // ★★ 2026-11-09:区分"自己关的"与"系统停的" ——
        //   会话结束我们主动关 navTap,系统会在 0.15s 内回显一条禁用(常态噪音);
        //   超过 0.15s 的停用回显一律视为真实超时/权限异常,绝不吞掉。
        if selfDisabledNavTapAt > 0,
           CFAbsoluteTimeGetCurrent() - selfDisabledNavTapAt < Self.selfDisableEchoWindow {
            selfDisabledNavTapAt = 0
            trace("[T13] tap 停用回显(0.15s 窗内,自己关的,常态,已忽略)")
            return false
        }
        selfDisabledNavTapAt = 0
        DiagnosticRingBuffer.shared.recordTapDisabled(byTimeout: byTimeout)
        if state == .navigating {
            print("[T13] ⚠️ 导航中 tap 被系统停用(\(byTimeout ? "超时" : "用户输入")) → 关门")
        }
        reEnableTapIfNeeded()
        return false
    }

    fileprivate func reEnableTapIfNeeded() {
        // ★★ 2026-11-09 两连病例后的最终分叉:
        //   ① 授权被删后 **CGEvent.tapEnable 重开会同步挂死主线程**(铁证:日志停在
        //      『导航吞键 tap:开』后全死)⇒ 权限缺 = 关门拆 tap,永不重开;
        //   ② **权限好时 tapDisabledByTimeout 是常态**(启动 200ms 内主线程忙,回调超时
        //      被系统停 —— 与权限无关;上一版把它当权限异常 = 启动即自杀误杀 ✗)
        //      ⇒ 权限在 = 安全重开(tapEnable 挂死只发生在权限被删后)。
        //   分叉判据 = AXIsProcessTrusted(本地查询,便宜且准):先查再动 ✓
        if !AXIsProcessTrusted() {
            glog("[T13] tap 被停用 + AX 已无权 ⇒ 关门拆 tap(不重开 —— tapEnable 会挂死)")
            closePermissionGate()
            return
        }
        for tap in [flagsTap, mouseTap].compactMap({ $0 }) where !CGEvent.tapIsEnabled(tap: tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
            DiagnosticRingBuffer.shared.recordTapReattach()
            print("[T13] 只读 tap 已重新启用(权限在,常态超时重开)")
        }
        updateNavTap()
        if HotkeySessionRule.shouldReconcileConfirmWhileNavigating(
            isNavigating: state == .navigating,
            modifierCurrentlyHeld: isTriggerModifierCurrentlyHeld(),
            pinOnRelease: pinPanel,
            pinnedSession: pinnedSession
        ) {
            glog("[T13] tap 重开对账:导航中触发修饰键已松开 ⇒ 补发确认收场")
            setState(.idle)
            emit(.confirm)
        }
    }

    // MARK: - 配置热更新

    /// 触发键/接管开关变化时:重注册 Carbon 热键 + 重算原生热键的开/关。
    /// 走 UserDefaults 变化通知而不是让设置面板反向持有触发层:单一入口,谁写 keys 都生效。
    private func observeTriggerChanges() {
        if defaultsObserver == nil {
            defaultsObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reloadTriggerIfChanged()
                }
            }
        }
        if stageHotkeysObserver == nil {
            stageHotkeysObserver = NotificationCenter.default.addObserver(
                forName: .glanceStageHotkeysDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.permissionGateOpen else { return }
                    self.registerTrigger(TriggerConfig.load())
                }
            }
        }
    }

    private func observeLifecycleChanges() {
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleWakeOrScreenLock("系统唤醒")
                }
            }
        }
        if screenLockObserver == nil {
            screenLockObserver = DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleWakeOrScreenLock("屏幕锁定")
                }
            }
        }
    }

    private func handleWakeOrScreenLock(_ reason: String) {
        guard state == .armed || state == .navigating else { return }
        let wasNavigating = state == .navigating
        glog("[T13] \(reason)：触发层复位 \(state) → idle")
        pinnedSession = false
        setState(.idle)
        if wasNavigating { emit(.cancel) }
    }

    func reloadTriggerIfChanged() {
        guard permissionGateOpen else { return }
        let config = TriggerConfig.load()
        let takeover = TriggerConfig.takeoverEnabled
        let graveTakeover = Self.graveTakeoverEnabled
        let moveCfg = TriggerConfig.loadMoveWindow()
        let moveAllCfg = TriggerConfig.loadMoveAppWindows()
        let stageToggleCfg = TriggerConfig.loadStageToggle()
        let stageUndoCfg = TriggerConfig.loadStageUndoClear()
        let stageQuickEnabled = StagePolicy.isQuickApplyEnabled()
        let triggerChanged = config != appliedTrigger
            || takeover != appliedTakeover
            || graveTakeover != appliedGraveTakeover
        let moveChanged = moveCfg != appliedMoveWindow || moveAllCfg != appliedMoveAppWindows
        let stageChanged = stageToggleCfg != appliedStageToggle
            || stageUndoCfg != appliedStageUndoClear
            || stageQuickEnabled != appliedStageQuickApplyEnabled
        guard triggerChanged || moveChanged || stageChanged else { return }
        cachedGraveTakeoverEnabled = graveTakeover
        registerTrigger(config)
        if triggerChanged {
            NativeHotkeys.apply(trigger: config, takeover: takeover, graveTakeover: graveTakeover)
        }
    }

    // MARK: - 事件级 trace(设 GLANCE_TRACE=1 才输出)

    /// 开关缓存在 static let:`ProcessInfo.environment` 每次调用都要建字典,不能放在每颗事件的热路径上。
    /// (stdout 的行缓冲在 `Stdout.swift` 里设,那里比这里更早。)
    private static let traceEnabled = isTraceEnabled

    private func trace(_ line: String) {
        guard Self.traceEnabled else { return }
        glog("[tap] \(line)")
    }

    private static func describe(_ action: Action) -> String {
        switch action {
        case .begin: return "首次 ⌥+Tab → 导航开始(面板应出现)"
        case .beginReverse: return "首次 ⇧⌥+Tab → 导航开始(反向)"
        case .next: return "Tab → 后移"
        case .prev: return "⇧Tab → 前移"
        case .firstGroup: return "← → 跳到最左的 App"
        case .lastGroup: return "→ → 跳到最右的 App"
        case .cycleWindowPrev: return "⇧` → 当前 App 上一个窗口"
        case .cycleWindowNext: return "` → 当前 App 下一个窗口"
        case .pickApp(let n): return "数字 → 选中环上第 \(n + 1) 个 App"
        case .pickWindow(let n): return "⇧数字 → 直接选中第 \(n + 1) 扇窗"
        case .confirm: return "⌥ 释放 → 确认(T7 聚焦此处)"
        case .cancel: return "Esc → 放弃(面板关闭,不聚焦)"
        case .yieldToCapture: return "回车落在截图会话 → 只关面板、不聚焦(T32;这一颗不吞)"
        case .quitApp: return "Q → 退出选中 App(T12)"
        case .closeWindow: return "W → 关闭选中窗(T12)"
        case .minimizeWindow: return "M → 最小化选中窗(T12)"
        case .toggleFullscreen: return "F → 全屏切换(T29)"
        case .hideApp: return "H → 隐藏 App(T29)"
        case .openCheatSheet: return "? / / → 打开快捷键速查"
        case .enterLaunchRing: return "↓ → 换环:把环换成未启动的 App(T91)"
        case .leaveLaunchRing: return "↑ → 换环:换回已启动的 App 组(T91)"
        }
    }
}

/// C 回调桥。三个 tap 共用:靠事件类型分流(订阅的类型互不重叠)。
/// tap 的 runLoop source 挂主 runLoop,所以回调在主线程,可以安全动 @MainActor 状态。
private func hotkeyTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let center = Unmanaged<HotkeyTapCenter>.fromOpaque(userInfo).takeUnretainedValue()
    return MainActor.assumeIsolated {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            return center.handleTapDisabled(type) ? nil : Unmanaged.passUnretained(event)
        }
        return center.handle(event) ? nil : Unmanaged.passUnretained(event)
    }
}

/// Carbon 热键事件回调
private func hotKeyEventHandler(
    nextHandler: EventHandlerCallRef?, event: EventRef?, userInfo: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userInfo else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                   EventParamType(typeEventHotKeyID), nil,
                                   MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
    guard status == noErr, hotKeyID.signature == 0x676C6E63 else { return OSStatus(eventNotHandledErr) }
    let center = Unmanaged<HotkeyTapCenter>.fromOpaque(userInfo).takeUnretainedValue()
    let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
    MainActor.assumeIsolated { center.handleHotKey(hotKeyID.id, pressed: pressed) }
    return noErr
}

