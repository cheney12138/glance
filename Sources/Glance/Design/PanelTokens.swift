import SwiftUI
import AppKit
import GlanceCore

/// 面板的度量、色板与阴影阶梯 —— **全系统规格的唯一来源**(`PanelController` 的定位数学与视图同源)。
/// 本文件属于 `Design/` 模块:**不许 import 任何业务模块**(面板、设置、输入管线),只许被它们 import。

// MARK: - 度量

/// 所有几何量 = **基准值 × `scale`**。
///
/// `scale` 来自设置 → 通用 的「面板尺寸」无极 bar(2026-09-14 用户要求:整体尺寸不想只有一档)。
/// 纪律:尺寸只能从这一处出 —— 写死第二份就会与面板定位数学对不上,
/// 会重现 T6 那种 "Update Constraints 布局递归 → FAULT" 崩。
enum PanelMetrics {
    /// 尺寸系数 —— **写死 1.2,不给用户调**(用户拍板 2026-09-14):
    /// "既然可能超限, 就默认 120% 的尺寸, 然后把无极 bar 给下掉, 不允许用户改了,
    ///  macOS 本身也没有开这个口子, 我们不开没问题"。
    /// 曾经有过 0.7…1.5 的无极 bar,实测 120% 才是最舒服的一档,而且可调就必须把
    /// "放不下怎么办"也丢给用户去理解 —— 不如定死一档 + 自动收紧。
    /// (UserDefaults 里的 `panel.scale` 不再读:老值留着无害,哪天要恢复调档直接读回去就行)
    static let fixedScale: CGFloat = 1.2

    static var scale: CGFloat {
        // 屏幕放不下时以放得下为准(sessionCap 由 PanelController 每局算出,见下)
        min(fixedScale, sessionCap)
    }

    /// 本会期的尺寸上限 —— 由 `PanelController` 在 begin 时按"语境屏可视宽 + 本屏 App 数 + 最大窗数"算出。
    ///
    /// 为什么不能让 bar 自己封顶(用户提议锁死 150 以下):面板宽度**取决于本屏 App 数**,
    /// 而 App 数每局都不同,两块屏的宽度也不同(主屏 1920 / 副屏 1728)。固定砍到 140%
    /// 在 15 个 App 时照样溢出,在 5 个 App 时又白牺牲了尺寸。算出来的 cap 两边都照顾。
    /// 默认无穷大 = 不设限(面板不在台上时没有会期,设置页读到的就是用户值)。
    static var sessionCap: CGFloat = .greatestFiniteMagnitude

    /// 基准值 → 实值。所有需要随「面板尺寸」缩放的量都过这一手
    private static func k(_ base: CGFloat) -> CGFloat { base * scale }

    // ══════════════════════════════════════════════════════════════════════════════
    // ★★ 2026-10-13 用户裁定「环和容器**两边自己控制**」——
    //   原话:「卡片本来就可以有自己的比例, 环和卡片都是触发了超限之后, 才开始自适应缩小的」
    //         「动态缩放的应该也只是预览托盘的尺寸… 大了就缩小, 窗口减少了就放大,
    //           变化的始终是容器的宽和高, 你给一个固定的上下边距让它在这个尺寸里自己计算」
    //
    //   病灶(确切到行):`PanelController.applySessionScaleCap` 里的
    //     `cap = min(cap, trayFitScale(…).scale)` ✗
    //   ⇒ 托盘一装不下,就把**整个会期的比例**一起收紧,而那个 `sessionCap` 是长条图标 /
    //     玻璃 / 圆角**全都在用**的 ⇒ **环跟着托盘缩小** ✗
    //   今天为此付了代价:两次「给托盘加空气」都变成了「把环缩小」(用户当场实拍 ✗)。
    //
    //   ⇒ 拆成两把尺子(全仓唯一的两个来源 ✓):
    //     · `scale`     —— 环 / 玻璃 / 长条 / 一切非托盘的量:只由「环自己装不下」决定 ✓
    //     · `trayScale` —— 托盘内容(卡片 / 卡片芯片 / 托盘内边距):只由「托盘自己装不下」决定 ✓
    //   两者都以 `fixedScale(1.2)` 封顶 ⇒ **只有超限才缩** ✓,谁都不许改对方 ✗
    // ══════════════════════════════════════════════════════════════════════════════
    /// 本会期**托盘**的尺寸上限(由 `PanelController.applySessionScaleCap` 按各组算)
    static var trayCap: CGFloat = .greatestFiniteMagnitude
    /// 托盘的**额外放大**(2026-10-27 用户:「只有卡片的时候,尺寸可以放大一倍,因为没有环了嘛」)
    /// 只在 ⌘` 的"只有窗口"那一局里为 2,其余时候为 1 ✓
    /// 它乘在 `trayScale` 上 ⇒ 卡片、芯片、内边距、托盘窗尺寸、快照请求尺寸**全部同源放大** ✓
    /// (上屏仍是 2x retina ⇒ 卡片画面按新尺寸重新取图,不是把低位图拉大 ✓)
    static var trayZoom: CGFloat = 1
    /// 托盘的尺子 —— 与 `scale` 同构,只是上限来源不同
    static var trayScale: CGFloat { min(fixedScale, trayCap) * trayZoom }
    /// 基准值 → 托盘的实值(**托盘专用**,别与 `k` 混用 ✗)
    private static func kT(_ base: CGFloat) -> CGFloat { base * trayScale }
    /// 给别的模块(如 `PanelMotion`)按基准值取一个跟着缩放走的量。
    /// 暴露的是"缩放后的值",不是 `k` 本身 —— 外面不该关心基线与倍率的区别。
    static func scaled(_ base: CGFloat) -> CGFloat { k(base) }

    // § 长条
    /// 图标边长基准 88(2026-09-14 用户实评"窗口太小":78 → 88,长条整体随比例放大)
    static var icon: CGFloat { k(88) }
    /// 选中图标**放大之后**,它的画面与左右邻居画面之间还要留多少净空 —— 这才是"呼吸感"
    /// 真正的设计量,间隙由它倒推,不写死。可在设置 → 通用 里现场调(也随尺寸同比例缩放)。
    static var iconClearance: CGFloat {
        let v = UserDefaults.standard.object(forKey: Keys.panelIconClearance) as? Double
        return k(v.map { CGFloat($0) } ?? 13)
    }
    /// 选中放大后,图标**画面**相对格子单侧溢出的量。
    /// 画面本来就被 `IconProvider.art` 的 fill 补偿铺满格子,所以溢出直接是 icon × 0.14 ÷ 2,
    /// 不需要再乘 fill —— 这一点很容易算错(乘了会把 88 格子的溢出算成 18pt)。
    static var selectionOverflow: CGFloat { icon * (iconScale - 1) / 2 }
    /// 格间间隙 = 净空 + 选中放大吃掉的单侧溢出
    static var iconGap: CGFloat { iconClearance + selectionOverflow }

    /// ★ 一个属性一个源：格距 = 图标 + 间隙。
    /// 改前这个加法在 4 个文件里**手算 12 次**（格宽 / 命中测试 / 悬停索引 / 托底位移 / 行宽）
    /// ⇒ 谁少加一次就是"对不上"，而且这类错误**只在某些位置显形**
    /// （历史上"托底不跟图标对齐"就是这么来的）。改为全仓库只此一处。
    static var pitch: CGFloat { icon + iconGap }
    static var rowPadX: CGFloat { k(26) }
    static var rowPadY: CGFloat { k(22) }
    /// 环 hover 热区内缩(2026-09-19 用户实报「碰到边边就选中」):hover 选中要求
    /// 指针落在格子内缩后的中心区;点按目标仍是整格(见 PanelController.hoverApp)
    static var hoverInsetX: CGFloat { k(12) }
    static var hoverInsetY: CGFloat { k(10) }

    /// ★ 上浮幅度:14 → **8**(2026-09-15,用户实评"选中上浮离边框有点近了",并裁定
    /// "**克制上浮的程度**,不要损失动效的灵动")。
    ///
    /// 为什么不是"加上边距":那一条我试过 —— 上边距要 +24pt 才够,而**没选中的时候**长条就白白
    /// 厚了一圈(用户原话:"加上边距也太丑了,你要考虑没选中的时候啊")。**别为了一个瞬时状态
    /// 去改常态的版式**。
    ///
    /// 幅度与"灵动"是两件事:灵动来自**弹簧曲线**(`PanelMotion.select`,damping .55 的回弹)
    /// 和**放大倍率**(`iconScale` 1.14),不来自位移。所以砍幅度、**曲线一格不动**。
    /// 现在的账(@1.2):上浮 9.6 + 放大外溢 7.4 = 视觉上移 17pt,距上沿 26.4 − 17 = **9.4pt**(原来 2.2)。
    /// 还想再收就动这一条;要更"活"是动 `PanelMotion.select`,不是动这里。
    static var iconLift: CGFloat { k(8) }
    /// 选中放大倍率是**比例**,不随尺寸变(变尺寸不该改变选中态的强烈程度)
    static let iconScale: CGFloat = 1.14
    /// 托底高度 = 图标 + 上下各 11。
    ///
    /// 2026-09-15 用户口径:「优化一下托底,我觉得有点小了,高度稍微的加长一点点」——
    /// `k(16)`(上下各 8)→ **`k(22)`**(上下各 11):base 104 → 110、@1.2 实得 124.8 → **132pt**(+7.2)。
    /// 只动高度、宽度一格未碰(宽度 = `icon`,由格子决定)。
    /// 安全线:长条内容高 = `rowPadY*2 + icon` = 158.4pt @1.2,托底 132pt 仍在里面(上下各余 13.2)。
    /// 托底高度。⚠️ 2026-09-22:我曾把它减半(icon + 22 → icon + 11)去对应"白色滑块只要有一半"，
    /// **动错了对象** ✗ —— 用户实拍回:「没让你动这一块的像素啊」⇒ 原值还原 ✓
    /// (那一句说的是别的东西;要改也必须先问清"是托底的哪一处" ✓)
    static var puckHeight: CGFloat { icon + k(22) }
    // § 指针跟随高光(demo `radial-gradient(220px circle …, transparent 60%)`)
    static var sheenExtent: CGFloat { k(220) } // 结束形状**半径**(不是直径!)
    static let sheenStop: CGFloat = 0.6 // 透明落在 60% → 可见半径 132
    // § 确认涟漪(demo .ripple:140px,scale 4.2,.55s ease-out)
    static var ripple: CGFloat { k(140) }
    static let rippleScale: CGFloat = 4.2
    static let tRipple: Double = 0.55
    // 窗数点(记账法:圆点=1 扇 / 短横=5 扇)
    static var dot: CGFloat { max(k(4), 3) }
    static var dotGap: CGFloat { k(3) }
    /// 窗数记账法的基准尺寸。**裁量全在 `GlanceCore.WindowTally`**(含为什么不用"每窗一粒点"、
    /// 为什么保留 24→25 的进位跳变、以及极端窗数下从尾部摘记号的兜底),这里只给设计 token ——
    /// 调外观只改这几个数。
    static var tally: WindowTally.Metrics {
        WindowTally.Metrics(dot: dot, dashWidth: dot * 2.5, gap: dotGap,
                            minDot: max(k(2.5), 2.5), minGap: k(1.7))
    }
    /// 短横高度。**不参与宽度裁量**(只影响观感),所以留在设计 token 里单独当旋钮。
    ///
    /// 2026-09-15 病例(用户实拍):原值 1.6×宽 / 0.42×高 → 面积 7.7×2.0 ≈ 15pt²,
    /// 而圆点 π·2.4² ≈ 18pt² —— **代表 5 的记号比代表 1 的还轻** ✗,层级是反的。
    /// 改 2.5× / 0.6× → 12.0×2.9 ≈ 35pt²(圆点的 1.9 倍):同一族、但明显更重。
    /// 对照图与另两档候选见 `design/窗数记号实验台.html`(python3 design/tally-lab.py 可重出)。
    static var dashHeight: CGFloat { dot * 0.6 }
    static var dotBottom: CGFloat { k(7) }
    /// 窗数点在选中态要**跟着图标一起抬**多少。
    ///
    /// 2026-09-14 实拍诊断:点是挂在格子底边上的(`dotBottom` 从格底往下 7pt,中心落在 +5),
    /// 而托底下缘在格底 +8 —— 点底距托底底边只剩 **1.2pt**,看着就是"贴着托盘底边";更要命的是
    /// 图标上浮 14pt 之后**点没动**,两者本就固定的"点在图标下缘"关系被扯开,点看起来掉队了
    /// (用户实评:"托盘底部距离显示窗口数量的那两个点几乎是挨着的")。
    ///
    /// 抬的量是 `iconLift − selectionOverflow` 而不是 iconLift 全量:图标放大后**画面下缘本身
    /// 就上移了 selectionOverflow**,点若抬满 14pt 会反过来钻进图标画面里。抬这个差值,
    /// 点与图标画面的间距在选中/未选中两态下都是同一个 dotBottom,关系恒定;
    /// 抬完点底距托底底边 ≈ 8.8pt,不再是贴边。
    static var dotLift: CGFloat { iconLift - selectionOverflow }
    // § 预览托盘
    /// 2026-09-14 用户实评"预览窗口太小":128×64 → 196×122(≈16:10,看得清窗口里写了什么)
    /// T88 起卡宽**随窗比例自适应**:`thumbW` 退役,宽度走 `thumbWidth(aspect:)`
    /// (196 = 122 × 1.61,恰好是旧定尺的等效值 —— 比例正常的横窗宽度几乎不变)
    static var shotH: CGFloat { kT(122) } // 截图区(高度恒定,宽度变) —— 托盘尺子 ✓
    /// 卡宽下/上限(基准 pt,过 k() 前夹):防极端竖条/横幅把一行撑爆或缩成纸条
    static let thumbMinW: CGFloat = 96
    static let thumbMaxW: CGFloat = 264

    /// 卡宽 = 高 × 窗口比例(122 = `shotH` 的基准,同源勿各写各的),夹限后过会期缩放。
    /// 卡片比例与截图比例由此**按构造相等** —— `fill` 不再裁内容,竖窗(微信登录窗那种
    /// 自绘窗)不再塞在横卡里留大灰边(2026-09-17 用户实拍病例)
    /// **卡片尺寸 = min(真实窗口尺寸, 设计上限)** —— 卡片尺寸的唯一来源。
    ///
    /// 用户口径(2026-09-21,连着三张截图讲清楚):
    ///   · IDEA 那种**大**窗口 ⇒ 卡片**钉在上限**("按照 idea 这个大小, 限制死了")✓ 不许跟着变大;
    ///   · Sublime 那种**被缩小过**的窗口 ⇒ 卡片**跟着真窗缩**("这个时候卡片自适应调整为跟真实窗口
    ///     一样的形状, 是 ok 的")✓ —— 形状与真窗一致 ⇒ 渲染 1:1 ⇒ 既不放大也不裁 ✓;
    ///   · **反之(大)就不行** ⇒ 上限永远管着 ✓。
    /// 推论:一行里的卡片可以**大小不一**(用户接受"参差不齐" ⇒ 换来"所见即真窗大小");
    ///       因此托盘的行高、内容高度、命中判定都必须按**每张卡的实际高度**算,不能再当常量 ✗。
    /// 单窗口时把卡宽上限放宽一档(2026-10-25 用户:「现在只有单个窗口了,可以把预览卡片的尺寸
    /// 再稍微放宽一点」)—— 组里只有一张卡时,不必为"并排多张"留余量 ✓
    static let soloWiden: CGFloat = 1.35
    static func thumbSize(real: CGSize, aspect: CGFloat, widen: CGFloat = 1) -> CGSize {
        // 算式在 `GlanceCore.CardSizing`(可单测);这里只负责**喂参数**:
        // 两个帽都是"已经缩过"的(见 CardSizing.size 的注释:帽必须在外面乘 k,
        // 否则会和原来的"先夹限后缩放"差一个 k)
        CardSizing.size(real: real,
                        capWidth: thumbWidth(aspect: aspect) * widen,
                        capHeight: shotH)
    }

    static func thumbWidth(aspect: CGFloat) -> CGFloat {
        kT(CardSizing.capWidth(aspect: aspect, metricBase))
    }

    /// 纯算式要的"基准尺"(未过 `k()`)。`thumbMinW/thumbMaxW` 本来就是基准值。
    /// **必须按需构造**:`shotH` 等随 `scale`/`sessionCap` 变,缓存下来就是另一把尺子。
    static var metricBase: CardMetrics {
        CardMetrics(shotH: shotH, thumbMinW: thumbMinW, thumbMaxW: thumbMaxW,
                    thumbGap: thumbGap, trayPadX: trayPadX,
                    trayPadTop: trayPadTop, trayPadBottom: trayPadBottom, trayRowGap: trayRowGap)
    }
    // § 卡面压色(方案 D:统一底色 + 低透明度截图,`design/卡面实验台.html` 对照图拍板 2026-09-16)
    /// 非选中卡的**截图不透明度**(选中/悬停 = 1,恢复原样)。0.30 = 实验台默认值:
    /// 底色接管卡面,内容只留"结构"可辨(侧栏 / 终端网格 / 标签页)——"认窗"靠结构,
    /// "哪个 App"靠图标层,"哪一扇"靠标题芯片,三者都不受压色影响
    static let thumbWash: Double = 0.30

    /// **换环翻牌的角度上限**(88° = 整条环翻到接近侧立)。
    ///
    /// ★ 2026-10-08 用户裁定:「先做 88° 的」。翻的**单位是整条环**(玻璃 + 图标同属一块牌 ✓),
    ///   不是只翻图标 —— 旧实现把 `.transition` 挂在 iconStrip 上,于是"环先变形到位、然后只翻图标"
    ///   ⇒ 用户实评「翻了个寂寞」✗
    /// 90° 以上就会露背面(要 `backface-visibility` 那套),88° 刚好"侧立到看不见那一帧"：
    ///   **换内容 + 换宽度都放在那一帧** ⇒ 长度差(缩短/拉长)由翻转自己交代 ✓ 且不新建第二块玻璃 ✓
    static let ringFlipLimit: Double = 88

