import AppKit
import Foundation
import Kingfisher
import SwiftUI

// MARK: - 猜你喜欢推荐服务

/// 基于用户下载内容与行为偏好的个性化推荐引擎。
///
/// 核心能力：
/// 1. 下载主导画像：以本地已下载壁纸/媒体为核心权重（带时间衰减），深度提取标签、标题实体词、
///    来源占比、种子作品与作者信息，并严格排除所有已下载/已收藏内容。
/// 2. 真相似召回：优先利用 Wallhaven `like:<id>`、Pixiv `relatedIllusts`、同作者作品、
///    单标签与标题关键词检索，覆盖全部 8 大源并按用户下载占比动态分配配额。
/// 3. 极速响应：单源 4.5s 严格超时防木桶效应 + 候选池磁盘/内存持久化 + 下载库指纹自动刷新 +
///    封面缩略图预热，打开与「换一批」均优先 0ms 秒开。
@MainActor
final class GuessYouLikeService {
    static let shared = GuessYouLikeService()

    struct RecommendationBatch: Sendable {
        let items: [GuessYouLikeItem]
        let profileSummary: String?
        let isFromCache: Bool
    }

    private struct PersistedPool: Codable {
        let version: Int
        let fingerprint: String
        let updatedAt: Date
        let profileSummary: String?
        let items: [GuessYouLikeItem]
    }

    private let defaults = WaifuXPreferences.shared
    private let persistedPoolKey = "gyl_persisted_pool_v4"
    private let currentCacheVersion = 4
    private let batchSize = 12
    private let poolTargetSize = 36
    private let cacheTTL: TimeInterval = 6 * 3600
    private let perSourceTimeoutSeconds: TimeInterval = 4.5

    /// 内存候选池与去重状态（懒加载，禁止在 init 中读 UserDefaults）
    private var hasLoadedDiskCache = false
    private var memoryPool: [GuessYouLikeItem] = []
    private var memoryFingerprint: String = ""
    private var memoryUpdatedAt: Date = .distantPast
    private var memoryProfileSummary: String?
    private var recentlyShownKeys: [String] = []
    private let maxRecentlyShown = 72
    private var inFlightFetchTask: Task<RecommendationBatch, Never>?

    private init() {}

    // MARK: - 公开接口

    /// 同步获取可直接秒开的缓存批次（不发任何网络请求）。
    /// 当缓存池有效且过滤掉已下载项后仍有足够条目时直接返回，否则返回 nil 交由异步拉取。
    func cachedBatchIfAvailable() -> RecommendationBatch? {
        loadDiskCacheIfNeeded()
        let preferences = makePreferenceSnapshot()
        let filtered = filteredCandidates(from: memoryPool, preferences: preferences)
        guard !filtered.isEmpty else { return nil }

        let batch = selectNextDisplayBatch(from: filtered, preferences: preferences, count: batchSize)
        guard !batch.isEmpty else { return nil }
        let summary = preferences.summaryText ?? memoryProfileSummary
        preheatCovers(for: batch)
        return RecommendationBatch(items: batch, profileSummary: summary, isFromCache: true)
    }

    /// 当前候选池是否需要后台刷新（缓存过期、下载库指纹变化或未展示余量不足）。
    func needsBackgroundRefresh() -> Bool {
        loadDiskCacheIfNeeded()
        let preferences = makePreferenceSnapshot()
        if memoryPool.isEmpty { return true }
        if memoryFingerprint != preferences.fingerprint { return true }
        if Date().timeIntervalSince(memoryUpdatedAt) > cacheTTL { return true }

        let shownSet = Set(recentlyShownKeys)
        let unseenCount = filteredCandidates(from: memoryPool, preferences: preferences)
            .filter { !shownSet.contains($0.deduplicationKey) }
            .count
        return unseenCount < batchSize
    }

    /// 当前用户下载画像摘要（用于标题栏副提示）。
    func currentProfileSummary() -> String? {
        makePreferenceSnapshot().summaryText
    }

    /// 后台预加载：缓存新鲜且指纹一致时零网络开销，直接预热封面；否则静默刷新候选池。
    func preloadIfNeeded() async {
        loadDiskCacheIfNeeded()
        let preferences = makePreferenceSnapshot()
        guard !preferences.enabledSources.isEmpty else { return }

        if !needsBackgroundRefresh() {
            let filtered = filteredCandidates(from: memoryPool, preferences: preferences)
            preheatCovers(for: Array(filtered.prefix(batchSize)))
            return
        }

        _ = await fetchFreshPoolAndSelectBatch(preferences: preferences, markAsShown: false)
    }

    /// 获取下一批推荐（用于冷首次打开或点击「换一批」）。
    /// - Parameter forceNetwork: 为 true 时强制跳过本地余量直接拉新；为 false 时若池内仍有足够未看条目则秒切并在后台补货。
    func nextBatch(forceNetwork: Bool = false) async -> RecommendationBatch {
        loadDiskCacheIfNeeded()
        let preferences = makePreferenceSnapshot()
        guard !preferences.enabledSources.isEmpty else {
            return RecommendationBatch(items: [], profileSummary: nil, isFromCache: false)
        }

        let isFresh = memoryFingerprint == preferences.fingerprint
            && Date().timeIntervalSince(memoryUpdatedAt) <= cacheTTL

        if !forceNetwork && isFresh {
            let validPool = filteredCandidates(from: memoryPool, preferences: preferences)
            let shownSet = Set(recentlyShownKeys)
            let unseen = validPool.filter { !shownSet.contains($0.deduplicationKey) }

            if unseen.count >= batchSize {
                let batch = selectNextDisplayBatch(from: validPool, preferences: preferences, count: batchSize)
                preheatCovers(for: batch)
                // 余量低于一批时悄悄在后台补货，保证下次「换一批」照样秒开
                if unseen.count - batch.count < batchSize {
                    triggerSilentReplenish()
                }
                return RecommendationBatch(
                    items: batch,
                    profileSummary: preferences.summaryText,
                    isFromCache: true
                )
            }
        }

        return await fetchFreshPoolAndSelectBatch(preferences: preferences, markAsShown: true)
    }

    /// 兼容旧调用点
    func getRecommendations() async -> [GuessYouLikeItem] {
        if let cached = cachedBatchIfAvailable() {
            if needsBackgroundRefresh() {
                triggerSilentReplenish()
            }
            return cached.items
        }
        return await nextBatch(forceNetwork: false).items
    }

    /// 兼容旧调用点
    func forceRefresh() async -> [GuessYouLikeItem] {
        await nextBatch(forceNetwork: true).items
    }

    /// 静默后台补货，不阻塞当前展示。
    func triggerSilentReplenish() {
        guard inFlightFetchTask == nil else { return }
        let preferences = makePreferenceSnapshot()
        guard !preferences.enabledSources.isEmpty else { return }
        inFlightFetchTask = Task { @MainActor [weak self] in
            guard let self else {
                return RecommendationBatch(items: [], profileSummary: nil, isFromCache: false)
            }
            defer { self.inFlightFetchTask = nil }
            return await self.performNetworkGeneration(preferences: preferences, markAsShown: false)
        }
    }

    /// 轻度预热当前批次封面图，复用与 `GuessYouLikeGridCell` 完全一致的降采样与请求头，
    /// 并交给 `ForegroundPrefetchManager` 统一纳管（内存压力/窗口隐藏时自动停止）。
    func preheatCovers(for items: [GuessYouLikeItem]) {
        let urls = items.prefix(batchSize).compactMap { $0.previewCandidateURLs.first }
        guard !urls.isEmpty else {
            ForegroundPrefetchManager.shared.stop(namespace: "guessYouLike.covers")
            return
        }

        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let targetSize = CGSize(width: 260, height: 360)
        let options: KingfisherOptionsInfo = [
            .processor(DownsamplingImageProcessor(size: targetSize)),
            .scaleFactor(scale),
            .backgroundDecode,
            .requestModifier(AnyModifier { request in
                var req = request
                req.timeoutInterval = 15
                if let host = req.url?.host?.lowercased() {
                    if host.contains("steam") || host.contains("akamaihd") {
                        req.setValue("https://steamcommunity.com/", forHTTPHeaderField: "Referer")
                    } else if host.contains("pximg.net") {
                        req.setValue("https://www.pixiv.net/", forHTTPHeaderField: "Referer")
                    } else if host.contains("wallsflow.com") {
                        req.setValue(WallsflowService.siteOrigin, forHTTPHeaderField: "Referer")
                    } else if host.contains("konachan.net") || host.contains("konachan.com") {
                        req.setValue(KonachanRequestConfiguration.browserUserAgent, forHTTPHeaderField: "User-Agent")
                        req.setValue(
                            KonachanRequestConfiguration.referer(for: req.url),
                            forHTTPHeaderField: "Referer"
                        )
                    }
                }
                if req.value(forHTTPHeaderField: "User-Agent") == nil {
                    req.setValue(WallsflowService.browserUserAgent, forHTTPHeaderField: "User-Agent")
                }
                return req
            })
        ]

        ForegroundPrefetchManager.shared.start(
            urls: urls,
            options: options,
            namespace: "guessYouLike.covers"
        )
    }

    // MARK: - 磁盘持久化

    private func loadDiskCacheIfNeeded() {
        guard !hasLoadedDiskCache else { return }
        hasLoadedDiskCache = true

        guard let data = defaults.data(forKey: persistedPoolKey),
              let decoded = try? JSONDecoder().decode(PersistedPool.self, from: data),
              decoded.version == currentCacheVersion else {
            return
        }
        memoryPool = decoded.items
        memoryFingerprint = decoded.fingerprint
        memoryUpdatedAt = decoded.updatedAt
        memoryProfileSummary = decoded.profileSummary
    }

