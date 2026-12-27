import SwiftUI
import AppKit
import AVFoundation
import Kingfisher

// MARK: - 壁纸详情页 - macOS 26 Liquid Glass 沉浸式全屏风格
struct WallpaperDetailSheet: View {
    let initialWallpaper: Wallpaper
    @ObservedObject var viewModel: WallpaperViewModel
    let contextWallpapers: [Wallpaper]?
    let onClose: () -> Void
    /// 当需要在 NavigationStack 中 push 新壁纸时调用（如作者列表点击）
    let onNavigateToWallpaper: ((Wallpaper) -> Void)?
    let onTransitionReady: (() -> Void)?
    let onTransitionImageReady: ((String, NSImage) -> Void)?
    let onDisplayedWallpaperChange: ((String) -> Void)?
    @State private var transitionSeed: NSImage?
    private let usesCardTransition: Bool
    @Environment(\.displayScale) private var displayScale

    @State private var resolvedWallpaper: Wallpaper
    @State private var downloadActivity = DetailDownloadActivity()
    @State private var showError = false
    @State private var errorMessage = ""
    @State private var isSettingWallpaper = false
    @State private var isVisible = false
    @State private var isImageLoaded = false

    /// 与 MediaDetailSheet 统一：全幅壁纸详情页始终使用纯白前景 + 轻量背景对比层，
    /// 避免壁纸局部明暗或缺失调色板时把文字/按钮切成黑字糊进深色区域。
    private var heroForeground: Color { .white }

    private var heroSecondaryForeground: Color {
        Color.white.opacity(0.60)
    }

    @State private var scrollOffset: CGFloat = 0
    @State private var showInfoBubble = false
    @State private var isHeroContentHidden = false
    @State private var showDeleteConfirm = false
    /// 竖图模式下全分辨率图加载一次，供模糊延伸层与主图层共用
    @State private var sharedPortraitImage: NSImage?
    /// 已加载竖图对应的壁纸 ID 与 URL（用于高清原地升级时不闪黑，且避免重复请求）
    @State private var loadedPortraitItemID: String?
    @State private var loadedPortraitURL: URL?
    /// 竖图加载任务跟踪，防止快速切换时旧任务覆盖新图片
    @State private var portraitLoadTask: Task<Void, Never>?
    /// Pixiv Ugoira 预览帧序列与加载任务（未下载时播 ZIP 帧序列，已下载时播本地 MP4）
    @State private var ugoiraSequence: PixivUgoiraPreviewSequence?
    @State private var ugoiraLoadTask: Task<Void, Never>?

    // MARK: - 键盘快捷键与滑动动画
    @State private var keyboardMonitor: Any?
    @State private var slideIncomingOffset: CGFloat = 0
    @State private var slideOutgoingOffset: CGFloat = 0
    @State private var isNavigating = false

    private enum SlideDirection {
        case up, down
    }

    // 挤压动画配置
    private let squeezeThreshold: CGFloat = 80
    private let maxSqueezeOffset: CGFloat = 120

    // MARK: - 下一张弹窗相关
    @StateObject private var nextItemDataSource = NextItemDataSource()
    @State private var currentWallpaperIndex: Int = 0
    @State private var isLoadingMore = false
    @State private var preloadTask: Task<Void, Never>?
    /// 分享面板相对定位用（与分享按钮同几何的锚定 `NSView`）
    @State private var sharePickerAnchorView: NSView?
    @State private var showCopyLinkToast = false
    /// 本次复制动作的 toast 文案（复制链接 / 复制图片共用同一 toast 位）
    @State private var copyToastMessage = ""
    @State private var showDSHBackgroundToast = false
    @State private var showScreenSaverToast = false
    @State private var showMoreOptionsPopover = false
    @State private var showRenameSheet = false
    /// 桌搭工坊入口：正在为当前壁纸准备画作数据（下载/解析中）。
    @State private var isPreparingDeskStudio = false

    // MARK: - 作者壁纸弹窗相关
    @State private var showAuthorSheet = false
    @State private var authorWallpapers: [Wallpaper] = []
    @State private var isLoadingAuthorWallpapers = false
    @State private var authorWallpapersPage = 1
    @State private var hasMoreAuthorWallpapers = true
    /// 已加载的作者标识，防止面板已打开时重复加载。
    /// Wallhaven 使用用户名，Pixiv 使用用户 ID。
    @State private var authorLoadedIdentifier: String?
    @State private var authorSource: String?
    /// 缓存当前作者 uploader，避免切换壁纸时因新壁纸无 uploader 导致面板闪退
    @State private var cachedAuthorUploader: Wallpaper.Uploader?
    /// 从作者面板切换时使用淡入淡出过渡（而非滑动）
    @State private var isAuthorPanelFade = false
    /// 作者壁纸批量下载中状态
    @State private var isDownloadingAllAuthor = false

    private var prefetchNamespace: String {
        "wallpaper-detail-\(initialWallpaper.id)"
    }

    // MARK: - 本地文件检测
    private var isLocalFile: Bool {
        wallpaper.id.hasPrefix("local_")
    }

    /// 是否已下载（包括网络下载和本地文件）
    private var isAlreadyDownloaded: Bool {
        isLocalFile || viewModel.isDownloaded(wallpaper)
    }

    private var canRenameInLibrary: Bool {
        _ = viewModel.libraryContentRevision
        let library = WallpaperLibraryService.shared
        return library.downloadRecord(for: wallpaper.id) != nil
            || library.favoriteRecord(for: wallpaper.id) != nil
    }

    private var currentLibraryLocalFilePath: String? {
        WallpaperLibraryService.shared.downloadRecord(for: wallpaper.id)?.localFilePath
            ?? (isLocalFile ? wallpaper.fullImageURL?.path : nil)
    }

    // 计算属性：当前壁纸
    var wallpaper: Wallpaper { resolvedWallpaper }

    private var isDownloading: Bool {
        downloadActivity.isDownloading(itemID: wallpaper.id)
    }

