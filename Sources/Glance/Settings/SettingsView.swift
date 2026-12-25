import SwiftUI
import AppKit
import GlanceCore
import UniformTypeIdentifiers

/// 设置面板 —— 施工契约 = 设计 demo `design/v4/Glance 设置 v1.html`(纸面 + 棱镜边 + 玻璃舌头分段控件),
/// token 与偏离备案见 `design/settings-spec.md`。
///
/// 与旧版(DockDoor 式 `NavigationSplitView` 侧边栏 + `Form`)的分野:
/// 1. 侧边栏换成 demo 的**居中分段控件**,舌头用 `matchedGeometryEffect` 滑;
/// 2. `Form` 换成**平铺信息表**:组 → 行(标题 + 说明 + 尾部控件),不再"每组一张卡片"套娃;
/// 3. 开关自绘成 demo 的 34×20 小号(demo 的"光束点亮"意象 = 关闭玻璃灰 / 打开强调蓝)。
///
/// 内容结构：7 个按产品域正交的一级页（通用 / 切换器 / 程序坞 / 自由排窗 / 手势与触感 / 快捷键 / 关于）。
/// 文案纪律(2026-09-15 用户口径:「描述太冗余,一点都不高级简洁;有的也不准确;不好解释的就别写。保持克制」):
///   1. **一行说不清就不写** —— 标题 + 控件已经说清的,不再复述(只有 RowValue 的行尤其不该有说明);
///   2. **不出现内部名词**:pid、重枚举、动态色、发丝、一行代码…… 用户不读这些;
///   3. **键帽跟着配置走**,不硬写(触发键可以从 ⌥Tab 改成 ⌘Tab,"松开 ⌥" 就会变成假话);
///   4. 准确性优先于简短,但**两难时选删**:不好解释的行为,宁可不写(写半句比不写更糟);
///   5. **语域是产品文档,不是对话**:陈述句、书面语,不用口语与表情符号;只写这个开关做什么,
///      不写动机、不写设计史、不写开发者感受(2026-09-15 用户实评:「毕竟是一个产品,功能描述要严谨严肃一点」)。
struct SettingsView: View {
    /// 「三指点按唤起面板」的小字。
    /// ⚠️ 常态小字**只留一句话**;那层"与系统三指拖移共用同一个动作"的解释放在 `threeFingerTapHelp`
    /// (hover ✓)—— 判卷修好之后它已不是"需要贴在脸上"的警告 ✓(用户裁定 ✓)
    /// 悬停才展开的解释(常态小字只留一句结论 ✓)
    static var threeFingerTapHelp: String {
        """
        与系统的「三指拖移」共用同一个手指动作:拖窗/选字的起手那一下，\
        在触控板上和一次轻点无法区分。

        已经做的甄别:只在**全部手指离开**的那一帧才算数(手指还压在板上时不动作)；
        若这一下其实是拖拽(系统开始拖动)，这次唤起会被自动收起。

        仍然会看到面板闪一下。若连这一下也不想要:\
        系统设置 → 辅助功能 → 指针控制 → 关闭「使用触控板拖移」，或关掉这个开关。
        """
    }

    static var threeFingerTapDesc: String {
        // ★ 2026-09-22 两轮修改后的定版:
        //   用户先嫌长(「描述敢再长一点吧」✓)→ 我加了一句警告并把它按"短句 + hover"拆开 ✓
        //   随后判卷修好(拖拽/滑动不再误触 ✓)⇒ 用户:「现在改好了, 就没有这个冲突问题了吧」✓
        //   ⇒ **常态只留一句话** ✓;那层"会和系统手势抢动作"的解释只放在 `.help` hover 里 ✓
        "三指轻点触控板唤起切换面板,该局不随松手散场。"
    }

    @ObservedObject var store: SettingsStore
    @ObservedObject var permissions: PermissionMonitor
    /// 顶层组装根（GlanceApp）注入的脱敏诊断 JSON 生成器，避免 Settings 反向依赖热键/枚举层。
    var buildDiagnosticsJSON: (() -> String)? = nil
    var onOpenCheatSheet: (() -> Void)? = nil
    var onOpenOnboarding: (() -> Void)? = nil
    var onDockConfigChanged: (() -> Void)? = nil
    var onRestoreNativeDock: (() -> Void)? = nil
    @State private var diagnosticsCopied = false
    @State private var dockRestored = false

