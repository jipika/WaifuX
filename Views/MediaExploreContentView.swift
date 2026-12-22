import SwiftUI
import AppKit
import Kingfisher
@preconcurrency import Translation

private struct MediaExploreHeaderHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

/// Header 区域滚轮捕获：鼠标在筛选/搜索上也能驱动两阶段滚动（header 收起 → 网格滚动）。
/// 只接管 `scrollWheel`，`hitTest` 返回 nil 不挡 chip / Menu / 输入框。
/// 与壁纸探索页的 WallpaperHeaderScrollWheelCatcher 同构。
private struct MediaHeaderScrollWheelCatcher: NSViewRepresentable {
    /// 向下浏览为正（与 ExploreGridCoordinator 一致）。
    var onScrollDown: (CGFloat) -> Void

    final class HostView: NSView {
        var onScrollDown: ((CGFloat) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            installMonitorIfNeeded()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                removeMonitor()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        deinit {
            MainActor.assumeIsolated {
                removeMonitor()
            }
        }

        private var scrollMonitor: Any?

        private func installMonitorIfNeeded() {
            guard scrollMonitor == nil, window != nil else { return }
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, self.window != nil else { return event }
                let locInWindow = event.locationInWindow
                let locInSelf = self.convert(locInWindow, from: nil)
                guard self.bounds.contains(locInSelf), !self.isHiddenOrHasHiddenAncestor else {
                    return event
                }
                // 高度已收为 0 时不拦截
                guard self.bounds.height > 0.5 else { return event }

                let raw = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY * 16
                let scrollDown = -raw
                guard abs(scrollDown) > 0.2 else { return event }

                self.onScrollDown?(scrollDown)
                return nil
            }
        }

        private func removeMonitor() {
            if let monitor = scrollMonitor {
                NSEvent.removeMonitor(monitor)
                scrollMonitor = nil
            }
        }
    }

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        view.onScrollDown = onScrollDown
        return view
    }

    func updateNSView(_ nsView: HostView, context: Context) {
        nsView.onScrollDown = onScrollDown
    }
}

private final class MediaExploreScrollCoordinator: ObservableObject {
    var pendingLoadMoreTask: DispatchWorkItem?
    var wasNearBottom = false

    func cancelPendingWork() {
        pendingLoadMoreTask?.cancel()
        pendingLoadMoreTask = nil
        wasNearBottom = false
    }
}

// MARK: - MediaExploreContentView - 媒体探索页

struct MediaExploreContentView: View {
    @ObservedObject var viewModel: MediaExploreViewModel
    @Binding var selectedMedia: MediaItem?
    var isVisible: Bool = true
    /// 点击时同步交给宿主；不发布源状态，避免整页因捕获封面而失效。
    var onPrepareCardTransition: ((CardTransitionSource?) -> Void)? = nil
    @StateObject private var exploreAtmosphere = ExploreAtmosphereController(wallpaperMode: false)
    @ObservedObject private var arcSettings = ArcBackgroundSettings.shared
    @ObservedObject private var workshopSourceManager = WorkshopSourceManager.shared
    // 注意：VideoWallpaperManager / WallpaperEngineXBridge 不在顶层观察。
    // 它们各有多个 @Published（isPaused/isMuted/volume 等），若顶层观察会导致
    // 视频壁纸暂停/恢复时整个媒体探索页 body 重算。
    // 仅 shouldUseLightweightEffects 依赖它们的播放状态，已下沉到
    // MediaExploreAtmosphereBackground 子视图内自行观察，只重建背景。
    @StateObject private var translationBridge = SearchTranslationBridge()
    @Environment(\.mainTopBarContentPadding) private var mainTopBarContentPadding

    @State private var selectedCategory: MediaCategory = .all
    @State private var selectedHotTag: MediaHotTag?
    @State private var selectedSort: MediaSortOption = .newest
    @State private var searchText = ""
    @State private var isLoadingMore = false
    @State private var isInitialLoading = false
    @State private var isFirstAppearance = true
    @State private var loadMoreFailed = false
    @State private var lastSyncedFirstItemID: String?
    @State private var isApplyingProgrammaticReset = false
    @State private var isSourceMenuHovered = false
    @State private var isVSThemesDeviceMenuHovered = false

    @State private var searchTask: Task<Void, Never>?
    @State private var loadMoreTask: Task<Void, Never>?
    /// loadMore 世代计数器，防止过期 task 覆盖较新 task 的引用或 UI 状态
    @State private var loadMoreGeneration: UInt = 0
    @State private var pendingSearchText: String?
    /// 翻译后的实际搜索词（英文），与 searchText（原始中文）分离
    @State private var mediaSearchQuery: String = ""
    /// loadMore 冷却期，防止 contentSize 增长 → isNearBottom 翻转 → 立即重试的无限级联。
    @State private var loadMoreCooldownUntil: Date? = nil
    @StateObject private var scrollCoordinator = MediaExploreScrollCoordinator()
    // shouldUseLightweightEffects 已下沉到 MediaExploreAtmosphereBackground 子视图，
    // 该子视图自行观察 VideoWallpaperManager / WallpaperEngineXBridge 的播放状态。

    // Grid 控制
    @State private var showScrollToTop: Bool = false

    // MARK: - AppKit 网格（NSCollectionView 自滚动，与壁纸探索页同构）
    /// 收藏等"内容变化但数量不变"时递增，强制重配可见 cell。
    @State private var gridReloadToken: Int = 0
    /// 换源/搜索等整表替换 feed 时递增（数量可能恰好不变，仅靠 itemCount 差异检测不到）。
    @State private var gridContentRefreshToken: Int = 0
    /// 窗口/tab 切回时强制 AppKit 重布局。
    @State private var gridLayoutRefreshToken: Int = 0
    /// 外部递增时滚回网格顶部。
    @State private var gridScrollToTopToken: Int = 0
    /// header 区域滚轮收完 header 后，把余量推给网格的 token。
    @State private var gridScrollBoostToken: Int = 0
    /// 待推给网格的向下滚动量（pt）。
    @State private var gridPendingScrollDown: CGFloat = 0
    /// 展开态 header 的完整高度（由 GeometryReader 测得）。
    @State private var measuredFullHeaderHeight: CGFloat = 0
    /// 已随滚动消耗的 header 高度。0 = 完全展开，== fullHeight 时完全消失。
    @State private var headerConsumedHeight: CGFloat = 0

    // Workshop 筛选
    @State private var selectedWorkshopTags: Set<WorkshopSourceManager.WorkshopTag> = []
    @State private var selectedWorkshopType: WorkshopSourceManager.WorkshopTypeFilter = .all
    @State private var selectedWorkshopContentLevel: WorkshopSourceManager.WorkshopContentLevel? = .everyone
    @State private var selectedWorkshopResolution: WorkshopSourceManager.WorkshopResolution? = nil
    @State private var selectedWorkshopSort: WorkshopSortOption = .trendWeek
    @State private var showWorkshopURLSheet = false
    @State private var workshopURLInput = ""
    @State private var isResolvingWorkshopURL = false
    @State private var workshopURLError: String?

    // Wallsflow 筛选
    @State private var selectedWallsflowCategorySlug: String = "live-wallpapers"
    @State private var selectedVSThemesCategorySlug: String? = nil
    @State private var selectedVSThemesSort: VSThemesParser.Sort = .relevance
    @State private var selectedVSThemesMobileSort: VSThemesParser.MobileSort = .all

    // LiveWallpapers4Free 筛选（nil = 全部）
    @State private var selectedLiveWallpapers4FreeCategoryID: Int? = nil

    // Dynamic Wallpaper (DongTai) 筛选
    @State private var selectedDongTaiCategories: Set<DynamicWallpaperCategory> = []
    @State private var selectedDongTaiListType: DynamicWallpaperListType = .all
    @State private var selectedDongTaiSort: DynamicWallpaperSortOption = .newest
    @State private var dongtaiFilterAudio: Bool? = nil
    @State private var dongtaiFilterFourK: Bool? = nil
    private var workshopService: WorkshopService {
        WorkshopService.shared
    }

    var body: some View {
        // 性能测量：开启 PERF_TRACE 编译标记后，会在控制台打印触发本 body 的属性来源
        #if PERF_TRACE
        let _ = Self._printChanges()
        #endif
        GeometryReader { geometry in
            let gridContentWidth = max(0, geometry.size.width - 56)

            ZStack {
                if arcSettings.compactMode {
                    arcSettings.compactBackground
                        .ignoresSafeArea()
                } else {
                    // 背景渲染下沉到独立子视图：它自行观察 VideoWallpaperManager /
                    // WallpaperEngineXBridge 的播放状态以决定 lightweight，
                    // 视频壁纸暂停/恢复只重建此背景，不触发整个媒体探索页 body 重算。
                    MediaExploreAtmosphereBackground(
                        tint: exploreAtmosphere.tint,
                        referenceImage: exploreAtmosphere.referenceImage,
                        isLightMode: arcSettings.isLightMode,
                        dotGridOpacity: arcSettings.dotGridOpacity,
                        grainIntensity: arcSettings.exploreGrainMedia
                    )
                    .ignoresSafeArea()
                }

                ZStack {
                    contentArea(
                        gridContentWidth: gridContentWidth,
                        fullWidth: geometry.size.width,
                        viewportHeight: geometry.size.height
                    )
                        .frame(width: geometry.size.width, alignment: .leading)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .environment(\.explorePageAtmosphereTint, exploreAtmosphere.tint)
                        .environment(\.arcIsLightMode, arcSettings.isLightMode)
                        .disabled(isInitialLoading)

                    bottomLoadingOverlay

                    scrollToTopButton
                }
            }
        }
        // 链接弹窗走应用内玻璃 overlay（同 DisplaySelector），原生 glassEffect 可采样页面内容
        .overlay {
            if showWorkshopURLSheet {
                GlassOverlayCardShell(backdropTapToDismiss: { showWorkshopURLSheet = false }) {
                    WorkshopURLInputSheet(
                        urlInput: $workshopURLInput,
                        errorMessage: workshopURLError,
                        isLoading: isResolvingWorkshopURL,
                        onSubmit: { handleWorkshopURLSubmit() },
                        onDismiss: { showWorkshopURLSheet = false },
                        title: t("通过链接打开壁纸"),
                        placeholder: t("粘贴壁纸链接..."),
                        supportedFormatsHint: t("支持格式：steamcommunity.com/sharedfiles/filedetails/?id=1234567890、vsthemes.org/en/wallpapers/…、motionbgs.com/xxx、livewallpapers4free.com/xxx、wallsflow.com/…/数字-slug.html，或动态桌面 OSS 视频直链")
                    )
                }
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showWorkshopURLSheet)
        .onAppear {
            if isFirstAppearance {
                Task { await performFirstAppearanceLoad() }
            } else {
                Task { await handleInitialLoad() }
            }
        }
        .onChange(of: isVisible) { _, visible in
            if !visible {
                cancelTasks()
                exploreAtmosphere.pause()
            } else {
                // 恢复可见时复位 isLoadingMore，防止之前 task 被取消后状态卡死
                isLoadingMore = false
                _ = viewModel.restoreExploreFeedIfNeededAfterDetailReturn()
                syncAtmosphereIfNeeded()
                // tab 切回时让 AppKit 网格主动补一次布局
                gridLayoutRefreshToken &+= 1
            }
        }
        .onChange(of: arcSettings.isLightMode) { _, _ in
            gridReloadToken &+= 1
        }
        .onChange(of: selectedHotTag) { _, _ in handleFilterChange() }
        .onChange(of: selectedWorkshopSort) { _, _ in handleWorkshopSortChange() }
        .onChange(of: selectedDongTaiSort) { _, _ in handleDongTaiSortChange() }
        .onChange(of: selectedVSThemesSort) { _, newValue in
            guard !isApplyingProgrammaticReset else { return }
            guard workshopSourceManager.activeSource == .vsthemes else { return }
            prepareForFeedReplacement()
            viewModel.setVSThemesSort(newValue)
        }
        .onChange(of: selectedVSThemesMobileSort) { _, newValue in
            guard !isApplyingProgrammaticReset else { return }
            guard workshopSourceManager.activeSource == .vsthemes else { return }
            prepareForFeedReplacement()
            viewModel.setVSThemesMobileSort(newValue)
        }
        .onChange(of: searchText) { _, newValue in
            translationBridge.detectLanguage(for: newValue)
            handleFilterChange()
        }
        .onReceive(translationBridge.$translationCompleted) { _ in
            handleTranslationCompleted()
        }
        .onChange(of: viewModel.isLoading) { _, newValue in
            if newValue {
                // 加载开始时自动刷新
            } else {
                // 首屏/重刷结束时解除可能残留的触底防重标志，避免加载中滚到底后卡死分页
                scrollCoordinator.wasNearBottom = false
                syncAtmosphereIfNeeded()
            }
        }
        // ❌ 已移除 libraryContentRevision 的空 onChange，收藏状态改为视图直接读取
        // viewModel.favoriteIDSet，无需 @State 中间赋值引发 body 重算。
        .onChange(of: viewModel.items.count) { _, newCount in
            if newCount != 0 {
                // 数据从 0→N（切换源后新数据到达）时同步大气层背景
                syncAtmosphereIfNeeded()
            }
            if newCount > 60 { showScrollToTop = true }
        }
        // 首项变化（如同数量 24→24 重置/切分类/切排序）也同步更新大气层氛围与网格状态
        .onChange(of: viewModel.items.first?.id) { _, newFirstID in
            if newFirstID != nil {
                syncAtmosphereIfNeeded()
            }
        }
        // 收藏集合变化：数量不变，递增 reloadToken 让 AppKit 重配可见 cell
        .onChange(of: viewModel.favoriteIDSet) { _, _ in
            gridReloadToken &+= 1
        }
        // 整表替换 feed（换源/搜索/筛选）但数量恰好相同时，强制重配可见 cell
        .onChange(of: gridContentRefreshToken) { _, _ in
            gridReloadToken &+= 1
        }
        // 动态桌面远端数据热更新后，即便首屏数量不变也强制刷新可见 cell
        .onChange(of: viewModel.dongtaiDatasetRevision) { _, _ in
            gridContentRefreshToken &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .workshopSourceChanged)) { _ in
            handleSourceChange()
        }
    }

