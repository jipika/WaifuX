import SwiftUI
import Kingfisher

private enum HomePrefetchNamespace {
    static let wallpaperShelf = "home-wallpaper-shelf"
    static let mediaShelf = "home-media-shelf"
}

// MARK: - CarouselTimerManager（管理轮播定时器的引用类型）
@MainActor
final class CarouselTimerManager: ObservableObject {
    var timer: Timer?
    var loopResetWorkItem: DispatchWorkItem?
    var interactionResetWorkItem: DispatchWorkItem?

    nonisolated deinit {
        MainActor.assumeIsolated {
            timer?.invalidate()
            loopResetWorkItem?.cancel()
            interactionResetWorkItem?.cancel()
        }
    }

    func invalidateAll() {
        timer?.invalidate()
        timer = nil
        loopResetWorkItem?.cancel()
        loopResetWorkItem = nil
        interactionResetWorkItem?.cancel()
        interactionResetWorkItem = nil
    }
}

// MARK: - HeroItem 联合类型（静态壁纸 / 动态 MotionBG）
fileprivate enum HeroItem: Identifiable {
    case wallpaper(Wallpaper)
    case media(MediaItem)

    var id: String {
        switch self {
        case .wallpaper(let w): return "w-\(w.id)"
        case .media(let m):     return "m-\(m.id)"
        }
    }

    var previewVideoURL: URL? {
        switch self {
        case .wallpaper: return nil
        case .media(let m): return m.previewVideoURL
        }
    }

    var imageURL: URL? {
        switch self {
        case .wallpaper(let w): return w.fullImageURL ?? w.thumbURL
        case .media(let m):     return m.coverImageURL
        }
    }

    var title: String {
        switch self {
        case .wallpaper(let w):
            if let primary = w.tags?.first(where: { !$0.name.isEmpty })?.name {
                return primary
            }
            return "Wallhaven \(w.id)"
        case .media(let m):
            return m.title
        }
    }

    var subtitle: String {
        switch self {
        case .wallpaper(let w):
            return w.resolution
        case .media(let m):
            return m.resolutionLabel
        }
    }

    var sourceName: String {
        switch self {
        case .wallpaper(let w):
            switch w.category.lowercased() {
            case "general": return t("featured")
            case "anime": return t("filter.anime")
            case "people": return t("filter.people")
            default: return w.category.capitalized
            }
        case .media(let m):
            return m.sourceName
        }
    }

    var tagText: String? {
        switch self {
        case .wallpaper(let w):
            return w.tags?.first(where: { !$0.name.isEmpty })?.name
        case .media(let m):
            return m.tags.first ?? m.collectionTitle
        }
    }

    var thumbnailURL: URL? {
        switch self {
        case .wallpaper(let w): return w.thumbURL ?? w.smallThumbURL
        case .media(let m): return m.coverImageURL
        }
    }
}

/// 轮播显示项：包装 HeroItem 并提供位置唯一的 id，避免无缝循环克隆与原项 id 重复。
fileprivate struct HeroCarouselSlide: Identifiable {
    let id: String
    let item: HeroItem
}

struct HomeContentView: View {
    @ObservedObject var viewModel: WallpaperViewModel
    @ObservedObject var mediaViewModel: MediaExploreViewModel
    @Binding var selectedWallpaper: Wallpaper?
    @Binding var selectedMedia: MediaItem?
    @Binding var isHomeChromeHidden: Bool
    let onOpenWallpapers: () -> Void
    let onOpenMedia: () -> Void
    /// 为 false 时不挂载重 UI（非当前 Tab），避免五 Tab 同时跑 ScrollView/轮播
    var isTabActive: Bool = true
    @ObservedObject private var arcSettings = ArcBackgroundSettings.shared
    @ObservedObject private var windowVisibility = MainWindowVisibility.shared

    @State private var isViewVisible = false
    @State private var currentCarouselIndex = 0
    @State private var currentCarouselDisplayIndex = 0
    @State private var currentHeroID: String?
    @StateObject private var timerManager = CarouselTimerManager()
    @State private var isCarouselInteracting = false
    @State private var isCarouselAnimating = false
    @State private var carouselDragOffset: CGFloat = 0
    @State private var scrollOffset: CGFloat = 0
    @State private var initialLoadTask: Task<Void, Never>?
    @State private var wallhavenDefaultFilterRevision = 0

    // 骨架屏超时与重试：数据源（如 wallhaven）不可达时避免 shimmer 永挂空转烧 CPU
    @State private var homeSkeletonTimedOut = false
    @State private var homeSkeletonDeadlineTask: Task<Void, Never>?
    @State private var homeRetryTask: Task<Void, Never>?

    // 优化：缓存 heroPalette 避免每次访问都重新计算
    @State private var cachedHeroPalette: HeroDrivenPalette = HeroDrivenPalette(wallpaper: nil)

    // 首页背景氛围控制器
    @StateObject private var atmosphereController = HomeAtmosphereController()

    // 轮播专用 MotionBG 数据（独立于 explore 列表）
    @State private var heroMediaItems: [MediaItem] = []

    // Pixiv 首页 hero 原图预取任务（featured 逐条合并 img-original 后增量预热缓存）
    @State private var homeHDPrefetchTask: Task<Void, Never>?
    @State private var prefetchedPixivHeroURLs: Set<URL> = []

    // 更高更沉浸的轮播图，接近参考图比例
    private func heroHeight(for width: CGFloat) -> CGFloat {
        guard width > 0, width.isFinite, !width.isNaN, !width.isInfinite else { return 460 }
        return max(460, width * 0.56)
    }

    /// 横向内容区向上覆盖 hero 底部的高度（参考图中卡片覆盖很多）
    private let heroContentOverlap: CGFloat = 160



    private let carouselAutoPlayInterval: TimeInterval = 8.0
    private let carouselPageSnapDuration: TimeInterval = 0.32
    private let carouselDragThresholdRatio: CGFloat = 0.18
    private let contentHorizontalInset: CGFloat = 26
    private let sectionTopSpacing: CGFloat = 8

    private var shouldPlayHero: Bool {
        isViewVisible && isTabActive && windowVisibility.allowContinuousAnimation
    }

    /// 使用缓存的调色板，减少重复计算
    private var heroPalette: HeroDrivenPalette {
        cachedHeroPalette
    }

