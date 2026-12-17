import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

// MARK: - 图标工坊 ViewModel

@MainActor
final class IconStudioViewModel: ObservableObject {
    // 偏好设置键
    static let autoFetchPrefKey = "icon_studio_auto_fetch_v1"
    // v2：默认关闭自动 killall Dock（改走无损缓存刷新，避免拉出最小化窗口）
    static let autoRefreshDockPrefKey = "icon_studio_auto_refresh_dock_v2"
    static let checkUpdatesPrefKey = "icon_studio_check_updates_v1"

    // MARK: - 本地应用与筛选状态
    @Published private(set) var allApps: [LocalAppTarget] = []
    @Published private(set) var dockLayout = DockLayoutSnapshot()
    @Published private(set) var filteredApps: [LocalAppTarget] = []
    @Published private(set) var dockApps: [LocalAppTarget] = []
    @Published var appFilter: IconAppListFilter = .all {
        didSet {
            guard oldValue != appFilter else { return }
            rebuildFilteredApps()
        }
    }
    @Published var searchText: String = "" {
        didSet {
            guard oldValue != searchText else { return }
            rebuildFilteredApps()
        }
    }
    @Published var selectedAppID: String?

    // 多选与批量入口
    @Published var isMultiSelectMode: Bool = false
    @Published var multiSelectedAppIDs: Set<String> = []

    // MARK: - 右侧图标舞台状态
    @Published var sourceTab: IconStudioSourceTab = .macOSIcons
    @Published var styleFilter: IconStyleFilter = .all
    @Published var customQueryText: String = ""
    @Published private(set) var remoteIcons: [MacOSIconCandidate] = []
    @Published private(set) var pickSuggestions: [MacOSIconsPickSuggestion] = []
    @Published private(set) var bundledIconURLs: [URL] = []
    @Published private(set) var favorites: [FavoriteIconRecord] = []
    @Published private(set) var history: [IconHistoryRecord] = []
    @Published private(set) var currentAlias: String?
    @Published private(set) var quotaSnapshot = IconAPIQuotaSnapshot(configuredKeyCount: 0, usedThisMonth: 0, monthlyLimitTotal: 0)

    @Published private(set) var isDiscoveringApps: Bool = false
    @Published private(set) var isLoadingRemote: Bool = false
    @Published var remoteErrorMessage: String?
    @Published private(set) var usedCacheForCurrentRemote: Bool = false

    // MARK: - 本地 Squircle 制标状态
    @Published var creatorSourceImage: NSImage?
    @Published var creatorSettings = SquircleComposerSettings()
    @Published private(set) var creatorPreviewImage: NSImage?

    // MARK: - 更新失效与操作反馈
    @Published private(set) var outdatedRecords: [CachedCustomIconRecord] = []
    @Published private(set) var isApplyingSingle: Bool = false
    @Published private(set) var applyingAssetKey: String?
    @Published var statusBannerMessage: String?
    @Published var statusBannerIsError: Bool = false
    @Published private(set) var isProgressBannerActive: Bool = false
    @Published private(set) var canUndoLastApply: Bool = false
    @Published private(set) var appManagementStatus: AppManagementPermissionStatus = .unknown
    @Published var showAppManagementGuide: Bool = false
    @Published private(set) var statusBannerNeedsAppManagement: Bool = false

    // MARK: - 批量工作台状态
    @Published var isBatchMode: Bool = false
    @Published var batchSourceMode: BatchIconSourceMode = .macOSIcons
    @Published var batchStyleFilter: IconStyleFilter = .liquidGlass
    @Published var batchItems: [BatchIconPlanItem] = []
    @Published private(set) var isMatchingBatch: Bool = false
    @Published private(set) var isApplyingBatch: Bool = false
    @Published private(set) var batchApplyDoneCount: Int = 0
    @Published private(set) var batchApplyTotalCount: Int = 0
    @Published var autoRefreshDockAfterBatch: Bool = false {
        didSet {
            guard hasFinishedInit else { return }
            WaifuXPreferences.shared.set(autoRefreshDockAfterBatch, forKey: Self.autoRefreshDockPrefKey)
        }
    }
    @Published var previewBatchOnDock: Bool = true
    @Published private(set) var appliedAssetKeysByAppID: [String: String] = [:]

    // 图标缩略图刷新标记 & 轻量单层位图缓存
    @Published private(set) var iconRevision = UUID()
    private var appsByID: [String: LocalAppTarget] = [:]
    private var appIconMemoryCache: [String: NSImage] = [:]
    private var pendingIconDecodePaths: Set<String> = []
    private var queuedIconFlushBuffer: [String: NSImage] = [:]
    private var iconFlushTask: Task<Void, Never>?
    private var bundledIconURLsCache: [String: [URL]] = [:]
    private static let fallbackAppIcon: NSImage = {
        let img = NSWorkspace.shared.icon(for: .applicationBundle)
        img.size = NSSize(width: 96, height: 96)
        return img
    }()
    private var remoteFetchTask: Task<Void, Never>?
    private var remoteFetchGeneration: UInt64 = 0
    private var batchMatchTask: Task<Void, Never>?
    private var creatorPreviewTask: Task<Void, Never>?
    private var hasActivatedOnce = false
    private var hasFinishedInit = false
    private var statusDismissTask: Task<Void, Never>?

    private struct UndoSnapshot {
        let app: LocalAppTarget
        let hadCustomIcon: Bool
        let previousImage: NSImage?
        let previousRecord: CachedCustomIconRecord?
    }
    private var lastUndoSnapshot: UndoSnapshot?

    private let discoveryService = IconStudioAppDiscoveryService.shared
    private let apiService = MacOSIconsAPIService.shared
    private let persistenceStore = IconStudioPersistenceStore.shared
    private let aliasStore = IconStudioAliasStore.shared
    private let applierService = IconStudioApplierService.shared

    init() {
        // 严格遵守 #136 懒初始化规范：init 内不执行磁盘/网络扫描
        let defaults = WaifuXPreferences.shared
        autoRefreshDockAfterBatch = defaults.object(forKey: Self.autoRefreshDockPrefKey) as? Bool ?? false
        hasFinishedInit = true
    }

    // MARK: - 计算属性与派生索引

    var selectedApp: LocalAppTarget? {
        guard let selectedAppID else { return nil }
        return appsByID[selectedAppID]
    }

    private func rebuildAppIndexAndDerivedLists() {
        var map: [String: LocalAppTarget] = [:]
        map.reserveCapacity(allApps.count)
        for app in allApps {
            map[app.id] = app
        }
        appsByID = map

        var resolvedDock: [LocalAppTarget] = []
        var seen = Set<String>()
        for path in dockLayout.pinnedPaths + dockLayout.runningOnlyPaths {
            if let app = map[path], seen.insert(app.id).inserted {
                resolvedDock.append(app)
            }
        }
        dockApps = resolvedDock
        rebuildFilteredApps()
    }