    @ViewBuilder
    private func contentArea(gridContentWidth: CGFloat, fullWidth: CGFloat, viewportHeight: CGFloat) -> some View {
        if viewModel.items.isEmpty {
            legacyScrollContent(gridContentWidth: gridContentWidth) {
                Group {
                    if isMediaLoadingState {
                        loadingState
                    } else {
                        emptyState
                    }
                }
                .transition(.opacity.animation(.easeInOut(duration: 0.3)))
            }
        } else {
            // ⚠️ 关键架构（与壁纸探索页同构，2026-09 迁移）：
            // 旧 SwiftUI ScrollView + LazyVGrid 在快速滚动时每帧 mount/unmount 大量
            // SwiftUI 卡片视图（含 KFImage/NSView 桥接），是媒体页滚动比壁纸页卡的主因。
            // 网格改用 AppKit NSCollectionView 自滚动 + cell 真复用（ExploreGridContainer），
            // header 保持 SwiftUI 可折叠（滚轮两阶段：先收 header 再滚网格）。
            exploreScrollContent(
                gridContentWidth: gridContentWidth,
                fullWidth: fullWidth,
                viewportHeight: viewportHeight
            )
        }
    }

    // MARK: - AppKit 网格 + 可折叠 header

    private func exploreScrollContent(gridContentWidth: CGFloat, fullWidth: CGFloat, viewportHeight: CGFloat) -> some View {
        // bottomLoadingOverlay / scrollToTopButton 由 body 的外层 ZStack 统一叠加
        VStack(alignment: .leading, spacing: 0) {
            collapsibleMediaHeader
                .padding(.horizontal, 28)
                .frame(width: fullWidth, alignment: .leading)
                .environment(\.explorePageAtmosphereTint, exploreAtmosphere.tint)
                .environment(\.arcIsLightMode, arcSettings.isLightMode)

            mediaGridContainer(contentWidth: gridContentWidth)
                .padding(.horizontal, 28)
                // 收起后网格顶到窗口最上沿，内容从 tabs 浮层下穿过
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: fullWidth, height: viewportHeight, alignment: .top)
    }