    enum Page: String, CaseIterable, Identifiable {
        case general = "通用"
        case switcher = "切换器"
        case dock = "程序坞"
        case stage = "自由排窗"
        case input = "手势与触感"
        case shortcut = "快捷键"
        case about = "关于"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .switcher: return "macwindow"
            case .dock: return "dock.rectangle"
            case .stage: return "rectangle.3.group"
            case .input: return "hand.point.up.left"
            case .shortcut: return "keyboard"
            case .about: return "info.circle"
            }
        }
        /// 本页的**组标题 = 侧栏子菜单**(2026-09-19 用户:「把每一个目录的一级菜单挪出来,
        /// 方便点击,不用用户在每个目录里找」)。顺序即页内顺序;锚点 id = "\(rawValue):\(组名)"。
        var groups: [String] {
            switch self {
            case .general: return ["基础", "外观", "动效"]
            case .switcher: return ["窗口与行为", "实时预览", "未启动环"]
            case .dock: return ["外观与布局", "交互与提示"]
            case .stage: return ["手势呼出", "排布与快捷"]
            case .input: return ["触控手势", "触感反馈"]
            case .shortcut: return ["触发", "自由排窗台", "导航", "窗口操作"]
            case .about: return ["权限", "诊断", "帮助"]
            }
        }
        func anchor(_ group: String) -> String { "\(rawValue):\(group)" }
        /// 页顶零高锚点：切页时优先滚回头部（尤其是「关于」页，完整展示考拉 Logo 而不被「权限」顶出视口）
        var topAnchor: String { "\(rawValue):__top__" }
    }

    /// 内容底哨兵存储盒：只给滚动位置监听回调读，不触发 `SettingsView.body` 重算（避免同帧多次 Preference 回写告警）。
    private final class ScrollBottomBox { var value: CGFloat? }

    @State private var page: Page = .general
    /// 右侧内容页**切页淡入**的两个参数(2026-11-25)。
    /// 为什么不用 `.transition`:本机开着系统「减弱动态效果」(`reduceMotion = 1`),
    /// SwiftUI 会把 `.transition(...)` 直接吞掉 ⇒ 切页硬闪。改成**参数驱动**:
    /// 同一拍把 opacity/位移推到初值(`disablesAnimations`),下一拍再用
    /// `SettingsMotion.contentSwap` 收回到终值 —— 减少动效时由 `MotionPolicy` 折成短线 easeOut,
    /// 依然柔和,且永远不依赖 `.transition` ✓
    @State private var pageContentOpacity: Double = 1
    @State private var pageContentOffsetY: CGFloat = 0
    @State private var scrollBottomBox = ScrollBottomBox()
    /// 侧栏当前锚点(锚点 id = "\(页):\(组名)")。页行点击 = 切页 + 跳到该页第一组;
    /// 子菜单点击 = 页内滚动定位。nil = 不定位
    @State private var navSelection: String? = Page.general.anchor(Page.general.groups[0])
    /// 程序化滚动(点导航)之后的一小段"静默期":期间不把滚动位置回写成导航高亮(见 onChange 的注释)
    @State private var suppressNavSpyUntil: CFAbsoluteTime = 0
    /// 滚动回写高亮时的门卫：记录被 spy 写入的目标值，在异步 `onChange` 到达时精准消费，不反过来触发 `proxy.scrollTo`
    private final class SpyNavBox { var suppressedSelection: String? }
    @State private var spyNavBox = SpyNavBox()
    /// 跨页直跳目标锚点（如「自由排窗」页的「前往快捷键」按钮）：切页瞬间优先消费，避免被回顶逻辑覆盖
    @State private var pendingJumpAnchor: String?
    /// 打开的未启动环名单编辑器(nil = 关着)。白/黑共用一个编辑器视图
    @State private var launchEditor: LaunchListEditor.Kind?
    @AppStorage(Keys.panelPinOnRelease) private var pinPanel = KeyDefaults.pinOnRelease
    @AppStorage(Keys.appShowInMenuBar) private var showInMenuBar = KeyDefaults.showInMenuBar
    @AppStorage(Keys.switchIncludeMinimized) private var includeMinimized = KeyDefaults.includeMinimized
    @AppStorage(Keys.ringWindowlessMode) private var windowlessMode = KeyDefaults.windowlessDisplayMode
    @AppStorage(Keys.dockSyncWindowlessMode) private var dockSyncWindowless = KeyDefaults.dockSyncWindowlessMode
    @AppStorage(Keys.ringAutoQuitZombies) private var autoQuitZombies = KeyDefaults.autoQuitZombies
    @AppStorage(Keys.switchAutoReturnFocus) private var autoReturnFocus = KeyDefaults.autoReturnFocus
    /// 默认 true = 本 App 自己放行完整动效(macOS 没有 per-app 的 reduce-motion 豁免 API)
    @AppStorage(Keys.motionAlwaysAnimate) private var alwaysAnimate = KeyDefaults.alwaysAnimate
    @AppStorage(Keys.panelSummonPop) private var summonPop = KeyDefaults.summonPop
    /// App 间距:选中放大后与左右邻居之间**还剩**多少净空(pt)。间隙由它倒推
    /// (旧名"图标呼吸感"是内部黑话,2026-09-15 按用户口径改成"App 间距")
    @AppStorage(Keys.panelIconClearance) private var iconClearance: Double = 13
    /// 悬停触感(键名来自 `GlanceCore.HapticPolicy.defaultsKey` ✓ 一个源,不写两遍 ✓)
    /// 触感强度档("light"/"medium"/"strong")
    @AppStorage(Keys.hapticStrength) private var hapticStrength = "medium"
    @AppStorage(Keys.hapticEnabled) private var hapticEnabled = HapticPolicy.enabledDefault
    @AppStorage(Keys.trackpadPerDeviceEnabled) private var trackpadPerDeviceEnabled = KeyDefaults.trackpadPerDeviceEnabled
    @AppStorage(Keys.hapticStrengthBuiltIn) private var hapticStrengthBuiltIn = KeyDefaults.hapticStrengthBuiltIn
    @AppStorage(Keys.hapticStrengthExternal) private var hapticStrengthExternal = KeyDefaults.hapticStrengthExternal
    @AppStorage(Keys.tapSensitivityBuiltIn) private var tapSensitivityBuiltIn = KeyDefaults.tapSensitivityBuiltIn
    @AppStorage(Keys.tapSensitivityExternal) private var tapSensitivityExternal = KeyDefaults.tapSensitivityExternal
    @State private var activeTrackpadKind: TrackpadKind? = TrackpadProfileStore.lastActiveKind

    /// 实时预览档位(`live.previewTier` 是 **String** 型的既有键 ⇒ 这里换算,键名一个字不改 ✓)
    @AppStorage(Keys.livePreviewTier) private var livePreviewTierRaw = "0"
    @State private var liveTier: Double = Double(LivePreviewPool.tierFps)
    private var tierBinding: Binding<Double> {
        Binding(get: { liveTier },
                set: { newValue in
                    liveTier = newValue.rounded()
                    // 写回既有键(档位只在"起流/换档"时被读 ⇒ 下一次路过即生效 ✓ 不用重启 ✓)
                    livePreviewTierRaw = String(Int(liveTier))
                    LivePreviewPool.shared.tierChanged()   // ★ 面板开着也立刻生效(见池子的注释)
                })
    }
    /// 颜色外观:auto / light / dark(默认 auto = 跟随系统)
    @AppStorage(AppearancePreference.key) private var appearance = AppearancePreference.auto
    /// Tab 是否进未启动区(2026-09-18):默认开;关闭后段只能靠 ↓/↑ 进出
    @AppStorage(Keys.panelTabEntersLaunchSection) private var tabEntersLaunchSection = KeyDefaults.tabEntersLaunchSection
    /// 组内窗口呈现方式(ADR-0017):`row` = 卡片行(现行)、`rail` = 芯片轨道(新)
    @AppStorage(Keys.panelWindowLayout) private var windowLayoutRaw = KeyDefaults.windowLayout
    private var useChipRail: Binding<Bool> {
        Binding(get: { windowLayoutRaw == WindowLayout.rail.rawValue },
                set: { windowLayoutRaw = ($0 ? WindowLayout.rail : WindowLayout.row).rawValue })
    }
    // 手势开关(2026-09-19 入 UI):键已存在于现网(此前只能 defaults write),默认关
    @AppStorage(Keys.pointerThreeFingerTapPanel) private var threeFingerTapPanel = KeyDefaults.threeFingerTapPanel
    @AppStorage(Keys.pointerThreeFingerDoubleTapSwitch) private var threeFingerDoubleTapSwitch = KeyDefaults.threeFingerDoubleTapSwitch
    @AppStorage(Keys.pointerFourFingerTapLaunchRing) private var fourFingerTapLaunchRing = KeyDefaults.fourFingerTapLaunchRing
    /// 从上一个 App 滑过来(额外的一层入场动效;上浮是通用的那一层,永远在)
    /// 光效总闸:指针柔光 + 图标静态反光(默认开;开关是给不喜欢面板里有光的人)
    @AppStorage(Keys.panelSheen) private var sheen = KeyDefaults.sheen
    /// 系统"减弱动态效果"的实时值(改完系统设置回来重开这个面板即可刷新)
    @State private var systemReduced = MotionPolicy.systemReduced
    @AppStorage(Keys.dockEnabled) private var dockEnabled = KeyDefaults.dockEnabled
    @AppStorage(Keys.dockPosition) private var dockPosition = KeyDefaults.dockPosition
    @AppStorage(Keys.dockDisplayMode) private var dockDisplayMode = KeyDefaults.dockDisplayMode
    @AppStorage(Keys.dockDwellMs) private var dockDwellMs = KeyDefaults.dockDwellMs
    @AppStorage(Keys.dockIconSize) private var dockIconSize: Double = KeyDefaults.dockIconSize
    @AppStorage(Keys.dockPreviewScale) private var dockPreviewScale: Double = KeyDefaults.dockPreviewScale
    @AppStorage(Keys.dockCenterTray) private var dockCenterTray = KeyDefaults.dockCenterTray
    @AppStorage(Keys.dockAttentionEnabled) private var dockAttentionEnabled = KeyDefaults.dockAttentionEnabled
    @AppStorage(Keys.stageTakeoverMissionControlSwipe) private var stageTakeoverMissionControlSwipe = KeyDefaults.stageTakeoverMissionControlSwipe
    @State private var stageTakeoverAppExposeSwipe: Bool = StagePolicy.isAppExposeTakeoverEnabled()
    @AppStorage(Keys.stageSwipeFingers) private var stageSwipeFingers = KeyDefaults.stageSwipeFingers
    @AppStorage(Keys.stageGapPreset) private var stageGapPreset = KeyDefaults.stageGapPreset
    @AppStorage(Keys.stageQuickApplyEnabled) private var stageQuickApplyEnabled = KeyDefaults.stageQuickApplyEnabled
    @State private var isThreeFingerDragEnabled = Self.readTrackpadThreeFingerDragEnabled()

    private var currentWindowlessMode: WindowlessDisplayMode {
        WindowlessDisplayMode(rawValue: windowlessMode) ?? .mainRing
    }

    private var windowlessModeDescription: String {
        switch currentWindowlessMode {
        case .mainRing:
            return "正在运行但无可见窗口的应用显示在主环尾部。"
        case .secondSegment:
            return "主环仅保留有窗应用；无窗应用置顶收纳至第二段（按 ↓、四指轻点或 Tab 走到底找回）。"
        case .hidden:
            return "切换环中隐藏无窗应用，可通过程序坞或聚焦搜索唤回。"
        }
    }

    private var dockSyncDescription: String {
        switch currentWindowlessMode {
        case .secondSegment:
            return "程序坞主条带同步隐藏无窗应用，并归入尾部 2×2 入口头部；关闭则仅隐藏切换环。"
        case .hidden:
            return "程序坞主条带同步隐藏无窗应用；关闭则保留在程序坞中便于随时点回。"
        case .mainRing:
            return ""
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            prismEdge
            HStack(spacing: 0) {
                // 左侧目录:页面行 + 当前页的组子菜单(点了直接跳组,不用页内翻找)
                SettingsTabRail(page: $page, selection: $navSelection)
                    .padding(.top, SettingsMetrics.tabsTop + SettingsMetrics.railTopClear)
                    .padding(.bottom, SettingsMetrics.tabsBottom)
                    .frame(width: SettingsMetrics.sidebarW, alignment: .top)
                // 目录与内容之间一道发丝(行 hairline 的同款色,不做新语言)
                Rectangle()
                    .fill(SettingsTheme.hairline)
                    .frame(width: SettingsMetrics.hairline)
                    .padding(.vertical, SettingsMetrics.tabsTop)
                content
            }
        }
        .frame(width: SettingsMetrics.windowW, height: SettingsMetrics.contentH)
        // 纸铺满整窗:窗口用 `.hiddenTitleBar`,红绿灯直接浮在这张纸的左上角(demo 的构图)
        .background {
            SettingsWindowChrome().frame(width: 0, height: 0) // 零尺寸:只管窗,不接事件
            SettingsTheme.paper
        }
        // 棱镜边量的是**窗顶**,不是"标题栏下沿":隐藏标题栏后系统仍会给顶部留 32pt 安全区,
        // 不豁免的话整条光带会被顶下去 32pt(实测 39 → 71),跟 demo 就不是一回事了。
        // 红绿灯占的是最上面 0…32pt,光带在 39pt,不会撞上。
        .ignoresSafeArea(.container, edges: .top)
        .focusEffectDisabled(!SettingsTheme.showsFocusRing)   // ★ 窗口根:焦点环全窗禁用
        // ★ 名单编辑器的弹出点挂在**窗口根**:曾深挂在 ScrollView 内的组上 ——
        //   macOS 上滚动容器内的 sheet 有"首击不弹,得点两次"的怪癖(2026-09-19 用户实报)
        .sheet(item: $launchEditor) { kind in
            LaunchListEditor(kind: kind)
        }
        .onAppear {
            systemReduced = MotionPolicy.systemReduced
            liveTier = Double(LivePreviewPool.tierFps)
            activeTrackpadKind = TrackpadProfileStore.lastActiveKind
            refreshStageThreeFingerDragState()
            stageTakeoverAppExposeSwipe = StagePolicy.isAppExposeTakeoverEnabled()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            activeTrackpadKind = TrackpadProfileStore.lastActiveKind
            refreshStageThreeFingerDragState()
            stageTakeoverAppExposeSwipe = StagePolicy.isAppExposeTakeoverEnabled()
        }
        .onReceive(NotificationCenter.default.publisher(for: TrackpadProfileStore.activeKindDidChangeNotification)) { _ in
            activeTrackpadKind = TrackpadProfileStore.lastActiveKind
        }
        .onChange(of: livePreviewTierRaw) { _, raw in
            let parsed = Double(max(0, Int(raw) ?? 0))
            if liveTier != parsed { liveTier = parsed }
        }
    }

    /// demo `.prism-edge`:窗顶唯一一道光谱(张力备案见 `SettingsTheme.prism`)
    private var prismEdge: some View {
        SettingsTheme.prism
            .frame(height: SettingsMetrics.prismHeight)
            .opacity(SettingsMetrics.prismOpacity)
            .padding(.top, SettingsMetrics.prismTop)
    }

    private var content: some View {
        // ★ 视口高度不走 preference ✗(2026-10-15 病例:.background 上的 GeometryReader
        //   在滚动视图上量出了 0 ✗✗,「到底规则」被 vh > 0 卡死,3fc5b7f 起从未生效 ✗)
        //   ⇒ 包一层 GeometryReader,把 vh 当**布局期常量**传下去 ✓(无 preference 无坑 ✓)
        GeometryReader { vp in
        let vh = vp.size.height
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear
                        .frame(height: 0)
                        .id(page.topAnchor)
                    VStack(alignment: .leading, spacing: SettingsMetrics.groupGap) {
                        switch page {
                        case .general: generalPane
                        case .switcher: switcherPane
                        case .dock: dockPane
                        case .stage: stagePane
                        case .input: inputPane
                        case .shortcut: ShortcutPane()
                        case .about: aboutPane
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, SettingsMetrics.contentPadX)
                .padding(.top, SettingsMetrics.contentPadTop)
                .padding(.bottom, SettingsMetrics.contentPadBottom)
                // ★ 切页淡入(参数驱动,见 `pageContentOpacity` 的注释):只影响**右侧内容**,
                //   侧栏切换本身照旧利落 ✓
                .opacity(pageContentOpacity)
                .offset(y: pageContentOffsetY)
                // ★ 底部哨兵(零布局成本):报出"内容真正的底"在滚动坐标系里的 maxY ✓
                //   与视口高度一比 ⇒ 到底没有 ✓(病例见 `ContentBottomKey`)
                .background(
                    GeometryReader { g in
                        Color.clear.preference(
                            key: ContentBottomKey.self,
                            value: g.frame(in: .named(SettingsScrollSpace.name)).maxY)
                    })
            }
            // **关掉到顶回弹**(2026-09-19,用户录屏自诊:「滚到头之后回弹不顺畅,一卡一卡的」):
            // 帧账证明滚动期主线程很闲(P95 8.4ms@120Hz),磕绊出在系统橡皮筋动画本身的节奏,
            // App 摸不到它 —— 那就不要回弹:惯性到顶后顺滑减速停住。SwiftUI 没有这个开关,
            // 借 background 钩子摸到底下的 NSScrollView 关竖向弹性
            .background(ScrollElasticityHook())
            // **顶部预留带**(2026-09-19,用户实报「滚动的时候还是到顶了」):视口顶部常驻
            // 18pt 纸色渐隐 —— 手动滚动时组标题最多走到带下沿才开淡出,不再顶到棱镜边;
            // 锚点 scrollTo 的落点也在带下方(导航与手动滚动共用同一条边距,spec §2)
            .safeAreaInset(edge: .top, spacing: 0) {
                LinearGradient(colors: [SettingsTheme.paper, SettingsTheme.paper.opacity(0)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: SettingsMetrics.scrollTopPad)
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
            }
            // ★ 切页:侧栏选中该页**第一组**,并**下一拍再把滚动位置真的送回去**。
            //
            // 病例(2026-09-22 用户实报 + 截图):「从通用切到快捷键之后, 直接定位到了**导航**上,
            //   不应该选中第一个菜单吗」。真因:
            //   ① 侧栏点页那一拍是"切页 + `selection = 第一组`"同时发生 ⇒ `onChange(navSelection)`
            //      里的 `proxy.scrollTo` 也发生在**同一拍** ✗ —— 而那时**新页还没进布局**
            //      ⇒ scrollTo **落空** ✓(SwiftUI 的经典坑:目标 id 此刻还不在视图树里)
            //   ② 于是 `ScrollView` 保留着**上一页的滚动偏移** ⇒ 顶部正好停在中段(截图里就是"导航")
            //   ③ 0.4s 静默期过后,"滚动 → 导航跟着走"的回写把它**确认**成当前项 ✓(看着就像它自己跳过去的)
            // ⇒ 口径:切页必须①选中第一组 ②**等新页布局好**再滚(下一拍 + 50ms 各试一次),③静默期照旧 ✓
            .onChange(of: page) { _, newPage in
                // ★ 右侧内容**柔和切页**:先(无动画)推到半透明 + 下移 4pt,下一拍再收回。
                //   用 `withTransaction` 的 disablesAnimations 保证第一拍不插值(否则等于没换页),
                //   第二拍才走 `SettingsMotion.contentSwap` ✓
                var push = Transaction()
                push.disablesAnimations = true
                withTransaction(push) {
                    pageContentOpacity = 0.25
                    pageContentOffsetY = 4
                }
                DispatchQueue.main.async {
                    guard page == newPage else { return }
                    withAnimation(MotionPolicy.animation(SettingsMotion.contentSwap)) {
                        pageContentOpacity = 1
                        pageContentOffsetY = 0
                    }
                }
                let targetAnchor = pendingJumpAnchor
                pendingJumpAnchor = nil
                let scrollTarget = targetAnchor ?? newPage.topAnchor
                let initialHighlight = targetAnchor ?? (newPage == .about ? newPage.topAnchor : newPage.anchor(newPage.groups[0]))
                spyNavBox.suppressedSelection = initialHighlight
                navSelection = initialHighlight
                func pushScroll() {
                    suppressNavSpyUntil = CFAbsoluteTimeGetCurrent() + 0.4
                    withAnimation(MotionPolicy.animation(SettingsMotion.puck)) {
                        proxy.scrollTo(scrollTarget, anchor: .top)
                    }
                }
                DispatchQueue.main.async(execute: pushScroll)                       // 新页提交之后
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {            // 再补一次(布局晚到的兜底)
                    guard page == newPage else { return }
                    pushScroll()
                }
            }
            // 侧栏页行/子菜单点了 ⇒ 滚到对应锚点（滚动回写 spy 改写的高亮严禁反过来触发 scrollTo）
            .onChange(of: navSelection) { _, sel in
                guard let sel else { return }
                if spyNavBox.suppressedSelection == sel {
                    spyNavBox.suppressedSelection = nil
                    return
                }
                spyNavBox.suppressedSelection = nil
                // ★ 记下"这是程序化滚动":接下来 0.4s 内**不许**回写 navSelection,
                //   否则回写会再触发本 onChange ⇒ 自己和自己打架(来回抖)✗
                suppressNavSpyUntil = CFAbsoluteTimeGetCurrent() + 0.4
                withAnimation(MotionPolicy.animation(SettingsMotion.puck)) {
                    proxy.scrollTo(sel, anchor: .top)
                }
            }
            // ★ 反向:**滚动 → 左侧导航跟着走**(2026-09-22 用户实报后新增;此前只有单向 ✓→✗)
            .coordinateSpace(name: SettingsScrollSpace.name)
            .onPreferenceChange(ContentBottomKey.self) { scrollBottomBox.value = ($0 == .greatestFiniteMagnitude ? nil : $0) }
            .onPreferenceChange(GroupOffsetKey.self) { offsets in
                // ⚠️ 临时量尺(2026-10-15,定位完删 ✗):无条件一发,报全量数值 ✗
                if SpyProbe.count < 3 {
                    SpyProbe.count += 1
                    let la = page.groups.last.map { page.anchor($0) }
                    glog(String(format: "[导航] 采样#%d: bottom=%@ vh=%@ lastOffset=%@ minOffset=%.1f",
                                SpyProbe.count,
                                scrollBottomBox.value.map { String(format: "%.1f", $0) } ?? "nil",
                                String(format: "%.1f", vh),
                                la.flatMap { offsets[$0] }.map { String(format: "%.1f", $0) } ?? "nil",
                                offsets.values.min() ?? 0))
                }
                guard CFAbsoluteTimeGetCurrent() > suppressNavSpyUntil else { return }   // 程序化滚动期间不回写
                // ★ **到底规则**(2026-10-09 病例,见 `ContentBottomKey`):最后一组永远到不了那条线 ✗
                //   三个条件**同时**成立才动手 —— 它们分别挡住三种误伤:
                //     ① 内容真的在往上走(已有一组跑到视口上方 ✓)⇒ 挡住"内容本来就短、根本不能滚"
                //     ② 底部哨兵已经进视口(真的到底了 ✓)⇒ 挡住"才滚了一点点"
                //     ③ 最后一组仍在预留带之下(它确实上不来 ✓)⇒ 挡住"它其实已经到位了"
                //   (点了倒数第二组但因为到底而滚不动的情形:那次滚动在 `suppressNavSpyUntil` 里 ⇒
                //    动画跑完就没新变化了 ⇒ 这里不会再把它改成最后一组 ✓)
                let lastAnchor = page.groups.last.map { page.anchor($0) }
                if let lastAnchor, let bottom = scrollBottomBox.value, vh > 0,
                   (offsets.values.min() ?? 0) < -1, bottom <= vh + 2, (offsets[lastAnchor] ?? 0) > 40 {
                    if navSelection != lastAnchor {
                        spyNavBox.suppressedSelection = lastAnchor
                        navSelection = lastAnchor
                    }
                    return
                }
                // 顶部预留带(scrollTopPad)下方 40pt 视为"已进入这一组"⇒ 在越过的组里取**最靠下**的那个 = 当前组 ✓
                let passed = offsets.filter { $0.value <= 40 }
                let current: String? = passed.max { $0.value < $1.value }?.key
                    ?? (page == .about ? page.topAnchor : offsets.min { $0.value < $1.value }?.key)
                if let current, navSelection != current {
                    spyNavBox.suppressedSelection = current
                    navSelection = current
                }
            }
        }
        }
    }

    // MARK: - 通用

    private var generalPane: some View {
        Group {
            SettingsGroup(label: "基础", icon: "slider.horizontal.3", anchor: Page.general.anchor("基础")) {
                SettingsRow(title: "登录时启动", desc: "关闭后需手动启动。") {
                    BeamSwitch(isOn: $store.launchAtLogin)
                }
                SettingsRow(title: "显示在菜单栏",
                            desc: "隐藏后可从聚焦搜索或「应用程序」再次打开 Glance，或在面板唤起时按 ? 进入设置。",
                            hairline: false) {
                    BeamSwitch(isOn: $showInMenuBar)
                }
            }

            SettingsGroup(label: "外观", icon: "paintbrush.pointed", anchor: Page.general.anchor("外观")) {
                SettingsRow(title: "颜色外观", desc: "面板与设置窗口同步生效。") {
                    BeamSegmented(options: [
                        .init(id: AppearancePreference.auto, label: "自动"),
                        .init(id: AppearancePreference.light, label: "浅色"),
                        .init(id: AppearancePreference.dark, label: "深色"),
                    ], value: $appearance)
                }
                // ★ 2026-09-22 结构整理:"高光效果"是**外观**(指针高光 + 图标明暗),不是动效 ✗
                //   ⇒ 从"动效"挪进"外观" ✓(它的实现细节请看 SettingsRow 自己的 desc)
                SettingsRow(title: "高光效果", desc: "选中 App 周围的柔光,以及图标上的明暗对比。") {
                    BeamSwitch(isOn: $sheen)
                }
                SettingsRow(title: "App 间距",
                            desc: "选中图标与两侧图标的距离。",
                            hairline: false) {
                    HStack(spacing: 8) {
                        Slider(value: clearanceBinding, in: 4...28)
                            .controlSize(.small)
                            .frame(width: 150)
                            .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                        Text("\(Int(iconClearance)) pt")
                            .font(SettingsFont.rowValue)
                            .foregroundStyle(SettingsTheme.ink2)
                            .monospacedDigit()
                            .frame(width: 46, alignment: .trailing)
                            // 读数丝滑滚动:数字位数字化变 + 参数动画(不用 .transition ✓)
                            .contentTransition(.numericText())
                            .animation(MotionPolicy.animation(SettingsMotion.status), value: Int(iconClearance))
                    }
                }
                AppearanceRingToy(clearance: iconClearance, sheen: sheen, appearance: appearance)
            }
            .onChange(of: appearance) { _, _ in AppearancePreference.apply() }

            SettingsGroup(label: "动效", icon: "sparkles", anchor: Page.general.anchor("动效")) {
                SettingsRow(title: "系统减弱动态效果") {
                    RowValue(systemReduced ? "已开启" : "未开启")
                        .contentTransition(.opacity)
                        .animation(MotionPolicy.animation(SettingsMotion.status), value: systemReduced)
                }
                SettingsRow(title: "强制完整动效", desc: "关闭后遵循系统设置。") {
                    BeamSwitch(isOn: $alwaysAnimate)
                }
                SettingsRow(title: "唤起渐入", desc: "面板出现时从淡到实。", hairline: false) {
                    BeamSwitch(isOn: $summonPop)
                }
            }
        }
    }

    // MARK: - 切换器

    private var switcherPane: some View {
        Group {
            SettingsGroup(label: "窗口与行为", icon: "macwindow", anchor: Page.switcher.anchor("窗口与行为")) {
                SettingsRow(title: "黑名单",
                            desc: "在运行的 App 只要在这里,即使有窗也不进切换器。") {
                    listCountButton(.ringBlacklist)
                }
                SettingsRow(title: "显示最小化窗口",
                            desc: "在本屏切换列表尾部保留已最小化窗口（灰显），选中后单窗还原。") {
                    BeamSwitch(isOn: $includeMinimized)
                }
                SettingsRow(title: "无窗应用",
                            desc: windowlessModeDescription,
                            hairline: currentWindowlessMode == .mainRing) {
                    BeamSegmented(
                        options: WindowlessDisplayMode.allCases.map { .init(id: $0.rawValue, label: $0.label) },
                        value: $windowlessMode
                    )
                }
                if currentWindowlessMode != .mainRing {
                    SettingsSubRow(title: "替代程序坞同步收纳",
                                   desc: dockSyncDescription) {
                        BeamSwitch(isOn: $dockSyncWindowless)
                    }
                }
                SettingsRow(title: "自动退出无窗僵尸应用",
                            desc: "如「预览」「QuickTime」「文本编辑」关光所有窗口并切走后，自动安静退出。") {
                    BeamSwitch(isOn: $autoQuitZombies)
                }
                SettingsRow(title: "关闭最后窗口后自动归还焦点",
                            desc: "如微信等应用关光可见窗口后，自动把焦点交回上一个应用。") {
                    BeamSwitch(isOn: $autoReturnFocus)
                }
                SettingsRow(title: "保持面板打开",
                            desc: "关闭后松开按键即确认,面板随之关闭。",
                            hairline: false) {
                    BeamSwitch(isOn: $pinPanel)
                }
            }
            .animation(MotionPolicy.animation(SettingsMotion.status), value: currentWindowlessMode)
            .onChange(of: windowlessMode) { _, _ in
                NotificationCenter.default.post(name: .glanceWindowlessModeDidChange, object: nil)
            }
            .onChange(of: dockSyncWindowless) { _, _ in
                NotificationCenter.default.post(name: .glanceWindowlessModeDidChange, object: nil)
            }

            // ★ 2026-09-22 用户实报「你刚才加的帧率控制,为什么会在外观这一级」✗
            //   —— 实时预览是**行为/性能**档位,不是外观 ⇒ 独立成组 ✓
            //   键名不换(`live.previewTier`,String 型现存值 "0"/"10" 原样继承 ✓)
            SettingsGroup(label: "实时预览", icon: "rectangle.stack", anchor: Page.switcher.anchor("实时预览")) {
                // ★ 2026-09-22 用户要求:「现在 live 是开着的吗, 做成设置, 给几个档位,
                //   用bar控制, 0 代表关闭, 最大 30fps」。
                //   键名不换(`live.previewTier`,String 型现存值 "0"/"10" 原样继承 ✓)
                //   档位 = 0(关) / 5 / 10 / 15 / 20 / 25 / 30;选中那一条用这个档位,
                //   其余窗口恒 5fps(见 LivePreviewPool 的分档)。
                // 组内窗口的呈现方式(ADR-0017)—— 与"看不看实时画面"同一件事的两个面,并在这组里
                SettingsRow(title: "用「芯片轨道」显示同一 App 的窗口",
                            desc: "开启后:只有当前选中的窗口显示预览,其余窗口显示成一列标题;窗口多时整列滚动。关闭则沿用现在的多张预览卡。",
                            hairline: false) {
                    BeamSwitch(isOn: useChipRail)
                }
                TrayLayoutToy(useChipRail: useChipRail, fps: Int(liveTier))
                SettingsRow(title: "实时预览",
                            desc: "面板里显示窗口的实时画面。0 = 关闭,改完下一次路过即生效。",
                            hairline: false) {
                    HStack(spacing: 8) {
                        // 范围与步长都从**梯子**推出来(不在两处各写一遍 0…30 step 5 ✗)
                        Slider(value: tierBinding,
                               in: Double(LivePreviewPool.tiers.first ?? 0)...Double(LivePreviewPool.tiers.last ?? 30),
                               step: Double((LivePreviewPool.tiers.count > 1 ? LivePreviewPool.tiers[1] - LivePreviewPool.tiers[0] : 5)))
                            .controlSize(.small)
                            .frame(width: 150)
                            .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                        Text(LivePreviewPool.tierLabel(Int(liveTier)))
                            .font(SettingsFont.rowValue)
                            .foregroundStyle(SettingsTheme.ink2)
                            .monospacedDigit()
                            .frame(width: 46, alignment: .trailing)
                            .contentTransition(.numericText())
                            .animation(MotionPolicy.animation(SettingsMotion.status), value: Int(liveTier))
                    }
                }
            }

            // 原"未启动环名单"只装白/黑名单 ⇒ 而"哪些 App 会进环""Tab 能不能跨段"被拆在别的组 ✗
            // ⇒ 合成一组「未启动环」:**关于这个环的一切都在这儿** ✓
            SettingsGroup(label: "未启动环", icon: "app.dashed", anchor: Page.switcher.anchor("未启动环")) {
                // ⚠️ 2026-10-19 撤掉「展示 Dock 常驻应用」这一行(用户:「这是个废配置了,删掉吧,也不起作用」):
                //   键 `panel.showLaunchables` 全仓**没有任何读取点** —— 只有这一行自己在绑 ⇒ 拨了也不影响行为 ✗
                //   (留着比删掉更坏:用户会以为自己关掉了未启动区,实际什么都没变 ✓)
                SettingsRow(title: "Tab 走到底进入未启动区",
                            // 2026-09-22 补：原小字只写了“怎么进”，没写“怎么回” ⇒ 用户关掉开关后以为
                            // “未启动段进不去 / 出不来”（实为 Tab 不再跨段，进出口改由 ↓/↑ 承担）。
                            // 面向用户的文案纪律：**一个开关把哪条路改掉了，就要把新的进出口写出来**。
                            desc: "关闭后改用 ↓ 进入未启动区、↑ 返回（四指轻点可直接进入）。") {
                    BeamSwitch(isOn: $tabEntersLaunchSection)
                }
                SettingsRow(title: "白名单",
                            desc: "不在 Dock 常驻的 App 也会进未启动环。") {
                    listCountButton(.whitelist)
                }
                SettingsRow(title: "黑名单",
                            desc: "即使 Dock 常驻也不进未启动环。",
                            hairline: false) {
                    listCountButton(.blacklist)
                }
            }
        }
    }

    // MARK: - 程序坞

    private var dockPane: some View {
        Group {
            SettingsGroup(label: "外观与布局", icon: "dock.rectangle", anchor: Page.dock.anchor("外观与布局")) {
                SettingsRow(title: "替代系统程序坞",
                            desc: "隐藏系统程序坞，鼠标贴边时在当前屏唤起 Glance 面板。按 ⌥⌘D 可临时呼出系统程序坞。") {
                    BeamSwitch(isOn: $dockEnabled)
                }
                SettingsRow(title: "屏幕位置") {
                    BeamSegmented(
                        options: DockPosition.allCases.map { .init(id: $0.rawValue, label: $0.label) },
                        value: $dockPosition
                    )
                }
                // ★ 常驻模式（方案 A：悬浮常驻 + 全屏自动避让）的**入口就这一行**。
                //   常驻 = 条带一直停在屏边，但全屏应用时自动避让（不盖别人的全屏）
                SettingsRow(title: "显示方式",
                            desc: "自动隐藏时鼠标贴边浮出；常驻显示时固定停靠在屏边，全屏应用自动避让。") {
                    BeamSegmented(
                        options: DockDisplayMode.allCases.map { .init(id: $0.rawValue, label: $0.label) },
                        value: $dockDisplayMode
                    )
                }
                SettingsRow(title: "图标尺寸", desc: "调整程序坞图标大小，超出屏幕时自动缩放。") {
                    HStack(spacing: 8) {
                        Slider(value: dockIconSizeBinding, in: 36...96)
                            .controlSize(.small)
                            .frame(width: 150)
                            .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                        Text("\(Int(dockIconSize)) pt")
                            .font(SettingsFont.rowValue)
                            .foregroundStyle(SettingsTheme.ink2)
                            .monospacedDigit()
                            .frame(width: 46, alignment: .trailing)
                            .contentTransition(.numericText())
                            .animation(MotionPolicy.animation(SettingsMotion.status), value: Int(dockIconSize))
                    }
                }
                SettingsRow(title: "预览窗口尺寸",
                            desc: "独立调整悬停预览卡片与实时画面大小。",
                            hairline: false) {
                    HStack(spacing: 8) {
                        Slider(value: dockPreviewScaleBinding, in: 80...150)
                            .controlSize(.small)
                            .frame(width: 150)
                            .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                        Text("\(Int(dockPreviewScale))%")
                            .font(SettingsFont.rowValue)
                            .foregroundStyle(SettingsTheme.ink2)
                            .monospacedDigit()
                            .frame(width: 46, alignment: .trailing)
                            .contentTransition(.numericText())
                            .animation(MotionPolicy.animation(SettingsMotion.status), value: Int(dockPreviewScale))
                    }
                }
            }
            .onChange(of: dockEnabled) { _, _ in onDockConfigChanged?() }
            .onChange(of: dockPosition) { _, _ in onDockConfigChanged?() }
            .onChange(of: dockDisplayMode) { _, _ in onDockConfigChanged?() }
            .onChange(of: dockIconSize) { _, _ in onDockConfigChanged?() }
            .onChange(of: dockPreviewScale) { _, _ in onDockConfigChanged?() }

            SettingsGroup(label: "交互与提示", icon: "cursorarrow.click", anchor: Page.dock.anchor("交互与提示")) {
                // 常驻模式下这个值仍在用（托盘/预览的浮出、以及全屏避让后的召回），
                // 只是量级上不再主导观感 ⇒ 降透明度提示“次要”，**不禁用**（用户随时可以改）
                SettingsRow(title: "贴边触发延迟", desc: "自动隐藏或全屏避让时生效。") {
                    BeamSegmented(
                        options: [
                            .init(id: "50", label: "50ms"),
                            .init(id: "100", label: "100ms"),
                            .init(id: "180", label: "180ms"),
                            .init(id: "280", label: "280ms"),
                        ],
                        value: dockDwellBinding
                    )
                }
                .opacity(dockDisplayMode == DockDisplayMode.alwaysOn.rawValue ? 0.6 : 1)
                // 主从置灰的**参数动画**:开关一拨,从属行柔和暗下去/亮起来,不再硬闪
                .animation(MotionPolicy.animation(SettingsMotion.status),
                           value: dockDisplayMode == DockDisplayMode.alwaysOn.rawValue)
                SettingsRow(title: "预览卡片居中",
                            desc: "开启后预览卡片始终相对程序坞居中；关闭则跟随悬停的图标移动。") {
                    BeamSwitch(isOn: $dockCenterTray)
                }
                SettingsRow(title: "应用提醒微动效",
                            desc: "应用启动或有新消息时，常驻轻探两次后静驻；自动隐藏时单图标探头 2.5 秒自动收回。") {
                    BeamSwitch(isOn: $dockAttentionEnabled)
                }
                SettingsRow(title: "还原系统程序坞",
                            desc: "若系统程序坞未自动恢复，可手动还原为系统设置。",
                            hairline: false) {
                    capsuleActionButton(dockRestored ? "已还原" : "还原") {
                        onRestoreNativeDock?()
                        // 文案翻转走参数动画(不带 .transition —— reduceMotion 会把它吞掉)
                        withAnimation(MotionPolicy.animation(SettingsMotion.status)) { dockRestored = true }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            withAnimation(MotionPolicy.animation(SettingsMotion.status)) { dockRestored = false }
                        }
                    }
                }
            }
            .onChange(of: dockDwellMs) { _, _ in onDockConfigChanged?() }
            .onChange(of: dockCenterTray) { _, _ in onDockConfigChanged?() }
            .onChange(of: dockAttentionEnabled) { _, _ in onDockConfigChanged?() }
        }
    }

    // MARK: - 自由排窗

    private var stagePane: some View {
        Group {
            SettingsGroup(label: "手势呼出", icon: "hand.draw", anchor: Page.stage.anchor("手势呼出")) {
                SettingsRow(title: "接管调度中心上滑手势",
                            desc: "用触控板上滑呼出当前语境屏的自由排窗工作台（副屏不动、绝不弹出原生程序坞）；退出自动恢复系统手势，原生调度中心永久保留 ⌥F3。") {
                    BeamSwitch(isOn: $stageTakeoverMissionControlSwipe)
                }
                SettingsRow(title: "接管应用 Exposé 下滑手势",
                            desc: "用触控板下滑呼出当前应用的增强聚焦窗格（一键并排、⌘W 关窗、⌘⇧M 移屏），工作台打开时下滑则直接收起不误触原生聚焦。",
                            hairline: false) {
                    BeamSwitch(isOn: stageTakeoverAppExposeBinding)
                }
                if stageTakeoverMissionControlSwipe || stageTakeoverAppExposeSwipe {
                    if isThreeFingerDragEnabled {
                        SettingsSubRow(title: "已自动适配为四指手势",
                                       desc: "检测到系统开启了三指拖移，自动锁定四指上下滑，绝不干扰拖窗与选字。",
                                       hairline: false) {
                            Text("四指上下滑")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(SettingsTheme.ink2)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(SettingsTheme.keyBg))
                        }
                    } else {
                        SettingsSubRow(title: "手势指型",
                                       desc: "选择用三指或四指上下滑呼出工作台或应用聚焦。",
                                       hairline: false) {
                            BeamSegmented(
                                options: [
                                    .init(id: StageSwipeFingers.auto.rawValue, label: "自动(3指)"),
                                    .init(id: StageSwipeFingers.three.rawValue, label: "三指"),
                                    .init(id: StageSwipeFingers.four.rawValue, label: "四指"),
                                ],
                                value: $stageSwipeFingers
                            )
                        }
                    }
                }
            }
            .onChange(of: stageTakeoverMissionControlSwipe) { _, newValue in
                isThreeFingerDragEnabled = Self.readTrackpadThreeFingerDragEnabled()
                if UserDefaults.standard.object(forKey: Keys.stageTakeoverAppExposeSwipe) == nil {
                    stageTakeoverAppExposeSwipe = newValue
                }
                NotificationCenter.default.post(name: .glanceStageGestureTakeoverDidChange, object: nil)
            }
            .onChange(of: stageSwipeFingers) { _, _ in
                NotificationCenter.default.post(name: .glanceStageGestureTakeoverDidChange, object: nil)
            }

            SettingsGroup(label: "排布与快捷", icon: "rectangle.3.group", anchor: Page.stage.anchor("排布与快捷")) {
                SettingsRow(title: "排布窗口缝隙",
                            desc: "应用工作台布局到桌面时，相邻窗口之间的留白间距。") {
                    BeamSegmented(
                        options: StageGapPreset.allCases.map { .init(id: String($0.rawValue), label: $0.label) },
                        value: stageGapPresetBinding
                    )
                }
                SettingsRow(title: "⌃⌥ 1…9 快捷套用版式",
                            desc: "不打开工作台，直接按 ⌃⌥ + 数字键按当前屏 MRU 一键套用已保存版式。") {
                    BeamSwitch(isOn: $stageQuickApplyEnabled)
                }
                SettingsRow(title: "相关快捷键",
                            desc: "呼出工作台、撤销「收起其他窗口」等快捷键可在「快捷键」页统一录制。",
                            hairline: false) {
                    capsuleActionButton("前往快捷键") {
                        pendingJumpAnchor = Page.shortcut.anchor("自由排窗台")
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) { page = .shortcut }
                    }
                }
            }
            .onChange(of: stageQuickApplyEnabled) { _, _ in
                NotificationCenter.default.post(name: .glanceStageHotkeysDidChange, object: nil)
            }
        }
    }

    // MARK: - 手势与触感

    private var inputPane: some View {
        Group {
            // **手势操控**(2026-09-19,用户:「这次也做成开关吧」):两枚真开关直读既有
            // defaults 键 —— 此前这两个功能只能 `defaults write` 开,没有 UI(病例:另一台
            // 机器装完 0.3.2 三指四指"根本唤不起来",真凶是 UserDefaults 每机独立、新机
            // 全默认关)。键名不换:已装机用户的现网值原样继承;UserDefaults 直读 = 改了
            // 立即生效,不重启(手势层每次事件都现读)
            SettingsGroup(label: "触控手势", icon: "hand.point.up.left", anchor: Page.input.anchor("触控手势")) {
                SettingsRow(title: "三指点按唤起面板",
                            desc: Self.threeFingerTapDesc) {
                    BeamSwitch(isOn: $threeFingerTapPanel)
                }
                // ★ 长解释搬进 hover(用户:「如果太长了就做成问号hover的表达吧」✓)
                //   `.help` = macOS 原生的 tooltip ⇒ 鼠标停上去才展开 ✓ 小字保持一句话 ✓
                .help(Self.threeFingerTapHelp)
                SettingsRow(title: "三指双击快速切换",
                            desc: "连续轻点两下三指，直接切回上一个应用（需开启上方三指点按）。") {
                    BeamSwitch(isOn: $threeFingerDoubleTapSwitch)
                }
                .disabled(!threeFingerTapPanel)
                .opacity(threeFingerTapPanel ? 1 : 0.45)
                SettingsRow(title: "四指点按进未启动环",
                            desc: "四指轻点触控板,唤起并直接进入未启动环。") {
                    BeamSwitch(isOn: $fourFingerTapLaunchRing)
                }
                SettingsRow(title: "禁用手势的应用",
                            desc: "这些 App 在前台时忽略三指/四指点按与上下滑手势，避免与画布、游戏或远程桌面手势冲突。",
                            hairline: false) {
                    listCountButton(.gestureBlacklist)
                }
            }

            // ★ 2026-09-22 用户要求:「hover 震动,app 和预览容器都需要, 做成设置开关」。
            //   策略层**早就写好了**(`GlanceCore.HapticPolicy`:只有 hover 类事件会震,其余事件的反馈
            //   交给视觉脉冲 —— 2026-09-20 用户自己裁定的 ✓);缺的是"触发点"与"设置里这一行" ✗
            //   两个面(环上的 App / 托盘里的窗口)共用**一个**开关:对人是同一件事
            //   ("指针挪到别的东西上了")⇒ 拆成两条只会让人多读一行 ✓(要拆随时说 ✓)
            SettingsGroup(label: "触感反馈", icon: "waveform", anchor: Page.input.anchor("触感反馈")) {
                SettingsRow(title: "悬停触感",
                            desc: "指针移到切换器、程序坞的 App 或预览窗口上时，触控板触发震动。") {
                    BeamSwitch(isOn: $hapticEnabled)
                }
                if !trackpadPerDeviceEnabled {
                    // ★ 2026-09-22 用户报「没感受到震感, 是不是强度太低了」——
                    //   实话:触感 API **没有强度参数**,只有三档离散手感;而且**设备差异比档位差异还大**
                    //   (同一档:外接板很弱、内置板清晰)。所以把档位摆出来,你自己按手感和设备选 ✓
                    SettingsRow(title: "触感强度",
                                // 小字里**明说**这层父子关系:置灰只表达"不能用",说不清"为什么" ✓
                                desc: "先打开上面的「悬停触感」才能调。触感只有这三档(没有更细的强度可调);"
                                    + "设备不同,手感差别很大。") {
                        // ★ 2026-09-22 用户实报:「视觉上看不出来是需要打开震动才能调整震动的这种父子逻辑,
                        //   而且我现在关了震动, 震动等级还能勾选」⇒ 照本仓库既有约定
                        //   (`滚动切换应用` → `切换速度` 滑杆就是这么做的)置灰 + 不可点 ✓
                        //   注意是**置灰而不是隐藏** —— 隐藏等于把父子关系也藏了 ✗,灰着才看得出来"它得先开上面那个" ✓
                        hapticStrengthSegmented($hapticStrength)
                    }
                }
                SettingsRow(title: "区分内建与外接触控板",
                            desc: trackpadPerDeviceEnabled && activeTrackpadKind != nil
                                ? "当前使用：\(activeTrackpadKind!.label)。按活跃触控板自动切换触感强度与三指点按灵敏度。"
                                : "按当前使用的触控板自动切换触感强度与三指点按灵敏度；关闭时所有设备共用上方强度与标准灵敏度。",
                            hairline: trackpadPerDeviceEnabled) {
                    BeamSwitch(isOn: $trackpadPerDeviceEnabled)
                }
                if trackpadPerDeviceEnabled {
                    trackpadProfileRows(
                        kind: .builtIn,
                        strength: $hapticStrengthBuiltIn,
                        sensitivity: $tapSensitivityBuiltIn,
                        isLast: false
                    )
                    trackpadProfileRows(
                        kind: .external,
                        strength: $hapticStrengthExternal,
                        sensitivity: $tapSensitivityExternal,
                        isLast: true
                    )
                }
            }
            .onChange(of: hapticEnabled) { _, on in
                if on { DispatchQueue.main.async { Haptics.fire(.hoverAppRow, trace: "设置试震") } }
            }
            .onChange(of: hapticStrength) { _, _ in
                if hapticEnabled { DispatchQueue.main.async { Haptics.fire(.hoverAppRow, trace: "切换强度试震") } }
            }
            .onChange(of: hapticStrengthBuiltIn) { _, _ in
                if hapticEnabled {
                    DispatchQueue.main.async { Haptics.fire(.hoverAppRow, deviceKind: .builtIn, trace: "切换内建触感强度试震") }
                }
            }
            .onChange(of: hapticStrengthExternal) { _, _ in
                if hapticEnabled {
                    DispatchQueue.main.async { Haptics.fire(.hoverAppRow, deviceKind: .external, trace: "切换外接触感强度试震") }
                }
            }
        }
    }

    // MARK: - 关于

    private var aboutPane: some View {
        Group {
            KoalaAboutHero(
                version: AppBuildIdentity.displayVersion,
                build: AppBuildIdentity.diagnosticBuildNumber
            )
            SettingsGroup(label: "权限", icon: "lock.shield", anchor: Page.about.anchor("权限")) {
                SettingsRow(title: "辅助功能", desc: "用于读取与聚焦窗口。缺失时切换器无法工作。") {
                    PermissionBadge(granted: permissions.accessibilityGranted)
                }
                SettingsRow(title: "屏幕录制", desc: "用于生成窗口预览。", hairline: false) {
                    PermissionBadge(granted: permissions.screenCaptureGranted)
                }
            }
            if let buildJSON = buildDiagnosticsJSON {
                SettingsGroup(label: "诊断", icon: "stethoscope", anchor: Page.about.anchor("诊断")) {
                    SettingsRow(title: "诊断转储",
                                desc: "导出结构化 JSON（环境、帧账、卡死与崩溃栈摘要；不含窗口标题与用户名）。",
                                hairline: false) {
                        HStack(spacing: 8) {
                            capsuleActionButton(diagnosticsCopied ? "已复制" : "复制 JSON") {
                                let json = buildJSON()
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(json, forType: .string)
                                withAnimation(MotionPolicy.animation(SettingsMotion.status)) { diagnosticsCopied = true }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    withAnimation(MotionPolicy.animation(SettingsMotion.status)) { diagnosticsCopied = false }
                                }
                            }
                            capsuleActionButton("导出…") {
                                exportDiagnosticsJSON(buildJSON())
                            }
                        }
                    }
                }
            }
            if onOpenCheatSheet != nil || onOpenOnboarding != nil {
                SettingsGroup(label: "帮助", icon: "questionmark.circle", anchor: Page.about.anchor("帮助")) {
                    if let onOpenCheatSheet {
                        SettingsRow(title: "快捷键速查",
                                    desc: "面板开启时按 ? 或 / 也可随时呼出。",
                                    hairline: onOpenOnboarding != nil) {
                            capsuleActionButton("打开", action: onOpenCheatSheet)
                        }
                    }
                    if let onOpenOnboarding {
                        SettingsRow(title: "快速上手引导",
                                    desc: "重新查看 3 步交互配置引导。",
                                    hairline: false) {
                            capsuleActionButton("查看", action: onOpenOnboarding)
                        }
                    }
                }
            }
        }
    }

    private func hapticStrengthSegmented(_ value: Binding<String>) -> some View {
        BeamSegmented(options: HapticStrength.allCases.map { .init(id: $0.rawValue, label: $0.label) },
                      value: value)
            .disabled(!hapticEnabled)
            .opacity(hapticEnabled ? 1 : 0.4)
            .animation(MotionPolicy.animation(SettingsMotion.status), value: hapticEnabled)
    }

    @ViewBuilder
    private func trackpadProfileRows(
        kind: TrackpadKind,
        strength: Binding<String>,
        sensitivity: Binding<String>,
        isLast: Bool
    ) -> some View {
        SettingsRow(title: "\(kind.label) · 触感") {
            hapticStrengthSegmented(strength)
        }
        SettingsRow(title: "\(kind.label) · 点按灵敏度", hairline: !isLast) {
            BeamSegmented(options: TapSensitivity.allCases.map { .init(id: $0.rawValue, label: $0.label) },
                          value: sensitivity)
        }
    }

    /// 取整到 1pt 的滑杆:不用 `Slider(step:)` —— 带 step 的滑杆会在轨道下方画一排刻度点,
    /// demo 里没有任何刻度语言。连续拖动、落在整数上,读数与 `PanelMetrics` 读到的值一致。
    private var clearanceBinding: Binding<Double> {
        Binding(get: { iconClearance }, set: { iconClearance = $0.rounded() })
    }

    private var dockIconSizeBinding: Binding<Double> {
        Binding(get: { dockIconSize }, set: { dockIconSize = $0.rounded() })
    }

    private var dockPreviewScaleBinding: Binding<Double> {
        Binding(get: { dockPreviewScale }, set: { dockPreviewScale = $0.rounded() })
    }

    private var dockDwellBinding: Binding<String> {
        Binding(
            get: { String(dockDwellMs) },
            set: { raw in
                if let ms = Int(raw) { dockDwellMs = ms }
            }
        )
    }

    private var stageGapPresetBinding: Binding<String> {
        Binding(
            get: { String(stageGapPreset) },
            set: { raw in
                if let value = Int(raw) { stageGapPreset = value }
            }
        )
    }

    private var stageTakeoverAppExposeBinding: Binding<Bool> {
        Binding(
            get: { stageTakeoverAppExposeSwipe },
            set: { val in
                stageTakeoverAppExposeSwipe = val
                UserDefaults.standard.set(val, forKey: Keys.stageTakeoverAppExposeSwipe)
                isThreeFingerDragEnabled = Self.readTrackpadThreeFingerDragEnabled()
                NotificationCenter.default.post(name: .glanceStageGestureTakeoverDidChange, object: nil)
            }
        )
    }

    private func refreshStageThreeFingerDragState() {
        let updated = Self.readTrackpadThreeFingerDragEnabled()
        if updated != isThreeFingerDragEnabled {
            isThreeFingerDragEnabled = updated
            NotificationCenter.default.post(name: .glanceStageGestureTakeoverDidChange, object: nil)
        }
    }

    /// 纯只读检测内建与蓝牙触控板是否开启了系统「三指拖移」，绝不引入输入接管层类型。
    private static func readTrackpadThreeFingerDragEnabled() -> Bool {
        let domains = [
            "com.apple.AppleMultitouchTrackpad",
            "com.apple.driver.AppleBluetoothMultitouch.trackpad",
        ]
        for domain in domains {
            _ = CFPreferencesAppSynchronize(domain as CFString)
            guard let raw = CFPreferencesCopyAppValue("TrackpadThreeFingerDrag" as CFString, domain as CFString) else {
                continue
            }
            if let boolVal = raw as? Bool {
                if boolVal { return true }
            } else if let numVal = raw as? NSNumber {
                if numVal.intValue == 1 { return true }
            }
        }
        return false
    }

    /// 名单行尾部的操作入口:描边胶囊「N 个 ›」—— 之前的裸数字读不出"能点",
    /// 用户实评「你倒是给我添加操作入口啊」。胶囊 = 这一页"可点"的通用暗示,不另立语言。
    private func listCountButton(_ kind: LaunchListEditor.Kind) -> some View {
        Button {
            launchEditor = kind
        } label: {
            HStack(spacing: 5) {
                Text("\(DockAppsProvider.listCount(forKey: kind.defaultsKey)) 个")
                    .font(SettingsFont.rowValue)
                    .foregroundStyle(SettingsTheme.ink)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink2)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(
                Capsule().strokeBorder(SettingsTheme.hairline, lineWidth: SettingsMetrics.hairline)
            )
            // ★ 描边胶囊内部是透明的,SwiftUI 命中测试只认不透明像素 ——
            //   不补 contentShape 的话只有文字能点(用户实报「只能点到 4 上面」)
            .contentShape(Capsule())
        }
        // 胶囊形:圆角给到 999(等价于 Capsule),按压缩一档 + 悬停淡色由 `SettingsButtonStyle` 统一
        .buttonStyle(SettingsButtonStyle(cornerRadius: 999))
        .focusEffectDisabled(!SettingsTheme.showsFocusRing)
    }

    private func capsuleActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(SettingsFont.rowValue)
                .foregroundStyle(SettingsTheme.ink)
                // 文案翻转(「还原」⇄「已还原」、「复制 JSON」⇄「已复制」)柔和浮现/淡出
                .contentTransition(.opacity)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(
                    Capsule().strokeBorder(SettingsTheme.hairline, lineWidth: SettingsMetrics.hairline)
                )
                .contentShape(Capsule())
        }
        .buttonStyle(SettingsButtonStyle(cornerRadius: 999))
        .animation(MotionPolicy.animation(SettingsMotion.status), value: title)
        .focusEffectDisabled(!SettingsTheme.showsFocusRing)
    }

    private func exportDiagnosticsJSON(_ json: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "glance-diag-\(fmt.string(from: Date())).json"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            try? json.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

/// 借 background 钩子摸到 SwiftUI `ScrollView` 底下的 NSScrollView,关掉竖向橡皮筋。
/// 为什么要摸(2026-09-19,用户录屏自诊):设置窗滚动到顶的回弹"一卡一卡的" —— 帧账
/// (FrameProbe)证明滚动期主线程很闲,磕绊出在系统弹性动画的节奏本身,SwiftUI 又
/// 不给关它的开关;`verticalScrollElasticity = .disallowed` 后惯性到顶顺滑减速停住。
/// 只动竖向(本页没有横向滚动),不动其它 App 的任何滚动行为
private struct ScrollElasticityHook: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { HookView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class HookView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            var p: NSView? = superview
            while let v = p {
                if let sv = v as? NSScrollView {
                    sv.verticalScrollElasticity = .none
                    return
                }
                p = v.superview
            }
        }
    }
}

