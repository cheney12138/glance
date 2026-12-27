import AppKit
import QuartzCore
import SwiftUI

/// 仅被左侧 `SettingsTabRail` 观察的轻量导航态。
///
/// 为什么不放在根 `SettingsView` 的 `@State` 上（2026-12-26 录屏掉帧根因）：
/// 滚动跨组改写根视图 `@State` 会触发整扇设置窗（含 `ScrollView` 与全部 19 行控件）同步重建，
/// 在跨组瞬间阻塞 `NSScrollView` 事务 50–108ms。剥离后跨组仅重绘左侧 192pt 目录，右侧 0 重绘。
@MainActor
final class SettingsNavState: ObservableObject {
    @Published var activeAnchor: String?

    init(initialAnchor: String? = SettingsView.Page.general.anchor(SettingsView.Page.general.groups[0])) {
        self.activeAnchor = initialAnchor
    }
}

/// 零 SwiftUI 重绘的 AppKit `NSScrollView` 滚动监视器（替代 120Hz `GeometryReader + PreferenceKey`）。
///
/// 职责：
/// 1. 挂载在 `ScrollView` 内容内部，直达底层 `NSScrollView`，可靠关闭竖向橡皮筋回弹；
/// 2. 监听 `NSClipView.boundsDidChangeNotification`，用纯 AppKit 几何换算（~2μs）定位当前组并更新 `navState`；
/// 3. 监听 `willStartLiveScroll` / `didEndLiveScroll`，滚动期间静音行悬停底色，杜绝滑过 19 行时反复触发 hover 动画。
@MainActor
final class SettingsScrollSpy {
    private struct MarkerBox {
        let anchor: String
        weak var view: NSView?
    }

    private weak var scrollView: NSScrollView?
    private nonisolated(unsafe) var boundsObserver: NSObjectProtocol?
    private nonisolated(unsafe) var liveEndObserver: NSObjectProtocol?
    private var markers: [MarkerBox] = []

    private var suppressUntil: CFAbsoluteTime = 0
    private var currentPageGroups: [String] = SettingsView.Page.general.groups.map {
        SettingsView.Page.general.anchor($0)
    }
    private var defaultTopAnchor: String? = nil

    var onActiveAnchorChanged: ((String) -> Void)?

    deinit {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        if let liveEndObserver { NotificationCenter.default.removeObserver(liveEndObserver) }
    }

    func configure(page: SettingsView.Page) {
        currentPageGroups = page.groups.map { page.anchor($0) }
        defaultTopAnchor = (page == .about) ? page.topAnchor : nil
    }

    func suppress(for duration: TimeInterval) {
        suppressUntil = max(suppressUntil, CFAbsoluteTimeGetCurrent() + duration)
    }

