import SwiftUI
import Kingfisher
import AppKit
import AVFoundation

// MARK: - Scroll State
private final class LibraryScrollRuntimeState: ObservableObject {
    var currentOffset: CGFloat = 0
    var lastWallpaperPrefetchBucket: Int?
    var wallpaperPrefetchTask: Task<Void, Never>?
    var lastMediaPrefetchBucket: Int?
    var lastAnimePrefetchBucket: Int?
    /// 不发布到 SwiftUI，仅记录滚停时应从哪张可见卡继续预取。
    var lastWallpaperItemID: String?
    var lastMediaItemID: String?
    var lastAnimeItemID: String?
}

// MARK: - Scroll 观察与恢复辅助组件
/// 直接观察底层 NSScrollView，避免滚动时通过 PreferenceKey 持续触发整棵 SwiftUI 内容重算。
private struct LibraryScrollObserver: NSViewRepresentable {
    let restoreOffset: CGFloat
    let restoreTrigger: Int
    let onScroll: (CGFloat) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        scheduleInstall(from: view, context: context)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onScroll = onScroll
        scheduleInstall(from: nsView, context: context)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onScroll: onScroll)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopObserving()
    }

    private func scheduleInstall(from view: NSView, context: Context) {
        DispatchQueue.main.async {
            context.coordinator.install(
                from: view,
                restoreOffset: restoreOffset,
                restoreTrigger: restoreTrigger
            )
        }
    }

    @MainActor
    final class Coordinator {
        var onScroll: (CGFloat) -> Void
        private weak var observedScrollView: NSScrollView?
        private var boundsObserver: NSObjectProtocol?
        private var lastRestoreTrigger = -1

        init(onScroll: @escaping (CGFloat) -> Void) {
            self.onScroll = onScroll
        }

        func install(from view: NSView, restoreOffset: CGFloat, restoreTrigger: Int) {
            guard let scrollView = findParentScrollView(from: view) else { return }

            if observedScrollView !== scrollView {
                stopObserving()
                observedScrollView = scrollView
                scrollView.contentView.postsBoundsChangedNotifications = true
                boundsObserver = NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification,
                    object: scrollView.contentView,
                    queue: .main
                ) { [weak self, weak scrollView] _ in
                    guard let scrollView else { return }
                    MainActor.assumeIsolated { self?.handleScroll(scrollView) }
                }
            }

            if restoreTrigger != lastRestoreTrigger {
                lastRestoreTrigger = restoreTrigger
                restore(scrollView: scrollView, targetOffset: restoreOffset)
            }

            handleScroll(scrollView)
        }

        func stopObserving() {
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
            }
            boundsObserver = nil
            observedScrollView = nil
        }

        private func handleScroll(_ scrollView: NSScrollView) {
            onScroll(max(0, scrollView.contentView.bounds.origin.y))
        }

        private func restore(scrollView: NSScrollView, targetOffset: CGFloat) {
            guard targetOffset > 0 else { return }
            let currentY = scrollView.contentView.bounds.origin.y
            if abs(currentY - targetOffset) > 1 {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetOffset))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }

        private func findParentScrollView(from view: NSView) -> NSScrollView? {
            var current = view.superview
            while let candidate = current {
                if let scrollView = candidate as? NSScrollView {
                    return scrollView
                }
                current = candidate.superview
            }
            return nil
        }
    }
}

/// <#Description#>
struct MyLibraryContentView: View {
    // 共享 AppDelegate 持有的全局 ViewModel 实例（与首页/壁纸探索/媒体探索共用）。
    // ⚠️ 不用 @ObservedObject：WallpaperViewModel / MediaExploreViewModel 各有大量
    // @Published（探索页 searchQuery/isLoading 等），任一变化都会刷整页库 body。
    // 库内容变更只听 libraryContentRevision（onReceive），数据用 viewModel.xxx 命令式读取。
    let viewModel: WallpaperViewModel
    let mediaViewModel: MediaExploreViewModel
    // 注意：ArcBackgroundSettings / CurrentWallpaperService / WorkshopSourceManager /
    // FolderLockService / AnimeFavoriteStore 均不在顶层 @ObservedObject。
    // - 背景 → LibraryAtmosphereBackground 自行观察
    // - 当前壁纸标记 → activeWallpaperRevision 快照 + 卡片布尔
    // - 文件夹解锁 → folderUnlockRevision 快照
    // - 动漫收藏 / Steam 配置 → 事件驱动写 @State，不订阅整对象
    // 命令式访问共享单例（不订阅 objectWillChange）
    private let folderStore = LibraryFolderStore.shared
    private let gridOrderStore = LibraryGridOrderStore.shared
    private let workshopSourceManager = WorkshopSourceManager.shared
    private let animeFavoriteStore = AnimeFavoriteStore.shared
    @ObservedObject private var animeDownloadStore = AnimeDownloadStore.shared
    @Environment(\.mainTopBarContentPadding) private var mainTopBarContentPadding
    @Environment(\.themeColors) private var themeColors
    @Environment(\.arcIsLightMode) private var isLightMode

    // 分类筛选
    @State private var selectedContentType: ContentType = .wallpaper
    @Binding var selectedWallpaper: Wallpaper?
    @Binding var selectedMedia: MediaItem?
    @Binding var selectedAnime: AnimeSearchResult?
    @Binding var wallpaperContext: [Wallpaper]
    @Binding var mediaContext: [MediaItem]
    let isVisible: Bool
    // 默认值必须为 var 才会保留在 Swift 自动生成的 memberwise init 参数中。
    var onPrepareCardTransition: ((CardTransitionSource?) -> Void)? = nil
    @State private var animeFavorites: [AnimeSearchResult] = []
    @State private var animeDownloadGroups: [AnimeDownloadGroupItem]?

    // 子标签：收藏 / 已下载
    @State private var selectedSubTab: SubTab = .downloads
    @State private var didRestoreLastLibraryPage = false
    @State private var librarySearchQuery = ""
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @FocusState private var isLibrarySearchFocused: Bool
    /// 搜索输入期间不要每个字符都同步重配 NSCollectionView。
    @State private var librarySearchDebounce: DispatchWorkItem?
    @State private var librarySearchTask: Task<Void, Never>?
    @State private var librarySearchGeneration: UInt64 = 0

    // 编辑状态
    @State private var isEditing = false
    @State private var selectedItems = Set<String>()
    /// 本页拖拽排序预期写入的 gridOrderStore revision；-1 表示没有待认领的本地写入。
    @State private var expectedLocalGridOrderRevision = -1
    private struct LibraryUndo {
        let order: LibraryOrderUndo
        let destination: LibraryGridOrderScope?
        let group: String
        let count: Int
    }
    @State private var libraryUndo: LibraryUndo?
    @State private var libraryDensity = 0
    @State private var animeDensity = 0

    // MARK: - AppKit 网格状态（2026-09 迁移：NSCollectionView 自滚动 + cell 真复用）
    /// 收藏/排序/选择/当前壁纸标记等「数量不变但内容变化」时递增，强制重配可见 cell。
    @State private var gridReloadToken: Int = 0
    /// 非发布的会话索引：目录位置与路径不随每一帧触发 SwiftUI。
    @State private var gridSession = LibraryGridSession()
    @State private var quickPreview: CardTransitionSource?
    @State private var previewClosing = false
    /// tab 切回时强制 AppKit 网格重布局。
    @State private var gridLayoutRefreshToken: Int = 0

    // 图片预加载由 onAppear 直接触发，无需追踪可见卡片 ID

    // MARK: - Scroll 恢复
    @StateObject private var libraryScrollRuntimeState = LibraryScrollRuntimeState()
    /// 当前活跃壁纸路径快照（仅路径集合变化时递增，驱动卡片 isCurrent 布尔刷新）
    @State private var activeWallpaperFilePaths: Set<String> = []
    @State private var activeWallpaperURLStrings: Set<String> = []
    @State private var activeWallpaperRevision: UInt = 0
    /// 文件夹解锁集合变化时递增，驱动文件夹卡锁态刷新（不观察 FolderLockService 全对象）
    @State private var folderUnlockRevision: UInt = 0
    /// 详情页导航前保存的滚动位置（>=0 表示需要恢复）
    @State private var savedLibraryScrollOffset: CGFloat = -1
    /// 恢复成功后自增，驱动 LibraryScrollRestorer 重新触发
    @State private var libraryScrollRestoreToken: Int = 0
    /// 库页首次出现时完成一次本地引导（索引 + 当前目录列表）。
    /// 首页/探索的网络 initialLoad 不属于本地库依赖，绝不能拖住首屏骨架。
    /// 详情往返的 re-appear 不再重跑：详情打开期间 revision publisher 仍在线上，
    /// 数据变化已通过 debouncedUpdate 流入网格；重跑只会白白 gridReloadToken++
    /// 触发整网格 reconfigure + 重发网络请求。
    @State private var didBootstrapLibraryGrid = false

    // 壁纸比例筛选
    @State private var wallpaperRatioFilter: WallpaperRatioFilter = .all
    // 媒体比例筛选
    @State private var mediaRatioFilter: WallpaperRatioFilter = .all

    // 缓存壁纸和媒体列表，避免 computed property 在 body 重绘时反复 map/filter
    @State private var wallpaperItems: [AnyWallpaperItem] = []
    @State private var mediaItems: [AnyMediaItem] = []
    /// 未应用文字搜索的当前目录快照；搜索只在此快照上做后台筛选，
    /// 避免连续输入时反复从服务层重建整个列表。
    @State private var wallpaperSearchBaseItems: [AnyWallpaperItem] = []
    @State private var mediaSearchBaseItems: [AnyMediaItem] = []
    @State private var wallpaperSearchEntries: [LibrarySearchEntry] = []
    @State private var mediaSearchEntries: [LibrarySearchEntry] = []
    @State private var wallpaperFolderDisplay: [String: FolderDisplayInfo] = [:]
    @State private var mediaFolderDisplay: [String: FolderDisplayInfo] = [:]
    // ⚡ 滚动 prefetch 用的 ID→Index 字典缓存（O(1) 查找替代 firstIndex(where:) O(N)）。
    @State private var wallpaperGrid = LibrarySnapshot<AnyWallpaperItem>()
    @State private var mediaGrid = LibrarySnapshot<AnyMediaItem>()
    @State private var animeIDIndexCache: [String: Int] = [:]
    @State private var updateWallpaperDebounce: DispatchWorkItem?
    @State private var updateMediaDebounce: DispatchWorkItem?
    /// 懒构建标记：非当前类型的列表被外部修订时只标脏，切过去/回可见时才重建。
    /// 避免隐藏媒体库变化推动当前壁纸页做全量派生并重配可见 cell（反之亦然）。
    @State private var wallpaperItemsStale = false
    @State private var mediaItemsStale = false
    /// 封面后台预热的防抖任务：目录切换/搜索/收藏变化会连续重建网格，只跑最后一次。
    @State private var coverBackfillDebounce: Task<Void, Never>?
    /// 首次进入库页时的加载占位：数据快照（由 Helper 异步推送）与本地索引就绪前显示骨架，
    /// 避免「还没有数据」被误渲染成「没有下载」。只在进程内第一次进入时为 true。
    @State private var libraryFirstLoadPlaceholderVisible = true
    /// 后台服务连接状态。库记录只由 Helper 异步推送，断连时列表必然为空 ——
    /// 必须观察它，才能在空列表时把「服务没连上」和「确实没有内容」区分开。
    @ObservedObject private var helper = BackgroundAgentClient.shared
    /// 等库快照的兜底位：Helper 连着但迟迟不交付快照（或压根没连上）时置 true，
    /// 让骨架收摊并显示「后台服务未连接」，而不是无限骨架。
    /// 注意这不是「加载完成」信号：超时后仍没有快照时，列表为空**不能**判成
    /// 「没有下载」，只有 `librarySnapshotIsArrived` 才允许显示真的空态。
    @State private var librarySnapshotWaitTimedOut = false
    @State private var librarySnapshotWatchdog: Task<Void, Never>?
    /// 拉取任务的世代号：被取消的旧任务结束时不能把新任务的句柄抹掉。
    @State private var librarySnapshotFetchGeneration: UInt64 = 0
    /// 快照到达后「等缓存重建 → 构建列表」的任务句柄（重复到达只保最后一次）。
    @State private var librarySnapshotRebuildTask: Task<Void, Never>?
    /// 当前内容页（类型 + 子标签 + 目录）是否已经真正构建过一次。
    /// 快照到达 ≠ 网格有数据：列表由 ViewModel 的 revision 去抖重建，比快照晚一步。
    /// 骨架必须等「到达 + 已构建」，否则撤下瞬间仍是空列表。
    @State private var libraryCurrentPageIsBuilt = false
    private let wallpaperPrefetchNamespace = "library.wallpapers"
    private let mediaPrefetchNamespace = "library.media"
    private let animePrefetchNamespace = "library.anime"

    // 文件夹导航
    @State private var currentWallpaperFolderID: String? = nil
    @State private var currentMediaFolderID: String? = nil
    @State private var wallpaperFolderStack: [String] = []  // 面包屑栈
    @State private var mediaFolderStack: [String] = []  // 面包屑栈
    @State private var folderNavigation = LibraryFolderNavigation()

    // 触摸板双指右滑返回（文件夹内）
    @State private var folderBackSwipeRegistration: UUID?
    @State private var folderBackKeyboardMonitor: Any?

    // 新建文件夹
    @State private var showNewFolderSheet = false
    @State private var newFolderName = ""
    @State private var renamingFolder: LibraryFolder?
    @State private var renameFolderName = ""
    @State private var renamingLibraryItem: LibraryRenameTarget?
    @State private var pendingRedownloadMediaFolder: LibraryFolder?
    @State private var showRedownloadMediaFolderConfirm = false
    @State private var pendingRedownloadMediaItem: MediaItem?
    @State private var showRedownloadMediaItemConfirm = false
    @State private var pendingWallpaperDeletion: AnyWallpaperItem?
    @State private var pendingMediaDeletion: AnyMediaItem?
    @State private var showMediaDeletionError = false

    // 添加壁纸到文件夹
    @State private var showAddToFolderSheet = false

    // 拖拽排序 UI 状态
    /// 当前 hover 中的插入位置：插入到该 entry ID 之前。nil = 未 hover 任何插入条。
    @State private var hoveredInsertionID: String? = nil

    // 同步 Steam 订阅
    @State private var isSyncingSubscriptions = false
    @State private var showSyncProfileSheet = false
    @State private var showSyncSelectionSheet = false
    @State private var syncSubscribedItems: [WorkshopWallpaper] = []
    @State private var syncSelectedIDs = Set<String>()
    @State private var syncIsLoadingList = false
    @State private var syncErrorMessage: String?

    // 全部更新（Wallpaper Engine 数据）
    @State private var isUpdatingWorkshopAll = false
    @State private var workshopUpdateDone = 0
    @State private var workshopUpdateTotal = 0
    @State private var showWorkshopUpdateResultAlert = false
    @State private var workshopUpdateResultMessage = ""
    @State private var workshopUpdateResultIsWarning = false

    // 批量订阅本地 Workshop 资源
    @State private var isSubscribingLocalWorkshop = false
    @State private var localWorkshopSubscriptionDone = 0
    @State private var localWorkshopSubscriptionTotal = 0
    @State private var localWorkshopSubscriptionTask: Task<Void, Never>?
    @State private var showLocalWorkshopSubscriptionResult = false
    @State private var localWorkshopSubscriptionMessage = ""
    @State private var localWorkshopSubscriptionIsWarning = false

    enum WallpaperRatioFilter: String, CaseIterable {
        case all = "all"
        case landscape = "landscape"
        case portrait = "portrait"

        var title: String {
            switch self {
            case .all: return LocalizationService.shared.t("filter.all")
            case .landscape: return LocalizationService.shared.t("filter.landscape")
            case .portrait: return LocalizationService.shared.t("filter.portrait")
            }
        }
    }

    enum SubTab: String, CaseIterable {
        case favorites = "favorites"
        case downloads = "downloads"

        var title: String {
            switch self {
            case .favorites: return LocalizationService.shared.t("my.favorites")
            case .downloads: return LocalizationService.shared.t("my.downloads")
            }
        }
    }

    private struct FolderDisplayInfo: Equatable {
        let previewURLs: [URL]
        let itemCount: Int
    }

    private struct LibrarySearchEntry: Sendable {
        let id: String
        let searchableText: String
    }

    /// 文件夹叠图后台预热任务（壁纸/媒体独立，避免互相取消）
    @State private var wallpaperFolderPreviewWarmupTask: Task<Void, Never>?
    @State private var mediaFolderPreviewWarmupTask: Task<Void, Never>?
    /// 当前可见媒体文件夹前 4 张预览涉及的 itemID，用于按需响应后台封面就绪通知。
    @State private var mediaFolderPreviewItemIDs: Set<String> = []

    private enum LastLibraryPageStore {
        private static let contentTypeKey = "my_library_last_content_type_v1"
        private static let subTabKey = "my_library_last_sub_tab_v1"

        static func load() -> (contentType: ContentType, subTab: SubTab)? {
            let defaults = WaifuXPreferences.shared
            guard let contentValue = defaults.string(forKey: contentTypeKey),
                  let contentType = ContentType(rawValue: contentValue) else {
                return nil
            }
            let subTabValue = defaults.string(forKey: subTabKey)
            let subTab = subTabValue.flatMap(SubTab.init(rawValue:)) ?? .downloads
            return (contentType, subTab)
        }

        static func save(contentType: ContentType, subTab: SubTab) {
            let defaults = WaifuXPreferences.shared
            defaults.set(contentType.rawValue, forKey: contentTypeKey)
            defaults.set(subTab.rawValue, forKey: subTabKey)
        }
    }

    private var libraryAtmosphereTint: ExploreAtmosphereTint {
        switch selectedContentType {
        case .wallpaper:
            return .wallpaperFallback
        case .video:
            return .mediaFallback
        case .anime:
            return ExploreAtmosphereTint(
                primary: Color(hex: "FF5A7D"),
                secondary: Color(hex: "8A5CFF"),
                tertiary: Color(hex: "20C1FF"),
                baseTop: Color(hex: "1D2128"),
                baseBottom: Color(hex: "0E1116")
            )
        }
    }

