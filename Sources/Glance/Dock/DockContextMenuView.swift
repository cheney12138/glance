import AppKit
import GlanceCore
import SwiftUI

/// 程序坞右键液态玻璃气泡菜单状态模型。
@MainActor
final class DockBubbleMenuModel: ObservableObject {
    struct ActionOption: Equatable {
        let id: String
        let title: String
        let isDestructive: Bool
        let isEnabled: Bool
        let isAlternateBadge: Bool
    }

    enum Row: Identifiable {
        case header(id: String, text: String)
        case separator(id: String)
        case action(id: String, primary: ActionOption, alternate: ActionOption?)

        var id: String {
            switch self {
            case .header(let id, _),
                 .separator(let id),
                 .action(let id, _, _):
                return id
            }
        }

        var layoutKind: DockContextMenuLayout.RowKind {
            switch self {
            case .header: return .header
            case .separator: return .separator
            case .action: return .action
            }
        }

        func displayedOption(optionHeld: Bool) -> ActionOption? {
            guard case .action(_, let primary, let alternate) = self else { return nil }
            if optionHeld, let alternate { return alternate }
            return primary
        }
    }

    @Published var rows: [Row] = []
    @Published var hoveredRowIndex: Int? = nil
    @Published var isOptionHeld: Bool = false
    @Published var menuSize: CGSize = .zero
    @Published var shadowPad: CGFloat = DockContextMenuLayout.Metrics.standard.shadowPad
    @Published var anchor: UnitPoint = .center
    @Published var scale: CGFloat = 0.28
    @Published var opacity: Double = 0
    @Published var offset: CGSize = .zero
    @Published var glassEpoch: Int = 0
    var onSelectRow: ((Int) -> Void)?
}

/// 程序坞右键液态玻璃气泡菜单视图：
/// 与 `DockContextMenuLayout.Metrics.standard` 逐像素同源，确保视觉高亮与几何命中严格对齐；
/// 展开/收起由参数驱动（不使用 `.transition`），并在 `RingGlassSurface` 外留足 `shadowPad` 呼吸区防裁切。
struct DockContextMenuView: View {
    @ObservedObject var model: DockBubbleMenuModel

    private static let cornerRadius: CGFloat = 14
    private static let rowCornerRadius: CGFloat = 7
    private static let metrics = DockContextMenuLayout.Metrics.standard

    var body: some View {
        let width = max(model.menuSize.width, 0)
        let height = max(model.menuSize.height, 0)
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)

        RingGlassSurface(
            cornerRadius: Self.cornerRadius,
            size: CGSize(width: width, height: height),
            epoch: model.glassEpoch,
            compactShadow: false
        ) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
                    if needsRowGap(at: index) {
                        Color.clear
                            .frame(height: Self.metrics.rowGap)
                    }
                    rowView(for: row, index: index)
                }
            }
            .padding(.horizontal, Self.metrics.padX)
            .padding(.vertical, Self.metrics.padY)
            .frame(width: width, height: height, alignment: .topLeading)
            .clipShape(shape)
        }
        .scaleEffect(model.scale, anchor: model.anchor)
        .offset(model.offset)
        .padding(model.shadowPad)
        .frame(
            width: width + model.shadowPad * 2,
            height: height + model.shadowPad * 2
        )
        .focusEffectDisabled(true)
    }

    private func needsRowGap(at index: Int) -> Bool {
        guard index > 0 else { return false }
        return model.rows[index - 1].layoutKind == .action
            && model.rows[index].layoutKind == .action
    }

    @ViewBuilder
    private func rowView(for row: DockBubbleMenuModel.Row, index: Int) -> some View {
        switch row {
        case .header(_, let text):
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(PanelColors.txt2)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: Self.metrics.headerHeight, maxHeight: Self.metrics.headerHeight, alignment: .leading)

        case .separator:
            ZStack {
                Rectangle()
                    .fill(PanelColors.entrySeparator.opacity(0.65))
                    .frame(height: 0.5)
                    .padding(.horizontal, 10)
            }
            .frame(maxWidth: .infinity, minHeight: Self.metrics.separatorHeight, maxHeight: Self.metrics.separatorHeight)
            .allowsHitTesting(false)

        case .action:
            if let option = row.displayedOption(optionHeld: model.isOptionHeld) {
                let isHighlighted = model.hoveredRowIndex == index && option.isEnabled
                actionRow(option: option, isHighlighted: isHighlighted)
            } else {
                Color.clear
                    .frame(maxWidth: .infinity, minHeight: Self.metrics.rowHeight, maxHeight: Self.metrics.rowHeight)
            }
        }
    }

    private func actionRow(
        option: DockBubbleMenuModel.ActionOption,
        isHighlighted: Bool
    ) -> some View {
        HStack(spacing: 8) {
            Text(option.title)
                .font(.system(size: 13, weight: isHighlighted ? .medium : .regular))
                .foregroundStyle(labelColor(for: option, isHighlighted: isHighlighted))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            if option.isAlternateBadge {
                Text("⌥")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(badgeForeground(for: option, isHighlighted: isHighlighted))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(badgeBackground(for: option, isHighlighted: isHighlighted))
                    )
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: Self.metrics.rowHeight, maxHeight: Self.metrics.rowHeight, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Self.rowCornerRadius, style: .continuous)
                .fill(rowBackground(for: option, isHighlighted: isHighlighted))
        )
        .contentShape(Rectangle())
    }

    private func rowBackground(
        for option: DockBubbleMenuModel.ActionOption,
        isHighlighted: Bool
    ) -> Color {
        guard isHighlighted else { return .clear }
        return option.isDestructive ? Color(nsColor: .systemRed) : Color.accentColor
    }

    private func labelColor(
        for option: DockBubbleMenuModel.ActionOption,
        isHighlighted: Bool
    ) -> Color {
        if !option.isEnabled {
            return PanelColors.txt2.opacity(0.45)
        }
        if isHighlighted {
            return .white
        }
        if option.isDestructive {
            return Color(nsColor: .systemRed)
        }
        return PanelColors.txt1
    }

    private func badgeForeground(
        for option: DockBubbleMenuModel.ActionOption,
        isHighlighted: Bool
    ) -> Color {
        if !option.isEnabled {
            return PanelColors.txt2.opacity(0.45)
        }
        if isHighlighted {
            return .white
        }
        return option.isDestructive ? Color(nsColor: .systemRed) : Color.accentColor
    }

    private func badgeBackground(
        for option: DockBubbleMenuModel.ActionOption,
        isHighlighted: Bool
    ) -> Color {
        if isHighlighted {
            return Color.white.opacity(0.24)
        }
        if !option.isEnabled {
            return PanelColors.txt2.opacity(0.10)
        }
        return option.isDestructive
            ? Color(nsColor: .systemRed).opacity(0.16)
            : Color.accentColor.opacity(0.16)
    }
}