// MARK: - 未启动环名单(白/黑名单,2026-09-19)

/// 名单编辑器:白/黑共用一套骨架,只有文案与存取 key 不同。
/// 条目行内 − 删除;「添加 App…」弹选择器。**两名单互斥由选择器保证** ——
/// 已在对方名单的 App 根本不出现(用户裁定,spec note 6),冲突从根上不发生。
private struct LaunchListEditor: View {
    enum Kind: String, Identifiable {
        case whitelist, blacklist
        /// 切换器黑名单(2026-10-28):管的是**运行中**的 App 进不进切换器,
        /// 与上面两个(未启动环)互相独立 —— 不参与互斥,选择器只排除它自己 ✓
        case ringBlacklist
        /// 多指手势黑名单：前景命中这些 App 时忽略三指/四指点按（独立名单，不与未启动环互斥）
        case gestureBlacklist
        var id: String { rawValue }
        var title: String {
            switch self {
            case .whitelist: "白名单"
            case .blacklist, .ringBlacklist: "黑名单"
            case .gestureBlacklist: "禁用手势的应用"
            }
        }
        var desc: String {
            switch self {
            case .whitelist: "这些 App 不在 Dock 常驻也会进未启动环。"
            case .blacklist: "这些 App 即使 Dock 常驻也不进未启动环。"
            case .ringBlacklist: "在运行的 App 只要在这里,即使有窗也不进切换器。"
            case .gestureBlacklist: "这些 App 在前台时忽略三指/四指点按与上下滑手势，避免与画布、游戏或远程桌面手势冲突。"
            }
        }
        var defaultsKey: String {
            switch self {
            case .whitelist: "launch.whitelist"
            case .blacklist: "launch.blacklist"
            case .ringBlacklist: Keys.ringBlacklist
            case .gestureBlacklist: Keys.pointerGestureBlacklist
            }
        }
        /// 对方名单的 key:选择器的排除集 = 两名单并集。
        /// `ringBlacklist` / `gestureBlacklist` 没有对方(与未启动环两名单独立)⇒ 给自己 = 排除集就是它自己 ✓
        var otherKey: String {
            switch self {
            case .whitelist: "launch.blacklist"
            case .blacklist: "launch.whitelist"
            case .ringBlacklist: Keys.ringBlacklist
            case .gestureBlacklist: Keys.pointerGestureBlacklist
            }
        }
    }

