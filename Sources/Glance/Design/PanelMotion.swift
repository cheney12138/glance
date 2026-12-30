import SwiftUI
import AppKit
import GlanceCore

// MARK: - 动效(弹簧,不是过冲 bezier)
//
// 旧版把 demo 的 `cubic-bezier(.22,1.6,.36,1)` 原样抄成 `.timingCurve(0.22, 1.6, 0.36, 1)`:
// ① y>1 的过冲曲线在 SwiftUI 里不可靠(引擎对越界控制点的处理跟 CSS 不是一回事);
// ② 更要命的是**每打断一次就从零速度重起** —— 连按 Tab 横扫面板时,puck 与图标每次都
//    "顿"一下再弹出去,看着就是机械僵硬。弹簧保留当前速度朝新目标续跑,打断即接力。

/// 动效总闸。**这是本项目的头号"看起来没动效"陷阱**:
/// 实测这台开发机的 `com.apple.universalAccess reduceMotion = 1` ——
/// 旧代码把所有动效写成 `.animation(reduceMotion ? nil : 弹簧)`,系统开关一开,
/// 弹簧、puck 滑动、入场**全部静默归零**,观感就是"弹起来但很硬,没有任何曲线"。
///
/// 现在的规矩:
/// 1. 尊重系统偏好,但**不是掐掉动画**——位移类降级成 160ms 的短淡入淡出
///    (Apple 的 reduce-motion 指引就是"别位移,改淡入淡出",而不是"东西凭空跳过去");
/// 2. **默认全效放行**。macOS 的"减弱动态效果"只有系统级开关,没有 per-app 豁免 API ——
///    想"只给这一个 App 放行",唯一的落点就是 App 自己这套开关(默认开)。
///    设置 → 通用 里可以关掉,回到跟随系统的行为;
/// 3. 面板每次出现打一行日志,动效在不在线一眼可见。
enum MotionPolicy {
    /// 覆盖开关:true = 无视系统偏好,始终播放完整动效(默认 true = 本 App 自己放行)。
    /// 用 `object(forKey:)` 而不是 `bool(forKey:)`:后者在"用户从没写过"时返回 false,
    /// 那样默认值就无法是 true。设置面板的 @AppStorage 用同一个 key、同样默认 true,
    /// 两边口径一致。
    static var alwaysAnimate: Bool {
        UserDefaults.standard.object(forKey: Keys.motionAlwaysAnimate) as? Bool ?? KeyDefaults.alwaysAnimate
    }

    static var systemReduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// **从上一个 App 滑过来** —— 额外的一层入场动效,默认**关**。
    ///
    /// 入场分两层,不是二选一(用户口径:"上浮是通用的,从 c 滑动到 a 这个是额外的动效")：
    ///   · **上浮(通用)**:托底 / 选中的那一格 / 整块托盘从原位置下方轻轻浮上来。永远都有,没有开关,
    ///     幅度 = `entryFloatDistance`;
    ///   · **滑过来(额外)**:托底**额外**从"上一局停的那一格"横滑到本局落点 —— 窗口是复用的,
    ///     上一局画出来的那份残影就是它的起点。两局落点相同时它没得滑,自然只剩上浮。
    ///
    /// 默认关:落点差得远时要横穿整条(上一局停第六格、本局落第二格),视觉上很累;
    /// 而且它只存在于**面板刚出现的那一帧**,晚一点看就没了。
    ///
    /// key 换过:`panel.puckRiseFromBottom` 是上一版"上浮/滑 二选一"的开关,语义已经反了,
    /// 特意**不迁移** —— 搬过来会让面板突然开始滑动。旧 key 就此作废。
    static var slideFromLastApp: Bool {
        UserDefaults.standard.object(forKey: Keys.panelSlideFromLastApp) as? Bool ?? KeyDefaults.slideFromLastApp
    }

