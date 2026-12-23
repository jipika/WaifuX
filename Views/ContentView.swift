import SwiftUI
import AppKit
import Kingfisher
import AVFoundation

/// 主窗口使用 fullSizeContentView 并自绘顶栏，各 tab 页统一在 SwiftUI 层面忽略顶部标题栏安全区。
/// `.ignoresSafeArea(.container, edges: .top)` 自 macOS 11 起可用，macOS 14/15/26+ 保持一致，
/// 避免在 AppKit 宿主层覆写 safeAreaInsets / 激活额外 Auto Layout 约束引发振荡（#136）。
private struct EdgeToEdgeContainer<Content: View>: View {
    let content: Content

    var body: some View {
        content
            .ignoresSafeArea(.container, edges: .top)
            // 每个 Tab 由独立 NSHostingView 承载，必须在此显式挂接主题环境。
            .applyTheme()
    }
}

private struct ThemeAwareBackdropView: View {
    @Environment(\.themeColors) private var colors

    var body: some View {
        colors.background
    }
}

@MainActor
private final class MainContentNavigationState: ObservableObject {
    @Published var selectedTab: MainTab = .home {
        didSet {
            if oldValue != selectedTab {
                // #130/#132/#133 分步调试：tab 提交瞬间记录窗口/屏幕尺寸关系，
                // 冻结若由布局环引起，这里能看到 oversized=1 的前置帧。
                let frame = NSApp.mainWindow?.frame ?? .zero
                let available = (NSApp.mainWindow?.screen ?? NSScreen.main)?.visibleFrame.size ?? .zero
                AppLogger.error(.general, "[TabTrace] 1.navState \(oldValue.rawValue) -> \(selectedTab.rawValue) frame=\(Int(frame.width))x\(Int(frame.height)) screen=\(Int(available.width))x\(Int(available.height)) oversized=\(frame.width > available.width || frame.height > available.height ? 1 : 0)")
            }
        }
    }
    @Published var isHomeChromeHidden = false
    @Published var isShowingDetail = false
    @Published var selectedWallpaper: Wallpaper?
    @Published var selectedMedia: MediaItem?
    @Published var selectedAnime: AnimeSearchResult?
    @Published var librarySelectedAnime: AnimeSearchResult?
    @Published var librarySelectedWallpaper: Wallpaper?
    @Published var librarySelectedMedia: MediaItem?
    @Published var libraryWallpaperContext: [Wallpaper] = []
    @Published var libraryMediaContext: [MediaItem] = []
    /// Click-time visual context, consumed once by openDetail; never published per scroll frame.
    var pendingCardSource: CardTransitionSource?
    var pendingCardSourceTab: MainTab?

    func prepareCardSource(_ source: CardTransitionSource?, from tab: MainTab) {
        guard selectedTab == tab else { return }
        pendingCardSource = source
        pendingCardSourceTab = source == nil ? nil : tab
    }

    private var mouseMovementMonitor: Any?
    private var mouseRevealOrigin: NSPoint?
    /// 鼠标移动节流时间戳。声明为非隔离：事件线程上的闸门要在进入 `@MainActor` 之前读它。
    private nonisolated(unsafe) static var lastMouseMoveDispatch: CFAbsoluteTime = 0

    func binding<Value>(for keyPath: ReferenceWritableKeyPath<MainContentNavigationState, Value>) -> Binding<Value> {
        Binding(
            get: { self[keyPath: keyPath] },
            set: { self[keyPath: keyPath] = $0 }
        )
    }

    func resetForMemoryRelease() {
        isHomeChromeHidden = false
        isShowingDetail = false
        mouseRevealOrigin = nil
        selectedWallpaper = nil
        selectedMedia = nil
        selectedAnime = nil
        librarySelectedAnime = nil
        librarySelectedWallpaper = nil
        librarySelectedMedia = nil
        libraryWallpaperContext.removeAll()
        libraryMediaContext.removeAll()
        pendingCardSource = nil
        pendingCardSourceTab = nil
        selectedTab = .home
    }

    func startMouseMovementMonitoring() {
        guard mouseMovementMonitor == nil else { return }
        mouseMovementMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            // `.mouseMoved` 按指针刷新率触发（60–120Hz），原实现每个事件都起一个
            // `Task { @MainActor }`。这里在进入 actor 之前先做 50ms 节流：普通移动
            // 期间最多 20 次/秒，指针静止时直接不产生 Task。
            // 用非隔离的单调时间戳做闸门，不碰任何 @MainActor 状态，避免在事件线程上
            // 读隔离属性（那才是必须起 Task 的原因）。
            let now = CFAbsoluteTimeGetCurrent()
            guard now - Self.lastMouseMoveDispatch >= 0.05 else { return event }
            Self.lastMouseMoveDispatch = now

            let location = event.locationInWindow
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.isHomeChromeHidden else {
                    self.mouseRevealOrigin = nil
                    return
                }
                guard let origin = self.mouseRevealOrigin else {
                    self.mouseRevealOrigin = location
                    return
                }
                let dx = location.x - origin.x
                let dy = location.y - origin.y
                guard (dx * dx + dy * dy) >= 576 else { return }
                self.isHomeChromeHidden = false
                self.mouseRevealOrigin = nil
            }
            return event
        }
    }

    func stopMouseMovementMonitoring() {
        guard let mouseMovementMonitor else { return }
        NSEvent.removeMonitor(mouseMovementMonitor)
        self.mouseMovementMonitor = nil
    }
}

private struct MainTabContainerView: NSViewControllerRepresentable {
    @ObservedObject var navigationState: MainContentNavigationState
    @ObservedObject var wallpaperViewModel: WallpaperViewModel
    @ObservedObject var mediaViewModel: MediaExploreViewModel
    @ObservedObject var animeViewModel: AnimeViewModel

    func makeNSViewController(context: Context) -> MainTabViewController {
        let controller = MainTabViewController()
        controller.configure(
            navigationState: navigationState,
            wallpaperViewModel: wallpaperViewModel,
            mediaViewModel: mediaViewModel,
            animeViewModel: animeViewModel
        )
        return controller
    }

    func updateNSViewController(_ controller: MainTabViewController, context: Context) {
        // SwiftUI 的状态事务不应替 AppKit 决定页面转场；胶囊动画由顶栏自己负责。
        controller.select(
            tab: navigationState.selectedTab,
            animated: context.transaction.animation != nil && !context.transaction.disablesAnimations
        )
    }
}

private enum MainDetailRoute: Hashable {
    case wallpaper(Wallpaper, context: [Wallpaper]?)
    case media(MediaItem, context: [MediaItem]?)
    case anime(AnimeSearchResult)
    case manga(MangaRoutePayload)

    var transitionItemID: String? {
        switch self {
        case .wallpaper(let item, _): item.id
        case .media(let item, _): item.id
        case .anime(let item): item.id
        case .manga: nil
        }
    }
}