    let kind: Kind
    @State private var ids: [String] = []
    @State private var showingPicker = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                TrafficLightClose { dismiss() }
                Spacer()
            }
            .padding(.leading, 16)
            .padding(.top, 12)
            Text(kind.title)
                .font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 6)
            Text(kind.desc)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 4)
            // ★ 空态 ↔ 列表:柔和淡入淡出 —— 用一个**容器 + `contentSwap` 动画**(参数驱动),
            //   不用 `.transition(...)`(本机 reduceMotion=1 会把显式过渡直接吞掉 ✓)
            VStack(alignment: .leading, spacing: 0) {
                if ids.isEmpty {
                    Text("还没有 App。点下面「添加 App…」挑一个。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                        .padding(.top, 16)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(ids, id: \.self) { id in
                                listRow(id)
                            }
                        }
                        .padding(.horizontal, 24)
                    }
                    .padding(.top, 10)
                }
            }
            .animation(MotionPolicy.animation(SettingsMotion.contentSwap), value: ids.isEmpty)
            HStack {
                Button {
                    showingPicker = true
                } label: {
                    Text("添加 App…")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(SettingsButtonStyle(cornerRadius: 6))
                // 蓝框 = 系统焦点环(2026-09-19 用户:「不要这个蓝框」);这一页的按钮都不吃焦点
                .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                Spacer()
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .frame(width: 440, height: 380, alignment: .topLeading)
        .focusEffectDisabled(!SettingsTheme.showsFocusRing)   // ★ sheet 根   // 内容从左上起,不再垂直居中悬着
        .onAppear { ids = UserDefaults.standard.stringArray(forKey: kind.defaultsKey) ?? [] }
        .sheet(isPresented: $showingPicker) {
            AppPicker(exclude: Self.combinedIDs(except: kind),
                      includeLaunchLists: kind == .whitelist || kind == .blacklist) { id in
                ids.append(id)
                save()
            }
        }
    }

    private func listRow(_ id: String) -> some View {
        let app = DockAppsProvider.resolvedApp(id)
        return HStack(spacing: 10) {
            Image(nsImage: app.icon)
                .resizable()
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name)
                    .font(.system(size: 12.5))
                Text(app.path)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button {
                ids.removeAll { $0 == id }
                save()
            } label: {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.secondary)
            }
            // 行内小按钮:缩放幅度比胶囊小一档,悬停淡色照旧(统一手感的入口就这一处)
            .buttonStyle(SettingsButtonStyle(scale: 0.92, cornerRadius: 999))
            .focusEffectDisabled(!SettingsTheme.showsFocusRing)
            .help("从名单移除")
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    private func save() {
        // 兜底去重(保持顺序):历史版本允许过重复添加,别让旧数据一直躺着 ✓
        var seen = Set<String>()
        let deduped = ids.filter { seen.insert($0).inserted }
        ids = deduped
        DockAppsProvider.setList(deduped, forKey: kind.defaultsKey)
    }

    /// 两名单并集(去掉自己这边的)—— 选择器的排除集,互斥的实现点
    static func combinedIDs(except kind: Kind) -> Set<String> {
        var all = Set(UserDefaults.standard.stringArray(forKey: kind.otherKey) ?? [])
        all.formUnion(UserDefaults.standard.stringArray(forKey: kind.defaultsKey) ?? [])
        return all
    }
}