    private static func relativeLuminance(from rawHex: String) -> Double? {
        var hex = rawHex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        if hex.count == 8 { hex = String(hex.dropFirst(2)) }
        guard hex.count == 6, let value = UInt64(hex, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255
        let g = Double((value >> 8) & 0xFF) / 255
        let b = Double(value & 0xFF) / 255
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    var body: some View {
        GeometryReader { geometry in
            let horizontalPadding = max(28, min(72, geometry.size.width * 0.05))
            let topBarTopInset = max(geometry.safeAreaInsets.top, 18)
            let bottomSafeInset = max(geometry.safeAreaInsets.bottom, 28)

            let viewW = geometry.size.width
            let viewH = geometry.size.height

            ZStack(alignment: .topLeading) {
                Color(hex: "0A0A0C")
                    .ignoresSafeArea()
                    .coordinateSpace(name: "scroll")

                // 固定背景：宽 100% 高度按比例 + 不足处模糊渐变，不随 ScrollView 滚动
                if isVisible || activeTransitionSeed != nil {
                    fixedWallpaperBackground(width: viewW, height: viewH)
                        .id("wallpaper-bg-\(wallpaper.id)")
                        .transition(
                            isAuthorPanelFade
                                ? AnyTransition.opacity.animation(.easeInOut(duration: 0.28))
                                : AnyTransition.asymmetric(
                                    insertion: .offset(y: slideIncomingOffset).combined(with: .opacity),
                                    removal: .offset(y: slideOutgoingOffset).combined(with: .opacity)
                                  )
                                  .animation(.easeInOut(duration: 0.3))
                        )
                }

                // 图片加载动画
                if !isImageLoaded && !isNavigating && activeTransitionSeed == nil {
                    LoadingOverlayView()
                        .frame(width: viewW, height: viewH)
                        .transition(.opacity.animation(.easeInOut(duration: 0.3)))
                }

                // 叠在固定底图上的轻暗角（不随滚动）
                ZStack {
                    VStack {
                        LinearGradient(
                            colors: [Color.black.opacity(0.48), Color.black.opacity(0.15), Color.clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 180)
                        Spacer()
                    }
                    VStack {
                        Spacer()
                        LinearGradient(
                            colors: [Color.clear, Color.black.opacity(0.22), Color.black.opacity(0.45)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: min(viewH * 0.35, 420))
                    }
                }
                .allowsHitTesting(false)

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        // 为固定主信息区留出首屏空间，避免卡片顶到标题下方
                        Color.clear
                            .frame(height: detailScrollTopInset(viewportHeight: viewH, heroHidden: isHeroContentHidden))

                        Color.clear
                            .frame(height: 1)
                            .padding(.horizontal, horizontalPadding)
                            .padding(.bottom, bottomSafeInset + 88)
                    }
                    .frame(maxWidth: .infinity, alignment: .top)
                    .background(
                        GeometryReader { proxy in
                            Color.clear
                                .preference(key: ScrollOffsetPreferenceKey.self, value: proxy.frame(in: .named("scroll")).minY)
                        }
                    )
                }
                .scrollClipDisabled()
                .safeAreaPadding(.bottom, bottomSafeInset)
                .background(Color.clear)
                .onPreferenceChange(ScrollOffsetPreferenceKey.self) { value in
                    scrollOffset = value
                }
                // 叠在滚动容器上但不铺满全屏，避免挡掉下方列表的滚动与点击
                .overlay(alignment: .top) {
                    fixedHeroChrome(
                        viewportWidth: viewW,
                        topBarTopInset: topBarTopInset
                    )
                }

                if showInfoBubble {
                    Color.black.opacity(0.001)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            // iOS 丝滑关闭：弹簧动画
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.85, blendDuration: 0)) {
                                showInfoBubble = false
                            }
                        }
                }

                DetailSheetWindowControls()
                    .zIndex(110)

                floatingBackButton
                    .padding(.top, max(topBarTopInset, DetailSheetTopBarLayout.actionRowTop))
                    .padding(.leading, DetailSheetTopBarLayout.actionRowLeading)
                    .zIndex(100)

                floatingInfoOverlay(
                    viewportWidth: viewW,
                    topBarTopInset: topBarTopInset
                )

                // 下一张弹窗 - 固定在右下角，不覆盖全屏
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        LiquidGlassNextItemToast(
                            nextItem: nextItemDataSource.nextItem,
                            onTap: {
                                navigateToNextWallpaper()
                            },
                            onScrollUp: {
                                navigateToNextWallpaper()
                            },
                            onScrollDown: {
                                navigateToPreviousWallpaper()
                            },
                            onPreload: { _ in
                                // 预加载下一张壁纸：本地有资源先暖本地文件，没有才走线上
                                preloadNextItemCoverLocallyFirst(
                                    nextItemDataSource.nextItem,
                                    namespace: prefetchNamespace
                                )
                            }
                        )
                        .padding(.trailing, 28)
                        .padding(.bottom, 28)
                    }
                }

            }
            .overlay(alignment: .bottom) {
                if showCopyLinkToast {
                    Text(copyToastMessage.isEmpty ? t("wallpaperDetail.linkCopied") : copyToastMessage)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(
                            Capsule()
                                .fill(.ultraThinMaterial)
                                .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 0.5))
                        )
                        .padding(.bottom, 48)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: showCopyLinkToast)
                } else if showScreenSaverToast || showDSHBackgroundToast {
                    Text(t(showScreenSaverToast ? "screensaver.applied" : "dshHarness.applied"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(
                            Capsule()
                                .fill(.ultraThinMaterial)
                                .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 0.5))
                        )
                        .padding(.bottom, 48)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: showDSHBackgroundToast || showScreenSaverToast)
                }
            }
        }
        .ignoresSafeArea()
        .glassAlert(t("error"), isPresented: $showError,
                    message: errorMessage,
                    actions: [
                        GlassAlertAction("OK", role: .cancel)
                    ])
        .glassAlert(t("delete"), isPresented: $showDeleteConfirm,
                    message: t("deleteConfirmMessage"),
                    actions: [
                        GlassAlertAction(t("delete"), role: .destructive) {
                            // 纯 local_* 扫描项没有下载记录，必须走本地删除；
                            // 导入的 local_import_* 也一并按路径兜底清理，避免删不掉 preview 残留。
                            _ = viewModel.deleteLocalWallpaper(wallpaper)
                            onClose()
                        },
                        GlassAlertAction(t("cancel"), role: .cancel)
                    ])
        .overlay {
            authorSheetOverlay
        }
        .sheet(isPresented: $showRenameSheet) {
            LibraryItemRenameSheet(
                itemID: wallpaper.id,
                currentLocalFilePath: currentLibraryLocalFilePath,
                initialName: wallpaperTitle,
                onSubmit: { newTitle, renameLocalFile in
                    let result = try await LibraryItemRenameService.shared.renameWallpaper(
                        wallpaperID: wallpaper.id,
                        newTitle: newTitle,
                        renameLocalFile: renameLocalFile
                    )
                    applyRenameResult(result)
                    showRenameSheet = false
                },
                onCancel: {
                    showRenameSheet = false
                }
            )
        }
        .navigationBarBackButtonHidden(true)
        .onAppear {
            AppLogger.info(.wallpaper, "详情页 onAppear",
                metadata: ["wallpaperId": wallpaper.id, "isLocal": isLocalFile])
            if usesCardTransition {
                // The card already covers the viewport; seed it synchronously before revealing chrome.
                isVisible = true
                onTransitionReady?()
            } else {
                withAnimation(.easeOut(duration: 0.12).delay(0.02)) {
                    isVisible = true
                }
            }
            setupNextItemDataSource()
            setupKeyboardMonitor()
            // 非本地壁纸：从详情 API 获取完整数据（含 uploader）
            if !isLocalFile {
                fetchDetailAndUpdateUploader()
            }
            loadUgoiraAnimationIfNeeded()
        }
        .onChange(of: wallpaper.id) { _, id in
            transitionSeed = nil
            onDisplayedWallpaperChange?(id)
            if !isLocalFile {
                fetchDetailAndUpdateUploader()
            }
            loadUgoiraAnimationIfNeeded()
        }
        .onChange(of: wallpaper.isPixivUgoira) { _, isUgoira in
            if isUgoira {
                loadUgoiraAnimationIfNeeded()
            }
        }
        .onChange(of: viewModel.wallpapers) { _, newWallpapers in
            // 本地上下文模式下不跟随线上列表变化
            guard contextWallpapers == nil else { return }
            // 当列表数据更新时，同步更新数据源
            nextItemDataSource.setItems(newWallpapers, currentIndex: currentWallpaperIndex)
            // 检查是否需要预加载
            triggerPreloadIfNeeded()
        }
        .onDisappear {
            isVisible = false
            portraitLoadTask?.cancel()
            portraitLoadTask = nil
            ugoiraLoadTask?.cancel()
            ugoiraLoadTask = nil
            ugoiraSequence = nil
            // 清理预加载任务
            preloadTask?.cancel()
            ForegroundPrefetchManager.shared.stop(namespace: prefetchNamespace)
            removeKeyboardMonitor()
        }
    }

    init(wallpaper: Wallpaper, viewModel: WallpaperViewModel, contextWallpapers: [Wallpaper]? = nil,
         onClose: @escaping () -> Void, onNavigateToWallpaper: ((Wallpaper) -> Void)? = nil,
         transitionImage: NSImage? = nil, onTransitionReady: (() -> Void)? = nil,
         onTransitionImageReady: ((String, NSImage) -> Void)? = nil,
         onDisplayedWallpaperChange: ((String) -> Void)? = nil) {
        self.initialWallpaper = wallpaper
        self.viewModel = viewModel
        self.contextWallpapers = contextWallpapers
        self.onClose = onClose
        self.onNavigateToWallpaper = onNavigateToWallpaper
        self.onTransitionReady = onTransitionReady
        self.onTransitionImageReady = onTransitionImageReady
        self.onDisplayedWallpaperChange = onDisplayedWallpaperChange
        self.usesCardTransition = transitionImage != nil
        _transitionSeed = State(initialValue: transitionImage)
        _resolvedWallpaper = State(initialValue: wallpaper)
    }

    private var activeTransitionSeed: NSImage? {
        wallpaper.id == initialWallpaper.id ? transitionSeed : nil
    }

    /// 当前导航使用的壁纸列表（本地上下文优先，否则使用线上列表）
    private var navigationItems: [Wallpaper] {
        contextWallpapers ?? viewModel.wallpapers
    }

    /// 主壁纸 URL（本地已下载静图优先；Ugoira 本地文件为 MP4，静图打底仍走网络封面）
    private var heroImageURL: URL? {
        if !wallpaper.isPixivUgoira,
           let localURL = viewModel.localFileURLIfAvailable(for: wallpaper) {
            return localURL
        }
        return wallpaper.fullImageURL ?? wallpaper.thumbURL
    }

    private var pixivRawIllustID: String? {
        guard isPixivWallpaper else { return nil }
        let raw = wallpaper.id.hasPrefix("pixiv_")
            ? String(wallpaper.id.dropFirst("pixiv_".count))
            : wallpaper.id
        return raw.isEmpty ? nil : raw
    }

    /// 已下载到动态壁纸库的 Pixiv Ugoira 本地 MP4 URL
    private var localUgoiraVideoURL: URL? {
        _ = viewModel.libraryContentRevision
        guard wallpaper.isPixivUgoira else { return nil }
        return viewModel.localFileURLIfAvailable(for: wallpaper)
    }

    private func loadUgoiraAnimationIfNeeded() {
        ugoiraLoadTask?.cancel()
        ugoiraLoadTask = nil

        guard wallpaper.isPixivUgoira, let rawID = pixivRawIllustID else {
            ugoiraSequence = nil
            return
        }

        // 已有本地合成 MP4 时直接播硬件解码视频，无需再下预览 ZIP
        if localUgoiraVideoURL != nil {
            ugoiraSequence = nil
            return
        }

        if ugoiraSequence?.illustID == rawID {
            return
        }
        ugoiraSequence = nil

        let expectedWallpaperID = wallpaper.id
        ugoiraLoadTask = Task {
            do {
                let sequence = try await PixivService.shared.loadUgoiraPreview(id: rawID)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard wallpaper.id == expectedWallpaperID else { return }
                    ugoiraSequence = sequence
                    isImageLoaded = true
                }
            } catch is CancellationError {
                return
            } catch {
                AppLogger.warn(.wallpaper, "Pixiv Ugoira 预览帧加载失败，保留静态首帧",
                    metadata: ["wallpaperID": expectedWallpaperID, "error": error.localizedDescription])
            }
        }
    }

    @ViewBuilder
    private func ugoiraAnimationOverlay(width: CGFloat, height: CGFloat, fillsBounds: Bool) -> some View {
        if let localVideoURL = localUgoiraVideoURL {
            PixivUgoiraLoopingVideoView(
                url: localVideoURL,
                fillsBounds: fillsBounds,
                isActive: isVisible
            )
            .frame(width: width, height: height)
            .clipped()
            .allowsHitTesting(false)
        } else if let sequence = ugoiraSequence, sequence.illustID == pixivRawIllustID {
            PixivUgoiraFramePlayerView(
                sequence: sequence,
                fillsBounds: fillsBounds,
                isActive: isVisible
            )
            .frame(width: width, height: height)
            .clipped()
            .allowsHitTesting(false)
        }
    }

    private var isPortraitWallpaper: Bool {
        guard wallpaper.dimensionX > 0, wallpaper.dimensionY > 0 else {
            return false
        }
        return wallpaper.dimensionY > wallpaper.dimensionX
    }

    /// 固定背景：横图裁剪铺满整屏，竖图完整缩放并做左右模糊延伸
    @ViewBuilder
    private func fixedWallpaperBackground(width: CGFloat, height viewH: CGFloat) -> some View {
        let imageItemID = wallpaper.id
        if isPortraitWallpaper {
            portraitWallpaperBackground(width: width, height: viewH)
        } else {
            // Match the click-time decoded cache entry for the liquid reveal. Display scale
            // belongs to this hosting window, including when it moves to a different display.
            let downsampleSize = usesCardTransition
                ? WallpaperTransitionImageLoader.targetPixelSize(viewportSize: CGSize(width: width, height: viewH), displayScale: displayScale)
                : CGSize(width: width * displayScale, height: viewH * displayScale)
            // 使用 Kingfisher 加载，有可靠的回调
            ZStack {
                KFImage(heroImageURL)
                    .setProcessor(DownsamplingImageProcessor(size: downsampleSize))
                    .scaleFactor(1)
                    .backgroundDecode()
                    // KF removes its placeholder as soon as loading finishes. A second fade would
                    // expose black after the morph's own image handoff, so this entry owns the fade.
                    .fade(duration: usesCardTransition && imageItemID == initialWallpaper.id ? 0 : 0.3)
                    .onSuccess { result in
                        guard wallpaper.id == imageItemID else { return }
                        isImageLoaded = true
                        onTransitionImageReady?(imageItemID, result.image)
                        transitionSeed = nil
                    }
                    .onFailure { _ in
                        guard wallpaper.id == imageItemID else { return }
                        isImageLoaded = true
                    }
                    .placeholder { _ in
                        if let seed = activeTransitionSeed {
                            Image(nsImage: seed)
                                .resizable()
                                .scaledToFill()
                                .frame(width: width, height: viewH)
                                .clipped()
                        } else {
                            Color.clear
                        }
                    }
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: viewH)
                    .clipped()

                if wallpaper.isPixivUgoira {
                    ugoiraAnimationOverlay(width: width, height: viewH, fillsBounds: true)
                }

                // 与 MediaDetailSheet 一致的轻量全屏对比渐层，保障纯透明玻璃 + 白字在亮色壁纸上也清晰
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.22),
                        Color.black.opacity(0.10),
                        Color.black.opacity(0.34)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .opacity(isHeroContentHidden ? 0 : 1)
                .allowsHitTesting(false)

                Rectangle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color.clear,
                                Color.black.opacity(0.12),
                                Color.black.opacity(0.34)
                            ],
                            center: .center,
                            startRadius: 120,
                            endRadius: max(width, viewH)
                        )
                    )
                    .opacity(isHeroContentHidden ? 0 : 1)
                    .allowsHitTesting(false)
            }
        }
    }

    private func portraitWallpaperBackground(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            Color.black

            if let image = sharedPortraitImage ?? activeTransitionSeed {
                // 左右延伸层：使用已加载的全分辨率图做横向拉伸和模糊
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: width, height: height)
                    .scaleEffect(x: 2.25, y: 1.14, anchor: .center)
                    .blur(radius: 84)
                    .saturation(1.12)
                    .brightness(-0.08)
                    .mask(portraitWallpaperSideMask)

                // 主图：降采样到屏幕分辨率（用已加载的同一张图，不再重复请求网络）
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFit()
                    .frame(width: width, height: height)
                    .shadow(color: Color.black.opacity(0.32), radius: 42, y: 18)
            }

            if wallpaper.isPixivUgoira {
                ugoiraAnimationOverlay(width: width, height: height, fillsBounds: false)
                    .shadow(color: Color.black.opacity(0.32), radius: 42, y: 18)
            }
            // 图片未加载时保持黑色背景（LoadingOverlay 覆盖期间不可见）

            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.42), location: 0.0),
                    .init(color: Color.clear, location: 0.20),
                    .init(color: Color.clear, location: 0.80),
                    .init(color: Color.black.opacity(0.42), location: 1.0)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .allowsHitTesting(false)

            LinearGradient(
                colors: [
                    Color.black.opacity(0.22),
                    Color.black.opacity(0.10),
                    Color.black.opacity(0.34)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .opacity(isHeroContentHidden ? 0 : 1)
            .allowsHitTesting(false)
        }
        .frame(width: width, height: height, alignment: .center)
        .clipped()
        // 壁纸变化时重新加载；利用 Kingfisher 缓存，多数情况秒读
        .onChange(of: wallpaper.id) { _, _ in
            loadPortraitImage(viewportSize: CGSize(width: width, height: height))
        }
        .onChange(of: heroImageURL) { _, _ in
            loadPortraitImage(viewportSize: CGSize(width: width, height: height), preserveExistingOnUpgrade: true)
        }
        .onAppear {
            loadPortraitImage(viewportSize: CGSize(width: width, height: height))
        }
    }

    /// 竖图专用：通过 Kingfisher 下载/缓存一次全分辨率图，供两个图层共用
    private func loadPortraitImage(viewportSize: CGSize, preserveExistingOnUpgrade: Bool = false) {
        guard let url = heroImageURL else {
            isImageLoaded = true
            return
        }
        let itemID = wallpaper.id
        if loadedPortraitItemID == itemID, loadedPortraitURL == url, sharedPortraitImage != nil {
            return
        }
        // 取消前一次加载任务，避免快速切换时旧结果覆盖新壁纸
        portraitLoadTask?.cancel()
        let keepExisting = preserveExistingOnUpgrade && loadedPortraitItemID == itemID && sharedPortraitImage != nil
        if !keepExisting {
            // 重置共享图片（触发黑色背景，LoadingOverlay 保持显示）
            sharedPortraitImage = nil
            loadedPortraitURL = nil
            isImageLoaded = activeTransitionSeed != nil
        }
        let downsampleSize = WallpaperTransitionImageLoader.targetPixelSize(viewportSize: viewportSize, displayScale: displayScale)

        portraitLoadTask = Task {
            do {
                let result = try await KingfisherManager.shared.retrieveImage(
                    with: url,
                    options: [
                        .processor(DownsamplingImageProcessor(size: downsampleSize)),
                        .scaleFactor(1),
                        .backgroundDecode
                    ]
                )
                try Task.checkCancellation()
                await MainActor.run {
                    guard !Task.isCancelled, wallpaper.id == itemID else { return }
                    sharedPortraitImage = result.image
                    loadedPortraitItemID = itemID
                    loadedPortraitURL = url
                    isImageLoaded = true
                    onTransitionImageReady?(itemID, result.image)
                    transitionSeed = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard !Task.isCancelled, wallpaper.id == itemID else { return }
                    isImageLoaded = true
                }
            }
        }
    }

    private var portraitWallpaperSideMask: some View {
        LinearGradient(
            stops: [
                .init(color: .white, location: 0.0),
                .init(color: .white, location: 0.22),
                .init(color: .clear, location: 0.38),
                .init(color: .clear, location: 0.62),
                .init(color: .white, location: 0.78),
                .init(color: .white, location: 1.0)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    /// 标题、分类、元数据、操作按钮：固定在视口内，不随内容滚动（overlay 仅包裹控件本身高度，不拦截下方手势）
    private func fixedHeroChrome(viewportWidth: CGFloat, topBarTopInset: CGFloat) -> some View {
        // 计算挤压进度：0 表示未滚动，1 表示达到最大挤压
        let squeezeProgress = min(max(-scrollOffset / squeezeThreshold, 0), 1)
        let scaleY = 1 - (squeezeProgress * 0.15) // 最大挤压到 85%
        let offsetY = -squeezeProgress * maxSqueezeOffset * 0.3
        let opacity = 1 - (squeezeProgress * 0.3)

        return VStack(spacing: 0) {
            // 预留给标题栏红绿灯 + 下方返回/工具行，避免标题区与顶栏控件重叠
            Spacer()
                .frame(height: max(topBarTopInset, DetailSheetTopBarLayout.heroContentTop))
            centerInfoSection
                .padding(.horizontal, max(28, min(96, viewportWidth * 0.08)))
        }
        .frame(maxWidth: viewportWidth)
        .scaleEffect(x: 1, y: scaleY, anchor: .center)
        .offset(y: offsetY)
        .opacity(opacity)
        .animation(.easeOut(duration: 0.15), value: scrollOffset)
    }

    /// ScrollView 顶部透明占位高度，使详情卡片从固定主信息区下方开始
    private func detailScrollTopInset(viewportHeight: CGFloat, heroHidden: Bool) -> CGFloat {
        if heroHidden {
            return max(viewportHeight * 0.32, 260)
        }
        return max(viewportHeight * 0.5, 400)
    }

    // MARK: - 顶部返回按钮（设置壁纸中禁用，下载时可返回）
    private var floatingBackButton: some View {
        Button {
            if isSettingWallpaper {
                    AppLogger.warn(.ui, "返回被阻止：设置壁纸进行中",
                    metadata: ["isSettingWallpaper": isSettingWallpaper])
                return
            }
            onClose()
        } label: {
            DetailSheetCircleIconLabel(
                systemName: "chevron.left",
                foreground: isSettingWallpaper ? .white.opacity(0.35) : .white.opacity(0.95),
                fontSize: 15,
                frameSide: 38
            )
            .detailGlassCircleChrome()
            .opacity(isSettingWallpaper ? 0.5 : 1)
        }
        .buttonStyle(.plain)
    }

    private func floatingInfoOverlay(viewportWidth: CGFloat, topBarTopInset: CGFloat) -> some View {
        let bubbleWidth = min(360, max(260, viewportWidth - 84))

        return VStack(alignment: .trailing, spacing: 14) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.85, blendDuration: 0)) {
                        showInfoBubble.toggle()
                    }
                } label: {
                    DetailSheetCircleIconLabel(
                        systemName: showInfoBubble ? "info.circle.fill" : "info.circle",
                        foreground: .white.opacity(0.95),
                        fontSize: 16,
                        frameSide: 40
                    )
                    .detailGlassCircleChrome()
                }
                .buttonStyle(.plain)
                .guideAnchor(.detailHeroInfo)

                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.85, blendDuration: 0)) {
                        isHeroContentHidden.toggle()
                    }
                } label: {
                    DetailSheetCircleIconLabel(
                        systemName: isHeroContentHidden ? "eye.slash" : "eye",
                        foreground: .white.opacity(0.95),
                        fontSize: 16,
                        frameSide: 40
                    )
                    .detailGlassCircleChrome()
                }
                .buttonStyle(.plain)

                if isAlreadyDownloaded {
                    Button {
                        showDeleteConfirm = true
                    } label: {
                        DetailSheetCircleIconLabel(
                            systemName: "trash",
                            foreground: Color(hex: "FF5A7D"),
                            fontSize: 16,
                            frameSide: 40
                        )
                        .detailGlassCircleChrome(tint: Color(hex: "FF5A7D").opacity(0.25))
                    }
                    .buttonStyle(.plain)
                }
            }

            if showInfoBubble {
                detailInfoBubble(width: bubbleWidth)
                    .transition(
                        .asymmetric(
                            insertion: .scale(scale: 0.88, anchor: .topTrailing).combined(with: .opacity),
                            removal: .scale(scale: 0.94, anchor: .topTrailing).combined(with: .opacity)
                        )
                    )
            }
        }
        // 与左侧返回按钮同一动作行基线（红绿灯单独在上方）
        .padding(.top, max(topBarTopInset, DetailSheetTopBarLayout.actionRowTop))
        .padding(.trailing, DetailSheetTopBarLayout.actionRowTrailing)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .zIndex(2)
    }

    // MARK: - 中央信息区（叠在全幅壁纸上，对齐设计稿居中排版）
    private var centerInfoSection: some View {
        VStack(spacing: 20) {
            if !isHeroContentHidden {
                Text(wallpaperTitle)
                    .font(.system(size: 56, weight: .bold, design: .serif))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.72)
                    .detailGlassTitleChrome()
                    .foregroundStyle(heroForeground)

                detailCategoryBadge

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        metadataCapsules
                    }
                    // ScrollView 内容默认 leading：把 HStack 撑到视口宽，
                    // 内容窄时 .center 才生效居中，宽时溢出仍可横滑。
                    .containerRelativeFrame(.horizontal)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .padding(.top, 8)
                .glassContainer(spacing: 10)

                // 按钮区域：带左右横线
                buttonRowWithDividers
            }

            Text(statusText)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
                .opacity(statusText.isEmpty ? 0 : 1)
        }
        .frame(maxWidth: 920)
        .frame(maxWidth: .infinity)
        .background {
            // 恒定的对比底：壁纸照常可见，玻璃控件始终有稳定的衬底。
            // 这里不随壁纸明暗变化，页面唯一随内容变化的是文字颜色。
            RadialGradient(
                colors: [
                    Color.black.opacity(0.08),
                    Color.black.opacity(0.02),
                    .clear
                ],
                center: .center,
                startRadius: 40,
                endRadius: 560
            )
            .frame(height: 430)
            .blur(radius: 18)
            .allowsHitTesting(false)
        }
    }

    // MARK: - 按钮行（带左右横线）
    private var buttonRowWithDividers: some View {
        HStack(spacing: 16) {
            // 左侧横线 + 收藏按钮 + 预览按钮
            HStack(spacing: 16) {
                dividerLine
                    .frame(width: 80)

                Button {
                    viewModel.toggleFavorite(wallpaper)
                } label: {
                    DetailSheetCircleIconLabel(
                        systemName: viewModel.isFavorite(wallpaper) ? "heart.fill" : "heart",
                        foreground: viewModel.isFavorite(wallpaper) ? Color(hex: "FF5A7D") : heroForeground
                    )
                    .detailGlassCircleChrome()
                }
                .buttonStyle(.plain)

                if isAlreadyDownloaded {
                    Button {
                        previewWallpaper()
                    } label: {
                        DetailSheetCircleIconLabel(
                            systemName: "arrow.up.backward.and.arrow.down.forward",
                            foreground: heroForeground
                        )
                            .detailGlassCircleChrome()
                    }
                    .buttonStyle(.plain)
                    .help(t("preview"))
                }

                if ModuleAvailability.isDeskStudioEnabled {
                    deskStudioEntryButton
                }
            }

            // 主按钮
            Button {
                setAsDesktopWallpaper()
            } label: {
                HStack(spacing: 10) {
                    if isSettingWallpaper {
                        CustomProgressView(tint: .white, trackerTag: "WallpaperDetailSheet.setWallpaper")
                            .scaleEffect(0.8)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.system(size: 13, weight: .medium))
                        Text(t("setWallpaper"))
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .foregroundStyle(heroForeground)
                .padding(.horizontal, 28)
                .frame(height: 46)
                .contentShape(Capsule())
                .detailPrimaryGlassButtonChrome()
            }
            .buttonStyle(.plain)
            .disabled(isSettingWallpaper)

            // 下载按钮 + 已下载时分享 + 右侧横线
            HStack(spacing: 16) {
                Button {
                    if !isAlreadyDownloaded {
                        downloadWallpaper()
                    }
                } label: {
                    DetailSheetCircleIconLabel(
                        systemName: isAlreadyDownloaded ? "checkmark" : "arrow.down",
                        foreground: heroForeground
                    )
                        .detailGlassCircleChrome()
                }
                .buttonStyle(.plain)
                .disabled(isDownloading || isAlreadyDownloaded)

                Button {
                    showMoreOptionsPopover = true
                } label: {
                    DetailSheetCircleIconLabel(systemName: "ellipsis", foreground: heroForeground)
                        .detailGlassCircleChrome()
                }
                .buttonStyle(.plain)
                .help(t("wallpaperDetail.moreOptions"))
                .background(
                    SharePickerAnchorReader { anchor in
                        sharePickerAnchorView = anchor
                    }
                )
                .popover(isPresented: $showMoreOptionsPopover, arrowEdge: .bottom) {
                    morePopoverMenuContent
                        .preferredColorScheme(.dark)
                        .environment(\.colorScheme, .dark)
                        .guideAnchor(.detailMorePopover)
                }

                dividerLine
                    .frame(width: 80)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
        .glassContainer(spacing: 16)
        .guideAnchor(.detailActionRow)
    }

    // MARK: - 桌搭工坊入口（壁纸详情 → 桌搭工坊）

    /// 详情页操作行的桌搭工坊入口：用当前在看的这张壁纸作为画作打开工坊。
    @ViewBuilder
    private var deskStudioEntryButton: some View {
        Button {
            openDeskStudioFromDetail()
        } label: {
            if isPreparingDeskStudio {
                ZStack {
                    ProgressView()
                        .controlSize(.small)
                        .tint(heroForeground)
                }
                .frame(width: 42, height: 42)
                .detailGlassCircleChrome()
            } else {
                DetailSheetCircleIconLabel(
                    systemName: "lamp.desk",
                    foreground: heroForeground,
                    fontSize: 18
                )
                .detailGlassCircleChrome()
            }
        }
        .buttonStyle(.plain)
        .disabled(isPreparingDeskStudio)
        .opacity(isPreparingDeskStudio ? 0.75 : 1)
        .help(t("desk.detail.entryHelp"))
        .accessibilityLabel(Text(t("desk.detail.entry")))
    }

    /// 点击入口：读取当前壁纸静图 → 落盘（已下载/本地直接引用）→ 打开桌搭工坊。
    /// 已下载/本地图直接复用本地文件；未下载的网络壁纸下载原图到工坊缓存目录，不手动写 WallpaperLibrary。
    private func openDeskStudioFromDetail() {
        guard !isPreparingDeskStudio, !isSettingWallpaper else { return }
        let target = wallpaper
        let title = deskStudioArtworkTitle(for: target)
        isPreparingDeskStudio = true
        Task { @MainActor in
            defer { isPreparingDeskStudio = false }
            do {
                // 动图/视频没有可作桌垫印花的静态原图：不自动转码，直接提示并保持原状。
                if target.isPixivUgoira || isVideoWallpaper(target) {
                    NSSound.beep()
                    errorMessage = t("desk.detail.unsupportedDynamic")
                    showError = true
                    return
                }
                let url = try await deskStudioImageFileURL(for: target)
                DeskStudioWindowController.shared.show(withDetailArtwork: url, title: title)
            } catch {
                errorMessage = "\(t("desk.detail.loadFailed"))：\(error.localizedDescription)"
                showError = true
                AppLogger.error(.wallpaper, "从详情页打开桌搭工坊失败", metadata: ["id": target.id, "error": error.localizedDescription])
            }
        }
    }

    private func isVideoWallpaper(_ item: Wallpaper) -> Bool {
        let ext = item.fileExtension.lowercased()
        return ["mp4", "mov", "m4v", "webm", "mkv"].contains(ext) || item.category.lowercased() == "video"
    }

    private func deskStudioArtworkTitle(for item: Wallpaper) -> String {
        if let display = item.displayTitle, !display.isEmpty { return display }
        let tag = item.tags?.first(where: { !$0.name.isEmpty && $0.name.lowercased() != "wallpaper" })?.name ?? ""
        if !tag.isEmpty { return tag }
        return item.uploader?.username ?? "Wallpaper \(item.id.uppercased())"
    }

    /// 为桌搭工坊取得本地静图文件：
    /// 1) 本地壁纸（file URL 存在）直接返回原文件；
    /// 2) 已下载壁纸返回资料库本地文件；
    /// 3) 未下载的网络壁纸下载原图数据并写入工坊缓存目录（artworks/），不写用户资料库。
    private func deskStudioImageFileURL(for item: Wallpaper) async throws -> URL {
        if item.id.hasPrefix("local_"), let url = item.fullImageURL, url.isFileURL, FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        if let local = viewModel.localFileURLIfAvailable(for: item), FileManager.default.fileExists(atPath: local.path) {
            return local
        }
        let data = try await viewModel.downloadWallpaperData(item)
        let ext = WallpaperViewModel.detectedImageFileExtension(for: data) ?? item.fileExtension
        return try DeskStudioStore.shared.storeDetailArtworkData(data, fileExtension: ext)
    }

    // MARK: - 液态玻璃更多菜单
    @ViewBuilder
    private var morePopoverMenuContent: some View {
        VStack(spacing: 0) {
            if isAlreadyDownloaded {
                Button {
                    // 不关闭菜单，保持锚点有效
                    viewModel.shareDownloadedWallpaperIfAvailable(wallpaper, anchorView: sharePickerAnchorView)
                } label: {
                    HStack {
                        Image(systemName: "square.and.arrow.up")
                        Text(t("shareLocalFile"))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .background(
                    Rectangle()
                        .fill(Color.white.opacity(0.15))
                        .frame(height: 1),
                    alignment: .bottom
                )
            }

            Button {
                showMoreOptionsPopover = false
                setAsScreenSaver()
            } label: {
                HStack {
                    Image(systemName: "display")
                    Text(t("screensaver.setWallpaper"))
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .buttonStyle(.plain)
            .disabled(isSettingWallpaper || isDownloading)

            Button {
                showMoreOptionsPopover = false
                copyWallpaperImageToPasteboard()
            } label: {
                HStack {
                    Image(systemName: "photo.on.rectangle")
                    Text(t("wallpaperDetail.copyImage"))
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .buttonStyle(.plain)
            .background(
                Rectangle()
                    .fill(Color.white.opacity(0.15))
                    .frame(height: 1),
                alignment: .bottom
            )

            Button {
                guard let link = copyableSourceLinkString else {
                    NSSound.beep()
                    return
                }
                showMoreOptionsPopover = false
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link, forType: .string)
                copyToastMessage = t("wallpaperDetail.linkCopied")
                showCopyLinkToast = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    showCopyLinkToast = false
                }
            } label: {
                HStack {
                    Image(systemName: "link")
                    Text(t("wallpaperDetail.copyLink"))
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .opacity(hasCopyableSourceLink ? 1 : 0.4)
            }
            .buttonStyle(.plain)
            .disabled(!hasCopyableSourceLink)

            if canRenameInLibrary {
                Button {
                    showMoreOptionsPopover = false
                    showRenameSheet = true
                } label: {
                    HStack {
                        Image(systemName: "pencil")
                        Text(t("library.rename.action"))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .background(
                    Rectangle()
                        .fill(Color.white.opacity(0.15))
                        .frame(height: 1),
                    alignment: .top
                )
            }
        }
        .frame(width: 192)
    }

    /// 可复制的来源页链接：优先 shortUrl（Wallhaven），否则用 url（各源详情页）。
    private var copyableSourceLinkString: String? {
        let candidates = [wallpaper.shortUrl, wallpaper.url]
        for raw in candidates {
            guard let raw else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  !url.isFileURL else { continue }
            return trimmed
        }
        return nil
    }

    private var hasCopyableSourceLink: Bool {
        copyableSourceLinkString != nil
    }

    /// 复制壁纸图片本体到剪贴板：本地/已下载文件直取，未下载则下载原图到临时目录
    private func copyWallpaperImageToPasteboard() {
        Task { @MainActor in
            do {
                let imageURL = try await getWallpaperImageURL()
                guard let image = NSImage(contentsOf: imageURL) else {
                    NSSound.beep()
                    AppLogger.error(.wallpaper, "复制图片失败：无法读取文件",
                                    metadata: ["path": imageURL.path])
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([image])
                copyToastMessage = t("wallpaperDetail.imageCopied")
                showCopyLinkToast = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    showCopyLinkToast = false
                }
                print("[WallpaperDetailSheet] ✅ 已复制壁纸图片到剪贴板: \(imageURL.lastPathComponent)")
            } catch {
                NSSound.beep()
                AppLogger.error(.wallpaper, "复制图片失败",
                                metadata: ["error": error.localizedDescription])
            }
        }
    }

    // 横线分隔符
    private var dividerLine: some View {
        Rectangle()
            .fill(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.0),
                        Color.white.opacity(0.25),
                        Color.white.opacity(0.0)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .frame(height: 1)
    }

    private func detailInfoBubble(width: CGFloat) -> some View {
        DetailGlassPopoverCard(width: width, maxHeight: 460, variant: .dark) {
            VStack(alignment: .leading, spacing: 8) {
                Text(wallpaperTitle)
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.96))
                    .lineLimit(2)

                Text("\(wallpaper.categoryDisplayName) · \(wallpaper.purityDisplayName)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .tracking(0.6)
            }

            if !tagNames.isEmpty {
                FlowLayout(spacing: 8) {
                    ForEach(tagNames.prefix(8), id: \.self) { tag in
                        Text(tag)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .detailGlassCapsuleChrome(level: .prominent)
                    }
                }
                .glassContainer(spacing: 10)
            }

            infoSection(title: t("info")) {
                compactFact(label: "ID", value: wallpaper.id.uppercased())
                if canOpenAuthorSheet {
                    Button {
                        openAuthorSheet()
                    } label: {
                        compactFact(label: t("author"), value: uploaderLabel, isInteractive: true)
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                    }
                } else {
                    compactFact(label: t("author"), value: uploaderLabel)
                }
                compactFact(label: t("category"), value: wallpaper.categoryDisplayName)
                compactFact(label: t("source"), value: sourceLabel)
                compactFact(label: t("created"), value: createdDateLabel)
            }

            dividerLine.opacity(0.7)

            infoSection(title: t("specs")) {
                compactFact(label: t("resolution"), value: wallpaper.resolution)
                compactFact(label: t("ratio"), value: wallpaper.ratio)
                compactFact(label: t("fileType"), value: fileTypeLabel)
                compactFact(label: t("purity"), value: purityLabel)
                compactFact(label: t("views"), value: "\(wallpaper.views)")
                compactFact(label: t("favorites"), value: "\(wallpaper.favorites)")

                if let downloads = wallpaper.downloads {
                    compactFact(label: t("downloads"), value: "\(downloads)")
                }

                if let fileSize = wallpaper.fileSize {
                    compactFact(label: t("size"), value: formatFileSize(fileSize))
                }
            }

            dividerLine.opacity(0.7)

            VStack(alignment: .leading, spacing: 12) {
                sectionTitle(t("wallpaperColors"))

                HStack(spacing: 8) {
                    ForEach(displayColors, id: \.self) { hex in
                        VStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color(hex: hex))
                                .frame(height: 36)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(Color.white.opacity(0.15), lineWidth: 1)
                                )

                            Text("#\(hex)")
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func infoSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle(title)
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white.opacity(0.56))
            .tracking(2)
    }

    // 紧凑的信息项
    private func compactFact(label: String, value: String, isInteractive: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.45))
                .frame(width: 70, alignment: .leading)

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if isInteractive {
                    detailDisclosureIndicator
                }
            }

            Spacer(minLength: 0)
        }
    }

    // MARK: - 分享卡片（左深右透：底图 + 横向渐变，右侧露出壁纸）
    private var shareCard: some View {
        let corner: CGFloat = 28

        return ZStack(alignment: .leading) {
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height

                ZStack {
                    AsyncImage(url: heroImageURL) { phase in
                        switch phase {
                        case .empty:
                            Rectangle().fill(Color.white.opacity(0.08))
                        case .success(let image):
                            image
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: w * 1.08, height: h)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                                .clipped()
                        case .failure:
                            Rectangle().fill(Color.white.opacity(0.08))
                        @unknown default:
                            Rectangle().fill(Color.white.opacity(0.08))
                        }
                    }
                    .frame(width: w, height: h)

                    LinearGradient(
                        colors: [
                            Color.black.opacity(0.92),
                            Color.black.opacity(0.72),
                            Color.black.opacity(0.35),
                            Color.black.opacity(0.08),
                            Color.clear
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                }
                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            }
            .frame(maxWidth: .infinity, minHeight: 260)

            VStack(alignment: .leading, spacing: 12) {
                Text(t("wallpaperContent"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.65))
                    .tracking(2)

                Text(t("shareWithEveryone"))
                    .font(.system(size: 26, weight: .bold, design: .serif))
                    .foregroundStyle(.white)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)

                Text(t("generateShareable"))
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.white.opacity(0.82))
                    .lineSpacing(3)
                    .frame(maxWidth: 400, alignment: .leading)

                Text(t("shareLinkDescription"))
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineSpacing(3)
                    .frame(maxWidth: 400, alignment: .leading)

                Button {
                    shareWallpaper()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 13, weight: .medium))
                        Text(t("sendToFriends"))
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(height: 38)
                    .detailGlassCapsuleChrome(level: .prominent)
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
            }
            .padding(28)
            .frame(maxWidth: 520, alignment: .leading)
        }
        .overlay(
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.35), radius: 28, y: 16)
    }



    private var metadataItems: [(label: String, value: String)] {
        var items: [(String, String)] = []

        // 仅在存在上传者信息时显示作者
        if wallpaper.uploader != nil {
            items.append((t("author"), uploaderLabel))
        }

        if let fileSize = wallpaper.fileSize {
            items.append((t("size"), formatFileSize(fileSize)))
        }

        items.append((t("resolution"), wallpaper.resolution))
        items.append((t("likes"), "\(wallpaper.favorites)"))
        return items
    }

    private var wallpaperTitle: String {
        if let displayTitle = wallpaper.displayTitle, !displayTitle.isEmpty {
            return displayTitle
        }
        let meaningfulTag = wallpaper.tags?.first(where: { !$0.name.isEmpty && $0.name.lowercased() != "wallpaper" })?.name
        return meaningfulTag ?? "Wallpaper \(wallpaper.id.uppercased())"
    }

    private var sourceLabel: String {
        if
            let source = wallpaper.source,
            let url = URL(string: source),
            let host = url.host
        {
            return host.replacingOccurrences(of: "www.", with: "")
        }

        if let source = wallpaper.source, !source.isEmpty {
            return source
        }

        return "wallhaven"
    }

    private var uploaderLabel: String {
        if let username = wallpaper.uploader?.username, !username.isEmpty {
            return username
        }
        return sourceLabel
    }

    private var isPixivWallpaper: Bool {
        wallpaper.source?.caseInsensitiveCompare("pixiv") == .orderedSame
            || wallpaper.id.hasPrefix("pixiv_")
    }

    private var authorIdentifier: String? {
        if isPixivWallpaper {
            return wallpaper.pixivAuthorID
        }
        return wallpaper.uploader?.username
    }

    private var canOpenAuthorSheet: Bool {
        wallpaper.uploader != nil && authorIdentifier != nil
    }

    private var tagNames: [String] {
        let tags = wallpaper.tags?
            .map(\.name)
            .filter { !$0.isEmpty } ?? []
        return Array(Set(tags.prefix(8))).sorted()
    }

    private var displayColors: [String] {
        let palette = Array(wallpaper.colors.prefix(4))
        return palette.isEmpty ? ["5C6470", "3B4048", "A88C74", "D4C2A8"] : palette
    }

    private var createdDateLabel: String {
        guard let createdAt = wallpaper.createdAt, !createdAt.isEmpty else {
            return t("unknown")
        }
        return createdAt.replacingOccurrences(of: "T", with: " ")
    }

    private var purityLabel: String {
        wallpaper.purityDetailLabel
    }

    private var fileTypeLabel: String {
        if wallpaper.isPixivUgoira {
            return localUgoiraVideoURL != nil ? "MP4" : "UGOIRA"
        }
        guard let fileType = wallpaper.fileType, !fileType.isEmpty else {
            return "JPEG"
        }
        return fileType.replacingOccurrences(of: "image/", with: "").uppercased()
    }

    private var statusText: String {
        if isSettingWallpaper {
            return t("settingWallpaper")
        }
        if isDownloading {
            return t("downloadingWallpaper")
        }
        if isAlreadyDownloaded {
            return t("savedToDownloads")
        }
        return ""
    }

    private func formatFileSize(_ bytes: Int) -> String {
        let mb = Double(bytes) / 1024 / 1024
        return String(format: "%.0f mb", mb)
    }

    private var detailCategoryBadge: some View {
        Text("\(wallpaper.categoryDisplayName) · \(wallpaper.purityDisplayName)")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(heroForeground.opacity(0.85))
            .tracking(2)
            .padding(.horizontal, 16)
            .frame(height: 34)
            .detailGlassCapsuleChrome(level: .prominent)
    }

    // MARK: - 元数据胶囊（参考图风格：细长边框）
    private func DetailMetaCapsule(label: String, value: String, isLast: Bool = false, isInteractive: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(heroSecondaryForeground)
            Text(value)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(heroForeground.opacity(0.9))
            if isInteractive {
                detailDisclosureIndicator
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 32)
        .detailGlassCapsuleChrome(level: .prominent)
        .padding(.trailing, isLast ? 0 : 8)
    }

    private var metadataCapsules: some View {
        ForEach(Array(metadataItems.enumerated()), id: \.offset) { index, item in
            authorAwareCapsule(label: item.label, value: item.value, isLast: index == metadataItems.count - 1)
        }
    }

    /// 统一的胶囊渲染：如果是作者且可点击则包装为 Button
    @ViewBuilder
    private func authorAwareCapsule(label: String, value: String, isLast: Bool) -> some View {
        if label == t("author"), canOpenAuthorSheet {
            Button {
                openAuthorSheet()
            } label: {
                DetailMetaCapsule(
                    label: label,
                    value: value,
                    isLast: isLast,
                    isInteractive: true
                )
            }
            .buttonStyle(.plain)
            // uploader 由详情接口异步补齐；开播后才挂载也能补报
            //（GuideAnchorModifier 播放期间沿用原宿主/回退主窗口，不再冻结）。
            .guideAnchor(.detailAuthorLink)
            .onHover { hovering in
                if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
        } else {
            DetailMetaCapsule(
                label: label,
                value: value,
                isLast: isLast
            )
        }
    }

    private var detailDisclosureIndicator: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(heroForeground.opacity(0.32))
    }

    private func preservedCustomTitle(for wallpaperID: String, existing: Wallpaper) -> String? {
        if let custom = existing.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        if let downloadCustom = WallpaperLibraryService.shared.downloadRecord(for: wallpaperID)?
            .wallpaper.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !downloadCustom.isEmpty {
            return downloadCustom
        }
        if let favoriteCustom = WallpaperLibraryService.shared.favoriteRecord(for: wallpaperID)?
            .wallpaper.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !favoriteCustom.isEmpty {
            return favoriteCustom
        }
        return nil
    }

    @MainActor
    private func applyRenameResult(_ result: LibraryItemRenameResult) {
        guard resolvedWallpaper.id == result.itemID else { return }
        var updated = resolvedWallpaper.applyingCustomTitle(result.newTitle)
        if result.localFileRenamed,
           let oldPath = result.oldLocalFilePath,
           let newPath = result.newLocalFilePath {
            if let rewrittenPath = WorkshopPathIdentity.replacingFileURLPrefix(updated.path, from: oldPath, to: newPath) {
                updated.path = rewrittenPath
            }
            if let rewrittenURL = WorkshopPathIdentity.replacingFileURLPrefix(updated.url, from: oldPath, to: newPath) {
                updated.url = rewrittenURL
            }
            updated.thumbs = Wallpaper.Thumbs(
                large: WorkshopPathIdentity.replacingFileURLPrefix(updated.thumbs.large, from: oldPath, to: newPath) ?? updated.thumbs.large,
                original: WorkshopPathIdentity.replacingFileURLPrefix(updated.thumbs.original, from: oldPath, to: newPath) ?? updated.thumbs.original,
                small: WorkshopPathIdentity.replacingFileURLPrefix(updated.thumbs.small, from: oldPath, to: newPath) ?? updated.thumbs.small
            )
            FileExistenceCache.shared.markExisting(atPath: newPath)
            if loadedPortraitURL?.path == oldPath {
                loadedPortraitURL = URL(fileURLWithPath: newPath)
            }
        }
        resolvedWallpaper = updated
    }

    // MARK: - 壁纸详情 API 获取（补充 uploader 数据）

    /// 调用 Wallhaven 详情 API 获取完整数据（含 uploader），更新当前壁纸
    private func fetchDetailAndUpdateUploader() {
        if isPixivWallpaper {
            let needsAuthor = wallpaper.uploader == nil || wallpaper.pixivAuthorID == nil
            let needsHigherRes = !PixivService.isConfirmedOriginalURL(wallpaper.thumbs.original)
                || PixivService.isLowResThumbnailURL(wallpaper.path)
            guard needsAuthor || needsHigherRes else { return }

            let currentID = wallpaper.id
            let rawID = currentID.hasPrefix("pixiv_")
                ? String(currentID.dropFirst("pixiv_".count))
                : currentID
            guard !rawID.isEmpty else { return }
            let knownURLs = [wallpaper.thumbs.original, wallpaper.path, wallpaper.thumbs.large]
                .filter { !$0.isEmpty }
            let currentPath = wallpaper.path

            Task {
                if needsAuthor {
                    do {
                        let detail = try await PixivService.shared.illustDetail(id: rawID)
                        let needsPages = detail.urls.original.map { !PixivService.isConfirmedOriginalURL($0) } ?? true
                        let pages: [PixivMangaPageEntry]? = needsPages
                            ? (try? await PixivService.shared.mangaPages(id: rawID))
                            : nil
                        let fetched = detail.toWallpaper(resolvedPages: pages)
                        await MainActor.run {
                            guard resolvedWallpaper.id == currentID else { return }
                            let mergedUploader = resolvedWallpaper.uploader ?? fetched.uploader
                            let savedCustomTitle = preservedCustomTitle(for: currentID, existing: resolvedWallpaper)
                            resolvedWallpaper = Wallpaper(
                                id: fetched.id,
                                title: savedCustomTitle ?? fetched.title ?? resolvedWallpaper.title,
                                url: fetched.url,
                                shortUrl: fetched.shortUrl,
                                views: fetched.views,
                                favorites: fetched.favorites,
                                downloads: fetched.downloads,
                                source: fetched.source,
                                purity: fetched.purity,
                                category: fetched.category,
                                dimensionX: fetched.dimensionX > 0 ? fetched.dimensionX : resolvedWallpaper.dimensionX,
                                dimensionY: fetched.dimensionY > 0 ? fetched.dimensionY : resolvedWallpaper.dimensionY,
                                resolution: fetched.dimensionX > 0 ? fetched.resolution : resolvedWallpaper.resolution,
                                ratio: fetched.dimensionX > 0 ? fetched.ratio : resolvedWallpaper.ratio,
                                fileSize: fetched.fileSize,
                                fileType: fetched.fileType,
                                createdAt: fetched.createdAt ?? resolvedWallpaper.createdAt,
                                colors: resolvedWallpaper.colors.isEmpty ? fetched.colors : resolvedWallpaper.colors,
                                path: fetched.path.isEmpty ? resolvedWallpaper.path : fetched.path,
                                thumbs: Wallpaper.Thumbs(
                                    large: fetched.thumbs.large.isEmpty ? resolvedWallpaper.thumbs.large : fetched.thumbs.large,
                                    original: fetched.thumbs.original.isEmpty ? resolvedWallpaper.thumbs.original : fetched.thumbs.original,
                                    small: fetched.thumbs.small.isEmpty ? resolvedWallpaper.thumbs.small : fetched.thumbs.small
                                ),
                                tags: fetched.tags ?? resolvedWallpaper.tags,
                                uploader: mergedUploader,
                                pixivAuthorID: fetched.pixivAuthorID ?? resolvedWallpaper.pixivAuthorID,
                                pixivIllustType: fetched.pixivIllustType ?? resolvedWallpaper.pixivIllustType,
                                customTitle: savedCustomTitle
                            )
                        }
                        return
                    } catch {
                        AppLogger.warn(.wallpaper, "获取 Pixiv 作品详情失败，尝试升级高清预览",
                            metadata: ["wallpaperID": currentID, "error": error.localizedDescription])
                    }
                }

                // 榜单/搜索项自带 uploader，但 path 是 c/480x960 或 c/250x250 缩略图；
                // 优先走 /pages 轻量接口补齐真实原图/高清链接，失败时退回 master1200 推导。
                let resolved = await PixivService.shared.resolveImageURLs(id: rawID, knownURLs: knownURLs)
                let bestOriginal = resolved.original
                let bestRegular = resolved.regular ?? PixivService.masterPreviewURL(from: currentPath)
                let bestPath = bestOriginal ?? bestRegular
                guard let bestPath, !bestPath.isEmpty else { return }

                await MainActor.run {
                    guard resolvedWallpaper.id == currentID else { return }
                    let current = resolvedWallpaper
                    let nextOriginal = bestOriginal ?? current.thumbs.original
                    let nextLarge = bestRegular ?? current.thumbs.large
                    guard bestPath != current.path || nextOriginal != current.thumbs.original else { return }

                    let inferredFileType: String? = {
                        switch ((bestOriginal ?? bestPath) as NSString).pathExtension.lowercased() {
                        case "png": return "image/png"
                        case "webp": return "image/webp"
                        case "gif": return "image/gif"
                        case "jpg", "jpeg": return "image/jpeg"
                        default: return current.fileType
                        }
                    }()

                    let savedCustomTitle = preservedCustomTitle(for: currentID, existing: current)
                    resolvedWallpaper = Wallpaper(
                        id: current.id,
                        title: savedCustomTitle ?? current.title,
                        url: current.url,
                        shortUrl: current.shortUrl,
                        views: current.views,
                        favorites: current.favorites,
                        downloads: current.downloads,
                        source: current.source,
                        purity: current.purity,
                        category: current.category,
                        dimensionX: current.dimensionX,
                        dimensionY: current.dimensionY,
                        resolution: current.resolution,
                        ratio: current.ratio,
                        fileSize: current.fileSize,
                        fileType: inferredFileType,
                        createdAt: current.createdAt,
                        colors: current.colors,
                        path: bestPath,
                        thumbs: Wallpaper.Thumbs(
                            large: nextLarge,
                            original: nextOriginal,
                            small: current.thumbs.small
                        ),
                        tags: current.tags,
                        uploader: current.uploader,
                        pixivAuthorID: current.pixivAuthorID,
                        pixivIllustType: current.pixivIllustType,
                        customTitle: savedCustomTitle
                    )
                }
            }
            return
        }

        // 已有 uploader 则跳过
        if wallpaper.uploader != nil { return }
        let wallpaperID = wallpaper.id
        Task {
            do {
                let detail = try await viewModel.fetchWallpaperDetail(byID: wallpaperID)
                await MainActor.run {
                    guard resolvedWallpaper.id == wallpaperID else { return }
                    // 只替换 uploader 字段（其他字段保持搜索结果的即可）
                    if detail.uploader != nil {
                        let updated = resolvedWallpaper
                        let savedCustomTitle = preservedCustomTitle(for: wallpaperID, existing: updated)
                        // 通过重新创建 Wallpaper 来更新 uploader（保持其他字段不变）
                        let newWallpaper = Wallpaper(
                            id: updated.id,
                            title: savedCustomTitle ?? updated.title,
                            url: updated.url,
                            shortUrl: updated.shortUrl,
                            views: updated.views,
                            favorites: updated.favorites,
                            downloads: updated.downloads,
                            source: updated.source,
                            purity: updated.purity,
                            category: updated.category,
                            dimensionX: updated.dimensionX,
                            dimensionY: updated.dimensionY,
                            resolution: updated.resolution,
                            ratio: updated.ratio,
                            fileSize: updated.fileSize,
                            fileType: updated.fileType,
                            createdAt: updated.createdAt,
                            colors: updated.colors,
                            path: updated.path,
                            thumbs: updated.thumbs,
                            tags: updated.tags,
                            uploader: detail.uploader,
                            pixivAuthorID: updated.pixivAuthorID,
                            pixivIllustType: updated.pixivIllustType,
                            customTitle: savedCustomTitle
                        )
                        resolvedWallpaper = newWallpaper
                        AppLogger.info(.wallpaper, "详情 API 返回 uploader",
                            metadata: ["username": detail.uploader?.username ?? "nil"])
                    }
                }
            } catch {
                AppLogger.warn(.wallpaper, "获取壁纸详情失败（不影响浏览）",
                    metadata: ["wallpaperID": wallpaperID, "error": error.localizedDescription])
            }
        }
    }

    // MARK: - 操作方法
    private func downloadWallpaper() {
        let downloadingWallpaper = wallpaper
        let wallpaperID = downloadingWallpaper.id

        // 本地文件无需下载
        if isLocalFile {
            AppLogger.debug(.download, "跳过下载：本地文件", metadata: ["id": wallpaperID])
            return
        }

        AppLogger.info(.download, "开始下载壁纸",
            metadata: ["id": wallpaperID, "分辨率": downloadingWallpaper.resolution, "大小": downloadingWallpaper.fileSize.map { "\($0)B" } ?? "未知"])
        downloadActivity.start(itemID: wallpaperID)
        errorMessage = ""
        let start = Date()
        Task { @MainActor in
            defer { downloadActivity.finish(itemID: wallpaperID) }

            do {
                try await viewModel.downloadWallpaper(downloadingWallpaper)
                AppLogger.info(.download, "下载成功",
                    metadata: ["id": wallpaperID, "耗时(s)": String(format: "%.2f", Date().timeIntervalSince(start))])
            } catch {
                errorMessage = "\(t("error")): \(error.localizedDescription)"
                showError = true
                AppLogger.error(.download, "下载失败",
                    metadata: ["id": wallpaperID, "error": error.localizedDescription,
                     "耗时(s)": String(format: "%.2f", Date().timeIntervalSince(start))])
                print("Download error: \(error)")
            }
        }
    }

    private func setAsScreenSaver() {
        guard !isSettingWallpaper, !isDownloading else { return }
        let selected = wallpaper
        isSettingWallpaper = true
        Task { @MainActor in
            defer { isSettingWallpaper = false }
            do {
                let url = try await viewModel.localWallpaperFileURLForApplication(selected)
                let title = selected.displayTitle ?? url.deletingPathExtension().lastPathComponent
                try await ScreenSaverService.shared.setWallpaper(itemID: selected.id, title: title, localURL: url)
                guard wallpaper.id == selected.id else { return }
                showScreenSaverToast = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2.2))
                    showScreenSaverToast = false
                }
            } catch {
                guard wallpaper.id == selected.id else { return }
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }

    private func setAsDesktopWallpaper() {
        // 检测多显示器
        let screens = NSScreen.screens
        // DeepSeek Harness 在线时单屏也要弹选择器，否则「推送到 Harness」对单屏用户不可达
        let dshAvailable = DSHHarnessBridge.shared.availability.isAvailable
        if screens.count > 1 || dshAvailable {
            // 多显示器环境下显示选择弹窗
            // selectedScreen == nil 表示"所有显示器"，非 nil 表示特定显示器
            DisplaySelectorManager.shared.showSelector(
                title: t("setWallpaper"),
                message: screens.count > 1 ? t("multiDisplayDetected") : t("setWallpaper.chooseTarget"),
                onSelectDSH: { [self] in applyToDeepSeekHarness() }
            ) { [self] selectedScreen in
                isSettingWallpaper = true
                errorMessage = ""
                Task { @MainActor in
                    let targetScreenIDs = Set(
                        (selectedScreen.map { [$0] } ?? NSScreen.screens)
                            .map(\.wallpaperScreenIdentifier)
                    )
                    do {
                        await WallpaperSchedulerService.shared.beginManualWallpaperApply()
                        let imageURL = try await getWallpaperImageURLForSetting()
                        // selectedScreen == nil → 所有显示器；非 nil → 仅指定显示器
                        // viewModel 内部会按需停止对应屏幕的动态壁纸
                        try await viewModel.setWallpaper(from: imageURL, option: .desktop, for: selectedScreen)
                        WallpaperSchedulerService.shared.notifyManualWallpaperChange(screenID: selectedScreen?.wallpaperScreenIdentifier)
                        isSettingWallpaper = false
                    } catch {
                        WallpaperSchedulerService.shared.completeManualWallpaperApply(
                            success: false,
                            screenIDs: targetScreenIDs
                        )
                        errorMessage = "\(t("error")): \(error.localizedDescription)"
                        showError = true
                        print("Set wallpaper error: \(error)")
                        isSettingWallpaper = false
                    }
                }
            }
        } else {
            // 单显示器环境下直接设置
            isSettingWallpaper = true
            errorMessage = ""
            Task { @MainActor in
                let targetScreenIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
                do {
                    await WallpaperSchedulerService.shared.beginManualWallpaperApply()
                    let imageURL = try await getWallpaperImageURLForSetting()
                    // viewModel 内部会按需停止动态壁纸
                    try await viewModel.setWallpaper(from: imageURL, option: .desktop)
                    WallpaperSchedulerService.shared.notifyManualWallpaperChange(
                        screenID: NSScreen.screens.first?.wallpaperScreenIdentifier
                    )
                } catch {
                    WallpaperSchedulerService.shared.completeManualWallpaperApply(
                        success: false,
                        screenIDs: targetScreenIDs
                    )
                    errorMessage = "\(t("error")): \(error.localizedDescription)"
                    showError = true
                    print("Set wallpaper error: \(error)")
                }
                isSettingWallpaper = false
            }
        }
    }

    /// 推送到 DeepSeek Harness 作为界面背景（不动桌面壁纸）。
    private func applyToDeepSeekHarness() {
        isSettingWallpaper = true
        errorMessage = ""
        Task { @MainActor in
            do {
                let imageURL = try await getWallpaperImageURLForSetting()
                let media = DSHMediaResolver.media(for: imageURL) ?? .image(imageURL)
                try await DSHHarnessBridge.shared.setBackground(media: media)
                showDSHBackgroundToast = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                    showDSHBackgroundToast = false
                }
            } catch {
                errorMessage = "\(t("error")): \(error.localizedDescription)"
                showError = true
                AppLogger.error(.wallpaper, "推送到 DeepSeek Harness 失败",
                                metadata: ["error": error.localizedDescription])
            }
            isSettingWallpaper = false
        }
    }

    /// 设为壁纸必须使用资料库中的本地文件；预览流程仍使用下方的临时文件路径。
    private func getWallpaperImageURLForSetting() async throws -> URL {
        try await viewModel.localWallpaperFileURLForApplication(wallpaper)
    }

    /// 获取壁纸图片 URL（本地/已下载文件直接返回，未下载的网络壁纸才下载到临时目录）
    private func getWallpaperImageURL() async throws -> URL {
        // 本地壁纸：直接使用本地文件路径
        if wallpaper.id.hasPrefix("local_"),
           let localURL = wallpaper.fullImageURL,
           localURL.isFileURL,
           FileManager.default.fileExists(atPath: localURL.path) {
            print("[WallpaperDetailSheet] Using local wallpaper file: \(localURL.path)")
            return localURL
        }

        // 已下载的网络壁纸：直接使用本地已下载的文件，避免重复联网下载
        if let downloadedURL = viewModel.localFileURLIfAvailable(for: wallpaper) {
            print("[WallpaperDetailSheet] Using downloaded wallpaper file: \(downloadedURL.path)")
            return downloadedURL
        }

        // 未下载的 Pixiv Ugoira：合成临时 MP4 供预览窗循环播放
        if wallpaper.isPixivUgoira, let rawID = pixivRawIllustID {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("pixiv_ugoira_preview_\(rawID).mp4")
            if FileManager.default.fileExists(atPath: tempURL.path),
               PixivUgoiraPacker.isValidMP4File(at: tempURL) {
                return tempURL
            }
            let result = try await PixivService.shared.downloadUgoiraMP4(id: rawID, outputURL: tempURL)
            return result.fileURL
        }

        // 未下载的网络壁纸：下载到临时目录
        let imageData = try await viewModel.downloadWallpaperData(wallpaper)
        let ext = WallpaperViewModel.detectedImageFileExtension(for: imageData) ?? wallpaper.fileExtension
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(wallpaper.id).\(ext)")
        try imageData.write(to: tempURL)
        return tempURL
    }

    private func shareWallpaper() {
        viewModel.shareWallpaper(wallpaper)
    }

    private func previewWallpaper() {
        Task {
            do {
                let url = try await getWallpaperImageURL()
                await MainActor.run {
                    PreviewWindowManager.shared.openPreview(
                        url: url,
                        aspectRatio: wallpaper.aspectRatioValue
                    )
                }
            } catch {
                errorMessage = "\(t("error")): \(error.localizedDescription)"
                showError = true
            }
        }
    }

    // MARK: - 下一张弹窗相关方法

    private func setupNextItemDataSource() {
        let items = navigationItems
        // 找到当前壁纸在列表中的索引
        if let index = items.firstIndex(where: { $0.id == wallpaper.id }) {
            currentWallpaperIndex = index
        }

        // 设置数据源
        nextItemDataSource.setItems(items, currentIndex: currentWallpaperIndex)

        // 初始预加载检查（仅线上模式）
        if contextWallpapers == nil {
            triggerPreloadIfNeeded()
        }
    }

    /// 当浏览到倒数第3张时触发预加载（仅线上模式）
    private func triggerPreloadIfNeeded() {
        guard contextWallpapers == nil else { return }
        let threshold = 3 // 倒数第3张时开始预加载
        let remainingItems = viewModel.wallpapers.count - (currentWallpaperIndex + 1)

        // 如果剩余项目少于阈值，且有更多页面，则触发预加载
        if remainingItems < threshold && viewModel.hasMorePages && !viewModel.isLoading && !isLoadingMore {
            preloadTask?.cancel()
            preloadTask = Task {
                print("[WallpaperDetailSheet] 触发预加载，当前索引: \(currentWallpaperIndex), 总数: \(viewModel.wallpapers.count)")
                await viewModel.loadMore()
                // 加载完成后更新数据源
                await MainActor.run {
                    nextItemDataSource.setItems(viewModel.wallpapers, currentIndex: currentWallpaperIndex)
                }
            }
        }
    }

    private func navigateToNextWallpaper() {
        guard !isNavigating else { return }
        let items = navigationItems
        let nextIndex = currentWallpaperIndex + 1

        // 情况1：下一张已经在当前列表中
        if nextIndex < items.count {
            prepareSlideTransition(direction: .down)
            navigateToIndex(nextIndex)
            // 导航后检查是否需要预加载（仅线上模式）
            if contextWallpapers == nil {
                triggerPreloadIfNeeded()
            }
            return
        }

        // 情况2：到达列表末尾，但有更多页面可加载（仅线上模式）
        if contextWallpapers == nil, viewModel.hasMorePages && !viewModel.isLoading && !isLoadingMore {
            Task {
                isLoadingMore = true
                defer { isLoadingMore = false }

                print("[WallpaperDetailSheet] 加载更多壁纸...")
                await viewModel.loadMore()

                // 加载完成后，尝试导航到下一张
                if nextIndex < viewModel.wallpapers.count {
                    await MainActor.run {
                        self.prepareSlideTransition(direction: .down)
                        self.navigateToIndex(nextIndex)
                    }
                }
            }
            return
        }

        // 情况3：没有更多数据了，循环到第一张
        if !items.isEmpty && nextIndex >= items.count {
            prepareSlideTransition(direction: .down)
            navigateToIndex(0)
        }
    }

    private func navigateToPreviousWallpaper() {
        guard !isNavigating else { return }
        let items = navigationItems
        let prevIndex = currentWallpaperIndex - 1

        // 情况1：上一张在列表中
        if prevIndex >= 0 {
            prepareSlideTransition(direction: .up)
            navigateToIndex(prevIndex)
            return
        }

        // 情况2：已经是第一张，循环到最后一张
        if !items.isEmpty {
            prepareSlideTransition(direction: .up)
            navigateToIndex(items.count - 1)
        }
    }

    private func navigateToIndex(_ index: Int) {
        let items = navigationItems
        guard index >= 0, index < items.count else { return }

        currentWallpaperIndex = index
        nextItemDataSource.moveToIndex(index)
        reloadWallpaper(items[index])
    }

    private func reloadWallpaper(_ newWallpaper: Wallpaper) {
        // iOS 丝滑切换：交叉淡入淡出 + 微位移
        withAnimation(.spring(response: 0.38, dampingFraction: 0.82, blendDuration: 0)) {
            // 更新当前壁纸
            resolvedWallpaper = newWallpaper

            // 重置状态来触发重新加载
            isImageLoaded = false
            showInfoBubble = false
        }
    }

    // MARK: - 键盘快捷键

    private func setupKeyboardMonitor() {
        removeKeyboardMonitor()
        keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [self] event in
            guard NSApp.isActive, let window = event.window, window.isKeyWindow else { return event }
            guard self.isVisible else { return event }
            if self.showRenameSheet { return event }
            switch event.keyCode {
            case 49: // 空格键：显示/隐藏信息区域
                withAnimation(.spring(response: 0.32, dampingFraction: 0.85, blendDuration: 0)) {
                    self.isHeroContentHidden.toggle()
                }
                return nil
            case 126: // 上方向键：上一张
                guard !self.isNavigating else { return nil }
                self.navigateToPreviousWallpaper()
                return nil
            case 125: // 下方向键：下一张
                guard !self.isNavigating else { return nil }
                self.navigateToNextWallpaper()
                return nil
            case 53: // ESC：优先关闭当前弹窗，再关闭预览，最后返回详情栈
                if CropAdjustOverlayController.shared.isAdjusting { return event }
                // 详情页自身的 glassAlert 呈现中：放行 Esc 交给弹窗（原生 alert 的 cancel role /
                // 自绘卡片的 .cancelAction 快捷键）自己关闭，否则这里会直接 onClose() 把详情页一并关掉
                if self.showError || self.showDeleteConfirm { return event }
                if DisplaySelectorManager.shared.isShowingSelector {
                    // 显示器选择弹窗盖在详情页上，Esc 先关它，不能直接退出详情页
                    DisplaySelectorManager.shared.handleCancel()
                } else if self.showAuthorSheet {
                    self.dismissAuthorSheet()
                } else if PreviewWindowManager.shared.isPresented {
                    PreviewWindowManager.shared.closePreview()
                } else {
                    self.onClose()
                }
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyboardMonitor() {
        if let monitor = keyboardMonitor {
            NSEvent.removeMonitor(monitor)
            keyboardMonitor = nil
        }
    }

    // MARK: - 滑动动画

    private func prepareSlideTransition(direction: SlideDirection) {
        isNavigating = true
        let distance: CGFloat = 600
        switch direction {
        case .up:
            // 上一张：新图从上方滑入，当前图向下滑出
            slideIncomingOffset = -distance
            slideOutgoingOffset = distance
        case .down:
            // 下一张：新图从下方滑入，当前图向上滑出
            slideIncomingOffset = distance
            slideOutgoingOffset = -distance
        }
        // 动画结束后重置，避免影响后续普通切换
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            self.isNavigating = false
            self.slideIncomingOffset = 0
            self.slideOutgoingOffset = 0
        }
    }

    // MARK: - 作者壁纸弹窗

    @ViewBuilder
    private var authorSheetOverlay: some View {
        if showAuthorSheet, let uploader = cachedAuthorUploader {
            AuthorWallpaperSheet(
                uploader: uploader,
                sourceName: authorSource?.caseInsensitiveCompare("pixiv") == .orderedSame ? "Pixiv" : "wallhaven",
                contentTitle: t("authorWallpapers"),
                wallpapers: authorWallpapers,
                isLoading: isLoadingAuthorWallpapers,
                hasMore: hasMoreAuthorWallpapers,
                activeWallpaperID: wallpaper.id,
                onSelectWallpaper: { selectedWallpaper in
                    navigateToAuthorWallpaper(selectedWallpaper)
                },
                onDismiss: {
                    dismissAuthorSheet()
                },
                onLoadMore: {
                    self.loadMoreAuthorWallpapers()
                },
                onDownloadLoaded: { wallpapers in
                    downloadLoadedByAuthor(authorName: uploader.username, wallpapers: wallpapers)
                },
                onDownloadAll: { wallpapers in
                    downloadAllByAuthor(authorName: uploader.username, wallpapers: wallpapers)
                },
                isDownloadingAll: $isDownloadingAllAuthor
            )
            .transition(.identity)
            .zIndex(100)
        }
    }

    /// 打开作者壁纸弹窗，开始加载该作者的壁纸列表
    private func openAuthorSheet() {
        guard let uploader = wallpaper.uploader,
              let identifier = authorIdentifier else { return }
        // 面板已打开且同一作者时，不重复加载
        if showAuthorSheet && identifier == authorLoadedIdentifier { return }
        let isPixivAuthor = isPixivWallpaper
        showAuthorSheet = true
        authorLoadedIdentifier = identifier
        authorSource = wallpaper.source
        cachedAuthorUploader = uploader
        authorWallpapers = []
        authorWallpapersPage = 1
        hasMoreAuthorWallpapers = true
        isLoadingAuthorWallpapers = true

        Task {
            do {
                let page: WallpaperViewModel.AuthorPageResult
                if isPixivAuthor {
                    page = try await viewModel.fetchPixivWallpapersByAuthor(
                        userID: identifier,
                        page: 1,
                        limit: 24
                    )
                } else {
                    page = try await viewModel.fetchWallpapersByAuthor(
                        username: uploader.username,
                        page: 1,
                        limit: 24
                    )
                }
                await MainActor.run {
                    authorWallpapers = page.items
                    hasMoreAuthorWallpapers = page.hasMore
                    isLoadingAuthorWallpapers = false
                }
            } catch {
                AppLogger.error(.wallpaper, "加载作者壁纸失败",
                    metadata: ["author": identifier, "source": isPixivAuthor ? "pixiv" : "wallhaven", "error": error.localizedDescription])
                await MainActor.run {
                    isLoadingAuthorWallpapers = false
                }
            }
        }
    }

    private func dismissAuthorSheet() {
        showAuthorSheet = false
        authorWallpapers = []
        authorWallpapersPage = 1
        hasMoreAuthorWallpapers = true
        isLoadingAuthorWallpapers = false
        authorLoadedIdentifier = nil
        authorSource = nil
        cachedAuthorUploader = nil
    }

    /// 仅下载作者列表当前已经加载的壁纸。
    private func downloadLoadedByAuthor(authorName: String, wallpapers: [Wallpaper]) {
        downloadAuthorWallpapers(authorName: authorName, wallpapers: wallpapers, downloadAllPages: false)
    }

    /// 批量下载作者全部壁纸，并自动翻页直到没有更多内容。
    /// 同作者多次批量下载会复用同一文件夹，避免拆成多个同名目录。
    private func downloadAllByAuthor(authorName: String, wallpapers: [Wallpaper]) {
        downloadAuthorWallpapers(authorName: authorName, wallpapers: wallpapers, downloadAllPages: true)
    }

    private func downloadAuthorWallpapers(
        authorName: String,
        wallpapers: [Wallpaper],
        downloadAllPages: Bool
    ) {
        let folderStore = LibraryFolderStore.shared
        let libraryService = WallpaperLibraryService.shared
        var identityKeys = Set(wallpapers.flatMap { LibraryFolderStore.wallpaperAuthorIdentityKeys($0) })
        if let identifier = authorLoadedIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !identifier.isEmpty {
            if authorSource?.caseInsensitiveCompare("pixiv") == .orderedSame {
                identityKeys.insert("pixiv:\(identifier)")
            } else {
                identityKeys.insert("name:\(identifier.lowercased())")
            }
        }
        let trimmedAuthorName = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAuthorName.isEmpty {
            identityKeys.insert("name:\(trimmedAuthorName.lowercased())")
        }

        // 列表接口常缺 uploader / pixivAuthorID；写入下载记录前补齐，便于后续按作者身份复用文件夹
        let authorUploader = cachedAuthorUploader
            ?? wallpapers.first(where: { $0.uploader != nil })?.uploader
            ?? Wallpaper.Uploader(
                username: authorName,
                group: authorSource?.caseInsensitiveCompare("pixiv") == .orderedSame ? "pixiv" : "wallhaven",
                avatar: Wallpaper.Avatar(px200: "", px128: "", px32: "", px20: "")
            )
        let pixivAuthorID: String? = {
            if authorSource?.caseInsensitiveCompare("pixiv") == .orderedSame {
                return authorLoadedIdentifier
            }
            return wallpapers.first(where: { $0.pixivAuthorID != nil })?.pixivAuthorID
        }()
        let isPixivAuthor = authorSource?.caseInsensitiveCompare("pixiv") == .orderedSame
        let pixivUserID = authorLoadedIdentifier
        let wallhavenUsername = authorUploader.username
        let stampedWallpapers = wallpapers.map {
            $0.stampingAuthor(uploader: authorUploader, pixivAuthorID: pixivAuthorID)
        }

        Task { @MainActor in
            defer {
                isDownloadingAllAuthor = false
                isLoadingAuthorWallpapers = false
            }

            let folder = folderStore.findOrCreateAuthorDownloadFolder(
                name: authorName,
                contentType: .wallpaper,
                identityKeys: identityKeys
            )

            let folderID = folder.id
            var successCount = 0
            var failureCount = 0
            var processedIDs = Set<String>()
            var batch = stampedWallpapers
            var nextPage = authorWallpapersPage + 1
            var shouldLoadNextPage = downloadAllPages && hasMoreAuthorWallpapers
            var paginationError: Error?

            // 每次只提交当前批次；当前批次结束后才继续请求下一页，避免把作者的
            // 全量作品一次性堆进持久化下载队列。
            while true {
                let freshBatch = batch.filter { processedIDs.insert($0.id).inserted }
                // 用户可能已经手动加载了多页；仍按 API 页大小切成小批次，
                // 保持“当前批次完成后再继续”的节奏。
                for start in stride(from: 0, to: freshBatch.count, by: 24) {
                    let end = min(start + 24, freshBatch.count)
                    let result = await downloadWallpaperBatch(
                        Array(freshBatch[start..<end]),
                        authorName: authorName,
                        folderID: folderID,
                        folderStore: folderStore,
                        libraryService: libraryService
                    )
                    successCount += result.success
                    failureCount += result.failure
                }

                guard shouldLoadNextPage else { break }

                isLoadingAuthorWallpapers = true
                do {
                    let page: WallpaperViewModel.AuthorPageResult
                    if isPixivAuthor {
                        page = try await viewModel.fetchPixivWallpapersByAuthor(
                            userID: pixivUserID ?? "",
                            page: nextPage,
                            limit: 24
                        )
                    } else {
                        page = try await viewModel.fetchWallpapersByAuthor(
                            username: wallhavenUsername,
                            page: nextPage,
                            limit: 24
                        )
                    }

                    let existingIDs = Set(authorWallpapers.map(\.id))
                    let fresh = page.items.filter {
                        !existingIDs.contains($0.id) && !processedIDs.contains($0.id)
                    }
                    authorWallpapers.append(contentsOf: fresh)
                    authorWallpapersPage = nextPage
                    hasMoreAuthorWallpapers = page.hasMore && !fresh.isEmpty
                    batch = fresh.map {
                        $0.stampingAuthor(uploader: authorUploader, pixivAuthorID: pixivAuthorID)
                    }
                    shouldLoadNextPage = hasMoreAuthorWallpapers
                    nextPage += 1
                } catch {
                    paginationError = error
                    AppLogger.error(.wallpaper, "作者壁纸批量下载分页失败",
                        metadata: [
                            "author": authorName,
                            "page": nextPage,
                            "error": error.localizedDescription
                        ])
                    break
                }
            }

            if let paginationError {
                errorMessage = paginationError.localizedDescription
                showError = true
            } else if failureCount > 0 {
                if successCount == 0 {
                    errorMessage = String(format: t("downloadAllByAuthor.allFailed"), failureCount)
                } else {
                    errorMessage = String(format: t("downloadAllByAuthor.partialFailed"), successCount, failureCount)
                }
                showError = true
            }
        }
    }

    /// 下载一个作者列表批次。下载队列内部仍限制实际并发数，但这里只等待本批完成。
    private func downloadWallpaperBatch(
        _ wallpapers: [Wallpaper],
        authorName: String,
        folderID: String,
        folderStore: LibraryFolderStore,
        libraryService: WallpaperLibraryService
    ) async -> (success: Int, failure: Int) {
        var pendingWallpapers: [Wallpaper] = []
        for wallpaper in wallpapers {
            if libraryService.isDownloaded(wallpaper) {
                folderStore.moveWallpaperToFolder(
                    wallpaperID: wallpaper.id,
                    folderID: folderID,
                    scope: .downloads
                )
            } else {
                pendingWallpapers.append(wallpaper)
            }
        }

        guard !pendingWallpapers.isEmpty else { return (0, 0) }

        let vm = viewModel
        var successCount = 0
        var failureCount = 0
        await withTaskGroup(of: (String, Bool).self) { group in
            for wallpaper in pendingWallpapers {
                group.addTask {
                    do {
                        try await vm.downloadWallpaper(wallpaper, folderID: folderID)
                        return (wallpaper.id, true)
                    } catch {
                        AppLogger.error(.download, "作者壁纸批量下载失败",
                            metadata: [
                                "wallpaperID": wallpaper.id,
                                "author": authorName,
                                "error": error.localizedDescription
                            ])
                        return (wallpaper.id, false)
                    }
                }
            }
            for await (_, ok) in group {
                if ok {
                    successCount += 1
                } else {
                    failureCount += 1
                }
            }
        }

        // 文件检测可能比下载记录刷新稍晚，再做一次归夹兜底。
        for wallpaper in pendingWallpapers {
            let hasRecord = libraryService.downloadRecords.contains {
                $0.wallpaper.id == wallpaper.id && $0.isActive
            }
            guard libraryService.isDownloaded(wallpaper) || hasRecord else { continue }
            folderStore.moveWallpaperToFolder(
                wallpaperID: wallpaper.id,
                folderID: folderID,
                scope: .downloads
            )
        }
        return (successCount, failureCount)
    }

    /// 加载更多作者壁纸（分页），防止重复触发
    private func loadMoreAuthorWallpapers() {
        guard let uploader = cachedAuthorUploader,
              let identifier = authorLoadedIdentifier,
              !isLoadingAuthorWallpapers,
              hasMoreAuthorWallpapers else { return }
        isLoadingAuthorWallpapers = true
        let nextPage = authorWallpapersPage + 1
        let isPixivAuthor = authorSource?.caseInsensitiveCompare("pixiv") == .orderedSame

        Task {
            do {
                let page: WallpaperViewModel.AuthorPageResult
                if isPixivAuthor {
                    page = try await viewModel.fetchPixivWallpapersByAuthor(
                        userID: identifier,
                        page: nextPage,
                        limit: 24
                    )
                } else {
                    page = try await viewModel.fetchWallpapersByAuthor(
                        username: uploader.username,
                        page: nextPage,
                        limit: 24
                    )
                }
                await MainActor.run {
                    // 去重追加，避免跨页重复项
                    let existingIDs = Set(authorWallpapers.map(\.id))
                    let fresh = page.items.filter { !existingIDs.contains($0.id) }
                    authorWallpapers.append(contentsOf: fresh)
                    authorWallpapersPage = nextPage
                    // 无新增时停止，避免重复页 + sentinel 重建形成死循环
                    hasMoreAuthorWallpapers = page.hasMore && !fresh.isEmpty
                    isLoadingAuthorWallpapers = false
                }
            } catch {
                AppLogger.error(.wallpaper, "加载更多作者壁纸失败",
                    metadata: ["author": identifier, "source": isPixivAuthor ? "pixiv" : "wallhaven", "page": nextPage, "error": error.localizedDescription])
                await MainActor.run {
                    isLoadingAuthorWallpapers = false
                }
            }
        }
    }

    /// 从作者壁纸面板切换到新的壁纸详情（不关闭面板，原地替换数据，不做 NavigationStack 跳转）
    private func navigateToAuthorWallpaper(_ wallpaper: Wallpaper) {
        // 使用淡入淡出过渡（而非滑动），不关闭作者面板
        isAuthorPanelFade = true
        isNavigating = true

        // 直接替换当前壁纸数据，不走 navigateToIndex（避免更新 currentWallpaperIndex 触发副作用）
        reloadWallpaper(wallpaper)
        // 重新获取 uploader 数据（新壁纸来自搜索列表，不含 uploader）
        fetchDetailAndUpdateUploader()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            self.isNavigating = false
            self.isAuthorPanelFade = false
        }
    }
}

