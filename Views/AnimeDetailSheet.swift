import SwiftUI
import AppKit
import Kingfisher

// MARK: - 动漫详情页 - 与 MediaDetailSheet 风格一致
// 液态玻璃材质，沉浸式全屏设计，支持横屏背景

struct AnimeDetailSheet: View {
    // 使用 AnimeSearchResult 作为数据源
    let anime: AnimeSearchResult
    @Binding var isPresented: Bool
    let onTransitionReady: (() -> Void)?
    let onTransitionImageReady: ((String, NSImage) -> Void)?
    let onDisplayedItemChange: ((String) -> Void)?
    let onTransitionLayoutChange: ((Bool) -> Void)?
    private let usesCardTransition: Bool

    // The transition image intentionally seeds this destination once. Route identity remains
    // anime.id; later decoded images replace the seed without delaying destination readiness.
    init(anime: AnimeSearchResult, isPresented: Binding<Bool>,
         transitionImage: NSImage? = nil, onTransitionReady: (() -> Void)? = nil,
         onTransitionImageReady: ((String, NSImage) -> Void)? = nil,
         onDisplayedItemChange: ((String) -> Void)? = nil,
         onTransitionLayoutChange: ((Bool) -> Void)? = nil) {
        self.anime = anime
        self._isPresented = isPresented
        self.onTransitionReady = onTransitionReady
        self.onTransitionImageReady = onTransitionImageReady
        self.onDisplayedItemChange = onDisplayedItemChange
        self.onTransitionLayoutChange = onTransitionLayoutChange
        self.usesCardTransition = transitionImage != nil
        self._transitionSeed = State(initialValue: transitionImage)
        self._sharedPortraitImage = State(initialValue: transitionImage)
        self._isImageLoaded = State(initialValue: transitionImage != nil)
        self._viewModel = StateObject(wrappedValue: AnimeDetailViewModel(anime: anime))
    }

    init(anime: AnimeSearchResult, selectedAnime: Binding<AnimeSearchResult?>,
         transitionImage: NSImage? = nil, onTransitionReady: (() -> Void)? = nil,
         onTransitionImageReady: ((String, NSImage) -> Void)? = nil,
         onDisplayedItemChange: ((String) -> Void)? = nil,
         onTransitionLayoutChange: ((Bool) -> Void)? = nil) {
        self.init(
            anime: anime,
            isPresented: Binding(
                get: { selectedAnime.wrappedValue != nil },
                set: { if !$0 { selectedAnime.wrappedValue = nil } }
            ),
            transitionImage: transitionImage, onTransitionReady: onTransitionReady,
            onTransitionImageReady: onTransitionImageReady, onDisplayedItemChange: onDisplayedItemChange,
            onTransitionLayoutChange: onTransitionLayoutChange
        )
    }

    @StateObject private var viewModel: AnimeDetailViewModel
    @State private var isVisible = false
    @State private var isImageLoaded = false
    @State private var scrollOffset: CGFloat = 0
    @State private var showInfoBubble = false
    @State private var isHeroContentHidden = false
    @State private var backdropAverageLuminance: Double?
    @State private var coverAverageLuminance: Double?
    @State private var transitionSeed: NSImage?
    @State private var landscapeImage: NSImage?
    @State private var backdropLookupTask: Task<Void, Never>?
    @Environment(\.displayScale) private var displayScale

    // MARK: - 键盘快捷键
    @State private var keyboardMonitor: Any?

    // 背景图状态管理
    @State private var backdropURL: String?
    @State private var isLoadingBackdrop = false
    /// 竖图模式下全分辨率图加载一次，供模糊延伸层与主图层共用
    @State private var sharedPortraitImage: NSImage?

    // 挤压动画配置
    private let squeezeThreshold: CGFloat = 80
    private let maxSqueezeOffset: CGFloat = 120

    // 封面图 URL（备用）
    private var coverImageURL: URL? {
        anime.coverURL.flatMap { URL(string: $0) }
    }

    private var heroAverageLuminance: Double? {
        if backdropURL != nil {
            return backdropAverageLuminance ?? coverAverageLuminance
        }
        return coverAverageLuminance
    }