/// 应用选择器:扫 /Applications 与 /System/Applications(两级深),图标 + 名称 + 搜索。
/// 已在任一名单里的 App 不出现(互斥);本 App 自己也不出现(把自己加进未启动环没有意义)。
private struct AppPicker: View {
    let exclude: Set<String>
    /// 未启动环两名单沿用"互斥"语义:选择器还要**现读** Dock 白/黑名单(2026-10-28 e8ffb7b);
    /// 切换器黑名单与它们独立 ⇒ 不并,否则"已在未启动黑名单的 App 加不进切换器黑名单" ✗
    var includeLaunchLists: Bool = true
    let onAdd: (String) -> Void
    @State private var query = ""
    @State private var apps: [DockAppsProvider.InstalledApp] = []
    @State private var isLoading = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // 左上角关闭钮 = 公共红绿灯单灯(与窗口红绿灯同一套语言)
                TrafficLightClose { dismiss() }
                Spacer()
            }
            .padding(.leading, 16)
            .padding(.top, 12)
            Text("添加 App")
                .font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 6)
            TextField("搜索", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 24)
                .padding(.top, 10)
                // 搜索收窄到**唯一**一个 App 时,回车直接收录(2026-09-19 用户要求)
                .onSubmit {
                    if filtered.count == 1 {
                        onAdd(filtered[0].id)
                        dismiss()
                    }
                }
            ScrollView {
                LazyVStack(spacing: 0) {
                    if isLoading {
                        Text("正在扫描已安装 App…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 16)
                    } else {
                        ForEach(filtered) { app in
                            row(app)
                        }
                        if filtered.isEmpty {
                            Text("没有匹配的 App")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 16)
                        }
                    }
                }
                .padding(.horizontal, 24)
                // ★ 加载态 ↔ 列表:参数驱动淡入淡出。挂在 LazyVStack 上而不是再包一层容器 ——
                //   多包一个 VStack 会让 LazyVStack 失去惰性(整盘 App 一次性建行 ✗)
                .animation(MotionPolicy.animation(SettingsMotion.contentSwap), value: isLoading)
            }
            .padding(.top, 10)
            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(SettingsButtonStyle(cornerRadius: 6))
                    .keyboardShortcut(.defaultAction)
                    .focusEffectDisabled(!SettingsTheme.showsFocusRing)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .frame(width: 440, height: 420)
        .focusEffectDisabled(!SettingsTheme.showsFocusRing)   // ★ sheet 根
        .task {
            let scanned = await Task.detached(priority: .userInitiated) {
                DockAppsProvider.scanInstalledApps()
            }.value
            apps = scanned
            isLoading = false
        }
    }

    /// ★★ 2026-10-28(用户:「我添加进白名单了, 但是搜索的时候还能搜到, 已经存在了,
    ///   不应该允许重复添加」):`exclude` 这个参数**从写下去那天起就没有被用过** ✗
    ///   (声明在、传进来在、`filtered` 里没读它 ⇒ 已在名单里的 App 照样出现在搜索结果里 ✓)
    ///   ⇒ 过滤里把它并上,并且**现读**两个名单(列表可能在 sheet 打开后被改过)✓
    private var taken: Set<String> {
        guard includeLaunchLists else { return exclude }
        return exclude
            .union(DockAppsProvider.whitelist)
            .union(DockAppsProvider.blacklist)
    }

    private var filtered: [DockAppsProvider.InstalledApp] {
        apps.filter {
            !taken.contains($0.id)
                && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query))
        }
    }

    private func row(_ app: DockAppsProvider.InstalledApp) -> some View {
        Button {
            onAdd(app.id)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                Image(nsImage: app.icon)
                    .resizable()
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(app.name)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary)
                    Text(app.path)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        // 列表行:行宽整条可点 ⇒ 按压缩得更轻(0.99),圆角 6
        .buttonStyle(SettingsButtonStyle(scale: 0.99, cornerRadius: 6))
    }
}