    var body: some View {
        GeometryReader { containerProxy in
            let heroH = heroHeight(for: containerProxy.size.width)

            ScrollView(showsIndicators: false) {
                ZStack(alignment: .top) {
                    // MARK: Hero（底层）
                    heroSection(width: containerProxy.size.width)
                        .frame(height: heroH)
                        .offset(y: scrollOffset < 0 ? -scrollOffset * 0.3 : 0)
                        .zIndex(0)

                    // MARK: 内容区（上浮覆盖 hero 底部）
                    VStack(spacing: 0) {
                        Color.clear
                            .frame(height: heroH - heroContentOverlap)

                        contentSections
                            .padding(.horizontal, contentHorizontalInset)
                            .padding(.top, sectionTopSpacing)
                    }
                    .zIndex(1)

                    // MARK: 文案层（在可见区域中垂直居中）
                    heroCaptionLayer
                        .frame(maxWidth: 520, alignment: .leading)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .padding(.leading, 112)
                        .padding(.trailing, 96)
                        .frame(height: heroH - heroContentOverlap)
                        .zIndex(2)
                        .transaction { transaction in
                            transaction.animation = nil
                        }

                    // MARK: 控制层（指示器 & 翻页按钮 —— 必须在内容区上方）
                    VStack {
                        Spacer()
                        if heroItems.count > 1 {
                            HeroPaginationDots(
                                count: heroItems.count,
                                currentIndex: currentCarouselIndex,
                                onSelect: { index in
                                    selectHero(at: index)
                                }
                            )
                            .padding(.bottom, heroContentOverlap + 16)
                        }
                    }
                    .frame(height: heroH)
                    .zIndex(2)

                    if heroItems.count > 1 {
                        HStack {
                            HeroEdgeButton(direction: .previous) {
                                showPreviousHero()
                            }

                            Spacer()

                            HeroEdgeButton(direction: .next) {
                                showNextHero()
                            }
                        }
                        .padding(.horizontal, 26)
                        .glassContainer(spacing: 12)
                        .environment(\.colorScheme, .dark)
                        .frame(height: heroH - heroContentOverlap)
                        .zIndex(2)
                    }
                }
                .padding(.bottom, 42)
                .background(
                    GeometryReader { geometry in
                        Color.clear
                            .preference(
                                key: ScrollOffsetPreferenceKey.self,
                                value: geometry.frame(in: .named("homeScrollView")).minY
                            )
                    }
                )
            }
            .coordinateSpace(name: "homeScrollView")
            .scrollClipDisabled()
            .scrollDisabled(!isTabActive)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            Group {
                if arcSettings.compactMode {
                    arcSettings.compactBackground
                        .ignoresSafeArea()
                } else {
                    homeBackground
                        .ignoresSafeArea()
                }
            }
        )
        .id(wallhavenDefaultFilterRevision)
        .onPreferenceChange(ScrollOffsetPreferenceKey.self) { offset in
            handleScroll(offset: offset)
        }
        .onAppear {
            isViewVisible = true
            if shouldPlayHero {
                syncCarouselState(with: heroItems)
                startCarouselAutoPlay()
            }

            initialLoadTask?.cancel()
            initialLoadTask = Task {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                // 媒体模块关闭时，不加载媒体管线与首页媒体数据
                guard ModuleAvailability.shared.mediaEnabled else { return }
                await mediaViewModel.initialLoadIfNeeded()
                guard !Task.isCancelled else { return }
                await mediaViewModel.refreshHomeItems()
                guard !Task.isCancelled else { return }
                // 独立获取 MotionBG 轮播数据（固定源，不跟随 explore 列表变化）
                await refreshHeroMediaItems()
            }
            startHomeSkeletonDeadlineMonitor()
            startHomeRetryLoop()
        }
        .onDisappear {
            isViewVisible = false
            stopCarouselAutoPlay()
            cancelCarouselLoopReset()
            cancelCarouselInteractionReset()
            atmosphereController.pause()
            initialLoadTask?.cancel()
            initialLoadTask = nil
            homeSkeletonDeadlineTask?.cancel()
            homeSkeletonDeadlineTask = nil
            homeRetryTask?.cancel()
            homeRetryTask = nil
            homeSkeletonTimedOut = false
            homeHDPrefetchTask?.cancel()
            homeHDPrefetchTask = nil
            prefetchedPixivHeroURLs.removeAll()
            ForegroundPrefetchManager.shared.stop(namespace: HomePrefetchNamespace.wallpaperShelf)
            ForegroundPrefetchManager.shared.stop(namespace: HomePrefetchNamespace.mediaShelf)
        }
        .onReceive(NotificationCenter.default.publisher(for: .wallpaperDataSourceChanged)) { _ in
            // 壁纸模块关闭时不响应数据源变更，避免触发 viewModel.refresh() 全量加载
            guard ModuleAvailability.shared.wallpaperEnabled else { return }
            Task { @MainActor in
                await viewModel.refresh()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .wallhavenDefaultFiltersChanged)) { _ in
            wallhavenDefaultFilterRevision &+= 1
        }
        .onChange(of: isTabActive) { _, active in
            if active {
                if shouldPlayHero {
                    syncCarouselState(with: heroItems)
                    startCarouselAutoPlay()
                }
                prefetchPixivHeroHD()
            } else {
                stopCarouselAutoPlay()
                cancelCarouselLoopReset()
                cancelCarouselInteractionReset()
                atmosphereController.pause()
                initialLoadTask?.cancel()
                initialLoadTask = nil
                homeHDPrefetchTask?.cancel()
                homeHDPrefetchTask = nil
                ForegroundPrefetchManager.shared.stop(namespace: HomePrefetchNamespace.wallpaperShelf)
                ForegroundPrefetchManager.shared.stop(namespace: HomePrefetchNamespace.mediaShelf)
            }
        }
        .onChange(of: windowVisibility.allowContinuousAnimation) { _, _ in
            if shouldPlayHero {
                syncCarouselState(with: heroItems)
                startCarouselAutoPlay()
            } else {
                stopCarouselAutoPlay()
                cancelCarouselLoopReset()
                cancelCarouselInteractionReset()
                atmosphereController.pause()
            }
        }
        .onChange(of: heroItemIDs) { _, _ in
            guard shouldPlayHero else { return }
            syncCarouselState(with: heroItems)
            stopCarouselAutoPlay()
            startCarouselAutoPlay()
        }
        .onChange(of: viewModel.featuredWallpapers) { _, _ in
            prefetchPixivHeroHD()
        }
    }

