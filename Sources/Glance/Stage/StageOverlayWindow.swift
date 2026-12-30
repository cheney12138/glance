import AppKit
import CoreGraphics
import QuartzCore
import SwiftUI

/// 工作台主浮窗：只覆盖锁定语境屏，不激活本 App，允许成为 key window 接收快捷键。
@MainActor
final class StageOverlayWindow: NSPanel {
    var onKeyDown: ((NSEvent) -> Bool)?
    var onCancelOperation: (() -> Void)?
    var onMissionControlEscape: (() -> Void)?

    private enum DisplayLinkAnimation {
        case fadeIn(
            generation: UInt64,
            startedAt: CFTimeInterval?,
            duration: TimeInterval,
            startAlpha: CGFloat,
            completion: (() -> Void)?
        )
        case dismiss(
            generation: UInt64,
            startedAt: CFTimeInterval?,
            duration: TimeInterval,
            startAlpha: CGFloat,
            completion: (() -> Void)?
        )
    }

    private weak var controller: StageController?
    private let rootContainer: NSView
    private let hostingView: NSHostingView<StageWorkbenchView>
    private static let tinyBackingRect = NSRect(x: -10000, y: -10000, width: 1, height: 1)
    /// 长时闲置才主动回收全屏显存（休眠/熄屏/内存压力仍立即回收），避免日常高频上滑每 30 秒反复冷建视图树与金属玻璃管线。
    private static let idleBackingReclaimDelay: TimeInterval = 600.0
    private var idleBackingReclaimWork: DispatchWorkItem?
    private var animationGeneration: UInt64 = 0
    private var displayLink: CADisplayLink?
    private var activeDisplayLinkAnimation: DisplayLinkAnimation?
    private var morphDisplayLink: CADisplayLink?
    private var morphRemainingFrames: Int = 0
    private var morphCallback: (() -> Void)?
    /// 启动静默跨帧预热进行中标记：防止 `syncInteractiveOverlayVisibleFlag` 将预热误判为真实可见。
    private(set) var isPrewarming: Bool = false

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(controller: StageController) {
        self.controller = controller
        let container = NSView(frame: .zero)
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        container.autoresizingMask = [.width, .height]
        self.rootContainer = container

        let hosting = NSHostingView(rootView: StageWorkbenchView(controller: controller))
        hosting.autoresizingMask = [.width, .height]
        hosting.wantsLayer = true
        hosting.layer?.masksToBounds = false
        self.hostingView = hosting

        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isFloatingPanel = true
        animationBehavior = .none
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        autorecalculatesKeyViewLoop = false
        container.addSubview(hosting)
        contentView = container
    }

    deinit {
        idleBackingReclaimWork?.cancel()
    }

    override func orderOut(_ sender: Any?) {
        stopDisplayLink()
        stopMorphDisplayLink()
        let wasPrewarming = isPrewarming
        isPrewarming = false
        super.orderOut(sender)
        if !wasPrewarming {
            scheduleBackingStoreReclaim(after: Self.idleBackingReclaimDelay)
        }
    }

    func cancelBackingStoreReclaim() {
        idleBackingReclaimWork?.cancel()
        idleBackingReclaimWork = nil
    }