    private func saveDiskCache(items: [GuessYouLikeItem], fingerprint: String, summary: String?) {
        let payload = PersistedPool(
            version: currentCacheVersion,
            fingerprint: fingerprint,
            updatedAt: Date(),
            profileSummary: summary,
            items: Array(items.prefix(48))
        )
        memoryPool = payload.items
        memoryFingerprint = payload.fingerprint
        memoryUpdatedAt = payload.updatedAt
        memoryProfileSummary = summary
        if let encoded = try? JSONEncoder().encode(payload) {
            defaults.set(encoded, forKey: persistedPoolKey)
        }
    }

    // MARK: - 网络拉取与去重合并

    private func fetchFreshPoolAndSelectBatch(
        preferences: PreferenceSnapshot,
        markAsShown: Bool
    ) async -> RecommendationBatch {
        if let existing = inFlightFetchTask {
            let result = await existing.value
            if !result.items.isEmpty {
                if markAsShown {
                    let validPool = filteredCandidates(from: memoryPool, preferences: preferences)
                    let batch = selectNextDisplayBatch(from: validPool, preferences: preferences, count: batchSize)
                    preheatCovers(for: batch)
                    return RecommendationBatch(
                        items: batch,
                        profileSummary: preferences.summaryText,
                        isFromCache: false
                    )
                }
                return result
            }
        }

        let task = Task { @MainActor [weak self] () -> RecommendationBatch in
            guard let self else {
                return RecommendationBatch(items: [], profileSummary: nil, isFromCache: false)
            }
            defer { self.inFlightFetchTask = nil }
            return await self.performNetworkGeneration(preferences: preferences, markAsShown: markAsShown)
        }
        inFlightFetchTask = task
        return await task.value
    }

    private func performNetworkGeneration(
        preferences: PreferenceSnapshot,
        markAsShown: Bool
    ) async -> RecommendationBatch {
        let quotas = planSourceQuotas(for: preferences)
        guard !quotas.isEmpty else {
            return RecommendationBatch(items: [], profileSummary: preferences.summaryText, isFromCache: false)
        }

        let timeout = perSourceTimeoutSeconds
        let service = self
        var buckets: [SourceBucket] = []

        await withTaskGroup(of: SourceBucket.self) { group in
            for (source, quota) in quotas where quota > 0 {
                let fetchCount = max(quota * 2 + 2, 6)
                group.addTask {
                    let items = await Self.withSoftTimeout(seconds: timeout) {
                        await service.fetchSource(source, count: fetchCount, preferences: preferences)
                    } ?? []
                    return SourceBucket(source, items, quota: quota)
                }
            }

            for await bucket in group {
                if !bucket.items.isEmpty {
                    buckets.append(bucket)
                }
            }
        }

        // 如果所有在线源都超时/失败，且本地动态桌面可用，做一次零延迟本地兜底
        if buckets.isEmpty && preferences.enabledSources.contains(.dongtai) {
            let localItems = await fetchDongTai(count: batchSize + 6, preferences: preferences)
            if !localItems.isEmpty {
                buckets.append(SourceBucket(.dongtai, localItems, quota: batchSize))
            }
        }

        let freshRanked = assembleCandidatePool(from: buckets, preferences: preferences, limit: poolTargetSize)

        // 与旧池中仍然有效且未过期的条目合并，扩充换一批储备（新拉取的排前面）
        let mergedPool: [GuessYouLikeItem]
        if memoryFingerprint == preferences.fingerprint && !memoryPool.isEmpty {
            mergedPool = mergeUnique(freshRanked, filteredCandidates(from: memoryPool, preferences: preferences), limit: 48)
        } else {
            mergedPool = freshRanked
        }

        if !mergedPool.isEmpty {
            saveDiskCache(items: mergedPool, fingerprint: preferences.fingerprint, summary: preferences.summaryText)
        }

        let batch: [GuessYouLikeItem]
        if markAsShown {
            batch = selectNextDisplayBatch(from: mergedPool, preferences: preferences, count: batchSize)
        } else {
            batch = Array(mergedPool.prefix(batchSize))
        }

        preheatCovers(for: batch)
        return RecommendationBatch(
            items: batch,
            profileSummary: preferences.summaryText,
            isFromCache: false
        )
    }