    /// Pixiv 源：featured 逐条合并进原图 URL 后，增量把 hero 候选的原图预热进 Kingfisher 缓存，
    /// 轮播切到时直接命中。走全局 downloader（Referer/直连 URLProtocol 同链路）；限量 8 张 Pixiv 轮播图。
    private func prefetchPixivHeroHD() {
        guard isViewVisible, isTabActive,
              WallpaperSourceManager.shared.activeSource == .pixiv else {
            prefetchedPixivHeroURLs.removeAll()
            return
        }
        let targetURLs = Array(heroItems.compactMap { item -> URL? in
            guard case .wallpaper(let w) = item,
                  w.source == "pixiv" || w.id.hasPrefix("pixiv_"),
                  let url = w.fullImageURL,
                  !PixivService.isLowResThumbnailURL(url.absoluteString) else { return nil }
            return url
        }.prefix(8))
        let targetSet = Set(targetURLs)
        prefetchedPixivHeroURLs.formIntersection(targetSet)
        let newURLs = targetURLs.filter { !prefetchedPixivHeroURLs.contains($0) }
        guard !newURLs.isEmpty else { return }
        prefetchedPixivHeroURLs.formUnion(newURLs)
        let previousTask = homeHDPrefetchTask
        homeHDPrefetchTask = Task {
            _ = await previousTask?.value
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: Void.self) { group in
                for url in newURLs {
                    group.addTask {
                        _ = try? await KingfisherManager.shared.retrieveImage(
                            with: .network(url),
                            options: [.cacheOriginalImage]
                        )
                    }
                }
            }
        }
    }

    // MARK: - 滚动处理
    private func handleScroll(offset: CGFloat) {
        scrollOffset = offset
    }

    // MARK: - 骨架屏超时与重试
    /// 首页骨架最多展示 6 秒；轮播或任一内容区仍为空时切静态占位。
    /// 即使轮播已加载成功，其他数据源失败也不能让 shimmer 永久运行。
    private func startHomeSkeletonDeadlineMonitor() {
        homeSkeletonDeadlineTask?.cancel()
        homeSkeletonTimedOut = false
        homeSkeletonDeadlineTask = Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            homeSkeletonTimedOut = true
            if heroItems.isEmpty ||
                (ModuleAvailability.shared.wallpaperEnabled && recentWallpapers.isEmpty) ||
                (ModuleAvailability.shared.mediaEnabled && mediaViewModel.homeItems.isEmpty) {
                AppLogger.error(.general, "[AnimTracker] home skeleton timeout: 数据 6s 未到达，骨架切静态占位")
            }
        }
    }

    /// 数据始终为空时（如 wallhaven 不可达），每 5 分钟静默重试；网络/代理恢复后首页自动填充。
    private func startHomeRetryLoop() {
        homeRetryTask?.cancel()
        homeRetryTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                guard !Task.isCancelled else { return }
                guard heroItems.isEmpty, viewModel.wallpapers.isEmpty, heroMediaItems.isEmpty else { return }
                AppLogger.error(.general, "[AnimTracker] home retry: 数据仍为空，触发 refresh")
                await viewModel.refresh()
            }
        }
    }

    private func retryHomeLoad() {
        startHomeSkeletonDeadlineMonitor()
        Task { @MainActor in
            await viewModel.refresh()
            if ModuleAvailability.shared.mediaEnabled {
                await mediaViewModel.refreshHomeItems()
                await refreshHeroMediaItems()
            }
        }
    }

    private var isCurrentHeroFavorite: Bool {
        guard let item = currentHeroItem else { return false }
        switch item {
        case .wallpaper(let w): return viewModel.isFavorite(w)
        case .media: return false
        }
    }

    private func openCurrentHeroItem() {
        guard let item = currentHeroItem else { return }
        switch item {
        case .wallpaper(let w): selectedWallpaper = w
        case .media(let m): selectedMedia = m
        }
    }

    private func toggleCurrentHeroFavorite() {
        guard let item = currentHeroItem else { return }
        switch item {
        case .wallpaper(let w): viewModel.toggleFavorite(w)
        case .media: break
        }
    }

    private func heroSection(width: CGFloat) -> some View {
        let items = heroItems
        let height = heroHeight(for: width)

        return ZStack {
            if items.isEmpty {
                if !homeSkeletonTimedOut {
                    HeroSkeletonView(
                        height: height,
                        primary: atmosphereController.primary,
                        secondary: atmosphereController.secondary,
                        tertiary: atmosphereController.tertiary
                    )
                } else {
                    HomeLoadFailedFallback(width: width, height: height, onRetry: { retryHomeLoad() })
                }
            } else {
                heroCarousel(width: width, height: height, items: items)
            }
        }
        .frame(width: width, height: height)
        // 锚点挂常驻容器：hero 数据未就绪时挂骨架上，数据到达轮播重建也不丢登记。
        // 挂在 heroCarousel 上会在「导览开播时数据未返回」场景下永久缺失——
        // 播放期间锚点上报被冻结，后挂载的轮播补报全被 guard，hero 两步被跳过。
        .guideAnchor(.homeHero)
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .white, location: 0),
                    .init(color: .white, location: 0.65),
                    .init(color: .white.opacity(0.5), location: 0.85),
                    .init(color: .clear, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    @ViewBuilder
    private var heroCaptionLayer: some View {
        // 按钮行常驻挂载（骨架态半透明占位、禁点）：数据就绪前锚点已登记，
        // 导览开播时 hero 数据未返回也不会丢「一键查看与收藏」步。
        HeroCaptionPanel(
            heroItem: currentHeroItem,
            isFavorite: isCurrentHeroFavorite,
            onOpen: { openCurrentHeroItem() },
            onFavorite: { toggleCurrentHeroFavorite() }
        )
        .opacity(currentHeroItem == nil ? (homeSkeletonTimedOut ? 0 : 0.45) : 1)
        .allowsHitTesting(currentHeroItem != nil)
    }

    private func heroCarousel(width: CGFloat, height: CGFloat, items: [HeroItem]) -> some View {
        let displayItems = carouselDisplayItems(from: items)

        return ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                ForEach(Array(displayItems.enumerated()), id: \.element.id) { displayIndex, slide in
                    HeroSlide(
                        item: slide.item,
                        // 克隆项与真实项共享 HeroItem.id；用 display index 才能保证同一时刻只有一个视频/占位动画。
                        isCurrent: displayIndex == currentCarouselDisplayIndex && shouldPlayHero,
                        width: width,
                        height: height
                    )
                    .frame(width: width, height: height)
                }
            }
            .offset(x: -CGFloat(currentCarouselDisplayIndex) * width + carouselDragOffset)
        }
        .frame(width: width, height: height, alignment: .leading)
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture {
            isHomeChromeHidden.toggle()
        }
        .simultaneousGesture(
            heroCarouselDragGesture(width: width)
        )
    }

    @ViewBuilder
    private var contentSections: some View {
        VStack(alignment: .leading, spacing: 38) {
            // 最新静态壁纸（仅当壁纸模块启用时显示）
            if ModuleAvailability.shared.wallpaperEnabled {
                HomeShelfSection(
                    title: t("latestWallpaper"),
                    wallpapers: recentWallpapers,
                    favoriteIDs: viewModel.favoriteIDSet,
                    atmospherePrimary: atmosphereController.primary,
                    atmosphereSecondary: atmosphereController.secondary,
                    onSelect: { wallpaper in
                        selectedWallpaper = wallpaper
                    },
                    onSeeAll: onOpenWallpapers,
                    skeletonTimedOut: homeSkeletonTimedOut
                )
            }

            // 热门动态壁纸（使用独立的首页数据，不跟随 Explore 列表变化）
            // 仅当媒体模块启用时显示
            if ModuleAvailability.shared.mediaEnabled {
                HomeMediaSection(
                    title: t("hotDynamic"),
                    mediaItems: mediaViewModel.homeItems,
                    atmospherePrimary: atmosphereController.primary,
                    atmosphereSecondary: atmosphereController.secondary,
                    onSelect: { item in
                        selectedMedia = item
                    },
                    onSeeAll: onOpenMedia,
                    skeletonTimedOut: homeSkeletonTimedOut
                )
            }
        }
        .padding(.top, 18)
    }

    private var homeBackground: some View {
        let tint = ExploreAtmosphereTint.fromSampledTriplet(
            atmosphereController.primary,
            atmosphereController.secondary,
            atmosphereController.tertiary
        )
        return ExploreDynamicAtmosphereBackground(
            tint: tint,
            referenceImage: atmosphereController.referenceImage,
            lightweightBackdrop: false,
            isLightMode: arcSettings.isLightMode
        )
        .ignoresSafeArea()
    }

    private var heroItems: [HeroItem] {
        // 关闭对应模块时，该模块不进 Hero 轮播（空数组自然不进合并循环，不出现空块）
        let wallpapers = ModuleAvailability.shared.wallpaperEnabled
            ? viewModel.applyingWallhavenHomeDisplayFilters(to: viewModel.featuredWallpapers)
                .filter { $0.dimensionX > $0.dimensionY }
            : []
        let mediaItems = ModuleAvailability.shared.mediaEnabled ? heroMediaItems : []

        var result: [HeroItem] = []
        let maxCount = max(wallpapers.count, mediaItems.count)
        for i in 0..<min(maxCount, 8) {
            if i < wallpapers.count { result.append(.wallpaper(wallpapers[i])) }
            if i < mediaItems.count  { result.append(.media(mediaItems[i])) }
        }
        return result
    }

    private var heroItemIDs: [String] {
        heroItems.map(\.id)
    }

    private func carouselDisplayItems(from items: [HeroItem]) -> [HeroCarouselSlide] {
        // 无缝循环轮播：在首尾各克隆一帧形成视觉首尾相接。
        // 注意：克隆与原项的 HeroItem.id 相同，若直接以 \.id 作为 ForEach 的标识会出现
        // "the ID xxx occurs multiple times" 警告并导致 SwiftUI diff 行为未定义。
        // 这里用位置前缀（head- / real-{idx}- / tail-）保证 ForEach id 唯一。
        guard
            items.count > 1,
            let firstItem = items.first,
            let lastItem = items.last
        else {
            return items.enumerated().map { idx, item in
                HeroCarouselSlide(id: "real-\(idx)-\(item.id)", item: item)
            }
        }

        var result: [HeroCarouselSlide] = []
        result.append(HeroCarouselSlide(id: "head-\(lastItem.id)", item: lastItem))
        for (idx, item) in items.enumerated() {
            result.append(HeroCarouselSlide(id: "real-\(idx)-\(item.id)", item: item))
        }
        result.append(HeroCarouselSlide(id: "tail-\(firstItem.id)", item: firstItem))
        return result
    }

    private var currentHeroItem: HeroItem? {
        guard !heroItems.isEmpty else { return nil }
        let clampedIndex = min(max(currentCarouselIndex, 0), heroItems.count - 1)
        return heroItems[clampedIndex]
    }

    /// 更新缓存的调色板（只在壁纸变化时调用）
    private func updateCachedHeroPalette() {
        let wallpaper: Wallpaper?
        switch currentHeroItem {
        case .wallpaper(let w): wallpaper = w
        default: wallpaper = nil
        }
        let newPalette = HeroDrivenPalette(wallpaper: wallpaper)
        // 只在颜色真正变化时才更新，避免不必要的刷新
        if newPalette.primary != cachedHeroPalette.primary ||
           newPalette.secondary != cachedHeroPalette.secondary ||
           newPalette.tertiary != cachedHeroPalette.tertiary {
            withAnimation(.easeInOut(duration: 0.75)) {
                cachedHeroPalette = newPalette
            }
        }
    }

    private var recentWallpapers: [Wallpaper] {
        let latest = Array(
            viewModel.applyingWallhavenHomeDisplayFilters(to: viewModel.latestWallpapers)
                .prefix(10)
        )
        if !latest.isEmpty {
            return latest
        }
        return Array(
            viewModel.applyingWallhavenHomeDisplayFilters(to: viewModel.wallpapers)
                .suffix(10)
        )
    }

    /// 独立刷新轮播专用的 MotionBG 数据（固定源，与 explore 列表解耦）
    /// 列表页不包含 previewVideoURL，需要对前几个 item 请求详情页补充
    private func refreshHeroMediaItems() async {
        do {
            let page = try await MediaService.shared.fetchPage(source: .home)
            let listItems = Array(page.items.prefix(4))

            // 并行请求详情页获取 previewVideoURL（单个失败不影响其他）
            let detailedItems = await withTaskGroup(of: MediaItem?.self) { group in
                for item in listItems {
                    group.addTask {
                        try? await MediaService.shared.fetchDetail(slug: item.slug)
                    }
                }
                var results: [MediaItem] = []
                for await item in group {
                    if let item = item {
                        results.append(item)
                    }
                }
                return results
            }

            await MainActor.run {
                heroMediaItems = detailedItems
            }
        } catch is CancellationError {
            return
        } catch {
            AppLogger.error(.general, "Failed to fetch hero media items: \(error.localizedDescription)")
        }
    }

    private func syncCarouselState(with items: [HeroItem]) {
        cancelCarouselLoopReset()
        cancelCarouselInteractionReset()

        guard !items.isEmpty else {
            currentCarouselIndex = 0
            currentCarouselDisplayIndex = 0
            currentHeroID = nil
            isCarouselInteracting = false
            isCarouselAnimating = false
            carouselDragOffset = 0
            // 更新调色板缓存
            updateCachedHeroPalette()
            atmosphereController.resetToFallback()
            return
        }

        let targetIndex: Int
        if
            let currentHeroID,
            let existingIndex = items.firstIndex(where: { $0.id == currentHeroID })
        {
            targetIndex = existingIndex
        } else {
            targetIndex = 0
        }

        let displayIndex = carouselDisplayIndex(for: targetIndex, count: items.count)
        var transaction = Transaction()
        transaction.disablesAnimations = true

        withTransaction(transaction) {
            currentCarouselIndex = targetIndex
            currentCarouselDisplayIndex = displayIndex
            currentHeroID = items[targetIndex].id
            isCarouselInteracting = false
            // 更新背景氛围色
            atmosphereController.updateHeroItem(items[targetIndex])
            isCarouselAnimating = false
            carouselDragOffset = 0
        }

        // 更新调色板缓存
        updateCachedHeroPalette()
    }

    private func selectHero(at index: Int, animated: Bool = true) {
        let items = heroItems
        guard items.indices.contains(index) else { return }
        // 用户手动切换，重置自动播放计时器
        resetCarouselAutoPlayTimer()
        moveCarousel(toDisplayIndex: carouselDisplayIndex(for: index, count: items.count), animated: animated)
    }

    private func startCarouselAutoPlay() {
        guard shouldPlayHero, timerManager.timer == nil, heroItems.count > 1 else { return }

        Task { @MainActor in
            guard shouldPlayHero, timerManager.timer == nil else { return }
            timerManager.timer = Timer.scheduledTimer(withTimeInterval: carouselAutoPlayInterval, repeats: true) { _ in
                Task { @MainActor in
                    guard shouldPlayHero, !isCarouselInteracting, !isCarouselAnimating,
                          heroItems.count > 1 else { return }
                    advanceCarousel(by: 1)
                }
            }
        }
    }

    private func stopCarouselAutoPlay() {
        timerManager.timer?.invalidate()
        timerManager.timer = nil
    }

    private func showPreviousHero() {
        resetCarouselAutoPlayTimer()
        advanceCarousel(by: -1)
    }

    private func showNextHero() {
        resetCarouselAutoPlayTimer()
        advanceCarousel(by: 1)
    }

    /// 重置轮播自动播放计时器（用户手动切换时调用）
    private func resetCarouselAutoPlayTimer() {
        stopCarouselAutoPlay()
        startCarouselAutoPlay()
    }

    private func advanceCarousel(by step: Int, animated: Bool = true) {
        let count = heroItems.count
        guard count > 1, !isCarouselAnimating else { return }
        moveCarousel(toDisplayIndex: currentCarouselDisplayIndex + step, animated: animated)
    }

    private func carouselDisplayIndex(for actualIndex: Int, count: Int) -> Int {
        guard count > 1 else { return max(actualIndex, 0) }
        return actualIndex + 1
    }

    private func actualCarouselIndex(for displayIndex: Int, count: Int) -> Int {
        guard count > 1 else { return 0 }

        switch displayIndex {
        case 0:
            return count - 1
        case count + 1:
            return 0
        default:
            return min(max(displayIndex - 1, 0), count - 1)
        }
    }

    private func moveCarousel(toDisplayIndex targetDisplayIndex: Int, animated: Bool = true) {
        let items = heroItems
        guard !items.isEmpty else { return }

        let maxDisplayIndex = items.count > 1 ? items.count + 1 : 0
        let boundedDisplayIndex = min(max(targetDisplayIndex, 0), maxDisplayIndex)
        let resolvedIndex = actualCarouselIndex(for: boundedDisplayIndex, count: items.count)
        let resolvedHeroID = items[resolvedIndex].id

        cancelCarouselLoopReset()

        let update = {
            currentCarouselDisplayIndex = boundedDisplayIndex
            currentCarouselIndex = resolvedIndex
            currentHeroID = resolvedHeroID
            carouselDragOffset = 0
            // 更新背景氛围色
            atmosphereController.updateHeroItem(items[resolvedIndex])
        }

        if animated {
            isCarouselAnimating = true
            withAnimation(.easeInOut(duration: carouselPageSnapDuration)) {
                update()
            }
            scheduleCarouselLoopReset(for: boundedDisplayIndex, count: items.count)
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                update()
            }
            completeCarouselLoopResetIfNeeded(for: boundedDisplayIndex, count: items.count)
        }
    }

    private func scheduleCarouselLoopReset(for displayIndex: Int, count: Int) {
        let workItem = DispatchWorkItem {
            completeCarouselLoopResetIfNeeded(for: displayIndex, count: count)
        }
        timerManager.loopResetWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + carouselPageSnapDuration, execute: workItem)
    }

    private func completeCarouselLoopResetIfNeeded(for displayIndex: Int, count: Int) {
        cancelCarouselLoopReset()

        guard count > 1 else {
            isCarouselAnimating = false
            return
        }

        let wrappedDisplayIndex: Int?
        switch displayIndex {
        case 0:
            wrappedDisplayIndex = count
        case count + 1:
            wrappedDisplayIndex = 1
        default:
            wrappedDisplayIndex = nil
        }

        if let wrappedDisplayIndex {
            let resolvedIndex = actualCarouselIndex(for: wrappedDisplayIndex, count: count)
            var transaction = Transaction()
            transaction.disablesAnimations = true

            withTransaction(transaction) {
                currentCarouselDisplayIndex = wrappedDisplayIndex
                currentCarouselIndex = resolvedIndex
                currentHeroID = heroItems[resolvedIndex].id
                carouselDragOffset = 0
            }
        }

        isCarouselAnimating = false
    }

    private func cancelCarouselLoopReset() {
        timerManager.loopResetWorkItem?.cancel()
        timerManager.loopResetWorkItem = nil
    }

    private func scheduleCarouselInteractionReset(after delay: TimeInterval) {
        cancelCarouselInteractionReset()

        let workItem = DispatchWorkItem {
            isCarouselInteracting = false
            startCarouselAutoPlay()
        }

        timerManager.interactionResetWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func cancelCarouselInteractionReset() {
        timerManager.interactionResetWorkItem?.cancel()
        timerManager.interactionResetWorkItem = nil
    }

    private func heroCarouselDragGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                guard heroItems.count > 1, !isCarouselAnimating else { return }

                let horizontalTranslation = value.translation.width
                let verticalTranslation = value.translation.height
                guard abs(horizontalTranslation) > abs(verticalTranslation) else { return }

                if !isCarouselInteracting {
                    cancelCarouselInteractionReset()
                    isCarouselInteracting = true
                    stopCarouselAutoPlay()
                }

                carouselDragOffset = horizontalTranslation
            }
            .onEnded { value in
                guard heroItems.count > 1 else { return }

                let horizontalTranslation = value.translation.width
                let verticalTranslation = value.translation.height
                let isHorizontalDrag = abs(horizontalTranslation) > abs(verticalTranslation)

                guard isHorizontalDrag else {
                    carouselDragOffset = 0
                    scheduleCarouselInteractionReset(after: 0.08)
                    return
                }

                let predictedTranslation = value.predictedEndTranslation.width
                let resolvedTranslation = abs(predictedTranslation) > abs(horizontalTranslation)
                    ? predictedTranslation
                    : horizontalTranslation
                let threshold = width * carouselDragThresholdRatio

                if resolvedTranslation <= -threshold {
                    advanceCarousel(by: 1)
                } else if resolvedTranslation >= threshold {
                    advanceCarousel(by: -1)
                } else {
                    withAnimation(.easeInOut(duration: carouselPageSnapDuration)) {
                        carouselDragOffset = 0
                    }
                }

                scheduleCarouselInteractionReset(after: carouselPageSnapDuration + 0.08)
            }
    }
}