    /// 跨页切换时瞬间无动画归顶（先中止残留惯性/隐式动画，杜绝从旧页底部生硬滚回顶部的卡顿）。
    func scrollToTopImmediately() {
        guard let sv = scrollView, let docView = sv.documentView else { return }
        let clipView = sv.contentView
        let targetY = topScrollOriginY(clipView: clipView, docView: docView)
        let origin = NSPoint(x: clipView.bounds.origin.x, y: targetY)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            clipView.animator().setBoundsOrigin(origin)
        }
        clipView.setBoundsOrigin(origin)
        sv.reflectScrolledClipView(clipView)
    }

    /// 滚动到指定锚点或页顶；返回是否已由底层 `NSScrollView` 原生完成（未命中标桩时可由调用方回退 `ScrollViewProxy`）。
    @discardableResult
    func scrollTo(anchor: String, topAnchor: String, animated: Bool) -> Bool {
        guard let sv = scrollView, let docView = sv.documentView else { return false }
        let clipView = sv.contentView
        let targetY: CGFloat
        if anchor == topAnchor {
            targetY = topScrollOriginY(clipView: clipView, docView: docView)
        } else {
            markers.removeAll { $0.view == nil }
            guard let markerView = markers.first(where: { $0.anchor == anchor && $0.view?.window === sv.window })?.view else {
                return false
            }
            let rectInDoc = markerView.convert(markerView.bounds, to: docView)
            targetY = clampedOriginY(forMarkerRectInDoc: rectInDoc, clipView: clipView, docView: docView)
        }

        let origin = NSPoint(x: clipView.bounds.origin.x, y: targetY)
        if !animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                clipView.animator().setBoundsOrigin(origin)
            }
            clipView.setBoundsOrigin(origin)
            sv.reflectScrolledClipView(clipView)
            return true
        }

        let duration: TimeInterval = MotionPolicy.reduced ? 0.14 : 0.26
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            ctx.allowsImplicitAnimation = true
            clipView.animator().setBoundsOrigin(origin)
        } completionHandler: { [weak sv] in
            MainActor.assumeIsolated {
                guard let sv else { return }
                sv.reflectScrolledClipView(sv.contentView)
            }
        }
        return true
    }

    private func topScrollOriginY(clipView: NSClipView, docView: NSView) -> CGFloat {
        let insets = clipView.contentInsets
        if clipView.isFlipped {
            return docView.bounds.minY - insets.top
        }
        return max(
            docView.bounds.minY - insets.bottom,
            docView.bounds.maxY + insets.top - clipView.bounds.height
        )
    }

    private func clampedOriginY(
        forMarkerRectInDoc rectInDoc: CGRect,
        clipView: NSClipView,
        docView: NSView
    ) -> CGFloat {
        let insets = clipView.contentInsets
        if clipView.isFlipped {
            let minY = docView.bounds.minY - insets.top
            let maxY = max(minY, docView.bounds.maxY + insets.bottom - clipView.bounds.height)
            let desired = rectInDoc.minY - insets.top
            return min(max(desired, minY), maxY)
        } else {
            let minY = docView.bounds.minY - insets.bottom
            let maxY = max(minY, docView.bounds.maxY + insets.top - clipView.bounds.height)
            let desired = rectInDoc.maxY + insets.top - clipView.bounds.height
            return min(max(desired, minY), maxY)
        }
    }

    func attach(scrollView sv: NSScrollView) {
        sv.verticalScrollElasticity = .none
        guard scrollView !== sv else { return }
        detach()
        scrollView = sv
        sv.contentView.postsBoundsChangedNotifications = true

        let center = NotificationCenter.default
        boundsObserver = center.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: sv.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluateActiveAnchor()
            }
        }
        liveEndObserver = center.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: sv,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluateActiveAnchor()
            }
        }
    }

    func detach() {
        let center = NotificationCenter.default
        if let boundsObserver { center.removeObserver(boundsObserver); self.boundsObserver = nil }
        if let liveEndObserver { center.removeObserver(liveEndObserver); self.liveEndObserver = nil }
        scrollView = nil
    }

    func register(anchor: String, view: NSView) {
        markers.removeAll { $0.view == nil || $0.view === view }
        markers.append(MarkerBox(anchor: anchor, view: view))
    }

    func unregister(view: NSView) {
        markers.removeAll { $0.view == nil || $0.view === view }
    }

    func evaluateActiveAnchor() {
        guard CFAbsoluteTimeGetCurrent() > suppressUntil,
              let sv = scrollView,
              let docView = sv.documentView else { return }

        let svBounds = sv.bounds
        let vh = svBounds.height
        guard vh > 0 else { return }

        func topDistance(of rectInSV: CGRect) -> CGFloat {
            sv.isFlipped ? rectInSV.minY : (svBounds.height - rectInSV.maxY)
        }
        func bottomDistance(of rectInSV: CGRect) -> CGFloat {
            sv.isFlipped ? rectInSV.maxY : (svBounds.height - rectInSV.minY)
        }

        let validSet = Set(currentPageGroups)
        var offsets: [String: CGFloat] = [:]
        offsets.reserveCapacity(currentPageGroups.count)

        markers.removeAll { $0.view == nil }
        for box in markers {
            guard let view = box.view,
                  view.window === sv.window,
                  validSet.contains(box.anchor) else { continue }
            let rectInSV = view.convert(view.bounds, to: sv)
            offsets[box.anchor] = topDistance(of: rectInSV)
        }
        guard !offsets.isEmpty else { return }

        let docRectInSV = docView.convert(docView.bounds, to: sv)
        let contentBottom = bottomDistance(of: docRectInSV)

        // 到底规则：内容已向上滚动 + 底部贴进视口 + 最后一组仍未越过 40pt 判定线 ⇒ 高亮最后一组
        if let lastAnchor = currentPageGroups.last,
           (offsets.values.min() ?? 0) < -1,
           contentBottom <= vh + 2,
           (offsets[lastAnchor] ?? 0) > 40 {
            onActiveAnchorChanged?(lastAnchor)
            return
        }

        let passed = offsets.filter { $0.value <= 40 }
        let current: String? = passed.max { $0.value < $1.value }?.key
            ?? defaultTopAnchor
            ?? offsets.min { $0.value < $1.value }?.key
        if let current {
            onActiveAnchorChanged?(current)
        }
    }
}

private struct SettingsScrollSpyKey: EnvironmentKey {
    static let defaultValue: SettingsScrollSpy? = nil
}

extension EnvironmentValues {
    var settingsScrollSpy: SettingsScrollSpy? {
        get { self[SettingsScrollSpyKey.self] }
        set { self[SettingsScrollSpyKey.self] = newValue }
    }
}

/// 挂在 `ScrollView` 内容 `VStack` 内部的钩子视图：向上回溯必定命中底层 `NSScrollView`，
/// 负责关掉竖向橡皮筋回弹并接管零重绘的滚动监视。
struct SettingsScrollViewProbe: NSViewRepresentable {
    let spy: SettingsScrollSpy

    func makeNSView(context: Context) -> ProbeView {
        ProbeView(spy: spy)
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.spy = spy
        nsView.attachIfPossible()
    }

    final class ProbeView: NSView {
        weak var spy: SettingsScrollSpy?

        init(spy: SettingsScrollSpy) {
            self.spy = spy
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfPossible()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            attachIfPossible()
        }

        func attachIfPossible() {
            guard window != nil, let spy else { return }
            var cursor: NSView? = superview
            while let v = cursor {
                if let sv = v as? NSScrollView {
                    spy.attach(scrollView: sv)
                    return
                }
                cursor = v.superview
            }
        }
    }
}

/// 挂在每个 `SettingsGroup` 标题上的零尺寸锚点标桩（纯 AppKit 几何采样，零 SwiftUI Preference 开销）。
private struct SettingsGroupAnchorProbe: NSViewRepresentable {
    let anchor: String
    let spy: SettingsScrollSpy

    func makeNSView(context: Context) -> MarkerView {
        MarkerView(anchor: anchor, spy: spy)
    }

    func updateNSView(_ nsView: MarkerView, context: Context) {
        nsView.update(anchor: anchor, spy: spy)
    }

    final class MarkerView: NSView {
        private var anchor: String
        private weak var spy: SettingsScrollSpy?