    /// **通用的上浮幅度** —— 入场每次都有这一层(见 `slideFromLastApp` 的两层说明)。
    ///
    /// 幅度史:1.4 × icon(≈123pt,整块从板子底下钻出来)→ 0.4 × icon(≈35pt)
    /// → **`iconLift`(≈17pt @1.2)**:与图标选中时的上浮同量级,读作"轻轻浮上来"而不是"弹出来"
    /// (用户实评:"有点过犹不及了,改成他们俩直接从原位置开始上浮")。
    ///
    /// ⚠️ 它**故意不引用 `iconLift`**:两者曾经共用同一个值,于是"克制选中上浮"那一刀
    /// 会连带把入场上浮也砍掉 43% —— 那是两个不同的动作(一个是入场,一个是选中态),
    /// 手感要求也不同(本文件开头那条已经说过:入场比跟手快一档)。各自独立取数。
    static var entryFloatDistance: CGFloat { PanelMetrics.scaled(14) }

    /// 是否处于"降级动效"模式
    static var reduced: Bool { !alwaysAnimate && systemReduced }

    /// (2026-11-14 删)这里曾有"唤起静音期 summonQuiet"(2026-09-20 立的:唤起后 ~0.45s 内
    /// animation() 返回 nil)。它是**死开关**:全仓从无写入者,静音期从未真正生效过 ——
    /// 审查定性"声明了闸却没装",留着只会误导后来人以为唤起有静音保护 ✗。
    /// 唤起那一拍的卡顿由 showPanel 的"先画后上屏 + listSettling + contentSwapUntil"管,
    /// 不需要一个没人打开过的全局开关。

    /// **框架自己那套降级,我们覆盖不了**(2026-10-08 消元结论,值得记牢)。
    ///
    /// 用户实报:「Glance 里已打开**强制完整动效**,但换环的翻牌只在系统动效开着时才演,
    ///   把系统动效关掉就只剩环变形了」⇒ 设置只生效了一部分 ✗
    /// 消元:全仓读系统 reduce-motion 的只有本文件(`systemReduced`),而当时它是**放行**的
    ///   (alwaysAnimate=1 ⇒ `reduced`=false ⇒ `animation()` 给的是完整 easeInOut ✓)
    ///   ⇒ 丢的那一半**不归我们的代码管** ✓ —— 它在框架里:SwiftUI 遇到系统「减弱动态效果」
    ///   会自己把**过渡(transition)**降级成淡入淡出(Apple 的指引正是"别位移,改淡");
    ///   而**参数动画**(`.animation(_, value:)` / `withAnimation` 改一个数)不受影响 ✓
    ///   —— 证据就在用户同一句话里:同一次 `withAnimation` 里,环变形(参数 ✓)还在演,
    ///      翻牌(`.transition` ✗)没了 ✓✓
    /// 试着"把决定写回环境值" ⇒ **编译不过**:`\.accessibilityReduceMotion` 是**只读**的
    ///   (`KeyPath` 不是 `WritableKeyPath`)⇒ 框架这一层没有 API 能覆盖 ✗
    /// ⇒ 结论:**凡是"设置必须管得住"的动效,不许用 `.transition`,要写成参数驱动的** ✓
    ///   (PuckView 的托底早就是这么做的那一套 ✓ 见那里"参数归零"的注释)

    /// 取动效:正常给弹簧;降级给一记短淡出(不位移、也不硬跳)
    static func animation(_ full: Animation, reduced reducedDuration: Double = 0.16) -> Animation? {
        return reduced ? .easeOut(duration: reducedDuration) : full
    }

    /// **入口专用**动效:不受"唤起静音期"压制(轻弹本身就是"唤起这个动作"的表情 ✓),
    /// 但仍尊重系统减弱动态效果(降级 ⇒ 不弹 ✓)
    static func entrance(_ full: Animation) -> Animation? { reduced ? nil : full }

    static var describe: String {
        if alwaysAnimate {
            return systemReduced ? "完整动效(本 App 已放行;系统「减弱动态效果」开着)" : "完整动效"
        }
        return "降级为淡入淡出 —— 系统「减弱动态效果」开着,可在设置里放行本 App"
    }
}

