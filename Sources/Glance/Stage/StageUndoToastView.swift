import SwiftUI

/// 操作生效后的 6 秒底部极简液态玻璃撤销浮条（同时服务专注清场「撤销」与一键撑满「恢复原位」）：
/// 显示操作结果文案、快捷撤销按钮与关闭按钮，自动适配浅/暗双主题。
struct StageUndoToastView: View {
    /// 四周透明阴影出血边距（防 `NSPanel` 边界硬切 SwiftUI 投影与 `.glassEffect` 外光晕产生四角方影）。
    static let shadowInsets = NSEdgeInsets(top: 20, left: 24, bottom: 28, right: 24)

    let state: StageUndoBannerState
    let glassEpoch: Int
    let onUndo: () -> Void
    let onDismiss: () -> Void

    @State private var isUndoHovered = false
    @State private var isCloseHovered = false

    var body: some View {
        StageGlassSurface(
            cornerRadius: StageMetrics.pillRadius,
            epoch: glassEpoch,
            compactShadow: true
        ) {
            HStack(spacing: 10) {
                Image(systemName: state.iconName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)

                Text(state.messageText)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(StageColors.textPrimary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Button(action: onUndo) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(state.actionLabel)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.accentColor.opacity(isUndoHovered ? 0.24 : 0.14))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(isUndoHovered ? 0.56 : 0.34), lineWidth: 0.75)
                    )
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .help("\(state.actionLabel)（快捷键 \(state.shortcutDisplay)）")
                .onHover { hovering in
                    withAnimation(StageMetrics.hoverAnimation) {
                        isUndoHovered = hovering
                    }
                }

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isCloseHovered ? StageColors.textPrimary : StageColors.textSecondary)
                        .frame(width: 20, height: 20)
                        .background(
                            Circle()
                                .fill(isCloseHovered ? StageColors.pillHoverBg : Color.clear)
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    withAnimation(StageMetrics.hoverAnimation) {
                        isCloseHovered = hovering
                    }
                }
                .help("关闭提示")
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .padding(.vertical, 8)
        }
        .fixedSize(horizontal: true, vertical: true)
        .padding(EdgeInsets(
            top: Self.shadowInsets.top,
            leading: Self.shadowInsets.left,
            bottom: Self.shadowInsets.bottom,
            trailing: Self.shadowInsets.right
        ))
        .focusEffectDisabled(true)
    }
}