        init(anchor: String, spy: SettingsScrollSpy) {
            self.anchor = anchor
            self.spy = spy
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func update(anchor: String, spy: SettingsScrollSpy) {
            self.anchor = anchor
            self.spy = spy
            if window != nil {
                spy.register(anchor: anchor, view: self)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                spy?.register(anchor: anchor, view: self)
            } else {
                spy?.unregister(view: self)
            }
        }
    }
}

/// 设置窗的可复用件(demo 的 `.group` / `.row` / `.switch` / `.key` / `.tabs` 逐一对应)。
///
/// demo 是数据驱动渲染(`panes` 数组 + `rowHTML`),原生不做那一层:设置项自带 Binding、
/// 录制键自带 State,数据表反而要把状态搬进模型。这里保留 demo 的**结构**:
/// 组(可选小标题)→ 行(标题 + 说明 + 尾部控件 + 发丝)。

// MARK: - 组

struct SettingsGroup<Content: View>: View {
    var label: String? = nil
    /// 侧栏子菜单的滚动锚点(锚点 id = "\(页):\(组名)");nil = 不参与定位
    var anchor: String? = nil
    @ViewBuilder var content: Content
    @Environment(\.settingsScrollSpy) private var scrollSpy

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 组前留白:组间距的另一半(父级组间距 8 + 本段 18 = 26,常态视觉不变)。
            // ⚠️ 锚点 id **不挂在这里**(2026-09-19 二修,用户实评「点击导航过去上面空白留得太多」):
            // 视口顶部另有 18pt 预留带(scrollTopPad),id 挂留白的话导航落点 = 18+18 = 36pt,
            // 空得突兀。id 挂在**标题**上 ⇒ 导航落点 = 预留带 18pt,与手动滚动的边距同一条
            Color.clear.frame(height: SettingsMetrics.anchorHeadroom)
            if let label {
                // 组标题 = 一级标题：16pt Bold + 行首 2.5pt 强调色短标，去掉冗余灰图标避免像可点按钮
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 1.25, style: .continuous)
                        .fill(SettingsTheme.beam)
                        .frame(width: 2.5, height: 14)
                    Text(label)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(SettingsTheme.ink)
                }
                .padding(.bottom, SettingsMetrics.labelGap)
                .id(anchor)   // 锚点 = 标题本体(无标题的组不参与定位)
                .background {
                    if let anchor, let scrollSpy {
                        SettingsGroupAnchorProbe(anchor: anchor, spy: scrollSpy)
                    }
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 行

/// demo `.row`:左一列(标题 + 可选说明)+ 右侧尾部控件,底部一条发丝。
///
/// 纯配置行自身不可点击，不加整行伪可点击灰底（把 hover 反馈严格留在右侧真实交互控件上）。
struct SettingsRow<Trailing: View>: View {
    let title: String
    /// 标题前挂一枚键位胶囊(如 ` App 内切换窗口)。
    var key: String? = nil
    /// 一句话说清"关掉会怎样",不解释实现。**别写 Markdown**:它是 `String`,
    /// `Text(_: some StringProtocol)` 不解析,`**加粗**` 会把星号原样印在纸上。
    var desc: String? = nil
    var hairline: Bool = true
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: SettingsMetrics.rowGap) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        if let key { KeyChip(text: key) }
                        Text(title)
                            .font(SettingsFont.rowTitle)
                            .foregroundStyle(SettingsTheme.ink)
                    }
                    if let desc {
                        Text(desc)
                            .font(SettingsFont.rowDesc)
                            .foregroundStyle(SettingsTheme.ink2)
                            .lineSpacing(4)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: SettingsMetrics.descMaxW, alignment: .leading)
                    }
                }
                Spacer(minLength: 0)
                trailing
            }
            .padding(.vertical, SettingsMetrics.rowPadY)

            if hairline {
                Rectangle()
                    .fill(SettingsTheme.hairline)
                    .frame(height: SettingsMetrics.hairline)
            }
        }
    }
}

/// 隶属于上方父设置项的嵌套子行（如「无窗应用」→「替代程序坞同步收纳」）。
///
/// 视觉语法：父行在子行展开时关闭自身 `hairline`，由本视图通过「左侧缩进 + 2pt 强调从属竖线 +
/// `tabRail` 轻底圆角子卡 + `↳` 符号 + 底部共用发丝线」把父与子包成同一个配置单元，
/// 一眼读出从属关系，避免子选项展开时像平级行一样突兀冒出。
struct SettingsSubRow<Trailing: View>: View {
    let title: String
    var desc: String? = nil
    var hairline: Bool = true
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(SettingsTheme.beam.opacity(0.45))
                    .frame(width: 2)
                    .padding(.vertical, 3)

                HStack(alignment: .center, spacing: SettingsMetrics.rowGap) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(SettingsTheme.ink2.opacity(0.70))
                            Text(title)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(SettingsTheme.ink.opacity(0.92))
                        }
                        if let desc {
                            Text(desc)
                                .font(.system(size: 11.5))
                                .foregroundStyle(SettingsTheme.ink2)
                                .lineSpacing(3.5)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: SettingsMetrics.descMaxW - 24, alignment: .leading)
                        }
                    }
                    Spacer(minLength: 0)
                    trailing
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(SettingsTheme.tabRail)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(SettingsTheme.hairline, lineWidth: SettingsMetrics.hairline)
                        )
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 10)
            .padding(.bottom, SettingsMetrics.rowPadY)

            if hairline {
                Rectangle()
                    .fill(SettingsTheme.hairline)
                    .frame(height: SettingsMetrics.hairline)
            }
        }
    }
}