private struct HeroSlide: View {
    let item: HeroItem
    let isCurrent: Bool
    let width: CGFloat
    let height: CGFloat

    @State private var imageLoadFailed = false
    /// Pixiv 原图层加载失败时，若当前是 img-original 先降级到 master1200；仍失败再隐藏顶层保留打底小图。
    @State private var hdLayerFailed = false
    @State private var fallbackToMaster1200 = false

    private var palette: HeroDrivenPalette {
        switch item {
        case .wallpaper(let w): return HeroDrivenPalette(wallpaper: w)
        case .media: return HeroDrivenPalette(wallpaper: nil)
        }
    }

    private var imageURL: URL? {
        item.imageURL
    }

    /// Pixiv 排行接口只给缩略图：先用缩略图即时打底，
    /// ViewModel 解析出 `img-original` 原图后高清层按 Retina 视口像素原地淡入升级；
    /// 非 Pixiv 源 path 即全分辨率，走单层原逻辑。
    private var isPixivHero: Bool {
        if case .wallpaper(let w) = item {
            return w.source == "pixiv" || w.id.hasPrefix("pixiv_")
        }
        return false
    }

    private var baseImageURL: URL? {
        isPixivHero ? (item.thumbnailURL ?? imageURL) : imageURL
    }

    private var pixivMasterFallbackURL: URL? {
        guard isPixivHero,
              let base = baseImageURL?.absoluteString,
              let master = PixivService.masterPreviewURL(from: base) else { return nil }
        return URL(string: master)
    }

