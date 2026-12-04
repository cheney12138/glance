import Foundation

/// 触控板"点按"的**判卷**（纯函数，可单测）。
///
/// ## 为什么它在这儿（ADR-0015）
///
/// 判据三条全占：**纯**（只吃帧、只吐结果；时钟由调用方传）+ **常改**（两周十几轮）+ **曾经错过**
/// —— 同一个"账本生命周期"病**犯了四次**（11 指 / 幽灵触点 / 单指数成三指 / 拖拽误判）。
/// ⇒ 它必须**可断言**，而不是一堆互相依赖的 mutating 字段、事后靠日志猜。
///
/// ## 口径（照 LumaRing 的 `TapRecognizer.c` —— 用户指的那个实现）
///
/// 1. **只在"全部手指离开"那一帧判**（原文只剩一句：`if (!activeCount) { fire = matched && … }`）；
/// 2. 帧间隔 > `maxFrameGap` ⇒ **直接拒**（原文："A missing/reordered frame could hide a swipe"）；
/// 3. 抬手窗口 —— "点按有一个**明确的手指离开过程**"（用户原话 ✓）；拖拽是慢慢松开的 ✗；
/// 4. 位移过大 ⇒ 让给系统。
///
/// ## 相对旧实现只加一条：**按位置续接轨迹**（carry）
///
/// 病例（2026-09-22「我三指拖拽窗口边框, 也唤起了面板」）：
/// ```
/// [指点按] 三指 105ms[state 4] 位移 norm=0.0014 → 唤起(钉住)   ← 判卷以为"轻点"
/// [指点按] ⚠️ 生效后 250ms 指针又移动 33pt                     ← 手一直在板上
/// ```
/// 真因：触点 **id 换号** ⇒ 位移基线被重置成 0 ✗ ⇒ 挪了 30pt 的轨迹看着"没动" ✓。
/// ⇒ 口径：**一根手指的位移，从它整条轨迹的起点算**。新 id 若在 `carryWindow` 内、又落在
///   `carryRadius` 之内，就认作**同一根手指** ✓（顺带让"抬手窗口"不再被 id 抖动骗到 ✓）。
///
/// ## 生命周期（这次要写成契约 —— 四次翻车都是"哪个字段活多久"没说清）
///
/// | 字段 | 活多久 |
/// |---|---|
/// | 轨迹 `live` / `maxLive` / 位移 / state 账 / 掌账 | **一轮**（第一根手指落板 → 全部离开）——但**自愈重置不清轨迹**（触点还实实在在按着 ⇒ 账可重开、触点不许"变年轻"，见 `Track.landedAt` 的病例 ✓） |
/// | 触点落板时刻 `Track.landedAt` | **跨重置**（真实落板 → 全部离开；判"长按的尾巴"要用 ✓） |
/// | 上次帧时刻 `lastFrameAt` | 跨轮（判"丢帧"要看真实间隔 ✓） |
/// | 已生效 `fired` | 一轮 |
public enum TapRound {

    // MARK: - 输入

    /// 一个坐标（用结构体而不是元组：元组不能合成 `Equatable` ✓，而单测全靠它 ✓）
    public struct Point: Equatable {
        public var x: Double
        public var y: Double
        public init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
    }

    /// 一帧里的一个触点（只留判卷需要的量；解码原始 struct 留给基础设施层）
    public struct Contact: Equatable {
        public var id: Int32
        /// 归一化坐标（判位移尺度的主用值）
        public var normalized: Point
        /// 绝对坐标（进日志对账）
        public var absolute: Point
        public var size: Float
        public var majorAxis: Float
        /// MultitouchSupport 的档：1–4 = 在板上，5–7 = 离板
        public var state: Int32

        public init(id: Int32,
                    normalized: Point,
                    absolute: Point,
                    size: Float, majorAxis: Float, state: Int32) {
            self.id = id
            self.normalized = normalized
            self.absolute = absolute
            self.size = size
            self.majorAxis = majorAxis
            self.state = state
        }
    }

    /// 一帧：触点 + 时刻（时刻由调用方给 ⇒ 判卷可测 ✓）
    public struct Frame {
        public var contacts: [Contact]
        public var time: Double
        public init(contacts: [Contact], time: Double) {
            self.contacts = contacts
            self.time = time
        }
    }

    // MARK: - 窗口（唯一出处；App 侧不再各留一份）