    /// 随网格滚动 1:1 上移挤出的 header（alignment.bottom 裁顶保底，同壁纸探索页）。
    private var collapsibleMediaHeader: some View {
        let fullHeight = max(measuredFullHeaderHeight, 0)
        let consumed: CGFloat = {
            guard fullHeight > 1, !viewModel.items.isEmpty else { return 0 }
            return min(fullHeight, max(0, headerConsumedHeight))
        }()
        let isCollapsing = fullHeight > 1 && consumed > 0.5
        let currentHeight: CGFloat = {
            guard fullHeight > 1 else { return 0 }
            if viewModel.items.isEmpty { return fullHeight }
            return max(0, fullHeight - consumed)
        }()

        return headerContent
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: MediaExploreHeaderHeightPreferenceKey.self,
                        value: proxy.size.height
                    )
                }
            )
            .onPreferenceChange(MediaExploreHeaderHeightPreferenceKey.self) { height in
                // 展开时更新；收起中若内容变高（chips 增多）也允许抬上限
                if consumed < 1 || measuredFullHeaderHeight < 1 || height > measuredFullHeaderHeight {
                    updateMeasuredFullHeaderHeight(height)
                }
            }
            // 仅在滚动收起态锁定裁切高度并用 alignment.bottom 裁顶保底；展开态按固有高度当帧排版避免上下漂移。
            .frame(
                maxWidth: .infinity,
                minHeight: isCollapsing ? currentHeight : nil,
                maxHeight: isCollapsing ? currentHeight : nil,
                alignment: .bottom
            )
            .clipped()
            // 鼠标在 header 上也能滚：捕获滚轮走同一套两阶段逻辑；点击仍穿透到控件
            .overlay {
                MediaHeaderScrollWheelCatcher { scrollDown in
                    handleHeaderAreaScrollDown(scrollDown)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
            }
            .allowsHitTesting(!isCollapsing || currentHeight > 0.5)
    }

    private func mediaGridContainer(contentWidth: CGFloat) -> some View {
        // AppKit NSCollectionView 自滚动 + 视口高度。
        // allowsScrolling=true → clipView 等于可见区域，cell 正常复用，不会撑满内存。
        // 壁纸引擎（Steam Workshop）源封面本身是正方形：该源下卡片改用 1:1 封面并多显示一列；
        // VSThemes 移动端为 9:16 竖屏动态壁纸：改用竖屏封面比例并多显示一列。
        let usesSquareCover = workshopSourceManager.activeSource == .wallpaperEngine
        let usesPortraitCover = workshopSourceManager.activeSource == .vsthemes
            && viewModel.vsthemesDeviceKind == .mobile
        let columnCount = (usesSquareCover || usesPortraitCover)
            ? ExploreGridLayout.squareCoverColumnCount(for: contentWidth)
            : ExploreGridLayout.columnCount(for: contentWidth)
        let spacing = ExploreGridLayout.spacing
        let cardWidth = max(1, floor((contentWidth - spacing * CGFloat(columnCount - 1)) / CGFloat(columnCount)))
        // 统一卡片高度（16:10 封面 + 44pt 底栏；壁纸引擎源 1:1；VSThemes 移动端 9:16）
        let coverAspectRatio: CGFloat = {
            if usesPortraitCover { return 9.0 / 16.0 }
            if usesSquareCover { return MediaCardMetrics.squareCoverAspectRatio }
            return MediaCardMetrics.defaultCoverAspectRatio
        }()
        let uniformAspectRatio = MediaItem.effectiveAspectRatio(
            columnWidth: cardWidth,
            coverAspectRatio: coverAspectRatio
        )
        // 一页只生成一次 Set；不要让每个新 Cell 都重复构造同一份收藏索引。
        let favoriteIDSet = viewModel.favoriteIDSet
        let fullHeader = max(measuredFullHeaderHeight, 0)
        let remainingHeader: CGFloat = {
            guard fullHeader > 1, !viewModel.items.isEmpty else { return 0 }
            return max(0, fullHeader - headerConsumedHeight)
        }()
        let consumedHeader: CGFloat = {
            guard fullHeader > 1, !viewModel.items.isEmpty else { return 0 }
            return min(fullHeader, max(0, headerConsumedHeight))
        }()

        return ExploreGridContainer(
            itemCount: { viewModel.items.count },
            aspectRatio: { _ in uniformAspectRatio },
            configureCell: { cell, idx in
                guard idx < viewModel.items.count else { return }
                let media = viewModel.items[idx]
                cell.configure(
                    with: media,
                    isFavorite: favoriteIDSet.contains(media.id)
                )
            },
            cellClass: MediaGridCell.self,
            onSelect: { idx in
                guard viewModel.items.indices.contains(idx) else { return }
                viewModel.preserveExploreFeedForDetailNavigation()
                selectedMedia = viewModel.items[idx]
            },
            onSelectionSource: { idx, source in
                guard isVisible, viewModel.items.indices.contains(idx),
                      let source, source.itemID == viewModel.items[idx].id else {
                    onPrepareCardTransition?(nil)
                    return
                }
                // 所有封面比例均可参与；源只取 cell 已显示的静态 NSImage。
                onPrepareCardTransition?(source)
            },
            selectionItemIdentifier: { idx in
                viewModel.items.indices.contains(idx) ? viewModel.items[idx].id : ""
            },
            onVisibleItemsChange: nil,
            onScrollOffsetChange: { offset in
                handleGridScrollOffset(offset)
            },
            onReachBottom: {
                // header 未收完时不触发 loadMore（网格本应锁顶）
                guard remainingHeader <= 0.5 else { return }
                // 首屏/加载中/无更多页时不锁 wasNearBottom，避免 VSThemes 等流式补扫期间滚到底导致分页永久卡死。
                guard viewModel.hasMorePages,
                      !viewModel.isLoading,
                      !isLoadingMore,
                      !viewModel.isLoadingMore else { return }
                // AppKit 在 near-bottom 时会反复回调；用 wasNearBottom + 冷却防级联。
                if let cooldown = loadMoreCooldownUntil, Date() < cooldown { return }
                guard !scrollCoordinator.wasNearBottom else { return }
                scrollCoordinator.wasNearBottom = true
                scheduleLoadMoreFromScroll()
            },
            scrollToTopToken: gridScrollToTopToken,
            reloadToken: gridReloadToken,
            layoutRefreshToken: gridLayoutRefreshToken,
            allowsScrolling: true,
            onContentHeightChange: nil,
            isVisible: isVisible,
            layoutWidth: contentWidth,
            gridColumnCount: columnCount,
            hoverExpansionAllowance: 0,
            // 底部留触底缓冲，配合 onReachBottom
            contentInsets: NSEdgeInsets(top: 0, left: 0, bottom: 48, right: 0),
            // 两阶段：header 先完全收起，网格再内部滚动
            headerCollapseRemaining: remainingHeader,
            headerCollapseConsumed: consumedHeader,
            onHeaderCollapseDelta: { delta in
                applyHeaderCollapseDelta(delta)
            },
            externalScrollDownToken: gridScrollBoostToken,
            pendingScrollDown: gridPendingScrollDown,
            onPendingScrollDownConsumed: {
                gridPendingScrollDown = 0
            }
        )
    }

    private func handleGridScrollOffset(_ offset: CGFloat) {
        // 回顶按钮：header 已收起或网格已下滚时显示
        let headerCollapsed = measuredFullHeaderHeight > 1
            && headerConsumedHeight >= measuredFullHeaderHeight - 1
        let shouldShow = offset > 300 || headerCollapsed || viewModel.items.count > 60
        if shouldShow != showScrollToTop {
            showScrollToTop = shouldShow
        }
        // 若网格已离开顶部但 header 还没收完，强制补收完（异常恢复）
        if offset > 1, measuredFullHeaderHeight > 1,
           headerConsumedHeight < measuredFullHeaderHeight - 0.5 {
            applyHeaderCollapseDelta(measuredFullHeaderHeight - headerConsumedHeight)
        }
    }

    /// 滚轮驱动 header 收起/展开。`delta > 0` 收起，`< 0` 展开。
    private func applyHeaderCollapseDelta(_ delta: CGFloat) {
        guard !viewModel.items.isEmpty else {
            expandHeaderFully()
            return
        }
        let fullHeight = max(measuredFullHeaderHeight, 0)
        guard fullHeight > 1 else { return }

        let target = min(fullHeight, max(0, (headerConsumedHeight + delta).rounded()))
        guard abs(target - headerConsumedHeight) >= 0.5 else { return }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            headerConsumedHeight = target
        }
        if target >= fullHeight - 0.5 {
            showScrollToTop = true
        } else if target <= 0.5 {
            showScrollToTop = viewModel.items.count > 60
        }
    }

    /// 鼠标在 header 区域滚轮：与网格两阶段逻辑对齐（同壁纸探索页）。
    private func handleHeaderAreaScrollDown(_ scrollDown: CGFloat) {
        guard !viewModel.items.isEmpty else { return }
        let fullHeight = max(measuredFullHeaderHeight, 0)
        guard fullHeight > 1 else { return }

        if scrollDown > 0.2 {
            let remaining = max(0, fullHeight - headerConsumedHeight)
            if remaining > 0.5 {
                let apply = min(remaining, scrollDown)
                applyHeaderCollapseDelta(apply)
                let leftover = scrollDown - apply
                if leftover > 0.5, headerConsumedHeight + apply >= fullHeight - 0.5 {
                    // header 刚收完，余量推网格（通过 token 让 coordinator 执行）
                    requestGridScrollDown(leftover)
                }
            } else {
                requestGridScrollDown(scrollDown)
            }
        } else if scrollDown < -0.2 {
            // 向上：先展开 header；header 已全开时无需处理（网格在顶）
            let consumed = min(fullHeight, max(0, headerConsumedHeight))
            if consumed > 0.5 {
                applyHeaderCollapseDelta(max(-consumed, scrollDown))
            }
        }
    }

    /// 请求网格向下滚一段（header 区域滚轮余量）。
    private func requestGridScrollDown(_ delta: CGFloat) {
        guard delta > 0.5 else { return }
        gridPendingScrollDown += delta
        gridScrollBoostToken &+= 1
    }

    private func updateMeasuredFullHeaderHeight(_ height: CGFloat) {
        guard height > 1 else { return }
        guard abs(height - measuredFullHeaderHeight) > 0.5 else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            measuredFullHeaderHeight = height
            // fullHeight 变矮时，把已消耗量钳回合法范围
            if headerConsumedHeight > height {
                headerConsumedHeight = height
            }
        }
    }

    private func expandHeaderFully() {
        guard headerConsumedHeight != 0 else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            headerConsumedHeight = 0
        }
    }

    /// 仅用于"骨架/空状态"等无网格场景的兜底滚动容器（保留 header）
    private func legacyScrollContent<Content: View>(gridContentWidth: CGFloat, @ViewBuilder body: () -> Content) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                headerStack
                body()
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 48)
        }
        .scrollDisabled(!isVisible)
    }

    private var bottomLoadingOverlay: some View {
        VStack {
            Spacer()
            if loadMoreFailed {
                BottomLoadingFailedCard {
                    triggerLoadMore()
                }
                .padding(.bottom, 60)
            } else if isLoadingMore || (viewModel.isLoadingMore && !viewModel.items.isEmpty) || (viewModel.isLoading && !viewModel.items.isEmpty) {
                BottomLoadingCard(isLoading: true)
                    .padding(.bottom, 60)
            } else if !isLoadingMore && !viewModel.hasMorePages && !viewModel.items.isEmpty {
                BottomNoMoreCard()
                    .padding(.bottom, 60)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private var scrollToTopButton: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                if showScrollToTop {
                    ScrollToTopButton {
                        expandHeaderFully()
                        gridScrollToTopToken &+= 1
                        showScrollToTop = false
                    }
                    .padding(.trailing, 8)
                    .padding(.bottom, 112)
                    .transition(.scale.combined(with: .opacity))
                }
            }
        }
        .animation(.easeInOut(duration: 0.3), value: showScrollToTop)
        .zIndex(1)
    }

    // MARK: - Header

    /// 空态/加载态路径使用的 header（无折叠逻辑，仅测量高度供折叠状态机使用）。
    private var headerStack: some View {
        headerContent
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: MediaExploreHeaderHeightPreferenceKey.self,
                        value: proxy.size.height
                    )
                }
            )
            .onPreferenceChange(MediaExploreHeaderHeightPreferenceKey.self) { height in
                updateMeasuredFullHeaderHeight(height)
            }
    }

    private var headerContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            heroSection
            categorySection
            switch workshopSourceManager.activeSource {
            case .wallpaperEngine:
                filterSection
                workshopTagsSection
                activeFiltersSection
            case .dongtai:
                dongtaiFilterSection
                dongtaiActiveFiltersSection
            case .vsthemes:
                filterSection
                vsthemesActiveFiltersSection
            default:
                EmptyView()
            }
            contentHeader.padding(.top, 12)
        }
        .padding(.top, mainTopBarContentPadding)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.explorePageAtmosphereTint, exploreAtmosphere.tint)
        .environment(\.arcIsLightMode, arcSettings.isLightMode)
    }

    // MARK: - Sections

    @ViewBuilder
    private var heroSection: some View {
        if #available(macOS 15.0, *) {
            TranslationTaskHost(bridge: translationBridge) {
                heroSectionContent
            }
        } else {
            heroSectionContent
        }
    }

    private var heroSectionContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            headerTitle
            searchRow
            if workshopSourceManager.activeSource != .wallpaperEngine
                && workshopSourceManager.activeSource != .dongtai
                && workshopSourceManager.activeSource != .liveWallpapers4Free
                && workshopSourceManager.activeSource != .vsthemes {
                hotTagsRow
            }
        }
        .frame(maxWidth: 700, alignment: .leading)
    }

    private var headerTitle: some View {
        let activeSource = workshopSourceManager.activeSource

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(greetingText)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(arcSettings.secondaryText.opacity(0.85))

                // 源切换 Menu（支持扩展更多源）
                Menu {
                    ForEach(WorkshopSourceManager.SourceType.visibleCases, id: \.self) { source in
                        Button {
                            workshopSourceManager.switchTo(source)
                        } label: {
                            HStack(spacing: 8) {
                                Text(source.displayName)
                                    .font(.system(size: 13, weight: .semibold))
                                if source == activeSource {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .bold))
                                }
                            }
                        }
                    }
                } label: {
                    Text(activeSource.displayName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(arcSettings.primaryText.opacity(isSourceMenuHovered ? 0.92 : 0.78))
                }
                // AppKit 会缓存 Menu 的原生项；源切换后强制用新状态重新构建菜单。
                .id(activeSource)
                .menuStyle(.borderlessButton)
                // macOS 26 下 borderlessButton Menu 会接受提议宽度被拉满；固定为标签固有宽度。
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .liquidGlassSurface(.subtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous), lightweight: true)
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(isSourceMenuHovered ? 0.055 : 0))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(Color.white.opacity(isSourceMenuHovered ? 0.26 : 0.14), lineWidth: 0.5)
                        }
                        .allowsHitTesting(false)
                }
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.15)) {
                        isSourceMenuHovered = hovering
                    }
                }
                .offset(y: 1.5)
                .guideAnchor(.mediaSourceMenu)
                .sourceSwitchTooltip(key: "sourceSwitchHintShown.v1", message: t("sourceSwitchHint"))
                .background {
                    SourceHintIcon()
                        .fixedSize()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .offset(x: 18)
                }
            }

            Text(t("exploreMedia"))
                .font(.system(size: 32, weight: .bold, design: .serif))
                .tracking(-0.5)
                .foregroundStyle(arcSettings.primaryText)
                .lineLimit(1)
        }
    }

    private var searchRow: some View {
        HStack(alignment: .center, spacing: 12) {
            ExploreSearchBar(
                text: $searchText,
                placeholder: t("search.placeholder"),
                tint: exploreAtmosphere.tint.primary,
                onSubmit: { submitSearch() },
                onClear: { searchText = ""; translationBridge.reset(); submitSearch(with: "") },
                translatedText: (workshopSourceManager.activeSource != .wallpaperEngine && workshopSourceManager.activeSource != .dongtai) ? translationBridge.translatedText : nil,
                isTranslating: (workshopSourceManager.activeSource != .wallpaperEngine && workshopSourceManager.activeSource != .dongtai) ? translationBridge.isTranslating : false,
                onDismissTranslation: (workshopSourceManager.activeSource != .wallpaperEngine && workshopSourceManager.activeSource != .dongtai) ? {
                    dismissTranslationAndSearchOriginal()
                } : nil,
                showsTrailingSlot: workshopSourceManager.activeSource == .vsthemes
            ) {
                vsthemesDeviceMenu
            }

            HStack(spacing: 12) {
                WorkshopURLInputButton(tint: exploreAtmosphere.tint.primary) {
                    showWorkshopURLSheet = true
                }

                if !arcSettings.compactMode {
                    ArcBackgroundPanelButton(tint: exploreAtmosphere.tint.primary, grainIntensity: $arcSettings.exploreGrainMedia) {
                        randomizeAtmosphere()
                    }
                }

                ResetFiltersButton(tint: exploreAtmosphere.tint.secondary) {
                    resetAllFilters(reloadData: true)
                }
            }
            .guideAnchor(.mediaActionCircles)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var hotTagsRow: some View {
        motionBGTagsRow
    }

    private var motionBGTagsRow: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(t("hotWallpaper") + ":")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(arcSettings.secondaryText.opacity(0.4))

            ForEach(MediaHotTag.allCases) { tag in
                TagChip(
                    title: tag.title,
                    isSelected: selectedHotTag == tag
                ) {
                    withAnimation(AppFluidMotion.interactiveSpring) {
                        selectedHotTag = selectedHotTag == tag ? nil : tag
                    }
                }
            }
        }
    }

    private func applyWorkshopFilters(query: String? = nil) async {
        prepareForFeedReplacement()
        viewModel.clearItems()

        let tags = selectedWorkshopTags.map { $0.name }
        let searchQuery = query ?? viewModel.workshopSearchQuery
        await viewModel.loadWorkshopWithFilters(
            query: searchQuery,
            tags: tags,
            type: selectedWorkshopType,
            contentLevel: selectedWorkshopContentLevel,
            resolution: selectedWorkshopResolution?.tagValue
        )
    }

    @ViewBuilder
    private var categorySection: some View {
        switch workshopSourceManager.activeSource {
        case .wallpaperEngine:
            workshopTypeSection
        case .dongtai:
            dongtaiCategorySection
        case .liveWallpapers4Free:
            liveWallpapers4FreeCategorySection
        case .wallsflow:
            wallsflowCategorySection
        case .vsthemes:
            vsthemesCategorySection
        default:
            FlowLayout(spacing: 12) {
                ForEach(MediaCategory.allCases) { category in
                    CategoryChip(
                        icon: category.icon,
                        title: category.title,
                        accentColors: category.accentColors,
                        isSelected: selectedCategory == category
                    ) {
                        selectCategory(category)
                    }
                }
            }
        }
    }

    private var workshopTypeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("categories"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(arcSettings.secondaryText.opacity(0.46))
            FlowLayout(spacing: 12) {
                ForEach(WorkshopSourceManager.WorkshopTypeFilter.allCases) { type in
                    CategoryChip(
                        icon: type.icon,
                        title: type.displayName,
                        accentColors: type.accentColors,
                        isSelected: selectedWorkshopType.id == type.id
                    ) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            selectedWorkshopType = type
                            Task { await applyWorkshopFilters() }
                        }
                    }
                }
                workshopResolutionMenu
            }
        }
    }

    private var workshopTagsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("tags"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(arcSettings.secondaryText.opacity(0.46))
            FlowLayout(spacing: 12) {
                ForEach(workshopSourceManager.availableTags) { tag in
                    CategoryChip(
                        icon: tag.icon,
                        title: tag.displayName,
                        accentColors: tag.accentColors,
                        isSelected: selectedWorkshopTags.contains(tag)
                    ) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            if selectedWorkshopTags.contains(tag) {
                                selectedWorkshopTags.remove(tag)
                            } else {
                                selectedWorkshopTags.insert(tag)
                            }
                            Task { await applyWorkshopFilters() }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var filterSection: some View {
        if workshopSourceManager.activeSource == .vsthemes && viewModel.vsthemesDeviceKind == .pc {
            VStack(alignment: .leading, spacing: 10) {
                Text(t("contentLevel"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(arcSettings.secondaryText.opacity(0.46))
                FlowLayout(spacing: 10) {
                    ForEach(vsthemesVisibleContentLevels, id: \.id) { level in
                        FilterChip(
                            title: level.title,
                            subtitle: level.subtitle,
                            isSelected: viewModel.vsthemesContentLevel.id == level.id,
                            tint: level.tint
                        ) {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                prepareForFeedReplacement()
                                if viewModel.vsthemesContentLevel.id == level.id {
                                    // 点击已选中项：回到默认 Everyone（SFW），交互与壁纸引擎一致
                                    viewModel.setVSThemesContentLevel(.everyone)
                                } else {
                                    viewModel.setVSThemesContentLevel(level)
                                }
                            }
                        }
                    }
                }
            }
        }
        if workshopSourceManager.activeSource == .wallpaperEngine {
            VStack(alignment: .leading, spacing: 10) {
                Text(t("contentLevel"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(arcSettings.secondaryText.opacity(0.46))
                FlowLayout(spacing: 10) {
                    ForEach(visibleWorkshopContentLevels) { level in
                        FilterChip(
                            title: level.title,
                            subtitle: level.subtitle,
                            isSelected: selectedWorkshopContentLevel?.id == level.id,
                            tint: level.tint
                        ) {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                if selectedWorkshopContentLevel?.id == level.id {
                                    // 点击已选中项：回到默认 Everyone（不允许空选）
                                    selectedWorkshopContentLevel = .everyone
                                } else {
                                    selectedWorkshopContentLevel = level
                                }
                                Task { await applyWorkshopFilters() }
                            }
                        }
                    }
                }
                .guideAnchor(.mediaContentChips)
            }
        }
    }

    private var workshopResolutionMenu: some View {
        Menu {
            Button(t("allResolutions")) {
                selectedWorkshopResolution = nil
                Task { await applyWorkshopFilters() }
            }
            Divider()
            ForEach(workshopSourceManager.availableResolutions) { res in
                let isSelected = selectedWorkshopResolution?.id == res.id
                Button {
                    selectedWorkshopResolution = isSelected ? nil : res
                    Task { await applyWorkshopFilters() }
                } label: {
                    HStack {
                        Text(res.display)
                        if isSelected { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            let hasResolution = selectedWorkshopResolution != nil
            HStack(spacing: 6) {
                Image(systemName: "aspectratio").font(.system(size: 11, weight: .semibold))
                Text(hasResolution ? (selectedWorkshopResolution?.display ?? "") : t("resolution"))
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(hasResolution ? arcSettings.primaryText.opacity(0.95) : arcSettings.secondaryText.opacity(0.7))
            .padding(.horizontal, 12)
            .frame(height: 34)
            .exploreFrostedCapsule(
                tint: exploreAtmosphere.tint.primary,
                material: hasResolution ? .regularMaterial : .ultraThinMaterial,
                tintLayerOpacity: hasResolution ? 0.1 : 0.03
            )
        }
        .menuStyle(.borderlessButton)
        // macOS 26 下 borderlessButton Menu 会被筛选行拉宽；同源选择器一样固定固有宽度。
        .fixedSize(horizontal: true, vertical: false)
        .offset(y: 1)
        .frame(height: 34)
        .guideAnchor(.mediaResolutionMenu)
    }

    private var visibleWorkshopContentLevels: [WorkshopSourceManager.WorkshopContentLevel] {
        if workshopSourceManager.isSteamAuthenticated && WaifuXPreferences.shared.bool(forKey: "show_all_workshop_content") {
            [.everyone, .questionable, .mature]
        } else {
            [.everyone, .questionable]
        }
    }

    @ViewBuilder
    private var activeFiltersSection: some View {
        if workshopSourceManager.activeSource == .wallpaperEngine {
            let chips = workshopActiveFilterChips
            if !chips.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Text(t("currentFilters"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(arcSettings.secondaryText.opacity(0.46))
                        Button(t("clear")) {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                selectedWorkshopTags = []
                                selectedWorkshopContentLevel = .everyone
                                selectedWorkshopType = .all
                                selectedWorkshopResolution = nil
                                Task { await applyWorkshopFilters() }
                            }
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(arcSettings.secondaryText.opacity(0.72))
                        .buttonStyle(.plain)
                    }
                    FlowLayout(spacing: 10) {
                        ForEach(chips) { chip in
                            WorkshopActiveFilterChip(
                                title: chip.title,
                                accentHex: chip.accentHex
                            ) {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                    removeWorkshopFilter(chip)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private struct WorkshopFilterChipData: Identifiable {
        let id: String
        let title: String
        let accentHex: String
        let kind: Kind
        enum Kind { case type, tag, level, resolution }
    }

    private var workshopActiveFilterChips: [WorkshopFilterChipData] {
        var chips: [WorkshopFilterChipData] = []
        if selectedWorkshopType != .all {
            chips.append(WorkshopFilterChipData(
                id: "type_\(selectedWorkshopType.id)",
                title: selectedWorkshopType.displayName,
                accentHex: selectedWorkshopType.accentColors.first ?? "FFFFFF",
                kind: .type
            ))
        }
        for tag in selectedWorkshopTags {
            chips.append(WorkshopFilterChipData(
                id: "tag_\(tag.id)",
                title: tag.displayName,
                accentHex: tag.accentColors.first ?? "FFFFFF",
                kind: .tag
            ))
        }
        if let level = selectedWorkshopContentLevel, level != .everyone {
            chips.append(WorkshopFilterChipData(
                id: "level_\(level.id)",
                title: level.title,
                accentHex: level.accentHex,
                kind: .level
            ))
        }
        if let res = selectedWorkshopResolution {
            chips.append(WorkshopFilterChipData(
                id: "res_\(res.id)",
                title: res.display,
                accentHex: "3A86FF",
                kind: .resolution
            ))
        }
        return chips
    }

    private func removeWorkshopFilter(_ chip: WorkshopFilterChipData) {
        switch chip.kind {
        case .type:
            selectedWorkshopType = .all
        case .tag:
            let tagId = chip.id.replacingOccurrences(of: "tag_", with: "")
            selectedWorkshopTags = selectedWorkshopTags.filter { $0.id != tagId }
        case .level:
            selectedWorkshopContentLevel = .everyone
        case .resolution:
            selectedWorkshopResolution = nil
        }
        Task { await applyWorkshopFilters() }
    }

    // MARK: - VSThemes 分类与当前筛选（UI 与交互对齐壁纸引擎）

    @ViewBuilder
    private var vsthemesCategorySection: some View {
        if viewModel.vsthemesDeviceKind == .pc {
            VStack(alignment: .leading, spacing: 10) {
                Text(t("categories"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(arcSettings.secondaryText.opacity(0.46))
                FlowLayout(spacing: 12) {
                    CategoryChip(
                        icon: "square.grid.2x2",
                        title: t("filter.all"),
                        accentColors: ["5E60CE", "48BFE3"],
                        isSelected: selectedVSThemesCategorySlug == nil
                    ) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            selectedVSThemesCategorySlug = nil
                            Task { await applyVSThemesCategory(slug: nil) }
                        }
                    }
                    ForEach(VSThemesParser.categorySlugs, id: \.self) { slug in
                        CategoryChip(
                            icon: vsthemesCategoryIcon(for: slug),
                            title: vsthemesCategoryDisplayName(for: slug),
                            accentColors: vsthemesCategoryColors(for: slug),
                            isSelected: selectedVSThemesCategorySlug == slug
                        ) {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                // 点击已选中分类可取消回到「全部」，并在下方当前筛选栏同步显示可 X 掉的芯片
                                let nextSlug = (selectedVSThemesCategorySlug == slug) ? nil : slug
                                selectedVSThemesCategorySlug = nextSlug
                                Task { await applyVSThemesCategory(slug: nextSlug) }
                            }
                        }
                    }
                }
            }
        }
    }

    /// VSThemes PC / 移动端切换槽（嵌入搜索框右侧，点击展开下拉选项即切换）。
    private var vsthemesDeviceMenu: some View {
        let isMobile = viewModel.vsthemesDeviceKind == .mobile
        return Menu {
            ForEach(VSThemesParser.DeviceKind.allCases) { kind in
                let isSelected = viewModel.vsthemesDeviceKind == kind
                Button {
                    guard kind != viewModel.vsthemesDeviceKind else { return }
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        if kind == .mobile {
                            selectedVSThemesCategorySlug = nil
                        }
                        prepareForFeedReplacement()
                        gridLayoutRefreshToken &+= 1
                        viewModel.setVSThemesDeviceKind(kind)
                    }
                } label: {
                    HStack {
                        Text(kind.title)
                        if isSelected { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: viewModel.vsthemesDeviceKind.icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(viewModel.vsthemesDeviceKind.title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(
                isMobile
                    ? arcSettings.primaryText.opacity(0.95)
                    : arcSettings.primaryText.opacity(isVSThemesDeviceMenuHovered ? 0.92 : 0.78)
            )
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background {
                Capsule(style: .continuous)
                    .fill(
                        isMobile
                            ? exploreAtmosphere.tint.primary.opacity(isVSThemesDeviceMenuHovered ? 0.24 : 0.16)
                            : arcSettings.primaryText.opacity(isVSThemesDeviceMenuHovered ? 0.10 : 0.05)
                    )
            }
            .overlay {
                Capsule(style: .continuous)
                    .stroke(
                        isMobile
                            ? exploreAtmosphere.tint.primary.opacity(isVSThemesDeviceMenuHovered ? 0.48 : 0.30)
                            : arcSettings.primaryText.opacity(isVSThemesDeviceMenuHovered ? 0.24 : 0.12),
                        lineWidth: 0.5
                    )
                    .allowsHitTesting(false)
            }
        }
        // AppKit 会缓存 Menu 的原生项；切换后强制重建以刷新勾选态。
        .id(viewModel.vsthemesDeviceKind)
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: true, vertical: false)
        .frame(height: 34)
        .help(t("vsthemes.device.label"))
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) {
                isVSThemesDeviceMenuHovered = hovering
            }
        }
    }

    @ViewBuilder
    private var vsthemesActiveFiltersSection: some View {
        if workshopSourceManager.activeSource == .vsthemes && viewModel.vsthemesDeviceKind == .pc {
            let chips = vsthemesActiveFilterChips
            if !chips.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Text(t("currentFilters"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(arcSettings.secondaryText.opacity(0.46))
                        Button(t("clear")) {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                selectedVSThemesCategorySlug = nil
                                selectedVSThemesMobileSort = .all
                                prepareForFeedReplacement()
                                viewModel.clearItems()
                                searchTask?.cancel()
                                searchTask = Task { @MainActor in
                                    defer { searchTask = nil }
                                    await viewModel.clearVSThemesFilters()
                                    syncAtmosphereIfNeeded()
                                }
                            }
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(arcSettings.secondaryText.opacity(0.72))
                        .buttonStyle(.plain)
                    }
                    FlowLayout(spacing: 10) {
                        ForEach(chips) { chip in
                            WorkshopActiveFilterChip(
                                title: chip.title,
                                accentHex: chip.accentHex
                            ) {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                    removeVSThemesFilter(chip)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private struct VSThemesFilterChipData: Identifiable {
        let id: String
        let title: String
        let accentHex: String
        let kind: Kind
        enum Kind { case category, level }
    }

    private var vsthemesActiveFilterChips: [VSThemesFilterChipData] {
        guard viewModel.vsthemesDeviceKind == .pc else { return [] }
        var chips: [VSThemesFilterChipData] = []
        if let slug = selectedVSThemesCategorySlug {
            chips.append(VSThemesFilterChipData(
                id: "cat_\(slug)",
                title: vsthemesCategoryDisplayName(for: slug),
                accentHex: vsthemesCategoryColors(for: slug).first ?? "5E60CE",
                kind: .category
            ))
        }
        let level = viewModel.vsthemesContentLevel
        if level != .everyone {
            chips.append(VSThemesFilterChipData(
                id: "level_\(level.id)",
                title: level.title,
                accentHex: level.accentHex,
                kind: .level
            ))
        }
        return chips
    }

    private func removeVSThemesFilter(_ chip: VSThemesFilterChipData) {
        switch chip.kind {
        case .category:
            selectedVSThemesCategorySlug = nil
            Task { await applyVSThemesCategory(slug: nil) }
        case .level:
            prepareForFeedReplacement()
            viewModel.setVSThemesContentLevel(.everyone)
        }
    }

    private func vsthemesCategoryDisplayName(for slug: String) -> String {
        let key = "vsthemes.category.\(slug)"
        let localized = t(key)
        return localized == key ? slug.capitalized : localized
    }

    private var vsthemesVisibleContentLevels: [WorkshopSourceManager.WorkshopContentLevel] {
        viewModel.vsthemesSiteVerified
            ? [.everyone, .questionable, .mature]
            : [.everyone, .questionable]
    }

    private func vsthemesCategoryColors(for slug: String) -> [String] {
        switch slug {
        case "anime": return ["FF5E98", "FF9A5B"]
        case "games": return ["FFBE0B", "FB5607"]
        case "girl": return ["F15BB5", "9B5DE5"]
        case "cars": return ["E71D36", "FF9F1C"]
        case "abstract": return ["9B5DE5", "F15BB5"]
        case "nature": return ["00F5D4", "01BE96"]
        case "space": return ["3A86FF", "00BBF9"]
        case "music": return ["00BBF9", "00F5D4"]
        case "fantasy": return ["8338EC", "FF006E"]
        case "cities": return ["457B9D", "A8DADC"]
        case "animals": return ["A8E6CF", "1A936F"]
        case "minimal": return ["D4A373", "BC6C25"]
        case "computer": return ["4CC9F0", "4361EE"]
        case "cartoons": return ["FEE440", "F15BB5"]
        case "films": return ["E71D36", "FF9F1C"]
        case "memes": return ["FF006E", "8338EC"]
        default: return ["9B5DE5", "F15BB5"]
        }
    }

    private func vsthemesCategoryIcon(for slug: String) -> String {
        switch slug {
        case "anime": return "sparkles.tv.fill"
        case "games": return "gamecontroller.fill"
        case "girl": return "person.fill"
        case "cars": return "car.fill"
        case "abstract": return "circle.hexagongrid.fill"
        case "nature": return "leaf.fill"
        case "space": return "moon.stars.fill"
        case "music": return "music.note"
        case "fantasy": return "wand.and.stars"
        case "cities": return "building.2.fill"
        case "animals": return "pawprint.fill"
        case "minimal": return "minus.circle.fill"
        case "computer": return "desktopcomputer"
        case "cartoons": return "face.smiling.fill"
        case "films": return "film.fill"
        case "memes": return "theatermasks.fill"
        default: return "square.grid.2x2"
        }
    }

    // MARK: - Wallsflow 分类

    private var wallsflowCategorySection: some View {
        FlowLayout(spacing: 12) {
            // "全部"选项
            CategoryChip(
                icon: "square.grid.2x2",
                title: t("filter.all"),
                accentColors: ["9B5DE5", "F15BB5"],
                isSelected: selectedWallsflowCategorySlug == "live-wallpapers"
            ) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    selectedWallsflowCategorySlug = "live-wallpapers"
                    Task { await applyWallsflowCategory(slug: "live-wallpapers") }
                }
            }
            // Wallsflow 分类（排除 "live-wallpapers" 顶层分类，只显示子分类）
            ForEach(WallsflowCategory.allCategories.filter { $0.slug != "live-wallpapers" }, id: \.slug) { category in
                CategoryChip(
                    icon: wallsflowCategoryIcon(for: category.slug),
                    title: wallsflowCategoryDisplayName(for: category.slug),
                    accentColors: wallsflowCategoryColors(for: category.slug),
                    isSelected: selectedWallsflowCategorySlug == category.slug
                ) {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        selectedWallsflowCategorySlug = category.slug
                        Task { await applyWallsflowCategory(slug: category.slug) }
                    }
                }
            }
        }
    }

    private func wallsflowCategoryDisplayName(for slug: String) -> String {
        let key = "wallsflow.category.\(slug)"
        let localized = t(key)
        // 如果本地化键不存在，t() 返回 key 本身，此时回退到英文名
        if localized == key {
            // fallback: 从 WallsflowCategory 取英文名并去掉 " Live Wallpapers" 后缀
            if let category = WallsflowCategory.allCategories.first(where: { $0.slug == slug }) {
                return category.name.replacingOccurrences(of: " Live Wallpapers", with: "")
            }
            return slug
        }
        return localized
    }

    private func wallsflowCategoryIcon(for slug: String) -> String {
        switch slug {
        case "anime": return "sparkles"
        case "games": return "gamecontroller.fill"
        case "cars": return "car.fill"
        case "nature": return "leaf.fill"
        case "space": return "moon.fill"
        case "animals": return "pawprint.fill"
        case "winter": return "snowflake"
        case "minimalist": return "circle.fill"
        case "pixel-art": return "square.grid.2x2"
        case "movies": return "film.fill"
        case "people": return "person.fill"
        case "graphics": return "paintpalette.fill"
        default: return "photo.fill"
        }
    }

    private func wallsflowCategoryColors(for slug: String) -> [String] {
        switch slug {
        case "anime": return ["FF5E98", "FF9A5B"]
        case "games": return ["FFBE0B", "FB5607"]
        case "cars": return ["E71D36", "FF9F1C"]
        case "nature": return ["00F5D4", "01BE96"]
        case "space": return ["3A86FF", "00BBF9"]
        case "animals": return ["A8E6CF", "1A936F"]
        case "winter": return ["A8DADC", "457B9D"]
        case "minimalist": return ["D4A373", "BC6C25"]
        case "pixel-art": return ["FF006E", "8338EC"]
        case "movies": return ["E71D36", "FF9F1C"]
        case "people": return ["FF5E98", "FF9A5B"]
        case "graphics": return ["9B5DE5", "F15BB5"]
        default: return ["9B5DE5", "F15BB5"]
        }
    }

    /// 应用 VSThemes 分类筛选（托管到 searchTask，便于点击重置或连点分类时立即取消旧排队请求）
    private func applyVSThemesCategory(slug: String?) async {
        prepareForFeedReplacement()
        viewModel.clearItems()
        searchTask?.cancel()
        let task = Task { @MainActor in
            defer { searchTask = nil }
            await viewModel.loadVSThemesCategory(slug: slug)
            syncAtmosphereIfNeeded()
        }
        searchTask = task
        await task.value
    }

    private func applyWallsflowCategory(slug: String) async {
        prepareForFeedReplacement()
        viewModel.isLoading = false
        viewModel.clearItems()
        await viewModel.loadWallsflowCategory(slug: slug)
        syncAtmosphereIfNeeded()
    }

    // MARK: - LiveWallpapers4Free 分类

    private var liveWallpapers4FreeCategorySection: some View {
        FlowLayout(spacing: 12) {
            CategoryChip(
                icon: "square.grid.2x2",
                title: t("filter.all"),
                accentColors: ["00BBF9", "00F5D4"],
                isSelected: selectedLiveWallpapers4FreeCategoryID == nil
            ) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    selectedLiveWallpapers4FreeCategoryID = nil
                    Task { await applyLiveWallpapers4FreeCategory(categoryID: nil) }
                }
            }
            ForEach(LiveWallpapers4FreeCategory.allCategories) { category in
                CategoryChip(
                    icon: lw4fCategoryIcon(for: category.slug),
                    title: lw4fCategoryDisplayName(for: category),
                    accentColors: lw4fCategoryColors(for: category.slug),
                    isSelected: selectedLiveWallpapers4FreeCategoryID == category.id
                ) {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        selectedLiveWallpapers4FreeCategoryID = category.id
                        Task { await applyLiveWallpapers4FreeCategory(categoryID: category.id) }
                    }
                }
            }
        }
    }

    private func lw4fCategoryDisplayName(for category: LiveWallpapers4FreeCategory) -> String {
        let key = "lw4f.category.\(category.slug)"
        let localized = t(key)
        return localized == key ? category.name : localized
    }

    private func lw4fCategoryIcon(for slug: String) -> String {
        switch slug {
        case "anime-live-wallpapers": return "sparkles"
        case "fantasy-live-wallpapers": return "wand.and.stars"
        case "games-live-wallpapers": return "gamecontroller.fill"
        case "4k": return "4k.tv.fill"
        case "8k-7680x4320": return "sparkles.tv.fill"
        case "qhd-ultrawide-3440x1440": return "rectangle.ratio.16.to.9.fill"
        case "movies-tv-live-wallpapers": return "film.fill"
        case "abstract-live-wallpapers": return "scribble.variable"
        case "3d-live-wallpapers": return "cube.fill"
        case "sci-fi-live-wallpapers": return "moon.stars.fill"
        case "nature-live-wallpapers": return "leaf.fill"
        case "cars-live-wallpapers": return "car.fill"
        case "technology-live-wallpapers": return "cpu.fill"
        case "animals-live-wallpapers": return "pawprint.fill"
        case "people-live-wallpapers": return "person.fill"
        case "world-live-wallpapers": return "globe.asia.australia.fill"
        default: return "photo.fill"
        }
    }

    private func lw4fCategoryColors(for slug: String) -> [String] {
        switch slug {
        case "anime-live-wallpapers": return ["FF5E98", "FF9A5B"]
        case "fantasy-live-wallpapers": return ["9B5DE5", "F15BB5"]
        case "games-live-wallpapers": return ["FFBE0B", "FB5607"]
        case "4k": return ["00BBF9", "3A86FF"]
        case "8k-7680x4320": return ["7209B7", "4361EE"]
        case "qhd-ultrawide-3440x1440": return ["00F5D4", "00BBF9"]
        case "movies-tv-live-wallpapers": return ["E71D36", "FF9F1C"]
        case "abstract-live-wallpapers": return ["FF006E", "8338EC"]
        case "3d-live-wallpapers": return ["4CC9F0", "4361EE"]
        case "sci-fi-live-wallpapers": return ["3A86FF", "00BBF9"]
        case "nature-live-wallpapers": return ["00F5D4", "01BE96"]
        case "cars-live-wallpapers": return ["E71D36", "FF9F1C"]
        case "technology-live-wallpapers": return ["4895EF", "4CC9F0"]
        case "animals-live-wallpapers": return ["A8E6CF", "1A936F"]
        case "people-live-wallpapers": return ["FF5E98", "FF9A5B"]
        case "world-live-wallpapers": return ["2EC4B6", "3A86FF"]
        default: return ["00BBF9", "00F5D4"]
        }
    }

    /// 应用 LiveWallpapers4Free 分类筛选
    private func applyLiveWallpapers4FreeCategory(categoryID: Int?) async {
        prepareForFeedReplacement()
        viewModel.isLoading = false
        viewModel.clearItems()
        await viewModel.loadLiveWallpapers4FreeCategory(categoryID: categoryID)
        syncAtmosphereIfNeeded()
    }

    // MARK: - DongTai 分类

    private var dongtaiCategorySection: some View {
        FlowLayout(spacing: 12) {
            // 列表类型切换（隐藏普通视频选项）
            ForEach(DynamicWallpaperListType.allCases.filter { $0 != .collection }) { listType in
                CategoryChip(
                    icon: listTypeIcon(listType),
                    title: listType.displayName,
                    accentColors: ["FF5E98", "FF9A5B"],
                    isSelected: selectedDongTaiListType == listType
                ) {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        selectedDongTaiListType = listType
                        Task { await applyDongTaiFilters() }
                    }
                }
            }
            // 分类标签
            ForEach(DynamicWallpaperCategory.allCases) { category in
                CategoryChip(
                    icon: category.icon,
                    title: category.title,
                    accentColors: category.accentColors,
                    isSelected: selectedDongTaiCategories.contains(category)
                ) {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        if selectedDongTaiCategories.contains(category) {
                            selectedDongTaiCategories.remove(category)
                        } else {
                            selectedDongTaiCategories.insert(category)
                        }
                        Task { await applyDongTaiFilters() }
                    }
                }
            }
        }
    }

    private func listTypeIcon(_ type: DynamicWallpaperListType) -> String {
        switch type {
        case .all: return "square.grid.2x2"
        case .collection: return "film.stack.fill"
        case .exclusive: return "star.fill"
        }
    }

    // MARK: - DongTai 筛选区

    @ViewBuilder
    private var dongtaiFilterSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("dongtai.filters"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(arcSettings.secondaryText.opacity(0.46))
            FlowLayout(spacing: 10) {
                // 音频筛选
                dongtaiAudioFilterChip
                // 4K 筛选
                dongtaiFourKFilterChip
            }
        }
    }

    private var dongtaiAudioFilterChip: some View {
        FilterChip(
            title: t("dongtai.filter.hasAudio"),
            subtitle: "",
            isSelected: dongtaiFilterAudio == true,
            tint: LiquidGlassColors.onlineGreen
        ) {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                if dongtaiFilterAudio == true {
                    dongtaiFilterAudio = nil
                } else {
                    dongtaiFilterAudio = true
                    dongtaiFilterFourK = nil // 互斥，便于 UI 清晰
                }
                Task { await applyDongTaiFilters() }
            }
        }
    }

    private var dongtaiFourKFilterChip: some View {
        FilterChip(
            title: t("dongtai.filter.fourK"),
            subtitle: "",
            isSelected: dongtaiFilterFourK == true,
            tint: LiquidGlassColors.primaryPink
        ) {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                if dongtaiFilterFourK == true {
                    dongtaiFilterFourK = nil
                } else {
                    dongtaiFilterFourK = true
                    dongtaiFilterAudio = nil // 互斥
                }
                Task { await applyDongTaiFilters() }
            }
        }
    }

    // MARK: - DongTai 活跃筛选标签

    @ViewBuilder
    private var dongtaiActiveFiltersSection: some View {
        let chips = dongtaiActiveFilterChips
        if !chips.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Text(t("currentFilters"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(arcSettings.secondaryText.opacity(0.46))
                    Button(t("clear")) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            selectedDongTaiCategories = []
                            selectedDongTaiListType = .all
                            dongtaiFilterAudio = nil
                            dongtaiFilterFourK = nil
                            Task { await applyDongTaiFilters() }
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(arcSettings.secondaryText.opacity(0.72))
                    .buttonStyle(.plain)
                }
                FlowLayout(spacing: 10) {
                    ForEach(chips) { chip in
                        WorkshopActiveFilterChip(
                            title: chip.title,
                            accentHex: chip.accentHex
                        ) {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                removeDongTaiFilter(chip)
                            }
                        }
                    }
                }
            }
        }
    }

    private struct DongTaiFilterChipData: Identifiable {
        let id: String
        let title: String
        let accentHex: String
        let kind: Kind
        enum Kind { case category, listType, audio, fourK }
    }

    private var dongtaiActiveFilterChips: [DongTaiFilterChipData] {
        var chips: [DongTaiFilterChipData] = []
        if selectedDongTaiListType != .all {
            chips.append(DongTaiFilterChipData(
                id: "list_\(selectedDongTaiListType.id)",
                title: selectedDongTaiListType.displayName,
                accentHex: "FF5E98",
                kind: .listType
            ))
        }
        for cat in selectedDongTaiCategories {
            chips.append(DongTaiFilterChipData(
                id: "cat_\(cat.rawValue)",
                title: cat.title,
                accentHex: cat.accentColors.first ?? "FFFFFF",
                kind: .category
            ))
        }
        if dongtaiFilterAudio == true {
            chips.append(DongTaiFilterChipData(
                id: "audio",
                title: t("dongtai.filter.hasAudio"),
                accentHex: "43C463",
                kind: .audio
            ))
        }
        if dongtaiFilterFourK == true {
            chips.append(DongTaiFilterChipData(
                id: "fourk",
                title: t("dongtai.filter.fourK"),
                accentHex: "FF5A7D",
                kind: .fourK
            ))
        }
        return chips
    }

    private func removeDongTaiFilter(_ chip: DongTaiFilterChipData) {
        switch chip.kind {
        case .category:
            let catId = chip.id.replacingOccurrences(of: "cat_", with: "")
            selectedDongTaiCategories = selectedDongTaiCategories.filter { $0.rawValue != catId }
        case .listType:
            selectedDongTaiListType = .all
        case .audio:
            dongtaiFilterAudio = nil
        case .fourK:
            dongtaiFilterFourK = nil
        }
        Task { await applyDongTaiFilters() }
    }

    /// 应用 DongTai 筛选（组合全部活跃筛选条件）
    private func applyDongTaiFilters(query: String? = nil) async {
        prepareForFeedReplacement()
        // 先重置 isLoading 避免被 loadDongTaiFeedInternal 的 guard 阻塞
        viewModel.isLoading = false
        viewModel.clearItems()

        let searchQuery = query ?? searchText
        let dongtaiQuery = workshopSourceManager.activeSource == .dongtai ? searchQuery : ""

        // 同步筛选状态到 ViewModel 并组合全部条件
        await viewModel.loadDongTaiWithAllFilters(
            query: dongtaiQuery,
            categories: selectedDongTaiCategories,
            listType: selectedDongTaiListType,
            sortBy: selectedDongTaiSort,
            hasAudio: dongtaiFilterAudio,
            isFourK: dongtaiFilterFourK
        )

        // 强制刷新网格：DongTai 查询为同步操作，isLoading 变化太快，
        // SwiftUI 的 .onChange(of: viewModel.isLoading) 无法捕捉到中间状态，
        // 此处显式通知网格重新加载
        syncAtmosphereIfNeeded()

    }

    private var contentHeader: some View {
        HStack(alignment: .center) {
            Text("\(formattedCount(viewModel.items.count)) \(t("media.count")) · \(t("media.loaded")) \(formattedCount(viewModel.items.count))")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(arcSettings.secondaryText.opacity(0.64))

            Spacer()

            switch workshopSourceManager.activeSource {
            case .wallpaperEngine:
                HStack(spacing: 10) {
                    WorkshopSteamAccountButton(tint: exploreAtmosphere.tint.primary) {
                        if selectedWorkshopContentLevel == .mature {
                            selectedWorkshopContentLevel = .everyone
                            Task { await applyWorkshopFilters() }
                        }
                    }
                    SortMenu(options: WorkshopSortOption.allCases, selected: $selectedWorkshopSort, tint: exploreAtmosphere.tint.primary)
                }
            case .dongtai:
                HStack(spacing: 10) {
                    DongTaiSyncButton(tint: exploreAtmosphere.tint.primary) {
                        _ = await viewModel.syncDongTaiRemoteData(force: true)
                    }
                    SortMenu(options: DynamicWallpaperSortOption.allCases, selected: $selectedDongTaiSort, tint: exploreAtmosphere.tint.primary)
                }
            case .vsthemes:
                HStack(spacing: 10) {
                    SiteAccountButton(
                        tint: exploreAtmosphere.tint.primary,
                        isLoggedIn: viewModel.vsthemesLoggedIn,
                        isBusy: viewModel.vsthemesLoginInProgress,
                        isDisabled: viewModel.vsthemesSettingsInProgress
                    ) {
                        if viewModel.vsthemesLoggedIn {
                            await viewModel.logoutVSThemes()
                        } else {
                            await viewModel.loginVSThemes()
                        }
                    }
                    if viewModel.vsthemesLoggedIn {
                        SiteAccountSettingsButton(
                            tint: exploreAtmosphere.tint.primary,
                            isBusy: viewModel.vsthemesSettingsInProgress,
                            isDisabled: viewModel.vsthemesLoginInProgress
                        ) {
                            await viewModel.openVSThemesAdultSettings()
                        }
                    }
                    if viewModel.vsthemesDeviceKind == .mobile {
                        SortMenu(options: VSThemesParser.MobileSort.allCases, selected: $selectedVSThemesMobileSort, tint: exploreAtmosphere.tint.primary)
                    } else {
                        SortMenu(options: VSThemesParser.Sort.allCases, selected: $selectedVSThemesSort, tint: exploreAtmosphere.tint.primary)
                    }
                }
            default:
                EmptyView()
            }
        }
    }

    // MARK: - Grid

    // 媒体网格卡片几何：列数/间距沿用 ExploreGridLayout；统一卡片高宽比
    // （16:10 封面 + 44pt 底栏；壁纸引擎源 1:1 封面 + 44pt 底栏 + 多一列）
    // 由 `MediaItem.effectiveAspectRatio(columnWidth:coverAspectRatio:)` 提供，
    // 与旧 LazyVGrid 时代的 uniformMediaCardHeight 公式一致。

    // MARK: - UI Components

    private func smartRetry() async {
        let query = viewModel.currentQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            await viewModel.searchFeed(query: query)
        } else {
            await viewModel.initialLoadIfNeeded()
        }
    }

    private var emptyState: some View {
        Group {
            if let errorMessage = viewModel.errorMessage {
                // 按错误分类选面板：无结果/不支持中文用空态样式，
                // 只有真网络类错误才渲染连接错误面板与 VPN 排查提示
                let displayType: ErrorDisplayType = viewModel.networkStatus.connectionState == .offline
                    ? .offline
                    : viewModel.errorKind.errorDisplayType
                let noResultsStyle = viewModel.errorKind == .noResults
                    || viewModel.errorKind == .chineseUnsupported
                if viewModel.errorKind == .sourceBanned {
                    // 内容方显式封禁：重试无意义，主操作换成一键切到可用源。
                    ErrorStateView(
                        type: displayType,
                        message: errorMessage,
                        retryAction: {
                            Task {
                                await WallsflowService.shared.clearCache()
                                workshopSourceManager.switchTo(.dongtai)
                            }
                        },
                        retryTitle: String(format: t("error.sourceBanned.switch"),
                                           String(describing: WorkshopSourceManager.SourceType.dongtai.displayName))
                    )
                } else {
                    ErrorStateView(
                        type: displayType,
                        title: noResultsStyle ? t("explore.search.noResults.title") : nil,
                        message: errorMessage,
                        retryAction: { Task { await smartRetry() } }
                    )
                }
            } else {
                ErrorStateView(
                    type: .empty,
                    title: t("noMediaFilter"),
                    message: t("tryDifferentFilter"),
                    retryAction: { Task { await smartRetry() } }
                )
            }
        }
        .frame(height: 220)
        .exploreFrostedPanel(cornerRadius: 28, tint: exploreAtmosphere.tint.primary)
    }

    private var loadingState: some View {
        ExploreLoadingStateView(
            message: t("ruleMarket.loading"),
            tint: arcSettings.primaryText
        )
        .exploreFrostedPanel(cornerRadius: 28, tint: exploreAtmosphere.tint.primary)
    }

    private var isMediaLoadingState: Bool {
        viewModel.items.isEmpty && (
            isInitialLoading
            || isFirstAppearance
            || viewModel.isLoading
            || viewModel.isLoadingMore
            || searchTask != nil
        )
    }

    // MARK: - Actions

    private func handleInitialLoad() async {
        syncExploreSortStateFromViewModel()

        let restoredFeed = viewModel.restoreExploreFeedIfNeededAfterDetailReturn()
        if viewModel.items.isEmpty {
            isInitialLoading = true
        }
        if !restoredFeed {
            await viewModel.initialLoadIfNeeded()
        }
        // 加载完成后再次同步（兜底：restore 可能发生在 onAppear 之后）
        syncExploreSortStateFromViewModel()
        if searchText.isEmpty {
            searchText = viewModel.currentQuery
        }
        syncAtmosphereIfNeeded()
        isInitialLoading = false
    }

    private func performFirstAppearanceLoad() async {
        // ⚠️ 防止 NavigationStack pop 后视图被重建导致丢失已加载的多页数据
        guard viewModel.items.isEmpty else {
            syncExploreSortStateFromViewModel()
            isFirstAppearance = false
            return
        }

        isInitialLoading = true
        syncExploreSortStateFromViewModel()
        searchText = ""
        mediaSearchQuery = ""
        translationBridge.reset()
        selectedHotTag = nil
        selectedWorkshopTags = []
        selectedWorkshopType = .all
        selectedWorkshopContentLevel = .everyone
        selectedWorkshopResolution = nil
        // 保留用户持久化过的排序，不强制回默认
        selectedCategory = .all
        selectedSort = .newest
        lastSyncedFirstItemID = nil
        loadMoreFailed = false
        viewModel.errorMessage = nil

        await viewModel.initialLoadIfNeeded()
        syncExploreSortStateFromViewModel()

        syncAtmosphereIfNeeded()
        isInitialLoading = false
        isFirstAppearance = false
    }

    /// 从 ViewModel 恢复的排序同步到本地 @State
    private func syncExploreSortStateFromViewModel() {
        let workshop = WorkshopSortOption(rawValue: viewModel.workshopSortMenuRawValue) ?? .trendWeek
        if selectedWorkshopSort != workshop {
            selectedWorkshopSort = workshop
        }
        if selectedDongTaiSort != viewModel.dongtaiSortBy {
            selectedDongTaiSort = viewModel.dongtaiSortBy
        }
        if selectedVSThemesSort != viewModel.vsthemesSort {
            selectedVSThemesSort = viewModel.vsthemesSort
        }
        if selectedVSThemesMobileSort != viewModel.vsthemesMobileSort {
            selectedVSThemesMobileSort = viewModel.vsthemesMobileSort
        }
    }

    private func selectCategory(_ category: MediaCategory) {
        prepareForFeedReplacement()
        withAnimation(AppFluidMotion.interactiveSpring) {
            selectedCategory = category
            selectedHotTag = nil
            selectedWorkshopTags = []
            selectedWorkshopType = .all
            selectedWorkshopContentLevel = .everyone
            searchText = ""
        }

        lastSyncedFirstItemID = nil
        // 清空 ViewModel 数据避免显示旧数据
        viewModel.clearItems()

        searchTask?.cancel()
        viewModel.isLoading = false
        searchTask = Task { @MainActor in
            defer { searchTask = nil }
            switch workshopSourceManager.activeSource {
            case .wallpaperEngine:
                await viewModel.loadWorkshopFeed()
            case .dongtai:
                await viewModel.loadDongTaiFeed()
            case .liveWallpapers4Free:
                await viewModel.loadLiveWallpapers4FreeFeed()
            case .wallsflow:
                await viewModel.loadWallsflowFeed()
            default:
                if category == .all {
                    await viewModel.loadHomeFeed()
                } else {
                    await viewModel.loadTagFeed(slug: category.slug, title: category.title)
                }
            }
        }
    }

    private func submitSearch(with query: String? = nil) {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        // 英文站点源（MotionBG / LiveWallpapers4Free / Wallsflow / VSThemes）：中文输入自动走翻译桥接
        let needsEnglishTranslation = !workshopSourceManager.activeSource.supportsChineseSearch
        if query == nil && needsEnglishTranslation && !trimmed.isEmpty {
            let chineseDetected = translationBridge.isChinese(trimmed)
            let needsTranslation = chineseDetected
                && !translationBridge.translationDismissed
                && (translationBridge.translatedText == nil || translationBridge.translatedSourceText != trimmed)

            if needsTranslation {
                pendingSearchText = trimmed
                if translationBridge.checkCache(for: trimmed) {
                    pendingSearchText = nil
                    let effectiveQuery = translationBridge.effectiveQuery(for: trimmed)
                    mediaSearchQuery = effectiveQuery
                    executeSearch(query: effectiveQuery)
                    return
                }
                translationBridge.prepareForTranslation(trimmed)
                translationBridge.triggerTranslation()
                return
            }
        }

        let searchQuery = query ?? translationBridge.effectiveQuery(for: trimmed)
        if query != nil { searchText = "" }
        mediaSearchQuery = searchQuery
        pendingSearchText = nil
        executeSearch(query: searchQuery)
    }

    private func dismissTranslationAndSearchOriginal() {
        withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
            translationBridge.dismiss()
        }
        submitSearch()
    }

    private func executeSearch(query: String) {
        prepareForFeedReplacement()
        selectedCategory = .all
        selectedHotTag = nil
        searchTask?.cancel()
        viewModel.isLoading = false
        searchTask = Task { @MainActor in
            defer {
                searchTask = nil
                syncAtmosphereIfNeeded()

            }
            switch workshopSourceManager.activeSource {
            case .wallpaperEngine:
                await applyWorkshopFilters(query: query)
            case .dongtai:
                await viewModel.searchDongTai(query: query)
            case .liveWallpapers4Free:
                await viewModel.searchLiveWallpapers4Free(query: query)
            case .wallsflow:
                await viewModel.searchWallsflow(query: query)
            case .vsthemes:
                await viewModel.searchVSThemes(query: query)
            default:
                await viewModel.search(query: query)
            }
        }
    }

    private func handleTranslationCompleted() {
        guard !workshopSourceManager.activeSource.supportsChineseSearch else { return }
        guard let pending = pendingSearchText else { return }
        pendingSearchText = nil
        let query = translationBridge.effectiveQuery(for: pending)
        mediaSearchQuery = query
        executeSearch(query: query)
    }

    private func handleFilterChange() {
        guard !isApplyingProgrammaticReset else { return }

        // 非 MotionBG 源不支持 MotionBG 热门标签过滤
        if workshopSourceManager.activeSource != .motionBG {
            syncAtmosphereIfNeeded()
            return
        }

        if let hotTag = selectedHotTag, hotTag.isServerSide,
           let slug = hotTag.serverSlug {
            prepareForFeedReplacement()
            Task {
                await viewModel.loadTagFeed(slug: slug, title: hotTag.title)
            }
            return
        }

        if selectedHotTag != nil && viewModel.items.isEmpty {
            Task {
                prepareForFeedReplacement()
                await viewModel.loadHomeFeed()
                await MainActor.run {
                    syncAtmosphereIfNeeded()
                }
            }
            return
        }

        syncAtmosphereIfNeeded()
    }

    private func handleWorkshopSortChange() {
        guard !isApplyingProgrammaticReset else { return }
        // 与 ViewModel 已恢复值一致时不重复写回/重载
        guard selectedWorkshopSort.rawValue != viewModel.workshopSortMenuRawValue
            || selectedWorkshopSort.sortBy != viewModel.workshopSortBy
            || selectedWorkshopSort.days != viewModel.workshopDays else {
            return
        }

        AppLogger.info(.wallpaper, "Workshop 排序变化", metadata: ["排序": selectedWorkshopSort.rawValue])
        // 仅在 Workshop 模式下实际重载数据；MotionBG 下仅更新 UI 不触发加载
        guard workshopSourceManager.activeSource == .wallpaperEngine else { return }
        prepareForFeedReplacement()
        searchTask?.cancel()
        viewModel.isLoading = false
        searchTask = Task { @MainActor in
            defer { searchTask = nil }
            await viewModel.setWorkshopSort(
                sortBy: selectedWorkshopSort.sortBy,
                days: selectedWorkshopSort.days,
                menuRawValue: selectedWorkshopSort.rawValue
            )
        }
    }

    private func handleDongTaiSortChange() {
        guard !isApplyingProgrammaticReset else { return }
        guard selectedDongTaiSort != viewModel.dongtaiSortBy else { return }

        guard workshopSourceManager.activeSource == .dongtai else { return }
        prepareForFeedReplacement()
        searchTask?.cancel()
        viewModel.isLoading = false
        searchTask = Task { @MainActor in
            defer {
                searchTask = nil
                // 强制刷新网格（DongTai 查询为同步操作）
                syncAtmosphereIfNeeded()

            }
            await viewModel.setDongTaiSort(sortBy: selectedDongTaiSort)
        }
    }

    private func handleSourceChange() {
        // 仅重置 UI 筛选状态，不触发数据加载——加载由 ViewModel.$activeSource sink 统一负责
        resetAllFilters(reloadData: false)
        // 换源会改变网格几何（壁纸引擎源 = 1:1 封面 + 多一列）：即使新旧源条目数恰好相同，
        // 也强制让 AppKit 网格按新列数/新封面比例重排一次。
        gridLayoutRefreshToken &+= 1
    }

    private func handleWorkshopURLSubmit() {
        let url = workshopURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else {
            workshopURLError = t("common.enterURL")
            return
        }
        isResolvingWorkshopURL = true
        workshopURLError = nil
        Task {
            do {
                let isWE = WorkshopService.extractWorkshopID(from: url) != nil
                let isVSThemes = URL(string: url).map(VSThemesParser.isWallpaperDetailURL) ?? false
                let isDongTai = DynamicWallpaperService.shared.canHandleOSSURL(url)
                let isLW4F = LiveWallpapers4FreeService.isLiveWallpapers4FreeURL(url)
                let isWallsflow = url.lowercased().contains("wallsflow.com")
                let isMotionBG = url.lowercased().contains("motionbgs.com")
                let item: MediaItem
                if isWE {
                    item = try await viewModel.resolveWorkshopItemByURL(url)
                } else if isVSThemes {
                    item = try await viewModel.resolveVSThemesItemByURL(url)
                } else if isDongTai {
                    item = try await viewModel.resolveDongTaiItemByURL(url)
                } else if isLW4F {
                    item = try await viewModel.resolveLiveWallpapers4FreeItemByURL(url)
                } else if isWallsflow {
                    item = try await viewModel.resolveWallsflowItemByURL(url)
                } else if isMotionBG {
                    item = try await viewModel.resolveMotionBGItemByURL(url)
                } else {
                    throw NSError(
                        domain: "WaifuX",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: t("无法解析此链接，仅支持 Steam Workshop / VSThemes / MotionBG / LiveWallpapers4Free / Wallsflow / 动态桌面 OSS 链接")]
                    )
                }
                await MainActor.run {
                    isResolvingWorkshopURL = false
                    showWorkshopURLSheet = false
                    workshopURLInput = ""
                    onPrepareCardTransition?(nil)
                    viewModel.preserveExploreFeedForDetailNavigation()
                    selectedMedia = item
                }
            } catch {
                await MainActor.run {
                    isResolvingWorkshopURL = false
                    workshopURLError = error.localizedDescription
                }
            }
        }
    }

    private func triggerLoadMore() {
        guard viewModel.hasMorePages,
              !viewModel.isLoading,
              !isLoadingMore,
              !viewModel.isLoadingMore else {
            scrollCoordinator.wasNearBottom = false
            return
        }

        // ⛔ 冷却期内不触发 loadMore（防止 contentSize 增长后的无限级联）
        if let cooldown = loadMoreCooldownUntil, Date() < cooldown {
            scrollCoordinator.wasNearBottom = false
            return
        }

        isLoadingMore = true
        loadMoreFailed = false
        loadMoreTask?.cancel()
        let generation = loadMoreGeneration
        loadMoreGeneration &+= 1
        loadMoreTask = Task { [generation] in
            await viewModel.loadMoreFeed()
            await MainActor.run {
                // 只有最新的 task 才能更新 UI：generation 被捕获后 loadMoreGeneration 已 +1，
                // 若期间有新 task 创建则 loadMoreGeneration 会继续 +1，此时 guard 不成立跳过
                guard loadMoreGeneration == generation + 1 else { return }
                if viewModel.hasMorePages && viewModel.errorMessage != nil {
                    loadMoreFailed = true
                }
                // ⚡ 设置 1.5s 冷却期 + 0.5s 延迟释放 isLoadingMore，双重防护
                loadMoreCooldownUntil = Date().addingTimeInterval(1.5)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    isLoadingMore = false
                }
                // contentSize 稳定后再允许下一次触底加载（AppKit near-bottom 会反复回调）
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
                    scrollCoordinator.wasNearBottom = false
                }
            }
        }
    }

    private func scheduleLoadMoreFromScroll() {
        scrollCoordinator.pendingLoadMoreTask?.cancel()
        let task = DispatchWorkItem { [self] in
            triggerLoadMore()
        }
        scrollCoordinator.pendingLoadMoreTask = task
        DispatchQueue.main.async(execute: task)
    }

    private func resetAllFilters(reloadData: Bool = false) {
        isApplyingProgrammaticReset = true
        searchText = ""
        mediaSearchQuery = ""
        translationBridge.reset()
        selectedHotTag = nil
        selectedWorkshopTags = []
        selectedWorkshopType = .all
        selectedWorkshopContentLevel = .everyone
        selectedWorkshopResolution = nil
        // 切换源 / 清除筛选时保留用户持久化过的排序
        selectedWorkshopSort = WorkshopSortOption(rawValue: viewModel.workshopSortMenuRawValue) ?? .trendWeek
        selectedDongTaiCategories = []
        selectedDongTaiListType = .all
        selectedDongTaiSort = viewModel.dongtaiSortBy
        dongtaiFilterAudio = nil
        dongtaiFilterFourK = nil
        let wasVSThemesMobile = workshopSourceManager.activeSource == .vsthemes
            && viewModel.vsthemesDeviceKind == .mobile
        selectedWallsflowCategorySlug = "live-wallpapers"
        selectedVSThemesCategorySlug = nil
        selectedVSThemesSort = viewModel.vsthemesSort
        selectedVSThemesMobileSort = .all
        selectedLiveWallpapers4FreeCategoryID = nil
        selectedCategory = .all
        selectedSort = .newest
        lastSyncedFirstItemID = nil
        loadMoreFailed = false
        viewModel.errorMessage = nil
        prepareForFeedReplacement()
        if wasVSThemesMobile {
            // 从移动端 9:16 竖屏网格重置回 PC 16:10 网格时强制刷新列宽与卡片几何
            gridLayoutRefreshToken &+= 1
        }

        if reloadData {
            reloadDefaultFeedAfterReset()
        }
        // 仅屏蔽本轮同步状态回写触发的 SwiftUI onChange，避免在数秒网络加载期间吞掉用户后续操作
        Task { @MainActor in
            await Task.yield()
            isApplyingProgrammaticReset = false
        }
    }

    private func reloadDefaultFeedAfterReset() {
        searchTask?.cancel()
        loadMoreTask?.cancel()

        pendingSearchText = nil
        isLoadingMore = false
        isInitialLoading = viewModel.items.isEmpty

        searchTask = Task { @MainActor in
            defer {
                isInitialLoading = false
                searchTask = nil
            }

            await viewModel.resetAndLoadDefaultFeed()

            syncAtmosphereIfNeeded()
        }
    }

    private func prepareForFeedReplacement() {
        loadMoreTask?.cancel()
        scrollCoordinator.cancelPendingWork()
        isLoadingMore = false
        loadMoreFailed = false
        showScrollToTop = false
        // 整表替换：滚回顶部 + 展开.header + 通知 AppKit 网格重配（数量可能恰好不变）
        expandHeaderFully()
        gridScrollToTopToken &+= 1
        gridContentRefreshToken &+= 1
    }

    private func cancelTasks() {
        searchTask?.cancel()
        loadMoreTask?.cancel()
        scrollCoordinator.cancelPendingWork()

        searchTask = nil
        loadMoreTask = nil
        isLoadingMore = false
    }

    private func syncAtmosphereIfNeeded() {
        let items = viewModel.items
        let newFirstID = items.first?.id
        guard newFirstID != lastSyncedFirstItemID else { return }
        lastSyncedFirstItemID = newFirstID
        DispatchQueue.main.async {
            guard lastSyncedFirstItemID == newFirstID else { return }
            exploreAtmosphere.updateFirstMedia(items.first)
        }
    }

    private func randomizeAtmosphere() {
        guard !viewModel.items.isEmpty else { return }
        let random = viewModel.items.randomElement()!
        exploreAtmosphere.updateFromImageURL(
            random.coverImageURL,
            keyPrefix: "rand-media"
        )
    }

    private func formattedCount(_ count: Int) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: count), number: .decimal)
    }

}