    func scheduleBackingStoreReclaim(after delay: TimeInterval) {
        cancelBackingStoreReclaim()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.reclaimBackingStoreIfHidden()
            }
        }
        idleBackingReclaimWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func reclaimBackingStoreIfHidden() {
        cancelBackingStoreReclaim()
        guard !isVisible, !isPrewarming, activeDisplayLinkAnimation == nil else { return }
        if let controller, !controller.isOverlayBackingReclaimed {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                controller.isOverlayBackingReclaimed = true
            }
            hostingView.layoutSubtreeIfNeeded()
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if frame.size != Self.tinyBackingRect.size {
            setFrame(Self.tinyBackingRect, display: false)
        }
        let tinyBounds = NSRect(origin: .zero, size: Self.tinyBackingRect.size)
        if rootContainer.frame != tinyBounds {
            rootContainer.frame = tinyBounds
        }
        if hostingView.frame != rootContainer.bounds {
            hostingView.frame = rootContainer.bounds
        }
        CATransaction.commit()
    }

    @discardableResult
    private func restoreOverlayContentIfReclaimed(for screen: NSScreen) -> Bool {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        syncGeometryIfNeeded(for: screen)
        CATransaction.commit()
        if let controller, controller.isOverlayBackingReclaimed {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                controller.isOverlayBackingReclaimed = false
            }
            hostingView.layoutSubtreeIfNeeded()
            CATransaction.flush()
            return true
        }
        return false
    }

    /// 进程启动静默跨帧预热（消除首次唤起工作台的 Metal `.glassEffect` 编译与显存冷启动卡顿）：
    /// 以 `alpha = 0.0005`（低于 10-bit 0.5 LSB，视觉严格不可见，但绕过 WindowServer 对 `alpha == 0` 的跳过优化）
    /// + `ignoresMouseEvents = true` 在目标屏真实提交 1~2 帧渲染事务后再静默收起；
    /// 若用户在这 50ms 内唤起工作台，`present(...)` 会递增 `animationGeneration` 并立即接管，绝不误收。
    func prewarm(on screen: NSScreen, completion: (() -> Void)? = nil) {
        cancelBackingStoreReclaim()
        guard !isVisible else { return }
        stopDisplayLink()
        stopMorphDisplayLink()
        animationGeneration &+= 1
        let gen = animationGeneration
        isPrewarming = true
        let wasReclaimed = restoreOverlayContentIfReclaimed(for: screen)
        hostingView.wantsLayer = true
        hostingView.layer?.masksToBounds = false
        ignoresMouseEvents = true
        applyVisualState(alpha: 0.0005)
        if !wasReclaimed {
            hostingView.layoutSubtreeIfNeeded()
        }
        orderFrontRegardless()
        displayIfNeeded()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.animationGeneration == gen, self.isPrewarming else { return }
            self.orderOut(nil)
            self.applyVisualState(alpha: 0)
            self.ignoresMouseEvents = false
            // 保持预热后的视图树与金属玻璃管线温热，仅在长时闲置（或休眠/内存压力）时再回收
            self.scheduleBackingStoreReclaim(after: Self.idleBackingReclaimDelay)
            completion?()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if let onCancelOperation {
            onCancelOperation()
        } else {
            super.cancelOperation(sender)
        }
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let relevantMods = flags.intersection([.option, .control, .command, .shift])
        let isOptionF3 = (event.keyCode == 99 || event.keyCode == 160) && relevantMods == .option
        let isBareF3 = (event.keyCode == 99 || event.keyCode == 160) && relevantMods.isEmpty
        let isControlUp = event.keyCode == 126 && relevantMods == .control
        if isOptionF3 || isBareF3 || isControlUp {
            onMissionControlEscape?()
            return
        }
        // 正在编辑「保存为我的版式」输入框时，仅拦截 Esc，打字与回车交给输入框。
        if firstResponder is NSTextView {
            if event.keyCode == 53, onKeyDown?(event) == true {
                return
            }
            super.keyDown(with: event)
            return
        }
        if onKeyDown?(event) == true {
            return
        }
        super.keyDown(with: event)
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        activeDisplayLinkAnimation = nil
    }

    private func stopMorphDisplayLink() {
        morphDisplayLink?.invalidate()
        morphDisplayLink = nil
        morphRemainingFrames = 0
        morphCallback = nil
    }

    /// 在硬件 VSync 边界后延迟 `frameCount` 帧触发回调：
    /// 确保首帧 `.preEnter` 已真实提交给 WindowServer（冷恢复后留足 2 帧消化显存/玻璃管线建帧），
    /// 避免 `DispatchQueue.main.async` 抢跑吞掉 App 徽标景深弹簧的起始帧。
    func scheduleAfterVSyncFrames(_ frameCount: Int, action: @escaping @MainActor () -> Void) {
        stopMorphDisplayLink()
        let count = max(1, frameCount)
        guard rootContainer.window != nil else {
            Task { @MainActor in
                action()
            }
            return
        }
        morphRemainingFrames = count
        morphCallback = action
        let link = rootContainer.displayLink(target: self, selector: #selector(handleMorphDisplayLinkTick(_:)))
        link.add(to: .main, forMode: .common)
        morphDisplayLink = link
    }

    @objc private nonisolated func handleMorphDisplayLinkTick(_ link: CADisplayLink) {
        MainActor.assumeIsolated {
            guard morphDisplayLink === link else {
                link.invalidate()
                return
            }
            if morphRemainingFrames > 1 {
                morphRemainingFrames -= 1
                return
            }
            let callback = morphCallback
            stopMorphDisplayLink()
            callback?()
        }
    }

    private func syncGeometryIfNeeded(for screen: NSScreen) {
        if frame != screen.frame {
            setFrame(screen.frame, display: false)
        }
        let targetContainerFrame = NSRect(origin: .zero, size: screen.frame.size)
        if rootContainer.frame != targetContainerFrame {
            rootContainer.frame = targetContainerFrame
        }
        if hostingView.frame != rootContainer.bounds {
            hostingView.frame = rootContainer.bounds
        }
    }

    private func resolveDisplayLinkProgress(
        link: CADisplayLink,
        anchor: CFTimeInterval,
        duration: TimeInterval,
        isFirstTick: Bool
    ) -> Double {
        let rawElapsed = link.targetTimestamp - anchor
        let elapsed: TimeInterval
        if rawElapsed > 0 {
            elapsed = rawElapsed
        } else {
            let fallbackElapsed = max(link.timestamp, CACurrentMediaTime()) - anchor
            if fallbackElapsed > 0 {
                elapsed = fallbackElapsed
            } else {
                elapsed = isFirstTick ? (1.0 / 60.0) * 0.5 : duration
            }
        }
        return min(1.0, max(0.0, elapsed / duration))
    }

    @objc private nonisolated func handleDisplayLinkTick(_ link: CADisplayLink) {
        MainActor.assumeIsolated {
            guard let active = activeDisplayLinkAnimation else {
                stopDisplayLink()
                return
            }
            switch active {
            case let .fadeIn(gen, startedAt, duration, startAlpha, completion):
                guard animationGeneration == gen else {
                    stopDisplayLink()
                    return
                }
                guard rootContainer.window != nil else {
                    stopDisplayLink()
                    applyVisualState(alpha: 1.0)
                    completion?()
                    return
                }
                let anchor: CFTimeInterval
                let isFirstTick: Bool
                if let existing = startedAt {
                    anchor = existing
                    isFirstTick = false
                } else {
                    let rawAnchor = link.timestamp
                    anchor = rawAnchor > 0 ? rawAnchor : CACurrentMediaTime()
                    isFirstTick = true
                    activeDisplayLinkAnimation = .fadeIn(
                        generation: gen,
                        startedAt: anchor,
                        duration: duration,
                        startAlpha: startAlpha,
                        completion: completion
                    )
                }
                let t = resolveDisplayLinkProgress(
                    link: link,
                    anchor: anchor,
                    duration: duration,
                    isFirstTick: isFirstTick
                )
                let eased = CGFloat(sin(t * .pi * 0.5))
                applyVisualState(alpha: startAlpha + (1.0 - startAlpha) * eased)
                if t >= 1.0 {
                    applyVisualState(alpha: 1.0)
                    stopDisplayLink()
                    completion?()
                }

            case let .dismiss(gen, startedAt, duration, startAlpha, completion):
                guard animationGeneration == gen else {
                    stopDisplayLink()
                    return
                }
                guard rootContainer.window != nil else {
                    stopDisplayLink()
                    orderOut(nil)
                    applyVisualState(alpha: 0)
                    completion?()
                    return
                }
                let anchor: CFTimeInterval
                let isFirstTick: Bool
                if let existing = startedAt {
                    anchor = existing
                    isFirstTick = false
                } else {
                    let rawAnchor = link.timestamp
                    anchor = rawAnchor > 0 ? rawAnchor : CACurrentMediaTime()
                    isFirstTick = true
                    activeDisplayLinkAnimation = .dismiss(
                        generation: gen,
                        startedAt: anchor,
                        duration: duration,
                        startAlpha: startAlpha,
                        completion: completion
                    )
                }
                let t = resolveDisplayLinkProgress(
                    link: link,
                    anchor: anchor,
                    duration: duration,
                    isFirstTick: isFirstTick
                )
                if t >= 1.0 {
                    stopDisplayLink()
                    orderOut(nil)
                    applyVisualState(alpha: 0)
                    completion?()
                } else {
                    let decay = CGFloat(pow(1.0 - t, 1.8))
                    applyVisualState(alpha: startAlpha * decay)
                }
            }
        }
    }

    /// 原地纯透明度驱动（整窗零上下滑移，景深动效完全由中间窗口叶子节点独立承担）。
    private func applyVisualState(alpha: CGFloat) {
        let clampedAlpha = max(0, min(1, alpha))
        alphaValue = clampedAlpha
    }

    @discardableResult
    func present(
        on screen: NSScreen,
        initialAlpha: CGFloat = 1.0,
        initialProgress: CGFloat? = nil,
        makeKey: Bool = false
    ) -> Bool {
        _ = initialProgress
        cancelBackingStoreReclaim()
        stopDisplayLink()
        stopMorphDisplayLink()
        animationGeneration &+= 1
        isPrewarming = false
        ignoresMouseEvents = false
        let wasReclaimed = restoreOverlayContentIfReclaimed(for: screen)
        hostingView.wantsLayer = true
        hostingView.layer?.masksToBounds = false
        applyVisualState(alpha: initialAlpha)
        if !wasReclaimed {
            // 强制把 `prepareSession` 刚写入的叶子 `@ObservedObject`（如 `.preEnter` 蓄势态）
            // 在 `orderFrontRegardless()` 之前同步刷进 CALayer 树，避免冷启动首帧露出预热旧帧。
            hostingView.needsLayout = true
            hostingView.layoutSubtreeIfNeeded()
            CATransaction.flush()
        }
        orderFrontRegardless()
        if makeKey {
            makeKeyWindowIfNeeded()
        }
        return wasReclaimed
    }

    func makeKeyWindowIfNeeded() {
        if !isKeyWindow {
            makeKey()
        }
    }

    func setInteractiveProgress(_ progress: CGFloat) {
        stopDisplayLink()
        animationGeneration &+= 1
        let p = max(0, min(1, progress))
        applyVisualState(alpha: p)
    }

    func setOverlayAlpha(_ alpha: CGFloat) {
        stopDisplayLink()
        animationGeneration &+= 1
        applyVisualState(alpha: alpha)
    }

    /// 硬件 VSync 锁定的 `CADisplayLink` 原地推进整窗透明度（无整窗滑移，顶底栏稳固不动）。
    func animateFadeIn(duration: TimeInterval? = nil, completion: (() -> Void)? = nil) {
        stopDisplayLink()
        animationGeneration &+= 1
        let gen = animationGeneration
        let resolvedDuration = max(0.016, duration ?? (MotionPolicy.reduced ? 0.07 : 0.22))
        let startAlpha = max(0.02, min(1.0, alphaValue))
        guard startAlpha < 0.995 else {
            applyVisualState(alpha: 1.0)
            completion?()
            return
        }
        guard rootContainer.window != nil else {
            applyVisualState(alpha: 1.0)
            completion?()
            return
        }
        applyVisualState(alpha: startAlpha)

        activeDisplayLinkAnimation = .fadeIn(
            generation: gen,
            startedAt: nil,
            duration: resolvedDuration,
            startAlpha: startAlpha,
            completion: completion
        )
        let link = rootContainer.displayLink(target: self, selector: #selector(handleDisplayLinkTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    /// 是否会在 `dismissAnimated` 中实际播放淡出动画（与 `dismissAnimated` 内部短路条件保持单一真源）。
    var willAnimateDismiss: Bool {
        max(0.0, min(1.0, alphaValue)) > 0.01 && isVisible && rootContainer.window != nil
    }

    func dismissAnimated(duration: TimeInterval? = nil, slideDown: Bool = false, completion: (() -> Void)? = nil) {
        _ = slideDown
        let shouldAnimate = willAnimateDismiss
        stopDisplayLink()
        stopMorphDisplayLink()
        animationGeneration &+= 1
        let gen = animationGeneration
        let resolvedDuration = max(0.016, duration ?? (MotionPolicy.reduced ? 0.07 : 0.16))
        let startAlpha = max(0.0, min(1.0, alphaValue))
        guard shouldAnimate else {
            applyVisualState(alpha: 0)
            orderOut(nil)
            completion?()
            return
        }
        applyVisualState(alpha: startAlpha)

        activeDisplayLinkAnimation = .dismiss(
            generation: gen,
            startedAt: nil,
            duration: resolvedDuration,
            startAlpha: startAlpha,
            completion: completion
        )
        let link = rootContainer.displayLink(target: self, selector: #selector(handleDisplayLinkTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }
}

/// 专注清场后 6 秒底部浮动撤销胶囊（不抢键盘焦点）。
@MainActor
final class StageUndoToastWindow: NSPanel {
    private let onUndo: () -> Void
    private let onDismiss: () -> Void
    private let hostingView: NSHostingView<StageUndoToastView>
    private var animationGeneration: UInt64 = 0

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// 允许四周透明阴影出血区贴近屏幕边缘而不被 AppKit 强行夹偏。
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    init(onUndo: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.onUndo = onUndo
        self.onDismiss = onDismiss
        let placeholder = StageUndoToastView(
            state: StageUndoBannerState(count: 0, shortcutDisplay: "⌃⌥Z"),
            glassEpoch: 0,
            onUndo: onUndo,
            onDismiss: onDismiss
        )
        let hosting = NSHostingView(rootView: placeholder)
        hosting.autoresizingMask = [.width, .height]
        self.hostingView = hosting

        let insets = StageUndoToastView.shadowInsets
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: 320 + insets.left + insets.right,
                height: 44 + insets.top + insets.bottom
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false

        contentView = hosting
    }

    func present(
        state: StageUndoBannerState,
        glassEpoch: Int,
        on screen: NSScreen,
        usableFrameQuartz: CGRect
    ) {
        animationGeneration &+= 1
        hostingView.rootView = StageUndoToastView(
            state: state,
            glassEpoch: glassEpoch,
            onUndo: onUndo,
            onDismiss: onDismiss
        )
        // 测量前先给足宽松临时画幅，杜绝受上次窄窗宽度挤压导致按钮文字折成两行。
        hostingView.setFrameSize(NSSize(width: 720, height: 140))
        hostingView.invalidateIntrinsicContentSize()
        hostingView.layoutSubtreeIfNeeded()
        let insets = StageUndoToastView.shadowInsets
        let padW = insets.left + insets.right
        let padH = insets.top + insets.bottom
        let fitting = hostingView.fittingSize
        let pillWidth = max(200, min(560, (fitting.width - padW).rounded(.up)))
        let pillHeight = max(38, min(60, (fitting.height - padH).rounded(.up)))
        let totalWidth = pillWidth + padW
        let totalHeight = pillHeight + padH

        let screens = NSScreen.screens
        let primaryHeight = (screens.first(where: { $0.frame.origin == .zero }) ?? screens.first)?.frame.height ?? screen.frame.height
        let appKitBottomY: CGFloat
        let centerX: CGFloat
        if !usableFrameQuartz.isEmpty {
            appKitBottomY = primaryHeight - usableFrameQuartz.maxY
            centerX = usableFrameQuartz.midX
        } else {
            appKitBottomY = screen.visibleFrame.minY
            centerX = screen.visibleFrame.midX
        }

        // 按可见玻璃胶囊本身居中与贴底定位（距底 46pt 留出呼吸感），再扣除阴影出血边距得到窗框原点。
        let rawPillX = centerX - pillWidth / 2
        let minPillX = screen.frame.minX + 16
        let maxPillX = max(minPillX, screen.frame.maxX - pillWidth - 16)
        let pillX = min(max(rawPillX, minPillX), maxPillX)
        let pillY = min(max(appKitBottomY + 46, screen.frame.minY + 24), screen.frame.maxY - pillHeight - 16)

        let frame = NSRect(
            x: (pillX - insets.left).rounded(),
            y: (pillY - insets.bottom).rounded(),
            width: totalWidth,
            height: totalHeight
        )
        setFrame(frame, display: true)
        hostingView.frame = NSRect(origin: .zero, size: frame.size)
        alphaValue = 0
        orderFrontRegardless()

        let duration = MotionPolicy.reduced ? 0.08 : 0.18
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
        }
    }

    func dismissAnimated(completion: (() -> Void)? = nil) {
        animationGeneration &+= 1
        let gen = animationGeneration
        let duration = MotionPolicy.reduced ? 0.08 : 0.16

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.animationGeneration == gen else { return }
                self.orderOut(nil)
                self.alphaValue = 1
                completion?()
            }
        })
    }
}

