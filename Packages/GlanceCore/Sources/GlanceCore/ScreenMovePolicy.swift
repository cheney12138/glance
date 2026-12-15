import CoreGraphics

/// 把一扇窗**搬到另一块屏**时的落点计算（纯函数，可单测）。
///
/// 用户口径（2026-09-22）：「在当前落焦的 app 上使用快捷键之后，直接移动到另一块屏幕」——
/// 所以这是**脱面板的全局动作**，与选中的是哪一格无关 ✓
///
/// 三条口径：
///  1. **尺寸不变**（pt 原样搬 ✓）。按目标屏比例缩放读起来像"窗口变了" ✗
///  2. **位置**由 `Landing` 决定，默认 `.relative`（源屏上的相对位置等比映射 ✓，
///     与用鼠标把窗口拖到另一块屏时 macOS 的表现一致 ✓）。想改成"落在那块屏正中" ⇒ 改一行 ✓
///  3. **夹紧**：放得下就完全放进目标矩形 ✓；放不下（窗比那块屏还大）⇒ 保证**上沿与左沿**可见
///     （Quartz 坐标里 y 越小越靠上 ⇒ 保住 `minY = target.minY` ✓）—— 标题栏在那一侧 ✓
///
/// ⚠️ 坐标系：**不在这里换算**。调用方给的三个矩形必须在**同一套坐标**里
///   （本仓统一用 Quartz 全局坐标 —— `WindowRecord.bounds` 与 `WindowEnumerator.quartzFrame(of:)`
///   都是这一套 ✓）。换算属于基础设施层，塞进纯函数就是下一次错位的温床 ✗
public enum ScreenMovePolicy {

    public enum Landing: String, CaseIterable {
        /// 保持它在源屏上的**相对位置**（等比映射）—— 默认 ✓
        case relative
        /// 落在那块屏的**正中** ✓
        case center

        public var displayName: String {
            switch self {
            case .relative: return "按相对位置"
            case .center: return "落在屏幕正中"
            }
        }
    }

    /// **搬过去之后要不要改尺寸**（2026-09-22 用户口径:「移动过去之后能默认撑满整个屏幕吗, 不是全屏」）
    public enum Placement: String, CaseIterable {
        /// **撑满目标屏的可见区** —— 默认 ✓。注意它是"铺满",**不是 macOS 全屏**:
        /// 不进独立 Space、不播全屏动画、也不改窗口的"全屏"状态 ✓
        /// (全屏是系统概念,要走 `AXFullScreen`;用户明确说了「不是全屏」✗)
        case fillScreen
        /// 保留原来的 pt 尺寸,只挪位置 ✓（第一版的默认;留着,一行就能切回来）
        case keepSize
        /// **看占比下菜**(2026-09-25 用户口径:「有的窗口不适合全屏…超过 1/2 原显示器占比的才全屏」):
        /// 窗口面积占**源屏可见区面积** ≥ `fillMinRatio` ⇒ 撑满;否则保持原尺寸(位置按 `landing`)✓
        /// —— 小窗(弹窗/小工具)被撑爆是"替它重新设计",保持才是尊重 ✓
        case adaptive

        public var displayName: String {
            switch self {
            case .fillScreen: return "撑满屏幕"
            case .keepSize: return "保持原尺寸"
            case .adaptive: return "按占比自适应"
            }
        }
    }

    public static let defaultLanding: Landing = .relative
    /// 默认**按占比自适应**(2026-09-25 取代 09-22 的「一律撑满」:小窗被撑爆的实报见 `.adaptive`)
    public static let defaultPlacement: Placement = .adaptive
    /// 撑满门槛(**面积占比**,默认 0.5):0 = 全部撑满(≈ 09-22 旧默认),1 = 全部保持(≈ keepSize)。
    /// `var` 只是给 App 侧喂档位的口子;纯函数一律走参数 ✓
    public static var fillMinRatio: Double = 0.5