/// 快捷键页:录制式改键(Q8 冻结)。按一下胶囊进录制态,下一次"修饰键+普通键"
/// 即写入;Esc 取消。只允许 ⌥/⌘/⌃ 当修饰键 —— ⇧ 永久留给反向导航。
struct ShortcutPane: View {
    @AppStorage(Keys.panelSlideFromLastApp) private var slideFromLastApp = KeyDefaults.slideFromLastApp
    /// 接管系统 ⌘`(opt-in,默认关 ⇒ 关着时一个字都不变 ✓)
    @AppStorage(Keys.triggerTakeoverGraveCyclesWindows) private var graveTakeover = KeyDefaults.takeoverGraveCyclesWindows

    @State private var config = TriggerConfig.load()
    @State private var recording = false
    @State private var monitor: Any?
    /// **跨屏送窗**的快捷键(脱面板 ✓ ADR-0016):默认 ⌘⇧M,可在这里重录 ✓
    @State private var moveConfig = TriggerConfig.loadMoveWindow()
    /// **整组跨屏送窗**的快捷键（脱面板把当前前台 App 在本屏的全部可见窗口送往下一块屏；默认 ⌘⌥⇧M，可重录）
    @State private var moveAllConfig = TriggerConfig.loadMoveAppWindows()
    /// 送窗后的撑满门槛(2026-09-25 用户裁定:「做成配置的, 放设置面板里, 让用户自己选择」):
    /// 窗口面积占**当前屏可见区** > 这个百分数 ⇒ 过去后撑满;否则保持原尺寸(按相对位置落)✓
    @AppStorage(Keys.panelMoveFillMinRatio) private var moveFillMinRatio = KeyDefaults.moveFillMinRatio
    @State private var recordingMove = false
    @State private var moveMonitor: Any?
    @State private var recordingMoveAll = false
    @State private var moveAllMonitor: Any?
    @State private var stageToggleConfig = TriggerConfig.loadStageToggle()
    @State private var stageUndoClearConfig = TriggerConfig.loadStageUndoClear()
    @State private var recordingStageToggle = false
    @State private var stageToggleMonitor: Any?
    @State private var recordingStageUndoClear = false
    @State private var stageUndoClearMonitor: Any?
    /// 唤起落点:true(默认,macOS 原生)= 直接切一次(上一个 App);false = 只定位到当前 App
    @AppStorage(Keys.switchAdvanceOnOpen) private var advanceOnOpen = KeyDefaults.advanceOnOpen
    /// 颜色外观:auto / light / dark(见 AppearancePreference)
    /// ` App 内切换窗口(默认关:它是系统级快捷键,只能用户显式开)
    @AppStorage(Keys.switchGraveCyclesWindows) private var graveCyclesWindows = KeyDefaults.graveCyclesWindows
    /// 双击 ⌥ 把指针送到另一块屏(默认关:macOS 无此功能 ⇒ 按"默认对齐 macOS"的规则是关)。
    /// 触发键曾是 ⌃,2026-09-17 因与 IDEA 快捷键打架改 ⌥;key 随之换名,不做旧值迁移。
    /// 落焦(键盘跟过去)是跳屏的固定语义,不再有子开关(T87 v2 用户裁定)
    @AppStorage(Keys.pointerDoubleOptionJumps) private var doubleOptionJumps = KeyDefaults.doubleOptionJumps
    /// 面板出现期间,滚轮/双指滑动是否换组(默认开:与 Tab 同义)
    @AppStorage(Keys.switchScrollMovesSelection) private var scrollMovesSelection = KeyDefaults.scrollMovesSelection
    /// 换组速度(次/秒)。存**速度**而不是节流间隔:间隔与手感是倒数关系,
    /// 滑杆若线性映射到间隔,两端手感会严重不均(慢端几乎不动)。默认 10 = 原 0.10s。
    @AppStorage(Keys.panelScrollSpeed) private var scrollSpeed: Double = 10