    public struct Policy: Equatable {
        /// 掌缘豁免线：长轴 ≥ 22 或面积 ≥ 4.5 的触点数不算手指
        public var palmMajorAxis: Float = 22
        public var palmSize: Float = 4.5
        /// ① 帧间隔上限：超了直接拒（丢帧 ⇒ 位移不可信）
        public var maxFrameGap: Double = 0.12
        /// ② 抬手窗口（LumaRing：4 指 0.10 / 3 指 0.16）
        public var maxReleaseSpan: Double = 0.12
        /// ④ "按住"窗口（不动的四指按住也算一次意图；再长多半是手搭在板上）
        public var pressHoldRange: ClosedRange<Double> = 0.45...1.2
        /// 账本卡死自愈（掌搭着打字 ⇒ 收口帧永远等不来；实锤见 `resetIfStuck`）
        public var stuckLedgerAfter: Double = 1.0
        /// 点按时长上限（从"手指落齐"起算）
        public var maxDuration: Double = 0.30
        /// 最短时长：< 30ms 算瞬时毛刺（LumaRing 同款下限）
        /// 点按的**时长下限**。2026-09-22 病例:一次"三指静置 60ms 后抬起"被判成点按 ⇒ 面板弹出来 ✗
        /// (用户:「就在回复的时候, 三指误触又出现了」✓ 日志 `[404388ms] 三指 60ms[state 4] 位移 abs=0.3 → 唤起` ✓)
        /// ⇒ 做成**可试档位**(`debug.tapMinDurationMs`),在真机上找"还认得出有意轻点"的下限 ✓
        public var minDuration: Double = 0.03
        /// 位移上限（归一化）：超过就算滑动，让给系统
        /// ⚠️ 2026-09-24 从 0.03 放宽到 **0.05**(用户实报「三指要点好多遍才能唤起」):
        ///   日志里**真实点按**的 abs 只有 0.4–0.7pt(norm ≈ 0.005–0.007 ✓),而 0.03 换算只有 ≈3pt ✗
        ///   —— 手指在板上自然漂一两毫米就被判成"滑动" ✗;真滑动的量级是 **0.097–0.127**(实测 ✓)
        ///   ⇒ 0.05 仍把滑动挡在外面,而小漂移不再误杀 ✓
        public var maxMove: Float = 0.05
        /// ★★ 绝对位移上限(pt;2026-10-15 用户拍板「做」✓):三/四指**点按**不会拖这么远 ✗
        ///   量尺实锤(同日志成对):真触 abs 0.5–1.1pt ✓;两指滚动中第三指搭一下的误触 abs 6.3pt ✗
        ///   —— 中间是空的 ✓,留 2 倍余量取 2.5 ✓。norm 门(0.05)换算 ≈7.6pt,挡不住它 ✗
        ///   ⚠️ 只拦"本该开火"的局(norm 已过 ✗):滑动侧照旧 .slide 让给系统 ✓(语义不动 ✓)
        ///   ⚠️ 宽限不豁免(2026-10-10 定案:宽限只放宽时长 ✓)
        public var maxAbsoluteMove: Float = 2.5
        /// **拖后宽限**(2026-09-25,用户裁定「任何时候三指都应该是 Glance 的唤起手势」):
        /// 刚拖完(鼠标刚抬起)的一小窗里,系统会抢着把下一发三指认成拖移(合成鼠标按下)——
        /// 那一下"点击/小拖"反正已经发生、收不回来,唯一的选择是**面板给不给** ⇒ 给。
        /// 只放"收尾快、幅度小"的局:真拖(长/大)照样让 ✓。
        /// ⚠️ 这套宽门**只在**「按压开始前刚拖完 ∧ 本轮带拖移证据」时启用
        ///   (见 `judge` 的 `postDragGrace`):快速选词(237ms / 0.025,也是短促小拖)
        ///   在**没有前序拖拽**时仍一票否决(2026-09-23 语料,见 corpus 样本)✓
        public var dragGraceDuration: Double = 0.50

        /// ★ 2026-11-20 下调 **0.6 → 0.45**(用户实报「偶尔需要三指点个两三次才能唤起」):
        ///   2.5 小时实测账:成功唤起 47 次、被重量门误杀 **34 次**(21 次 `0.55–0.599` + 13 次 `0.45–0.549`,
        ///   失手率 42%,甚至出现连续 4 发正常三指轻点全被拒 ✗)。下调到 0.45 后保留对 `≤0.4` 极轻搭手/掠过的
        ///   拦截,同时让正常三指轻点一触即开;仍可通过 `debug.tapMinContactSize` 现场微调 ✓
        public var minContactSize: Float = 0.45
        /// 硬件幽灵底噪门：低于该面积的极微弱电容底噪（如 `size == 0` 或离板残影）不视作有效在板触点，
        /// 防止幽灵触点长期霸占 `seen` 锁死账本（`1.0s 未收口`）或吞掉三指抬手收口帧。
        public var ghostContactFloor: Float = 0.08
        /// **触点"主轴"上限** —— 太大就不是手指,是**掌心/掌缘**压到了 ✓
        ///
        /// 病例(2026-09-24 用户实报):「只用单个笔记本、不接外接屏的时候,两只手放在键盘上打字,
        /// 有时候**手心位置会碰到触摸板**,导致误触唤起三指」—— 日志里两种形状泾渭分明:
        /// ```
        /// 真·三指点按:size 0.6–0.9 · major **8.1–10.4**(指尖)
        /// 误触(掌心) :size 0.9 / **5.3** / **5.4** / 2.6 · major **17.1 / 20.6 / 29.1 / 24.7** ✗
        /// ```
        /// ⇒ 面积差 5–9 倍、主轴差 2–3 倍 ✓ 而现有的"重量门"挡的是**太小**的(搭着/掠着),
        ///   对掌心这种**又大又实**的接触**完全无效** ✗(门开在了反方向 ✓)
        /// ⇒ 补一道上限:主轴 > 14 判为掌心/掌缘 ⇒ 不动作 ✓
        ///   (实测手指上限 10.4 ✓ 掌心下限 17.1 ✓ ⇒ 14 落在两簇正中间,两侧各留 ~3pt 余量 ✓)
        ///   档位:`debug.tapMaxMajor`(设 0 = 关掉这条门 ✓)
        public var maxMajor: Float = 14
        // ⚠️ 2026-10-09 否掉的一条路(记账,别再走 ✗):曾经用"**抬手速**"(质心速度)当宽限档的
        //   新判据 —— 首发的样本看着很干净(误触 41.16/s vs 正常点按 1.94 / 0.01 /s,差 20 倍 ✓),
        //   实机再量一轮就被否掉 ✗:
        //     · 又一条滑动尾巴(330ms/norm 0.189)**抬手速只有 3.05** ⇒ 门没拦住 ✗
        //     · 而一发 60ms/0.3pt 的**正常点按**测出 **598/s** ✗✗ ⇒ 量本身是坏的
        //   真因:那是**整团触点的质心**速度 —— 手指落/抬的那一帧质点集合变了,质心瞬移 ✗
        //   (不是手在动,是算的人在动 ✓)。要重做,得按**同一根手指**逐帧位移算(carry 配对已有 ✓),
        //   而不是质心 ✗ —— 这一条留给"手势专题"。
        /// 续接窗口：旧轨迹失联多久之内，新 id 可以认领它
        public var carryWindow: Double = 0.06
        /// 续接半径（归一化距离）：新 id 离旧轨迹多近才算同一根手指（≈ 屏宽的 5%）
        public var carryRadius: Double = 0.05