    /// **要不要撑满**(纯函数):窗口面积 / 源屏可见区面积 > 门槛(**严格大于**)。
    /// 用**面积**而不是宽/高分别卡:半屏贴边的窗(50%×100%)占比正好 0.5 ——
    /// 用户口径是"**超过** 1/2 才全屏" ⇒ 边界归**保持**(0.5 不撑 ✓);
    /// 想让它撑 ⇒ 门槛调低一格(如 49)✓
    public static func shouldFill(window: CGSize, inVisible source: CGSize, minRatio: Double) -> Bool {
        let wa = max(window.width, 0) * max(window.height, 0)
        let sa = max(source.width, 1) * max(source.height, 1)
        return wa / sa > minRatio
    }

    /// 目标 frame：
    ///  · `.fillScreen` ⇒ **就是目标矩形本身**（可见区 ⇒ 自动避开菜单栏与 Dock ✓；位置与源尺寸无关 ✓）
    ///  · `.keepSize`   ⇒ 尺寸不变，位置按 `landing` 算，再夹紧 ✓
    public static func targetFrame(current: CGRect, source: CGRect, target: CGRect,
                                   placement: Placement = defaultPlacement,
                                   landing: Landing = defaultLanding,
                                   fillMinRatio: Double = ScreenMovePolicy.fillMinRatio) -> CGRect {
        let effective: Placement = placement == .adaptive
            ? (shouldFill(window: current.size, inVisible: source.size, minRatio: fillMinRatio)
               ? .fillScreen : .keepSize)
            : placement
        if effective == .fillScreen { return target }
        let size = current.size
        var origin: CGPoint
        switch landing {
        case .relative:
            let rx = source.width > 0 ? (current.minX - source.minX) / source.width : 0
            let ry = source.height > 0 ? (current.minY - source.minY) / source.height : 0
            origin = CGPoint(x: target.minX + rx * target.width, y: target.minY + ry * target.height)
        case .center:
            origin = CGPoint(x: target.midX - size.width / 2, y: target.midY - size.height / 2)
        }
        return clamp(CGRect(origin: origin, size: size), into: target)
    }

    /// 夹进目标矩形（见文件头第 3 条 ✓）
    public static func clamp(_ rect: CGRect, into target: CGRect) -> CGRect {
        var r = rect
        if r.width <= target.width {
            r.origin.x = min(max(r.minX, target.minX), target.maxX - r.width)
        } else {
            r.origin.x = target.minX
        }
        if r.height <= target.height {
            r.origin.y = min(max(r.minY, target.minY), target.maxY - r.height)
        } else {
            r.origin.y = target.minY       // 太高 ⇒ 保住**上沿**（标题栏那一侧 ✓）
        }
        return r
    }

    /// **塞不下时长出来的那一截切哪边**(2026-09-24 用户实报后加)。
    ///
    /// 病例(用户原话):「窗口移动有点问题, datagrip 从外接移动到内建之后, 全屏的尺寸有点问题, 最右边跑出去了」
    /// 日志:
    /// ```text
    /// [T33] 搬窗: DataGrip … → 请求 -1728,33 1728x1084(含尺寸) · 实得 -1728,33 **1752x1084** ⚠️ 未达预期
    /// ```
    /// ⇒ 要的是内建屏可见区 **1728** 宽,而 DataGrip 只肯给 **1752**(= 这扇窗自己的**最小宽度**
    ///   比那块屏还宽 ✗)。左缘已钉在可见区左沿 ⇒ 多出来的 **24pt 必然跑出右沿** ✓
    /// ⇒ 24pt 是切定了,唯一能选的是**切哪边**。按本仓"锚定只能用固定边 / 或居中"的口径,给三档 ✓
    ///
    /// ⚠️ 这是个**视觉决定**,所以做成可试档位、默认 = 现状(切右边)✓ —— 由用户看过再定 ✓
    public enum OverflowRule: String, CaseIterable {
        /// **保住左沿**(现状 ✓ = 左边不切,右边超出去)。macOS 的红绿灯在左边 ⇒ 这一档不碰它们 ✓
        case keepLeft
        /// **居中**:两边各切一半(本例各 12pt)—— 读起来像"故意的" ✓
        case center
        /// **保住右沿**:左边切 24pt(可能碰到红绿灯 ✗,留给"右侧内容更重要"的人 ✓)
        case keepRight