@MainActor
private final class MainTabViewController: NSTabViewController {
    private var isConfigured = false
    /// 实际添加的 tab 顺序（仅含启动快照启用的 tab），用于 select(tab:) 查找真实 index。
    /// 在 configure 一次性构建（快照不变），禁用的 tab 不加入，避免位置 Int 错位。
    private var addedTabs: [MainTab] = []
    /// #130/#132/#133/#136：懒挂载。每个 tab item 由普通 NSViewController 持有一枚固定
    /// 容器 NSView（始终保持 `item.view === viewController.view` 契约完整，不再劫持
    /// NSHostingController.view 或重复创建两份 ViewGraph）；真实的 LayoutLoopGuardHostingView
    /// 仅在激活时 addSubview 挂进容器、失活时 removeFromSuperview 摘下，由 pageHostingViews
    /// 强引用保留 @State 与滚动位置，切回即恢复。
    private var pageContainers: [NSView] = []
    /// 与 pageContainers 一一对应的隔离宿主视图（阻断 macOS 14/15 约束环）。
    private var pageHostingViews: [LayoutLoopGuardHostingView<EdgeToEdgeContainer<AnyView>>] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        tabStyle = .unspecified
        tabView.tabViewType = .noTabsNoBorder
        // 主页面没有位移动效，切换必须即时替换子控制器；不要让系统 crossfade
        // 与顶栏自己的胶囊弹簧共同决定旧页面何时退出可见层级。
        transitionOptions = []
    }

    func configure(
        navigationState: MainContentNavigationState,
        wallpaperViewModel: WallpaperViewModel,
        mediaViewModel: MediaExploreViewModel,
        animeViewModel: AnimeViewModel
    ) {
        guard !isConfigured else {
            select(tab: navigationState.selectedTab)
            return
        }

        // 按 MainTab.allCases 顺序（home → wallpaperExplore → animeExplore → mediaExplore → myMedia）
        // 仅添加启动快照启用的 tab。home/myMedia 永远启用；三个 Explore 受 ModuleAvailability 门控。
        for tab in MainTab.allCases where ModuleAvailability.shared.isTabEnabled(tab) {
            switch tab {
            case .home:
                addPage(title: tab.title, view: HomeTabPage(
                    navigationState: navigationState,
                    wallpaperViewModel: wallpaperViewModel,
                    mediaViewModel: mediaViewModel
                ))
            case .wallpaperExplore:
                addPage(title: tab.title, view: WallpaperExploreTabPage(
                    navigationState: navigationState,
                    wallpaperViewModel: wallpaperViewModel
                ))
            case .animeExplore:
                addPage(title: tab.title, view: AnimeExploreTabPage(
                    navigationState: navigationState,
                    animeViewModel: animeViewModel
                ))
            case .mediaExplore:
                addPage(title: tab.title, view: MediaExploreTabPage(
                    navigationState: navigationState,
                    mediaViewModel: mediaViewModel
                ))
            case .iconStudio:
                addPage(title: tab.title, view: IconStudioTabPage(
                    navigationState: navigationState
                ))
            case .myMedia:
                addPage(title: tab.title, view: MyLibraryTabPage(
                    navigationState: navigationState,
                    wallpaperViewModel: wallpaperViewModel,
                    mediaViewModel: mediaViewModel
                ))
            }
            addedTabs.append(tab)
        }

        isConfigured = true
        select(tab: navigationState.selectedTab)
    }

    func select(tab: MainTab, animated: Bool = false) {
        // 用 addedTabs 的真实位置查找，不依赖固定 controllerIndex（禁用 tab 后会错位）。
        guard let targetIndex = addedTabs.firstIndex(of: tab) else {
            // tab 被禁用（不在 addedTabs 中），回退到 home
            if let homeIndex = addedTabs.firstIndex(of: .home) {
                if selectedTabViewItemIndex != homeIndex {
                    swapTabItems(from: selectedTabViewItemIndex, to: homeIndex)
                    selectedTabViewItemIndex = homeIndex
                } else {
                    mountPageIfNeeded(at: homeIndex)
                }
            }
            return
        }
        guard selectedTabViewItemIndex != targetIndex else {
            // NSTabView 添加 item 后默认选中 index 0：select(.home) 同 index 早退
            // 会让占位视图永远没被真实宿主替换，首页黑屏；后台收回主窗口重建
            // contentView 也走这条路（15 实机：切别的 tab 再切回才显示）。
            mountPageIfNeeded(at: targetIndex)
            return
        }
        let previousIndex = selectedTabViewItemIndex
        // #130/#132/#133 分步调试：AppKit 页面替换前后各打一条，
        // 若 2a 有而 2b 没有，说明 NSTabView 替换过程本身挂死。
        AppLogger.throttled(.error, .general, key: "tabtrace.select.before.\(tab.rawValue)", interval: 2,
            "[TabTrace] 2a.select before | tab=\(tab.rawValue) from=\(previousIndex) target=\(targetIndex)")
        swapTabItems(from: previousIndex, to: targetIndex)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        NSAnimationContext.runAnimationGroup { context in
            // 不受 SwiftUI 弹簧事务影响，关闭子视图替换时的 AppKit 隐式动画。
            context.duration = 0
            context.allowsImplicitAnimation = false
            selectedTabViewItemIndex = targetIndex
        }
        CATransaction.commit()
        let visibleLabel = tabView.selectedTabViewItem?.label ?? "nil"
        AppLogger.throttled(.error, .general, key: "tabtrace.select.after.\(tab.rawValue)", interval: 2,
            "[TabTrace] 2b.select after | tab=\(tab.rawValue) visible=\(visibleLabel) selectedIndex=\(selectedTabViewItemIndex)")
        AppLogger.throttled(
            .error, .general,
            key: "navigation.tab.commit.\(tab.rawValue)", interval: 2,
            "[Navigation] tab commit | tab=\(tab.rawValue), fromIndex=\(previousIndex), targetIndex=\(targetIndex), selectedIndex=\(selectedTabViewItemIndex), visible=\(visibleLabel), animated=\(animated)"
        )
    }

    private func addPage<Content: View>(title: String, view: Content) {
        let root = EdgeToEdgeContainer(content: AnyView(view))
        // #130/#132/#136：Tab 页由 NSTabView 的 frame 单向决定尺寸，使用普通 NSViewController
        // 托管固定容器 NSView，不再先创建 NSHostingController 又强行替换其 view 与 item.view，
        // 避免 macOS 14 上 NSHostingController 内部宿主失配及每个 tab 冗余建两份 ViewGraph。
        let hostingView = LayoutLoopGuardHostingView(rootView: root)
        hostingView.sizingOptions = []
        let container = NSView()
        container.autoresizingMask = [.width, .height]
        let viewController = NSViewController()
        viewController.view = container
        let item = NSTabViewItem(viewController: viewController)
        item.label = title
        pageContainers.append(container)
        pageHostingViews.append(hostingView)
        addTabViewItem(item)
    }

    /// 选中 index 未变时兜底：容器内尚未挂载真实宿主就挂上。
    /// NSTabView 添加首项后默认选中 index 0，select(.home) 同 index 早退会走此路径。
    private func mountPageIfNeeded(at index: Int) {
        guard pageHostingViews.indices.contains(index),
              pageContainers.indices.contains(index) else { return }
        let container = pageContainers[index]
        let hostingView = pageHostingViews[index]
        guard hostingView.superview !== container else { return }
        AppLogger.throttled(.error, .general, key: "tabtrace.mount.fallback", interval: 2,
            "[TabTrace] 2c.mount fallback | index=\(index)")
        if container.bounds.isEmpty && !tabView.bounds.isEmpty {
            container.frame = tabView.bounds
        }
        hostingView.frame = container.bounds
        hostingView.autoresizingMask = [.width, .height]
        container.addSubview(hostingView)
    }

    /// 切换前把旧页宿主从容器摘下、新页宿主挂进目标容器。
    /// 必须在 selectedTabViewItemIndex 赋值前调用，保持 `item.view === viewController.view` 不变。
    private func swapTabItems(from oldIndex: Int, to newIndex: Int) {
        guard pageHostingViews.count == pageContainers.count else { return }
        if pageHostingViews.indices.contains(oldIndex), oldIndex != newIndex {
            let oldHostingView = pageHostingViews[oldIndex]
            if oldHostingView.superview != nil {
                oldHostingView.removeFromSuperview()
            }
        }
        if pageHostingViews.indices.contains(newIndex) {
            let container = pageContainers[newIndex]
            let hostingView = pageHostingViews[newIndex]
            if container.bounds.isEmpty && !tabView.bounds.isEmpty {
                container.frame = tabView.bounds
            }
            if hostingView.superview !== container {
                hostingView.frame = container.bounds
                hostingView.autoresizingMask = [.width, .height]
                container.addSubview(hostingView)
            } else if hostingView.frame != container.bounds {
                hostingView.frame = container.bounds
            }
        }
    }
}

private struct HomeTabPage: View {
    @ObservedObject var navigationState: MainContentNavigationState
    @ObservedObject var wallpaperViewModel: WallpaperViewModel
    @ObservedObject var mediaViewModel: MediaExploreViewModel

    var body: some View {
        HomeContentView(
            viewModel: wallpaperViewModel,
            mediaViewModel: mediaViewModel,
            selectedWallpaper: navigationState.binding(for: \.selectedWallpaper),
            selectedMedia: navigationState.binding(for: \.selectedMedia),
            isHomeChromeHidden: navigationState.binding(for: \.isHomeChromeHidden),
            onOpenWallpapers: { navigationState.selectedTab = .wallpaperExplore },
            onOpenMedia: { navigationState.selectedTab = .mediaExplore },
            isTabActive: navigationState.selectedTab == .home && !navigationState.isShowingDetail
        )
        .environment(\.coverGIFPlaybackHostActive, navigationState.selectedTab == .home && !navigationState.isShowingDetail)
    }
}

private struct WallpaperExploreTabPage: View {
    @ObservedObject var navigationState: MainContentNavigationState
    @ObservedObject var wallpaperViewModel: WallpaperViewModel

    var body: some View {
        WallpaperExploreContentView(
            viewModel: wallpaperViewModel,
            selectedWallpaper: navigationState.binding(for: \.selectedWallpaper),
            isVisible: navigationState.selectedTab == .wallpaperExplore && !navigationState.isShowingDetail,
            onPrepareCardTransition: { navigationState.prepareCardSource($0, from: .wallpaperExplore) }
        )
        .environment(\.coverGIFPlaybackHostActive, navigationState.selectedTab == .wallpaperExplore && !navigationState.isShowingDetail)
    }
}

private struct AnimeExploreTabPage: View {
    @ObservedObject var navigationState: MainContentNavigationState
    @ObservedObject var animeViewModel: AnimeViewModel

    var body: some View {
        AnimeExploreView(
            viewModel: animeViewModel,
            selectedAnime: navigationState.binding(for: \.selectedAnime),
            isVisible: navigationState.selectedTab == .animeExplore && !navigationState.isShowingDetail,
            onPrepareCardTransition: { navigationState.prepareCardSource($0, from: .animeExplore) }
        )
        .environment(\.coverGIFPlaybackHostActive, navigationState.selectedTab == .animeExplore && !navigationState.isShowingDetail)
    }
}

private struct MediaExploreTabPage: View {
    @ObservedObject var navigationState: MainContentNavigationState
    @ObservedObject var mediaViewModel: MediaExploreViewModel

    var body: some View {
        MediaExploreContentView(
            viewModel: mediaViewModel,
            selectedMedia: navigationState.binding(for: \.selectedMedia),
            isVisible: navigationState.selectedTab == .mediaExplore && !navigationState.isShowingDetail,
            onPrepareCardTransition: { navigationState.prepareCardSource($0, from: .mediaExplore) }
        )
        .environment(\.coverGIFPlaybackHostActive, navigationState.selectedTab == .mediaExplore && !navigationState.isShowingDetail)
    }
}

private struct IconStudioTabPage: View {
    @ObservedObject var navigationState: MainContentNavigationState
    @StateObject private var viewModel = IconStudioViewModel()