    /// 与 MediaDetailSheet 统一：番剧详情页固定纯白前景 + 原版无染色透明玻璃 + 轻量背景对比层。
    private var heroForeground: Color { .white }

    private var heroSecondaryForeground: Color {
        Color.white.opacity(0.60)
    }

    private var heroGlassTint: Color? { nil }

    private static func averageLuminance(from image: NSImage) -> Double? {
        let sampleSize = 48
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: sampleSize,
            pixelsHigh: sampleSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let data = bitmap.bitmapData else {
            return nil
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(
            in: NSRect(x: 0, y: 0, width: sampleSize, height: sampleSize),
            from: .zero,
            operation: .copy,
            fraction: 1
        )
        NSGraphicsContext.restoreGraphicsState()

        let bytesPerPixel = max(bitmap.bitsPerPixel / 8, 4)
        var total: Double = 0
        var count: Double = 0

        for y in 0..<sampleSize {
            for x in 0..<sampleSize {
                let offset = y * bitmap.bytesPerRow + x * bytesPerPixel
                guard offset + 2 < bitmap.bytesPerRow * sampleSize else { continue }
                let red = Double(data[offset]) / 255
                let green = Double(data[offset + 1]) / 255
                let blue = Double(data[offset + 2]) / 255
                total += 0.2126 * red + 0.7152 * green + 0.0722 * blue
                count += 1
            }
        }

        return count > 0 ? total / count : nil
    }

    var body: some View {
        GeometryReader { geometry in
            let _ = max(28, min(72, geometry.size.width * 0.05))
            let topBarTopInset = max(geometry.safeAreaInsets.top, 18)
            let bottomSafeInset = max(geometry.safeAreaInsets.bottom, 28)

            let viewW = geometry.size.width
            let viewH = geometry.size.height

            ZStack(alignment: .topLeading) {
                // 深色背景
                Color(hex: "0A0A0C")
                    .ignoresSafeArea()
                    .coordinateSpace(name: "scroll")

                // Render the seed on the first layout, before onAppear hands off the overlay.
                layeredBackgroundView(width: viewW, height: viewH)

                // 加载动画（仅在两张图都未加载完成时显示）
                if !isImageLoaded {
                    LoadingOverlayView()
                        .frame(width: viewW, height: viewH)
                        .transition(.opacity.animation(.easeInOut(duration: 0.3)))
                }

                // 叠在固定底图上的轻暗角
                ZStack {
                    VStack {
                        LinearGradient(
                            colors: [Color.black.opacity(0.52), Color.black.opacity(0.18), Color.clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 180)
                        Spacer()
                    }
                    VStack {
                        Spacer()
                        LinearGradient(
                            colors: [Color.clear, Color.black.opacity(0.35), Color.black.opacity(0.72)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: min(viewH * 0.45, 520))
                    }
                }
                .allowsHitTesting(false)

                // ScrollView 包含内容区域
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        // 顶部空白占位（让背景图显示）
                        Color.clear
                            .frame(height: detailScrollTopInset(viewportHeight: viewH, heroHidden: isHeroContentHidden))

                        // 内容区域
                        VStack(alignment: .leading, spacing: 24) {
                            // 底部留白（信息卡片已移除，简介在按钮下方）
                            Color.clear
                                .frame(height: bottomSafeInset + 32)
                        }
                        .padding(.top, 20)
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
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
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
                .zIndex(100)
            }
            .task(id: portraitRequestKey(viewportSize: geometry.size)) {
                await loadPortraitImage(viewportSize: geometry.size)
            }
        }
        .ignoresSafeArea()
        .navigationBarBackButtonHidden(true)
        .onAppear {
            // Native chrome and the seeded backdrop are ready immediately; image/network
            // completion must not gate the liquid overlay's handoff.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                isVisible = true
            }
            onDisplayedItemChange?(anime.id)
            onTransitionReady?()
            loadBackdrop()
            setupKeyboardMonitor()
        }
        .task(id: anime.id) {
            await viewModel.loadData()
        }
        .onChange(of: anime.id) { _, itemID in
            transitionSeed = nil
            sharedPortraitImage = nil
            landscapeImage = nil
            backdropURL = nil
            backdropAverageLuminance = nil
            coverAverageLuminance = nil
            isImageLoaded = false
            onDisplayedItemChange?(itemID)
            loadBackdrop()
        }
        .onDisappear {
            isVisible = false
            backdropLookupTask?.cancel()
            backdropLookupTask = nil
            removeKeyboardMonitor()
        }
    }

    // MARK: - 键盘快捷键

    private func setupKeyboardMonitor() {
        keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [self] event in
            guard NSApp.isActive, let window = event.window, window.isKeyWindow else { return event }
            // 动漫播放器是独立窗口；详情页仍在后台时不能截获它的播放快捷键。
            guard !(window.windowController is AnimePlayerWindowController) else { return event }
            guard self.isVisible else { return event }
            switch event.keyCode {
            case 49: // 空格键：显示/隐藏信息区域
                withAnimation(.spring(response: 0.32, dampingFraction: 0.85, blendDuration: 0)) {
                    self.isHeroContentHidden.toggle()
                }
                return nil
            case 53: // ESC：返回
                if CropAdjustOverlayController.shared.isAdjusting { return event }
                self.isPresented = false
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

    // MARK: - 加载横屏背景
    private func loadBackdrop() {
        backdropLookupTask?.cancel()
        isLoadingBackdrop = true
        let itemID = anime.id
        backdropLookupTask = Task { @MainActor in
            let url = await TMDBService.shared.fetchBackdropURL(
                for: anime.displayTitle,
                originalName: anime.originalName ?? anime.title
            )
            guard !Task.isCancelled, isVisible, anime.id == itemID else { return }
            backdropURL = url
            backdropAverageLuminance = nil
            isLoadingBackdrop = false
            if url == nil, coverImageURL == nil {
                isImageLoaded = true
            }
        }
    }

    // MARK: - 背景视图
    /// 横图（TMDB backdrop）铺满整屏，竖图（Bangumi cover）完整缩放并做左右模糊延伸
    private func layeredBackgroundView(width: CGFloat, height viewH: CGFloat) -> some View {
        // 判断是否有横屏背景图
        let hasBackdrop = backdropURL != nil

        return ZStack {
            if hasBackdrop {
                // 横图模式：铺满整屏
                landscapeBackground(width: width, height: viewH)
            } else {
                // 竖图模式：完整显示+两侧模糊延伸
                portraitBackground(width: width, height: viewH)
            }

            // 渐变遮罩
            LinearGradient(
                colors: [
                    Color.black.opacity(0.22),
                    Color.black.opacity(0.10),
                    Color.black.opacity(0.34)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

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
        }
        .frame(width: width, height: viewH)
        .clipped()
        .ignoresSafeArea()
    }

    /// 横图背景：铺满整屏；请求期间保留已显示的封面，避免 seed 交接后闪黑。
    private func landscapeBackground(width: CGFloat, height: CGFloat) -> some View {
        let itemID = anime.id
        let imageURL = backdropURL
        return ZStack {
            if landscapeImage == nil {
                portraitBackground(width: width, height: height)
            }
            KFImage(imageURL.flatMap { URL(string: $0) })
                .setProcessor(DownsamplingImageProcessor(size: transitionTargetSize(viewportSize: CGSize(width: width, height: height))))
                .scaleFactor(1)
                .backgroundDecode()
                .cacheMemoryOnly(false)
                .fade(duration: usesCardTransition ? 0 : 0.3)
                .onSuccess { result in
                    guard anime.id == itemID, backdropURL == imageURL else { return }
                    landscapeImage = result.image
                    backdropAverageLuminance = Self.averageLuminance(from: result.image)
                    isImageLoaded = true
                    transitionSeed = nil
                    onTransitionLayoutChange?(true)
                    onTransitionImageReady?(itemID, result.image)
                }
                .onFailure { _ in
                    guard anime.id == itemID, backdropURL == imageURL else { return }
                    backdropURL = nil
                    landscapeImage = nil
                    isImageLoaded = true
                    if let image = sharedPortraitImage {
                        onTransitionLayoutChange?(false)
                        onTransitionImageReady?(itemID, image)
                    }
                }
                .placeholder { _ in Color.clear }
                .resizable()
                .scaledToFill()
                .frame(width: width, height: height)
                .clipped()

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
                        endRadius: max(width, height)
                    )
                )
                .opacity(isHeroContentHidden ? 0 : 1)
                .allowsHitTesting(false)
        }
    }

    /// 竖图背景：完整缩放+两侧模糊延伸（使用预加载的共享图片，两图层共用一次网络请求）
    private func portraitBackground(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            Color.black

            if let image = sharedPortraitImage ?? transitionSeed {
                // 左右延伸层：横向拉伸和模糊
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: width, height: height)
                    .scaleEffect(x: 2.25, y: 1.14, anchor: .center)
                    .blur(radius: 84)
                    .saturation(1.12)
                    .brightness(-0.08)
                    .mask(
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
                    )

                // 主图：完整缩放展示
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: width, height: height)
                    .shadow(color: .black.opacity(0.32), radius: 42, y: 18)
            }
            // 图片未加载时保持黑色背景（LoadingOverlay 覆盖期间不可见）

            // 左右暗角遮罩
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
    }

    private func transitionTargetSize(viewportSize: CGSize) -> CGSize {
        WallpaperTransitionImageLoader.targetPixelSize(viewportSize: viewportSize, displayScale: displayScale)
    }

    private func portraitRequestKey(viewportSize: CGSize) -> String {
        let size = transitionTargetSize(viewportSize: viewportSize)
        return "\(anime.id)|\(coverImageURL?.absoluteString ?? "")|\(Int(size.width.rounded(.up)))x\(Int(size.height.rounded(.up)))"
    }

    /// Both portrait layers share one decoded image. Keep the initial seed visible throughout
    /// loading, size changes and failure; size/scale belong to this hosting window.
    @MainActor
    private func loadPortraitImage(viewportSize: CGSize) async {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }
        guard let url = coverImageURL else {
            if !isLoadingBackdrop, backdropURL == nil { isImageLoaded = true }
            return
        }
        let itemID = anime.id
        do {
            let result = try await KingfisherManager.shared.retrieveImage(
                with: url,
                options: [
                    .processor(DownsamplingImageProcessor(size: transitionTargetSize(viewportSize: viewportSize))),
                    .scaleFactor(1),
                    .backgroundDecode
                ]
            )
            try Task.checkCancellation()
            guard anime.id == itemID else { return }
            sharedPortraitImage = result.image
            coverAverageLuminance = Self.averageLuminance(from: result.image)
            isImageLoaded = true
            if landscapeImage == nil {
                transitionSeed = nil
                onTransitionLayoutChange?(false)
                onTransitionImageReady?(itemID, result.image)
            }
        } catch {
            guard !Task.isCancelled, anime.id == itemID else { return }
            isImageLoaded = true
        }
    }

    // MARK: - Hero Chrome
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

            VStack(spacing: 18) {
                if !isHeroContentHidden {
                    detailCategoryBadge

                    Text(anime.displayTitle)
                        .font(.system(size: 52, weight: .bold, design: .serif))
                        .tracking(-1.3)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .frame(maxWidth: 980)
                        .detailGlassTitleChrome()
                        .foregroundStyle(heroForeground)

                    HStack(spacing: 0) {
                        metadataCapsules
                    }
                    .frame(maxWidth: .infinity, alignment: .center)

                    buttonRowWithDividers

                    // 简介已移至信息气泡弹窗中显示
                }
            }
            .frame(maxWidth: 920)
            .frame(maxWidth: .infinity)
            .background {
                RadialGradient(
                    colors: [
                        Color.black.opacity(0.06),
                        Color.black.opacity(0.01),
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
        .frame(width: viewportWidth)
        .scaleEffect(x: 1, y: scaleY, anchor: .center)
        .offset(y: offsetY)
        .opacity(opacity)
        .animation(.easeOut(duration: 0.15), value: scrollOffset)
    }

    private func detailScrollTopInset(viewportHeight: CGFloat, heroHidden: Bool) -> CGFloat {
        if heroHidden {
            return max(min(viewportHeight * 0.42, 380), 300)
        }
        return max(min(viewportHeight * 0.58, 520), 420)
    }

    // MARK: - 返回按钮
    private var floatingBackButton: some View {
        Button {
            isPresented = false
        } label: {
            Image(systemName: "chevron.left")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .frame(width: 38, height: 38)
                .contentShape(Circle())
                .detailGlassCircleChrome()
        }
        .buttonStyle(.plain)
    }

    // MARK: - 信息浮层
    private func floatingInfoOverlay(viewportWidth: CGFloat, topBarTopInset: CGFloat) -> some View {
        let bubbleWidth = min(360, max(260, viewportWidth - 84))

        return VStack(alignment: .trailing, spacing: 14) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                        showInfoBubble.toggle()
                    }
                } label: {
                    Image(systemName: showInfoBubble ? "info.circle.fill" : "info.circle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .frame(width: 40, height: 40)
                        .contentShape(Circle())
                        .detailGlassCircleChrome()
                }
                .buttonStyle(.plain)

                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                        isHeroContentHidden.toggle()
                    }
                } label: {
                    Image(systemName: isHeroContentHidden ? "eye.slash" : "eye")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .frame(width: 40, height: 40)
                        .contentShape(Circle())
                        .detailGlassCircleChrome()
                }
                .buttonStyle(.plain)
            }