        public static let standard = Policy()
        public init() {}
    }

    // MARK: - 输出

    /// 账本快照（判卷要的量 + 进日志的量尺）
    public struct Snapshot: Equatable {
        public var fingerCount: Int = 0
        public var held: Double = 0
        public var heldTotal: Double = 0
        public var normalizedMove: Float = 0
        public var absoluteMove: Float = 0
        public var palmCount: Int = 0
        public var maxSize: Float = 0
        public var maxMajorAxis: Float = 0
        // ── 几何账(2026-10-09 加:给"滑动尾巴 vs 点按"找一个**新量** ✓ 只算不判 ✓)──
        // 病例(用户实赔三次):"滑动尾巴"被"拖后宽限"放行 ✗ —— 而它与要放行的那件真事
        // (305ms/norm 0.185)**在时长与位移上完全重叠** ⇒ 拧阈值必误伤之一方 ✗
        // ⇒ 换判据之前先把这三个量量出来(它们分别回答):
        //   · `peakSpeed`  —— 滑动是一路在走;点按只在落/抬那两下快
        //   · `liftSpeed`  —— **抬手那一瞬**的速度:滑动收不住手 ✓;点按结束时是停住的 ✓
        //   · `dirFlips`   —— 逐帧主位移方向的翻转次数:滑动单向 ⇒ 0–1;点按的漂移散乱 ⇒ 大 ✓
        public var peakSpeed: Float = 0
        public var liftSpeed: Float = 0
        public var dirFlips: Int = 0
        public var statesSeen: [Int32] = []
        public var sawFrameGap: Bool = false
        public var releaseSpan: Double = 0
        /// 量尺：本轮有几个触点是"续接"来的（id 换过号）—— 正是不续接就会误判的那种局
        public var carriedContacts: Int = 0
        /// 还在账上的**最老真手指触点**的年龄（掌豁免不算 ✓）。
        /// 自愈重置洗不掉它（`Track.landedAt` 跨重置保活 ✓）—— "长按的尾巴"门就量它 ✓
        public var maxContactAge: Double = 0
        public init() {}
    }

    public enum Outcome: Equatable {
        // size/major 一路带出来:排查"误触"时要能分辨"是不是巴掌缘/指节"(size 大 ✓)
        // (2026-09-22 那次误触的起火行里没有这两项 ⇒ 抓到了日志也判不出 ✗)
        case fireThree(held: Double, norm: Float, abs: Float, maxSize: Float, maxMajor: Float)
        case fireFour(held: Double, norm: Float, abs: Float, maxSize: Float, maxMajor: Float)
        case slide(norm: Float)
        case rejected(String)
    }

    // MARK: - 轨迹

    /// 一根"手指"的轨迹：**id 可以换，轨迹不换** —— 这就是续接的全部意义 ✓
    struct Track: Equatable {
        var id: Int32
        var baseNorm: Point
        var baseAbs: Point
        var lastNorm: Point
        var lastAbs: Point
        var lastSeen: Double
        /// 这只触点的**真实落板时刻** —— 跨"账本自愈重置"也要活下来 ✗不许洗
        ///
        /// 病例(2026-10-08 用户实报「三指误触」,日志 1126162–1129383):
        ///   三指**长按** 4s ⇒ 自愈重置每秒把账本清一次 ⇒ 下一帧原地开新轮 ⇒
        ///   抬手时"最后一段 180ms/零位移"被当成干净轻点 ⇒ 误唤起 ✗
        ///   (判卷的时长门量"落齐后",而落齐时刻随重置重掐 ⇒ 长按的尾巴永远年轻 ✗)
        /// ⇒ 账可重开,但触点的**年龄**必须累计:判卷有"最老触点年龄门"守着(见 `judge`)✓
        var landedAt: Double
        /// 掌缘轨迹:算位移(掌动了就是真滑 ✓),但**不计入手指数** ✗(也不算年龄 ✓)
        var isPalm: Bool
    }

    // MARK: - 账本

    public struct Tracker {
        /// ⚠️ `var`:App 会用 `debug.tapMinDurationMs` 覆写**时长下限**做真机 A/B ✓
        /// (其余字段仍当常量用 ✓ —— 只有下限这一条需要"在真机上找" ✓)
        public var policy: Policy