    /// 软超时包装：慢源直接放弃等待，返回 nil，不拖慢整批推荐。
    nonisolated private static func withSoftTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async -> T
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask {
                await operation()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: - 源配额规划 & 混排选择

    private enum RecommendationSource: String, CaseIterable, Hashable, Sendable {
        case wallhaven
        case fourK
        case konachan
        case pixiv
        case workshop
        case motionBG
        case dongtai
        case liveWallpapers4Free
        case wallsflow

        var isStatic: Bool {
            switch self {
            case .wallhaven, .fourK, .konachan, .pixiv: return true
            case .workshop, .motionBG, .dongtai, .liveWallpapers4Free, .wallsflow: return false
            }
        }

        var displayName: String {
            switch self {
            case .wallhaven: return "WallHaven"
            case .fourK: return "PixelVault"
            case .konachan: return "Konachan"
            case .pixiv: return "Pixiv"
            case .workshop: return "Wallpaper Engine"
            case .motionBG: return "MotionBG"
            case .dongtai: return "DongTai"
            case .liveWallpapers4Free: return "LiveWallpapers4Free"
            case .wallsflow: return "Wallsflow"
            }
        }
    }

    private struct SourceBucket: Sendable {
        let source: RecommendationSource
        let items: [GuessYouLikeItem]
        let quota: Int

        init(_ source: RecommendationSource, _ items: [GuessYouLikeItem], quota: Int) {
            self.source = source
            self.items = items
            self.quota = quota
        }
    }

    /// 根据用户真实下载占比规划每个源的目标配额（只拉高相关活跃源，节省带宽并显著提升命中感）。
    private func planSourceQuotas(for preferences: PreferenceSnapshot) -> [(RecommendationSource, Int)] {
        let enabled = preferences.enabledSources
        guard !enabled.isEmpty else { return [] }

        let enabledStatic = enabled.filter(\.isStatic)
        let enabledVideo = enabled.filter { !$0.isStatic }

        // 纯冷启动（无下载/收藏记录）：选响应快、质量高的代表源
        if !preferences.hasPersonalSignals {
            var coldQuotas: [(RecommendationSource, Int)] = []
            if !enabledStatic.isEmpty && !enabledVideo.isEmpty {
                coldQuotas = [
                    (.wallhaven, 4),
                    (.fourK, 2),
                    (.pixiv, 2),
                    (.workshop, 2),
                    (.dongtai, 2),
                ].filter { enabled.contains($0.0) }
            } else if !enabledStatic.isEmpty {
                coldQuotas = [(.wallhaven, 5), (.fourK, 3), (.pixiv, 2), (.konachan, 2)]
                    .filter { enabled.contains($0.0) }
            } else {
                coldQuotas = [(.workshop, 4), (.dongtai, 4), (.motionBG, 2), (.liveWallpapers4Free, 2)]
                    .filter { enabled.contains($0.0) }
            }
            return coldQuotas
        }

        // 有用户下载/收藏偏好：严格按静态 vs 动态权重分配总槽位（共 12 槽）
        let staticTotalScore = enabledStatic.reduce(0.0) { $0 + preferences.sourceScore(for: $1) }
        let videoTotalScore = enabledVideo.reduce(0.0) { $0 + preferences.sourceScore(for: $1) }

        let staticSlots: Int
        let videoSlots: Int
        if enabledStatic.isEmpty {
            staticSlots = 0
            videoSlots = batchSize
        } else if enabledVideo.isEmpty {
            staticSlots = batchSize
            videoSlots = 0
        } else if staticTotalScore <= 0 && videoTotalScore <= 0 {
            staticSlots = 6
            videoSlots = 6
        } else if videoTotalScore <= 0 {
            // 用户几乎全下静态壁纸：10 张静图 + 2 张轻度探索动图
            staticSlots = 10
            videoSlots = 2
        } else if staticTotalScore <= 0 {
            // 用户几乎全下动态壁纸：10 张动图 + 2 张轻度探索静图
            staticSlots = 2
            videoSlots = 10
        } else {
            let ratio = staticTotalScore / (staticTotalScore + videoTotalScore)
            let rawStatic = Int((Double(batchSize) * ratio).rounded())
            staticSlots = min(max(rawStatic, 2), batchSize - 2)
            videoSlots = batchSize - staticSlots
        }

        var result: [(RecommendationSource, Int)] = []
        if staticSlots > 0 {
            result.append(contentsOf: allocateSlots(
                totalSlots: staticSlots,
                candidates: enabledStatic,
                preferences: preferences,
                defaultFallbackOrder: [.wallhaven, .pixiv, .fourK, .konachan]
            ))
        }
        if videoSlots > 0 {
            result.append(contentsOf: allocateSlots(
                totalSlots: videoSlots,
                candidates: enabledVideo,
                preferences: preferences,
                defaultFallbackOrder: [.workshop, .dongtai, .motionBG, .liveWallpapers4Free]
            ))
        }
        return result
    }

    private func allocateSlots(
        totalSlots: Int,
        candidates: [RecommendationSource],
        preferences: PreferenceSnapshot,
        defaultFallbackOrder: [RecommendationSource]
    ) -> [(RecommendationSource, Int)] {
        guard totalSlots > 0, !candidates.isEmpty else { return [] }

        let scored = candidates
            .map { ($0, preferences.sourceScore(for: $0)) }
            .sorted { $0.1 > $1.1 }

        let positive = scored.filter { $0.1 > 0 }

        // 如果该侧没有历史源分，用默认高可靠源取前 2 个
        if positive.isEmpty {
            let fallback = defaultFallbackOrder.filter { candidates.contains($0) }.prefix(2)
            guard !fallback.isEmpty else { return [] }
            let base = max(1, totalSlots / fallback.count)
            var rem = totalSlots - base * fallback.count
            return fallback.map { src in
                let extra = rem > 0 ? 1 : 0
                if rem > 0 { rem -= 1 }
                return (src, base + extra)
            }
        }

        // 只选得分最高的最多 3 个主源 +（若槽位充足）1 个风格相近的探索源，避免无谓发 6~8 个慢请求
        var active = Array(positive.prefix(3))
        if totalSlots >= 6, active.count < 3 {
            // 如果用户偏二次元静态图但只下过其中 1 个源，顺带把 Pixiv / Konachan / Wallhaven 纳入轻度发现
            let explorationCandidate = preferredExplorationSource(
                excluding: Set(active.map(\.0)),
                among: candidates,
                preferences: preferences
            )
            if let extra = explorationCandidate {
                let totalPositive = active.reduce(0.0) { $0 + $1.1 }
                active.append((extra, max(1.0, totalPositive * 0.18)))
            }
        }

        let sum = active.reduce(0.0) { $0 + $1.1 }
        var allocations: [(RecommendationSource, Int)] = active.map { src, score in
            let share = max(1, Int((Double(totalSlots) * (score / max(sum, 0.001))).rounded()))
            return (src, share)
        }

        // 校准配额总和严格等于 totalSlots
        var currentTotal = allocations.reduce(0) { $0 + $1.1 }
        while currentTotal > totalSlots {
            if let idx = allocations.indices.reversed().first(where: { allocations[$0].1 > 1 }) {
                allocations[idx].1 -= 1
                currentTotal -= 1
            } else {
                break
            }
        }
        while currentTotal < totalSlots, !allocations.isEmpty {
            allocations[0].1 += 1
            currentTotal += 1
        }
        return allocations
    }

    private func preferredExplorationSource(
        excluding used: Set<RecommendationSource>,
        among candidates: [RecommendationSource],
        preferences: PreferenceSnapshot
    ) -> RecommendationSource? {
        let prefersAnime = preferences.allTags.contains { tag in
            ["anime", "manga", "genshin", "vocaloid", "二次元", "动漫", "插画", "原神", "崩坏"]
                .contains { tag.contains($0) }
        }
        let order: [RecommendationSource]
        if candidates.first?.isStatic == true {
            order = prefersAnime
                ? [.pixiv, .wallhaven, .konachan, .fourK]
                : [.wallhaven, .fourK, .pixiv, .konachan]
        } else {
            order = [.workshop, .dongtai, .motionBG, .liveWallpapers4Free]
        }
        return order.first { candidates.contains($0) && !used.contains($0) }
    }

    /// 汇总所有已返回源的候选，按配额交错穿插（相关性高的靠前，同时避免同源连排）。
    private func assembleCandidatePool(
        from buckets: [SourceBucket],
        preferences: PreferenceSnapshot,
        limit: Int
    ) -> [GuessYouLikeItem] {
        let sortedBuckets = buckets.sorted { lhs, rhs in
            if lhs.quota != rhs.quota { return lhs.quota > rhs.quota }
            return preferences.sourceScore(for: lhs.source) > preferences.sourceScore(for: rhs.source)
        }

        var queues: [[GuessYouLikeItem]] = sortedBuckets.map { bucket in
            filteredCandidates(from: bucket.items, preferences: preferences)
        }

        var pool: [GuessYouLikeItem] = []
        var seen = Set<String>()

        func appendIfUnique(_ item: GuessYouLikeItem) -> Bool {
            guard pool.count < limit else { return false }
            guard seen.insert(item.deduplicationKey).inserted else { return false }
            pool.append(item)
            return true
        }

        // 第一轮：严格按每个源的配额轮询取样（保持各源内按相关性排序）
        var remainingQuotas = sortedBuckets.map(\.quota)
        var progressed = true
        while progressed && pool.count < limit {
            progressed = false
            for idx in queues.indices where remainingQuotas[idx] > 0 && !queues[idx].isEmpty {
                let item = queues[idx].removeFirst()
                if appendIfUnique(item) {
                    remainingQuotas[idx] -= 1
                    progressed = true
                }
            }
        }

        // 第二轮：将各源剩余优质候选补入池子（供「换一批」秒切），同样按源轮询避免扎堆
        progressed = true
        while progressed && pool.count < limit {
            progressed = false
            for idx in queues.indices where !queues[idx].isEmpty && pool.count < limit {
                let item = queues[idx].removeFirst()
                if appendIfUnique(item) {
                    progressed = true
                }
            }
        }

        return pool
    }

    /// 从候选池挑出本轮展示的 12 张，优先未近期看过的，且按源交错排列。
    private func selectNextDisplayBatch(
        from pool: [GuessYouLikeItem],
        preferences: PreferenceSnapshot,
        count: Int
    ) -> [GuessYouLikeItem] {
        guard !pool.isEmpty else { return [] }

        let shownSet = Set(recentlyShownKeys)
        let unseen = pool.filter { !shownSet.contains($0.deduplicationKey) }
        let seenFallback = pool.filter { shownSet.contains($0.deduplicationKey) }

        var selected: [GuessYouLikeItem] = []
        var usedKeys = Set<String>()

        for item in unseen + seenFallback {
            guard selected.count < count else { break }
            guard usedKeys.insert(item.deduplicationKey).inserted else { continue }
            selected.append(item)
        }

        // 记录已展示键，确保下次「换一批」自动避重
        for item in selected {
            recentlyShownKeys.append(item.deduplicationKey)
        }
        if recentlyShownKeys.count > maxRecentlyShown {
            recentlyShownKeys.removeFirst(recentlyShownKeys.count - maxRecentlyShown)
        }

        return interleaveBySource(selected)
    }

    /// 轻微交错不同来源卡片，让前排视觉更丰富，同时保留高相关项靠前。
    private func interleaveBySource(_ items: [GuessYouLikeItem]) -> [GuessYouLikeItem] {
        guard items.count > 2 else { return items }
        var remaining = items
        var ordered: [GuessYouLikeItem] = []
        ordered.reserveCapacity(items.count)

        while !remaining.isEmpty {
            if let lastSource = ordered.last?.sourceName,
               let nextIndex = remaining.firstIndex(where: { $0.sourceName != lastSource }) {
                ordered.append(remaining.remove(at: nextIndex))
            } else {
                ordered.append(remaining.removeFirst())
            }
        }
        return ordered
    }

    private func filteredCandidates(
        from items: [GuessYouLikeItem],
        preferences: PreferenceSnapshot
    ) -> [GuessYouLikeItem] {
        items.filter { item in
            guard !item.previewCandidateURLs.isEmpty else { return false }
            return !preferences.isAlreadyOwned(item)
        }
    }

    private func mergeUnique(_ base: [GuessYouLikeItem], _ extra: [GuessYouLikeItem], limit: Int) -> [GuessYouLikeItem] {
        var merged: [GuessYouLikeItem] = []
        var seen = Set<String>()
        for item in base + extra {
            guard merged.count < limit else { break }
            guard seen.insert(item.deduplicationKey).inserted else { continue }
            merged.append(item)
        }
        return merged
    }

    // MARK: - 偏好画像（以下载内容为核心）

    private struct SeedReference: Sendable {
        let id: String
        let label: String
    }

    private struct PreferenceSnapshot: Sendable {
        let fingerprint: String
        let enabledSources: [RecommendationSource]
        let downloadCount: Int
        let hasPersonalSignals: Bool
        let summaryText: String?

        let allTags: [String]
        let staticTags: [String]
        let videoTags: [String]
        let asciiTags: [String]
        let cjkTags: [String]
        let workshopSearchKeywords: [String]
        let sourceScores: [RecommendationSource: Double]

        let wallhavenCategoryMask: String
        let wallhavenPurityMask: String
        let wallhavenAPIKey: String?
        let wallhavenSeeds: [SeedReference]
        let pixivSeeds: [SeedReference]
        let pixivAuthorIDs: [SeedReference]
        let workshopAuthorIDs: [SeedReference]

        let excludedIDs: Set<String>
        let excludedURLs: Set<String>
        let excludedTitles: Set<String>

        func sourceScore(for source: RecommendationSource) -> Double {
            sourceScores[source, default: 0]
        }

        func isAlreadyOwned(_ item: GuessYouLikeItem) -> Bool {
            let normalizedID = item.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalizedID.isEmpty && excludedIDs.contains(normalizedID) {
                return true
            }
            if excludedIDs.contains("workshop_\(normalizedID)") || excludedIDs.contains("pixiv_\(normalizedID)") {
                return true
            }
            if let wpID = item.wallpaperPayload?.id.lowercased(), excludedIDs.contains(wpID) {
                return true
            }
            if let mediaID = item.mediaPayload?.id.lowercased(), excludedIDs.contains(mediaID) {
                return true
            }
            let normalizedDest = item.destination.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalizedDest.isEmpty && excludedURLs.contains(normalizedDest) {
                return true
            }
            let normalizedTitle = GuessYouLikeService.normalizedTitleKey(item.title)
            if normalizedTitle.count >= 6 && excludedTitles.contains(normalizedTitle) {
                return true
            }
            return false
        }
    }

    private func makePreferenceSnapshot() -> PreferenceSnapshot {
        let wallpaperEnabled = ModuleAvailability.shared.wallpaperEnabled
        let mediaEnabled = ModuleAvailability.shared.mediaEnabled
        var enabledSources: [RecommendationSource] = []
        if wallpaperEnabled {
            enabledSources.append(contentsOf: [.wallhaven, .fourK, .konachan, .pixiv])
        }
        if mediaEnabled {
            enabledSources.append(contentsOf: [.workshop, .motionBG, .dongtai, .liveWallpapers4Free])
        }

        let downloadedWallpapers = WallpaperLibraryService.shared.downloadedWallpapers
        let favoriteWallpapers = WallpaperLibraryService.shared.favoriteRecords.filter(\.isActive)
        let downloadedMedia = MediaLibraryService.shared.downloadedItems
        let favoriteMedia = MediaLibraryService.shared.favoriteRecords.filter(\.isActive)
        let recentMedia = Array(MediaLibraryService.shared.recentItems.prefix(15))
        let favoriteAnimes = Array(AnimeFavoriteStore.shared.favorites.values)

        let totalDownloads = downloadedWallpapers.count + downloadedMedia.count

        // 构建轻量库指纹（下载/收藏有增删或最新下载变化时自动失效旧池）
        let latestWpDL = downloadedWallpapers
            .max(by: { $0.downloadedAt < $1.downloadedAt })
            .map { "\($0.id):\(Int($0.downloadedAt.timeIntervalSince1970))" } ?? "none"
        let latestMediaDL = downloadedMedia
            .max(by: { $0.downloadedAt < $1.downloadedAt })
            .map { "\($0.id):\(Int($0.downloadedAt.timeIntervalSince1970))" } ?? "none"
        let fingerprint = [
            "w\(wallpaperEnabled ? 1 : 0)",
            "m\(mediaEnabled ? 1 : 0)",
            "wd\(downloadedWallpapers.count):\(latestWpDL)",
            "wf\(favoriteWallpapers.count)",
            "md\(downloadedMedia.count):\(latestMediaDL)",
            "mf\(favoriteMedia.count)"
        ].joined(separator: "|")

        var allScores: [String: Double] = [:]
        var staticScores: [String: Double] = [:]
        var videoScores: [String: Double] = [:]
        var workshopKeywordScores: [String: Double] = [:]
        var sourceScores: [RecommendationSource: Double] = [:]
        var wallhavenCategoryScores: [String: Double] = [:]
        var wallhavenPurityScores: [String: Double] = [:]

        var wallhavenSeeds: [SeedReference] = []
        var wallhavenSeedSet = Set<String>()
        var pixivSeeds: [SeedReference] = []
        var pixivSeedSet = Set<String>()
        var pixivAuthors: [SeedReference] = []
        var pixivAuthorSet = Set<String>()
        var workshopAuthors: [SeedReference] = []
        var workshopAuthorSet = Set<String>()

        var excludedIDs = Set<String>()
        var excludedURLs = Set<String>()
        var excludedTitles = Set<String>()

        func addTerm(_ raw: String?, weight: Double, toStatic: Bool, toVideo: Bool, toWorkshopKeyword: Bool = false) {
            guard let term = normalizedPreferenceTerm(raw) else { return }
            allScores[term, default: 0] += weight
            if toStatic { staticScores[term, default: 0] += weight }
            if toVideo { videoScores[term, default: 0] += weight }
            if toWorkshopKeyword { workshopKeywordScores[term, default: 0] += weight }
        }

        func recordExcludedWallpaper(_ wallpaper: Wallpaper) {
            let idLower = wallpaper.id.lowercased()
            excludedIDs.insert(idLower)
            if idLower.hasPrefix("pixiv_") {
                excludedIDs.insert(String(idLower.dropFirst("pixiv_".count)))
            }
            if idLower.hasPrefix("konachan_") {
                excludedIDs.insert(String(idLower.dropFirst("konachan_".count)))
            }
            let urlLower = wallpaper.url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !urlLower.isEmpty { excludedURLs.insert(urlLower) }
            if let title = wallpaper.title {
                let key = Self.normalizedTitleKey(title)
                if key.count >= 6 { excludedTitles.insert(key) }
            }
        }

        func recordExcludedMedia(_ item: MediaItem) {
            let idLower = item.id.lowercased()
            excludedIDs.insert(idLower)
            excludedIDs.insert(item.slug.lowercased())
            if idLower.hasPrefix("workshop_") {
                excludedIDs.insert(String(idLower.dropFirst("workshop_".count)))
            }
            let urlLower = item.pageURL.absoluteString.lowercased()
            if !urlLower.isEmpty { excludedURLs.insert(urlLower) }
            let key = Self.normalizedTitleKey(item.title)
            if key.count >= 6 { excludedTitles.insert(key) }
        }

        func ingestWallpaper(_ wallpaper: Wallpaper, weight: Double, isDownloaded: Bool) {
            recordExcludedWallpaper(wallpaper)

            let source = wallpaperRecommendationSource(wallpaper)
            if let source {
                sourceScores[source, default: 0] += weight
            }

            // 标签特征
            addTerm(wallpaper.primaryTagName, weight: weight * 1.1, toStatic: true, toVideo: false)
            addTerm(wallpaper.category, weight: weight * 0.65, toStatic: true, toVideo: false)
            for tag in (wallpaper.tags ?? []).prefix(8) {
                addTerm(tag.name, weight: weight * 0.75, toStatic: true, toVideo: false)
            }

            // 标题实体词（Pixiv / 4K / 本地导入常带作品名）
            if let title = wallpaper.title, !title.isEmpty {
                for keyword in extractTitleKeywords(from: title) {
                    addTerm(keyword, weight: weight * 0.6, toStatic: true, toVideo: false)
                }
            }

            // Wallhaven 维度与官方相似种子
            if source == .wallhaven {
                wallhavenCategoryScores[wallpaper.category.lowercased(), default: 0] += weight
                wallhavenPurityScores[wallpaper.purity.lowercased(), default: 0] += weight
                if isDownloaded, Self.isValidWallhavenID(wallpaper.id), wallhavenSeedSet.insert(wallpaper.id).inserted {
                    let label = wallpaper.primaryTagName ?? wallpaper.title ?? wallpaper.categoryDisplayName
                    wallhavenSeeds.append(SeedReference(id: wallpaper.id, label: label))
                }
            }

            // Pixiv 相似作品种子 & 作者种子
            if source == .pixiv {
                let rawID = wallpaper.id.replacingOccurrences(of: "pixiv_", with: "")
                if isDownloaded, !rawID.isEmpty, rawID.allSatisfy(\.isNumber), pixivSeedSet.insert(rawID).inserted {
                    let label = wallpaper.title ?? wallpaper.primaryTagName ?? "Pixiv"
                    pixivSeeds.append(SeedReference(id: rawID, label: label))
                }
                if let authorID = wallpaper.pixivAuthorID,
                   !authorID.isEmpty,
                   authorID.allSatisfy(\.isNumber),
                   pixivAuthorSet.insert(authorID).inserted {
                    let name = wallpaper.uploader?.username ?? authorID
                    pixivAuthors.append(SeedReference(id: authorID, label: name))
                }
            }
        }

        func ingestMedia(_ item: MediaItem, weight: Double, isDownloaded: Bool) {
            recordExcludedMedia(item)

            let source = mediaRecommendationSource(item)
            if let source {
                sourceScores[source, default: 0] += weight
            }

            let isWorkshop = source == .workshop
            addTerm(item.collectionTitle, weight: weight * 0.85, toStatic: false, toVideo: true, toWorkshopKeyword: isWorkshop)
            for tag in item.tags.prefix(8) {
                addTerm(tag, weight: weight * 0.95, toStatic: false, toVideo: true, toWorkshopKeyword: isWorkshop)
            }
            for keyword in extractTitleKeywords(from: item.title) {
                addTerm(keyword, weight: weight * 0.7, toStatic: false, toVideo: true, toWorkshopKeyword: isWorkshop)
            }

            // Workshop 作者种子
            if isDownloaded,
               isWorkshop,
               let steamID = item.authorSteamID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !steamID.isEmpty,
               steamID.allSatisfy(\.isNumber),
               workshopAuthorSet.insert(steamID).inserted {
                let authorLabel = item.authorName?.trimmingCharacters(in: .whitespacesAndNewlines)
                workshopAuthors.append(SeedReference(
                    id: steamID,
                    label: (authorLabel?.isEmpty == false ? authorLabel! : item.title)
                ))
            }
        }

        // 1. 下载记录（绝对核心，按最新下载优先排序 + 指数时间衰减）
        let sortedWpDownloads = downloadedWallpapers.sorted { $0.downloadedAt > $1.downloadedAt }
        for record in sortedWpDownloads.prefix(80) {
            let decay = recencyMultiplier(for: record.downloadedAt)
            ingestWallpaper(record.wallpaper, weight: 8.0 * decay, isDownloaded: true)
        }

        let sortedMediaDownloads = downloadedMedia.sorted { $0.downloadedAt > $1.downloadedAt }
        for record in sortedMediaDownloads.prefix(80) {
            let decay = recencyMultiplier(for: record.downloadedAt)
            ingestMedia(record.item, weight: 8.0 * decay, isDownloaded: true)
        }

        // 2. 收藏记录（辅助信号）
        for record in favoriteWallpapers.prefix(50) {
            ingestWallpaper(record.wallpaper, weight: 3.2, isDownloaded: false)
        }
        for record in favoriteMedia.prefix(50) {
            ingestMedia(record.item, weight: 3.2, isDownloaded: false)
        }

        // 3. 最近浏览（弱信号）
        for item in recentMedia {
            ingestMedia(item, weight: 0.6, isDownloaded: false)
        }

        // 4. 追番收藏（仅作弱补充，不淹没壁纸下载偏好）
        let animeWeight = totalDownloads == 0 ? 2.0 : 0.8
        for anime in favoriteAnimes.prefix(15) {
            for tag in anime.tags.prefix(4) {
                addTerm(tag, weight: animeWeight, toStatic: true, toVideo: true)
            }
        }

        let rankedAll = rankedTerms(allScores, limit: 16)
        let rankedStatic = rankedTerms(staticScores, limit: 12)
        let rankedVideo = rankedTerms(videoScores, limit: 12)
        let rankedWorkshop = rankedTerms(workshopKeywordScores, limit: 10)

        let asciiTags = rankedAll.filter { Self.isASCIIQueryTerm($0) }
        let cjkTags = rankedAll.filter { Self.containsCJK($0) }

        let savedAPIKey = defaults.string(forKey: "wallhaven_api_key")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let wallhavenAPIKey = (savedAPIKey?.isEmpty == false) ? savedAPIKey : nil

        let hasPersonalSignals = totalDownloads > 0 || !favoriteWallpapers.isEmpty || !favoriteMedia.isEmpty

        let summaryText = buildProfileSummary(
            downloadCount: totalDownloads,
            favoriteCount: favoriteWallpapers.count + favoriteMedia.count,
            topTags: rankedAll,
            sourceScores: sourceScores
        )

        return PreferenceSnapshot(
            fingerprint: fingerprint,
            enabledSources: enabledSources,
            downloadCount: totalDownloads,
            hasPersonalSignals: hasPersonalSignals,
            summaryText: summaryText,
            allTags: rankedAll,
            staticTags: rankedStatic,
            videoTags: rankedVideo,
            asciiTags: asciiTags,
            cjkTags: cjkTags,
            workshopSearchKeywords: rankedWorkshop,
            sourceScores: sourceScores,
            wallhavenCategoryMask: wallhavenCategoryMask(from: wallhavenCategoryScores),
            wallhavenPurityMask: wallhavenPurityMask(from: wallhavenPurityScores, hasAPIKey: wallhavenAPIKey != nil),
            wallhavenAPIKey: wallhavenAPIKey,
            wallhavenSeeds: Array(wallhavenSeeds.prefix(10)),
            pixivSeeds: Array(pixivSeeds.prefix(10)),
            pixivAuthorIDs: Array(pixivAuthors.prefix(6)),
            workshopAuthorIDs: Array(workshopAuthors.prefix(6)),
            excludedIDs: excludedIDs,
            excludedURLs: excludedURLs,
            excludedTitles: excludedTitles
        )
    }

    private func buildProfileSummary(
        downloadCount: Int,
        favoriteCount: Int,
        topTags: [String],
        sourceScores: [RecommendationSource: Double]
    ) -> String? {
        guard downloadCount > 0 || favoriteCount > 0 else { return nil }

        let displayTags = topTags
            .filter { !Self.isGenericDisplayTag($0) }
            .prefix(2)
            .map { Self.displayTagLabel($0) }

        let topSourceName = sourceScores
            .sorted { $0.value > $1.value }
            .first?.key.displayName

        let basis: String
        if downloadCount > 0 {
            basis = "基于你下载的 \(downloadCount) 项内容"
        } else {
            basis = "基于你的 \(favoriteCount) 项收藏"
        }

        if !displayTags.isEmpty {
            return "\(basis) · 偏好 \(displayTags.joined(separator: " / "))"
        }
        if let topSourceName {
            return "\(basis) · 偏好 \(topSourceName)"
        }
        return basis
    }

    private func recencyMultiplier(for date: Date) -> Double {
        let days = max(0, Date().timeIntervalSince(date) / 86_400)
        if days <= 7 { return 1.8 }
        if days <= 30 { return 1.35 }
        if days <= 90 { return 1.0 }
        return 0.65
    }

    private func rankedTerms(_ scores: [String: Double], limit: Int) -> [String] {
        scores.sorted {
            if $0.value == $1.value { return $0.key < $1.key }
            return $0.value > $1.value
        }
        .prefix(limit)
        .map(\.key)
    }

    private func normalizedPreferenceTerm(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !text.isEmpty else {
            return nil
        }
        text = text.replacingOccurrences(of: "_", with: " ")
        text = text.replacingOccurrences(of: "-", with: " ")
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        for suffix in [" live wallpapers", " live wallpaper", " wallpapers", " wallpaper", " 动态壁纸", " 壁纸"] where text.hasSuffix(suffix) {
            text.removeLast(suffix.count)
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard text.count >= 2, text.count <= 32 else { return nil }
        // 过滤纯数字或分辨率
        if text.allSatisfy({ $0.isNumber || $0 == "x" || $0 == " " || $0 == "." }) {
            return nil
        }
        let ignored: Set<String> = [
            "", "wallpaper", "wallpapers", "live", "video", "dynamic", "scene", "web",
            "sfw", "nsfw", "sketchy", "general", "everyone", "questionable", "mature",
            "approved", "unspecified", "other", "none", "unknown", "hd", "fhd", "uhd",
            "2k", "4k", "8k", "60fps", "30fps", "1440p", "1080p", "2160p",
            "motionbg", "motionbgs", "wallsflow", "livewallpapers4free", "dongtai", "wallhaven", "pixelvault",
            "wallpaper engine", "steam", "desktop", "background", "audio responsive",
            "customizable", "clock", "music", "original", "illustration", "digital art", "art"
        ]
        return ignored.contains(text) ? nil : text
    }

    /// 从标题中提取有辨识度的主题短语/实体词（去括号标注、去分辨率、保留中英日关键词）。
    private func extractTitleKeywords(from title: String) -> [String] {
        var cleaned = title
        // 移除 [4K] / (60FPS) / 【4K】 等噪点括注，但保留中文作品名括号内文字若非画质词
        cleaned = cleaned.replacingOccurrences(
            of: #"[\[\(【（]\s*(?:4k|8k|2k|hd|uhd|fhd|60\s*fps|30\s*fps|120\s*fps|audio|music|clock|live|4k\s*60fps|ultrawide|portrait|vertical|mobile|1080p|1440p|2160p|3840x2160|2560x1440|1920x1080)[^\]\)】）]*[\]\)】）]"#,
            with: " ",
            options: [.regularExpression, .caseInsensitive]
        )

        let separators = CharacterSet(charactersIn: "|/\\-_·—•:,，、!！?？【】[]()（）《》「」『』~～+")
        let segments = cleaned.components(separatedBy: separators)

        var results: [String] = []
        var seen = Set<String>()
        for segment in segments {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            // 若整段较短（1~3 个英文词或 ≤10 个中文字符），直接作为主题词
            let wordCount = trimmed.split(separator: " ").count
            if Self.containsCJK(trimmed) {
                if trimmed.count >= 2 && trimmed.count <= 10,
                   let term = normalizedPreferenceTerm(trimmed),
                   seen.insert(term).inserted {
                    results.append(term)
                }
            } else if wordCount <= 2, trimmed.count >= 3, trimmed.count <= 24 {
                if let term = normalizedPreferenceTerm(trimmed), seen.insert(term).inserted {
                    results.append(term)
                }
            } else {
                // 长英文标题拆成单词，取有辨识度的词
                for word in trimmed.split(separator: " ").map(String.init) where word.count >= 4 {
                    if let term = normalizedPreferenceTerm(word),
                       !Self.englishStopWords.contains(term),
                       seen.insert(term).inserted {
                        results.append(term)
                    }
                    if results.count >= 4 { break }
                }
            }
            if results.count >= 4 { break }
        }
        return results
    }

    private static let englishStopWords: Set<String> = [
        "the", "and", "with", "from", "that", "this", "into", "over", "under", "your",
        "very", "just", "more", "best", "free", "full", "screen", "theme", "animated",
        "loop", "looped", "perfect", "beautiful", "cute", "cool", "epic", "amazing",
        "girl", "girls", "woman", "women", "boy", "boys", "man", "person", "people",
        "version", "edit", "edition", "remake", "v1", "v2", "v3", "part"
    ]

    private nonisolated static func isValidWallhavenID(_ id: String) -> Bool {
        guard (5...7).contains(id.count) else { return false }
        return id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
    }

    private nonisolated static func isASCIIQueryTerm(_ term: String) -> Bool {
        term.unicodeScalars.allSatisfy { $0.isASCII }
    }

    private nonisolated static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
    }

    private nonisolated static func isGenericDisplayTag(_ tag: String) -> Bool {
        ["people", "general", "girls", "girl", "woman", "man", "portrait", "landscape"].contains(tag)
    }

    private nonisolated static func displayTagLabel(_ tag: String) -> String {
        if containsCJK(tag) { return tag }
        return tag.split(separator: " ").map { $0.capitalized }.joined(separator: " ")
    }

    private nonisolated static func normalizedTitleKey(_ raw: String) -> String {
        raw.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    private nonisolated static func shortLabel(_ raw: String, maxLength: Int = 10) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength else { return trimmed }
        return String(trimmed.prefix(maxLength)) + "…"
    }

    private func mappedValue<T>(for tags: [String], candidates: [(String, T)]) -> T? {
        for tag in tags {
            let normalized = tag.lowercased()
            if let direct = candidates.first(where: { $0.0 == normalized }) {
                return direct.1
            }
            if let fuzzy = candidates.first(where: { normalized.contains($0.0) }) {
                return fuzzy.1
            }
        }
        return nil
    }

    private func wallhavenCategoryMask(from scores: [String: Double]) -> String {
        guard let topScore = scores.values.max(), topScore > 0 else { return "111" }
        let threshold = max(1, topScore * 0.4)
        let general = scores["general", default: 0] >= threshold
        let anime = scores["anime", default: 0] >= threshold
        let people = scores["people", default: 0] >= threshold
        let mask = "\(general ? 1 : 0)\(anime ? 1 : 0)\(people ? 1 : 0)"
        return mask == "000" ? "111" : mask
    }

    private func wallhavenPurityMask(from scores: [String: Double], hasAPIKey: Bool) -> String {
        guard let topScore = scores.values.max(), topScore > 0 else { return "100" }
        let sketchyPreferred = scores["sketchy", default: 0] >= topScore * 0.45
        // 只有用户自身已配置 API Key 且确实常下 NSFW 时，才保留不越权的推荐范围；默认不推 NSFW
        _ = hasAPIKey
        return sketchyPreferred ? "110" : "100"
    }

    private func wallpaperRecommendationSource(_ wallpaper: Wallpaper) -> RecommendationSource? {
        let idLower = wallpaper.id.lowercased()
        if idLower.hasPrefix("local_") { return nil }
        let source = (wallpaper.source ?? "").lowercased()
        if source == "pixiv" || idLower.hasPrefix("pixiv_") { return .pixiv }
        if source == "konachan" || idLower.hasPrefix("konachan_") { return .konachan }
        if source.contains("4k") || idLower.hasPrefix("4k_") { return .fourK }
        return .wallhaven
    }

    private func mediaRecommendationSource(_ item: MediaItem) -> RecommendationSource? {
        let idLower = item.id.lowercased()
        if idLower.hasPrefix("local_") { return nil }
        let source = "\(item.sourceName) \(item.id) \(item.pageURL.host ?? "")".lowercased()
        if source.contains("livewallpapers4free") || idLower.hasPrefix("lw4f_") { return .liveWallpapers4Free }
        if source.contains("wallsflow") || source.contains("wf_") { return .wallsflow }
        if source.contains("dongtai") || idLower.hasPrefix("col_") || idLower.hasPrefix("exc_") { return .dongtai }
        if source.contains("wallpaper engine") || source.contains("workshop") || source.contains("steamcommunity") {
            return .workshop
        }
        return .motionBG
    }

    // MARK: - 统一源分发

    private func fetchSource(
        _ source: RecommendationSource,
        count: Int,
        preferences: PreferenceSnapshot
    ) async -> [GuessYouLikeItem] {
        switch source {
        case .wallhaven:
            return await fetchWallhaven(count: count, preferences: preferences)
        case .fourK:
            return await fetch4K(count: count, preferences: preferences)
        case .konachan:
            return await fetchKonachan(count: count, preferences: preferences)
        case .pixiv:
            return await fetchPixiv(count: count, preferences: preferences)
        case .workshop:
            return await fetchWorkshop(count: count, preferences: preferences)
        case .motionBG:
            return await fetchMotionBG(count: count, preferences: preferences)
        case .dongtai:
            return await fetchDongTai(count: count, preferences: preferences)
        case .liveWallpapers4Free:
            return await fetchLiveWallpapers4Free(count: count, preferences: preferences)
        case .wallsflow:
            return await fetchWallsflow(count: count, preferences: preferences)
        }
    }

    // MARK: - 1. Wallhaven（优先官方 like:<seedID> 相似召回，次选单标签精准检索，最多 1 次回退）

    private func fetchWallhaven(count: Int, preferences: PreferenceSnapshot) async -> [GuessYouLikeItem] {
        guard count > 0 else { return [] }
        do {
            // 策略 A：用户下载过 Wallhaven 壁纸 → 直接用官方 like:<id> 视觉/标签相似检索！
            if let seed = preferences.wallhavenSeeds.prefix(6).randomElement() {
                var likeParams = WallhavenAPI.SearchParameters(
                    categories: "111",
                    purity: preferences.wallhavenPurityMask,
                    sorting: "relevance",
                    order: "desc"
                )
                likeParams.perPage = max(count * 2, 16)
                likeParams.page = 1
                likeParams.query = "like:\(seed.id)"

                let similar = try await fetchWallhavenList(likeParams, preferences: preferences)
                if !similar.isEmpty {
                    let reason = "与你下载的「\(Self.shortLabel(seed.label))」相似"
                    return similar.prefix(count).map { makeWallpaperCard($0, source: .wallhaven, reason: reason) }
                }
            }

            // 策略 B：用单个最高频英文标签检索（不再叠加 colors+ratios 导致 0 结果 5 连请求）
            let usefulASCIITags = (preferences.staticTags + preferences.asciiTags)
                .filter { Self.isASCIIQueryTerm($0) && isUsefulWallhavenTag($0) }
            let chosenTag = usefulASCIITags.prefix(4).randomElement()

            var params = WallhavenAPI.SearchParameters(
                categories: preferences.wallhavenCategoryMask,
                purity: preferences.wallhavenPurityMask,
                sorting: chosenTag != nil ? "favorites" : ["toplist", "favorites"].randomElement()!,
                order: "desc",
                topRange: "1M"
            )
            params.perPage = max(count * 2, 16)
            params.page = Int.random(in: 1...2)
            params.query = chosenTag ?? ""

            var list = try await fetchWallhavenList(params, preferences: preferences)
            var reason: String? = chosenTag.map { "常下 · \(Self.displayTagLabel($0))" }

            // 最多 1 次轻量兜底：放宽 query 和 page=1
            if list.isEmpty && !params.query.isEmpty {
                params.query = ""
                params.page = 1
                params.sorting = "toplist"
                list = try await fetchWallhavenList(params, preferences: preferences)
                reason = preferences.hasPersonalSignals ? "WallHaven 精选匹配" : "热门精选"
            }

            return list.shuffled().prefix(count).map { makeWallpaperCard($0, source: .wallhaven, reason: reason) }
        } catch {
            AppLogger.warn(.wallpaper, "[GYL] Wallhaven fetch failed", metadata: ["error": error.localizedDescription])
            return []
        }
    }

    private func fetchWallhavenList(
        _ params: WallhavenAPI.SearchParameters,
        preferences: PreferenceSnapshot
    ) async throws -> [Wallpaper] {
        guard let url = WallhavenAPI.url(for: .search(params), apiKey: preferences.wallhavenAPIKey) else { return [] }
        let headers = WallhavenAPI.authenticationHeaders(apiKey: preferences.wallhavenAPIKey)
        let resp: WallpaperSearchResponse = try await NetworkService.shared.fetch(
            WallpaperSearchResponse.self,
            from: url,
            headers: headers
        )
        return resp.data.filter { !preferences.excludedIDs.contains($0.id.lowercased()) }
    }

    private func isUsefulWallhavenTag(_ tag: String) -> Bool {
        let noisyTerms: Set<String> = [
            "art", "digital art", "illustration", "background", "desktop",
            "hd", "4k", "8k", "girl", "girls", "woman", "women", "man",
            "person", "people", "cute", "beautiful", "wallhaven", "anime", "general"
        ]
        guard tag.count >= 3, !noisyTerms.contains(tag) else { return false }
        return !tag.contains("wallpaper")
    }

    // MARK: - 2. Pixiv（官方 relatedIllusts 相似推荐 + 偏好标签检索 + 排行兜底）

    private func fetchPixiv(count: Int, preferences: PreferenceSnapshot) async -> [GuessYouLikeItem] {
        guard count > 0 else { return [] }
        do {
            // 策略 A：用户下载过 Pixiv 插画 → 调用 Pixiv 官方相关推荐 API！
            if let seed = preferences.pixivSeeds.prefix(6).randomElement() {
                let related = try await PixivService.shared.relatedIllusts(id: seed.id, limit: max(count * 2, 16))
                let wallpapers = related
                    .filter { $0.xRestrict == 0 && !$0.isMasked }
                    .map { $0.toWallpaper() }
                    .filter { !preferences.excludedIDs.contains($0.id.lowercased()) }
                if !wallpapers.isEmpty {
                    let reason = "与你下载的「\(Self.shortLabel(seed.label))」相似"
                    return wallpapers.prefix(count).map { makeWallpaperCard($0, source: .pixiv, reason: reason) }
                }
            }

            // 策略 B：用用户高频中/日/英标签直接搜索 Pixiv
            let candidateTags = preferences.cjkTags + preferences.staticTags
            if let tag = candidateTags.prefix(4).randomElement() {
                let (resp, _) = try await PixivService.shared.search(
                    word: tag,
                    page: 1,
                    sort: "popular_d",
                    mode: "safe",
                    workType: .illust
                )
                let filtered = resp.data.filter { !preferences.excludedIDs.contains($0.id.lowercased()) }
                if !filtered.isEmpty {
                    let reason = "常下 · \(Self.displayTagLabel(tag))"
                    return filtered.prefix(count).map { makeWallpaperCard($0, source: .pixiv, reason: reason) }
                }
            }

            // 策略 C：兜底日榜/周榜插画
            let mode = ["daily", "weekly"].randomElement() ?? "daily"
            let resp = try await PixivService.shared.ranking(mode: mode, page: 1, content: "illust")
            let filtered = resp.data.filter { !preferences.excludedIDs.contains($0.id.lowercased()) }
            return filtered.shuffled().prefix(count).map {
                makeWallpaperCard($0, source: .pixiv, reason: "Pixiv 热门插画")
            }
        } catch {
            AppLogger.warn(.wallpaper, "[GYL] Pixiv fetch failed", metadata: ["error": error.localizedDescription])
            return []
        }
    }

    // MARK: - 3. Konachan（二次元高分标签检索）

    private func fetchKonachan(count: Int, preferences: PreferenceSnapshot) async -> [GuessYouLikeItem] {
        guard count > 0 else { return [] }
        do {
            let asciiCandidates = (preferences.staticTags + preferences.asciiTags)
                .filter { Self.isASCIIQueryTerm($0) && !$0.contains(" ") && $0.count >= 3 }
            let chosenTag = asciiCandidates.prefix(4).randomElement() ?? ""
            let page = chosenTag.isEmpty ? Int.random(in: 1...3) : 1

            var resp = try await KonachanService.shared.search(
                query: chosenTag,
                page: page,
                perPage: max(count * 2, 16),
                purity: .safeOnly,
                sorting: .score
            )
            var reason: String? = chosenTag.isEmpty ? "Konachan 高分精选" : "常下 · \(Self.displayTagLabel(chosenTag))"

            if resp.data.isEmpty && !chosenTag.isEmpty {
                resp = try await KonachanService.shared.search(
                    query: "",
                    page: Int.random(in: 1...3),
                    perPage: max(count * 2, 16),
                    purity: .safeOnly,
                    sorting: .score
                )
                reason = "Konachan 高分精选"
            }

            let filtered = resp.data.filter { !preferences.excludedIDs.contains($0.id.lowercased()) }
            return filtered.shuffled().prefix(count).map { makeWallpaperCard($0, source: .konachan, reason: reason) }
        } catch {
            AppLogger.warn(.wallpaper, "[GYL] Konachan fetch failed", metadata: ["error": error.localizedDescription])
            return []
        }
    }

    // MARK: - 4. 4K Wallpapers (PixelVault)

    private func fetch4K(count: Int, preferences: PreferenceSnapshot) async -> [GuessYouLikeItem] {
        guard count > 0 else { return [] }
        do {
            let list: [Wallpaper]
            let reason: String?
            if let cat = fourKCategoryID(for: preferences) {
                let resp = try await FourKWallpapersService.shared.fetchCategory(cat, page: Int.random(in: 1...2))
                list = resp.data
                reason = "偏好分类 · \(Self.displayTagLabel(cat))"
            } else if let keyword = preferences.asciiTags.first(where: { isUsefulWallhavenTag($0) }) {
                let resp = try await FourKWallpapersService.shared.search(query: keyword, page: 1)
                if !resp.data.isEmpty {
                    list = resp.data
                    reason = "常下 · \(Self.displayTagLabel(keyword))"
                } else {
                    list = try await FourKWallpapersService.shared.fetchFeatured(limit: count + 6)
                    reason = "PixelVault 精选"
                }
            } else {
                list = try await FourKWallpapersService.shared.fetchFeatured(limit: count + 6)
                reason = "PixelVault 精选"
            }

            let filtered = list.filter { !preferences.excludedIDs.contains($0.id.lowercased()) }
            return filtered.shuffled().prefix(count).map { makeWallpaperCard($0, source: .fourK, reason: reason) }
        } catch {
            AppLogger.warn(.wallpaper, "[GYL] 4K fetch failed", metadata: ["error": error.localizedDescription])
            return []
        }
    }

    private func fourKCategoryID(for preferences: PreferenceSnapshot) -> String? {
        mappedValue(for: preferences.staticTags + preferences.allTags, candidates: [
            ("anime", "anime"), ("二次元", "anime"), ("动漫", "anime"),
            ("nature", "nature"), ("自然", "nature"), ("风景", "nature"),
            ("games", "games"), ("game", "games"), ("游戏", "games"),
            ("fantasy", "fantasy"), ("奇幻", "fantasy"),
            ("space", "space"), ("宇宙", "space"), ("星空", "space"),
            ("car", "cars"), ("cars", "cars"), ("汽车", "cars"),
            ("music", "music"), ("movie", "movies"), ("movies", "movies"),
            ("city", "architecture"), ("architecture", "architecture"), ("城市", "architecture"),
            ("animal", "animals"), ("animals", "animals"), ("猫", "animals"),
            ("dark", "black-dark"), ("black", "black-dark"), ("暗黑", "black-dark"),
            ("technology", "technology"), ("cyberpunk", "sci-fi"), ("sci fi", "sci-fi"),
            ("minimal", "minimal"), ("minimalist", "minimal"), ("极简", "minimal"),
        ])
    }

    // MARK: - 5. Wallpaper Engine (Steam Workshop：同作者 + 单标签/标题词检索，不污染前台状态)

    private func fetchWorkshop(count: Int, preferences: PreferenceSnapshot) async -> [GuessYouLikeItem] {
        guard count > 0 else { return [] }
        do {
            // 策略 A：40% 概率从用户下载过的 Workshop 作者拉同作者作品
            if !preferences.workshopAuthorIDs.isEmpty, Int.random(in: 0..<10) < 4,
               let authorSeed = preferences.workshopAuthorIDs.prefix(5).randomElement() {
                if let authorPage = try? await WorkshopService.shared.fetchByAuthor(steamID: authorSeed.id, page: 1) {
                    let candidates = authorPage.items.filter { item in
                        !preferences.excludedIDs.contains("workshop_\(item.id)")
                            && !preferences.excludedIDs.contains(item.id.lowercased())
                    }
                    if !candidates.isEmpty {
                        let reason = "同作者 · \(Self.shortLabel(authorSeed.label))"
                        return candidates.shuffled().prefix(count).map { makeWorkshopCard($0, reason: reason) }
                    }
                }
            }

            // 策略 B：单标准标签 或 下载标题关键词（绝不传 3 个 requiredtags[] 造成空交集）
            let mappedTags = workshopSingleTags(for: preferences)
            let chosenTag = mappedTags.prefix(3).randomElement()
            let chosenKeyword = preferences.workshopSearchKeywords.prefix(4).randomElement()

            let useKeyword = chosenKeyword != nil && (chosenTag == nil || Bool.random())
            let params: WorkshopSearchParams
            let reason: String?
            if useKeyword, let keyword = chosenKeyword {
                params = WorkshopSearchParams(
                    query: keyword,
                    sortBy: .ranked,
                    page: 1,
                    pageSize: max(count + 6, 14),
                    tags: []
                )
                reason = "常下 · \(Self.displayTagLabel(keyword))"
            } else if let tag = chosenTag {
                params = WorkshopSearchParams(
                    sortBy: .ranked,
                    page: Int.random(in: 1...2),
                    pageSize: max(count + 6, 14),
                    tags: [tag]
                )
                reason = "偏好题材 · \(tag)"
            } else {
                params = WorkshopSearchParams(
                    sortBy: .ranked,
                    page: Int.random(in: 1...2),
                    pageSize: max(count + 6, 14)
                )
                reason = "创意工坊热门"
            }

            var result = try await WorkshopService.shared.searchStateless(params: params)
            var finalReason = reason
            if result.items.isEmpty && (!params.query.isEmpty || !params.tags.isEmpty) {
                let fallbackParams = WorkshopSearchParams(sortBy: .ranked, page: 1, pageSize: max(count + 6, 14))
                result = try await WorkshopService.shared.searchStateless(params: fallbackParams)
                finalReason = "创意工坊热门"
            }

            let filtered = result.items.filter { w in
                !preferences.excludedIDs.contains("workshop_\(w.id)")
                    && !preferences.excludedIDs.contains(w.id.lowercased())
            }
            return filtered.shuffled().prefix(count).map { makeWorkshopCard($0, reason: finalReason) }
        } catch {
            AppLogger.warn(.media, "[GYL] Workshop fetch failed", metadata: ["error": error.localizedDescription])
            return []
        }
    }

    private func workshopSingleTags(for preferences: PreferenceSnapshot) -> [String] {
        let candidates: [(String, String)] = [
            ("anime", "Anime"), ("二次元", "Anime"), ("动漫", "Anime"),
            ("cyberpunk", "Cyberpunk"), ("赛博朋克", "Cyberpunk"),
            ("game", "Game"), ("games", "Game"), ("游戏", "Game"),
            ("fantasy", "Fantasy"), ("奇幻", "Fantasy"),
            ("sci fi", "Sci-Fi"), ("scifi", "Sci-Fi"), ("space", "Sci-Fi"), ("科幻", "Sci-Fi"),
            ("nature", "Nature"), ("风景", "Nature"), ("自然", "Nature"),
            ("landscape", "Landscape"), ("pixel", "Pixel art"),
            ("car", "Vehicle"), ("cars", "Vehicle"),
            ("relax", "Relaxing"), ("rain", "Relaxing"), ("雨", "Relaxing"),
        ]
        var result: [String] = []
        for tag in preferences.videoTags + preferences.allTags {
            if let mapped = mappedValue(for: [tag], candidates: candidates), !result.contains(mapped) {
                result.append(mapped)
            }
        }
        return result
    }

    // MARK: - 6. MotionBG（真正走标签/搜索路由，告别盲拉首页）

    private func fetchMotionBG(count: Int, preferences: PreferenceSnapshot) async -> [GuessYouLikeItem] {
        guard count > 0 else { return [] }
        do {
            let route: MediaRouteSource
            let reason: String?
            if let tag = motionBGTag(for: preferences) {
                route = .tag(tag)
                reason = "偏好标签 · \(Self.displayTagLabel(tag))"
            } else if let keyword = preferences.asciiTags.first(where: { isUsefulWallhavenTag($0) }) {
                route = .search(keyword)
                reason = "常下 · \(Self.displayTagLabel(keyword))"
            } else {
                route = .home
                reason = "MotionBG 热门"
            }

            var page = try await MediaService.shared.fetchPage(source: route)
            var finalReason = reason
            if page.items.isEmpty && route != .home {
                page = try await MediaService.shared.fetchPage(source: .home)
                finalReason = "MotionBG 热门"
            }

            let filtered = page.items.filter { !preferences.excludedIDs.contains($0.id.lowercased()) }
            return filtered.shuffled().prefix(count).map { makeMediaCard($0, source: .motionBG, reason: finalReason) }
        } catch {
            AppLogger.warn(.media, "[GYL] MotionBG fetch failed", metadata: ["error": error.localizedDescription])
            return []
        }
    }

    private func motionBGTag(for preferences: PreferenceSnapshot) -> String? {
        mappedValue(for: preferences.videoTags + preferences.allTags, candidates: [
            ("anime", "anime"), ("二次元", "anime"), ("动漫", "anime"),
            ("nature", "nature"), ("自然", "nature"), ("风景", "nature"),
            ("game", "game"), ("games", "game"), ("游戏", "game"),
            ("cyberpunk", "cyberpunk"), ("赛博朋克", "cyberpunk"),
            ("rain", "rain"), ("雨", "rain"),
            ("dark", "dark"), ("暗黑", "dark"),
            ("fantasy", "fantasy"), ("奇幻", "fantasy"),
            ("space", "space"), ("星空", "space"),
            ("city", "city"), ("城市", "city"),
            ("cars", "cars"), ("car", "cars"),
        ])
    }

    // MARK: - 7. DongTai（本地 JSON 毫秒级检索：支持全分类 + 下载关键词匹配）

    private func fetchDongTai(count: Int, preferences: PreferenceSnapshot) async -> [GuessYouLikeItem] {
        guard count > 0 else { return [] }
        let service = DynamicWallpaperService.shared
        if !service.isDataReady { _ = await service.loadData() }
        guard service.isDataReady else { return [] }

        let categories = dongtaiCategories(for: preferences)
        let keyword = (preferences.cjkTags + preferences.videoTags).first(where: { $0.count >= 2 })

        // 优先尝试关键词匹配（本地查询零耗时）
        if let keyword {
            let keywordParams = DynamicWallpaperSearchParams(
                query: keyword,
                categories: [],
                sortBy: .popular,
                page: 1,
                pageSize: max(count * 2, 16)
            )
            let hit = service.queryItems(params: keywordParams).items
                .filter { !preferences.excludedIDs.contains($0.id.lowercased()) }
            if !hit.isEmpty {
                let reason = "常下 · \(Self.displayTagLabel(keyword))"
                return hit.shuffled().prefix(count).map { makeMediaCard($0, source: .dongtai, reason: reason) }
            }
        }

        let randomSort: DynamicWallpaperSortOption = Bool.random() ? .popular : .newest
        let params = DynamicWallpaperSearchParams(
            categories: categories,
            sortBy: randomSort,
            page: Int.random(in: 1...2),
            pageSize: max(count * 2, 16)
        )
        let result = service.queryItems(params: params)
        let filtered = result.items.filter { !preferences.excludedIDs.contains($0.id.lowercased()) }
        let reason: String? = categories.first.map { "偏好分类 · \($0.title)" } ?? "动态桌面精选"
        return filtered.shuffled().prefix(count).map { makeMediaCard($0, source: .dongtai, reason: reason) }
    }

    private func dongtaiCategories(for preferences: PreferenceSnapshot) -> Set<DynamicWallpaperCategory> {
        let candidates: [(String, DynamicWallpaperCategory)] = [
            ("anime", .anime), ("二次元", .anime), ("动漫", .anime),
            ("game", .game), ("games", .game), ("游戏", .game),
            ("nature", .nature), ("自然", .nature), ("风景", .nature),
            ("animal", .animal), ("animals", .animal), ("萌宠", .animal), ("猫", .animal),
            ("fantasy", .scifi), ("space", .scifi), ("sci fi", .scifi), ("cyberpunk", .scifi), ("科幻", .scifi),
            ("国漫", .chineseFantasy), ("古风", .chineseFantasy), ("仙侠", .chineseFantasy),
            ("people", .people), ("人像", .people),
            ("music", .visualMusic), ("音乐", .visualMusic),
            ("movie", .movieStar), ("影视", .movieStar),
            ("ai", .aiArt), ("插画", .aiArt),
        ]
        let mapped = (preferences.videoTags + preferences.allTags).compactMap {
            mappedValue(for: [$0], candidates: candidates)
        }
        return Set(mapped.prefix(2))
    }

    // MARK: - 8. Wallsflow

    private func fetchWallsflow(count: Int, preferences: PreferenceSnapshot) async -> [GuessYouLikeItem] {
        guard count > 0 else { return [] }
        do {
            let page: WallsflowListPage
            let reason: String?
            if let slug = wallsflowCategorySlug(for: preferences) {
                page = try await WallsflowService.shared.fetchCategory(slug: slug, page: Int.random(in: 1...2))
                reason = "偏好分类 · \(Self.displayTagLabel(slug))"
            } else if let query = preferences.asciiTags.first(where: { isUsefulWallhavenTag($0) }) {
                let searched = try await WallsflowService.shared.search(query: query, page: 1)
                if !searched.items.isEmpty {
                    page = searched
                    reason = "常下 · \(Self.displayTagLabel(query))"
                } else {
                    page = try await WallsflowService.shared.fetchHome(page: 1)
                    reason = "Wallsflow 精选"
                }
            } else {
                page = try await WallsflowService.shared.fetchHome(page: Int.random(in: 1...2))
                reason = "Wallsflow 精选"
            }

            let filtered = page.items.filter { !preferences.excludedIDs.contains($0.id.lowercased()) }
            return filtered.shuffled().prefix(count).map { makeMediaCard($0, source: .wallsflow, reason: reason) }
        } catch {
            AppLogger.warn(.media, "[GYL] Wallsflow fetch failed", metadata: ["error": error.localizedDescription])
            return []
        }
    }

    private func wallsflowCategorySlug(for preferences: PreferenceSnapshot) -> String? {
        mappedValue(for: preferences.videoTags + preferences.allTags, candidates: [
            ("anime", "anime"), ("二次元", "anime"), ("动漫", "anime"),
            ("game", "games"), ("games", "games"), ("游戏", "games"),
            ("car", "cars"), ("cars", "cars"),
            ("nature", "nature"), ("自然", "nature"), ("风景", "nature"),
            ("space", "space"), ("星空", "space"),
            ("movie", "movies"), ("movies", "movies"),
            ("people", "people"),
            ("animal", "animals"), ("animals", "animals"),
            ("minimal", "minimalist"), ("minimalist", "minimalist"),
            ("winter", "winter"), ("pixel art", "pixel-art"), ("pixel", "pixel-art"),
        ])
    }

    // MARK: - 9. LiveWallpapers4Free

    private func fetchLiveWallpapers4Free(count: Int, preferences: PreferenceSnapshot) async -> [GuessYouLikeItem] {
        guard count > 0 else { return [] }
        do {
            let page: LiveWallpapers4FreeListPage
            let reason: String?
            if let matched = liveWallpapers4FreeCategory(for: preferences) {
                page = try await LiveWallpapers4FreeService.shared.fetchCategory(
                    categoryID: matched.id,
                    page: Int.random(in: 1...2),
                    perPage: 12
                )
                reason = "偏好分类 · \(matched.label)"
            } else if let query = preferences.asciiTags.first(where: { isUsefulWallhavenTag($0) }) {
                let searched = try await LiveWallpapers4FreeService.shared.search(query: query, page: 1, perPage: 12)
                if !searched.items.isEmpty {
                    page = searched
                    reason = "常下 · \(Self.displayTagLabel(query))"
                } else {
                    page = try await LiveWallpapers4FreeService.shared.fetchHome(page: 1, perPage: 12)
                    reason = "LiveWallpapers4Free 精选"
                }
            } else {
                page = try await LiveWallpapers4FreeService.shared.fetchHome(page: Int.random(in: 1...2), perPage: 12)
                reason = "LiveWallpapers4Free 精选"
            }

            let filtered = page.items.filter { !preferences.excludedIDs.contains($0.id.lowercased()) }
            return filtered.shuffled().prefix(count).map { makeMediaCard($0, source: .liveWallpapers4Free, reason: reason) }
        } catch {
            AppLogger.warn(.media, "[GYL] LiveWallpapers4Free fetch failed", metadata: ["error": error.localizedDescription])
            return []
        }
    }

    private func liveWallpapers4FreeCategory(for preferences: PreferenceSnapshot) -> (id: Int, label: String)? {
        let slug = mappedValue(for: preferences.videoTags + preferences.allTags, candidates: [
            ("anime", "anime"), ("二次元", "anime"), ("动漫", "anime"),
            ("fantasy", "fantasy"), ("奇幻", "fantasy"),
            ("game", "games"), ("games", "games"), ("游戏", "games"),
            ("car", "cars"), ("cars", "cars"), ("汽车", "cars"),
            ("nature", "nature"), ("自然", "nature"), ("风景", "nature"),
            ("sci-fi", "sci-fi"), ("cyberpunk", "sci-fi"), ("space", "sci-fi"), ("科幻", "sci-fi"),
            ("abstract", "abstract"), ("抽象", "abstract"),
            ("3d", "3d"),
            ("movie", "movies"), ("movies", "movies"), ("电影", "movies"),
            ("animal", "animals"), ("animals", "animals"), ("动物", "animals"),
            ("tech", "tech"), ("technology", "tech"), ("科技", "tech"),
        ])
        switch slug {
        case "anime":    return (4, "动漫")
        case "fantasy":  return (9, "奇幻")
        case "games":    return (1, "游戏")
        case "cars":     return (14, "汽车")
        case "nature":   return (5, "自然")
        case "sci-fi":   return (8, "科幻")
        case "abstract": return (3, "抽象")
        case "3d":       return (7, "3D")
        case "movies":   return (15, "影视")
        case "animals":  return (11, "动物")
        case "tech":     return (10, "科技")
        default:         return nil
        }
    }

    // MARK: - 卡片构造器（完整保留 Wallpaper / MediaItem 载荷）

    private func makeWallpaperCard(
        _ wallpaper: Wallpaper,
        source: RecommendationSource,
        reason: String?
    ) -> GuessYouLikeItem {
        let previewURLs = wallpaper.gridPreviewURLs.map(\.absoluteString)
        let primaryImage = previewURLs.first ?? wallpaper.thumbs.original
        let fallbacks = Array(previewURLs.dropFirst())
        let displayTitle: String = {
            if let title = wallpaper.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return title
            }
            if let primaryTag = wallpaper.primaryTagName, !primaryTag.isEmpty {
                return primaryTag
            }
            return wallpaper.categoryDisplayName
        }()

        return GuessYouLikeItem(
            id: wallpaper.id,
            title: displayTitle,
            subtitle: wallpaper.effectiveResolutionLabel,
            imageURL: primaryImage,
            fallbackImageURLs: fallbacks,
            destination: wallpaper.url,
            contentType: .wallpaper,
            sourceName: source.displayName,
            reason: reason,
            wallpaperPayload: wallpaper
        )
    }