            if showInfoBubble {
                detailInfoBubble(width: bubbleWidth)
                    .transition(
                        .asymmetric(
                            insertion: .scale(scale: 0.92, anchor: .topTrailing).combined(with: .opacity),
                            removal: .opacity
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

    // MARK: - 中央信息区
    private var detailCategoryBadge: some View {
        Text("Anime · \(anime.typeDisplayName)")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(heroForeground.opacity(0.85))
            .tracking(2)
            .padding(.horizontal, 16)
            .frame(height: 34)
            .detailGlassCapsuleChrome(tint: heroGlassTint, level: .prominent)
    }

    // MARK: - 元数据胶囊
    private var metadataItems: [(label: String, value: String)] {
        var items: [(String, String)] = []

        if let rating = anime.rating, let score = Double(rating) {
            items.append((t("anime.rating"), String(format: "%.1f", score)))
        }

        if let rank = anime.rank {
            items.append((t("anime.rank"), "#\(rank)"))
        }

        if let airDate = anime.airDate {
            items.append((t("anime.airDate"), String(airDate.prefix(4))))
        }

        items.append((t("anime.type"), anime.typeDisplayName))

        return items
    }

    private var metadataCapsules: some View {
        ForEach(Array(metadataItems.enumerated()), id: \.offset) { index, item in
            detailMetaCapsule(
                label: item.label,
                value: item.value,
                isLast: index == metadataItems.count - 1
            )
        }
    }

    private func detailMetaCapsule(label: String, value: String, isLast: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(heroSecondaryForeground)
            Text(value)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(heroForeground.opacity(0.9))
        }
        .padding(.horizontal, 14)
        .frame(height: 32)
        .detailGlassCapsuleChrome(tint: heroGlassTint, level: .prominent)
        .padding(.trailing, isLast ? 0 : 8)
    }

    // MARK: - 按钮行
    private var buttonRowWithDividers: some View {
        HStack(spacing: 16) {
            HStack(spacing: 16) {
                dividerLine
                    .frame(width: 70)

                Button {
                    viewModel.toggleFavorite()
                } label: {
                    Image(systemName: viewModel.isFavorite ? "heart.fill" : "heart")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(viewModel.isFavorite ? Color(hex: "FF5A7D") : heroForeground)
                        .frame(width: 42, height: 42)
                        .contentShape(Circle())
                        .detailGlassCircleChrome(tint: heroGlassTint)
                }
                .buttonStyle(.plain)
            }

            Button {
                AnimeWindowManager.shared.openPlayerWindow(for: anime, using: viewModel)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: viewModel.lastPlayedEpisode != nil ? "play.circle.fill" : "play.fill")
                        .font(.system(size: 13, weight: .medium))
                    Text(viewModel.lastPlayedEpisode != nil ? t("anime.continueWatch") : t("anime.watch"))
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(heroForeground)
                .padding(.horizontal, 28)
                .frame(height: 46)
                .contentShape(Capsule())
                .detailPrimaryGlassButtonChrome(tint: heroGlassTint)
            }
            .buttonStyle(.plain)

            HStack(spacing: 16) {
                Button {
                    // TODO: 分享
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(heroForeground)
                        .frame(width: 42, height: 42)
                        .contentShape(Circle())
                        .detailGlassCircleChrome(tint: heroGlassTint)
                }
                .buttonStyle(.plain)

                dividerLine
                    .frame(width: 70)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
        .glassContainer(spacing: 16)
    }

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

    // MARK: - 简介区域
    private func summarySection(summary: String) -> some View {
        Text(summary)
            .font(.system(size: 16, weight: .regular))
            .foregroundStyle(.white.opacity(0.9))
            .lineSpacing(8)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, 32)
            .padding(.vertical, 16)
    }

    // MARK: - 信息区域
    private func infoSection() -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle(t("anime.info"))
                .padding(.bottom, 4)

            VStack(alignment: .leading, spacing: 10) {
                if let airDate = anime.airDate {
                    infoRow(label: t("anime.airDate"), value: airDate)
                }

                if let weekday = anime.airWeekdayDisplay {
                    infoRow(label: t("anime.airWeekday"), value: weekday)
                }

                infoRow(label: t("anime.type"), value: anime.typeDisplayName)

                if let rating = anime.rating, let score = Double(rating) {
                    infoRow(label: t("anime.rating"), value: String(format: "%.1f / 10", score))
                }

                if let rank = anime.rank {
                    infoRow(label: t("anime.rank"), value: "#\(rank)")
                }
            }
        }
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.ultraThinMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.15), Color.white.opacity(0.05)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
    }

    private func infoRow(label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
                .frame(width: 80, alignment: .leading)

            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white.opacity(0.9))
            .tracking(1)
    }

    // MARK: - 信息气泡
    private func detailInfoBubble(width: CGFloat) -> some View {
        DetailGlassPopoverCard(width: width, maxHeight: 460, variant: .dark) {
            VStack(alignment: .leading, spacing: 8) {
                Text(anime.displayTitle)
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.96))
                    .lineLimit(2)

                Text(t("anime.tvSeriesLabel"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .tracking(0.6)
            }

            if let tags = anime.tags, !tags.isEmpty {
                FlowLayout(spacing: 8) {
                    ForEach(tags.prefix(8)) { tag in
                        Text(tag.name)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .detailGlassCapsuleChrome(level: .prominent)
                    }
                }
                .glassContainer(spacing: 10)
            }

            dividerLine.opacity(0.7)

            // 简要信息 - 优先使用 Bangumi 详情中的简介
            let summary = viewModel.bangumiDetail?.summary ?? anime.summary
            if let summary = summary, !summary.isEmpty {
                // 自适应高度：内容少时不滚动，内容多时才滚动
                AdaptiveScrollView(content: summary)
            }
        }
    }
}