enum PanelMotion {
    /// 开局落位的上膛延迟:跨过 SwiftUI 的首次提交,之后才上膛
    static let entryDelay: Double = 0.06
    /// 图标选中(demo .app-icon 的 .32s):response 越小越"脆",dampingFraction 越小回弹越明显
    /// ⚡ 2026-09-17 提速(用户口径:「选中即切换…有一个上浮动画, 速度加快」→ 澄清:是**想让它更快**):
    /// 0.32/0.55 → **0.22/0.60**。指哪一格,那一格的上浮与托底都更快到位。
    /// ⚠️ 它必须与下面的 `slide` **同一档速度**:托底与选中的图标是同一次 withAnimation 的两个面,
    /// 只调一个就会出现"图标先到、托底后到"(README 的动效口径:两者永远同步)。
    /// puck 滑移(demo .puck 的 .38s):阻尼比图标大一点,托底不抖
    /// 与 `select` 同步提速:0.38/0.62 → **0.26/0.66**(见上面 select 的注释,两者必须同一档)
    /// **入场动效**(上浮 / 承接上一格;唯一的使用点是 `PanelController` 把 `contentEntryRise` 归零那一发)。
    /// 比 `slide` 快一档 —— 它是"入场",不是"跟手",不该让人等。会话内的横滑仍用 `slide`。
    ///
    /// 速度史:0.38(与 slide 同) → 0.28("上滑的速度稍微快一点") → 0.20(2026-09-15,幅度收成 17pt 之后,
    /// "这个上浮有点慢了") → **0.16**(2026-09-16 用户:「唤起面板 app 上浮的速度太慢了,加快一点」;
    /// 同轮裁定**入口槽的滑入与它同速** —— 同一根弹簧,两处不会各走各的,见 PanelView.entrySlot)。
    /// 再要动就一次动一个数:`response` 越小越快、`dampingFraction` 越小回弹越明显。
    /// ⚡ 2026-09-17 再提速(用户口径:「cmd tab 唤起的时候, 默认选中第二个, 然后它会有个上浮,
    /// 这个速度加快」):0.16 → **0.11**。
    /// 速度史:0.38(与 slide 同) → 0.28(「上滑的速度稍微快一点」) → 0.20(幅度收成 17pt 之后)
    ///        → 0.16 → **0.11**(2026-09-17)
    // ⚡️ 2026-09-17 极端值试验:用户对 0.16→0.08 的差别**感觉不到** ⇒ 先走到"几乎瞬时",
    // 用来验证"这个旋钮到底管不管那一段"。若极端值也没变化 ⇒ 管的不是它,去查别的层
    // (日志里 `[T6] 入场:…` 那行会说清这一局演了哪几层)。
    /// ★★ 2026-09-22 用户实报后改:入场这一档**必须与 `select` 同档**。
    ///
    /// 病例(用户原话):「app 下面的底部托盘, tab/hover 选中 app 的时候, 它冒头比 app 上浮的要快,
    ///   然后等 app 上浮完成才能遮住它, 不要让它露出来。或者速度变慢。」
    ///   ⇒ 这里原本是 `spring(0.16, 0.62)`(比 `select` 的 0.22 **快一档** ✗)⇒
    ///     托盘/托底 0.16s 就到位了,而图标的"上浮 −iconLift"那一段还在走 0.22s ✗
    ///     ⇒ 中间那几十毫秒里**托盘从图标下面露出来** ✓(而且露一下很像掉帧 ✗)
    /// 口径:**入场曲线与"选中上浮"必须是同一根弹簧** —— 它俩是同一次 `withAnimation` 的两个面,
    ///   本来就该同时到;分成两档就是"各走各的" ✗。要提速/减速就**两个一起动**(见 `select`)✓
    /// ⚡ 2026-09-22 回快(用户实报「app 上来的慢了...」):0.22 → **0.16** ——
    /// 露头那件事**不再靠"同步曲线"解决**了(它解决不了:图标是两根弹簧叠加、托盘只有一根 ✗),
    /// 改由**托盘比图标晚到 0.06s** + **托盘顶部裁剪**这两条结构性措施兜住 ✓
    /// ⇒ 曲线回归"快"这一档,手感照用户原来的口径 ✓
    // ⚡ 2026-09-22 用户问:「app 上浮动画帧率不够流畅, 有没有参数可调」⇒ 做成**可试档位** ✓
    //
    // ★ 先把"这个动画到底是谁"说清(读代码 + 日志核对):
    //   · **入场"上浮"那一段其实早就整段取消了** —— `PanelController` 把 `contentEntryRise` 的
    //     起点给成 **0**,所以 `withAnimation(...) { contentEntryRise = 0 }` 是 **0→0 的空转** ✗
    //     (见那里的注释:"今晚从 0.16 → 0.11 → 0.08 → 0.03 一路提速都收不到'够快',
    //      答案是这段动画根本不该有" ✓)
    //   · 于是唤起时**看得见**的动效只有两根弹簧:
    //       ① **选中的那一格图标**上浮 −`iconLift`  ← `select`
    //       ② **托底(puck)** 滑到落点              ← `slide`
    //     ⇒ 它们**必须同一档**(同一次 `withAnimation` 的两个面 ✓ 本仓反复强调 ✓)
    //
    // ★ 是不是掉帧?日志里入场那一刻的帧账:`[帧] 面板8App 共 26–36 帧 | P50 16.7ms · P95 17.3ms
    //   | 长帧 0(0%)` ⇒ **没有掉帧** ✓。读作"不流畅"的两个真实原因:
    //   ① 它跑在 **60Hz** 外接屏(T27p)上 ⇒ 16.7ms 一步,天然比内建 120Hz 粗 ✗
    //   ② 这两根弹簧都很短(0.22s / 0.26s ≈ 13–16 帧)⇒ 位移又快又少帧,像"跳"到位的 ✓
    //   ③ 唤起时**首帧**偶尔很晚(实测 141 次:中位 10.2ms,尾部 43–110ms ✗)⇒ 弹簧的头几步被推迟 ✓
    //
    // ⇒ 档位(改完**不用重启**:`MotionPolicy` 是在"用动画的那一刻"读的 ✓):
    //      defaults write com.cheney12138.macswitcher debug.entranceMotion -string smooth
    //      试完想回默认:defaults delete com.cheney12138.macswitcher debug.entranceMotion
    static var select: Animation { gears.select }
    static var slide: Animation { gears.slide }
    static var entrance: Animation { gears.entrance }
    static var selectSpring: (response: Double, dampingFraction: Double) {
        let g = gears
        return (g.selectResponse, g.selectDamping)
    }
    static var slideSpring: (response: Double, dampingFraction: Double) {
        let g = gears
        return (g.slideResponse, g.slideDamping)
    }
    static var fluidMorphAnimation: Animation? {
        MotionPolicy.reduced ? nil : slide
    }