private func formatCompactCount(_ count: Int) -> String {
    if count >= 1_000_000 {
        return String(format: "%.1fM", Double(count) / 1_000_000)
    } else if count >= 1_000 {
        return String(format: "%.1fK", Double(count) / 1_000)
    }
    return "\(count)"
}

// MARK: - Models & Enums

private enum MediaSortOption: String, CaseIterable, SortOptionProtocol {
    case newest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .newest: return t("sort.newest")
        }
    }

    var menuTitle: String {
        switch self {
        case .newest: return t("sortByNewest")
        }
    }
}

private enum MediaHotTag: String, CaseIterable, Identifiable {
    case anime
    case rain
    case cyberpunk
    case nature
    case game
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .anime: return t("filter.anime")
        case .rain: return t("filter.rain")
        case .cyberpunk: return t("filter.cyberpunk")
        case .nature: return t("filter.nature2")
        case .game: return t("filter.game")
        case .dark: return t("filter.dark")
        }
    }

    var isServerSide: Bool {
        serverSlug != nil
    }

    var serverSlug: String? {
        switch self {
        case .anime: return "anime"
        case .rain: return "rain"
        case .cyberpunk: return "cyberpunk"
        case .nature: return "nature"
        case .game: return "games"
        case .dark: return "dark"
        }
    }
}

