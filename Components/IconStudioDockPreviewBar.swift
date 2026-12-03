import AppKit
import Kingfisher
import SwiftUI

// MARK: - 桌面 Dock 实时预览条（暗色玻璃托盘 + 单项 Equatable 隔离开销）

struct IconStudioDockPreviewBar: View {
    @ObservedObject var viewModel: IconStudioViewModel
    var isBatchPreviewMode: Bool = false
    var onOpenSettings: (() -> Void)? = nil

    @Environment(\.explorePageAtmosphereTint) private var atmosphereTint
    @Namespace private var previewModeNamespace

    private let txt = ArcTextColors(isLightMode: false)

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
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .iconStudioDarkPanel(
            cornerRadius: 20,
            tint: atmosphereTint.primary,
            fillOpacity: 0.66,
            shadowOpacity: 0.22,
            shadowRadius: 12,
            shadowY: 5
        )
    }

    // MARK: - 标注行

    @ViewBuilder
    private var headerRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "dock.rectangle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(atmosphereTint.primary)

            Text(t("iconStudio.dockPreview.title"))
                .font(.callout.weight(.semibold))
                .foregroundStyle(txt.primary.opacity(0.94))

            if !displayedDockApps.isEmpty {
                Text("\(displayedDockApps.count)")
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(txt.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(0.08))
                    )
            }

            Spacer(minLength: 12)

            if isBatchPreviewMode {
                batchPreviewModeSwitch
            }
        }
    }

    private var batchPreviewModeSwitch: some View {
        HStack(spacing: 4) {
            batchComparePill(title: t("iconStudio.batch.compareOriginal"), isActive: !viewModel.previewBatchOnDock) {
                withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                    viewModel.previewBatchOnDock = false
                }
            }
            batchComparePill(title: t("iconStudio.batch.previewNew"), isActive: viewModel.previewBatchOnDock) {
                withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                    viewModel.previewBatchOnDock = true
                }
            }
        }
        .padding(3)
        .iconStudioDarkGlassCapsule(level: .prominent, blackTintOpacity: 0.18)
    }

    private func batchComparePill(title: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isActive ? Color.white : txt.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background {
                    if isActive {
                        IconStudioAccentCapsulePill(tint: atmosphereTint.primary)
                            .matchedGeometryEffect(id: "dockBatchPreviewPill", in: previewModeNamespace)
                    }
                }
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Dock 图标条

    private var dockShowcaseStrip: some View {
        let batchByID: [String: BatchIconPlanItem] = isBatchPreviewMode
            ? Dictionary(uniqueKeysWithValues: viewModel.batchItems.map { ($0.id, $0) })
            : [:]

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(displayedDockApps) { app in
                    let plan = batchByID[app.id]
                    let previewLocalURL = (isBatchPreviewMode && viewModel.previewBatchOnDock) ? plan?.localPackImageURL : nil
                    let previewRemoteURL = (isBatchPreviewMode && viewModel.previewBatchOnDock && previewLocalURL == nil)
                        ? plan?.activeCandidate?.lowResPngURL
                        : nil

                    DockPreviewItemView(
                        app: app,
                        appIcon: viewModel.iconImage(for: app),
                        previewLocalURL: previewLocalURL,
                        previewRemoteURL: previewRemoteURL,
                        isSelected: !isBatchPreviewMode && viewModel.selectedAppID == app.id,
                        accentTint: atmosphereTint.primary,
                        onSelect: {
                            if !isBatchPreviewMode {
                                viewModel.selectApp(app)
                            }
                        }
                    )
                    .equatable()
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
        }
    }
}

// MARK: - 单个 Dock 图标项（自管悬停 + Equatable，滑过不重绘整条 Dock）

private struct DockPreviewItemView: View, @MainActor Equatable {
    let app: LocalAppTarget
    let appIcon: NSImage
    let previewLocalURL: URL?
    let previewRemoteURL: URL?
    let isSelected: Bool
    let accentTint: Color
    let onSelect: () -> Void

    @State private var isHovered = false
    private let txt = ArcTextColors(isLightMode: false)

    @MainActor static func == (lhs: DockPreviewItemView, rhs: DockPreviewItemView) -> Bool {
        lhs.app == rhs.app
            && lhs.appIcon === rhs.appIcon
            && lhs.previewLocalURL == rhs.previewLocalURL
            && lhs.previewRemoteURL == rhs.previewRemoteURL
            && lhs.isSelected == rhs.isSelected
            && lhs.accentTint == rhs.accentTint
    }

    var body: some View {
        let palette = IconStudioAdaptivePalette(tint: accentTint)
        Button(action: onSelect) {
            VStack(spacing: 4) {
                ZStack(alignment: .bottomTrailing) {
                    iconView
                        .frame(width: 44, height: 44)
                        .padding(4)
                        .background {
                            if isSelected || isHovered {
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .fill(isSelected ? palette.darkAccentFill.opacity(0.52) : Color.white.opacity(0.08))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                                            .strokeBorder(
                                                isSelected ? palette.accentBorder.opacity(0.68) : Color.white.opacity(0.16),
                                                lineWidth: isSelected ? 1 : 0.6
                                            )
                                    )
                            }
                        }

                    if app.hasCustomIcon && app.writeCapability != .sipProtected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(LiquidGlassColors.onlineGreen)
                            .background(
                                Circle()
                                    .fill(Color(hex: "101318").opacity(0.95))
                                    .padding(1)
                            )
                            .offset(x: 1, y: 1)
                    }
                }
                .scaleEffect(isHovered ? 1.07 : 1.0)
                .animation(.easeOut(duration: 0.14), value: isHovered)

                Text(app.name)
                    .font(.caption2.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? txt.primary : txt.secondary)
                    .lineLimit(1)
                    .frame(width: 60)

                // 仅选中的显示发光胶囊，其它仅在真实运行中显示 macOS Dock 运行圆点。
                Capsule(style: .continuous)
                    .fill(
                        isSelected
                            ? palette.accentBorder
                            : (app.isRunning ? txt.secondary.opacity(0.65) : Color.clear)
                    )
                    .frame(width: isSelected ? 16 : 4, height: 3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(app.name)
        .onHover { hovering in
            isHovered = hovering
        }
    }

    @ViewBuilder
    private var iconView: some View {
        if let localURL = previewLocalURL {
            IconStudioFileIconImage(url: localURL, maxPixel: 128)
        } else if let remoteURL = previewRemoteURL {
            KFImage(remoteURL)
                .setProcessor(IconStudioImageProcessors.dockAndBatch)
                .placeholder {
                    Image(nsImage: appIcon)
                        .resizable()
                        .scaledToFit()
                        .opacity(0.55)
                }
                .resizable()
                .scaledToFit()
        } else {
            Image(nsImage: appIcon)
                .resizable()
                .scaledToFit()
        }
    }
}
