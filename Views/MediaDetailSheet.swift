import SwiftUI
import AVKit
import AVFoundation
import AppKit
import Kingfisher
import ImageIO
import WebKit

struct MediaDetailSheet: View {
    let initialItem: MediaItem
    @ObservedObject var viewModel: MediaExploreViewModel
    let contextItems: [MediaItem]?
    let onClose: () -> Void
    /// 当需要在 NavigationStack 中 push 新媒体项时调用（如作者列表点击）
    let onNavigateToItem: ((MediaItem) -> Void)?
    let onTransitionReady: (() -> Void)?
    let onTransitionImageReady: ((String, NSImage) -> Void)?
    let onDisplayedItemChange: ((String) -> Void)?
    private let usesCardTransition: Bool
    private let isCardTransitionActive: Bool
    private let isCardTransitionClosing: Bool
    private let isPreparingTransitionImage: Bool
    private let preparedTransitionImage: NSImage?
    @Environment(\.displayScale) private var displayScale
    /// 有意只在创建详情时取一次种子；切换媒体项后不能复用原卡片图像。
    @State private var transitionSeed: NSImage?
    @State private var displayedVideoURL: URL?
    @State private var previewSelection: TimeBakePreviewSelection?
    private struct DisplayedCover {
        let itemID: String
        let sources: [URL]
        let image: NSImage
    }
    @State private var loadedBackgroundCover: DisplayedCover?
    @State private var backgroundImageResult: DetailBackgroundImageResult?

    @ObservedObject private var wallpaperManager = VideoWallpaperManager.shared
    @ObservedObject private var mediaLibrary = MediaLibraryService.shared
    @ObservedObject private var displaySelectorManager = DisplaySelectorManager.shared
    @ObservedObject private var frameInterpolationQueue = VideoOptimizationQueueService.shared
    @ObservedObject private var timeVariantScheduler = WallpaperTimeVariantScheduler.shared
    @State private var resolvedItem: MediaItem
    @State private var downloadActivity = DetailDownloadActivity()
    @State private var isSettingWallpaper = false
    @State private var showError = false
    @State private var errorMessage = ""
    /// 当前错误是否为屏幕录制权限类：弹窗需要多给一个「打开系统设置」入口。
    @State private var errorNeedsScreenCaptureSettings = false
    @State private var isMuted = true
    @State private var isVisible = false
    @State private var isMediaLoaded = false
    /// 以「未下载」状态打开（或切到）的详情项 ID：背景钉在打开时的远程预览，
    /// 直到真正可播放的资源（烘焙 MP4 / 本地视频 / 静态 Scene 抽帧）落地才替换。
    @State private var pinnedRemoteBackgroundItemID: String?
    @State private var isSourcesReady = false // 来源是否排序/加载完毕
    @State private var scrollOffset: CGFloat = 0
    @State private var showInfoBubble = false
    @State private var isHeroContentHidden = false
    @State private var showDeleteConfirm = false
    /// 桌搭工坊入口：正在为当前媒体项准备画作数据。
    @State private var isPreparingDeskStudio = false
    @State private var showSteamLoginRequiredAlert = false
    @State private var steamLoginRequiredMessage = ""
    @State private var isBakingScene = false
    @State private var requestedRebakeItemID: String?
    private var currentBatch: TimeBakeBatchProgress? { timeVariantScheduler.batchProgress[resolvedItem.id] }
    private var isRebakingVariants: Bool { requestedRebakeItemID == resolvedItem.id || currentBatch != nil }
    @State private var showSceneBakeRendererDialog = false
    @State private var sceneBakeDialogAnimating = false
    @State private var sceneBakeShouldRebake = false
    @State private var bakeWindowAnchor: NSView?
    @State private var bakeSizeChoice: BakeSizeChoice = .current
    @State private var bakeSizeOptions: [BakeSizeOption] = []

    private enum BakeSizeChoice: Hashable {
        case current, display(String), portrait, landscape, ultrawide
    }

    private struct BakeSizeOption: Identifiable, Equatable {
        let id: BakeSizeChoice
        let title: String
        let size: OfflineBakePixelSize
    }
    @State private var activeScenePreviewRenderer: SceneBakeRenderer?
    /// 烘焙进度 0.0 ~ 1.0
    @State private var bakeProgress: Double = 0

    /// Workshop 自动下载后设置壁纸的后台任务引用。
    /// 持有它以便在重新发起设置 / 视图消失时取消，避免 sheet 关闭后仍执行壁纸应用造成竞态。
    @State private var autoDownloadTask: Task<Void, Never>?

    // MARK: - 作者壁纸弹窗相关
    @State private var showAuthorSheet = false
    @State private var authorMediaItems: [MediaItem] = []
    @State private var isLoadingAuthorItems = false
    @State private var authorItemsPage = 1
    @State private var hasMoreAuthorItems = true
    /// 已加载的作者 Steam ID，防止面板已打开时重复加载
    @State private var authorLoadedSteamID: String?

    // MARK: - 键盘快捷键与滑动动画
    @State private var keyboardMonitor: Any?
    @State private var slideIncomingOffset: CGFloat = 0
    @State private var slideOutgoingOffset: CGFloat = 0
    @State private var isNavigating = false
    /// 从作者面板切换时使用淡入淡出过渡（而非滑动）
    @State private var isAuthorPanelFade = false
    /// 作者媒体批量下载中状态
    @State private var isDownloadingAllAuthor = false

    private enum SlideDirection {
        case up, down
    }
    /// 烘焙成功后短暂显示在底部状态行（约 4s）
    @State private var sceneBakeStatusFlash: String?
    @State private var applyingWallpaperStatusKey = "applyingWallpaper"
    @State private var sharePickerAnchorView: NSView?
    @State private var showCopyLinkToast = false
    @State private var copyToastMessage = t("wallpaperDetail.linkCopied")
    @State private var showMoreOptionsPopover = false
    @State private var showRenameSheet = false
    @State private var showDeleteBakeConfirm = false
    /// 「推送到手机」弹窗（详情页更多菜单入口）
    @State private var showMobilePushSheet = false
    @State private var isPreparingMobilePush = false
    @State private var showRedownloadConfirm = false
    @State private var showRemoveFrameInterpolationBlacklistConfirm = false
    @State private var pendingRemoveFrameInterpolationBlacklistURL: URL?
    @State private var isDeletingBake = false
    /// 详情页封面重抽帧进行中（禁用重复点击，底部状态行提示）
    @State private var isRegeneratingCover = false
    /// 重抽完成后下一帧 hero 强制跳过 Kingfisher 缓存（同路径覆盖，key 不变）。
    /// 置位后由 hero 的 loadFinished 复位，避免后续重建每次都走磁盘重读。
    @State private var coverForceRefresh = false
    /// 删除烘焙 / 本地预览源变化时递增，强制详情背景重建（避免仍挂已删 MP4 黑屏）
    @State private var mediaBackgroundEpoch: Int = 0
    /// Read-through memoization, owned by this detail lifetime; no per-frame state publication.
    @State private var localResourceQueries = DetailLocalResourceQueries()

    private struct DetailLocalResourceContext: Equatable {
        let itemID: String
        let localPath: String?
        let downloadedAt: Date?
        let recordUpdatedAt: Date?
        let backgroundEpoch: Int
    }

    private struct DetailBackgroundImageRequest: Equatable {
        let context: DetailLocalResourceContext
        let variant: TimeBakeVariant?
        let isBaking: Bool
        let isPinnedRemote: Bool
        let coverURL: URL
        let isActive: Bool
    }

    private struct DetailBackgroundImageResult {
        let request: DetailBackgroundImageRequest
        let urls: [URL]
    }

    private var backgroundImageRequest: DetailBackgroundImageRequest {
        DetailBackgroundImageRequest(context: localResourceContext, variant: previewRecord?.previewTimeVariant,
                                     isBaking: isBakingScene,
                                     isPinnedRemote: isBackgroundPinnedToRemote,
                                     coverURL: resolvedItem.coverImageURL,
                                     isActive: shouldActivateMediaBackground)
    }

    private final class DetailLocalResourceQueries {
        private struct Box<Value> { let value: Value }
        private var context: DetailLocalResourceContext?
        private var entries: [String: Any] = [:]

        func invalidate() {
            context = nil
            entries.removeAll(keepingCapacity: true)
        }

        func value<Value>(for query: String, context: DetailLocalResourceContext, compute: () -> Value) -> Value {
            if self.context != context {
                self.context = context
                entries.removeAll(keepingCapacity: true)
            }
            if let cached = entries[query] as? Box<Value> { return cached.value }
            let result = compute()
            entries[query] = Box(value: result)
            return result
        }
    }

    private var localResourceContext: DetailLocalResourceContext {
        let record = currentDownloadRecord
        return DetailLocalResourceContext(itemID: resolvedItem.id, localPath: record?.localFilePath,
                                          downloadedAt: record?.downloadedAt, recordUpdatedAt: record?.metadata.updatedAt,
                                          backgroundEpoch: mediaBackgroundEpoch)
    }
    @State private var isResettingVideoOptimization = false
    @State private var isTranscodingVideo = false
    @State private var transcodeVideoProgress: Double = 0
    /// Workshop 已下载项是否有远端更新
    @State private var hasWorkshopUpdateAvailable: Bool = false
    @State private var remoteWorkshopUpdatedAt: Date?
    /// 当前下载流程是否为「更新重下」（用于 Steam Guard 重试）。
    /// 保存发起更新的 item ID，避免切换详情后把 A 的更新态显示在 B 上。
    @State private var workshopUpdateItemID: String?

    // 挤压动画配置
    private let squeezeThreshold: CGFloat = 80
    private let maxSqueezeOffset: CGFloat = 120

    // MARK: - 下一张弹窗相关
    @StateObject private var nextItemDataSource = NextItemDataSource()
    @State private var currentItemIndex: Int = 0

    private var prefetchNamespace: String {
        "media-detail-\(initialItem.id)"
    }

    // 计算属性：当前媒体项
    var item: MediaItem { resolvedItem }

    private var isDownloading: Bool {
        downloadActivity.isDownloading(itemID: resolvedItem.id)
    }

    private var isWorkshopUpdateFlow: Bool {
        workshopUpdateItemID == resolvedItem.id
    }

    private var canRenameInLibrary: Bool {
        _ = viewModel.libraryContentRevision
        let library = MediaLibraryService.shared
        return library.downloadRecord(for: resolvedItem.id) != nil
            || library.favoriteRecord(for: resolvedItem.id) != nil
    }

    private var currentLibraryLocalFilePath: String? {
        MediaLibraryService.shared.downloadRecord(for: resolvedItem.id)?.localFilePath
    }

    init(item: MediaItem, viewModel: MediaExploreViewModel, contextItems: [MediaItem]? = nil,
         onClose: @escaping () -> Void, onNavigateToItem: ((MediaItem) -> Void)? = nil,
         transitionImage: NSImage? = nil, onTransitionReady: (() -> Void)? = nil,
         onTransitionImageReady: ((String, NSImage) -> Void)? = nil,
         onDisplayedItemChange: ((String) -> Void)? = nil,
         isCardTransitionActive: Bool = false, isCardTransitionClosing: Bool = false,
         isPreparingTransitionImage: Bool = false) {
        self.initialItem = item
        self.viewModel = viewModel
        self.contextItems = contextItems
        self.onClose = onClose
        self.onNavigateToItem = onNavigateToItem
        self.onTransitionReady = onTransitionReady
        self.onTransitionImageReady = onTransitionImageReady
        self.onDisplayedItemChange = onDisplayedItemChange
        self.usesCardTransition = transitionImage != nil
        self.isCardTransitionActive = isCardTransitionActive
        self.isCardTransitionClosing = isCardTransitionClosing
        self.isPreparingTransitionImage = isPreparingTransitionImage
        self.preparedTransitionImage = transitionImage
        _transitionSeed = State(initialValue: transitionImage)
        _resolvedItem = State(initialValue: item)
        _isBakingScene = State(initialValue: SceneOfflineBakeProgressTracker.shared.progress(for: item.id) != nil)
    }

    private var activeTransitionSeed: NSImage? {
        resolvedItem.id == initialItem.id ? transitionSeed : nil
    }

    private var shouldActivateMediaBackground: Bool {
        isVisible && !isCardTransitionClosing
    }

    private var activeBackgroundVideoURL: URL? {
        guard shouldActivateMediaBackground else { return nil }
        if previewRecord?.previewTimeVariant != nil { return cachedSceneBakeVideoURL }
        if isCardTransitionActive {
            // Finished local media can prepare under the glass; remote buffering stays separate.
            return localResourceQueries.value(for: "transition-local-video-\(isBakingScene)", context: localResourceContext) {
                WallpaperTransitionImageLoader.localMediaVideoURL(
                    record: currentDownloadRecord, isBaking: isBakingScene)
            }
        }
        return previewVideoURL
    }

    /// 当前导航使用的媒体列表（本地上下文优先，否则使用线上列表）
    private var navigationItems: [MediaItem] {
        contextItems ?? viewModel.items
    }

    // MARK: - 本地文件检测
    private var isLocalFile: Bool {
        resolvedItem.id.hasPrefix("local_") || resolvedItem.sourceName == t("local")
    }

    /// 是否已下载（包括网络下载和本地文件）
    private var isAlreadyDownloaded: Bool {
        isLocalFile || viewModel.isDownloaded(resolvedItem)
    }

    /// 已下载 Workshop 项且检测到远端更新
    private var canUpdateWorkshopDownload: Bool {
        isAlreadyDownloaded
            && !isLocalFile
            && resolvedItem.id.hasPrefix("workshop_")
            && hasWorkshopUpdateAvailable
    }

    /// 与库右键一致：已下载且有远端源时才可重新下载（本地导入除外）
    private var canRedownloadItem: Bool {
        guard !isLocalFile else { return false }
        return mediaLibrary.downloadRecord(for: resolvedItem.id)?.isActive == true
            || viewModel.isDownloaded(resolvedItem)
    }

    private var downloadActionSystemName: String {
        if canUpdateWorkshopDownload || isWorkshopUpdateFlow {
            return "arrow.triangle.2.circlepath"
        }
        return isAlreadyDownloaded ? "checkmark" : "arrow.down"
    }

    private var currentDownloadRecord: MediaDownloadRecord? {
        mediaLibrary.downloadRecord(for: resolvedItem.id)
    }

    // 只影响当前详情的预览，不把尚未确认的选择写入共享下载记录。
    private var previewRecord: MediaDownloadRecord? {
        guard var record = currentDownloadRecord else { return nil }
        if let previewSelection, let bundle = record.timeBakeBundle {
            record.timeBakeBundle = previewSelection.applying(to: bundle, itemID: record.id)
        }
        return record
    }

    private func selectTimeVariant(_ id: String?) {
        let selection = TimeBakePreviewSelection(itemID: resolvedItem.id, lockedID: id)
        previewSelection = selection
        Task { @MainActor in
            guard previewSelection?.requestID == selection.requestID else { return }
            do {
                try await timeVariantScheduler.requestLock(itemID: selection.itemID, variantID: id, requestID: selection.requestID)
                guard previewSelection?.requestID == selection.requestID else { return }
                previewSelection?.acknowledged = true
                if previewSelection?.isConfirmed(by: currentDownloadRecord?.timeBakeBundle) == true {
                    previewSelection = nil
                }
            } catch {
                guard previewSelection?.requestID == selection.requestID else { return }
                previewSelection = nil
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }

    private var cachedSceneBakeVideoURL: URL? {
        if let variant = previewRecord?.previewTimeVariant {
            guard let path = variant.artifact?.videoPath else { return nil }
            return localResourceQueries.value(for: "variant-video-\(variant.transitionSourceVersion)", context: localResourceContext) {
                let url = URL(fileURLWithPath: path)
                return SceneOfflineBakeService.isUsableBakedVideo(at: url) ? url : nil
            }
        }
        guard let art = SceneOfflineBakeService.usableArtifact(from: currentDownloadRecord) else {
            return nil
        }
        let url = URL(fileURLWithPath: art.videoPath)
        guard SceneOfflineBakeService.isUsableBakedVideo(at: url) else { return nil }
        return url
    }

    /// 烘焙服务会在任务完全收尾前写回 MP4 成品。详情背景必须等 UI 的烘焙态结束，
    /// 否则会过早销毁静态封面、切到尚未准备好的 AVPlayer，导致黑屏加载。
    private var backgroundSceneBakeVideoURL: URL? {
        guard !isBakingScene else { return nil }
        return cachedSceneBakeVideoURL
    }

    private var currentDownloadedWallpaperEngineProjectType: String? {
        guard let record = currentDownloadRecord else { return nil }
        return localResourceQueries.value(for: "downloaded-project-type", context: localResourceContext) {
            let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: record.localFileURL)
            return Self.projectTypeString(at: contentRoot)
        }
    }

    private var isCurrentDownloadedSceneProject: Bool {
        currentDownloadedWallpaperEngineProjectType == "scene"
    }

    private var isCurrentDownloadedWebProject: Bool {
        currentDownloadedWallpaperEngineProjectType == "web"
    }

    private var sceneOfflineBakeButtonVisible: Bool {
        guard isAlreadyDownloaded, currentDownloadRecord != nil else { return false }
        return isCurrentDownloadedSceneProject || isCurrentDownloadedWebProject
    }

    /// 本地资源是否已完整落地。下载记录只在文件写完并校验后才写入，
    /// 下载中 / 重新下载删旧文件后都没有记录，此时磁盘上的文件不可信。
    private var isLocalContentSettled: Bool {
        isLocalFile || currentDownloadRecord != nil
    }

    /// 详情背景可以「真正替换」的资源：烘焙成片、本地视频，或已判定为纯静态 Scene 的抽帧。
    /// Scene / Web 刚下载完但还没烘焙时都不算。
    private var hasPlayableBackgroundResource: Bool {
        if backgroundSceneBakeVideoURL != nil { return true }
        if resolvedLocalPreviewVideoURL() != nil { return true }
        if currentDownloadRecord?.sceneBakeEligibility?.isStaticScene == true,
           cachedSceneBakePosterURL != nil || cachedSceneRealtimePosterURL != nil {
            return true
        }
        return false
    }

    /// 背景当前是否钉在打开时的远程预览上。
    private var isBackgroundPinnedToRemote: Bool {
        pinnedRemoteBackgroundItemID == resolvedItem.id && !hasPlayableBackgroundResource
    }

    /// 打开 / 切换详情项时调用：未下载的项钉住远程背景；已下载的项按原逻辑显示本地资源。
    private func pinRemoteBackgroundIfNeeded() {
        if !isAlreadyDownloaded && !hasPlayableBackgroundResource {
            pinnedRemoteBackgroundItemID = resolvedItem.id
        } else {
            pinnedRemoteBackgroundItemID = nil
        }
    }

    /// 背景视图身份：变化才重建背景并显示加载遮罩。
    private var mediaBackgroundIdentityKey: String {
        if isCardTransitionActive, activeTransitionSeed != nil { return "transition-seed" }
        return previewVideoURL?.path ?? heroImageURL.path
    }

    /// 「推送到手机」入口可见性：仅壁纸引擎（Workshop）数据 — 工程目录里必须有 project.json
    /// （本地导入的普通视频/图片/音乐不存在 WE 工程，不显示）
    private var mobilePushButtonVisible: Bool {
        guard isAlreadyDownloaded, let record = currentDownloadRecord else { return false }
        let root = WorkshopService.resolveWallpaperEngineProjectRoot(
            startingAt: record.localFileURL
        )
        return FileManager.default.fileExists(atPath: root.appendingPathComponent("project.json").path)
    }

    /// 更多菜单 →「推送到手机」：转码 + 起服务端 + 弹配对码
    private func startMobilePush() {
        guard let record = currentDownloadRecord else { return }
        let root = WorkshopService.resolveWallpaperEngineProjectRoot(
            startingAt: record.localFileURL
        )
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("project.json").path) else {
            return
        }
        let title = resolvedItem.title
        isPreparingMobilePush = true
        showMobilePushSheet = true
        Task { @MainActor in
            defer { isPreparingMobilePush = false }
            do {
                let mpkg = try await MobilePushService.shared.convertProject(root, title: title)
                _ = try await MobilePushService.shared.startPush(files: [(url: mpkg, title: title)])
                // phase 由服务端日志驱动；UI 在 MobilePushSheet 里呈现
            } catch {
                MobilePushService.shared.stopPush()
                showMobilePushSheet = false
                sceneBakeStatusFlash = String(format: t("mobile.pushFailed"), error.localizedDescription)
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    if sceneBakeStatusFlash?.hasPrefix(t("推送失败")) == true {
                        sceneBakeStatusFlash = nil
                    }
                }
            }
        }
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