    var body: some View {
        IconStudioView(
            viewModel: viewModel,
            isVisible: navigationState.selectedTab == .iconStudio && !navigationState.isShowingDetail,
            onOpenSettings: {
                WaifuXPreferences.shared.set(true, forKey: "settings.openIconStudioOnNextAppearance")
                (NSApp.delegate as? AppDelegate)?.showSettingsWindow(nil)
                NotificationCenter.default.post(name: .openIconStudioSettings, object: nil)
            }
        )
        .onReceive(NotificationCenter.default.publisher(for: .appShouldReleaseForegroundMemory)) { _ in
            viewModel.releaseForegroundMemory()
        }
    }
}

private struct MyLibraryTabPage: View {
    @ObservedObject var navigationState: MainContentNavigationState
    // 库页不订阅完整 ViewModel：探索页 isLoading/searchQuery 等不应刷库 body。
    // 列表刷新由 MyLibraryContentView 内 libraryContentRevision onReceive 驱动。
    let wallpaperViewModel: WallpaperViewModel
    let mediaViewModel: MediaExploreViewModel

    var body: some View {
        MyLibraryContentView(
            viewModel: wallpaperViewModel,
            mediaViewModel: mediaViewModel,
            selectedWallpaper: navigationState.binding(for: \.librarySelectedWallpaper),
            selectedMedia: navigationState.binding(for: \.librarySelectedMedia),
            selectedAnime: navigationState.binding(for: \.librarySelectedAnime),
            wallpaperContext: navigationState.binding(for: \.libraryWallpaperContext),
            mediaContext: navigationState.binding(for: \.libraryMediaContext),
            isVisible: navigationState.selectedTab == .myMedia && !navigationState.isShowingDetail,
            onPrepareCardTransition: { navigationState.prepareCardSource($0, from: .myMedia) }
        )
        .environment(\.coverGIFPlaybackHostActive, navigationState.selectedTab == .myMedia && !navigationState.isShowingDetail)
    }
}

struct ContentView: View {
    // 全局 ViewModel：由 AppDelegate 持有，通过 init 参数注入；
    // 用普通 let 持有而非 @StateObject —— ContentView 本身不响应这 3 个 ViewModel 的
    // @Published 变化（body 内只命令式调用其方法，不读响应式属性），从而不会因
    // 例如下载库记录变更时 WallpaperViewModel 的多次 @Published 更新
    // 而连锁触发整个 ContentView body 及下游 tab 子视图的反复重算。
    // 子视图（5 个 TabPage）继续以 @ObservedObject 接收这些 ViewModel —— 该响应链是必要的。
    let viewModel: WallpaperViewModel
    let mediaViewModel: MediaExploreViewModel
    let animeViewModel: AnimeViewModel

    @StateObject private var navigationState = MainContentNavigationState()
    @StateObject private var guessYouLikeVM = GuessYouLikeViewModel()
    @StateObject private var cardMorph = WallpaperCardMorphCoordinator()
    @AppStorage(CardMorphPreferences.enabledKey) private var detailLiquidAnimationEnabled = CardMorphPreferences.defaultEnabled
    @State private var activeCardSourceTab: MainTab?
    @ObservedObject private var localization = LocalizationService.shared
    // 注意：WallpaperSourceManager.shared 不在此顶层观察。
    // 它有 2 个 @Published 属性（activeSource / lastSwitchMessage），若顶层 @ObservedObject 会在数据源切换时触发整个 ContentView body 重算。
    // 数据源切换提示由独立子视图（WallpaperSourceSwitchToast）各自观察，并复用同一个 SourceSwitchToast 外观。
    // 数据源已无任何自动切换逻辑（启动 ping/VPN 决策已删除），启动后可直接加载数据。
    @State private var detailPath: [MainDetailRoute] = []
    @State private var detailNavigation = PageNavigationMotion()
    /// 非动画重置也变更页面标识，以取消尚未结束的过渡，而不是再播放一次返回。
    @State private var detailPageRevision: UInt = 0
    /// 状态栏可在已有详情页上请求另一个详情；重建栈以避免 SwiftUI 复用旧 destination。
    @State private var detailNavigationStackID = UUID()
    @State private var pendingCurrentWallpaperRoute: MainDetailRoute?
    @State private var detailBackSwipeRegistration: UUID?

    init(
        wallpaperViewModel: WallpaperViewModel,
        mediaViewModel: MediaExploreViewModel,
        animeViewModel: AnimeViewModel
    ) {
        self.viewModel = wallpaperViewModel
        self.mediaViewModel = mediaViewModel
        self.animeViewModel = animeViewModel
    }