    /// 卡顶**雾檐**的渐变高度。
    /// 案底:2026-09-15 曾一路加到 78(那时渐变是可读性的**主力**,要盖过灯行并留余量);
    /// 2026-09-24 对齐「预览容器整体设计 Demo」收短到 k(26) —— 可读性主力改由红绿灯自己的
    /// 胶囊座承担(`.lights`),这条雾退为兜底:demo 是 30px 单线性渐变,盖过胶囊底边即可。
    /// (案底:这里曾有 `lightsBlur` = 「座」的模糊半径 —— 座随遮罩改静态雾檐整体退役,同日删除 ✓)
    static var lightsFade: CGFloat { k(26) }
    /// 红绿灯胶囊的自然占地:3 粒(11+3×2)×3 + 内边 5×2 ≈ 61pt 宽、~21pt 高(固定 UI 规格,不随卡片缩放)。
    /// **卡比它大不了多少 ⇒ 整组灯 + 雾檐都不画**(2026-09-25 用户实报:窗口缩得比胶囊还小 ⇒
    /// 灯被卡缘裁掉一半,可见性问题 ✗)。放不下时这扇窗本来也点不准三粒灯,关掉走 W 键 ✓
    static let thumbLightsMinW: CGFloat = 80
    static let thumbLightsMinH: CGFloat = 40
    /// 窗口名**芯片**(2026-09-14 用户要求:标题从卡片内挪到**卡片外**下方,做成芯片样式 ——
    /// "显示在预览框里很丑…不影响文字显示,又不跟预览窗耦合,位置相对 app 的每个窗口居中")
    /// ★ 2026-09-25 放大(k18 → k24,用户口径:「IDEA 起很多项目,只能靠芯片名区分,
    ///   尺寸太小反而没法为效率服务」)—— 芯片不是装饰,是**窗口列表** ⇒ 按"可读文本行"给尺寸,
    ///   字号/图标/圆点同步长(见下)。尺寸账走 thumbH 单一来源,面板窗高跟着自动重算 ✓
    static var chipH: CGFloat { kT(24) }
    /// 芯片前面的**选中圆点**(2026-09-14 用户要求:多窗口时"浮动效果不明显",要一眼看出选中的是哪扇窗)。
    /// 颜色选**系统强调色**:与 macOS 的选中语言一致,而且跟随用户在系统设置里挑的强调色。
    /// 未选中时留一颗极淡的灰点**占位** —— 否则圆点出现/消失会让芯片文字左右跳
    /// ★ 2026-09-21 方案 1「身份自带」(用户裁定,见 design/预览托盘-形态对照.html):
    /// 胶囊里带一枚**小 App 图标** ⇒ "这张卡属于谁"写在卡片**自己身上** ✓
    /// 动机:原来靠"位置"抚示归属(卡片在哪个图标下面)⇒ 而位置和行宽绑死 ⇒ 窗口一多必出屏 ✗,
    /// 而且小组居中后跟选中图标毫无几何关系 ✗(用户实拍"错了十万八千里")。
    /// 归到卡片自己身上之后,**位置就自由了** ⇒ 后续可以"永远居中、换 App 不动"✓
    static var chipIcon: CGFloat { kT(15) }
    static var chipDot: CGFloat { kT(6) }
    /// 卡片与芯片之间的缝:两者解耦的分界(芯片不在卡片的环/影/浮起里)
    static var chipGap: CGFloat { kT(6) }
    /// **芯片轨道**(ADR-0017)的三个数(2026-10-25 实验台定稿,直接对照 Swift):
    /// 轨道宽 164 · 一枚芯片的步长 = chipH + railGap = 24 + 6 = 30 · 轨道与卡片的间距 = 14
    static var chipRailWidth: CGFloat { kT(164) }
    static var chipRailGap: CGFloat { kT(6) }
    static var chipRailStep: CGFloat { chipH + chipRailGap }
    static var thumbH: CGFloat { shotH + chipGap + chipH }
    static var thumbGap: CGFloat { kT(14) }
    /// 卡片**换行**后的行间距(与卡间距不同档:行与行之间要能读成两排,不能糊成一片)
    static var trayRowGap: CGFloat { kT(12) }
    /// 托盘最多几行。超过这个数就不换行了 —— 再往下堆就不是"托盘"了,
    /// 那属于病理情况(几十扇窗),此时宁可让尺寸继续缩(见 `PanelController.trayFitScale`)
    static let trayMaxRows = 4    /// 托盘的**上**留白。走了一圈才定:题头行删掉之后,托盘的视觉重心掉到了下面
    /// (上 12 / 下 18),用户实评"重心在顶部,留白跑到下面了" —— 于是**调换**:
    /// 上 20 / 下 12。芯片是贴着卡片的一条注脚,它离卡片近才对;空气留在顶上,整块托盘才"浮"起来
    static var trayPadTop: CGFloat { kT(20) }
    static var trayPadX: CGFloat { kT(22) }
    /// 托盘内容与容器**底**之间那段呼吸（12pt，原值 ✓）
    /// ⚠️ 2026-10-13 我在这里塞过 172pt 想"给托盘的松" —— **错的,已回退** ✗:
    ///   这个数会喂进 `trayFitScale` ⇒ 直接收紧**本局比例** ⇒ **把环也缩小了** ✗
    ///   用户原话:「怎么把环给我缩小了... 动态缩放的应该也只是预览托盘的尺寸」
    ///   ⇒ 环的尺寸不许被托盘牵着走 ✗ —— 正解见 `applySessionScaleCap` 里那条耦合的记账 ✓
    static var trayPadBottom: CGFloat { kT(12) }

    /// ★ 容器(托盘窗)与环之间那**固定的一段空气** —— 用户口径「你给一个固定的上下边距」✓
    ///
    /// 它与 `trayPadBottom` 的区别(这正是 2026-10-13 绕远路的地方 ✗):
    ///   · `trayPadBottom` = 内容自己的内边距 ⇒ 它**参与** `trayFitScale` 的尺寸账 ⇒
    ///     拿它当「空气」会顺带把卡片缩小 ✗;
    ///   · 这一段 = **容器**多出来的尺寸 ⇒ 内容在这块尺寸里**贴底**摆(见 `PreviewPanelView`)⇒
    ///     于是不论一组几行、内容多高,芯片到环的距离**都一样** ✓
    /// ⚠️ 它**不进** `trayFitScale`(否则又变成「加空气 ⇒ 卡片变小」那条错路 ✗)
    /// ⚠️ 2026-10-13 第二版:曾写 `kT(150)` ⇒ **两屏不一样** ✗
    ///   原因有二(用户两张截图):
    ///     ① 它当时挂**托盘的尺子** ⇒ 托盘比例被收紧的那块屏,空气跟着变小 ✗
    ///        (两块屏 cap 不同 ⇒ 同一个数在屏间不等值 ✗)
    ///     ② 空气一大,容器就高 ⇒ 上方空间小的那块屏**触发上边界钳制** ⇒ 托盘被往下压,
    ///        间距反被吃掉 ✗(同一件事在两个屏上朝两个方向偏 ✓)
    ///   ⇒ 定稿:**固定 pt,不随任何尺子**(两屏绝对值相同 ✓) + 收到 52(150 明显太大 ✓)
    static var trayBottomBreath: CGFloat {
        // 出厂默认 20(2026-10-13 用户现场拧:52 太大 ✗ —— 这一段是"内容底边到容器底"的**固定值** ✓)
        // 可现场调:`defaults write com.cheney12138.macswitcher debug.trayBottomBreath -float 8`
        //   ⇒ 下一局生效 ✓(不写这个键 = 用这个默认 ✓;写 0 = 真不要空气 ✓)
        if let v = DebugFlags.trayBottomBreath { return CGFloat(v) }
        return 0    // ★ 用户 2026-10-13 现场定值:0(空气不要,那 33pt 内边距已经够 ✓)
    }

    /// ★★ **卡片芯片到环**的净距 —— 2026-10-13 定稿的**唯一一个旋钮** ✓
    ///
    /// 用户原话:「外接屏这个效果才是正确的, 为什么两边没办法同时改啊」
    /// ⇒ 旧式子拿 `shadowPadPop/shadowPadStrip/seam` 拼出来,而这些量**随比例缩放** ⇒
    ///   两块屏的比例不同 ⇒ 同一个式子算出来不是同一个 pt ✗(这就是“不能同时改”的答案)
    /// ⇒ 改成直接控托盘窗 y 的一个**固定 pt**(与阴影/比例无关 ⇒ 两屏同值 ✓)
    /// 可现场调:`defaults write com.cheney12138.macswitcher debug.trayRingGap -float 70`
    ///   ⇒ 下一局生效 ✓;不写这个键 = 用出厂默认 50 ✓
    static var trayRingGap: CGFloat {
        if let v = DebugFlags.trayRingGap { return CGFloat(max(0, v)) }
        // ★ 2026-10-13 **最终定值 18**（用户：「ok了, 太宽了, 收窄一点. 大概保留一指就行」✓）
        //   口径已校准:`trayRingGap = 0` ⇒ 卡片/芯片**紧贴环的上沿** ✓；这个数 = **眼睛看到的**那段高度 ✓
        //   与“几扇窗 / 几行”完全无关 ✓（两条边 = 卡片/芯片下沿 → 环玻璃上沿）
        // ★ 2026-10-13 **最终默认值 = 4**(用户:「边距就按照当前上屏的, 作为默认值」✓)
        //   口径:trayRingGap = 0 ⇒ 芯片**紧贴环的上沿** ✓;值 = 眼睛看到的那段高度 ✓
        //   与"几扇窗 / 几行"无关 ✓,两块屏同值 ✓
        // 2026-10-14 用户:「把芯片距离环上沿的间距稍微加个 2pt」⇒ 4 → **6** ✓
        // ★ 2026-10-14 **最终定值 15**(用户:「我用了 15 是合适的, 作为默认值吧」✓)
        //   演进:0 → 4(用户定) → 6(+2pt,但要"看得见"得翻倍 ✓) → **15**(现场试出来的 ✓)
        //   口径:trayRingGap = 0 ⇒ 芯片**紧贴环的上沿** ✓;值 = 眼睛看到的**高度** ✓
        //   与"几扇窗 / 几行"无关 ✓,两块屏同值 ✓(本仓库尺子的两个来源之一,见 PanelTokens 头注 ✓)
        return 15
    }
    // 圆角
    static var rPanel: CGFloat { k(34) }
    static var rTray: CGFloat { kT(30) }
    static var rPuck: CGFloat { k(24) }
    /// 卡片圆角:16 → 10(2026-09-24 对齐「预览容器整体设计 Demo」的 13px ——
    /// 按卡高折算 13×122/183 ≈ 8.7,取 10 留一点"窗"感;芯片仍是全圆角,形成"方中带圆" ✓)
    static var rThumb: CGFloat { k(10) }
    /// 发丝不随尺寸缩放:0.5pt 的物理意义就是"一根线",放大成 2pt 就不再是发丝了
    static let hairline: CGFloat = 1
    // 字阶(随卡片一起放大)
    /// 题头(App 名)13pt:2026-09-14 把面板截图丢给一份通用评审后对方**唯一说对的一条** ——
    /// "字体偏大偏黑,像网页弹窗"。原值是 15 基准 ×1.2 = **18pt**,而 macOS 自己的窗口标题是 13;
    /// 现在 13 ×1.2 ≈ 15.6,字重同步从 semibold 降到 medium(见 PreviewPanelView)
    /// 标题字号:12 → 10.5(2026-09-14:"字体缩小一点")→ **12**(2026-09-25:芯片是
    /// 区分 IDEA 多项目的唯一依据,字号要为扫读效率服务 —— 与 macOS 窗口标题 13pt 同量级)
    static var titleSize: CGFloat { kT(12) }   // 芯片文字 —— 托盘尺子 ✓(只托盘在用 ✓)
    /// 标题双保险截断的**第一道**:只做病理保护(标量是字符数,中英混排靠宽度截断兜底)。
    /// 2026-09-14 实评:12 把终端 tab 名 "π - tab-group-search" 斩成 "π - tab-grou…",
    /// 卡片加宽到 196 后提到 28;同时又随尺寸同比例放宽(面板调大 = 一行能装更多字)
    static var titleCharLimit: Int { Int(28 * scale) }
    // 时长:进/退场一律瞬现,这里不再有时长常量(弹簧的 response 见 PanelMotion)
    /// 托盘 ↔ 长条的视觉缝
    static var seam: CGFloat { k(16) }
    /// 玻璃收进语境屏时,与屏边留的安全边(长条与托盘共用)。
    ///
    /// **必须是同一个口径**:`PanelController.applySessionScaleCap` 用它算"本局放得下多大",
    /// `previewFrame` 用它把托盘摆回屏内。两处一旦不同口径,就会出现"算的时候放得下、
    /// 摆的时候出屏" —— 2026-09-14 的托盘出屏(最左那张预览卡被推到屏外)正是这个病的变体:
    /// 算的时候量的是玻璃,摆的时候量的是**窗口**(玻璃 + 两侧透明呼吸区),凭空多出 192pt。
    static let screenMargin: CGFloat = 24

    /// 阴影呼吸区:窗口比玻璃大出来的部分,给阴影留落点。
    /// 必须与 PanelController 的 paddedSize / previewSize 严格一致——两套账不一致会触发
    /// AppKit "Update Constraints" 布局递归直接 FAULT 崩溃(T6 实机现形)。
    ///
    /// 注意它是**透明**的:它越出屏幕什么也看不见,所以"放不放得下"只该拿玻璃去算。呼吸区
    /// 超过自身阴影落点(transparent)之外没有画任何东西,可以随便出屏。
    /// 阴影的 radius 是**定值**(不随面板尺寸缩放),所以垫的量也不用乘 scale,
    /// 只按面板最大档(1.5)留足余量。垫出来的透明边由 ClickThroughHostingView 放行点击
    static let shadowPadStrip: CGFloat = 108
    static let shadowPadPop: CGFloat = 96
    /// 长条最小宽度:单 App 时不至于缩成一枚图标
    static var minStripWidth: CGFloat { k(280) }

    /// T91 表三那枚芯片的**玻璃**尺寸(说话局长条窗口里装的全部内容)。
    /// v2(2026-09-18 用户实评「太大太重」):240×52 是长条量级的配重,套在一句 12pt 的
    /// 话上就是一块板 ⇒ 收到 168×36(面积约砍半),文字/内边距见 PanelView 的胶囊。
    /// ⚠️ 口径必须只有一本:这是**玻璃**的账,窗口 = 它 + 2 × shadowPadStrip(见 paddedSize);
    /// 胶囊圆角 = height / 2(见 PanelView 的 GlassBackground)。上一版一边拿它当玻璃、
    /// 一边拿它当窗口去减呼吸区 ⇒ 算出**负圆角**;更早一版内容按 240 算、窗口按"整局最大"算
    /// ⇒ AppKit Update Constraints 布局递归(触发层被带走)。两本账只许留一本。
    static let hintContentSize = NSSize(width: 168, height: 36)

    // § 启动区(历史):v11 的"分割线 + 入口槽"与 T89 尾格均已随双环模型 C 撤除
    // (hover 误触病例 + ADR-0013);活下来的只有托盘/启动段共用的幽灵壳度量(下面 ghostTileRadius)。
    /// **幽灵贴圆角**(T84):走 macOS 图标的比例(≈22.5%) ——
    /// 幽灵贴(启动段的壳)的立身之本是"读起来是一枚 app 图标形状的壳"
    static var ghostTileRadius: CGFloat { icon * 0.225 }
}

// MARK: - 色板(浅 / 深双值)
//
// ★ 2026-09-14 深色模式重建 —— 这一整节换过一次设计语言,别再退回旧写法。
//
// **旧版深色为什么"几乎0设计"**:每一格深色值都是「拿浅色值换一个 alpha」得来的 ——
// puck 白 .62 → 白 .26、glassBorder 黑 .12 → 白 .22、thumbBg 白 .60 → 白 .12。
// 于是深色不是一套配色,而是浅色的**残影**。实拍量出来的三条硬伤:
//
//   ① **托盘几乎纯黑**(实测 L≈53,而长条玻璃 L≈95):scrim(黑 .30)压在浅色壁纸上
//      会把背景整片压暗,玻璃的模糊/透光就全没了;而长条底下压的是深色码头,
//      同一配方算出 42 级的亮度差 —— 两块板子读起来不是一套东西。
//   ② **「形」全部隐形**(实测长条托底 Δ=12、发丝边 Δ=3):浅色的"形"靠**暗**在亮底上成立
//      (暗发丝、暗槽、贴身阴影);深色的底本来就是暗的,再叠白 .22/.26 这种低 alpha,
//      合成出来只比玻璃亮十来个色阶 —— 等于没画。
//   ③ 白色系 token 在深底上**泛灰**:白 .65 的窗数点压在半透明玻璃上,实得 L≈175,
//      既不是白也不够亮,读起来是"脏"而不是"亮" —— 深色里的高光必须**更亮更纯**,
//      不能只降 alpha。
//
// **重建后的规矩**(三条,深色任何改动都得守):
//   1. **深色不是"减掉的浅色",是另一套明度轴**。浅色 = 亮底 + 暗形;深色 = 暗底 + **亮形**。
//      所以深色的每个 token 都要问"它在暗底上够不够亮",而不是"它比浅色暗多少"。
//   2. **对比度按绝对色阶配,按"离玻璃几级"验收**:
//      长条玻璃 ≈ L 78(目标);选中托底要比它亮 **≥60 级**(实测旧版只有 12 级)。
//   3. **玻璃不压 tint 到黑**。深色的 scrim 只做到"给玻璃一点中性冷调",不承担压暗背景 ——
//      压暗是壁纸自己的事。旧版 .30 的黑直接把玻璃压成墨块。

enum PanelColors {
    private static func dynamic(_ light: NSColor, _ dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }

    private static func white(_ alpha: CGFloat) -> NSColor {
        NSColor(white: 1, alpha: alpha)
    }

    private static func ink(_ alpha: CGFloat) -> NSColor {
        NSColor(srgbRed: 22 / 255, green: 22 / 255, blue: 28 / 255, alpha: alpha)
    }