        public var displayName: String {
            switch self {
            case .keepLeft:  return "保住左沿(右边超出)"
            case .center:    return "居中(两边各切一半)"
            case .keepRight: return "保住右沿(左边被切)"
            }
        }
    }

    /// **窗口自己的最小尺寸大于目标矩形时,按实测尺寸重新对位**(纯函数 ✓)
    ///
    /// 只在"实测尺寸 > 目标尺寸"时有意义(否则窗户完全放得下,原样即可 ✓)。
    /// 高度同理:太高就保住**上沿**(标题栏那一侧 ✓,与 `clamp` 同一条口径 ✓)。
    public static func anchorOversized(achieved: CGSize, in target: CGRect,
                                       rule: OverflowRule) -> CGPoint {
        var x = target.minX
        if achieved.width > target.width {
            switch rule {
            case .keepLeft:  x = target.minX
            case .center:    x = target.midX - achieved.width / 2
            case .keepRight: x = target.maxX - achieved.width
            }
        }
        let y = achieved.height > target.height ? target.minY : target.minY
        return CGPoint(x: x, y: y)
    }

    /// 下一块屏（多屏循环 ✓；只有一块屏 ⇒ nil ⇒ 调用方什么都不做 ✓）
    public static func nextScreenIndex(current: Int, count: Int) -> Int? {
        guard count > 1, current >= 0, current < count else { return nil }
        return (current + 1) % count
    }

    /// 批量跨屏搬窗候选窗口输入。
    public struct WindowMoveCandidate: Equatable {
        public var id: UInt32
        public var bounds: CGRect
        public var isMinimized: Bool

        public init(id: UInt32, bounds: CGRect, isMinimized: Bool = false) {
            self.id = id
            self.bounds = bounds
            self.isMinimized = isMinimized
        }
    }

    /// 批量跨屏搬窗计划输出。
    public struct PlannedWindowMove: Equatable {
        public var id: UInt32
        public var targetFrame: CGRect
        public var resize: Bool

        public init(id: UInt32, targetFrame: CGRect, resize: Bool) {
            self.id = id
            self.targetFrame = targetFrame
            self.resize = resize
        }
    }

    /// 为一组同 App 窗口规划跨屏落点与是否缩放，按输入顺序保留首见 `id` 并过滤最小化及退化窗口。
    public static func planGroupMoves(
        candidates: [WindowMoveCandidate],
        sourceVisible: CGRect,
        targetVisible: CGRect,
        placement: Placement = defaultPlacement,
        landing: Landing = defaultLanding,
        fillMinRatio: Double = ScreenMovePolicy.fillMinRatio
    ) -> [PlannedWindowMove] {
        var seen = Set<UInt32>()
        var planned: [PlannedWindowMove] = []
        for c in candidates {
            guard seen.insert(c.id).inserted else { continue }
            guard !c.isMinimized, c.bounds.width > 1, c.bounds.height > 1 else { continue }
            let resize: Bool
            switch placement {
            case .fillScreen:
                resize = true
            case .keepSize:
                resize = false
            case .adaptive:
                resize = shouldFill(window: c.bounds.size, inVisible: sourceVisible.size, minRatio: fillMinRatio)
            }
            let frame = targetFrame(
                current: c.bounds,
                source: sourceVisible,
                target: targetVisible,
                placement: resize ? .fillScreen : .keepSize,
                landing: landing,
                fillMinRatio: fillMinRatio
            )
            planned.append(PlannedWindowMove(id: c.id, targetFrame: frame, resize: resize))
        }
        return planned
    }
}
