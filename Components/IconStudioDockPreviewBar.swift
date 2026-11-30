import AppKit
import Kingfisher
import SwiftUI

// MARK: - 桌面 Dock 实时预览条（macOS 26/27 原生 Liquid Glass 托盘）

struct IconStudioDockPreviewBar: View {
    @ObservedObject var viewModel: IconStudioViewModel
    var isBatchPreviewMode: Bool = false
    var onOpenSettings: (() -> Void)? = nil

    @State private var hoveredAppID: String?

    private var displayedDockApps: [LocalAppTarget] {
        if isBatchPreviewMode {
            let batchSelected = viewModel.batchItems.filter(\.isSelected).map(\.app)
            if !batchSelected.isEmpty {
                return Array(batchSelected.prefix(16))
            }
        }
        let dock = viewModel.dockApps
        return Array((dock.isEmpty ? viewModel.allApps : dock).prefix(16))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerRow
            dockShowcaseStrip
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 无边框标注行

    @ViewBuilder
    private var headerRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Text(t("iconStudio.dockPreview.title"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.52))

                Text("· \(displayedDockApps.count)")
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.36))
            }

            Spacer(minLength: 12)

            if isBatchPreviewMode {
                batchCompareSegmentedToggle
            }
        }
    }

    private var batchCompareSegmentedToggle: some View {
        HStack(spacing: 4) {
            compareToggleButton(
                title: t("iconStudio.batch.compareOriginal"),
                isActive: !viewModel.previewBatchOnDock
            ) {
                viewModel.previewBatchOnDock = false
            }
            compareToggleButton(
                title: t("iconStudio.batch.previewNew"),
                isActive: viewModel.previewBatchOnDock
            ) {
                viewModel.previewBatchOnDock = true
            }
        }
        .padding(4)
        .liquidGlassSurface(.regular, in: Capsule(style: .continuous), lightweight: true)
        .overlay(
            Capsule(style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.24), Color.white.opacity(0.06)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.6
                )
        )
    }

    private func compareToggleButton(title: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(isActive ? .white.opacity(0.96) : .white.opacity(0.64))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background {
                    if isActive {
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(0.14))
                            .overlay(
                                Capsule(style: .continuous)
                                    .stroke(
                                        LinearGradient(
                                            colors: [Color.white.opacity(0.32), Color.white.opacity(0.08)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        ),
                                        lineWidth: 0.7
                                    )
                            )
                    }
                }
        }
        .buttonStyle(.plain)
    }

    // MARK: - 悬浮 Liquid Glass Dock 托盘

    private var dockShowcaseStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(displayedDockApps) { app in
                    dockItemView(app)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .scrollClipDisabled()
        .frame(maxWidth: .infinity)
        .liquidGlassSurface(
            .prominent,
            tint: Color.white.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.26), Color.white.opacity(0.06)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.24), radius: 16, y: 6)
    }

    @ViewBuilder
    private func dockItemView(_ app: LocalAppTarget) -> some View {
        let isSelected = !isBatchPreviewMode && viewModel.selectedAppID == app.id
        let isHovered = hoveredAppID == app.id
        let batchPlan = isBatchPreviewMode ? viewModel.batchItems.first(where: { $0.id == app.id }) : nil

        Button {
            if !isBatchPreviewMode {
                viewModel.selectApp(app)
            }
        } label: {
            VStack(spacing: 3) {
                ZStack {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(Color.white.opacity(isSelected ? 0.14 : (isHovered ? 0.07 : 0)))
                        .frame(width: 54, height: 54)
                        .overlay(
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .stroke(
                                    LinearGradient(
                                        colors: [
                                            Color.white.opacity(isSelected ? 0.34 : (isHovered ? 0.14 : 0)),
                                            Color.white.opacity(isSelected ? 0.10 : (isHovered ? 0.04 : 0)),
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    lineWidth: 0.75
                                )
                        )

                    dockIconContent(for: app, batchPlan: batchPlan)
                        .frame(width: 42, height: 42)
                        .shadow(color: .black.opacity(0.32), radius: 6, y: 3)
                }
                .scaleEffect(isHovered ? 1.12 : 1.0)
                .offset(y: isHovered ? -4 : 0)
                .animation(.spring(response: 0.24, dampingFraction: 0.78), value: isHovered)
                .animation(.easeOut(duration: 0.18), value: isSelected)

                Capsule(style: .continuous)
                    .fill(indicatorColor(for: app, batchPlan: batchPlan, isSelected: isSelected))
                    .frame(width: isSelected ? 12 : 4, height: 3.5)
                    .opacity(shouldShowIndicator(for: app, batchPlan: batchPlan, isSelected: isSelected) ? 1 : 0)
                    .animation(.spring(response: 0.24, dampingFraction: 0.8), value: isSelected)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(app.name)
        .onHover { hovering in
            hoveredAppID = hovering ? app.id : (hoveredAppID == app.id ? nil : hoveredAppID)
        }
    }

    @ViewBuilder
    private func dockIconContent(for app: LocalAppTarget, batchPlan: BatchIconPlanItem?) -> some View {
        if isBatchPreviewMode, viewModel.previewBatchOnDock, let plan = batchPlan {
            if let localURL = plan.localPackImageURL, let img = NSImage(contentsOf: localURL) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
            } else if let candidate = plan.activeCandidate {
                KFImage(candidate.lowResPngURL)
                    .placeholder {
                        Image(nsImage: viewModel.iconImage(for: app))
                            .resizable()
                            .scaledToFit()
                            .opacity(0.55)
                    }
                    .resizable()
                    .scaledToFit()
            } else {
                Image(nsImage: viewModel.iconImage(for: app))
                    .resizable()
                    .scaledToFit()
            }
        } else {
            Image(nsImage: viewModel.iconImage(for: app))
                .resizable()
                .scaledToFit()
                .id(viewModel.iconRevision)
        }
    }

    private func shouldShowIndicator(for app: LocalAppTarget, batchPlan: BatchIconPlanItem?, isSelected: Bool) -> Bool {
        if isSelected { return true }
        if isBatchPreviewMode, viewModel.previewBatchOnDock, let plan = batchPlan, plan.isReadyToApply {
            return true
        }
        return app.hasCustomIcon || app.isRunning
    }

    private func indicatorColor(for app: LocalAppTarget, batchPlan: BatchIconPlanItem?, isSelected: Bool) -> Color {
        if isBatchPreviewMode, viewModel.previewBatchOnDock, let plan = batchPlan, plan.isReadyToApply {
            return Color(hex: "60A5FA").opacity(0.92)
        }
        if isSelected {
            return Color.white.opacity(0.92)
        }
        if app.hasCustomIcon {
            return Color(hex: "30D158").opacity(0.88)
        }
        return Color.white.opacity(0.45)
    }
}