/// 轻量提示胶囊内容视图（与 `StageUndoToastView` 共享同一套液态玻璃与四周透明阴影出血区，零方影裁切）。
private struct StageNoticeToastView: View {
    static let shadowInsets = NSEdgeInsets(top: 20, left: 24, bottom: 28, right: 24)

    let text: String
    let maxPillWidth: CGFloat

    var body: some View {
        StageGlassSurface(
            cornerRadius: StageMetrics.pillRadius,
            epoch: 0,
            compactShadow: true
        ) {
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(StageColors.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
        }
        .frame(minWidth: 160, maxWidth: max(220, maxPillWidth))
        .fixedSize(horizontal: false, vertical: true)
        .padding(EdgeInsets(
            top: Self.shadowInsets.top,
            leading: Self.shadowInsets.left,
            bottom: Self.shadowInsets.bottom,
            trailing: Self.shadowInsets.right
        ))
        .focusEffectDisabled(true)
    }
}

/// 轻量非激活提示胶囊（用于全屏桌面拦截提示或跨屏动作即时反馈，不覆盖屏幕也不占键焦）。
@MainActor
final class StageNoticeWindow: NSPanel {
    private let hostingView: NSHostingView<StageNoticeToastView>
    private var animationGeneration: UInt64 = 0
    private var autoHideTask: Task<Void, Never>?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    init() {
        let placeholder = StageNoticeToastView(text: "", maxPillWidth: 480)
        let hosting = NSHostingView(rootView: placeholder)
        hosting.autoresizingMask = [.width, .height]
        self.hostingView = hosting

        let insets = StageNoticeToastView.shadowInsets
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: 320 + insets.left + insets.right,
                height: 40 + insets.top + insets.bottom
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false

        contentView = hosting
    }