    struct Gear {
        let select: Animation
        let slide: Animation
        let entrance: Animation
        let selectResponse: Double
        let selectDamping: Double
        let slideResponse: Double
        let slideDamping: Double
    }

    /// 档位表。名字会进 `[T6] 入场:…(弹簧档 xxx)` ✓(不然试完分不清刚才那个是哪个 ✗)
    /// ⚠️ 一个档位里三根弹簧**一起动** —— 只调一根就会出现"图标先到、托底后到"✗
    static var gears: Gear {
        switch entranceGearName {
        case "smooth":   // 帧数更多、不回弹:最接近"流畅"的治法 ✓
            return Gear(select: .spring(response: 0.34, dampingFraction: 0.90),
                        slide: .spring(response: 0.38, dampingFraction: 0.92),
                        entrance: .spring(response: 0.28, dampingFraction: 0.90),
                        selectResponse: 0.34,
                        selectDamping: 0.90,
                        slideResponse: 0.38,
                        slideDamping: 0.92)
        case "slow":     // 试上限(明显慢,用来确认"慢一点是不是就顺了")
            return Gear(select: .spring(response: 0.48, dampingFraction: 0.92),
                        slide: .spring(response: 0.52, dampingFraction: 0.94),
                        entrance: .spring(response: 0.40, dampingFraction: 0.92),
                        selectResponse: 0.48,
                        selectDamping: 0.92,
                        slideResponse: 0.52,
                        slideDamping: 0.94)
        case "lab":      // 2026-10-16 用户 UX Lab(glance-ux-lab.html)带来的手感 ✓:
                         //   顺滑缓出 + 轻微过冲(cubic-bezier .3,.9,.35,1.18 ✓)
                         //   对照现状 fast(阻尼 0.60)弹跳感明显 ✗;lab ≈ 阻尼 0.88 的顺滑 ✓
                         //   入场档保留现状(那个另有定案 ✗ 不跟这次手感走 ✓)
            return Gear(select: .timingCurve(0.3, 0.9, 0.35, 1.18, duration: 0.22),
                        slide: .timingCurve(0.32, 0.9, 0.34, 1.10, duration: 0.26),
                        entrance: .spring(response: 0.16, dampingFraction: 0.62),
                        selectResponse: 0.22,
                        selectDamping: 1.0,
                        slideResponse: 0.26,
                        slideDamping: 1.0)
        case "snappy":   // 试下限(更快更弹:用来确认"是不是快到看不清")
            return Gear(select: .spring(response: 0.14, dampingFraction: 0.50),
                        slide: .spring(response: 0.16, dampingFraction: 0.55),
                        entrance: .spring(response: 0.10, dampingFraction: 0.50),
                        selectResponse: 0.14,
                        selectDamping: 0.50,
                        slideResponse: 0.16,
                        slideDamping: 0.55)
        default:         // fast = **现状**(没设置过这个键的人,一个字都不变 ✓)
            // ⚡ 2026-10-18 用户:「上浮有过充」—— 弹簧阻尼 <1 必回弹一次 ⇒ 收 1.0(临界):
            //   到位即停不回弹;保留弹簧形态(打断接力不顿 ✓)
            return Gear(select: .spring(response: 0.22, dampingFraction: 1.0),
                        slide: .spring(response: 0.26, dampingFraction: 1.0),
                        entrance: .spring(response: 0.16, dampingFraction: 0.62),
                        selectResponse: 0.22,
                        selectDamping: 1.0,
                        slideResponse: 0.26,
                        slideDamping: 1.0)
        }
    }

