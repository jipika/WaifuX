import SwiftUI

// MARK: - 猜你喜欢单张卡片的内容覆盖层（SwiftUI 共享组件）
//
// 由 `GuessYouLikeGridCell`（NSCollectionView 原生 cell）内的 NSHostingView 承载：
// 封面图 / 底色 / 边框 / 投影 / 3D 倾斜 / 发牌动画走 AppKit + CoreAnimation 原生实现；
// 本视图专注轻量文字、来源标签、推荐理由与操作按钮——故意不使用每卡实时 Liquid Glass
// backdrop blur 和多余文本阴影，避免 12 张卡同时做 3D 变换时拖慢 WindowServer 合成。

struct GuessYouLikeCardOverlayContent: View {
    let item: GuessYouLikeItem
    let onDetail: (GuessYouLikeItem) -> Void
    let onDownload: (GuessYouLikeItem) -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            // 上下双段轻量渐变遮罩：保障浅色封面上的文字可读性，替代昂贵的逐字实时 shadow
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.46), location: 0.0),
                    .init(color: .black.opacity(0.10), location: 0.34),
                    .init(color: .clear, location: 0.55),
                    .init(color: .black.opacity(0.32), location: 0.78),
                    .init(color: .black.opacity(0.72), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                // 顶部：来源标签 + 标题 + 详情按钮
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 5) {
                        sourceTag

                        Text(item.title)
                            .font(.system(size: 19, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)

                        Text(item.subtitle)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.84))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    // 右上角轻量半透明圆形按钮 → 跳转详情（替代每卡实时 .glassEffect，消除 3D 动画卡顿）
                    Button { onDetail(item) } label: {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: 32, height: 32)
                            .background(
                                Circle()
                                    .fill(Color.black.opacity(0.42))
                            )
                            .overlay(
                                Circle()
                                    .stroke(
                                        LinearGradient(
                                            colors: [Color.white.opacity(0.34), Color.white.opacity(0.10)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        ),
                                        lineWidth: 1
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)

                Spacer(minLength: 8)

                // 底部：推荐理由 + 独立下载按钮
                VStack(spacing: 8) {
                    if let reason = item.reason, !reason.isEmpty {
                        reasonBadge(reason)
                    }

                    Button { onDownload(item) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.to.line")
                                .font(.system(size: 11, weight: .semibold))
                            Text(t("download"))
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.white.opacity(0.15))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.white.opacity(0.26), lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 16)
            }
        }
    }

    // MARK: - 来源标签

    @ViewBuilder
    private var sourceTag: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(sourceColor.opacity(0.95))
                .frame(width: 6, height: 6)
            Text(item.sourceName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            Capsule()
                .fill(Color.black.opacity(0.45))
        )
        .overlay(
            Capsule()
                .stroke(Color.white.opacity(0.16), lineWidth: 0.5)
        )
    }

    // MARK: - 推荐理由标签

    @ViewBuilder
    private func reasonBadge(_ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "sparkles")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Color(hex: "FBBF24"))
            Text(text)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.90))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(Color.black.opacity(0.44))
        )
        .overlay(
            Capsule()
                .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
        )
    }

    private var sourceColor: Color {
        switch item.sourceName {
        case "WallHaven": return Color(hex: "FF6B6B")
        case "PixelVault": return Color(hex: "4ECDC4")
        case "Pixiv": return Color(hex: "0096FA")
        case "Konachan": return Color(hex: "F472B6")
        case "MotionBG": return Color(hex: "45B7D1")
        case "Wallpaper Engine": return Color(hex: "96CEB4")
        case "DongTai": return Color(hex: "FB923C")
        case "Wallsflow": return Color(hex: "9B5DE5")
        default: return Color(hex: "DDA0DD")
        }
    }
}

// MARK: - 预览

#Preview {
    GuessYouLikeCardOverlayContent(
        item: GuessYouLikeItem.mockItems()[0],
        onDetail: { _ in },
        onDownload: { _ in }
    )
    .frame(width: 260, height: 360)
    .background(Color(hex: "0D0D0D"))
}