/// demo `.row-value`:右侧纯文本值(未开启 / 1.0.0 / 已授权)。
struct RowValue: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(SettingsFont.rowValue)
            .monospacedDigit()   // 版本号这类数字右对齐时不跳字
            .foregroundStyle(SettingsTheme.ink2)
    }
}

/// demo `.key`:等宽键位胶囊。**两副相貌,别混用**。
///
/// 2026-09-15 病例(用户实拍):`Tab / ⇧ Tab`、`Q / W / M` 这些只是**键位说明**,
/// 而「触发键」那枚是**能点进去改**的 —— 两者长得一模一样,用户点说明没反应,以为是 bug。
/// 修法:把"能不能改"从**芯片自己身上**说出来 ——
/// · 只读(默认):**无边框** + 文字 `ink2` + 底色减半 = 禁用相貌;
/// · 可改(`editable`,只有触发键):底色足、文字上墨色、**常驻一圈强调色描边**;
/// · 录制中(`highlighted`):描边打满 —— 描边在 = 能改,描边满 = 正在录。
struct KeyChip: View {
    let text: String
    /// 这枚键位**能不能改**(只有「触发键」那枚是 true)
    var editable: Bool = false
    /// 正在录制(只在 editable 时有意义)
    var highlighted: Bool = false

    var body: some View {
        Text(text)
            .font(SettingsFont.key)
            .foregroundStyle(highlighted ? SettingsTheme.beam
                                         : (editable ? SettingsTheme.ink : SettingsTheme.ink2))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(SettingsTheme.keyBg.opacity(editable ? 1 : 0.5))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(SettingsTheme.beam, lineWidth: SettingsMetrics.hairline)
                    // 描边在 = 能改;描边满 = 正在录。只读的那枚一根线都没有
                    .opacity(highlighted ? 1 : (editable ? 0.4 : 0))
            )
            // 录制点灯/熄灭:描边、底色、前景色一起柔和过渡(参数驱动 ⇒ 减少动效下也在演 ✓)
            // 挂在最外层,一处覆盖上面三处色值
            .animation(MotionPolicy.animation(SettingsMotion.status), value: highlighted)
    }
}

/// 权限状态徽标。绿/橙是**状态语义**,不是装饰色:与 `PermissionGuideView` 同一套口径。
struct PermissionBadge: View {
    let granted: Bool

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(granted ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(granted ? "已授权" : "未授权")
                .font(SettingsFont.rowValue)
                .foregroundStyle(SettingsTheme.ink2)
                // 文字换内容时交叉淡化(不是硬跳);与圆点变色同一条曲线、同一拍 ✓
                .contentTransition(.opacity)
        }
        // 授权状态是**异步到达**的(系统弹窗点完之后才变):平滑过渡才不会读成"闪了一下" ✓
        .animation(MotionPolicy.animation(SettingsMotion.status), value: granted)
    }
}

// MARK: - 开关

/// demo `.switch`:关闭是玻璃灰轨道,打开是那条唯一的强调蓝。
/// 自绘而非 `Toggle(.switch)`:原生开关是 51×31 的固定尺寸,跟这张纸的行节奏不成比例
/// (demo 是 34×20 的小号),且 macOS 原生开关没有"轨道染色"这一档。
///
/// **2026-11-25 补物理手感**(覆盖全设置页 19 个开关):hover 轨道提亮 + 按住时拨杆**横向拉宽**。
/// 拉宽而不是等比放大,是与原生 iOS/macOS 拨杆对齐的做法:按住那一刻读作"捏住了它",
/// 松手后胶囊先收回圆形、再弹到另一端 ✓
struct BeamSwitch: View {
    @Binding var isOn: Bool

    private var travel: CGFloat {
        SettingsMetrics.switchW - SettingsMetrics.switchKnob - SettingsMetrics.switchInset * 2
    }

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            // 视觉全部在 `BeamSwitchStyle` 里画:按下态只有 ButtonStyle 拿得到
            // (SwiftUI 没有"正在按下"的环境值;拿 `LongPressGesture` 拼会在快速连点时丢事件 ✗)
            Color.clear.frame(width: SettingsMetrics.switchW, height: SettingsMetrics.switchH)
        }
        .buttonStyle(BeamSwitchStyle(isOn: isOn, travel: travel))
        .focusEffectDisabled(!SettingsTheme.showsFocusRing)
        .accessibilityLabel(isOn ? "已开启" : "已关闭")
    }
}