    var body: some View {
        Group {
            SettingsGroup(label: "触发", icon: "bolt", anchor: SettingsView.Page.shortcut.anchor("触发")) {
            SettingsRow(title: "双击 ⌥ 指针跳到另一块屏",
                        desc: "指针落在另一块屏正中间，键盘也跟着过去。") {
                BeamSwitch(isOn: $doubleOptionJumps)
            }
            SettingsRow(title: "滚动切换应用") {
                BeamSwitch(isOn: $scrollMovesSelection)
            }
            SettingsRow(title: "切换速度", hairline: false) {
                HStack(spacing: 10) {
                    // 照抄"App 间距"那一行的形状:裸 Slider(不用 step:)—— 带 step 的滑杆
                    // 会在轨道下方画一排刻度点,而本设计里没有任何刻度语言。
                    Slider(value: $scrollSpeed, in: 3...20)
                        .frame(width: 150)
                        .disabled(!scrollMovesSelection)      // 开关关掉时置灰:主从关系一眼可见
                        .opacity(scrollMovesSelection ? 1 : 0.4)
                        .animation(MotionPolicy.animation(SettingsMotion.status), value: scrollMovesSelection)
                        .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                    Text("\(Int(scrollSpeed)) 次/秒")
                        .font(SettingsFont.rowValue)
                        .foregroundStyle(SettingsTheme.ink2)
                        .monospacedDigit()
                        .frame(width: 62, alignment: .trailing)
                        .opacity(scrollMovesSelection ? 1 : 0.4)
                        .contentTransition(.numericText())
                        // 一个 modifier 同时看两个值(读数 + 主开关):[Int] 天然 Equatable
                        .animation(MotionPolicy.animation(SettingsMotion.status),
                                   value: [Int(scrollSpeed), scrollMovesSelection ? 1 : 0])
                }
            }
                SettingsRow(title: "接管系统 ⌘Tab",
                            desc: "关闭后使用 ⌥Tab,不改动系统设置,退出时还原。") {
                    BeamSwitch(isOn: takeoverBinding)
                }
                // ★ 2026-09-22 用户要求:「能拦截系统的 cmd+`(只在当前屏幕内容的同类型app跳转)」
                //   「开放到设置面板上,我自己调试」⇒ 两个旋钮都摆在这里 ✓
                SettingsRow(title: "接管系统 ⌘`",
                            // 2026-10-23 语义变了(用户:「单独触发的时候,把预览窗口提上来,
                            // 语义还是当前屏幕下的」)⇒ 小字必须写清"现在是什么",别留旧口径 ✗
                            desc: "关闭时交给系统(会在所有屏幕的同 App 窗口间跳)。"
                                + "打开后:⌘` 把预览面板提上来(只看**当前这块屏**),⌘⇧` 反向跳窗口。") {
                    BeamSwitch(isOn: $graveTakeover)
                }
                // ★ 2026-09-22:语义**显式写出**「正向 = 最近两个 App 之间来回」✓
                //   ("轻点不弹面板"那条试过又放弃 ⇒ 文案里不再提它 ✓)
                SettingsRow(title: "唤起即切换",
                            desc: "唤起时直接切到上一个 App —— 正向即「最近两个 App 之间来回」。"
                                + "关闭后停留在当前 App。") {
                    BeamSwitch(isOn: $advanceOnOpen)
                }
                // ★ 2026-09-22 结构整理:它不是"动效",是**唤起落点**(与上一行同一件事)✗
                //   ⇒ 从通用页的"动效"挪到快捷键页的"触发",紧挨"唤起即切换" ✓
                //   ⚠️ 搬运当次把它**嵌进了上一行的尾部控件位** ✗(编译得过,渲染是错的 ——
                //      行会套在另一行里)。这里改回**兄弟行**,并把发丝线交回来(它后面还有「触发键」)✓
                SettingsRow(title: "承接上次选中位置",
                            desc: "关闭后选中标记不再滑动,仅上浮。") {
                    BeamSwitch(isOn: $slideFromLastApp)
                }
                // ★ 2026-09-22 用户裁定:这条做成**快捷键**(不是手势),并放在设置面板里 ✓
                //   默认 **⌘⇧M**("M = move")—— 出厂默认值住在 `TriggerConfig.moveWindowDefault` 一处 ✓
                SettingsRow(title: "移动窗口到另一块屏幕",
                            desc: "平时把台前应用正在用的那扇窗送到另一块屏；在切换器面板中按此键直接送走选中应用的全部可见窗。点击右侧可重新录制。") {
                    Button {
                        recordingMove ? stopRecordingMove() : startRecordingMove()
                    } label: {
                        KeyChip(text: recordingMove ? "按下新组合…" : chip(moveConfig),
                                editable: true, highlighted: recordingMove)
                    }
                    // 录制触发钮:胶囊键帽的自带动效照旧,只补统一的按压/悬停手感
                    .buttonStyle(SettingsButtonStyle(cornerRadius: 6))
                    .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                    .help(recordingMove ? "按 Esc 取消录制" : "点一下开始录制新的快捷键")
                }
                SettingsRow(title: "移动当前应用全部窗口到另一块屏幕",
                            desc: "不用打开面板：一键把台前应用在当前屏的全部可见窗口送到另一块屏（不打扰最小化与全屏窗）。点击右侧可重新录制。") {
                    Button {
                        recordingMoveAll ? stopRecordingMoveAll() : startRecordingMoveAll()
                    } label: {
                        KeyChip(text: recordingMoveAll ? "按下新组合…" : chip(moveAllConfig),
                                editable: true, highlighted: recordingMoveAll)
                    }
                    .buttonStyle(SettingsButtonStyle(cornerRadius: 6))
                    .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                    .help(recordingMoveAll ? "按 Esc 取消录制" : "点一下开始录制新的快捷键")
                }
                // 主从档:上面那行的"送过去之后怎么办"(2026-09-25 用户口径:
                // 「有的窗口不适合全屏…超过 1/2 原显示器占比的才全屏」⇒ 交给用户自己调 ✓)
                SettingsRow(title: "送过去后撑满屏幕",
                            desc: "窗口面积占当前屏幕超过这个比例才撑满;"
                                + "小窗保持原尺寸、落在同样的相对位置。0% = 一律撑满,100% = 一律保持。") {
                    HStack(spacing: 10) {
                        // 与「切换速度」同一形状:裸 Slider(带 step 会画刻度点,本设计无刻度语言 ✓)
                        Slider(value: $moveFillMinRatio, in: 0...100)
                            .frame(width: 150)
                            .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                        Text("\(Int(moveFillMinRatio))%")
                            .font(SettingsFont.rowValue)
                            .foregroundStyle(SettingsTheme.ink2)
                            .monospacedDigit()
                            .frame(width: 40, alignment: .trailing)
                            .contentTransition(.numericText())
                            .animation(MotionPolicy.animation(SettingsMotion.status), value: Int(moveFillMinRatio))
                    }
                }
                SettingsRow(title: "触发键",
                            desc: "点击后按下新的组合键。修饰键支持 ⌥、⌘、⌃、⌘⇧。",
                            hairline: false) {
                    Button {
                        recording ? stopRecording() : startRecording()
                    } label: {
                        KeyChip(text: recording ? "按下新组合…" : chip(config),
                                editable: true, highlighted: recording)
                    }
                    .buttonStyle(SettingsButtonStyle(cornerRadius: 6))
                    .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                    .help(recording ? "按 Esc 取消录制" : "点一下开始录制新的触发键")
                }
            }
            SettingsGroup(label: "自由排窗台", icon: "rectangle.3.group", anchor: SettingsView.Page.shortcut.anchor("自由排窗台")) {
                SettingsRow(title: "打开 / 关闭工作台",
                            desc: "在当前语境屏呼出或收起自由排窗工作台。点击右侧可重新录制。") {
                    HStack(spacing: 8) {
                        if stageToggleConfig != TriggerConfig.defaultStageToggle {
                            Button("重置") {
                                stopRecordingStageToggle()
                                UserDefaults.standard.removeObject(forKey: Keys.stageToggleKeyCode)
                                UserDefaults.standard.removeObject(forKey: Keys.stageToggleModifier)
                                stageToggleConfig = TriggerConfig.loadStageToggle()
                                NotificationCenter.default.post(name: .glanceStageHotkeysDidChange, object: nil)
                            }
                            .buttonStyle(.plain)
                            .font(SettingsFont.rowDesc)
                            .foregroundStyle(SettingsTheme.ink2)
                            .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                            .help("恢复默认 \(chip(TriggerConfig.defaultStageToggle))")
                        }
                        Button {
                            recordingStageToggle ? stopRecordingStageToggle() : startRecordingStageToggle()
                        } label: {
                            KeyChip(text: recordingStageToggle ? "按下新组合…" : chip(stageToggleConfig),
                                    editable: true, highlighted: recordingStageToggle)
                        }
                        .buttonStyle(SettingsButtonStyle(cornerRadius: 6))
                        .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                        .help(recordingStageToggle ? "按 Esc 取消录制" : "点一下开始录制新的快捷键")
                    }
                }
                SettingsRow(title: "撤销「收起其他窗口」",
                            desc: "一键还原排窗时自动最小化的其他窗口；无撤销记录时，还原当前屏最小化窗口。点击右侧可重新录制。") {
                    HStack(spacing: 8) {
                        if stageUndoClearConfig != TriggerConfig.defaultStageUndoClear {
                            Button("重置") {
                                stopRecordingStageUndoClear()
                                UserDefaults.standard.removeObject(forKey: Keys.stageUndoClearKeyCode)
                                UserDefaults.standard.removeObject(forKey: Keys.stageUndoClearModifier)
                                stageUndoClearConfig = TriggerConfig.loadStageUndoClear()
                                NotificationCenter.default.post(name: .glanceStageHotkeysDidChange, object: nil)
                            }
                            .buttonStyle(.plain)
                            .font(SettingsFont.rowDesc)
                            .foregroundStyle(SettingsTheme.ink2)
                            .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                            .help("恢复默认 \(chip(TriggerConfig.defaultStageUndoClear))")
                        }
                        Button {
                            recordingStageUndoClear ? stopRecordingStageUndoClear() : startRecordingStageUndoClear()
                        } label: {
                            KeyChip(text: recordingStageUndoClear ? "按下新组合…" : chip(stageUndoClearConfig),
                                    editable: true, highlighted: recordingStageUndoClear)
                        }
                        .buttonStyle(SettingsButtonStyle(cornerRadius: 6))
                        .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                        .help(recordingStageUndoClear ? "按 Esc 取消录制" : "点一下开始录制新的快捷键")
                    }
                }
                SettingsRow(title: "原生调度中心（逃生口）",
                            desc: "永不拦截，随时直达 macOS 原生多桌面管理。",
                            hairline: false) {
                    KeyCapCluster(spec: "⌥F3 / ⌃↑")
                }
            }
            SettingsGroup(label: "导航", icon: "arrow.left.arrow.right", anchor: SettingsView.Page.shortcut.anchor("导航")) {
                SettingsRow(title: "数字键直达 App", key: "1 – 9",
                            desc: "按数字直接跳到环上第 N 个 App(启动环里选第 N 个未启动 App);⇧+数字选当前 App 的第 N 扇窗。") {
                    BeamSwitch(isOn: digitPicksAppBinding)
                }
                SettingsRow(title: "App 内切换窗口", key: "`", desc: "在同一个 App 的窗口之间移动。") {
                    BeamSwitch(isOn: $graveCyclesWindows)
                }
                SettingsRow(title: "切换 App") { KeyCapCluster(spec: "Tab / ⇧ Tab") }
                SettingsRow(title: "切换窗口", desc: "仅有单个窗口时不响应。") {
                    KeyCapCluster(spec: "← / →")
                }
                SettingsRow(title: "确认 / 放弃", hairline: false) {
                    KeyCapCluster(spec: "松开 " + config.modifierSymbol + " / Esc")
                }
            }
            SettingsGroup(label: "窗口操作", icon: "macwindow.on.rectangle", anchor: SettingsView.Page.shortcut.anchor("窗口操作")) {
                SettingsRow(title: "退出 App / 关窗 / 最小化", desc: "操作完成后面板保持打开；三指唤起需按 ⌘+对应键。") {
                    KeyCapCluster(spec: "⌘Q / ⌘W / ⌘M")
                }
                SettingsRow(title: "全屏 / 隐藏 App", desc: "隐藏后应用仍在列表中,但不再显示窗口预览。") {
                    KeyCapCluster(spec: "⌘F / ⌘H")
                }
                SettingsRow(title: "移动选中 App 全部窗口",
                            desc: "在面板中按此键，将选中应用在本屏的全部可见窗口送往另一块屏。",
                            hairline: false) {
                    KeyCapCluster(spec: chip(moveConfig))
                }
            }
        }
        .onDisappear { stopAllRecordings() }
    }