// MARK: - 详情页加载动画
private struct LoadingOverlayView: View {
    @State private var isAnimating = false
    @State private var rotationAngle: Double = 0

    var body: some View {
        ZStack {
            Color(hex: "0A0A0C")
                .ignoresSafeArea()

            VStack(spacing: 24) {
                // 加载指示器
                ZStack {
                    // 外圈
                    Circle()
                        .stroke(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.1),
                                    Color.white.opacity(0.3),
                                    Color.white.opacity(0.1)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 3
                        )
                        .frame(width: 48, height: 48)

                    // 旋转的弧线
                    Circle()
                        .trim(from: 0, to: 0.7)
                        .stroke(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.8),
                                    Color.white.opacity(0.4),
                                    Color.clear
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            style: StrokeStyle(lineWidth: 3, lineCap: .round)
                        )
                        .frame(width: 48, height: 48)
                        .rotationEffect(.degrees(rotationAngle))
                }
                .onAppear {
                    RepeatForeverAnimationTracker.shared.enter("WDS-Spinner")
                    withAnimation(.linear(duration: 1).repeatForever(autoreverses: false)) {
                        rotationAngle = 360
                    }
                }
                .onDisappear {
                    RepeatForeverAnimationTracker.shared.exit("WDS-Spinner")
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        rotationAngle = 0
                    }
                }