/// 开关本体的画法(按下拉宽 + hover 提亮)。独立成类型只为拿到 `configuration.isPressed` ✓
private struct BeamSwitchStyle: ButtonStyle {
    let isOn: Bool
    let travel: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        Knob(configuration: configuration, isOn: isOn, travel: travel)
    }

    private struct Knob: View {
        let configuration: Configuration
        let isOn: Bool
        let travel: CGFloat
        @State private var hovering = false

        /// 按住时多出来的 4pt(原生拨杆同样是 16 → 20 那一档)
        private var stretch: CGFloat { configuration.isPressed ? 4 : 0 }
        private var knobWidth: CGFloat { SettingsMetrics.switchKnob + stretch }
        /// 拉宽的左缘:**靠向哪一端由 isOn 决定** —— 开着时右缘不动(向左长),关着时左缘不动 ✓
        /// (居中向两边长会读成"变胖",不是"被捏住")
        private var knobOffsetX: CGFloat {
            let resting = isOn ? SettingsMetrics.switchInset + travel : SettingsMetrics.switchInset
            return isOn ? resting - stretch : resting
        }

        var body: some View {
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(isOn ? SettingsTheme.beam : SettingsTheme.trackOff)
                    // hover:轨道叠一层薄白 + 一圈极浅投影 = "这里有反应"的物理反馈
                    .overlay(Capsule().fill(Color.white.opacity(hovering ? 0.10 : 0)))
                    .shadow(color: .black.opacity(hovering ? 0.10 : 0), radius: 2, y: 1)
                    // ★ 2026-10-08:同上 —— 设置面板自己的动效也必须归 Glance 的开关管 ✓
                    .animation(MotionPolicy.animation(SettingsMotion.tint), value: isOn)
                    .animation(MotionPolicy.animation(SettingsMotion.hover), value: hovering)
                // 拨杆:静止时宽=高 ⇒ 就是个圆;Capsule 只是为了能横向拉长
                Capsule()
                    .fill(.white)
                    .frame(width: knobWidth, height: SettingsMetrics.switchKnob)
                    .shadow(color: .black.opacity(0.35), radius: 1, y: 1)
                    .offset(x: knobOffsetX)
                    .animation(MotionPolicy.animation(SettingsMotion.knob), value: isOn)
                    .animation(MotionPolicy.animation(SettingsMotion.press), value: configuration.isPressed)
            }
            .frame(width: SettingsMetrics.switchW, height: SettingsMetrics.switchH)
            .contentShape(Capsule())
            .onHover { hovering = $0 }
        }
    }
}

// MARK: - 窗口本身

/// 内容区盖不到的那两件事,只能落到窗上:
/// 1. **窗口底色**:`.frame(600×H)` 只是内容,窗口比它高出一条标题栏,不刷底会露白边;
/// 2. **整张纸可拖**:无标题栏窗口若只能拖顶上一条,手感是残的(控件自己会吃掉手势,无误拖);
/// 3. **开窗无位移居中 + 内容自适应重居中**:首帧未就位前先按 `alpha=0` 完成布局并落到光标屏正中,
///    消除先出现在旧位/角落再 0.1s 跳回屏中的闪烁;后续内容尺寸变化(`didResize`)同步保居中。
struct SettingsWindowChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ChromeView() }

    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? ChromeView)?.apply() }

    final class ChromeView: NSView {
        private var closeObserver: NSObjectProtocol?
        private var resizeObserver: NSObjectProtocol?
        private weak var configuredWindow: NSWindow?
        private var isCentering = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // 窗关闭时 SwiftUI 先把本视图摘离窗口(willClose 通知因此没人收 —— 实测),
            // 摘离这一刻就是收工信号
            if window == nil {
                if closeObserver != nil {
                    print("[帧] 设置探针 收工(视图摘离窗口)")
                    FrameProbe.shared.stop()
                }
                teardownObservers()
                configuredWindow = nil
                return
            }
            apply()
        }

        func apply() {
            guard let window else { return }
            window.backgroundColor = SettingsTheme.paperNS
            window.isMovableByWindowBackground = true
            window.isRestorable = false

            if window !== configuredWindow {
                teardownObservers()
                configuredWindow = window

                // 首次挂载且窗口尚未上屏时,先在 alpha=0 下完成 SwiftUI 首轮 .contentSize 定框并居中,
                // 再同帧拉回可见,彻底消灭"先在右上角/旧位闪一下再往左位移"的问题。
                if !window.isVisible {
                    window.alphaValue = 0
                    if window.frame.width > 1, window.frame.height > 1 {
                        recenter(window, preferWindowScreen: false)
                    }
                    DispatchQueue.main.async { [weak self, weak window] in
                        guard let self, let window else { return }
                        self.recenter(window, preferWindowScreen: false)
                        window.alphaValue = 1
                    }
                } else {
                    recenter(window, preferWindowScreen: true)
                }

                resizeObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResizeNotification, object: window, queue: .main
                ) { [weak self, weak window] _ in
                    guard let self, let window else { return }
                    DispatchQueue.main.async { [weak self, weak window] in
                        guard let self, let window else { return }
                        self.recenter(window, preferWindowScreen: true)
                    }
                }

                // 🔬 滚动掉帧排查(2026-09-19 用户「感觉滚动有点掉帧」):设置窗在台期间挂
                // 帧间隔探针,关窗即打 P50/P95/长帧结论 —— 先量再治(每帧都慢 vs 偶发长帧,
                // 药方相反,见 FrameProbe 头注)。trace 门控,常态零开销
                if isTraceEnabled, let content = window.contentView {
                    print("[帧] 设置探针 挂上(contentView=\(type(of: content)))")
                    FrameProbe.shared.start(on: content, label: "设置")
                    closeObserver = NotificationCenter.default.addObserver(
                        forName: NSWindow.willCloseNotification, object: window, queue: .main
                    ) { _ in
                        print("[帧] 设置探针 收工(willClose)")
                        FrameProbe.shared.stop()
                    }
                } else if isTraceEnabled {
                    print("[帧] 设置探针 没挂上(isTrace=\(isTraceEnabled) contentView=\(window.contentView.map { "\($0)" } ?? "nil"))")
                }
            }
        }

        private func recenter(_ window: NSWindow, preferWindowScreen: Bool) {
            guard !isCentering else { return }
            isCentering = true
            defer { isCentering = false }
            CursorScreenAnchor.center(window, preferWindowScreen: preferWindowScreen)
        }

        private func teardownObservers() {
            if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
            if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
            closeObserver = nil
            resizeObserver = nil
        }

        deinit {
            teardownObservers()
        }
    }
}

// MARK: - 分段控件(demo `.tabs` + `.tab-puck`)