    /// 当前档位名(未设置/写错 ⇒ `fast` = 现状 ✓)
    static var entranceGearName: String {
        let raw = UserDefaults.standard.string(forKey: Keys.debugEntranceMotion) ?? "fast"
        return ["fast", "smooth", "slow", "snappy"].contains(raw) ? raw : "fast"
    }

    /// 缩略图选中(demo .win-thumb 的 .18s ease):demo 无过冲,阻尼给到 .9
    static let thumb = Animation.spring(response: 0.20, dampingFraction: 0.9)

    // ⚠️ 这里**故意没有** "托盘卡片专用动画" 这一条(2026-10-19):
    //   用户口径是「窗口切换和 app 选中切换对比,速率不匹配」⇒ 正解不是给卡片单独调时长,
    //   而是**共用环里那条选中弹簧**(`PanelMotion.select`,卡片侧经
    //   `controller.selectionAnimation(PanelMotion.select)` 传下去)✓
    //   曾经写过一条 `trayCard = .easeOut(0.18)`:数值对得上,但**源不同** ⇒ 改档位时又会分家 ✗

    /// **入场渐入**(2026-10-08 定版):整块(含玻璃那个 NSView,同一合成层)从淡到实 ✓
    ///
    /// 用户口径:「要 fade 吧, 看起来是一个**渐入**的效果。**没有任何的弹动**呢,
    ///   比之前的两段弹簧要好」+ 追问「还是说, fade 是实现的有 bug, 误打误撞?」
    /// ⇒ **不是 bug**:放慢到 6s 连拍 20 张:玻璃本体 0.168→0.231、图标带 0.252→0.444、
    ///   整块均值 0.217→0.348 —— 三条**单调、平滑、且同步** ✓
    ///   (假渐入的典型症状是"玻璃先到、内容后到" ✗,那样两条曲线会分家 ✓)
    ///
    /// 为什么它比"整块横向收"更适合这个工具(讨论留下的硬理由):
    ///   · 动几何那几档(横向 1.04→1.00,还试过带回弹)在这 100 多毫秒里
    ///     **画面与命中区不一致** ✗ —— 命中判据用落定尺寸,画面却被拉伸 ⇒
    ///     9 个 App 那局最外侧那颗被推离 **≈22pt**(格距才 68pt);带回弹还要走两遍 ✗
    ///   · 渐入**不动几何** ⇒ 从第一帧起"看到的就是点得到的" ✓
    ///
    /// 时长 = `debug.summonPopMs`(默认 **120** ✓);设置里的总开关仍是 `panel.summonPop`(键名不改 ✓)
    static var summonFade: Animation {
        .easeOut(duration: max(0.05, Double(DebugFlags.summonPopMs) / 1000))
    }