    private var hdImageURL: URL? {
        guard isPixivHero, let full = imageURL, full != baseImageURL else { return nil }
        if fallbackToMaster1200,
           PixivService.isConfirmedOriginalURL(full.absoluteString),
           let master = pixivMasterFallbackURL,
           master != full {
            return master
        }
        return full
    }

    private var heroDownsampleSize: CGSize {
        CGSize(width: max(width, 64), height: max(height, 64))
    }

    private var heroDisplayScale: CGFloat {
        NSScreen.main?.backingScaleFactor ?? 2
    }

    var body: some View {
        ZStack {
            if imageLoadFailed {
                // 加载失败时摘掉转圈占位符，避免 repeatForever 动画常驻空转
                heroPlaceholder(showsProgress: false)
            } else {
                KFImage(baseImageURL)
                    .cacheOriginalImage()
                    .fade(duration: 0.25)
                    .placeholder { _ in
                        heroPlaceholder(showsProgress: isCurrent)
                    }
                    .retry(maxCount: 2, interval: .seconds(2))
                    .onFailure { err in
                        AppLogger.error(.general, "[AnimTracker] hero image failed url=\(baseImageURL?.absoluteString.prefix(120) ?? "nil") err=\(err.localizedDescription)")
                        imageLoadFailed = true
                    }
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
            }

            if let hdURL = hdImageURL, !hdLayerFailed {
                KFImage(hdURL)
                    .setProcessor(DownsamplingImageProcessor(size: heroDownsampleSize))
                    .scaleFactor(heroDisplayScale)
                    .cacheOriginalImage()
                    .fade(duration: 0.25)
                    .placeholder { _ in Color.clear }
                    .retry(maxCount: 2, interval: .seconds(2))
                    .onFailure { _ in
                        if !fallbackToMaster1200,
                           PixivService.isConfirmedOriginalURL(hdURL.absoluteString),
                           pixivMasterFallbackURL != nil {
                            fallbackToMaster1200 = true
                        } else {
                            // 原图与 master1200 均失败时保留打底小图，不露失败占位
                            hdLayerFailed = true
                        }
                    }
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
                    .id(hdURL.absoluteString)
            }

            if isCurrent, let videoURL = item.previewVideoURL {
                LoopingVideoBackgroundView(
                    url: videoURL,
                    isMuted: true,
                    onReady: nil
                )
                .frame(width: width, height: height)
            }
        }
        .onChange(of: imageURL) { _ in
            imageLoadFailed = false
            hdLayerFailed = false
            fallbackToMaster1200 = false
        }
    }