    private func makeWorkshopCard(_ wallpaper: WorkshopWallpaper, reason: String?) -> GuessYouLikeItem {
        let mediaItem = WorkshopService.shared.convertToMediaItem(wallpaper)
        return GuessYouLikeItem(
            id: wallpaper.id,
            title: wallpaper.title,
            subtitle: wallpaper.tags.first ?? wallpaper.type.rawValue.capitalized,
            imageURL: wallpaper.previewURL?.absoluteString ?? "",
            fallbackImageURLs: [],
            destination: mediaItem.pageURL.absoluteString,
            contentType: .video,
            sourceName: RecommendationSource.workshop.displayName,
            reason: reason,
            mediaPayload: mediaItem
        )
    }

    private func makeMediaCard(
        _ media: MediaItem,
        source: RecommendationSource,
        reason: String?
    ) -> GuessYouLikeItem {
        var candidates: [String] = [media.coverImageURL.absoluteString]
        let thumb = media.thumbnailURL.absoluteString
        if thumb != candidates[0] {
            candidates.append(thumb)
        }
        return GuessYouLikeItem(
            id: media.slug,
            title: media.title,
            subtitle: media.collectionTitle ?? media.resolutionLabel,
            imageURL: candidates[0],
            fallbackImageURLs: Array(candidates.dropFirst()),
            destination: media.pageURL.absoluteString,
            contentType: .video,
            sourceName: source.displayName,
            reason: reason,
            previewVideoURL: media.previewVideoURL?.absoluteString,
            downloadOptions: media.downloadOptions,
            mediaPayload: media
        )
    }
}