        // 一轮的账（见文件头的生命周期表）
        private var live: [Track] = []
        private var maxTracks = 0
        private var beganAt: Double = 0
        private var countedSince: Double = 0
        private var sawRealTouch = false
        private var active = false
        private var fired = false
        private var palmCount = 0
        private var maxSize: Float = 0
        private var maxMajorAxis: Float = 0
        private var statesSeen: Set<Int32> = []
        private var sawFrameGap = false
        private var firstLiftAt: Double = 0
        private var carried = 0
        private var maxNormMove: Float = 0
        private var maxAbsMove: Float = 0
        // 跨轮
        private var lastFrameAt: Double = 0
        /// 几何账的采样状态(上一帧的质心/位移方向)—— 只用于上面那三个量 ✓
        private var geoPrevCentroid: (Double, Double)?
        private var geoPrevDelta: (Double, Double)?
        private var geoPrevAt: Double = 0
        private var geoPeakSpeed: Float = 0
        private var geoLiftSpeed: Float = 0
        private var geoDirFlips = 0

        public init(policy: Policy = .standard) { self.policy = policy }

        // MARK: 自愈 / 收口

        /// 账本撑开超过 `stuckLedgerAfter` ⇒ 整本作废。返回"卡了多久"（0 = 没卡 ⇒ 调用方不打日志）。
        ///
        /// 实锤（2026-09-20）：掌缘搭在板上打字 ⇒ 收口帧永远等不来 ⇒ 一条按压持续 **49 分钟**
        /// （`[5049394ms] 5 指(豁免掌 1) 2941951ms … size=4.6 → 不动作`）⇒ 之后所有触摸全被吸进同一条账本。
        ///
        /// ⚠️ 但**只清账、不清轨迹**（`keepTracks: true`，2026-10-08 病例）：
        ///   重置之所以发生，往往是因为触点**还实实在在按着**（长按/搭掌）——
        ///   连轨迹一起清 = 把"已经按了很久"的证据一起洗掉 ⇒ 抬手时最后一段被当成干净轻点 ✗
        ///   （`Track.landedAt` 上挂着完整病例 ✓）。轨迹保活后：账重开、触点年龄照算 ✓
        public mutating func resetIfStuck(now: Double) -> Double {
            guard active, now - beganAt > policy.stuckLedgerAfter else { return 0 }
            let stale = now - beganAt
            clearRound(keepTracks: true)
            return stale
        }

        /// 一轮结束：清账（**"哪个字段活多久"的唯一出处**）
        public mutating func endRound() {
            clearRound()
            lastFrameAt = 0
        }

        /// `keepTracks: true` = 自愈重置专用：触点还按着 ⇒ 轨迹（含落板时刻/位移基线）保活，
        /// 只把"这一轮"的判决性账本归零。正常收口（`endRound`）永远全清 ✓
        private mutating func clearRound(keepTracks: Bool = false) {
            if !keepTracks {
                live.removeAll()
                lastTouching = 0
            }
            maxTracks = 0
            beganAt = 0
            countedSince = 0
            sawRealTouch = false
            active = false
            fired = false
            palmCount = 0
            maxSize = 0
            maxMajorAxis = 0
            statesSeen.removeAll()
            sawFrameGap = false
            firstLiftAt = 0
            carried = 0
            maxNormMove = 0
            maxAbsMove = 0
            // 几何账(2026-10-09):新局重开 ⇒ 采样状态一并归零(否则上一局的峰值串进来 ✗)
            geoPrevCentroid = nil
            geoPrevDelta = nil
            geoPrevAt = 0
            geoPeakSpeed = 0
            geoLiftSpeed = 0
            geoDirFlips = 0
        }

        // MARK: 喂帧