private enum MediaCategory: String, CaseIterable, Identifiable {
    case all, anime, games, superhero, nature, car, tv, fantasy, space
    case technology, holiday, animal, horror, football, japan, helloKitty

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return t("filter.all")
        case .anime: return t("filter.anime")
        case .games: return t("filter.games")
        case .superhero: return t("filter.superhero")
        case .nature: return t("filter.nature2")
        case .car: return t("filter.car")
        case .tv: return t("filter.tv")
        case .fantasy: return t("filter.fantasy")
        case .space: return t("filter.space")
        case .technology: return t("filter.technology2")
        case .holiday: return t("filter.holiday")
        case .animal: return t("filter.animal")
        case .horror: return t("filter.horror")
        case .football: return t("filter.football")
        case .japan: return t("filter.japan")
        case .helloKitty: return "Hello Kitty"
        }
    }

    var slug: String {
        switch self {
        case .all: return ""
        case .helloKitty: return "hello-kitty"
        default: return rawValue
        }
    }

    var icon: String {
        switch self {
        case .all: return "sparkles"
        case .anime: return "person.crop.rectangle.stack.fill"
        case .games: return "gamecontroller.fill"
        case .superhero: return "bolt.shield.fill"
        case .nature: return "leaf.fill"
        case .car: return "car.side.fill"
        case .tv: return "film.stack.fill"
        case .fantasy: return "wand.and.stars"
        case .space: return "sparkles.tv"
        case .technology: return "cpu.fill"
        case .holiday: return "gift.fill"
        case .animal: return "pawprint.fill"
        case .horror: return "moon.stars.fill"
        case .football: return "soccerball"
        case .japan: return "building.columns.fill"
        case .helloKitty: return "heart.fill"
        }
    }

    var accentColors: [String] {
        switch self {
        case .all: return ["5A7CFF", "20C1FF"]
        case .anime: return ["FF88C7", "7747FF"]
        case .games: return ["62D4FF", "4E66FF"]
        case .superhero: return ["FFB15B", "E14949"]
        case .nature: return ["98E978", "3AA565"]
        case .car: return ["FFD66E", "FF8B3D"]
        case .tv: return ["63A3FF", "6D42FF"]
        case .fantasy: return ["F17CF5", "5F67FF"]
        case .space: return ["B1C9FF", "5B75FF"]
        case .technology: return ["4FF4D6", "1AB9A5"]
        case .holiday: return ["FF6B6B", "EE5A6E"]
        case .animal: return ["C8A876", "8B7355"]
        case .horror: return ["8B0000", "4A0000"]
        case .football: return ["4CAF50", "2E7D32"]
        case .japan: return ["FFB7C5", "E85D75"]
        case .helloKitty: return ["FF69B4", "FF1493"]
        }
    }
}