    var body: some View {
        // 性能测量：开启 PERF_TRACE 编译标记后，会在控制台打印触发本 body 的属性来源
        #if PERF_TRACE
        let _ = Self._printChanges()
        #endif
        ZStack {
            detailNavigationContent
            WallpaperCardMorphOverlay(coordinator: cardMorph)

            // 全局提示与弹窗不跟随页面位移。
            globalOverlayLayer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            AppResponsivenessMonitor.noteTabChange(navigationState.selectedTab.title)
            AppResponsivenessMonitor.noteDetailDepth(detailPath.count)
            AppResponsivenessMonitor.noteScenePhase("contentViewVisible")
            registerDetailBackSwipeHandler()
            navigationState.startMouseMovementMonitoring()
            consumePendingWallpaperDetailRequest()
        }
        .onDisappear {
            unregisterDetailBackSwipeHandler()
            navigationState.stopMouseMovementMonitoring()
            cardMorph.cancelAll()
            activeCardSourceTab = nil
            navigationState.pendingCardSource = nil
            navigationState.pendingCardSourceTab = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .appDidHideWindow)) { _ in
            cardMorph.cancelAll()
            activeCardSourceTab = nil
            navigationState.pendingCardSource = nil
            navigationState.pendingCardSourceTab = nil
        }
        .onChange(of: detailLiquidAnimationEnabled) { _, enabled in
            guard !enabled else { return }
            cardMorph.settleForAnimationPreferenceChange()
            activeCardSourceTab = nil
            navigationState.pendingCardSource = nil
            navigationState.pendingCardSourceTab = nil
        }
        .onChange(of: navigationState.selectedTab) { _, tab in
            AppResponsivenessMonitor.noteTabChange(tab.title)
            navigationState.isHomeChromeHidden = false
            cardSourceTabDidChange(to: tab)
        }
        .onChange(of: detailPath) { _, path in
            AppResponsivenessMonitor.noteDetailDepth(path.count)
            // 详情页操作指引（WaifuX GuideKit）：只有壁纸/媒体详情触发；
            // 退出详情立刻取消未决预约或收起当前详情导览，动漫/漫画不触发也不记完成。
            let isSupported: Bool
            if let top = path.last {
                switch top {
                case .wallpaper, .media:
                    isSupported = true
                case .anime, .manga:
                    isSupported = false
                }
            } else {
                isSupported = false
            }
            GuideEngine.shared.noteDetailVisibilityChanged(
                isPresented: !path.isEmpty,
                isSupportedRoute: isSupported
            )
        }
        // 必须位于详情页 NavigationStack 的外层，已有详情页显示时也要能收到替换请求。
        .onReceive(NotificationCenter.default.publisher(for: .openCurrentWallpaperDetail)) { _ in
            consumePendingWallpaperDetailRequest()
        }
        .onChange(of: navigationState.selectedWallpaper) { _, wallpaper in
            guard let wallpaper else { return }
            if wallpaper.isPixivManga {
                let route = MangaRoutePayload(
                    source: .pixiv,
                    illustId: String(wallpaper.id.dropFirst("pixiv_".count)),
                    seedTitle: wallpaper.title,
                    seedCoverURL: wallpaper.path
                )
                openDetail(.manga(route))
            } else {
                openDetail(.wallpaper(wallpaper, context: nil))
            }
        }
        .onChange(of: navigationState.selectedMedia) { _, item in
            guard let item else { return }
            openDetail(.media(item, context: nil))
        }
        .onChange(of: navigationState.selectedAnime) { _, anime in
            guard let anime else { return }
            openDetail(.anime(anime))
        }
        .onChange(of: navigationState.librarySelectedWallpaper) { _, wallpaper in
            guard let wallpaper else { return }
            if wallpaper.isPixivManga {
                let route = MangaRoutePayload(
                    source: .pixiv,
                    illustId: String(wallpaper.id.dropFirst("pixiv_".count)),
                    seedTitle: wallpaper.title,
                    seedCoverURL: wallpaper.path
                )
                openDetail(.manga(route))
            } else {
                let context = navigationState.libraryWallpaperContext.isEmpty ? nil : navigationState.libraryWallpaperContext
                openDetail(.wallpaper(wallpaper, context: context))
            }
        }
        .onChange(of: navigationState.librarySelectedMedia) { _, item in
            guard let item else { return }
            let context = navigationState.libraryMediaContext.isEmpty ? nil : navigationState.libraryMediaContext
            openDetail(.media(item, context: context))
        }
        .onChange(of: navigationState.librarySelectedAnime) { _, anime in
            guard let anime else { return }
            openDetail(.anime(anime))
        }
        .task {
            // 数据源已无启动决策流程（ping Google / VPN 检测与 isInitialSourceSelectionComplete 门控已删除），
            // 直接加载首页数据（各管线按功能模块开关门控）
            try? await Task.sleep(nanoseconds: 300_000_000) // 0.3s
            if ModuleAvailability.shared.wallpaperEnabled {
                await viewModel.initialLoad()
            }

            if ModuleAvailability.shared.mediaEnabled {
                Task(priority: .utility) {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    await mediaViewModel.initialLoadIfNeeded()
                }
            }

            // 预加载猜你喜欢数据（延迟待本地下载库恢复后静默构建候选池与封面缓存）
            if ModuleAvailability.shared.wallpaperEnabled || ModuleAvailability.shared.mediaEnabled {
                guessYouLikeVM.preload()
            }

            // Sparkle 自动按 SUScheduledCheckInterval (24h) 检查更新，无需手动触发
        }
        .ignoresSafeArea()
        .applyTheme()
        // 顶栏胶囊使用局部 highlightedTab 弹簧；这里避免该事务穿过整个
        // ContentView，影响 mainContentBase 的页面选择和工具栏显隐。
        .transaction { $0.animation = nil }
    }

    /// 从长 body 修饰符链中拆出，避免新增导航泛型增加 SwiftUI 类型检查负担。
    private var detailNavigationContent: some View {
        PageNavigationTransition(
            pageID: String(detailPageRevision),
            navigation: detailNavigation,
            isVisible: true,
            allowsSnapshot: detailPath.isEmpty
        ) {
            ZStack {
                // Retain the live list under the aperture while the native detail prepares.
                mainContent
                    .opacity(detailPath.isEmpty || cardMorph.isTransitioning ? 1 : 0)
                    .allowsHitTesting(detailPath.isEmpty)
                    .accessibilityHidden(!detailPath.isEmpty)
                NavigationStack(path: detailPathBinding) {
                    Color.clear
                        .navigationDestination(for: MainDetailRoute.self) { route in
                            detailDestination(for: route)
                        }
                }
                // 详情是 tab 容器的兄弟节点，不吃 TabPage 注入的「!isShowingDetail」开关：
                // 那个开关本意停底下网格，详情自身必须恒可播，否则打开瞬间的翻转竞态
                // 会把动画层建在 autoPlay=false 上、永久定格首帧。
                .environment(\.coverGIFPlaybackHostActive, true)
                .id(detailNavigationStackID)
                .opacity(detailPath.isEmpty ? 0 : 1)
                .allowsHitTesting(!detailPath.isEmpty)
                .accessibilityHidden(detailPath.isEmpty)
                // 保留原生栈与返回历史；空栈后置，防御透明原生导航宿主潜在的命中遮挡。
                .zIndex(detailPath.isEmpty ? -1 : 1)
                .modifier(CardMorphDestinationReveal(coordinator: cardMorph))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // 独立 NSHostingView 会重新计算标题栏安全区；外层忽略设置不会跨根视图传入。
            .ignoresSafeArea(.container, edges: .top)
        }
        .background(ThemeAwareBackdropView())
    }

    private var globalOverlayLayer: some View {
        ZStack {
            // 下载进度与来源切换提示必须挂在 NavigationStack 外，保证详情页里也可见。
            VStack {
                Spacer()
                DownloadProgressToastHost(
                    onDismiss: { snapshot in
                        handleDownloadToastDismiss(snapshot)
                    },
                    onCancel: { snapshot in
                        handleDownloadToastCancel(snapshot)
                    },
                    onRemove: { snapshot in
                        handleDownloadToastRemove(snapshot)
                    },
                    onRetry: { snapshot in
                        handleDownloadToastRetry(snapshot)
                    }
                )
                BackgroundDownloadProgressToastHost(
                    onExpand: { DownloadTaskService.shared.restoreAllRunningToasts() }
                )
                VideoOptimizationProgressToastHost()
                BakeProgressToastHost()
                TimeVariantProbeToastHost()
                WallpaperSourceSwitchToast()
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
                WorkshopSourceSwitchToast()
                    .padding(.horizontal, 24)
                    .padding(.bottom, 20)
            }
            .zIndex(400)

            // 显示器选择弹窗覆盖层
            DisplaySelectorOverlay()
                .zIndex(700)

            // 猜你喜欢覆盖层
            if guessYouLikeVM.isShowing {
                GuessYouLikeOverlay(
                    viewModel: guessYouLikeVM,
                    onDetail: { [self] item in
                        handleGuessYouLikeDetail(item)
                    },
                    onDownload: { [self] item in
                        handleGuessYouLikeDownload(item)
                    }
                )
                .zIndex(800)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(true)
    }

    private var mainContent: some View {
        mainContentBase
            .environment(\.mainTopBarContentPadding, MainTopBarLayout.legacyContentTopPadding)
            .overlay(alignment: .top) {
                topNavigationBar
                    .animation(.easeOut(duration: 0.18), value: navigationState.isHomeChromeHidden)
            }
    }

    private var mainContentBase: some View {
        ZStack {
            ThemeAwareBackdropView()
                .ignoresSafeArea()

            MainTabContainerView(
                navigationState: navigationState,
                wallpaperViewModel: viewModel,
                mediaViewModel: mediaViewModel,
                animeViewModel: animeViewModel
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onReceive(NotificationCenter.default.publisher(for: .appShouldReleaseForegroundMemory)) { _ in
                releaseForegroundMemory()
            }
            .onAppear {
                consumePendingLibraryTabRequest()
                // 首次进入页面自动播放操作指引（WaifuX GuideKit）
                GuideEngine.shared.noteTabActivated(
                    navigationState.selectedTab,
                    isInitial: true,
                    isDetailPresented: !detailPath.isEmpty
                )
            }
            .onChange(of: navigationState.selectedTab) { _, tab in
                GuideEngine.shared.noteTabActivated(
                    tab,
                    isDetailPresented: !detailPath.isEmpty
                )
            }
            .onReceive(NotificationCenter.default.publisher(for: .switchToLibraryTab)) { _ in
                MainNavigationRequestStore.clearLibraryTabRequest()
                navigationState.selectedTab = .myMedia
            }
            .id(localization.currentLanguage)
            .environment(\.locale, Locale(identifier: localization.currentLanguage.rawValue))
        }
        // AppKit 页面切换与 SwiftUI 工具栏显隐不需要跟随顶部胶囊弹簧。
        .transaction { $0.animation = nil }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationBarBackButtonHidden(true)
        // #130/#132/#133：主窗口所有 tab 统一隐藏系统工具栏。
        // 历史（cac485df）曾给「我的」tab 单独 .toolbar(.visible)，但全 App 没有任何
        // ToolbarItem——库页的编辑/新建文件夹/导入都是内容区里的自绘胶囊按钮，
        // 系统工具栏实际是空的。macOS 15 上按 tab 切换 .visible/.hidden 会让
        // NSToolbar 反复增删标题栏 accessory，与 SwiftUI 宿主的环境/几何回写叠加成
        // 「Update Constraints pass 数超过视图数」自喂养环：轻则界面冻结，重则
        // makeKeyAndOrderFront 时抛 NSGenericException 崩溃（15.4.1 实机复现并验证：
        // 强制 .hidden 后快速切 tab 150 次零崩溃）。空工具栏无内容可展示，统一隐藏。
        .toolbar(.hidden, for: .automatic)
    }

    private var topNavigationBar: some View {
        TopNavigationBar(
            selectedTab: navigationState.binding(for: \.selectedTab),
            isChromeHidden: navigationState.selectedTab == .home && navigationState.isHomeChromeHidden,
            onOpenSettings: { openSettingsWindow() },
            onGuessYouLike: { guessYouLikeVM.show() },
            onClose: { hideMainWindow() },
            onMinimize: { minimizeWindow() },
            onMaximize: { maximizeWindow() },
            onZoom: { zoomWindow() }
        )
        .zIndex(100)
    }

    private func minimizeWindow() {
        (NSApp.delegate as? AppDelegate)?.performMiniaturizeMainWindow()
    }

    private func maximizeWindow() {
        (NSApp.delegate as? AppDelegate)?.toggleMainWindowFullScreen()
    }

    private func consumePendingLibraryTabRequest() {
        guard MainNavigationRequestStore.consumeLibraryTabRequest() else {
            return
        }
        navigationState.selectedTab = .myMedia
    }

    private func consumePendingWallpaperDetailRequest() {
        guard let request = MainNavigationRequestStore.consumeWallpaperDetailRequest() else { return }

        navigationState.selectedTab = .myMedia
        switch request {
        case .media(let item):
            replaceDetailWithCurrentWallpaper(.media(item, context: [item]))
        case .wallpaper(let wallpaper):
            if wallpaper.isPixivManga {
                let route = MangaRoutePayload(
                    source: .pixiv,
                    illustId: String(wallpaper.id.dropFirst("pixiv_".count)),
                    seedTitle: wallpaper.title,
                    seedCoverURL: wallpaper.path
                )
                replaceDetailWithCurrentWallpaper(.manga(route))
            } else {
                replaceDetailWithCurrentWallpaper(.wallpaper(wallpaper, context: [wallpaper]))
            }
        }
    }

    /// 先完整关闭当前详情页，再在下一轮主线程事件重建并打开目标详情。
    private func replaceDetailWithCurrentWallpaper(_ route: MainDetailRoute) {
        cardMorph.cancelAll()
        activeCardSourceTab = nil
        navigationState.pendingCardSource = nil
        navigationState.pendingCardSourceTab = nil
        pendingCurrentWallpaperRoute = route
        updateDetailPath([], animated: false)
        clearSelectedDetailBindings()
        detailNavigationStackID = UUID()
        Task { @MainActor in
            await Task.yield()
            guard pendingCurrentWallpaperRoute == route else { return }
            pendingCurrentWallpaperRoute = nil
            openDetail(route, animated: false)
        }
    }

    @ViewBuilder
    private func detailDestination(for route: MainDetailRoute) -> some View {
        Group {
            switch route {
            case .wallpaper(let wallpaper, let context):
                WallpaperDetailSheet(
                    wallpaper: wallpaper,
                    viewModel: viewModel,
                    contextWallpapers: context,
                    onClose: popDetail,
                    onNavigateToWallpaper: { selected in
                        cardMorph.cancelAll()
                        updateDetailPath(detailPath + [.wallpaper(selected, context: context)])
                    },
                    transitionImage: cardMorph.seedImage(for: wallpaper.id),
                    onTransitionReady: { cardMorph.detailDidAppear(itemID: wallpaper.id) },
                    onTransitionImageReady: { id, image in cardMorph.detailImageReady(itemID: id, image: image) },
                    onDisplayedWallpaperChange: { cardMorph.detailChangedItem(to: $0) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationBarBackButtonHidden(true)
                .toolbar(.hidden, for: .automatic)

            case .media(let item, let context):
                CardMorphMediaGate(itemID: item.id, coordinator: cardMorph) { isTransitioning, isClosing, isPreparingImage in
                    MediaDetailSheet(
                        item: item,
                        viewModel: mediaViewModel,
                        contextItems: context,
                        onClose: popDetail,
                        onNavigateToItem: { selected in
                            cardMorph.cancelAll()
                            updateDetailPath(detailPath + [.media(selected, context: context)])
                        },
                        transitionImage: cardMorph.seedImage(for: item.id),
                        onTransitionReady: { cardMorph.detailDidAppear(itemID: item.id) },
                        onTransitionImageReady: { id, image in cardMorph.detailImageReady(itemID: id, image: image) },
                        onDisplayedItemChange: { cardMorph.detailChangedItem(to: $0) },
                        isCardTransitionActive: isTransitioning,
                        isCardTransitionClosing: isClosing,
                        isPreparingTransitionImage: isPreparingImage
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationBarBackButtonHidden(true)
                .toolbar(.hidden, for: .automatic)

            case .anime(let anime):
                AnimeDetailSheet(
                    anime: anime,
                    isPresented: Binding(
                        get: { !detailPath.isEmpty },
                        set: { if !$0 { popDetail() } }
                    ),
                    transitionImage: cardMorph.seedImage(for: anime.id),
                    onTransitionReady: { cardMorph.detailDidAppear(itemID: anime.id) },
                    onTransitionImageReady: { id, image in cardMorph.detailImageReady(itemID: id, image: image) },
                    onDisplayedItemChange: { cardMorph.detailChangedItem(to: $0) },
                    onTransitionLayoutChange: { usesBackdrop in
                        cardMorph.detailLayoutChanged(itemID: anime.id, layout: usesBackdrop ? .fill : .portrait)
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .navigationBarBackButtonHidden(true)
                .toolbar(.hidden, for: .automatic)

            case .manga(let route):
                MangaDetailSheet(
                    route: route,
                    onNavigateToManga: { selectedRoute in
                        updateDetailPath(detailPath + [.manga(selectedRoute)])
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .navigationBarBackButtonHidden(true)
                .toolbar(.hidden, for: .automatic)
            }
        }
        // 详情页均为全幅壁纸/番剧沉浸式暗底，锁定深色玻璃环境，防止浅色模式下原生 glassEffect 泛白。
        .environment(\.colorScheme, .dark)
    }

    /// Native dismiss() (漫画返回/系统返回) 也走同一入口，不能只给自绘返回按钮加动画。
    private var detailPathBinding: Binding<[MainDetailRoute]> {
        Binding(
            get: { detailPath },
            set: { newPath in
                requestDetailPath(newPath)
            }
        )
    }

    private func updateDetailPath(_ newPath: [MainDetailRoute], animated: Bool = true) {
        guard detailPath != newPath else {
            if !animated {
                detailNavigation.suppressAnimation()
                detailPageRevision &+= 1
            }
            return
        }
        let direction: PageNavigationMotion.Direction = newPath.count < detailPath.count ? .backward : .forward
        // The native stack retains destinations/history; only the outer container animates.
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if animated {
                detailNavigation.move(direction)
            } else {
                detailNavigation.suppressAnimation()
            }
            detailPageRevision &+= 1
            navigationState.isShowingDetail = !newPath.isEmpty
            detailPath = newPath
        }
    }

    private func cardSourceTabDidChange(to tab: MainTab) {
        // onChange may run after a click on the new page; only retire the old page's request.
        if activeCardSourceTab != tab {
            cardMorph.cancelAll()
            activeCardSourceTab = nil
        }
        if navigationState.pendingCardSourceTab != tab {
            navigationState.pendingCardSource = nil
            navigationState.pendingCardSourceTab = nil
        }
    }

    private func openDetail(_ route: MainDetailRoute, animated: Bool = true) {
        let source = navigationState.pendingCardSourceTab == navigationState.selectedTab
            ? navigationState.pendingCardSource : nil
        navigationState.pendingCardSource = nil
        navigationState.pendingCardSourceTab = nil
        cardMorph.cancelAll()
        activeCardSourceTab = navigationState.selectedTab
        clearTriggerBinding(for: route)
        if detailLiquidAnimationEnabled, animated, detailPath.isEmpty, let source, source.itemID == route.transitionItemID,
           cardMorph.present(source, imageLayout: transitionImageLayout(for: route), prepareImage: { size, scale in
               if case .media(let item, _) = route {
                   let record = MediaLibraryService.shared.downloadRecord(for: item.id)
                   let isBaking = SceneOfflineBakeProgressTracker.shared.progress(for: item.id) != nil
                   return await WallpaperTransitionImageLoader.loadMedia(
                       item: item, record: record, isBaking: isBaking, viewportSize: size, displayScale: scale)
               }
               guard let url = self.transitionImageURL(for: route) else { return nil }
               return await WallpaperTransitionImageLoader.load(url: url, viewportSize: size, displayScale: scale)
           }, open: { self.updateDetailPath([route], animated: false) }) {
            return
        }
        updateDetailPath([route], animated: animated)
    }

    private func transitionImageURL(for route: MainDetailRoute) -> URL? {
        switch route {
        case .wallpaper(let wallpaper, _):
            viewModel.localFileURLIfAvailable(for: wallpaper) ?? wallpaper.fullImageURL ?? wallpaper.thumbURL
        case .media(let item, _): item.coverImageURL
        case .anime(let anime): anime.coverURL.flatMap(URL.init(string:))
        case .manga: nil
        }
    }

    private func transitionImageLayout(for route: MainDetailRoute) -> CardMorphImageLayout {
        switch route {
        case .wallpaper(let wallpaper, _):
            wallpaper.dimensionY > wallpaper.dimensionX && wallpaper.dimensionX > 0 ? .portrait : .fill
        case .anime: .portrait
        case .media, .manga: .fill
        }
    }

    private func clearTriggerBinding(for route: MainDetailRoute) {
        // 仅清除触发当前导航的那个 binding，避免 5 个无关的 onChange 空跑
        switch route {
        case .wallpaper:
            navigationState.selectedWallpaper = nil
        case .media:
            navigationState.selectedMedia = nil
        case .anime:
            navigationState.selectedAnime = nil
        case .manga:
            break // 漫画入口不走 navigationState，无需清理
        }
    }

    private func requestDetailPath(_ newPath: [MainDetailRoute]) {
        guard newPath != detailPath else { return }
        if detailLiquidAnimationEnabled, newPath.isEmpty, detailPath.count == 1,
           let itemID = detailPath[0].transitionItemID,
           cardMorph.close(itemID: itemID, pop: {
               self.updateDetailPath([], animated: false)
               self.clearSelectedDetailBindings()
           }) {
            return
        }
        cardMorph.cancelAll()
        updateDetailPath(newPath)
        if newPath.isEmpty { clearSelectedDetailBindings() }
    }

    private func popDetail() {
        if cardMorph.cancelOpening() { return }
        guard !detailPath.isEmpty else { return }
        requestDetailPath(Array(detailPath.dropLast()))
    }

    /// Wallpaper, media, anime, and manga detail pages share this NavigationStack.
    private func registerDetailBackSwipeHandler() {
        guard detailBackSwipeRegistration == nil else { return }
        detailBackSwipeRegistration = TrackpadBackSwipeRouter.shared.register(
            priority: 100,
            isEnabled: { !self.detailPath.isEmpty || self.cardMorph.isOpening },
            action: { self.popDetail() }
        )
    }

    private func unregisterDetailBackSwipeHandler() {
        guard let detailBackSwipeRegistration else { return }
        TrackpadBackSwipeRouter.shared.unregister(detailBackSwipeRegistration)
        self.detailBackSwipeRegistration = nil
    }

    // MARK: - 猜你喜欢回调

    /// 将 GuessYouLikeItem 映射到 Wallpaper（用于详情与下载）
    private func resolveWallpaper(from item: GuessYouLikeItem) -> Wallpaper {
        if let payload = item.wallpaperPayload {
            return payload
        }
        let imageURL = item.imageURL
        let inferredSource: String? = {
            switch item.sourceName {
            case "PixelVault": return "4kwallpapers"
            case "Pixiv": return "pixiv"
            case "Konachan": return "konachan"
            default: return nil
            }
        }()
        // 兼容无 payload 的旧缓存：Wallhaven 不把缩略图写入 path，避免下载时误把缩略图当原图落盘
        let safePath = inferredSource == nil ? "" : imageURL
        return Wallpaper(
            id: item.id,
            title: item.title,
            url: item.destination,
            shortUrl: nil,
            views: 0,
            favorites: 0,
            downloads: nil,
            source: inferredSource,
            purity: "sfw",
            category: "general",
            dimensionX: 0,
            dimensionY: 0,
            resolution: item.subtitle,
            ratio: "",
            fileSize: nil,
            fileType: nil,
            createdAt: nil,
            colors: [],
            path: safePath,
            thumbs: Wallpaper.Thumbs(large: imageURL, original: imageURL, small: imageURL),
            tags: nil,
            uploader: nil
        )
    }

    /// 将 GuessYouLikeItem 映射到 MediaItem（用于详情与下载）
    private func resolveMediaItem(from item: GuessYouLikeItem) -> MediaItem {
        if let payload = item.mediaPayload {
            return payload
        }
        // Wallpaper Engine 需要 workshop_ 前缀，否则详情页无法识别为 Workshop 物品
        let isWorkshop = item.sourceName == "Wallpaper Engine"
        let slug = isWorkshop && !item.id.hasPrefix("workshop_") ? "workshop_\(item.id)" : item.id
        let sourceName = isWorkshop ? t("wallpaperEngine") : item.sourceName

        return MediaItem(
            slug: slug,
            title: item.title,
            pageURL: URL(string: item.destination)
                ?? URL(string: "https://example.com")!,
            thumbnailURL: URL(string: item.imageURL)
                ?? URL(string: "https://example.com")!,
            resolutionLabel: item.subtitle,
            collectionTitle: item.sourceName,
            summary: nil,
            previewVideoURL: item.previewVideoURL.flatMap { URL(string: $0) },
            posterURL: URL(string: item.imageURL),
            tags: [],
            exactResolution: nil,
            durationSeconds: nil,
            downloadOptions: item.downloadOptions,
            sourceName: sourceName,
            isAnimatedImage: nil
        )
    }

    private func handleGuessYouLikeDetail(_ item: GuessYouLikeItem) {
        guessYouLikeVM.dismiss()
        switch item.contentType {
        case .wallpaper:
            let wp = resolveWallpaper(from: item)
            // 通过 NavigationStack 打开详情
            navigationState.selectedWallpaper = wp
        case .video, .anime:
            let media = resolveMediaItem(from: item)
            navigationState.selectedMedia = media
        }
    }

    private func handleGuessYouLikeDownload(_ item: GuessYouLikeItem) {
        guessYouLikeVM.dismiss()
        switch item.contentType {
        case .wallpaper:
            let wp = resolveWallpaper(from: item)
            Task {
                do {
                    try await viewModel.downloadWallpaper(wp)
                } catch {
                    AppLogger.error(.download, "猜你喜欢下载壁纸失败",
                        metadata: ["id": wp.id, "error": error.localizedDescription])
                }
            }
        case .video, .anime:
            let media = resolveMediaItem(from: item)
            Task {
                do {
                    // Wallpaper Engine 走专用下载路径（复用完整 mediaPayload，保留 tags / author / 统计信息）
                    if item.sourceName == "Wallpaper Engine" || media.id.hasPrefix("workshop_") {
                        try await mediaViewModel.downloadWorkshopWallpaper(media)
                        return
                    }

                    // 1. 加载详情获取 downloadOptions（与详情页 downloadMedia 逻辑一致）
                    let resolved = try await mediaViewModel.loadDetail(for: media)
                    // 2. 自动选择最高画质（与详情页一致）
                    guard let best = resolved.downloadOptions.max(by: {
                        if $0.qualityRank == $1.qualityRank {
                            return $0.fileSizeMegabytes < $1.fileSizeMegabytes
                        }
                        return $0.qualityRank < $1.qualityRank
                    }) else {
                        throw NetworkError.invalidResponse
                    }
                    // 3. 走标准下载流程，自动触发 DownloadProgressToastHost
                    _ = try await mediaViewModel.downloadMedia(resolved, option: best)
                } catch {
                    AppLogger.error(.download, "猜你喜欢下载媒体失败",
                        metadata: ["id": media.id, "error": error.localizedDescription])
                    // 自动下载失败时 fallback 到详情页，让用户手动下载
                    await MainActor.run {
                        navigationState.selectedMedia = media
                    }
                }
            }
        }
    }

    private func clearSelectedDetailBindings() {
        navigationState.selectedWallpaper = nil
        navigationState.selectedMedia = nil
        navigationState.selectedAnime = nil
        navigationState.librarySelectedWallpaper = nil
        navigationState.librarySelectedMedia = nil
        navigationState.librarySelectedAnime = nil
    }

    private func zoomWindow() {
        (NSApp.delegate as? AppDelegate)?.performZoomMainWindow()
    }

    private func openSettingsWindow() {
        guard let appDelegate = NSApp.delegate as? AppDelegate else { return }
        appDelegate.showSettingsWindow(nil)
    }

    private func hideMainWindow() {
        guard let appDelegate = NSApp.delegate as? AppDelegate else { return }
        appDelegate.performCloseMainWindow()
    }

    private func releaseForegroundMemory() {
        cardMorph.cancelAll()
        activeCardSourceTab = nil
        navigationState.pendingCardSource = nil
        navigationState.pendingCardSourceTab = nil
        ForegroundPrefetchManager.shared.stopAll()
        viewModel.releaseForegroundMemory()
        mediaViewModel.releaseForegroundMemory()
        animeViewModel.releaseForegroundMemory()
        updateDetailPath([], animated: false)
        navigationState.resetForMemoryRelease()
    }

    private func handleDownloadToastDismiss(_ snapshot: DownloadToastSnapshot) {
        DownloadTaskService.shared.suppressAllRunningToasts()
    }

    private func handleDownloadToastCancel(_ snapshot: DownloadToastSnapshot) {
        let service = DownloadTaskService.shared
        service.markToastSuppressed(for: snapshot.id)
        service.cancelTask(id: snapshot.id)
        service.removeTask(id: snapshot.id)
    }

    /// 失败/已取消/暂停态的「取消任务」：终止队列残留并把任务从列表里移除。
    private func handleDownloadToastRemove(_ snapshot: DownloadToastSnapshot) {
        let service = DownloadTaskService.shared
        service.cancelTask(id: snapshot.id)
        service.removeTask(id: snapshot.id)
    }

    private func handleDownloadToastRetry(_ snapshot: DownloadToastSnapshot) {
        DownloadTaskService.shared.clearToastSuppression(for: snapshot.id)

        guard let task = DownloadTaskService.shared.task(for: snapshot.id) else { return }

        Task {
            do {
                switch task.kind {
                case .wallpaper:
                    try await viewModel.retryDownload(task: task)
                case .media, .workshop:
                    try await mediaViewModel.retryDownload(task: task)
                }
            } catch {
                await MainActor.run {
                    switch task.kind {
                    case .wallpaper:
                        viewModel.errorMessage = error.localizedDescription
                    case .media, .workshop:
                        mediaViewModel.errorMessage = error.localizedDescription
                    }
                }
            }
        }
    }
}

// MARK: - MyMediaContentView 已移除（死代码，未被任何视图引用）

/// 跟踪用户是否正在滚动列表。弹窗在滚动期间跳过进度动画提交，
/// 避免动画帧与列表滚动渲染争抢主线程（滚动停止 idleInterval 后自动恢复）。
@MainActor
private final class ScrollActivityTracker: ObservableObject {
    @Published private(set) var isScrolling = false

    private var monitor: Any?
    private var idleWorkItem: DispatchWorkItem?
    private let idleInterval: TimeInterval = 0.25

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.noteScrollActivity()
            }
            return event
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
        idleWorkItem?.cancel()
        idleWorkItem = nil
        if isScrolling {
            isScrolling = false
        }
    }

    private func noteScrollActivity() {
        // 只在状态翻转时发布，避免每个滚轮事件都触发 objectWillChange
        if !isScrolling {
            isScrolling = true
        }
        idleWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isScrolling else { return }
            self.isScrolling = false
        }
        idleWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + idleInterval, execute: item)
    }
}

// MARK: - iOS 丝滑风格下载进度弹窗宿主
private struct DownloadProgressToastHost: View {
    @StateObject private var viewModel = DownloadToastViewModel()
    @StateObject private var scrollTracker = ScrollActivityTracker()
    let onDismiss: (DownloadToastSnapshot) -> Void
    let onCancel: (DownloadToastSnapshot) -> Void
    let onRemove: (DownloadToastSnapshot) -> Void
    let onRetry: (DownloadToastSnapshot) -> Void

    @State private var displayedSnapshot: DownloadToastSnapshot?
    @State private var hideWorkItem: DispatchWorkItem?
    @State private var hideGeneration = 0

    // iOS 丝滑动画状态
    @State private var toastOpacity: Double = 0
    @State private var toastScale: Double = 0.92
    @State private var toastOffset: CGFloat = 10

    /// 入场动画：轻快弹簧，类似系统通知弹出
    private var iOSShowAnimation: Animation {
        .spring(response: 0.35, dampingFraction: 0.82, blendDuration: 0)
    }

    /// 退场动画：快速利落
    private var iOSDismissAnimation: Animation {
        .easeOut(duration: 0.20)
    }

    var body: some View {
        Group {
            if let snapshot = displayedSnapshot {
                DownloadProgressToast(
                    snapshot: snapshot,
                    activeTaskCount: viewModel.activeTaskCount,
                    workshopQueuedCount: viewModel.workshopQueuedCount,
                    suppressProgressAnimation: scrollTracker.isScrolling,
                    onDismiss: {
                        dismiss(snapshot)
                    },
                    onCancel: {
                        cancel(snapshot)
                    },
                    onRemove: {
                        remove(snapshot)
                    },
                    onRetry: {
                        retry(snapshot)
                    }
                )
                .frame(maxWidth: 440)
                .padding(.bottom, 26)
                .opacity(toastOpacity)
                .scaleEffect(toastScale, anchor: .bottom)
                .offset(y: toastOffset)
                .transition(
                    .asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .bottom)),
                        removal: .opacity
                    )
                )
            }
        }
        .onAppear {
            scrollTracker.start()
            reconcileDisplayedSnapshot(viewModel.snapshot)
        }
        .onDisappear {
            scrollTracker.stop()
        }
        .onChange(of: viewModel.snapshot) { _, snapshot in
            reconcileDisplayedSnapshot(snapshot)
        }
    }

    // MARK: - 动画控制

    /// 入场：底部轻弹 + 缩放
    private func performShow() {
        toastOpacity = 0
        toastScale = 0.92
        toastOffset = 8

        withAnimation(iOSShowAnimation) {
            toastOpacity = 1
            toastScale = 1.0
            toastOffset = 0
        }
    }

    /// 退场：向下缩小淡出（精简不卡顿）
    private func performHide(completion: @escaping () -> Void) {
        let generation = hideGeneration
        withAnimation(iOSDismissAnimation) {
            toastOpacity = 0
            toastScale = 0.96
            toastOffset = 6
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            guard generation == hideGeneration else { return }
            completion()
        }
    }

    private func reconcileDisplayedSnapshot(_ snapshot: DownloadToastSnapshot?) {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        hideGeneration &+= 1

        guard let snapshot else {
            performHide {
                displayedSnapshot = nil
            }
            return
        }

        if viewModel.isSuppressed(taskID: snapshot.id) {
            displayedSnapshot = nil
            return
        }

        if snapshot.isRunning {
            // 同一下载队列中的任务交接只替换内容，不重置透明度；
            // 否则每完成一项都会先淡出再把下一项弹进来。
            let isToastVisible = displayedSnapshot != nil && toastOpacity > 0.01
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                displayedSnapshot = snapshot
            }
            if isToastVisible {
                // Interrupt a hide animation if the next task arrives while
                // the old toast is still fading out.
                withAnimation(iOSShowAnimation) {
                    toastOpacity = 1
                    toastScale = 1
                    toastOffset = 0
                }
            } else {
                performShow()
            }
            return
        }

        if snapshot.status == .completed {
            viewModel.clearSuppression(taskID: snapshot.id)
            if displayedSnapshot?.id != snapshot.id {
                displayedSnapshot = snapshot
                performShow()
            }

            let generation = hideGeneration
            let workItem = DispatchWorkItem { [self] in
                guard generation == hideGeneration else { return }
                performHide {
                    guard generation == hideGeneration,
                          displayedSnapshot?.id == snapshot.id else {
                        return
                    }
                    displayedSnapshot = nil
                }
            }
            hideWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: workItem)
            return
        }

        if snapshot.isActionable {
            if displayedSnapshot?.id != snapshot.id {
                displayedSnapshot = snapshot
                performShow()
            } else {
                withAnimation(iOSShowAnimation) {
                    displayedSnapshot = snapshot
                }
            }
            return
        }

        performHide {
            displayedSnapshot = nil
        }
    }

    private func dismiss(_ snapshot: DownloadToastSnapshot) {
        onDismiss(snapshot)
        performHide {
            if displayedSnapshot?.id == snapshot.id {
                displayedSnapshot = nil
            }
        }
    }

    private func cancel(_ snapshot: DownloadToastSnapshot) {
        onCancel(snapshot)
        performHide {
            if displayedSnapshot?.id == snapshot.id {
                displayedSnapshot = nil
            }
        }
    }

    private func remove(_ snapshot: DownloadToastSnapshot) {
        onRemove(snapshot)
        performHide {
            if displayedSnapshot?.id == snapshot.id {
                displayedSnapshot = nil
            }
        }
    }

    private func retry(_ snapshot: DownloadToastSnapshot) {
        onRetry(snapshot)
        performHide {
            if displayedSnapshot?.id == snapshot.id {
                displayedSnapshot = nil
            }
        }
    }
}

// MARK: - Compact background download surface
private struct BackgroundDownloadProgressToastHost: View {
    @ObservedObject private var downloadService = DownloadTaskService.shared
    let onExpand: () -> Void

    private var backgroundTasks: [DownloadTask] {
        downloadService.runningTasks.filter { downloadService.isToastSuppressed(for: $0.id) }
    }

    var body: some View {
        Group {
            if let task = downloadService.compactOverlayTask {
                BackgroundTaskProgressToast(
                    title: String(format: t("download.backgroundProgress"), Int((task.progress * 100).rounded())),
                    detail: remainingDetail(backgroundTasks.count - 1),
                    progress: task.progress,
                    onTap: onExpand
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
    }

    private func remainingDetail(_ count: Int) -> String? {
        count > 0 ? String(format: t("progress.remainingCount"), count) : nil
    }
}

/// Reads the unified optimization queue without owning or changing any task.
/// The same compact layer is visible in the library and on detail pages.
private struct VideoOptimizationProgressToastHost: View {
    @ObservedObject private var queue = VideoOptimizationQueueService.shared

    private var activeItem: FrameInterpolationQueueItem? {
        queue.activeProcessingItem
    }

    var body: some View {
        Group {
            if let item = activeItem {
                BackgroundTaskProgressToast(
                    title: title(for: item),
                    detail: remainingDetail(queue.remainingWorkCount),
                    progress: item.progress
                )
            }
        }
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private func title(for item: FrameInterpolationQueueItem) -> String {
        let progress = Int((item.progress * 100).rounded())
        switch item.currentOperation {
        case .loopTransition:
            return String(format: t("loopAnalysis.toastRunning"), progress)
        case .frameInterpolation:
            return String(format: t("frameInterpolationToastRunning"), progress)
        case nil:
            return t("videoOptimizationOptimizingVideo")
        }
    }

    private func remainingDetail(_ count: Int) -> String? {
        count > 0 ? String(format: t("progress.remainingCount"), count) : nil
    }
}

/// Compact bake progress for scene offline bake and standalone BakeService work.
private struct BakeProgressToastHost: View {
    @ObservedObject private var taskQueue = TaskQueueStatusService.shared

    private var bakeEntries: [TaskQueueStatusService.Entry] {
        taskQueue.entries.filter { $0.category == .bake }
    }

    var body: some View {
        Group {
            if let entry = bakeEntries.first {
                BackgroundTaskProgressToast(
                    title: String(format: t("bake.backgroundProgress"), Int((entry.progress * 100).rounded())),
                    detail: remainingDetail(bakeEntries.count - 1),
                    progress: entry.progress
                )
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
    }

    private func remainingDetail(_ count: Int) -> String? {
        count > 0 ? String(format: t("progress.remainingCount"), count) : nil
    }
}

/// Compact time-variant probe status toast for scene/web time-of-day detection.
private struct TimeVariantProbeToastHost: View {
    @ObservedObject private var scheduler = WallpaperTimeVariantScheduler.shared

    private var probingCount: Int {
        scheduler.probingItemIDs.count
    }

    var body: some View {
        Group {
            if probingCount > 0 {
                HStack(spacing: 10) {
                    CustomProgressView(
                        tint: .white,
                        scale: 0.72,
                        trackerTag: "ContentView.timeVariantProbeToast"
                    )
                    Text(t("timeBake.probingToast"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: true, vertical: false)
                    if let detail = remainingDetail(probingCount - 1) {
                        Text(detail)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.76))
                            .monospacedDigit()
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .liquidGlassSurface(.prominent, tint: Color.black.opacity(0.24), in: Capsule(style: .continuous))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(0.18), lineWidth: 0.5)
                )
                .environment(\.colorScheme, .dark)
                .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: probingCount > 0)
    }

    private func remainingDetail(_ count: Int) -> String? {
        count > 0 ? String(format: t("progress.remainingCount"), count) : nil
    }
}

private struct BackgroundTaskProgressToast: View {
    let title: String
    let detail: String?
    let progress: Double
    var onTap: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .monospacedDigit()
                .fixedSize(horizontal: true, vertical: false)

            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.14))
                    .frame(width: 92, height: 5)

                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.82))
                    .frame(width: 92 * min(1, max(0, progress)), height: 5)
            }

            if let detail {
                Text(detail)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.76))
                    .monospacedDigit()
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .liquidGlassSurface(.prominent, tint: Color.black.opacity(0.24), in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.5)
        )
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
        .contentShape(Capsule(style: .continuous))
        .onTapGesture { onTap?() }
        .accessibilityAddTraits(onTap == nil ? [] : .isButton)
    }
}