    /// 深色的**实色**构造器:定的是绝对色阶,不是 alpha。
    /// 深色面板是"压在壁纸上的暗玻璃",用实色比用低 alpha 白可靠 ——
    /// 低 alpha 白的实际亮度取决于它底下的壁纸,壁纸一换就崩(这正是旧版翻车的方式)。
    private static func slate(_ level: CGFloat, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: level / 255, green: (level + 1.5) / 255, blue: (level + 4) / 255, alpha: alpha)
    }

    /// 玻璃外轮廓:浅色**暗发丝**(black .12);深色**亮发丝** —— 深色的"形"必须由亮线承担
    /// (白 .22 → 白 .34:旧值在 L=78 的玻璃上只有约 20 级的提升,还偏灰)。
    ///
    /// 2026-09-14 用户"白底玻璃实验台"的病理:浅色那套「形」原本全由**白色系** token 承担,
    /// 在纯白底上它们与背景同色隐形 —— 面板退化成"浮着的图标 + 一团阴影",
    /// 用户实评:"边框看起来有点模糊"。macOS 自己就是这么做的(浅底色窗口的边是暗发丝)。
    /// 对应实验台 **V2 灰色族收边**(只改浅色族)。深色同理反着来:亮线收边。
    /// ⚠️ 2026-09-15:原来的 `glassBorder`(墨 12% / 白 34%)是**画上去的 1px 线**,
    /// 实测与 macOS 原生 ⌘Tab 的柔边不同口径,已由 `glassLip` 取代(见 `PanelGlass.GlassEdge`)。
    /// 留一行记录:改回硬线只需把它接回 `strokeBorder`。
    static let glassBorder = dynamic(ink(0.12), white(0.34))
    /// 玻璃边的"受光唇":软边,几乎只在上缘显出来。数值取自原生剖面的量值(1–1.5px 级)
    static let glassLip = dynamic(white(0.10), white(0.16))

    /// **玻璃反光边**(2026-10-08,用户:原生靠"高光的反光边缘"立住容器,我们错在用阴影 ✗;
    ///   改完第一稿又判「**边缘像是描的边**, 没有手机**曲面屏**那种自然向下过渡的感觉」✗)
    ///
    /// 原生那张图按 2× 量出来的剖面(顶 / 底 / 左上三处):
    ///   顶边: 背景 0.224 → **0.622 / 0.560** → 0.435 → 内部 0.399   ⇒ 峰比内部 **+0.22**
    ///   底边: 内部 0.396 → **0.537 / 0.615** → 背景 0.216          ⇒ 峰比内部 **+0.215**
    ///   左上: 0.214 → 0.252 → 0.374 → **0.563 / 0.648** → 0.401    ⇒ 峰比内部 **+0.25**
    ///   紧贴亮棱**内侧**再压暗一点(0.399 → 0.357 ≈ −0.04)✓
    ///
    /// ⇒ 所以它是"**离边缘越近越亮**"的一条衰减带(整周均匀),不是一条恒定亮度的线 ✓
    ///
    /// ⚠️ 载体必须是 `.shadow(.inner(...))`(内发光/内阴影)—— 它按**距离边缘**算亮度 ✓
    ///   `strokeBorder` 那条路已否两次:均匀实线(有边框感)/ 细线+模糊(**描边感**)✗
    /// 值:亮层 = 白 α **0.55** 半径 3.2(峰 +0.22 就落在这个 α 上,见 debug.glassRimAlpha 的扫描 ✓)
    ///     暗层 = 内侧一点暗落(原生 −0.04 ✓)
    /// 三圈层叠(贴边最亮 → 往内越淡)⇒ 读作"边缘向内自然过渡" ✓
    /// 峰(+0.22)落在**贴边那一圈**上;`glassRimMid` 负责把过渡化开;`glassRimInner` 是内侧那点暗落 ✓
    /// ⚠️ **与外观无关**(2026-10-08 翻案):它是"**镜面反光**" —— 压暗桌面时,
    /// 浅色外观下它**照样亮**(用户那张原生图正是这种情况 ✓);铺在白底上它自然看不见 ✓。
    /// 上一稿我按外观把它做成"浅色给暗发丝" ✗ ⇒ 暗底上那道棱也没了(实测贴边 0.428 < 内部 0.446 ✗)。
    /// ⇒ 亮棱**一律白**;浅色那边**另加**一道内侧暗落(原生浅底实测 −0.03 ✓),两条并存 ✓
    static var glassRimMid: Color {
        // α 0.42 → **0.12**:它只是"主亮边旁边那一点余晖",太强就变成一条白带 ✗
        // (用户三评:亮边做成 7pt 宽的白带 ⇒ 「现在又有点太白了」✗)
        dynamic(white(DebugFlags.glassRimAlpha * 0.12), white(DebugFlags.glassRimAlpha * 0.12))
    }
    static var glassRimGlow: Color {
        dynamic(white(DebugFlags.glassRimAlpha), white(DebugFlags.glassRimAlpha))
    }
    /// ⚠️ **必须跟着 `glassRimAlpha` 走**(2026-10-08 消元时抓到的):
    ///   它原来是常量 ⇒ 把 α 关到 0 之后**它还在画** ✗ ⇒ "关不干净",而且白底上贴边实测
    ///   **−0.12**(原生只有 −0.03 ✗)。现在按 α/0.55 归一,并按时把浅色那档收到 **0.015**
    ///   (比例法:0.05 ⇒ −0.12,要 −0.03 ⇒ 0.0125,取 0.015 ✓)
    static var glassRimInner: Color {
        let k = DebugFlags.glassRimAlpha / 0.55
        return dynamic(NSColor.black.withAlphaComponent(0.015 * k),
                       NSColor.black.withAlphaComponent(0.10 * k))
    }
    /// **玻璃纱**(2026-10-08,用户:「玻璃还是没有 macOS 原生自然, 背景是白色的时候可见性差一点」)。
    ///
    /// 两点反解出来的两边材质(见 `PanelGlass.scrim` 的推导):
    ///   原生 基色 L≈0.84 · α≈0.32  ⇒ 白底上应得 0.949;   我们 基色 L≈0.89 ⇒ 实得 0.961
    /// ⇒ 差的就是那 **0.012 的"偏亮"**;平移到"我们这套"上 = 铺一层 ≈0.08 的中性灰。
    ///
    /// 为什么不用 `NSGlassEffectView.tintColor`:实测(2026-10-08)浅色 + `.clear` 下
    /// 写 `tintColor` **量不出任何变化**(同一处填充 before/after 完全一样)✗ —— 那个旋钮在这个组合里不响。
    /// 所以改成**自己铺一层纱**:玻璃之上、图标之下 ✓(图标不被压暗 ✓),折射与模糊照旧 ✓。
    /// ⚠️ 别再走"白 .55"那条老路(V1 实测"变成透明塑料片子"):压平材质的是**高 α**,
    /// 不是"有没有染色" ⇒ 这里只有 0.08,而且颜色是**灰**(不是白 —— 白纱在白色背景上等于没铺 ✓)。
    /// 实测(2026-10-08,白底 1.000 上量同一点):
    ///   α=0      ⇒ 填充 **0.960**(比原生亮 0.011)
    ///   α=0.08   ⇒ 填充 **0.937**(比原生暗 0.012)  ← 一次只动一个变量,一量就超了
    ///   ⇒ 取**一半** α=0.04 ⇒ 预期 ≈0.948 = 原生应得的 0.949 ✓(改完复量 ✓)
    /// 档位:`debug.glassVeilAlpha`(0 = 完全不加纱 ✓)
    static var glassVeil: Color {
        dynamic(NSColor(srgbRed: 0.72, green: 0.73, blue: 0.76,
                        alpha: DebugFlags.glassVeilAlpha),
                NSColor.clear)
    }
    /// 顶缘内阴影(demo `inset 0 1px 0 var(--glass-inner-shadow)`):浅色 .06 近乎无;
    /// 深色这道暗线把玻璃"压厚",整块板子才不会读成发光塑料(黑 .25 保留)
    static let glassInner = dynamic(NSColor.black.withAlphaComponent(0.06),
                                    NSColor.black.withAlphaComponent(0.25))
    /// 顶缘**受光边**(深色专用):深色面板的厚度由这道亮线交代 ——
    /// 黑影子在黑底上没有对手,单靠阴影板子是扁的。浅色返回**全透明**:
    /// 浅色曾经有过的 `glassTopLight`(白 .18 铺到 30% 高度)是"整个面板透明度不行"的元凶,别再回来。
    /// 白 .30 是画在 1.5% 高度上的一道边,不是一层纱
    static let glassTopEdge = dynamic(NSColor.clear, white(0.30))
    /// 选中托底(舌头)—— 浅色 **白 .62 定版**(2026-09-14 用户终审:"我还是喜欢最开始那个白色的,
    /// 更像滑块一样")。
    ///
    /// 这一格试过三个值,都对过照,记在这里免得后人重走:
    ///   · 白 .62 —— 这一次选它。读到的是**滑块/胶囊托底**,icon 压在上面像浮起来的滑块头;
    ///   · 黑 .10 —— 白底上看得见,但太透,"背景从里面透出来" → 用户评"透明塑料片子";
    ///   · 黑 .20 —— 实了,但观感是"灰膏",丢了滑块感。
    /// 代价(已知并接受):**纯白底上它比有色背景上显弱** —— 因为它是"亮",亮在白上不显形。
    ///
    /// **深色改用实色 L=138**(旧版 白 .26 合成后只有 L≈77,只比玻璃亮 12 级 → 看不见)。
    /// 深色里"选中"要读成**一块更亮的板**,靠的是绝对亮度而不是 alpha;
    /// 实色还带来一个好处:哪怕底下的壁纸变了,托底与玻璃的**落差恒定**。
    /// ⚠️ 2026-09-24 浅色那一档从 `white(0.62)` 收到 **0.62 × puckGain**（用户原话:
    ///   「其实我是想把**原本那个白色的高光**给去掉, 有点太亮了, 或者说可以降一点亮度试试」——
    ///   他指的就是这一块:选中图标底下那块**白亮板** + 它那条白唇 ✓ 深色档不动(那边是实色板,调过两轮 ✓)
    ///   档位:`debug.puckBrightness`(默认 0.75 ×;设 1 = 回到原样 ✓)
    static var puck: Color {
        let w = white(0.62 * CGFloat(DebugFlags.puckBrightness))
        return dynamic(w, slate(138, alpha: 0.92))
    }
    /// 托底发丝边:白底上"本体隐形"的那一半就靠它 —— 边是暗的,白底上才看得见形。
    /// 深色反过来:托底已经比玻璃亮,边要用**更亮的**唇来交代"这是一块浮起来的板"
    static let puckBorder = dynamic(ink(0.08), white(0.16))
    /// 上缘受光唇:浅色 .6 是"果冻感"的一半;深色**提到 .5** ——
    /// 深色托底是实色,受光唇是它唯一"玻璃感"的来源,弱了就变成一张塑料片
    static var puckLip: Color {
        let w = white(0.6 * CGFloat(DebugFlags.puckBrightness))
        return dynamic(w, white(0.5))
    }
    /// 入口槽分隔缝的**中段色**(两端收干的渐变由视图承担)。浅色暗、深色亮 —— 与发丝边同一族:
    /// 它要读成"玻璃上的一道记号",不是"画上去的一条线"
    /// 入口槽分割线(v10 定色,用户口径:浅色主体下为**黑**,暗色主体下为**白**,
    /// 就是为了视觉上有区别)。v11 起它站在入口槽**前面**,负责"区与区之间"
    static let entrySeparator = dynamic(ink(0.30), white(0.34))
    /// 分割线的选中/悬停态(v10 预留;v11 分割线不做选中表达,暂不接线)
    static let entrySeparatorHot = dynamic(ink(0.58), white(0.70))
    /// **幽灵贴**(T84 留档):旧版给未启动行每格都垫一块灰底壳 —— 9 块灰块紧贴显得沉重且淹没选中态，
    /// 已改为“未选休眠去饱和 + 选中唤醒 + 镂空玻璃滑块(`launchPuck*`)”。保留令牌供历史参考。
    static let ghostTile = dynamic(white(0.42), slate(138, alpha: 0.62))
    static let ghostTileBorder = dynamic(ink(0.10), NSColor.clear)
    /// **舌头滑块统一色板**(`PuckPalette`):启动环(`.running`)与未启动环(`.launch`)共用同一套
    /// 「原生 `.glassEffect(.clear)` 折射基底 + 4 象限稳态玻璃层（浅/深主题 × 纯白/文字/深背景）」：
    /// · 浅色主题：顶柔和乳白（柔化背后黑色文字、防透字打架）→ 底微冷灰（纯白底也能立出体积）+ 0.75pt 细压边 + 8pt 底弧内影 + 外投影；
    /// · 深色主题：弃用发白的 `.regular`，用 `.clear` 折射 + 足够亮度的烟熏冷灰面（确保深色背景里绝不隐身）+ 亮顶受光唇 + 亮发丝边。
    struct PuckPalette {
        let top: Color
        let bottom: Color
        let lip: Color
        let border: Color
        let bellyShadow: Color
    }

    static var puckPaletteRunning: PuckPalette {
        let gain = CGFloat(DebugFlags.puckBrightness)
        return PuckPalette(
            // 浅色主题：「纯净透白晶面玻璃 + 双层紧贴接触影」（纯白底与深色底同极性：滑块始终亮于面板）
            // 深色主题：「高稳态烟熏黑曜玻璃 + 亮白折光棱 + 双层紧贴影」：
            //   把原本过透的 slate(172→136 @ 0.46/0.38) 压深并提高稳态不透明度到 slate(108→80 @ 0.64/0.58)，
            //   大幅收窄黑底(L≈85)与白底(L≈106)的亮度漂移，同时把折光棱提亮到 white(0.26)，
            //   让纯白与深色背景下都呈现一致的烟熏玻璃质感与清晰高光边，窗数白点对比度也全程稳住。
            top: dynamic(white(0.72 * gain), slate(108, alpha: 0.64)),
            bottom: dynamic(white(0.52 * gain), slate(80, alpha: 0.58)),
            lip: dynamic(white(0.92), white(0.58)),
            border: dynamic(white(0.46), white(0.26)),
            bellyShadow: dynamic(NSColor.black.withAlphaComponent(0.04),
                                 NSColor.black.withAlphaComponent(0.16))
        )
    }

    static var puckPaletteLaunch: PuckPalette {
        let gain = CGFloat(DebugFlags.puckBrightness)
        return PuckPalette(
            top: dynamic(white(0.58 * gain), slate(102, alpha: 0.46)),
            bottom: dynamic(white(0.40 * gain), slate(76, alpha: 0.40)),
            lip: dynamic(white(0.82), white(0.46)),
            border: dynamic(white(0.38), white(0.22)),
            bellyShadow: dynamic(NSColor.black.withAlphaComponent(0.03),
                                 NSColor.black.withAlphaComponent(0.12))
        )
    }

    /// 滑块紧贴接触影（1.8pt）：
    /// · 浅色主题：在纯白底上用柔和物理接触影托出纯白晶面轮廓，替代硬暗发丝边；
    /// · 深色主题：接管近边缘的利落立体感，配合收轻后的抬升影消除白底下的宽大片暗晕。
    static let puckContactShadow = dynamic(NSColor.black.withAlphaComponent(0.16),
                                           NSColor.black.withAlphaComponent(0.30))

    /// **环玻璃统一色板**（⌘Tab 主环与程序坞条带共用，走 `NSColor(name:)` 动态色）：
    /// 病例(2026-11-25):`RingGlassSurface` 原用 `@Environment(\.colorScheme)` 判深浅 ——
    /// 预热过的离屏 `GlancePanel` 在设置页切外观后偶发滞留旧 `colorScheme`，导致 ⌘Tab 与程序坞
    /// 一浅一深不对齐；全切回 `dynamic(...)` 后两环按绘制期 `effectiveAppearance` 实时同步。
    /// 深色档采用比旧版更沉稳的烟熏深灰玻璃（对齐底部程序坞的深色观感），浅色档保持清透亮玻璃。
    static let ringGlassTop = dynamic(white(0.30), slate(30, alpha: 0.56))
    static let ringGlassBottom = dynamic(white(0.16), slate(18, alpha: 0.50))
    static let ringGlassLip = dynamic(white(0.82), white(0.42))
    static let ringGlassBorder = dynamic(NSColor.black.withAlphaComponent(0.09), white(0.24))
    static let ringGlassBellyShadow = dynamic(NSColor.black.withAlphaComponent(0.03),
                                              NSColor.black.withAlphaComponent(0.18))
    static let ringGlassContactShadow = dynamic(NSColor.black.withAlphaComponent(0.14),
                                                NSColor.black.withAlphaComponent(0.38))
    static let ringGlassLiftShadow = dynamic(NSColor.black.withAlphaComponent(0.12),
                                             NSColor.black.withAlphaComponent(0.34))
    static let ringGlassLiftShadowCompact = dynamic(NSColor.black.withAlphaComponent(0.08),
                                                    NSColor.black.withAlphaComponent(0.24))

    /// 环尾液态玻璃文件夹图标动态色（同走 `NSColor(name:)`，杜绝离屏 `colorScheme` 滞后）
    static let dockFolderTop = dynamic(white(0.62), white(0.16))
    static let dockFolderTopHover = dynamic(white(0.78), white(0.22))
    static let dockFolderBottom = dynamic(white(0.30), white(0.07))
    static let dockFolderBottomHover = dynamic(white(0.44), white(0.11))
    static let dockFolderRimTop = dynamic(white(0.85), white(0.24))
    static let dockFolderRimTopHover = dynamic(white(0.95), white(0.38))
    static let dockFolderRimBottom = dynamic(NSColor.black.withAlphaComponent(0.10), white(0.06))
    static let dockFolderShadow = dynamic(NSColor.black.withAlphaComponent(0.10),
                                          NSColor.black.withAlphaComponent(0.28))
    static let dockFolderGlyph = dynamic(NSColor.black.withAlphaComponent(0.62), white(0.82))
    static let dockFolderGlyphHover = dynamic(NSColor.black.withAlphaComponent(0.80), white(0.96))

    /// 环尾无底纯符号废纸篓动态色（方案 C：空态克制淡灰、满态/悬停提亮、悬停仅浮出微光底托）
    static let dockTrashGlyphEmpty = dynamic(
        NSColor(srgbRed: 30 / 255, green: 34 / 255, blue: 42 / 255, alpha: 0.62),
        NSColor(srgbRed: 240 / 255, green: 244 / 255, blue: 252 / 255, alpha: 0.56)
    )
    static let dockTrashGlyphFull = dynamic(
        NSColor(srgbRed: 24 / 255, green: 28 / 255, blue: 36 / 255, alpha: 0.84),
        NSColor(srgbRed: 248 / 255, green: 250 / 255, blue: 255 / 255, alpha: 0.88)
    )
    static let dockTrashHoverFill = dynamic(
        NSColor.black.withAlphaComponent(0.055),
        NSColor.white.withAlphaComponent(0.095)
    )

    /// macOS 14–25 降级液态玻璃补光令牌（macOS 26+ 由原生 `.glassEffect(.clear)` 承担，不触发）：
    /// · `puckLegacyDome`：上半弧柔光高光，补足缺少原生透镜折射时的玻璃通透立体感；
    /// · `puckLegacyFresnelPeak` / `Mid`：对角菲涅尔高光棱（左上/右下亮、其余柔收，对齐原生液态玻璃实测光路）；
    /// · `puckLegacyInnerCaustic`：贴边向内衰减的柔亮内焦散边，避免退化成干瘪平面渐变。
    static let puckLegacyDome = dynamic(white(0.24), white(0.16))
    static let puckLegacyFresnelPeak = dynamic(white(0.72), white(0.44))
    static let puckLegacyFresnelMid = dynamic(white(0.14), white(0.08))
    static let puckLegacyInnerCaustic = dynamic(white(0.26), white(0.14))
    /// 窗数点:浅色 ink .55(暗点,坐在亮玻璃上);深色白 .72 ——
    /// 旧版 .65 压在半透明玻璃上实得 L≈175,泛灰不清爽,深色的点必须更亮更纯
    static let dot = dynamic(ink(0.55), white(0.72))
    /// 主文案(App 名)
    static let txt1 = dynamic(ink(0.92), white(0.95))
    /// 次文案(窗数、标题)
    static let txt2 = dynamic(ink(0.56), white(0.62))
    /// 缩略图卡面**统一底色**(方案 D,2026-09-16 用户对照图拍板;实验台 `design/卡面实验台.html`):
    /// 非选中卡的截图压到 `PanelMetrics.thumbWash`(30%),底色接管卡面 —— 一排过去不再深浅乱跳;
    /// 选中的那张截图不透明,底色看不见(恢复原样)。**必须实色**:半透底会透出玻璃背后的壁纸,
    /// 壁纸一换"统一"就漏了(深色重建那轮的同一教训)。浅 `#eceff3` / 深 `#2b3037` 都是实验台拖出来的定稿值。
    /// (旧值 白 .60 / slate(52) 半透,是"提白"那轮的口径,本轮取代)
    static let thumbBg = dynamic(
        NSColor(srgbRed: 236 / 255, green: 239 / 255, blue: 243 / 255, alpha: 1),
        NSColor(srgbRed: 43 / 255, green: 48 / 255, blue: 55 / 255, alpha: 1)
    )
    /// 卡顶**雾檐**(2026-09-24 深夜,用户拍板"遮罩改到容器顶部,不坐在画面上"):
    /// 原来的「座」= 把这扇窗的画面自己糊一份叠上去 —— 图像派生 ⇒ 要等图、要后台算、换屏要作废,
    /// "卡面先到、檐后浮"永远治不干净 ✗。檐改成**容器自己的一条静态雾**:
    /// 浅色白雾(亮卡顶的 titlebar 语言)/ 深色暗雾,渐变收干见 `lightsFade`。
    /// 首帧就在、不依赖任何源、无异步 ⇒ 没有后置渲染 ✓。
    /// 深色 alpha 对齐「预览容器整体设计 Demo」的 `.wframe::before`(black .28 → 0)——
    /// 可读性的主力已挪给红绿灯自己的胶囊座,这条雾退为兜底,所以淡 ✓
    static let thumbHaze = dynamic(white(0.32), NSColor.black.withAlphaComponent(0.28))

    // 〔史·2026-10-20 同日删除〕`thumbRim`(深色受光边):实机是一圈亮描边 ⇒ 用户「有点丑,
    //   而且没什么感知强化的作用」✗。结论:**深色不能用亮线给卡片定形**,灯/图标那种小元素可以,
    //   整块卡片一画就是边框。

    /// 标题条墨色(demo .win-title color):深色必须是**亮字** ——
    /// 它坐在深色芯片上,旧版 白 .75 已经偏灰,提到 .88;
    /// 深夜那轮芯片底再淡一档(见 `chipBg`),字补到 **.92** 兜住对比度。
    static let thumbTitle = dynamic(NSColor(srgbRed: 20 / 255, green: 20 / 255, blue: 25 / 255, alpha: 0.75),
                                    white(0.92))
    /// 芯片前的选中圆点:亮 = **系统强调色**(跟 macOS 的选中语言一致,且跟随用户在系统设置里挑的颜色);
    /// 暗 = 极淡的灰点**占位**(圆点出现/消失会让芯片文字左右跳)
    static let chipDotOn = Color.accentColor
    /// 深色 .26 → **.32**:芯片底变透(浅底上从 L45 抬到 L113)之后,同一颗灰点的可见度掉了一档,补回来
    static let chipDotOff = dynamic(ink(0.18), white(0.32))
    /// 轨道里的芯片文字:选中 = 常色,未选中 = 灰调(ADR-0017:选中原色 / 未选中包一层灰)
    static let chipFgOn = dynamic(ink(0.86), white(0.94))
    static let chipFgOff = dynamic(ink(0.52), white(0.60))
    /// 轨道里选中那枚的胶囊底(极淡,无边框 —— 用户:「芯片不要给我框起来」)
    static let chipRailOnBg = dynamic(white(0.92), white(0.16))
    /// 窗口名芯片的底。
    /// 2026-09-14 用户实评"显示效果上感觉有点重了,芯片可以再轻盈一些" —— 浅色那一格往下压过:
    /// 从"近白实底"改成**半透**(和玻璃同呼吸,而不是贴在上面的一张标签),边从 .10 压到 .06。
    /// 芯片不靠底色立住,它靠**文字**在底上立住 —— 所以底可以很淡。
    ///
    /// ★ 2026-09-14 晚 深色重做:用户实评"暗色模式下有点重了…更像一个 label 而没有那种玻璃的清透感"。
    /// 一量就清楚,**病不在深,在不透明**:
    ///   · 托盘玻璃(实测 L≈174…218,底下是浅色文档,玻璃把它透上来了)
    ///     vs 芯片底(实测**恒为** L≈45,因为这正是实色 `slate(44)` 自己)
    ///     → Δ = **−150**,一块近黑的长条压在浅灰玻璃上;
    ///   · 更要命的是这个 45 **不随背景变**:壁纸一换,四周的玻璃从 L53 摆到 L200,
    ///     芯片纹丝不动 —— 一个"不跟着材质走"的东西贴在会走的东西上,读起来当然是标签而不是玻璃。
    ///
    /// 新值把它定义成**同一块玻璃上的第二层淡色**,而不是"压在玻璃上的一张牌":
    /// α .46 让底下的毛玻璃透上来 —— 浅底落到 **L≈113**(Δ −81,重量砍掉近一半),
    /// 深底落到 **L≈35**。玻璃本来就在替我们模糊背景,所以"清透"不需要芯片自己再做一次模糊:
    /// 透过它看到的是**已经毛玻璃化**的画面,这就是玻璃叠玻璃该有的样子。
    ///
    /// ★ 2026-09-14 深夜 再收一档(用户:"说白了,像是零几年的 macOS 系统那种玻璃质感太过时了"):
    /// 这一轮不是"再淡一点",而是**换掉了材质语言**。上一版虽然半透,但还挂着 Aqua 时代那两件套 ——
    /// **上缘高光唇 + 亮描边**(下面两格),合起来正是"零几年那种会反光的玻璃胶囊"。
    /// 现在:底从「slate(18) α .46」收到 **「slate(22) α .40」**,不再当"牌子"、只当**一层雾**;
    /// 深浅两态共用同一套配方(**平铺淡色 + 一根几乎看不见的发丝边,没有高光、没有渐变、没有唇**)。
    /// 结果:浅底 L≈118、深底 L≈41 —— 而"哪里需要它"由底自己决定:
    /// 压在白底玻璃上它显形(替白字找一个落点),压在本就暗的玻璃上它几乎消失(那里白字本来就够)。
    ///
    /// **浅色一格不动**(白 .26 是用户逐轮调出来的),只换深色。
    /// **浅色那一格 2026-09-21 改了**(用户实报:「去掉背景之后,底部的芯片在纯白场景下字体容易被污染」):
    /// 原来浅色是 `white .26` —— 那是**按"芯片坐在托盘玻璃上"设计**的 ✓(玻璃已经把背景模糊过一遍,
    /// 芯片只需一层淡雾 ✓)。但外层玻璃撤掉之后 ✗,芯片直接坐在**任意背景**上 ——
    /// 纯白窗口上 `white .26` 几乎等于没有底 ⇒ 深灰字直接和背后的 Finder 列表打架 ✗。
    /// 新前提:**芯片必须自己站住**(它现在是自由浮在桌面上的元素,不再有玻璃垫着)⇒
    /// 浅色提到 **.72**(一枚浅胶囊 ✓,深灰字永远有同一个落点 ✓);
    /// 深色不动(slate 22 α .40 在深背景上本来就立得住 ✓ 且那是上一轮逐轮调出来的 ✓)
    /// ★ 2026-09-21 深色那格也改了(用户实报:「芯片显示的内容还是被影响了」+ 截图:
    ///   芯片坐在深色 IDE 的**亮色代码**上 ⇒ α .40 的底把背后的亮码透上来,浅色字被冲淡 ✗)。
    ///   旧值 `.40` 成立的前提是「芯片坐在**托盘玻璃**上」(玻璃已经把背景模糊过一遍 ✓)——
    ///   外层玻璃撤掉后,它直接坐在**任意背景**上 ⇒ 必须自己站住:
    ///   深色 slate(22) α .40 → **.74**;浅色那格同理(.26 → .72,见下)。
    ///   铁律:漂浮元素不得假设"下面一定有玻璃" ✓(写进 docs/预览托盘-铁律.md)
    /// ★ 2026-09-21 第三次修正(用户实报「还是会污染」+ 截图):
    ///   芯片坐在深色 IDE 的**亮色代码/白字**上 ⇒ 不管 .40 还是 .74,只要不是**实质上不透明**,
    ///   背后的高对比内容就会透上来跟标题打架 ✗。
    ///   ⇒ 两格都推到 **.90**(看上去仍是一枚胶囊 ✓,但对比度由它自己完全掌握 ✓)。
    ///   这是·权宜之计;根治办法写在 `design/预览托盘-设计说明.md`:
    ///     **把标题挪进卡片画面之内**(压在卡底 + 渐变兜底)⇒ 它永远坐在"这张窗自己的画"上,
    ///     不再需要跟任意背景比对比度 ✓。
    /// ★★ 2026-09-25 第五次改(用户实评「改成全透明的了,会被背景污染」):
    ///   验证了上面三轮(.40 → .74 → .90)的结论 —— demo 的 6% 只在"永远坐深色画布"时成立,
    ///   我们的芯片浮在任意桌面上 ⇒ **回到 .90**(第四次跟 demo 只活了一天,案底留着:
    ///   这个值不是审美选择,是"芯片必须自己站住"的物理下限,往低调之前先读这段)。
    static let chipBg = dynamic(white(0.90), slate(18, alpha: 0.90))
    /// 芯片的边。
    /// 底变透之后,边的职责从"给不透明块收边"变成"交代这是一块玻璃" —— 深色 .14 → **.24**。这不是加重:半透底在**深**玻璃上只剩 Δ −15 的亮度差,
    /// 全靠这道亮唇才立得住(浅底那条 Δ −81 由底自己承担)。
    /// 实拍落点:浅底 L≈147(柔和的边)、深底 L≈88(清楚的边)。
    ///
    /// ★ 深夜那一轮把它压回来了:深色 `.24` → **`.10`**。原来那条"亮唇"就是 Aqua 的**镜面反光边**,
    /// 在半透底上尤其像"贴上去的塑料标签";现在它只做一件事 —— 给这层雾**留一丝边界**,
    /// 收在白 .10(压在半透底上合成 L≈128 对 118,Δ≈10:看得出来"这里有一块",但读不出"一根亮线")。
    /// 浅色 .06 不动。
    /// 浅色 .06 → **.10**(2026-09-21,与 `chipBg` 同一次):底变实之后需要一根清楚的边界,
    /// 否则白底上一枚浅胶囊读不出"这里有一块" ✓。深色 .10 不动。
    /// 2026-09-25:随 `chipBg` 一起回到"自己站住"的值(半透明边的历史同上,往低调先读 chipBg 的案底)
    static let chipBorder = dynamic(ink(0.10), white(0.10))
    /// 未选中态的边(2026-10-25,V3 方案):只是**压薄一档**,不是换色 ——
    /// 用户口径「我不太喜欢这种高光的边框」⇒ 未选中不做任何亮边/强调环 ✓
    static let chipBorderOff = dynamic(ink(0.055), white(0.055))

    /// 侧边程序坞「收起态芯片叠卡」的分层不透明材质（2026-11-27 实机病例修复）：
    /// 旧版直接拿 `chipBg`（alpha 0.90）配 `.opacity(1 / 0.88 / 0.72)` 叠三层 ⇒
    /// ① 后两张卡的轮廓与边线会透过前卡 10% 透明底显出「X 光重影带」；
    /// ② 第 3 层因 alpha 降到 0.65，在浅色窗口上被冲成浅灰、反而比前两层更亮，深度彻底倒置 ✗。
    /// 改为按纵深（0=顶层、1=中层、2=底层）逐级压暗的**实色阶** + 逐级收敛发丝边 + 层间接触阴影，
    /// 无论背后是纯白还是纯黑壁纸，三层明暗永远严格递增（前亮后暗 / 浅色前白后灰）且零透底重影 ✓
    static func chipStackBg(depth: Int) -> Color {
        switch depth {
        case 0:
            return dynamic(NSColor(white: 0.985, alpha: 1), slate(34, alpha: 1))
        case 1:
            return dynamic(NSColor(white: 0.93, alpha: 1), slate(24, alpha: 1))
        default:
            return dynamic(NSColor(white: 0.875, alpha: 1), slate(15, alpha: 1))
        }
    }

    static func chipStackBorder(depth: Int) -> Color {
        switch depth {
        case 0:
            return dynamic(ink(0.11), white(0.16))
        case 1:
            return dynamic(ink(0.085), white(0.10))
        default:
            return dynamic(ink(0.065), white(0.065))
        }
    }

    static func chipStackShadow(depth: Int) -> Color {
        switch depth {
        case 0:
            return dynamic(NSColor(white: 0, alpha: 0.14), NSColor(white: 0, alpha: 0.48))
        case 1:
            return dynamic(NSColor(white: 0, alpha: 0.11), NSColor(white: 0, alpha: 0.36))
        default:
            return dynamic(NSColor(white: 0, alpha: 0.08), NSColor(white: 0, alpha: 0.24))
        }
    }
    /// **非选中卡的磨砂半径**(pt,2026-10-25)。
    /// 目的不是"糊一下好看",而是让"实时流 / 静帧"在未选中卡上**分不出来**
    /// (只给选中那张起流 ⇒ 22 条流降到 1 条,见 `LivePreviewPool.reconcile` 的账)。
    /// 取值史(用户逐轮定的,别自己往回加):
    ///   · 14 → 用户实测:「idea 被选中的那几个窗口一片模糊,没有任何的展示意义」「有点太丑了」
    ///     (深色 IDE 糊成一块深灰,连"这是一屏代码"都读不出来 ✗)
    ///   · **6** = 定版:文字不可读、**结构可辨**(行块、面板分区、标题栏、缩略图的色块)✓
    ///     口径原话:「我不是说一点内容都不露出,只是想要那个磨砂的视觉效果而已」
    /// 想调就动这一个数:再轻(4–5)= 更像"轻微失焦";再重(9+)= 只剩色块。
    static let cardBlur: CGFloat = 6
    /// 红绿灯:macOS 系统规格色(#FF5F57 / #FEBC2E / #28C840),深浅一致不随外观变
    static let tlClose = dynamic(NSColor(srgbRed: 1.0, green: 95 / 255, blue: 87 / 255, alpha: 1),
                                 NSColor(srgbRed: 1.0, green: 95 / 255, blue: 87 / 255, alpha: 1))
    static let tlMin = dynamic(NSColor(srgbRed: 254 / 255, green: 188 / 255, blue: 46 / 255, alpha: 1),
                               NSColor(srgbRed: 254 / 255, green: 188 / 255, blue: 46 / 255, alpha: 1))
    static let tlZoom = dynamic(NSColor(srgbRed: 40 / 255, green: 200 / 255, blue: 64 / 255, alpha: 1),
                                NSColor(srgbRed: 40 / 255, green: 200 / 255, blue: 64 / 255, alpha: 1))
    /// 三粒灯的**胶囊座**(2026-09-24,用户拿「预览容器整体设计 Demo」拍板:灯不再裸坐在画面上,
    /// 收进一枚胶囊)。⚠️ 不糊卡面:demo 的 backdrop-blur 在原生侧 = 「座」的老路(图像派生、
    /// 异步、换屏作废 ✗,见 docs/live-preview-设计.md),可读性由**雾檐 + 这层半透底**承担。
    ///
    /// ★ 双色配方(2026-09-24 深夜,用户实评「暗色模式 + 黑色窗口内容时胶囊不清晰…
    ///   任何主题、任何内容下都要清晰,胶囊和边框不要被弱化」):
    ///   单层半透明永远有一个底色上读不出(白 .10 在黑内容上消失、在白内容上也消失)✗。
    ///   ⇒ **亮底 + 暗边 + 投影**三层各管一种内容:亮内容上暗边+投影立住 ✓,
    ///   暗内容上亮底立住 ✓,中间灰两层一起 ✓ —— 永远至少有一层读得出,与主题/内容无关 ✓
    /// ★ 浅色那格减分量(2026-09-25,用户实评「浅色模式 + 深色窗口内容,胶囊有点重」):
    ///   .72 的实白压在暗内容上是**一团白**而不是一层雾 ✗ ⇒ 降到 .45(仍是亮底,
    ///   但读作磨砂玻璃);边的职责不变(亮内容上的那根线),略加深兜住对比 ✓
    static let tlSeat = dynamic(white(0.45), white(0.16))
    static let tlSeatHover = dynamic(white(0.62), white(0.26))
    /// 胶囊的**暗边**:亮内容上的那根线(暗内容上它融进去,由亮底接管 ✓)
    static let tlSeatEdge = dynamic(ink(0.20), ink(0.30))
    /// 选中缩略图的内圈聚焦光:深色提到 .62 —— 聚焦圈要在**深色截图**上也读得出,
    /// 而截图本身多半是暗的(终端、编辑器),.4 会被截图吃掉
    /// (2026-09-24 曾按「预览容器整体设计 Demo」改成系统强调色 outline —— 用户实评
    ///  「选中的时候不要那个蓝色边框,很丑」⇒ 当日退回白环 ✓)
    static let thumbFocus = dynamic(white(0.55), white(0.62))
    // 〔史·2026-10-20 删除〕`thumbRingRim`:选中环撤掉后已无引用(环整族随 demo 一起退役)✓
    /// 指针跟随高光:demo 是 soft-light 的白 30%,混不进进程外的玻璃,折成等效普通 alpha。
    /// 换算:soft-light(白)= √b,按 .30 权重大约提亮 0.06~0.08;白 alpha .12/.16 给 0.05~0.09。
    /// 深色 .20 → **.26**:深玻璃的底更暗,同样的 alpha 提亮量感知上更小(暗部 Weber 效应),
    /// 不补的话手电筒扫过深色面板几乎看不出光
    /// ⚠️ 2026-09-24 降了一档（0.14→0.11 / 0.26→0.20）：用户口径「目前的高光有点亮了」✓
    /// 同时光晕颜色从**固定白**改成**选中图标的主色**（见 `IconTint`）—— 饱和色本身观感就比白暗一档，
    /// 所以只小幅降；还嫌亮就用 `debug.sheenGain`（倍率，默认 1.0）✓
    /// ⚠️ 2026-09-24 浅色档 **0.11 → 0.17**:用户实报「浅色模式下的晕染高光不明显」——
    ///   浅色玻璃本身就亮,彩色光在低 alpha 下会被冲淡 ✗ ⇒ 浅色需要更高的 alpha 才读得出颜色 ✓
    ///   (它**不是**"更亮"的意思:同样是 alpha,饱和色比白暗一档 ✓)
    static let sheenAlphaLight: CGFloat = 0.17
    static let sheenAlphaDark: CGFloat = 0.20

    /// 光晕强度倍率（`debug.sheenGain`，默认 1.0 ⇒ 一个字都不变 ✓）
    static var sheenGain: CGFloat { CGFloat(DebugFlags.sheenGain) }
}

