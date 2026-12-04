import SwiftUI

// MARK: - 猜你喜欢 ViewModel

@MainActor
final class GuessYouLikeViewModel: ObservableObject {
    @Published var isShowing: Bool = false
    @Published var items: [GuessYouLikeItem] = []
    @Published var dealingProgress: Double = 0.0 // 0.0 → 1.0
    @Published var isLoading: Bool = false
    @Published var isRefreshingBatch: Bool = false
    @Published var errorMessage: String?
    @Published var profileSummary: String?
    /// 每次整批替换数据时递增，驱动 AppKit 网格在 itemCount 不变（如 12→12）时也完整刷新新卡片
    @Published var batchRevision: Int = 0

    private var hasScheduledPreload = false
    private var preloadTask: Task<Void, Never>?
    private var fetchTask: Task<Void, Never>?
    private var dealTask: Task<Void, Never>?

    /// 后台预加载推荐候选池（不展示 UI）。
    /// 延迟等待本地下载库恢复完成后再建画像，避免冷启动时拿空库发无效请求。
    func preload() {
        guard !hasScheduledPreload else { return }
        hasScheduledPreload = true

        preloadTask = Task { @MainActor [weak self] in
            // 等 AppDelegate.restoreAllDataAsync() / RemoteUI 快照恢复本地下载库
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled, self != nil else { return }
            await GuessYouLikeService.shared.preloadIfNeeded()
        }
    }

    /// 后台静默补货（例如外部想主动预热）
    func refreshInBackground() {
        GuessYouLikeService.shared.triggerSilentReplenish()
    }

    /// 打开猜你喜欢覆盖层：优先 0ms 秒开缓存池，仅在无缓存时走网络并显示加载态。
    func show() {
        cancelPresentationTasks()
        errorMessage = nil
        dealingProgress = 0.0
        isShowing = true

        // 1. 秒开路径：优先从缓存/内存池直接取出一批未展示推荐
        if let cached = GuessYouLikeService.shared.cachedBatchIfAvailable() {
            profileSummary = cached.profileSummary
            isLoading = false
            isRefreshingBatch = false
            applyBatchAndDeal(cached.items)

            // 如果用户刚下载了新内容（指纹变更）或池子快见底，静默在后台补货
            if GuessYouLikeService.shared.needsBackgroundRefresh() {
                GuessYouLikeService.shared.triggerSilentReplenish()
            }
            return
        }

        // 2. 冷首次路径：无缓存时显示骨架加载，异步快速拉取
        items = []
        profileSummary = GuessYouLikeService.shared.currentProfileSummary()
        isLoading = true
        isRefreshingBatch = false

        fetchTask = Task { @MainActor [weak self] in
            let batch = await GuessYouLikeService.shared.nextBatch(forceNetwork: false)
            guard let self, !Task.isCancelled, self.isShowing else { return }
            self.isLoading = false
            self.profileSummary = batch.profileSummary ?? self.profileSummary

            if batch.items.isEmpty {
                self.errorMessage = "暂时未能获取推荐内容，请检查网络后重试"
            } else {
                self.applyBatchAndDeal(batch.items)
            }
            self.fetchTask = nil
        }
    }

    /// 换一批推荐：池内有未看余量时秒切并后台补货；余量不足时走网络拉新。
    func refreshBatch(forceNetwork: Bool = false) {
        guard !isRefreshingBatch && !isLoading else { return }
        cancelPresentationTasks()
        errorMessage = nil
        isRefreshingBatch = true

        fetchTask = Task { @MainActor [weak self] in
            let batch = await GuessYouLikeService.shared.nextBatch(forceNetwork: forceNetwork)
            guard let self, !Task.isCancelled, self.isShowing else { return }
            self.isRefreshingBatch = false
            self.profileSummary = batch.profileSummary ?? self.profileSummary

            if batch.items.isEmpty {
                if self.items.isEmpty {
                    self.errorMessage = "暂时未能获取推荐内容，请检查网络后重试"
                }
            } else {
                self.applyBatchAndDeal(batch.items)
            }
            self.fetchTask = nil
        }
    }

    func dismiss() {
        cancelPresentationTasks()
        isLoading = false
        isRefreshingBatch = false
        withAnimation(.easeOut(duration: 0.2)) {
            isShowing = false
            dealingProgress = 0.0
        }
    }

    /// 根据卡片索引获取延迟后的进度（用于顺序发牌）
    func dealingDelay(for index: Int) -> Double {
        Double(index) * 0.045
    }

    // MARK: - Private

    private func applyBatchAndDeal(_ newItems: [GuessYouLikeItem]) {
        dealTask?.cancel()
        dealingProgress = 0.0
        items = newItems
        batchRevision &+= 1

        // 留出 80ms 让 NSCollectionView 完成首轮 reloadData 并摆好隐藏起点，再触发 GPU 发牌动画
        dealTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let self, !Task.isCancelled, self.isShowing else { return }
            self.dealingProgress = 1.0
            self.dealTask = nil
        }
    }

    private func cancelPresentationTasks() {
        fetchTask?.cancel()
        fetchTask = nil
        dealTask?.cancel()
        dealTask = nil
    }
}