/// 设置窗口的**左侧目录栏**:页面行 + 当前页的组子菜单(2026-09-19 用户:
/// 「把每一个目录的一级菜单挪出来,方便点击,不用用户在每个目录里面找」)。
/// 页行点击 = 切页 + 跳第一组;子菜单点击 = 页内滚到对应组(锚点滚动,见 SettingsView.content)。
/// 选中态沿用切换器的"滑动玻璃舌头"(`matchedGeometryEffect`)。
struct SettingsTabRail: View {
    @Binding var page: SettingsView.Page
    @ObservedObject var navState: SettingsNavState
    var onSelectAnchor: (String) -> Void
    /// ★ 2026-11-12 二修:舌头(puck)自己的页 —— 与 `page` 分家(见 tab() 里的病例注释)
    @State private var puckPage: SettingsView.Page = .general
    @State private var greetingSeed = 0
    /// 当前页子菜单的**淡入**系数(2026-11-25:替掉原来那条 `.transition`,见 body 里的病例注释)。
    /// 参数驱动 ⇒ 系统开着「减弱动态效果」也照样演(opacity 不受框架降级影响 ✓)
    @State private var submenuReveal: Double = 1
    @Namespace private var puckNS

    /// 时辰问候:按中国传统的一天分八段(晨/上午/正午/午后/黄昏/夜晚/深夜/破晓前),
    /// 文学一点,深夜两段带一点劝歇的体贴。轻点可换同刻小句子。
    static func greeting(for date: Date, variant: Int = 0) -> (icon: String, text: String) {
        let hour = Calendar.current.component(.hour, from: date)
        let alt = variant % 2 == 1
        switch hour {
        case 5..<8:    return ("sunrise", alt ? "露水未散，写点顺手的代码。" : "晨光熹微，一日方长。")
        case 8..<11:   return ("sun.max", alt ? "窗口齐整，万事有序。" : "日色渐明，事可从容。")
        case 11..<13:  return ("sun.max.fill", alt ? "手边停一停，胃也要照顾。" : "日头正高，先吃口热饭。")
        case 13..<17:  return ("cup.and.saucer", alt ? "风吹纸页，切窗只需一瞬间。" : "日光渐斜，茶要趁热。")
        case 17..<19:  return ("sunset", alt ? "收拾好手头几扇窗再走。" : "暮色四合，归途有风。")
        case 19..<23:  return ("moon.stars", alt ? "玻璃映着灯火，夜色正好。" : "夜色温柔，灯下事慢慢做。")
        case 23...23:  return ("moon.zzz", alt ? "早点合上盖子吧。" : "夜深了，眼睛也该歇歇。")
        default:       return ("sparkles", alt ? "星河未落，注意休息。" : "万籁俱寂，好梦。")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(SettingsView.Page.allCases) { p in
                tab(p)
                if page == p {
                    // 子菜单作为父页的从属树枝：左侧连接竖线居中于父图标（x = sidebarRowPadX + 8pt），
                    // 整条底轨与子菜单等高、无行间断缝，蓝色高亮段严格按子项数 N 等分（总高 / N）并平滑滑动，
                    // 确保任意 N 项拼合后恰好构成 100% 完整轨道；子项文字与一级标题逐像素左对齐（x = sidebarRowPadX + 24pt）。
                    let groupCount = max(p.groups.count, 1)
                    let activeSubIndex: Int = {
                        if let sel = navState.activeAnchor,
                           let idx = p.groups.firstIndex(where: { p.anchor($0) == sel }) {
                            return idx
                        }
                        return 0
                    }()
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(p.groups, id: \.self) { g in
                            subTab(page: p, group: g)
                        }
                    }
                    .background(alignment: .leading) {
                        GeometryReader { geo in
                            let totalH = geo.size.height
                            let segH = totalH / CGFloat(groupCount)
                            ZStack(alignment: .topLeading) {
                                Capsule()
                                    .fill(SettingsTheme.hairline.opacity(0.95))
                                    .frame(width: 1, height: totalH)
                                    .offset(x: 0.5)
                                Capsule()
                                    .fill(SettingsTheme.beam)
                                    .frame(width: 2, height: segH)
                                    .offset(y: CGFloat(activeSubIndex) * segH)
                                    .animation(MotionPolicy.animation(SettingsMotion.puck), value: activeSubIndex)
                            }
                        }
                        .frame(width: 2)
                        .padding(.leading, SettingsMetrics.sidebarRowPadX + 7)
                    }
                    .padding(.top, 4)
                    .padding(.bottom, 9)
                    .opacity(submenuReveal)
                }
                // 四段域间轻分隔：全局 / 三大核心模块 / 操控与快捷键 / 关于
                if p == .general || p == .stage || p == .shortcut {
                    Rectangle()
                        .fill(SettingsTheme.hairline.opacity(0.55))
                        .frame(height: SettingsMetrics.hairline)
                        .padding(.horizontal, SettingsMetrics.sidebarRowPadX)
                        .padding(.vertical, 6)
                }
            }
            .padding(.horizontal, SettingsMetrics.sidebarInset)   // 选中块内缩,不贴侧栏边
            Spacer(minLength: 0)
            // 时辰问候(2026-09-19 五修,用户裁定):从侧栏顶部挪到**底部角落** ——
            // 顶部还给导航(三个目录往上移);字体回系统体,与整页文字样式一致,不另立语言
            TimelineView(.everyMinute) { ctx in
                let mood = Self.greeting(for: ctx.date, variant: greetingSeed)
                HStack(spacing: 5) {
                    Image(systemName: mood.icon)
                        .font(.system(size: 10.5))
                        .foregroundStyle(SettingsTheme.ink2.opacity(0.68))
                    Text(mood.text)
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsTheme.ink2.opacity(0.76))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(MotionPolicy.animation(SettingsMotion.tint)) {
                        greetingSeed &+= 1
                    }
                }
                .help("点一下换句问候")
            }
            .padding(.top, 12)
            .padding(.leading, SettingsMetrics.sidebarInset + SettingsMetrics.sidebarRowPadX)
            .padding(.trailing, SettingsMetrics.sidebarInset)
            .padding(.bottom, 10)