// MARK: - Elevation(逐元素一根外阴影,数值逐字抄 demo;CSS blur 直径 ÷2 = radius)
//
// ★ 2026-09-14 深色重建 —— 深色的阴影不只是"更黑",而是**换了一套逻辑**。
//
// 浅色:阴影的任务是"在亮底上把板子抠出来",所以它要**实**(alpha 高、半径小、贴身)。
// 深色:底是暗的,黑影子在黑底上**没有对手** —— 一味加大 alpha 只会得到一团更黑的黑,
// 板子反而没有边界。深色里真正把板子"抬起来"的是两道一起用:
//   ① 一道**更黑的贴身暗**(把面板与它背后那层壁纸切开,alpha 要到 .60 量级);
//   ② 一道**亮的顶缘**(glassBorder 白 .34 + glassInner 的暗槽形成"厚度")。
// 也就是说深色的立体感有一半来自**亮线**,不能全指望阴影 —— 旧版把 .50 的黑往上一堆,
// 结果就是"面板周围一圈脏",板子本身还是扁的。

enum PanelElevation {
    struct Layer {
        let y: CGFloat
        let radius: CGFloat
        let light: Double
        let dark: Double

        var color: Color {
            Color(nsColor: NSColor(name: nil) { appearance in
                NSColor.black.withAlphaComponent(
                    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
                )
            })
        }
    }