    private func heroPlaceholder(showsProgress: Bool) -> some View {

        return ZStack {
            Rectangle()
                .fill(
                    LinearGradient(
                        colors: [
                            Color(hex: "2a2a4a"),
                            Color(hex: "1a1a2e"),
                            Color(hex: "0f0f1a")
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

            Rectangle()
                .fill(.regularMaterial)
                .opacity(0.15)

            Group {
                if showsProgress {
                    CustomProgressView(tint: .white, trackerTag: "HomeHeroPlaceholder")
                } else {
                    Image(systemName: "photo.fill")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(.white.opacity(0.72))
                }
            }
        }
        .frame(width: width, height: height)
        .overlay(heroLightOverlay)
    }

    private var heroLightOverlay: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color.clear,
                    Color.black.opacity(0.1),
                    Color.black.opacity(0.48)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            LinearGradient(
                colors: [
                    Color.black.opacity(0.32),
                    Color.clear,
                    Color.black.opacity(0.14)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )

            RadialGradient(
                colors: [
                    Color.clear,
                    Color.clear,
                    Color.black.opacity(0.26)
                ],
                center: .bottomLeading,
                startRadius: 40,
                endRadius: 520
            )
        }
    }
}

private struct HeroCaptionPanel: View {
    /// nil = 数据未就绪的骨架占位（半透明、禁点，由 heroCaptionLayer 控制），
    /// 常驻挂载保证 homeHeroActions 锚点在导览开播时始终已登记。
    let heroItem: HeroItem?
    let isFavorite: Bool
    let onOpen: () -> Void
    let onFavorite: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(heroEyebrow)
                .font(.system(size: 13, weight: .bold))
                .tracking(1.6)
                .foregroundStyle(.white.opacity(0.72))

            Text(heroTitle)
                .font(.system(size: 46, weight: .bold, design: .serif))
                .foregroundStyle(.white)
                .lineLimit(2)

            HeroMetaLine(items: heroMetadata)

            HStack(spacing: 12) {
                HeroActionButton(
                    title: t("viewWallpaper"),
                    systemImage: "play.fill",
                    prominence: .primary,
                    action: onOpen
                )

                if heroItem == nil || isWallpaperSlide {
                    HeroActionButton(
                        title: heroFavoriteCount,
                        systemImage: isFavorite ? "heart.fill" : "heart",
                        iconColor: isFavorite ? Color(hex: "FF5A7D") : nil,
                        prominence: .secondary,
                        action: onFavorite
                    )
                }
            }
            .glassContainer(spacing: 12)
            .environment(\.colorScheme, .dark)
            .guideAnchor(.homeHeroActions)
        }
    }

    /// nil（骨架占位）按静态壁纸展示双按钮，保证锚点区域稳定。
    private var isWallpaperSlide: Bool {
        if case .wallpaper = heroItem { return true }
        return false
    }

    private var heroTitle: String {
        switch heroItem {
        case .wallpaper(let w):
            if let primary = w.tags?.first(where: { !$0.name.isEmpty })?.name {
                return beautifyTitle(primary)
            }
            if let secondary = w.tags?.dropFirst().first(where: { !$0.name.isEmpty })?.name {
                return beautifyTitle(secondary)
            }
            return "Wallhaven \(w.id)"
        case .media(let m):
            return m.title
        case nil:
            return "WaifuX"
        }
    }

    private var heroEyebrow: String {
        switch heroItem {
        case .wallpaper(let w):
            if let tag = w.tags?.first(where: { !$0.name.isEmpty })?.name {
                return beautifyTitle(tag).uppercased()
            }
            return categoryDisplayName.uppercased()
        case .media(let m):
            return (m.tags.first ?? m.sourceName).uppercased()
        case nil:
            return t("featured").uppercased()
        }
    }

    private var heroMetadata: [String] {
        switch heroItem {
        case .wallpaper(let w):
            return [
                w.resolution,
                categoryDisplayName,
                fileSizeText(for: w),
                fileTypeText(for: w)
            ].filter { !$0.isEmpty }
        case .media(let m):
            return [
                m.resolutionLabel,
                m.sourceName,
                m.durationLabel ?? ""
            ].filter { !$0.isEmpty }
        case nil:
            return []
        }
    }

    private var heroFavoriteCount: String {
        switch heroItem {
        case .wallpaper(let w): return "\(w.favorites)"
        case .media: return "0"
        case nil: return "0"
        }
    }

    private var categoryDisplayName: String {
        switch heroItem {
        case .wallpaper(let w):
            switch w.category.lowercased() {
            case "general":
                return t("featured")
            case "anime":
                return t("filter.anime")
            case "people":
                return t("filter.people")
            default:
                return w.category.capitalized
            }
        case .media(let m):
            return m.sourceName
        case nil:
            return t("featured")
        }
    }

    private func fileSizeText(for wallpaper: Wallpaper) -> String {
        guard let fileSize = wallpaper.fileSize else { return "" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(fileSize))
    }

    private func fileTypeText(for wallpaper: Wallpaper) -> String {
        guard let fileType = wallpaper.fileType, !fileType.isEmpty else { return "" }
        return fileType.replacingOccurrences(of: "image/", with: "").uppercased()
    }

    private func beautifyTitle(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .split(separator: " ")
            .map { chunk in
                let word = String(chunk)
                if word.count <= 3 {
                    return word.uppercased()
                }
                return word.prefix(1).uppercased() + word.dropFirst().lowercased()
            }
            .joined(separator: " ")
    }
}

private struct HeroMetaLine: View {
    let items: [String]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    metaLabel(text: item, isLast: index == items.count - 1)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    ForEach(Array(items.prefix(2).enumerated()), id: \.offset) { index, item in
                        metaLabel(text: item, isLast: index == min(items.prefix(2).count - 1, 1))
                    }
                }

                HStack(spacing: 8) {
                    ForEach(Array(items.dropFirst(2).enumerated()), id: \.offset) { index, item in
                        metaLabel(text: item, isLast: index == items.dropFirst(2).count - 1)
                    }
                }
            }
        }
    }

    private func metaLabel(text: String, isLast: Bool) -> some View {
        HStack(spacing: 8) {
            Text(text)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.76))
                .lineLimit(1)

            if !isLast {
                Circle()
                    .fill(Color.white.opacity(0.26))
                    .frame(width: 3.5, height: 3.5)
            }
        }
    }
}

private struct HeroActionButton: View {
    enum Prominence {
        case primary
        case secondary
    }