    private var trimmedLibrarySearchQuery: String {
        librarySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasActiveLibrarySearch: Bool {
        !trimmedLibrarySearchQuery.isEmpty
    }

    /// 当前内容类型的数据是否「可信」——可信才允许显示空态，否则显示骨架。
    ///
    /// 判据必须是「快照到没到」，不能是「列表空不空」：库记录由 Helper 异步推送，
    /// 首帧晚到时用空列表判空，会把「还没加载」渲染成「还没有下载壁纸」的假空态
    /// （2026-10-26 用户截图：库里 995 条壁纸，界面说没有下载）。
    /// 旧实现用「任意库类型有记录」+ 1.2s 超时兜底，两个洞都在：别的类型先到达
    /// 就摘掉当前页骨架；Helper 首帧 publish 要等 startRuntime 尾部（实测远超 1.2s），
    /// 超时一到照样塌成假空态。
    private var libraryHelperLooksDown: Bool {
        !helper.isConnected && (helper.lastError != nil || helper.requiresApproval)
    }

    /// 当前内容类型的数据是否可信（可信才允许显示空态，否则显示骨架）。
    /// 快照是一份原子载荷（壁纸 + 媒体 + 两套文件夹），一个到达位覆盖两类内容。
    private var libraryCurrentTypeIsLoaded: Bool {
        // 当前页已经有内容就放行：Helper 短暂重连（换包 / repair）时快照位会
        // 回落，但屏幕上的列表仍然有效，不该被骨架盖回去。
        if libraryHasAnyVisibleContent { return true }
        switch selectedContentType {
        case .wallpaper, .video:
            return libraryHelperLooksDown
                || librarySnapshotWaitTimedOut
                || (helper.librarySnapshotIsArrived && libraryCurrentPageIsBuilt)
        case .anime:
            // 动漫记录在 UI 进程本地磁盘，不经 Helper 快照，无「晚到」问题。
            return true
        }
    }

    /// 当前内容类型下是否已有可显示条目（文件夹也算）。
    private var libraryHasAnyVisibleContent: Bool {
        switch selectedContentType {
        case .wallpaper:
            return !wallpaperItems.isEmpty || !currentWallpaperFolders.isEmpty
        case .video:
            return !mediaItems.isEmpty || !currentMediaFolders.isEmpty
        case .anime:
            return selectedSubTab == .favorites
                ? !currentAnimeItems.isEmpty
                : !animeDownloadStore.records.isEmpty
        }
    }

    /// 骨架显隐：一次性首屏引导，加上「当前类型数据仍不可信」。
    /// 搜索态不参与（命中 0 条要直接显示搜索结果空态）。
    private var libraryGridPlaceholderVisible: Bool {
        guard !hasActiveLibrarySearch else { return false }
        if libraryFirstLoadPlaceholderVisible { return true }
        return !libraryCurrentTypeIsLoaded
    }

    /// 列表为空时，先判断是不是「后台服务没连上」。
    ///
    /// 库记录全部经 `BackgroundRuntimeBridge.observeLibrary` 由 Helper 推送，
    /// Helper 断开时列表必然是空的。此时若照常渲染「还没有下载媒体」，用户
    /// 会以为数据丢了（2026-10-19 用户反馈的正是这个读感），而真实动作是
    /// 恢复后台服务、不是重新下载。
    private var libraryBackendUnavailable: Bool {
        return libraryHelperLooksDown
            // 连接名义上正常、但看门狗到点仍没有快照：按「后台不可用」处理，
            // 比显示「还没有下载壁纸」诚实。
            || (librarySnapshotWaitTimedOut && !helper.librarySnapshotIsArrived)
    }

    /// 空态入口：断连时替换文案，连接正常时保持原有语义。
    @ViewBuilder
    private func libraryEmptySurface(
        title: String,
        subtitle: String,
        icon: String,
        accent: Color
    ) -> some View {
        if libraryBackendUnavailable {
            emptyMediaSurface(
                title: t("library.backend.unavailable.title"),
                subtitle: t("library.backend.unavailable.hint"),
                icon: "bolt.slash",
                accent: accent
            )
        } else {
            emptyMediaSurface(title: title, subtitle: subtitle, icon: icon, accent: accent)
        }
    }

    var body: some View {
        // 性能测量：开启 PERF_TRACE 编译标记后，会在控制台打印触发本 body 的属性来源
        #if PERF_TRACE
        let _ = Self._printChanges()
        #endif
        // body 拆成三段（根内容 / 事件监听 / 弹窗警告），避免单表达式类型检查超时
        librarySheetsAndAlerts(
            libraryDataObservers(libraryInteractionObservers(libraryEventObservers(libraryRootContent)))
        )
    }

    /// 主体内容（背景 + 固定头部 + AppKit 网格）
    private var libraryRootContent: some View {
        ZStack(alignment: .topLeading) {
            if isEditing {
                Color.black.opacity(0.3)
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation {
                            isEditing = false
                            selectedItems.removeAll()
                        }
                    }
                    .allowsHitTesting(true)
            }

            // 背景渲染下沉到独立子视图：自行观察 ArcBackgroundSettings，
            // 外观设置变化只重建本背景，不触发整个库视图 body 重算。
            LibraryAtmosphereBackground(tint: libraryAtmosphereTint)
                // 把多层渐变+点阵+噪点合并成一个 Metal 纹理，减少 WindowServer 合成层数
                .drawingGroup(opaque: true)
                // 滚动时暂停背景重绘（背景是静态的，不需要每帧更新）
                .allowsHitTesting(false)

            GeometryReader { geometry in
                let gutter: CGFloat = 16
                let contentWidth = max(0, geometry.size.width - 2 * gutter)
                let gridConfig = LibraryGridConfig(contentWidth: contentWidth, adjustment: libraryDensity)
                let animeGridConfig = AnimeGridConfig(contentWidth: contentWidth, adjustment: animeDensity)
                let canDisplayPage = libraryPageAccessible

                VStack(spacing: 0) {
                    // 固定头部
                    VStack(alignment: .leading, spacing: 14) {
                        mediaHero
                        libraryControlPanel
                    }
                    .padding(.horizontal, gutter)
                    .padding(.top, mainTopBarContentPadding)
                    .padding(.bottom, 16)

                    // 2026-09 网格迁移：SwiftUI ScrollView + LazyVGrid → ExploreGridContainer
                    // （NSCollectionView 自滚动 + cell 真复用，与壁纸/媒体探索页同构）。
                    // 面包屑固定在网格上方，不再随内容滚出；滚动位置恢复由容器
                    // restoreScrollToken 接管（替代旧 LibraryScrollObserver）。
                    contentSections(config: gridConfig, animeConfig: animeGridConfig)
                        .opacity(canDisplayPage ? 1 : 0)
                        .allowsHitTesting(canDisplayPage)
                        .accessibilityHidden(!canDisplayPage)
                        .padding(.horizontal, gutter)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LibraryWindowAnchor(session: gridSession).frame(width: 0, height: 0))
        .overlay {
            if let quickPreview, isVisible, libraryPageAccessible, !isPresentingLibraryModal {
                LibraryQuickCover(source: quickPreview, localURL: previewImageURL(for: quickPreview.itemID),
                    session: gridSession, closing: previewClosing, requestClose: { previewClosing = true },
                    didClose: {
                        guard self.quickPreview === quickPreview, previewClosing else { return }
                        self.quickPreview = nil
                    })
                    .id(ObjectIdentifier(quickPreview))
                    // 正常关闭由子视图先收回再移除；重锁/切页/失焦直接销毁，不残留退出画面。
                    .transition(.identity)
            }
        }
        .environmentObject(CurrentWallpaperService.shared)
    }

    /// 等本地库缓存重建结束后再构建当前页列表。
    ///
    /// 快照到达 ≠ 缓存已反映快照：VM 的缓存在记录写入后还要重建一会儿，
    /// 直接重建会读到旧的空缓存，出现「撤骨架 → 空态闪现 → 内容」三段跳
    /// （用户说的「占位提前消失」）。重复触发只保最后一次。
    private func rebuildCurrentListsAfterCacheReady(reason: String) {
        librarySnapshotRebuildTask?.cancel()
        librarySnapshotRebuildTask = Task { @MainActor in
            await viewModel.awaitLocalLibraryCacheReady()
            await mediaViewModel.awaitLocalMediaCacheReady()
            // 沉降窗口：VM 的重建是「先起 Task 再 sleep 100ms」，只 await 在飞任务
            // 仍可能早于下一次重建。多等一拍，让「快照到达 → 缓存重建 → 列表构建」
            // 收敛成一次干净的交接，而不是骨架撤下后闪一下空态。
            // 后续若真漏了一拍，重建完成会推 libraryContentRevision → debouncedUpdate
            // → 重新判定 built，所以这里只需吸收常态延迟，不必穷尽时序。
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            rebuildCurrentLibraryLists(reason: reason)
            librarySnapshotRebuildTask = nil
        }
    }

    /// 主动拉库快照（有限次重试），直到快照到达或看门狗到点。
    ///
    /// 不等 Helper 的 publish：Helper 首次 publish 排在 `startRuntime()` 尾部
    /// （渲染器/屏保恢复之后），实测远超旧版 1.2s 兜底，被动等会把骨架塌成
    /// 假空态。Helper 未就绪时这次读明确失败，下一拍再试；到点仍无快照则转
    /// 「后台服务未连接」文案，不把骨架钉死。
    ///
    /// 首屏 `.task` 和每次 `onAppear` 都要调：`.task` 的引导分支只跑一次，
    /// 而离开库页会取消本任务 —— 少了这一处，再进库页就没人再拉快照了。
    private func startLibrarySnapshotFetchIfPending() {
        guard !helper.librarySnapshotIsArrived else { return }
        guard librarySnapshotWatchdog == nil else { return }
        if librarySnapshotWaitTimedOut { librarySnapshotWaitTimedOut = false }
        librarySnapshotFetchGeneration &+= 1
        let generation = librarySnapshotFetchGeneration
        librarySnapshotWatchdog = Task { @MainActor in
            let retryNanoseconds: UInt64 = 700_000_000
            let deadline = Date().addingTimeInterval(15)
            var attempts = 0
            // 无论成功、取消还是到点都要让出句柄（否则「断连后重新拉取」会被
            // 顶部的 guard 挡掉，骨架再也没人推进）；只在自己的世代仍是当前
            // 世代时清，避免被取消的旧任务抹掉新任务的句柄。
            defer {
                if generation == librarySnapshotFetchGeneration {
                    librarySnapshotWatchdog = nil
                }
            }
            while !Task.isCancelled, Date() < deadline {
                if helper.librarySnapshotIsArrived { return }
                attempts += 1
                do {
                    try await BackgroundAgentClient.shared.refreshLibrarySnapshot()
                } catch {
                    // 只记第一次失败：Helper 未就绪时这条必然失败，逐次刷屏
                    // 没有信息量，最终结论由超时日志给出。
                    if attempts == 1 {
                        AppLogger.info(.startup, "[LibraryLoad] 主动拉取库快照失败", metadata: [
                            "attempt": "\(attempts)",
                            "error": error.localizedDescription,
                        ])
                    }
                }
                if helper.librarySnapshotIsArrived { return }
                try? await Task.sleep(nanoseconds: retryNanoseconds)
            }
            guard !Task.isCancelled else { return }
            if !helper.librarySnapshotIsArrived {
                librarySnapshotWaitTimedOut = true
                AppLogger.info(.startup, "[LibraryLoad] 等待库快照超时", metadata: [
                    "attempts": "\(attempts)",
                    "connected": helper.isConnected ? "1" : "0",
                    "lastError": helper.lastError ?? "nil",
                ])
            }
        }
    }

    /// 生命周期 / 数据源 / 状态监听（从 body 拆出，降低类型检查开销）
    private func libraryEventObservers(_ content: some View) -> some View {
        content
        .task {
            // 每次出现都确保本地索引可用（缓存温热时是 no-op；失效时会重建并
            // 经 libraryContentRevision → debouncedUpdate 刷新网格）。
            let loadStart = Date()
            AppLogger.throttled(.error, .general, key: "tabtrace.library.task.start", interval: 2,
                "[TabTrace] 3a.library task start | placeholder=\(libraryFirstLoadPlaceholderVisible ? 1 : 0) bootstrapped=\(didBootstrapLibraryGrid ? 1 : 0)")
            async let wallpaperIndex: Void = viewModel.ensureLocalWallpaperIndex()
            async let mediaIndex: Void = mediaViewModel.ensureLocalMediaIndex()
            _ = await (wallpaperIndex, mediaIndex)
            let indexReady = Date()
            AppLogger.throttled(.error, .general, key: "tabtrace.library.index.ready", interval: 2,
                "[TabTrace] 3b.library index ready | ms=\(Int(indexReady.timeIntervalSince(loadStart) * 1000))")

            // 引导加载只跑一次：详情往返的 re-appear 跳过全量 update 与
            // initialLoad，避免返回时封面整网格重载。
            guard !didBootstrapLibraryGrid else {
                // 兜底：任何路径都不让首屏骨架留在屏幕上。
                libraryFirstLoadPlaceholderVisible = false
                return
            }
            didBootstrapLibraryGrid = true

            // 只构建当前内容类型；另一套标脏，切过去时重建。
            // 避免媒体库 250 条（220 个 WE 目录）与壁纸 995 条同时做全量派生。
            rebuildCurrentLibraryLists(reason: "initial-bootstrap")
            let itemsReady = Date()
            AppLogger.throttled(.error, .general, key: "tabtrace.library.lists.built", interval: 2,
                "[TabTrace] 3c.library lists built | ms=\(Int(itemsReady.timeIntervalSince(indexReady) * 1000))")

            async let initialLoad: Void = viewModel.initialLoad()
            async let animeFavoritesLoad: Void = loadAnimeFavorites()

            startLibrarySnapshotFetchIfPending()

            // 本地库首屏只等本地索引、当前目录构建与 Helper 快照。
            // `initialLoad()` 拉的是首页/探索网络数据；弱网下它可能等待数分钟，
            // 旧代码却把它放在撤骨架之前，导致快照和本地条目已就绪仍永远转圈。
            // 本地索引与当前页列表一就绪，就允许首屏骨架按快照状态收敛；
            // 此后才等待网络初始化，且这段耗时绝不反向遮住本地库。
            libraryFirstLoadPlaceholderVisible = false
            let localReady = Date()
            AppLogger.throttled(.error, .general, key: "tabtrace.library.local.ready", interval: 2,
                "[TabTrace] 3d.library local ready | ms=\(Int(localReady.timeIntervalSince(loadStart) * 1000)) snapshot=\(helper.librarySnapshotIsArrived ? 1 : 0) connected=\(helper.isConnected ? 1 : 0)")
            AppLogger.info(.startup, "[LibraryLoad] 本地库首屏已放行", metadata: [
                "indexMS": Int(indexReady.timeIntervalSince(loadStart) * 1000),
                "itemsMS": Int(itemsReady.timeIntervalSince(indexReady) * 1000),
                "localReadyMS": Int(localReady.timeIntervalSince(loadStart) * 1000),
                "snapshotArrived": helper.librarySnapshotIsArrived ? "1" : "0",
                "pageBuilt": libraryCurrentPageIsBuilt ? "1" : "0",
                "helperConnected": helper.isConnected ? "1" : "0",
                "content": selectedContentType == .wallpaper ? "wallpaper"
                    : (selectedContentType == .video ? "video" : "anime"),
                "counts": "\(wallpaperItems.count)/\(mediaItems.count)",
                "records": "\(WallpaperLibraryService.shared.downloadRecords.count)/\(MediaLibraryService.shared.downloadRecords.count)",
            ])

            // 只等待正在飞行的网络初始化；本地首屏放行仍严格发生在它之前。
            _ = await (initialLoad, animeFavoritesLoad)

            // 网络初始化单独计时，不再冒充本地库加载耗时。
            AppLogger.info(.startup, "[LibraryLoad] 库页附带初始化结束", metadata: [
                "initialLoadMS": Int(Date().timeIntervalSince(localReady) * 1000),
                "snapshotArrived": helper.librarySnapshotIsArrived ? "1" : "0",
            ])
        }
        .onAppear {
            gridSession.isActive = isVisible
            AppLogger.throttled(.error, .general, key: "tabtrace.library.onappear", interval: 2,
                "[TabTrace] 3.library onAppear | placeholder=\(libraryGridPlaceholderVisible ? 1 : 0) typeLoaded=\(libraryCurrentTypeIsLoaded ? 1 : 0) snapshot=\(helper.librarySnapshotIsArrived ? 1 : 0) connected=\(helper.isConnected ? 1 : 0) requiresApproval=\(helper.requiresApproval ? 1 : 0)")
            startLibrarySnapshotFetchIfPending()
            restoreLastLibraryPageIfNeeded()
            // ✅ 从详情返回时触发 ScrollView 滚动位置恢复
            if savedLibraryScrollOffset > 0 {
                libraryScrollRestoreToken += 1
            }
            // 注册触摸板双指右滑返回手势（文件夹内）。
            registerFolderBackSwipeHandler()
            registerFolderBackKeyboardHandler()
            syncActiveWallpaperSnapshot()
            // 详情往返/切回库页：继续上次未补完的封面预热（服务内去重）。
            scheduleLibraryCoverBackfillIfNeeded()
        }
        .onDisappear {
            gridSession.isActive = false
            stopLibraryPrefetchers()
            quickPreview = nil
            librarySnapshotWatchdog?.cancel()
            librarySnapshotWatchdog = nil
            librarySnapshotRebuildTask?.cancel()
            librarySnapshotRebuildTask = nil
            unregisterFolderBackSwipeHandler()
            unregisterFolderBackKeyboardHandler()
            librarySearchDebounce?.cancel()
            librarySearchTask?.cancel()
            coverBackfillDebounce?.cancel()
            coverBackfillDebounce = nil
            wallpaperFolderPreviewWarmupTask?.cancel()
            wallpaperFolderPreviewWarmupTask = nil
            mediaFolderPreviewWarmupTask?.cancel()
            mediaFolderPreviewWarmupTask = nil
            LibraryCoverBackfillService.shared.cancel(reason: "library-disappear")
        }
        .onReceive(animeFavoriteStore.$favorites) { _ in
            Task {
                await loadAnimeFavorites()
            }
        }
        .onChange(of: libraryTabKey, initial: true) { _, _ in
            if selectedContentType == .anime, selectedSubTab == .downloads, animeDownloadGroups == nil {
                animeDownloadGroups = animeDownloadStore.animeGroups
            }
        }
        .onReceive(animeDownloadStore.$records.dropFirst().receive(on: DispatchQueue.main)) { _ in
            guard selectedContentType == .anime, selectedSubTab == .downloads else {
                animeDownloadGroups = nil
                return
            }
            // 缓存按番剧聚合的顺序；同一部番新增一集时组数不变，也要刷新集数和封面。
            animeDownloadGroups = animeDownloadStore.animeGroups
            quickPreview = nil
            gridReloadToken &+= 1
            syncSelectionWithVisibleItems()
        }
    }

    private func libraryInteractionObservers(_ content: some View) -> some View {
        content
        .onReceive(NotificationCenter.default.publisher(for: .libraryScrollDidBecomeIdle)) { _ in
            guard isVisible else { return }
            resumeLibraryPrefetchAfterScroll()
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryMediaThumbnailsDidChange)) { notification in
            guard selectedContentType == .video,
                  !currentMediaFolders.isEmpty,
                  !mediaFolderPreviewItemIDs.isEmpty,
                  let itemIDs = notification.userInfo?["itemIDs"] as? [String],
                  itemIDs.contains(where: { mediaFolderPreviewItemIDs.contains($0) }) else { return }
            refreshMediaFolderDisplayWithoutWarmup()
        }
        .onReceive(NotificationCenter.default.publisher(for: .sceneOfflineBakeThumbnailDidUpdate)) { notification in
            guard selectedContentType == .video,
                  !currentMediaFolders.isEmpty,
                  let updatedItemID = notification.object as? String,
                  mediaFolderPreviewItemIDs.contains(updatedItemID) else { return }
            if let key = (notification.userInfo?["thumbnailURL"] as? URL)?.cacheKey {
                let mediaProcID = GIFAwareMiddleFrameImageProcessor(
                    targetSize: CGSize(width: 384, height: 384),
                    scaleFactor: 2
                ).identifier
                let folderProcIDs = LibraryFolderGridCell.previewBucketSides.map { side in
                    GIFAwareMiddleFrameImageProcessor(
                        targetSize: CGSize(width: side, height: side),
                        scaleFactor: 1
                    ).identifier
                }
                for cache in [KingfisherManager.shared.cache, LibraryCoverImageCache.imageCache] {
                    cache.removeImage(forKey: key)
                    cache.removeImage(forKey: key, processorIdentifier: mediaProcID)
                    for folderProcID in folderProcIDs {
                        cache.removeImage(forKey: key, processorIdentifier: folderProcID)
                    }
                }
            }
            refreshMediaFolderDisplayWithoutWarmup()
        }
        .onChange(of: librarySearchQuery) { _, _ in
            quickPreview = nil
            scheduleLibrarySearchUpdate()
        }
        .onChange(of: gridReloadToken) { _, _ in quickPreview = nil }
        .onReceive(NotificationCenter.default.publisher(for: .appThemeDidChange)) { _ in
            gridReloadToken &+= 1
        }
        .onReceive(folderStore.$wallpaperFolders.dropFirst().receive(on: DispatchQueue.main)) { _ in
            if selectedContentType == .wallpaper { resetInaccessiblePathIfNeeded() }
        }
        .onReceive(folderStore.$mediaFolders.dropFirst().receive(on: DispatchQueue.main)) { _ in
            if selectedContentType == .video { resetInaccessiblePathIfNeeded() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if notification.object as? NSWindow === gridSession.hostView?.window { quickPreview = nil }
        }
        .onChange(of: isVisible) { _, visible in
            gridSession.isActive = visible
            if !visible {
                stopLibraryPrefetchers()
                quickPreview = nil
                isLibrarySearchFocused = false
                persistLastLibraryPage()
            } else {
                restoreLastLibraryPageIfNeeded()
                // 回到库页时同步一次当前壁纸快照（可能在其他页被切换）
                syncActiveWallpaperSnapshot()
                // 库页重新可见：被标脏的另一套列表此时补齐
                rebuildStaleLibraryListsIfNeeded()
                // tab 切回时让 AppKit 网格主动补一次布局
                gridLayoutRefreshToken &+= 1
            }
        }
        // AppKit 网格「数量不变但内容变化」的重配触发器
        .onChange(of: isEditing) { _, _ in
            if !isEditing { _ = gridSession.coordinator?.dismissLibraryFocus() }
            gridReloadToken &+= 1
        }
        .onChange(of: activeWallpaperRevision) { _, _ in
            gridReloadToken &+= 1
        }
        .onChange(of: folderUnlockRevision) { _, _ in
            quickPreview = nil
            resetInaccessiblePathIfNeeded()
            gridReloadToken &+= 1
        }
    }

    private func libraryDataObservers(_ content: some View) -> some View {
        content
        // ViewModel 不再 @ObservedObject：用 publisher 只听库内容 revision
        .onReceive(viewModel.$libraryContentRevision) { _ in
            if selectedContentType == .wallpaper || selectedContentType == .anime {
                debouncedUpdateWallpaperItems()
            } else {
                wallpaperItemsStale = true
            }
        }
        .onReceive(mediaViewModel.$libraryContentRevision) { _ in
            if selectedContentType == .video || selectedContentType == .anime {
                debouncedUpdateMediaItems()
            } else {
                mediaItemsStale = true
            }
        }
        .onChange(of: helper.librarySnapshotIsArrived) { _, arrived in
            guard arrived else {
                // 断连/换 Helper：上一帧快照不再可信，回到「未构建」，并重新起
                // 拉取（当前页此刻仍空，否则骨架会一直钉到用户离开再进来）。
                libraryCurrentPageIsBuilt = false
                startLibrarySnapshotFetchIfPending()
                return
            }
            libraryCurrentPageIsBuilt = false
            librarySnapshotWaitTimedOut = false
            librarySnapshotWatchdog?.cancel()
            librarySnapshotWatchdog = nil
            // 快照到达：先重建当前页列表再放行渲染。顺序反了会出现三段跳
            // （骨架撤下 → 空态闪现 → 内容），正是用户看到的「占位提前消失」。
            rebuildCurrentListsAfterCacheReady(reason: "snapshot-arrived")
            AppLogger.info(.startup, "[LibraryLoad] 库快照到达并重建列表", metadata: [
                "content": selectedContentType == .wallpaper ? "wallpaper"
                    : (selectedContentType == .video ? "video" : "anime"),
                "counts": "\(wallpaperItems.count)/\(mediaItems.count)",
            ])
        }
        .onChange(of: selectedSubTab) { _, _ in
            persistLastLibraryPage()
            restoreLibraryPath()
            rebuildCurrentLibraryLists(reason: "subtab-switch")
            if selectedContentType == .anime {
                gridReloadToken &+= 1
            }
        }
        .onChange(of: wallpaperRatioFilter) { _, _ in
            debouncedUpdateWallpaperItems()
        }
        .onChange(of: mediaRatioFilter) { _, _ in
            debouncedUpdateMediaItems()
        }
        .onReceive(folderStore.$wallpaperFolders) { _ in
            debouncedUpdateWallpaperItems()
        }
        .onReceive(folderStore.$mediaFolders) { _ in
            debouncedUpdateMediaItems()
        }
        .onReceive(gridOrderStore.$revision) { revision in
            handleGridOrderRevision(revision)
        }
        // 当前壁纸 / 文件夹解锁：只在集合真变化时写 @State，避免无关 @Published 刷整页
        .onReceive(CurrentWallpaperService.shared.$activeFilePaths) { paths in
            guard paths != activeWallpaperFilePaths else { return }
            activeWallpaperFilePaths = paths
            activeWallpaperRevision &+= 1
        }
        .onReceive(CurrentWallpaperService.shared.$activeURLStrings) { urls in
            guard urls != activeWallpaperURLStrings else { return }
            activeWallpaperURLStrings = urls
            activeWallpaperRevision &+= 1
        }
        .onReceive(FolderLockService.shared.$unlockedFolderIDs) { _ in
            folderUnlockRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .appShouldReleaseForegroundMemory)) { _ in
            releaseForegroundMemory()
        }
        .onReceive(NotificationCenter.default.publisher(for: .appDidReceiveMemoryPressure)) { _ in
            stopLibraryPrefetchers()
        }
        .onChange(of: selectedContentType) { _, _ in
            persistLastLibraryPage()
            restoreLibraryPath()
            rebuildCurrentLibraryLists(reason: "content-type-switch")
        }
    }

    /// 弹窗 / 警告框挂载（从 body 拆出，降低类型检查开销）
    private func librarySheetsAndAlerts(_ content: some View) -> some View {
        content
        .sheet(isPresented: $showNewFolderSheet) {
            NewFolderSheet(
                folderName: $newFolderName,
                onConfirm: {
                    let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    let contentType: LibraryFolder.FolderContentType = selectedContentType == .wallpaper ? .wallpaper : .media
                    let parentID = selectedContentType == .wallpaper ? currentWallpaperFolderID : currentMediaFolderID
                    let collection: LibraryFolder.FolderCollection = selectedSubTab == .favorites ? .favorites : .downloads
                    folderStore.createFolder(name: name, contentType: contentType, parentID: parentID, collection: collection)
                    newFolderName = ""
                    showNewFolderSheet = false
                    rebuildCurrentLibraryLists(reason: "folder-mutation")
                },
                onCancel: {
                    newFolderName = ""
                    showNewFolderSheet = false
                }
            )
        }
        .sheet(item: $renamingFolder) { folder in
            NewFolderSheet(
                title: t("folder.rename"),
                confirmTitle: t("rename"),
                folderName: $renameFolderName,
                onConfirm: {
                    let name = renameFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    folderStore.renameFolder(id: folder.id, contentType: folder.contentType, newName: name)
                    renameFolderName = ""
                    renamingFolder = nil
                    rebuildCurrentLibraryLists(reason: "folder-mutation")
                },
                onCancel: {
                    renameFolderName = ""
                    renamingFolder = nil
                }
            )
        }
        .sheet(item: $renamingLibraryItem) { target in
            LibraryItemRenameSheet(
                itemID: target.itemID,
                currentLocalFilePath: target.localFilePath,
                initialName: target.initialName,
                onSubmit: { newTitle, renameLocalFile in
                    switch target {
                    case .wallpaper(let wallpaper, _):
                        _ = try await LibraryItemRenameService.shared.renameWallpaper(
                            wallpaperID: wallpaper.id,
                            newTitle: newTitle,
                            renameLocalFile: renameLocalFile
                        )
                    case .media(let item, _):
                        _ = try await LibraryItemRenameService.shared.renameMedia(
                            itemID: item.id,
                            newTitle: newTitle,
                            renameLocalFile: renameLocalFile
                        )
                    }
                    renamingLibraryItem = nil
                    rebuildCurrentLibraryLists(reason: "item-rename")
                },
                onCancel: {
                    renamingLibraryItem = nil
                }
            )
        }
        .sheet(isPresented: $showAddToFolderSheet) {
            addToFolderSheetContent
        }
        .glassAlert(t("folder.redownload.all.media.confirm.title"), isPresented: $showRedownloadMediaFolderConfirm,
                    message: {
                        let count = pendingRedownloadMediaFolder.map {
                            MediaLibraryService.shared.downloadedItems(inFolder: $0.id).count
                        } ?? 0
                        return String(format: t("folder.redownload.all.media.confirm.message"), count)
                    }(),
                    actions: [
                        GlassAlertAction(t("folder.redownload.all.media"), role: .destructive) {
                            guard let folder = pendingRedownloadMediaFolder else { return }
                            redownloadAllMedia(in: folder)
                            pendingRedownloadMediaFolder = nil
                        },
                        GlassAlertAction(t("cancel"), role: .cancel) {
                            pendingRedownloadMediaFolder = nil
                        }
                    ])
        .glassAlert(t("library.redownload.item.confirm.title"), isPresented: $showRedownloadMediaItemConfirm,
                    message: t("library.redownload.item.confirm.message"),
                    actions: [
                        GlassAlertAction(t("library.redownload.item"), role: .destructive) {
                            guard let item = pendingRedownloadMediaItem else { return }
                            redownloadMediaItem(item)
                            pendingRedownloadMediaItem = nil
                        },
                        GlassAlertAction(t("cancel"), role: .cancel) {
                            pendingRedownloadMediaItem = nil
                        }
                    ])
        // AppKit 网格上方使用系统弹窗；按钮持有呈现时的 item，避免关闭 Binding 清空待删对象。
        .alert(t("delete"), isPresented: wallpaperDeletionAlertPresented,
               presenting: pendingWallpaperDeletion) { item in
            Button(t("delete"), role: .destructive) {
                deleteWallpaperItem(item)
                pendingWallpaperDeletion = nil
            }
            Button(t("cancel"), role: .cancel) {
                pendingWallpaperDeletion = nil
            }
        } message: { _ in
            Text(t("deleteConfirmMessage"))
        }
        .alert(t("delete"), isPresented: mediaDeletionAlertPresented,
               presenting: pendingMediaDeletion) { item in
            Button(t("delete"), role: .destructive) {
                deleteMediaItem(item)
                pendingMediaDeletion = nil
            }
            Button(t("cancel"), role: .cancel) {
                pendingMediaDeletion = nil
            }
        } message: { _ in
            Text(t("deleteConfirmMessage"))
        }
        .alert(t("error"), isPresented: $showMediaDeletionError) {
            Button(t("ok"), role: .cancel) {}
        } message: {
            Text(t("library.delete.itemMissing"))
        }
        .glassAlert(t("import.completed"), isPresented: $showImportResultAlert,
                    message: importResultMessage,
                    icon: importResultIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                    iconTint: importResultIsWarning ? LiquidGlassColors.warningOrange : LiquidGlassColors.onlineGreen,
                    actions: [
                        GlassAlertAction("OK", role: .cancel)
                    ])
        .glassAlert(t("获取订阅列表失败"), isPresented: $showSyncFetchErrorAlert,
                    message: syncErrorMessage,
                    icon: "exclamationmark.triangle.fill",
                    iconTint: LiquidGlassColors.warningOrange,
                    actions: [
                        GlassAlertAction("OK", role: .cancel)
                    ])
        .glassAlert(t("Steam 服务未登录"), isPresented: $showSyncServiceLoginHint,
                    message: t("订阅同步与下载都通过 Steam 服务进行。请到「设置 → Steam 服务」登录后重试。"),
                    icon: "exclamationmark.triangle.fill",
                    iconTint: LiquidGlassColors.warningOrange,
                    actions: [
                        GlassAlertAction("OK", role: .cancel)
                    ])
        .glassAlert(t("sync.subscriptions"), isPresented: $showSyncResultAlert,
                    message: syncResultMessage,
                    icon: syncResultIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                    iconTint: syncResultIsWarning ? LiquidGlassColors.warningOrange : LiquidGlassColors.onlineGreen,
                    actions: [
                        GlassAlertAction("OK", role: .cancel)
                    ])
        .glassAlert(t("updateAllWorkshop"), isPresented: $showWorkshopUpdateResultAlert,
                    message: workshopUpdateResultMessage,
                    icon: workshopUpdateResultIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                    iconTint: workshopUpdateResultIsWarning ? LiquidGlassColors.warningOrange : LiquidGlassColors.onlineGreen,
                    actions: [
                        GlassAlertAction("OK", role: .cancel)
                    ])
        .glassAlert(t("subscribeLocalWorkshop"), isPresented: $showLocalWorkshopSubscriptionResult,
                    message: localWorkshopSubscriptionMessage,
                    icon: localWorkshopSubscriptionIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                    iconTint: localWorkshopSubscriptionIsWarning ? LiquidGlassColors.warningOrange : LiquidGlassColors.onlineGreen,
                    actions: [
                        GlassAlertAction("OK", role: .cancel)
                    ])
        // 同步订阅弹窗走应用内玻璃 overlay（同 DisplaySelector），原生 glassEffect 可采样页面内容
        .overlay {
            if showSyncProfileSheet {
                GlassOverlayCardShell(backdropTapToDismiss: { showSyncProfileSheet = false }) {
                    syncProfileSheet
                }
            }
        }
        .overlay {
            if showSyncSelectionSheet {
                // 多选进行中不允许误点背景丢弃选择，仅按钮关闭
                GlassOverlayCardShell {
                    syncSelectionSheet
                }
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showSyncProfileSheet || showSyncSelectionSheet)
    }

    private var wallpaperDeletionAlertPresented: Binding<Bool> {
        Binding(
            get: { pendingWallpaperDeletion != nil },
            set: { isPresented in
                if !isPresented {
                    pendingWallpaperDeletion = nil
                }
            }
        )
    }

    private var mediaDeletionAlertPresented: Binding<Bool> {
        Binding(
            get: { pendingMediaDeletion != nil },
            set: { isPresented in
                if !isPresented {
                    pendingMediaDeletion = nil
                }
            }
        )
    }

    // MARK: - 加载动漫收藏
    private func loadAnimeFavorites() async {
        let favorites = animeFavoriteStore.allFavorites
        let progressStore = AnimeProgressStore.shared
        libraryScrollRuntimeState.lastAnimePrefetchBucket = nil
        animeFavorites = favorites.map { favorite in
            // 尝试从进度存储中获取观看信息
            let summary = progressStore.animeSummaries[favorite.id]
            let latestEp: String?
            if let summary, let epNum = summary.lastEpisodeNumber {
                latestEp = String(format: t("episode.number"), epNum)
            } else {
                latestEp = nil
            }

            return AnimeSearchResult(
                id: favorite.id,
                title: favorite.title,
                coverURL: favorite.coverURL,
                detailURL: "",
                sourceId: "bangumi",
                sourceName: "Bangumi",
                latestEpisode: latestEp,
                rating: nil,
                summary: nil,
                rank: nil,
                airDate: nil,
                airWeekday: nil,
                tags: favorite.tags.map { AnimeTag(name: $0, count: nil) },
                originalName: nil
            )
        }
        // ⚡ prefetch 用的 ID→Index 缓存与 animeFavorites 同步刷新
        var idMap: [String: Int] = [:]
        idMap.reserveCapacity(animeFavorites.count)
        for (idx, anime) in animeFavorites.enumerated() { idMap[anime.id] = idx }
        animeIDIndexCache = idMap
        gridReloadToken &+= 1
        syncSelectionWithVisibleItems()
    }

    private func restoreLastLibraryPageIfNeeded() {
        guard isVisible, !didRestoreLastLibraryPage else { return }
        didRestoreLastLibraryPage = true
        guard let lastPage = LastLibraryPageStore.load() else {
            persistLastLibraryPage()
            return
        }

        var didChange = false
        if selectedContentType != lastPage.contentType {
            selectedContentType = lastPage.contentType
            didChange = true
        }
        if selectedSubTab != lastPage.subTab {
            selectedSubTab = lastPage.subTab
            didChange = true
        }
        if didChange {
            savedLibraryScrollOffset = -1
            currentWallpaperFolderID = nil
            currentMediaFolderID = nil
            wallpaperFolderStack.removeAll()
            mediaFolderStack.removeAll()
            isEditing = false
            selectedItems.removeAll()
            rebuildCurrentLibraryLists(reason: "library-reset")
        }
    }

    private func persistLastLibraryPage() {
        LastLibraryPageStore.save(contentType: selectedContentType, subTab: selectedSubTab)
    }

    private func releaseForegroundMemory() {
        // 列表被清空：数据不再可信，骨架重新接管，避免下一次进库页闪「没有下载」。
        libraryCurrentPageIsBuilt = false
        librarySnapshotWaitTimedOut = false
        viewModel.releaseForegroundMemory()
        mediaViewModel.releaseForegroundMemory()

        savedLibraryScrollOffset = -1
        libraryScrollRestoreToken &+= 1
        selectedWallpaper = nil
        selectedMedia = nil
        selectedAnime = nil
        wallpaperContext.removeAll()
        mediaContext.removeAll()
        animeFavorites.removeAll()
        animeDownloadGroups = nil
        librarySearchTask?.cancel()
        librarySearchDebounce?.cancel()
        librarySearchGeneration &+= 1
        wallpaperItems.removeAll()
        mediaItems.removeAll()
        wallpaperSearchBaseItems.removeAll()
        mediaSearchBaseItems.removeAll()
        wallpaperSearchEntries.removeAll()
        mediaSearchEntries.removeAll()
        wallpaperFolderDisplay.removeAll()
        mediaFolderDisplay.removeAll()
        mediaFolderPreviewItemIDs.removeAll()
        wallpaperFolderPreviewWarmupTask?.cancel()
        wallpaperFolderPreviewWarmupTask = nil
        mediaFolderPreviewWarmupTask?.cancel()
        mediaFolderPreviewWarmupTask = nil
        wallpaperGrid = .init()
        mediaGrid = .init()
        gridSession.anchors.removeAll()
        gridSession.paths.removeAll()
        libraryUndo = nil
        quickPreview = nil
        animeIDIndexCache.removeAll()
        currentWallpaperFolderID = nil
        currentMediaFolderID = nil
        wallpaperFolderStack.removeAll()
        mediaFolderStack.removeAll()
        selectedItems.removeAll()
        isEditing = false
        showNewFolderSheet = false
        newFolderName = ""
        renamingFolder = nil
        renamingLibraryItem = nil
        libraryScrollRuntimeState.lastWallpaperPrefetchBucket = nil
        libraryScrollRuntimeState.lastMediaPrefetchBucket = nil
        libraryScrollRuntimeState.lastAnimePrefetchBucket = nil
        stopLibraryPrefetchers()
    }

    private func stopLibraryPrefetchers() {
        libraryScrollRuntimeState.wallpaperPrefetchTask?.cancel()
        libraryScrollRuntimeState.wallpaperPrefetchTask = nil
        ForegroundPrefetchManager.shared.stop(namespace: wallpaperPrefetchNamespace)
        ForegroundPrefetchManager.shared.stop(namespace: mediaPrefetchNamespace)
        ForegroundPrefetchManager.shared.stop(namespace: animePrefetchNamespace)
    }

    private func handleLibraryScroll(_ offset: CGFloat) {
        // 只写运行时 offset + 滚动门控；不触发任何 @State，避免滚动帧刷整页 body
        libraryScrollRuntimeState.currentOffset = offset
        // 滚动中抑制媒体卡 hover/GIF 叠加，并暂停缩略图生成/预取
        let wasScrolling = LibraryScrollHoverGate.shared.isScrolling
        LibraryScrollHoverGate.shared.noteScrollActivity()
        // 刚进入滚动：立刻停掉正在进行的 Kingfisher 预取（不写 @State）
        if !wasScrolling {
            libraryScrollRuntimeState.lastWallpaperPrefetchBucket = nil
            stopLibraryPrefetchers()
        }
    }

    private var mediaHero: some View {
        HStack(spacing: 14) {
            Text(t("my.media.library"))
                .font(.system(size: 32, weight: .bold, design: .serif))
                .tracking(-0.5)
                .foregroundStyle(themeColors.textPrimary)
                .lineLimit(1).minimumScaleFactor(0.65)
            Text("\(heroBadgeInfo.count.formatted()) \(t("library.countUnit"))")
                .font(.system(size: 15)).foregroundStyle(themeColors.textSecondary)
                .monospacedDigit().fixedSize()
                .help("\(heroBadgeInfo.count) \(t(heroBadgeInfo.key))")
            Spacer(minLength: 0)
            librarySearchControl
        }
    }

    private var heroBadgeInfo: (count: Int, icon: String, color: Color, key: String) {
        switch selectedContentType {
        case .wallpaper:
            if selectedSubTab == .favorites {
                return (viewModel.favorites.count, "heart.fill", LiquidGlassColors.primaryPink, "item.favorites")
            } else {
                return (viewModel.allLocalWallpapers.count, "arrow.down.circle.fill", LiquidGlassColors.accentCyan, "item.downloads")
            }
        case .video:
            if selectedSubTab == .favorites {
                return (mediaViewModel.favoriteItems.count, "heart.fill", LiquidGlassColors.primaryPink, "item.favorites")
            } else {
                return (mediaViewModel.allLocalMedia.count, "arrow.down.circle.fill", LiquidGlassColors.accentCyan, "item.downloads")
            }
        case .anime:
            if selectedSubTab == .favorites {
                return (animeFavorites.count, "heart.fill", LiquidGlassColors.primaryPink, "item.favorites")
            } else {
                return (animeDownloadStore.records.count, "arrow.down.circle.fill", LiquidGlassColors.accentCyan, "item.downloads")
            }
        }
    }

    private var activeLibraryTint: Color {
        switch selectedContentType {
        case .wallpaper:
            return LiquidGlassColors.primaryPink
        case .video:
            return LiquidGlassColors.secondaryViolet
        case .anime:
            return LiquidGlassColors.tertiaryBlue
        }
    }

    private var libraryControlPanel: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                categoryControls.fixedSize()
                Spacer(minLength: 8)
                libraryToolbarActions(tint: activeLibraryTint).fixedSize()
            }
            VStack(alignment: .leading, spacing: 8) {
                categoryControls
                ScrollView(.horizontal) { libraryToolbarActions(tint: activeLibraryTint) }
                    .scrollIndicators(.hidden).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var categoryControls: some View {
        HStack(spacing: 14) {
            ContentTypePicker(selected: $selectedContentType)
            Divider().frame(height: 18)
            subTabDropdown
        }
    }

    // MARK: - Content Sections
    @ViewBuilder
    private func contentSections(config: LibraryGridConfig, animeConfig: AnimeGridConfig) -> some View {
        switch selectedContentType {
        case .wallpaper:
            wallpaperSection(config: config)
        case .video:
            mediaSection(config: config)
        case .anime:
            animeSection(config: animeConfig)
        }
    }

    // MARK: - Wallpaper Section
    private func wallpaperSection(config: LibraryGridConfig) -> some View {
        LibraryFolderTransition(
            pageID: "wallpaper/\(selectedSubTab.rawValue)/\(currentWallpaperFolderID ?? "root")",
            navigation: folderNavigation,
            isVisible: isVisible,
            allowsSnapshot: allowsLibrarySnapshot(type: .wallpaper, containsLockedFolder: wallpaperGrid.containsLockedFolder)
        ) {
            VStack(alignment: .leading, spacing: 12) {
                // 文件夹导航面包屑与内容同层进退；固定工具栏不参与过渡。
                folderBreadcrumb(
                    folderStack: wallpaperFolderStack,
                    currentID: currentWallpaperFolderID,
                    type: .wallpaper,
                    onBack: popWallpaperFolder,
                    onRoot: { navigateToWallpaperFolder(nil) },
                    onAdd: { showAddToFolderSheet = true }
                )

                if libraryGridPlaceholderVisible {
                    libraryGridLoadingPlaceholder(config: config)
                } else if wallpaperItems.isEmpty && currentWallpaperFolders.isEmpty {
                    libraryEmptySurface(
                        title: hasActiveLibrarySearch ? t("error.empty.title") : (selectedSubTab == .favorites ? t("no.wallpaper.favorites") : t("no.wallpaper.downloads")),
                        subtitle: hasActiveLibrarySearch ? t("error.empty.message") : (selectedSubTab == .favorites ? t("no.wallpaper.favorites.hint") : t("no.wallpaper.downloads.hint")),
                        icon: hasActiveLibrarySearch ? "magnifyingglass" : (selectedSubTab == .favorites ? "heart.slash" : "arrow.down.circle"),
                        accent: LiquidGlassColors.primaryPink
                    )
                } else {
                    wallpaperGridContainer(config: config)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    /// 壁纸网格（文件夹 + 壁纸混排，NSCollectionView cell 复用）
    private func wallpaperGridContainer(config: LibraryGridConfig) -> some View {
        let entries = wallpaperGrid.entries
        let index = wallpaperGrid.index
        let folderDisplay = wallpaperFolderDisplay
        let editing = isEditing
        let selection = selectedItems
        let accent: NSColor = selectedSubTab == .favorites ? LibraryGridAccent.pink : LibraryGridAccent.cyan

        return ExploreGridContainer(
            itemCount: { entries.count },
            aspectRatio: { _ in
                LibraryGridCellMetrics.cardAspectRatio(columnWidth: config.cardWidth)
            },
            configureCell: { cell, idx in
                guard idx < entries.count else { return }
                switch entries[idx] {
                case .folder(let folder):
                    guard let folderCell = cell as? LibraryFolderGridCell else { return }
                    folderCell.configure(
                        with: makeWallpaperFolderCellModel(
                            folder,
                            display: folderDisplay[folder.id]
                        ),
                        isFavorite: false
                    )
                case .item(let item):
                    guard let itemCell = cell as? LibraryWallpaperGridCell else { return }
                    itemCell.configure(
                        with: makeWallpaperCellModel(
                            item,
                            editing: editing,
                            selection: selection,
                            accent: accent
                        ),
                        isFavorite: false
                    )
                }
            },
            cellClass: LibraryWallpaperGridCell.self,
            cellClassForItem: { idx in
                guard idx < entries.count, entries[idx].isFolderEntry else {
                    return LibraryWallpaperGridCell.self
                }
                return LibraryFolderGridCell.self
            },
            additionalCellClasses: [LibraryFolderGridCell.self],
            gridSpacing: config.spacing,
            onSelect: { idx in
                guard idx < entries.count else { return }
                switch entries[idx] {
                case .folder(let folder):
                    handleFolderTap(folder)
                case .item(let item):
                    handleWallpaperTap(item.wallpaper)
                }
            },
            onSelectionSource: { idx, source in
                guard !editing, !isEditing, isVisible, selectedContentType == .wallpaper,
                      !libraryGridPlaceholderVisible, entries.indices.contains(idx),
                      case .item(let item) = entries[idx], !item.wallpaper.isPixivManga,
                      libraryCardTransitionContentIsUnlocked(
                          folderID: currentWallpaperFolderID, contentType: .wallpaper
                      ), let source, source.itemID == item.wallpaper.id else {
                    onPrepareCardTransition?(nil)
                    return
                }
                onPrepareCardTransition?(source)
            },
            selectionItemIdentifier: { idx in
                guard entries.indices.contains(idx), case .item(let item) = entries[idx] else { return "" }
                return item.wallpaper.id
            },
            onVisibleItemsChange: { indexPaths in
                handleWallpaperVisibleChange(indexPaths, entries: entries)
            },
            onScrollOffsetChange: { offset in
                handleLibraryScroll(offset)
            },
            onReachBottom: {},
            restoreScrollToken: libraryScrollRestoreToken,
            restoreScrollOffset: savedLibraryScrollOffset,
            reloadToken: gridReloadToken,
            layoutRefreshToken: gridLayoutRefreshToken,
            allowsScrolling: true,
            isVisible: isVisible,
            layoutWidth: config.contentWidth,
            gridColumnCount: config.columnCount,
            hoverExpansionAllowance: 0,
            contentInsets: NSEdgeInsets(top: 0, left: 0, bottom: 80, right: 0),
            pasteboardWriterForItem: { idx in
                guard idx < entries.count else { return nil }
                return NSString(string: dragPayload(for: entries[idx].id))
            },
            onValidateReorderDrop: { payloads, _ in
                guard isEditing else { return false }
                return LibraryDragPayload.ids(from: payloads).contains { index.positions[$0] != nil }
            },
            onPerformReorderDrop: { payloads, targetIndex in
                let targetID: String? = targetIndex < entries.count ? entries[targetIndex].id : nil
                return handleGridReorderDrop(payloads, before: targetID)
            },
            itemIdentifier: { idx in
                idx < entries.count ? entries[idx].id : ""
            },
            library: libraryPresentation(index, page: wallpaperGrid.page)
        )
    }

    /// 可见区变化：维护「最后出现」的壁纸项并驱动预取（替代旧 LazyVGrid .onAppear）
    private func handleWallpaperVisibleChange(
        _ indexPaths: Set<IndexPath>,
        entries: [LibraryGridEntry<AnyWallpaperItem>]
    ) {
        guard let index = indexPaths.map(\.item).filter({ entries.indices.contains($0) }).sorted(by: >).first(where: {
            if case .item = entries[$0] { return true }
            return false
        }), case .item(let item) = entries[index] else { return }
        libraryScrollRuntimeState.lastWallpaperItemID = item.id
        preloadNearbyWallpapers(in: entries, at: index)
    }

    @MainActor
    private func makeWallpaperCellModel(
        _ item: AnyWallpaperItem,
        editing: Bool,
        selection: Set<String>,
        accent: NSColor
    ) -> LibraryWallpaperCellModel {
        // 菜单右键时才构建：optimizableVideoURL 会同步探测 workshop project.json
        //（fileExists + 最多 8 层 Data 读取，不走 WorkshopLibraryPreviewCache）。
        // configureCell 在滚动复用/批量重配（选中、token 递增）时高频执行，
        // 同步打磁盘会卡主线程；旧 SwiftUI contextMenu 闭包同样只在右键时求值。
        let menuProvider: () -> [LibraryGridMenuEntry] = { [self] in
            var menuEntries: [LibraryGridMenuEntry] = []
            if !wallpaperMoveTargetFolders.isEmpty {
                menuEntries.append(
                    .submenu(
                        title: t("move.to.folder"),
                        icon: "folder.badge.gearshape",
                        entries: wallpaperMoveTargetFolders.map { folder in
                            .item(title: folder.name, icon: "folder", destructive: false) {
                                moveWallpapersToFolder(ids: [item.id], folderID: folder.id)
                            }
                        }
                    )
                )
            }
            if currentWallpaperFolderID != nil {
                menuEntries.append(
                    .item(title: t("remove.from.folder"), icon: "folder.badge.minus", destructive: false) {
                        moveWallpapersToFolder(ids: [item.id], folderID: nil)
                    }
                )
            }
            if let videoURL = VideoOptimizationQueueService.shared.optimizableVideoURL(from: item.localFileURL) {
                if !menuEntries.isEmpty {
                    menuEntries.append(.divider)
                }
                menuEntries.append(
                    .item(title: t("videoOptimizationOptimizeVideo"), icon: "sparkles", destructive: false) {
                        _ = VideoOptimizationQueueService.shared.enqueueOptimizeVideo(
                            videoURL: videoURL,
                            title: item.wallpaper.displayTitle,
                            targetFPS: FrameInterpolationTargetFPSResolver.targetFPSForManualAction(),
                            source: .manual
                        )
                    }
                )
            }
            if !menuEntries.isEmpty {
                menuEntries.append(.divider)
            }
            menuEntries.append(
                .item(title: t("library.rename.action"), icon: "pencil", destructive: false) {
                    let localPath = WallpaperLibraryService.shared.downloadRecord(for: item.id)?.localFilePath
                        ?? item.localFileURL?.path
                    renamingLibraryItem = .wallpaper(item.wallpaper, localFilePath: localPath)
                }
            )
            menuEntries.append(.divider)
            menuEntries.append(
                .item(title: t("delete"), icon: "trash", destructive: true) {
                    pendingWallpaperDeletion = item
                }
            )
            return menuEntries
        }

        return LibraryWallpaperCellModel(
            wallpaper: item.wallpaper,
            localFileURL: item.localFileURL,
            isEditing: editing,
            isSelected: selection.contains(item.id),
            isCurrentWallpaper: isActiveWallpaperURL(item.localFileURL)
                || isActiveWallpaperURL(item.wallpaper.fullImageURL),
            accent: accent,
            makeMenuEntries: menuProvider,
            isCardTransitionAllowed: { [folderID = currentWallpaperFolderID] in
                libraryCardTransitionContentIsUnlocked(
                    folderID: folderID, contentType: .wallpaper
                )
            }
        )
    }

    @MainActor
    private func makeWallpaperFolderCellModel(
        _ folder: LibraryFolder,
        display: FolderDisplayInfo?
    ) -> LibraryFolderCellModel {
        // 依赖 folderUnlockRevision，解锁集合变化时刷新锁态
        _ = folderUnlockRevision
        let isUnlocked = FolderLockService.shared.isFolderUnlocked(folder.id)

        var menuEntries: [LibraryGridMenuEntry] = []
        menuEntries.append(
            .item(title: t("folder.rename"), icon: "pencil", destructive: false) {
                startRenamingFolder(folder)
            }
        )
        if folder.isLocked, isUnlocked {
            menuEntries.append(
                .item(title: t("folder.relock"), icon: "lock.fill", destructive: false) {
                    FolderLockService.shared.lockFolder(folder.id)
                }
            )
        }
        menuEntries.append(
            .item(
                title: folder.isLocked ? t("folder.unlock") : t("folder.lock"),
                icon: folder.isLocked ? "lock.open" : "lock",
                destructive: false
            ) {
                folderStore.toggleFolderLock(id: folder.id, contentType: .wallpaper)
            }
        )
        menuEntries.append(.divider)
        menuEntries.append(
            .item(title: t("videoOptimizationBatchOptimizeVideos"), icon: "sparkles", destructive: false) {
                _ = VideoOptimizationQueueService.shared.enqueueLibraryFolder(folder)
            }
        )
        menuEntries.append(
            .item(title: t("disband.folder"), icon: "folder.badge.minus", destructive: true) {
                libraryUndo = nil
                folderStore.deleteFolder(id: folder.id, contentType: .wallpaper)
                gridOrderStore.removeIDs(["folder_\(folder.id)"], from: currentGridOrderScope)
                updateWallpaperItems()
            }
        )
        menuEntries.append(
            .item(title: t("delete.folder.with.contents"), icon: "trash", destructive: true) {
                deleteFolderWithContents(folderID: folder.id, contentType: .wallpaper)
            }
        )

        return LibraryFolderCellModel(
            folder: folder,
            isEditing: isEditing,
            isSelected: selectedItems.contains("folder_" + folder.id),
            previewURLs: display?.previewURLs ?? [],
            itemCount: display?.itemCount ?? 0,
            isUnlocked: isUnlocked,
            menuEntries: menuEntries,
            onDrop: { ids in
                moveWallpapersToFolder(ids: ids, folderID: folder.id)
            },
            onRelock: {
                FolderLockService.shared.lockFolder(folder.id)
            }
        )
    }

    private var libraryTabKey: String { selectedContentType.rawValue + "/" + selectedSubTab.rawValue }

    private func libraryPresentation(_ index: LibraryGridIndex, page: LibraryGridPage? = nil) -> LibraryGridPresentation {
        let shown = page ?? LibraryGridPage(scope: libraryTabKey, query: trimmedLibrarySearchQuery)
        let anime = selectedContentType == .anime
        return LibraryGridPresentation(index: index, selection: selectedItems, page: shown, session: gridSession,
            acceptsInput: {
                guard libraryPathAccessible, !libraryGridPlaceholderVisible, !isPresentingLibraryModal,
                      quickPreview == nil, shown.query == trimmedLibrarySearchQuery else { return false }
                switch selectedContentType {
                case .wallpaper: return wallpaperGrid.index === index && shown.scope == currentGridOrderScope.storageKey
                case .video: return mediaGrid.index === index && shown.scope == currentGridOrderScope.storageKey
                case .anime: return shown.scope == libraryTabKey && index.ids == currentItemIDs
                }
            }, select: { ids, toggle, additive in
                guard !ids.isEmpty else { return }
                isEditing = true
                if toggle { selectedItems.formSymmetricDifference(ids) }
                else if additive { selectedItems.formUnion(ids) }
                else { selectedItems = ids }
            }, densityLimits: { width in
                let low = LibraryGridDensity.columns(width: width, adjustment: -3, anime: anime)
                let high = LibraryGridDensity.columns(width: width, adjustment: 3, anime: anime)
                return low...high
            }, allowsPinch: {
                !isLibrarySearchFocused && !GuideEngine.shared.isTourActive && !CropAdjustOverlayController.shared.isAdjusting
            }, changeDensity: { delta in
                guard !isLibrarySearchFocused, !GuideEngine.shared.isTourActive,
                      !CropAdjustOverlayController.shared.isAdjusting,
                      let grid = gridSession.coordinator, let current = grid.parent.gridColumnCount else { return false }
                guard let next = LibraryGridDensity.nextAdjustment(width: grid.parent.layoutWidth, current: current,
                                                                  delta: delta, anime: anime) else { return false }
                if anime { animeDensity = next } else { libraryDensity = next }
                return true
            })
    }

    private func validLibraryPath(_ path: [String], type: LibraryFolder.FolderContentType) -> Bool {
        var parent: String?
        let collection: LibraryFolder.FolderCollection = selectedSubTab == .favorites ? .favorites : .downloads
        for id in path {
            guard let folder = folderStore.folder(withID: id, contentType: type), folder.collection == collection,
                  folder.parentFolderID == parent, !folder.isLocked || FolderLockService.shared.isFolderUnlocked(id)
            else { return false }
            parent = id
        }
        return true
    }

    private var activeFolderPath: [String] {
        switch selectedContentType {
        case .wallpaper: return wallpaperFolderStack + [currentWallpaperFolderID].compactMap { $0 }
        case .video: return mediaFolderStack + [currentMediaFolderID].compactMap { $0 }
        case .anime: return []
        }
    }

    private var libraryPathAccessible: Bool {
        validLibraryPath(activeFolderPath, type: selectedContentType == .video ? .media : .wallpaper)
    }

    /// 切换分类时 SwiftUI 会先交出新路径，再收到该路径的快照。不可沿用上一个目录的卡片。
    private var libraryPageAccessible: Bool {
        guard libraryPathAccessible else { return false }
        switch selectedContentType {
        case .wallpaper: return wallpaperGrid.page.scope.isEmpty || wallpaperGrid.page.scope == currentGridOrderScope.storageKey
        case .video: return mediaGrid.page.scope.isEmpty || mediaGrid.page.scope == currentGridOrderScope.storageKey
        case .anime: return true
        }
    }

    private func allowsLibrarySnapshot(type: LibraryFolder.FolderContentType, containsLockedFolder: Bool) -> Bool {
        // 用户已临时解锁也不把受保护内容烘进离场位图；实时页面仍保留进退动画。
        !containsLockedFolder && libraryPageAccessible && activeFolderPath.allSatisfy {
            folderStore.folder(withID: $0, contentType: type)?.isLocked == false
        }
    }

    private func resetInaccessiblePathIfNeeded() {
        guard !libraryPathAccessible else { return }
        gridSession.paths[libraryTabKey] = nil
        restoreLibraryPath()
        rebuildCurrentLibraryLists(reason: "invalid-or-relocked-path")
    }

    private func restoreLibraryPath() {
        quickPreview = nil
        savedLibraryScrollOffset = -1
        isEditing = false
        selectedItems.removeAll()
        folderNavigation.suppressAnimation()
        currentWallpaperFolderID = nil
        currentMediaFolderID = nil
        wallpaperFolderStack.removeAll()
        mediaFolderStack.removeAll()
        guard let path = gridSession.paths[libraryTabKey], let id = path.last else { return }
        guard validLibraryPath(path, type: selectedContentType == .video ? .media : .wallpaper) else {
            gridSession.paths[libraryTabKey] = nil
            return
        }
        if selectedContentType == .wallpaper {
            currentWallpaperFolderID = id
            wallpaperFolderStack = Array(path.dropLast())
        } else if selectedContentType == .video {
            currentMediaFolderID = id
            mediaFolderStack = Array(path.dropLast())
        }
    }

    private func navigateToWallpaperFolder(_ folderID: String?) {
        guard currentWallpaperFolderID != folderID else { return }
        folderNavigation.move(folderID == nil ? .backward : .forward)
        if folderID == nil {
            wallpaperFolderStack.removeAll()
        } else if let current = currentWallpaperFolderID {
            wallpaperFolderStack.append(current)
        }
        currentWallpaperFolderID = folderID
        gridSession.paths[libraryTabKey] = activeFolderPath
        updateWallpaperItems()
    }

    private func popWallpaperFolder() {
        guard currentWallpaperFolderID != nil else { return }
        folderNavigation.move(.backward)
        currentWallpaperFolderID = wallpaperFolderStack.popLast()
        gridSession.paths[libraryTabKey] = activeFolderPath
        updateWallpaperItems()
    }

    /// Esc navigates up one folder level. Keep the focused search field's own Esc behavior intact.
    private func handleEscapeKey() -> Bool {
        guard gridSession.isActive, !isLibrarySearchFocused else { return false }
        if quickPreview != nil { previewClosing = true; return true }
        if isEditing {
            selectedItems.removeAll()
            isEditing = false
            return true
        }
        if gridSession.coordinator?.dismissLibraryFocus() == true { return true }

        switch selectedContentType {
        case .wallpaper:
            guard currentWallpaperFolderID != nil else { return false }
            popWallpaperFolder()
            return true
        case .video:
            guard currentMediaFolderID != nil else { return false }
            popMediaFolder()
            return true
        case .anime:
            return false
        }
    }

    /// 「全部更新」菜单标签：空闲显示入口文案，运行中显示检查/进度；
    /// 检查阶段 total 尚未回填，先显示「检查更新中...」。
    private var workshopUpdateMenuLabel: String {
        if isUpdatingWorkshopAll {
            if workshopUpdateTotal == 0 {
                return t("updateAllWorkshop.checking")
            }
            return String(format: t("updateAllWorkshop.progress"), workshopUpdateDone, workshopUpdateTotal)
        }
        return t("updateAllWorkshop")
    }

    private var localWorkshopSubscriptionMenuLabel: String {
        guard isSubscribingLocalWorkshop else { return t("subscribeLocalWorkshop") }
        if localWorkshopSubscriptionTotal == 0 { return t("subscribeLocalWorkshop.checking") }
        return String(format: t("subscribeLocalWorkshop.progress"), localWorkshopSubscriptionDone, localWorkshopSubscriptionTotal)
    }

    private var isPresentingLibraryModal: Bool {
        showNewFolderSheet ||
        renamingFolder != nil ||
        renamingLibraryItem != nil ||
        showAddToFolderSheet ||
        showRedownloadMediaFolderConfirm ||
        showRedownloadMediaItemConfirm ||
        pendingWallpaperDeletion != nil ||
        pendingMediaDeletion != nil ||
        showMediaDeletionError ||
        showSyncProfileSheet ||
        showSyncSelectionSheet ||
        // glassAlert 结果类弹窗（带图标，走自绘玻璃）也要挡住 Esc，避免直接退回上一层
        showImportResultAlert ||
        showSyncFetchErrorAlert ||
        showSyncServiceLoginHint ||
        showSyncResultAlert ||
        showWorkshopUpdateResultAlert ||
        showLocalWorkshopSubscriptionResult ||
        NSApp.modalWindow != nil
    }

    private func registerFolderBackKeyboardHandler() {
        guard folderBackKeyboardMonitor == nil else { return }

        folderBackKeyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [self] event in
            handleLibraryKey(event) ? nil : event
        }
    }

    private func previewImageURL(for id: String) -> URL? {
        let rasterExtensions: Set<String> = ["jpeg", "jpg", "webp", "png", "heic", "avif"]
        switch selectedContentType {
        case .wallpaper:
            guard let position = wallpaperGrid.index.positions[id],
                  case .item(let item) = wallpaperGrid.entries[position], !item.wallpaper.isPixivManga,
                  let url = item.localFileURL, url.isFileURL,
                  rasterExtensions.contains(url.pathExtension.lowercased()) else { return nil }
            return url
        case .video:
            let item: AnyMediaItem?
            if let position = mediaGrid.index.positions[id],
               case .item(let matched) = mediaGrid.entries[position] {
                item = matched
            } else {
                item = mediaGrid.orderedItems.first { $0.mediaItem.id == id }
            }
            guard let item else { return nil }
            if let local = item.localFileURL, local.isFileURL,
               rasterExtensions.contains(local.pathExtension.lowercased()) {
                return local
            }
            if let cached = LibraryMediaThumbnailCache.shared.cachedResolution(
                for: item.mediaItem, localFileURL: item.localFileURL
            )?.thumbnailURL,
               cached.isFileURL,
               rasterExtensions.contains(cached.pathExtension.lowercased()) {
                return cached
            }
            return nil
        case .anime:
            return nil
        }
    }

    private func handleLibraryKey(_ event: NSEvent) -> Bool {
        let grid = gridSession.coordinator
        guard gridSession.isActive, NSApp.isActive, let window = event.window, window.isKeyWindow,
              window === gridSession.hostView?.window, window.attachedSheet == nil,
              !(window.firstResponder is NSText), !(window.firstResponder is NSTextField),
              !isLibrarySearchFocused, !isPresentingLibraryModal, !GuideEngine.shared.isTourActive,
              !CropAdjustOverlayController.shared.isAdjusting, grid?.libraryInteractionInProgress != true,
              libraryPageAccessible else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if quickPreview != nil {
            guard modifiers.isEmpty else { return false }
            if !event.isARepeat {
                if event.keyCode == 49 { previewClosing.toggle() }
                if event.keyCode == 53 { previewClosing = true }
            }
            return true
        }
        if modifiers == [.command] {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "f": isLibrarySearchFocused = true; return true
            case "z": return event.isARepeat || undoLibraryChange()
            case "a":
                let allIDs = selectAllItemIDs
                guard !libraryGridPlaceholderVisible, !allIDs.isEmpty else { return false }
                isEditing = true
                selectedItems = Set(allIDs)
                return true
            default: return false
            }
        }
        if modifiers.isEmpty, event.keyCode == 53 { return event.isARepeat || handleEscapeKey() }
        guard let grid, modifiers.isEmpty || modifiers == [.shift], !libraryGridPlaceholderVisible else { return false }
        let columns = grid.parent.gridColumnCount ?? 1
        let delta: Int
        switch event.keyCode {
        case 123: delta = -1
        case 124: delta = 1
        case 125: delta = columns
        case 126: delta = -columns
        case 36, 76: return modifiers.isEmpty && (event.isARepeat || grid.openLibraryFocus())
        case 49 where modifiers.isEmpty && !isEditing:
            if !event.isARepeat {
                previewClosing = false
                quickPreview = grid.libraryPreview()
            }
            return true
        default: return false
        }
        return grid.moveLibraryFocus(delta: delta, extending: modifiers.contains(.shift))
    }

    private func unregisterFolderBackKeyboardHandler() {
        guard let folderBackKeyboardMonitor else { return }
        NSEvent.removeMonitor(folderBackKeyboardMonitor)
        self.folderBackKeyboardMonitor = nil
    }

    // MARK: - 触摸板双指右滑返回

    /// 当前是否处于某个文件夹内（壁纸或媒体）
    private var isInAnyFolder: Bool {
        gridSession.isActive && quickPreview == nil && !isPresentingLibraryModal &&
            (currentWallpaperFolderID != nil || currentMediaFolderID != nil)
    }

    /// 注册共享滚动事件路由：详情页的优先级更高，避免返回详情时同时退出后台文件夹。
    private func registerFolderBackSwipeHandler() {
        guard folderBackSwipeRegistration == nil else { return }
        folderBackSwipeRegistration = TrackpadBackSwipeRouter.shared.register(
            priority: 10,
            isEnabled: { self.isInAnyFolder },
            action: {
                if self.selectedContentType == .wallpaper {
                    self.popWallpaperFolder()
                } else if self.selectedContentType == .video {
                    self.popMediaFolder()
                }
            }
        )
    }

    private func unregisterFolderBackSwipeHandler() {
        guard let folderBackSwipeRegistration else { return }
        TrackpadBackSwipeRouter.shared.unregister(folderBackSwipeRegistration)
        self.folderBackSwipeRegistration = nil
    }

    private var currentWallpaperFolderScope: WallpaperLibraryService.FolderMembershipScope {
        selectedSubTab == .favorites ? .favorites : .downloads
    }

    private var currentMediaFolderScope: MediaLibraryService.FolderMembershipScope {
        selectedSubTab == .favorites ? .favorites : .downloads
    }

    private func moveTargetFolders(
        contentType: LibraryFolder.FolderContentType,
        excluding currentFolderID: String?
    ) -> [LibraryFolder] {
        let collection: LibraryFolder.FolderCollection = selectedSubTab == .favorites ? .favorites : .downloads
        let folders = contentType == .wallpaper ? folderStore.wallpaperFolders : folderStore.mediaFolders
        return folders
            .filter { $0.collection == collection && $0.id != currentFolderID }
            .sorted { lhs, rhs in
                let nameOrder = lhs.name.localizedStandardCompare(rhs.name)
                if nameOrder != .orderedSame {
                    return nameOrder == .orderedAscending
                }
                return lhs.id < rhs.id
            }
    }

    private var wallpaperMoveTargetFolders: [LibraryFolder] {
        moveTargetFolders(contentType: .wallpaper, excluding: currentWallpaperFolderID)
    }

    private var mediaMoveTargetFolders: [LibraryFolder] {
        moveTargetFolders(contentType: .media, excluding: currentMediaFolderID)
    }

    private func moveWallpapersToFolder(ids: [String], folderID: String?, fromRoot: Bool = false) {
        // 空字符串不是合法文件夹 ID，统一视为根目录 nil，避免写入 "" 后变成“幽灵归属”
        let normalizedFolderID = WallpaperLibraryService.normalizedFolderID(folderID)
        // 多选（如手动勾选或 Shift 框选）可能包含文件夹卡，但文件夹不能被收纳进文件夹（本 App 不做嵌套）：
        // 过滤掉，顺带避免 gridOrderStore 连带清掉文件夹自己的排序记录。
        guard selectedContentType == .wallpaper,
              let move = prepareMove(ids, to: normalizedFolderID, fromRoot: fromRoot) else { return }
        let itemIDs = move.ids
        AppLogger.debug(.grid, "[DragDiag] 壁纸拖入文件夹", metadata: [
            "folderID": normalizedFolderID ?? "<根目录>",
            "movedItems": itemIDs.count,
            "skippedFolders": ids.count - itemIDs.count
        ])
        let scope = currentWallpaperFolderScope
        let unifiedByID: [String: UnifiedLocalWallpaper] = Dictionary(
            uniqueKeysWithValues: viewModel.allLocalWallpapers.map { ($0.id, $0) }
        )
        for id in itemIDs {
            // 对「扫描进来但还没有 DownloadRecord」的项传 fallback，
            // 让 Service 层自动补登记，确保 folderID 写得进去。
            let fallback: (wallpaper: Wallpaper, fileURL: URL)?
            if scope == .downloads, let unified = unifiedByID[id], unified.downloadRecord == nil {
                fallback = (unified.wallpaper, unified.fileURL)
            } else {
                fallback = nil
            }
            folderStore.moveWallpaperToFolder(
                wallpaperID: id,
                folderID: normalizedFolderID,
                scope: scope,
                undoGroup: move.group,
                fallback: fallback
            )
        }
        updateWallpaperItems()
    }

    /// 只重建当前内容类型的列表；另一套只标脏（切过去/库页回可见时才重建）。
    /// 壁纸+媒体两套全量派生（filter/map + 搜索文本 + ID 字典 + 文件夹统计 +
    /// 封面 URL 解析）不再每次同时执行。
    private func rebuildCurrentLibraryLists(reason: String) {
        // 换页/重建前先判「本页数据不可信」，由 update 成功构建后再翻回可信。
        libraryCurrentPageIsBuilt = false
        switch selectedContentType {
        case .wallpaper:
            updateWallpaperItems()
            mediaItemsStale = true
        case .video:
            updateMediaItems()
            wallpaperItemsStale = true
        case .anime:
            // 动漫列表走自己的 store，无需重建壁纸/媒体
            break
        }
    }

    /// 回到库页只补齐当前分类；其余分类保持脏标记，等真正切过去再重建。
    private func rebuildStaleLibraryListsIfNeeded() {
        switch selectedContentType {
        case .wallpaper:
            guard wallpaperItemsStale else { return }
            wallpaperItemsStale = false
            updateWallpaperItems()
        case .video:
            guard mediaItemsStale else { return }
            mediaItemsStale = false
            updateMediaItems()
        case .anime:
            break
        }
    }

    private func debouncedUpdateWallpaperItems() {
        updateWallpaperDebounce?.cancel()
        let work = DispatchWorkItem { [self] in
            // 排队后可能已切换分类，必须在执行时重查，不能刷新旧分类。
            guard selectedContentType == .wallpaper else {
                wallpaperItemsStale = true
                return
            }
            updateWallpaperItems()
        }
        updateWallpaperDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    private func debouncedUpdateMediaItems() {
        updateMediaDebounce?.cancel()
        let work = DispatchWorkItem { [self] in
            guard selectedContentType == .video else {
                mediaItemsStale = true
                return
            }
            updateMediaItems()
        }
        updateMediaDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    /// 搜索只影响当前打开的内容类型；输入过程中合并更新，避免每个字符都
    /// 在主线程重建两个列表并触发网格重配。文字匹配在后台索引上进行，
    /// 主线程只接收最终的匹配位置并重配一次当前网格。
    private func scheduleLibrarySearchUpdate() {
        librarySearchDebounce?.cancel()
        librarySearchTask?.cancel()
        librarySearchGeneration &+= 1

        let generation = librarySearchGeneration
        let contentType = selectedContentType
        let query = trimmedLibrarySearchQuery
        let normalizedQuery = query.localizedLowercase

        // 清空搜索时直接恢复当前目录快照，不经过后台任务。
        guard !query.isEmpty else {
            switch contentType {
            case .wallpaper:
                updateWallpaperItems()
            case .video:
                updateMediaItems()
            case .anime:
                gridReloadToken &+= 1
            }
            syncSelectionWithVisibleItems()
            return
        }

        // 动漫收藏量通常很小，而且 currentAnimeItems 是派生数组；保持轻量路径。
        guard contentType != .anime else {
            librarySearchDebounce = DispatchWorkItem { [self] in
                guard generation == librarySearchGeneration else { return }
                gridReloadToken &+= 1
                syncSelectionWithVisibleItems()
            }
            if let work = librarySearchDebounce {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
            }
            return
        }

        let entries = contentType == .wallpaper ? wallpaperSearchEntries : mediaSearchEntries
        let work = DispatchWorkItem { [self] in
            guard generation == librarySearchGeneration else { return }
            librarySearchTask = Task { @MainActor [self] in
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard !Task.isCancelled, generation == librarySearchGeneration else { return }

                let matchingTask = Task.detached(priority: .userInitiated) {
                    var result: [Int] = []
                    result.reserveCapacity(entries.count / 4)
                    for (index, entry) in entries.enumerated() {
                        guard !Task.isCancelled else { return [Int]() }
                        if entry.searchableText.contains(normalizedQuery) {
                            result.append(index)
                        }
                    }
                    return result
                }
                let matchingIndices = await withTaskCancellationHandler(operation: {
                    await matchingTask.value
                }, onCancel: {
                    matchingTask.cancel()
                })

                guard !Task.isCancelled, generation == librarySearchGeneration,
                      contentType == selectedContentType else { return }
                switch contentType {
                case .wallpaper:
                    wallpaperItems = matchingIndices.map { wallpaperSearchBaseItems[$0] }
                    rebuildWallpaperGrid()
                    gridReloadToken &+= 1
                    refreshWallpaperFolderDisplay()
                case .video:
                    mediaItems = matchingIndices.map { mediaSearchBaseItems[$0] }
                    rebuildMediaGrid()
                    gridReloadToken &+= 1
                    refreshMediaFolderDisplay()
                case .anime:
                    break
                }
                syncSelectionWithVisibleItems()
            }
        }
        librarySearchDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01, execute: work)
    }

    // MARK: - 当前壁纸快照（不订阅 CurrentWallpaperService 全对象）

    private func syncActiveWallpaperSnapshot() {
        let service = CurrentWallpaperService.shared
        let paths = service.activeFilePaths
        let urls = service.activeURLStrings
        var changed = false
        if paths != activeWallpaperFilePaths {
            activeWallpaperFilePaths = paths
            changed = true
        }
        if urls != activeWallpaperURLStrings {
            activeWallpaperURLStrings = urls
            changed = true
        }
        if changed {
            activeWallpaperRevision &+= 1
        }
    }

    /// 与 `CurrentWallpaperService.isCurrentWallpaper` 等价，但只读本地快照，
    /// 避免顶层 @ObservedObject 在任意活跃路径重建时刷整页 body。
    private func isActiveWallpaperURL(_ url: URL?) -> Bool {
        // 引用 revision，确保路径/URL 集合变化时 SwiftUI 会重算依赖该布尔的卡片
        _ = activeWallpaperRevision
        guard let url else { return false }
        if activeWallpaperURLStrings.contains(url.absoluteString) {
            return true
        }
        guard url.isFileURL else { return false }
        guard !activeWallpaperFilePaths.isEmpty else { return false }
        let candidate = url.standardizedFileURL.path
        if activeWallpaperFilePaths.contains(candidate) {
            return true
        }
        for activePath in activeWallpaperFilePaths {
            if candidate.hasPrefix(activePath + "/") || activePath.hasPrefix(candidate + "/") {
                return true
            }
        }
        return false
    }

    private func updateWallpaperItems() {
        if selectedContentType == .wallpaper, !libraryPathAccessible { restoreLibraryPath() }
        let updateStart = Date()
        librarySearchTask?.cancel()
        librarySearchGeneration &+= 1
        let baseItems: [AnyWallpaperItem]
        switch selectedSubTab {
        case .favorites:
            let allFavorites = viewModel.favorites
            let folderID = WallpaperLibraryService.normalizedFolderID(currentWallpaperFolderID)
            let filtered = allFavorites.filter { wallpaper in
                guard let record = WallpaperLibraryService.shared.favoriteRecord(for: wallpaper.id) else { return false }
                return WallpaperLibraryService.normalizedFolderID(record.folderID) == folderID
            }
            baseItems = filtered.map {
                AnyWallpaperItem(
                    wallpaper: $0,
                    localFileURL: viewModel.localFileURLIfAvailable(for: $0)
                )
            }
        case .downloads:
            let allLocal = viewModel.allLocalWallpapers
            let folderID = WallpaperLibraryService.normalizedFolderID(currentWallpaperFolderID)
            let filtered = allLocal.filter { unified in
                // 实时查活跃记录：cachedAllLocalWallpapers 里的 downloadRecord 是上次重建的旧拷贝，
                // 移动/删除后的同步刷新会读到旧 folderID / 旧存活状态，表现为「要操作两次才生效」。
                // downloadRecord(for:) 的索引只含 isActive 记录：软删 / 不存在 → 剔除。
                if let record = WallpaperLibraryService.shared.downloadRecord(for: unified.id) {
                    return WallpaperLibraryService.normalizedFolderID(record.folderID) == folderID
                }
                return false
            }
            baseItems = filtered.map { AnyWallpaperItem(unified: $0) }
        }
        let filteredBaseItems: [AnyWallpaperItem]
        switch wallpaperRatioFilter {
        case .all:
            filteredBaseItems = baseItems
        case .landscape:
            filteredBaseItems = baseItems.filter { $0.wallpaper.dimensionX >= $0.wallpaper.dimensionY }
        case .portrait:
            filteredBaseItems = baseItems.filter { $0.wallpaper.dimensionX < $0.wallpaper.dimensionY }
        }
        wallpaperSearchBaseItems = filteredBaseItems
        wallpaperSearchEntries = filteredBaseItems.map(Self.makeWallpaperSearchEntry)
        wallpaperItems = filteredBaseItems
        if hasActiveLibrarySearch {
            let query = trimmedLibrarySearchQuery
            wallpaperItems = wallpaperItems.filter { matchesLibrarySearch(for: $0, query: query) }
        }
        rebuildWallpaperGrid(allItemIDs: baseItems.map(\.id))
        gridReloadToken &+= 1
        refreshWallpaperFolderDisplay()
        // 当前页的就绪状态只能由当前分类更新；非当前重建不能撤回或提前放行骨架。
        if selectedContentType == .wallpaper {
            libraryCurrentPageIsBuilt = helper.librarySnapshotIsArrived
                && !viewModel.isLibraryCachePending
        }
        syncSelectionWithVisibleItems()
        scheduleLibraryCoverBackfillIfNeeded()
        AppLogger.throttled(.error, .general, key: "tabtrace.library.updateWallpaperItems", interval: 2,
            "[TabTrace] 4.updateWallpaperItems | ms=\(Int(Date().timeIntervalSince(updateStart) * 1000)) items=\(wallpaperItems.count) folders=\(currentWallpaperFolders.count) built=\(libraryCurrentPageIsBuilt ? 1 : 0)")
    }

    private func rebuildWallpaperGrid(allItemIDs: [String]? = nil) {
        libraryScrollRuntimeState.lastWallpaperPrefetchBucket = nil
        wallpaperGrid = makeSnapshot(items: wallpaperItems, type: .wallpaper,
                                     allItemIDs: allItemIDs ?? wallpaperGrid.allItemIDs)
    }

    private func rebuildMediaGrid(allItemIDs: [String]? = nil) {
        libraryScrollRuntimeState.lastMediaPrefetchBucket = nil
        mediaGrid = makeSnapshot(items: mediaItems, type: .media,
                                 allItemIDs: allItemIDs ?? mediaGrid.allItemIDs)
    }

    private func makeSnapshot<Item>(items: [Item], type: LibraryFolder.FolderContentType,
                                    allItemIDs: [String]) -> LibrarySnapshot<Item> {
        let scope = LibraryGridOrderScope(content: type == .wallpaper ? .wallpaper : .media,
            collection: selectedSubTab == .favorites ? .favorites : .downloads,
            parentFolderID: type == .wallpaper ? currentWallpaperFolderID : currentMediaFolderID)
        let folders = folderStore.folders(for: type, parentID: scope.parentFolderID,
            collection: selectedSubTab == .favorites ? .favorites : .downloads)
        let query = trimmedLibrarySearchQuery
        let visible = query.isEmpty ? folders : folders.filter { matchesLibrarySearch(for: $0, query: query) }
        let allIDs = folders.map { "folder_" + $0.id } + allItemIDs
        let order = gridOrderStore.orderedIDs(for: allIDs, scope: scope)
        let page = LibraryGridPage(scope: scope.storageKey, filter: type == .wallpaper ? wallpaperRatioFilter.rawValue : "", query: query)
        return LibrarySnapshot(items: items, folders: visible, allItemIDs: allItemIDs, order: order,
                               page: page, orderRevision: gridOrderStore.revision)
    }

    /// 当前内容类型下「全选」包含的项目总数（不包含文件夹）
    private var selectableItemCount: Int {
        switch selectedContentType {
        case .wallpaper:
            return wallpaperGrid.orderedItems.count
        case .video:
            return mediaGrid.orderedItems.count
        case .anime:
            return selectedSubTab == .downloads ? currentAnimeDownloadItems.count : currentAnimeItems.count
        }
    }

    /// 当前是否已选中全部非文件夹项目（用于全选/取消全选按钮文案及切换判断）
    private var isAllSelectableItemsSelected: Bool {
        let totalCount = selectableItemCount
        guard totalCount > 0, selectedItems.count >= totalCount else { return false }
        switch selectedContentType {
        case .wallpaper:
            return wallpaperGrid.orderedItems.allSatisfy { selectedItems.contains($0.id) }
        case .video:
            return mediaGrid.orderedItems.allSatisfy { selectedItems.contains($0.id) }
        case .anime:
            if selectedSubTab == .downloads {
                return currentAnimeDownloadItems.allSatisfy { selectedItems.contains($0.id) }
            }
            return currentAnimeItems.allSatisfy { selectedItems.contains($0.id) }
        }
    }

    private var currentWallpaperFolders: [LibraryFolder] {
        wallpaperGrid.folders
    }

    private var currentMediaFolders: [LibraryFolder] {
        mediaGrid.folders
    }

    /// 可添加到文件夹的壁纸（不在任何文件夹中的根目录壁纸）
    private var availableWallpapersForFolder: [(id: String, name: String, thumbURL: URL?, localFileURL: URL?)] {
        switch selectedSubTab {
        case .favorites:
            return WallpaperLibraryService.shared.favoriteWallpapers(inFolder: nil).map {
                (id: $0.id, name: $0.id, thumbURL: $0.thumbURL, localFileURL: nil)
            }
        case .downloads:
            let downloads = WallpaperLibraryService.shared.downloadedWallpapers(inFolder: nil)
            let scanned = viewModel.allLocalWallpapers.filter { $0.downloadRecord == nil }
            var result = downloads.map {
                (id: $0.wallpaper.id, name: $0.wallpaper.displayTitle ?? $0.wallpaper.id, thumbURL: $0.wallpaper.thumbURL, localFileURL: $0.localFileURL)
            }
            for s in scanned {
                guard !result.contains(where: { $0.id == s.id }) else { continue }
                result.append((id: s.id, name: s.wallpaper.displayTitle ?? s.wallpaper.id, thumbURL: s.wallpaper.thumbURL, localFileURL: s.fileURL))
            }
            return result
        }
    }

    /// 可添加到文件夹的媒体（不在任何文件夹中的根目录媒体）
    private var availableMediaForFolder: [(id: String, name: String, thumbURL: URL?)] {
        switch selectedSubTab {
        case .favorites:
            return MediaLibraryService.shared.favoriteItems(inFolder: nil).map {
                (id: $0.id, name: $0.displayTitle, thumbURL: $0.libraryGridThumbnailURL(localFileURL: nil))
            }
        case .downloads:
            let downloads = MediaLibraryService.shared.downloadedItems(inFolder: nil)
            let scanned = mediaViewModel.allLocalMedia.filter { $0.downloadRecord == nil }
            var result = downloads.map {
                (id: $0.item.id, name: $0.item.displayTitle, thumbURL: $0.item.libraryGridThumbnailURL(localFileURL: $0.localFileURL))
            }
            for s in scanned {
                guard !result.contains(where: { $0.id == s.id }) else { continue }
                result.append((id: s.id, name: s.mediaItem.displayTitle, thumbURL: s.mediaItem.libraryGridThumbnailURL(localFileURL: s.fileURL)))
            }
            return result
        }
    }

    private func updateMediaItems() {
        if selectedContentType == .video, !libraryPathAccessible { restoreLibraryPath() }
        let updateStart = Date()
        librarySearchTask?.cancel()
        librarySearchGeneration &+= 1
        let baseItems: [AnyMediaItem]
        switch selectedSubTab {
        case .favorites:
            let allFavorites = mediaViewModel.favoriteItems
            let folderID = MediaLibraryService.normalizedFolderID(currentMediaFolderID)
            let filtered = allFavorites.filter { item in
                guard let record = MediaLibraryService.shared.favoriteRecord(for: item.id) else { return false }
                return MediaLibraryService.normalizedFolderID(record.folderID) == folderID
            }
            baseItems = filtered.map {
                AnyMediaItem(
                    mediaItem: $0,
                    localFileURL: MediaLibraryService.shared.localFileURLIfAvailable(for: $0)
                )
            }
        case .downloads:
            let allLocal = mediaViewModel.allLocalMedia
            let folderID = MediaLibraryService.normalizedFolderID(currentMediaFolderID)
            let filtered = allLocal.filter { unified in
                // 同 updateWallpaperItems：实时查活跃记录，避免读旧快照导致「操作两次才生效」。
                // downloadRecord(for:) 的索引只含 isActive 记录：软删 / 不存在 → 剔除。
                if let record = MediaLibraryService.shared.downloadRecord(for: unified.id) {
                    return MediaLibraryService.normalizedFolderID(record.folderID) == folderID
                }
                return false
            }
            baseItems = filtered.map { AnyMediaItem(unified: $0) }
        }
        // 媒体库不再做横屏/竖屏筛选
        mediaSearchBaseItems = baseItems
        mediaSearchEntries = baseItems.map(Self.makeMediaSearchEntry)
        mediaItems = baseItems
        if hasActiveLibrarySearch {
            let query = trimmedLibrarySearchQuery
            mediaItems = mediaItems.filter { matchesLibrarySearch(for: $0, query: query) }
        }
        rebuildMediaGrid(allItemIDs: baseItems.map(\.id))
        gridReloadToken &+= 1
        refreshMediaFolderDisplay()
        if selectedContentType == .video {
            libraryCurrentPageIsBuilt = helper.librarySnapshotIsArrived
                && !mediaViewModel.isLibraryCachePending
        }
        syncSelectionWithVisibleItems()
        scheduleLibraryCoverBackfillIfNeeded()
        AppLogger.throttled(.error, .general, key: "tabtrace.library.updateMediaItems", interval: 2,
            "[TabTrace] 4.updateMediaItems | ms=\(Int(Date().timeIntervalSince(updateStart) * 1000)) items=\(mediaItems.count) folders=\(currentMediaFolders.count) built=\(libraryCurrentPageIsBuilt ? 1 : 0)")
    }

    private var currentGridOrderScope: LibraryGridOrderScope {
        LibraryGridOrderScope(
            content: selectedContentType == .wallpaper ? .wallpaper : .media,
            collection: selectedSubTab == .favorites ? .favorites : .downloads,
            parentFolderID: selectedContentType == .wallpaper ? currentWallpaperFolderID : currentMediaFolderID
        )
    }

    private func startRenamingFolder(_ folder: LibraryFolder) {
        renameFolderName = folder.name
        renamingFolder = folder
    }

    // MARK: - Media Section
    private func mediaSection(config: LibraryGridConfig) -> some View {
        LibraryFolderTransition(
            pageID: "media/\(selectedSubTab.rawValue)/\(currentMediaFolderID ?? "root")",
            navigation: folderNavigation,
            isVisible: isVisible,
            allowsSnapshot: allowsLibrarySnapshot(type: .media, containsLockedFolder: mediaGrid.containsLockedFolder)
        ) {
            VStack(alignment: .leading, spacing: 12) {
                folderBreadcrumb(
                    folderStack: mediaFolderStack,
                    currentID: currentMediaFolderID,
                    type: .media,
                    onBack: popMediaFolder,
                    onRoot: { navigateToMediaFolder(nil) },
                    onAdd: { showAddToFolderSheet = true }
                )

                if libraryGridPlaceholderVisible {
                    libraryGridLoadingPlaceholder(config: config)
                } else if mediaItems.isEmpty && currentMediaFolders.isEmpty {
                    libraryEmptySurface(
                        title: hasActiveLibrarySearch ? t("error.empty.title") : (selectedSubTab == .favorites ? t("no.media.favorites") : t("no.media.downloads")),
                        subtitle: hasActiveLibrarySearch ? t("error.empty.message") : (selectedSubTab == .favorites ? t("no.media.favorites.hint") : t("no.media.downloads.hint")),
                        icon: hasActiveLibrarySearch ? "magnifyingglass" : (selectedSubTab == .favorites ? "heart.slash" : "arrow.down.circle"),
                        accent: LiquidGlassColors.secondaryViolet
                    )
                } else {
                    mediaGridContainer(config: config)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    /// 媒体网格（文件夹 + 媒体混排，NSCollectionView cell 复用）
    private func mediaGridContainer(config: LibraryGridConfig) -> some View {
        let entries = mediaGrid.entries
        let index = mediaGrid.index
        let folderDisplay = mediaFolderDisplay
        let editing = isEditing
        let selection = selectedItems
        let accent: NSColor = selectedSubTab == .favorites ? LibraryGridAccent.pink : LibraryGridAccent.cyan
        let badgeText = selectedSubTab == .favorites ? t("badge.favorite") : nil

        return ExploreGridContainer(
            itemCount: { entries.count },
            aspectRatio: { _ in
                LibraryGridCellMetrics.cardAspectRatio(columnWidth: config.cardWidth)
            },
            configureCell: { cell, idx in
                guard idx < entries.count else { return }
                switch entries[idx] {
                case .folder(let folder):
                    guard let folderCell = cell as? LibraryFolderGridCell else { return }
                    folderCell.configure(
                        with: makeMediaFolderCellModel(
                            folder,
                            display: folderDisplay[folder.id]
                        ),
                        isFavorite: false
                    )
                case .item(let item):
                    guard let itemCell = cell as? LibraryMediaGridCell else { return }
                    itemCell.configure(
                        with: makeMediaCellModel(
                            item,
                            badgeText: badgeText,
                            editing: editing,
                            selection: selection,
                            accent: accent
                        ),
                        isFavorite: false
                    )
                }
            },
            cellClass: LibraryMediaGridCell.self,
            cellClassForItem: { idx in
                guard idx < entries.count, entries[idx].isFolderEntry else {
                    return LibraryMediaGridCell.self
                }
                return LibraryFolderGridCell.self
            },
            additionalCellClasses: [LibraryFolderGridCell.self],
            gridSpacing: config.spacing,
            onSelect: { idx in
                guard idx < entries.count else { return }
                switch entries[idx] {
                case .folder(let folder):
                    handleFolderTap(folder)
                case .item(let item):
                    handleMediaTap(item.mediaItem)
                }
            },
            onSelectionSource: { idx, source in
                guard !editing, !isEditing, isVisible, selectedContentType == .video,
                      !libraryGridPlaceholderVisible, entries.indices.contains(idx),
                      case .item(let item) = entries[idx],
                      libraryCardTransitionContentIsUnlocked(
                          folderID: currentMediaFolderID, contentType: .media
                      ), let source, source.itemID == item.mediaItem.id else {
                    onPrepareCardTransition?(nil)
                    return
                }
                onPrepareCardTransition?(source)
            },
            selectionItemIdentifier: { idx in
                guard entries.indices.contains(idx), case .item(let item) = entries[idx] else { return "" }
                return item.mediaItem.id
            },
            onVisibleItemsChange: { indexPaths in
                handleMediaVisibleChange(indexPaths, entries: entries)
            },
            onScrollOffsetChange: { offset in
                handleLibraryScroll(offset)
            },
            onReachBottom: {},
            restoreScrollToken: libraryScrollRestoreToken,
            restoreScrollOffset: savedLibraryScrollOffset,
            reloadToken: gridReloadToken,
            layoutRefreshToken: gridLayoutRefreshToken,
            allowsScrolling: true,
            isVisible: isVisible,
            layoutWidth: config.contentWidth,
            gridColumnCount: config.columnCount,
            hoverExpansionAllowance: 0,
            contentInsets: NSEdgeInsets(top: 0, left: 0, bottom: 80, right: 0),
            pasteboardWriterForItem: { idx in
                guard idx < entries.count else { return nil }
                return NSString(string: dragPayload(for: entries[idx].id))
            },
            onValidateReorderDrop: { payloads, _ in
                guard isEditing else { return false }
                return LibraryDragPayload.ids(from: payloads).contains { index.positions[$0] != nil }
            },
            onPerformReorderDrop: { payloads, targetIndex in
                let targetID: String? = targetIndex < entries.count ? entries[targetIndex].id : nil
                return handleGridReorderDrop(payloads, before: targetID)
            },
            itemIdentifier: { idx in
                idx < entries.count ? entries[idx].id : ""
            },
            library: libraryPresentation(index, page: mediaGrid.page)
        )
    }

    /// 可见区变化：维护「最后出现」的媒体项并驱动预取（替代旧 LazyVGrid .onAppear）
    private func handleMediaVisibleChange(
        _ indexPaths: Set<IndexPath>,
        entries: [LibraryGridEntry<AnyMediaItem>]
    ) {
        guard let index = indexPaths.map(\.item).filter({ entries.indices.contains($0) }).sorted(by: >).first(where: {
            if case .item = entries[$0] { return true }
            return false
        }), case .item(let item) = entries[index] else { return }
        libraryScrollRuntimeState.lastMediaItemID = item.id
        preloadNearbyMedia(in: entries, at: index)
    }

    @MainActor
    private func makeMediaCellModel(
        _ item: AnyMediaItem,
        badgeText: String?,
        editing: Bool,
        selection: Set<String>,
        accent: NSColor
    ) -> LibraryMediaCellModel {
        // 菜单右键时才构建（同 makeWallpaperCellModel）：optimizableVideoURL
        // 按下载记录最多试 3 个候选 URL，每个都同步 fileExists + 逐层读 project.json，
        // 不能进 configureCell 滚动/重配热路径。
        let menuProvider: () -> [LibraryGridMenuEntry] = { [self] in
            var menuEntries: [LibraryGridMenuEntry] = []
            if !mediaMoveTargetFolders.isEmpty {
                menuEntries.append(
                    .submenu(
                        title: t("move.to.folder"),
                        icon: "folder.badge.gearshape",
                        entries: mediaMoveTargetFolders.map { folder in
                            .item(title: folder.name, icon: "folder", destructive: false) {
                                moveMediasToFolder(ids: [item.id], folderID: folder.id)
                            }
                        }
                    )
                )
            }
            if currentMediaFolderID != nil {
                menuEntries.append(
                    .item(title: t("remove.from.folder"), icon: "folder.badge.minus", destructive: false) {
                        moveMediasToFolder(ids: [item.id], folderID: nil)
                    }
                )
            }
            if selectedSubTab == .downloads, canRedownloadMediaItem(item.mediaItem) {
                menuEntries.append(
                    .item(title: t("library.redownload.item"), icon: "arrow.clockwise.circle", destructive: false) {
                        pendingRedownloadMediaItem = item.mediaItem
                        showRedownloadMediaItemConfirm = true
                    }
                )
            }
            // Scene 烘焙 MP4 优先：纯 scene 工程目录本身没有视频，不能只看 localFileURL。
            if let videoURL = VideoOptimizationQueueService.shared.optimizableVideoURL(
                forMediaItem: item.mediaItem,
                localURL: item.localFileURL
            ) {
                if !menuEntries.isEmpty {
                    menuEntries.append(.divider)
                }
                menuEntries.append(
                    .item(title: t("videoOptimizationOptimizeVideo"), icon: "sparkles", destructive: false) {
                        _ = VideoOptimizationQueueService.shared.enqueueOptimizeVideo(
                            videoURL: videoURL,
                            title: item.mediaItem.displayTitle,
                            targetFPS: FrameInterpolationTargetFPSResolver.targetFPSForManualAction(),
                            source: .manual
                        )
                    }
                )
            }
            if !menuEntries.isEmpty {
                menuEntries.append(.divider)
            }
            menuEntries.append(
                .item(title: t("library.rename.action"), icon: "pencil", destructive: false) {
                    let localPath = MediaLibraryService.shared.downloadRecord(for: item.id)?.localFilePath
                        ?? item.localFileURL?.path
                    renamingLibraryItem = .media(item.mediaItem, localFilePath: localPath)
                }
            )
            menuEntries.append(.divider)
            menuEntries.append(
                .item(title: t("delete"), icon: "trash", destructive: true) {
                    pendingMediaDeletion = item
                }
            )
            return menuEntries
        }

        return LibraryMediaCellModel(
            itemID: item.id,
            mediaItem: item.mediaItem,
            localFileURL: item.localFileURL,
            initialThumbnailURL: item.thumbnailURL,
            shouldProbeAnimatedThumbnail: item.shouldProbeAnimatedThumbnail,
            resolvedVideoFileURL: item.resolvedVideoFileURL,
            badgeText: badgeText ?? item.mediaItem.resolutionLabel,
            isEditing: editing,
            isSelected: selection.contains(item.id),
            isCurrentWallpaper: isActiveWallpaperURL(item.localFileURL)
                || isActiveWallpaperURL(item.resolvedVideoFileURL),
            accent: accent,
            makeMenuEntries: menuProvider,
            isCardTransitionAllowed: { [folderID = currentMediaFolderID] in
                libraryCardTransitionContentIsUnlocked(
                    folderID: folderID, contentType: .media
                )
            }
        )
    }

    @MainActor
    private func makeMediaFolderCellModel(
        _ folder: LibraryFolder,
        display: FolderDisplayInfo?
    ) -> LibraryFolderCellModel {
        _ = folderUnlockRevision
        let isUnlocked = FolderLockService.shared.isFolderUnlocked(folder.id)
        let itemCount = display?.itemCount ?? 0

        var menuEntries: [LibraryGridMenuEntry] = []
        menuEntries.append(
            .item(title: t("folder.rename"), icon: "pencil", destructive: false) {
                startRenamingFolder(folder)
            }
        )
        if folder.isLocked, isUnlocked {
            menuEntries.append(
                .item(title: t("folder.relock"), icon: "lock.fill", destructive: false) {
                    FolderLockService.shared.lockFolder(folder.id)
                }
            )
        }
        menuEntries.append(
            .item(
                title: folder.isLocked ? t("folder.unlock") : t("folder.lock"),
                icon: folder.isLocked ? "lock.open" : "lock",
                destructive: false
            ) {
                folderStore.toggleFolderLock(id: folder.id, contentType: .media)
            }
        )
        menuEntries.append(.divider)
        menuEntries.append(
            .item(title: t("videoOptimizationBatchOptimizeVideos"), icon: "sparkles", destructive: false) {
                _ = VideoOptimizationQueueService.shared.enqueueLibraryFolder(folder)
            }
        )
        if selectedSubTab == .downloads, itemCount > 0 {
            menuEntries.append(
                .item(title: t("folder.redownload.all.media"), icon: "arrow.clockwise.circle", destructive: false) {
                    pendingRedownloadMediaFolder = folder
                    showRedownloadMediaFolderConfirm = true
                }
            )
        }
        menuEntries.append(
            .item(title: t("disband.folder"), icon: "folder.badge.minus", destructive: true) {
                libraryUndo = nil
                folderStore.deleteFolder(id: folder.id, contentType: .media)
                gridOrderStore.removeIDs(["folder_\(folder.id)"], from: currentGridOrderScope)
                updateMediaItems()
            }
        )
        menuEntries.append(
            .item(title: t("delete.folder.with.contents"), icon: "trash", destructive: true) {
                deleteFolderWithContents(folderID: folder.id, contentType: .media)
            }
        )

        return LibraryFolderCellModel(
            folder: folder,
            isEditing: isEditing,
            isSelected: selectedItems.contains("folder_" + folder.id),
            previewURLs: display?.previewURLs ?? [],
            itemCount: itemCount,
            isUnlocked: isUnlocked,
            menuEntries: menuEntries,
            onDrop: { ids in
                moveMediasToFolder(ids: ids, folderID: folder.id)
            },
            onRelock: {
                FolderLockService.shared.lockFolder(folder.id)
            }
        )
    }

    private func navigateToMediaFolder(_ folderID: String?) {
        guard currentMediaFolderID != folderID else { return }
        folderNavigation.move(folderID == nil ? .backward : .forward)
        if folderID == nil {
            mediaFolderStack.removeAll()
        } else if let current = currentMediaFolderID {
            mediaFolderStack.append(current)
        }
        currentMediaFolderID = folderID
        gridSession.paths[libraryTabKey] = activeFolderPath
        updateMediaItems()
    }

    private func popMediaFolder() {
        guard currentMediaFolderID != nil else { return }
        folderNavigation.move(.backward)
        currentMediaFolderID = mediaFolderStack.popLast()
        gridSession.paths[libraryTabKey] = activeFolderPath
        updateMediaItems()
    }

    private func moveMediasToFolder(ids: [String], folderID: String?, fromRoot: Bool = false) {
        let normalizedFolderID = MediaLibraryService.normalizedFolderID(folderID)
        // 同 moveWallpapersToFolder：文件夹卡不参与「收纳进文件夹」。
        guard selectedContentType == .video,
              let move = prepareMove(ids, to: normalizedFolderID, fromRoot: fromRoot) else { return }
        let itemIDs = move.ids
        AppLogger.debug(.grid, "[DragDiag] 媒体拖入文件夹", metadata: [
            "folderID": normalizedFolderID ?? "<根目录>",
            "movedItems": itemIDs.count,
            "skippedFolders": ids.count - itemIDs.count
        ])
        let scope = currentMediaFolderScope
        let unifiedByID: [String: UnifiedLocalMedia] = Dictionary(
            uniqueKeysWithValues: mediaViewModel.allLocalMedia.map { ($0.id, $0) }
        )
        for id in itemIDs {
            let fallback: (item: MediaItem, fileURL: URL)?
            if scope == .downloads, let unified = unifiedByID[id], unified.downloadRecord == nil {
                fallback = (unified.mediaItem, unified.fileURL)
            } else {
                fallback = nil
            }
            folderStore.moveMediaToFolder(
                mediaID: id,
                folderID: normalizedFolderID,
                scope: scope,
                undoGroup: move.group,
                fallback: fallback
            )
        }
        updateMediaItems()
    }

    /// 从夹内「添加」时来源是根目录；其他入口来自当前目录，不能清错排序。
    private func prepareMove(_ ids: [String], to folderID: String?, fromRoot: Bool) -> (ids: [String], group: String)? {
        let current = currentGridOrderScope
        let source = fromRoot ? current.folder(nil) : current
        let target = current.folder(folderID)
        guard libraryPageAccessible, source != target, target.hasValidPath(allow: { _ in true }) else { return nil }
        let index = selectedContentType == .wallpaper ? wallpaperGrid.index : mediaGrid.index
        var seen = Set<String>()
        let items = ids.filter { id in
            guard !id.hasPrefix("folder_"), seen.insert(id).inserted, fromRoot || index.positions[id] != nil else { return false }
            if let actual = source.membership(of: id) { return actual == source }
            // 扫描进来、尚无下载记录的根目录项目仍由原服务补登记。
            return source.collection == .downloads && source.parentFolderID == nil && fromRoot
        }
        guard !items.isEmpty else { return nil }
        let group = UUID().uuidString
        let order = gridOrderStore.detach(Set(items), from: source)
        libraryUndo = LibraryUndo(order: order, destination: target, group: group, count: items.count)
        return (items, group)
    }

    private var currentUndo: LibraryUndo? {
        guard selectedContentType != .anime, let action = libraryUndo,
              action.order.revision == gridOrderStore.revision,
              currentGridOrderScope == action.order.scope || currentGridOrderScope == action.destination else { return nil }
        return action
    }

    @discardableResult
    private func undoLibraryChange() -> Bool {
        guard let action = currentUndo else { return false }
        let unlocked: (LibraryFolder) -> Bool = { !$0.isLocked || FolderLockService.shared.isFolderUnlocked($0.id) }
        guard action.order.scope.hasValidPath(allow: unlocked),
              action.destination?.hasValidPath(allow: unlocked) != false else { NSSound.beep(); return true }
        libraryUndo = nil
        guard let target = action.destination else {
            if gridOrderStore.restore(action.order) { rebuildCurrentLibraryLists(reason: "undo-order") }
            return true
        }
        Task { @MainActor in
            guard action.order.revision == gridOrderStore.revision, action.order.scope.hasValidPath(allow: unlocked),
                  target.hasValidPath(allow: unlocked) else { return }
            let reply = try? await BackgroundRuntimeBridge.request("library.folder.undoMove", [
                "group": action.group, "count": action.count, "source": action.order.scope.storageKey,
                "destination": target.storageKey
            ])
            guard reply?["restored"] as? Bool == true else { NSSound.beep(); return }
            // 等待期间排序可能被同步或用户改动，恢复归属不等于可以覆盖新排序。
            if libraryUndo == nil { gridOrderStore.restore(action.order) }
            try? await BackgroundRuntimeBridge.refreshLibrarySnapshot()
        }
        return true
    }

    private var currentMediaItems: [AnyMediaItem] {
        mediaItems
    }

    private var activeRatioFilter: WallpaperRatioFilter {
        selectedContentType == .wallpaper ? wallpaperRatioFilter : mediaRatioFilter
    }

    /// 拖拽负载：选中项 + 被拖动的这一张。
    ///
    /// NSCollectionView 的鼠标按下本身就是一次选中操作（点击切换选中全靠它），
    /// 所以按下「已选中」的卡片时它会先被反选、从 `selectedItems` 掉出去；
    /// 负载若只认 `selectedItems`，「编辑 → 全选 → 拖拽」就退化成只拖一张。
    private func dragPayload(for itemID: String) -> String {
        let index: LibraryGridIndex
        switch selectedContentType {
        case .wallpaper: index = wallpaperGrid.index
        case .video: index = mediaGrid.index
        case .anime: index = LibraryGridIndex(currentItemIDs)
        }
        var movingIDs = Array(selectedItems.lazy.filter { index.positions[$0] != nil })
        if index.positions[itemID] != nil, !selectedItems.contains(itemID) {
            movingIDs.append(itemID)
        }
        guard movingIDs.count > 1 else { return "waifux:item:\(itemID)" }
        return "waifux:items:\(movingIDs.sorted().joined(separator: "\n"))"
    }

    // MARK: - 拖拽反馈辅助

    /// 单条插入条 drop zone：贴在卡片左侧内缘，命中时显示一根蓝色指示条。
    /// 占用卡片左侧约 14pt 命中宽。不挡卡片其他区域的点击/hover。
    @ViewBuilder
    private func insertionDropZone(before entryID: String) -> some View {
        let isActive = hoveredInsertionID == entryID
        ZStack(alignment: .leading) {
            if isActive {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.accentColor)
                    .frame(width: 3)
                    .padding(.vertical, 6)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
            Color.clear
                .frame(width: 14)
                .contentShape(Rectangle())
                .dropDestination(for: String.self) { payloads, _ in
                    handleGridReorderDrop(payloads, before: entryID)
                } isTargeted: { hovering in
                    if hovering {
                        hoveredInsertionID = entryID
                    } else if hoveredInsertionID == entryID {
                        hoveredInsertionID = nil
                    }
                }
        }
        .frame(maxHeight: .infinity)
        .animation(.easeOut(duration: 0.12), value: isActive)
    }

    /// gridOrderStore 每次写入都会发布 revision。
    /// 本页拖拽排序自己写入的这一版：网格已经在动画里换好位置，不再整表重建两套列表
    /// （重建会在移动动画进行中重配所有可见卡片）。云同步等外部改动照常重建。
    private func handleGridOrderRevision(_ revision: Int) {
        if revision == expectedLocalGridOrderRevision {
            expectedLocalGridOrderRevision = -1
            return
        }
        debouncedUpdateWallpaperItems()
        debouncedUpdateMediaItems()
    }

    /// 处理排序 drop。
    /// - Parameter targetID: 插入到该 entry 之前；传 nil 表示插入到末尾。
    @discardableResult
    private func handleGridReorderDrop(_ payloads: [String], before targetID: String?) -> Bool {
        guard gridSession.isActive, isEditing, selectedContentType != .anime, libraryPathAccessible else { return false }
        let page = selectedContentType == .wallpaper ? wallpaperGrid.page : mediaGrid.page
        guard page.scope == currentGridOrderScope.storageKey, page.query == trimmedLibrarySearchQuery else { return false }
        let orderedItemIDs = currentItemIDs
        let payloadIDs = Set(payloads.flatMap(parseDropPayload))
        // 按网格里的现有先后排列（负载里是按字符串排序的），多选拖动后保持原相对顺序。
        let movingIDs = orderedItemIDs.filter { payloadIDs.contains($0) }
        let movingSet = Set(movingIDs)
        AppLogger.debug(.grid, "[DragDiag] 排序落点", metadata: [
            "payloadStrings": payloads.count,
            "movingItems": movingIDs.count,
            "target": targetID ?? "<末尾>",
            "isEditing": isEditing
        ])
        guard !movingIDs.isEmpty else { return false }

        // 落点在被拖动的那一块里面（多选时最常见）：顺延到它后面第一张不在拖动集合里的卡片。
        var effectiveTargetID: String? = nil
        if let targetID {
            guard let targetIndex = orderedItemIDs.firstIndex(of: targetID) else { return false }
            effectiveTargetID = orderedItemIDs[targetIndex...].first { !movingSet.contains($0) }
        }

        var nextOrder = orderedItemIDs.filter { !movingSet.contains($0) }
        let insertIndex = effectiveTargetID.flatMap { nextOrder.firstIndex(of: $0) } ?? nextOrder.endIndex
        nextOrder.insert(contentsOf: movingIDs, at: insertIndex)
        // 放回原位：不写盘、不重建，卡片直接落回去。
        guard nextOrder != orderedItemIDs else {
            hoveredInsertionID = nil
            return true
        }

        let revisionBefore = gridOrderStore.revision
        expectedLocalGridOrderRevision = revisionBefore + 1
        let full = selectedContentType == .wallpaper ? wallpaperGrid.order : mediaGrid.order
        let revision = selectedContentType == .wallpaper ? wallpaperGrid.orderRevision : mediaGrid.orderRevision
        guard let order = gridOrderStore.replaceVisible(orderedItemIDs, with: nextOrder, in: full,
                                                        scope: currentGridOrderScope, revision: revision) else {
            expectedLocalGridOrderRevision = -1
            return false
        }
        libraryUndo = LibraryUndo(order: order, destination: nil, group: "", count: 0)
        // 本地 revision 已认领，只更新当前混排快照，不重建搜索索引和封面。
        if selectedContentType == .wallpaper { rebuildWallpaperGrid() } else { rebuildMediaGrid() }
        gridReloadToken &+= 1
        hoveredInsertionID = nil
        return true
    }

    private func parseDropPayload(_ payload: String) -> [String] {
        if payload.hasPrefix("waifux:items:") {
            return String(payload.dropFirst(13))
                .split(separator: "\n")
                .map(String.init)
                .filter { !$0.isEmpty }
        }
        if payload.hasPrefix("waifux:item:") {
            return [String(payload.dropFirst(12))]
        }
        return []
    }

    private func uniqueIDs(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    // MARK: - Image Preloading
    //
    // ⚡ 滚动时每个 grid item 的 .onAppear 都会调 preloadNearbyXxx；旧实现内部走
    // `firstIndex(where:)` 是 O(N)，大库（数千项）时每次滚动 mount 几十张就会做几十次
    // 全表扫描。改用 ID→Index 字典做 O(1) 查找。

    private func resumeLibraryPrefetchAfterScroll() {
        switch selectedContentType {
        case .wallpaper:
            guard let id = libraryScrollRuntimeState.lastWallpaperItemID,
                  let index = wallpaperGrid.index.positions[id] else { return }
            preloadNearbyWallpapers(in: wallpaperGrid.entries, at: index)
        case .video:
            guard let id = libraryScrollRuntimeState.lastMediaItemID,
                  let index = mediaGrid.index.positions[id] else { return }
            preloadNearbyMedia(in: mediaGrid.entries, at: index)
        case .anime:
            guard let id = libraryScrollRuntimeState.lastAnimeItemID,
                  let index = animeIDIndexCache[id] else { return }
            preloadNearbyAnime(at: index)
        }
    }

    // MARK: - 封面后台预热

    /// 把当前列表里缺封面的条目交给 `LibraryCoverBackfillService` 后台补齐。
    ///
    /// 数据层（列表构建）只读已有缓存；真正缺封面时由这里一次性、限速地补，
    /// 而不是让每个 cell 在滚停后各自现场抽帧。服务内做去重、滚动门控与轮次上限。
    private func scheduleLibraryCoverBackfillIfNeeded() {
        coverBackfillDebounce?.cancel()
        coverBackfillDebounce = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_200_000_000)
            } catch {
                return
            }
            guard isVisible else { return }

            let wallpapers = wallpaperItems.map {
                LibraryCoverBackfillService.Candidate(
                    id: $0.id,
                    kind: .wallpaper,
                    localFileURL: $0.localFileURL
                )
            }
            let media = mediaItems.map {
                LibraryCoverBackfillService.Candidate(
                    id: $0.id,
                    kind: .media,
                    localFileURL: $0.localFileURL,
                    mediaItem: $0.mediaItem
                )
            }
            // 当前停留的网格优先：先补齐用户马上会看到的封面。
            let candidates = selectedContentType == .video
                ? media + wallpapers
                : wallpapers + media
            LibraryCoverBackfillService.shared.schedule(candidates, reason: "library-grid")
        }
    }

    private func preloadNearbyWallpapers(
        in entries: [LibraryGridEntry<AnyWallpaperItem>], at index: Int
    ) {
        // 快速滚动时跳过预取/SSD 生成，避免与滚动抢 I/O 与主线程
        guard !LibraryScrollHoverGate.shared.isScrolling,
              entries.indices.contains(index) else { return }
        let bucket = prefetchBucket(for: index)
        guard libraryScrollRuntimeState.lastWallpaperPrefetchBucket != bucket else { return }
        libraryScrollRuntimeState.lastWallpaperPrefetchBucket = bucket

        // 与 LibraryWallpaperGridCell.coverImageOptions 同尺寸（384pt@2x = 768px），
        // 预热产物 processor identifier 必须与正式加载逐字一致才命中。
        let targetSize = CGSize(width: 384, height: 384)
        let range = prefetchRange(around: index, totalCount: entries.count)
        // 仅捕获附近候选，不让预取任务持有整个条目数组。先给滚停悬停反馈，再串行查 SSD。
        let nearby = range.compactMap { idx -> (local: URL?, remote: URL?, visible: Bool)? in
            guard case .item(let entry) = entries[idx] else { return nil }
            return (entry.localFileURL, entry.wallpaper.thumbURL ?? entry.wallpaper.smallThumbURL, idx == index)
        }
        let page = wallpaperGrid.page
        libraryScrollRuntimeState.wallpaperPrefetchTask?.cancel()
        ForegroundPrefetchManager.shared.stop(namespace: wallpaperPrefetchNamespace)
        libraryScrollRuntimeState.wallpaperPrefetchTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(45))
            var urls: [URL] = []
            var missing: [URL] = []
            for candidate in nearby {
                guard !Task.isCancelled, !LibraryScrollHoverGate.shared.isScrolling else { return }
                var url = candidate.remote
                if let local = candidate.local, LocalImageThumbnailCache.isRasterImageFile(local) {
                    if let cached = await LocalImageThumbnailCache.shared.checkedListThumbnail(forLocalFile: local) {
                        url = cached
                    } else { missing.append(local) }
                }
                if !candidate.visible, let url { urls.append(url) }
            }
            guard !Task.isCancelled, !LibraryScrollHoverGate.shared.isScrolling,
                  gridSession.isActive, selectedContentType == .wallpaper, wallpaperGrid.page == page,
                  libraryPageAccessible else { return }
            ForegroundPrefetchManager.shared.start(urls: urls, options: [
                .processor(DownsamplingImageProcessor(size: targetSize)), .targetCache(LibraryCoverImageCache.imageCache)
            ], namespace: wallpaperPrefetchNamespace)
            for url in missing.prefix(8) {
                guard !Task.isCancelled, !LibraryScrollHoverGate.shared.isScrolling,
                      wallpaperGrid.page == page, libraryPageAccessible else { return }
                _ = await LocalImageThumbnailCache.shared.ensureThumbnail(forLocalFile: url)
            }
        }
    }

    private func preloadNearbyMedia(
        in entries: [LibraryGridEntry<AnyMediaItem>], at index: Int
    ) {
        guard !LibraryScrollHoverGate.shared.isScrolling,
              entries.indices.contains(index) else { return }
        let bucket = prefetchBucket(for: index)
        guard libraryScrollRuntimeState.lastMediaPrefetchBucket != bucket else { return }
        libraryScrollRuntimeState.lastMediaPrefetchBucket = bucket

        // 与 LibraryMediaGridCell.loadCoverCandidate 同尺寸（384pt@2x = 768px）：
        // 预热与正式加载的 processor identifier 必须逐字一致，否则预热产物不命中。
        let targetSize = CGSize(width: 384, height: 384)
        let range = prefetchRange(around: index, totalCount: entries.count)
        let urls = range
            .filter { $0 != index }
            .compactMap { idx -> URL? in
                guard case .item(let item) = entries[idx] else { return nil }
                return item.thumbnailURL
            }

        ForegroundPrefetchManager.shared.stop(namespace: mediaPrefetchNamespace)
        ForegroundPrefetchManager.shared.start(
            urls: urls,
            options: [
                .processor(GIFAwareMiddleFrameImageProcessor(targetSize: targetSize, scaleFactor: 2)),
                .targetCache(LibraryCoverImageCache.imageCache)
            ],
            namespace: mediaPrefetchNamespace
        )
    }

    private func preloadNearbyAnime(around anime: AnimeSearchResult) {
        guard let index = animeIDIndexCache[anime.id] else { return }
        preloadNearbyAnime(at: index)
    }

    private func preloadNearbyAnime(at index: Int) {
        guard !LibraryScrollHoverGate.shared.isScrolling,
              currentAnimeItems.indices.contains(index) else { return }
        let bucket = prefetchBucket(for: index)
        guard libraryScrollRuntimeState.lastAnimePrefetchBucket != bucket else { return }
        libraryScrollRuntimeState.lastAnimePrefetchBucket = bucket

        // 384pt@2x = 768px，与库内其余封面管线同档（Retina 上 512px 偏糊）。
        let targetSize = CGSize(width: 384, height: 384)
        let range = prefetchRange(around: index, totalCount: currentAnimeItems.count)
        let urls = range
            .filter { $0 != index }
            .compactMap { URL(string: currentAnimeItems[$0].coverURL ?? "") }

        ForegroundPrefetchManager.shared.stop(namespace: animePrefetchNamespace)
        ForegroundPrefetchManager.shared.start(
            urls: urls,
            options: [.processor(DownsamplingImageProcessor(size: targetSize))],
            namespace: animePrefetchNamespace
        )
    }

    private func prefetchBucket(for index: Int) -> Int {
        // 更粗的 bucket：减少滚动时 stop/start prefetcher 频率
        index / 8
    }

    private func prefetchRange(around index: Int, totalCount: Int) -> Range<Int> {
        // 收窄窗口：±5，降低 Kingfisher 与磁盘压力
        max(0, index - 5)..<min(totalCount, index + 6)
    }

    private func refreshWallpaperFolderDisplay() {
        let folders = currentWallpaperFolders
        guard !folders.isEmpty else {
            wallpaperFolderDisplay = [:]
            return
        }

        // ⚡ O(N) 预分组：按 folderID 建索引，避免对每个文件夹线性扫描全部记录。
        // 收藏/下载集合各自只读对应记录，避免跨集合污染封面与计数。
        var next: [String: FolderDisplayInfo] = [:]
        var warmupTargets: [(local: URL?, remote: URL?)] = []

        if selectedSubTab == .favorites {
            var favoriteByFolder: [String: [WallpaperFavoriteRecord]] = [:]
            for r in WallpaperLibraryService.shared.favoriteRecords where r.isActive {
                guard let fid = WallpaperLibraryService.normalizedFolderID(r.folderID) else { continue }
                favoriteByFolder[fid, default: []].append(r)
            }
            for folder in folders {
                let wallpapers = favoriteByFolder[folder.id, default: []].map(\.wallpaper)
                let preview = Self.wallpaperFolderPreviewURLs(from: wallpapers, localPathByID: [:])
                next[folder.id] = FolderDisplayInfo(
                    previewURLs: preview.urls,
                    itemCount: wallpapers.count
                )
                warmupTargets.append(contentsOf: preview.warmup)
            }
        } else {
            var downloadedByFolder: [String: [WallpaperDownloadRecord]] = [:]
            for r in WallpaperLibraryService.shared.downloadRecords where r.isActive {
                guard let fid = WallpaperLibraryService.normalizedFolderID(r.folderID) else { continue }
                downloadedByFolder[fid, default: []].append(r)
            }
            for folder in folders {
                let records = downloadedByFolder[folder.id, default: []]
                let wallpapers = records.map(\.wallpaper)
                var localPathByID: [String: URL] = [:]
                for r in records {
                    localPathByID[r.wallpaper.id] = r.localFileURL
                }
                let preview = Self.wallpaperFolderPreviewURLs(from: wallpapers, localPathByID: localPathByID)
                next[folder.id] = FolderDisplayInfo(
                    previewURLs: preview.urls,
                    itemCount: wallpapers.count
                )
                warmupTargets.append(contentsOf: preview.warmup)
            }
        }
        // 变化才写状态 + 递增 token：updateWallpaperItems 高频触发，
        // 无差别赋值 + 重配会让文件夹叠图反复 setImage（闪动来源）
        if next != wallpaperFolderDisplay {
            wallpaperFolderDisplay = next
            gridReloadToken &+= 1
        }
        scheduleWallpaperFolderPreviewWarmup(targets: warmupTargets)
    }

    /// 壁纸夹叠图：最多 4 张，优先本机 SSD 列表小图 / 本地 GIF，再远程 thumb（避免夹外永远糊远程图）。
    private static func wallpaperFolderPreviewURLs(
        from wallpapers: [Wallpaper],
        localPathByID: [String: URL]
    ) -> (urls: [URL], warmup: [(local: URL?, remote: URL?)]) {
        var urls: [URL] = []
        var warmup: [(local: URL?, remote: URL?)] = []
        urls.reserveCapacity(4)
        for wallpaper in wallpapers.prefix(4) {
            let local = localPathByID[wallpaper.id]
                ?? WallpaperLibraryService.shared.localFileURLIfAvailable(for: wallpaper)
            let remote = wallpaper.thumbURL ?? wallpaper.smallThumbURL
            if let local, local.isFileURL {
                if LocalImageThumbnailCache.isGIFFile(local) {
                    urls.append(local)
                    continue
                }
                if LocalImageThumbnailCache.isRasterImageFile(local),
                   let cached = LocalImageThumbnailCache.shared.cachedThumbnailURLIfExists(forLocalFile: local) {
                    urls.append(cached)
                    continue
                }
                // 无 SSD 小图：先远程占位，后台预热
                if let remote {
                    urls.append(remote)
                } else {
                    urls.append(local)
                }
                warmup.append((local, remote))
            } else if let remote {
                urls.append(remote)
            }
        }
        return (urls, warmup)
    }

    private func scheduleWallpaperFolderPreviewWarmup(targets: [(local: URL?, remote: URL?)]) {
        let needWarmup = targets.compactMap(\.local).filter { local in
            LocalImageThumbnailCache.isRasterImageFile(local)
                && LocalImageThumbnailCache.shared.cachedThumbnailURLIfExists(forLocalFile: local) == nil
        }
        guard !needWarmup.isEmpty else { return }

        wallpaperFolderPreviewWarmupTask?.cancel()
        wallpaperFolderPreviewWarmupTask = Task { @MainActor in
            var any = false
            let batch = Array(needWarmup.prefix(64))
            for (index, url) in batch.enumerated() {
                guard !Task.isCancelled else { return }
                if await LocalImageThumbnailCache.shared.ensureThumbnail(forLocalFile: url) != nil {
                    any = true
                }
                if any, ((index + 1) % 4 == 0 || index == batch.count - 1) {
                    any = false
                    refreshWallpaperFolderDisplayWithoutWarmup()
                }
            }
        }
    }

    /// 预热完成后刷新，避免递归再 schedule 同一批任务。
    private func refreshWallpaperFolderDisplayWithoutWarmup() {
        let folders = currentWallpaperFolders
        guard !folders.isEmpty else {
            wallpaperFolderDisplay = [:]
            return
        }
        var next: [String: FolderDisplayInfo] = [:]
        if selectedSubTab == .favorites {
            var favoriteByFolder: [String: [WallpaperFavoriteRecord]] = [:]
            for r in WallpaperLibraryService.shared.favoriteRecords where r.isActive {
                guard let fid = WallpaperLibraryService.normalizedFolderID(r.folderID) else { continue }
                favoriteByFolder[fid, default: []].append(r)
            }
            for folder in folders {
                let wallpapers = favoriteByFolder[folder.id, default: []].map(\.wallpaper)
                let preview = Self.wallpaperFolderPreviewURLs(from: wallpapers, localPathByID: [:])
                next[folder.id] = FolderDisplayInfo(previewURLs: preview.urls, itemCount: wallpapers.count)
            }
        } else {
            var downloadedByFolder: [String: [WallpaperDownloadRecord]] = [:]
            for r in WallpaperLibraryService.shared.downloadRecords where r.isActive {
                guard let fid = WallpaperLibraryService.normalizedFolderID(r.folderID) else { continue }
                downloadedByFolder[fid, default: []].append(r)
            }
            for folder in folders {
                let records = downloadedByFolder[folder.id, default: []]
                let wallpapers = records.map(\.wallpaper)
                var localPathByID: [String: URL] = [:]
                for r in records {
                    localPathByID[r.wallpaper.id] = r.localFileURL
                }
                let preview = Self.wallpaperFolderPreviewURLs(from: wallpapers, localPathByID: localPathByID)
                next[folder.id] = FolderDisplayInfo(previewURLs: preview.urls, itemCount: wallpapers.count)
            }
        }
        // 变化才写状态：updateWallpaperItems 高频触发，无差别赋值 + 递增 token
        // 会让可见 cell 反复 reconfigure（文件夹叠图重复 setImage → 闪动）
        if next != wallpaperFolderDisplay {
            wallpaperFolderDisplay = next
            gridReloadToken &+= 1
        }
    }

    private func refreshMediaFolderDisplay() {
        let folders = currentMediaFolders
        guard !folders.isEmpty else {
            mediaFolderDisplay = [:]
            mediaFolderPreviewItemIDs = []
            return
        }

        // ⚡ O(N) 预分组；收藏/下载各自只读对应记录
        var next: [String: FolderDisplayInfo] = [:]
        var warmupItems: [(item: MediaItem, local: URL?)] = []
        var previewIDs = Set<String>()

        if selectedSubTab == .favorites {
            var favoriteByFolder: [String: [MediaFavoriteRecord]] = [:]
            for r in MediaLibraryService.shared.favoriteRecords where r.isActive {
                guard let fid = MediaLibraryService.normalizedFolderID(r.folderID) else { continue }
                favoriteByFolder[fid, default: []].append(r)
            }
            for folder in folders {
                let items = favoriteByFolder[folder.id, default: []].map(\.item)
                // 收藏也可能已下载：尽量解析本地路径，夹外才能用抽帧
                let previewURLs: [URL] = items.prefix(4).map { item in
                    previewIDs.insert(item.id)
                    let local = MediaLibraryService.shared.localFileURLIfAvailable(for: item)
                    if let local { warmupItems.append((item, local)) }
                    return item.libraryFolderThumbnailURL(localFileURL: local)
                }
                next[folder.id] = FolderDisplayInfo(
                    previewURLs: previewURLs,
                    itemCount: items.count
                )
            }
        } else {
            var downloadedByFolder: [String: [MediaDownloadRecord]] = [:]
            for r in MediaLibraryService.shared.downloadRecords where r.isActive {
                guard let fid = MediaLibraryService.normalizedFolderID(r.folderID) else { continue }
                downloadedByFolder[fid, default: []].append(r)
            }
            for folder in folders {
                let records = downloadedByFolder[folder.id, default: []]
                var items: [MediaItem] = []
                var localPaths: [String: URL] = [:]
                var seen = Set<String>()
                for r in records {
                    guard seen.insert(r.item.id).inserted else { continue }
                    items.append(r.item)
                    localPaths[r.item.id] = URL(fileURLWithPath: r.localFilePath)
                }
                let previewURLs = items.prefix(4).map { item -> URL in
                    previewIDs.insert(item.id)
                    let local = localPaths[item.id]
                    warmupItems.append((item, local))
                    return item.libraryFolderThumbnailURL(localFileURL: local)
                }
                next[folder.id] = FolderDisplayInfo(
                    previewURLs: previewURLs,
                    itemCount: items.count
                )
            }
        }
        mediaFolderPreviewItemIDs = previewIDs
        // 变化才写状态 + 递增 token（同 refreshWallpaperFolderDisplay，防无差别重配闪动）
        if next != mediaFolderDisplay {
            mediaFolderDisplay = next
            gridReloadToken &+= 1
        }
        scheduleMediaFolderPreviewWarmup(targets: warmupItems)
    }

    /// 夹外叠图：后台为前若干项生成/解析高清列表封面，分批刷新 display，无需等全部完成。
    private func scheduleMediaFolderPreviewWarmup(targets: [(item: MediaItem, local: URL?)]) {
        guard !targets.isEmpty else { return }
        var seen = Set<String>()
        let unique = Array(targets.filter { seen.insert($0.item.id).inserted }.prefix(64))

        mediaFolderPreviewWarmupTask?.cancel()
        mediaFolderPreviewWarmupTask = Task { @MainActor in
            var any = false
            for (index, entry) in unique.enumerated() {
                guard !Task.isCancelled else { return }
                if await entry.item.ensureFolderPreviewCache(localFileURL: entry.local) {
                    any = true
                }
                if any, ((index + 1) % 4 == 0 || index == unique.count - 1) {
                    any = false
                    refreshMediaFolderDisplayWithoutWarmup()
                }
            }
        }
    }

    private func refreshMediaFolderDisplayWithoutWarmup() {
        let folders = currentMediaFolders
        guard !folders.isEmpty else {
            mediaFolderDisplay = [:]
            mediaFolderPreviewItemIDs = []
            return
        }
        var next: [String: FolderDisplayInfo] = [:]
        var previewIDs = Set<String>()
        if selectedSubTab == .favorites {
            var favoriteByFolder: [String: [MediaFavoriteRecord]] = [:]
            for r in MediaLibraryService.shared.favoriteRecords where r.isActive {
                guard let fid = MediaLibraryService.normalizedFolderID(r.folderID) else { continue }
                favoriteByFolder[fid, default: []].append(r)
            }
            for folder in folders {
                let items = favoriteByFolder[folder.id, default: []].map(\.item)
                let previewURLs = items.prefix(4).map { item -> URL in
                    previewIDs.insert(item.id)
                    return item.libraryFolderThumbnailURL(
                        localFileURL: MediaLibraryService.shared.localFileURLIfAvailable(for: item)
                    )
                }
                next[folder.id] = FolderDisplayInfo(previewURLs: previewURLs, itemCount: items.count)
            }
        } else {
            var downloadedByFolder: [String: [MediaDownloadRecord]] = [:]
            for r in MediaLibraryService.shared.downloadRecords where r.isActive {
                guard let fid = MediaLibraryService.normalizedFolderID(r.folderID) else { continue }
                downloadedByFolder[fid, default: []].append(r)
            }
            for folder in folders {
                let records = downloadedByFolder[folder.id, default: []]
                var items: [MediaItem] = []
                var localPaths: [String: URL] = [:]
                var seen = Set<String>()
                for r in records {
                    guard seen.insert(r.item.id).inserted else { continue }
                    items.append(r.item)
                    localPaths[r.item.id] = URL(fileURLWithPath: r.localFilePath)
                }
                let previewURLs = items.prefix(4).map { item -> URL in
                    previewIDs.insert(item.id)
                    return item.libraryFolderThumbnailURL(localFileURL: localPaths[item.id])
                }
                next[folder.id] = FolderDisplayInfo(previewURLs: previewURLs, itemCount: items.count)
            }
        }
        mediaFolderPreviewItemIDs = previewIDs
        if next != mediaFolderDisplay {
            mediaFolderDisplay = next
            gridReloadToken &+= 1
        }
    }

    // MARK: - Anime Section
    private func animeSection(config: AnimeGridConfig) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if selectedSubTab == .downloads {
                animeDownloadsSection(config: config)
            } else if currentAnimeItems.isEmpty {
                libraryEmptySurface(
                    title: hasActiveLibrarySearch ? t("error.empty.title") : t("no.anime.favorites"),
                    subtitle: hasActiveLibrarySearch ? t("error.empty.message") : t("no.anime.favorites.hint"),
                    icon: hasActiveLibrarySearch ? "magnifyingglass" : "heart.slash",
                    accent: LiquidGlassColors.tertiaryBlue
                )
            } else {
                animeGridContainer(config: config)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }

    /// 动漫下载缓存列表（按番剧聚合：一行一部番 + 已缓存集数）
    private func animeDownloadsSection(config: AnimeGridConfig) -> some View {
        let items = currentAnimeDownloadItems

        return Group {
            if items.isEmpty {
                libraryEmptySurface(
                    title: hasActiveLibrarySearch ? t("error.empty.title") : t("no.anime.downloads"),
                    subtitle: hasActiveLibrarySearch ? t("error.empty.message") : t("no.anime.downloads.hint"),
                    icon: hasActiveLibrarySearch ? "magnifyingglass" : "arrow.down.circle",
                    accent: LiquidGlassColors.accentCyan
                )
            } else {
                animeDownloadGridContainer(items: items, config: config)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }

    private func animeDownloadGridContainer(items: [AnimeDownloadGroupItem], config: AnimeGridConfig) -> some View {
        let editing = isEditing
        let selection = selectedItems

        return ExploreGridContainer(
            itemCount: { items.count },
            aspectRatio: { _ in
                LibraryGridCellMetrics.animeAspectRatio(columnWidth: config.cardWidth)
            },
            configureCell: { cell, idx in
                guard let animeCell = cell as? LibraryAnimeGridCell, idx < items.count else { return }
                animeCell.configure(
                    with: LibraryAnimeCellModel(
                        anime: items[idx].searchResult,
                        isEditing: editing,
                        isSelected: selection.contains(items[idx].id),
                        accent: LibraryGridAccent.violet,
                        badgeText: String(format: t("episodes.count"), items[idx].downloadedCount)
                    ),
                    isFavorite: false
                )
            },
            cellClass: LibraryAnimeGridCell.self,
            gridSpacing: config.spacing,
            onSelect: { idx in
                guard idx < items.count else { return }
                if isEditing { toggleSelection(items[idx].id) }
                else { handleAnimeTap(items[idx].searchResult) }
            },
            onSelectionSource: { idx, source in
                guard !editing, !isEditing, isVisible, selectedContentType == .anime,
                      selectedSubTab == .downloads, items.indices.contains(idx),
                      let source, source.itemID == items[idx].searchResult.id else {
                    onPrepareCardTransition?(nil)
                    return
                }
                onPrepareCardTransition?(source)
            },
            selectionItemIdentifier: { idx in
                items.indices.contains(idx) ? items[idx].searchResult.id : ""
            },
            onVisibleItemsChange: { _ in },
            onScrollOffsetChange: { offset in
                handleLibraryScroll(offset)
            },
            onReachBottom: {},
            restoreScrollToken: libraryScrollRestoreToken,
            restoreScrollOffset: savedLibraryScrollOffset,
            reloadToken: gridReloadToken,
            layoutRefreshToken: gridLayoutRefreshToken,
            allowsScrolling: true,
            isVisible: isVisible,
            layoutWidth: config.contentWidth,
            gridColumnCount: config.columnCount,
            hoverExpansionAllowance: 0,
            contentInsets: NSEdgeInsets(top: 0, left: 0, bottom: 80, right: 0),
            pasteboardWriterForItem: nil,
            onValidateReorderDrop: nil,
            onPerformReorderDrop: nil,
            library: libraryPresentation(LibraryGridIndex(items.map(\.id)))
        )
    }

    /// 动漫网格（NSCollectionView cell 复用，编辑多选 + 观看进度）
    private func animeGridContainer(config: AnimeGridConfig) -> some View {
        let items = currentAnimeItems
        let editing = isEditing
        let selection = selectedItems
        let accent = LibraryGridAccent.violet

        return ExploreGridContainer(
            itemCount: { items.count },
            aspectRatio: { _ in
                LibraryGridCellMetrics.animeAspectRatio(columnWidth: config.cardWidth)
            },
            configureCell: { cell, idx in
                guard let animeCell = cell as? LibraryAnimeGridCell, idx < items.count else { return }
                animeCell.configure(
                    with: LibraryAnimeCellModel(
                        anime: items[idx],
                        isEditing: editing,
                        isSelected: selection.contains(items[idx].id),
                        accent: accent
                    ),
                    isFavorite: false
                )
            },
            cellClass: LibraryAnimeGridCell.self,
            gridSpacing: config.spacing,
            onSelect: { idx in
                guard idx < items.count else { return }
                handleAnimeTap(items[idx])
            },
            onSelectionSource: { idx, source in
                guard !editing, !isEditing, isVisible, selectedContentType == .anime,
                      selectedSubTab == .favorites, items.indices.contains(idx),
                      let source, source.itemID == items[idx].id else {
                    onPrepareCardTransition?(nil)
                    return
                }
                onPrepareCardTransition?(source)
            },
            selectionItemIdentifier: { idx in
                items.indices.contains(idx) ? items[idx].id : ""
            },
            onVisibleItemsChange: { indexPaths in
                guard let maxIdx = indexPaths.map(\.item).max(), maxIdx < items.count else { return }
                libraryScrollRuntimeState.lastAnimeItemID = items[maxIdx].id
                preloadNearbyAnime(around: items[maxIdx])
            },
            onScrollOffsetChange: { offset in
                handleLibraryScroll(offset)
            },
            onReachBottom: {},
            restoreScrollToken: libraryScrollRestoreToken,
            restoreScrollOffset: savedLibraryScrollOffset,
            reloadToken: gridReloadToken,
            layoutRefreshToken: gridLayoutRefreshToken,
            allowsScrolling: true,
            isVisible: isVisible,
            layoutWidth: config.contentWidth,
            gridColumnCount: config.columnCount,
            hoverExpansionAllowance: 0,
            contentInsets: NSEdgeInsets(top: 0, left: 0, bottom: 80, right: 0),
            pasteboardWriterForItem: { idx in
                guard idx < items.count else { return nil }
                return NSString(string: dragPayload(for: items[idx].id))
            },
            // 动漫收藏的顺序不经过 gridOrderStore（currentAnimeItems 不套用排序），
            // 落点只会写进媒体作用域、界面毫无变化。不接排序落点，避免「看着能放、放了没反应」。
            onValidateReorderDrop: nil,
            onPerformReorderDrop: nil,
            library: libraryPresentation(LibraryGridIndex(items.map(\.id)))
        )
    }

    private var currentAnimeItems: [AnimeSearchResult] {
        // 动漫目前只有收藏
        guard hasActiveLibrarySearch else { return animeFavorites }
        let query = trimmedLibrarySearchQuery
        return animeFavorites.filter { matchesLibrarySearch(for: $0, query: query) }
    }

    /// 下载 tab：按番剧聚合的缓存组
    private var currentAnimeDownloadItems: [AnimeDownloadGroupItem] {
        let groups = animeDownloadGroups ?? animeDownloadStore.animeGroups
        guard hasActiveLibrarySearch else { return groups }
        let query = trimmedLibrarySearchQuery
        return groups.filter { matchesLibrarySearch(for: $0.searchResult, query: query) }
    }

    // MARK: - Section Header
    // MARK: - 同步订阅 - Profile ID 输入 Sheet

    @State private var syncProfileInput: String = ""

    private var syncProfileSheet: some View {
        let darkColors = ThemeColors(isDarkMode: true)
        return VStack(spacing: 20) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 32))
                .foregroundStyle(Color.accentColor)

            Text(t("同步 Steam 订阅"))
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(darkColors.textPrimary)

            Text(t("请输入你的 Steam 社区档案 ID（64位数字ID 或 自定义URL）\n例如：76561198113134000 或 customurl"))
                .font(.system(size: 13))
                .foregroundStyle(darkColors.textSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(4)

            TextField("Steam Profile ID", text: $syncProfileInput)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 14))
                .padding(.horizontal, 20)
                .onAppear {
                    syncProfileInput = workshopSourceManager.steamProfileID
                }

            HStack(spacing: 12) {
                Button(t("cancel")) {
                    showSyncProfileSheet = false
                }
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(darkColors.textSecondary)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(darkColors.borderDefault, lineWidth: 1)
                )

                Button(t("保存并继续")) {
                    let trimmed = syncProfileInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    workshopSourceManager.steamProfileID = trimmed
                    showSyncProfileSheet = false
                    Task { await fetchSubscriptionList() }
                }
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.5))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.accentColor.opacity(0.3), lineWidth: 1)
                )
                .disabled(syncProfileInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(30)
        .frame(width: 400)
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
    }

    // MARK: - 同步订阅 - 选择列表 Sheet

    private var syncSelectionSheet: some View {
        let darkColors = ThemeColors(isDarkMode: true)
        return VStack(spacing: 0) {
            // 标题区
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(t("选择要同步的订阅"))
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(darkColors.textPrimary)
                    Text(String(format: t("subscriptions.pending"), syncSubscribedItems.count))
                        .font(.system(size: 12))
                        .foregroundStyle(darkColors.textSecondary)
                }
                Spacer()
                Button(t("select.all")) {
                    let allIDs = Set(syncSubscribedItems.map(\.id))
                    if syncSelectedIDs == allIDs {
                        syncSelectedIDs = []
                    } else {
                        syncSelectedIDs = allIDs
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .buttonStyle(.plain)
                .pointingHandCursor()
            }
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 12)

            Divider()
                .background(darkColors.borderDefault)

            if syncIsLoadingList {
                Spacer()
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(t("正在获取订阅列表..."))
                        .font(.system(size: 13))
                        .foregroundStyle(darkColors.textSecondary)
                }
                Spacer()
            } else if syncSubscribedItems.isEmpty {
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 32))
                        .foregroundStyle(.green.opacity(0.7))
                    Text(t("所有订阅已同步完成"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(darkColors.textPrimary.opacity(0.84))
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(syncSubscribedItems) { item in
                            syncSelectionRow(item: item)
                            Divider()
                                .background(darkColors.borderDefault)
                                .padding(.leading, 60)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Divider()
                .background(darkColors.borderDefault)

            // 底部确认区
            HStack {
                Text(String(format: t("selected.count"), syncSelectedIDs.count))
                    .font(.system(size: 12))
                    .foregroundStyle(darkColors.textSecondary)

                Spacer()

                Button(t("cancel")) {
                    showSyncSelectionSheet = false
                    syncSubscribedItems = []
                    syncSelectedIDs = []
                }
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(darkColors.textSecondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(darkColors.borderDefault, lineWidth: 1)
                )

                Button {
                    let selectedItems = syncSubscribedItems.filter { syncSelectedIDs.contains($0.id) }
                    showSyncSelectionSheet = false
                    syncSubscribedItems = []
                    syncSelectedIDs = []
                    Task { await downloadSelectedSubscriptions(selectedItems) }
                } label: {
                    HStack(spacing: 6) {
                        if isSyncingSubscriptions {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.7)
                        }
                        Text(String(format: t("downloads.confirmCount"), syncSelectedIDs.count))
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(syncSelectedIDs.isEmpty ? darkColors.textSecondary : .white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(syncSelectedIDs.isEmpty
                                  ? Color.white.opacity(0.05)
                                  : Color.accentColor.opacity(0.5))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(syncSelectedIDs.isEmpty
                                    ? Color.white.opacity(0.05)
                                    : Color.accentColor.opacity(0.3), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .disabled(syncSelectedIDs.isEmpty || isSyncingSubscriptions)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .frame(width: 520, height: 480)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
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
    }

    private func syncSelectionRow(item: WorkshopWallpaper) -> some View {
        let darkColors = ThemeColors(isDarkMode: true)
        return Button {
            if syncSelectedIDs.contains(item.id) {
                syncSelectedIDs.remove(item.id)
            } else {
                syncSelectedIDs.insert(item.id)
            }
        } label: {
            HStack(spacing: 12) {
                // 复选框
                Image(systemName: syncSelectedIDs.contains(item.id) ? "checkmark.square.fill" : "square")
                    .font(.system(size: 18))
                    .foregroundStyle(syncSelectedIDs.contains(item.id)
                                     ? Color.accentColor
                                     : Color.white.opacity(0.3))

                // 预览图（使用 Kingfisher 缓存，避免滚动时重复加载）
                KFImage(item.previewURL)
                    .fade(duration: 0.2)
                    .placeholder { _ in
                        Color.gray.opacity(0.2)
                    }
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 48, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(darkColors.borderDefault, lineWidth: 1)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(darkColors.textPrimary.opacity(0.92))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(item.type.rawValue.capitalized)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.accentColor.opacity(0.7))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.15))
                            .cornerRadius(3)
                        if let subs = item.subscriptions {
                            Text(String(format: t("subscriptions.formatted"), formatStat(subs)))
                                .font(.system(size: 10))
                                .foregroundStyle(darkColors.textTertiary)
                        }
                    }
                }

                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .background(Color.white.opacity(syncSelectedIDs.contains(item.id) ? 0.04 : 0))
    }

    private func formatStat(_ count: Int) -> String {
        if count >= 10000 {
            return String(format: "%.1fw", Double(count) / 10000)
        } else if count >= 1000 {
            return String(format: "%.1fk", Double(count) / 1000)
        }
        return "\(count)"
    }

    // MARK: - 添加到文件夹弹窗

    private var addToFolderSheetContent: some View {
        AddToFolderSheetView(
            contentType: selectedContentType,
            subTab: selectedSubTab,
            availableWallpapers: availableWallpapersForFolder,
            availableMedia: availableMediaForFolder,
            onAdd: { selectedIDs in
                addSelectedItemsToFolder(ids: selectedIDs)
            },
            onDismiss: {
                showAddToFolderSheet = false
            }
        )
    }

    private func addSelectedItemsToFolder(ids: [String]) {
        switch selectedContentType {
        case .wallpaper:
            // 只允许在已进入某个文件夹时添加；根目录没有目标 folderID
            if let folderID = currentWallpaperFolderID {
                moveWallpapersToFolder(ids: ids, folderID: folderID, fromRoot: true)
            }
        case .video:
            if let folderID = currentMediaFolderID {
                moveMediasToFolder(ids: ids, folderID: folderID, fromRoot: true)
            }
        case .anime:
            break
        }
        showAddToFolderSheet = false
    }

    private var librarySearchControl: some View {
        HStack(spacing: 9) {
            Button { isLibrarySearchFocused = true } label: {
                Image(systemName: "magnifyingglass")
            }
            .accessibilityLabel(t("library.search"))
            TextField(t("library.search"), text: $librarySearchQuery)
                .textFieldStyle(.plain)
                .focused($isLibrarySearchFocused)
                .onSubmit { isLibrarySearchFocused = false }
                .onExitCommand {
                    if librarySearchQuery.isEmpty { isLibrarySearchFocused = false }
                    else { librarySearchQuery = "" }
                }
            if librarySearchQuery.isEmpty {
                Text("⌘F").font(.callout).foregroundStyle(.secondary)
            } else {
                Button { librarySearchQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .accessibilityLabel(t("clear"))
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 14))
        .foregroundStyle(themeColors.textPrimary.opacity(0.88))
        .padding(.horizontal, 13)
        .frame(minWidth: 160, idealWidth: 260, maxWidth: 320, minHeight: 36)
        .background(
            reduceTransparency
                ? (isLightMode ? Color(hex: "E8EBF0") : Color(hex: "2A2C35"))
                : (isLightMode ? Color.black.opacity(0.05) : Color.white.opacity(0.055)),
            in: Capsule()
        )
        .overlay(
            Capsule().strokeBorder(
                isLibrarySearchFocused
                    ? activeLibraryTint
                    : (isLightMode ? Color.black.opacity(0.10) : Color.white.opacity(0.09)),
                lineWidth: 1
            )
        )
        .guideAnchor(.librarySearchControl)
    }

    private var creationMenu: some View {
        Menu {
            Button { showNewFolderSheet = true } label: {
                Label(t("new.folder"), systemImage: "folder.badge.plus")
            }
            if selectedSubTab == .downloads {
                Button { startImport() } label: {
                    Label(t("import"), systemImage: "square.and.arrow.down")
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(themeColors.textPrimary.opacity(0.88))
                .frame(width: 36, height: 36)
        }
        .modifier(LibraryMenuStyleCompat())
        .menuIndicator(.hidden)
        .fixedSize()
        .help(selectedSubTab == .downloads ? t("new.folder") + " · " + t("import") : t("new.folder"))
        .accessibilityLabel(t("add"))
    }

    private func libraryToolbarActions(tint: Color) -> some View {
        HStack(spacing: 12) {
            if selectedContentType == .wallpaper {
                wallpaperRatioPicker(color: tint)
                Divider().frame(height: 18)
            }
            if selectedContentType != .anime {
                if selectedSubTab == .downloads {
                    creationMenu.guideAnchor(.libraryImportButton)
                } else {
                    creationMenu
                }
            }
            // 编辑模式下：全选 + 删除 放在完成左边
            if isEditing {
                let hasSelectableItems = selectableItemCount > 0
                // 全选/取消全选
                Button {
                    toggleSelectAll()
                } label: {
                    Text(isAllSelectableItemsSelected ? t("deselect.all") : t("select.all"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(themeColors.textPrimary.opacity(0.88))
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(
                            isLightMode
                                ? Color.black.opacity(0.06)
                                : Color.white.opacity(0.085),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .disabled(!hasSelectableItems)
                .opacity(hasSelectableItems ? 1 : 0.5)

                // 删除按钮
                Button {
                    deleteSelectedItems()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "trash")
                            .font(.system(size: 12, weight: .semibold))
                        Text("\(t("delete")) (\(selectedItems.count))")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(.red.opacity(0.72), in: Capsule())
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .disabled(selectedItems.isEmpty)
                .opacity(selectedItems.isEmpty ? 0.5 : 1)
            }

            Button {
                isEditing.toggle()
                selectedItems.removeAll()
            } label: {
                Text(isEditing ? t("done") : t("library.select"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(themeColors.textPrimary.opacity(0.92))
                    .padding(.horizontal, 18).frame(height: 36)
                    .background(
                        isEditing
                            ? tint.opacity(0.29)
                            : (isLightMode ? Color.black.opacity(0.06) : Color.white.opacity(0.085)),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            isLightMode ? Color.black.opacity(0.10) : Color.white.opacity(0.09),
                            lineWidth: 0.75
                        )
                    )
            }
            .buttonStyle(.plain).pointingHandCursor()
            .guideAnchor(.libraryEditButton)
            libraryUtilityMenu(tint: tint)
        }
    }

    private var subTabDropdown: some View {
        Menu {
            Picker(t("my.media.library"), selection: $selectedSubTab) {
                ForEach(SubTab.allCases, id: \.self) { tab in Text(tab.title).tag(tab) }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            menuTitle(selectedSubTab == .downloads ? t("library.downloaded") : selectedSubTab.title)
                .foregroundStyle(themeColors.textPrimary.opacity(0.88))
        }
        .modifier(LibraryMenuStyleCompat())
        .menuIndicator(.hidden).fixedSize().pointingHandCursor()
    }

    private func menuTitle(_ title: String, icon: String? = nil) -> some View {
        HStack(spacing: 7) {
            if let icon { Image(systemName: icon).font(.system(size: 15)) }
            Text(title).font(.system(size: 14, weight: .medium))
            Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
        }.frame(height: 36).contentShape(Rectangle())
    }

    private func wallpaperRatioPicker(color: Color) -> some View {
        Menu {
            Picker(t("filters"), selection: Binding(get: { wallpaperRatioFilter }, set: { filter in
                wallpaperRatioFilter = filter
                isEditing = false
                selectedItems.removeAll()
            })) {
                ForEach(WallpaperRatioFilter.allCases, id: \.self) { filter in Text(filter.title).tag(filter) }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            menuTitle(activeRatioFilter == .all ? t("filters") : activeRatioFilter.title, icon: "slider.horizontal.3")
                .foregroundStyle(activeRatioFilter == .all ? themeColors.textPrimary.opacity(0.88) : color)
        }
        .modifier(LibraryMenuStyleCompat())
        .menuIndicator(.hidden).fixedSize().pointingHandCursor()
    }

    @ViewBuilder
    private func libraryUtilityMenu(tint: Color) -> some View {
        let hasMenuItems = selectedSubTab == .downloads
        && (selectedContentType == .wallpaper || selectedContentType == .video)

        if hasMenuItems || currentUndo != nil {
            Menu {
                if currentUndo != nil {
                    Button { undoLibraryChange() } label: {
                        Label(t("library.undo") + "  ⌘Z", systemImage: "arrow.uturn.backward")
                    }
                    if hasMenuItems { Divider() }
                }
                if selectedSubTab == .downloads {
                    switch selectedContentType {
                    case .wallpaper:
                        Button {
                            openFolderInFinder(DownloadPathManager.shared.wallpapersFolderURL)
                        } label: {
                            Label(t("open.in.finder"), systemImage: "folder")
                        }
                    case .video:
                        Button {
                            updateAllWorkshopData()
                        } label: {
                            Label(workshopUpdateMenuLabel, systemImage: "arrow.triangle.2.circlepath.circle")
                        }
                        .disabled(isUpdatingWorkshopAll || isSyncingSubscriptions || isSubscribingLocalWorkshop)

                        if isSubscribingLocalWorkshop {
                            Button {
                                localWorkshopSubscriptionTask?.cancel()
                            } label: {
                                Label(t("cancel"), systemImage: "xmark.circle")
                            }
                        } else {
                            Button {
                                subscribeLocalWorkshopResources()
                            } label: {
                                Label(localWorkshopSubscriptionMenuLabel, systemImage: "plus.rectangle.on.rectangle")
                            }
                            .disabled(isUpdatingWorkshopAll || isSyncingSubscriptions)
                        }

                        Button(action: { syncSubscriptions() }) {
                            Label(isSyncingSubscriptions ? t("syncing") : t("sync.subscriptions"), systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(isSyncingSubscriptions || isUpdatingWorkshopAll || isSubscribingLocalWorkshop)

                        Button {
                            openFolderInFinder(DownloadPathManager.shared.mediaFolderURL)
                        } label: {
                            Label(t("open.in.finder"), systemImage: "folder")
                        }
                    case .anime:
                        EmptyView()
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(themeColors.textPrimary.opacity(0.84))
                    .frame(width: 36, height: 36)
                    .liquidGlassSurface(.regular, in: Circle(), lightweight: true)
                    .overlay(
                        Circle()
                            .stroke(isLightMode ? Color.black.opacity(0.10) : Color.white.opacity(0.1), lineWidth: 0.5)
                    )
            }
            .menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(t("guide.library.more.title"))
            .guideAnchor(.libraryMoreMenuButton)
            .modifier(LibraryMenuStyleCompat())
            .pointingHandCursor()
        }
    }

    /// macOS 15 的 .borderlessButton 菜单会给 label 附加系统下拉箭头与内边距
    /// （26+ 原生 glass 渲染紧凑无此 chrome），表现为按钮右侧多出莫名其妙
    /// 的宽度。26 以下改用 .button + .plain 剥掉系统 chrome，只留自绘 label。
    private struct LibraryMenuStyleCompat: ViewModifier {
        func body(content: Content) -> some View {
            if #available(macOS 26.0, *) {
                content.menuStyle(.borderlessButton)
            } else {
                content.menuStyle(.button).buttonStyle(.plain)
            }
        }
    }

    // MARK: - 文件夹面包屑
    @ViewBuilder
    private func folderBreadcrumb(
        folderStack: [String], currentID: String?, type: LibraryFolder.FolderContentType,
        onBack: @escaping () -> Void, onRoot: @escaping () -> Void, onAdd: @escaping () -> Void
    ) -> some View {
        if let currentID {
            let path = folderStack + [currentID]
            HStack(spacing: 10) {
                Button(action: onBack) { Image(systemName: "chevron.left").frame(width: 24, height: 24) }
                    .help(t("back")).accessibilityLabel(t("back"))
                Button(action: onRoot) { Label(t("my.media.library"), systemImage: "folder").lineLimit(1) }
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 10) {
                            ForEach(path, id: \.self) { id in
                                if let folder = folderStore.folder(withID: id, contentType: type) {
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                    Button { returnToAncestor(id, type: type, stack: folderStack) } label: {
                                        Text(folder.name).lineLimit(1).truncationMode(.middle)
                                            .frame(maxWidth: 240).help(folder.name)
                                    }
                                    .fontWeight(id == currentID ? .semibold : .regular)
                                    .foregroundStyle(
                                        themeColors.textPrimary.opacity(id == currentID ? 1 : 0.68)
                                    )
                                    .allowsHitTesting(id != currentID).id(id)
                                }
                            }
                        }.frame(height: 26)
                    }
                    .scrollIndicators(.hidden).frame(height: 26)
                    .onChange(of: currentID, initial: true) { _, id in proxy.scrollTo(id, anchor: .trailing) }
                }
                Button(action: onAdd) { Label(t("add"), systemImage: "plus").fixedSize() }
            }
            .font(.system(size: 14)).foregroundStyle(themeColors.textSecondary)
            .buttonStyle(.plain).padding(.horizontal, 6)
        }
    }

    private func returnToAncestor(_ id: String, type: LibraryFolder.FolderContentType, stack: [String]) {
        guard let index = stack.firstIndex(of: id),
              libraryCardTransitionContentIsUnlocked(folderID: id, contentType: type) else { return }
        let prefix = Array(stack.prefix(through: index))
        if type == .wallpaper {
            wallpaperFolderStack = prefix
            popWallpaperFolder()
        } else {
            mediaFolderStack = prefix
            popMediaFolder()
        }
    }

    // MARK: - Loading
    /// 与真实网格同列数、同卡片比例的骨架；数据到位替换成网格时不跳版。
    private func libraryGridLoadingPlaceholder(config: LibraryGridConfig) -> some View {
        let cardHeight = config.cardWidth
            / LibraryGridCellMetrics.cardAspectRatio(columnWidth: config.cardWidth)
        return LazyVGrid(columns: config.gridItems, alignment: .leading, spacing: config.spacing) {
            ForEach(0..<(config.columnCount * 3), id: \.self) { _ in
                SkeletonCard(
                    width: config.cardWidth,
                    height: cardHeight,
                    cornerRadius: LibraryGridCellMetrics.cornerRadius
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Empty State
    private func emptyMediaSurface(title: String, subtitle: String, icon: String, accent: Color) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundStyle(accent.opacity(0.8))

            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(themeColors.textPrimary.opacity(0.88))

            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(themeColors.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 160)
        .padding(24)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isLightMode ? Color.white.opacity(0.70) : Color.white.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(themeColors.borderDefault, lineWidth: 1)
        )
    }

    // MARK: - Actions

    /// 解锁状态在点击时重查；目录重配前的旧封面不能成为仍锁定内容的转场 seed。
    private func libraryCardTransitionContentIsUnlocked(
        folderID: String?,
        contentType: LibraryFolder.FolderContentType
    ) -> Bool {
        var nextFolderID = folderID
        var visited = Set<String>()
        while let id = nextFolderID {
            guard visited.insert(id).inserted,
                  let folder = folderStore.folder(withID: id, contentType: contentType),
                  !folder.isLocked || FolderLockService.shared.isFolderUnlocked(id) else { return false }
            nextFolderID = folder.parentFolderID
        }
        return true
    }

    private func handleWallpaperTap(_ wallpaper: Wallpaper) {
        if isEditing {
            toggleSelection(wallpaper.id)
        } else {
            savedLibraryScrollOffset = libraryScrollRuntimeState.currentOffset
            wallpaperContext = wallpaperGrid.orderedItems.map(\.wallpaper)
            selectedWallpaper = wallpaper
        }
    }

    private func handleFolderTap(_ presented: LibraryFolder) {
        guard let folder = folderStore.folder(withID: presented.id, contentType: presented.contentType),
              libraryPathAccessible, folder.parentFolderID == activeFolderPath.last,
              folder.collection == (selectedSubTab == .favorites ? .favorites : .downloads) else { return }
        if isEditing {
            toggleSelection("folder_\(folder.id)")
            return
        }

        // 加密文件夹需要认证
        if folder.isLocked {
            let lockService = FolderLockService.shared
            if !lockService.isFolderUnlocked(folder.id) {
                Task { @MainActor in
                    let reason = String(format: t("folder.unlockReason"), folder.name)
                    let success = await lockService.unlockFolder(folderID: folder.id, reason: reason)
                    if success, gridSession.isActive, !isEditing, libraryPathAccessible,
                       validLibraryPath(activeFolderPath + [folder.id], type: folder.contentType),
                       (selectedContentType == .wallpaper && folder.contentType == .wallpaper ||
                        selectedContentType == .video && folder.contentType == .media) {
                        navigateToFolder(folder)
                    }
                }
                return
            }
        }

        navigateToFolder(folder)
    }

    private func navigateToFolder(_ folder: LibraryFolder) {
        guard validLibraryPath(activeFolderPath + [folder.id], type: folder.contentType) else { return }
        switch folder.contentType {
        case .wallpaper:
            navigateToWallpaperFolder(folder.id)
        case .media:
            navigateToMediaFolder(folder.id)
        }
    }

    private func handleMediaTap(_ item: MediaItem) {
        if isEditing {
            toggleSelection(item.id)
        } else {
            savedLibraryScrollOffset = libraryScrollRuntimeState.currentOffset
            mediaContext = mediaGrid.orderedItems.map(\.mediaItem)
            selectedMedia = item
        }
    }

    private func handleAnimeTap(_ anime: AnimeSearchResult) {
        if isEditing {
            toggleSelection(anime.id)
        } else {
            savedLibraryScrollOffset = libraryScrollRuntimeState.currentOffset
            selectedAnime = anime
        }
    }

    private func toggleSelection(_ id: String) {
        if selectedItems.contains(id) {
            selectedItems.remove(id)
        } else {
            selectedItems.insert(id)
        }
    }

    private func toggleSelectAll() {
        let allIDs = Set(selectAllItemIDs)
        guard !allIDs.isEmpty else { return }
        selectedItems = isAllSelectableItemsSelected ? [] : allIDs
    }

    private func syncSelectionWithVisibleItems() {
        guard isEditing else { return }
        selectedItems = selectedItems.intersection(Set(currentItemIDs))
    }

    /// 「全选」目标 ID（不包含文件夹，避免误选文件夹）
    private var selectAllItemIDs: [String] {
        switch selectedContentType {
        case .wallpaper:
            return wallpaperGrid.orderedItems.map(\.id)
        case .video:
            return mediaGrid.orderedItems.map(\.id)
        case .anime:
            return selectedSubTab == .downloads ? currentAnimeDownloadItems.map(\.id) : currentAnimeItems.map(\.id)
        }
    }

    private var currentItemIDs: [String] {
        switch selectedContentType {
        case .wallpaper:
            return wallpaperGrid.index.ids
        case .video:
            return mediaGrid.index.ids
        case .anime:
            return selectedSubTab == .downloads ? currentAnimeDownloadItems.map(\.id) : currentAnimeItems.map(\.id)
        }
    }

    private func deleteSelectedItems() {
        libraryUndo = nil
        let removedOrderIDs = selectedItems
        // 分离文件夹 ID 和普通项目 ID
        let folderIDs = selectedItems.filter { $0.hasPrefix("folder_") }
        let itemIDs = selectedItems.filter { !$0.hasPrefix("folder_") }

        // 先删除文件夹
        for folderID in folderIDs {
            let realID = String(folderID.dropFirst(7))
            switch selectedContentType {
            case .wallpaper:
                folderStore.deleteFolder(id: realID, contentType: .wallpaper)
            case .video:
                folderStore.deleteFolder(id: realID, contentType: .media)
            case .anime:
                break
            }
        }

        // 再删除普通项目
        switch selectedContentType {
        case .wallpaper:
            if selectedSubTab == .favorites {
                let favoriteIDs = Set(viewModel.favorites.map(\.id))
                let ids = itemIDs.intersection(favoriteIDs)
                if !ids.isEmpty {
                    viewModel.removeWallpaperFavorites(withIDs: ids)
                }
            } else {
                let allLocal = viewModel.allLocalWallpapers
                let ids = itemIDs.intersection(Set(allLocal.map(\.id)))
                if !ids.isEmpty {
                    deleteLocalWallpapers(allLocal.filter { ids.contains($0.id) })
                }
            }

        case .video:
            if selectedSubTab == .favorites {
                let favoriteIDs = Set(mediaViewModel.favoriteItems.map(\.id))
                let ids = itemIDs.intersection(favoriteIDs)
                if !ids.isEmpty {
                    mediaViewModel.removeFavorites(withIDs: ids)
                }
            } else {
                let allLocal = mediaViewModel.allLocalMedia
                let ids = itemIDs.intersection(Set(allLocal.map(\.id)))
                if !ids.isEmpty {
                    deleteLocalMedias(Array(allLocal.filter { ids.contains($0.id) }))
                }
            }

        case .anime:
            if selectedSubTab == .downloads {
                // 删除整部番的缓存（含文件）
                for group in currentAnimeDownloadItems where itemIDs.contains(group.id) {
                    for recordID in group.recordIDs {
                        AnimeDownloadStore.shared.removeRecord(id: recordID, deleteFile: true)
                    }
                }
                // 组数据已变：强制网格重载，否则 NSCollectionView 容器不知道要刷新
                gridReloadToken &+= 1
            } else {
                for id in itemIDs {
                    AnimeFavoriteStore.shared.removeFavorite(animeId: id)
                }
                Task {
                    await loadAnimeFavorites()
                }
            }
        }
        if selectedContentType != .anime {
            gridOrderStore.removeIDs(removedOrderIDs, from: currentGridOrderScope)
        }
        selectedItems.removeAll()
        isEditing = false
        rebuildCurrentLibraryLists(reason: "bulk-action")
    }

    private func deleteWallpaperItem(_ item: AnyWallpaperItem) {
        libraryUndo = nil
        if selectedSubTab == .favorites {
            viewModel.removeWallpaperFavorites(withIDs: [item.id])
        } else {
            _ = viewModel.deleteLocalWallpaper(item.wallpaper)
        }
        gridOrderStore.removeIDs([item.id], from: currentGridOrderScope)
        updateWallpaperItems()
    }

    private func deleteMediaItem(_ item: AnyMediaItem) {
        libraryUndo = nil
        if selectedSubTab == .favorites {
            mediaViewModel.removeFavorites(withIDs: [item.id])
        } else if MediaLibraryService.shared.downloadRecord(for: item.id) != nil {
            // 网格快照与 allLocalMedia 的异步缓存可能暂时不同步，下载记录才是删除依据。
            unsubscribeDeletedWorkshopItems { @MainActor in
                await mediaViewModel.removeDownloads(withIDs: [item.id])
            }
            mediaViewModel.refreshLibraryContent()
        } else if let localItem = mediaViewModel.allLocalMedia.first(where: { $0.id == item.id }) {
            deleteLocalMedias([localItem])
        } else {
            mediaViewModel.refreshLibraryContent()
            showMediaDeletionError = true
            return
        }
        gridOrderStore.removeIDs([item.id], from: currentGridOrderScope)
        updateMediaItems()
    }

    /// 本地删除不等待 Steam；取消订阅失败时保留资源删除结果并单独提示。
    private func unsubscribeDeletedWorkshopItems(
        _ operation: @escaping @MainActor () async -> [String: Error]
    ) {
        guard WorkshopSubscriptionAutomation.isEnabled() else {
            Task { @MainActor in _ = await operation() }
            return
        }
        Task { @MainActor in
            let failures = await operation()
            guard !failures.isEmpty else { return }
            syncErrorMessage = String(
                format: t("workshop.unsubscribeAfterDeleteFailed"),
                failures.values.first?.localizedDescription ?? ""
            )
            showSyncFetchErrorAlert = true
        }
    }

    /// 删除文件夹及其所有内容（包括子文件夹中的项目）
    private func deleteFolderWithContents(folderID: String, contentType: LibraryFolder.FolderContentType) {
        libraryUndo = nil
        // 收集该文件夹及所有子文件夹的 ID
        var allFolderIDs = [folderID]
        func collectSubfolders(_ parentID: String) {
            let children = folderStore.subfolders(of: parentID, contentType: contentType)
            for child in children {
                allFolderIDs.append(child.id)
                collectSubfolders(child.id)
            }
        }
        collectSubfolders(folderID)

        // 收集所有项目 ID 并删除
        var allItemIDs = Set<String>()
        if contentType == .wallpaper {
            for fid in allFolderIDs {
                let favs = WallpaperLibraryService.shared.favoriteWallpapers(inFolder: fid)
                allItemIDs.formUnion(favs.map(\.id))
                let dls = WallpaperLibraryService.shared.downloadedWallpapers(inFolder: fid)
                allItemIDs.formUnion(dls.map(\.wallpaper.id))
            }
            // 删除项目
            if selectedSubTab == .favorites {
                let favIDs = Set(viewModel.favorites.map(\.id)).intersection(allItemIDs)
                if !favIDs.isEmpty { viewModel.removeWallpaperFavorites(withIDs: favIDs) }
            } else {
                let allLocal = viewModel.allLocalWallpapers.filter { allItemIDs.contains($0.id) }
                if !allLocal.isEmpty { deleteLocalWallpapers(allLocal) }
            }
        } else {
            for fid in allFolderIDs {
                let favs = MediaLibraryService.shared.favoriteItems(inFolder: fid)
                allItemIDs.formUnion(favs.map(\.id))
                let dls = MediaLibraryService.shared.downloadedItems(inFolder: fid)
                allItemIDs.formUnion(dls.map(\.item.id))
            }
            if selectedSubTab == .favorites {
                let favIDs = Set(mediaViewModel.favoriteItems.map(\.id)).intersection(allItemIDs)
                if !favIDs.isEmpty { mediaViewModel.removeFavorites(withIDs: favIDs) }
            } else {
                let allLocal = mediaViewModel.allLocalMedia.filter { allItemIDs.contains($0.id) }
                if !allLocal.isEmpty { deleteLocalMedias(allLocal) }
            }
        }

        // 删除文件夹本身
        folderStore.deleteFolder(id: folderID, contentType: contentType)
        gridOrderStore.removeIDs(["folder_\(folderID)"], from: currentGridOrderScope)
        rebuildCurrentLibraryLists(reason: "bulk-action")
    }

    /// 将视频文件夹中的现有下载先登记到下载任务列表，再删除旧文件并重新下载。
    /// 下载落盘时始终携带原 folderID，避免重建下载记录后掉回媒体库根目录。
    private func redownloadAllMedia(in folder: LibraryFolder) {
        guard folder.contentType == .media, folder.collection == .downloads else { return }

        let records = MediaLibraryService.shared.downloadedItems(inFolder: folder.id)
        guard !records.isEmpty else { return }
        redownloadMediaRecords(records, folderID: folder.id)
    }

    /// 单个库内壁纸重新下载：保留原文件夹归属（若有），先入队再删旧文件。
    private func redownloadMediaItem(_ item: MediaItem) {
        guard canRedownloadMediaItem(item) else { return }
        guard let record = MediaLibraryService.shared.downloadRecord(for: item.id),
              record.isActive else {
            return
        }
        redownloadMediaRecords([record], folderID: record.folderID)
    }

    private func canRedownloadMediaItem(_ item: MediaItem) -> Bool {
        // 本地导入文件没有远端源，无法重新拉取。
        if item.id.hasPrefix("local_") { return false }
        if item.sourceName == t("local") { return false }
        return MediaLibraryService.shared.downloadRecord(for: item.id)?.isActive == true
    }

    /// 先持久化下载队列，再清优化状态与旧文件，最后启动传输。
    private func redownloadMediaRecords(_ records: [MediaDownloadRecord], folderID: String?) {
        Task { @MainActor in
        guard !records.isEmpty else { return }

        guard await PersistentDownloadQueueService.shared.stage(
            records.map(\.item),
            folderID: folderID
        ) else {
            mediaViewModel.errorMessage = t("无法保存下载队列，已取消删除旧文件")
            return
        }

        // 新文件需要重新建立自己的优化判断，不能继承已删除文件的 sidecar 终态。
        for videoURL in records.compactMap(\.resolvedVideoFileURL) {
            VideoOptimizationQueueService.shared.cancelSourceRestoreRequest(videoURL: videoURL)
            VideoOptimizationQueueService.shared.resetOptimizationState(videoURL: videoURL)
        }

        let itemIDs = Set(records.map(\.item.id))
        MediaLibraryService.shared.removeDownloadRecords(withIDs: itemIDs)
        updateMediaItems()

        PersistentDownloadQueueService.shared.start(using: mediaViewModel)

        }
    }

    private func matchesLibrarySearch(for folder: LibraryFolder, query: String) -> Bool {
        folder.name.localizedCaseInsensitiveContains(query)
    }

    private static func makeWallpaperSearchEntry(_ item: AnyWallpaperItem) -> LibrarySearchEntry {
        let wallpaper = item.wallpaper
        let directMatches = [
            item.localFileURL?.deletingPathExtension().lastPathComponent,
            wallpaper.id,
            wallpaper.displayTitle,
            wallpaper.customTitle,
            wallpaper.title,
            wallpaper.category,
            wallpaper.categoryDisplayName,
            wallpaper.purity,
            wallpaper.purityDisplayName,
            wallpaper.effectiveResolutionLabel,
            wallpaper.ratio,
            wallpaper.source,
            wallpaper.uploader?.username,
            wallpaper.primaryTagName
        ]
        let tags = wallpaper.tags?.flatMap { [$0.name, $0.alias] } ?? []
        return LibrarySearchEntry(
            id: item.id,
            searchableText: (directMatches + tags).compactMap { $0 }.joined(separator: "\u{1F}").localizedLowercase
        )
    }

    private static func makeMediaSearchEntry(_ item: AnyMediaItem) -> LibrarySearchEntry {
        let media = item.mediaItem
        let directMatches = [
            item.localFileURL?.deletingPathExtension().lastPathComponent,
            media.id,
            media.displayTitle,
            media.customTitle,
            media.title,
            media.collectionTitle,
            media.summary,
            media.sourceName,
            media.authorName,
            media.resolutionLabel,
            media.exactResolution,
            media.primaryTagText
        ]
        return LibrarySearchEntry(
            id: item.id,
            searchableText: (directMatches.compactMap { $0 } + media.tags).joined(separator: "\u{1F}").localizedLowercase
        )
    }

    private func matchesLibrarySearch(for item: AnyWallpaperItem, query: String) -> Bool {
        let wallpaper = item.wallpaper
        let directMatches = [
            item.localFileURL?.deletingPathExtension().lastPathComponent,
            wallpaper.id,
            wallpaper.displayTitle,
            wallpaper.customTitle,
            wallpaper.title,
            wallpaper.category,
            wallpaper.categoryDisplayName,
            wallpaper.purity,
            wallpaper.purityDisplayName,
            wallpaper.effectiveResolutionLabel,
            wallpaper.ratio,
            wallpaper.source,
            wallpaper.uploader?.username,
            wallpaper.primaryTagName
        ]
        if directMatches.contains(where: { $0?.localizedCaseInsensitiveContains(query) == true }) {
            return true
        }
        return wallpaper.tags?.contains(where: {
            $0.name.localizedCaseInsensitiveContains(query)
                || ($0.alias?.localizedCaseInsensitiveContains(query) ?? false)
        }) ?? false
    }

    private func matchesLibrarySearch(for item: AnyMediaItem, query: String) -> Bool {
        let media = item.mediaItem
        let directMatches = [
            item.localFileURL?.deletingPathExtension().lastPathComponent,
            media.id,
            media.displayTitle,
            media.customTitle,
            media.title,
            media.collectionTitle,
            media.summary,
            media.sourceName,
            media.authorName,
            media.resolutionLabel,
            media.exactResolution,
            media.primaryTagText
        ]
        if directMatches.contains(where: { $0?.localizedCaseInsensitiveContains(query) == true }) {
            return true
        }
        return media.tags.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    private func matchesLibrarySearch(for anime: AnimeSearchResult, query: String) -> Bool {
        let directMatches = [
            anime.title,
            anime.originalName,
            anime.sourceName,
            anime.latestEpisode,
            anime.summary,
            anime.rating
        ]
        if directMatches.contains(where: { $0?.localizedCaseInsensitiveContains(query) == true }) {
            return true
        }
        return anime.tags?.contains(where: { $0.name.localizedCaseInsensitiveContains(query) }) ?? false
    }

    /// 删除本地壁纸（含物理文件删除）
    private func deleteLocalWallpapers(_ items: [UnifiedLocalWallpaper]) {
        let fileManager = FileManager.default

        for item in items {
            if let record = item.downloadRecord {
                viewModel.removeWallpaperDownloads(withIDs: [record.wallpaper.id])
            }
            let filePath = item.fileURL.path
            if fileManager.fileExists(atPath: filePath) {
                do {
                    try fileManager.removeItem(atPath: filePath)
                    print("[MyLibrary] ✅ Deleted file: \(filePath)")
                } catch {
                    print("[MyLibrary] ❌ Failed to delete file \(filePath): \(error)")
                }
            }
        }

        viewModel.loadFavorites()
    }

    /// 删除本地媒体（含物理文件删除）
    private func deleteLocalMedias(_ items: [UnifiedLocalMedia]) {
        let fileManager = FileManager.default

        for item in items {
            let filePath = item.fileURL.path
            if fileManager.fileExists(atPath: filePath) {
                do {
                    try fileManager.removeItem(atPath: filePath)
                    print("[MyLibrary] ✅ Deleted media file: \(filePath)")
                } catch {
                    print("[MyLibrary] ❌ Failed to delete media file \(filePath): \(error)")
                }
            }
        }
        let recordIDs = Set(items.compactMap(\.downloadRecord?.item.id))
        if !recordIDs.isEmpty {
            unsubscribeDeletedWorkshopItems { @MainActor in
                await mediaViewModel.removeDownloads(withIDs: recordIDs)
            }
        }

        mediaViewModel.refreshLibraryContent()
    }

    // MARK: - Grid Config
    private struct LibraryGridConfig {
        let columnCount: Int
        let spacing: CGFloat
        let cardWidth: CGFloat
        let contentWidth: CGFloat
        let gridItems: [GridItem]

        init(contentWidth: CGFloat, adjustment: Int) {
            self.contentWidth = contentWidth
            self.columnCount = LibraryGridDensity.columns(width: contentWidth, adjustment: adjustment, anime: false)
            self.spacing = 9
            let totalSpacing = spacing * CGFloat(columnCount - 1)
            self.cardWidth = max(1, floor((contentWidth - totalSpacing) / CGFloat(columnCount)))
            self.gridItems = Array(repeating: GridItem(.fixed(cardWidth), spacing: spacing), count: columnCount)
        }
    }

    @ViewBuilder
    private func libraryWaterfallGrid<Item: Identifiable, Content: View>(
        entries: [Item],
        config: LibraryGridConfig,
        estimatedHeight: CGFloat,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        // ⚡ 库卡片高度是统一的（LibraryCardMetrics.thumbnailHeight = 180 + 元数据栏），
        // 不需要瀑布流。改用 LazyVGrid 替代 `HStack { LazyVStack × N }` 的多列模式
        // ——后者在 macOS 上会让所有列在每帧滚动期间反复同步对齐，是已知 hitch 来源。
        LazyVGrid(columns: config.gridItems, alignment: .leading, spacing: config.spacing) {
            ForEach(entries) { item in
                content(item)
            }
        }
    }

    /// 动漫列表专用网格配置，列数更多使封面更小
    private struct AnimeGridConfig {
        let columnCount: Int
        let spacing: CGFloat
        let cardWidth: CGFloat
        let contentWidth: CGFloat
        let gridItems: [GridItem]

        init(contentWidth: CGFloat, adjustment: Int) {
            self.spacing = 12
            self.contentWidth = contentWidth
            self.columnCount = LibraryGridDensity.columns(width: contentWidth, adjustment: adjustment, anime: true)
            let totalSpacing = spacing * CGFloat(columnCount - 1)
            self.cardWidth = max(1, floor((contentWidth - totalSpacing) / CGFloat(columnCount)))
            self.gridItems = Array(repeating: GridItem(.fixed(cardWidth), spacing: spacing), count: columnCount)
        }
    }

    // MARK: - Import & Folder
    private func openFolderInFinder(_ url: URL) {
        DownloadPathManager.shared.createDirectoryStructure()
        NSWorkspace.shared.open(url)
    }

    /// 统一导入入口：打开文件选择面板，支持图片/视频/文件夹/workshop 混合选择
    private func startImport() {
        guard DownloadPathManager.shared.createDirectoryStructure() else {
            print("[MyLibrary] Failed to create download directory structure, import aborted")
            return
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.prompt = t("import")
        panel.message = t("import.panel.message")

        guard panel.runModal() == .OK else { return }

        // 确定当前文件夹上下文：如果在某个文件夹内，导入的文件自动归入该文件夹
        let currentFolderID: String?
        switch selectedContentType {
        case .wallpaper:
            currentFolderID = currentWallpaperFolderID
        case .video:
            currentFolderID = currentMediaFolderID
        default:
            currentFolderID = nil
        }

        let urls = panel.urls
        Task {
            await ImportService.shared.importURLs(urls, folderID: currentFolderID)

            // 完成后用原生 NSAlert 展示结果
            let progress = ImportService.shared.progress
            let message: String
            if progress.failedImports > 0 {
                message = String(format: t("import.result.partial"), progress.successfulImports, progress.failedImports)
            } else if progress.skippedImports > 0 {
                message = String(format: t("import.result.partial.skipped"), progress.successfulImports, progress.skippedImports)
            } else if progress.successfulImports > 0 {
                message = String(format: t("import.result.success"), progress.successfulImports)
            } else {
                message = t("import.result.none")
            }

            await MainActor.run {
                importResultMessage = message
                importResultIsWarning = progress.failedImports > 0 || progress.skippedImports > 0
                showImportResultAlert = true
            }
        }
    }

    // MARK: - 同步 Steam 订阅

    /// 获取用户订阅列表（已过滤已下载），展示选择 Sheet
    private func fetchSubscriptionList() async {
        defer { syncIsLoadingList = false }

        let steamID = workshopSourceManager.steamProfileID.trimmingCharacters(in: .whitespacesAndNewlines)
        // Steam 服务已登录时协议层同步不依赖 steamProfileID（服务端用会话自身的 SteamId）
        guard !steamID.isEmpty || SteamServiceManager.shared.isLoggedIn else {
            showSyncSelectionSheet = false
            showSyncProfileSheet = true
            return
        }

        do {
            let allItems = try await mediaViewModel.fetchSubscribedItems(steamID: steamID)
            syncSubscribedItems = allItems
            // 默认全选
            syncSelectedIDs = Set(allItems.map(\.id))
            // showSyncSelectionSheet 已在 onDisappear 中设为 true，无需重复设置
        } catch {
            syncErrorMessage = error.localizedDescription
            // 关闭加载中的选择 Sheet，然后显示错误弹窗
            showSyncSelectionSheet = false
            showSyncFetchErrorAlert = true
        }
    }

    /// 下载用户勾选的订阅项
    private func downloadSelectedSubscriptions(_ items: [WorkshopWallpaper]) async {
        guard !items.isEmpty else { return }
        isSyncingSubscriptions = true

        let mediaItems = mediaViewModel.workshopService.convertToMediaItems(items)

        // 并发提交所有下载任务，Workshop 下载限制器会自动控制并发（最多 3 个同时下载）
        let results = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for item in mediaItems {
                group.addTask {
                    guard !Task.isCancelled else { return false }
                    do {
                        try await self.mediaViewModel.downloadWorkshopWallpaper(item)
                        return true
                    } catch {
                        AppLogger.error(.media, "sync download failed", metadata: ["id": item.id, "error": "\(error)"])
                        return false
                    }
                }
            }

            var results: [Bool] = []
            for await success in group {
                results.append(success)
            }
            return results
        }

        let successCount = results.filter { $0 }.count
        let failCount = results.filter { !$0 }.count

        isSyncingSubscriptions = false
        mediaViewModel.objectWillChange.send()

        syncResultMessage = failCount > 0
            ? String(format: t("downloads.batchResult"), successCount, failCount)
            : String(format: t("downloads.batchStarted"), successCount)
        syncResultIsWarning = failCount > 0
        showSyncResultAlert = true
    }

    /// 同步按钮入口：只走 Steam 服务协议层同步（下载同样依赖服务会话，
    /// 网页爬取/网页登录对同步与下载都无效，已移除回退）。
    /// 未登录时引导到「设置 → Steam 服务」登录。
    @State private var showSyncServiceLoginHint = false
    @State private var showImportResultAlert = false
    @State private var importResultMessage = ""
    @State private var importResultIsWarning = false
    @State private var showSyncFetchErrorAlert = false
    @State private var showSyncResultAlert = false
    @State private var syncResultMessage = ""
    @State private var syncResultIsWarning = false

    private func syncSubscriptions() {
        guard SteamServiceManager.shared.isLoggedIn else {
            showSyncServiceLoginHint = true
            return
        }
        syncIsLoadingList = true
        syncSelectedIDs = []
        showSyncSelectionSheet = true
        Task { await fetchSubscriptionList() }
    }

    // MARK: - 全部更新（Wallpaper Engine 数据）

    /// 我的库更多菜单 → 全部更新：检查全部已下载 Workshop 壁纸的远端版本，
    /// 重下有更新的项（与详情页单条「更新壁纸」共用 ViewModel 链路）。
    private func updateAllWorkshopData() {
        guard !isUpdatingWorkshopAll, !isSyncingSubscriptions else { return }
        isUpdatingWorkshopAll = true
        workshopUpdateDone = 0
        workshopUpdateTotal = 0
        Task { @MainActor in
            defer { isUpdatingWorkshopAll = false }
            do {
                let stats = try await mediaViewModel.updateAllWorkshopWallpapers(
                    onProgress: { done, total, _ in
                        workshopUpdateDone = done
                        workshopUpdateTotal = total
                    }
                )
                if stats.toUpdate == 0 {
                    workshopUpdateResultMessage = String(
                        format: t("updateAllWorkshop.result.upToDate"),
                        stats.checked
                    )
                    workshopUpdateResultIsWarning = false
                } else if stats.failed == 0 {
                    workshopUpdateResultMessage = String(
                        format: t("updateAllWorkshop.result.success"),
                        stats.checked, stats.toUpdate
                    )
                    workshopUpdateResultIsWarning = false
                } else {
                    workshopUpdateResultMessage = String(
                        format: t("updateAllWorkshop.result.partial"),
                        stats.checked, stats.updated, stats.failed
                    )
                    workshopUpdateResultIsWarning = true
                }
            } catch {
                workshopUpdateResultMessage = String(
                    format: t("updateAllWorkshop.result.checkFailed"),
                    error.localizedDescription
                )
                workshopUpdateResultIsWarning = true
            }
            showWorkshopUpdateResultAlert = true
        }
    }

    // MARK: - 批量订阅本地 Workshop 资源

    private func subscribeLocalWorkshopResources() {
        guard !isSubscribingLocalWorkshop, !isUpdatingWorkshopAll, !isSyncingSubscriptions else { return }
        guard SteamServiceManager.shared.isLoggedIn else {
            showSyncServiceLoginHint = true
            return
        }
        isSubscribingLocalWorkshop = true
        localWorkshopSubscriptionDone = 0
        localWorkshopSubscriptionTotal = 0
        localWorkshopSubscriptionTask = Task { @MainActor in
            defer {
                isSubscribingLocalWorkshop = false
                localWorkshopSubscriptionTask = nil
            }
            do {
                let stats = try await mediaViewModel.subscribeLocalWorkshopItems { done, total in
                    localWorkshopSubscriptionDone = done
                    localWorkshopSubscriptionTotal = total
                }
                localWorkshopSubscriptionIsWarning = stats.failed > 0
                if stats.total == 0 {
                    localWorkshopSubscriptionMessage = t("subscribeLocalWorkshop.empty")
                } else {
                    localWorkshopSubscriptionMessage = String(
                        format: t("subscribeLocalWorkshop.result"),
                        stats.total, stats.alreadySubscribed, stats.newlySubscribed, stats.failed
                    )
                }
            } catch is CancellationError {
                localWorkshopSubscriptionIsWarning = false
                localWorkshopSubscriptionMessage = t("subscribeLocalWorkshop.cancelled")
            } catch {
                localWorkshopSubscriptionIsWarning = true
                localWorkshopSubscriptionMessage = String(
                    format: t("subscribeLocalWorkshop.failed"), error.localizedDescription
                )
            }
            showLocalWorkshopSubscriptionResult = true
        }
    }

}

// MARK: - 快速查看（高清请求随预览关闭而取消）
private struct LibraryQuickCover: View {
    let source: CardTransitionSource
    let localURL: URL?
    let session: LibraryGridSession
    let closing: Bool
    let requestClose: () -> Void
    let didClose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.mainTopBarContentPadding) private var topBarPadding
    @State private var detail: NSImage?
    @State private var expanded = false
    @State private var origin: CGRect?
    @State private var revision = 0

    /// 背景中的 LibraryWindowAnchor 位于库中心，不使用屏幕或整个窗口的大小来猜侧栏偏移。
    private func relativeCover(returning: Bool) -> CGRect? {
        guard !reduceMotion, let host = session.hostView, let window = host.window, window === source.window,
              let anchor = returning ? source.returnAnchor(in: window) : source.anchor, anchor.isUsable else { return nil }
        let raw = host.convert(anchor.frameInWindow, from: nil)
        let rect = localURL != nil && source.image.size.height > source.image.size.width
            ? AVMakeRect(aspectRatio: source.image.size, insideRect: raw) : raw
        return CGRect(x: rect.minX - host.bounds.midX,
                      y: host.isFlipped ? rect.minY - host.bounds.midY : host.bounds.midY - rect.maxY,
                      width: rect.width, height: rect.height)
    }

    private func updatePresentation(closing: Bool) {
        revision &+= 1
        let token = revision
        if closing {
            origin = relativeCover(returning: true)
        } else if revision == 1 {
            origin = relativeCover(returning: false)
        }
        let animation: Animation = origin == nil || reduceMotion
            ? .easeOut(duration: 0.12)
            : .spring(duration: closing ? 0.18 : 0.24, bounce: 0)
        withAnimation(animation, completionCriteria: .removed) {
            expanded = !closing
        } completion: {
            if closing, revision == token, !expanded { didClose() }
        }
    }

    var body: some View {
        GeometryReader { viewport in
            let image = detail ?? source.image
            let horizontalInset: CGFloat = 56
            let topInset = max(44, topBarPadding + 12)
            let bottomInset: CGFloat = 32
            let area = CGSize(
                width: max(1, viewport.size.width - horizontalInset * 2),
                height: max(1, viewport.size.height - topInset - bottomInset)
            )
            let expandedOffsetY = (topInset - bottomInset) * 0.5
            let fit = AVMakeRect(aspectRatio: image.size, insideRect: CGRect(origin: .zero, size: area))
            // 第一帧就具备来源几何；不能等 onChange 后才从全尺寸改为小图。
            let start = revision == 0 ? relativeCover(returning: false) : origin
            let collapsed = !expanded && !reduceMotion ? start : nil
            let size = collapsed?.size ?? fit.size
            let sourceRadius = source.anchor.cornerRadius > 0
                ? source.anchor.cornerRadius
                : LibraryGridCellMetrics.cornerRadius
            let expandedRadius = min(18, max(sourceRadius, min(fit.width, fit.height) * 0.08))
            let cornerRadius = min(collapsed == nil ? expandedRadius : sourceRadius,
                                   min(size.width, size.height) * 0.5)
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            ZStack {
                Color.black.opacity(expanded ? 0.76 : 0)
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipShape(shape)
                    .overlay(
                        shape
                            .strokeBorder(Color.white.opacity(expanded ? 0.16 : 0), lineWidth: 1)
                    )
                    .shadow(
                        color: Color.black.opacity(expanded ? 0.45 : 0),
                        radius: expanded ? 28 : 0,
                        y: expanded ? 12 : 0
                    )
                    .scaleEffect(!expanded && collapsed == nil ? 0.96 : 1)
                    .offset(x: collapsed?.midX ?? 0, y: collapsed?.midY ?? expandedOffsetY)
                    .opacity(expanded || collapsed != nil ? 1 : 0)
            }
            .frame(width: viewport.size.width, height: viewport.size.height)
            .clipped()
            .contentShape(Rectangle())
            .onTapGesture(perform: requestClose)
            .overlay(alignment: .topTrailing) {
                Button(action: requestClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 32, height: 32)
                        .liquidGlassSurface(.prominent, tint: Color.black.opacity(0.28), in: Circle())
                        .environment(\.colorScheme, .dark)
                }
                .buttonStyle(.plain)
                .padding(.top, topBarPadding + 10)
                .padding(.trailing, 14)
                .accessibilityLabel(t("menubar.quick.close"))
                .opacity(expanded ? 1 : 0)
            }
            .task(id: localURL) {
                guard let localURL else { return }
                let result = await WallpaperTransitionImageLoader.load(url: localURL,
                    viewportSize: area, displayScale: displayScale, itemID: source.itemID)
                guard !Task.isCancelled, let result else { return }
                withAnimation(.easeOut(duration: 0.12)) { detail = result }
            }
        }
        .onChange(of: closing, initial: true) { _, value in updatePresentation(closing: value) }
    }
}

// MARK: - 库视图氛围背景（独立观察 ArcBackgroundSettings）
/// 从 MyLibraryContentView 下沉而来：自行观察 ArcBackgroundSettings，
/// 外观设置（点阵/噪点/颗粒度）变化时只重建本背景，不触发整个库视图 body 重算。
private struct LibraryAtmosphereBackground: View {
    let tint: ExploreAtmosphereTint
    @ObservedObject private var arcSettings = ArcBackgroundSettings.shared

    var body: some View {
        if arcSettings.compactMode {
            arcSettings.compactBackground
        } else {
            ArcAtmosphereBackground(
                tint: tint,
                referenceImage: nil,
                isLightMode: arcSettings.isLightMode,
                dotGridOpacity: arcSettings.dotGridOpacity,
                useNoise: arcSettings.useNoiseTexture,
                grainIntensity: arcSettings.grainIntensity,
                lightweight: true
            )
            .overlay(
                arcSettings.isLightMode
                    ? Color.white.opacity(0.32)
                    : Color(hex: "181B25").opacity(0.45)
            )
        }
    }
}

// MARK: - Content Type Picker
struct ContentTypePicker: View {
    @Binding var selected: ContentType

    @Namespace private var selectionNamespace
    @Environment(\.themeColors) private var colors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var hoveredType: ContentType?

    var body: some View {
        HStack(spacing: 6) {
            ForEach(ContentType.allCases, id: \.self) { type in
                Button {
                    selected = type
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: type.icon)
                            .font(.system(size: 13, weight: .semibold))

                        Text(type == .anime ? type.displayName : t(type == .wallpaper ? "library.wallpaperTab" : "library.media"))
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(labelColor(for: type))
                    .frame(minWidth: 76, minHeight: 30)
                    .padding(.horizontal, 10)
                    .background {
                        if selected == type {
                            selectedTypeGlass
                        } else if hoveredType == type {
                            Capsule(style: .continuous)
                                .fill(colors.controlFillHover)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help(type.displayName)
                .accessibilityAddTraits(selected == type ? .isSelected : [])
                .contentShape(Capsule(style: .continuous))
                .onHover { hovering in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                        hoveredType = hovering ? type : (hoveredType == type ? nil : hoveredType)
                    }
                }
            }
        }
        .padding(3)
        .background(
            reduceTransparency
                ? (colors.isDarkMode ? Color(hex: "2A2C35") : Color(hex: "E6E9EF"))
                : colors.controlFill,
            in: Capsule()
        )
        .overlay(Capsule().strokeBorder(colors.borderSubtle, lineWidth: 0.75))
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 1), value: selected)
    }

    private func labelColor(for type: ContentType) -> Color {
        if selected == type {
            return colors.isDarkMode ? .white.opacity(0.96) : Color(hex: "9D174D")
        }
        if hoveredType == type {
            return colors.textPrimary.opacity(0.9)
        }
        return colors.textSecondary
    }

    @ViewBuilder
    private var selectedTypeGlass: some View {
        Capsule(style: .continuous)
            .fill(Color(hex: "DE829A").opacity(reduceTransparency ? 0.48 : (colors.isDarkMode ? 0.26 : 0.20)))
            .overlay(
                Capsule(style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: colors.isDarkMode
                                ? [Color.white.opacity(0.19), Color.white.opacity(0.035)]
                                : [Color(hex: "DE829A").opacity(0.45), Color(hex: "DE829A").opacity(0.18)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
            )
            .shadow(color: colors.shadowColor.opacity(0.4), radius: 4, y: 2)
            .matchedGeometryEffect(id: "libraryContentTypeGlass", in: selectionNamespace)
    }
}

// MARK: - Anime Library Card

struct AnimeLibraryCard: View {
    let anime: AnimeSearchResult
    let isEditing: Bool
    let isSelected: Bool
    var cardWidth: CGFloat = LibraryCardMetrics.cardWidth
    let action: () -> Void

    @State private var isHovered = false
    @State private var progressText: String? = nil
    @State private var progressValue: Double? = nil
    @Environment(\.themeColors) private var themeColors
    @Environment(\.arcIsLightMode) private var isLightMode

    /// 竖版封面（10:14 比例）
    private var imageHeight: CGFloat {
        cardWidth * 1.4
    }

    /// 底部信息栏高度
    private let bottomBarHeight: CGFloat = 52

    private var totalCardHeight: CGFloat {
        imageHeight + bottomBarHeight
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                // 图片区域
                ZStack {
                    KFImage(URL(string: anime.coverURL ?? ""))
                        .setProcessor(DownsamplingImageProcessor(size: CGSize(width: 384, height: 384)))
                        .cacheMemoryOnly(false)
                        .fade(duration: 0.3)
                        .placeholder { _ in
                            SkeletonCard(
                                width: cardWidth,
                                height: imageHeight,
                                cornerRadius: 0
                            )
                        }
                        .resizable()
                        .scaledToFill()
                        .frame(width: cardWidth, height: imageHeight)
                        .clipped()

                    // 左上角复选框（编辑模式下显示）
                    if isEditing {
                        VStack {
                            HStack {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 22, weight: .semibold))
                                    .foregroundStyle(isSelected ? LiquidGlassColors.secondaryViolet : .white.opacity(0.8))
                                    .background(
                                        Circle()
                                            .fill(isSelected ? .white : Color.black.opacity(0.4))
                                            .frame(width: 20, height: 20)
                                    )
                                    .padding(12)

                                Spacer()
                            }
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }

                    // 右上角评分/排名（非编辑模式）
                    if !isEditing {
                        VStack {
                            HStack {
                                Spacer()
                                if let rating = anime.rating, let score = Double(rating), score > 0 {
                                    HStack(spacing: 4) {
                                        Image(systemName: "star.fill")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.yellow)
                                        Text(String(format: "%.1f", score))
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundStyle(.white.opacity(0.95))
                                    }
                                    .padding(.horizontal, 10)
                                    .frame(height: 24)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(Color.black.opacity(0.45))
                                    )
                                    .padding(12)
                                } else if let rank = anime.rank {
                                    Text("#\(rank)")
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.white.opacity(0.95))
                                        .padding(.horizontal, 10)
                                        .frame(height: 24)
                                        .background(
                                            Capsule(style: .continuous)
                                                .fill(Color.black.opacity(0.45))
                                        )
                                        .padding(12)
                                }
                            }
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    }

                    // 选中遮罩
                    if isEditing && isSelected {
                        Color.black.opacity(0.3)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(width: cardWidth, height: imageHeight)

                // 底部信息栏（半透明黑底，与 AnimeGridCell 风格一致）
                bottomInfoBar
            }
            .frame(width: cardWidth, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(isLightMode ? Color.white.opacity(0.92) : Color(hex: "1A1D24").opacity(0.6))
            )
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(
                        isLightMode
                            ? Color.black.opacity(isHovered ? 0.16 : 0.08)
                            : Color.white.opacity(isHovered ? 0.18 : 0.08),
                        lineWidth: isHovered ? 1.5 : 1
                    )
            )
        }
        .buttonStyle(.plain)
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .throttledHover(interval: 0.05) { hovering in
            if !isEditing {
                isHovered = hovering
            }
        }
        .onAppear {
            loadProgress()
        }
    }

    // MARK: - 底部信息栏

    private var bottomInfoBar: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                // 标题
                Text(anime.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(themeColors.textPrimary.opacity(0.95))
                    .lineLimit(1)

                // 进度 / 集数信息
                if let progressText {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 8, weight: .regular))
                            .foregroundStyle(themeColors.textSecondary.opacity(0.75))
                        Text(progressText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(themeColors.textSecondary)
                            .lineLimit(1)
                    }
                } else if let episode = anime.latestEpisode?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !episode.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 8, weight: .regular))
                            .foregroundStyle(themeColors.textSecondary.opacity(0.75))
                        Text(episode)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(themeColors.textSecondary)
                            .lineLimit(1)
                    }
                }

                // 进度条（有进度时显示）
                if let progressValue {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(isLightMode ? Color.black.opacity(0.12) : .white.opacity(0.15))
                                .frame(height: 3)
                            RoundedRectangle(cornerRadius: 2)
                                .fill(LiquidGlassColors.tertiaryBlue.opacity(0.8))
                                .frame(width: geo.size.width * CGFloat(min(max(progressValue, 0), 1)), height: 3)
                        }
                    }
                    .frame(height: 3)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Spacer(minLength: 0)
        }
        .frame(width: cardWidth, height: bottomBarHeight, alignment: .leading)
    }

    // MARK: - 加载进度

    private func loadProgress() {
        let summary = AnimeProgressStore.shared.animeSummaries[anime.id]
        if let summary {
            if summary.watchedEpisodes > 0 {
                progressText = summary.continueWatchingText
            } else {
                progressText = t("animeDetail.startWatching")
            }
            if summary.totalEpisodes > 0 {
                progressValue = summary.overallProgress
            } else if let lastEp = summary.lastEpisodeNumber {
                progressText = String(format: t("episode.watchedThrough"), lastEp)
            }
        }
    }
}

// MARK: - LibraryRenameTarget
private enum LibraryRenameTarget: Identifiable {
    case wallpaper(Wallpaper, localFilePath: String?)
    case media(MediaItem, localFilePath: String?)

    var id: String {
        switch self {
        case .wallpaper(let wallpaper, _): return "wallpaper:\(wallpaper.id)"
        case .media(let item, _): return "media:\(item.id)"
        }
    }

    var itemID: String {
        switch self {
        case .wallpaper(let wallpaper, _): return wallpaper.id
        case .media(let item, _): return item.id
        }
    }

    var localFilePath: String? {
        switch self {
        case .wallpaper(_, let path), .media(_, let path): return path
        }
    }

    var initialName: String {
        switch self {
        case .wallpaper(let wallpaper, _):
            if let display = wallpaper.displayTitle, !display.isEmpty {
                return display
            }
            if let tag = wallpaper.tags?.first(where: { !$0.name.isEmpty && $0.name.lowercased() != "wallpaper" })?.name {
                return tag
            }
            return wallpaper.uploader?.username ?? "Wallpaper \(wallpaper.id.uppercased())"
        case .media(let item, _):
            return item.displayTitle
        }
    }
}

// MARK: - AnyWallpaperItem (统一封装用于 ForEach)
private struct AnyWallpaperItem: Identifiable {
    let id: String
    let wallpaper: Wallpaper
    let localFileURL: URL?
    let downloadDate: Date?

    init(wallpaper: Wallpaper, localFileURL: URL? = nil) {
        self.id = wallpaper.id
        self.wallpaper = wallpaper
        self.localFileURL = localFileURL
        self.downloadDate = nil
    }

    init(unified: UnifiedLocalWallpaper) {
        self.id = unified.id
        self.wallpaper = unified.wallpaper
        self.localFileURL = unified.fileURL
        self.downloadDate = unified.downloadRecord?.downloadedAt
    }
}

// MARK: - AnyMediaItem (统一封装用于 ForEach)
private struct AnyMediaItem: Identifiable {
    let id: String
    let mediaItem: MediaItem
    let localFileURL: URL?
    let thumbnailURL: URL
    let shouldProbeAnimatedThumbnail: Bool
    let resolvedVideoFileURL: URL?
    private let unifiedLocalMedia: UnifiedLocalMedia?

    @MainActor
    init(mediaItem: MediaItem, localFileURL: URL? = nil) {
        // 列表重建不做 Workshop 递归/外置 stat；视频路径由卡片 onAppear 按需解析。
        let resolvedVideoFileURL = Self.resolveVideoFileURLLightweight(
            localFileURL: localFileURL,
            downloadRecord: nil
        )
        let thumbnailURL = mediaItem.libraryGridThumbnailURL(localFileURL: localFileURL)

        self.id = mediaItem.id
        self.mediaItem = mediaItem
        self.localFileURL = localFileURL
        self.thumbnailURL = thumbnailURL
        self.shouldProbeAnimatedThumbnail = Self.shouldProbeAnimatedThumbnail(
            url: thumbnailURL,
            mediaItem: mediaItem
        )
        self.resolvedVideoFileURL = resolvedVideoFileURL
        self.unifiedLocalMedia = nil
    }

    @MainActor
    init(unified: UnifiedLocalMedia) {
        let resolvedVideoFileURL = Self.resolveVideoFileURLLightweight(
            localFileURL: unified.fileURL,
            downloadRecord: unified.downloadRecord
        )
        let thumbnailURL = unified.mediaItem.libraryGridThumbnailURL(localFileURL: unified.fileURL)

        self.id = unified.id
        self.mediaItem = unified.mediaItem
        self.localFileURL = unified.fileURL
        self.thumbnailURL = thumbnailURL
        self.shouldProbeAnimatedThumbnail = Self.shouldProbeAnimatedThumbnail(
            url: thumbnailURL,
            mediaItem: unified.mediaItem
        )
        self.resolvedVideoFileURL = resolvedVideoFileURL
        self.unifiedLocalMedia = unified
    }

    /// 是否为竖屏；优先使用 UnifiedLocalMedia 的解析（包含烘焙产物信息），其次 MediaItem
    var isPortrait: Bool? {
        unifiedLocalMedia?.isPortrait ?? mediaItem.isPortrait
    }

    /// 轻量解析：只认 bake 记录路径与「本身就是视频文件」的扩展名，不扫目录、不 fileExists 外置卷。
    private static func resolveVideoFileURLLightweight(
        localFileURL: URL?,
        downloadRecord: MediaDownloadRecord?
    ) -> URL? {
        if let artifactPath = downloadRecord?.sceneBakeArtifact?.videoPath,
           !artifactPath.isEmpty {
            // 可用性检查延后到卡片/设壁纸路径；此处只给列表一个候选 URL
            return URL(fileURLWithPath: artifactPath)
        }
        guard let localFileURL, localFileURL.isFileURL else { return nil }
        let ext = localFileURL.pathExtension.lowercased()
        if ["mp4", "mov", "webm", "m4v", "mkv"].contains(ext) {
            return localFileURL
        }
        return nil
    }

    private static func shouldProbeAnimatedThumbnail(url: URL, mediaItem: MediaItem) -> Bool {
        // 明确动图元数据 / 路径后缀：必须探测并允许 hover 播放
        if mediaItem.isAnimatedImage == true {
            return true
        }
        if url.pathExtension.lowercased() == "gif" {
            return true
        }
        // 本地路径文件名含 preview.gif 等（query 少见，仍看 pathExtension 即可）
        if let local = mediaItem.posterURL, local.pathExtension.lowercased() == "gif" {
            return true
        }

        if url.isFileURL {
            let path = url.standardizedFileURL.path
            // 已生成的静态列表缓存绝不是可播放 GIF
            if VideoThumbnailCache.isGeneratedStaticImagePath(path) {
                return false
            }

            let ext = url.pathExtension.lowercased()
            // 静图/视频封面无需 GIF probe；尤其外置卡上 probe 会再读文件头
            if ["mp4", "mov", "webm", "m4v", "mkv", "jpg", "jpeg", "png", "webp", "heic", "heif", "avif", "bmp", "tiff", "tif"].contains(ext) {
                return false
            }
        }

        // 远程封面等：保持探测（站点可能返回 GIF 但后缀不是 .gif）
        return true
    }
}

private struct LibrarySnapshot<Item: Identifiable> where Item.ID == String {
    let page: LibraryGridPage
    let orderRevision: Int
    let folders: [LibraryFolder]
    let containsLockedFolder: Bool
    let allItemIDs: [String]
    let order: [String]
    let entries: [LibraryGridEntry<Item>]
    let index: LibraryGridIndex
    let orderedItems: [Item]

    init(items: [Item] = [], folders: [LibraryFolder] = [], allItemIDs: [String] = [], order: [String] = [],
         page: LibraryGridPage = LibraryGridPage(), orderRevision: Int = 0) {
        self.page = page
        self.orderRevision = orderRevision
        self.folders = folders
        containsLockedFolder = folders.contains(where: \.isLocked)
        self.allItemIDs = allItemIDs
        self.order = order
        var byID = [String: LibraryGridEntry<Item>]()
        byID.reserveCapacity(items.count + folders.count)
        for folder in folders { byID["folder_" + folder.id] = .folder(folder) }
        for item in items { byID[item.id] = .item(item) }
        entries = order.compactMap { byID.removeValue(forKey: $0) }
        index = LibraryGridIndex(entries.map(\.id))
        orderedItems = entries.compactMap { if case .item(let item) = $0 { return item }; return nil }
    }
}

private enum LibraryGridEntry<Item: Identifiable>: Identifiable where Item.ID == String {
    case folder(LibraryFolder)
    case item(Item)

    var id: String {
        switch self {
        case .folder(let folder):
            return "folder_\(folder.id)"
        case .item(let item):
            return item.id
        }
    }

    var isFolderEntry: Bool {
        if case .folder = self {
            return true
        }
        return false
    }
}

// MARK: - Cursor Extension
private extension View {
    func pointingHandCursor() -> some View {
        self.onHover { hovering in
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
    }
}