    /// 触发键胶囊文案:demo 的键位块是"修饰键 + 空格 + 键名",`TriggerConfig.display` 是紧贴写法
    private func chip(_ c: TriggerConfig) -> String {
        c.modifierSymbol + " " + c.keyName
    }

    /// 篡位开关:开 = 触发键写成 ⌘Tab + 显式记下"用户要接管";关 = 清掉键(⇒ ⌥Tab)+ 撤销接管。
    /// **读的是显式 flag**,不是"触发键恰好是 ⌘Tab"——口径见 `TriggerConfig.takeoverEnabled`。
    /// 「数字键直达 App」开关:AppStorage 走默认读取点(与 takeoverBinding 同款写法 ——
    /// 读口在 `Keys.digitPicksApp`(唯一读取点 ✓),写完即生效(触发层每颗键现读 ✓))
    private var digitPicksAppBinding: Binding<Bool> {
        Binding(
            get: { Keys.digitPicksApp },
            set: { on in UserDefaults.standard.set(on, forKey: Keys.switchDigitPicksApp) }
        )
    }

    private var takeoverBinding: Binding<Bool> {
        Binding(
            get: { TriggerConfig.takeoverEnabled },
            set: { on in
                if on {
                    UserDefaults.standard.set(0x30, forKey: Keys.triggerKeyCode)
                    UserDefaults.standard.set("command", forKey: Keys.triggerModifier)
                    TriggerConfig.setTakeover(true)
                } else {
                    UserDefaults.standard.removeObject(forKey: Keys.triggerKeyCode)
                    UserDefaults.standard.removeObject(forKey: Keys.triggerModifier)
                    TriggerConfig.setTakeover(false)
                }
                config = TriggerConfig.load()
                print("[T13] ⌘Tab 篡位: \(on ? "接管(系统热键将被关掉)" : "还原 ⌥Tab(系统热键恢复)")")
            }
        )
    }

    private func startRecording() {
        stopAllRecordings()
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 0x35 { stopRecording(); return nil } // Esc 取消
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard let mod = allowedModifier(in: flags) else { return event } // 没有合法修饰键,继续等
            UserDefaults.standard.set(Int(event.keyCode), forKey: Keys.triggerKeyCode)
            UserDefaults.standard.set(mod, forKey: Keys.triggerModifier)
            // 录到与系统热键重叠的和弦(⌘Tab / ⌘`)→ 显式标记"用户要接管"。
            // 不标的话原生那条会在 Dock/WindowServer 层就吃掉事件,我们注册的 Carbon 热键根本收不到
            // (见 docs/adr/0005);标记之后那个开关会跟着亮起来,用户看得见自己动了什么。
            let recorded = TriggerConfig.load()
            TriggerConfig.setTakeover(NativeHotkeys.overlapsNativeHotkey(recorded))
            config = recorded
            print("[T9] 触发键改为: \(config.display)")
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
    }

    /// 录制**送窗快捷键**(与触发键同一套交互 ✓,只是写到 `moveWindow.*` 两个键上)
    private func startRecordingMove() {
        stopAllRecordings()
        recordingMove = true
        moveMonitor = installMoveKeyRecorder(
            keyCodeKey: Keys.moveWindowKeyCode,
            modifierKey: Keys.moveWindowModifier,
            onCommit: {
                moveConfig = TriggerConfig.loadMoveWindow()
                print("[T33] 送窗快捷键改为: \(moveConfig.display)")
            },
            stop: stopRecordingMove
        )
    }

    private func stopRecordingMove() {
        if let moveMonitor { NSEvent.removeMonitor(moveMonitor) }
        moveMonitor = nil
        recordingMove = false
    }

    /// 录制**整组跨屏送窗快捷键**（写到 `moveAppWindows.*` 两个键上）
    private func startRecordingMoveAll() {
        stopAllRecordings()
        recordingMoveAll = true
        moveAllMonitor = installMoveKeyRecorder(
            keyCodeKey: Keys.moveAppWindowsKeyCode,
            modifierKey: Keys.moveAppWindowsModifier,
            onCommit: {
                moveAllConfig = TriggerConfig.loadMoveAppWindows()
                print("[T33] 整组送窗快捷键改为: \(moveAllConfig.display)")
            },
            stop: stopRecordingMoveAll
        )
    }

    private func stopRecordingMoveAll() {
        if let moveAllMonitor { NSEvent.removeMonitor(moveAllMonitor) }
        moveAllMonitor = nil
        recordingMoveAll = false
    }

    private func startRecordingStageToggle() {
        stopAllRecordings()
        recordingStageToggle = true
        stageToggleMonitor = installMoveKeyRecorder(
            keyCodeKey: Keys.stageToggleKeyCode,
            modifierKey: Keys.stageToggleModifier,
            onCommit: {
                stageToggleConfig = TriggerConfig.loadStageToggle()
                NotificationCenter.default.post(name: .glanceStageHotkeysDidChange, object: nil)
            },
            stop: stopRecordingStageToggle
        )
    }

    private func stopRecordingStageToggle() {
        if let stageToggleMonitor { NSEvent.removeMonitor(stageToggleMonitor) }
        stageToggleMonitor = nil
        recordingStageToggle = false
    }

    private func startRecordingStageUndoClear() {
        stopAllRecordings()
        recordingStageUndoClear = true
        stageUndoClearMonitor = installMoveKeyRecorder(
            keyCodeKey: Keys.stageUndoClearKeyCode,
            modifierKey: Keys.stageUndoClearModifier,
            onCommit: {
                stageUndoClearConfig = TriggerConfig.loadStageUndoClear()
                NotificationCenter.default.post(name: .glanceStageHotkeysDidChange, object: nil)
            },
            stop: stopRecordingStageUndoClear
        )
    }

    private func stopRecordingStageUndoClear() {
        if let stageUndoClearMonitor { NSEvent.removeMonitor(stageUndoClearMonitor) }
        stageUndoClearMonitor = nil
        recordingStageUndoClear = false
    }

    private func stopAllRecordings() {
        stopRecording()
        stopRecordingMove()
        stopRecordingMoveAll()
        stopRecordingStageToggle()
        stopRecordingStageUndoClear()
    }

    /// 共享送窗快捷键录制监听（单窗送窗与整组送窗共用同一套修饰键规则与 Esc 取消语义）
    private func installMoveKeyRecorder(
        keyCodeKey: String,
        modifierKey: String,
        onCommit: @escaping () -> Void,
        stop: @escaping () -> Void
    ) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 0x35 { stop(); return nil }   // Esc 取消
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard let mod = allowedMoveModifier(in: flags) else { return event }  // 没有合法修饰键 ⇒ 继续等
            UserDefaults.standard.set(Int(event.keyCode), forKey: keyCodeKey)
            UserDefaults.standard.set(mod, forKey: modifierKey)
            onCommit()
            stop()
            return nil
        }
    }

    private func allowedModifier(in flags: NSEvent.ModifierFlags) -> String? {
        // ★ 组合修饰键:⌘⇧(送窗的默认档 ✓)—— 必须在单键判断**之前**(否则会被当成 "command" ✗)
        if flags.contains(.command), flags.contains(.shift) { return "commandShift" }
        if flags.contains(.option) { return "option" }
        if flags.contains(.command) { return "command" }
        if flags.contains(.control) { return "control" }
        return nil
    }

    private func allowedMoveModifier(in flags: NSEvent.ModifierFlags) -> String? {
        // 必须按 3 修饰键 -> 2 修饰键 -> 1 修饰键顺序判定，避免多键组合被提前匹配成单键
        let hasCmd = flags.contains(.command)
        let hasOpt = flags.contains(.option)
        let hasCtrl = flags.contains(.control)
        let hasShift = flags.contains(.shift)

        if hasCmd && hasOpt && hasShift { return "commandOptionShift" }
        if hasCmd && hasCtrl && hasShift { return "commandControlShift" }
        if hasCmd && hasShift { return "commandShift" }
        if hasCmd && hasOpt { return "commandOption" }
        if hasCmd && hasCtrl { return "commandControl" }
        if hasCtrl && hasOpt { return "controlOption" }
        if hasCtrl && hasShift { return "controlShift" }
        if hasOpt && hasShift { return "optionShift" }
        if hasOpt { return "option" }
        if hasCmd { return "command" }
        if hasCtrl { return "control" }
        return nil
    }
}

/// ⚠️ 临时量尺宿主(2026-10-15,定位完删 ✗):到底规则三条件数值,一次会话只报一发 ✓
@MainActor
enum SpyProbe {
    static var count = 0
}
