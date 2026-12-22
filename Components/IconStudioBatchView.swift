import AppKit
import Kingfisher
import SwiftUI

// MARK: - 批量换肤工作台（固定操作区，列表内部滚动）

struct IconStudioBatchView: View {
    @ObservedObject var viewModel: IconStudioViewModel
    let isVisible: Bool

    @Namespace private var batchModeNamespace
    @Environment(\.arcIsLightMode) private var isLightMode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var txt: ArcTextColors { ArcTextColors(isLightMode: isLightMode) }
    private var accentTint: Color { .accentColor }

    var body: some View {
        VStack(spacing: 0) {
            subHeaderBar

            VStack(alignment: .leading, spacing: 12) {
                IconStudioDockPreviewBar(
                    viewModel: viewModel,
                    isVisible: isVisible,
                    isBatchPreviewMode: true
                )

                if viewModel.batchItems.isEmpty {
                    emptyBatchState
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 0) {
                            ForEach($viewModel.batchItems) { $item in
                                BatchPlanRowView(
                                    item: $item,
                                    appOriginalIcon: viewModel.iconImage(for: item.app),
                                    accentTint: accentTint,
                                    onPickLocalFile: {
                                        viewModel.pickManualLocalIconForBatchItem(appID: item.id)
                                    }
                                )
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)

                                if item.id != viewModel.batchItems.last?.id {
                                    Rectangle()
                                        .fill(txt.border)
                                        .frame(height: 0.5)
                                        .padding(.horizontal, 16)
                                }
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                }

                floatingBottomActionBar
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 顶部页头与模式切换栏

    private var subHeaderBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                batchHeading
                Spacer(minLength: 12)
                matchingControls
            }
            VStack(alignment: .leading, spacing: 8) {
                batchHeading
                ScrollView(.horizontal, showsIndicators: false) { matchingControls }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var batchHeading: some View {
        HStack(alignment: .center, spacing: 12) {
            Button {
                viewModel.exitBatchMode()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(txt.primary.opacity(0.92))
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
                    .iconStudioControl(in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(t("back"))
            .help(t("back"))

            VStack(alignment: .leading, spacing: 2) {
                Text(t("iconStudio.batch.title"))
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(txt.primary)
                    .lineLimit(1)

                let estimate = viewModel.estimatedBatchAPICalls
                Text(
                    viewModel.batchSourceMode == .macOSIcons
                        ? String(format: t("iconStudio.batch.subtitleApi"), estimate.selectedCount, estimate.apiCost, estimate.cacheHits)
                        : String(format: t("iconStudio.batch.subtitleLocalPack"), estimate.selectedCount)
                )
                .font(.caption)
                .foregroundStyle(txt.secondary)
                .lineLimit(1)
            }
            .frame(minWidth: 0, alignment: .leading)
        }
    }

    private var matchingControls: some View {
        HStack(spacing: 8) {
            HStack(spacing: 3) {
                ForEach(BatchIconSourceMode.allCases) { mode in
                    let isSelected = viewModel.batchSourceMode == mode
                    Button {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.86)) {
                            viewModel.batchSourceMode = mode
                        }
                        if mode == .macOSIcons {
                            viewModel.prefillBatchFromCache()
                        }
                    } label: {
                        Text(t(mode.titleKey))
                            .font(.caption.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? AnyShapeStyle(IconStudioAccentForeground(tint: accentTint)) : AnyShapeStyle(txt.secondary))
                            .lineLimit(1)
                            .padding(.horizontal, 11)
                            .frame(height: 28)
                            .background {
                                if isSelected {
                                    Capsule().fill(accentTint)
                                        .matchedGeometryEffect(id: "iconStudioBatchMode", in: batchModeNamespace)
                                }
                            }
                            .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(3)
            .iconStudioControl(in: Capsule(), filled: true)

            if viewModel.batchSourceMode == .macOSIcons {
                Menu {
                    ForEach(IconStyleFilter.allCases) { style in
                        Button {
                            viewModel.batchStyleFilter = style
                            viewModel.prefillBatchFromCache()
                        } label: {
                            HStack {
                                Text(t(style.titleKey))
                                if viewModel.batchStyleFilter == style {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.system(size: 12, weight: .semibold))
                        Text(t(viewModel.batchStyleFilter.titleKey))
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(txt.secondary)
                    }
                    .foregroundStyle(txt.primary.opacity(0.92))
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .iconStudioControl(in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            Button {
                viewModel.runBatchSmartMatch(forceRefresh: false)
            } label: {
                Group {
                    if viewModel.isMatchingBatch {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label(
                            viewModel.batchSourceMode == .macOSIcons
                                ? t("iconStudio.batch.matchNow")
                                : t("iconStudio.batch.importPack"),
                            systemImage: viewModel.batchSourceMode == .macOSIcons ? "wand.and.stars" : "folder.badge.plus"
                        )
                    }
                }
                .font(.callout.weight(.semibold))
                .foregroundStyle(IconStudioAccentForeground(tint: accentTint))
                .padding(.horizontal, 14)
                .frame(height: 34)
                .iconStudioAccentSurface(tint: accentTint)
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(viewModel.isMatchingBatch || viewModel.isApplyingBatch)
            .opacity((viewModel.isMatchingBatch || viewModel.isApplyingBatch) ? 0.55 : 1)
        }
    }

    // MARK: - 底部操作条

    private var floatingBottomActionBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                planSummary
                Spacer(minLength: 12)
                planActions
            }
            VStack(alignment: .leading, spacing: 8) {
                planSummary
                ScrollView(.horizontal, showsIndicators: false) { planActions }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .overlay(alignment: .top) { Divider() }
    }

    private var planSummary: some View {
        VStack(alignment: .leading, spacing: 2) {
            if viewModel.isApplyingBatch {
                Text(String(format: t("iconStudio.batch.applyingProgress"), viewModel.batchApplyDoneCount, viewModel.batchApplyTotalCount))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(txt.primary)
            } else {
                Text(String(format: t("iconStudio.batch.readySummary"), viewModel.readyBatchItemsCount, viewModel.batchItems.count))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(txt.primary)
            }

            Text(
                viewModel.batchRequiresAdminCount > 0
                    ? String(format: t("iconStudio.batch.adminMergedHint"), viewModel.batchRequiresAdminCount)
                    : t("iconStudio.batch.allDirectWritableHint")
            )
            .font(.caption)
            .foregroundStyle(txt.secondary)
        }
    }

    private var planActions: some View {
        HStack(spacing: 14) {
            HStack(spacing: 8) {
                Text(t("iconStudio.batch.autoRefreshDock"))
                    .font(.callout)
                    .foregroundStyle(txt.primary.opacity(0.9))
                MacToggle(isOn: $viewModel.autoRefreshDockAfterBatch)
                    .accessibilityLabel(t("iconStudio.batch.autoRefreshDock"))
            }

            HStack(spacing: 8) {
                Button {
                    viewModel.exportPreparedOrAppliedIconPack()
                } label: {
                    Text(t("iconStudio.batch.exportPack"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(txt.primary.opacity(0.92))
                        .padding(.horizontal, 13)
                        .frame(height: 34)
                        .iconStudioControl(in: Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)

                Button {
                    viewModel.applyBatchPlan()
                } label: {
                    Group {
                        if viewModel.isApplyingBatch {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label(
                                String(format: t("iconStudio.batch.applyButton"), viewModel.readyBatchItemsCount),
                                systemImage: "checkmark.seal"
                            )
                        }
                    }
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(IconStudioAccentForeground(tint: accentTint))
                    .padding(.horizontal, 15)
                    .frame(height: 34)
                    .iconStudioAccentSurface(tint: accentTint)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(viewModel.readyBatchItemsCount == 0 || viewModel.isApplyingBatch)
                .opacity((viewModel.readyBatchItemsCount == 0 || viewModel.isApplyingBatch) ? 0.45 : 1)
            }
        }
    }

    private var emptyBatchState: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.stack.3d.up.slash")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(txt.secondary)
            Text(t("iconStudio.batch.empty"))
                .font(.body.weight(.medium))
                .foregroundStyle(txt.primary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 单个批量换肤审核行

private struct BatchPlanRowView: View {
    @Binding var item: BatchIconPlanItem
    let appOriginalIcon: NSImage
    let accentTint: Color
    let onPickLocalFile: () -> Void

    @Environment(\.arcIsLightMode) private var isLightMode
    private var txt: ArcTextColors { ArcTextColors(isLightMode: isLightMode) }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            // 左：勾选 + 原图标 + 应用名 + 状态
            HStack(spacing: 10) {
                Button {
                    item.isSelected.toggle()
                } label: {
                    Image(systemName: item.isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.body)
                        .foregroundStyle(item.isSelected ? accentTint : txt.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.app.name)
                .accessibilityAddTraits(item.isSelected ? .isSelected : [])

                Image(nsImage: appOriginalIcon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.app.name)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(txt.primary)
                        .lineLimit(1)
                    statusBadge
                }
            }
            .frame(width: 210, alignment: .leading)

            // 中：本地文件 + 在线候选横排
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    if let localURL = item.localPackImageURL {
                        VStack(spacing: 4) {
                            ZStack(alignment: .topTrailing) {
                                IconStudioFileIconImage(url: localURL, maxPixel: 128)
                                    .frame(width: 48, height: 48)
                                    .padding(2)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(accentTint.opacity(0.18))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(accentTint.opacity(0.8), lineWidth: 1.5)
                                    )

                                Button {
                                    item.localPackImageURL = nil
                                    if item.candidates.isEmpty {
                                        item.matchState = .idle
                                    }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 13))
                                        .foregroundStyle(txt.secondary)
                                        .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
                                }
                                .buttonStyle(.plain)
                                .offset(x: 4, y: -4)
                            }

                            Capsule(style: .continuous)
                                .fill(accentTint)
                                .frame(width: 14, height: 3)
                        }
                        .help(localURL.lastPathComponent)
                    }

                    ForEach(Array(item.candidates.prefix(8).enumerated()), id: \.element.id) { idx, candidate in
                        let isChosen = item.localPackImageURL == nil && item.selectedCandidateIndex == idx
                        Button {
                            item.localPackImageURL = nil
                            item.selectedCandidateIndex = idx
                        } label: {
                            VStack(spacing: 4) {
                                KFImage(candidate.lowResPngURL)
                                    .setProcessor(IconStudioImageProcessors.dockAndBatch)
                                    .memoryCacheExpiration(.seconds(300))
                                    .diskCacheExpiration(.days(7))
                                    .placeholder {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(txt.controlFill)
                                    }
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 48, height: 48)
                                    .padding(2)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(isChosen ? accentTint.opacity(0.18) : Color.clear)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(isChosen ? accentTint.opacity(0.8) : Color.clear, lineWidth: 1.5)
                                    )

                                Capsule(style: .continuous)
                                    .fill(isChosen ? accentTint : Color.clear)
                                    .frame(width: 14, height: 3)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(candidate.appName)
                        .accessibilityLabel(candidate.appName)
                        .accessibilityAddTraits(isChosen ? .isSelected : [])
                    }

                    if item.matchState == .loading {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 48, height: 48)
                    } else if item.candidates.isEmpty && item.localPackImageURL == nil {
                        Button(action: onPickLocalFile) {
                            Image(systemName: "plus")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(txt.secondary)
                                .frame(width: 48, height: 48)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(
                                            txt.tertiary.opacity(0.7),
                                            style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                        .help(t("iconStudio.batch.pickManualFile"))
                    }
                }
                .padding(.vertical, 3)
            }

            // 右：手动选文件
            Button(action: onPickLocalFile) {
                Image(systemName: "folder")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(txt.primary.opacity(0.85))
                    .frame(width: 30, height: 30)
                    .iconStudioControl(in: Circle())
            }
            .buttonStyle(.plain)
            .help(t("iconStudio.batch.pickManualFile"))
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        let info: (text: String, color: Color) = {
            if let localURL = item.localPackImageURL {
                return (localURL.lastPathComponent, LiquidGlassColors.onlineGreen)
            }
            switch item.matchState {
            case .loading:
                return (t("loading.simple"), accentTint)
            case .noMatch:
                return (t("iconStudio.empty.noRemoteResults"), Color.orange)
            case .failed(let message):
                return (message, Color.orange)
            case .idle, .matched:
                if item.fromCache {
                    return (t("iconStudio.badge.cached"), txt.secondary)
                }
                switch item.app.writeCapability {
                case .directWritable: return (t("iconStudio.badge.direct"), txt.secondary)
                case .requiresAdmin: return (t("iconStudio.badge.admin"), txt.secondary)
                case .sipProtected: return (t("iconStudio.badge.sip"), Color.orange)
                }
            }
        }()

        Text(info.text)
            .font(.caption2)
            .foregroundStyle(info.color)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(info.text)
    }
}