    case strip, tray, puck, icon, thumb, thumbLift

    var shadow: Layer {
        switch self {
        // ⚠️ 2026-09-15 病例(白底上"边框被模糊了"):量了白底上的边缘剖面 ——
        //   我们:背景 0.914 → **0.796(一圈暗晕)** → 内部 1.000   ← 暗晕 ΔL 0.118
        //   原生:背景 0.980 → 0.902 → 0.898                  ← 几乎没有暗晕
        // 填充本身的对比其实够(1.000 vs 0.914 = 0.086,与原生同级 0.08);
        // 让它"糊"的是这圈又宽又重的投影 —— 看着就像一条被模糊掉的边框。
        // 本次**只动 alpha**(y/radius 保持 demo 的 30/30,一次只动一个变量):
        // 浅色 .22 → .06,暗晕按比例落到 ≈0.03。若还嫌糊,下一个旋钮是 y 与 radius。
        // 2026-09-15 第二轮(用户:「边界还是有模糊感,看下原生为什么不会」)——把原生在**白底**上的
        // 剖面也量了(y=180 / y=300 两条一致):
        //   原生:背景 0.941 → 0.909 → 0.914(内部)   1–2px 干脆一步;内部比背景**暗** 0.027;无暗晕
        //   我们:背景 0.914 → 0.796 → 1.000(内部)   内部比背景**亮** 0.086;暗晕 ΔL 0.118
        // 结论:原生浅底上把背景**压暗**(方向正确 → 边界是色阶),而且**不投影**;
        // 我们提亮 + 套着一圈比它整道色阶还大 4 倍的暗晕 —— 模糊感就是这圈暗晕给的。
        // 所以浅色投影直接归零(留 0.02 的一口气);深色不动(深底上那是"浮起",不是"糊")。
        // 2026-09-15 第三轮(用户:「底部还是不够明显,加点阴影强化?整体白值跟透明度我觉得 ok 了」):
        // 填充与透明度不动,把投影从"大而软"改成**朝下的紧贴影** ——
        //   旧:`y:30 blur:30` → 四周一圈 ΔL 0.118 的暗晕(那就是"糊")
        //   新:`y:8  blur:10 α .13` → 阴影被推到**下方** ~8pt、只散 10pt:
        //        底边得到一条可见的接触影,左右两侧只剩很淡的一半,顶边几乎为零(offset 抵消)。
        // 这与原生那套不冲突:原生浅底靠"压暗背景"定形,我们靠"底边接触影"+填充的 0.086 色阶。
        case .strip: Layer(y: 8, radius: 10, light: 0.13, dark: 0.62) // 原 demo:0 30px 60px
        // 托盘:2026-09-14 用户实评"外圈怎么有一圈阴影晕染" —— blur 22 太散,在深底上读成
        // 一圈光晕而不是"贴在面上"。收到 13,并压低 alpha:阴影该紧贴边缘、只交代"浮起"这一件事。
        // 深色 .40 → **.55**:长条是 .62,托盘是贴在长条头顶的"子板",层级要低一档但仍在同一族里
        // 同一物理:托盘是同一块玻璃,一并对齐;它的影子落在长条上,正好把两块的接缝交代出来
        case .tray: Layer(y: 6, radius: 8, light: 0.11, dark: 0.55)
        // puck:浅/深都走「1.8pt 紧贴接触影(puckContactShadow) + 7pt 抬升影(这里)」双层体系：
        // 深色抬升影从 0.45 收到 0.28，由紧贴接触影承担边缘利落度，消除白底上大片发虚暗晕
        case .puck: Layer(y: 5, radius: 7, light: 0.14, dark: 0.28)
        // icon:浅色 .18(实评"底下的阴影在白底下看着像缺了一块")。
        // 深色 .30 → **.45**:图标坐在 L=138 的亮托底上,影子不够就飘着
        case .icon: Layer(y: 5, radius: 5, light: 0.18, dark: 0.45)
        // 2026-10-20:卡片要"厚度" ⇒ 影子做实一档(浅色跟着提,不然两套观感又分家)
        case .thumb: Layer(y: 9, radius: 10, light: 0.22, dark: 0.52)
        /// 选中卡的"抬起来"(2026-10-19,照 demo `.win.sel .thumb{0 26px 64px rgba(0,0,0,.55)}`):
        /// **大 blur + 更远的 y** ⇒ 影子散得更开、边界更糊 —— 一是"浮起"读得更强,
        /// 二是它从半透明芯片底下透出来时是**渐变**而不是一道硬边(旧 `thumbActive` 小半径
        /// 那次就被读成"芯片被按了一下"✗)
        /// ⚡ 2026-10-19 收成本:`radius 34 → 14`(y 18 → 12)。
        ///   SwiftUI 的阴影是**离屏模糊整块卡**;实时预览 20fps ⇒ 每来一帧都要重糊一次,
        ///   430×280 按 r34 约 2~4ms/帧,正好吃在 16.7ms 预算里(日志:长帧 1.0% → 2.6%)。
        ///   "抬起来"的观感主要由 **y 偏移 + 透明度** 承担,不是 blur 半径 ⇒ 收小几乎无损 ✓
        case .thumbLift: Layer(y: 16, radius: 18, light: 0.30, dark: 0.66)
        // 〔史·2026-10-20 同日删除〕`thumbContact` / `thumbContactIdle`(贴身接触影):
        //   用户实机评「意义不大」⇒ 撤。卡片影子**只留一层** ✓
        }
    }
}

extension View {
    /// 投影。`active == false` 时**参数归零**(而不是拿掉这个修饰符)——
    ///
    /// 2026-09-15 定稿(用户口径:**帧率优先**):SwiftUI 的 `.shadow(...)` 会给整棵子树做一次
    /// 离屏光栅化,11 个图标就是 11 次 ✗。实测(同一台机器、同一块屏、只改这一处):
    /// `[打卡] … 开窗`(首帧渲染)从典型 **18–30ms** 降到 **10–13ms**,从"超过一帧"进到"一帧以内" ✓。
    /// 现在只让**选中的那一颗**带投影(1 次而不是 N 次)。
    ///
    /// 为什么用"参数归零"而不是 `if`:**修饰符链必须保持同一条**。图标格子的选中态每次 Tab 都在变,
    /// 用条件包裹会改变视图身份,把选中弹簧的动画打断 ✗;改数值不会。
    func elevation(_ level: PanelElevation, active: Bool = true) -> some View {
        let s = level.shadow
        return shadow(color: active ? s.color : .clear,
                      radius: active ? s.radius : 0,
                      y: active ? s.y : 0)
    }

    /// 预览卡光学交叉淡化 + 景深呼吸过渡（Scheme A: Optical Crossfade + Depth Breath）。
    ///
    /// - 从容切窗（间隔 ≥150ms）：新卡 `easeOutQuad` 迅速显影、旧卡 `easeInQuad` 前半段保实再溶出，
    ///   全程叠加总不透明度 ≥94%，彻底消除中段透底闪屏与非等比拉伸/模糊；
    /// - 快速连扫（间隔 <150ms）：自动切回 100% 实卡直跟，绝不反复把新卡压回 0 引发频闪；
    /// - 协调器不含 `@Published` 属性，过渡期间零多余 SwiftUI 重绘。
    func cardOpticalSwap(
        box: CGSize,
        wid: CGWindowID,
        sessionToken: Int,
        cornerRadius: CGFloat,
        anchor: UnitPoint = .center,
        isHidden: Bool = false,
        isMinimized: Bool = false,
        allowGhost: Bool = true,
        shadowLevel: PanelElevation = .thumbLift,
        imageForWindow: @escaping (CGWindowID, CGSize) -> CGImage?
    ) -> some View {
        modifier(
            CardOpticalSwapModifier(
                box: box,
                wid: wid,
                sessionToken: sessionToken,
                cornerRadius: cornerRadius,
                anchor: anchor,
                isHidden: isHidden,
                isMinimized: isMinimized,
                allowGhost: allowGhost,
                shadowLevel: shadowLevel,
                imageForWindow: imageForWindow
            )
        )
    }
}

/// Hardware Render-Server `CALayer` fluid aperture card — renders inside a session-fixed canvas
/// and drives `position`, `bounds`, `cornerRadius`, `shadowPath`, and proportional `resizeAspectFill`
/// via one unified critically-damped `CASpringAnimation` around center anchor `(0.5, 0.5)`
/// (`0.00ms/frame` Main Thread CPU after frame 0; zero SwiftUI `.offset` fight with `NSViewRepresentable`).
struct FluidApertureCardView: NSViewRepresentable {
    let canvasSize: CGSize
    let targetRect: CGRect
    var visualScale: CGFloat = 1.0
    let cornerRadius: CGFloat
    let shadowLevel: PanelElevation
    let isHidden: Bool
    let isMinimized: Bool
    let isActive: Bool
    let animateMorph: Bool
    let snapEpoch: Int
    let staticImage: CGImage?
    let liveFrame: CGImage?
    let fallbackIcon: NSImage?
    let contentScale: CGFloat
    var canvasAnchorTop: Bool = false

    func makeNSView(context: Context) -> FluidApertureHostView {
        let view = FluidApertureHostView()
        view.update(
            canvasSize: canvasSize,
            targetRect: targetRect,
            visualScale: visualScale,
            cornerRadius: cornerRadius,
            shadowLevel: shadowLevel,
            isHidden: isHidden,
            isMinimized: isMinimized,
            isActive: isActive,
            animateMorph: animateMorph,
            snapEpoch: snapEpoch,
            staticImage: staticImage,
            liveFrame: liveFrame,
            fallbackIcon: fallbackIcon,
            contentScale: contentScale,
            canvasAnchorTop: canvasAnchorTop
        )
        return view
    }

    func updateNSView(_ nsView: FluidApertureHostView, context: Context) {
        nsView.update(
            canvasSize: canvasSize,
            targetRect: targetRect,
            visualScale: visualScale,
            cornerRadius: cornerRadius,
            shadowLevel: shadowLevel,
            isHidden: isHidden,
            isMinimized: isMinimized,
            isActive: isActive,
            animateMorph: animateMorph,
            snapEpoch: snapEpoch,
            staticImage: staticImage,
            liveFrame: liveFrame,
            fallbackIcon: fallbackIcon,
            contentScale: contentScale,
            canvasAnchorTop: canvasAnchorTop
        )
    }
}

final class FluidApertureHostView: NSView {
    private let rootLayer = CALayer()
    private let shadowLayer = CALayer()
    private let clipLayer = CALayer()
    private let shotLayer = CALayer()
    private let liveLayer = CALayer()
    private let fallbackLayer = CALayer()

    private var lastCanvasSize: CGSize = .zero
    private var lastTargetPosition: CGPoint = .zero
    private var lastTargetSize: CGSize = .zero
    private var lastSnapEpoch: Int = -1
    private var hasInitialized = false
    private var lastStaticID: ObjectIdentifier? = nil
    private var lastLiveID: ObjectIdentifier? = nil
    private var lastFallbackID: ObjectIdentifier? = nil
    private var lastDark: Bool? = nil
    private var lastHidden = false
    private var lastMinimized = false
    private var lastActive = true
    private var lastShadowLevel: PanelElevation? = nil
    private var lastCornerRadius: CGFloat = -1
    private var lastScale: CGFloat = 0
    private var currentShadowLevel: PanelElevation = .thumbLift
    private var currentHidden = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        rootLayer.masksToBounds = false
        layer = rootLayer
        wantsLayer = true
        clipsToBounds = false

        shadowLayer.masksToBounds = false
        shadowLayer.backgroundColor = nil
        shadowLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        shadowLayer.shadowColor = NSColor.black.cgColor