                if isVisible || activeTransitionSeed != nil {
                    fixedMediaBackground(width: viewW, height: viewH)
                        // Seed → playback is an update inside this backdrop, not a new page.
                        .id("media-bg-\(resolvedItem.id)-\(mediaBackgroundEpoch)")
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

                // 媒体加载动画
                if !isMediaLoaded && !isNavigating && activeTransitionSeed == nil {
                    LoadingOverlayView()
                        .frame(width: viewW, height: viewH)
                        .transition(.opacity.animation(.easeInOut(duration: 0.3)))
                }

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
                            colors: [Color.clear, Color.black.opacity(0.26), Color.black.opacity(0.56)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: min(viewH * 0.36, 440))
                    }
                }
                .allowsHitTesting(false)

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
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
                .zIndex(100)

                // 下一张弹窗 - 固定在右下角，不覆盖全屏
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        LiquidGlassNextItemToast(
                            nextItem: nextItemDataSource.nextItem,
                            onTap: {
                                navigateToNextMedia()
                            },
                            onScrollUp: {
                                navigateToNextMedia()
                            },
                            onScrollDown: {
                                navigateToPreviousMedia()
                            },
                            onPreload: { _ in
                                // 预加载下一张媒体：本地有资源先暖本地封面，没有才走线上
                                preloadNextItemCoverLocallyFirst(
                                    nextItemDataSource.nextItem,
                                    namespace: prefetchNamespace
                                )
                                // 未下载项才预加载线上预览视频；已下载项播放走本地文件
                                if let nextMedia = nextItemDataSource.nextItem as? MediaItem,
                                   MediaLibraryService.shared.localFileURLIfAvailable(for: nextMedia) == nil,
                                   let videoURL = nextMedia.previewVideoURL {
                                    VideoPreloader.shared.preload(url: videoURL)
                                }
                            }
                        )
                        .padding(.trailing, 28)
                        .padding(.bottom, 28)
                    }
                }

            }
            .overlay(alignment: .bottom) {
                if showCopyLinkToast {
                    Text(copyToastMessage)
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
                }
                VStack(spacing: 8) {
                    if isTranscodingVideo {
                        MediaProcessingToast(
                            title: String(format: t("transcodingToast"), Int(transcodeVideoProgress * 100)),
                            detail: nil,
                            progress: transcodeVideoProgress
                        )
                    }

                }
                .padding(.bottom, 48)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background {
            SharePickerAnchorReader { anchor in
                guard bakeWindowAnchor !== anchor else { return }
                // AppKit can report attachment during a SwiftUI update.
                DispatchQueue.main.async { bakeWindowAnchor = anchor }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .ignoresSafeArea()
        .glassAlert(t("mediaError"), isPresented: $showError,
                    message: errorMessage,
                    actions: mediaErrorActions)
        .onChange(of: showError) { _, isShowing in
            // 同一个「媒体错误」弹窗被多处复用：关闭后立刻复位，避免后续无关错误带出权限按钮。
            if !isShowing { errorNeedsScreenCaptureSettings = false }
        }
        .glassAlert(t("delete"), isPresented: $showDeleteConfirm,
                    message: t("deleteConfirmMessage"),
                    actions: [
                        GlassAlertAction(t("delete"), role: .destructive) {
                            let itemID = resolvedItem.id
                            onClose()
                            Task { @MainActor in
                                let failures = await viewModel.removeDownloads(withIDs: [itemID])
                                if !failures.isEmpty {
                                    errorMessage = String(
                                        format: t("workshop.unsubscribeAfterDeleteFailed"),
                                        failures.values.first?.localizedDescription ?? ""
                                    )
                                    showError = true
                                }
                            }
                        },
                        GlassAlertAction(t("cancel"), role: .cancel)
                    ])
        .glassAlert(t("library.redownload.item.confirm.title"), isPresented: $showRedownloadConfirm,
                    message: t("library.redownload.item.confirm.message"),
                    actions: [
                        GlassAlertAction(t("library.redownload.item"), role: .destructive) {
                            redownloadCurrentItem()
                        },
                        GlassAlertAction(t("cancel"), role: .cancel)
                    ])
        .glassAlert(t("删除烘焙产物?"), isPresented: $showDeleteBakeConfirm,
                    message: t("将删除该壁纸的离线烘焙视频，静态预览图保留。删除后会立即用静态图替换正在显示的锁屏/桌面壁纸。"),
                    actions: [
                        GlassAlertAction(t("delete"), role: .destructive) {
                            Task { await performDeleteSceneBakeKeepingPoster() }
                        },
                        GlassAlertAction(t("cancel"), role: .cancel)
                    ])
        .glassAlert(t("frameInterpolationBlacklistRemoveConfirmTitle"), isPresented: $showRemoveFrameInterpolationBlacklistConfirm,
                    message: t("frameInterpolationBlacklistRemoveConfirmMessage"),
                    actions: [
                        GlassAlertAction(t("frameInterpolationBlacklistRemoveButton"), role: .destructive) {
                            if let url = pendingRemoveFrameInterpolationBlacklistURL {
                                frameInterpolationQueue.removeBlacklisted(videoURL: url)
                            }
                            pendingRemoveFrameInterpolationBlacklistURL = nil
                        },
                        GlassAlertAction(t("cancel"), role: .cancel) {
                            pendingRemoveFrameInterpolationBlacklistURL = nil
                        }
                    ])
        .overlay {
            authorSheetOverlay
        }
        .overlay {
            sceneBakeRendererOverlay
        }
        .overlay {
            if showMobilePushSheet {
                MobilePushSheet(
                    title: resolvedItem.displayTitle,
                    onCancel: { showMobilePushSheet = false }
                )
                .transition(.opacity)
            }
        }
        .sheet(isPresented: $showRenameSheet) {
            LibraryItemRenameSheet(
                itemID: resolvedItem.id,
                currentLocalFilePath: currentLibraryLocalFilePath,
                initialName: resolvedItem.displayTitle,
                onSubmit: { newTitle, renameLocalFile in
                    let result = try await LibraryItemRenameService.shared.renameMedia(
                        itemID: resolvedItem.id,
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
        .onExitCommand {
            if DisplaySelectorManager.shared.isShowingSelector {
                DisplaySelectorManager.shared.handleCancel()
            } else if showSceneBakeRendererDialog {
                dismissSceneBakeRendererDialog()
            }
        }
        .glassAlert(t("需要重新登录 Steam"), isPresented: $showSteamLoginRequiredAlert,
                    message: steamLoginRequiredMessage,
                    actions: [
                        GlassAlertAction(t("settings.modules.closePending.later"), role: .cancel),
                        GlassAlertAction(t("打开设置")) {
                            openSteamLoginSettings()
                        }
                    ])
        .navigationBarBackButtonHidden(true)
        .onAppear {
            AppLogger.info(.media, "媒体详情页 onAppear",
                metadata: ["itemId": initialItem.id, "title": initialItem.title])
            isVisible = true
            onTransitionReady?()
            pinRemoteBackgroundIfNeeded()
            restoreSceneBakeProgressIfNeeded()
            setupNextItemDataSource()
            setupKeyboardMonitor()
        }
        .task {
            await loadDetailIfNeeded()
        }
        .task(id: backgroundImageRequest) {
            let request = backgroundImageRequest
            guard request.isActive else { return }
            let item = resolvedItem
            let resolved = await WallpaperTransitionImageLoader.mediaImageURL(
                item: item, record: previewRecord, isBaking: request.isBaking)
            guard !Task.isCancelled, request == backgroundImageRequest else { return }
            // 时段资源缺失时保留最后一帧，等待该段生成，不用通用或兄弟时段封面顶替。
            let urls = DetailCoverLoader.orderedSources(request.variant != nil ? [resolved] : [
                resolved, fallbackHeroImageURL, localWorkshopPreviewFallbackURL,
                item.posterURL, item.thumbnailURL
            ])
            backgroundImageResult = DetailBackgroundImageResult(request: request, urls: urls)
        }
        .onChange(of: preparedTransitionImage) { _, image in
            guard resolvedItem.id == initialItem.id, activeTransitionSeed != nil,
                  !isCardTransitionClosing, displayedVideoURL == nil, let image else { return }
            transitionSeed = image
        }
        .onChange(of: isCardTransitionActive) { _, active in
            guard !active, !isCardTransitionClosing else { return }
            synchronizeLoadedBackgroundCover()
        }
        .onChange(of: isPreparingTransitionImage) { _, preparing in
            guard !preparing, !isCardTransitionClosing else { return }
            synchronizeLoadedBackgroundCover()
        }
        .onChange(of: currentDownloadRecord?.timeBakeBundle?.lockRequestID) { _, _ in
            if previewSelection?.isConfirmed(by: currentDownloadRecord?.timeBakeBundle) == true {
                previewSelection = nil
            }
        }
        .onChange(of: resolvedItem.id) { _, itemID in
            previewSelection = nil
            transitionSeed = nil
            displayedVideoURL = nil
            loadedBackgroundCover = nil
            onDisplayedItemChange?(itemID)
            pinRemoteBackgroundIfNeeded()
            restoreSceneBakeProgressIfNeeded()
            hasWorkshopUpdateAvailable = false
            remoteWorkshopUpdatedAt = nil
            workshopUpdateItemID = nil
            Task { await checkWorkshopUpdateIfNeeded() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .sceneOfflineBakeProgressDidUpdate)) { notification in
            guard let notifItemID = notification.object as? String,
                  notifItemID == resolvedItem.id else { return }
            if let progress = notification.userInfo?["progress"] as? Double {
                if progress >= 1.0 {
                    isBakingScene = false
                    bakeProgress = 0
                    return
                }
                if !isBakingScene {
                    isBakingScene = true
                }
                updateSceneBakeProgress(progress)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .sceneOfflineBakeDidComplete)) { _ in
            // 失败时不会推 progress=1.0，用完成通知兜底清掉本页烘焙态
            if isBakingScene,
               SceneOfflineBakeProgressTracker.shared.progress(for: resolvedItem.id) == nil {
                isBakingScene = false
                bakeProgress = 0
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .sceneOfflineBakeThumbnailDidUpdate)) { notification in
            guard let itemID = notification.object as? String,
                  itemID == resolvedItem.id,
                  previewRecord?.previewTimeVariant == nil,
                  cachedSceneBakeVideoURL == nil,
                  (notification.userInfo?["coverRegen"] as? Bool) != true,
                  !isBackgroundPinnedToRemote else {
                return
            }
            isMediaLoaded = false
            mediaBackgroundEpoch &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .localMediaPosterDidUpdate)) { notification in
            guard let itemID = notification.object as? String,
                  itemID == resolvedItem.id,
                  cachedSceneBakeVideoURL == nil,
                  !isBackgroundPinnedToRemote else {
                return
            }
            isMediaLoaded = false
            mediaBackgroundEpoch &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .steamWorkshopLoginRequired)) { notification in
            guard let itemID = notification.object as? String,
                  itemID == resolvedItem.id else {
                return
            }
            let message = notification.userInfo?["message"] as? String
            presentSteamLoginRequired(message)
        }
        .onDisappear {
            isVisible = false
            ForegroundPrefetchManager.shared.stop(namespace: prefetchNamespace)
            removeKeyboardMonitor()
            SceneOfflineBakeService.stopPreview(reason: "mediaDetailDisappear:\(resolvedItem.id)")
            // 兜底：sheet 消失时取消可能仍在运行的自动下载任务，
            // 避免下载完成后对已关闭的 sheet 执行壁纸应用造成竞态
            autoDownloadTask?.cancel()
            autoDownloadTask = nil
        }
    }

    private var heroImageURL: URL {
        if let result = backgroundImageResult, result.request == backgroundImageRequest, let first = result.urls.first {
            return first
        }
        return fallbackHeroImageURL
    }

    /// Resource resolution runs asynchronously; keep the existing backdrop until it completes.
    private var fallbackHeroImageURL: URL {
        // 未下载打开的项：下载完成但还没有可播放资源（需烘焙）前，保持打开时的远程预览。
        if isBackgroundPinnedToRemote {
            return undownloadedStylePreviewImageURL
        }
        // 临时 1 秒烘焙不会写入 artifact，但会留下稳定的 item 级 JPEG poster。
        // 详情页应优先展示它，避免退化到 Workshop 的低分辨率 preview.*。
        if backgroundSceneBakeVideoURL == nil {
            if let posterURL = cachedSceneBakePosterURL {
                return posterURL
            }
            // 自动烘焙关闭时实时渲染只写 scene_realtime_*；不读它会让详情页
            // 一直停留在 Workshop 旧预览图。
            if let realtimePosterURL = cachedSceneRealtimePosterURL {
                return realtimePosterURL
            }
            if let posterURL = cachedLocalVideoPosterURL {
                return posterURL
            }
            if let previewURL = localWorkshopPreviewFallbackURL {
                return previewURL
            }
            return undownloadedStylePreviewImageURL
        }
        return resolvedItem.coverImageURL
    }

    /// 仅在不存在可播放的烘焙视频时读取静帧缓存。
    /// 烘焙正在收尾时继续沿用原有预览图，避免旧 poster 抢占即将切入的循环视频。
    private var cachedSceneBakePosterURL: URL? {
        guard cachedSceneBakeVideoURL == nil,
              let itemID = currentDownloadRecord?.item.id else {
            return nil
        }
        return VideoThumbnailCache.shared.cachedSceneBakePosterFileURLIfExists(itemID: itemID)
    }

    /// 自动烘焙关闭时实时渲染的临时抽帧静帧（`scene_realtime_*`）。
    /// 启用时间多变体时优先取当前时段命中的抽帧，再回退到最新抽帧。
    private var cachedSceneRealtimePosterURL: URL? {
        guard cachedSceneBakeVideoURL == nil,
              let record = currentDownloadRecord else {
            return nil
        }
        if let variantPoster = record.resolvedActiveTimeVariantPosterURL(at: .now) {
            return variantPoster
        }
        return VideoThumbnailCache.shared.latestSceneRealtimePosterFileURLIfExists(itemID: record.item.id)
    }

    /// 普通本地视频抽出的高清 poster。Scene 未烘焙时可作为详情页背景兜底，
    /// 避免 Scene 识别先关掉视频背景而静帧尚未接入，退化为黑底。
    private var cachedLocalVideoPosterURL: URL? {
        guard let videoURL = currentDownloadRecord?.resolvedVideoFileURL,
              Self.previewVideoExtensions.contains(videoURL.pathExtension.lowercased()) else {
            return nil
        }
        return VideoThumbnailCache.shared.cachedPosterJPEGFileURLIfExists(forLocalVideo: videoURL)
    }

    /// 「重新抽帧」的片源：烘焙成片优先，其次本地视频文件（含 Workshop 目录内视频）。
    /// 纯 scene/web（无视频、无烘焙）返回 nil，此时由现场抽帧兜底接手。
    private var coverRegenSourceVideoURL: URL? {
        if let baked = cachedSceneBakeVideoURL {
            return baked
        }
        // Web 工程里的 .webm / 素材视频是图层资源，不是壁纸成片：
        // AVFoundation 解不了 WebM/VP9，抽出来也不是合成后的画面。
        // 无烘焙的 web 项一律交给 WebKit 现场渲染，不把素材视频当片源。
        if isCurrentDownloadedWebProject { return nil }
        guard let record = currentDownloadRecord else { return nil }
        if let resolved = MediaItem.resolveLocalVideoFile(from: record.localFileURL) {
            return resolved
        }
        if Self.previewVideoExtensions.contains(record.localFileURL.pathExtension.lowercased()),
           FileExistenceCache.shared.fileExists(atPath: record.localFileURL.path) {
            return record.localFileURL
        }
        return nil
    }

    /// 无烘焙 scene 也可重抽：走渲染器现场抽帧（静态直出 PNG / 动态 1s 临时烘焙）。
    /// 有烘焙/本地视频的走视频路径；纯 scene 无视频无烘焙走该兜底。
    private var canRegenerateSceneRealtimePoster: Bool {
        isAlreadyDownloaded && isCurrentDownloadedSceneProject && currentDownloadRecord != nil
    }

    /// 无烘焙 web 也可重抽：走 WebKit 现场烘一小段后抽帧（不产烘焙产物）。
    /// 与 scene 同一条「自动抽帧」语义：没烘焙、没视频也要能出一张整屏封面。
    private var canRegenerateWebRealtimePoster: Bool {
        isAlreadyDownloaded && isCurrentDownloadedWebProject && currentDownloadRecord != nil
    }

    /// 有视频片源、或无烘焙 scene/web 可现场抽时展示「重新抽帧」。
    private var canRegenerateCoverFrame: Bool {
        isAlreadyDownloaded
            && (coverRegenSourceVideoURL != nil
                || canRegenerateSceneRealtimePoster
                || canRegenerateWebRealtimePoster)
    }

    /// 下载的 Workshop 工程自带预览图。静帧未生成前优先于远程 Steam 缩略图，
    /// 确保离线或远程预览失效时仍有可显示的本地背景。
    private var localWorkshopPreviewFallbackURL: URL? {
        // 未落地（下载中）的工程目录可能只有半截 preview.*，不能拿来当背景。
        guard isLocalContentSettled else { return nil }
        if let recordURL = currentDownloadRecord?.localFileURL,
           let previewURL = MediaItem.resolveLocalWorkshopPreviewImage(from: recordURL) {
            return previewURL
        }
        return localWorkshopPreviewImageURL(for: resolvedItem)
    }

    /// 列表/探索未下载时常用的封面：thumbnail 优先，再 poster。
    /// 必须只读当前 `resolvedItem`：作者列表/键盘切换会原地替换详情，
    /// 若仍优先 `initialItem`，背景会继续显示打开详情页时那张旧 GIF/封面。
    private var undownloadedStylePreviewImageURL: URL {
        // 远程/原始 thumbnail 最接近「未下载」详情观感
        let candidates: [URL?] = [
            resolvedItem.thumbnailURL,
            resolvedItem.posterURL,
            resolvedItem.coverImageURL
        ]

        for case let url? in candidates {
            if url.isFileURL {
                if FileExistenceCache.shared.fileExists(atPath: url.path) {
                    return url
                }
                continue
            }
            // 远程 URL 直接可用（Kingfisher 拉取）
            return url
        }
        return resolvedItem.thumbnailURL
    }

    private var previewVideoURL: URL? {
        // 仅在有可用烘焙 MP4 时用循环视频作详情背景
        if let backgroundSceneBakeVideoURL {
            return backgroundSceneBakeVideoURL
        }

        // 只有资源本身是视频时才播放本地视频；Scene/Web 工程内的素材视频不能当详情背景。
        if let localVideo = resolvedLocalPreviewVideoURL() {
            return localVideo
        }

        // 钉住远程背景：只沿用远程预览视频；resolvedItem 里注入的本地路径一律不用。
        if isBackgroundPinnedToRemote {
            if let preview = resolvedItem.previewVideoURL, !preview.isFileURL {
                return preview
            }
            return nil
        }

        // Scene / Web 等非视频工程没有烘焙成片时只显示静态 poster / preview，
        // 不播放工程内或远程预览视频。
        if isKnownNonVideoLocalProject || sceneOfflineBakeButtonVisible {
            return nil
        }

        if let preview = resolvedItem.previewVideoURL {
            if preview.isFileURL {
                guard FileExistenceCache.shared.fileExists(atPath: preview.path),
                      Self.previewVideoExtensions.contains(preview.pathExtension.lowercased()) else {
                    return nil
                }
                return preview
            }
            return preview
        }
        return nil
    }

    private static let previewVideoExtensions: Set<String> = ["mp4", "mov", "webm", "m4v", "mkv"]

    /// 已下载工程的明确内容类型。`nil` 表示没有 project.json，例如直接导入的普通视频。
    private var localProjectContentType: WorkshopContentType? {
        guard let localURL = currentDownloadRecord?.localFileURL else { return nil }
        return localResourceQueries.value(for: "local-project-content", context: localResourceContext) {
            let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: localURL)
            guard FileManager.default.fileExists(atPath: contentRoot.appendingPathComponent("project.json").path) else {
                return nil as WorkshopContentType?
            }
            return determineWorkshopContentType(at: contentRoot)
        }
    }

    private var isKnownNonVideoLocalProject: Bool {
        guard let localProjectContentType else { return false }
        if case .video = localProjectContentType {
            return false
        }
        return true
    }

    /// 从下载记录 / Workshop 本地路径解析可用于详情页背景循环的原始视频。
    /// 仅允许直接视频文件或 `project.json.type == "video"` 的工程。
    private func resolvedLocalPreviewVideoURL() -> URL? {
        guard isLocalContentSettled else { return nil }
        return localResourceQueries.value(for: "local-preview-video", context: localResourceContext) {
            resolveLocalPreviewVideoURLUncached()
        }
    }

    private func resolveLocalPreviewVideoURLUncached() -> URL? {
        // 下载中 steamcmd / 直链会边下边写进 Media/，此时磁盘兜底扫描会拿到半截文件。
        // 下载记录只在文件校验完成后写入，以它为「本地资源已落地」的唯一信号。
        guard isLocalContentSettled else { return nil }
        let fileCache = FileExistenceCache.shared
        var candidates: [URL] = []
        if let recordURL = currentDownloadRecord?.localFileURL {
            candidates.append(recordURL)
        }
        if let workshop = findLocalWorkshopFile(for: resolvedItem) {
            candidates.append(workshop)
        }

        var seen = Set<String>()
        for candidate in candidates {
            let path = candidate.standardizedFileURL.path
            guard seen.insert(path).inserted else { continue }
            guard fileCache.fileExists(atPath: path) else { continue }

            let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: candidate)
            let projectType: WorkshopContentType? = FileManager.default.fileExists(
                atPath: contentRoot.appendingPathComponent("project.json").path
            ) ? determineWorkshopContentType(at: contentRoot) : nil

            if let projectType, projectType != .video {
                continue
            }

            if Self.previewVideoExtensions.contains(candidate.pathExtension.lowercased()) {
                return candidate
            }
            // 明确 video 类型的 Workshop 工程：解析其实际视频文件。
            if let videoURL = MediaItem.resolveLocalVideoFile(from: candidate),
               fileCache.fileExists(atPath: videoURL.path) {
                return videoURL
            }
        }
        return nil
    }

    /// 下载 / 更新完成后：注入本地视频与预览图，让详情页背景立刻切到本地资源。
    /// 作者面板可原地切换详情；异步任务只能刷新其发起时对应的 item。
    @MainActor
    private func refreshResolvedItemAfterLocalDownload(for itemID: String) -> Bool {
        guard resolvedItem.id == itemID else { return false }
        localResourceQueries.invalidate()

        let merged = mediaItemByMergingAuthorMetadata(resolvedItem, fallback: resolvedItem)
        var item = itemWithLocalWorkshopVideo(merged)
        item = itemWithCorrectedWorkshopPageURL(item)

        // 普通媒体直链下载：下载记录是 mp4 时也写入 previewVideoURL
        if item.previewVideoURL == nil || !(item.previewVideoURL?.isFileURL ?? false),
           let localVideo = resolvedLocalPreviewVideoURL() {
            item = MediaItem(
                slug: item.slug,
                title: item.title,
                pageURL: item.pageURL,
                thumbnailURL: item.thumbnailURL,
                resolutionLabel: item.resolutionLabel,
                collectionTitle: item.collectionTitle,
                summary: item.summary,
                previewVideoURL: localVideo,
                previewVideoFallbackURL: item.previewVideoFallbackURL,
                posterURL: item.posterURL,
                tags: item.tags,
                exactResolution: item.exactResolution,
                durationSeconds: item.durationSeconds,
                downloadOptions: item.downloadOptions,
                sourceName: item.sourceName,
                isAnimatedImage: item.isAnimatedImage,
                subscriptionCount: item.subscriptionCount,
                favoriteCount: item.favoriteCount,
                viewCount: item.viewCount,
                ratingScore: item.ratingScore,
                authorName: item.authorName,
                authorSteamID: item.authorSteamID,
                authorAvatarURL: item.authorAvatarURL,
                fileSize: item.fileSize,
                createdAt: item.createdAt,
                updatedAt: item.updatedAt,
                customTitle: item.customTitle
            )
        }

        // 新落盘路径可能尚未进 FileExistenceCache，标记存在以免本帧仍判不存在
        if let recordURL = currentDownloadRecord?.localFileURL {
            FileExistenceCache.shared.markExisting(atPath: recordURL.path)
            if let nestedVideo = MediaItem.resolveLocalVideoFile(from: recordURL) {
                FileExistenceCache.shared.markExisting(atPath: nestedVideo.path)
            }
        }
        // FileExistenceCache has just learned newly written paths. Revoke an earlier negative
        // result from this same refresh before resolving the final background identity.
        localResourceQueries.invalidate()
        if let localVideo = resolvedLocalPreviewVideoURL() {
            FileExistenceCache.shared.markExisting(atPath: localVideo.path)
        }

        // 背景身份变了才重建并显示加载遮罩；钉住远程背景时 key 不变，
        // 若仍置 false 会因背景不重建、onReady 不再触发而卡在黑色遮罩。
        let previousBackgroundKey = mediaBackgroundIdentityKey
        resolvedItem = item
        if mediaBackgroundIdentityKey != previousBackgroundKey {
            isMediaLoaded = false
        }
        return true
    }

    private func detailScrollTopInset(viewportHeight: CGFloat, heroHidden: Bool) -> CGFloat {
        if heroHidden {
            return max(min(viewportHeight * 0.42, 380), 300)
        }
        return max(min(viewportHeight * 0.58, 520), 420)
    }

    @ViewBuilder
    private func fixedMediaBackground(width: CGFloat, height viewH: CGFloat) -> some View {
        ZStack {
            // 远程视频失败（如 CDN 鉴权）时仍有封面垫底，避免纯黑详情背景。
            let heroLayoutSize = CGSize(width: width, height: viewH)
            let heroDownsampleSize = backgroundImagePixelSize(viewport: heroLayoutSize)
            let backgroundVideoURL = activeBackgroundVideoURL
            let isVariant = previewRecord?.previewTimeVariant != nil
            let waitingForFrame = isVariant && backgroundVideoURL != nil && displayedVideoURL != backgroundVideoURL
            let showPosterUnderVideo = waitingForFrame || (backgroundVideoURL != nil && !(backgroundVideoURL?.isFileURL ?? true))
            let imageItemID = resolvedItem.id
            // 数据源重新解析期间也保留本项最后一次成功的封面，不能因重建背景闪回底色。
            let currentCover = loadedBackgroundCover.flatMap { $0.itemID == imageItemID ? $0.image : nil }
            if let currentCover, backgroundVideoURL == nil || showPosterUnderVideo {
                DetailCoverView(image: currentCover, playAnimation: backgroundVideoURL == nil, viewportSize: heroLayoutSize)
                    .frame(width: width, height: viewH).clipped()
            }
            if shouldActivateMediaBackground, let sources = backgroundImageResult,
               sources.request == backgroundImageRequest, backgroundVideoURL == nil || showPosterUnderVideo {
                Color.clear.task(id: DetailCoverLoader.Request(urls: sources.urls, size: heroDownsampleSize, variant: sources.request.variant)) {
                    let image = await DetailCoverLoader.load(sources.urls, size: heroDownsampleSize, refresh: coverForceRefresh)
                    guard !Task.isCancelled else { return }
                    guard resolvedItem.id == imageItemID, sources.request == backgroundImageRequest else { return }
                    coverForceRefresh = false
                    if let image {
                        loadedBackgroundCover = DisplayedCover(itemID: imageItemID, sources: sources.urls, image: image)
                        if isVariant { transitionSeed = nil }
                        synchronizeLoadedBackgroundCover()
                    }
                    // 失败也停止转圈，但不能撤掉点击列表时已经显示的封面。
                    if backgroundVideoURL == nil { isMediaLoaded = true }
                }
                .frame(width: width, height: viewH)
                .clipped()
            }

            if shouldActivateMediaBackground, let backgroundVideoURL {
                LoopingVideoBackgroundView(
                    url: backgroundVideoURL,
                    isMuted: isMuted,
                    fallbackURL: isVariant ? nil : resolvedItem.previewVideoFallbackURL,
                    onFirstFrame: { @MainActor in
                        guard resolvedItem.id == imageItemID,
                              activeBackgroundVideoURL == backgroundVideoURL else { return }
                        displayedVideoURL = backgroundVideoURL
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isMediaLoaded = true
                            transitionSeed = nil
                        }
                    },
                    onReady: { @MainActor in
                        guard resolvedItem.id == imageItemID,
                              activeBackgroundVideoURL == backgroundVideoURL else { return }
                        // Errors/timeouts also call onReady. Keep the seed until a real frame exists.
                        isMediaLoaded = true
                    }
                )
                .opacity(waitingForFrame ? 0 : 1)
                .onChange(of: backgroundVideoURL) { _, _ in displayedVideoURL = nil }
                .onDisappear { displayedVideoURL = nil }
            }

            if let seed = activeTransitionSeed {
                // 所有封面居中 fill，按全屏范围裁切。
                // 此层只复用点击时已显示的静帧，不触发 GIF 解码、抽帧或播放器。
                Image(nsImage: seed)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: viewH)
                    .clipped()
                    .allowsHitTesting(false)
            }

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

    private func backgroundImagePixelSize(viewport: CGSize) -> CGSize {
        WallpaperTransitionImageLoader.targetPixelSize(viewportSize: viewport, displayScale: displayScale)
    }

    private func synchronizeLoadedBackgroundCover() {
        guard let cover = loadedBackgroundCover, cover.itemID == resolvedItem.id,
              cover.sources == backgroundImageResult?.urls,
              !isCardTransitionActive, !isPreparingTransitionImage, !isCardTransitionClosing else { return }
        let image = cover.image
        if activeTransitionSeed != nil, previewVideoURL != nil { return }
        // 返回列表的转场只接收静图；GIF 由详情持有并播放。
        if image.kf.frameSource == nil { onTransitionImageReady?(resolvedItem.id, image) }
        transitionSeed = nil
    }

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

                    Text(mediaTitle)
                        .font(.system(size: 52, weight: .bold, design: .serif))
                        .tracking(-1.3)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .frame(maxWidth: 980)
                        .detailGlassTitleChrome()

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 0) {
                            metadataCapsules
                        }
                        // ScrollView 内容默认 leading：把 HStack 撑到视口宽，
                        // 内容窄时 .center 才生效居中，宽时溢出仍可横滑。
                        .containerRelativeFrame(.horizontal)
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .frame(maxWidth: 920)

                    buttonRowWithDividers

                    if sceneOfflineBakeButtonVisible {
                        sceneBakeActionRow
                    }
                }

                Text(statusText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .opacity(statusText.isEmpty ? 0 : 1)
            }
            .frame(maxWidth: 920)
            .frame(maxWidth: .infinity)
        }
        .frame(width: viewportWidth)
        .scaleEffect(x: 1, y: scaleY, anchor: .center)
        .offset(y: offsetY)
        .opacity(opacity)
        .animation(.easeOut(duration: 0.15), value: scrollOffset)
    }

    // MARK: - 顶部返回按钮（设置壁纸中禁用，下载时可返回）
    private var floatingBackButton: some View {
        let shouldBlockBack = isSettingWallpaper || displaySelectorManager.isShowingSelector
        return Button {
            if shouldBlockBack {
                AppLogger.warn(.ui, "返回被阻止：设置壁纸或选择显示器进行中",
                    metadata: [
                        "isSettingWallpaper": isSettingWallpaper,
                        "isShowingDisplaySelector": displaySelectorManager.isShowingSelector
                    ])
                return
            }
            onClose()
        } label: {
            DetailSheetCircleIconLabel(
                systemName: "chevron.left",
                foreground: shouldBlockBack ? .white.opacity(0.35) : .white.opacity(0.95),
                fontSize: 15,
                frameSide: 38
            )
            .detailGlassCircleChrome()
            .opacity(shouldBlockBack ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .disabled(shouldBlockBack)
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

    // MARK: - 桌搭工坊入口（媒体详情 → 桌搭工坊，使用当前静态封面/抽帧）

    /// 操作行玻璃圆钮：与静态壁纸详情页入口（爱心/预览旁）位置一致。
    private var deskStudioActionButton: some View {
        Button {
            openDeskStudioFromMediaDetail()
        } label: {
            if isPreparingDeskStudio {
                ZStack {
                    CustomProgressView(tint: .white, trackerTag: "MediaDetailSheet.deskStudio")
                        .scaleEffect(0.7)
                }
                .frame(width: 42, height: 42)
                .contentShape(Circle())
                .detailGlassCircleChrome()
            } else {
                DetailSheetCircleIconLabel(
                    systemName: "lamp.desk",
                    foreground: .white,
                    fontSize: 18
                )
                .detailGlassCircleChrome()
            }
        }
        .buttonStyle(.plain)
        .disabled(isPreparingDeskStudio || isSettingWallpaper)
        .opacity(isPreparingDeskStudio ? 0.75 : 1)
        .help(t("desk.detail.entryHelp"))
        .accessibilityLabel(Text(t("desk.detail.entry")))
    }

    private func openDeskStudioFromMediaDetail() {
        guard !isPreparingDeskStudio else { return }
        let target = resolvedItem
        let title = target.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = title.isEmpty ? target.id : title
        let coverURL = heroImageURL
        // 详情页已加载的封面作兜底（远程/代理拦截时的可靠来源）。
        let loadedCoverImage = loadedBackgroundCover?.itemID == target.id ? loadedBackgroundCover?.image : nil
        isPreparingDeskStudio = true
        Task { @MainActor in
            defer { isPreparingDeskStudio = false }
            // 1) 本地抽帧/烘焙封面/本地壁纸：直接复用文件。
            if coverURL.isFileURL, FileManager.default.fileExists(atPath: coverURL.path),
               DeskStudioAssets.isDecodableImage(at: coverURL) {
                DeskStudioWindowController.shared.show(withDetailArtwork: coverURL, title: displayTitle)
                return
            }
            // 2) 远程封面：先下载原始字节；失败则退回当前已显示的封面图（不依赖网络栈）。
            do {
                let (data, _) = try await URLSession.shared.data(from: coverURL)
                let ext = WallpaperViewModel.detectedImageFileExtension(for: data) ?? "jpg"
                let stored = try DeskStudioStore.shared.storeDetailArtworkData(data, fileExtension: ext)
                DeskStudioWindowController.shared.show(withDetailArtwork: stored, title: displayTitle)
            } catch {
                if let loadedCoverImage,
                   let tiff = loadedCoverImage.tiffRepresentation,
                   let bitmap = NSBitmapImageRep(data: tiff),
                   let png = bitmap.representation(using: .png, properties: [:]) {
                    do {
                        let stored = try DeskStudioStore.shared.storeDetailArtworkData(png, fileExtension: "png")
                        DeskStudioWindowController.shared.show(withDetailArtwork: stored, title: displayTitle)
                        return
                    } catch {
                        // fallthrough to alert
                    }
                }
                errorMessage = "\(t("desk.detail.loadFailed"))：\(error.localizedDescription)"
                showError = true
                AppLogger.error(.wallpaper, "从媒体详情页打开桌搭工坊失败", metadata: ["id": target.id, "error": error.localizedDescription])
            }
        }
    }

    private var detailCategoryBadge: some View {
        let subtitle = resolvedItem.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolution = resolvedItem.resolutionLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let badgeText: String = {
            if resolution.isEmpty || subtitle == resolution {
                return subtitle
            }
            if subtitle.isEmpty {
                return resolution
            }
            return "\(subtitle) · \(resolution)"
        }()
        return Text(badgeText)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white.opacity(0.85))
            .tracking(2)
            .padding(.horizontal, 16)
            .frame(height: 34)
            .detailGlassCapsuleChrome(level: .prominent)
    }

    private var metadataItems: [(label: String, value: String)] {
        var items: [(String, String)] = [
            (t("source"), resolvedItem.sourceName)
        ]

        // Workshop 源显示丰富的元数据胶囊（作者、订阅、浏览、评分、大小、类型）
        if resolvedItem.sourceName == t("wallpaperEngine") {
            if resolvedItem.authorSteamID != nil || resolvedItem.authorName != nil {
                items.append((t("author"), resolvedItem.authorName ?? t("unknown")))
            }
            let typeLabel = resolvedItem.resolutionLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !typeLabel.isEmpty {
                items.append((t("fileType"), typeLabel))
            }
            if let subs = resolvedItem.subscriptionCount, subs > 0 {
                items.append((t("subscriptions"), formatCount(subs)))
            }
            if let views = resolvedItem.viewCount, views > 0 {
                items.append((t("views"), formatCount(views)))
            }
            if let rating = resolvedItem.ratingScore {
                items.append((t("rating"), String(format: "%.1f", rating)))
            }
            if let fileSize = resolvedItem.fileSize, fileSize > 0 {
                items.append((t("size"), formatFileSize(fileSize)))
            }
        } else if VSThemesService.isVSThemesItem(resolvedItem) {
            if let author = resolvedItem.authorName?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
                items.append((t("author"), author))
            }
            let typeLabel = resolvedItem.resolutionLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            let exactRes = resolvedItem.exactResolution?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !VSThemesService.isVSThemesMobileItem(resolvedItem),
               !typeLabel.isEmpty,
               typeLabel != exactRes {
                items.append((t("fileType"), typeLabel))
            }
            if !exactRes.isEmpty {
                items.append((t("specs2"), exactRes))
            } else if VSThemesService.isVSThemesMobileItem(resolvedItem), !typeLabel.isEmpty {
                items.append((t("specs2"), typeLabel))
            }
            if let duration = resolvedItem.durationLabel {
                items.append((t("duration"), duration))
            }
            if let views = resolvedItem.viewCount, views > 0 {
                items.append((t("views"), formatCount(views)))
            }
            if let fileSize = resolvedItem.fileSize, fileSize > 0 {
                items.append((t("size"), formatFileSize(fileSize)))
            }
            if !resolvedItem.downloadOptions.isEmpty {
                items.append((t("download2"), "\(resolvedItem.downloadOptions.count) \(t("items"))"))
            }
        } else {
            // MotionBG / 其他源保持原有逻辑（空值守卫，避免详情未返回时渲染空规格胶囊）
            let exactRes = resolvedItem.exactResolution?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallbackRes = resolvedItem.resolutionLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !exactRes.isEmpty {
                items.append((t("specs2"), exactRes))
            } else if !fallbackRes.isEmpty {
                items.append((t("specs2"), fallbackRes))
            }
            if let duration = resolvedItem.durationLabel {
                items.append((t("duration"), duration))
            }
            if !resolvedItem.downloadOptions.isEmpty {
                items.append((t("download2"), "\(resolvedItem.downloadOptions.count) \(t("items"))"))
            }
        }

        return items
    }

    private func detailMetaCapsule(label: String, value: String, isLast: Bool = false, isInteractive: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
            Text(value)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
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
            if item.label == t("author"),
               resolvedItem.sourceName == t("wallpaperEngine"),
               resolvedItem.authorSteamID != nil {
                Button {
                    openAuthorSheet()
                } label: {
                    detailMetaCapsule(
                        label: item.label,
                        value: item.value,
                        isLast: index == metadataItems.count - 1,
                        isInteractive: true
                    )
                }
                .buttonStyle(.plain)
                .guideAnchor(.detailAuthorLink)
                .onHover { hovering in
                    if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                }
            } else {
                detailMetaCapsule(
                    label: item.label,
                    value: item.value,
                    isLast: index == metadataItems.count - 1
                )
            }
        }
    }

    private var sceneBakeActionRow: some View {
        let busy = isBakingScene || isRebakingVariants
        let progress = currentBatch?.fraction ?? (isRebakingVariants ? 0 : bakeProgress)
        return VStack(spacing: 8) {
            Text(busy ? sceneBakeProgressSubtitle : t("sceneBake.tierHint"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)

            if !busy {
                Text(t("sceneBake.memoryHint"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.42))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 520)
            }

            Button {
                // 「预渲染循环视频」= 应用/生成烘焙 MP4，不走实时 Web/Scene。
                // 有成片时直接把 MP4 设为视频壁纸（与 scene 非实时路径一致）。
                if let bakedURL = cachedSceneBakeVideoURL {
                    applyBakedLoopVideoAsWallpaper(bakedURL)
                } else if isCurrentDownloadedWebProject {
                    runWebOfflineBake(outputSize: currentBakeOutputSize, forceRebake: false)
                } else {
                    presentSceneBakeRendererDialog(forceRebake: false)
                }
            } label: {
                HStack(spacing: 8) {
                    if busy {
                        // 圆形进度条
                        ZStack {
                            // 背景圆圈
                            Circle()
                                .stroke(.white.opacity(0.2), lineWidth: 2.5)
                                .frame(width: 16, height: 16)

                            // 进度圆弧
                            Circle()
                                .trim(from: 0, to: progress)
                                .stroke(.white, lineWidth: 2.5)
                                .rotationEffect(.degrees(-90))
                                .frame(width: 16, height: 16)
                                .animation(.easeInOut(duration: 0.2), value: progress)
                        }
                        .frame(width: 16, height: 16)
                    } else {
                        Image(systemName: "film.stack")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    if busy {
                        Text("\(Int(progress * 100))%")
                            .font(.system(size: 14, weight: .semibold))
                            .monospacedDigit()
                    } else {
                        Text(t("sceneBake.button"))
                            .font(.system(size: 14, weight: .semibold))
                    }
                }
                .foregroundStyle(.white.opacity(0.95))
                .padding(.horizontal, 20)
                .frame(height: 40)
                .contentShape(Capsule())
                .detailGlassCapsuleChrome(level: .prominent)
            }
            .buttonStyle(.plain)
            .disabled(busy)

            if let cachedSceneBakeVideoURL {
                Text("\(t("sceneBake.cached")) · \(cachedSceneBakeVideoURL.lastPathComponent)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }

            if let record = currentDownloadRecord {
                timeBakeVariantControlBar(for: record)
            }

            if currentDownloadRecord?.sceneBakeEligibility?.flags.wallClockTime == true {
                Text(t("sceneBake.wallClockHint"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.4))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 520)
            }
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private func timeBakeVariantControlBar(for record: MediaDownloadRecord) -> some View {
        let bundle = previewRecord?.timeBakeBundle
        let isProbing = timeVariantScheduler.probingItemIDs.contains(record.item.id)
        let isVariantBaking = timeVariantScheduler.activeVariantBakeItemIDs.contains(record.item.id)
        let activeID = bundle?.targetVariant(at: .now)?.id ?? bundle?.activeVariantID
        let lockedID = bundle?.lockedVariantID

        VStack(spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: "clock.arrow.2.circlepath")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.72))

                    Text(t("timeBake.title"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.82))
                }

                HStack(spacing: 8) {
                    Menu {
                        Button(t("timeBake.mode.auto")) {
                            previewSelection = nil
                            WallpaperTimeVariantScheduler.shared.setMode(itemID: record.item.id, mode: .auto)
                        }
                        Divider()
                        ForEach(TimeBakePreset.allCases) { preset in
                            Button(t(preset.localizationKey)) {
                                previewSelection = nil
                                WallpaperTimeVariantScheduler.shared.setMode(
                                    itemID: record.item.id,
                                    mode: .custom,
                                    preset: preset
                                )
                            }
                        }
                        Divider()
                        Button(t("timeBake.mode.disabled")) {
                            previewSelection = nil
                            WallpaperTimeVariantScheduler.shared.setMode(itemID: record.item.id, mode: .disabled)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(timeBakeModeSummary(bundle))
                                .font(.system(size: 12, weight: .medium))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.72))
                        }
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .contentShape(Capsule(style: .continuous))
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .focusable(false)
                    .fixedSize()
                    .contentShape(Capsule(style: .continuous))
                    .detailGlassCapsuleChrome(level: .prominent)
                    .opacity(isRebakingVariants ? 0.55 : 1)
                    .disabled(isRebakingVariants)

                    if isProbing {
                        HStack(spacing: 6) {
                            CustomProgressView(
                                tint: .white,
                                scale: 0.55,
                                trackerTag: "MediaDetailSheet.timeBakeProbe"
                            )
                            Text(t("timeBake.probing"))
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .detailGlassCapsuleChrome(level: .prominent)
                    } else if let bundle, bundle.isEnabledAndActive {
                        let missingCount = bundle.variants.filter { $0.state != .ready }.count
                        if missingCount > 0 {
                            Button {
                                WallpaperTimeVariantScheduler.shared.bakeMissingVariants(itemID: record.item.id)
                            } label: {
                                HStack(spacing: 5) {
                                    if isVariantBaking {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "sparkles")
                                            .font(.system(size: 11, weight: .semibold))
                                    }
                                    Text("\(t("timeBake.bakeMissing")) (\(missingCount))")
                                        .font(.system(size: 12, weight: .medium))
                                }
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.horizontal, 12)
                                .frame(height: 28)
                                .contentShape(Capsule(style: .continuous))
                                .detailGlassCapsuleChrome(level: .prominent)
                            }
                            .buttonStyle(.plain)
                            .opacity(isVariantBaking || isRebakingVariants ? 0.6 : 1)
                            .disabled(isVariantBaking || isRebakingVariants)
                        }
                        if lockedID != nil {
                            Button {
                                selectTimeVariant(nil)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "lock.open")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text(t("timeBake.unlock"))
                                        .font(.system(size: 12, weight: .medium))
                                }
                                .foregroundStyle(.white.opacity(0.88))
                                .padding(.horizontal, 12)
                                .frame(height: 28)
                                .contentShape(Capsule(style: .continuous))
                                .detailGlassCapsuleChrome(level: .prominent)
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        Button {
                            let itemID = record.item.id
                            Task { @MainActor in
                                let result = await timeVariantScheduler.probeAndConfigure(
                                    itemID: itemID,
                                    reason: "detailSheet"
                                )
                                if result == nil {
                                    copyToastMessage = t("timeBake.probeFailed")
                                    showCopyLinkToast = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                        showCopyLinkToast = false
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "sun.horizon")
                                    .font(.system(size: 11, weight: .semibold))
                                Text(t("timeBake.probe"))
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundStyle(.white.opacity(0.92))
                            .padding(.horizontal, 12)
                            .frame(height: 28)
                            .contentShape(Capsule(style: .continuous))
                            .detailGlassCapsuleChrome(level: .prominent)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .glassContainer(spacing: 8)
            }

            if let bundle, bundle.isEnabledAndActive {
                HStack(spacing: 8) {
                    ForEach(bundle.variants) { variant in
                        let isActive = activeID == variant.id
                        let isLocked = lockedID == variant.id
                        Button {
                            let locked = previewRecord?.timeBakeBundle?.lockedVariantID
                            selectTimeVariant(locked == variant.id ? nil : variant.id)
                        } label: {
                            HStack(spacing: 5) {
                                timeBakeVariantStateIcon(variant.state, isLocked: isLocked)
                                Text(timeBakeVariantDisplayName(variant))
                                    .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                            }
                            .foregroundStyle(.white.opacity(isActive ? 0.98 : 0.78))
                            .padding(.horizontal, 11)
                            .frame(height: 28)
                            .contentShape(Capsule(style: .continuous))
                            .detailGlassCapsuleChrome(level: .prominent)
                            .overlay {
                                if isLocked || isActive {
                                    Capsule(style: .continuous)
                                        .stroke(
                                            isLocked ? Color.accentColor.opacity(0.9) : Color.white.opacity(0.45),
                                            lineWidth: 1.25
                                        )
                                        .allowsHitTesting(false)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .help("\(variant.timeRangeSummary) · \(TimeBakeClockFormatter.hhmm(forMinuteOfDay: variant.sampleMinuteOfDay))")
                    }
                }
                .glassContainer(spacing: 8)
            } else if let bundle, bundle.probedAt != nil, !bundle.isTimeDependent, bundle.mode == .auto {
                Text(t("timeBake.status.notTimeDependent"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private func timeBakeVariantStateIcon(_ state: TimeBakeVariantState, isLocked: Bool) -> some View {
        if isLocked {
            Image(systemName: "lock")
                .symbolRenderingMode(.monochrome)
                .font(.system(size: 9, weight: .semibold))
        } else {
            switch state {
            case .ready:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.green)
            case .baking:
                ProgressView()
                    .controlSize(.mini)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
            case .pending:
                Image(systemName: "circle.dashed")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private func timeBakeModeSummary(_ bundle: TimeBakeBundle?) -> String {
        guard let bundle else { return t("timeBake.mode.auto") }
        switch bundle.mode {
        case .disabled:
            return t("timeBake.mode.disabled")
        case .custom:
            return t(bundle.preset?.localizationKey ?? TimeBakePreset.fourPhase.localizationKey)
        case .auto:
            if bundle.isEnabledAndActive {
                return "\(t("timeBake.mode.auto")) · \(bundle.variants.count)"
            }
            return t("timeBake.mode.auto")
        }
    }

    private func timeBakeVariantDisplayName(_ variant: TimeBakeVariant) -> String {
        if variant.labelKey == "timeBake.slot.custom" {
            return TimeBakeClockFormatter.hhmm(forMinuteOfDay: variant.sampleMinuteOfDay)
        }
        return t(variant.labelKey)
    }

    private var currentBakeOutputSize: OfflineBakePixelSize {
        .forDisplay(bakeWindowAnchor?.window?.screen ?? NSScreen.screensOrderedForDisplay.first)
    }

    private func availableBakeSizeOptions() -> [BakeSizeOption] {
        let currentScreen = bakeWindowAnchor?.window?.screen ?? NSScreen.screensOrderedForDisplay.first
        let currentID = currentScreen?.wallpaperScreenIdentifier
        let size = OfflineBakePixelSize.forDisplay(currentScreen)
        let currentTitle = t("sceneBake.output.currentDisplay")
        var options = [BakeSizeOption(
            id: .current,
            title: currentScreen.map { "\(currentTitle) — \($0.localizedName)" } ?? currentTitle,
            size: size
        )]
        for (index, screen) in NSScreen.screensOrderedForDisplay.enumerated()
            where screen.wallpaperScreenIdentifier != currentID {
            options.append(.init(id: .display(screen.wallpaperScreenIdentifier),
                                 title: "\(t("display")) \(index + 1) — \(screen.localizedName)",
                                 size: .forDisplay(screen)))
        }
        options += [
            .init(id: .portrait, title: "9:16", size: size.fittingRatio(9, 16)),
            .init(id: .landscape, title: "16:9", size: size.fittingRatio(16, 9)),
            .init(id: .ultrawide, title: "21:9", size: size.fittingRatio(7, 3)),
        ]
        return options
    }

    private func refreshBakeSizeOptions() {
        let options = availableBakeSizeOptions()
        if bakeSizeOptions != options { bakeSizeOptions = options }
        if !options.contains(where: { $0.id == bakeSizeChoice }) { bakeSizeChoice = .current }
    }

    private var bakeSizePicker: some View {
        let ratioPresets: [BakeSizeOption] = bakeSizeOptions.filter {
            switch $0.id {
            case .portrait, .landscape, .ultrawide: return true
            default: return false
            }
        }
        let displayOptions = bakeSizeOptions.filter {
            switch $0.id {
            case .current, .display: return true
            default: return false
            }
        }
        let selectedSize = bakeSizeOptions.first(where: { $0.id == bakeSizeChoice })?.size
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(t("sceneBake.output.aspectRatio"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(LiquidGlassColors.textPrimary)
                Spacer(minLength: 12)
                if let selectedSize {
                    Text(String(format: t("sceneBake.output.dimensions"), "\(selectedSize.width) × \(selectedSize.height)"))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(LiquidGlassColors.textTertiary)
                        .contentTransition(.numericText())
                        .animation(AppFluidMotion.hoverEase, value: selectedSize)
                }
            }

            HStack(spacing: 8) {
                ForEach(ratioPresets) { preset in
                    bakeRatioChip(preset)
                }
                if !displayOptions.isEmpty {
                    bakeDisplayMenu(options: displayOptions)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 比例 chip：微缩形状 + 比例文字，选中态粉色 tint，替代原生灰底 Picker。
    private func bakeRatioChip(_ option: BakeSizeOption) -> some View {
        let isSelected = bakeSizeChoice == option.id
        return Button {
            withAnimation(AppFluidMotion.interactiveSpring) {
                bakeSizeChoice = option.id
            }
        } label: {
            HStack(spacing: 7) {
                bakeAspectGlyph(width: option.size.width, height: option.size.height)
                    .foregroundStyle(isSelected ? .white : Color.white.opacity(0.7))
                Text(option.title)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(isSelected ? .white : Color.white.opacity(0.92))
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .contentShape(Capsule())
            .liquidGlassSurface(
                isSelected ? .prominent : .subtle,
                tint: isSelected ? LiquidGlassColors.primaryPink.opacity(0.45) : nil,
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .help("\(option.title) · \(option.size.width) × \(option.size.height)")
    }

    /// 按真实比例画的微缩取景框，让 9:16 / 16:9 / 21:9 一眼可辨。
    private func bakeAspectGlyph(width: Int, height: Int) -> some View {
        let ratio = CGFloat(max(width, 1)) / CGFloat(max(height, 1))
        let side: CGFloat = 14
        let glyphWidth = ratio >= 1 ? side : side * ratio
        let glyphHeight = ratio >= 1 ? side / ratio : side
        return RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .strokeBorder(lineWidth: 1.5)
            .frame(width: glyphWidth, height: glyphHeight)
            .frame(width: side, height: side)
    }

    /// 显示器选项收进玻璃下拉（仓库 Menu + borderlessButton 约定），不再用系统灰底弹窗按钮。
    private func bakeDisplayMenu(options: [BakeSizeOption]) -> some View {
        let selected = options.first(where: { $0.id == bakeSizeChoice })
        return Menu {
            ForEach(options) { option in
                Button {
                    bakeSizeChoice = option.id
                } label: {
                    if option.id == bakeSizeChoice {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "display")
                    .font(.system(size: 12, weight: .semibold))
                Text(selected?.title ?? t("sceneBake.output.currentDisplay"))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(selected != nil ? .white : Color.white.opacity(0.92))
            .padding(.horizontal, 12)
            .frame(height: 34)
            .frame(maxWidth: .infinity)
            .contentShape(Capsule())
            .liquidGlassSurface(
                selected != nil ? .prominent : .subtle,
                tint: selected != nil ? LiquidGlassColors.primaryPink.opacity(0.45) : nil,
                in: Capsule()
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(maxWidth: .infinity)
    }

    private var sceneBakeRendererOverlay: some View {
        Group {
            if showSceneBakeRendererDialog {
                ZStack {
                    Color.black.opacity(0.58)
                        .ignoresSafeArea()
                        .onTapGesture {
                            dismissSceneBakeRendererDialog()
                        }

                    VStack(alignment: .leading, spacing: 18) {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "film.stack")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(LiquidGlassColors.primaryPink)
                                .frame(width: 34, height: 34)
                                .liquidGlassSurface(
                                    .prominent,
                                    tint: LiquidGlassColors.primaryPink.opacity(0.15),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )

                            VStack(alignment: .leading, spacing: 4) {
                                Text(t(sceneBakeShouldRebake ? "sceneBake.output.rebakeTitle" : "sceneBake.rendererDialog.title"))
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(.white)
                                Text(bakeDialogMessage)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.7))
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            Spacer()

                            Button {
                                dismissSceneBakeRendererDialog()
                            } label: {
                                DetailSheetCircleIconLabel(
                                    systemName: "xmark",
                                    foreground: .white,
                                    fontSize: 12,
                                    frameSide: 30
                                )
                                .detailGlassCircleChrome()
                            }
                            .buttonStyle(.plain)
                            .help(t("cancel"))
                        }

                        if sceneBakeShouldRebake {
                            bakeSizePicker
                        }
                        sceneBakeRendererRow(renderer: isCurrentDownloadedWebProject ? .wallpaperEngineWeb : .wallpaperWgpu)
                    }
                    .padding(22)
                    .frame(width: 520)
                    .liquidGlassSurface(
                        .prominent,
                        in: RoundedRectangle(cornerRadius: 26, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .stroke(.white.opacity(0.18), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.38), radius: 28, x: 0, y: 20)
                    .scaleEffect(sceneBakeDialogAnimating ? 1.0 : 0.88)
                    .opacity(sceneBakeDialogAnimating ? 1.0 : 0.0)
                }
                .zIndex(1200)
                .transition(.opacity)
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { note in
                    guard sceneBakeShouldRebake, let window = note.object as? NSWindow,
                          window === bakeWindowAnchor?.window else { return }
                    refreshBakeSizeOptions()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
                    if sceneBakeShouldRebake { refreshBakeSizeOptions() }
                }
                .onAppear {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        sceneBakeDialogAnimating = true
                    }
                }
            }
        }
    }

    private func sceneBakeRendererRow(renderer: SceneBakeRenderer) -> some View {
        let isWeb = renderer == .wallpaperEngineWeb
        let available = isWeb ? WallpaperEngineXBridge.resolvedLegacyCLIExecutableURL() != nil
            : SceneOfflineBakeService.isRendererAvailable(renderer)
        let isPreviewing = activeScenePreviewRenderer == renderer
        return HStack(spacing: 12) {
            Button {
                guard sceneBakeDialogAnimating else { return }
                let forceRebake = sceneBakeShouldRebake
                let outputSize: OfflineBakePixelSize
                if forceRebake {
                    guard let option = availableBakeSizeOptions().first(where: { $0.id == bakeSizeChoice }) else {
                        refreshBakeSizeOptions()
                        return
                    }
                    outputSize = option.size
                } else {
                    outputSize = currentBakeOutputSize
                }
                dismissSceneBakeRendererDialog()
                if forceRebake, let record = currentDownloadRecord, record.timeBakeBundle?.isEnabledAndActive == true {
                    runVariantRebake(itemID: record.id, outputSize: outputSize)
                } else if isWeb {
                    runWebOfflineBake(outputSize: outputSize, forceRebake: forceRebake)
                } else {
                    runSceneOfflineBake(renderer: renderer, outputSize: outputSize, forceRebake: forceRebake)
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: renderer == .wallpaperWgpu ? "sparkles.tv" : "terminal")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(available ? .white : .white.opacity(0.34))
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(sceneBakeShouldRebake ? t("sceneBake.output.start") : t("sceneBake.renderer.wgpu"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(available ? .white : .white.opacity(0.3))
                            .lineLimit(1)
                        Text(sceneBakeShouldRebake ? (isWeb ? "wallpaperengine-cli / Web" : "wallpaper-wgpu / Metal") : "metal / live")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.5))
                    }

                    Spacer()
                }
                .frame(height: 52)
                .padding(.horizontal, 14)
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .liquidGlassSurface(
                    available ? (isBakingScene ? .subtle : .prominent) : .subtle,
                    tint: available ? (renderer == .wallpaperWgpu ? LiquidGlassColors.primaryPink.opacity(0.18) : LiquidGlassColors.accentCyan.opacity(0.18)) : Color.black.opacity(0.22),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(available ? Color.white.opacity(0.10) : Color.clear, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(!available || isBakingScene)

            if !isWeb {
                Button {
                    previewSceneRenderer(renderer)
                } label: {
                    Image(systemName: isPreviewing ? "eye.fill" : "eye")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(available ? .white : .white.opacity(0.3))
                        .frame(width: 46, height: 52)
                        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .liquidGlassSurface(
                            .regular,
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(Color.white.opacity(0.08), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help(t("sceneBake.preview"))
                .disabled(!available)
            }
        }
    }

    private var bakeDialogMessage: String {
        guard sceneBakeShouldRebake else { return t("sceneBake.rendererDialog.message") }
        if let bundle = currentDownloadRecord?.timeBakeBundle, bundle.isEnabledAndActive {
            return String(format: t("timeBake.rebakeAll"), bundle.variants.count)
        }
        return t("sceneBake.output.rebakeMessage")
    }

    private func runVariantRebake(itemID: String, outputSize: OfflineBakePixelSize) {
        guard !isRebakingVariants else { return }
        requestedRebakeItemID = itemID
        Task { @MainActor in
            defer {
                if requestedRebakeItemID == itemID { requestedRebakeItemID = nil }
            }
            do {
                try await timeVariantScheduler.rebakeAll(itemID: itemID, outputSize: outputSize)
                guard resolvedItem.id == itemID else { return }
                scheduleSceneBakeSuccessFlash(applied: false)
            } catch {
                guard resolvedItem.id == itemID, !(error is CancellationError) else { return }
                errorMessage = Self.truncateErrorMessage(error.localizedDescription)
                showError = true
            }
        }
    }

    private func reBakeScene() {
        presentSceneBakeRendererDialog(forceRebake: true)
    }

    /// 「更多」菜单→「删除烘焙产物」执行体：保留静态预览图(poster)、删 MP4、并立即用静态图替换正在显示该烘焙的锁屏/桌面壁纸。
    /// sceneBakeEligibility 不动；用户后续仍可重新烘焙。
    @MainActor
    private func performDeleteSceneBakeKeepingPoster() async {
        guard !isDeletingBake else { return }
        guard let record = currentDownloadRecord,
              let artifact = record.sceneBakeArtifact else { return }
        let itemID = record.item.id
        let bakedVideoPath = artifact.videoPath
        let bakedVideoURL = URL(fileURLWithPath: bakedVideoPath)

        isDeletingBake = true
        defer { isDeletingBake = false }

        // 1. 兜底：若 poster 已被外部清理过，先从 MP4 抽帧生成（forceRegenerate: false，已存在则跳过）
        let posterURL: URL? = await VideoThumbnailCache.shared.sceneBakePosterJPEGFileURL(
            forLocalVideo: bakedVideoURL,
            itemID: itemID,
            forceRegenerate: false
        )

        // 2. 在删 MP4 之前快照"当前哪些屏在用这张烘焙视频"，删完才能正确把静态图推给它们
        let manager = VideoWallpaperManager.shared
        let affectedScreens: [NSScreen] = NSScreen.screens.filter { screen in
            guard let url = manager.videoURL(for: screen) else { return false }
            return url.standardizedFileURL.path == bakedVideoURL.standardizedFileURL.path
        }
        let affectedDisplayIDs: [UInt32] = affectedScreens.compactMap { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        }

        // 3. 删除烘焙 MP4 + 重置 artifact（保留 poster；保留 eligibility）
        MediaLibraryService.shared.clearSceneBakeArtifactKeepingPoster(itemID: itemID)

        // 4. 立刻切详情页背景：停用已删 MP4 → 未下载风格静态预览（不改桌面/锁屏）
        refreshDetailBackgroundAfterBakeDeleted(deletedBakePath: bakedVideoPath)

        // 5. 仅当确实有屏正在用这张烘焙视频，且 poster 可用时，立即用静态图替换锁屏/桌面
        guard let posterURL = posterURL,
              FileManager.default.fileExists(atPath: posterURL.path),
              !affectedScreens.isEmpty else {
            print("[MediaDetailSheet] deleteBake: skip lockscreen reset, affectedScreens=\(affectedScreens.count) posterExists=\(posterURL != nil)")
            return
        }

        let dynamicLockEnabled = WaifuXPreferences.shared.bool(forKey: "dynamic_lock_screen_enabled")
        if dynamicLockEnabled {
            // 动态锁屏（macOS 26+）：推静态图给锁屏扩展，扩展切到静态图渲染
            do {
                try await LockScreenWallpaperService.shared.cacheStaticImageSource(
                    imageURL: posterURL,
                    displayIDs: affectedDisplayIDs
                )
                print("[MediaDetailSheet] deleteBake: pushed static image to dynamic lock screen on displays=\(affectedDisplayIDs)")
            } catch {
                print("[MediaDetailSheet] deleteBake: cacheStaticImageSource failed: \(error)")
            }
        } else {
            // 普通锁屏：写桌面壁纸，系统锁屏自动跟随
            let fillOptions: [NSWorkspace.DesktopImageOptionKey: Any] = [
                .imageScaling: NSNumber(value: NSImageScaling.scaleProportionallyUpOrDown.rawValue),
                .allowClipping: true
            ]
            for screen in affectedScreens {
                do {
                    try NSWorkspace.shared.setDesktopImageURLForAllSpaces(posterURL, for: screen, options: fillOptions)
                    DesktopWallpaperSyncManager.shared.registerWallpaperSet(posterURL, for: screen, options: fillOptions)
                } catch {
                    print("[MediaDetailSheet] deleteBake: setDesktopImageURL failed on screen=\(screen.localizedName): \(error)")
                }
            }
            print("[MediaDetailSheet] deleteBake: set desktop poster on \(affectedScreens.count) screen(s): \(posterURL.path)")
        }
    }

    /// 删除烘焙产物后**仅**刷新详情页背景（不碰桌面/锁屏）：
    /// 失效存在性缓存、清掉指向 bake 的 preview、强制重建背景层 → 未下载风格静态预览。
    @MainActor
    private func refreshDetailBackgroundAfterBakeDeleted(deletedBakePath: String) {
        let cache = FileExistenceCache.shared
        cache.invalidate(atPath: deletedBakePath)
        let standardizedBakePath = (deletedBakePath as NSString).standardizingPath
        if standardizedBakePath != deletedBakePath {
            cache.invalidate(atPath: standardizedBakePath)
        }

        // Scene/Web 可烘焙项：删 bake 后详情不再保留任何视频预览 URL
        if sceneOfflineBakeButtonVisible {
            resolvedItem.previewVideoURL = nil
        } else if let preview = resolvedItem.previewVideoURL, preview.isFileURL {
            let previewPath = preview.standardizedFileURL.path
            if previewPath == standardizedBakePath || preview.path == deletedBakePath {
                resolvedItem.previewVideoURL = nil
            }
        }

        isMediaLoaded = false
        mediaBackgroundEpoch &+= 1

        // 静态图 onFailure 也会 loadFinished；再兜一层防止卡在黑色 LoadingOverlay
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !isMediaLoaded else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                isMediaLoaded = true
            }
        }
    }

    /// 「更多」菜单→「重新抽帧」：有视频走视频重抽，无烘焙 scene 走渲染器现场抽，
    /// 无烘焙 web 走 WebKit 现场烘一小段后抽帧。
    /// 烘焙项重抽 `scene_bake_*` 高清 poster + 列表小图；普通视频重抽高清 poster + 列表小图；
    /// 无烘焙 scene 现场抽 `scene_realtime_*`（静态直出 PNG / 动态 1s 临时烘焙）；
    /// 无烘焙 web 现场抽 `scene_realtime_*`（临时 6s 烘焙，不落烘焙产物）。
    /// 缓存文件路径不变（内容覆盖）：hero 靠 `coverForceRefresh` 跳过缓存重读一次，
    /// 库列表靠 `.sceneOfflineBakeThumbnailDidUpdate` 通知走既有刷新链路。
    private func regenerateCoverFrame() {
        guard currentDownloadRecord != nil, !isRegeneratingCover else { return }
        guard let record = currentDownloadRecord else { return }
        let itemID = record.item.id
        let bakedURL = cachedSceneBakeVideoURL
        let sourceURL = coverRegenSourceVideoURL
        // 现场抽帧的分派必须在这里取：Task 内已离开主线程上下文，不能再读 View 计算属性。
        let usesWebFallback = isCurrentDownloadedWebProject
        let canRenderFallback = canRegenerateSceneRealtimePoster || canRegenerateWebRealtimePoster
        guard bakedURL != nil || sourceURL != nil || canRenderFallback else { return }
        // 用户主动抽帧＝要看新封面，解除「钉住远程背景」。
        pinnedRemoteBackgroundItemID = nil
        isRegeneratingCover = true
        Task {
            var freshURLs: [URL] = []
            var success = false
            if let baked = bakedURL {
                if let poster = await VideoThumbnailCache.shared.sceneBakePosterJPEGFileURL(
                    forLocalVideo: baked,
                    itemID: itemID,
                    forceRegenerate: true
                ) {
                    freshURLs.append(poster)
                    success = true
                }
                if let list = await VideoThumbnailCache.shared.regenerateListThumbnailJPEGFileURL(forLocalVideo: baked) {
                    freshURLs.append(list)
                    success = true
                }
            }
            if let videoURL = sourceURL, videoURL != bakedURL {
                if let list = await VideoThumbnailCache.shared.regenerateListThumbnailJPEGFileURL(forLocalVideo: videoURL) {
                    freshURLs.append(list)
                    success = true
                }
                if let poster = await VideoThumbnailCache.shared.regeneratePosterJPEGFileURL(forLocalVideo: videoURL) {
                    freshURLs.append(poster)
                    success = true
                }
            }
            // 现场抽帧：视频片源缺失或抽帧失败时兜底。
            // scene 走渲染器（静态直出 PNG / 动态 1s 临时烘焙），web 走 WebKit 临时烘焙后抽帧。
            // 两条都不写烘焙产物，只覆盖 `scene_realtime_*`。
            var fallbackError: Error?
            if !success, canRenderFallback {
                let fallbackRecord: MediaDownloadRecord? = await MainActor.run { currentDownloadRecord }
                if let fallbackRecord {
                    do {
                        let poster: URL?
                        if usesWebFallback {
                            poster = try await WebOfflineBakeService.regenerateDetailRealtimePoster(
                                record: fallbackRecord,
                                reason: "detail-regen"
                            )
                        } else {
                            poster = await SceneOfflineBakeService.regenerateDetailRealtimePoster(
                                record: fallbackRecord,
                                reason: "detail-regen"
                            )
                        }
                        if let poster {
                            freshURLs.append(poster)
                            success = true
                        }
                    } catch {
                        fallbackError = error
                    }
                }
            }
            // 清 Kingfisher 原图 + 512 降采样变体（与烘焙链路同口径），库列表刷新靠通知。
            let processor = DownsamplingImageProcessor(size: CGSize(width: 512, height: 512))
            for url in freshURLs {
                try? await ImageCache.default.removeImage(forKey: url.cacheKey)
                try? await ImageCache.default.removeImage(
                    forKey: url.cacheKey,
                    processorIdentifier: processor.identifier
                )
            }
            await MainActor.run {
                // 库列表（我的库/探索网格）走既有通知刷新；自带 coverRegen 标记，
                // 本 sheet 的通知接收器会跳过（此处已手动刷新，避免 epoch 双 bump）。
                if success, let displayURL = freshURLs.first {
                    NotificationCenter.default.post(
                        name: .sceneOfflineBakeThumbnailDidUpdate,
                        object: itemID,
                        userInfo: ["thumbnailURL": displayURL, "coverRegen": true]
                    )
                }
                coverForceRefresh = success
                mediaBackgroundEpoch &+= 1
                isRegeneratingCover = false
                if success {
                    sceneBakeStatusFlash = t("已重新抽帧")
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        if sceneBakeStatusFlash == t("已重新抽帧") {
                            sceneBakeStatusFlash = nil
                        }
                    }
                } else if let fallbackError {
                    // 现场渲染失败（权限 / 内存 / CLI 退出码）比「找不到视频」更具体，优先展示。
                    errorNeedsScreenCaptureSettings = Self.isScreenCapturePermissionError(fallbackError)
                    errorMessage = Self.truncateErrorMessage(fallbackError.localizedDescription)
                    showError = true
                } else {
                    errorMessage = t("抽帧失败：没有可用的视频源，现场渲染也未产出封面")
                    showError = true
                }
            }
        }
    }

    private func presentSceneBakeRendererDialog(forceRebake: Bool) {
        guard currentDownloadRecord != nil, !isBakingScene else { return }
        sceneBakeShouldRebake = forceRebake
        if forceRebake {
            bakeSizeChoice = .current
            refreshBakeSizeOptions()
        }
        sceneBakeDialogAnimating = false
        showSceneBakeRendererDialog = true
    }

    private func dismissSceneBakeRendererDialog() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
            sceneBakeDialogAnimating = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            showSceneBakeRendererDialog = false
        }
    }

    private func previewSceneRenderer(_ renderer: SceneBakeRenderer) {
        guard let record = currentDownloadRecord else { return }
        do {
            try SceneOfflineBakeService.preview(record: record, renderer: renderer)
            activeScenePreviewRenderer = renderer
        } catch {
            errorMessage = Self.truncateErrorMessage(error.localizedDescription)
            showError = true
        }
    }

    private func updateSceneBakeProgress(_ progress: Double) {
        guard progress.isFinite else { return }
        let clamped = min(max(progress, 0.0), 0.99)
        bakeProgress = max(bakeProgress, clamped)
    }

    /// 详情页重建后从全局 tracker 恢复进行中的烘焙 UI（关闭再进入不会丢进度条）
    private func restoreSceneBakeProgressIfNeeded() {
        if let progress = SceneOfflineBakeProgressTracker.shared.progress(for: resolvedItem.id) {
            isBakingScene = true
            bakeProgress = progress
        } else if isBakingScene {
            // 切换到别的 item 或烘焙已结束：清掉陈旧本地态
            isBakingScene = false
            bakeProgress = 0
        }
    }

    private func runSceneOfflineBake(renderer: SceneBakeRenderer, outputSize: OfflineBakePixelSize, forceRebake: Bool) {
        guard let record = currentDownloadRecord else { return }
        if isBakingScene { return }
        isBakingScene = true
        bakeProgress = 0
        errorMessage = ""
        // 仅首次烘焙 + 单显示器时自动设壁纸；「重新烘焙」只更新缓存，不改当前壁纸
        let shouldAutoApplyAfterBake = !forceRebake && NSScreen.screens.count <= 1
        Task {
            if !forceRebake,
               SceneOfflineBakeService.hasCachedArtifact(record: record, renderer: renderer),
               let artifact = record.sceneBakeArtifact,
               artifact.width == outputSize.width, artifact.height == outputSize.height {
                let videoURL = URL(fileURLWithPath: artifact.videoPath)
                _ = await VideoThumbnailCache.shared.sceneBakePosterJPEGFileURL(
                    forLocalVideo: videoURL,
                    itemID: record.item.id
                )
                await MainActor.run {
                    isBakingScene = false
                    bakeProgress = 0
                    if shouldAutoApplyAfterBake,
                       SceneOfflineBakeService.isUsableBakedVideo(at: videoURL) {
                        // 预渲染意图：直接应用烘焙 MP4，不走实时 renderer
                        applyBakedLoopVideoAsWallpaper(videoURL)
                    } else {
                        sceneBakeStatusFlash = t("sceneBake.cached")
                    }
                }
                return
            }
            do {
                let artifact = try await SceneOfflineBakeService.bake(
                    record: record, renderer: renderer, outputSize: outputSize, forceRebake: forceRebake
                ) { progress in
                    updateSceneBakeProgress(progress)
                }
                let videoURL = URL(fileURLWithPath: artifact.videoPath)

                await MainActor.run {
                    isBakingScene = false
                    bakeProgress = 0
                    if shouldAutoApplyAfterBake {
                        // 实时渲染：桌面已由实时引擎渲染，不自动覆盖；仅缓存
                        if WaifuXPreferences.shared.bool(forKey: "scene_realtime_rendering_enabled") {
                            sceneBakeStatusFlash = t("sceneBake.cached")
                            print("[MediaDetailSheet] 实时渲染模式：烘焙完成，产物已缓存（锁屏/companion 由统一 apply 路径处理）")
                        } else if SceneOfflineBakeService.isUsableBakedVideo(at: videoURL) {
                            scheduleSceneBakeSuccessFlash()
                            applyBakedLoopVideoAsWallpaper(videoURL)
                        } else {
                            scheduleSceneBakeSuccessFlash()
                        }
                    } else {
                        // 重新烘焙 / 多显示器：只缓存，不自动改壁纸
                        scheduleSceneBakeSuccessFlash(applied: false)
                    }
                }
            } catch let error as BakeError where error == .cancelled {
                await MainActor.run {
                    isBakingScene = false
                    bakeProgress = 0
                }
            } catch {
                await MainActor.run {
                    isBakingScene = false
                    bakeProgress = 0
                    errorMessage = Self.truncateErrorMessage(error.localizedDescription)
                    showError = true
                }
            }
        }
    }

    private func runWebOfflineBake(outputSize: OfflineBakePixelSize, forceRebake: Bool) {
        guard let record = currentDownloadRecord, !isBakingScene else { return }

        isBakingScene = true
        bakeProgress = 0
        errorMessage = ""
        let shouldAutoApplyAfterBake = !forceRebake && NSScreen.screens.count <= 1

        Task {
            if !forceRebake,
               SceneOfflineBakeService.hasCachedArtifact(record: record, renderer: .wallpaperEngineWeb),
               let artifact = record.sceneBakeArtifact,
               artifact.width == outputSize.width, artifact.height == outputSize.height,
               let videoURL = cachedSceneBakeVideoURL {
                _ = await VideoThumbnailCache.shared.sceneBakePosterJPEGFileURL(
                    forLocalVideo: videoURL,
                    itemID: record.item.id
                )
                await MainActor.run {
                    isBakingScene = false
                    bakeProgress = 0
                    if shouldAutoApplyAfterBake {
                        // 与 scene 缓存命中一致：预渲染意图 → 应用烘焙 MP4
                        applyBakedLoopVideoAsWallpaper(videoURL)
                    } else {
                        sceneBakeStatusFlash = t("sceneBake.cached")
                    }
                }
                return
            }

            do {
                let artifact = try await WebOfflineBakeService.bake(
                    record: record, outputSize: outputSize, forceRebake: forceRebake
                ) { progress in
                    updateSceneBakeProgress(progress)
                }
                let videoURL = URL(fileURLWithPath: artifact.videoPath)
                await MainActor.run {
                    isBakingScene = false
                    bakeProgress = 0
                    if shouldAutoApplyAfterBake {
                        // 与 scene 一致：实时开着只缓存；非实时则应用烘焙循环视频
                        if WaifuXPreferences.shared.bool(forKey: "scene_realtime_rendering_enabled") {
                            sceneBakeStatusFlash = t("sceneBake.cached")
                            print("[MediaDetailSheet] 实时渲染模式：Web 烘焙完成，产物已缓存（不覆盖当前实时壁纸）")
                        } else if SceneOfflineBakeService.isUsableBakedVideo(at: videoURL) {
                            scheduleSceneBakeSuccessFlash()
                            applyBakedLoopVideoAsWallpaper(videoURL)
                        } else {
                            scheduleSceneBakeSuccessFlash()
                        }
                    } else {
                        scheduleSceneBakeSuccessFlash(applied: false)
                    }
                }
            } catch {
                await MainActor.run {
                    isBakingScene = false
                    bakeProgress = 0
                    errorNeedsScreenCaptureSettings = Self.isScreenCapturePermissionError(error)
                    errorMessage = Self.truncateErrorMessage(error.localizedDescription)
                    showError = true
                }
            }
        }
    }

    /// 将已烘焙的循环 MP4 设为视频壁纸（预渲染按钮 / 烘焙完成后的非实时路径）。
    /// 直接传视频文件，避免再走 Workshop 根路径触发实时 Web/Scene。
    private func applyBakedLoopVideoAsWallpaper(_ bakedVideoURL: URL) {
        guard SceneOfflineBakeService.isUsableBakedVideo(at: bakedVideoURL) else {
            sceneBakeStatusFlash = t("sceneBake.cached")
            return
        }
        let screens = NSScreen.screens
        let run: (NSScreen?) -> Void = { [self] selectedScreen in
            applyingWallpaperStatusKey = "applyingWallpaper.video"
            isSettingWallpaper = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [self] in
                guard isSettingWallpaper else { return }
                isSettingWallpaper = false
            }
            Task { @MainActor in
                do {
                    let isGlobalDisplaySyncEnabled = WallpaperSchedulerService.shared.isGlobalDisplaySyncEnabled
                    let targetScreens = isGlobalDisplaySyncEnabled
                        ? NSScreen.screens
                        : selectedScreen.map { [$0] }
                    var options = LocalWallpaperApplyService.Options(
                        animatedTransition: true,
                        requirePlaybackEndSupport: false,
                        muted: isMuted,
                        generatePosterFromVideoIfNeeded: true,
                        sceneBakeItemID: currentDownloadRecord?.item.id,
                        bakedVideoPath: bakedVideoURL.path,
                        usesSharedVideoDecoder: isGlobalDisplaySyncEnabled,
                        reason: "baked-loop-apply"
                    )
                    options.bakedVideoPath = bakedVideoURL.path
                    let applied = try await LocalWallpaperApplyService.apply(
                        localURL: bakedVideoURL,
                        targetScreens: targetScreens,
                        options: options
                    )
                    guard applied else {
                        throw LocalWallpaperApplyService.ApplyError.failed(t("壁纸应用未完成"))
                    }
                    WallpaperSchedulerService.shared.notifyManualWallpaperChange(
                        screenID: isGlobalDisplaySyncEnabled ? nil : selectedScreen?.wallpaperScreenIdentifier
                    )
                    sceneBakeStatusFlash = t("sceneBake.cached")
                } catch {
                    errorMessage = Self.truncateErrorMessage(error.localizedDescription)
                    showError = true
                }
                isSettingWallpaper = false
            }
        }

        if WallpaperSchedulerService.shared.isGlobalDisplaySyncEnabled {
            run(nil)
        } else if screens.count > 1 || DSHHarnessBridge.shared.availability.isAvailable {
            DisplaySelectorManager.shared.showSelector(
                title: t("setWallpaper"),
                message: screens.count > 1 ? t("multiDisplayDetected") : t("setWallpaper.chooseTarget"),
                onSelectDSH: { [self] in applyToDeepSeekHarness(localContent: bakedVideoURL) }
            ) { selected in
                run(selected)
            }
        } else {
            run(screens.first)
        }
    }

    /// Workshop 视频/烘焙成片：锁屏海报优先用本地 project 预览图，其次 item.posterURL
    private var preferredWorkshopPosterForVideo: URL? {
        localWorkshopPreviewImageURL(for: resolvedItem) ?? resolvedItem.posterURL
    }

    @MainActor
    private func preferredPosterFrame(for videoURL: URL, preferPosterFrameFromVideo: Bool) async -> URL? {
        guard preferPosterFrameFromVideo else { return nil }
        if let record = currentDownloadRecord,
           let artifact = record.sceneBakeArtifact,
           artifact.videoPath == videoURL.path {
            return await VideoThumbnailCache.shared.sceneBakePosterJPEGFileURL(
                forLocalVideo: videoURL,
                itemID: record.item.id
            )
        }
        return await VideoThumbnailCache.shared.posterJPEGFileURL(forLocalVideo: videoURL)
    }

    private var buttonRowWithDividers: some View {
        HStack(spacing: 16) {
            HStack(spacing: 16) {
                dividerLine
                    .frame(width: 70)

                Button {
                    viewModel.toggleFavorite(resolvedItem)
                } label: {
                    DetailSheetCircleIconLabel(
                        systemName: viewModel.isFavorite(resolvedItem) ? "heart.fill" : "heart",
                        foreground: viewModel.isFavorite(resolvedItem) ? Color(hex: "FF5A7D") : .white
                    )
                    .detailGlassCircleChrome()
                }
                .buttonStyle(.plain)

                if isAlreadyDownloaded {
                    Button {
                        Task { await previewWallpaper() }
                    } label: {
                        DetailSheetCircleIconLabel(systemName: "arrow.up.backward.and.arrow.down.forward")
                            .detailGlassCircleChrome()
                    }
                    .buttonStyle(.plain)
                    .help(t("preview"))
                }

                // 桌搭工坊入口（与静态壁纸详情页操作行同位置）：仅 Debug 可见，把当前封面/抽帧带入工坊。
                if ModuleAvailability.isDeskStudioEnabled {
                    deskStudioActionButton
                }
            }

            Button {
                setAsDesktopWallpaper()
            } label: {
                HStack(spacing: 10) {
                    if isSettingWallpaper {
                        CustomProgressView(tint: .white, trackerTag: "MediaDetailSheet.setWallpaper")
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
                .foregroundStyle(.white)
                .padding(.horizontal, 28)
                .frame(height: 46)
                .contentShape(Capsule())
                .detailPrimaryGlassButtonChrome()
            }
            .buttonStyle(.plain)
            .disabled(isSettingWallpaper)

            HStack(spacing: 16) {
                Button {
                    let newMuted = !isMuted
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isMuted = newMuted
                    }
                } label: {
                    DetailSheetCircleIconLabel(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .detailGlassCircleChrome()
                }
                .buttonStyle(.plain)

                Button {
                    if isDownloading { return }
                    if canUpdateWorkshopDownload {
                        updateWorkshopDownload()
                    } else if !isAlreadyDownloaded {
                        downloadMedia()
                    }
                } label: {
                    ZStack {
                        if isDownloading {
                            CustomProgressView(tint: .white, trackerTag: "MediaDetailSheet.download")
                                .scaleEffect(0.7)
                        }
                        DetailSheetCircleIconLabel(systemName: downloadActionSystemName)
                            .opacity(isDownloading ? 0 : 1)
                    }
                    .frame(width: 42, height: 42)
                    .contentShape(Circle())
                    .detailGlassCircleChrome(
                        tint: (canUpdateWorkshopDownload || isWorkshopUpdateFlow)
                            ? Color.accentColor.opacity(0.28)
                            : nil
                    )
                }
                .buttonStyle(.plain)
                .disabled(isDownloading || (isAlreadyDownloaded && !canUpdateWorkshopDownload))
                .help(
                    (canUpdateWorkshopDownload || isWorkshopUpdateFlow)
                        ? t("workshop.updateAvailable")
                        : (isAlreadyDownloaded ? t("downloaded") : t("download"))
                )

                Button {
                    showMoreOptionsPopover = true
                } label: {
                    DetailSheetCircleIconLabel(systemName: "ellipsis")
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
                    .frame(width: 70)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
        .glassContainer(spacing: 16)
        .guideAnchor(.detailActionRow)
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

    // MARK: - 液态玻璃更多菜单
    @ViewBuilder
    private var morePopoverMenuContent: some View {
        VStack(spacing: 0) {
            if isAlreadyDownloaded {
                Button {
                    // 不关闭菜单，保持锚点有效
                    shareDownloadedMediaFile()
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
            .disabled(isSettingWallpaper || isDownloading || isWorkshopUpdateFlow)

            if canRedownloadItem {
                Button {
                    showMoreOptionsPopover = false
                    showRedownloadConfirm = true
                } label: {
                    HStack {
                        Image(systemName: "arrow.clockwise.circle")
                        Text(t("library.redownload.item"))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .disabled(isDownloading || isResettingVideoOptimization || isWorkshopUpdateFlow)
            }

            copySourceLinkButton

            if let finderURL = currentShowInFinderURL {
                Button {
                    showMoreOptionsPopover = false
                    NSWorkspace.shared.activateFileViewerSelecting([finderURL])
                } label: {
                    HStack {
                        Image(systemName: "folder")
                        Text(t("showInFinder"))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
            }

            // 推送到手机（已下载的 WE 壁纸：scene/video/图片均可）
            if mobilePushButtonVisible {
                Button {
                    showMoreOptionsPopover = false
                    startMobilePush()
                } label: {
                    HStack {
                        Image(systemName: isPreparingMobilePush ? "hourglass" : "iphone.gen3.radiowaves.left.and.right")
                        Text(isPreparingMobilePush ? t("正在准备…") : t("推送到手机（安卓）"))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .disabled(isPreparingMobilePush)
            }

            // 重新烘焙（仅 Scene 类型已下载壁纸）
            if sceneOfflineBakeButtonVisible {
                Button {
                    showMoreOptionsPopover = false
                    reBakeScene()
                } label: {
                    HStack {
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text(t("重新烘焙"))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .disabled(isBakingScene || isRebakingVariants || timeVariantScheduler.activeVariantBakeItemIDs.contains(resolvedItem.id))
            }

            // 删除烘焙产物（保留静态预览图，删除后立即用静态图替换正在显示的锁屏/桌面）
            if cachedSceneBakeVideoURL != nil {
                Button {
                    showMoreOptionsPopover = false
                    showDeleteBakeConfirm = true
                } label: {
                    HStack {
                        Image(systemName: "trash")
                        Text(t("删除烘焙产物"))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .disabled(isBakingScene || isRebakingVariants || isDeletingBake)
            }

            // 重新抽帧：有视频走视频重抽，无烘焙 scene 走渲染器现场抽（详情背景 + 库列表共用同一份缓存文件）
            if canRegenerateCoverFrame {
                Button {
                    showMoreOptionsPopover = false
                    regenerateCoverFrame()
                } label: {
                    HStack {
                        Image(systemName: isRegeneratingCover ? "arrow.triangle.2.circlepath" : "photo.badge.checkmark")
                        Text(isRegeneratingCover ? t("正在抽帧…") : t("重新抽帧"))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .disabled(isRegeneratingCover || isBakingScene || isRebakingVariants || isDeletingBake)
            }

            // 视频转码（检测到 B 帧+高码率时显示，转码后自动消失）
            if isAlreadyDownloaded,
               let localURL = currentDownloadRecord?.localFileURL,
               let videoURL = MediaItem.resolveLocalVideoFile(from: localURL),
               VideoTranscodeService.needsTranscode(videoURL) {
                Button {
                    showMoreOptionsPopover = false
                    Task {
                        isTranscodingVideo = true
                        transcodeVideoProgress = 0
                        _ = await VideoTranscodeService.ensureSeekFriendly(videoURL) { progress in
                            Task { @MainActor in
                                transcodeVideoProgress = progress
                            }
                        }
                        isTranscodingVideo = false
                        sceneBakeStatusFlash = t("完成了")
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            sceneBakeStatusFlash = nil
                        }
                    }
                } label: {
                    HStack {
                        Image(systemName: isTranscodingVideo ? "arrow.triangle.2.circlepath" : "film")
                        Text(isTranscodingVideo ? String(format: t("transcodingToast"), Int(transcodeVideoProgress * 100)) : t("transcodingVideo"))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .disabled(isTranscodingVideo)
            }

            if let optimizationVideoURL = currentOptimizationVideoURL,
               shouldShowVideoOptimizationSection(videoURL: optimizationVideoURL) {
                Rectangle()
                    .fill(Color.white.opacity(0.15))
                    .frame(height: 1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
            }

            if let optimizationVideoURL = currentOptimizationVideoURL,
               let statusTitle = videoOptimizationStatusTitle(videoURL: optimizationVideoURL) {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                    Text(statusTitle)
                    Spacer()
                }
                .foregroundStyle(Color(hex: "30D158"))
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }

            if let optimizationVideoURL = currentOptimizationVideoURL,
               shouldShowVideoOptimizationMenuItem(videoURL: optimizationVideoURL) {
                videoOptimizationMenuItem(videoURL: optimizationVideoURL)
            }

            // 复制静态图片
            if isAlreadyDownloaded || WallpaperEngineXBridge.shared.isControllingExternalEngine {
                Button {
                    showMoreOptionsPopover = false
                    copyStaticImageToPasteboard()
                } label: {
                    HStack {
                        Image(systemName: "photo.on.rectangle")
                        Text(t("复制静态图片"))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
            }

            // 仅在存在可用的 Scene 烘焙 MP4 时展示。
            if let bakedVideoURL = cachedSceneBakeVideoURL {
                Button {
                    showMoreOptionsPopover = false
                    copyBakedSceneVideoToPasteboard(bakedVideoURL)
                } label: {
                    HStack {
                        Image(systemName: "doc.on.doc")
                        Text(t("复制烘焙资源"))
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
            }

            if canRenameInLibrary {
                Rectangle()
                    .fill(Color.white.opacity(0.15))
                    .frame(height: 1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)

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
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .frame(minWidth: 192)
    }

    private var copySourceLinkButton: some View {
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
    }

    /// Prefer the concrete local video (or workshop root) so Finder can select it.
    private var currentShowInFinderURL: URL? {
        let candidates = [
            cachedSceneBakeVideoURL,
            currentDownloadRecord?.localFileURL,
            findLocalWorkshopFile()
        ].compactMap { $0 }

        for localURL in candidates {
            if FileManager.default.fileExists(atPath: localURL.path) {
                return localURL
            }
        }
        return nil
    }

    /// Optimization actions resolve the physical local video (not just the UI download marker).
    /// Prefer baked scene MP4 when present: desktop often plays that artifact, and local
    /// bake policy already skips auto loop while still allowing manual optimize actions.
    /// Uses queue-side `optimizableVideoURL` so web Workshop assets never surface here.
    private var currentOptimizationVideoURL: URL? {
        let candidates = [
            cachedSceneBakeVideoURL,
            currentDownloadRecord?.localFileURL,
            findLocalWorkshopFile()
        ].compactMap { $0 }

        for localURL in candidates {
            if let videoURL = frameInterpolationQueue.optimizableVideoURL(from: localURL) {
                return videoURL
            }
        }
        return nil
    }

    private var isCurrentOptimizationBakedSceneVideo: Bool {
        guard let bakedVideoURL = cachedSceneBakeVideoURL,
              let optimizationVideoURL = currentOptimizationVideoURL else {
            return false
        }
        return bakedVideoURL.standardizedFileURL == optimizationVideoURL.standardizedFileURL
    }

    private var currentFrameInterpolationTargetFPS: Int {
        FrameInterpolationTargetFPSResolver.targetFPSForManualAction()
    }

    private func shouldShowVideoOptimizationSection(videoURL: URL) -> Bool {
        shouldShowVideoOptimizationMenuItem(videoURL: videoURL)
            || videoOptimizationStatusTitle(videoURL: videoURL) != nil
    }

    private func videoOptimizationStatusTitle(videoURL: URL) -> String? {
        switch currentVideoOptimizationState(videoURL: videoURL) {
        case .completed:
            return t("videoOptimizationCompleted")
        case .notNeeded:
            return t("videoOptimizationNotNeeded")
        case .idle, .failed, .blacklisted:
            return nil
        }
    }

    private func shouldShowVideoOptimizationMenuItem(videoURL: URL) -> Bool {
        // 持久化终态优先于同步粗判。否则 Scene 烘焙视频虽然已经记录为
        // `notNeeded`，下面的 loopState 仍可能是 idle，导致“无需优化”和
        // “优化视频”同时出现。
        switch currentVideoOptimizationState(videoURL: videoURL) {
        case .completed, .notNeeded:
            return false
        case .idle, .failed, .blacklisted:
            break
        }

        return frameInterpolationQueue.isPlanningOrQueued(videoURL: videoURL)
            || shouldResetVideoOptimization(videoURL: videoURL)
            || isFrameInterpolationBlacklisted(videoURL: videoURL)
            || !videoOptimizationOperations(for: videoURL).isEmpty
    }

    private func currentVideoOptimizationState(
        videoURL: URL
    ) -> VideoOptimizationRecordStore.OptimizationState {
        VideoOptimizationRecordStore.shared.optimizationState(
            for: videoURL,
            targetFPS: currentFrameInterpolationTargetFPS
        )
    }

    private func videoOptimizationMenuItem(videoURL: URL) -> some View {
        Button {
            showMoreOptionsPopover = false
            handleVideoOptimizationTap(videoURL: videoURL)
        } label: {
            HStack {
                Image(systemName: videoOptimizationActionIcon(videoURL: videoURL))
                Text(videoOptimizationActionTitle(videoURL: videoURL))
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
        .foregroundStyle(videoOptimizationActionForegroundStyle(videoURL: videoURL))
        .disabled(videoOptimizationActionDisabled(videoURL: videoURL))
    }

    private func videoOptimizationActionTitle(videoURL: URL) -> String {
        if frameInterpolationQueue.isPlanningOrQueued(videoURL: videoURL) {
            return t("videoOptimizationOptimizingVideo")
        }
        if shouldResetVideoOptimization(videoURL: videoURL) {
            return t("videoOptimizationReoptimizeVideo")
        }
        if isFrameInterpolationBlacklisted(videoURL: videoURL) {
            return t("videoOptimizationEnableInterpolation")
        }
        return t("videoOptimizationOptimizeVideo")
    }

    private func videoOptimizationActionIcon(videoURL: URL) -> String {
        if frameInterpolationQueue.isPlanningOrQueued(videoURL: videoURL) {
            return "hourglass"
        }
        if shouldResetVideoOptimization(videoURL: videoURL) {
            return "arrow.triangle.2.circlepath"
        }
        if isFrameInterpolationBlacklisted(videoURL: videoURL) {
            return "nosign"
        }
        return "sparkles"
    }

    private func videoOptimizationActionForegroundStyle(videoURL: URL) -> Color {
        if videoOptimizationActionDisabled(videoURL: videoURL) {
            return Color.white.opacity(0.46)
        }
        if isFrameInterpolationBlacklisted(videoURL: videoURL) {
            return Color(hex: "FF9F0A")
        }
        return .white
    }

    private func videoOptimizationActionDisabled(videoURL: URL) -> Bool {
        guard !frameInterpolationQueue.isPlanningOrQueued(videoURL: videoURL) else { return true }
        guard shouldResetVideoOptimization(videoURL: videoURL) else { return false }
        return isResettingVideoOptimization || isLocalFile
    }

    private func handleVideoOptimizationTap(videoURL: URL) {
        guard !frameInterpolationQueue.isPlanningOrQueued(videoURL: videoURL) else { return }

        if shouldResetVideoOptimization(videoURL: videoURL) {
            deleteAndRedownloadCurrentItem()
            return
        }

        if isFrameInterpolationBlacklisted(videoURL: videoURL) {
            pendingRemoveFrameInterpolationBlacklistURL = videoURL
            showRemoveFrameInterpolationBlacklistConfirm = true
            return
        }

        // 入队前读源 FPS：已达目标则只做循环，源 FPS 不足才带补帧。
        _ = frameInterpolationQueue.enqueueOptimizeVideo(
            videoURL: videoURL,
            title: resolvedItem.title,
            targetFPS: currentFrameInterpolationTargetFPS,
            source: .manual
        )
    }

    /// 菜单/禁用态用的同步粗判（不读磁盘 FPS）。
    /// 真实步骤在 `enqueueOptimizeVideo` 内按源 FPS 再规划。
    private func videoOptimizationOperations(
        for videoURL: URL
    ) -> [FrameInterpolationQueueItem.Operation] {
        var operations: [FrameInterpolationQueueItem.Operation] = []
        switch VideoOptimizationRecordStore.shared.loopState(for: videoURL) {
        case .idle, .failed:
            operations.append(.loopTransition)
        case .applied, .notNeeded, .noReliablePoint:
            break
        }

        switch VideoOptimizationRecordStore.shared.frameState(for: videoURL) {
        case .idle, .failed:
            operations.append(.frameInterpolation)
        case .notNeeded(let targetFPS):
            if (targetFPS ?? 0) < currentFrameInterpolationTargetFPS {
                operations.append(.frameInterpolation)
            }
        case .applied, .blacklisted:
            break
        }
        return operations
    }

    private func shouldResetVideoOptimization(videoURL: URL) -> Bool {
        guard !isCurrentOptimizationBakedSceneVideo,
              videoOptimizationOperations(for: videoURL).isEmpty else {
            return false
        }
        if case .applied = VideoOptimizationRecordStore.shared.loopState(for: videoURL) {
            return true
        }
        if case .applied = VideoOptimizationRecordStore.shared.frameState(for: videoURL) {
            return true
        }
        return false
    }

    private func isFrameInterpolationBlacklisted(videoURL: URL) -> Bool {
        if case .blacklisted = VideoOptimizationRecordStore.shared.frameState(for: videoURL) {
            return true
        }
        return false
    }

    /// Clears durable optimization state, removes library files, then re-downloads source.
    /// 先清队列/sidecar，再 `removeDownloads`（含物理文件 + 烘焙产物），最后重下。
    private func deleteAndRedownloadCurrentItem() {
        redownloadCurrentItem(fromOptimizationReset: true)
    }

    /// 与库右键「重新下载」一致：先持久化下载队列，再清优化状态与旧文件，最后启动传输。
    /// 删前捕获 folderID 写入 Job，落盘复活时按 Job 归属恢复原文件夹（含根目录）。
    /// `fromOptimizationReset` 时沿用原优化重置的 loading / toast 行为。
    private func redownloadCurrentItem(fromOptimizationReset: Bool = false) {
        Task { @MainActor in
        guard canRedownloadItem, !isResettingVideoOptimization else { return }

        let downloadingItem = resolvedItem
        let itemID = downloadingItem.id
        // 优先读活跃记录；删前必须捕获，removeDownloads 后 isActive 会变 false
        let preservedFolderID = MediaLibraryService.normalizedFolderID(
            currentDownloadRecord?.folderID
                ?? mediaLibrary.downloadRecord(for: itemID)?.folderID
        )
        let videoURLs = [
            currentOptimizationVideoURL,
            cachedSceneBakeVideoURL,
            currentDownloadRecord?.resolvedVideoFileURL
        ].compactMap { $0 }

        // 先落盘 Job（带 folderID），失败则不删旧文件（与 MyLibrary 行为一致）
        guard await PersistentDownloadQueueService.shared.stage(
            [downloadingItem],
            folderID: preservedFolderID
        ) else {
            errorMessage = t("无法保存下载队列，已取消删除旧文件")
            showError = true
            return
        }

        if fromOptimizationReset {
            isResettingVideoOptimization = true
            downloadActivity.start(itemID: itemID)
        }
        errorMessage = ""

        stopPlayingWallpaperIfNeeded(for: downloadingItem)

        for videoURL in Set(videoURLs.map(\.standardizedFileURL)) {
            frameInterpolationQueue.cancelSourceRestoreRequest(videoURL: videoURL)
            frameInterpolationQueue.resetOptimizationState(videoURL: videoURL)
        }

        // removeDownloads 会软删下载记录 + 物理文件 + 烘焙产物，必须在 re-download 之前。
        MediaLibraryService.shared.removeDownloadRecords(withIDs: [itemID])

        PersistentDownloadQueueService.shared.start(using: viewModel)

        if fromOptimizationReset {
            Task { @MainActor in
                defer {
                    isResettingVideoOptimization = false
                    downloadActivity.finish(itemID: itemID)
                }
                // 短轮询等待下载记录复活
                for _ in 0..<120 {
                    if mediaLibrary.downloadRecord(for: itemID)?.isActive == true { break }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                // 双保险：若队列路径未写回归属，按删前 folderID 强制恢复
                restoreDownloadFolderMembershipIfNeeded(
                    itemID: itemID,
                    folderID: preservedFolderID
                )
                let refreshedCurrentDetail = refreshResolvedItemAfterLocalDownload(for: itemID)
                if let videoURL = videoURLs.first {
                    VideoWallpaperManager.shared.reloadPlaybackAfterInPlaceOptimization(videoURL: videoURL)
                }
                if refreshedCurrentDetail {
                    sceneBakeStatusFlash = t("已重新下载原文件")
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if resolvedItem.id == itemID,
                       sceneBakeStatusFlash == t("已重新下载原文件") {
                        sceneBakeStatusFlash = nil
                    }
                }
            }
        } else {
            sceneBakeStatusFlash = t("library.redownload.item")
            Task { @MainActor in
                // 下载完成后兜底一次文件夹归属（根目录则保持 nil）
                for _ in 0..<120 {
                    if mediaLibrary.downloadRecord(for: itemID)?.isActive == true {
                        restoreDownloadFolderMembershipIfNeeded(
                            itemID: itemID,
                            folderID: preservedFolderID
                        )
                        break
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if sceneBakeStatusFlash == t("library.redownload.item") {
                    sceneBakeStatusFlash = nil
                }
            }
        }

        }
    }

    /// 重新下载完成后，确保下载记录仍在删前的库文件夹内。
    private func restoreDownloadFolderMembershipIfNeeded(itemID: String, folderID: String?) {
        guard let record = mediaLibrary.downloadRecord(for: itemID), record.isActive else { return }
        let expected = MediaLibraryService.normalizedFolderID(folderID)
        let actual = MediaLibraryService.normalizedFolderID(record.folderID)
        guard expected != actual else { return }
        mediaLibrary.moveMediaToFolder(
            mediaID: itemID,
            folderID: expected,
            scope: .downloads
        )
    }

    private func detailInfoBubble(width: CGFloat) -> some View {
        DetailGlassPopoverCard(width: width, maxHeight: 460, variant: .dark) {
            VStack(alignment: .leading, spacing: 8) {
                Text(mediaTitle)
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.96))
                    .lineLimit(2)

                Text({
                    let s = resolvedItem.subtitle, r = resolvedItem.resolutionLabel
                    return s == r ? s : "\(s) · \(r)"
                }())
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .tracking(0.6)
            }

            if !resolvedItem.tags.isEmpty {
                FlowLayout(spacing: 8) {
                    ForEach(resolvedItem.tags.prefix(8), id: \.self) { tag in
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
                compactFact(label: t("title"), value: mediaTitle)
                compactFact(label: t("source"), value: resolvedItem.sourceName)
                compactFact(label: t("category"), value: resolvedItem.subtitle)
                compactFact(label: t("page"), value: resolvedItem.slug)
            }

            dividerLine.opacity(0.7)

            infoSection(title: t("specs2")) {
                compactFact(label: t("resolution2"), value: resolvedItem.exactResolution ?? resolvedItem.resolutionLabel)
                compactFact(label: t("duration"), value: resolvedItem.durationLabel ?? t("unknown"))
                compactFact(
                    label: t("format2"),
                    value: previewVideoURL?.pathExtension.uppercased() ?? "MP4"
                )
                compactFact(label: t("audio2"), value: isMuted ? t("muted") : t("audioOn"))
                compactFact(
                    label: t("download2"),
                    value: resolvedItem.downloadOptions.isEmpty ? t("noDownloadOptions") : "\(resolvedItem.downloadOptions.count) \(t("versions"))"
                )
            }

            // Workshop 社交统计
            if resolvedItem.sourceName == t("wallpaperEngine"),
               resolvedItem.subscriptionCount != nil || resolvedItem.favoriteCount != nil
               || resolvedItem.viewCount != nil || resolvedItem.ratingScore != nil
               || resolvedItem.authorName != nil || resolvedItem.authorSteamID != nil || resolvedItem.fileSize != nil
               || resolvedItem.createdAt != nil || resolvedItem.updatedAt != nil {
                dividerLine.opacity(0.7)

                infoSection(title: t("wallpaperEngine")) {
                    if resolvedItem.authorName != nil || resolvedItem.authorSteamID != nil {
                        let author = resolvedItem.authorName ?? t("unknown")
                        if resolvedItem.authorSteamID != nil {
                            Button {
                                openAuthorSheet()
                            } label: {
                                compactFact(label: t("author"), value: author, isInteractive: true)
                            }
                            .buttonStyle(.plain)
                            .guideAnchor(.detailAuthorLink)
                            .onHover { hovering in
                                if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                            }
                        } else {
                            compactFact(label: t("author"), value: author)
                        }
                    }
                    compactFact(label: "ID", value: resolvedItem.slug.replacingOccurrences(of: "workshop_", with: ""))
                    if let subs = resolvedItem.subscriptionCount {
                        compactFact(label: t("subscriptions"), value: formatCount(subs))
                    }
                    if let favs = resolvedItem.favoriteCount {
                        compactFact(label: t("favorites"), value: formatCount(favs))
                    }
                    if let views = resolvedItem.viewCount {
                        compactFact(label: t("views"), value: formatCount(views))
                    }
                    if let rating = resolvedItem.ratingScore {
                        compactFact(label: t("rating"), value: String(format: "%.1f / 5.0", rating))
                    }
                    if let fileSize = resolvedItem.fileSize, fileSize > 0 {
                        compactFact(label: t("size"), value: formatFileSize(fileSize))
                    }
                    if let created = resolvedItem.createdAt {
                        compactFact(label: t("created"), value: formatDate(created))
                    }
                    if let updated = resolvedItem.updatedAt {
                        compactFact(label: t("updated"), value: formatDate(updated))
                    }
                }
            }

            if !resolvedItem.downloadOptions.isEmpty {
                dividerLine.opacity(0.7)

                VStack(alignment: .leading, spacing: 12) {
                    sectionTitle(t("downloadSources"))

                    if isSourcesReady {
                        ForEach(resolvedItem.downloadOptions.prefix(3)) { option in
                            HStack(spacing: 10) {
                                Text(option.label)
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .frame(width: 44, alignment: .leading)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.resolutionText)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.82))

                                    Text(option.fileSizeLabel)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.46))
                                }

                                Spacer(minLength: 0)

                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.42))
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 46)
                            .detailGlassRoundedRectChrome(cornerRadius: 14, level: .prominent)
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        }
                    } else {
                        // 来源加载中的占位动画
                        SourceLoadingPlaceholder()
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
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

    private func compactFact(label: String, value: String, isInteractive: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.45))
                .frame(width: 72, alignment: .leading)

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

    private var detailDisclosureIndicator: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.white.opacity(0.32))
    }

    private var mediaTitle: String {
        resolvedItem.displayTitle
    }

    private func formatCount(_ count: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 1

        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000)
        } else if count >= 1_000 {
            return String(format: "%.1fK", Double(count) / 1_000)
        }
        return formatter.string(from: NSNumber(value: count)) ?? "\(count)"
    }

    private func formatFileSize(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1024 / 1024
        if mb >= 1024 {
            return String(format: "%.1f GB", mb / 1024)
        }
        return String(format: "%.1f MB", mb)
    }

    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.locale = Locale.current
        return formatter.string(from: date)
    }

    private var statusText: String {
        if isRebakingVariants { return sceneBakeProgressSubtitle }
        if isBakingScene {
            return t("sceneBake.progressTitle")
        }
        if isRegeneratingCover {
            return t("正在抽帧…")
        }
        if let flash = sceneBakeStatusFlash {
            return flash
        }
        if isSettingWallpaper {
            return t(applyingWallpaperStatusKey)
        }
        if isTranscodingVideo {
            return String(format: t("transcodingToast"), Int(transcodeVideoProgress * 100))
        }
        if isDownloading {
            return (canUpdateWorkshopDownload || isWorkshopUpdateFlow)
                ? t("workshop.updating")
                : t("downloadingMedia")
        }
        if canUpdateWorkshopDownload || isWorkshopUpdateFlow {
            return t("workshop.updateAvailable")
        }
        if isAlreadyDownloaded {
            return t("savedToDownloads")
        }
        if previewVideoURL != nil {
            return isMuted ? t("videoMutedPlaying") : t("videoPlaying")
        }
        return ""
    }

    @MainActor
    private func loadDetailIfNeeded() async {
        // 仅加载「当前」详情；作者面板切换后 resolvedItem 会变，
        // 不可再用已过期的 initialItem 覆盖背景。
        let target = resolvedItem
        let targetID = target.id
        let detail = await viewModel.ensureDetail(for: target)
        guard resolvedItem.id == targetID else { return }
        let merged = mediaItemByMergingAuthorMetadata(detail, fallback: target)
        var item = itemWithLocalWorkshopVideo(merged)
        // 修复历史脏数据：早期导入未读 project.json 的 workshopid，可能把本地 hash/UUID
        // 伪造成了打不开的 Steam 链接。这里从本地 project.json 重新提取真实 ID 并修正 pageURL。
        item = itemWithCorrectedWorkshopPageURL(item)
        guard resolvedItem.id == targetID else { return }
        resolvedItem = item
        viewModel.recordViewed(resolvedItem)

        // 如果已下载但尚未分析烘焙资格，尝试重新分析（修复后重试之前失败的分析）
        if let record = currentDownloadRecord, record.sceneBakeEligibility == nil,
           let localURL = findLocalWorkshopFile(for: resolvedItem) {
            let contentRoot = sceneEngineContentRoot(for: localURL)
            if Self.projectTypeString(at: contentRoot) == "scene" {
                Task(priority: .utility) {
                    do {
                        guard let snapshot = try await SceneBakeEligibilityAnalyzer.analyzeWithinGate(
                            contentRoot: contentRoot,
                            intent: .desktopLoop,
                            strict: false
                        ) else {
                            print("[MediaDetailSheet] ⚠️ 烘焙资格分析跳过：可回收内存不足")
                            return
                        }
                        await MainActor.run {
                            MediaLibraryService.shared.attachSceneBakeEligibility(
                                itemID: resolvedItem.id,
                                snapshot: snapshot,
                                triggerAutoBake: true
                            )
                            print("[MediaDetailSheet] ✅ 烘焙资格分析完成: tier=\(snapshot.tier.rawValue) score=\(snapshot.score)")
                        }
                    } catch {
                        print("[MediaDetailSheet] ⚠️ 烘焙资格分析重试失败: \(error)")
                    }
                }
            }
        }

        await checkWorkshopUpdateIfNeeded()

        withAnimation(.easeInOut(duration: 0.3)) {
            isSourcesReady = true
        }
    }

    /// 已下载 Workshop 项：对比远端 time_updated 与本地下载记录
    private func checkWorkshopUpdateIfNeeded() async {
        guard isAlreadyDownloaded,
              !isLocalFile,
              resolvedItem.id.hasPrefix("workshop_") else {
            hasWorkshopUpdateAvailable = false
            remoteWorkshopUpdatedAt = nil
            return
        }

        let itemID = resolvedItem.id
        guard let result = await viewModel.checkWorkshopUpdateAvailability(for: resolvedItem) else {
            // 网络失败时保留现有状态，不把“有更新”误清掉
            return
        }
        guard resolvedItem.id == itemID else { return }
        hasWorkshopUpdateAvailable = result.hasUpdate
        remoteWorkshopUpdatedAt = result.remoteUpdatedAt
        if result.hasUpdate {
            AppLogger.info(.download, "检测到 Workshop 更新", metadata: [
                "id": itemID,
                "remoteUpdatedAt": result.remoteUpdatedAt.map { "\($0.timeIntervalSince1970)" } ?? "nil"
            ])
        }
    }

    /// 删除本地包后重新下载最新 Workshop 内容
    private func updateWorkshopDownload() {
        guard canUpdateWorkshopDownload || isWorkshopUpdateFlow else { return }
        let updatingItem = resolvedItem
        let itemID = updatingItem.id
        workshopUpdateItemID = itemID

        AppLogger.info(.download, "开始更新 Workshop 内容", metadata: [
            "id": itemID,
            "title": updatingItem.title,
            "remoteUpdatedAt": remoteWorkshopUpdatedAt.map { "\($0.timeIntervalSince1970)" } ?? "nil"
        ])

        // 若该壁纸正在桌面播放，先停掉，避免删文件占用
        stopPlayingWallpaperIfNeeded(for: updatingItem)

        downloadActivity.start(itemID: itemID)
        errorMessage = ""
        let start = Date()
        Task { @MainActor in
            defer { downloadActivity.finish(itemID: itemID) }
            do {
                try await viewModel.updateWorkshopWallpaper(updatingItem)
                clearWorkshopUpdateFlow(for: itemID)
                guard resolvedItem.id == itemID else { return }

                hasWorkshopUpdateAvailable = false
                remoteWorkshopUpdatedAt = nil
                // 刷新详情侧元数据（updatedAt 已写入下载记录）
                if let record = mediaLibrary.downloadRecord(for: itemID) {
                    resolvedItem = record.item
                }
                _ = refreshResolvedItemAfterLocalDownload(for: itemID)
                sceneBakeStatusFlash = t("workshop.updated")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if resolvedItem.id == itemID,
                   sceneBakeStatusFlash == t("workshop.updated") {
                    sceneBakeStatusFlash = nil
                }
                AppLogger.info(.download, "Workshop 更新成功", metadata: [
                    "id": itemID,
                    "耗时(s)": String(format: "%.2f", Date().timeIntervalSince(start))
                ])
            } catch let error as WorkshopError {
                clearWorkshopUpdateFlow(for: itemID)
                guard resolvedItem.id == itemID else { return }

                if error.requiresSteamLoginRecovery {
                    presentSteamLoginRequired(error.localizedDescription)
                } else {
                    presentWorkshopDownloadError(error.localizedDescription)
                }
                AppLogger.error(.download, "Workshop 更新失败", metadata: [
                    "id": itemID,
                    "error": error.localizedDescription
                ])
            } catch {
                clearWorkshopUpdateFlow(for: itemID)
                guard resolvedItem.id == itemID else { return }

                presentWorkshopDownloadError(error.localizedDescription)
                AppLogger.error(.download, "Workshop 更新失败", metadata: [
                    "id": itemID,
                    "error": error.localizedDescription
                ])
            }
        }
    }

    /// 若该壁纸正在被桌面/外部引擎使用，先停止再删包
    /// （实现口径统一放在 MediaExploreViewModel.stopPlayingWallpaperForUpdate，
    /// 与「我的库 · 全部更新」共用）
    private func stopPlayingWallpaperIfNeeded(for item: MediaItem) {
        viewModel.stopPlayingWallpaperForUpdate(for: item)
    }

    // MARK: - 下一张弹窗相关方法

    private func setupNextItemDataSource() {
        let items = navigationItems
        // 找到当前媒体项在列表中的索引（用 resolvedItem，兼容作者面板原地切换）
        if let index = items.firstIndex(where: { $0.id == resolvedItem.id }) {
            currentItemIndex = index
        }

        // 设置数据源
        nextItemDataSource.setItems(items, currentIndex: currentItemIndex)
    }

    private func navigateToNextMedia() {
        guard !isNavigating else { return }
        let items = navigationItems
        let nextIndex = currentItemIndex + 1
        guard nextIndex < items.count else {
            // 本地模式下循环到第一张
            if contextItems != nil, !items.isEmpty {
                prepareSlideTransition(direction: .down)
                navigateToIndex(0)
            }
            return
        }

        // 更新索引和数据源
        currentItemIndex = nextIndex
        nextItemDataSource.moveToNext()

        // 滑动切换
        prepareSlideTransition(direction: .down)
        reloadMedia(items[nextIndex])
    }

    private func navigateToPreviousMedia() {
        guard !isNavigating else { return }
        let items = navigationItems
        let prevIndex = currentItemIndex - 1
        guard prevIndex >= 0 else {
            // 本地模式下循环到最后一张
            if contextItems != nil, !items.isEmpty {
                prepareSlideTransition(direction: .up)
                navigateToIndex(items.count - 1)
            }
            return
        }

        // 更新索引和数据源
        currentItemIndex = prevIndex
        nextItemDataSource.moveToPrevious()

        // 滑动切换
        prepareSlideTransition(direction: .up)
        reloadMedia(items[prevIndex])
    }

    private func navigateToIndex(_ index: Int) {
        let items = navigationItems
        guard index >= 0, index < items.count else { return }
        currentItemIndex = index
        nextItemDataSource.moveToIndex(index)
        reloadMedia(items[index])
    }

    private func reloadMedia(_ newItem: MediaItem) {
        // 切到另一个详情项后，旧项的“下载后自动设为壁纸”不能继续作用于新项。
        autoDownloadTask?.cancel()
        autoDownloadTask = nil

        // iOS 丝滑切换：交叉淡入淡出 + 微位移
        withAnimation(.spring(response: 0.38, dampingFraction: 0.82, blendDuration: 0)) {
            // 更新当前媒体项
            resolvedItem = newItem

            // 重置状态
            isSettingWallpaper = false
            isMediaLoaded = false
            isSourcesReady = false
            showInfoBubble = false
        }

        // 异步加载详情
        Task {
            await loadDetailIfNeededFor(newItem)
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
                self.navigateToPreviousMedia()
                return nil
            case 125: // 下方向键：下一张
                guard !self.isNavigating else { return nil }
                self.navigateToNextMedia()
                return nil
            case 53: // ESC：优先关闭当前弹窗，再关闭预览，最后返回详情栈
                if CropAdjustOverlayController.shared.isAdjusting { return event }
                // 详情页自身的 glassAlert 呈现中：放行 Esc 交给弹窗自己关闭，否则会直接 onClose()
                if self.showError
                    || self.showDeleteConfirm
                    || self.showRedownloadConfirm
                    || self.showDeleteBakeConfirm
                    || self.showRemoveFrameInterpolationBlacklistConfirm
                    || self.showSteamLoginRequiredAlert {
                    return event
                }
                if DisplaySelectorManager.shared.isShowingSelector {
                    // 显示器选择弹窗盖在详情页上，Esc 先关它，不能直接退出详情页
                    DisplaySelectorManager.shared.handleCancel()
                } else if self.showSceneBakeRendererDialog {
                    self.dismissSceneBakeRendererDialog()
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
        // 动画结束后重置
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            self.isNavigating = false
            self.slideIncomingOffset = 0
            self.slideOutgoingOffset = 0
        }
    }

    @MainActor
    private func loadDetailIfNeededFor(_ item: MediaItem) async {
        let targetID = item.id
        let detail = await viewModel.ensureDetail(for: item)
        // 快速连续切换时丢弃过期响应，避免旧项封面/GIF 回写到当前详情
        guard resolvedItem.id == targetID else { return }
        let updated = itemWithLocalWorkshopVideo(mediaItemByMergingAuthorMetadata(detail, fallback: item))
        guard resolvedItem.id == targetID else { return }
        resolvedItem = updated
        viewModel.recordViewed(resolvedItem)
        await checkWorkshopUpdateIfNeeded()
        guard resolvedItem.id == targetID else { return }
        withAnimation(.easeInOut(duration: 0.3)) {
            isSourcesReady = true
        }
    }

    private func preservedCustomTitle(for item: MediaItem, fallback: MediaItem? = nil) -> String? {
        if let custom = item.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        if let fallbackCustom = fallback?.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !fallbackCustom.isEmpty {
            return fallbackCustom
        }
        if let downloadCustom = MediaLibraryService.shared.downloadRecord(for: item.id)?
            .item.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !downloadCustom.isEmpty {
            return downloadCustom
        }
        if let favoriteCustom = MediaLibraryService.shared.favoriteRecord(for: item.id)?
            .item.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !favoriteCustom.isEmpty {
            return favoriteCustom
        }
        return nil
    }

    @MainActor
    private func applyRenameResult(_ result: LibraryItemRenameResult) {
        guard resolvedItem.id == result.itemID else { return }
        var updated = resolvedItem.applyingCustomTitle(result.newTitle)
        if result.localFileRenamed,
           let oldPath = result.oldLocalFilePath,
           let newPath = result.newLocalFilePath {
            func rewrittenURL(_ url: URL?) -> URL? {
                guard let url, url.isFileURL,
                      let nextPath = WorkshopPathIdentity.replacingPathPrefix(url.path, from: oldPath, to: newPath) else {
                    return url
                }
                return URL(fileURLWithPath: nextPath)
            }
            updated = MediaItem(
                slug: updated.slug,
                title: updated.title,
                pageURL: updated.pageURL,
                thumbnailURL: rewrittenURL(updated.thumbnailURL) ?? updated.thumbnailURL,
                resolutionLabel: updated.resolutionLabel,
                collectionTitle: updated.collectionTitle,
                summary: updated.summary,
                previewVideoURL: rewrittenURL(updated.previewVideoURL),
                previewVideoFallbackURL: rewrittenURL(updated.previewVideoFallbackURL),
                posterURL: rewrittenURL(updated.posterURL),
                tags: updated.tags,
                exactResolution: updated.exactResolution,
                durationSeconds: updated.durationSeconds,
                downloadOptions: updated.downloadOptions,
                sourceName: updated.sourceName,
                isAnimatedImage: updated.isAnimatedImage,
                subscriptionCount: updated.subscriptionCount,
                favoriteCount: updated.favoriteCount,
                viewCount: updated.viewCount,
                ratingScore: updated.ratingScore,
                authorName: updated.authorName,
                authorSteamID: updated.authorSteamID,
                authorAvatarURL: updated.authorAvatarURL,
                fileSize: updated.fileSize,
                createdAt: updated.createdAt,
                updatedAt: updated.updatedAt,
                customTitle: updated.customTitle
            )
            FileExistenceCache.shared.markExisting(atPath: newPath)
            let newURL = URL(fileURLWithPath: newPath)
            if let nestedVideo = MediaItem.resolveLocalVideoFile(from: newURL) {
                FileExistenceCache.shared.markExisting(atPath: nestedVideo.path)
            }
            localResourceQueries.invalidate()
            mediaBackgroundEpoch &+= 1
        }
        resolvedItem = updated
        if result.localFileRenamed {
            _ = refreshResolvedItemAfterLocalDownload(for: result.itemID)
        }
    }

    private func mediaItemByMergingAuthorMetadata(_ item: MediaItem, fallback: MediaItem) -> MediaItem {
        let mergedAuthorName = item.authorName ?? fallback.authorName
        let mergedAuthorSteamID = item.authorSteamID ?? fallback.authorSteamID
        let mergedAuthorAvatarURL = item.authorAvatarURL ?? fallback.authorAvatarURL
        let savedCustomTitle = preservedCustomTitle(for: item, fallback: fallback)
        let mergedTitle = savedCustomTitle ?? item.title

        guard mergedAuthorName != item.authorName
              || mergedAuthorSteamID != item.authorSteamID
              || mergedAuthorAvatarURL != item.authorAvatarURL
              || savedCustomTitle != item.customTitle
              || mergedTitle != item.title else {
            return item
        }

        return MediaItem(
            slug: item.slug,
            title: mergedTitle,
            pageURL: item.pageURL,
            thumbnailURL: item.thumbnailURL,
            resolutionLabel: item.resolutionLabel,
            collectionTitle: item.collectionTitle,
            summary: item.summary,
            previewVideoURL: item.previewVideoURL,
            previewVideoFallbackURL: item.previewVideoFallbackURL,
            posterURL: item.posterURL,
            tags: item.tags,
            exactResolution: item.exactResolution,
            durationSeconds: item.durationSeconds,
            downloadOptions: item.downloadOptions,
            sourceName: item.sourceName,
            isAnimatedImage: item.isAnimatedImage,
            subscriptionCount: item.subscriptionCount,
            favoriteCount: item.favoriteCount,
            viewCount: item.viewCount,
            ratingScore: item.ratingScore,
            authorName: mergedAuthorName,
            authorSteamID: mergedAuthorSteamID,
            authorAvatarURL: mergedAuthorAvatarURL,
            fileSize: item.fileSize,
            createdAt: item.createdAt,
            updatedAt: item.updatedAt,
            customTitle: savedCustomTitle
        )
    }

    private func downloadMedia() {
        let downloadingItem = resolvedItem
        let itemID = downloadingItem.id

        // 本地文件无需下载
        if isLocalFile {
            AppLogger.debug(.download, "跳过下载：本地媒体", metadata: ["id": itemID])
            return
        }

        // Workshop 下载
        if itemID.hasPrefix("workshop_") {
            downloadWorkshop()
            return
        }

        // VSThemes PC 占位项：先升级成 workshop_{id} 再走 Workshop 下载通道；移动端项直接走下方原生 MP4 下载。
        if VSThemesService.isVSThemesWorkshopItem(downloadingItem) {
            downloadActivity.start(itemID: itemID)
            errorMessage = ""
            Task { @MainActor in
                let upgraded = await viewModel.ensureDetail(for: downloadingItem)
                downloadActivity.finish(itemID: itemID)
                guard upgraded.id.hasPrefix(VSThemesService.itemPrefix) else {
                    errorMessage = t("vsthemes.detail.missingID")
                    showError = true
                    return
                }
                resolvedItem = mediaItemByMergingAuthorMetadata(upgraded, fallback: downloadingItem)
                downloadWorkshop()
            }
            return
        }

        AppLogger.info(.download, "开始下载媒体", metadata:
            ["id": itemID, "title": downloadingItem.title,
             "选项数": downloadingItem.downloadOptions.count])
        downloadActivity.start(itemID: itemID)
        errorMessage = ""
        let start = Date()
        Task { @MainActor in
            defer { downloadActivity.finish(itemID: itemID) }

            do {
                // 默认选择最高画质（与设为壁纸逻辑一致）
                let targetOption = downloadingItem.downloadOptions.max { lhs, rhs in
                    if lhs.qualityRank == rhs.qualityRank {
                        return lhs.fileSizeMegabytes < rhs.fileSizeMegabytes
                    }
                    return lhs.qualityRank < rhs.qualityRank
                }
                if let targetOption {
                    _ = try await viewModel.downloadMedia(downloadingItem, option: targetOption)
                    _ = refreshResolvedItemAfterLocalDownload(for: itemID)
                    AppLogger.info(.download, "媒体下载成功", metadata:
                        ["id": itemID, "耗时(s)": String(format: "%.2f", Date().timeIntervalSince(start)),
                         "选中选项": targetOption.label])
                } else {
                    throw NetworkError.invalidResponse
                }
            } catch {
                guard resolvedItem.id == itemID else { return }
                errorMessage = Self.truncateErrorMessage(error.localizedDescription)
                showError = true
                AppLogger.error(.download, "媒体下载失败", metadata:
                    ["id": itemID, "error": error.localizedDescription,
                     "耗时(s)": String(format: "%.2f", Date().timeIntervalSince(start))])
            }
        }
    }

    private func downloadWorkshop() {
        let downloadingItem = resolvedItem
        if VSThemesService.isNSFW(downloadingItem), !VSThemesService.showNSFWEnabled {
            errorMessage = t("vsthemes.nsfw.locked")
            showError = true
            return
        }
        let itemID = downloadingItem.id

        AppLogger.info(.download, "开始下载 Workshop 内容", metadata:
            ["id": itemID, "title": downloadingItem.title])
        downloadActivity.start(itemID: itemID)
        errorMessage = ""
        let start = Date()
        Task { @MainActor in
            defer { downloadActivity.finish(itemID: itemID) }

            do {
                try await viewModel.downloadWorkshopWallpaper(downloadingItem)
                _ = refreshResolvedItemAfterLocalDownload(for: itemID)
                AppLogger.info(.download, "Workshop 下载成功", metadata:
                    ["id": itemID, "耗时(s)": String(format: "%.2f", Date().timeIntervalSince(start))])
            } catch let error as WorkshopError {
                guard resolvedItem.id == itemID else { return }
                if error.requiresSteamLoginRecovery {
                    presentSteamLoginRequired(error.localizedDescription)
                } else {
                    presentWorkshopDownloadError(error.localizedDescription)
                    AppLogger.error(.download, "Workshop 下载失败", metadata:
                        ["id": itemID, "error": error.localizedDescription,
                         "耗时(s)": String(format: "%.2f", Date().timeIntervalSince(start))])
                }
            } catch {
                guard resolvedItem.id == itemID else { return }
                presentWorkshopDownloadError(error.localizedDescription)
                AppLogger.error(.download, "Workshop 下载失败", metadata:
                    ["id": itemID, "error": error.localizedDescription,
                     "耗时(s)": String(format: "%.2f", Date().timeIntervalSince(start))])
            }
        }
    }

    private static func truncateErrorMessage(_ message: String, maxLength: Int = 2_000) -> String {
        if message.count <= maxLength { return message }
        let endIndex = message.index(message.startIndex, offsetBy: maxLength)
        return String(message[..<endIndex]) + t("\n\n[日志已截断，完整错误请查看控制台]")
    }

    /// 「媒体错误」弹窗按钮：屏幕录制权限类错误追加「打开系统设置」。
    private var mediaErrorActions: [GlassAlertAction] {
        var actions: [GlassAlertAction] = []
        if errorNeedsScreenCaptureSettings {
            actions.append(GlassAlertAction(t("sceneBake.permission.openSettings")) {
                Self.openScreenCaptureSettings()
            })
        }
        actions.append(GlassAlertAction(t("ok"), role: .cancel))
        return actions
    }

    /// 屏幕录制权限类错误（App 侧枚举，或 CLI 透传的 stderr 文案）：这类失败要让用户能一步
    /// 跳到授权页，否则只会拿到「未在限定时间内返回 Web 烘焙画面」这种无处下手的文案。
    private static func isScreenCapturePermissionError(_ error: Error) -> Bool {
        if (error as? SceneOfflineBakeError)?.isScreenCapturePermissionFailure == true { return true }
        // CLI 的错误是跨进程按 stderr 文本回传的，这里只能做短语匹配。用完整短语是为了不把
        // 「零帧」那条同样提到「屏幕录制权限」的文案误判成权限问题（避免把用户往系统设置引）。
        return error.localizedDescription.contains("需要「屏幕录制」权限")
    }

    /// 打开「系统设置 → 隐私与安全性 → 屏幕录制」。深链在部分 macOS 版本上不被识别，失败退回设置首页。
    private static func openScreenCaptureSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"),
           NSWorkspace.shared.open(url) {
            return
        }
        if let fallback = URL(string: "x-apple.systempreferences:") {
            NSWorkspace.shared.open(fallback)
        }
    }

    private func presentWorkshopDownloadError(_ message: String) {
        errorMessage = Self.truncateErrorMessage(Self.workshopDownloadUserFacingMessage(message))
        showError = true
    }

    private func presentSteamLoginRequired(_ message: String?) {
        let fallback = t("Steam 会话需要重新登录。下载任务已保留；请在设置中登录，成功后将自动继续。密码和 Guard 验证码不会保存。")
        let normalizedMessage = message?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let displayMessage: String
        if let normalizedMessage, !normalizedMessage.isEmpty {
            displayMessage = normalizedMessage
        } else {
            displayMessage = fallback
        }
        steamLoginRequiredMessage = Self.truncateErrorMessage(displayMessage)
        showSteamLoginRequiredAlert = true
    }

    private func openSteamLoginSettings() {
        (NSApp.delegate as? AppDelegate)?.showSettingsWindow(nil)
    }

    /// 根据业务错误文本生成用户可读提示，避免一律套“检查 VPN”的无效话术。
    private static func workshopDownloadUserFacingMessage(_ message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        // WorkshopService 已给出结构化诊断，或来自 VSThemes 专属错误时直接展示，不再叠加 Steam 排查话术
        if (trimmed.contains("建议按顺序排查") || trimmed.contains(t("建议按顺序排查")))
            || (trimmed.contains("可依次排查") || trimmed.contains(t("可依次排查")))
            || trimmed.localizedCaseInsensitiveContains("VSThemes") {
            return trimmed
        }

        if trimmed.localizedCaseInsensitiveContains("Access Denied")
            || trimmed.localizedCaseInsensitiveContains("Permission denied") {
            return "\(t("workshopError.accessDenied"))\n\n\(trimmed)"
        }
        if trimmed.localizedCaseInsensitiveContains("No subscriptions")
            || (trimmed.contains("没有可用的 Workshop 订阅权限") || trimmed.contains(t("没有可用的 Workshop 订阅权限"))) {
            return "\(t("workshopError.noSubscription"))\n\n\(trimmed)"
        }
        if trimmed.localizedCaseInsensitiveContains("RateLimitExceeded")
            || (trimmed.contains("请求过于频繁") || trimmed.contains(t("请求过于频繁")))
            || trimmed.localizedCaseInsensitiveContains("rate limit") {
            return "\(t("workshopError.rateLimited"))\n\n\(trimmed)"
        }
        if (trimmed.contains("需要登录") || trimmed.contains(t("需要登录")))
            || (trimmed.contains("登录已过期") || trimmed.contains(t("登录已过期")))
            || (trimmed.contains("账号或密码错误") || trimmed.contains(t("账号或密码错误")))
            || trimmed.localizedCaseInsensitiveContains("credentials")
            || trimmed.localizedCaseInsensitiveContains("session") {
            return "\(t("workshopError.login"))\n\n\(trimmed)"
        }

        let networkKeywords = [
            "Timeout", "timed out", "Connection", "Network", "No route",
            "unreachable", "VPN", "TUN", "connect to Steam"
        ]
        if networkKeywords.contains(where: { trimmed.localizedCaseInsensitiveContains($0) }) {
            return "\(t("workshopError.network"))\n\n\(trimmed)"
        }

        // 未知错误：给简短可操作方向，而不是只甩原始日志
        return "\(t("workshopError.generic"))\n\n\(trimmed)"
    }

    private func setAsScreenSaver() {
        guard !isSettingWallpaper, !isDownloading, !isWorkshopUpdateFlow else { return }
        let selected = resolvedItem
        let localURL: URL? = if currentDownloadRecord != nil {
            nil // Helper reads the current record, including any offline bake artifact.
        } else if selected.pageURL.isFileURL {
            selected.pageURL
        } else if let videoURL = selected.previewVideoURL, videoURL.isFileURL {
            videoURL
        } else {
            findLocalWorkshopFile(for: selected)
        }
        applyingWallpaperStatusKey = "screensaver.applying"
        isSettingWallpaper = true
        sceneBakeStatusFlash = nil
        Task { @MainActor in
            defer { isSettingWallpaper = false }
            do {
                try await ScreenSaverService.shared.setWallpaper(
                    itemID: selected.id, title: selected.title, localURL: localURL, useMediaRecord: true
                )
                guard resolvedItem.id == selected.id else { return }
                let message = t("screensaver.applied")
                sceneBakeStatusFlash = message
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(4))
                    if sceneBakeStatusFlash == message { sceneBakeStatusFlash = nil }
                }
            } catch {
                guard resolvedItem.id == selected.id else { return }
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }

    /// 推送到 DeepSeek Harness 作为界面背景（不动桌面壁纸）。
    /// - Parameter localContent: 已经解析好的本地内容（Workshop / scene 工程目录或媒体文件）。
    ///   传了就只从它取材（离线烘焙成片优先、工程预览图兜底），不再触发下载。
    private func applyToDeepSeekHarness(localContent: URL? = nil) {
        applyingWallpaperStatusKey = "applyingWallpaper.dsh"
        isSettingWallpaper = true
        errorMessage = ""
        Task { @MainActor in
            do {
                let bakedVideoPath = SceneOfflineBakeService.usableArtifact(from: currentDownloadRecord)?.videoPath
                let localURL: URL
                if let localContent {
                    localURL = localContent
                } else {
                    localURL = try await viewModel.localMediaFileURLForHarness(resolvedItem)
                }
                guard let media = DSHMediaResolver.resolve(localURL: localURL, bakedVideoPath: bakedVideoPath) else {
                    // 工程目录（scene / web）没有成片也没有预览图时给可操作提示，而不是笼统的「格式不支持」
                    var isDirectory: ObjCBool = false
                    if FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDirectory),
                       isDirectory.boolValue {
                        throw DSHHarnessBridge.BridgeError.noUsableContent(localURL.lastPathComponent)
                    }
                    throw DSHHarnessBridge.BridgeError.unsupported(localURL)
                }
                try await DSHHarnessBridge.shared.setBackground(media: media)
                sceneBakeStatusFlash = t("dshHarness.applied")
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    sceneBakeStatusFlash = nil
                }
            } catch {
                errorMessage = Self.truncateErrorMessage(error.localizedDescription)
                showError = true
                AppLogger.error(.wallpaper, "推送到 DeepSeek Harness 失败",
                                metadata: ["error": error.localizedDescription])
            }
            isSettingWallpaper = false
        }
    }

    private func setAsDesktopWallpaper() {
        // Wallpaper Engine 类内容：Workshop 与本地入库（同一套路径解析）
        if let localURL = findLocalWorkshopFile(for: resolvedItem) {
            // 入库校验不得阻塞设壁纸热路径。
            // sample 显示主线程会卡在 ensureDownloadRecord → hasSameLocalContent →
            // canonicalWorkshopContentURL；旧壁纸若已停，桌面就会黑屏，RSS 同步顶高。
            // 先把 apply 排进当前调用栈，再用 async 补入库，保证设壁纸先走。
            let itemForLibrary = resolvedItem
            DispatchQueue.main.async { [viewModel] in
                viewModel.ensureMediaIsInLibrary(itemForLibrary, localFileURL: localURL)
            }
            let contentRoot = sceneEngineContentRoot(for: localURL)

            // 检查并自动下载 Workshop 依赖项（预设壁纸的母壁纸）
            if let dependencyID = readWorkshopDependencyID(from: contentRoot),
               !isWorkshopDependencyDownloaded(dependencyID: dependencyID) {
                isSettingWallpaper = true
                errorMessage = ""
                Task {
                    do {
                        print("[MediaDetailSheet] Downloading dependency \(dependencyID) for \(resolvedItem.id)...")
                        try await downloadWorkshopDependency(dependencyID: dependencyID)
                        print("[MediaDetailSheet] Dependency \(dependencyID) downloaded, proceeding to set wallpaper")
                        await MainActor.run {
                            self.isSettingWallpaper = false
                            self.applyWorkshopWallpaperFromLocalURL(localURL)
                        }
                    } catch let error as WorkshopError {
                        await MainActor.run {
                            if error.requiresSteamLoginRecovery {
                                self.presentSteamLoginRequired(error.localizedDescription)
                            } else {
                                self.presentWorkshopDownloadError(
                                    String(format: t("dependency.downloadFailed"), error.localizedDescription)
                                )
                            }
                            self.isSettingWallpaper = false
                        }
                    } catch {
                        await MainActor.run {
                            self.presentWorkshopDownloadError(String(format: t("dependency.downloadFailed"), error.localizedDescription))
                            self.isSettingWallpaper = false
                        }
                    }
                }
                return
            }

            // 没有依赖或已下载，直接设置
            applyWorkshopWallpaperFromLocalURL(localURL)
            return
        }

        if resolvedItem.id.hasPrefix("workshop_") || VSThemesService.isVSThemesWorkshopItem(resolvedItem) {
            if VSThemesService.isNSFW(resolvedItem), !VSThemesService.showNSFWEnabled {
                errorMessage = t("vsthemes.nsfw.locked")
                showError = true
                return
            }
            // 未下载的 Workshop 内容：自动下载后再设置壁纸
            // 取消可能正在进行的上一个自动下载任务，避免并发设置壁纸造成竞态
            autoDownloadTask?.cancel()
            let seedItem = resolvedItem
            isSettingWallpaper = true
            errorMessage = ""
            autoDownloadTask = Task { @MainActor in
                // VSThemes PC 占位项先升级 id，否则 Workshop 下载守卫直接拒。
                var itemToDownload = seedItem
                if VSThemesService.isVSThemesWorkshopItem(itemToDownload), !itemToDownload.id.hasPrefix(VSThemesService.itemPrefix) {
                    itemToDownload = await viewModel.ensureDetail(for: itemToDownload)
                    guard itemToDownload.id.hasPrefix(VSThemesService.itemPrefix) else {
                        errorMessage = t("vsthemes.detail.missingID")
                        showError = true
                        isSettingWallpaper = false
                        return
                    }
                    resolvedItem = itemToDownload
                }
                let itemID = itemToDownload.id
                do {
                    AppLogger.info(.download, "自动下载 Workshop 内容后设置壁纸", metadata:
                        ["id": itemID, "title": itemToDownload.title])
                    try await viewModel.downloadWorkshopWallpaper(itemToDownload)
                    // 下载被取消则不再继续设置壁纸
                    if Task.isCancelled { return }
                    guard refreshResolvedItemAfterLocalDownload(for: itemID) else { return }
                    // 下载完成后，查找本地文件并设置壁纸
                    if let localURL = findLocalWorkshopFile(for: resolvedItem) {
                        isSettingWallpaper = false
                        applyWorkshopWallpaperFromLocalURL(localURL)
                    } else {
                        isSettingWallpaper = false
                        errorMessage = t("下载完成但未找到本地文件")
                        showError = true
                    }
                } catch is CancellationError {
                    if resolvedItem.id == itemID {
                        isSettingWallpaper = false
                    }
                } catch let error as WorkshopError {
                    guard resolvedItem.id == itemID else { return }
                    isSettingWallpaper = false
                    if error.requiresSteamLoginRecovery {
                        presentSteamLoginRequired(error.localizedDescription)
                    } else {
                        presentWorkshopDownloadError(error.localizedDescription)
                    }
                } catch {
                    guard resolvedItem.id == itemID else { return }
                    isSettingWallpaper = false
                    presentWorkshopDownloadError(error.localizedDescription)
                }
            }
            return
        }

        // 检测多显示器
        let screens = NSScreen.screens
        if WallpaperSchedulerService.shared.isGlobalDisplaySyncEnabled {
            let targetScreens = screens
            let targetScreenIDs = Set(targetScreens.map(\.wallpaperScreenIdentifier))
            applyingWallpaperStatusKey = "applyingWallpaper.video"
            isSettingWallpaper = true
            errorMessage = ""
            Task { @MainActor in
                do {
                    await WallpaperSchedulerService.shared.beginManualWallpaperApply()
                    try await viewModel.applyDynamicWallpaper(
                        resolvedItem,
                        muted: isMuted,
                        targetScreens: targetScreens,
                        usesSharedVideoDecoder: true
                    )
                    WallpaperSchedulerService.shared.notifyManualWallpaperChange(screenID: nil)
                } catch {
                    WallpaperSchedulerService.shared.completeManualWallpaperApply(
                        success: false,
                        screenIDs: targetScreenIDs
                    )
                    errorMessage = Self.truncateErrorMessage(error.localizedDescription)
                    showError = true
                }
                isSettingWallpaper = false
            }
        } else if screens.count > 1 || DSHHarnessBridge.shared.availability.isAvailable {
            DisplaySelectorManager.shared.showSelector(
                title: t("setWallpaper"),
                message: screens.count > 1 ? t("multiDisplayDetected") : t("setWallpaper.chooseTarget"),
                onSelectDSH: { [self] in applyToDeepSeekHarness() }
            ) { [self] selectedScreen in
                let targetScreens = selectedScreen.map { [$0] } ?? NSScreen.screens
                let targetScreenIDs = Set(targetScreens.map(\.wallpaperScreenIdentifier))
                applyingWallpaperStatusKey = "applyingWallpaper.video"
                isSettingWallpaper = true
                errorMessage = ""
                Task { @MainActor in
                    do {
                        await WallpaperSchedulerService.shared.beginManualWallpaperApply()
                        try await viewModel.applyDynamicWallpaper(
                            resolvedItem,
                            muted: isMuted,
                            targetScreens: targetScreens
                        )
                        WallpaperSchedulerService.shared.notifyManualWallpaperChange(screenID: selectedScreen?.wallpaperScreenIdentifier)
                        isSettingWallpaper = false
                    } catch {
                        WallpaperSchedulerService.shared.completeManualWallpaperApply(
                            success: false,
                            screenIDs: targetScreenIDs
                        )
                        errorMessage = Self.truncateErrorMessage(error.localizedDescription)
                        showError = true
                        isSettingWallpaper = false
                    }
                }
            }
        } else {
            let targetScreens = screens
            let targetScreenIDs = Set(targetScreens.map(\.wallpaperScreenIdentifier))
            applyingWallpaperStatusKey = "applyingWallpaper.video"
            isSettingWallpaper = true
            errorMessage = ""
            Task { @MainActor in
                do {
                    await WallpaperSchedulerService.shared.beginManualWallpaperApply()
                    try await viewModel.applyDynamicWallpaper(
                        resolvedItem,
                        muted: isMuted,
                        targetScreens: targetScreens
                    )
                    WallpaperSchedulerService.shared.notifyManualWallpaperChange(
                        screenID: targetScreens.first?.wallpaperScreenIdentifier
                    )
                } catch {
                    WallpaperSchedulerService.shared.completeManualWallpaperApply(
                        success: false,
                        screenIDs: targetScreenIDs
                    )
                    errorMessage = error.localizedDescription
                    showError = true
                }
                isSettingWallpaper = false
            }
        }
    }

    // MARK: - Workshop 依赖处理

    /// 从 project.json 读取 dependency ID
    private func readWorkshopDependencyID(from contentDir: URL) -> String? {
        let projectURL = contentDir.appendingPathComponent("project.json")
        guard let data = try? Data(contentsOf: projectURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json["dependency"] as? String
    }

    /// 检查 Workshop 依赖项是否已下载到本地
    private func isWorkshopDependencyDownloaded(dependencyID: String) -> Bool {
        let fm = FileManager.default
        let mediaFolder = DownloadPathManager.shared.mediaFolderURL

        // 1. 检查 MediaLibrary 中是否有记录
        let depItemID = "workshop_\(dependencyID)"
        if MediaLibraryService.shared.downloadedItems.contains(where: { $0.item.id == depItemID }) {
            return true
        }

        // 2. 检查本地目录是否存在（包括嵌套路径）
        let depPaths = [
            mediaFolder.appendingPathComponent("workshop_\(dependencyID)/steamapps/workshop/content/431960/\(dependencyID)"),
            mediaFolder.appendingPathComponent("workshop_\(dependencyID)")
        ]
        for path in depPaths {
            if fm.fileExists(atPath: path.path) {
                // 进一步检查目录下是否有实质内容（project.json 或文件）
                let resolved = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: path)
                if fm.fileExists(atPath: resolved.appendingPathComponent("project.json").path) {
                    return true
                }
            }
        }
        if let matchedFolder = WorkshopPathIdentity.findWorkshopFolder(
            in: mediaFolder,
            matchingWorkshopID: dependencyID
        ) {
            let resolved = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: matchedFolder)
            if fm.fileExists(atPath: resolved.appendingPathComponent("project.json").path) {
                return true
            }
        }
        return false
    }

    /// 下载 Workshop 依赖项
    private func downloadWorkshopDependency(dependencyID: String) async throws {
        let localURL = try await WorkshopService.shared.downloadWorkshopItem(
            workshopID: dependencyID,
            progressHandler: { progress in
                print("[DependencyDownload] \(dependencyID) progress: \(String(format: "%.1f", progress * 100))%")
            }
        )
        print("[DependencyDownload] \(dependencyID) completed at \(localURL.path)")
    }

    /// 从本地 URL 设置 Workshop 壁纸。
    /// 核心设置统一走 `LocalWallpaperApplyService`（与调度器同一方法）；本处只负责 UI（多屏选择/转圈/错误）。
    private func applyWorkshopWallpaperFromLocalURL(_ localURL: URL) {
        // 非实时 scene 且尚无烘焙产物：保留详情页「先烘再设」流程（会阻塞生成 MP4）
        // 纯静态 scene（渲染器 detect-static 判定）烘焙无意义，跳过 prefer-bake 直接实时应用
        let contentRoot = sceneEngineContentRoot(for: localURL)
        let isRealtime = WaifuXPreferences.shared.bool(forKey: "scene_realtime_rendering_enabled")
        let hasUsableBake = SceneOfflineBakeService.usableArtifact(from: currentDownloadRecord) != nil
        let projectType = Self.projectTypeString(at: contentRoot)
        if projectType == "scene", !isRealtime, !hasUsableBake,
           currentDownloadRecord?.sceneBakeEligibility?.isStaticScene != true {
            applySceneWallpaperPreferringBake(sceneContentRoot: contentRoot, cliPath: localURL.path)
            return
        }

        let screens = NSScreen.screens
        let run: (NSScreen?) -> Void = { [self] selectedScreen in
            applyingWallpaperStatusKey = "applyingWallpaper.realtime"
            isSettingWallpaper = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [self] in
                guard isSettingWallpaper else { return }
                isSettingWallpaper = false
            }
            Task { @MainActor in
                do {
                    let isGlobalDisplaySyncEnabled = WallpaperSchedulerService.shared.isGlobalDisplaySyncEnabled
                    let targetScreens = isGlobalDisplaySyncEnabled
                        ? NSScreen.screens
                        : selectedScreen.map { [$0] }
                    var options = LocalWallpaperApplyService.Options(
                        animatedTransition: true,
                        requirePlaybackEndSupport: false,
                        muted: isMuted,
                        generatePosterFromVideoIfNeeded: true,
                        sceneBakeItemID: currentDownloadRecord?.item.id,
                        bakedVideoPath: SceneOfflineBakeService.usableArtifact(from: currentDownloadRecord)?.videoPath,
                        usesSharedVideoDecoder: isGlobalDisplaySyncEnabled,
                        reason: "manual-apply"
                    )
                    if let art = SceneOfflineBakeService.usableArtifact(from: currentDownloadRecord) {
                        options.bakedVideoPath = art.videoPath
                    }
                    let applied = try await LocalWallpaperApplyService.apply(
                        localURL: localURL,
                        targetScreens: targetScreens,
                        options: options
                    )
                    guard applied else {
                        throw LocalWallpaperApplyService.ApplyError.failed(t("壁纸应用未完成"))
                    }
                    WallpaperSchedulerService.shared.notifyManualWallpaperChange(
                        screenID: isGlobalDisplaySyncEnabled ? nil : selectedScreen?.wallpaperScreenIdentifier
                    )
                } catch {
                    errorMessage = Self.truncateErrorMessage(error.localizedDescription)
                    showError = true
                }
                isSettingWallpaper = false
            }
        }

        if WallpaperSchedulerService.shared.isGlobalDisplaySyncEnabled {
            run(nil)
        } else if screens.count > 1 || DSHHarnessBridge.shared.availability.isAvailable {
            DisplaySelectorManager.shared.showSelector(
                title: t("setWallpaper"),
                message: screens.count > 1 ? t("multiDisplayDetected") : t("setWallpaper.chooseTarget"),
                onSelectDSH: { [self] in applyToDeepSeekHarness(localContent: localURL) }
            ) { selected in
                run(selected)
            }
        } else {
            run(screens.first)
        }
    }

    private static func projectTypeString(at contentRoot: URL) -> String? {
        let projectURL = contentRoot.appendingPathComponent("project.json")
        guard let data = try? Data(contentsOf: projectURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return nil }
        return type.lowercased()
    }

    /// Scene 壁纸设置：优先使用烘焙产物，无缓存时自动用 wallpaper-wgpu 烘焙后应用
    /// 不再使用 wallpaper-wgpu 实时渲染
    private func applySceneWallpaperPreferringBake(sceneContentRoot: URL, cliPath: String) {
        let itemID = resolvedItem.id
        let fm = FileManager.default
        let activeArtifact = currentDownloadRecord.flatMap {
            $0.resolvedActiveBakeArtifact(at: .now) ?? $0.sceneBakeArtifact
        }
        let hasBakeArtifact = activeArtifact != nil
            && activeArtifact?.analysisId == currentDownloadRecord?.sceneBakeEligibility?.analysisId
        AppLogger.error(.wallpaper, "applySceneWallpaperPreferringBake", metadata: [
            "contentRoot": sceneContentRoot.lastPathComponent,
            "hasBakeArtifact": hasBakeArtifact
        ])

        // 1. 已有烘焙产物 → 走统一 LocalWallpaperApplyService（与调度器同一方法）
        if let record = currentDownloadRecord,
           let art = activeArtifact,
           art.analysisId == record.sceneBakeEligibility?.analysisId,
           SceneOfflineBakeService.isUsableBakedVideo(at: URL(fileURLWithPath: art.videoPath))
            || fm.fileExists(atPath: art.videoPath.replacingOccurrences(of: ".mp4", with: ".web")) {
            applyWorkshopWallpaperFromLocalURL(sceneContentRoot)
            return
        }

        // 2. 无烘焙产物 → 自动用 wallpaper-wgpu 烘焙后应用
        guard !isBakingScene else { return }
        let targetScreenIDs = Set(NSScreen.screens.map(\.wallpaperScreenIdentifier))
        let outputSize = currentBakeOutputSize
        isBakingScene = true
        bakeProgress = 0
        applyingWallpaperStatusKey = "applyingWallpaper.video"
        isSettingWallpaper = true

        Task { @MainActor in
            do {
                await WallpaperSchedulerService.shared.beginManualWallpaperApply()
                // 获取或分析烘焙资格
                let snapshotRecord = await MainActor.run {
                    mediaLibrary.downloadedItems.first { $0.item.id == itemID }
                }
                let eligibility: SceneBakeEligibilitySnapshot
                if let existing = snapshotRecord?.sceneBakeEligibility,
                   SceneBakeEligibilityAnalyzer.isSameContentRoot(existing.contentRootPath, sceneContentRoot.path) {
                    eligibility = existing
                } else {
                    guard let analyzed = try await SceneBakeEligibilityAnalyzer.analyzeWithinGate(contentRoot: sceneContentRoot) else {
                        await MainActor.run {
                            WallpaperSchedulerService.shared.completeManualWallpaperApply(
                                success: false,
                                screenIDs: targetScreenIDs
                            )
                            isBakingScene = false
                            isSettingWallpaper = false
                            errorMessage = t("sceneBake.error.insufficientMemory.analysis")
                            showError = true
                        }
                        return
                    }
                    eligibility = analyzed
                    await MainActor.run {
                        MediaLibraryService.shared.attachSceneBakeEligibility(
                            itemID: itemID,
                            snapshot: eligibility,
                            triggerAutoBake: false
                        )
                    }
                }

                // 纯静态壁纸（渲染器 detect-static 判定）：画面永不变化，烘焙视频无意义，
                // 直接走实时应用；静态抽帧封面由 auto-bake / companion 路径负责生成。
                if eligibility.isStaticScene == true {
                    print("[MediaDetailSheet] 纯静态 scene → 跳过烘焙直接实时应用 \(sceneContentRoot.lastPathComponent)")
                    WallpaperSchedulerService.shared.completeManualWallpaperApply(
                        success: true,
                        screenIDs: targetScreenIDs
                    )
                    isBakingScene = false
                    isSettingWallpaper = false
                    applyWorkshopWallpaperFromLocalURL(sceneContentRoot)
                    return
                }
                if eligibility.isStaticScene == nil {
                    // 首次遇到：先让渲染器判定，避免把静态壁纸烘成无用视频
                    let detection = await SceneOfflineBakeService.detectStaticScene(
                        contentRoot: sceneContentRoot,
                        eligibility: eligibility,
                        itemID: itemID,
                        reason: "detail-apply"
                    )
                    if detection.isStatic {
                        print("[MediaDetailSheet] 渲染器判定纯静态 → 跳过烘焙直接实时应用 \(sceneContentRoot.lastPathComponent)")
                        WallpaperSchedulerService.shared.completeManualWallpaperApply(
                            success: true,
                            screenIDs: targetScreenIDs
                        )
                        isBakingScene = false
                        isSettingWallpaper = false
                        applyWorkshopWallpaperFromLocalURL(sceneContentRoot)
                        return
                    }
                }

                let persistID = await MainActor.run {
                    mediaLibrary.downloadedItems.first { $0.item.id == itemID && $0.isActive }?.id
                }
                let displayTitle = await MainActor.run {
                    mediaLibrary.downloadedItems.first { $0.item.id == itemID && $0.isActive }?.item.title
                        ?? resolvedItem.title
                }
                let cacheKey = persistID ?? SceneOfflineBakeService.stableOrphanCacheItemID(contentRootPath: sceneContentRoot.path)

                // 使用 wallpaper-wgpu bake 子命令烘焙
                let artifact = try await SceneOfflineBakeService.bake(
                    eligibility: eligibility,
                    contentRoot: sceneContentRoot,
                    cacheItemID: cacheKey,
                    renderer: .wallpaperWgpu,
                    persistArtifactToItemID: persistID,
                    progressItemID: itemID,
                    displayTitle: displayTitle,
                    outputSize: outputSize,
                    progress: { progress in
                        // 全局 tracker 会广播通知；本地回调兜底当前页即时刷新
                        updateSceneBakeProgress(progress)
                    }
                )

                await MainActor.run {
                    isBakingScene = false
                    isSettingWallpaper = false
                    scheduleSceneBakeSuccessFlash()
                    // 直接使用刚生成的产物，避免媒体库记录异步刷新导致再次触发烘焙。
                    applyBakedLoopVideoAsWallpaper(URL(fileURLWithPath: artifact.videoPath))
                }
            } catch {
                await MainActor.run {
                    WallpaperSchedulerService.shared.completeManualWallpaperApply(
                        success: false,
                        screenIDs: targetScreenIDs
                    )
                    isBakingScene = false
                    isSettingWallpaper = false
                    let detail = Self.truncateErrorMessage(error.localizedDescription)
                    errorMessage = detail
                    showError = true
                    print("[SceneWallpaper] 离线烘焙失败: \(error.localizedDescription)")
                }
            }
        }
    }

    /// 系统分享：已下载的本地源文件（视频分享文件，常见静图分享 NSImage）
    private func shareDownloadedMediaFile() {
        guard isAlreadyDownloaded else { return }
        let url = findLocalWorkshopFile() ?? resolvedShareableFileFromRecordOrCover()
        guard let url else { return }
        let items = SystemShareSupport.itemsForLocalFile(at: url)
        SystemShareSupport.presentPicker(items: items, anchorView: sharePickerAnchorView)
    }

    /// 将离线烘焙 MP4 作为文件引用写入剪贴板，供 Finder 等应用直接粘贴。
    @MainActor
    private func copyBakedSceneVideoToPasteboard(_ videoURL: URL) {
        guard SceneOfflineBakeService.isUsableBakedVideo(at: videoURL) else { return }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.writeObjects([videoURL as NSURL]) else {
            print("[MediaDetailSheet] ⚠️ 无法复制烘焙视频到剪贴板: \(videoURL.path)")
            return
        }

        copyToastMessage = t("烘焙视频已复制")
        showCopyLinkToast = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            showCopyLinkToast = false
        }
        print("[MediaDetailSheet] 已复制烘焙视频到剪贴板: \(videoURL.lastPathComponent)")
    }

    /// 复制当前壁纸的静态图片到剪贴板
    private func copyStaticImageToPasteboard() {
        Task { @MainActor in
            let activeRecord = previewRecord ?? currentDownloadRecord
            let previewVariant = activeRecord?.previewTimeVariant

            // 0. 详情项正被桌面播放且未切换时段预览时，优先抓「背景当前帧」：
            // 烘焙帧 / poster / Workshop 预览图都是开头帧或静态预览，不是背景正在显示的画面。
            if previewSelection == nil,
               let source = liveDesktopFrameSourceForDetailItem(),
               let frame = captureLiveDesktopFrameForDetailItem(from: source) {
                let image = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([image])
                copyToastMessage = t("已复制背景当前帧")
                showCopyLinkToast = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    showCopyLinkToast = false
                }
                print("[MediaDetailSheet] ✅ 已复制背景当前帧到剪贴板（source=\(source)）")
                return
            }

            var imageURL: URL?
            let imageExtensions: Set<String> = [
                "jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "avif", "bmp", "tiff", "tif"
            ]
            let videoExtensions: Set<String> = ["mp4", "mov", "webm", "m4v", "mkv"]
            let cache = VideoThumbnailCache.shared
            let itemID = activeRecord?.item.id ?? resolvedItem.id

            // 1. 优先复制抽帧图片（对齐详情页封面优先级：多时段变体 → 烘焙视频抽帧 → 已缓存的 scene_bake_* / scene_realtime_*）
            if let record = activeRecord {
                // 1a. 多时段烘焙/抽帧变体：优先当前预览或当前时段命中的高清抽帧
                if let variant = previewVariant {
                    if let poster = cache.timeVariantHDPoster(itemID: itemID, variant: variant) {
                        imageURL = poster
                    } else if let artifact = variant.artifact,
                              SceneOfflineBakeService.isUsableBakedVideo(at: URL(fileURLWithPath: artifact.videoPath)) {
                        imageURL = await cache.sceneBakePosterJPEGFileURL(
                            forLocalVideo: URL(fileURLWithPath: artifact.videoPath),
                            itemID: itemID,
                            variantID: variant.id
                        )
                    }
                }

                // 1b. 通用/生效烘焙视频产物抽帧（兼容多时段变体与单烘焙产物）
                if imageURL == nil,
                   let artifact = record.resolvedActiveBakeArtifact(at: .now) {
                    imageURL = await cache.sceneBakePosterJPEGFileURL(
                        forLocalVideo: URL(fileURLWithPath: artifact.videoPath),
                        itemID: itemID
                    )
                }

                // 1c. 若当前变体尚无独立高清抽帧，回落到其它已就绪时段变体的高清抽帧（拒绝列表小图）
                if imageURL == nil,
                   let variantPoster = record.resolvedActiveTimeVariantPosterURL(at: .now),
                   !variantPoster.lastPathComponent.hasPrefix("list_"),
                   FileManager.default.fileExists(atPath: variantPoster.path) {
                    imageURL = variantPoster
                }
            }

            // 1d. 已缓存的高清抽帧静帧（烘焙封面 scene_bake_* / 实时与重新抽帧 scene_realtime_*）
            if imageURL == nil, activeRecord != nil || isAlreadyDownloaded {
                imageURL = cache.cachedSceneBakePosterFileURLIfExists(itemID: itemID)
                    ?? cache.latestSceneRealtimePosterFileURLIfExists(itemID: itemID)
                if imageURL == nil {
                    imageURL = await LibraryThumbnailDiskReader.shared.realtimePoster(
                        itemID: itemID,
                        context: VideoThumbnailCache.libraryLookupContext()
                    )
                }
            }

            // 2. 本机视频壁纸：优先取高清 poster，必要时从视频抽一帧（Web 工程跳过目录内素材视频）
            if imageURL == nil, !isCurrentDownloadedWebProject {
                let candidateVideoURLs: [URL] = {
                    var urls: [URL] = []
                    if let localURL = activeRecord?.localFileURL {
                        if let videoURL = MediaItem.resolveLocalVideoFile(from: localURL) {
                            urls.append(videoURL)
                        } else if videoExtensions.contains(localURL.pathExtension.lowercased()) {
                            urls.append(localURL)
                        }
                    }
                    if let workshop = findLocalWorkshopFile() {
                        if let videoURL = MediaItem.resolveLocalVideoFile(from: workshop) {
                            urls.append(videoURL)
                        } else if videoExtensions.contains(workshop.pathExtension.lowercased()) {
                            urls.append(workshop)
                        }
                    }
                    if let preview = previewVideoURL,
                       preview.isFileURL,
                       videoExtensions.contains(preview.pathExtension.lowercased()) {
                        urls.append(preview)
                    }
                    // 去重
                    var seen = Set<String>()
                    return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
                }()

                for videoURL in candidateVideoURLs {
                    if let cached = cache.cachedPosterJPEGFileURLIfExists(forLocalVideo: videoURL) {
                        imageURL = cached
                        break
                    }
                    if let poster = await cache.posterJPEGFileURL(forLocalVideo: videoURL) {
                        imageURL = poster
                        break
                    }
                }
            }

            // 3. 兜底：Workshop 预览图 / 本地静态图文件
            if imageURL == nil {
                let localCandidates: [URL] = {
                    var urls: [URL] = []
                    if let recordURL = activeRecord?.localFileURL {
                        urls.append(recordURL)
                    }
                    if let workshop = findLocalWorkshopFile() {
                        urls.append(workshop)
                    }
                    if isLocalFile,
                       resolvedItem.coverImageURL.isFileURL {
                        urls.append(resolvedItem.coverImageURL)
                    }
                    var seen = Set<String>()
                    return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
                }()

                for local in localCandidates {
                    if let preview = MediaItem.resolveLocalWorkshopPreviewImage(from: local),
                       FileManager.default.fileExists(atPath: preview.path) {
                        imageURL = preview
                        break
                    }
                    let ext = local.pathExtension.lowercased()
                    if imageExtensions.contains(ext),
                       FileManager.default.fileExists(atPath: local.path) {
                        imageURL = local
                        break
                    }
                }
            }

            // 4. 封面图（本地文件优先；远程封面尽量下载后写入剪贴板）
            if imageURL == nil {
                let cover = resolvedItem.coverImageURL
                if cover.isFileURL, FileManager.default.fileExists(atPath: cover.path) {
                    imageURL = cover
                } else if let image = await loadNSImageForPasteboard(from: cover) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([image])
                    copyToastMessage = t("wallpaperDetail.imageCopied")
                    showCopyLinkToast = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        showCopyLinkToast = false
                    }
                    print("[MediaDetailSheet] ✅ 已复制静态图片到剪贴板（远程封面）")
                    return
                }
            }

            guard let imageURL, FileManager.default.fileExists(atPath: imageURL.path) else {
                print("[MediaDetailSheet] ⚠️ 未找到可复制的静态图片")
                return
            }

            if let image = NSImage(contentsOf: imageURL) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([image])
                copyToastMessage = t("wallpaperDetail.imageCopied")
                showCopyLinkToast = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    showCopyLinkToast = false
                }
                print("[MediaDetailSheet] ✅ 已复制静态图片到剪贴板: \(imageURL.lastPathComponent)")
            } else {
                print("[MediaDetailSheet] ⚠️ 无法读取图片文件: \(imageURL.path)")
            }
        }
    }

    // MARK: - 背景当前帧（复制静态图片优先来源）

    private enum LiveDesktopFrameSource: CustomStringConvertible {
        /// scene 渲染进程 / web daemon 窗口
        case externalRenderer
        /// Helper 内置 AVPlayer 桌面视频窗口
        case helperVideo

        var description: String {
            switch self {
            case .externalRenderer: return "externalRenderer"
            case .helperVideo: return "helperVideo"
            }
        }
    }

    /// 判定详情项当前是否正被桌面播放，并给出抓帧来源。
    /// 匹配口径与 `stopPlayingWallpaperIfNeeded` 一致：workshop 项按 workshopID contains；
    /// 非 workshop 项用下载记录本地文件（归一化视频实体后）与当前播放视频比对。
    private func liveDesktopFrameSourceForDetailItem() -> LiveDesktopFrameSource? {
        let item = resolvedItem
        let bridge = WallpaperEngineXBridge.shared

        if bridge.isControllingExternalEngine,
           let livePath = bridge.currentWallpaperPathForDesign,
           pathMatchesDetailItem(livePath, item: item) {
            return .externalRenderer
        }

        if let liveVideo = VideoWallpaperManager.shared.currentVideoURL,
           pathMatchesDetailItem(liveVideo.path, item: item) {
            return .helperVideo
        }
        return nil
    }

    private func pathMatchesDetailItem(_ path: String, item: MediaItem) -> Bool {
        guard !path.isEmpty else { return false }
        if path.contains(item.id) { return true }
        if item.id.hasPrefix("workshop_") {
            return path.contains(String(item.id.dropFirst("workshop_".count)))
        }
        guard let recordURL = currentDownloadRecord?.localFileURL else { return false }
        let resolved = MediaItem.resolveLocalVideoFile(from: recordURL) ?? recordURL
        if resolved.standardizedFileURL.path == URL(fileURLWithPath: path).standardizedFileURL.path {
            return true
        }
        // 渲染/播放路径位于详情项目的目录下（本地导入工程目录）
        let container = resolved.deletingLastPathComponent().standardizedFileURL.path
        return URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(container)
    }

    /// 按来源抓取桌面壁纸窗口当前帧；kind 收敛抓取对象，避免多屏异壁纸时抓错屏。
    private func captureLiveDesktopFrameForDetailItem(from source: LiveDesktopFrameSource) -> CGImage? {
        let bridge = WallpaperEngineXBridge.shared
        switch source {
        case .externalRenderer:
            return bridge.captureExternalRendererFrameForCopy()
        case .helperVideo:
            return bridge.captureHelperVideoWindowFrameForCopy()
        }
    }

    /// 为剪贴板加载图片：本地直接读，远程则下载
    private func loadNSImageForPasteboard(from url: URL) async -> NSImage? {
        if url.isFileURL {
            return NSImage(contentsOf: url)
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            return NSImage(data: data)
        } catch {
            print("[MediaDetailSheet] ⚠️ 下载封面失败: \(error.localizedDescription)")
            return nil
        }
    }

    private func resolvedShareableFileFromRecordOrCover() -> URL? {
        if let record = currentDownloadRecord {
            let u = record.localFileURL
            guard FileManager.default.fileExists(atPath: u.path) else { return nil }
            var isDir: ObjCBool = false
            _ = FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
            if isDir.boolValue { return pickWorkshopPlayableFile(from: u) }
            return u
        }
        if isLocalFile,
           resolvedItem.coverImageURL.isFileURL,
           FileManager.default.fileExists(atPath: resolvedItem.coverImageURL.path) {
            return resolvedItem.coverImageURL
        }
        return nil
    }

    /// 查找本地已下载的 Workshop 文件
    private func findLocalWorkshopFile() -> URL? {
        findLocalWorkshopFile(for: resolvedItem)
    }

    private func findLocalWorkshopFile(for item: MediaItem) -> URL? {
        if item.id.hasPrefix("workshop_") {
            let workshopID = String(item.id.dropFirst("workshop_".count))
            let fm = FileManager.default

            if let record = MediaLibraryService.shared.downloadedItems.first(where: { $0.item.id == item.id }) {
                let recordedURL = record.localFileURL
                if let resolved = resolveWorkshopContentPath(recordedURL, workshopID: workshopID), fm.fileExists(atPath: resolved.path) {
                    return pickWorkshopPlayableFile(from: resolved)
                }
            }

            let mediaFolder = DownloadPathManager.shared.mediaFolderURL
            let steamPath = mediaFolder
                .appendingPathComponent("workshop_\(workshopID)/steamapps/workshop/content/431960/\(workshopID)")
            let rootPath = mediaFolder.appendingPathComponent("workshop_\(workshopID)")

            if fm.fileExists(atPath: steamPath.path) {
                return pickWorkshopPlayableFile(from: steamPath)
            }
            if fm.fileExists(atPath: rootPath.path) {
                return pickWorkshopPlayableFile(from: rootPath)
            }
            if let matchedFolder = WorkshopPathIdentity.findWorkshopFolder(
                in: mediaFolder,
                matchingWorkshopID: workshopID
            ) {
                if let resolved = resolveWorkshopContentPath(matchedFolder, workshopID: workshopID),
                   fm.fileExists(atPath: resolved.path) {
                    return pickWorkshopPlayableFile(from: resolved)
                }
                return pickWorkshopPlayableFile(from: matchedFolder)
            }
            return nil
        }

        // 本地导入等非 workshop_ id：依赖媒体库下载记录路径
        if let record = MediaLibraryService.shared.downloadedItems.first(where: { $0.item.id == item.id }) {
            let recordedURL = record.localFileURL
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: recordedURL.path, isDirectory: &isDir) else { return nil }
            return pickWorkshopPlayableFile(from: recordedURL)
        }
        return nil
    }

    /// 预览设为壁纸的内容：优先已烘焙 MP4 → 场景无烘焙时渲染器实时预览 → 本地视频文件 → 静态封面图
    private func previewWallpaper() async {
        let targetURL: URL?
        var isWebPreview = false

        // 1. 已烘焙的 Scene MP4
        if let cachedSceneBakeVideoURL {
            targetURL = cachedSceneBakeVideoURL
        }
        // 1.5 已下载的场景项目但无烘焙成片：直接调用渲染器开窗实时预览
        // （与「重新烘焙」弹窗里的眼睛按钮同一条 `SceneOfflineBakeService.preview` 路径）
        else if currentDownloadRecord?.sceneBakeEligibility != nil, tryPreviewSceneWithRenderer() {
            return
        }
        // 2. 本地 Workshop 文件/目录
        else if let localURL = findLocalWorkshopFile() {
            let ext = localURL.pathExtension.lowercased()
            if ["mp4", "mov", "webm"].contains(ext) {
                targetURL = localURL
            } else {
                // 判断目录内容类型（scene/web/image/video 等）
                var checkDir = localURL
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDir), !isDir.boolValue {
                    checkDir = localURL.deletingLastPathComponent()
                }
                let contentType = determineWorkshopContentType(at: checkDir)
                if contentType == .web {
                    targetURL = checkDir
                    isWebPreview = true
                } else {
                    // 非 web 类型回退到静态图或原路径
                    targetURL = resolvedShareableFileFromRecordOrCover() ?? localURL
                }
            }
        }
        // 3. 静态图（封面或下载记录中的图片）
        else if let imageURL = resolvedShareableFileFromRecordOrCover() {
            targetURL = imageURL
        }
        // 4. 网络封面图兜底
        else {
            targetURL = resolvedItem.posterURL
        }

        guard let url = targetURL else { return }
        var aspectRatio: Double? = parseAspectRatio(from: resolvedItem.exactResolution)
        // 视频文件优先读取实际尺寸，更准确
        if ["mp4", "mov", "webm"].contains(url.pathExtension.lowercased()) {
            aspectRatio = await videoAspectRatio(of: url) ?? aspectRatio
        }
        // Web壁纸传递背景图URL作为占位符
        let posterForPreview: URL? = isWebPreview ? preferredWorkshopPosterForVideo : nil
        PreviewWindowManager.shared.openPreview(url: url, aspectRatio: aspectRatio, isWeb: isWebPreview, posterURL: posterForPreview)
    }

    /// 场景项目未烘焙时的预览：直接调用 wallpaper-wgpu 渲染器开窗实时预览
    /// （与「重新烘焙」渲染器弹窗里的眼睛按钮同一条 `SceneOfflineBakeService.preview` 路径）。
    /// 返回 true 表示已启动渲染器预览；false 表示记录/资格缺失或渲染器不可用，调用方回退静态图预览。
    private func tryPreviewSceneWithRenderer() -> Bool {
        guard let record = currentDownloadRecord,
              record.sceneBakeEligibility != nil,
              SceneOfflineBakeService.isRendererAvailable(.wallpaperWgpu) else {
            return false
        }
        do {
            try SceneOfflineBakeService.preview(record: record, renderer: .wallpaperWgpu)
            activeScenePreviewRenderer = .wallpaperWgpu
            return true
        } catch {
            print("[MediaDetailSheet] previewWallpaper: scene renderer preview failed: \(error.localizedDescription)")
            return false
        }
    }

    /// 从 "1920x1080" / "1920 x 1080" / "1080X1920" 这类分辨率字符串解析宽高比
    private func parseAspectRatio(from resolution: String?) -> Double? {
        guard let resolution = resolution else { return nil }
        let trimmed = resolution
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "X", with: "x")
        let parts = trimmed.split(separator: "x")
        guard parts.count == 2,
              let w = Double(parts[0]),
              let h = Double(parts[1]),
              h > 0 else { return nil }
        return w / h
    }

    /// 读取本地视频文件的实际宽高比（支持竖屏视频的旋转信息）
    private func videoAspectRatio(of url: URL) async -> Double? {
        let asset = AVAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return nil }
        let size = try? await track.load(.naturalSize)
        guard let size = size, size.height > 0 else { return nil }
        let transform = try? await track.load(.preferredTransform)
        // 检查是否有 90 度旋转（竖屏视频）
        let isPortrait = abs(transform?.b ?? 0) == 1.0 && abs(transform?.c ?? 0) == 1.0
        if isPortrait {
            return size.height / size.width
        }
        return size.width / size.height
    }

    /// 含 `project.json` 的工程根（目录本身，或单文件的父目录）
    private func sceneEngineContentRoot(for localURL: URL) -> URL {
        var isDir: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDir)
        return isDir.boolValue ? localURL : localURL.deletingLastPathComponent()
    }

    private func resolveWorkshopContentPath(_ url: URL, workshopID: String) -> URL? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }

        // 已经是最终内容目录
        if isDir.boolValue,
           url.pathComponents.suffix(2).joined(separator: "/") == "431960/\(workshopID)" {
            return url
        }

        // 可能记录的是 workshop_xxx 根目录
        if isDir.boolValue {
            let nested = url.appendingPathComponent("steamapps/workshop/content/431960/\(workshopID)")
            if fm.fileExists(atPath: nested.path) {
                return nested
            }
        }

        // 可能直接记录了 scene.pkg 或视频文件
        if !isDir.boolValue {
            let ext = url.pathExtension.lowercased()
            if ["pkg", "mp4", "mov", "webm"].contains(ext) {
                return url
            }
        }

        return nil
    }

    /// Workshop 内容类型
    private enum WorkshopContentType: Equatable {
        case video        // 纯视频类型，WaifuX 可直接播放
        case scene        // 场景类型，需要 Wallpaper Engine CLI 渲染
        case web          // Web 类型，需要 Wallpaper Engine CLI 渲染
        case image        // 静态图片壁纸（无 type/file，有 background 图片）
        case unsupported(String) // 不支持的类型（如 application、游戏等）
        case unknown
    }

    /// 确定 Workshop 内容类型（通过 project.json 判断）
    private func determineWorkshopContentType(at contentDir: URL) -> WorkshopContentType {
        let projectURL = contentDir.appendingPathComponent("project.json")
        guard let data = try? Data(contentsOf: projectURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .unknown
        }

        // 1. 优先读取明确的 type 字段
        if let typeString = json["type"] as? String {
            let type = typeString.lowercased()
            switch type {
            case "video": return .video
            case "scene": return .scene
            case "web": return .web
            default: return .unsupported(typeString)
            }
        }

        // 2. 启发式推断（type 缺失时常见于预设包/依赖型壁纸）
        return inferWorkshopContentType(from: json, contentDir: contentDir)
    }

    /// 当 project.json 缺少 type 字段时的启发式类型推断
    private func inferWorkshopContentType(from json: [String: Any], contentDir: URL) -> WorkshopContentType {
        let fm = FileManager.default

        // 1. 有 background 指向明确的媒体文件 → 优先按实际媒体类型识别（不应被 dependency/preset 覆盖为 web）
        if let background = json["background"] as? String {
            let bgPath = contentDir.appendingPathComponent(background).path
            if fm.fileExists(atPath: bgPath) {
                let ext = (background as NSString).pathExtension.lowercased()
                if ["jpg", "jpeg", "png", "bmp", "gif", "webp", "tga", "tif", "tiff",
                    "heic", "heif", "avif"].contains(ext) {
                    return .image
                }
                if ["mp4", "mov", "webm"].contains(ext) {
                    return .video
                }
            }
        }

        // 1.5 file 明确指向 HTML 入口 → Web
        if let file = json["file"] as? String {
            let ext = (file as NSString).pathExtension.lowercased()
            if ext == "html" || ext == "htm" {
                return .web
            }
        }

        // 2. 有 dependency + preset → Web 预设
        if json["dependency"] != nil && json["preset"] != nil {
            return .web
        }

        // 目录下有 scene.pkg 或 scene.json → scene
        if fm.fileExists(atPath: contentDir.appendingPathComponent("scene.pkg").path) ||
           fm.fileExists(atPath: contentDir.appendingPathComponent("scene.json").path) {
            return .scene
        }

        // 目录下有视频文件 → video
        let rootContents = try? fm.contentsOfDirectory(at: contentDir, includingPropertiesForKeys: nil)
        if rootContents?.contains(where: { ["mp4", "mov", "webm"].contains($0.pathExtension.lowercased()) }) == true {
            return .video
        }

        // 有 dependency → 尝试 web
        if json["dependency"] != nil {
            return .web
        }

        return .unknown
    }

    private func pickWorkshopPlayableFile(from contentPath: URL) -> URL {
        var isDir: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: contentPath.path, isDirectory: &isDir), isDir.boolValue else {
            // 如果不是目录，检查是否是视频文件
            let ext = contentPath.pathExtension.lowercased()
            if ["mp4", "mov", "webm"].contains(ext) {
                // 兼容历史误记路径：若该视频文件位于明确 type=web 的工程目录内，回退返回工程目录
                let parentDir = contentPath.deletingLastPathComponent()
                if determineWorkshopContentType(at: parentDir) == .web {
                    return parentDir
                }
                return contentPath
            }
            // pkg 文件也直接返回
            if ext == "pkg" {
                return contentPath
            }
            // 其他文件返回目录（让 CLI 处理）
            return contentPath.deletingLastPathComponent()
        }

        let contentPath = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: contentPath)

        // 目录内容：先统计有哪些文件类型
        let rootContents = try? fm.contentsOfDirectory(at: contentPath, includingPropertiesForKeys: nil)
        let hasPkgFile = rootContents?.contains(where: { $0.pathExtension.lowercased() == "pkg" }) ?? false
        let hasProjectJson = fm.fileExists(atPath: contentPath.appendingPathComponent("project.json").path)

        // 1. 先检查 project.json 确定内容类型
        let contentType = determineWorkshopContentType(at: contentPath)

        // 2. 纯视频类型 → 优先用 project.json 中 background/file 字段的明确路径，其次递归查找
        if contentType == .video {
            if let projectData = try? Data(contentsOf: contentPath.appendingPathComponent("project.json")),
               let projectJson = try? JSONSerialization.jsonObject(with: projectData) as? [String: Any] {
                for key in ["background", "file"] {
                    if let path = projectJson[key] as? String {
                        let candidate = contentPath.appendingPathComponent(path)
                        let ext = candidate.pathExtension.lowercased()
                        if ["mp4", "mov", "webm"].contains(ext), fm.fileExists(atPath: candidate.path) {
                            return candidate
                        }
                    }
                }
            }
            // 字段未命中时递归查找视频文件
            if let videoURL = findVideoFile(in: contentPath) {
                return videoURL
            }
            // 有 project.json 且类型是 video 但没找到视频，返回目录
            return contentPath
        }

        // 2.5 明确 Web 类型 → 直接返回工程目录交由 Web 渲染器处理，
        // 不得被根目录的占位或素材视频（如 0 字节 video.webm）误判成视频壁纸。
        if contentType == .web {
            return contentPath
        }

        // 2.6 明确 Scene 类型 → 返回工程目录或嵌套 .pkg，交由渲染器处理
        if contentType == .scene {
            if hasPkgFile {
                return contentPath
            }
            if let pkgURL = findPkgFile(in: contentPath) {
                return pkgURL
            }
            return contentPath
        }

        // 2.7 静态图片壁纸 → 返回 background 图片路径（不走视频/CLI）
        if contentType == .image {
            if let projectData = try? Data(contentsOf: contentPath.appendingPathComponent("project.json")),
               let projectJson = try? JSONSerialization.jsonObject(with: projectData) as? [String: Any],
               let background = projectJson["background"] as? String {
                let imagePath = contentPath.appendingPathComponent(background)
                if fm.fileExists(atPath: imagePath.path) {
                    return imagePath
                }
            }
            return contentPath
        }

        // 3. 如果根目录直接有视频文件（无明确 project.json type 时的纯视频 Workshop 常见情况）。
        // AVPlayer 对 h264/h265 (mp4/mov) 兼容性最好，vp9 (webm) 可能无法打开；
        // Workshop 壁纸常同时自带预烘焙 mp4 + webm，必须优先 mp4/mov，webm 仅兜底，且跳过 0 字节占位文件。
        let isNonEmptyFile: (URL) -> Bool = { url in
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return size > 0
        }
        if let rootVideo = rootContents?.first(where: {
            ["mp4", "mov", "m4v"].contains($0.pathExtension.lowercased()) && isNonEmptyFile($0)
        }) {
            return rootVideo
        }
        if let rootVideo = rootContents?.first(where: {
            $0.pathExtension.lowercased() == "webm" && isNonEmptyFile($0)
        }) {
            return rootVideo
        }

        // 4. 如果根目录直接有 .pkg 文件，这是 scene 类型，需要 CLI
        if hasPkgFile {
            return contentPath
        }

        // 5. unknown 类型：递归查找 .pkg 文件
        if contentType == .unknown {
            if let pkgURL = findPkgFile(in: contentPath) {
                return pkgURL
            }
        }

        // 6. 如果有 project.json 但不是 video 类型，返回目录让 CLI 处理
        if hasProjectJson {
            return contentPath
        }

        // 7. 兜底：递归找视频文件（处理嵌套目录中的视频）
        if let videoURL = findVideoFile(in: contentPath) {
            return videoURL
        }

        // 8. 什么都没找到，返回目录
        return contentPath
    }

    /// 递归查找目录中的视频文件（优先 mp4/mov/m4v，跳过 0 字节占位文件）
    private func findVideoFile(in directory: URL) -> URL? {
        let fm = FileManager.default
        let preferredExts: Set<String> = ["mp4", "mov", "m4v"]
        let videoExts: Set<String> = ["mp4", "mov", "m4v", "webm"]
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }
        var fallbackWebm: URL?
        for case let fileURL as URL in enumerator {
            let ext = fileURL.pathExtension.lowercased()
            guard videoExts.contains(ext) else { continue }
            let size = (try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else { continue }
            if preferredExts.contains(ext) {
                return fileURL
            }
            if fallbackWebm == nil {
                fallbackWebm = fileURL
            }
        }
        return fallbackWebm
    }

    /// 递归查找目录中的 .pkg 文件
    private func findPkgFile(in directory: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }
        for case let fileURL as URL in enumerator {
            if fileURL.pathExtension.lowercased() == "pkg" {
                return fileURL
            }
        }
        return nil
    }

    private func workshopContentDirectory(for item: MediaItem) -> URL? {
        let fm = FileManager.default
        guard let localURL = findLocalWorkshopFile(for: item) else { return nil }

        var isDir: ObjCBool = false
        if fm.fileExists(atPath: localURL.path, isDirectory: &isDir) {
            if isDir.boolValue {
                return localURL
            }
            return localURL.deletingLastPathComponent()
        }
        return nil
    }

    private func localWorkshopPreviewImageURL(for item: MediaItem) -> URL? {
        let fm = FileManager.default
        guard let contentDir = workshopContentDirectory(for: item) else { return nil }

        let projectURL = contentDir.appendingPathComponent("project.json")
        if let data = try? Data(contentsOf: projectURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let previewName = json["preview"] as? String,
           !previewName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let previewURL = contentDir.appendingPathComponent(previewName)
            if fm.fileExists(atPath: previewURL.path) {
                return previewURL
            }
        }

        // 兼容无 project.json 或字段缺失
        let fallbackNames = ["preview.gif", "preview.jpg", "preview.jpeg", "preview.png", "preview.webp"]
        for name in fallbackNames {
            let candidate = contentDir.appendingPathComponent(name)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    /// 如果 Workshop 项已下载本地资产，优先注入本地视频和本地预览图
    private func itemWithLocalWorkshopVideo(_ item: MediaItem) -> MediaItem {
        guard item.id.hasPrefix("workshop_") else { return item }
        // 没有下载记录 = 还在下载 / 已删除；磁盘上的 workshop_ 目录可能是 steamcmd 写了一半的，
        // 不能把其中的视频或 preview.* 注入详情背景。
        guard MediaLibraryService.shared.downloadRecord(for: item.id)?.isActive == true else {
            return item
        }

        var updatedPreviewVideoURL = item.previewVideoURL
        var updatedPosterURL = item.posterURL
        let videoExts = Self.previewVideoExtensions

        let isWebProject: Bool = {
            if let contentDir = workshopContentDirectory(for: item),
               determineWorkshopContentType(at: contentDir) == .web {
                return true
            }
            if let record = MediaLibraryService.shared.downloadedItems.first(where: { $0.item.id == item.id }),
               MediaItem.localWorkshopProjectType(from: record.localFileURL) == "web" {
                return true
            }
            return false
        }()

        // Web 工程里的 .webm / .mp4 是页面图层/模板素材，不是壁纸成片，不能注入详情页视频背景
        if !isWebProject {
            // 1) 可播放文件路径（pickWorkshopPlayableFile 可能直接返回 mp4）
            if let localPlayable = findLocalWorkshopFile(for: item) {
                if videoExts.contains(localPlayable.pathExtension.lowercased()) {
                    updatedPreviewVideoURL = localPlayable
                } else if let nestedVideo = MediaItem.resolveLocalVideoFile(from: localPlayable) {
                    // 2) content 目录 / project 根内嵌视频
                    updatedPreviewVideoURL = nestedVideo
                }
            }

            // 3) 下载记录路径再兜底扫一遍（与 findLocal 偶发路径不一致时）
            if updatedPreviewVideoURL == nil || !(updatedPreviewVideoURL?.isFileURL ?? false),
               let record = MediaLibraryService.shared.downloadedItems.first(where: { $0.item.id == item.id }) {
                let recorded = record.localFileURL
                if videoExts.contains(recorded.pathExtension.lowercased()) {
                    updatedPreviewVideoURL = recorded
                } else if let nestedVideo = MediaItem.resolveLocalVideoFile(from: recorded) {
                    updatedPreviewVideoURL = nestedVideo
                }
            }
        }

        if let localPreviewURL = localWorkshopPreviewImageURL(for: item) {
            updatedPosterURL = localPreviewURL
        }

        if updatedPreviewVideoURL == item.previewVideoURL && updatedPosterURL == item.posterURL {
            return item
        }

        return MediaItem(
            slug: item.slug,
            title: item.title,
            pageURL: item.pageURL,
            thumbnailURL: item.thumbnailURL,
            resolutionLabel: item.resolutionLabel,
            collectionTitle: item.collectionTitle,
            summary: item.summary,
            previewVideoURL: updatedPreviewVideoURL,
            previewVideoFallbackURL: item.previewVideoFallbackURL,
            posterURL: updatedPosterURL,
            tags: item.tags,
            exactResolution: item.exactResolution,
            durationSeconds: item.durationSeconds,
            downloadOptions: item.downloadOptions,
            sourceName: item.sourceName,
            isAnimatedImage: item.isAnimatedImage,
            subscriptionCount: item.subscriptionCount,
            favoriteCount: item.favoriteCount,
            viewCount: item.viewCount,
            ratingScore: item.ratingScore,
            authorName: item.authorName,
            authorSteamID: item.authorSteamID,
            authorAvatarURL: item.authorAvatarURL,
            fileSize: item.fileSize,
            createdAt: item.createdAt,
            updatedAt: item.updatedAt,
            customTitle: item.customTitle
        )
    }

    /// 修复历史脏数据：早期导入未读 project.json 的 workshopid 字段，可能把本地 hash/UUID
    /// 伪造成了打不开的 Steam 链接。这里从本地 project.json 重新提取真实 ID 并修正 pageURL。
    private func itemWithCorrectedWorkshopPageURL(_ item: MediaItem) -> MediaItem {
        // 仅 workshop 导入项需要修正
        guard item.id.hasPrefix("workshop_") || item.sourceName == t("wallpaperEngine") else { return item }
        // VSThemes 镜像项的 pageURL 是站点详情页（取链依赖 Referer 链），不改写为 Steam 链接。
        if VSThemesService.isVSThemesItem(item) { return item }

        // 当前 pageURL 已是合法 Steam 链接（含纯数字 ID）则无需修正
        if hasValidSteamPageURL(item) { return item }

        // 定位本地 project.json
        guard let localFileURL = findLocalWorkshopFile(for: item) else { return item }
        let projectRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: localFileURL)
        let projectURL = projectRoot.appendingPathComponent("project.json")
        guard let data = try? Data(contentsOf: projectURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return item
        }

        // 提取真实 Steam ID（与 ImportService 保持一致）
        var steamID = (json["workshopid"] as? String)
            ?? (json["publishedfileid"] as? String)
            ?? (json["id"] as? String)
        steamID = steamID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if steamID == nil || steamID!.isEmpty,
           let rawURL = json["workshopurl"] as? String {
            let urlStr = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !urlStr.isEmpty {
                steamID = extractSteamIDFromWorkshopURL(urlStr)
            }
        }
        // 必须是纯数字才算真实 Steam ID
        guard let realID = steamID, !realID.isEmpty, realID.allSatisfy(\.isNumber) else {
            return item
        }

        let correctedPageURL = URL(string: "https://steamcommunity.com/sharedfiles/filedetails/?id=\(realID)")!
        return MediaItem(
            slug: item.slug,
            title: item.title,
            pageURL: correctedPageURL,
            thumbnailURL: item.thumbnailURL,
            resolutionLabel: item.resolutionLabel,
            collectionTitle: item.collectionTitle,
            summary: item.summary,
            previewVideoURL: item.previewVideoURL,
            previewVideoFallbackURL: item.previewVideoFallbackURL,
            posterURL: item.posterURL,
            tags: item.tags,
            exactResolution: item.exactResolution,
            durationSeconds: item.durationSeconds,
            downloadOptions: item.downloadOptions,
            sourceName: item.sourceName,
            isAnimatedImage: item.isAnimatedImage,
            subscriptionCount: item.subscriptionCount,
            favoriteCount: item.favoriteCount,
            viewCount: item.viewCount,
            ratingScore: item.ratingScore,
            authorName: item.authorName,
            authorSteamID: item.authorSteamID,
            authorAvatarURL: item.authorAvatarURL,
            fileSize: item.fileSize,
            createdAt: item.createdAt,
            updatedAt: item.updatedAt,
            customTitle: item.customTitle
        )
    }

    /// 判断 item 的 pageURL 是否是合法的 Steam Workshop 链接（非本地 file URL、ID 为纯数字）
    private func hasValidSteamPageURL(_ item: MediaItem) -> Bool {
        let url = item.pageURL
        // 本地 file URL（导入时无真实 ID 的兜底）不算合法 Steam 链接
        if url.isFileURL { return false }
        guard url.absoluteString.contains("steamcommunity.com/sharedfiles/filedetails") else { return false }
        // 取 id 参数，必须纯数字
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let id = comps.queryItems?.first(where: { $0.name.lowercased() == "id" })?.value,
              !id.isEmpty, id.allSatisfy(\.isNumber) else { return false }
        return true
    }

    /// 从 Steam 链接提取 Workshop ID，支持 https 与 steam:// 两种形式
    private func extractSteamIDFromWorkshopURL(_ urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.allSatisfy(\.isNumber), !trimmed.isEmpty { return trimmed }
        guard let url = URL(string: trimmed),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = comps.path.lowercased()
        if path.contains("sharedfiles/filedetails") {
            return comps.queryItems?.first(where: { $0.name.lowercased() == "id" })?.value
        }
        if trimmed.lowercased().hasPrefix("steam://"), path.contains("communityfilepage") {
            return path.split(separator: "/").last.map(String.init)
        }
        return nil
    }

    /// 当前详情项是否有合法 Steam 链接（用于修正本地 workshop 的 pageURL）
    private var hasValidSteamPageURL: Bool {
        hasValidSteamPageURL(resolvedItem)
    }

    /// 任意源可复制的远程链接：优先合法 Steam pageURL；
    /// 其余源（VSThemes / MotionBG / Wallsflow / 动态桌面 OSS 等）只要 pageURL 是 http(s) 即可复制。
    private func copyableSourceLinkString(for item: MediaItem) -> String? {
        let url = item.pageURL
        if url.isFileURL { return nil }
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return nil }
        let absolute = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !absolute.isEmpty else { return nil }
        // VSThemes 镜像项（PC 端升级后 id 为 workshop_<id>）：直接复制其原站详情页链接
        if VSThemesService.isVSThemesItem(item) || VSThemesParser.isWallpaperDetailURL(url) {
            return absolute
        }
        // Workshop 源：只复制合法纯数字 ID 的 Steam 链接，避免假链接
        if item.id.hasPrefix("workshop_") || item.sourceName == t("wallpaperEngine") {
            return hasValidSteamPageURL(item) ? absolute : nil
        }
        return absolute
    }

    private var copyableSourceLinkString: String? {
        copyableSourceLinkString(for: resolvedItem)
    }

    /// 当前详情项是否有可复制的来源链接（用于「复制链接」按钮启用/置灰）
    private var hasCopyableSourceLink: Bool {
        copyableSourceLinkString != nil
    }

    private func scheduleSceneBakeSuccessFlash(applied: Bool = true) {
        sceneBakeStatusFlash = t(applied ? "sceneBake.success" : "sceneBake.cached")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            sceneBakeStatusFlash = nil
        }
    }

    private var sceneBakeProgressSubtitle: String {
        if let batch = currentBatch, let variant = currentDownloadRecord?.timeBakeBundle?.variant(id: batch.variantID) {
            return "\(t("重新烘焙")) · \(timeBakeVariantDisplayName(variant)) (\(batch.index + 1)/\(batch.count))"
        }
        if isRebakingVariants { return t("重新烘焙") }
        if NSScreen.screens.count > 1 {
            return t("sceneBake.progressSubtitleMultiDisplay")
        }
        return t("sceneBake.progressSubtitle")
    }

    // MARK: - 作者壁纸弹窗

    @ViewBuilder
    private var authorSheetOverlay: some View {
        if showAuthorSheet,
           let steamID = resolvedItem.authorSteamID {
            AuthorMediaSheet(
                authorName: resolvedItem.authorName ?? t("unknown"),
                authorSteamID: steamID,
                authorAvatarURL: resolvedItem.authorAvatarURL,
                items: authorMediaItems,
                isLoading: isLoadingAuthorItems,
                hasMore: hasMoreAuthorItems,
                activeItemID: resolvedItem.id,
                onSelectItem: { selectedItem in
                    navigateToAuthorMedia(selectedItem)
                },
                onDismiss: {
                    dismissAuthorSheet()
                },
                onLoadMore: {
                    self.loadMoreAuthorMedia()
                },
                onDownloadLoaded: { items in
                    downloadLoadedByAuthor(authorName: resolvedItem.authorName ?? t("unknown"), items: items)
                },
                onDownloadAll: { items in
                    downloadAllByAuthor(authorName: resolvedItem.authorName ?? t("unknown"), items: items)
                },
                isDownloadingAll: $isDownloadingAllAuthor
            )
            .transition(.identity)
            .zIndex(100)
        }
    }

    /// 打开作者壁纸弹窗，开始加载该作者的 Workshop 壁纸列表
    private func openAuthorSheet() {
        guard let steamID = resolvedItem.authorSteamID else { return }
        // 面板已打开且同一作者时，不重复加载
        if showAuthorSheet && steamID == authorLoadedSteamID { return }
        showAuthorSheet = true
        authorLoadedSteamID = steamID
        authorMediaItems = []
        authorItemsPage = 1
        hasMoreAuthorItems = true
        isLoadingAuthorItems = true

        Task {
            do {
                let page = try await viewModel.fetchMediaByAuthor(
                    steamID: steamID,
                    page: 1
                )
                await MainActor.run {
                    if let authorItem = page.items.first(where: {
                        $0.authorName != nil || $0.authorSteamID != nil || $0.authorAvatarURL != nil
                    }) {
                        resolvedItem = mediaItemByMergingAuthorMetadata(resolvedItem, fallback: authorItem)
                    }
                    // 作者列表保留当前项，不排除自己；当前项用 activeItemID 高亮
                    authorMediaItems = page.items
                    hasMoreAuthorItems = page.hasMore
                    isLoadingAuthorItems = false
                }
            } catch {
                AppLogger.error(.media, "加载作者 Workshop 壁纸失败",
                    metadata: ["steamID": steamID, "error": error.localizedDescription])
                await MainActor.run {
                    isLoadingAuthorItems = false
                }
            }
        }
    }

    private func dismissAuthorSheet() {
        showAuthorSheet = false
        authorMediaItems = []
        authorItemsPage = 1
        hasMoreAuthorItems = true
        isLoadingAuthorItems = false
        authorLoadedSteamID = nil
    }

    /// 仅下载作者列表当前已经加载的媒体。
    private func downloadLoadedByAuthor(authorName: String, items: [MediaItem]) {
        downloadAuthorMedia(authorName: authorName, items: items, downloadAllPages: false)
    }

    /// 批量下载作者全部媒体，并自动翻页直到没有更多内容。
    /// 同作者多次批量下载会复用同一文件夹，避免拆成多个同名目录。
    private func downloadAllByAuthor(authorName: String, items: [MediaItem]) {
        downloadAuthorMedia(authorName: authorName, items: items, downloadAllPages: true)
    }

    private func downloadAuthorMedia(
        authorName: String,
        items: [MediaItem],
        downloadAllPages: Bool
    ) {
        let folderStore = LibraryFolderStore.shared
        let libraryService = MediaLibraryService.shared
        var identityKeys = Set(items.flatMap { LibraryFolderStore.mediaAuthorIdentityKeys($0) })
        if let steamID = resolvedItem.authorSteamID?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !steamID.isEmpty {
            identityKeys.insert("steam:\(steamID)")
        }
        let trimmedAuthorName = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAuthorName.isEmpty {
            identityKeys.insert("name:\(trimmedAuthorName.lowercased())")
        }

        // 作者列表项可能缺 authorName/steamID；下载前补齐，便于后续按作者身份复用文件夹
        let stampedItems = items.map {
            mediaItemByMergingAuthorMetadata($0, fallback: resolvedItem)
        }
        let authorSteamID = resolvedItem.authorSteamID

        Task { @MainActor in
            defer {
                isDownloadingAllAuthor = false
                isLoadingAuthorItems = false
            }

            let folder = folderStore.findOrCreateAuthorDownloadFolder(
                name: authorName,
                contentType: .media,
                identityKeys: identityKeys
            )

            let folderID = folder.id
            var successCount = 0
            var failureCount = 0
            var processedIDs = Set<String>()
            var batch = stampedItems
            var nextPage = authorItemsPage + 1
            var shouldLoadNextPage = downloadAllPages && hasMoreAuthorItems
            var paginationError: Error?

            // 逐页串行：一页下载完成后才请求下一页，避免作者作品全部进入队列。
            while true {
                let freshBatch = batch.filter { processedIDs.insert($0.id).inserted }
                // 用户可能已经手动加载了多页；仍按 API 页大小切成小批次，
                // 保持“当前批次完成后再继续”的节奏。
                for start in stride(from: 0, to: freshBatch.count, by: 24) {
                    let end = min(start + 24, freshBatch.count)
                    let result = await downloadMediaBatch(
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

                isLoadingAuthorItems = true
                do {
                    let page = try await viewModel.fetchMediaByAuthor(
                        steamID: authorSteamID ?? "",
                        page: nextPage
                    )
                    let existingIDs = Set(authorMediaItems.map(\.id))
                    let fresh = page.items.filter {
                        !existingIDs.contains($0.id) && !processedIDs.contains($0.id)
                    }
                    authorMediaItems.append(contentsOf: fresh)
                    authorItemsPage = nextPage
                    hasMoreAuthorItems = page.hasMore && !fresh.isEmpty
                    batch = fresh.map {
                        mediaItemByMergingAuthorMetadata($0, fallback: resolvedItem)
                    }
                    shouldLoadNextPage = hasMoreAuthorItems
                    nextPage += 1
                } catch {
                    paginationError = error
                    AppLogger.error(.media, "作者媒体批量下载分页失败",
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

    /// 下载一个作者列表批次。Workshop 与普通媒体共用持久化下载队列。
    private func downloadMediaBatch(
        _ items: [MediaItem],
        authorName: String,
        folderID: String,
        folderStore: LibraryFolderStore,
        libraryService: MediaLibraryService
    ) async -> (success: Int, failure: Int) {
        var pendingItems: [MediaItem] = []
        for item in items {
            if libraryService.isDownloaded(item) {
                folderStore.moveMediaToFolder(
                    mediaID: item.id,
                    folderID: folderID,
                    scope: .downloads
                )
            } else {
                pendingItems.append(item)
            }
        }

        guard !pendingItems.isEmpty else { return (0, 0) }

        let vm = viewModel
        var successCount = 0
        var failureCount = 0
        await withTaskGroup(of: (String, Bool).self) { group in
            for item in pendingItems {
                group.addTask {
                    do {
                        if item.id.hasPrefix("workshop_") {
                            try await vm.downloadWorkshopWallpaper(item, folderID: folderID)
                        } else {
                            guard let bestOption = item.downloadOptions.max(by: {
                                $0.qualityRank < $1.qualityRank
                            }) else {
                                return (item.id, false)
                            }
                            _ = try await vm.downloadMedia(item, option: bestOption, folderID: folderID)
                        }
                        return (item.id, true)
                    } catch {
                        AppLogger.error(.download, "作者媒体批量下载失败",
                            metadata: [
                                "itemID": item.id,
                                "author": authorName,
                                "error": error.localizedDescription
                            ])
                        return (item.id, false)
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
        for item in pendingItems {
            let hasRecord = libraryService.downloadRecords.contains {
                $0.item.id == item.id && $0.isActive
            }
            guard libraryService.isDownloaded(item) || hasRecord else { continue }
            folderStore.moveMediaToFolder(
                mediaID: item.id,
                folderID: folderID,
                scope: .downloads
            )
        }
        return (successCount, failureCount)
    }

    /// 加载更多作者壁纸（分页）
    private func loadMoreAuthorMedia() {
        guard let steamID = resolvedItem.authorSteamID,
              !isLoadingAuthorItems,
              hasMoreAuthorItems else { return }
        isLoadingAuthorItems = true
        let nextPage = authorItemsPage + 1

        Task {
            do {
                let page = try await viewModel.fetchMediaByAuthor(
                    steamID: steamID,
                    page: nextPage
                )
                await MainActor.run {
                    let existingIDs = Set(authorMediaItems.map(\.id))
                    let newItems = page.items.filter { !existingIDs.contains($0.id) }
                    authorMediaItems.append(contentsOf: newItems)
                    authorItemsPage = nextPage
                    // 服务端 hasMore + 本页确实有新增；重复页/空增量时停
                    hasMoreAuthorItems = page.hasMore && !newItems.isEmpty
                    isLoadingAuthorItems = false
                }
            } catch {
                AppLogger.error(.media, "加载更多作者壁纸失败",
                    metadata: ["steamID": steamID, "page": nextPage, "error": error.localizedDescription])
                await MainActor.run {
                    isLoadingAuthorItems = false
                }
            }
        }
    }

    /// 从作者壁纸面板切换到新的壁纸详情（不关闭面板，原地替换数据，不做 NavigationStack 跳转）
    private func navigateToAuthorMedia(_ item: MediaItem) {
        // 作者列表所有项目同属一个作者，按字段补齐作者信息，避免只因 authorName 已存在就漏掉头像。
        let patchedItem = mediaItemByMergingAuthorMetadata(item, fallback: resolvedItem)
        guard patchedItem.id != resolvedItem.id else { return }

        // 始终原地替换 resolvedItem，不走 onNavigateToItem push 路径
        // 这样作者面板保持打开，详情页数据无缝切换
        isAuthorPanelFade = true
        isNavigating = true
        // 强制详情背景按新项重建，避免 Kingfisher/AVPlayer 残留上一张 GIF/视频
        isMediaLoaded = false
        mediaBackgroundEpoch &+= 1

        if let index = navigationItems.firstIndex(where: { $0.id == patchedItem.id }) {
            navigateToIndex(index)
        } else {
            reloadMedia(patchedItem)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            self.isNavigating = false
            self.isAuthorPanelFade = false
        }
    }

    private func clearWorkshopUpdateFlow(for itemID: String) {
        guard workshopUpdateItemID == itemID else { return }
        workshopUpdateItemID = nil
    }
}

// MARK: - 详情页加载动画
// MARK: - 详情封面：同一份响应决定静图或 GIF，不另发 Range 请求
private enum DetailCoverLoader {
    struct Request: Equatable { let urls: [URL]; let size: CGSize; let variant: TimeBakeVariant? }

    static func orderedSources(_ candidates: [URL?]) -> [URL] {
        var seen = Set<URL>()
        let urls = candidates.compactMap { $0 }.filter { seen.insert($0).inserted }
        return urls.filter(\.isFileURL) + urls.filter { !$0.isFileURL }
    }

    struct Processor: ImageProcessor {
        let size: CGSize
        var identifier: String { "WaifuX.DetailCover.v1.\(size)" }

        func process(item: ImageProcessItem, options: KingfisherParsedOptionsInfo) -> NSImage? {
            let data: Data?
            switch item {
            case .data(let bytes): data = bytes
            case .image(let image): data = image.kf.gifRepresentation()
            }
            if let data, data.count <= AnimatedImageProbeCache.defaultMaxAnimatedGIFBytes,
               data.starts(with: Data("GIF".utf8)),
               let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 1,
               let image = DefaultImageProcessor.default.process(item: .data(data), options: options), image.kf.frameSource != nil {
                return image
            }
            return DownsamplingImageProcessor(size: size).process(item: item, options: options)
        }
    }

    static func load(_ urls: [URL], size: CGSize, refresh: Bool,
                     manager: KingfisherManager = .shared) async -> NSImage? {
        // 本地优先、第一个可用就停：已有抽帧的项显示抽帧静图（详情背景语义），
        // 没抽帧才轮到本地 preview.gif；远程 GIF 只作本地全缺时的兜底。
        // 候选顺序由 orderedSources 保证（本地在前），这里不再跨候选扫动图。
        for url in urls {
            guard !Task.isCancelled else { return nil }
            var options: KingfisherOptionsInfo = [.processor(Processor(size: size)), .scaleFactor(1)]
            if url.isFileURL {
                // 不用同路径旧缓存冒充仍存在的文件。缓存 key 随文件版本更新。
                guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                      info.isRegularFile == true, let count = info.fileSize, count > 0 else { continue }
                if refresh { options.append(.forceRefresh) }
                let key = "\(url.cacheKey)|\(count)|\(info.contentModificationDate?.timeIntervalSince1970 ?? 0)"
                if let result = try? await manager.retrieveImage(with: url.convertToSource(overrideCacheKey: key), options: options) {
                    return result.image
                }
            } else if let result = try? await manager.retrieveImage(with: url.convertToSource(), options: options) {
                return result.image
            }
        }
        return nil
    }
}

private struct DetailCoverView: View {
    let image: NSImage
    let playAnimation: Bool
    var viewportSize: CGSize = .zero

    var body: some View {
        if playAnimation, image.kf.frameSource != nil {
            DetailAnimatedCover(image: image, viewportSize: viewportSize)
        } else {
            Image(nsImage: image).resizable().scaledToFill()
        }
    }
}

/// 详情 GIF 播放：与列表 hover 同一套「后台解帧 + 定时器逐帧画进普通 NSImageView」。
/// 不用 Kingfisher AnimatedImageView —— 它在 macOS SwiftUI 宿主里逐帧驱动不可靠，
/// 且 updateLayer 强制 resizeAspect（letterbox），正是列表当初弃用它的原因
/// （见 ExploreGridItem「Hover GIF 覆盖播放」注释）。
private struct DetailAnimatedCover: NSViewRepresentable {
    let image: NSImage
    var viewportSize: CGSize = .zero

    func makeNSView(context: Context) -> DetailGIFPlayerView {
        let view = DetailGIFPlayerView()
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }
    func updateNSView(_ view: DetailGIFPlayerView, context: Context) {
        view.play(image: image, viewportSize: viewportSize)
    }
    static func dismantleNSView(_ view: DetailGIFPlayerView, coordinator: ()) {
        view.stop()
    }
}

@MainActor
private final class DetailGIFPlayerView: NSView {
    private let imageView: NSImageView = {
        let v = NSImageView()
        v.imageScaling = .scaleAxesIndependently
        v.wantsLayer = true
        v.layer?.contentsGravity = .resizeAspectFill
        v.layer?.masksToBounds = true
        return v
    }()
    private var frames: [(image: NSImage, duration: TimeInterval)] = []
    private var frameIndex = 0
    private var timer: Timer?
    private var decodeTask: Task<Void, Never>?
    private var loadedImage: NSImage?
    private var maxPixel: Int = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        addSubview(imageView)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        imageView.frame = bounds
    }

    func play(image: NSImage, viewportSize: CGSize) {
        let scale = min(max(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2, 1), 2)
        let edge = max(viewportSize.width, viewportSize.height, bounds.width, bounds.height)
        let targetPixel = max(64, Int(edge * scale))
        // 同一张图、同一分辨率预算：不重复解码。
        if loadedImage === image, maxPixel == targetPixel, !frames.isEmpty { return }
        stop()
        loadedImage = image
        maxPixel = targetPixel
        guard let data = image.kf.gifRepresentation(), !data.isEmpty else {
            imageView.image = image
            return
        }
        imageView.image = image
        let pixel = targetPixel
        decodeTask = Task { [weak self] in
            let prepared = await Self.prepareFrames(data: data, maxPixelSize: pixel)
            guard !Task.isCancelled, let self else { return }
            self.install(prepared)
        }
    }

    func stop() {
        decodeTask?.cancel()
        decodeTask = nil
        timer?.invalidate()
        timer = nil
        frames = []
        frameIndex = 0
    }

    private func install(_ prepared: [(image: CGImage, duration: TimeInterval)]) {
        guard !prepared.isEmpty else { return }
        frames = prepared.map { (image: NSImage(cgImage: $0.image, size: .zero), duration: $0.duration) }
        frameIndex = frames.count / 2 // 中间帧起播，避开黑色开场帧
        imageView.image = frames[frameIndex].image
        advance()
    }

    private func advance() {
        guard !frames.isEmpty else { return }
        let dur = max(frames[frameIndex].duration, 0.05)
        timer = Timer.scheduledTimer(withTimeInterval: dur, repeats: false) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                guard !self.frames.isEmpty else { return }
                self.frameIndex = (self.frameIndex + 1) % self.frames.count
                self.imageView.image = self.frames[self.frameIndex].image
                self.advance()
            }
        }
    }

    private nonisolated static func prepareFrames(data: Data, maxPixelSize: Int) async -> [(image: CGImage, duration: TimeInterval)] {
        await Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled,
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else { return [] }
            let count = CGImageSourceGetCount(source)
            guard count > 1 else { return [] }
            let maxFrames = 60
            let step = max(1, (count + maxFrames - 1) / maxFrames)
            let options: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize),
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            var result: [(image: CGImage, duration: TimeInterval)] = []
            result.reserveCapacity(min(count, maxFrames))
            var index = 0
            while index < count, result.count < maxFrames {
                guard !Task.isCancelled else { return [] }
                let end = min(count, index + step)
                let duration = (index..<end).reduce(0.0) { $0 + frameDuration(at: $1, source: source) }
                if let cg = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) {
                    result.append((image: cg, duration: max(duration, 0.05)))
                }
                index = end
            }
            return result
        }.value
    }

    private nonisolated static func frameDuration(at index: Int, source: CGImageSource) -> TimeInterval {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] else { return 0.1 }
        if let d = gif[kCGImagePropertyGIFDelayTime] as? NSNumber, d.doubleValue > 0 { return d.doubleValue }
        if let d = gif[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber, d.doubleValue > 0 { return d.doubleValue }
        return 0.1
    }
}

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
                    RepeatForeverAnimationTracker.shared.enter("MDS-Spinner")
                    withAnimation(.linear(duration: 1).repeatForever(autoreverses: false)) {
                        rotationAngle = 360
                    }
                }
                .onDisappear {
                    RepeatForeverAnimationTracker.shared.exit("MDS-Spinner")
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

// MARK: - 来源加载占位动画
private struct SourceLoadingPlaceholder: View {
    @State private var rotationAngle: Double = 0

    var body: some View {
        VStack(spacing: 12) {
            // 模拟 3 个来源行的骨架
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 10) {
                    // label 骨架
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.white.opacity(0.08))
                        .frame(width: 36, height: 12)

                    // 分辨率 + 文件大小骨架
                    VStack(alignment: .leading, spacing: 4) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.white.opacity(0.08))
                            .frame(width: 64, height: 10)

                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.white.opacity(0.05))
                            .frame(width: 44, height: 8)
                    }

                    Spacer(minLength: 0)

                    // 图标骨架
                    Circle()
                        .fill(Color.white.opacity(0.06))
                        .frame(width: 14, height: 14)
                }
                .padding(.horizontal, 12)
                .frame(height: 46)
                .detailGlassRoundedRectChrome(cornerRadius: 14, level: .prominent)
                .overlay(alignment: .center) {
                    // 微妙的脉冲动画暗示正在加载
                    RoundedRectangle(cornerRadius: 14)
                        .fill(
                            RadialGradient(
                                colors: [.white.opacity(0.03), .clear],
                                center: .center,
                                startRadius: 10,
                                endRadius: 40
                            )
                        )
                        .pulseAnimation()
                }
            }
        }
    }
}

// MARK: - 壁纸预览 Sheet（视频/图片通用）
struct WallpaperPreviewSheet: View {
    let url: URL
    let isWeb: Bool
    var posterURL: URL? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var isWebLoaded = false
    @StateObject private var previewPlayer = PreviewPlayer()
    /// 预览弹窗独立静音状态，与详情页互不干扰
    @State private var isPreviewMuted = true
    private var isVideo: Bool {
        ["mp4", "mov", "webm"].contains(url.pathExtension.lowercased())
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if isWeb {
                if let posterURL = posterURL {
                    KFImage(posterURL)
                        .cacheMemoryOnly(false)
                        .cancelOnDisappear(true)
                        .fade(duration: 0.3)
                        .placeholder { _ in Color.black }
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                        .opacity(isWebLoaded ? 0 : 1)
                }
                WebWallpaperPreviewView(url: url, onLoaded: { isWebLoaded = true })
                    .ignoresSafeArea()
            } else if isVideo {
                // AVPlayerLayer + 自绘控制条。不走 AVPlayerView(.floating)：其浮动控件
                // 在 macOS 27 上存在 KVO↔布局重入递归（AVFloatingPlaybackControlsViewController
                // 增删辅助按钮 → intrinsicContentSize 变更 → layoutSubtreeIfNeeded →
                // frame KVO → _updateControlsState），会把 8MB 主线程栈打爆（SIGSEGV）。
                PreviewVideoLayerView(player: previewPlayer.player)
                    .ignoresSafeArea()
                    .overlay(alignment: .bottom) {
                        PreviewPlayerControls(player: previewPlayer, isMuted: $isPreviewMuted)
                            .padding(.horizontal, 24)
                            .padding(.bottom, 16)
                    }
                    .overlay {
                        // 替代 AVPlayerView 原生缓冲指示器
                        if previewPlayer.isBuffering {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                .scaleEffect(1.3)
                        }
                    }
                    .onAppear {
                        previewPlayer.load(url: url, isMuted: isPreviewMuted)
                    }
                    .onDisappear {
                        previewPlayer.cleanup()
                    }
            } else {
                KFImage(url)
                    .cacheMemoryOnly(false)
                    .cancelOnDisappear(true)
                    .fade(duration: 0.3)
                    .placeholder { _ in Color.black }
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
            }

            // 网页加载进度指示（视频使用 AVPlayerView 原生缓冲指示器）
            if isWeb && !isWebLoaded {
                VStack(spacing: 12) {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                        .scaleEffect(1.3)
                    Text(isWeb ? t("ruleMarket.loading") : t("player.loadingVideo"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.6))
            }

            // 关闭按钮
            VStack {
                HStack {
                    Spacer()
                    Button {
                        // NSHostingView 装载在独立 NSWindow 时 dismiss() 不生效，
                        // 必须显式走 PreviewWindowManager.closePreview()，
                        // 否则视图不会被释放，AVPlayer 会继续播放音频
                        PreviewWindowManager.shared.closePreview()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Color.black.opacity(0.45)))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 20)
                    .padding(.trailing, 20)
                }
                Spacer()
            }
        }
    }
}

// MARK: - 预览播放器（可拖拽进度条）

@MainActor
final class PreviewPlayer: ObservableObject, @unchecked Sendable {
    let player = AVPlayer()
    @Published var currentTime: TimeInterval = 0
    @Published var totalDuration: TimeInterval = 0
    @Published var isPlaying: Bool = true
    @Published var isBuffering: Bool = false
    nonisolated(unsafe) private var timeObserver: Any?

    func load(url: URL, isMuted: Bool) {
        removeTimeObserver()
        isPlaying = true
        isBuffering = true
        loadGeneration += 1
        let generation = loadGeneration
        // 可播性兜底：AVFoundation 打不开的本地视频（如 elst 计数损坏的 Workshop
        // 内容）先转封装修复（与桌面/详情背景链路共享缓存），否则预览窗口黑屏。
        let loadedURL = url
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let playable = try await VideoRepairService.playableVideoURL(for: loadedURL)
                guard generation == self.loadGeneration else { return }
                self.attachVideo(playable, isMuted: isMuted)
            } catch is CancellationError {
                // 窗口已关闭
            } catch {
                guard generation == self.loadGeneration else { return }
                self.isBuffering = false
                print("[PreviewPlayer] repair failed: \(loadedURL.lastPathComponent) \(error)")
            }
        }
    }

    private var loadGeneration = 0

    private func attachVideo(_ url: URL, isMuted: Bool) {
        removeTimeObserver()

        player.isMuted = isMuted
        let item = AVPlayerItem(url: url)
        // 优化高码率/B帧视频的缓冲和 seek 性能
        item.preferredForwardBufferDuration = 3.0
        item.seekingWaitsForVideoCompositionRendering = false
        player.automaticallyWaitsToMinimizeStalling = true
        player.replaceCurrentItem(with: item)
        player.play()
        isPlaying = true
        isBuffering = true

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isBuffering = self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                let duration = self.player.currentItem?.duration.seconds ?? 0
                guard duration.isFinite, duration > 0 else { return }
                self.currentTime = time.seconds
                self.totalDuration = duration
                if time.seconds >= duration - 0.05, self.isPlaying {
                    self.isPlaying = false
                }
            }
        }
    }

    func seek(to time: TimeInterval) {
        // 使用默认容差（snap 到最近关键帧），避免 B 帧视频逐帧解码卡顿
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600))
    }

    func togglePlayPause() {
        if isPlaying {
            player.pause()
        } else {
            // 播完后再按播放：从头重播
            if totalDuration > 0, currentTime >= totalDuration - 0.1 {
                currentTime = 0
                player.seek(to: .zero)
            }
            player.play()
        }
        isPlaying.toggle()
    }

    func cleanup() {
        removeTimeObserver()
        player.pause()
        player.replaceCurrentItem(with: nil)
        isBuffering = false
    }

    private func removeTimeObserver() {
        if let observer = timeObserver {
            player.removeTimeObserver(observer)
            timeObserver = nil
        }
    }

    deinit {
        if let observer = timeObserver {
            DispatchQueue.main.async { [player] in
                player.removeTimeObserver(observer)
            }
        }
    }
}

// MARK: - 预览视频渲染层（AVPlayerLayer，避免 AVPlayerView 内部精确 seek）

struct PreviewVideoLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.frame = view.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(layer)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let layer = nsView.layer?.sublayers?.first as? AVPlayerLayer {
            layer.frame = nsView.bounds
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        nsView.layer?.sublayers?.forEach { layer in
            if let pl = layer as? AVPlayerLayer { pl.player = nil }
            layer.removeFromSuperlayer()
        }
    }
}

// MARK: - 预览播放控制条

struct PreviewPlayerControls: View {
    @ObservedObject var player: PreviewPlayer
    @Binding var isMuted: Bool
    @State private var isDragging = false
    @State private var dragValue: TimeInterval = 0

    var body: some View {
        HStack(spacing: 14) {
            // 播放/暂停
            Button { player.togglePlayPause() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)

            // 当前时间
            Text(formatTime(isDragging ? dragValue : player.currentTime))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))

            // 进度条 — 关键：拖拽中暂停播放，松手后用默认容差 seek
            Slider(
                value: Binding(
                    get: { isDragging ? dragValue : player.currentTime },
                    set: { dragValue = $0 }
                ),
                in: 0...max(player.totalDuration, 0.1)
            ) { editing in
                isDragging = editing
                if editing {
                    player.player.pause()
                } else {
                    player.seek(to: dragValue)
                    if player.isPlaying { player.player.play() }
                }
            }
            .tint(.white)
            .frame(height: 16)

            // 总时长
            Text(formatTime(player.totalDuration))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))

            // 静音切换
            Button {
                isMuted.toggle()
                player.player.isMuted = isMuted
            } label: {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .help(isMuted ? t("statusbar.unmuteWallpaper") : t("静音"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(.black.opacity(0.55)))
    }

    private func formatTime(_ t: TimeInterval) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let m = Int(t) / 60
        let s = Int(t) % 60
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - Web 壁纸预览 WebView
struct WebWallpaperPreviewView: NSViewRepresentable {
    let url: URL
    var onLoaded: (() -> Void)?

    /// 壁纸内容目录（用于读取 project.json）
    private var contentDir: URL {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if url.pathExtension.lowercased() == "html" || url.pathExtension.lowercased() == "htm" {
            return url.deletingLastPathComponent()
        }
        if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            return url
        }
        return url.deletingLastPathComponent()
    }

    /// WE Web API 垫片：避免壁纸脚本因 `undefined is not a function` 整页中断
    private static let wallpaperEngineWebAPIShim = WKUserScript(
        source: """
        (function() {
          try {
            window.wallpaperMediaIntegration = {
              playback: { PLAYING: 1, PAUSED: 2, STOPPED: 0 }
            };
            var __wxAudioCbs = [];
            var __wxAudioBuf = new Float32Array(128);
            var __wxAudioEnabled = false;
            window.wallpaperRegisterAudioListener = function(cb) {
              if (typeof cb === 'function') __wxAudioCbs.push(cb);
            };
            window.__wxUpdateAudioBuf = function(arr) {
              if (arr && arr.length) {
                __wxAudioEnabled = true;
                for (var i = 0; i < __wxAudioBuf.length && i < arr.length; i++) {
                  __wxAudioBuf[i] = arr[i];
                }
                for (var j = 0; j < __wxAudioCbs.length; j++) {
                  try { __wxAudioCbs[j](__wxAudioBuf); } catch (e) {}
                }
              }
            };
            setInterval(function() {
              if (!__wxAudioEnabled) {
                for (var i = 0; i < __wxAudioBuf.length; i++) __wxAudioBuf[i] = 0;
              }
              for (var j = 0; j < __wxAudioCbs.length; j++) {
                try { __wxAudioCbs[j](__wxAudioBuf); } catch (e) {}
              }
            }, 33);
            var __wxMedia = { status: [], properties: [], thumbnail: [], playback: [], timeline: [], lyrics: [], lyricsLine: [] };
            var __wxMediaState = { enabled: false, title: "", artist: "", albumTitle: "", state: 0, position: 0, duration: 0, rate: 1, thumbnail: "", lyrics: null, lyricsLine: null };
            function __wxFire(list, payload) {
              for (var i = 0; i < list.length; i++) { try { list[i](payload); } catch (e) {} }
            }
            window.wallpaperRegisterMediaStatusListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.status.push(cb);
              try { cb({ enabled: !!__wxMediaState.enabled }); } catch (e) {}
            };
            window.wallpaperRegisterMediaPropertiesListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.properties.push(cb);
              try {
                cb({ title: __wxMediaState.title||"", artist: __wxMediaState.artist||"", albumTitle: __wxMediaState.albumTitle||"", subTitle: __wxMediaState.artist||"" });
              } catch (e) {}
            };
            window.wallpaperRegisterMediaThumbnailListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.thumbnail.push(cb);
              try { cb({ thumbnail: __wxMediaState.thumbnail||"" }); } catch (e) {}
            };
            window.wallpaperRegisterMediaPlaybackListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.playback.push(cb);
              try { cb({ state: __wxMediaState.state|0 }); } catch (e) {}
            };
            window.wallpaperRegisterMediaTimelineListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.timeline.push(cb);
              try { cb({ position: __wxMediaState.position||0, duration: __wxMediaState.duration||0 }); } catch (e) {}
            };
            window.wallpaperRegisterMediaLyricsListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.lyrics.push(cb);
              try { if (__wxMediaState.lyrics) cb(__wxMediaState.lyrics); } catch (e) {}
            };
            window.wallpaperRegisterMediaLyricsLineListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.lyricsLine.push(cb);
              try { if (__wxMediaState.lyricsLine) cb(__wxMediaState.lyricsLine); } catch (e) {}
            };
            window.__wxParseB64JSON = function(b64) {
              if (!b64) return null;
              try {
                var bin = atob(b64);
                var bytes = new Uint8Array(bin.length);
                for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i) & 0xff;
                var text = (typeof TextDecoder !== 'undefined')
                  ? new TextDecoder('utf-8').decode(bytes)
                  : decodeURIComponent(escape(bin));
                return JSON.parse(text);
              } catch (e) {
                try { return JSON.parse(atob(b64)); } catch (e2) { return null; }
              }
            };
            window.__wxPushMediaUpdate = function(obj) {
              if (!obj || typeof obj !== 'object') return;
              if (typeof obj.enabled === 'boolean') __wxMediaState.enabled = obj.enabled;
              if (typeof obj.title === 'string') __wxMediaState.title = obj.title;
              if (typeof obj.artist === 'string') __wxMediaState.artist = obj.artist;
              if (typeof obj.albumTitle === 'string') __wxMediaState.albumTitle = obj.albumTitle;
              if (typeof obj.state === 'number') __wxMediaState.state = obj.state;
              if (typeof obj.position === 'number') __wxMediaState.position = obj.position;
              if (typeof obj.duration === 'number') __wxMediaState.duration = obj.duration;
              if (typeof obj.rate === 'number') __wxMediaState.rate = obj.rate;
              __wxFire(__wxMedia.status, { enabled: !!__wxMediaState.enabled });
              __wxFire(__wxMedia.properties, { title: __wxMediaState.title||"", artist: __wxMediaState.artist||"", albumTitle: __wxMediaState.albumTitle||"", subTitle: __wxMediaState.artist||"" });
              __wxFire(__wxMedia.playback, { state: __wxMediaState.state|0 });
              __wxFire(__wxMedia.timeline, { position: __wxMediaState.position||0, duration: __wxMediaState.duration||0 });
            };
            window.__wxPushMediaThumbnail = function(obj) {
              if (!obj || typeof obj !== 'object') return;
              __wxMediaState.thumbnail = (typeof obj.thumbnail === 'string') ? obj.thumbnail : "";
              __wxFire(__wxMedia.thumbnail, { thumbnail: __wxMediaState.thumbnail });
            };
            window.__wxPushMediaLyrics = function(obj) {
              if (!obj || typeof obj !== 'object') return;
              __wxMediaState.lyrics = obj;
              __wxFire(__wxMedia.lyrics, obj);
            };
            window.__wxPushMediaLyricsLine = function(obj) {
              if (!obj || typeof obj !== 'object') return;
              __wxMediaState.lyricsLine = obj;
              __wxFire(__wxMedia.lyricsLine, obj);
            };
          } catch (e) {}
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    /// `file://` 本地文件兼容：修复 Spine 纹理 crossOrigin 及 atlas/XHR/fetch 读本地文件失败
    private static let localFileCompatScript = WKUserScript(
        source: """
        (function() {
          try {
            if (location.protocol !== "file:") return;

            function resolveURL(input) {
              if (typeof input === "string") return input;
              if (!input) return "";
              if (typeof input.href === "string" && input.href) return input.href;
              if (typeof input.url === "string" && input.url) return input.url;
              try { return String(input); } catch (e) { return ""; }
            }

            function isLocalNonHTTPURL(url) {
              if (!url) return false;
              var lower = String(url).toLowerCase();
              if (lower.indexOf("http:") === 0 || lower.indexOf("https:") === 0) return false;
              if (lower.indexOf("data:") === 0 || lower.indexOf("blob:") === 0) return false;
              return true;
            }

            function wxLocalFileResponseIsEmpty(xhr) {
              try {
                var rt = xhr.responseType;
                if (rt === "arraybuffer") {
                  return !xhr.response || xhr.response.byteLength === 0;
                }
                if (rt === "blob") {
                  return !xhr.response || xhr.response.size === 0;
                }
                if (rt === "json") {
                  return xhr.response == null;
                }
                if (rt === "" || rt === "text") {
                  var text = xhr.responseText;
                  return !text || text.length === 0;
                }
                return false;
              } catch (e) {
                return false;
              }
            }

            var proto = HTMLImageElement.prototype;
            var srcDesc = Object.getOwnPropertyDescriptor(proto, "src");
            if (srcDesc && srcDesc.set) {
              Object.defineProperty(proto, "src", {
                set: function(value) {
                  try {
                    if (isLocalNonHTTPURL(String(value || ""))) {
                      this.removeAttribute("crossorigin");
                    }
                  } catch (e) {}
                  srcDesc.set.call(this, value);
                },
                get: srcDesc.get,
                configurable: true
              });
            }

            // WebKit 成功读取 file:// XHR 时常返回 status=0。Spine 3.6
            // 预览脚本会直接判断 status !== 200，导致存在的 atlas 被误报为失败；
            // 空响应保持 404，避免把缺失文件伪装成成功。
            var xhrProto = window.XMLHttpRequest && window.XMLHttpRequest.prototype;
            if (xhrProto) {
              var originalOpen = xhrProto.open;
              if (typeof originalOpen === "function") {
                xhrProto.open = function(method, url) {
                  try {
                    this.__wxLocalFileRequest = isLocalNonHTTPURL(resolveURL(url));
                  } catch (e) {}
                  return originalOpen.apply(this, arguments);
                };
              }
              var statusDesc = Object.getOwnPropertyDescriptor(xhrProto, "status");
              if (statusDesc && statusDesc.get) {
                Object.defineProperty(xhrProto, "status", {
                  get: function() {
                    var status = statusDesc.get.call(this);
                    try {
                      if (status === 0
                        && this.__wxLocalFileRequest
                        && this.readyState === XMLHttpRequest.DONE) {
                        return wxLocalFileResponseIsEmpty(this) ? 404 : 200;
                      }
                    } catch (e) {}
                    return status;
                  },
                  configurable: true
                });
              }
            }

            var origFetch = window.fetch;
            if (typeof origFetch === "function") {
              window.fetch = function(input, init) {
                var url = resolveURL(input);
                if (isLocalNonHTTPURL(url)) {
                  return new Promise(function(resolve, reject) {
                    try {
                      var xhr = new XMLHttpRequest();
                      xhr.open("GET", String(url), true);
                      xhr.responseType = "arraybuffer";
                      xhr.onload = function() {
                        var loadedBody = xhr.response;
                        var loadedBodyEmpty = !loadedBody || loadedBody.byteLength === 0;
                        if ((xhr.status === 200 || xhr.status === 0) && !loadedBodyEmpty) {
                          var headers = new Headers();
                          try {
                            var contentType = xhr.getResponseHeader("Content-Type");
                            if (contentType) headers.set("Content-Type", contentType);
                            var contentLength = xhr.getResponseHeader("Content-Length");
                            if (contentLength) headers.set("Content-Length", contentLength);
                          } catch (e) {}
                          var body = xhr.response || new ArrayBuffer(0);
                          if (!headers.has("Content-Type")) {
                            headers.set("Content-Type", "application/octet-stream");
                          }
                          if (!headers.has("Content-Length") && body && typeof body.byteLength === "number") {
                            headers.set("Content-Length", String(body.byteLength));
                          }
                          resolve(new Response(body, {
                            status: 200,
                            statusText: "OK",
                            headers: headers
                          }));
                        } else {
                          reject(new Error("HTTP " + xhr.status));
                        }
                      };
                      xhr.onerror = function() { reject(new Error("network error")); };
                      xhr.onabort = function() { reject(new Error("aborted")); };
                      xhr.send();
                    } catch (e) {
                      reject(e);
                    }
                  });
                }
                return origFetch.call(this, input, init);
              };
            }
          } catch (e) {}
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    private static let spineLifecycleCompatScript = WKUserScript(
        source: """
        (function() {
          var patched = new WeakSet();
          function patchRuntime(runtime) {
            if (!runtime || !runtime.SpinePlayer || !runtime.LoadingScreen) return;
            var proto = runtime.LoadingScreen.prototype;
            if (!proto || patched.has(proto) || typeof proto.dispose !== 'function') return;
            var source = Function.prototype.toString.call(proto.dispose).replace(/\\s+/g, '');
            if (source !== 'dispose(){this.logo.dispose();this.spinner.dispose();}'
              && source !== 'function(){this.logo.dispose();this.spinner.dispose();}') return;
            proto.dispose = function() {
              if (this.logo) this.logo.dispose();
              if (this.spinner) this.spinner.dispose();
            };
            patched.add(proto);
          }
          function install() {
            patchRuntime(window.spine);
            patchRuntime(window.spine40);
            patchRuntime(window.spine41);
          }
          window.__wxInstallSpineLifecycleCompat = install;
          document.addEventListener('load', function(event) {
            if (event.target && event.target.tagName === 'SCRIPT') install();
          }, true);
          document.addEventListener('DOMContentLoaded', install, { once: true });
          install();
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    /// 读取 `project.json` 的 `general.properties` 并返回 UTF-8 JSON 的 base64 编码。
    private static func readProjectUserPropertiesBase64(in contentDir: URL) -> String? {
        let projectURL = contentDir.appendingPathComponent("project.json")
        guard let data = try? Data(contentsOf: projectURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let general = json["general"] as? [String: Any],
              let props = general["properties"] as? [String: Any],
              !props.isEmpty,
              let propsData = try? JSONSerialization.data(withJSONObject: props, options: []) else {
            return nil
        }
        return propsData.base64EncodedString()
    }

    /// 与桌面端 `wallpaperengine-cli` 对齐：在页面脚本赋值 `window.wallpaperPropertyListener` 时
    /// 同步推入默认属性，确保 init 期就读取属性的壁纸正确初始化；didFinish 仍保留作兜底。
    private static func makePropertyListenerShimUserScript(propertiesBase64 encoded: String) -> WKUserScript {
        let source = """
        (function(){
          try {
            var __b64 = "\(encoded)";
            Object.defineProperty(window, 'wallpaperPropertyListener', {
              configurable: true,
              enumerable: true,
              get: function() { return window.__wxPendingListener || null; },
              set: function(v) {
                window.__wxPendingListener = v;
                try {
                  var props = (typeof window.__wxParseB64JSON === 'function')
                    ? window.__wxParseB64JSON(__b64)
                    : JSON.parse(atob(__b64));
                  if (typeof window.__wxInstallSpineLifecycleCompat === 'function') {
                    window.__wxInstallSpineLifecycleCompat();
                  }
                  if (props && v && typeof v.applyUserProperties === 'function') {
                    v.applyUserProperties(props);
                  }
                } catch(e) {}
              }
            });
          } catch(e) {}
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .nonPersistent()

        // 注入 WE API Shim、本地文件兼容脚本及初始用户属性监听器垫片
        let ucc = WKUserContentController()
        ucc.addUserScript(Self.wallpaperEngineWebAPIShim)
        ucc.addUserScript(Self.localFileCompatScript)
        ucc.addUserScript(Self.spineLifecycleCompatScript)
        if let encodedProps = Self.readProjectUserPropertiesBase64(in: contentDir) {
            ucc.addUserScript(Self.makePropertyListenerShimUserScript(propertiesBase64: encodedProps))
        }
        config.userContentController = ucc

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")

        // 找到 Web 壁纸入口文件
        if let entryURL = resolveWebEntryURL(from: url) {
            if #available(macOS 11.0, *) {
                // 允许访问工程目录及 Steam Workshop 同级依赖资源。
                // 某些 Web 壁纸的 HTML 会通过 ../ 引用外层资源，预览也要与 daemon
                // 的 readAccess 范围保持一致。
                let allowDir = previewReadAccessURL(for: entryURL)
                webView.loadFileURL(entryURL, allowingReadAccessTo: allowDir)
            } else {
                webView.load(URLRequest(url: entryURL))
            }
        } else {
            // 兜底：直接加载 URL
            webView.load(URLRequest(url: url))
        }

        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.stopLoading()
        nsView.navigationDelegate = nil
        nsView.configuration.userContentController.removeAllUserScripts()
        nsView.loadHTMLString("", baseURL: nil)
        // 显式脱离视图树：WKWebView 残留在 superview 时，WebKit 可能保留
        // 离屏 surface 宿主窗口（实测主进程出现过 500×500 停在屏幕左下角的原生窗口），
        // 与壁纸左下角白色闪现同源。移除后宿主窗口随视图销毁回收。
        nsView.removeFromSuperview()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onLoaded: onLoaded, contentDir: contentDir)
    }

    class Coordinator: NSObject, WKNavigationDelegate {
        var onLoaded: (() -> Void)?
        let contentDir: URL

        init(onLoaded: (() -> Void)?, contentDir: URL) {
            self.onLoaded = onLoaded
            self.contentDir = contentDir
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            print("[WebWallpaperPreviewView] Loaded: \(webView.url?.absoluteString ?? "unknown")")
            runWebWallpaperBootstrap(webView: webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            print("[WebWallpaperPreviewView] Failed: \(error.localizedDescription)")
            onLoaded?()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            print("[WebWallpaperPreviewView] Provisional failed: \(error.localizedDescription)")
            onLoaded?()
        }

        /// 对齐桌面端 `wallpaperengine-cli`：注入 project 属性，不覆写页面自身的背景与 CSS 布局
        private func runWebWallpaperBootstrap(webView: WKWebView) {
            let encodedProps = WebWallpaperPreviewView.readProjectUserPropertiesBase64(in: contentDir)
            var propsBlock = ""
            if let b64 = encodedProps {
                propsBlock = """
                try {
                  var props = (typeof window.__wxParseB64JSON === 'function')
                    ? window.__wxParseB64JSON("\(b64)")
                    : JSON.parse(atob("\(b64)"));
                  if (props && window.wallpaperPropertyListener && typeof window.wallpaperPropertyListener.applyUserProperties === 'function') {
                    window.wallpaperPropertyListener.applyUserProperties(props);
                  }
                } catch(e) {}
                """
            }
            let generalPropsBlock = """
            try {
              if (window.wallpaperPropertyListener && typeof window.wallpaperPropertyListener.applyGeneralProperties === 'function') {
                window.wallpaperPropertyListener.applyGeneralProperties({ fps: { value: 30, type: 'slider' } });
              }
            } catch(eGP) {}
            """
            let source = "(function(){\(propsBlock)\(generalPropsBlock) return true;})();"
            webView.evaluateJavaScript(source) { [weak self, weak webView] _, _ in
                self?.onLoaded?()
                // 兼容异步初始化的壁纸，0.5s 后补推一次属性（与桌面端一致）
                guard !propsBlock.isEmpty else { return }
                let reapply = "(function(){\(propsBlock) return true;})();"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak webView] in
                    webView?.evaluateJavaScript(reapply) { _, _ in }
                }
            }
        }
    }

    /// 解析 Web 壁纸入口文件 URL
    private func resolveWebEntryURL(from url: URL) -> URL? {
        let fm = FileManager.default
        var isDir: ObjCBool = false

        // 如果本身就是 HTML 文件
        if url.pathExtension.lowercased() == "html" || url.pathExtension.lowercased() == "htm" {
            return url
        }

        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }

        // 1. 优先检查 index.html
        let indexHTML = url.appendingPathComponent("index.html")
        if fm.fileExists(atPath: indexHTML.path) {
            return indexHTML
        }

        // 2. 检查 project.json 中的 file 字段
        let projectJSON = url.appendingPathComponent("project.json")
        if let data = try? Data(contentsOf: projectJSON),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let file = json["file"] as? String {
            let fileURL = url.appendingPathComponent(file)
            if fm.fileExists(atPath: fileURL.path),
               fileURL.pathExtension.lowercased() == "html" {
                return fileURL
            }
        }

        // 3. 查找目录下的第一个 HTML 文件
        if let contents = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil),
           let firstHTML = contents.first(where: { ["html", "htm"].contains($0.pathExtension.lowercased()) }) {
            return firstHTML
        }

        return nil
    }

    private func previewReadAccessURL(for entryURL: URL) -> URL {
        let standardized = entryURL.standardizedFileURL
        let components = standardized.pathComponents
        guard let workshopIndex = components.firstIndex(of: "431960"),
              workshopIndex + 1 < components.count else {
            return standardized.deletingLastPathComponent()
        }

        let prefix = components.prefix(through: workshopIndex + 1)
        let workshopRootPath = "/" + prefix.dropFirst().joined(separator: "/")
        var isDirectory: ObjCBool = false
        let workshopRoot = URL(fileURLWithPath: workshopRootPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: workshopRoot.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return standardized.deletingLastPathComponent()
        }
        return workshopRoot
    }
}

private struct MediaProcessingToast: View {
    let title: String
    let detail: String?
    let progress: Double

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .monospacedDigit()
                .frame(minWidth: 92, alignment: .leading)

            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.12))
                    .frame(width: 92, height: 5)

                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.78))
                    .frame(width: 92 * min(1, max(0, progress)), height: 5)
            }

            if let detail {
                Text(detail)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .liquidGlassSurface(.prominent, tint: Color.white.opacity(0.06), in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .stroke(Color.white.opacity(0.16), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
    }
}

// MARK: - 脉冲动画修饰器
private struct PulseModifier: ViewModifier {
    @State private var isPulsing = false

    func body(content: Content) -> some View {
        content
            .opacity(isPulsing ? 1 : 0.5)
            .onAppear {
                RepeatForeverAnimationTracker.shared.enter("Pulse")
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                    isPulsing = true
                }
            }
            .onDisappear {
                RepeatForeverAnimationTracker.shared.exit("Pulse")
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    isPulsing = false
                }
            }
    }
}

extension View {
    func pulseAnimation() -> some View {
        modifier(PulseModifier())
    }
}