            Rectangle()
                .fill(SettingsTheme.hairline.opacity(0.75))
                .frame(height: SettingsMetrics.hairline)
                .padding(.horizontal, SettingsMetrics.sidebarInset)
                .padding(.bottom, 10)

            SidebarLinksFooter()
                .padding(.horizontal, SettingsMetrics.sidebarInset)
        }
        .onChange(of: page) { _, newPage in
            // 跨页直跳（如「前往快捷键」按钮）在外部改写 page 时同步舌头位置
            if puckPage != newPage {
                withAnimation(MotionPolicy.animation(SettingsMotion.puck)) { puckPage = newPage }
            }
            // 换页的子菜单淡入分两拍(与 SettingsView 的切页淡入同一套写法):
            //   第一拍归零 —— 用 `disablesAnimations` 的事务,保证旧子菜单**不淡出**当帧让位;
            //   第二拍淡回 —— 走 `SettingsMotion.contentSwap`,已被 `MotionPolicy` 纳管 ✓
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) { submenuReveal = 0 }
            DispatchQueue.main.async {
                withAnimation(MotionPolicy.animation(SettingsMotion.contentSwap)) {
                    submenuReveal = 1
                }
            }
        }
    }

    private func tab(_ p: SettingsView.Page) -> some View {
        Button {
            // ★★ 2026-11-12 二修(用户实报:「文字和icon不是同步的, icon跑的要慢一点"):
            //   ① `page` 走禁用动画的事务(所有行同帧就位,文字/图标天生同步 ✓)
            //   ② `puckPage` 只驱动背景舌头(matchedGeometry,不参与布局),单独进动画
            if page == p {
                onSelectAnchor(p.topAnchor)
                return
            }
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) { page = p }
            withAnimation(MotionPolicy.animation(SettingsMotion.puck)) { puckPage = p }
        } label: {
            let isSelected = page == p
            HStack(spacing: 8) {
                Image(systemName: p.icon)
                    .font(.system(size: 13.5, weight: isSelected ? .medium : .regular))
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 16)
                    .foregroundStyle(isSelected ? SettingsTheme.beam : SettingsTheme.ink2.opacity(0.82))
                Text(p.rawValue)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? SettingsTheme.ink : SettingsTheme.ink.opacity(0.84))
                Spacer(minLength: 0)
            }
            .animation(MotionPolicy.animation(SettingsMotion.tint), value: isSelected)
            .padding(.horizontal, SettingsMetrics.sidebarRowPadX)
            .padding(.vertical, 6.5)
            .background {
                if puckPage == p {
                    // 选中块**内缩**(不随行全宽出血):System Settings/DockDoor 的侧栏做法
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(SettingsTheme.puck)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(
                                    LinearGradient(colors: [SettingsTheme.puckLip, .clear],
                                                   startPoint: .top, endPoint: .center),
                                    lineWidth: SettingsMetrics.hairline)
                        )
                        .matchedGeometryEffect(id: "puck", in: puckNS)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled(!SettingsTheme.showsFocusRing)
    }

    /// 组子菜单：缩进与父页标题文字严格共线（x = sidebarRowPadX + 16 + 8 = padX + 24pt），
    /// 左侧等分滑动轨道由外层 `VStack` 统一绘制，此处保持统一单行等高以便 N 等分严格对齐。
    private func subTab(page p: SettingsView.Page, group g: String) -> some View {
        let id = p.anchor(g)
        let sel = navState.activeAnchor
        let isSelected = sel == id || ((sel == nil || sel == p.topAnchor) && g == p.groups.first)
        return Button {
            onSelectAnchor(id)
        } label: {
            Text(g)
                .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                .foregroundStyle(isSelected ? SettingsTheme.ink.opacity(0.94) : SettingsTheme.ink2.opacity(0.86))
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(SettingsButtonStyle(scale: 0.98, hoverTint: true, cornerRadius: 6))
        .focusEffectDisabled(!SettingsTheme.showsFocusRing)
        .padding(.leading, SettingsMetrics.sidebarRowPadX + 17)
        .animation(MotionPolicy.animation(SettingsMotion.hover), value: isSelected)
    }
}

/// 侧栏底部轻量外链条（GitHub 仓库 + 一键预填环境提 Issue），严格沿用 `SettingsTheme` 纸面与玻璃舌头 token。
private struct SidebarLinksFooter: View {
    private static let repoURLString = "https://github.com/cheney12138/glance"