    let title: String
    let systemImage: String
    var iconColor: Color?
    let prominence: Prominence
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(iconColor ?? .white)

                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 18)
            .frame(height: 44)
            .detailGlassCapsuleChrome(
                tint: prominence == .primary
                    ? LiquidGlassColors.primaryPink.opacity(isHovered ? 0.24 : 0.16)
                    : homeHeroGlassTint(isHovered: isHovered),
                level: prominence == .primary ? .max : .prominent
            )
        }
        .buttonStyle(.plain)
        .contentShape(Capsule(style: .continuous))
        .scaleEffect(isHovered ? 1.02 : 1.0)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.16)) {
                isHovered = hovering
            }
        }
    }
}

private struct HeroPaginationDots: View {
    let count: Int
    let currentIndex: Int
    let onSelect: (Int) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { index in
                Circle()
                    .fill(index == currentIndex ? Color.white : Color.white.opacity(0.32))
                    .frame(width: index == currentIndex ? 9 : 7, height: index == currentIndex ? 9 : 7)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onSelect(index)
                    }
            }
        }
    }
}

private struct HomeShelfSection: View {
    let title: String
    let wallpapers: [Wallpaper]
    let favoriteIDs: Set<Wallpaper.ID>
    let atmospherePrimary: Color
    let atmosphereSecondary: Color
    let onSelect: (Wallpaper) -> Void
    let onSeeAll: () -> Void
    var skeletonTimedOut: Bool = false
    @Environment(\.themeColors) private var colors
    @State private var isSeeAllHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(colors.textPrimary)

                HomeSectionSeeAllButton(
                    isHovered: $isSeeAllHovered,
                    action: onSeeAll
                )

                Spacer()
            }

            if wallpapers.isEmpty {
                if !skeletonTimedOut {
                    HorizontalScrollSkeleton(
                        primaryColor: atmospherePrimary.opacity(0.12),
                        secondaryColor: atmosphereSecondary.opacity(0.08)
                    )
                    .frame(height: 158)
                } else {
                    HomeShelfEmptyFallback()
                        .frame(height: 158)
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 18) {
                        ForEach(wallpapers) { wallpaper in
                            HomeShelfCard(
                                wallpaper: wallpaper,
                                isFavorite: favoriteIDs.contains(wallpaper.id),
                                onTap: { onSelect(wallpaper) }
                            )
                            .onAppear {
                                guard let index = wallpapers.firstIndex(where: { $0.id == wallpaper.id }) else { return }
                                let urls = (index + 1..<(index + 4))
                                    .filter { $0 < wallpapers.count }
                                    .compactMap { wallpapers[$0].thumbURL }
                                ForegroundPrefetchManager.shared.start(
                                    urls: urls,
                                    namespace: HomePrefetchNamespace.wallpaperShelf
                                )
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(height: 158)
            }
        }
    }
}

struct HomeShelfCard: View {
    let wallpaper: Wallpaper
    let isFavorite: Bool
    let onTap: () -> Void

    @State private var isHovered = false

    private let cardSize = CGSize(width: 278, height: 158)

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .topLeading) {
                KFImage(wallpaper.thumbURL)
                    .fade(duration: 0.3)
                    .placeholder { _ in
                        // 静态占位：不用 SkeletonCard（shimmer），缩略图加载失败也不会常驻动画
                        Rectangle()
                            .fill(Color.white.opacity(0.06))
                    }
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                .frame(width: cardSize.width, height: cardSize.height)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        tagChip(text: wallpaper.categoryDisplayName)
                        tagChip(text: wallpaper.purityDisplayName)
                    }

                    if let primaryColorHex = wallpaper.primaryColorHex {
                        colorChip(hex: primaryColorHex)
                    }
                }
                .padding(12)

                VStack {
                    Spacer()

                    HStack(alignment: .bottom, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(wallpaper.primaryTagName ?? wallpaper.categoryDisplayName)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white.opacity(0.94))
                                .lineLimit(1)

                            Text(wallpaper.resolution)
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.72))
                        }

                        Spacer()

                        HStack(spacing: 8) {
                            statLabel(
                                systemImage: isFavorite ? "heart.fill" : "heart",
                                value: compactNumber(wallpaper.favorites),
                                tint: isFavorite ? Color(hex: "FF5A7D") : .white.opacity(0.7)
                            )
                            statLabel(systemImage: "eye.fill", value: compactNumber(wallpaper.views), tint: .white.opacity(0.7))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        LinearGradient(
                            colors: [
                                Color.clear,
                                Color.black.opacity(0.28),
                                Color.black.opacity(0.7)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
            }
            .frame(width: cardSize.width, height: cardSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.white.opacity(isHovered ? 0.22 : 0.1), lineWidth: 1)
            )
            .scaleEffect(isHovered ? 1.015 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                isHovered = hovering
            }
        }
    }

    private func tagChip(text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.34))
            .clipShape(Capsule())
    }

    private func colorChip(hex: String) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Color(hex: "#\(hex)"))
                .frame(width: 8, height: 8)
                .overlay(
                    Circle()
                        .stroke(Color.white.opacity(0.24), lineWidth: 0.5)
                )

            Text("#\(hex)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.88))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.34))
        .clipShape(Capsule())
    }

    private func statLabel(systemImage: String, value: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .bold))
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
        }
        .foregroundStyle(tint)
    }

    private func compactNumber(_ value: Int) -> String {
        if value >= 1_000_000 {
            return String(format: "%.1fM", Double(value) / 1_000_000)
        }
        if value >= 1_000 {
            return String(format: "%.1fK", Double(value) / 1_000)
        }
        return "\(value)"
    }
}

private struct HeroEdgeButton: View {
    enum Direction {
        case previous
        case next

        var iconName: String {
            switch self {
            case .previous:
                return "chevron.left"
            case .next:
                return "chevron.right"
            }
        }
    }

    let direction: Direction
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: direction.iconName)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white.opacity(isHovered ? 0.98 : 0.88))
                .frame(width: 46, height: 46)
                .contentShape(Circle())
                .detailGlassCircleChrome(
                    tint: homeHeroGlassTint(isHovered: isHovered),
                    level: .max
                )
        }
        .buttonStyle(HeroEdgePressButtonStyle())
        .frame(width: 66, height: 66)
        .contentShape(Circle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.16)) {
                isHovered = hovering
            }
        }
    }
}

private func homeHeroGlassTint(isHovered: Bool) -> Color {
    Color.black.opacity(isHovered ? 0.40 : 0.30)
}

private struct HeroEdgePressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}

private struct HomeShelfDeckBackground: View {
    let palette: HeroDrivenPalette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 34, style: .continuous)

        ZStack {
            shape
                .fill(
                    LinearGradient(
                        colors: [
                            palette.surfaceTop,
                            palette.surfaceMid,
                            palette.surfaceBottom
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            shape
                .fill(.ultraThinMaterial)
                .opacity(0.72)

            shape
                .fill(
                    RadialGradient(
                        colors: [
                            palette.primary.opacity(0.28),
                            .clear
                        ],
                        center: .topLeading,
                        startRadius: 0,
                        endRadius: 360
                    )
                )

            shape
                .fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.08),
                            Color.white.opacity(0.02),
                            Color.clear
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
        }
    }
}