                // 加载文本
                Text(t("loading"))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .ignoresSafeArea()
    }
}

// MARK: - Pixiv Ugoira 详情页原生播放器（零 SwiftUI 逐帧重绘）

/// 按每帧真实 `delayMs` 定时切换 `layer.contents` 的轻量帧序列播放器。
private struct PixivUgoiraFramePlayerView: NSViewRepresentable {
    let sequence: PixivUgoiraPreviewSequence
    let fillsBounds: Bool
    let isActive: Bool

    func makeNSView(context: Context) -> UgoiraFrameHostView {
        let view = UgoiraFrameHostView()
        view.update(sequence: sequence, fillsBounds: fillsBounds, isActive: isActive)
        return view
    }

    func updateNSView(_ nsView: UgoiraFrameHostView, context: Context) {
        nsView.update(sequence: sequence, fillsBounds: fillsBounds, isActive: isActive)
    }

    static func dismantleNSView(_ nsView: UgoiraFrameHostView, coordinator: ()) {
        nsView.stop()
    }

    final class UgoiraFrameHostView: NSView {
        private var currentIllustID: String?
        private var frames: [PixivUgoiraPreviewFrame] = []
        private var frameIndex: Int = 0
        private var timer: DispatchSourceTimer?
        private var isActive = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = true
            layer?.backgroundColor = NSColor.clear.cgColor
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                pauseTimer()
            } else if isActive {
                scheduleNextFrame()
            }
        }

        deinit {
            timer?.cancel()
            timer = nil
        }

        func update(sequence: PixivUgoiraPreviewSequence, fillsBounds: Bool, isActive: Bool) {
            layer?.contentsGravity = fillsBounds ? .resizeAspectFill : .resizeAspect
            let changed = currentIllustID != sequence.illustID || frames.count != sequence.frames.count
            self.isActive = isActive
            if changed {
                pauseTimer()
                currentIllustID = sequence.illustID
                frames = sequence.frames
                frameIndex = 0
                renderCurrentFrame()
            }
            if isActive && window != nil {
                if timer == nil {
                    scheduleNextFrame()
                }
            } else {
                pauseTimer()
            }
        }

        func stop() {
            isActive = false
            pauseTimer()
            frames = []
            currentIllustID = nil
            layer?.contents = nil
        }

        private func pauseTimer() {
            timer?.cancel()
            timer = nil
        }

        private func renderCurrentFrame() {
            guard frames.indices.contains(frameIndex) else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contents = frames[frameIndex].image
            CATransaction.commit()
        }

        private func scheduleNextFrame() {
            pauseTimer()
            guard isActive, window != nil, frames.count > 1 else { return }
            let delayMs = frames.indices.contains(frameIndex) ? frames[frameIndex].delayMs : 60
            let source = DispatchSource.makeTimerSource(queue: .main)
            source.schedule(deadline: .now() + .milliseconds(delayMs))
            source.setEventHandler { [weak self] in
                guard let self, self.isActive, self.window != nil, !self.frames.isEmpty else { return }
                self.frameIndex = (self.frameIndex + 1) % self.frames.count
                self.renderCurrentFrame()
                self.scheduleNextFrame()
            }
            timer = source
            source.resume()
        }
    }
}

