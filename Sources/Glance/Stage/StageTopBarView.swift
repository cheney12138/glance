import GlanceCore
import SwiftUI

/// 顶部悬浮液态玻璃模板胶囊条：
/// - 左侧：内置预设（含 `18×12pt` 实时几何微缩略图）；
/// - 中段：自定义版式（右键支持行内重命名 popover 与删除）；
/// - 右侧：缝隙 `0 / 6 / 10` 三段微切换 + `⌥F3 原生调度中心` 逃生徽标。
struct StageTopBarView: View {
    @ObservedObject var controller: StageController

    @State private var renameDraft: String = ""

    var body: some View {
        StageGlassSurface(cornerRadius: StageMetrics.topBarRadius, epoch: controller.glassEpoch) {
            HStack(spacing: 8) {
                templateStrip

                Rectangle()
                    .fill(StageColors.hairline)
                    .frame(width: 0.5, height: 16)

                gapSegmentedControl

                Rectangle()
                    .fill(StageColors.hairline)
                    .frame(width: 0.5, height: 16)

                escapeHatchButton
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
        }
        .fixedSize(horizontal: true, vertical: true)
    }

    // MARK: - 模板列表

    private var templateStrip: some View {
        let trackShape = RoundedRectangle(cornerRadius: StageMetrics.topBarItemRadius + 2, style: .continuous)

        return HStack(spacing: 2) {
            ForEach(controller.builtInTemplates) { template in
                templateButton(template, isCustom: false)
            }

            if !controller.customTemplates.isEmpty {
                Rectangle()
                    .fill(StageColors.hairline)
                    .frame(width: 0.5, height: 14)
                    .padding(.horizontal, 4)

                ForEach(controller.customTemplates) { template in
                    templateButton(template, isCustom: true)
                }
            }
        }
        .coordinateSpace(name: "stage.templateTrack")
        .backgroundPreferenceValue(StageLiquidItemFrameKey<UUID>.self) { frames in
            StageLiquidSlidingPill(
                targetRect: controller.activeTemplateID.flatMap { frames[$0] },
                cornerRadius: StageMetrics.topBarItemRadius,
                fillOpacity: 0.15,
                borderOpacity: 0.44,
                showShadow: true,
                snapToken: controller.sessionPresentationEpoch
            )
        }
        .padding(2)
        .background(
            trackShape
                .fill(StageColors.subtleTrack)
        )
        .overlay(
            trackShape
                .strokeBorder(StageColors.recessedTrackBorder, lineWidth: 0.5)
                .allowsHitTesting(false)
        )
    }

    private func templateButton(_ template: StageLayoutTemplate, isCustom: Bool) -> some View {
        let isActive = controller.activeTemplateID == template.id
        return StageTemplatePillButton(
            template: template,
            isActive: isActive,
            isCustom: isCustom,
            onSelect: {
                withAnimation(StageMetrics.liquidMorphSpring) {
                    controller.selectTemplate(template)
                }
            },
            onBeginRename: {
                renameDraft = template.name
                controller.beginTemplateRename(id: template.id)
            },
            onDelete: {
                controller.deleteCustomTemplate(id: template.id)
            }
        )
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: StageLiquidItemFrameKey<UUID>.self,
                    value: [template.id: proxy.frame(in: .named("stage.templateTrack"))]
                )
            }
        )
        .popover(
            isPresented: Binding(
                get: { isCustom && controller.renamingTemplateID == template.id },
                set: { presented in
                    if !presented && controller.renamingTemplateID == template.id {
                        controller.cancelTemplateRename()
                    }
                }
            ),
            arrowEdge: .bottom
        ) {
            renamePopoverContent(for: template)
        }
    }

    private func renamePopoverContent(for template: StageLayoutTemplate) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("重命名版式")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(StageColors.textPrimary)

            TextField("版式名称", text: $renameDraft)
                .textFieldStyle(.roundedBorder)
                .frame(width: 188)
                .onSubmit {
                    commitRename(for: template.id)
                }

            HStack {
                Spacer()
                Button("取消") {
                    controller.cancelTemplateRename()
                }
                .controlSize(.small)
                Button("保存") {
                    commitRename(for: template.id)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
    }

    private func commitRename(for id: UUID) {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        controller.renameCustomTemplate(id: id, newName: trimmed)
        controller.cancelTemplateRename()
    }

    // MARK: - 缝隙微型三段切换

    private var gapSegmentedControl: some View {
        let trackShape = RoundedRectangle(cornerRadius: StageMetrics.topBarItemRadius, style: .continuous)
        let thumbRadius = max(4, StageMetrics.topBarItemRadius - 2)
        let thumbShape = RoundedRectangle(cornerRadius: thumbRadius, style: .continuous)

        return HStack(spacing: 6) {
            Text("缝隙")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(StageColors.textSecondary)

            HStack(spacing: 2) {
                ForEach(StageGapPreset.allCases, id: \.self) { preset in
                    let isSelected = controller.gapPreset == preset
                    Button {
                        withAnimation(StageMetrics.liquidMorphSpring) {
                            controller.setGapPreset(preset)
                        }
                    } label: {
                        Text("\(preset.rawValue)")
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(isSelected ? StageColors.textPrimary : StageColors.textSecondary)
                            .animation(StageMetrics.hoverAnimation, value: isSelected)
                            .frame(minWidth: 26, minHeight: 24)
                            .contentShape(thumbShape)
                    }
                    .buttonStyle(.plain)
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: StageLiquidItemFrameKey<StageGapPreset>.self,
                                value: [preset: proxy.frame(in: .named("stage.gapTrack"))]
                            )
                        }
                    )
                    .help("窗口缝隙：\(preset.label)")
                }
            }
            .coordinateSpace(name: "stage.gapTrack")
            .backgroundPreferenceValue(StageLiquidItemFrameKey<StageGapPreset>.self) { frames in
                StageLiquidSlidingPill(
                    targetRect: frames[controller.gapPreset],
                    cornerRadius: thumbRadius,
                    fillOpacity: 0.16,
                    borderOpacity: 0.42,
                    showShadow: false,
                    snapToken: controller.sessionPresentationEpoch
                )
            }
            .padding(2)
            .background(
                trackShape
                    .fill(StageColors.subtleTrack)
            )
            .overlay(
                trackShape
                    .strokeBorder(StageColors.recessedTrackBorder, lineWidth: 0.5)
                    .allowsHitTesting(false)
            )
            .help("调整窗口之间的缝隙像素")
        }
    }

    // MARK: - 原生调度中心逃生徽标

    private var escapeHatchButton: some View {
        StageEscapeHatchPill {
            controller.triggerNativeMissionControlEscape()
        }
    }
}