// MARK: - 媒体探索页氛围背景（独立观察视频壁纸播放状态）
/// 从 MediaExploreContentView 下沉而来：自行观察 VideoWallpaperManager / WallpaperEngineXBridge，
/// 仅当播放状态变化时重建本背景视图，避免整个媒体探索页 body 重算。
private struct MediaExploreAtmosphereBackground: View {
    let tint: ExploreAtmosphereTint
    let referenceImage: NSImage?
    let isLightMode: Bool
    let dotGridOpacity: Double
    let grainIntensity: Double

    @ObservedObject private var videoWallpaperManager = VideoWallpaperManager.shared
    @ObservedObject private var wallpaperEngineBridge = WallpaperEngineXBridge.shared

    /// 动态壁纸正在播放时启用轻量特效，降低 GPU/WindowServer 压力
    private var shouldUseLightweightEffects: Bool {
        (videoWallpaperManager.isVideoWallpaperActive && !videoWallpaperManager.isPaused) ||
        (wallpaperEngineBridge.isControllingExternalEngine && !wallpaperEngineBridge.isExternalPaused)
    }

    var body: some View {
        ArcAtmosphereBackground(
            tint: tint,
            referenceImage: shouldUseLightweightEffects ? nil : referenceImage,
            isLightMode: isLightMode,
            dotGridOpacity: dotGridOpacity,
            useNoise: true,
            grainIntensity: grainIntensity,
            lightweight: shouldUseLightweightEffects
        )
        // 把多层渐变+点阵+噪点合并成一个 Metal 纹理，减少 WindowServer 合成层数
        .drawingGroup(opaque: true)
    }
}

