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
    /// 贴边吸附容差（与 `DockAlwaysOnPolicy` 保持一致，覆盖 macOS Sequoia 8pt 平铺边距）。
    public static let snapTolerance: CGFloat = 12

    /// 跨屏搬窗的尺寸意图分类，供执行器与事后对位器（`reconcileAchievedOrigin`）共用。
    public enum SizingIntent: String, Equatable, Sendable {
        case fillScreen
        case preserveTiledProportion
        case fitToTarget
        case keepSize
        /// 按原始 `planned.frame` 精确原位恢复，不做 `.fillScreen` 居中、贴边重算或单屏夹紧。
        case exactFrame
    }

    /// `planFrame` 的纯函数输出：目标整点矩形、是否需要调整尺寸、以及此次尺寸意图。
    public struct PlannedFrame: Equatable, Sendable {
        public var frame: CGRect
        public var resize: Bool
        public var intent: SizingIntent

        public init(frame: CGRect, resize: Bool, intent: SizingIntent) {
            self.frame = frame
            self.resize = resize
            self.intent = intent
        }
    }

    private static func roundedRect(_ rect: CGRect) -> CGRect {
        CGRect(
            x: rect.origin.x.rounded(),
            y: rect.origin.y.rounded(),
            width: max(1, rect.width.rounded()),
            height: max(1, rect.height.rounded())
        )
    }

    /// **要不要撑满**(纯函数):窗口面积 / 源屏可见区面积 > 门槛(**严格大于**)。
    /// 用**面积**而不是宽/高分别卡:半屏贴边的窗(50%×100%)占比正好 0.5 ——
    /// 用户口径是"**超过** 1/2 才全屏" ⇒ 边界归**保持**(0.5 不撑 ✓);
    /// 想让它撑 ⇒ 门槛调低一格(如 49)✓
    public static func shouldFill(window: CGSize, inVisible source: CGSize, minRatio: Double) -> Bool {
        guard minRatio < 1.0 else { return false }
        let wa = max(window.width, 0) * max(window.height, 0)
        let sa = max(source.width, 1) * max(source.height, 1)
        return wa / sa > minRatio
    }

    /// 跨屏落点与尺寸规划（三姿态纯函数，输出均为整点坐标）：
    ///  1. **Full-Fill**（`.fillScreen`，或 `.adaptive` 且面积占比超限 / 宽高均 ≥ 92%）：铺满目标可见区。
    ///  2. **Edge-Tiled / Axis-Spanning**（`.adaptive` 且贴合源屏轴/边）：按比例与贴边边距重铺至目标屏。
    ///  3. **Floating / KeepSize**：不超过目标可见区尺寸（超限则缩至能放下），并按剩余活动空间双射映射位置。
    public static func planFrame(current: CGRect, source: CGRect, target: CGRect,
                                 placement: Placement = defaultPlacement,
                                 landing: Landing = defaultLanding,
                                 fillMinRatio: Double = ScreenMovePolicy.fillMinRatio) -> PlannedFrame {
        let isNearFullSource = fillMinRatio < 1.0
            && source.width > 1 && source.height > 1
            && current.width >= source.width * 0.92
            && current.height >= source.height * 0.92
        let isFullFill = placement == .fillScreen
            || (placement == .adaptive
                && (shouldFill(window: current.size, inVisible: source.size, minRatio: fillMinRatio)
                    || isNearFullSource))
        if isFullFill {
            return PlannedFrame(frame: roundedRect(target), resize: true, intent: .fillScreen)
        }

        if placement == .adaptive, fillMinRatio < 1.0, source.width > 1, source.height > 1 {
            let touchesTop = current.minY <= source.minY + snapTolerance
            let touchesBottom = current.maxY >= source.maxY - snapTolerance
            let touchesLeft = current.minX <= source.minX + snapTolerance
            let touchesRight = current.maxX >= source.maxX - snapTolerance
            let spansHeight = touchesTop && touchesBottom
            let spansWidth = touchesLeft && touchesRight

            if spansHeight && (touchesLeft || touchesRight) {
                let topMargin = min(max(current.minY - source.minY, 0), snapTolerance)
                let bottomMargin = min(max(source.maxY - current.maxY, 0), snapTolerance)
                let newH = max(1, (target.height - topMargin - bottomMargin).rounded())
                let newY = (target.minY + topMargin).rounded()
                let widthRatio = min(max(current.width / source.width, 0.05), 1.0)
                var newW = max(1, min(target.width.rounded(), max(1, (target.width * widthRatio).rounded())))
                let newX: CGFloat
                if touchesLeft && !touchesRight {
                    let leftMargin = min(max(current.minX - source.minX, 0), snapTolerance)
                    newX = (target.minX + leftMargin).rounded()
                    newW = max(1, min(newW, (target.maxX - newX).rounded()))
                } else if touchesRight && !touchesLeft {
                    let rightMargin = min(max(source.maxX - current.maxX, 0), snapTolerance)
                    newW = max(1, min(newW, (target.width - rightMargin).rounded()))
                    newX = (target.maxX - rightMargin - newW).rounded()
                } else {
                    newX = target.minX.rounded()
                }
                let out = roundedRect(CGRect(x: newX, y: newY, width: newW, height: newH))
                let needsResize = abs(out.width - current.width) > 0.5 || abs(out.height - current.height) > 0.5
                return PlannedFrame(frame: out, resize: needsResize, intent: .preserveTiledProportion)
            } else if spansHeight {
                let topMargin = min(max(current.minY - source.minY, 0), snapTolerance)
                let bottomMargin = min(max(source.maxY - current.maxY, 0), snapTolerance)
                let newH = max(1, (target.height - topMargin - bottomMargin).rounded())
                let newY = (target.minY + topMargin).rounded()
                let newW = max(1, min(current.width, target.width).rounded())
                let rawX: CGFloat
                switch landing {
                case .relative:
                    let slackSrcX = source.width - current.width
                    let rx = slackSrcX > 1 ? min(max((current.minX - source.minX) / slackSrcX, 0), 1) : 0.5
                    rawX = (target.minX + rx * max(0, target.width - newW)).rounded()
                case .center:
                    rawX = (target.midX - newW / 2).rounded()
                }
                let clampedX = min(max(rawX, target.minX), max(target.minX, target.maxX - newW)).rounded()
                let out = roundedRect(CGRect(x: clampedX, y: newY, width: newW, height: newH))
                let needsResize = abs(out.width - current.width) > 0.5 || abs(out.height - current.height) > 0.5
                return PlannedFrame(frame: out, resize: needsResize, intent: .preserveTiledProportion)
            } else if spansWidth && (touchesTop || touchesBottom) {
                let leftMargin = min(max(current.minX - source.minX, 0), snapTolerance)
                let rightMargin = min(max(source.maxX - current.maxX, 0), snapTolerance)
                let newW = max(1, (target.width - leftMargin - rightMargin).rounded())
                let newX = (target.minX + leftMargin).rounded()
                let heightRatio = min(max(current.height / source.height, 0.05), 1.0)
                var newH = max(1, min(target.height.rounded(), max(1, (target.height * heightRatio).rounded())))
                let newY: CGFloat
                if touchesTop && !touchesBottom {
                    let topMargin = min(max(current.minY - source.minY, 0), snapTolerance)
                    newY = (target.minY + topMargin).rounded()
                    newH = max(1, min(newH, (target.maxY - newY).rounded()))
                } else if touchesBottom && !touchesTop {
                    let bottomMargin = min(max(source.maxY - current.maxY, 0), snapTolerance)
                    newH = max(1, min(newH, (target.height - bottomMargin).rounded()))
                    newY = (target.maxY - bottomMargin - newH).rounded()
                } else {
                    newY = target.minY.rounded()
                }
                let out = roundedRect(CGRect(x: newX, y: newY, width: newW, height: newH))
                let needsResize = abs(out.width - current.width) > 0.5 || abs(out.height - current.height) > 0.5
                return PlannedFrame(frame: out, resize: needsResize, intent: .preserveTiledProportion)
            }
        }

        // Posture 3: Floating / KeepSize
        let outW = max(1, min(current.width, target.width).rounded())
        let outH = max(1, min(current.height, target.height).rounded())
        let needsResize = abs(outW - current.width) > 0.5 || abs(outH - current.height) > 0.5
        let x: CGFloat
        let y: CGFloat
        switch landing {
        case .relative:
            let slackSrcX = source.width - current.width
            let rx = slackSrcX > 1 ? min(max((current.minX - source.minX) / slackSrcX, 0), 1) : 0.5
            x = (target.minX + rx * max(0, target.width - outW)).rounded()
            let slackSrcY = source.height - current.height
            let ry = slackSrcY > 1 ? min(max((current.minY - source.minY) / slackSrcY, 0), 1) : 0.0
            y = (target.minY + ry * max(0, target.height - outH)).rounded()
        case .center:
            x = (target.midX - outW / 2).rounded()
            y = (target.midY - outH / 2).rounded()
        }
        let clamped = roundedRect(clamp(CGRect(x: x, y: y, width: outW, height: outH), into: target))
        return PlannedFrame(frame: clamped, resize: needsResize, intent: needsResize ? .fitToTarget : .keepSize)
    }

    /// 目标 frame：委托 `planFrame(...).frame`。
    public static func targetFrame(current: CGRect, source: CGRect, target: CGRect,
                                   placement: Placement = defaultPlacement,
                                   landing: Landing = defaultLanding,
                                   fillMinRatio: Double = ScreenMovePolicy.fillMinRatio) -> CGRect {
        planFrame(
            current: current,
            source: source,
            target: target,
            placement: placement,
            landing: landing,
            fillMinRatio: fillMinRatio
        ).frame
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
    public enum OverflowRule: String, CaseIterable, Sendable {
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
        let y = target.minY.rounded()
        return CGPoint(x: x.rounded(), y: y)
    }

    /// 根据 App 实际接受的尺寸（受最小/最大尺寸、固定宽高或字符网格约束）重新校准落点原点：
    ///  1. 超出目标矩形（`> target + 2pt`）：宽超按 `overflowRule`，高超保住上沿 `target.minY`；未超那轴夹进目标区。
    ///  2. 本意撑满（`.fillScreen`）但 App 上限导致显著偏小（`> 16pt`）：居中显示而非悬在左上角。
    ///  3. 其余情况：夹进目标区，并在右贴边平铺场景保持右侧对齐。
    public static func reconcileAchievedOrigin(planned: PlannedFrame,
                                               achieved: CGSize,
                                               in target: CGRect,
                                               overflowRule: OverflowRule) -> CGPoint {
        if planned.intent == .exactFrame {
            return CGPoint(x: planned.frame.minX.rounded(), y: planned.frame.minY.rounded())
        }

        if achieved.width > target.width + 2 || achieved.height > target.height + 2 {
            let x: CGFloat
            if achieved.width > target.width + 2 {
                switch overflowRule {
                case .keepLeft:  x = target.minX
                case .center:    x = target.midX - achieved.width / 2
                case .keepRight: x = target.maxX - achieved.width
                }
            } else {
                x = min(max(planned.frame.minX, target.minX), max(target.minX, target.maxX - achieved.width))
            }

            let y: CGFloat
            if achieved.height > target.height + 2 {
                y = target.minY
            } else {
                y = min(max(planned.frame.minY, target.minY), max(target.minY, target.maxY - achieved.height))
            }
            return CGPoint(x: x.rounded(), y: y.rounded())
        }

        if planned.intent == .fillScreen
            && (target.width - achieved.width > 16 || target.height - achieved.height > 16) {
            return CGPoint(
                x: max(target.minX, target.midX - achieved.width / 2).rounded(),
                y: max(target.minY, target.midY - achieved.height / 2).rounded()
            )
        }

        let isRightSnapped = planned.intent == .preserveTiledProportion
            && abs(planned.frame.maxX - target.maxX) <= snapTolerance
            && planned.frame.minX > target.minX + snapTolerance
        let desiredX: CGFloat
        if isRightSnapped {
            let rightMargin = max(0, target.maxX - planned.frame.maxX)
            desiredX = target.maxX - rightMargin - achieved.width
        } else {
            desiredX = planned.frame.minX
        }
        let isBottomSnapped = planned.intent == .preserveTiledProportion
            && abs(planned.frame.maxY - target.maxY) <= snapTolerance
            && planned.frame.minY > target.minY + snapTolerance
        let desiredY: CGFloat
        if isBottomSnapped {
            let bottomMargin = max(0, target.maxY - planned.frame.maxY)
            desiredY = target.maxY - bottomMargin - achieved.height
        } else {
            desiredY = planned.frame.minY
        }
        let x = min(max(desiredX, target.minX), max(target.minX, target.maxX - achieved.width))
        let y = min(max(desiredY, target.minY), max(target.minY, target.maxY - achieved.height))
        return CGPoint(x: x.rounded(), y: y.rounded())
    }

    /// 判断两帧矩形在容差内是否已收敛，供执行器探测 App 约束上限并提前结束重试。
    public static func hasConverged(first: CGRect, second: CGRect, tolerance: CGFloat = 1.5) -> Bool {
        abs(first.minX - second.minX) <= tolerance
            && abs(first.minY - second.minY) <= tolerance
            && abs(first.width - second.width) <= tolerance
            && abs(first.height - second.height) <= tolerance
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
        public var intent: SizingIntent

        public init(id: UInt32, targetFrame: CGRect, resize: Bool, intent: SizingIntent = .keepSize) {
            self.id = id
            self.targetFrame = targetFrame
            self.resize = resize
            self.intent = intent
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
            let plannedFrame = planFrame(
                current: c.bounds,
                source: sourceVisible,
                target: targetVisible,
                placement: placement,
                landing: landing,
                fillMinRatio: fillMinRatio
            )
            planned.append(PlannedWindowMove(
                id: c.id,
                targetFrame: plannedFrame.frame,
                resize: plannedFrame.resize,
                intent: plannedFrame.intent
            ))
        }
        return planned
    }
}