        /// 喂一帧。返回"此刻在板上的**真手指**数"（0 = 全部离开 ⇒ 调用方去判卷 ✓）
        public mutating func feed(_ frame: Frame) -> Int {
            let now = frame.time
            // ① 帧间隔（照 LumaRing：丢帧 ⇒ 位移不可信 ⇒ 这一轮直接拒）
            if active, lastFrameAt > 0, now - lastFrameAt > policy.maxFrameGap { sawFrameGap = true }
            lastFrameAt = now

            // ② 本帧触点：只认 state 1–4（5–7 = 离板），并滤除低于硬件底噪门（`ghostContactFloor`）的幽灵微触点
            let noiseFloor = policy.minContactSize > 0 ? policy.ghostContactFloor : 0
            let seen = frame.contacts.filter { $0.state >= 1 && $0.state <= 4 && $0.size > noiseFloor }
            for c in seen { statesSeen.insert(c.state) }
            let palmTouching = seen.filter { isPalm($0) }.count
            let touching = seen.count - palmTouching

            // ③ 板上一点东西都没有（手指与掌都没有）⇒ 这一轮结束（账本**留着**，等调用方判卷 ✓）
            guard !seen.isEmpty else {
                active = false
                return 0
            }

            if !active {                                   // 轮起点：清上一轮的一切 ✓
                // `keepTracks: true` 是**双形态**的:
                //   · 正常起点 —— `endRound` 已把轨迹清空 ⇒ 与全清等价 ✓
                //   · 自愈重置后的"原地重开" —— 触点还按着、轨迹刚被保下 ⇒
                //     只换新账、不动轨迹(连同 `landedAt` 一起清 = 把长按洗成轻点 ✗ 病例在 `resetIfStuck`)
                clearRound(keepTracks: true)
                active = true
                beganAt = now
            }

            // ④ 本帧认领轨迹（同 id 优先；否则在 carry 窗口内按最近点续接 ✓）
            // 先按序配对一次(只认同样未被同 id 认领的轨迹;见 carryAssignment 的病历 ✓)
            var claimed = Set<Int>()
            let carryMap = carryAssignment(for: seen, at: now, claimed: claimed)
            for c in seen {
                let palm = isPalm(c)
                // ⚠️ 2026-09-22 单测抓到:原来写成 `else if let (i, _) = carryTarget(...)` ——
                //   那个形式在"最佳目标正好是 `live[0]`"时会**落到 else**(新建轨迹)✗,
                //   于是每帧多出一条轨迹 ⇒ 三指拖拽被数成 5 指 ✗(量到:carried 每帧只 +2 而不是 +3)。
                //   ⇒ 改成显式三步,语义无歧义 ✓
                var idx: Int? = freeIndex(ofTrackWithID: c.id, claimed: claimed)
                if idx == nil, let ti = carryMap[c.id], !claimed.contains(ti) {
                    if live[ti].id != c.id { carried += 1 }         // 量尺:id 换过号 ✓
                    idx = ti
                }
                if idx == nil {
                    live.append(Track(id: c.id, baseNorm: c.normalized, baseAbs: c.absolute,
                                      lastNorm: c.normalized, lastAbs: c.absolute, lastSeen: now,
                                      landedAt: now, isPalm: palm))
                    idx = live.count - 1
                }
                let i0 = idx!
                claimed.insert(i0)
                live[i0].id = c.id
                live[i0].lastNorm = c.normalized
                live[i0].lastAbs = c.absolute
                live[i0].lastSeen = now
                live[i0].isPalm = palm
                // ★ 豁免掌（`major >= 22` 或 `size >= 4.5`）已从 `touching` 与年龄门剔除：
                //   不把它的面积/主轴混入真手指极值，既保住「搭掌三指点按」，又避免纯搭掌帧（0 指）
                //   以 120Hz 穿透空轮静默门向主线程刷屏 `触点太大 · 0 指` ✓
                if !palm {
                    maxSize = max(maxSize, c.size)
                    maxMajorAxis = max(maxMajorAxis, c.majorAxis)
                }
                // ⑤ 位移：**从这条轨迹的起点算**（id 换号不影响 ✓ —— 这条就是那个拖拽 bug 的解药）
                let dn = dist(live[i0].baseNorm, c.normalized)
                let da = dist(live[i0].baseAbs, c.absolute)
                maxNormMove = max(maxNormMove, Float(dn))
                maxAbsMove = max(maxAbsMove, Float(da))
            }

            // ⑤b 剪枝:失联超过 carryWindow ⇒ 这条轨迹**不再算存活** ✓
            //   病例(2026-09-22 单测抓到):不剪枝时,任何一次续接失败都会**新建**一条,
            //   旧的那条还留在 `live` 里 ⇒ 三指拖拽被数成 **5 指** ✗ ⇒ 判成"不动作"(而不是滑动 ✗)
            live.removeAll { now - $0.lastSeen > policy.carryWindow }

            // ⑥ 抬手时刻（照 LumaRing 的 release 窗口）：本帧在板的手指比上帧少 ⇒ 有人抬手了
            if lastTouching > 0, touching < lastTouching, firstLiftAt == 0 { firstLiftAt = now }
            lastTouching = touching

            // ⑦ 真手指第一次落板 ⇒ 表从这一帧重掐（掌先落的不计时 —— 掌搭着打字时那段时间不该算进点按）
            // ⚠️ 2026-11-21 死锁崩溃病例（/tmp/glance-hang.txt 铁证）：
            //   上面 ⑤b `live.removeAll` 剪掉过期旧轨迹后，`live` 数组会缩短，导致 ⑤ 里记录的旧下标集合
            //   `claimed` 失效（例如 `resetIfStuck(keepTracks: true)` 留下的 `live[0]` 过期被剪，新落指
            //   追加在 `live[1]`，剪完 `live.count == 1`，再按 `claimed = {1}` 取 `live[1]` 当场触发
            //   `Array._checkSubscript` fatal error；而此时 `mt_ThreadedMTEntry` 正持着 `pressLock`
            //   ⇒ 主线程在 `currentMaxTouching()` 永远死等锁，整进程 98% CPU 卡死、三指彻底失灵）。
            //   ⇒ 改按剪枝后的 `live.indices` 遍历本帧命中的轨迹（`lastSeen == now`），结构上杜绝越界 ✓。
            if touching > 0, !sawRealTouch {
                sawRealTouch = true
                beganAt = now
                countedSince = 0
                maxTracks = 0
                for i in live.indices where live[i].lastSeen == now { // 位移基线重掐（剪枝后安全下标）
                    live[i].baseNorm = live[i].lastNorm
                    live[i].baseAbs = live[i].lastAbs
                }
                maxNormMove = 0
                maxAbsMove = 0
            }
            // ⑧ 手指数变多 ⇒ 手势还没"落齐" ⇒ 重掐点按计时（见 maxDuration 那条病历）
            if touching > maxTracks {
                countedSince = now
                maxTracks = touching
            }
            palmCount = max(palmCount, palmTouching)
            // ⚙️ 几何账(只算不判 ✓):质心速度 + 逐帧方向翻转 + 抬手那一瞬的速度
            if !seen.isEmpty {
                var sx = 0.0, sy = 0.0
                for c in seen { sx += Double(c.normalized.x); sy += Double(c.normalized.y) }
                let cx = sx / Double(seen.count)
                let cy = sy / Double(seen.count)
                if let pc = geoPrevCentroid, now > geoPrevAt {
                    let dx = cx - pc.0, dy = cy - pc.1
                    let speed = Float((dx * dx + dy * dy).squareRoot() / (now - geoPrevAt))
                    geoPeakSpeed = max(geoPeakSpeed, speed)
                    geoLiftSpeed = speed                       // 最后一帧 ⇒ 结束时自然成了"抬手速" ✓
                    if let pd = geoPrevDelta {
                        // 主轴上方向反了 ⇒ 记一次"抖"(滑动单向 ⇒ 几乎不增 ✓)
                        if (dx > 0) != (pd.0 > 0), abs(dx) > 0.002 { geoDirFlips += 1 }
                        if (dy > 0) != (pd.1 > 0), abs(dy) > 0.002 { geoDirFlips += 1 }
                    }
                    geoPrevDelta = (dx, dy)
                }
                geoPrevCentroid = (cx, cy)
                geoPrevAt = now
            }
            return touching
        }