private struct WorkshopActiveFilterChip: View {
    let title: String
    let accentHex: String
    let onRemove: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: onRemove) {
            HStack(spacing: 8) {
                Circle().fill(Color(hex: "#\(accentHex)")).frame(width: 8, height: 8)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ArcBackgroundSettings.shared.primaryText.opacity(0.94))
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(ArcBackgroundSettings.shared.secondaryText.opacity(isHovered ? 0.98 : 0.78))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                ZStack {
                    Capsule(style: .continuous).fill(.ultraThinMaterial)
                    Capsule(style: .continuous).fill(Color(hex: "#\(accentHex)").opacity(0.12))
                }
            )
            .overlay(
                Capsule(style: .continuous)
                    .stroke(Color(hex: "#\(accentHex)").opacity(0.3), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered ? 1.02 : 1.0)
        .animation(AppFluidMotion.hoverEase, value: isHovered)
        .onHover { isHovered = $0 }
    }
}


// MARK: - Workshop 排序选项

private enum WorkshopSortOption: String, CaseIterable, SortOptionProtocol {
    case trendToday = "trend_1"
    case trendWeek = "trend_7"
    case trendMonth = "trend_30"
    case trendQuarter = "trend_90"
    case trendYear = "trend_365"
    case trendAll = "trend"
    case updated = "updated"
    case created = "created"
    case topRated = "toprated"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .trendToday: return t("workshop.sort.trendToday")
        case .trendWeek: return t("workshop.sort.trendWeek")
        case .trendMonth: return t("workshop.sort.trendMonth")
        case .trendQuarter: return t("workshop.sort.trendQuarter")
        case .trendYear: return t("workshop.sort.trendYear")
        case .trendAll: return t("workshop.sort.trendAll")
        case .updated: return t("workshop.sort.updated")
        case .created: return t("workshop.sort.created")
        case .topRated: return t("workshop.sort.topRated")
        }
    }

    var menuTitle: String { title }

    /// 映射到 WorkshopSearchParams.SortOption
    var sortBy: WorkshopSearchParams.SortOption {
        switch self {
        case .trendToday, .trendWeek, .trendMonth, .trendQuarter, .trendYear, .trendAll:
            return .ranked
        case .updated:
            return .updated
        case .created:
            return .created
        case .topRated:
            return .topRated
        }
    }

    /// 时间范围（仅对热门趋势有效），nil = 全部时间
    var days: Int? {
        switch self {
        case .trendToday: return 1
        case .trendWeek: return 7
        case .trendMonth: return 30
        case .trendQuarter: return 90
        case .trendYear: return 365
        case .trendAll, .updated, .created, .topRated:
            return nil
        }
    }
}