// MARK: - iOS 丝滑风格下载进度 Toast
private struct DownloadProgressToast: View {
    let snapshot: DownloadToastSnapshot
    let activeTaskCount: Int
    let workshopQueuedCount: Int
    /// 列表滚动期间为 true：进度直接跳变，不启动新动画（避免与滚动渲染抢主线程）
    var suppressProgressAnimation: Bool = false
    let onDismiss: () -> Void
    let onCancel: () -> Void
    let onRemove: () -> Void
    let onRetry: () -> Void

    @State private var animatedProgress: Double = 0

    private var tint: Color {
        switch snapshot.status {
        case .pending:
            return Color.white.opacity(0.7)
        case .downloading:
            return Color.white.opacity(0.85)
        case .waitingForSteamLogin:
            return Color.orange.opacity(0.9)
        case .paused:
            return Color.white.opacity(0.6)
        case .completed:
            return LiquidGlassColors.onlineGreen
        case .failed:
            return Color.white.opacity(0.7)
        case .cancelled:
            return Color.white.opacity(0.5)
        }
    }

    private var iconName: String {
        switch snapshot.kind {
        case .wallpaper:
            return "photo.fill"
        case .media:
            return "play.rectangle.fill"
        case .workshop:
            return "gearshape.fill"
        }
    }