        /// 上一帧的真手指数（判"有人抬手"要跟它比 ✓）
        private var lastTouching = 0

        // MARK: 判卷

        /// 判卷。`dragEvidence` = 这轮按压期间系统按下过鼠标(三指拖移被消费的签名,由调用方采集
        /// —— 时钟与采集都在 App 侧,核里只认布尔 ✓)。真轻点不产生任何鼠标事件 ⇒ 该证据只在
        /// "看起来像轻点的拖移"上为真,一票否决(2026-09-23 实锤病例见规格文档表二 ✓)。
        /// 放在时长/手指数闸**之后**:不动作的轮次不因它多话,只有"本该生效"的局才被它拦下 ✓
        /// `postDragGrace` = **这轮按压开始前刚拖完**(调用方按"鼠标抬起时刻 < 按压起点 < +0.8s"判 ✓)
        /// —— 与证据同时成立时启用拖后宽限(见 Policy.dragGrace*):系统抢走的那下收不回来,
        /// 面板照给;真拖(长/大)仍拒 ✓
        public func judge(now: Double, dragEvidence: Bool = false, postDragGrace: Bool = false) -> Outcome {
            if fired { return .rejected("") }
            let snap = snapshot(now: now)
            // ★ 空轮静默(2026-11-03):这台触控板几乎每帧都有幽灵触点 ⇒ 整轮 0 指 ∧ 最重 0.0
            //   的空帧也走完整判卷并打出"触点过轻"——trace.log 里这一条刷了 55 万行 ✗
            //   (每行都是一次磁盘写)。没有任何真实触点的轮次,连理由都不该有 ⇒ 静默拒绝 ✓
            if snap.fingerCount == 0, snap.maxSize == 0 { return .rejected("") }
            // 拖后宽限是否适用于本轮:刚拖完 ∧ 系统本轮真的又来抢(有证据)⇒ 换宽门
            let wide = dragEvidence && postDragGrace
            // ★★ 2026-10-08 病例(用户「三指误触稳定复现」,日志 55.0/55.4/58.4s):
            //   误触的形状**全是三指拖移本身**:held 359/405/451/465/469ms、位移 12–23pt,
            //   靠"拖后宽限"(wide)一路放行 ✗ —— 因为宽限把**时长与位移一起放宽**了 ✗
            //   它与老病例(要放行的那种"刚拖完窗边框后的第一发轻点" 305ms / norm 0.185)
            //   几乎同形 ✗(三指拖移的起拖本身就是一次"完美轻点" —— 这条本仓早就记过 ✓)
            //   ⇒ 唯一稳定分得开的量是**时长**:老病例 305ms;误触全在 359ms 以上 ✓
            //   ⇒ 语义收窄(不是调阈值):**宽限只该覆盖"糙点"(位移),不该覆盖"长按"(时长)** ✓
            //     宽限档的时长上限 = 点按窗口 + 0.03s 裕量(盖住老病例 305ms ✓,挡住 ≥359ms ✓)
            let heldCeiling = wide ? policy.maxDuration + 0.03 : policy.maxDuration
            // ② 重量门:一轮里最重的触点都太轻 ⇒ 不是有意点按(见 minContactSize 的病例 ✓)
            guard snap.maxSize >= policy.minContactSize else {
                // ★ 1 指连发静默(2026-11-05,对账实测):现存洪水 98% 是 1 指(size 0.3–0.6,
                //   <10s 内成串)—— 搭着/掠着本来就不可能成功(只认 3/4 指),理由对排查零信息量。
                //   0 指空轮的静默(上面那条)只是小头;这行才是主药。≥2 指的过轻仍留理由 ✓
                guard snap.fingerCount >= 2 else { return .rejected("") }
                return .rejected(String(format: "触点过轻(最重 %.2f < 下限 %.2f · %d 指 ⇒ 搭着/掠着,不是轻点)",
                                        snap.maxSize, policy.minContactSize, snap.fingerCount))
            }

            // ★ 太大 = 掌心/掌缘压到触摸板(2026-09-24 用户实报「打字时手心碰到触摸板误触」✓)
            //   与"重量门"是**两个方向**的门:那个挡"太小"(搭着/掠着),这个挡"太大"(不是手指 ✓)
            //   同重量门:0/1 指本来就不可能构成 3/4 指点按,静默丢弃避免打字擦边向主线程高频派发 glog ✓
            guard policy.maxMajor <= 0 || snap.maxMajorAxis <= policy.maxMajor else {
                guard snap.fingerCount >= 2 else { return .rejected("") }
                return .rejected(String(format: "触点太大(主轴 %.1f > 上限 %.1f · %d 指 ⇒ 掌心/掌缘,不是手指)",
                                        snap.maxMajorAxis, policy.maxMajor, snap.fingerCount))
            }
            // ⚠️ 时长下限被挡时**给个理由**(原来是空串 ⇒ 静默丢掉,排查时看不见 ✗)——
            // 它走的是下面那条统一的"不动作"日志 ⇒ 不新增日志行 ✓
            guard snap.held >= policy.minDuration else {
                return .rejected(String(format: "时长 %.0fms < 下限 %.0fms",
                                        snap.held * 1000, policy.minDuration * 1000))
            }
            guard (snap.fingerCount == 3 || snap.fingerCount == 4),
                  snap.held <= heldCeiling else {
                // 一指的普通点按：不进账（只在可能相关的局里留账，便于对账"漏在哪一档"）
                guard snap.fingerCount >= 2 || snap.palmCount > 0 else { return .rejected("") }
                let st = snap.statesSeen.map(String.init).joined(separator: "/")
                return .rejected(String(format: "%d 指(豁免掌 %d)[state %@]%.0fms 位移 norm=%.4f abs=%.1f size=%.1f major=%.1f → 不动作(只认 3/4 指,且落齐后 ≤%.0fms;整轮 %.0fms)",
                                        snap.fingerCount, snap.palmCount, st, snap.held * 1000,
                                        snap.normalizedMove, snap.absoluteMove, snap.maxSize, snap.maxMajorAxis,
                                        heldCeiling * 1000, snap.heldTotal * 1000))
            }
            if snap.sawFrameGap {
                return .rejected(String(format: "%d 指 帧间隔 >%.0fms(丢帧 ⇒ 位移不可信)⇒ 不动作",
                                        snap.fingerCount, policy.maxFrameGap * 1000))
            }
            if snap.releaseSpan > policy.maxReleaseSpan {
                return .rejected(String(format: "%d 指 抬手用了 %.0fms(>%.0fms)⇒ 不是点按",
                                        snap.fingerCount, snap.releaseSpan * 1000, policy.maxReleaseSpan * 1000))
            }
            // ★★ 2026-10-10 定案:**宽限只放宽时长,不再放宽位移** —— 用户实报 4 次 + 系统自证 ✓
            //   最后那两发的日志(用户「又误触了三指」):
            //     `三指 284ms norm=0.1925 abs=29.3pt → 唤起(拖后宽限)` ✗
            //     1.2s 后 `⚠️ 之后系统在拖拽 ⇒ 撤销这次唤起(拖拽误触)` ✓✓ ← 系统自己说是拖拽
            //   ⇒ 那条 0.25 的位移余量(正常门是 0.05 = 5 倍 ✗)就是放行它们的口子 ✓
            //   **代价(照实记账)**:2026-09-25 你报的那件"拖完窗边框、第一下要按两次"会回来 ✗
            //     —— 那种形状(norm 0.185)与滑动尾巴(norm 0.12–0.19)**完全重叠** ✗
            //     ⇒ 两者只能保一个,而误触的代价明显更烦人 ✓(要退回来:把这一行改回 wide ? … ✓)
            if snap.normalizedMove > policy.maxMove {
                return .slide(norm: snap.normalizedMove)
            }
            // ★ 拖移证据门:按压期间系统按下过鼠标 ⇒ 这不是轻点,是拖移的起手/全程(规格表二 ✓)。
            //   放在滑动判定**之后**:大位移的局照旧按"让给系统"报(不改口 ✓),只有"本该生效"
            //   的局才被它拦下 —— 日志里它一出现,就说明真拦住了一次误触 ✓
            //   ★ 拖后宽限(wide):刚拖完 + 系统又来抢 ⇒ 那一下"点击/小拖"反正已经发生、
            //   收不回来,面板照给(用户 2026-09-25 裁定:「任何时候三指都应该是唤起手势」);
            //   真拖已在上面那道宽门(0.33s)被挡 ✓;位移那道门 2026-10-10 起与正常路径同一个值 ✓
            if dragEvidence, !wide {
                return .rejected("按压期间出现过鼠标按下(三指拖移被系统消费的签名)⇒ 让给系统,不动作")
            }
            // ★★ 绝对位移门(2026-10-15,见 Policy.maxAbsoluteMove 的注释 ✓):
            //   放在拖移证据门**之后**(那一门更有信息量,先让它说话 ✓;语料对照过 ✓)
            //   norm 0.0412/abs 6.3pt 的"两指滚动+第三指搭一下"就是从 norm 门溜进来的 ✗
            if snap.absoluteMove > policy.maxAbsoluteMove {
                return .rejected(String(format: "绝对位移 %.1fpt > 上限 %.1fpt(%d 指 ⇒ 点按不会拖这么远;是滚动/滑动搭进来的形状)",
                                        snap.absoluteMove, policy.maxAbsoluteMove, snap.fingerCount))
            }
            // ★ 最老触点年龄门(2026-10-08 病例,日志 1126162–1129383):
            //   三指**长按** 4s ⇒ 自愈重置每秒把账本洗一次 ⇒ 抬手时"最后一段 180ms/零位移"
            //   形状是教科书级轻点 ⇒ 误唤起 ✗。轨迹(含落板时刻)跨重置保活之后,
            //   "本该生效"的局里若最老触点比"点按窗口 + 落齐散差裕量"还老 ⇒
            //   那是长按的**尾巴**,不是轻点 ✗
            //   放在滑动/证据门**之后**:只有"本该生效"的局才被它拦下 ✓;
            //   合法局全在 ≤0.30s(宽限 0.50s)窗口内 —— `pressHoldRange` 分支当前不可达,
            //   不存在合法的长按局 ✓;掌豁免触点不算年龄(搭掌点按是既有手势 ✗不能修没)
            let ageCeiling = heldCeiling + 0.3
            if snap.maxContactAge > ageCeiling {
                return .rejected(String(format: "%d 指 最老触点已在板 %.1fs(>%.1fs ⇒ 长按的尾巴,不是轻点)",
                                        snap.fingerCount, snap.maxContactAge, ageCeiling))
            }
            if snap.held > heldCeiling {
                guard snap.fingerCount == 4, policy.pressHoldRange.contains(snap.held) else {
                    return .rejected(String(format: "%d 指 %.0fms(超出点按 %.0fms 且不在按住的 %.2f–%.2fs 窗口)⇒ 不动作",
                                            snap.fingerCount, snap.held * 1000,
                                            heldCeiling * 1000,
                                            policy.pressHoldRange.lowerBound, policy.pressHoldRange.upperBound))
                }
                return .fireFour(held: snap.held * 1000, norm: snap.normalizedMove, abs: snap.absoluteMove,
                                 maxSize: snap.maxSize, maxMajor: snap.maxMajorAxis)
            }
            return snap.fingerCount == 4
                ? .fireFour(held: snap.held * 1000, norm: snap.normalizedMove, abs: snap.absoluteMove,
                            maxSize: snap.maxSize, maxMajor: snap.maxMajorAxis)
                : .fireThree(held: snap.held * 1000, norm: snap.normalizedMove, abs: snap.absoluteMove,
                             maxSize: snap.maxSize, maxMajor: snap.maxMajorAxis)
        }