    var body: some View {
        HStack(spacing: 6) {
            SidebarFooterPill(
                label: "GitHub",
                icon: "arrow.up.right",
                iconTrailing: true,
                helpText: "打开 GitHub 仓库（github.com/cheney12138/glance）"
            ) {
                if let url = URL(string: Self.repoURLString) {
                    NSWorkspace.shared.open(url)
                }
            }
            SidebarFooterPill(
                label: "提 Issue",
                icon: "exclamationmark.bubble",
                iconTrailing: false,
                helpText: "在 GitHub 一键提 Issue（自动预填版本号与系统信息）"
            ) {
                if let url = Self.issueURL() {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    private static func issueURL() -> URL? {
        let info = Bundle.main.infoDictionary
        let shortVer = (info?["CFBundleShortVersionString"] as? String) ?? "unknown"
        let buildVer = (info?["CFBundleVersion"] as? String) ?? ""
        let verLine = buildVer.isEmpty ? "v\(shortVer)" : "v\(shortVer) (\(buildVer))"
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "Apple Silicon (arm64)"
        #else
        let arch = "Intel (x86_64)"
        #endif

        let body = """
        ### 问题描述
        （请简述遇到的现象或功能建议）

        ### 复现步骤
        1.\u{0020}
        2.\u{0020}

        ### 运行环境
        - Glance: \(verLine)
        - macOS: \(osVer)
        - 芯片: \(arch)
        """

        var comps = URLComponents(string: "\(repoURLString)/issues/new")
        comps?.queryItems = [URLQueryItem(name: "body", value: body)]
        return comps?.url ?? URL(string: "\(repoURLString)/issues/new")
    }
}

private struct SidebarFooterPill: View {
    let label: String
    let icon: String
    let iconTrailing: Bool
    let helpText: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if !iconTrailing {
                    Image(systemName: icon)
                        .font(.system(size: 10, weight: .medium))
                }
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                if iconTrailing {
                    Image(systemName: icon)
                        .font(.system(size: 9.5, weight: .semibold))
                }
            }
            .foregroundStyle(hovering ? SettingsTheme.ink : SettingsTheme.ink2.opacity(0.86))
            .frame(maxWidth: .infinity)
            .frame(height: 25)
            .background(
                RoundedRectangle(cornerRadius: SettingsMetrics.buttonRadius, style: .continuous)
                    .fill(hovering ? SettingsTheme.puck : .clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: SettingsMetrics.buttonRadius, style: .continuous)
                            .strokeBorder(hovering ? SettingsTheme.puckLip : SettingsTheme.hairline.opacity(0.75),
                                          lineWidth: SettingsMetrics.hairline)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: SettingsMetrics.buttonRadius, style: .continuous))
        }
        .buttonStyle(SettingsButtonStyle(scale: 0.97, hoverTint: false, cornerRadius: SettingsMetrics.buttonRadius))
        .focusEffectDisabled(!SettingsTheme.showsFocusRing)
        .onHover { inside in
            withAnimation(MotionPolicy.animation(SettingsMotion.hover)) {
                hovering = inside
            }
        }
        .help(helpText)
    }
}

// MARK: - 分段控件

/// 多选一(目前给「颜色外观」的三档用)。
///
/// 视觉不另起一套:凹槽轨道 `tabRail` + 选中处一枚会滑的实心舌 `puck` + 顶部受光唇 `puckLip`,
/// 与 `SettingsTabRail` 完全同源 —— 同一个 App 里"多选一"只该有一种长相,
/// 否则用户会以为它们不是一类东西。
struct BeamSegmented: View {
    struct Option: Identifiable {
        let id: String   // 落进 UserDefaults 的值
        let label: String
    }

    let options: [Option]
    @Binding var value: String
    /// 未选中项的 hover 淡底(选中项的舌头已由 puck 表达,hover 不再叠一层)
    @State private var hoveredID: String?
    @Namespace private var segNS

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { o in
                Button {
                    guard value != o.id else { return }
                    withAnimation(MotionPolicy.animation(SettingsMotion.puck)) { value = o.id }
                } label: {
                    Text(o.label)
                        .font(SettingsFont.tab)
                        .foregroundStyle(value == o.id ? SettingsTheme.ink : SettingsTheme.ink2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background {
                            // hover 淡底:**只给未选中项**(选中的舌头本身就是那层底,再叠会发脏 ✗)
                            RoundedRectangle(cornerRadius: SettingsMetrics.puckRadius, style: .continuous)
                                .fill(SettingsTheme.tabRail
                                    .opacity(hoveredID == o.id && value != o.id ? 0.9 : 0))
                            if value == o.id {
                                RoundedRectangle(cornerRadius: SettingsMetrics.puckRadius,
                                                 style: .continuous)
                                    .fill(SettingsTheme.puck)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: SettingsMetrics.puckRadius,
                                                         style: .continuous)
                                            .strokeBorder(
                                                LinearGradient(colors: [SettingsTheme.puckLip, .clear],
                                                               startPoint: .top, endPoint: .center),
                                                lineWidth: SettingsMetrics.hairline)
                                    )
                                    .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                                    .matchedGeometryEffect(id: "seg", in: segNS)
                            }
                        }
                        .contentShape(Rectangle())
                }
                // 按压微缩:hover 底色自己画(见上面背景层),这里只要"按住有反应" ✓
                .buttonStyle(SettingsButtonStyle(scale: 0.96, hoverTint: false))
                .focusEffectDisabled(!SettingsTheme.showsFocusRing)
                .onHover { over in
                    withAnimation(MotionPolicy.animation(SettingsMotion.hover)) {
                        if over { hoveredID = o.id } else if hoveredID == o.id { hoveredID = nil }
                    }
                }
                // 换档那一拍:文字颜色(墨 ↔ 灰)跟着舌头一起过渡,不是硬跳 ✓
                .animation(MotionPolicy.animation(SettingsMotion.tint), value: value)
                .accessibilityAddTraits(value == o.id ? [.isSelected] : [])
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(SettingsTheme.tabRail)
        )
    }
}
