import SwiftUI

// MARK: - 猜你喜欢覆盖层

struct GuessYouLikeOverlay: View {
    @ObservedObject var viewModel: GuessYouLikeViewModel
    let onDetail: (GuessYouLikeItem) -> Void
    let onDownload: (GuessYouLikeItem) -> Void

    init(
        viewModel: GuessYouLikeViewModel,
        onDetail: @escaping (GuessYouLikeItem) -> Void = { _ in },
        onDownload: @escaping (GuessYouLikeItem) -> Void = { _ in }
    ) {
        self.viewModel = viewModel
        self.onDetail = onDetail
        self.onDownload = onDownload
    }

    /// 批次变化或发牌状态翻转时递增，驱动 AppKit 网格刷新可见 cell
    @State private var gridReloadToken = 0
    @Environment(\.themeColors) private var colors

    private let columns = 4
    private let spacing: CGFloat = 18
    private let horizontalPadding: CGFloat = 40

    var body: some View {
        ZStack {
            // 半透明背景 — 点击关闭
            (colors.isDarkMode ? Color.black.opacity(0.62) : Color.white.opacity(0.72))
                .background(.ultraThinMaterial)
                .ignoresSafeArea()
                .onTapGesture { viewModel.dismiss() }

            VStack(spacing: 0) {
                headerBar
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, 56)
                    .padding(.bottom, 16)

                contentArea
            }
        }
        .transition(.opacity.animation(.easeOut(duration: 0.2)))
        .onKeyPress(.escape) {
            viewModel.dismiss()
            return .handled
        }
        .onChange(of: viewModel.batchRevision) { _, _ in
            // 同数量换批（例如 12→12）时立即把新卡片写入可见 cell 并提前启动封面加载
            gridReloadToken &+= 1
        }
        .onChange(of: viewModel.dealingProgress) { _, newValue in
            // 发牌触发时机：一帧布局完成后 dealingProgress 翻为 1.0，cell 走增量快路径直接播弹簧动画
            if newValue >= 1.0 {
                gridReloadToken &+= 1
            }
        }
    }

    // MARK: - 标题栏

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(LinearGradient(
                            colors: [.yellow, .orange, .pink],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ))
                    Text(t("common.youMayLike"))
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(colors.textPrimary)
                }

                if let summary = viewModel.profileSummary, !summary.isEmpty {
                    Text(summary)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(colors.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer()

            // 换一批按钮
            Button {
                viewModel.refreshBatch(forceNetwork: false)
            } label: {
                HStack(spacing: 6) {
                    if viewModel.isRefreshingBatch {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    Text(t("menubar.quick.refreshBatch"))
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundStyle(colors.textPrimary.opacity(viewModel.isRefreshingBatch ? 0.65 : 0.92))
                .padding(.horizontal, 14)
                .frame(height: 32)
                .detailGlassCapsuleChrome()
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isRefreshingBatch || viewModel.isLoading)

            Button { viewModel.dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(colors.textPrimary.opacity(0.88))
                    .frame(width: 32, height: 32)
                    .detailGlassCircleChrome()
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 内容区域

    @ViewBuilder
    private var contentArea: some View {
        if viewModel.isLoading && viewModel.items.isEmpty {
            loadingSkeletonView
        } else if !viewModel.isLoading && viewModel.items.isEmpty {
            emptyErrorView
        } else {
            ExploreGridContainer(
                itemCount: { viewModel.items.count },
                aspectRatio: { _ in
                    GuessYouLikeGridCell.cardSize.width / GuessYouLikeGridCell.cardSize.height
                },
                configureCell: { cell, index in
                    configureGridCell(cell, index)
                },
                cellClass: GuessYouLikeGridCell.self,
                cellClassForItem: { _ in GuessYouLikeGridCell.self },
                gridSpacing: spacing,
                onSelect: { index in
                    guard index < viewModel.items.count else { return }
                    onDetail(viewModel.items[index])
                },
                onReachBottom: {},
                reloadToken: gridReloadToken,
                gridColumnCount: columns,
                contentInsets: NSEdgeInsets(
                    top: 10,
                    left: horizontalPadding,
                    bottom: 30,
                    right: horizontalPadding
                ),
                fixedCardSize: GuessYouLikeGridCell.cardSize,
                onEscape: { viewModel.dismiss() }
            )
            .opacity(viewModel.isRefreshingBatch ? 0.72 : 1.0)
            .animation(.easeOut(duration: 0.15), value: viewModel.isRefreshingBatch)
        }
    }

    // MARK: - 首次冷加载骨架屏

    private var loadingSkeletonView: some View {
        VStack(spacing: 18) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在根据你的下载偏好匹配壁纸…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(colors.textSecondary)
            }
            .padding(.top, 12)

            ScrollView(.vertical, showsIndicators: false) {
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.fixed(GuessYouLikeGridCell.cardSize.width), spacing: spacing),
                        count: columns
                    ),
                    spacing: spacing
                ) {
                    ForEach(0..<8, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .fill(colors.controlFill)
                            .overlay(
                                RoundedRectangle(cornerRadius: 28, style: .continuous)
                                    .stroke(colors.borderSubtle, lineWidth: 0.5)
                            )
                            .frame(
                                width: GuessYouLikeGridCell.cardSize.width,
                                height: GuessYouLikeGridCell.cardSize.height
                            )
                    }
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.bottom, 30)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 网络异常空态

    private var emptyErrorView: some View {
        VStack(spacing: 14) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(colors.textTertiary)

            Text(viewModel.errorMessage ?? "暂时没有可推荐的壁纸")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(colors.textPrimary.opacity(0.84))

            Button {
                viewModel.refreshBatch(forceNetwork: true)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .semibold))
                    Text("重新加载")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(colors.textPrimary)
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(
                    Capsule()
                        .fill(colors.controlFillHover)
                )
                .overlay(
                    Capsule()
                        .stroke(colors.borderDefault, lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 60)
    }

    // MARK: - Cell 配置

    private func configureGridCell(_ cell: ExploreGridItem, _ index: Int) {
        guard let cell = cell as? GuessYouLikeGridCell,
              index < viewModel.items.count else { return }
        let item = viewModel.items[index]
        cell.configure(
            item: item,
            index: index,
            dealt: viewModel.dealingProgress >= 1.0,
            onDetail: { _ in onDetail(item) },
            onDownload: { _ in onDownload(item) }
        )
    }
}