    private var statusText: String {
        switch snapshot.status {
        case .pending:   return t("status.pending")
        case .downloading: return t("status.downloading")
        case .waitingForSteamLogin: return t("status.waitingForSteamLogin")
        case .paused:     return t("status.paused")
        case .completed:   return t("status.completed")
        case .failed:      return t("status.failed")
        case .cancelled:   return t("status.cancelled")
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if activeTaskCount > 1 && snapshot.isRunning {
            let base = snapshot.subtitle.isEmpty ? "\(activeTaskCount) \(t("items"))" : "\(snapshot.subtitle) · \(activeTaskCount) \(t("items"))"
            parts.append(base)
        } else {
            if !snapshot.subtitle.isEmpty { parts.append(snapshot.subtitle) }
            if !snapshot.badgeText.isEmpty { parts.append(snapshot.badgeText) }
        }
        // Workshop 下载排队提示
        if workshopQueuedCount > 0 {
            parts.append(String(format: t("status.queued"), workshopQueuedCount))
        }
        return parts.isEmpty ? "" : parts.joined(separator: " · ")
    }

    private var isCompleted: Bool { snapshot.status == .completed }
    private var showsRetry: Bool {
        snapshot.status == .failed || snapshot.status == .cancelled || snapshot.status == .paused
    }
    private var showsCancel: Bool {
        snapshot.status == .pending
            || snapshot.status == .downloading
            || snapshot.status == .waitingForSteamLogin
    }

    /// 进度条动画：临界阻尼 spring，约 0.3s 收敛。
    /// 原 interpolatingSpring(stiffness: 120, damping: 20) 欠阻尼长尾在 ~6.7fps
    /// 进度更新下几乎从不静止，弹窗会持续产生动画帧，滚动列表时叠加掉帧。
    private var progressAnimation: Animation {
        .spring(response: 0.3, dampingFraction: 1.0)
    }

    private enum ToastActionRole {
        case secondary
        case retry
        case destructive
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                // 图标：完成时变绿色 + 微弹性
                Image(systemName: isCompleted ? "checkmark" : iconName)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(tint)
                    .frame(width: 34, height: 34)
                    .background(
                        // 轻量半透明填充：玻璃卡片上的小元素不再叠加 material
                        // 采样层（原来每层都是实时 backdrop blur，滚动时逐帧重采样）
                        RoundedRectangle(cornerRadius: 17, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                    )
                    .scaleEffect(isCompleted ? 1.08 : 1.0)

                VStack(alignment: .leading, spacing: 4) {
                    Text(snapshot.title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white.opacity(0.94))
                        .lineLimit(1)

                    Text(subtitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                }

                Spacer(minLength: 12)

                // 状态标签（统一样式，只变色）
                Text(statusText)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.white.opacity(0.10))
                    )

                // 右上角快捷操作：下载中=取消本次下载（含排队/等待 Steam 登录），
                // 其余状态（完成/失败/暂停/已取消）=关闭弹窗
                Button(action: snapshot.isRunning ? onCancel : onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.62))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(snapshot.isRunning ? t("取消下载") : t("captcha.close"))
            }