    // MARK: - 关窗即时动效(⌘W / 红绿灯关窗,与 ⌘Q 退场彻底区分)

    /// 动效 A:GPU 预览卡向底部选中图标吸回(Tuck-in)
    static let closeTuckDuration: Double = 0.28
    static let closeTuckReducedDuration: Double = 0.12
    static let closeTuckCleanupDelay: Double = 0.34
    static let closeTuckScale: CGFloat = 0.24
    static let closeTuckTiltDegrees: CGFloat = 16
    static let closeTuckExtraDropY: CGFloat = 46

    /// 动效 B:底部图标原地全彩弹性压扁-回弹承接(Squash & Stretch)
    static let closeBounceDelay: Double = 0.10
    static let closeBounceDownDuration: Double = 0.085
    static let closeBounceOffsetY: CGFloat = 7
    static let closeBounceScaleX: CGFloat = 1.07
    static let closeBounceScaleY: CGFloat = 0.87
    static let closeBounceReturn = Animation.spring(response: 0.30, dampingFraction: 0.48)

    /// 动效 C:非主环无窗模式下关末窗,清晰二拍 + 向上轻抬 3D 后翻入背面收槽
    static let closeFoldDelay: Double = 0.22
    static let closeFoldSlotSpring = Animation.spring(response: 0.32, dampingFraction: 0.90)
    static let closeFoldFinishDelay: Double = 0.48
    static let closeFoldReducedDuration: Double = 0.12
    static let closeFoldMaxAngle: Double = -105
    static let closeFoldScale: CGFloat = 0.80
    static let closeFoldOffsetY: CGFloat = -14
    static let closeDismissDelay: Double = 0.28

}


// MARK: - 触感(点按反馈)

/// 触感落地:把 `GlanceCore.HapticPolicy` 的口径搬到 AppKit,并负责**去重**与一行日志。
///
/// 时机是刻意的:在**意图被接受的那一刻**发(面板还没画出来就震)。
/// 于是「震了但没出现预期效果」＝ 真有问题 ✓;「没震」＝ 这一下没被接受 ✓。
/// 手感分档与全部手测用例见 `docs/触感用例.md`。
enum Haptics {
    /// 上一次实际发震的单调时钟时刻（`ProcessInfo.processInfo.systemUptime`，不受系统校时回跳影响）。
    private static var lastFiredUptime: TimeInterval?
    /// 悬停极速切格命中 45ms 冷却窗时的尾随落位补震任务；新事件到来自动覆盖，退场/离区立即取消。
    private static var pendingTrailingWork: DispatchWorkItem?
    private static var pendingTrailingGeneration: UInt64 = 0