        clipLayer.masksToBounds = true
        clipLayer.cornerCurve = .continuous
        clipLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)

        shotLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        shotLayer.position = .zero
        shotLayer.contentsGravity = .resizeAspectFill
        shotLayer.magnificationFilter = .trilinear
        shotLayer.minificationFilter = .trilinear

        liveLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        liveLayer.position = .zero
        liveLayer.contentsGravity = .resizeAspectFill
        liveLayer.magnificationFilter = .linear
        liveLayer.minificationFilter = .linear

        fallbackLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        fallbackLayer.position = .zero
        fallbackLayer.contentsGravity = .resizeAspect
        fallbackLayer.opacity = 0.35

        clipLayer.addSublayer(shotLayer)
        clipLayer.addSublayer(liveLayer)
        clipLayer.addSublayer(fallbackLayer)
        rootLayer.addSublayer(shadowLayer)
        rootLayer.addSublayer(clipLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        // `clipLayer`/`shadowLayer` 的 `position` 与 `bounds` 完全由 `update(...)` 在固定画布坐标系中管理，
        // 这里绝不重置 `position`，避免 AppKit 布局打断 Render Server 正在推进的位移动画 ✓
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceAndShadow(force: true)
    }

    static func makeSpring(keyPath: String, from: Any, to: Any) -> CASpringAnimation {
        let spec = PanelMotion.slideSpring
        let omega = 2.0 * Double.pi / max(spec.response, 0.01)
        let anim = CASpringAnimation(keyPath: keyPath)
        anim.mass = 1.0
        anim.stiffness = CGFloat(omega * omega)
        anim.damping = CGFloat(2.0 * spec.dampingFraction * omega)
        anim.initialVelocity = 0
        anim.fromValue = from
        anim.toValue = to
        anim.duration = anim.settlingDuration
        anim.fillMode = .backwards
        return anim
    }

    private func applyAppearanceAndShadow(force: Bool = false) {
        guard force
            || lastDark == nil
            || currentShadowLevel != lastShadowLevel
            || currentHidden != lastHidden else {
            return
        }
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        lastDark = isDark
        lastShadowLevel = currentShadowLevel
        lastHidden = currentHidden

        var bgCG = NSColor(white: isDark ? 0.17 : 0.93, alpha: 1).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            bgCG = NSColor(PanelColors.thumbBg).cgColor
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clipLayer.backgroundColor = bgCG
        if currentHidden {
            shadowLayer.shadowOpacity = 0
        } else {
            let s = currentShadowLevel.shadow
            shadowLayer.shadowColor = NSColor.black.cgColor
            shadowLayer.shadowOpacity = Float(isDark ? s.dark : s.light)
            shadowLayer.shadowRadius = s.radius
            shadowLayer.shadowOffset = CGSize(width: 0, height: -s.y)
        }
        CATransaction.commit()
    }

    func update(
        canvasSize: CGSize,
        targetRect: CGRect,
        visualScale: CGFloat,
        cornerRadius: CGFloat,
        shadowLevel: PanelElevation,
        isHidden: Bool,
        isMinimized: Bool,
        isActive: Bool,
        animateMorph: Bool,
        snapEpoch: Int,
        staticImage: CGImage?,
        liveFrame: CGImage?,
        fallbackIcon: NSImage?,
        contentScale: CGFloat,
        canvasAnchorTop: Bool = false
    ) {
        currentShadowLevel = shadowLevel
        currentHidden = isHidden

        if isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rootLayer.removeAllAnimations()
            shadowLayer.removeAllAnimations()
            clipLayer.removeAllAnimations()
            shotLayer.removeAllAnimations()
            liveLayer.removeAllAnimations()
            rootLayer.opacity = 0
            shadowLayer.shadowOpacity = 0
            shotLayer.contents = nil
            liveLayer.contents = nil
            fallbackLayer.contents = nil
            shotLayer.isHidden = true
            liveLayer.isHidden = true
            fallbackLayer.isHidden = true
            CATransaction.commit()
            lastStaticID = nil
            lastLiveID = nil
            lastFallbackID = nil
            lastHidden = true
            hasInitialized = false
            return
        }

        let wasHidden = lastHidden
        let scale = contentScale > 0
            ? contentScale
            : (window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        let scaleChanged = abs(scale - lastScale) > 0.01
        if scaleChanged {
            lastScale = scale
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rootLayer.contentsScale = scale
            shadowLayer.contentsScale = scale
            clipLayer.contentsScale = scale
            shotLayer.contentsScale = scale
            liveLayer.contentsScale = scale
            fallbackLayer.contentsScale = scale
            CATransaction.commit()
        }

        applyAppearanceAndShadow(force: wasHidden)

        let vScale = max(visualScale, 0.1)
        let w = max(targetRect.width * vScale, 1)
        let h = max(targetRect.height * vScale, 1)
        let canvasH = max(canvasSize.height, 1)
        let swiftUICenterY = targetRect.maxY - h / 2
        let targetPosition = CGPoint(x: targetRect.midX, y: canvasH - swiftUICenterY)

        let staticID = staticImage.map { ObjectIdentifier($0) }
        let liveID = liveFrame.map { ObjectIdentifier($0) }
        let hasAnyImage = (staticImage != nil || liveFrame != nil)
        let fallbackID = hasAnyImage ? nil : fallbackIcon.map { ObjectIdentifier($0) }
        let iconSide = min(w, h) * 0.35
        let fallbackBounds = CGRect(origin: .zero, size: CGSize(width: iconSide, height: iconSide))
        let contentOpacity: Float = isMinimized ? 0.85 : (isActive ? 1.0 : 0.86)
        let sizeChanged = abs(w - lastTargetSize.width) > 0.5 || abs(h - lastTargetSize.height) > 0.5
        let posChanged = abs(targetPosition.x - lastTargetPosition.x) > 0.5 || abs(targetPosition.y - lastTargetPosition.y) > 0.5

        if staticID != lastStaticID
            || liveID != lastLiveID
            || fallbackID != lastFallbackID
            || isMinimized != lastMinimized
            || isActive != lastActive
            || wasHidden
            || (!hasAnyImage && (sizeChanged || scaleChanged)) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if wasHidden || rootLayer.opacity < 1 {
                rootLayer.opacity = 1
            }
            if staticID != lastStaticID {
                shotLayer.contents = staticImage
                lastStaticID = staticID
            }
            if liveID != lastLiveID {
                liveLayer.contents = liveFrame
                lastLiveID = liveID
            }
            if hasAnyImage {
                fallbackLayer.isHidden = true
                if fallbackLayer.contents != nil {
                    fallbackLayer.contents = nil
                }
                lastFallbackID = nil
                // 与 WindowThumb / DockThumbCard 保持严格互斥：实时帧就位后立刻隐藏静帧底图，
                // 避免半透明窗口或圆角抗锯齿边透出陈旧静帧并减半合成器过绘 ✓
                shotLayer.isHidden = (liveFrame != nil || staticImage == nil)
                liveLayer.isHidden = (liveFrame == nil)
                shotLayer.opacity = contentOpacity
                liveLayer.opacity = contentOpacity
            } else {
                shotLayer.isHidden = true
                liveLayer.isHidden = true
                fallbackLayer.isHidden = (fallbackIcon == nil)
                if fallbackID != lastFallbackID || scaleChanged {
                    fallbackLayer.contents = fallbackIcon?.layerContents(forContentsScale: scale)
                    lastFallbackID = fallbackID
                }
                fallbackLayer.bounds = fallbackBounds
                fallbackLayer.opacity = 0.35 * contentOpacity
            }
            CATransaction.commit()
            lastMinimized = isMinimized
            lastActive = isActive
        }

        let targetBounds = CGRect(x: -w / 2, y: -h / 2, width: w, height: h)
        let r = max(0, min(cornerRadius * vScale, min(w, h) / 2))
        let targetImgBounds = CGRect(origin: .zero, size: CGSize(width: w + 6, height: h + 6))

        let shouldSnap = !hasInitialized || snapEpoch != lastSnapEpoch || !animateMorph || MotionPolicy.reduced
        let radiusChanged = abs(r - lastCornerRadius) > 0.5

        if shouldSnap {
            if !hasInitialized || snapEpoch != lastSnapEpoch || posChanged || sizeChanged || radiusChanged || wasHidden {
                let targetPath = CGPath(roundedRect: targetBounds, cornerWidth: r, cornerHeight: r, transform: nil)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                clipLayer.removeAnimation(forKey: "aperturePosition")
                clipLayer.removeAnimation(forKey: "apertureBounds")
                clipLayer.removeAnimation(forKey: "apertureRadius")
                shadowLayer.removeAnimation(forKey: "aperturePosition")
                shadowLayer.removeAnimation(forKey: "apertureBounds")
                shadowLayer.removeAnimation(forKey: "aperturePath")
                shotLayer.removeAnimation(forKey: "imgBounds")
                liveLayer.removeAnimation(forKey: "imgBounds")

                clipLayer.position = targetPosition
                clipLayer.bounds = targetBounds
                clipLayer.cornerRadius = r
                shadowLayer.position = targetPosition
                shadowLayer.bounds = targetBounds
                shadowLayer.shadowPath = targetPath
                shotLayer.bounds = targetImgBounds
                liveLayer.bounds = targetImgBounds
                CATransaction.commit()
            }
        } else if posChanged || sizeChanged || radiusChanged {
            let targetPath = CGPath(roundedRect: targetBounds, cornerWidth: r, cornerHeight: r, transform: nil)
            var fromPos = clipLayer.presentation()?.position ?? clipLayer.position
            if abs(canvasSize.width - lastCanvasSize.width) > 0.5, lastCanvasSize.width > 0 {
                fromPos.x += (canvasSize.width - lastCanvasSize.width) / 2
            }
            if canvasAnchorTop, abs(canvasSize.height - lastCanvasSize.height) > 0.5, lastCanvasSize.height > 0 {
                fromPos.y += (canvasSize.height - lastCanvasSize.height)
            }
            let fromBounds = clipLayer.presentation()?.bounds ?? clipLayer.bounds
            let fromPath = shadowLayer.presentation()?.shadowPath ?? shadowLayer.shadowPath ?? targetPath
            let fromR = clipLayer.presentation()?.cornerRadius ?? clipLayer.cornerRadius

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            clipLayer.position = targetPosition
            clipLayer.bounds = targetBounds
            clipLayer.cornerRadius = r
            shadowLayer.position = targetPosition
            shadowLayer.bounds = targetBounds
            shadowLayer.shadowPath = targetPath
            shotLayer.bounds = targetImgBounds
            liveLayer.bounds = targetImgBounds
            CATransaction.commit()

            if hypot(fromPos.x - targetPosition.x, fromPos.y - targetPosition.y) > 0.1 {
                clipLayer.add(
                    Self.makeSpring(keyPath: "position", from: NSValue(point: fromPos), to: NSValue(point: targetPosition)),
                    forKey: "aperturePosition"
                )
                shadowLayer.add(
                    Self.makeSpring(keyPath: "position", from: NSValue(point: fromPos), to: NSValue(point: targetPosition)),
                    forKey: "aperturePosition"
                )
            }
            if abs(fromBounds.width - w) > 0.1 || abs(fromBounds.height - h) > 0.1 {
                clipLayer.add(
                    Self.makeSpring(keyPath: "bounds", from: NSValue(rect: fromBounds), to: NSValue(rect: targetBounds)),
                    forKey: "apertureBounds"
                )
                shadowLayer.add(
                    Self.makeSpring(keyPath: "bounds", from: NSValue(rect: fromBounds), to: NSValue(rect: targetBounds)),
                    forKey: "apertureBounds"
                )
                shadowLayer.add(
                    Self.makeSpring(keyPath: "shadowPath", from: fromPath, to: targetPath),
                    forKey: "aperturePath"
                )

                let fromImgW = max(fromBounds.width, targetBounds.width) + 6
                let fromImgH = max(fromBounds.height, targetBounds.height) + 6
                if fromImgW > targetImgBounds.width + 0.5 || fromImgH > targetImgBounds.height + 0.5 {
                    let fromImgBounds = CGRect(origin: .zero, size: CGSize(width: fromImgW, height: fromImgH))
                    shotLayer.add(
                        Self.makeSpring(keyPath: "bounds", from: NSValue(rect: fromImgBounds), to: NSValue(rect: targetImgBounds)),
                        forKey: "imgBounds"
                    )
                    liveLayer.add(
                        Self.makeSpring(keyPath: "bounds", from: NSValue(rect: fromImgBounds), to: NSValue(rect: targetImgBounds)),
                        forKey: "imgBounds"
                    )
                } else {
                    shotLayer.removeAnimation(forKey: "imgBounds")
                    liveLayer.removeAnimation(forKey: "imgBounds")
                }
            }
            if abs(fromR - r) > 0.1 {
                clipLayer.add(
                    Self.makeSpring(keyPath: "cornerRadius", from: fromR, to: r),
                    forKey: "apertureRadius"
                )
            }
        }

        hasInitialized = true
        lastCanvasSize = canvasSize
        lastTargetPosition = targetPosition
        lastTargetSize = CGSize(width: w, height: h)
        lastSnapEpoch = snapEpoch
        lastCornerRadius = r
    }
}

/// Hardware Render-Server `CALayer` slide host for SwiftUI chips / rails inside a fixed canvas.
/// Isolates inner SwiftUI updates (`rootView` swaps with zero animation so `Text` never detaches
/// into floating crossfade ghosts) while driving translation, opacity, and horizontal scale with
/// the exact same `FluidApertureHostView.makeSpring` `CASpringAnimation` as the preview card.
/// When `morphsWidth` is true, smoothly interpolates container width in lockstep via native SwiftUI
/// `_FrameLayout` animation around `horizontalAnchor` (`.trailing` / `.leading` / `.center`) without
/// running a 120Hz Swift `Animatable` closure rebuild or squishing icons/capsule caps.
struct FluidSlideHost<Content: View>: NSViewRepresentable {
    let canvasSize: CGSize
    let targetRect: CGRect
    var targetOpacity: Double = 1.0
    var targetScaleX: CGFloat = 1.0
    var isInteractive: Bool = true
    let animate: Bool
    let snapEpoch: Int
    var canvasAnchorTop: Bool = false
    var horizontalAnchor: HorizontalAlignment = .center
    var morphsWidth: Bool = false
    var hitWidth: CGFloat? = nil
    let content: () -> Content

    init(
        canvasSize: CGSize,
        targetRect: CGRect,
        targetOpacity: Double = 1.0,
        targetScaleX: CGFloat = 1.0,
        isInteractive: Bool = true,
        animate: Bool,
        snapEpoch: Int,
        canvasAnchorTop: Bool = false,
        horizontalAnchor: HorizontalAlignment = .center,
        morphsWidth: Bool = false,
        hitWidth: CGFloat? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.canvasSize = canvasSize
        self.targetRect = targetRect
        self.targetOpacity = targetOpacity
        self.targetScaleX = targetScaleX
        self.isInteractive = isInteractive
        self.animate = animate
        self.snapEpoch = snapEpoch
        self.canvasAnchorTop = canvasAnchorTop
        self.horizontalAnchor = horizontalAnchor
        self.morphsWidth = morphsWidth
        self.hitWidth = hitWidth
        self.content = content
    }

    func makeNSView(context: Context) -> FluidSlideHostView<Content> {
        let view = FluidSlideHostView(content: content, morphsWidth: morphsWidth)
        view.update(
            canvasSize: canvasSize,
            targetRect: targetRect,
            targetOpacity: targetOpacity,
            targetScaleX: targetScaleX,
            isInteractive: isInteractive,
            animate: animate,
            snapEpoch: snapEpoch,
            canvasAnchorTop: canvasAnchorTop,
            horizontalAnchor: horizontalAnchor,
            hitWidth: hitWidth,
            content: content
        )
        return view
    }

    func updateNSView(_ nsView: FluidSlideHostView<Content>, context: Context) {
        nsView.update(
            canvasSize: canvasSize,
            targetRect: targetRect,
            targetOpacity: targetOpacity,
            targetScaleX: targetScaleX,
            isInteractive: isInteractive,
            animate: animate,
            snapEpoch: snapEpoch,
            canvasAnchorTop: canvasAnchorTop,
            horizontalAnchor: horizontalAnchor,
            hitWidth: hitWidth,
            content: content
        )
    }
}

final class FluidSlideHostView<Content: View>: NSView {
    private static var shadowPad: CGFloat { 12 }

    private struct PaddedRoot: View {
        let content: () -> Content
        let targetWidth: CGFloat
        let slotWidth: CGFloat
        let height: CGFloat
        let pad: CGFloat
        let horizontalAnchor: HorizontalAlignment
        let morphsWidth: Bool
        let widthAnimation: Animation?
        let snapEpoch: Int

        private var alignment: Alignment {
            switch horizontalAnchor {
            case .leading: return .topLeading
            case .trailing: return .topTrailing
            default: return .top
            }
        }

        var body: some View {
            Group {
                if morphsWidth {
                    content()
                        .frame(width: targetWidth, height: height, alignment: alignment)
                        .animation(widthAnimation, value: targetWidth)
                        .id(snapEpoch)
                } else {
                    content()
                        .frame(width: targetWidth, height: height, alignment: alignment)
                }
            }
            .frame(width: slotWidth, height: height, alignment: alignment)
            .padding(pad)
        }
    }

    private let morphsWidth: Bool
    private let hostingView: NSHostingView<PaddedRoot>
    private var hasInitialized = false
    private var lastSnapEpoch = -1
    private var lastCanvasSize: CGSize = .zero
    private var lastPaddedOrigin: CGPoint = .zero
    private var lastPaddedSize: CGSize = .zero
    private var lastHitRect: CGRect = .zero
    private var lastOpacity: Float = 1
    private var lastScaleX: CGFloat = 1
    private var lastHorizontalAnchor: HorizontalAlignment = .center
    private var highWaterWidth: CGFloat = 0
    private var isInteractive = true

    init(content: @escaping () -> Content, morphsWidth: Bool) {
        self.morphsWidth = morphsWidth
        self.hostingView = NSHostingView(
            rootView: PaddedRoot(
                content: content,
                targetWidth: 1,
                slotWidth: 1,
                height: 1,
                pad: Self.shadowPad,
                horizontalAnchor: .center,
                morphsWidth: morphsWidth,
                widthAnimation: nil,
                snapEpoch: -1
            )
        )
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        clipsToBounds = false

        hostingView.wantsLayer = true
        hostingView.clipsToBounds = false
        hostingView.layer?.masksToBounds = false
        hostingView.sizingOptions = []
        addSubview(hostingView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isInteractive, lastOpacity > 0.01 else { return nil }
        let local = convert(point, from: superview)
        guard lastHitRect.contains(local) else { return nil }
        return super.hitTest(point)
    }

    private static func anchorX(
        originX: CGFloat,
        paddedWidth: CGFloat,
        pad: CGFloat,
        anchor: HorizontalAlignment
    ) -> CGFloat {
        switch anchor {
        case .leading:
            return originX + pad
        case .trailing:
            return originX + paddedWidth - pad
        default:
            return originX + paddedWidth / 2
        }
    }

    func update(
        canvasSize: CGSize,
        targetRect: CGRect,
        targetOpacity: Double,
        targetScaleX: CGFloat,
        isInteractive: Bool,
        animate: Bool,
        snapEpoch: Int,
        canvasAnchorTop: Bool,
        horizontalAnchor: HorizontalAlignment,
        hitWidth: CGFloat?,
        content: @escaping () -> Content
    ) {
        self.isInteractive = isInteractive
        let pad = Self.shadowPad
        let canvasH = max(canvasSize.height, 1)
        let w = max(targetRect.width, 1)
        let h = max(targetRect.height, 1)
        let shouldSnap = !hasInitialized
            || snapEpoch != lastSnapEpoch
            || horizontalAnchor != lastHorizontalAnchor
            || !animate
            || MotionPolicy.reduced

        if !hasInitialized || snapEpoch != lastSnapEpoch || horizontalAnchor != lastHorizontalAnchor {
            highWaterWidth = w
        } else if morphsWidth {
            highWaterWidth = max(highWaterWidth, w)
        } else {
            highWaterWidth = w
        }

        let slotWidth = morphsWidth ? max(highWaterWidth, w) : w
        let effectiveHitW = max(hitWidth ?? w, w)
        let hitMinX: CGFloat = switch horizontalAnchor {
        case .leading:
            targetRect.minX
        case .trailing:
            targetRect.maxX - effectiveHitW
        default:
            targetRect.midX - effectiveHitW / 2
        }
        let hitRect = CGRect(x: hitMinX, y: canvasH - targetRect.maxY, width: effectiveHitW, height: h)
        let hostingOriginX: CGFloat = switch horizontalAnchor {
        case .leading:
            targetRect.minX
        case .trailing:
            targetRect.maxX - slotWidth
        default:
            targetRect.midX - slotWidth / 2
        }
        let hostingRect = CGRect(x: hostingOriginX, y: hitRect.minY, width: slotWidth, height: h)
        let paddedFrame = hostingRect.insetBy(dx: -pad, dy: -pad)
        let paddedOrigin = paddedFrame.origin
        let paddedSize = paddedFrame.size
        let clampedOpacity = Float(min(max(targetOpacity, 0), 1))
        let clampedScaleX = max(targetScaleX, 0.01)

        // 子 `NSHostingView` 拥有独立空事务：`Text` 文案替换严格在胶囊内部原地完成，不拆分悬空残影；
        // 启用 `morphsWidth` 时仅由 SwiftUI 原生 `_FrameLayout` 沿同一 `slideSpring` 驱动宽度形变 ✓
        let widthAnim: Animation? = (morphsWidth && !shouldSnap) ? PanelMotion.fluidMorphAnimation : nil
        hostingView.rootView = PaddedRoot(
            content: content,
            targetWidth: w,
            slotWidth: slotWidth,
            height: h,
            pad: pad,
            horizontalAnchor: horizontalAnchor,
            morphsWidth: morphsWidth,
            widthAnimation: widthAnim,
            snapEpoch: snapEpoch
        )
        lastHitRect = hitRect

        guard let hostingLayer = hostingView.layer else {
            hostingView.frame = paddedFrame
            return
        }

        let geomChanged = abs(paddedOrigin.x - lastPaddedOrigin.x) > 0.5
            || abs(paddedOrigin.y - lastPaddedOrigin.y) > 0.5
            || abs(paddedSize.width - lastPaddedSize.width) > 0.5
            || abs(paddedSize.height - lastPaddedSize.height) > 0.5
        let opacityChanged = abs(clampedOpacity - lastOpacity) > 0.005
        let scaleChanged = abs(clampedScaleX - lastScaleX) > 0.005
        let targetTransform = abs(clampedScaleX - 1) < 0.001
            ? CATransform3DIdentity
            : CATransform3DMakeScale(clampedScaleX, 1, 1)

        if shouldSnap {
            if !hasInitialized || snapEpoch != lastSnapEpoch || horizontalAnchor != lastHorizontalAnchor || geomChanged || opacityChanged || scaleChanged {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                hostingLayer.removeAnimation(forKey: "slideTx")
                hostingLayer.removeAnimation(forKey: "slideTy")
                hostingLayer.removeAnimation(forKey: "slideOpacity")
                hostingLayer.removeAnimation(forKey: "slideScaleX")
                hostingView.frame = paddedFrame
                hostingLayer.opacity = clampedOpacity
                hostingLayer.transform = targetTransform
                CATransaction.commit()
            }
        } else if geomChanged || opacityChanged || scaleChanged {
            let pres = hostingLayer.presentation()
            let curTx = (pres?.value(forKeyPath: "transform.translation.x") as? CGFloat) ?? 0
            let curTy = (pres?.value(forKeyPath: "transform.translation.y") as? CGFloat) ?? 0
            let curOpacity = pres?.opacity ?? hostingLayer.opacity
            let curScaleX = (pres?.value(forKeyPath: "transform.scale.x") as? CGFloat) ?? lastScaleX

            var oldAnchorX = Self.anchorX(
                originX: lastPaddedOrigin.x + curTx,
                paddedWidth: lastPaddedSize.width,
                pad: pad,
                anchor: horizontalAnchor
            )
            var oldTopY = lastPaddedOrigin.y + curTy + lastPaddedSize.height
            if abs(canvasSize.width - lastCanvasSize.width) > 0.5, lastCanvasSize.width > 0 {
                switch horizontalAnchor {
                case .leading:
                    break
                case .trailing:
                    oldAnchorX += (canvasSize.width - lastCanvasSize.width)
                default:
                    oldAnchorX += (canvasSize.width - lastCanvasSize.width) / 2
                }
            }
            if canvasAnchorTop, abs(canvasSize.height - lastCanvasSize.height) > 0.5, lastCanvasSize.height > 0 {
                oldTopY += (canvasSize.height - lastCanvasSize.height)
            }
            let newAnchorX = Self.anchorX(
                originX: paddedOrigin.x,
                paddedWidth: paddedSize.width,
                pad: pad,
                anchor: horizontalAnchor
            )
            let newTopY = paddedOrigin.y + paddedSize.height
            let startTx = oldAnchorX - newAnchorX
            let startTy = oldTopY - newTopY

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostingView.frame = paddedFrame
            hostingLayer.opacity = clampedOpacity
            hostingLayer.transform = targetTransform
            CATransaction.commit()

            if abs(startTx) > 0.1 {
                hostingLayer.add(
                    FluidApertureHostView.makeSpring(keyPath: "transform.translation.x", from: startTx, to: CGFloat(0)),
                    forKey: "slideTx"
                )
            }
            if abs(startTy) > 0.1 {
                hostingLayer.add(
                    FluidApertureHostView.makeSpring(keyPath: "transform.translation.y", from: startTy, to: CGFloat(0)),
                    forKey: "slideTy"
                )
            }
            if abs(curOpacity - clampedOpacity) > 0.005 {
                hostingLayer.add(
                    FluidApertureHostView.makeSpring(keyPath: "opacity", from: curOpacity, to: clampedOpacity),
                    forKey: "slideOpacity"
                )
            }
            if abs(curScaleX - clampedScaleX) > 0.005 {
                hostingLayer.add(
                    FluidApertureHostView.makeSpring(keyPath: "transform.scale.x", from: curScaleX, to: clampedScaleX),
                    forKey: "slideScaleX"
                )
            }
        }

        hasInitialized = true
        lastSnapEpoch = snapEpoch
        lastCanvasSize = canvasSize
        lastPaddedOrigin = paddedOrigin
        lastPaddedSize = paddedSize
        lastOpacity = clampedOpacity
        lastScaleX = clampedScaleX
        lastHorizontalAnchor = horizontalAnchor
    }
}

private final class CardOpticalCoordinator: ObservableObject {
    var policy = CardOpticalSwapPolicy()
    var lastSessionToken: Int? = nil
    weak var hostView: CardOpticalGhostHostView?