    private func rebuildFilteredApps() {
        let base: [LocalAppTarget]
        switch appFilter {
        case .all:
            base = allApps
        case .dock:
            base = allApps.filter { $0.isInDock && !$0.isFolder }
        case .customized:
            base = allApps.filter(\.hasCustomIcon)
        case .folders:
            base = allApps.filter(\.isFolder)
        }

        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            filteredApps = base
            return
        }
        let terms = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        filteredApps = base.filter { app in
            var fields = app.searchNames + [app.id]
            if let alias = aliasStore.effectiveDisplayAlias(for: app) {
                fields.append(alias)
            }
            return terms.allSatisfy { term in
                fields.contains { $0.localizedStandardContains(term) }
            }
        }
    }

    var customizedCount: Int {
        allApps.filter(\.hasCustomIcon).count
    }

    var estimatedBatchAPICalls: (apiCost: Int, cacheHits: Int, selectedCount: Int) {
        let selected = batchItems.filter { $0.isSelected && $0.app.writeCapability != .sipProtected }
        guard batchSourceMode == .macOSIcons else {
            return (0, 0, selected.count)
        }
        var apiCost = 0
        var cacheHits = 0
        for item in selected {
            let queries = aliasStore.resolvedQueries(for: item.app)
            if apiService.cachedSearchResult(queries: queries, style: batchStyleFilter) != nil {
                cacheHits += 1
            } else {
                apiCost += 1
            }
        }
        return (apiCost, cacheHits, selected.count)
    }

    var readyBatchItemsCount: Int {
        batchItems.filter(\.isReadyToApply).count
    }

    var batchRequiresAdminCount: Int {
        batchItems.filter { $0.isReadyToApply && $0.app.writeCapability == .requiresAdmin }.count
    }

    var autoFetchEnabled: Bool {
        WaifuXPreferences.shared.object(forKey: Self.autoFetchPrefKey) as? Bool ?? true
    }

    var autoRefreshDockEnabled: Bool {
        WaifuXPreferences.shared.object(forKey: Self.autoRefreshDockPrefKey) as? Bool ?? false
    }

    var checkUpdatesOnOpenEnabled: Bool {
        WaifuXPreferences.shared.object(forKey: Self.checkUpdatesPrefKey) as? Bool ?? true
    }

    var needsAppManagementBanner: Bool {
        appManagementStatus.needsGuidance || showAppManagementGuide
    }

    // MARK: - 生命周期与激活

    func activateIfNeeded() {
        refreshQuotaSnapshot()
        reloadFavoritesAndHistory()
        refreshAppManagementPermissionStatus(silent: true)
        guard !hasActivatedOnce else {
            refreshOutdatedCheck()
            return
        }
        hasActivatedOnce = true
        refreshLocalApps()
    }

    func refreshAppManagementPermissionStatus(silent: Bool = false) {
        let status = IconStudioApplierService.appManagementPermissionStatus()
        appManagementStatus = status
        if status == .denied {
            if !silent {
                showAppManagementGuide = true
                showBanner(t("iconStudio.permission.appManagementStillMissing"), isError: true, needsAppManagement: true)
            }
        } else {
            // macOS 上 TCCAccessPreflight 对 AppBundles 常在已授权时仍返回 notDetermined (2)，
            // 手动重检或激活回前景时只要未明确 denied 就清除旧引导条，由下次真实写入决定。
            showAppManagementGuide = false
            statusBannerNeedsAppManagement = false
            if !silent {
                showBanner(t("iconStudio.permission.appManagementGranted"), isError: false)
            }
        }
    }

    func requestAppManagementPermission() {
        let current = IconStudioApplierService.appManagementPermissionStatus()
        appManagementStatus = current
        if current == .denied {
            IconStudioApplierService.openAppManagementSystemSettings()
            return
        }
        IconStudioApplierService.requestAppManagementPermission { [weak self] granted in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let updated = IconStudioApplierService.appManagementPermissionStatus()
                self.appManagementStatus = granted ? .authorized : updated
                if granted || updated == .authorized {
                    self.showAppManagementGuide = false
                    self.statusBannerNeedsAppManagement = false
                    self.showBanner(t("iconStudio.permission.appManagementGranted"), isError: false)
                } else {
                    self.showAppManagementGuide = true
                    IconStudioApplierService.openAppManagementSystemSettings()
                }
            }
        }
    }

    func openAppManagementSettings() {
        IconStudioApplierService.openAppManagementSystemSettings()
    }

    func refreshQuotaSnapshot() {
        let keys = IconStudioKeychainStore.shared.loadKeys()
        quotaSnapshot = IconStudioAPIQuotaTracker.shared.snapshot(keys: keys)
    }

    func reloadFavoritesAndHistory() {
        favorites = persistenceStore.allFavorites()
        history = persistenceStore.allHistory()
        var keyMap: [String: String] = [:]
        for record in persistenceStore.allAppliedRecords() {
            if let key = record.assetKey, !key.isEmpty {
                keyMap[record.appPath] = key
            }
        }
        appliedAssetKeysByAppID = keyMap
    }

    func isCurrentAsset(_ assetKey: String, for app: LocalAppTarget) -> Bool {
        guard app.hasCustomIcon else { return false }
        return appliedAssetKeysByAppID[app.id] == assetKey
    }

    func releaseForegroundMemory() {
        appIconMemoryCache.removeAll()
        pendingIconDecodePaths.removeAll()
        queuedIconFlushBuffer.removeAll()
        iconFlushTask?.cancel()
        iconFlushTask = nil
        bundledIconURLsCache.removeAll()
        creatorPreviewImage = nil
    }

    func refreshLocalApps(preferredSelectionPath: String? = nil) {
        guard !isDiscoveringApps else { return }
        isDiscoveringApps = true
        let trackedFolders = persistenceStore.allTrackedFolders()

        Task {
            let discovered = await Task.detached(priority: .userInitiated) {
                let result = IconStudioAppDiscoveryService.shared.discoverTargets(trackedFolders: trackedFolders)
                // 在后台批量光栅化首屏与 Dock 应用图标为单层轻量 CGImage，避免首帧闪烁和滚动主线程 XPC 卡顿。
                var prewarmPaths: [String] = []
                var seen = Set<String>()
                for path in result.dock.pinnedPaths + result.dock.runningOnlyPaths {
                    if seen.insert(path).inserted { prewarmPaths.append(path) }
                }
                for target in result.targets.prefix(36) {
                    if seen.insert(target.id).inserted { prewarmPaths.append(target.id) }
                }
                var cgIcons: [String: CGImage] = [:]
                cgIcons.reserveCapacity(prewarmPaths.count)
                for path in prewarmPaths {
                    if let cg = Self.rasterizedWorkspaceCGImage(forFile: path, pixelSize: 96) {
                        cgIcons[path] = cg
                    }
                }
                return (result, cgIcons)
            }.value

            self.allApps = discovered.0.targets
            self.dockLayout = discovered.0.dock
            self.bundledIconURLsCache.removeAll()
            self.pendingIconDecodePaths.removeAll()
            self.queuedIconFlushBuffer.removeAll()
            self.iconFlushTask?.cancel()
            self.iconFlushTask = nil

            var freshCache: [String: NSImage] = [:]
            freshCache.reserveCapacity(discovered.1.count)
            for (path, cg) in discovered.1 {
                freshCache[path] = NSImage(cgImage: cg, size: NSSize(width: 96, height: 96))
            }
            self.appIconMemoryCache = freshCache
            self.rebuildAppIndexAndDerivedLists()
            self.iconRevision = UUID()
            self.isDiscoveringApps = false

            if let preferred = preferredSelectionPath,
               let target = self.appsByID[preferred] {
                self.selectApp(target)
            } else if let currentID = self.selectedAppID,
                      self.appsByID[currentID] != nil {
                self.loadContextForSelectedApp(allowRemoteFetch: false)
            } else if let firstPreferred = discovered.0.targets.first(where: { $0.writeCapability != .sipProtected && $0.isInDock }) ?? discovered.0.targets.first {
                self.selectApp(firstPreferred)
            }

            self.refreshOutdatedCheck()
        }
    }

    func refreshOutdatedCheck() {
        guard checkUpdatesOnOpenEnabled else {
            outdatedRecords = []
            return
        }
        outdatedRecords = persistenceStore.detectOutdatedCustomIcons()
    }

    // MARK: - 应用图标单层光栅缩略图读取（杜绝主线程同步 XPC / 多图层 .icns 重光栅化）

    func iconImage(for app: LocalAppTarget) -> NSImage {
        if let cached = appIconMemoryCache[app.id] {
            return cached
        }
        scheduleAsyncIconDecode(forPath: app.id)
        return Self.fallbackAppIcon
    }

    /// 供撤销快照等非滚动场景同步获取真实图标
    func syncIconImage(for app: LocalAppTarget) -> NSImage {
        if let cached = appIconMemoryCache[app.id] {
            return cached
        }
        if let cg = Self.rasterizedWorkspaceCGImage(forFile: app.id, pixelSize: 96) {
            let img = NSImage(cgImage: cg, size: NSSize(width: 96, height: 96))
            appIconMemoryCache[app.id] = img
            return img
        }
        let img = NSWorkspace.shared.icon(forFile: app.id)
        img.size = NSSize(width: 96, height: 96)
        appIconMemoryCache[app.id] = img
        return img
    }

    private func scheduleAsyncIconDecode(forPath path: String) {
        guard !pendingIconDecodePaths.contains(path) else { return }
        pendingIconDecodePaths.insert(path)
        Task.detached(priority: .utility) { [weak self] in
            let cg = Self.rasterizedWorkspaceCGImage(forFile: path, pixelSize: 96)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.pendingIconDecodePaths.remove(path)
                guard let cg else { return }
                self.queuedIconFlushBuffer[path] = NSImage(cgImage: cg, size: NSSize(width: 96, height: 96))
                self.scheduleBatchedIconFlush()
            }
        }
    }

    private func scheduleBatchedIconFlush() {
        guard iconFlushTask == nil else { return }
        // 32ms 合并刷新一次，避免快速滚动时每解码一张图就广播一次 objectWillChange。
        iconFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 32_000_000)
            guard let self, !Task.isCancelled else { return }
            self.iconFlushTask = nil
            guard !self.queuedIconFlushBuffer.isEmpty else { return }
            for (path, img) in self.queuedIconFlushBuffer {
                self.appIconMemoryCache[path] = img
            }
            self.queuedIconFlushBuffer.removeAll(keepingCapacity: true)
            self.iconRevision = UUID()
        }
    }

    nonisolated private static func rasterizedWorkspaceCGImage(forFile path: String, pixelSize: Int) -> CGImage? {
        let icon = NSWorkspace.shared.icon(forFile: path)
        var proposed = NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
        if let cg = icon.cgImage(forProposedRect: &proposed, context: nil, hints: nil),
           cg.width <= pixelSize * 2, cg.height <= pixelSize * 2 {
            return cg
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        icon.draw(in: NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    private func invalidateIconCache(for paths: [String]) {
        for path in paths {
            appIconMemoryCache.removeValue(forKey: path)
            bundledIconURLsCache.removeValue(forKey: path)
            let hasCustom = IconStudioAppDiscoveryService.hasCustomIcon(at: path)
            if let idx = allApps.firstIndex(where: { $0.id == path }) {
                allApps[idx].hasCustomIcon = hasCustom
            }
            if let batchIdx = batchItems.firstIndex(where: { $0.app.id == path }) {
                var updatedApp = batchItems[batchIdx].app
                updatedApp.hasCustomIcon = hasCustom
                batchItems[batchIdx] = BatchIconPlanItem(
                    app: updatedApp,
                    isSelected: batchItems[batchIdx].isSelected,
                    candidates: batchItems[batchIdx].candidates,
                    selectedCandidateIndex: batchItems[batchIdx].selectedCandidateIndex,
                    localPackImageURL: batchItems[batchIdx].localPackImageURL,
                    fromCache: batchItems[batchIdx].fromCache,
                    matchState: batchItems[batchIdx].matchState
                )
            }
            if let cg = Self.rasterizedWorkspaceCGImage(forFile: path, pixelSize: 96) {
                appIconMemoryCache[path] = NSImage(cgImage: cg, size: NSSize(width: 96, height: 96))
            }
            IconStudioThumbnailLoader.shared.invalidate(pathPrefix: path)
        }
        rebuildAppIndexAndDerivedLists()
        iconRevision = UUID()
    }

    // MARK: - 选择应用 & 加载候选图标

    func selectApp(_ app: LocalAppTarget) {
        if selectedAppID == app.id { return }
        selectedAppID = app.id
        loadContextForSelectedApp(allowRemoteFetch: autoFetchEnabled)
    }

    func selectApp(byPath path: String) {
        guard let target = appsByID[path] else { return }
        selectApp(target)
    }

    func loadContextForSelectedApp(
        allowRemoteFetch: Bool,
        forceRefresh: Bool = false,
        preserveCustomQuery: Bool = false
    ) {
        remoteFetchGeneration &+= 1
        remoteFetchTask?.cancel()
        remoteFetchTask = nil
        isLoadingRemote = false

        guard let app = selectedApp else {
            bundledIconURLs = []
            remoteIcons = []
            pickSuggestions = []
            currentAlias = nil
            return
        }

        // 文件夹没有 .app 内置图标，切到文件夹时避免停留在已隐藏的「应用内置」页签。
        if app.isFolder && sourceTab == .bundled {
            sourceTab = .macOSIcons
        }

        let previousCustomQuery = customQueryText.trimmingCharacters(in: .whitespacesAndNewlines)
        currentAlias = aliasStore.effectiveDisplayAlias(for: app)
        let defaultQuery = currentAlias ?? app.name
        let effectiveCustomQuery: String?
        if preserveCustomQuery && !previousCustomQuery.isEmpty && previousCustomQuery != defaultQuery {
            effectiveCustomQuery = previousCustomQuery
        } else {
            customQueryText = defaultQuery
            effectiveCustomQuery = nil
        }

        remoteErrorMessage = nil
        usedCacheForCurrentRemote = false

        let targetAppID = app.id
        let targetAppURL = app.url
        let isFolder = app.isFolder
        let queries = effectiveCustomQuery.map { [$0] } ?? aliasStore.resolvedQueries(for: app)
        let style = styleFilter
        let generation = remoteFetchGeneration
        let cachedBundled = bundledIconURLsCache[targetAppID]
        if let cachedBundled {
            bundledIconURLs = cachedBundled
        } else if isFolder {
            bundledIconURLs = []
        }

        // 把 `.app/Contents/Resources` 目录枚举和磁盘 JSON 缓存解码移出主线程，切应用零卡顿。
        let api = apiService
        remoteFetchTask = Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                let bundled: [URL]
                if isFolder {
                    bundled = []
                } else if let cachedBundled {
                    bundled = cachedBundled
                } else {
                    bundled = IconStudioAppDiscoveryService.bundledIconURLs(for: targetAppURL)
                }
                let cachedRemote: [MacOSIconCandidate]? = forceRefresh
                    ? nil
                    : api.cachedSearchResult(queries: queries, style: style)
                return (bundled, cachedRemote)
            }.value

            guard !Task.isCancelled,
                  self.remoteFetchGeneration == generation,
                  self.selectedAppID == targetAppID else { return }

            if !isFolder {
                self.bundledIconURLsCache[targetAppID] = loaded.0
            }
            self.bundledIconURLs = loaded.0

            if let cached = loaded.1 {
                self.remoteIcons = cached
                self.usedCacheForCurrentRemote = true
                return
            }

            self.remoteIcons = []
            guard self.sourceTab == .macOSIcons else { return }
            if allowRemoteFetch || forceRefresh {
                self.fetchRemoteIconsForSelectedApp(customQuery: effectiveCustomQuery, forceRefresh: forceRefresh)
            }
        }
    }

    func fetchRemoteIconsForSelectedApp(customQuery: String? = nil, forceRefresh: Bool = false) {
        remoteFetchGeneration &+= 1
        let generation = remoteFetchGeneration
        remoteFetchTask?.cancel()
        remoteFetchTask = nil
        guard let app = selectedApp else {
            isLoadingRemote = false
            return
        }

        let queries: [String]
        if let customQuery, !customQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            queries = [customQuery.trimmingCharacters(in: .whitespacesAndNewlines)]
        } else {
            queries = aliasStore.resolvedQueries(for: app)
        }

        let style = styleFilter
        let targetAppID = app.id
        remoteErrorMessage = nil
        isLoadingRemote = true

        remoteFetchTask = Task {
            // 免 Key 辅助补全建议（仅当搜索结果可能为空或尚未拉到时作参考）
            async let suggestionsTask = apiService.fetchPickSuggestions(query: queries.first ?? app.name)

            do {
                let result = try await apiService.searchIcons(
                    queries: queries,
                    style: style,
                    forceRefresh: forceRefresh
                )
                guard !Task.isCancelled,
                      self.remoteFetchGeneration == generation,
                      self.selectedAppID == targetAppID else { return }
                self.remoteIcons = result.icons
                self.usedCacheForCurrentRemote = result.fromCache
                self.isLoadingRemote = false
                self.refreshQuotaSnapshot()
                let suggestions = await suggestionsTask
                if self.remoteFetchGeneration == generation, self.selectedAppID == targetAppID {
                    self.pickSuggestions = suggestions
                }
            } catch is CancellationError {
                if self.remoteFetchGeneration == generation {
                    self.isLoadingRemote = false
                }
                return
            } catch {
                guard !Task.isCancelled,
                      self.remoteFetchGeneration == generation,
                      self.selectedAppID == targetAppID else { return }
                self.remoteIcons = []
                self.usedCacheForCurrentRemote = false
                self.isLoadingRemote = false
                self.remoteErrorMessage = error.localizedDescription
                self.refreshQuotaSnapshot()
                let suggestions = await suggestionsTask
                if self.remoteFetchGeneration == generation, self.selectedAppID == targetAppID {
                    self.pickSuggestions = suggestions
                }
            }
        }
    }

    func updateStyleFilter(_ newStyle: IconStyleFilter) {
        guard styleFilter != newStyle else { return }
        styleFilter = newStyle
        loadContextForSelectedApp(allowRemoteFetch: autoFetchEnabled, preserveCustomQuery: true)
    }

    // MARK: - 别名 & 文件夹管理

    func saveCustomAlias(_ alias: String, for app: LocalAppTarget, refetchIfSelected: Bool = false) {
        aliasStore.setCustomAlias(alias, for: app.id)
        rebuildFilteredApps()
        if selectedAppID == app.id {
            loadContextForSelectedApp(allowRemoteFetch: refetchIfSelected)
        }
    }

    func addFolderViaPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = t("iconStudio.action.selectFolder")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
        persistenceStore.addTrackedFolder(canonical)
        appFilter = .folders
        refreshLocalApps(preferredSelectionPath: canonical)
    }

    func removeTrackedFolder(_ app: LocalAppTarget) {
        guard app.isFolder else { return }
        persistenceStore.removeTrackedFolder(app.id)
        if selectedAppID == app.id {
            selectedAppID = nil
        }
        refreshLocalApps()
    }

    // MARK: - 收藏 & 历史

    func isFavorite(_ candidate: MacOSIconCandidate) -> Bool {
        let targetID = "remote:\(candidate.lowResPngURL.absoluteString)"
        return favorites.contains { $0.id == targetID }
    }

    func toggleFavorite(_ candidate: MacOSIconCandidate) {
        let added = persistenceStore.toggleFavorite(candidate: candidate)
        reloadFavoritesAndHistory()
        showBanner(
            added ? t("iconStudio.toast.favorited") : t("iconStudio.toast.unfavorited"),
            isError: false
        )
    }

    func removeFavorite(id: String) {
        persistenceStore.removeFavorite(id: id)
        reloadFavoritesAndHistory()
    }

    func history(for app: LocalAppTarget) -> [IconHistoryRecord] {
        history.filter { $0.appPath == app.id }
    }

    func clearHistory(for app: LocalAppTarget) {
        persistenceStore.clearHistory(for: app.id)
        reloadFavoritesAndHistory()
    }

    // MARK: - 本地 Squircle 制标

    func loadCreatorImage(from url: URL, openTab: Bool = true) {
        Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                NSImage(contentsOf: url)
            }.value
            guard let image else {
                self?.showBanner(t("iconStudio.error.invalidImageAsset"), isError: true)
                return
            }
            self?.loadCreatorImage(image, openTab: openTab)
        }
    }

    func loadCreatorImage(_ image: NSImage, openTab: Bool = true) {
        creatorSourceImage = image
        rebuildCreatorPreview()
        if openTab {
            sourceTab = .localCreator
        }
    }

    func openCreatorWithFilePicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.png, .jpeg, .icns, .tiff, .webP, .heic]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadCreatorImage(from: url, openTab: true)
    }

    func rebuildCreatorPreview() {
        guard let source = creatorSourceImage else {
            creatorPreviewTask?.cancel()
            creatorPreviewImage = nil
            return
        }
        let settings = creatorSettings
        // 滑块连续拖动时防抖：取消上一次合成，只渲染最后一次，避免任务堆积卡顿。
        creatorPreviewTask?.cancel()
        creatorPreviewTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard !Task.isCancelled else { return }
            let rendered = await Task.detached(priority: .userInitiated) {
                SquircleIconComposer.compose(sourceImage: source, settings: settings, canvasPixels: 512)
            }.value
            guard !Task.isCancelled else { return }
            self?.creatorPreviewImage = rendered
        }
    }

    func applyComposedCreatorIconToSelectedApp() {
        guard let app = selectedApp, let source = creatorSourceImage else { return }
        guard app.writeCapability != .sipProtected else {
            showBanner(t("iconStudio.error.sipProtected"), isError: true)
            return
        }
        guard !isApplyingSingle else { return }
        let settings = creatorSettings
        isApplyingSingle = true
        applyingAssetKey = "creator"
        showProgressBanner(String(format: t("iconStudio.toast.applying"), app.name))
        Task {
            let fullRes = await Task.detached(priority: .userInitiated) {
                SquircleIconComposer.compose(sourceImage: source, settings: settings, canvasPixels: 1024)
            }.value
            await self.applyLocalNSImage(fullRes, to: app, sourceLabel: "local_creator", credit: nil, assetKey: "creator")
        }
    }

    func saveComposedCreatorIconToFavorites() {
        guard let source = creatorSourceImage else { return }
        let settings = creatorSettings
        let appName = selectedApp?.name ?? "Custom Icon"
        Task {
            let fullRes = await Task.detached(priority: .userInitiated) {
                SquircleIconComposer.compose(sourceImage: source, settings: settings, canvasPixels: 1024)
            }.value
            do {
                _ = try persistenceStore.saveLocalFavorite(fullRes, appName: appName)
                reloadFavoritesAndHistory()
                showBanner(t("iconStudio.toast.favorited"), isError: false)
            } catch {
                showBanner(error.localizedDescription, isError: true)
            }
        }
    }

    // MARK: - 单应用写入 / 还原 / 撤销

    func applyRemoteCandidate(
        _ candidate: MacOSIconCandidate,
        to app: LocalAppTarget? = nil,
        assetKey: String? = nil
    ) {
        guard let target = app ?? selectedApp else { return }
        guard target.writeCapability != .sipProtected else {
            AppLogger.warn(.ui, "[IconStudio] 跳过受 SIP 保护的应用", metadata: [
                "app": target.name,
                "path": target.id,
            ])
            showBanner(t("iconStudio.error.sipProtected"), isError: true)
            return
        }
        guard !isApplyingSingle else { return }

        let resolvedKey = assetKey ?? "remote:\(candidate.id)"
        isApplyingSingle = true
        applyingAssetKey = resolvedKey
        showProgressBanner(String(format: t("iconStudio.toast.applying"), target.name))
        AppLogger.info(.ui, "[IconStudio] 开始应用在线图标", metadata: [
            "app": target.name,
            "capability": target.writeCapability.rawValue,
            "candidate": candidate.id,
            "icns": candidate.icnsURL.absoluteString,
        ])
        Task {
            do {
                let (image, localURL) = try await apiService.downloadIconImage(from: candidate.icnsURL)
                await self.applyImageFile(
                    localURL,
                    image: image,
                    to: target,
                    sourceLabel: "macosicons",
                    credit: candidate.credit,
                    assetKey: resolvedKey
                )
            } catch is CancellationError {
                self.applyingAssetKey = nil
                self.isApplyingSingle = false
                self.clearProgressBannerIfActive()
            } catch {
                self.applyingAssetKey = nil
                self.isApplyingSingle = false
                AppLogger.error(.ui, "[IconStudio] 下载或解码图标失败", metadata: [
                    "app": target.name,
                    "icns": candidate.icnsURL.absoluteString,
                    "error": error.localizedDescription,
                ])
                self.showBanner(error.localizedDescription, isError: true)
            }
        }
    }

    func applyLocalFile(
        _ fileURL: URL,
        to app: LocalAppTarget? = nil,
        sourceLabel: String = "local_file",
        assetKey: String? = nil
    ) {
        guard let target = app ?? selectedApp else { return }
        guard target.writeCapability != .sipProtected else {
            showBanner(t("iconStudio.error.sipProtected"), isError: true)
            return
        }
        guard !isApplyingSingle else { return }
        let resolvedKey = assetKey ?? "local:\(fileURL.path)"
        isApplyingSingle = true
        applyingAssetKey = resolvedKey
        showProgressBanner(String(format: t("iconStudio.toast.applying"), target.name))
        Task {
            let image = await Task.detached(priority: .userInitiated) {
                NSImage(contentsOf: fileURL)
            }.value
            guard let image else {
                self.applyingAssetKey = nil
                self.isApplyingSingle = false
                self.showBanner(t("iconStudio.error.invalidImageAsset"), isError: true)
                return
            }
            await applyImageFile(
                fileURL,
                image: image,
                to: target,
                sourceLabel: sourceLabel,
                credit: nil,
                assetKey: resolvedKey
            )
        }
    }

    func applyFavorite(_ favorite: FavoriteIconRecord) {
        let favKey = "fav:\(favorite.id)"
        if let icns = favorite.icnsURL {
            if let candidate = MacOSIconCandidate(
                appName: favorite.appName,
                icnsURL: icns,
                lowResPngURL: favorite.lowResPngURL ?? icns,
                credit: favorite.credit,
                downloads: favorite.downloads,
                isLiquidGlass: favorite.isLiquidGlass,
                isDarkMode: favorite.isDarkMode
            ) {
                applyRemoteCandidate(candidate, assetKey: favKey)
            }
        } else if let localURL = persistenceStore.favoriteLocalFileURL(for: favorite) {
            applyLocalFile(localURL, sourceLabel: "favorite", assetKey: favKey)
        }
    }

    func applyHistoryRecord(_ record: IconHistoryRecord, to app: LocalAppTarget? = nil) {
        let url = persistenceStore.historyImageURL(for: record)
        applyLocalFile(url, to: app, sourceLabel: "history", assetKey: "history:\(record.id.uuidString)")
    }

    private func applyLocalNSImage(
        _ image: NSImage,
        to app: LocalAppTarget,
        sourceLabel: String,
        credit: String?,
        assetKey: String? = nil
    ) async {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("waifux-icon-\(UUID().uuidString).png")
        do {
            let imgToWrite = image
            try await Task.detached(priority: .userInitiated) {
                try IconStudioImageEncoder.writePNG(imgToWrite, maxDimension: 1024, to: tempURL)
            }.value
            await applyImageFile(tempURL, image: image, to: app, sourceLabel: sourceLabel, credit: credit, assetKey: assetKey)
            try? FileManager.default.removeItem(at: tempURL)
        } catch {
            applyingAssetKey = nil
            isApplyingSingle = false
            showBanner(error.localizedDescription, isError: true)
        }
    }

    private func applyImageFile(
        _ fileURL: URL,
        image: NSImage,
        to app: LocalAppTarget,
        sourceLabel: String,
        credit: String?,
        assetKey: String? = nil
    ) async {
        let undo = UndoSnapshot(
            app: app,
            hadCustomIcon: app.hasCustomIcon,
            previousImage: app.hasCustomIcon ? syncIconImage(for: app) : nil,
            previousRecord: persistenceStore.appliedRecord(for: app.id)
        )

        let op = IconApplyOperation(appPath: app.id, appName: app.name, action: .set, imagePath: fileURL.path)
        let shouldRestartDock = autoRefreshDockEnabled && (
            app.isInDock || (!app.isFolder && discoveryService.loadDockLayout().allPaths.contains(app.id))
        )
        let batchResult = await applierService.applyBatch([op], refreshDockAfter: shouldRestartDock)

        applyingAssetKey = nil
        isApplyingSingle = false
        if let first = batchResult.results.first, first.succeeded {
            let store = persistenceStore
            let imageToSave = image
            await Task.detached(priority: .utility) {
                _ = try? store.saveAppliedIcon(
                    imageToSave,
                    for: app,
                    sourceLabel: sourceLabel,
                    credit: credit,
                    assetKey: assetKey
                )
            }.value
            invalidateIconCache(for: [app.id])
            reloadFavoritesAndHistory()
            if let assetKey {
                appliedAssetKeysByAppID[app.id] = assetKey
            }
            refreshOutdatedCheck()
            lastUndoSnapshot = undo
            canUndoLastApply = true
            showAppManagementGuide = false
            appManagementStatus = IconStudioApplierService.appManagementPermissionStatus()
            AppLogger.info(.ui, "[IconStudio] 图标写入成功", metadata: [
                "app": app.name,
                "usedAdmin": first.usedAdmin ? "1" : "0",
                "source": sourceLabel,
                "restartDock": shouldRestartDock ? "1" : "0",
            ])
            let creditText = credit.map { " · by \($0)" } ?? ""
            showBanner(String(format: t("iconStudio.toast.appliedSuccess"), app.name) + creditText, isError: false)
        } else {
            let first = batchResult.results.first
            let needsTCC = first?.needsAppManagementPermission == true
            if needsTCC {
                appManagementStatus = IconStudioApplierService.appManagementPermissionStatus()
                showAppManagementGuide = true
            }
            let reason = first?.errorMessage ?? t("iconStudio.error.writeVerifyFailed")
            var errMeta: [String: String] = [
                "app": app.name,
                "capability": app.writeCapability.rawValue,
                "needsTCC": needsTCC ? "1" : "0",
                "tccStatus": appManagementStatus.rawValue,
                "error": reason,
            ]
            if let rawDetail = first?.rawErrorDetail, !rawDetail.isEmpty {
                errMeta["rawError"] = rawDetail
            }
            AppLogger.error(.ui, "[IconStudio] 图标写入失败", metadata: errMeta)
            showBanner(reason, isError: true, needsAppManagement: needsTCC)
        }
    }

    func restoreDefaultIcon(for app: LocalAppTarget? = nil) {
        guard let target = app ?? selectedApp else { return }
        guard target.writeCapability != .sipProtected else {
            showBanner(t("iconStudio.error.sipProtected"), isError: true)
            return
        }
        guard !isApplyingSingle else { return }

        isApplyingSingle = true
        applyingAssetKey = "restore"
        showProgressBanner(String(format: t("iconStudio.toast.applying"), target.name))
        let op = IconApplyOperation(appPath: target.id, appName: target.name, action: .remove, imagePath: nil)
        let shouldRestartDock = autoRefreshDockEnabled && (
            target.isInDock || (!target.isFolder && discoveryService.loadDockLayout().allPaths.contains(target.id))
        )
        Task {
            let result = await applierService.applyBatch([op], refreshDockAfter: shouldRestartDock)
            applyingAssetKey = nil
            isApplyingSingle = false
            if result.results.first?.succeeded == true {
                persistenceStore.removeAppliedRecord(for: target.id)
                appliedAssetKeysByAppID.removeValue(forKey: target.id)
                invalidateIconCache(for: [target.id])
                refreshOutdatedCheck()
                canUndoLastApply = false
                showBanner(String(format: t("iconStudio.toast.restoredDefault"), target.name), isError: false)
            } else {
                let first = result.results.first
                let needsTCC = first?.needsAppManagementPermission == true
                if needsTCC {
                    appManagementStatus = IconStudioApplierService.appManagementPermissionStatus()
                    showAppManagementGuide = true
                }
                showBanner(first?.errorMessage ?? t("iconStudio.error.writeVerifyFailed"), isError: true, needsAppManagement: needsTCC)
            }
        }
    }

    func undoLastApply() {
        guard let undo = lastUndoSnapshot else { return }
        canUndoLastApply = false
        lastUndoSnapshot = nil

        if undo.hadCustomIcon, let prevImg = undo.previousImage {
            isApplyingSingle = true
            Task {
                await applyLocalNSImage(
                    prevImg,
                    to: undo.app,
                    sourceLabel: "undo",
                    credit: undo.previousRecord?.credit,
                    assetKey: undo.previousRecord?.assetKey
                )
                canUndoLastApply = false
            }
        } else {
            restoreDefaultIcon(for: undo.app)
        }
    }

    func triggerManualDockRefresh() {
        let customizedPaths = allApps
            .filter { $0.hasCustomIcon && !$0.isFolder && $0.writeCapability != .sipProtected }
            .map(\.id)
        Task {
            await applierService.refreshIconCachesAndDock(forAppPaths: customizedPaths, restartDock: true)
            showBanner(t("iconStudio.toast.dockRefreshed"), isError: false)
        }
    }

    // MARK: - 一键恢复因更新丢失的自定义图标

    func restoreAllOutdatedIcons() {
        let records = outdatedRecords
        guard !records.isEmpty else { return }

        let ops: [IconApplyOperation] = records.compactMap { record in
            let url = persistenceStore.appliedIconURL(for: record)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return IconApplyOperation(appPath: record.appPath, appName: record.appName, action: .set, imagePath: url.path)
        }
        guard !ops.isEmpty else { return }

        isApplyingSingle = true
        Task {
            let result = await applierService.applyBatch(ops, refreshDockAfter: true)
            isApplyingSingle = false

            var updatedPaths: [String] = []
            for item in result.results where item.succeeded {
                updatedPaths.append(item.appPath)
                if let target = allApps.first(where: { $0.id == item.appPath }),
                   let record = records.first(where: { $0.appPath == item.appPath }),
                   let img = NSImage(contentsOf: persistenceStore.appliedIconURL(for: record)) {
                    _ = try? persistenceStore.saveAppliedIcon(img, for: target, sourceLabel: record.sourceLabel, credit: record.credit)
                }
            }
            invalidateIconCache(for: updatedPaths)
            reloadFavoritesAndHistory()
            refreshOutdatedCheck()
            showBanner(String(format: t("iconStudio.toast.batchRestoreResult"), result.succeededCount, result.failedItems.count), isError: !result.failedItems.isEmpty)
        }
    }

    // MARK: - 批量换肤工作台

    func toggleMultiSelectMode() {
        isMultiSelectMode.toggle()
        if !isMultiSelectMode {
            multiSelectedAppIDs.removeAll()
        }
    }

    func toggleMultiSelectApp(_ app: LocalAppTarget) {
        if multiSelectedAppIDs.contains(app.id) {
            multiSelectedAppIDs.remove(app.id)
        } else {
            multiSelectedAppIDs.insert(app.id)
        }
    }

    func selectAllDockAppsForMultiSelect() {
        let ids = dockApps.filter { $0.writeCapability != .sipProtected }.map(\.id)
        multiSelectedAppIDs.formUnion(ids)
    }

    func enterBatchMode() {
        let seedApps: [LocalAppTarget]
        if !multiSelectedAppIDs.isEmpty {
            seedApps = allApps.filter { multiSelectedAppIDs.contains($0.id) && $0.writeCapability != .sipProtected }
        } else {
            let dockNonSIP = dockApps.filter { $0.writeCapability != .sipProtected }
            seedApps = Array((dockNonSIP.isEmpty ? allApps.filter { $0.writeCapability != .sipProtected } : dockNonSIP).prefix(16))
        }

        batchItems = seedApps.map { BatchIconPlanItem(app: $0, isSelected: true) }
        previewBatchOnDock = true
        isBatchMode = true

        // 先对命中磁盘缓存的条目立即回填候选，零 API 消耗
        prefillBatchFromCache()
    }

    func exitBatchMode() {
        batchMatchTask?.cancel()
        isMatchingBatch = false
        isBatchMode = false
    }

    func prefillBatchFromCache() {
        for idx in batchItems.indices {
            let queries = aliasStore.resolvedQueries(for: batchItems[idx].app)
            if let cached = apiService.cachedSearchResult(queries: queries, style: batchStyleFilter), !cached.isEmpty {
                batchItems[idx].candidates = Array(cached.prefix(6))
                batchItems[idx].selectedCandidateIndex = 0
                batchItems[idx].fromCache = true
                batchItems[idx].matchState = .matched
            } else if batchItems[idx].localPackImageURL == nil {
                batchItems[idx].candidates = []
                batchItems[idx].selectedCandidateIndex = 0
                batchItems[idx].fromCache = false
                batchItems[idx].matchState = .idle
            }
        }
    }

    func runBatchSmartMatch(forceRefresh: Bool = false) {
        batchMatchTask?.cancel()
        if batchSourceMode == .localPack {
            importLocalIconPackFolder()
            return
        }

        let targetIndices = batchItems.indices.filter {
            batchItems[$0].isSelected && batchItems[$0].app.writeCapability != .sipProtected
        }
        guard !targetIndices.isEmpty else { return }

        isMatchingBatch = true
        let style = batchStyleFilter

        batchMatchTask = Task {
            // 最多 2 路并发 + 全局限流闸门，稳妥不撞 429
            var cursor = 0
            var hitRateLimit = false
            while cursor < targetIndices.count {
                if Task.isCancelled || hitRateLimit { break }
                let slice = Array(targetIndices[cursor..<min(cursor + 2, targetIndices.count)])
                cursor += 2

                for idx in slice {
                    batchItems[idx].matchState = .loading
                }

                await withTaskGroup(of: (Int, Result<([MacOSIconCandidate], Bool), Error>).self) { group in
                    for idx in slice {
                        let app = batchItems[idx].app
                        let queries = aliasStore.resolvedQueries(for: app)
                        group.addTask {
                            do {
                                let res = try await self.apiService.searchIcons(
                                    queries: queries,
                                    style: style,
                                    forceRefresh: forceRefresh
                                )
                                return (idx, .success(res))
                            } catch {
                                return (idx, .failure(error))
                            }
                        }
                    }

                    for await (idx, outcome) in group {
                        guard self.batchItems.indices.contains(idx) else { continue }
                        switch outcome {
                        case .success(let (icons, fromCache)):
                            let top = Array(icons.prefix(6))
                            self.batchItems[idx].candidates = top
                            self.batchItems[idx].selectedCandidateIndex = 0
                            self.batchItems[idx].fromCache = fromCache
                            self.batchItems[idx].matchState = top.isEmpty ? .noMatch : .matched
                        case .failure(let error):
                            self.batchItems[idx].matchState = .failed(error.localizedDescription)
                            if case MacOSIconsAPIError.httpError(let code, _) = error, code == 429 {
                                hitRateLimit = true
                            }
                        }
                    }
                }
            }

            // 触发限流时把未处理的项复位，避免卡在 loading；提示用户稍后重试。
            if hitRateLimit {
                for idx in targetIndices where batchItems[idx].matchState == .loading {
                    batchItems[idx].matchState = .idle
                }
                showBanner(t("iconStudio.error.rateLimited"), isError: true)
            }

            self.isMatchingBatch = false
            self.refreshQuotaSnapshot()
        }
    }

    func importLocalIconPackFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = t("iconStudio.batch.selectPackFolder")
        guard panel.runModal() == .OK, let folderURL = panel.url else { return }

        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        let targets = batchItems.map(\.app)
        let matches = IconSearchRanker.matchLocalIconFiles(files, to: targets, aliasStore: aliasStore)

        for idx in batchItems.indices {
            let appID = batchItems[idx].app.id
            if let fileURL = matches[appID] {
                batchItems[idx].localPackImageURL = fileURL
                batchItems[idx].matchState = .matched
            } else {
                batchItems[idx].localPackImageURL = nil
                batchItems[idx].matchState = .noMatch
            }
        }
        batchSourceMode = .localPack
        showBanner(String(format: t("iconStudio.batch.packMatchedToast"), matches.count, targets.count), isError: false)
    }

    func pickManualLocalIconForBatchItem(appID: String) {
        guard let idx = batchItems.firstIndex(where: { $0.id == appID }) else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.icns, .png, .jpeg, .tiff, .webP, .heic]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        batchItems[idx].localPackImageURL = url
        batchItems[idx].matchState = .matched
    }

    func applyBatchPlan() {
        let readyItems = batchItems.filter(\.isReadyToApply)
        guard !readyItems.isEmpty, !isApplyingBatch else { return }

        isApplyingBatch = true
        batchApplyDoneCount = 0
        batchApplyTotalCount = readyItems.count

        let refreshDock = autoRefreshDockAfterBatch

        Task {
            var operations: [IconApplyOperation] = []
            var resolvedAssets: [String: (image: NSImage, sourceLabel: String, credit: String?, assetKey: String?)] = [:]
            var preApplyFailures: [IconApplyItemResult] = []

            for item in readyItems {
                if let localURL = item.localPackImageURL {
                    let img = await Task.detached(priority: .userInitiated) {
                        NSImage(contentsOf: localURL)
                    }.value
                    if let img {
                        operations.append(IconApplyOperation(
                            appPath: item.app.id,
                            appName: item.app.name,
                            action: .set,
                            imagePath: localURL.path
                        ))
                        resolvedAssets[item.app.id] = (img, "local_pack", nil, "local:\(localURL.path)")
                    } else {
                        preApplyFailures.append(IconApplyItemResult(
                            appPath: item.app.id,
                            appName: item.app.name,
                            succeeded: false,
                            usedAdmin: false,
                            errorMessage: t("iconStudio.error.invalidImageAsset")
                        ))
                    }
                } else if let candidate = item.activeCandidate {
                    do {
                        let (img, downloadedURL) = try await apiService.downloadIconImage(from: candidate.icnsURL)
                        operations.append(IconApplyOperation(
                            appPath: item.app.id,
                            appName: item.app.name,
                            action: .set,
                            imagePath: downloadedURL.path
                        ))
                        resolvedAssets[item.app.id] = (img, "macosicons", candidate.credit, "remote:\(candidate.id)")
                    } catch {
                        preApplyFailures.append(IconApplyItemResult(
                            appPath: item.app.id,
                            appName: item.app.name,
                            succeeded: false,
                            usedAdmin: false,
                            errorMessage: error.localizedDescription
                        ))
                    }
                }
                self.batchApplyDoneCount += 1
            }

            let applyResult = await applierService.applyBatch(operations, refreshDockAfter: refreshDock)
            let batchResult = IconApplyBatchResult(results: preApplyFailures + applyResult.results)
            var updatedPaths: [String] = []
            let store = self.persistenceStore
            for res in batchResult.results where res.succeeded {
                updatedPaths.append(res.appPath)
                if let app = readyItems.first(where: { $0.app.id == res.appPath })?.app,
                   let asset = resolvedAssets[res.appPath] {
                    nonisolated(unsafe) let imageToSave = asset.image
                    await Task.detached(priority: .utility) {
                        _ = try? store.saveAppliedIcon(
                            imageToSave,
                            for: app,
                            sourceLabel: asset.sourceLabel,
                            credit: asset.credit,
                            assetKey: asset.assetKey
                        )
                    }.value
                }
            }

            self.invalidateIconCache(for: updatedPaths)
            self.reloadFavoritesAndHistory()
            self.refreshOutdatedCheck()
            self.isApplyingBatch = false
            self.batchApplyDoneCount = 0
            self.batchApplyTotalCount = 0

            let hasFailures = !batchResult.failedItems.isEmpty
            if batchResult.needsAppManagementPermission {
                self.appManagementStatus = IconStudioApplierService.appManagementPermissionStatus()
                self.showAppManagementGuide = true
            }
            self.showBanner(
                String(format: t("iconStudio.toast.batchApplyResult"), batchResult.succeededCount, batchResult.failedItems.count),
                isError: hasFailures,
                needsAppManagement: batchResult.needsAppManagementPermission
            )
        }
    }

    func exportPreparedOrAppliedIconPack() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = t("iconStudio.batch.exportChooseFolder")
        guard panel.runModal() == .OK, let folderURL = panel.url else { return }

        Task {
            do {
                let count = try persistenceStore.exportIconPack(to: folderURL)
                showBanner(String(format: t("iconStudio.toast.exportedPack"), count), isError: false)
            } catch {
                showBanner(error.localizedDescription, isError: true)
            }
        }
    }

    // MARK: - 提示条

    func showProgressBanner(_ message: String) {
        statusDismissTask?.cancel()
        statusBannerIsError = false
        statusBannerNeedsAppManagement = false
        isProgressBannerActive = true
        statusBannerMessage = message
    }

    func clearProgressBannerIfActive() {
        guard isProgressBannerActive else { return }
        statusDismissTask?.cancel()
        isProgressBannerActive = false
        statusBannerMessage = nil
    }

    func showBanner(
        _ message: String,
        isError: Bool,
        needsAppManagement: Bool = false,
        durationSeconds: Double? = nil
    ) {
        statusDismissTask?.cancel()
        isProgressBannerActive = false
        statusBannerMessage = message
        statusBannerIsError = isError
        statusBannerNeedsAppManagement = needsAppManagement
        let seconds = durationSeconds ?? (needsAppManagement ? 9.0 : (isError ? 7.0 : 4.5))
        let durationNs = UInt64(seconds * 1_000_000_000)
        statusDismissTask = Task {
            try? await Task.sleep(nanoseconds: durationNs)
            guard !Task.isCancelled else { return }
            self.statusBannerMessage = nil
            self.statusBannerNeedsAppManagement = false
        }
    }
}
