import AppKit
import Kingfisher
import SwiftUI

// MARK: - 批量换肤工作台（macOS 26/27 原生 Liquid Glass 风格）

struct IconStudioBatchView: View {
    @ObservedObject var viewModel: IconStudioViewModel
    var onOpenSettings: () -> Void

    private let columns = [
        GridItem(.adaptive(minimum: 256, maximum: 320), spacing: 16),
    ]

    var body: some View {
        VStack(spacing: 16) {
            subHeaderBar

            IconStudioDockPreviewBar(
                viewModel: viewModel,
                isBatchPreviewMode: true,
                onOpenSettings: onOpenSettings
            )

            ScrollView {
                if viewModel.batchItems.isEmpty {
                    emptyBatchState
                        .padding(.top, 44)
                } else {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach($viewModel.batchItems) { $item in
                            BatchPlanCardView(
                                item: $item,
                                appOriginalIcon: viewModel.iconImage(for: item.app),
                                onPickLocalFile: {
                                    viewModel.pickManualLocalIconForBatchItem(appID: item.id)
                                }
                            )
                        }
                    }
                    .padding(.vertical, 4)
                    .padding(.bottom, 92)
                }
            }
        }
        .overlay(alignment: .bottom) {
            floatingBottomActionBar
                .padding(.bottom, 6)
        }
    }

    // MARK: - 顶部编辑式页头与模式切换栏

    private var subHeaderBar: some View {
        HStack(alignment: .center, spacing: 14) {
            Button {
                viewModel.exitBatchMode()
            } label: {
                DetailSheetCircleIconLabel(
                    systemName: "chevron.left",
                    foreground: .white.opacity(0.94),
                    fontSize: 14,
                    frameSide: 38
                )
                .detailGlassCircleChrome(level: .regular)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 3) {
                Text(t("iconStudio.batch.title"))
                    .font(.system(size: 26, weight: .bold, design: .serif))
                    .tracking(-0.4)
                    .foregroundStyle(.white.opacity(0.96))
                    .lineLimit(1)

                let estimate = viewModel.estimatedBatchAPICalls
                Text(
                    viewModel.batchSourceMode == .macOSIcons
                        ? String(format: t("iconStudio.batch.subtitleApi"), estimate.selectedCount, estimate.apiCost, estimate.cacheHits)
                        : String(format: t("iconStudio.batch.subtitleLocalPack"), estimate.selectedCount)
                )
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.52))
                .lineLimit(1)
            }
            .frame(minWidth: 0, alignment: .leading)

            Spacer(minLength: 12)

            HStack(spacing: 10) {
                // 来源切换（macOSicons 智能匹配 / 本地图标包导入）
                HStack(spacing: 4) {
                    ForEach(BatchIconSourceMode.allCases) { mode in
                        let isActive = viewModel.batchSourceMode == mode
                        Button {
                            viewModel.batchSourceMode = mode
                            if mode == .macOSIcons {
                                viewModel.prefillBatchFromCache()
                            }
                        } label: {
                            Text(t(mode.titleKey))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(isActive ? 0.96 : 0.64))
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .frame(height: 30)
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
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(4)
                .liquidGlassSurface(.regular, in: Capsule(style: .continuous), lightweight: true)
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                        .allowsHitTesting(false)
                )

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
                            Text(t(viewModel.batchStyleFilter.titleKey))
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                        .padding(.horizontal, 13)
                        .frame(height: 36)
                        .detailGlassCapsuleChrome(level: .regular)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                Button {
                    viewModel.runBatchSmartMatch(forceRefresh: false)
                } label: {
                    HStack(spacing: 6) {
                        if viewModel.isMatchingBatch {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: viewModel.batchSourceMode == .macOSIcons ? "wand.and.stars" : "folder.badge.plus")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        Text(
                            viewModel.batchSourceMode == .macOSIcons
                                ? t("iconStudio.batch.matchNow")
                                : t("iconStudio.batch.importPack")
                        )
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.96))
                    .padding(.horizontal, 15)
                    .frame(height: 36)
                    .detailPrimaryGlassButtonChrome(tint: Color.white.opacity(0.15))
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(viewModel.isMatchingBatch || viewModel.isApplyingBatch)
            }
            .glassContainer(spacing: 10)
        }
    }

    // MARK: - 底部悬浮 Liquid Glass 操作条

    private var floatingBottomActionBar: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                if viewModel.isApplyingBatch {
                    Text(String(format: t("iconStudio.batch.applyingProgress"), viewModel.batchApplyDoneCount, viewModel.batchApplyTotalCount))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.96))
                } else {
                    Text(String(format: t("iconStudio.batch.readySummary"), viewModel.readyBatchItemsCount, viewModel.batchItems.count))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }

                Text(
                    viewModel.batchRequiresAdminCount > 0
                        ? String(format: t("iconStudio.batch.adminMergedHint"), viewModel.batchRequiresAdminCount)
                        : t("iconStudio.batch.allDirectWritableHint")
                )
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.52))
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                MacToggle(isOn: $viewModel.autoRefreshDockAfterBatch)
                Text(t("iconStudio.batch.autoRefreshDock"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.84))
            }

            HStack(spacing: 10) {
                Button {
                    viewModel.exportPreparedOrAppliedIconPack()
                } label: {
                    Text(t("iconStudio.batch.exportPack"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                        .lineLimit(1)
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .detailGlassCapsuleChrome(level: .regular)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)

                Button {
                    viewModel.applyBatchPlan()
                } label: {
                    HStack(spacing: 6) {
                        if viewModel.isApplyingBatch {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        Text(String(format: t("iconStudio.batch.applyButton"), viewModel.readyBatchItemsCount))
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.96))
                    .padding(.horizontal, 18)
                    .frame(height: 36)
                    .detailPrimaryGlassButtonChrome(tint: Color.white.opacity(0.18))
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(viewModel.readyBatchItemsCount == 0 || viewModel.isApplyingBatch)
                .opacity(viewModel.readyBatchItemsCount == 0 ? 0.45 : 1)
            }
            .glassContainer(spacing: 10)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .detailGlassCapsuleChrome(tint: Color.black.opacity(0.38), level: .max)
        .shadow(color: .black.opacity(0.35), radius: 22, y: 10)
    }

    private var emptyBatchState: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.stack.3d.up.slash")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.white.opacity(0.45))
            Text(t("iconStudio.batch.empty"))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.8))
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 单个批量换肤审核卡（通透玻璃 + 未裁切原生图标对比）