    func show(text: String, on screen: NSScreen, duration: TimeInterval = 2.6) {
        autoHideTask?.cancel()
        animationGeneration &+= 1
        let maxPillW = max(240, screen.visibleFrame.width - 64)
        hostingView.rootView = StageNoticeToastView(text: text, maxPillWidth: maxPillW)
        hostingView.setFrameSize(NSSize(width: maxPillW + 80, height: 140))
        hostingView.invalidateIntrinsicContentSize()
        hostingView.layoutSubtreeIfNeeded()

        let insets = StageNoticeToastView.shadowInsets
        let padW = insets.left + insets.right
        let padH = insets.top + insets.bottom
        let fitting = hostingView.fittingSize
        let pillWidth = min(maxPillW, max(160, (fitting.width - padW).rounded(.up)))
        let pillHeight = max(38, min(60, (fitting.height - padH).rounded(.up)))
        let totalWidth = pillWidth + padW
        let totalHeight = pillHeight + padH

        let pillX = screen.visibleFrame.midX - pillWidth / 2
        let pillY = screen.visibleFrame.minY + 46
        let frame = NSRect(
            x: (pillX - insets.left).rounded(),
            y: (pillY - insets.bottom).rounded(),
            width: totalWidth,
            height: totalHeight
        )
        setFrame(frame, display: true)
        hostingView.frame = NSRect(origin: .zero, size: frame.size)
        alphaValue = 0
        orderFrontRegardless()

        let fadeIn = MotionPolicy.reduced ? 0.08 : 0.16
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = fadeIn
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
        }

        autoHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.5, duration) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.hideAnimated()
        }
    }

    func hideAnimated() {
        autoHideTask?.cancel()
        autoHideTask = nil
        animationGeneration &+= 1
        let gen = animationGeneration
        let duration = MotionPolicy.reduced ? 0.08 : 0.16

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.animationGeneration == gen else { return }
                self.orderOut(nil)
                self.alphaValue = 1
            }
        })
    }
}
