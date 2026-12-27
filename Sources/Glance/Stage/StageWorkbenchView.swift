import AppKit
import GlanceCore
import SwiftUI

/// Stage 1 上滑自由排窗工作台全屏总视图：
/// - 铺满语境屏，背景为自适应极轻氛围压暗膜，点击空白处优雅收起；
/// - 跟手淡入与 18pt 上浮位移由 `StageOverlayWindow` 纯 GPU `alphaValue` + `CALayer.transform`
///   驱动（绝不使用 `.transition`），跟手滑动期间整棵 SwiftUI 视图树零 body 重绘；
/// - 底部通知监听 `IconProvider.iconCacheDidFill` 自动刷新异步落账的高清图标。
struct StageWorkbenchView: View {
    @ObservedObject var controller: StageController
    @State private var iconEpoch: Int = 0

    var body: some View {
        if controller.isOverlayBackingReclaimed {
            Color.clear
                .ignoresSafeArea()
        } else {
            workbenchBody
        }
    }

    @ViewBuilder
    private var workbenchBody: some View {
        let isCommitting = controller.isCommittingFlyIn
        let chromeOpacity = isCommitting ? 0.0 : 1.0
        let chromeFade = Animation.easeOut(duration: MotionPolicy.reduced ? 0.06 : 0.09)

        GeometryReader { geo in
            let canvasOuter = StageMetrics.canvasOuterSize(
                in: geo.size,
                aspectRatio: controller.screenAspectRatio
            )
            let trayMaxW = StageMetrics.poolTrayMaxWidth(
                in: geo.size.width,
                canvasOuterWidth: canvasOuter.width
            )

            ZStack {
                // 全屏纯 GPU 柔雾渐变幕（零 NSVisualEffectView 二值磨砂闪断；上下外延 24pt 覆盖跟手 18pt 上浮位移，屏幕顶边绝不露缝）
                RadialGradient(
                    colors: [StageColors.backdropVeilCenter, StageColors.backdropVeilEdge],
                    center: .center,
                    startRadius: 80,
                    endRadius: max(geo.size.width, geo.size.height) * 0.72
                )
                .padding(.vertical, -24)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    controller.dismiss()
                }

                // 按模式分流主内容（共享纯 GPU 柔雾渐变幕与点击空白退出，零 .transition）
                switch controller.overlayMode {
                case .appExpose:
                    StageAppExposeView(
                        controller: controller,
                        containerSize: geo.size,
                        iconEpoch: iconEpoch
                    )

                case .workbench, .none:
                    // 主工作台三层内容（进出场不再对 .glassEffect 容器做 SwiftUI scaleEffect 重采样，稳锁 120Hz）
                    VStack(spacing: StageMetrics.stackSpacing) {
                        Spacer(minLength: 36)

                        StageTopBarView(controller: controller)
                            .opacity(chromeOpacity)
                            .animation(chromeFade, value: controller.isCommittingFlyIn)
                            .zIndex(3)

                        bannerOverlaySlot
                            .opacity(chromeOpacity)
                            .animation(chromeFade, value: controller.isCommittingFlyIn)
                            .zIndex(4)

                        StageCanvasView(
                            controller: controller,
                            entranceAnimator: controller.entranceAnimator,
                            containerSize: geo.size,
                            iconEpoch: iconEpoch
                        )
                        .zIndex(2)

                        StageBottomPoolView(
                            controller: controller,
                            maxTrayWidth: trayMaxW,
                            iconEpoch: iconEpoch
                        )
                        .opacity(chromeOpacity)
                        .animation(chromeFade, value: controller.isCommittingFlyIn)
                        .zIndex(3)

                        Spacer(minLength: 14)
                    }
                    .padding(.horizontal, StageMetrics.screenEdgeMargin)
                    .padding(.vertical, 12)
                }
            }
            .coordinateSpace(name: "stageOverlayRoot")
            .frame(width: geo.size.width, height: geo.size.height)
            .onPreferenceChange(StageSlotFramesPreferenceKey.self) { frames in
                controller.renderedSlotFrames = frames
            }
        }
        .ignoresSafeArea()
        .focusEffectDisabled(true)
        .onReceive(NotificationCenter.default.publisher(for: IconProvider.iconCacheDidFill)) { _ in
            iconEpoch &+= 1
        }
    }

    // MARK: - 顶部轻提示浮条

    private var bannerOverlaySlot: some View {
        let banner = controller.bannerMessage
        return ZStack {
            if let banner {
                StageGlassSurface(
                    cornerRadius: StageMetrics.pillRadius,
                    epoch: controller.glassEpoch,
                    compactShadow: true,
                    overrideBorderColor: banner.isWarning ? StageColors.limitAmber.opacity(0.65) : nil,
                    tintOverlay: banner.isWarning ? StageColors.limitAmber.opacity(0.14) : nil
                ) {
                    HStack(spacing: 6) {
                        Image(systemName: banner.isWarning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(banner.isWarning ? StageColors.limitAmber : Color.accentColor)

                        Text(banner.text)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(StageColors.textPrimary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                }
                .fixedSize(horizontal: true, vertical: true)
                .id(banner.id)
                .allowsHitTesting(false)
            }
        }
        .frame(height: banner == nil ? 0 : 30)
        .opacity(banner == nil ? 0 : 1)
        .offset(y: banner == nil ? -4 : 0)
        .animation(StageMetrics.quickFade, value: banner?.id)
    }
}