private struct BatchPlanCardView: View {
    @Binding var item: BatchIconPlanItem
    let appOriginalIcon: NSImage
    let onPickLocalFile: () -> Void

    var body: some View {
        VStack(spacing: 13) {
            // 顶部：勾选框 + 应用名 + 极简状态标注
            HStack(spacing: 8) {
                Button {
                    item.isSelected.toggle()
                } label: {
                    Image(systemName: item.isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white.opacity(item.isSelected ? 0.92 : 0.32))
                }
                .buttonStyle(.plain)

                Text(item.app.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)

                Spacer(minLength: 4)

                statusBadge
            }

            // 中部：原图标 -> 候选新图标（完整无裁切）
            HStack(spacing: 14) {
                Image(nsImage: appOriginalIcon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 40, height: 40)
                    .shadow(color: .black.opacity(0.26), radius: 6, y: 3)
                    .opacity(0.82)

                Image(systemName: "arrow.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.38))

                targetPreviewView
                    .frame(width: 56, height: 56)
            }
            .padding(.vertical, 2)

            // 底部：最多 4 个候选快切缩略图 + 手动选文件按钮
            HStack(spacing: 6) {
                ForEach(Array(item.candidates.prefix(4).enumerated()), id: \.element.id) { idx, candidate in
                    let isChosen = item.localPackImageURL == nil && item.selectedCandidateIndex == idx
                    Button {
                        item.localPackImageURL = nil
                        item.selectedCandidateIndex = idx
                    } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(isChosen ? 0.14 : 0.04))
                                .frame(width: 32, height: 32)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(
                                            Color.white.opacity(isChosen ? 0.65 : 0.12),
                                            lineWidth: isChosen ? 1.2 : 0.6
                                        )
                                )

                            KFImage(candidate.lowResPngURL)
                                .placeholder {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.white.opacity(0.06))
                                }
                                .resizable()
                                .scaledToFit()
                                .frame(width: 24, height: 24)
                        }
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 4)

                Button(action: onPickLocalFile) {
                    Image(systemName: "folder")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 32, height: 32)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.07)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(Color.white.opacity(0.12), lineWidth: 0.6)
                        )
                }
                .buttonStyle(.plain)
                .help(t("iconStudio.batch.pickManualFile"))
            }
        }
        .padding(14)
        .liquidGlassSurface(
            .subtle,
            tint: Color.black.opacity(item.isSelected ? 0.16 : 0.08),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous),
            lightweight: true
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(item.isSelected ? 0.22 : 0.10),
                            Color.white.opacity(item.isSelected ? 0.05 : 0.03),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.7
                )
                .allowsHitTesting(false)
        )
    }

    @ViewBuilder
    private var targetPreviewView: some View {
        if let localURL = item.localPackImageURL, let img = NSImage(contentsOf: localURL) {
            Image(nsImage: img)
                .resizable()
                .scaledToFit()
                .shadow(color: .black.opacity(0.32), radius: 8, y: 4)
        } else if item.matchState == .loading {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .overlay { ProgressView().controlSize(.small) }
        } else if let candidate = item.activeCandidate {
            KFImage(candidate.lowResPngURL)
                .placeholder {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                }
                .resizable()
                .scaledToFit()
                .shadow(color: .black.opacity(0.32), radius: 8, y: 4)
        } else {
            Button(action: onPickLocalFile) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), style: StrokeStyle(lineWidth: 0.9, dash: [4, 3]))
                    )
                    .overlay {
                        Image(systemName: item.matchState == .noMatch ? "questionmark" : "plus")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.45))
                    }
            }
            .buttonStyle(.plain)
        }
    }

    private var statusBadge: some View {
        let text: String = {
            if item.fromCache {
                return t("iconStudio.badge.cached")
            }
            switch item.app.writeCapability {
            case .directWritable:
                return t("iconStudio.badge.direct")
            case .requiresAdmin:
                return t("iconStudio.badge.admin")
            case .sipProtected:
                return t("iconStudio.badge.sip")
            }
        }()

        return Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.56))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule(style: .continuous).fill(Color.white.opacity(0.07)))
    }
}