    func updateCurrentBoxIfIdle(wid: CGWindowID, box: CGSize) {
        policy.updateCurrentBoxIfMatching(wid: wid, box: box)
    }

    func stageGhost(
        image: CGImage?,
        box: CGSize,
        hostBox: CGSize,
        cornerRadius: CGFloat,
        anchor: UnitPoint,
        shadowLevel: PanelElevation,
        startOpacity: Double,
        startScale: CGFloat
    ) {
        hostView?.stageGhost(
            image: image,
            box: box,
            hostBox: hostBox,
            cornerRadius: cornerRadius,
            anchor: anchor,
            shadowLevel: shadowLevel,
            startOpacity: startOpacity,
            startScale: startScale
        )
    }

    func startStagedGhostAnimation(duration: Double, endScale: CGFloat) {
        hostView?.startStagedGhostAnimation(duration: duration, endScale: endScale)
    }

    func clearAllGhosts() {
        hostView?.clearAllGhosts()
    }
}

private struct CardOpticalSwapModifier: ViewModifier {
    let box: CGSize
    let wid: CGWindowID
    let sessionToken: Int
    let cornerRadius: CGFloat
    let anchor: UnitPoint
    let isHidden: Bool
    let isMinimized: Bool
    let allowGhost: Bool
    let shadowLevel: PanelElevation
    let imageForWindow: (CGWindowID, CGSize) -> CGImage?

    @StateObject private var coordinator = CardOpticalCoordinator()
    @State private var inOpacity: Double = 1
    @State private var inScale: CGFloat = 1
    @State private var inOpacityAnim: Animation? = nil
    @State private var inScaleAnim: Animation? = nil
    @State private var swapToken: Int = 0

    func body(content: Content) -> some View {
        content
            .scaleEffect(inScale, anchor: .center)
            .animation(inScaleAnim, value: inScale)
            .opacity(inOpacity)
            .animation(inOpacityAnim, value: inOpacity)
            .background(alignment: .center) {
                if allowGhost {
                    CardOpticalGhostView(coordinator: coordinator)
                        .allowsHitTesting(false)
                }
            }
            .onAppear { resetSession() }
            .onDisappear { clearAll() }
            .onChange(of: sessionToken) { _, _ in resetSession() }
            .onChange(of: isHidden) { _, hidden in handleHiddenChange(hidden) }
            .onChange(of: wid) { _, _ in handleWindowChange() }
            .onChange(of: box) { _, newBox in coordinator.updateCurrentBoxIfIdle(wid: wid, box: newBox) }
    }

    private func resetSession() {
        swapToken &+= 1
        coordinator.lastSessionToken = sessionToken
        if inOpacityAnim != nil { inOpacityAnim = nil }
        if inScaleAnim != nil { inScaleAnim = nil }
        if inOpacity != 1 { inOpacity = 1 }
        if inScale != 1 { inScale = 1 }
        coordinator.clearAllGhosts()
        coordinator.policy.resetSession(
            wid: wid,
            box: box,
            isHidden: isHidden,
            isMinimized: isMinimized
        )
    }

    private func clearAll() {
        swapToken &+= 1
        coordinator.lastSessionToken = nil
        if inOpacityAnim != nil { inOpacityAnim = nil }
        if inScaleAnim != nil { inScaleAnim = nil }
        if inOpacity != 1 { inOpacity = 1 }
        if inScale != 1 { inScale = 1 }
        coordinator.clearAllGhosts()
        coordinator.policy.resetSession(wid: 0, box: .zero, isHidden: true, isMinimized: false)
    }

    private func handleHiddenChange(_ hidden: Bool) {
        if coordinator.lastSessionToken != sessionToken {
            resetSession()
            return
        }
        let action = coordinator.policy.onHiddenChanged(
            hidden,
            wid: wid,
            box: box,
            isMinimized: isMinimized,
            now: CFAbsoluteTimeGetCurrent()
        )
        if hidden {
            snapSolidAndClearGhosts()
            return
        }
        switch action {
        case .none:
            return
        case .instantCut:
            snapSolidAndClearGhosts()
        case .incomingOnly:
            stageAndLaunch(outgoing: nil)
        case .crossfade(let outgoing):
            stageAndLaunch(outgoing: outgoing)
        }
    }

    private func handleWindowChange() {
        if coordinator.lastSessionToken != sessionToken {
            resetSession()
            return
        }
        let action = coordinator.policy.onWindowChange(
            wid: wid,
            box: box,
            isHidden: isHidden,
            isMinimized: isMinimized,
            allowGhost: allowGhost,
            now: CFAbsoluteTimeGetCurrent()
        )
        switch action {
        case .none:
            return
        case .instantCut:
            snapSolidAndClearGhosts()
        case .incomingOnly:
            stageAndLaunch(outgoing: nil)
        case .crossfade(let outgoing):
            stageAndLaunch(outgoing: outgoing)
        }
    }

    private func snapSolidAndClearGhosts() {
        swapToken &+= 1
        if inOpacityAnim != nil { inOpacityAnim = nil }
        if inScaleAnim != nil { inScaleAnim = nil }
        if inOpacity != 1 { inOpacity = 1 }
        if inScale != 1 { inScale = 1 }
        coordinator.clearAllGhosts()
    }

    private func stageAndLaunch(outgoing: CardOpticalSwapPolicy.OutgoingSnapshot?) {
        let reduced = MotionPolicy.reduced
        let inStartScale: CGFloat = reduced ? 1.0 : CardOpticalSwapPolicy.depthScale
        let outEndScale: CGFloat = reduced ? 1.0 : CardOpticalSwapPolicy.outgoingEndScale
        let inDur: Double = reduced
            ? CardOpticalSwapPolicy.reducedDuration
            : CardOpticalSwapPolicy.incomingDuration
        let outDur: Double = reduced
            ? CardOpticalSwapPolicy.reducedDuration
            : CardOpticalSwapPolicy.outgoingDuration

        if let out = outgoing {
            let cg: CGImage? = out.isMinimized ? nil : imageForWindow(out.wid, out.box)
            // 无旧图缓存且非最小化窗：跳过叠化，避免先闪出一帧纯色空底块
            if cg == nil && !out.isMinimized {
                coordinator.policy.markAnimationLaunched()
                snapSolidAndClearGhosts()
                return
            }
            coordinator.stageGhost(
                image: cg,
                box: out.box,
                hostBox: box,
                cornerRadius: cornerRadius,
                anchor: anchor,
                shadowLevel: shadowLevel,
                startOpacity: out.startOpacity,
                startScale: reduced ? 1.0 : out.startScale
            )
        } else {
            coordinator.clearAllGhosts()
        }

        swapToken &+= 1
        let token = swapToken
        inOpacityAnim = nil
        inScaleAnim = nil
        inOpacity = 0
        inScale = inStartScale

        DispatchQueue.main.asyncAfter(deadline: .now() + CardOpticalSwapPolicy.frame0StageDelay) {
            guard token == swapToken, !isHidden else { return }
            coordinator.policy.markAnimationLaunched()
            coordinator.startStagedGhostAnimation(duration: outDur, endScale: outEndScale)
            // 新卡 easeOutQuad 迅速铺实，与旧卡 easeInQuad 互补，全程叠加不透明度 >= 94%
            inOpacityAnim = MotionPolicy.animation(
                .timingCurve(0.25, 0.46, 0.45, 0.94, duration: inDur),
                reduced: CardOpticalSwapPolicy.reducedDuration
            )
            inOpacity = 1
            inScaleAnim = MotionPolicy.animation(
                .timingCurve(0.22, 0.61, 0.36, 1.0, duration: inDur),
                reduced: CardOpticalSwapPolicy.reducedDuration
            )
            inScale = 1
        }
    }
}

private struct CardOpticalGhostView: NSViewRepresentable {
    let coordinator: CardOpticalCoordinator

    func makeNSView(context: Context) -> CardOpticalGhostHostView {
        let view = CardOpticalGhostHostView()
        coordinator.hostView = view
        return view
    }

    func updateNSView(_ nsView: CardOpticalGhostHostView, context: Context) {
        coordinator.hostView = nsView
    }
}

private final class CardOpticalGhostHostView: NSView {
    private struct GhostEntry {
        let layer: CALayer
        let anchor: UnitPoint
    }

    private var stagedGhost: GhostEntry?
    private var stagedStartOpacity: Float = 1
    private var stagedStartScale: CGFloat = 1
    private var activeGhosts: [GhostEntry] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // 正式 layer-hosting NSView（先挂 layer 再开 wantsLayer），避免 AppKit 重置子图层树
        let root = CALayer()
        root.masksToBounds = false
        layer = root
        wantsLayer = true
        clipsToBounds = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        guard bounds.width > 1, bounds.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let staged = stagedGhost {
            reposition(staged, in: bounds.size)
        }
        for entry in activeGhosts {
            reposition(entry, in: bounds.size)
        }
        CATransaction.commit()
    }

    private func reposition(_ entry: GhostEntry, in hostSize: CGSize) {
        let cx = hostSize.width / 2
        let cy = (entry.anchor == .bottom) ? (entry.layer.bounds.height / 2) : (hostSize.height / 2)
        entry.layer.position = CGPoint(x: cx, y: cy)
    }

    func stageGhost(
        image: CGImage?,
        box: CGSize,
        hostBox: CGSize,
        cornerRadius: CGFloat,
        anchor: UnitPoint,
        shadowLevel: PanelElevation,
        startOpacity: Double,
        startScale: CGFloat
    ) {
        guard box.width > 1, box.height > 1 else { return }
        if !wantsLayer { wantsLayer = true }
        guard let root = layer else { return }

        if let oldStaged = stagedGhost {
            Self.removeGhostLayer(oldStaged.layer)
            stagedGhost = nil
        }
        while activeGhosts.count >= 2 {
            let oldest = activeGhosts.removeFirst()
            Self.removeGhostLayer(oldest.layer)
        }

        let container = CALayer()
        container.bounds = CGRect(origin: .zero, size: box)
        container.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        let refSize = (bounds.width > 1 && bounds.height > 1) ? bounds.size : hostBox
        let cx = refSize.width / 2
        let cy = (anchor == .bottom) ? (box.height / 2) : (refSize.height / 2)
        container.position = CGPoint(x: cx, y: cy)
        container.opacity = Float(startOpacity)

        let scaleFactor = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        container.contentsScale = scaleFactor

        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        var bgCG = NSColor(white: isDark ? 0.17 : 0.93, alpha: 1).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            bgCG = NSColor(PanelColors.thumbBg).cgColor
        }

        let s = shadowLevel.shadow
        container.shadowColor = NSColor.black.cgColor
        container.shadowOpacity = Float(isDark ? s.dark : s.light)
        container.shadowRadius = s.radius
        container.shadowOffset = CGSize(width: 0, height: -s.y)
        container.shadowPath = CGPath(
            roundedRect: container.bounds,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )
        container.transform = CATransform3DMakeScale(startScale, startScale, 1)

        let clipLayer = CALayer()
        clipLayer.frame = container.bounds
        clipLayer.cornerRadius = cornerRadius
        clipLayer.cornerCurve = .continuous
        clipLayer.masksToBounds = true
        clipLayer.backgroundColor = bgCG

        if let image {
            let imgLayer = CALayer()
            imgLayer.frame = CGRect(x: -3, y: -3, width: box.width + 6, height: box.height + 6)
            imgLayer.contents = image
            imgLayer.contentsGravity = .resizeAspectFill
            imgLayer.magnificationFilter = .trilinear
            imgLayer.minificationFilter = .trilinear
            imgLayer.contentsScale = scaleFactor
            clipLayer.addSublayer(imgLayer)
        }

        container.addSublayer(clipLayer)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.addSublayer(container)
        CATransaction.commit()

        stagedGhost = GhostEntry(layer: container, anchor: anchor)
        stagedStartOpacity = Float(startOpacity)
        stagedStartScale = startScale
    }

    func startStagedGhostAnimation(duration: Double, endScale: CGFloat) {
        guard let entry = stagedGhost else { return }
        stagedGhost = nil
        activeGhosts.append(entry)
        let ghost = entry.layer

        // 旧卡采用 easeInQuad 退隐：前半段稳住不透明承托新卡铺底，后半段平滑溶出，杜绝中段透底闪屏
        let fadeTiming = CAMediaTimingFunction(controlPoints: 0.55, 0.085, 0.68, 0.53)
        let scaleTiming = CAMediaTimingFunction(controlPoints: 0.25, 0.46, 0.45, 0.94)
        let fromOpacity = stagedStartOpacity
        let fromScale = stagedStartScale

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak ghost] in
            guard let ghost else { return }
            Self.removeGhostLayer(ghost)
            self?.activeGhosts.removeAll { $0.layer === ghost }
        }

        CATransaction.setDisableActions(true)
        ghost.opacity = 0
        ghost.transform = CATransform3DMakeScale(endScale, endScale, 1)
        CATransaction.setDisableActions(false)

        let opAnim = CABasicAnimation(keyPath: "opacity")
        opAnim.fromValue = fromOpacity
        opAnim.toValue = Float(0)
        opAnim.duration = duration
        opAnim.timingFunction = fadeTiming
        ghost.add(opAnim, forKey: "opticalSwapOpacity")

        let scAnim = CABasicAnimation(keyPath: "transform.scale")
        scAnim.fromValue = fromScale
        scAnim.toValue = endScale
        scAnim.duration = duration
        scAnim.timingFunction = scaleTiming
        ghost.add(scAnim, forKey: "opticalSwapScale")

        CATransaction.commit()
    }

    func clearAllGhosts() {
        if let staged = stagedGhost {
            Self.removeGhostLayer(staged.layer)
            stagedGhost = nil
        }
        if !activeGhosts.isEmpty {
            let ghosts = activeGhosts
            activeGhosts.removeAll()
            for entry in ghosts {
                Self.removeGhostLayer(entry.layer)
            }
        }
    }

    private static func removeGhostLayer(_ layer: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        clearSublayerContents(layer)
        layer.removeFromSuperlayer()
        CATransaction.commit()
    }

    private static func clearSublayerContents(_ layer: CALayer) {
        layer.contents = nil
        layer.sublayers?.forEach { clearSublayerContents($0) }
    }
}


// MARK: - 布局度量共享(规格唯一来源;PanelController 的定位数学与视图同源)

enum PanelLayout {
    /// 截断的第一道:超 `titleCharLimit` 先按**中段**斩(信息在尾部,见 `WindowTitle.middleTruncate`),
    /// 第二道由视图的 `.truncationMode(.middle)` 按真实宽度收尾(中英混排只有它算得准)。
    static func title(_ raw: String) -> String {
        WindowTitle.middleTruncate(raw, limit: PanelMetrics.titleCharLimit)
    }

    /// 第 `appIndex` 个图标格的中心 X(长条**内容**坐标系)。
    ///
    /// **唯一来源**:确认涟漪的圆心、指针高光要挖的洞、以及托盘的横向锚点都取它。
    /// 三处各算一遍的话,只要有一处漏改就会错位(而且错得很小,看不出来但一直歪着)。
    static func iconCenterX(appIndex: Int, appCount: Int, contentWidth: CGFloat) -> CGFloat {
        RingGrid.iconCenterX(appIndex: appIndex, appCount: appCount, contentWidth: contentWidth,
                             icon: PanelMetrics.icon, gap: PanelMetrics.iconGap)
    }
}