/// 本地已下载 Ugoira MP4 的硬件解码静音循环播放器。
private struct PixivUgoiraLoopingVideoView: NSViewRepresentable {
    let url: URL
    let fillsBounds: Bool
    let isActive: Bool

    func makeNSView(context: Context) -> UgoiraVideoHostView {
        let view = UgoiraVideoHostView()
        view.update(url: url, fillsBounds: fillsBounds, isActive: isActive)
        return view
    }

    func updateNSView(_ nsView: UgoiraVideoHostView, context: Context) {
        nsView.update(url: url, fillsBounds: fillsBounds, isActive: isActive)
    }

    static func dismantleNSView(_ nsView: UgoiraVideoHostView, coordinator: ()) {
        nsView.tearDown()
    }

    final class UgoiraVideoHostView: NSView {
        private var currentURL: URL?
        private var queuePlayer: AVQueuePlayer?
        private var looper: AVPlayerLooper?
        private let playerLayer = AVPlayerLayer()
        private var isActive = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = true
            layer?.backgroundColor = NSColor.clear.cgColor
            playerLayer.masksToBounds = true
            layer?.addSublayer(playerLayer)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                queuePlayer?.pause()
            } else if isActive {
                queuePlayer?.play()
            }
        }

        deinit {
            queuePlayer?.pause()
            looper?.disableLooping()
            // `dismantleNSView` 已在 MainActor 清理 `playerLayer.player = nil`；
            // `AVPlayerLayer` 非 Sendable，Swift 6 下不能在 nonisolated deinit 中访问，
            // 随视图销毁自动释放。
        }

        func update(url: URL, fillsBounds: Bool, isActive: Bool) {
            playerLayer.videoGravity = fillsBounds ? .resizeAspectFill : .resizeAspect
            self.isActive = isActive
            if currentURL != url {
                tearDown()
                currentURL = url
                let item = AVPlayerItem(url: url)
                let player = AVQueuePlayer(playerItem: item)
                player.isMuted = true
                player.actionAtItemEnd = .none
                player.preventsDisplaySleepDuringVideoPlayback = false
                let looper = AVPlayerLooper(player: player, templateItem: item)
                self.queuePlayer = player
                self.looper = looper
                playerLayer.player = player
            }
            if isActive && window != nil {
                queuePlayer?.play()
            } else {
                queuePlayer?.pause()
            }
        }

        func tearDown() {
            queuePlayer?.pause()
            looper?.disableLooping()
            looper = nil
            queuePlayer?.removeAllItems()
            queuePlayer = nil
            playerLayer.player = nil
            currentURL = nil
        }
    }
}