            // 进度区域
            if !isCompleted {
                // 进度条
                LiquidGlassLinearProgressBar(
                    progress: animatedProgress,
                    height: 6,
                    tintColor: tint,
                    trackOpacity: 0.15
                )

                HStack {
                    Text(snapshot.kind == .wallpaper ? t("wallpaper.downloads") : t("media.downloads"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.58))

                    Spacer()

                    Text("\(Int((max(0, min(animatedProgress, 1)) * 100).rounded()))%")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.88))
                        // 去掉 contentTransition(.numericText())：每次进度更新都会
                        // 创建文本 morph 动画层，monospacedDigit 直接跳变视觉等效且更省
                }
            } else {
                // 完成行：简洁显示
                HStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(LiquidGlassColors.onlineGreen)
                    Text(t("status.completed"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(LiquidGlassColors.onlineGreen)
                    Spacer()
                }
            }

            if showsCancel || showsRetry {
                HStack(spacing: 10) {
                    toastActionButton(
                        title: showsCancel ? t("后台继续") : t("captcha.close"),
                        icon: showsCancel ? "arrow.down.circle" : "xmark",
                        role: .secondary,
                        action: onDismiss
                    )

                    if showsCancel {
                        toastActionButton(
                            title: t("取消下载"),
                            icon: "xmark.circle.fill",
                            role: .destructive,
                            action: onCancel
                        )
                    } else {
                        // 失败/已取消/暂停态：除了重试，还要能直接取消并移除任务，
                        // 否则永远下载不了的资源只能反复「重新下载」或干等弹窗超时。
                        toastActionButton(
                            title: t("取消任务"),
                            icon: "xmark.circle.fill",
                            role: .destructive,
                            action: onRemove
                        )

                        toastActionButton(
                            title: t("library.redownload.item"),
                            icon: "arrow.clockwise",
                            role: .retry,
                            action: onRetry
                        )
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(maxWidth: 440)
        .liquidGlassSurface(
            .prominent,
            tint: Color.black.opacity(0.24),
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 0.5)
        )
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.24), radius: 18, y: 8)
        // 精简动画：只用颜色过渡，避免复杂的 layout transition 导致卡顿
        .animation(.easeInOut(duration: 0.20), value: isCompleted)
        .onChange(of: snapshot.progress) { _, newProgress in
            if suppressProgressAnimation {
                // 滚动期间：禁用动画直接跳变，弹窗层不产生新的动画帧
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    animatedProgress = newProgress
                }
            } else {
                withAnimation(progressAnimation) {
                    animatedProgress = newProgress
                }
            }
        }
        .onAppear {
            animatedProgress = snapshot.progress
        }
    }

    @ViewBuilder
    private func toastActionButton(title: String, icon: String, role: ToastActionRole, action: @escaping () -> Void) -> some View {
        let fillColor: Color = {
            switch role {
            case .secondary:
                return Color.white.opacity(0.08)
            case .retry:
                return Color(red: 0.58, green: 0.82, blue: 0.72).opacity(0.96)
            case .destructive:
                return Color(red: 0.93, green: 0.42, blue: 0.42).opacity(0.94)
            }
        }()

        let foregroundColor: Color = {
            switch role {
            case .secondary:
                return Color.white.opacity(0.88)
            case .retry, .destructive:
                return Color.black.opacity(0.84)
            }
        }()

        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .bold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(foregroundColor)
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .background(
                RoundedRectangle(cornerRadius: 19, style: .continuous)
                    .fill(fillColor)
                    .overlay(
                        RoundedRectangle(cornerRadius: 19, style: .continuous)
                            .stroke(
                                role == .secondary ? Color.white.opacity(0.08) : Color.white.opacity(0.16),
                                lineWidth: 0.8
                            )
                    )
            )
            .shadow(
                color: role == .secondary ? .clear : fillColor.opacity(0.24),
                radius: 10,
                y: 4
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 壁纸数据源切换 Toast
private struct WallpaperSourceSwitchToast: View {
    @ObservedObject private var sourceManager = WallpaperSourceManager.shared

    var body: some View {
        SourceSwitchToast(
            message: $sourceManager.lastSwitchMessage,
            dismissAfter: 3.5
        )
        .padding(.bottom, 40)
    }
}

// MARK: - Wallpaper Engine 数据源切换 Toast
private struct WorkshopSourceSwitchToast: View {
    @ObservedObject private var sourceManager = WorkshopSourceManager.shared

    var body: some View {
        SourceSwitchToast(
            message: $sourceManager.lastSwitchMessage,
            dismissAfter: 3.0
        )
    }
}

/// 统一承载各数据源的切换提示；宿主仅传入各自的消息绑定和展示时长。
private struct SourceSwitchToast: View {
    @Binding var message: String?
    let dismissAfter: TimeInterval

    @State private var isShowing: Bool = false
    @State private var hideWorkItem: DispatchWorkItem?

    var body: some View {
        VStack {
            if let message, isShowing {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.88))
                    Text(message)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .liquidGlassSurface(
                    .prominent,
                    tint: Color.black.opacity(0.24),
                    in: Capsule(style: .continuous)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(0.18), lineWidth: 0.5)
                )
                .environment(\.colorScheme, .dark)
                .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
                .frame(maxWidth: 360)
            }
        }
        .opacity(isShowing ? 1 : 0)
        .offset(y: isShowing ? 0 : 20)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
        .onChange(of: message) { _, newMessage in
            show(message: newMessage)
        }
        .onAppear {
            show(message: message)
        }
    }

    private func show(message: String?) {
        guard let message else { return }

        hideWorkItem?.cancel()
        isShowing = true

        let messageBinding = $message
        let workItem = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.25)) {
                isShowing = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard messageBinding.wrappedValue == message else { return }
                messageBinding.wrappedValue = nil
            }
        }
        self.hideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + dismissAfter, execute: workItem)
    }
}