// MARK: - 红绿灯公共组件(2026-09-19 从 PreviewPanelView 抽出,见 TrafficLights 头注)

/// **红绿灯公共组件**(2026-09-19 从 PreviewPanelView 抽出):关闭/最小化/缩放
/// 三粒灯的唯一定义,任何表面复用这一套(色 token 同在本文件,`PanelColors.tl*`)。
struct TrafficLights: View {
    let wid: CGWindowID
    let close: () -> Void
    let minimize: () -> Void
    let zoom: () -> Void
    /// 未选中的卡片:三粒灯去饱和(= macOS 上"非激活窗口"的样子 ✓)
    let dimmed: Bool
    /// **红灯禁用**(2026-09-18 用户裁定):Glance 自己的窗(设置/权限)在预览卡上的
    /// 红灯置灰、点了没反应 —— 切换器不能从面板上关掉自己的窗再"自杀"
    var closeDisabled: Bool = false
    /// **黄灯禁用**：该窗已经处于最小化状态，不再重复触发最小化
    var minimizeDisabled: Bool = false
    /// 哪一粒被直接踩到(nil = 没踩到整组):
    /// 整组里**任意一粒**被悬停 → 三粒一起出符号;只有被直接踩到的那一粒放大
    @State private var hoveredDot: Int?

    var body: some View {
        // spacing 归零、每粒自带 3pt 内边:间距不变(11+6),但两粒之间的缝也算"踩到"
        HStack(spacing: 0) {
            light(PanelColors.tlClose, "xmark", closeDisabled ? "Glance 的窗口不能在这里关闭" : "关闭窗口", 0, close, disabled: closeDisabled)
            light(PanelColors.tlMin, "minus", minimizeDisabled ? "窗口已最小化" : "最小化窗口", 1, minimize, disabled: minimizeDisabled)
            light(PanelColors.tlZoom, "arrow.up.left.and.arrow.down.right", "缩放窗口", 2, zoom)
        }
        // 内边对齐 demo `.lights`(4.5/8):每粒灯自带 3pt 命中垫 ⇒ 这里补 1.5/5 即视觉 4.5/8
        .padding(.horizontal, 5)
        .padding(.vertical, 1.5)
        // ★ 胶囊座(2026-09-24,「预览容器整体设计 Demo」拍板):三粒灯收进一枚半透明胶囊,
        //   与卡片的关系从"裸坐在画面上"改成"坐在自己的座上" —— 可读性不再全部押给
        //   卡顶那一大片压色(雾檐仍在,职责退为兜底)。
        //   提亮时机对齐 demo `.wcard:hover .lights`:**卡片被 hover**(= 我们这里的选中,
        //   因为 hover 即选中)或**指针踩上灯组** ⇒ .10 → .20
        .background(
            Capsule(style: .continuous)
                .fill(hoveredDot != nil || !dimmed ? PanelColors.tlSeatHover : PanelColors.tlSeat)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(PanelColors.tlSeatEdge, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.24), radius: 2, y: 1)
        // ★ 未选中 = 整组(灯 + 胶囊座)随卡片一起蒙一层(2026-09-24 深夜用户裁定:
        //   「未选中的红绿灯跟随窗口带蒙层这个可以保留,不用参照 HTML —— 常亮反而不对」)。
        //   蒙层语义 = macOS 的非激活窗口;hover 即选中 ⇒ 看着它的那张永远是亮的 ✓
        .saturation(dimmed ? 0 : 1)
        .opacity(dimmed ? 0.55 : 1)
        // ★ 2026-10-08:原来这两行是**裸动画** ⇒ 系统说什么就是什么,Glance 的动效设置管不着 ✗
        //   (用户口径:「设置应该是全局的,应该应用在所有实现的动画上」✓)
        // ★★ 2026-10-19 定版(用户两次实报「灯淡入」「不一致」):红绿灯**一律不做过渡**。
        //   走过的三段:① 上落位移(offset -5→0)⇒ 换组时读作"从上面掉下来" ✗
        //   ② 关掉卡片层那条 ⇒ 没用,因为 **组件自己**还有下面这两条(选中翻转时
        //      `dimmed` 变化 ⇒ 整组 opacity 0.55→1 = 用户看到的淡入)✗
        //   ③ 现在:所有透明度/饱和度变化都**当拍** ⇒ 与单窗口时"直接亮"完全一致 ✓
    }

    private func light(_ color: Color, _ symbol: String, _ hint: String,
                       _ index: Int, _ action: @escaping () -> Void,
                       disabled: Bool = false) -> some View {
        TrafficLight(color: color, symbol: symbol, hint: hint,
                     showsGlyph: hoveredDot != nil,
                     hovering: hoveredDot == index,
                     disabled: disabled,
                     action: disabled ? {} : action)
            .padding(3)
            // 逐粒听 hover,而不是给 HStack 挂一个:容器上的 onHover 会被子按钮吃掉
            // (实机现形:只有被踩到的那一粒出符号,另两粒没反应)
            .onHover { inside in
                if inside {
                    hoveredDot = index
                } else if hoveredDot == index {
                    hoveredDot = nil
                }
            }
    }
}

/// 一粒灯。状态由父级传(整组管符号、单粒管放大 —— 两个层级,与 macOS 同构)
struct TrafficLight: View {
    let color: Color
    let symbol: String
    let hint: String
    let showsGlyph: Bool
    let hovering: Bool
    /// 红灯禁用(Glance 自己的窗):置灰 + 点了没反应
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        // Button 而不是 onTapGesture:卡片本身挂着"点一下 = 确认"的手势,
        // Button 才能把它隔开(子级优先),不会误触确认
        Button(action: action) {
            Circle()
                .fill(color)
                .frame(width: 11, height: 11)
                .overlay(Circle().strokeBorder(.black.opacity(0.12), lineWidth: 0.5))
                .overlay {
                    // 符号色 = 本色的深色版(黑 50% 叠上去就是系统那个暗红/暗赭/暗绿)
                    Image(systemName: symbol)
                        .font(.system(size: 6.5, weight: .bold))
                        .foregroundStyle(.black.opacity(0.5))
                        .opacity(showsGlyph ? 1 : 0)
                }
                .scaleEffect(hovering ? 1.15 : 1)
                // 未选中的蒙层在**整组**那一层(见 TrafficLights.body);这里只剩"禁用"置灰
                .saturation(disabled ? 0 : 1)
                .opacity(disabled ? 0.45 : 1)
                // ★ 同上:走 MotionPolicy(GET 放行时逐字不变 ✓ 跟随系统时降级成短淡出 ✓)
                .animation(MotionPolicy.animation(.easeOut(duration: 0.12)), value: hovering)
                .animation(MotionPolicy.animation(.easeOut(duration: 0.12)), value: showsGlyph)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled(!SettingsTheme.showsFocusRing)   // 焦点环全系统关闭(红绿灯永不长蓝框)
        .help(hint)
    }
}


/// **单枚红灯关闭钮**(公共化便利件):sheet/编辑器这类"一张纸"界面的退出点,
/// 与窗口红绿灯同一套语言 —— 不再另画 xmark 圆钮。
struct TrafficLightClose: View {
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        TrafficLight(color: PanelColors.tlClose, symbol: "xmark", hint: "关闭",
                     showsGlyph: true, hovering: hovered, action: action)
            .scaleEffect(hovered ? 1.1 : 1)
            .padding(3)
            .onHover { hovered = $0 }
    }
}

// MARK: - 托盘**窗口**的几何(唯一来源)

/// 托盘窗(底部那排窗口卡)的几何 —— **一处算,处处读**。
///
/// 为什么要它(P0-2,2026-09-21):托盘的几何原来在**三个地方各算一遍** ✗ ——
///   · 窗口尺寸:`PanelController.previewSize()`(用"整局最大内容" + 向上取整);
///   · 窗口位置:`PanelController.previewFrame()`(x 一度用"**当前组**内容宽",尺寸却用整局最大 ✗);
///   · 内容大小:`PreviewPanelView`(用它自己的 `previewContentSize()`,带小数)。
///   三本账只要有一处取整规则/取数来源不同,就会互相改来改去。实机账(全在日志里):
///     `[窗框] 托盘窗 1082x406 → 1081x405` 一局 **100+ 次**(两本账差 1pt 的 ping-pong)✗;
///     `[窗框] 托盘窗 418.0,527.0 → 418.5,527.2` 一局 **104 次**(原点是亚像素,被 AppKit 吸附)✗;
///     `[窗框] 托盘窗 …` 一局 **335 次**(x 随"当前组"变 ⇒ 窗口左右滑)✗。
///
/// 约定(写进类型,不靠自觉):
///   · 输入只有三样:**本局最大内容尺寸**(整局恒定)、主面板窗框、所在屏可用区;
///   · 输出的尺寸与原点**取整规则写在这里**(尺寸向上取整 = AppKit 对内容视图的行为;原点向下取整 = AppKit 对窗口原点的吸附);
///   · 别处**不许**再自己算窗口尺寸/位置 —— 要改就改这里一处;
///   · `contentSize`(玻璃/内容自己的大小)是**另一件事**(随选中格变),本类型只提供"窗口",不合并两者。
struct TrayGeometry {
    /// 托盘窗的尺寸(已按上面的取整规则定死)
    let windowSize: NSSize
    /// 托盘窗的原点(屏幕坐标,已取整)
    let windowOrigin: NSPoint
    /// 窗口框(交给 `setFrame`)
    var frame: NSRect { NSRect(origin: windowOrigin, size: windowSize) }

    /// - Parameters:
    ///   - maxContentSize: 本局所有托盘内容里的**最大**尺寸(整局恒定 ⇒ 窗口整局只落位一次)
    ///   - panelFrame: 主面板窗框(托盘与它同轴、并贴在它下沿)
    ///   - screenArea: 面板所在屏的可用区(用来保证托盘不出屏)
    /// - Parameter centeredOnScreen: true = 与环无关,直接在屏上居中
    ///   (⌘` 的"只有窗口"那一局没有环 ⇒ 没有可贴的目标 ✓,用户口径:「相对屏幕居中」)
    init(maxContentSize: NSSize, panelFrame: NSRect, screenArea: NSRect,
         centeredOnScreen: Bool = false) {
        let pad = PanelMetrics.shadowPadPop * 2
        // ★★ 2026-10-13 定稿(用户:「不管有多少窗口, 我都要卡片距离环边距是一样的」✓):
        //   高 = **内容 + 底部那一段内缩**,顶上不留透明呼吸 ✗
        //   ⇒ 于是「内容下沿」= 窗底 + shadowPadPop,**与内容高度无关** ✓
        //     (先前留了两份 pad ⇒ 内容贴顶时"矮内容离环更远" ✗ = 用户看到的"单窗太宽" ✓)
        var size = NSSize(width: (maxContentSize.width + pad).rounded(.up),
                          height: (maxContentSize.height + PanelMetrics.shadowPadPop).rounded(.up))
        var x = (centeredOnScreen ? screenArea.midX : panelFrame.midX) - size.width / 2
        let margin = PanelMetrics.screenMargin
        if size.width <= screenArea.width - margin * 2 {
            x = min(max(x, screenArea.minX + margin), screenArea.maxX - margin - size.width)
        }
        // ══════════════════════════════════════════════════════════════════════════════
        // ★★ 2026-10-13 定稿(用户:「外接屏这个效果才是正确的, 为什么两边没办法同时改啊」)
        //
        //   三条错路(全部实测过 ✗):
        //   ① 旧公式 `y = 面板顶 − (padPop + padStrip − seam)` —— 这些 pad **随比例缩放**
        //      ⇒ 两块屏的比例/可用宽不同 ⇒ 同一个式子算出来**不是同一个 pt 值** ✗
        //      ⇒ 这就是「两边没办法同时改」的答案 ✓
        //   ② 按旧公式算出的净间距只剩 `seam`(两块玻璃几乎贴住 ✓ = 用户看到的内置屏 ✗)
        //   ③ 外接屏之所以好看:它的窗太高、撞上我补的**上边界钳制**、被压下 93pt
        //      ⇒ **碰巧**多出那段空 ✓ —— 好看的那个值从来不是设计出来的 ✗
        //      (拿 `trayPadBottom` / `trayBottomBreath` 当空气也不对:前者喂进 `trayFitScale`
        //       会把**环**缩小(用户当场实拍 ✓);后者一量才知道两屏不等值 ✗)
        //
        //   ⇒ 定稿三条:
        //     a. 净间距 = `PanelMetrics.trayRingGap`,一个**固定 pt**(不碰阴影/比例 ✓)
        //     b. 窗底到内容底那段内缩 = `shadowPadPop`(托盘自己的阴影呼吸 ✓)
        //     c. 「不许出屏」只钳 **高度** ⇒ 内容贴底、间距不受影响 ✓
        //        —— 再不许钳**位置** ✗:一钳就静默吃掉间距(它就是这么骗过我的 ✓)
        // ══════════════════════════════════════════════════════════════════════════════
        // ⚠️ 2026-10-13 符号错(用户实拍「这卡片都掉到下面了你没看到吗」):上一版写成 `- gap` ✗
        //   ⇒ 内容底边落到玻璃顶**下面** 50pt ⇒ 卡片/芯片被环的玻璃盖住(看着就是"掉下去了" ✓)
        //   ⇒ 内容**贴底** ⇒ 想离环远一点就得把窗**往上抬** ⇒ y 必须**变大** ⇒ 这里是 `+` ✓
        // ⚠️ 2026-10-13 第三处错(用户红框标出:芯片落进环的玻璃里 ✗):
        //   上面那三个量算出的底边是**内容框**的底边,而内容框下沿**还含 `trayPadBottom` 内边距** ✗
        //   ⇒ 用户要的那对边是「**芯片下沿** → 环玻璃顶」⇒ 必须把这 14(×比例)补回去 ✓
        //   (我先前量的"距 28/30"其实一直是"框底距",芯片实际只有 14pt ✗)
        // ★★ 2026-10-13 定稿(用户点了要求:「不管有多少窗口, 我都要卡片距离环边距是一样的」):
        //   症状(值固定 80 时):多窗那组刚好 ✓、**单窗那组太宽** ✗
        //   ⇒ 说明内容在窗里其实**贴着顶**(不是贴底 ✗):内容越矮,离环越远 ✓
        //   ⇒ 式子必须**与内容高度无关**:底边只由"窗底 + shadowPadPop(渲染实测的那 96)"决定 ✓
        //     (之前多加了 `trayPadBottom` ⇒ 单窗多出 14;而"顶对齐"⇒ 多窗那种又少一截 ✓)
        // ★★ 2026-10-13 **算式定案**(用三把量尺实测反解,不再猜 ✓):
        //   实测(同一帧):窗底 553 · 内容框底边 554(= 窗底 + 1,即**内容与窗底齐平** ✓)
        //                 面板玻璃顶 604 ⇒ 内容底比玻璃顶低 50 ✗(芯片再上 14 ⇒ 压着芯片 ✓)
        //   机理:式子里的 `− shadowPadPop(96)` 是**白扣的** ✗ —— 它假设"内容底 = 窗底 + 托盘阴影",
        //        而实测内容与窗底齐平(阴影那段并不在内容框里 ✓)
        //   ⇒ y = 玻璃顶 + trayRingGap + trayPadBottom(内容框底 → 芯片底 那 14)
        //     校验:gap=0 ⇒ y = 618 ⇒ 内容底 619 ⇒ 芯片底 605 ≈ 玻璃顶 604 ⇒ **紧贴** ✓(= 用户的标准 ✓)
        //     校验:gap=45 ⇒ 芯片底 650 ⇒ 间距 46 ✓(与旋钮值一致 ✓)
        // ⚠️ 2026-10-13 最后一处符号错(用户设 4 却看到 ≈33 ✗):上面那 14 我**加了两遍** ✗
        //   实测:内容框底 ≈ 窗底(+1) · 芯片底 = 内容框底 + trayPadBottom(14) ⇒ 芯片底 = y + 15
        //   要"芯片底 = 玻璃顶 + gap" ⇒ **y = 玻璃顶 + gap − trayPadBottom** ✓(不是 + ✗)
        // ★★ 2026-11-22 修复(托盘与环之间多出 ~96pt 空档):
        //   2026-11-22 禁用 `ClickThroughHostingView.sizingOptions` 并改 `PreviewPanelView` 为
        //   `.padding(.horizontal/.bottom, shadowPadPop)` 后,317pt(`content + shadowPadPop`) 窗体不再
        //   溢流也不再被拉高到 412pt,于是 `内容框底边` 严格落在 `y + shadowPadPop` (与 `previewContentRect` /
        //   `hitTest` 一致 ✓)。因此 `y` 必须扣回这段 `shadowPadPop`,才能让芯片下沿恰好落在 `玻璃顶 + trayRingGap`。
        var y = panelFrame.maxY - PanelMetrics.shadowPadStrip
            + PanelMetrics.trayRingGap - PanelMetrics.trayPadBottom - PanelMetrics.shadowPadPop
        if centeredOnScreen {
            // ⌘` 的"只有窗口"那一局:**没有环可贴** ⇒ 托盘在屏上居中 ✓
            //   内容位于 `[y + shadowPadPop .. y + shadowPadPop + maxContentSize.height]`,
            //   要让内容中心正落 `screenArea.midY`,窗底 `y = screenArea.midY - maxContentSize.height / 2 - shadowPadPop` ✓
            y = screenArea.midY - maxContentSize.height / 2 - PanelMetrics.shadowPadPop
        }
        // ⚠️ 2026-10-13 第二处错(用户实拍「整个预览卡片下部跟环掉到环下面了」):
        //   上一版把窗高裁到 `topLimit - y`,**能低于"内容 + 底部内缩"** ✗
        //   ⇒ 贴底失效 ⇒ 内容从中往下溢 ⇒ 最后一排卡片钻到环的玻璃底下 ✓
        //   ⇒ 下限必须 = 内容 + `shadowPadPop`(底部那段内缩 ✓):
        //     宁可让窗**顶**伸出屏幕(那是透明区,看不见 ✓),也不许挤内容 ✗
        if centeredOnScreen {
            self.windowSize = size
            self.windowOrigin = NSPoint(x: x.rounded(.down), y: y.rounded(.down))
            return
        }
        let minHeight = maxContentSize.height + PanelMetrics.shadowPadPop
        let topLimit = screenArea.maxY - margin          // ← 被上一版的正则误删 ✗,补回 ✓
        if y + size.height > topLimit {
            size.height = max(minHeight, topLimit - y)
            glog("[托] 窗顶超屏 ⇒ 只裁透明区(内容 + 间距都不动 ✓)")
        }
        self.windowSize = size
        self.windowOrigin = NSPoint(x: x.rounded(.down), y: y.rounded(.down))
    }
}