        /// 标记"本轮已生效"（按压触发那条路用；抬手不再按点按重复计）
        public mutating func markFired() { fired = true }
        public var hasFired: Bool { fired }

        public func snapshot(now: Double) -> Snapshot {
            var s = Snapshot()
            s.fingerCount = max(maxTracks, live.filter { !$0.isPalm }.count)
            s.held = now - (countedSince > 0 ? countedSince : beganAt)
            s.heldTotal = now - beganAt
            s.normalizedMove = maxNormMove
            s.absoluteMove = maxAbsMove
            s.palmCount = palmCount
            s.maxSize = maxSize
            s.maxMajorAxis = maxMajorAxis
            s.statesSeen = statesSeen.sorted()
            s.sawFrameGap = sawFrameGap
            s.releaseSpan = firstLiftAt > 0 ? now - firstLiftAt : 0
            s.carriedContacts = carried
            s.maxContactAge = live.filter { !$0.isPalm }.map { now - $0.landedAt }.max() ?? 0
            s.peakSpeed = geoPeakSpeed
            s.liftSpeed = geoLiftSpeed
            s.dirFlips = geoDirFlips
            return s
        }

        /// 仅供单测/诊断:当前存活轨迹摘要（`internal` ⇒ 不进公开 API ✓）
        var debugTracks: [(id: Int32, x: Double, lastSeen: Double, isPalm: Bool)] {
            live.map { ($0.id, $0.lastNorm.x, $0.lastSeen, $0.isPalm) }
        }