// MARK: - 首页媒体区域（动态壁纸）
private struct HomeMediaSection: View {
    let title: String
    let mediaItems: [MediaItem]
    let atmospherePrimary: Color
    let atmosphereSecondary: Color
    let onSelect: (MediaItem) -> Void
    let onSeeAll: () -> Void
    var skeletonTimedOut: Bool = false
    @Environment(\.themeColors) private var colors
    @State private var isSeeAllHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(colors.textPrimary)

                HomeSectionSeeAllButton(
                    isHovered: $isSeeAllHovered,
                    action: onSeeAll
                )

                Spacer()
            }

            if mediaItems.isEmpty {
                if !skeletonTimedOut {
                    HorizontalScrollSkeleton(
                        primaryColor: atmospherePrimary.opacity(0.12),
                        secondaryColor: atmosphereSecondary.opacity(0.08)
                    )
                    .frame(height: 158)
                } else {
                    HomeShelfEmptyFallback()
                        .frame(height: 158)
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 18) {
                        ForEach(mediaItems) { item in
                            HomeMediaCard(
                                item: item,
                                onTap: { onSelect(item) }
                            )
                            .onAppear {
                                guard let index = mediaItems.firstIndex(where: { $0.id == item.id }) else { return }
                                let urls = (index + 1..<(index + 4))
                                    .filter { $0 < mediaItems.count }
                                    .map { mediaItems[$0].coverImageURL }
                                ForegroundPrefetchManager.shared.start(
                                    urls: urls,
                                    namespace: HomePrefetchNamespace.mediaShelf
                                )
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(height: 158)
            }
        }
    }
}

/// Stable hit target for the small trailing button used by home shelves.
/// The hit shape lives inside the Button label so it remains reliable in a ScrollView.
private struct HomeSectionSeeAllButton: View {
    @Binding var isHovered: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(isHovered ? .white : .white.opacity(0.54))
                .frame(width: 22, height: 22)
                .detailGlassCircleChrome(
                    tint: homeHeroGlassTint(isHovered: isHovered),
                    level: .max
                )
                // Keep the larger hit target while keeping the visual control compact.
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(t("view.all"))
        .accessibilityLabel(Text(t("view.all")))
    }
}

private struct HomeMediaCard: View {
    let item: MediaItem
    let onTap: () -> Void

    @State private var isHovered = false

    private let cardSize = CGSize(width: 278, height: 158)

    var body: some View {
        Button(action: onTap) {
            ZStack {
                // 背景图（底层色块 + 失败占位由 KFMediaCoverImage 统一处理）
                KFMediaCoverImage(
                    url: item.coverImageURL,
                    animated: item.shouldRenderThumbnailAsAnimatedImage,
                    downsampleSize: CGSize(width: cardSize.width * 2, height: cardSize.height * 2),
                    fadeDuration: 0.3,
                    loadFinished: nil,
                    layoutSize: cardSize,
                    playAnimatedImage: true,
                    isVisible: true,
                    animateOnHoverOnly: true,
                    isHovered: isHovered
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // 渐变遮罩
                LinearGradient(
                    colors: [
                        Color.clear,
                        Color.black.opacity(0.1),
                        Color.black.opacity(0.4)
                    ],
                    startPoint: .center,
                    endPoint: .bottom
                )

                // 顶部标签
                VStack {
                    HStack {
                        Text(t("aspect.dynamic"))
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 10)
                            .frame(height: 24)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color(hex: "20C1FF").opacity(0.7))
                            )

                        Spacer()

                        Text(item.resolutionLabel)
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 10)
                            .frame(height: 24)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color.black.opacity(0.4))
                            )
                    }
                    .padding(12)

                    Spacer()
                }
            }
            .frame(width: cardSize.width, height: cardSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.white.opacity(isHovered ? 0.22 : 0.1), lineWidth: 1)
            )
            .scaleEffect(isHovered ? 1.015 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                isHovered = hovering
            }
        }
    }
}

// MARK: - 首页轮播背景氛围控制器

/// 从轮播图缩略图采样下半部分颜色，用于首页背景渐变
@MainActor
final class HomeAtmosphereController: ObservableObject {
    @Published private(set) var primary: Color = Color(hex: "5A7CFF")
    @Published private(set) var secondary: Color = Color(hex: "8A5CFF")
    @Published private(set) var tertiary: Color = Color(hex: "20C1FF")
    @Published private(set) var referenceImage: NSImage?

    private var loadTask: Task<Void, Never>?
    private var activeWallpaperID: String?

    static let fallback = HomeAtmosphereController()

    func updateWallpaper(_ wallpaper: Wallpaper?) {
        updateHeroItem(wallpaper.map { .wallpaper($0) })
    }

    fileprivate func updateHeroItem(_ item: HeroItem?) {
        guard let item = item else {
            resetToFallback()
            return
        }

        let key = item.id
        if key == activeWallpaperID, referenceImage != nil {
            return
        }
        activeWallpaperID = key

        loadTask?.cancel()
        loadTask = nil
        referenceImage = nil

        let url: URL?
        switch item {
        case .wallpaper(let w):
            url = w.thumbURL ?? w.smallThumbURL
        case .media(let m):
            url = m.coverImageURL
        }
        guard let url = url else { return }

        loadTask = Task {
            let result = try? await KingfisherManager.shared.retrieveImage(with: .network(url))
            guard !Task.isCancelled, let image = result?.image else { return }

            let processed = await Task.detached(priority: .userInitiated) {
                let small = image.constrainedForAtmosphereBackdrop()
                let sampledColors = ExploreImageColorSampler.triplet(from: small)
                return (small, sampledColors)
            }.value

            guard !Task.isCancelled else { return }

            await MainActor.run {
                self.referenceImage = processed.0
                if let (c1, c2, c3) = processed.1 {
                    withAnimation(.easeInOut(duration: 0.75)) {
                        self.primary = c1
                        self.secondary = c2
                        self.tertiary = c3
                    }
                }
            }
        }
    }

    func resetToFallback() {
        loadTask?.cancel()
        loadTask = nil
        referenceImage = nil
        activeWallpaperID = nil
        primary = Color(hex: "5A7CFF")
        secondary = Color(hex: "8A5CFF")
        tertiary = Color(hex: "20C1FF")
    }

    /// 切到其他 tab 时暂停后台任务（保留当前颜色，只取消未完成的加载）
    func pause() {
        loadTask?.cancel()
        loadTask = nil
    }
}

// MARK: - 首页加载失败静态占位（无动画）
/// 数据源不可达（如 wallhaven 直连超时）时替代骨架屏：
/// shimmer repeatForever 永挂会每帧驱动主窗口全量重排，是后台 CPU 空烧的根因。
private struct HomeLoadFailedFallback: View {
    let width: CGFloat
    let height: CGFloat
    let onRetry: () -> Void

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(hex: "2a2a4a"),
                    Color(hex: "1a1a2e"),
                    Color(hex: "0f0f1a")
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .overlay(
                LinearGradient(
                    colors: [Color.clear, Color.black.opacity(0.35)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )

            VStack(spacing: 12) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.white.opacity(0.5))
                Text(t("首页内容加载失败，请检查网络"))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                Button(action: onRetry) {
                    Text(t("ruleMarket.retry"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.16)))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: width, height: height)
    }
}

/// shelf 加载失败静态占位（无动画）
private struct HomeShelfEmptyFallback: View {
    @Environment(\.themeColors) private var colors

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(colors.controlFill)
            Text(t("error.empty.title"))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(colors.textTertiary)
        }
        .frame(maxWidth: .infinity)
    }
}