// MARK: - Workshop URL 输入按钮

struct WorkshopURLInputButton: View {
    let tint: Color
    let action: () -> Void
    @ObservedObject private var arcSettings = ArcBackgroundSettings.shared
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "link")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(arcSettings.primaryText.opacity(0.92))
                .frame(width: 46, height: 46)
                .contentShape(Circle())
                .arcFrostedCircle(
                    intensity: arcSettings.frostedIntensity,
                    isLightMode: arcSettings.isLightMode,
                    accentColor: tint
                )
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered ? 1.05 : 1.0)
        .animation(AppFluidMotion.hoverEase, value: isHovered)
        .onHover { isHovered = $0 }
        .help(t("通过链接打开壁纸"))
    }
}

// MARK: - Workshop URL 输入弹窗

struct WorkshopURLInputSheet: View {
    @Binding var urlInput: String
    let errorMessage: String?
    let isLoading: Bool
    let onSubmit: () -> Void
    let onDismiss: () -> Void
    /// 弹窗标题（壁纸探索 / 媒体探索各自传入）
    var title: String = t("通过链接打开壁纸")
    /// 输入框占位符
    var placeholder: String = t("粘贴壁纸链接...")
    /// 支持格式说明（与当前页可解析的源对齐）
    var supportedFormatsHint: String = t("支持格式：steamcommunity.com/sharedfiles/filedetails/?id=1234567890 或 motionbgs.com/xxx")

    @FocusState private var isInputFocused: Bool

    var body: some View {
        VStack(spacing: 20) {
            // Header
            HStack {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.94))
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(.white.opacity(0.10)))
                }
                .buttonStyle(.plain)
            }

            // Input
            VStack(alignment: .leading, spacing: 8) {
                TextField(placeholder, text: $urlInput, axis: .vertical)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.92))
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(.white.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(.white.opacity(0.14), lineWidth: 1)
                    )
                    .focused($isInputFocused)
                    .onSubmit {
                        if !isLoading { onSubmit() }
                    }

                if let error = errorMessage {
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.red.opacity(0.85))
                        .transition(.opacity)
                }

                Text(supportedFormatsHint)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
            }

                // Buttons
                HStack(spacing: 12) {
                    Button(action: onDismiss) {
                        Text(t("cancel"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.78))
                            .frame(maxWidth: .infinity)
                            .frame(height: 36)
                            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .liquidGlassSurface(
                                .regular,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)

                    Button(action: onSubmit) {
                        HStack(spacing: 6) {
                            if isLoading {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.8)
                            }
                            Text(t("confirm"))
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        // 主色调加重到 0.50：固定深色液态玻璃上保持主按钮辨识度
                        .liquidGlassSurface(
                            .max,
                            tint: Color.accentColor.opacity(0.50),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isLoading || urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(24)
            .frame(width: 420)
            .liquidGlassSurface(
                .prominent,
                in: RoundedRectangle(cornerRadius: 24, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.white.opacity(0.16), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(0.32), radius: 28, y: 12)
            .environment(\.colorScheme, .dark)
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    isInputFocused = true
                }
            }
    }
}

/// 动态桌面数据源手动同步按钮（独立观察 DynamicWallpaperService，避免触发整个探索页 body 重算）
private struct DongTaiSyncButton: View {
    let tint: Color
    let onSync: () async -> Void

    @ObservedObject private var service = DynamicWallpaperService.shared
    @ObservedObject private var arcSettings = ArcBackgroundSettings.shared
    @State private var isHovered = false
    @State private var dismissTask: Task<Void, Never>?

    private var labelText: String {
        if service.isSyncing {
            return t("dongtai.sync.syncing")
        }
        switch service.lastSyncFeedback {
        case .updated(let addedCount, _):
            if addedCount > 0 {
                return String(format: t("dongtai.sync.updated"), addedCount)
            }
            return t("dongtai.sync.refreshed")
        case .upToDate:
            return t("dongtai.sync.upToDate")
        case .failed:
            return t("dongtai.sync.failed")
        case nil:
            return t("dongtai.sync.check")
        }
    }

    private var iconName: String {
        switch service.lastSyncFeedback {
        case .updated, .upToDate:
            return "checkmark.circle.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        case nil:
            return "arrow.triangle.2.circlepath"
        }
    }

    private var accentForeground: Color {
        switch service.lastSyncFeedback {
        case .updated, .upToDate:
            return LiquidGlassColors.onlineGreen
        case .failed:
            return Color.orange
        case nil:
            return arcSettings.primaryText.opacity(isHovered ? 0.94 : 0.78)
        }
    }

    var body: some View {
        Button {
            guard !service.isSyncing else { return }
            Task { await onSync() }
        } label: {
            HStack(spacing: 6) {
                if service.isSyncing {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.85)
                } else {
                    Image(systemName: iconName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accentForeground)
                }
                Text(labelText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(service.lastSyncFeedback == nil ? accentForeground : arcSettings.primaryText.opacity(0.9))
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .liquidGlassSurface(.subtle, in: Capsule(), lightweight: true)
            .overlay {
                Capsule()
                    .fill(tint.opacity(isHovered ? 0.12 : 0))
                    .overlay {
                        Capsule()
                            .stroke(
                                arcSettings.isLightMode
                                    ? Color.black.opacity(isHovered ? 0.20 : 0.10)
                                    : Color.white.opacity(isHovered ? 0.28 : 0.14),
                                lineWidth: 0.5
                            )
                    }
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .disabled(service.isSyncing)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
        .onChange(of: service.lastSyncFeedback) { _, newValue in
            dismissTask?.cancel()
            guard newValue != nil else { return }
            dismissTask = Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled else { return }
                service.clearSyncFeedback()
            }
        }
        .onDisappear {
            dismissTask?.cancel()
        }
    }
}

//

// SortMenu 适配：协议定义在 Components 层，Services 不反向依赖。
extension VSThemesParser.Sort: SortOptionProtocol {}
extension VSThemesParser.MobileSort: SortOptionProtocol {}

/// 壁纸引擎（Steam）源快捷登录按钮：与 VSThemes / Pixiv 同款胶囊样式。
/// 独立观察 `SteamServiceManager`，避免扫码轮换状态驱动整页瀑布流重算。
private struct WorkshopSteamAccountButton: View {
    let tint: Color
    let onLoggedOut: () -> Void

    @ObservedObject private var steamService = SteamServiceManager.shared
    @ObservedObject private var sourceManager = WorkshopSourceManager.shared
    @State private var showLoginSheet = false

    private var isLoggedIn: Bool {
        steamService.isLoggedIn || sourceManager.hasStoredSteamIdentity
    }

    private var isLoginInProgress: Bool {
        guard !isLoggedIn else { return false }
        switch steamService.loginState {
        case .loggingIn, .waitingForQR, .waitingForMobileConfirmation, .waitingForCode:
            return true
        case .idle, .success, .failed:
            return false
        }
    }

    var body: some View {
        SiteAccountButton(
            tint: tint,
            isLoggedIn: isLoggedIn,
            isBusy: isLoginInProgress && !showLoginSheet
        ) {
            if isLoggedIn {
                SteamServiceManager.shared.logout()
                sourceManager.clearSteamIdentity()
                onLoggedOut()
            } else {
                showLoginSheet = true
            }
        }
        .sheet(isPresented: $showLoginSheet) {
            SteamServiceLoginSheet()
        }
    }
}