        // MARK: 内部

        private func isPalm(_ c: Contact) -> Bool {
            c.size >= policy.palmSize || c.majorAxis >= policy.palmMajorAxis
        }

        /// 同 id 的、且这一帧还没被别人认领的轨迹
        private func freeIndex(ofTrackWithID id: Int32, claimed: Set<Int>) -> Int? {
            live.indices.first { live[$0].id == id && !claimed.contains($0) }
        }

        /// 续接目标（**按序配对**，不是"最近邻"）。
        ///
        /// ⚠️ 2026-09-22 单测抓到:第一版写成"最近邻 + 并列取先"⇒ 在**并列距离**下会把整批触点**错位配对** ✗
        ///   实测量到(三指拖拽,每帧 id 全换):
        /// ```
        /// [claim] c=140@0.460 -> i=1(旧 id=131)   ← 本该配 i=0(旧 id=130)
        /// [claim] c=141@0.490 -> i=2(旧 id=132)
        /// [claim] c=142@0.520 -> 新建轨迹!        ← 多出幽灵轨迹
        /// ⇒ 三指拖拽被数成 5 指 ✗ ⇒ 判成"不动作"(而不是"滑动")
        /// ```
        /// 真机上新 id 是**按触点顺序**发的(日志:100/101/102 → 110/111/112 → 120… ✓)
        /// ⇒ 口径:剩下的触点与剩下的**未认领轨迹按 id 升序一一配对** ✓,并且只保留
        ///   "落点在 `carryRadius` 内"的那些配对 ✓ —— 距离只当**门禁**,不当排序依据 ✓
        private func carryAssignment(for contacts: [Contact], at now: Double,
                                     claimed: Set<Int>) -> [Int32: Int] {
            let trackIDs = live.indices
                .filter { !claimed.contains($0) && now - live[$0].lastSeen <= policy.carryWindow }
                .sorted { live[$0].id < live[$1].id }
            let sorted = contacts.sorted { $0.id < $1.id }
            var out: [Int32: Int] = [:]        // contact.id → live 下标
            for (c, ti) in zip(sorted, trackIDs) {
                let d = dist(live[ti].lastNorm, c.normalized)
                guard d <= policy.carryRadius else { continue }
                out[c.id] = ti
            }
            return out
        }

        private func dist(_ a: Point, _ b: Point) -> Double {
            let dx = a.x - b.x, dy = a.y - b.y
            return (dx * dx + dy * dy).squareRoot()
        }
    }
}