    static func fire(_ event: HapticEvent, deviceKind: TrackpadKind? = nil, trace: String = "") {
        // ⚠️ 2026-09-20 病例:日志里每一次都发了(63 行),但用户一次震感都没有。
        // 一个嫌疑:ThreeFingerTap 的回调跑在 **CGEvent tap 自己的线程**上,
        // 而 AppKit 的触感在主线程之外调用不可靠(可能被静默丢弃)。
        // ⇒ 统一 hop 到主线程再发。去重与尾随补震也全放在主线程里做,避免竞态。
        if Thread.isMainThread {
            perform(event, deviceKind: deviceKind, trace: trace)
        } else {
            DispatchQueue.main.async { perform(event, deviceKind: deviceKind, trace: trace) }
        }
    }

    /// 面板收起或悬停清空时调用，撤掉尚未触发的尾随补震，杜绝离区后的幽灵震动。
    static func cancelPending() {
        if Thread.isMainThread {
            clearPendingOnMain()
        } else {
            DispatchQueue.main.async { clearPendingOnMain() }
        }
    }

    private static func clearPendingOnMain() {
        pendingTrailingWork?.cancel()
        pendingTrailingWork = nil
        pendingTrailingGeneration &+= 1
    }

    private static func perform(_ event: HapticEvent, deviceKind: TrackpadKind?, trace: String) {
        let resolvedKind = deviceKind ?? TrackpadProfileStore.lastActiveKind
        let pattern = HapticPolicy.pattern(for: event, deviceKind: resolvedKind)
        guard pattern != .none else { return }
        let now = ProcessInfo.processInfo.systemUptime
        switch HapticPolicy.dispatchDecision(now: now, lastFiredAt: lastFiredUptime, for: event) {
        case .drop:
            return
        case .fireNow:
            clearPendingOnMain()
            deliver(event: event, pattern: pattern, now: now, trace: trace)
        case .deferTrailing(let delay):
            clearPendingOnMain()
            let generation = pendingTrailingGeneration
            let work = DispatchWorkItem {
                guard pendingTrailingGeneration == generation else { return }
                pendingTrailingWork = nil
                let freshPattern = HapticPolicy.pattern(for: event, deviceKind: resolvedKind)
                guard freshPattern != .none else { return }
                let trailingTrace = trace.isEmpty ? "尾随补震" : "\(trace)·尾随"
                deliver(
                    event: event,
                    pattern: freshPattern,
                    now: ProcessInfo.processInfo.systemUptime,
                    trace: trailingTrace
                )
            }
            pendingTrailingWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private static func deliver(event: HapticEvent, pattern: HapticPattern, now: TimeInterval, trace: String) {
        lastFiredUptime = now
        func strike(_ p: HapticPattern) {
            let performer = NSHapticFeedbackManager.defaultPerformer
            switch p {
            case .none: break
            case .alignment:  performer.perform(.alignment,  performanceTime: .now)
            case .levelChange: performer.perform(.levelChange, performanceTime: .now)
            case .generic:    performer.perform(.generic,    performanceTime: .now)
            }
        }
        strike(pattern)
        if HapticPolicy.burstCount(for: event) > 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { strike(pattern) }   // 第二发:赶在手指完全离开之前
        }
        glog("[触感] \(label(event)) → \(label(pattern))\(trace.isEmpty ? "" : " · \(trace)")")
    }

    private static func label(_ e: HapticEvent) -> String {
        switch e {
        case .summonThreeFinger: return "三指唤起"
        case .summonFourFinger:  return "四指唤起"
        case .clickAppRow:       return "点按 App"
        case .clickPreviewThumb: return "点按托盘"
        case .ringSwap:          return "换环"
        case .hoverAppRow:       return "hover 格"
        case .hoverPreviewThumb: return "hover 托盘"
        case .gestureRejected:   return "手势不动作"
        }
    }
    private static func label(_ p: HapticPattern) -> String {
        switch p {
        case .none: return "无"
        case .alignment: return "轻(落位)"
        case .levelChange: return "中(换档)"
        case .generic: return "钝(提示)"
        }
    }
}