// MARK: - 加载动画
private struct LoadingOverlayView: View {
    @State private var isAnimating = false
    @State private var rotationAngle: Double = 0
    @Environment(\.themeColors) private var themeColors

    var body: some View {
        ZStack {
            themeColors.background
                .ignoresSafeArea()

            VStack(spacing: 24) {
                // 加载指示器
                ZStack {
                    // 外圈
                    Circle()
                        .stroke(
                            LinearGradient(
                                colors: [
                                    themeColors.textPrimary.opacity(0.1),
                                    themeColors.textPrimary.opacity(0.3),
                                    themeColors.textPrimary.opacity(0.1)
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
                                    themeColors.textPrimary.opacity(0.8),
                                    themeColors.textPrimary.opacity(0.4),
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
                    RepeatForeverAnimationTracker.shared.enter("ADS-Spinner")
                    withAnimation(.linear(duration: 1).repeatForever(autoreverses: false)) {
                        rotationAngle = 360
                    }
                }
                .onDisappear {
                    RepeatForeverAnimationTracker.shared.exit("ADS-Spinner")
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

// MARK: - 自适应高度滚动视图
/// 内容少时不滚动，内容多时才滚动
private struct AdaptiveScrollView: View {
    let content: String

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            Text(content)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(.white.opacity(0.8))
                .lineSpacing(4)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 320)
    }
}