private struct StageTemplatePillButton: View {
    let template: StageLayoutTemplate
    let isActive: Bool
    let isCustom: Bool
    let onSelect: () -> Void
    let onBeginRename: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false

    var body: some View {
        let itemShape = RoundedRectangle(cornerRadius: StageMetrics.topBarItemRadius, style: .continuous)

        Button(action: onSelect) {
            HStack(spacing: 6) {
                StageTemplateMiniGlyph(tree: template.tree, isActive: isActive)

                Text(template.name)
                    .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? StageColors.textPrimary : StageColors.textSecondary)
                    .lineLimit(1)
            }
            .animation(StageMetrics.hoverAnimation, value: isActive)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background {
                if !isActive && isHovered {
                    itemShape
                        .fill(StageColors.pillHoverBg)
                }
            }
            .contentShape(itemShape)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(StageMetrics.hoverAnimation) {
                isHovered = hovering
            }
        }
        .contextMenu {
            if isCustom {
                Button {
                    onBeginRename()
                } label: {
                    Label("重命名版式", systemImage: "pencil")
                }

                Divider()

                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Label("删除版式", systemImage: "trash")
                }
            }
        }
    }
}

private struct StageEscapeHatchPill: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let itemShape = RoundedRectangle(cornerRadius: StageMetrics.topBarItemRadius, style: .continuous)

        Button(action: action) {
            HStack(spacing: 5) {
                StageKeycap(text: "⌥F3")
                Text("调度中心")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(isHovered ? StageColors.textPrimary : StageColors.textSecondary)
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(
                itemShape
                    .fill(isHovered ? StageColors.pillHoverBg : StageColors.subtleTrack.opacity(0.60))
            )
            .overlay(
                itemShape
                    .strokeBorder(StageColors.hairline.opacity(isHovered ? 0.95 : 0.65), lineWidth: 0.5)
            )
            .contentShape(itemShape)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(StageMetrics.hoverAnimation) {
                isHovered = hovering
            }
        }
        .help("关闭工作台，或按 ⌥F3 呼出系统原生调度中心")
    }
}
