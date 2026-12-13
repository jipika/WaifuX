import AppKit
import Combine
import Foundation
import os

/// 时间感知多变体烘焙与智能切换调度器（驻留 `WaifuXHelper`，Remote UI 走桥接代理）。
///
/// 职责边界：
/// - `WallpaperSchedulerService` 负责「何时换到下一张壁纸」；
/// - `WallpaperTimeVariantScheduler` 负责「当前壁纸随时间切换哪一个独立烘焙变体」，
///   并按 P0（当前命中）→ P1（下一时段预热）→ P2（剩余时段）错峰补齐缺失变体，绝不覆盖同壁纸其它变体。
@MainActor
final class WallpaperTimeVariantScheduler: ObservableObject {
    static let shared = WallpaperTimeVariantScheduler()

    @Published private(set) var probingItemIDs: Set<String> = []
    @Published private(set) var activeVariantBakeItemIDs: Set<String> = []
    @Published private(set) var batchProgress: [String: TimeBakeBatchProgress] = [:]

    private let logger = Logger(subsystem: "com.waifux.app", category: "TimeVariantScheduler")
    private var isStarted = false
    private var isTerminating = false
    private var boundaryTimer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private var cancellables = Set<AnyCancellable>()
    private var variantBakeTasks: [String: Task<Void, Never>] = [:]
    private var probeTasks: [String: Task<TimeBakeBundle?, Never>] = [:]
    /// Remote UI 本地发起但 Helper 快照尚未回传的探测集合（保证点击即刻出反馈）。
    private var localProbingItemIDs: Set<String> = []
    /// 最近一次 Helper 快照上报的探测集合。
    private var remoteProbingItemIDs: Set<String> = []
    private var switchGeneration: UInt64 = 0
    /// 记录每个壁纸最近推送给锁屏/静态桌面的抽帧路径，避免重复推送且保证首次切换必推。
    private var lastPushedPosterPathByItemID: [String: String] = [:]
    /// 锁屏期间推迟的 Web 变体补烘集合，解锁后自动补跑。
    private var deferredWebBakeItemIDs = Set<String>()

    private init() {
        // 遵守 macOS 26+ 约束：init() 绝不读取系统偏好存储。
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.observe { [weak self] snapshot in
                self?.receiveBackgroundSnapshot(snapshot)
            }
        }
    }

    func backgroundSnapshot() -> [String: Any] {
        [
            "probingItemIDs": Array(probingItemIDs),
            "activeVariantBakeItemIDs": Array(activeVariantBakeItemIDs),
            "batchProgress": (try? JSONEncoder().encode(batchProgress)) ?? Data()
        ]
    }

    private func receiveBackgroundSnapshot(_ snapshot: [String: Any]) {
        guard let values = snapshot["timeVariant"] as? [String: Any] else { return }
        remoteProbingItemIDs = Set(values["probingItemIDs"] as? [String] ?? [])
        syncEffectiveProbingItemIDs()
        let activeBakes = Set(values["activeVariantBakeItemIDs"] as? [String] ?? [])
        if activeVariantBakeItemIDs != activeBakes {
            activeVariantBakeItemIDs = activeBakes
        }
        if let data = values["batchProgress"] as? Data,
           let batches = try? JSONDecoder().decode([String: TimeBakeBatchProgress].self, from: data),
           batches != batchProgress { batchProgress = batches }
    }

    private func syncEffectiveProbingItemIDs() {
        let merged = remoteProbingItemIDs.union(localProbingItemIDs)
        if probingItemIDs != merged {
            probingItemIDs = merged
        }
    }

    // MARK: - 生命周期（仅 Helper 启动调度）

    func start() {
        guard BackgroundRuntimeRole.isHelper, !BackgroundRuntimeRole.isIsolatedTest else { return }
        guard !isStarted else { return }
        isStarted = true
        isTerminating = false

        registerSystemObservers()
        reconcileActiveWallpapers(reason: "helper.start")
        logger.info("WallpaperTimeVariantScheduler started")
    }

    func stop() {
        isStarted = false
        boundaryTimer?.cancel()
        boundaryTimer = nil
        for task in variantBakeTasks.values { task.cancel() }
        variantBakeTasks.removeAll()
        for task in probeTasks.values { task.cancel() }
        probeTasks.removeAll()
        cancellables.removeAll()
        for token in observers {
            NotificationCenter.default.removeObserver(token)
            NSWorkspace.shared.notificationCenter.removeObserver(token)
            DistributedNotificationCenter.default().removeObserver(token)
        }
        observers.removeAll()
    }

    func prepareForProcessTermination() {
        isTerminating = true
        stop()
    }

    // MARK: - 对外操作入口（Helper 与 Remote UI 共用）

    /// 对指定壁纸运行跨时段视觉差分探针（Scene 走 `wallpaper-wgpu probe-time`，Web 走 `wallpaperengine-cli probe-time`），
    /// 并根据视觉聚类结果自动生成或更新 `TimeBakeBundle`（保留同 ID 已有变体产物）。
    @discardableResult
    func probeAndConfigure(itemID: String, reason: String = "manual") async -> TimeBakeBundle? {
        guard batchProgress[itemID] == nil else { return nil }
        if BackgroundRuntimeRole.isRemoteUI {
            if let existingTask = probeTasks[itemID] {
                return await existingTask.value
            }
            localProbingItemIDs.insert(itemID)
            syncEffectiveProbingItemIDs()
            let task = Task<TimeBakeBundle?, Never> { @MainActor [weak self] in
                defer {
                    self?.localProbingItemIDs.remove(itemID)
                    self?.remoteProbingItemIDs.remove(itemID)
                    self?.probeTasks.removeValue(forKey: itemID)
                    self?.syncEffectiveProbingItemIDs()
                }
                return try? await BackgroundRuntimeBridge.requestCodable(
                    "timeVariant.probe.wait",
                    arguments: BackgroundPropertyList.encode(["itemID": itemID, "reason": reason]),
                    resultKey: "bundle",
                    as: TimeBakeBundle.self
                )
            }
            probeTasks[itemID] = task
            return await task.value
        }

        if let existingTask = probeTasks[itemID] {
            return await existingTask.value
        }

        probingItemIDs.insert(itemID)
        let task = Task<TimeBakeBundle?, Never> { @MainActor [weak self] in
            defer {
                self?.probingItemIDs.remove(itemID)
                self?.probeTasks.removeValue(forKey: itemID)
            }
            guard let self, !self.isTerminating,
                  let record = MediaLibraryService.shared.downloadRecord(for: itemID),
                  record.isActive else {
                return nil
            }
            let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: record.localFileURL)
            let isWeb = WebOfflineBakeService.isWebProject(at: contentRoot)
            let isScene = !isWeb && SceneBakeEligibilityAnalyzer.sceneContentRootIfEligibleForAnalysis(localFileURL: contentRoot) != nil
            guard isWeb || isScene else { return nil }

            let report: TimeBakeProbeReport?
            if isWeb {
                report = await WebOfflineBakeService.probeTimeVariants(contentRoot: contentRoot, reason: reason)
            } else {
                report = await SceneOfflineBakeService.probeTimeVariants(contentRoot: contentRoot, reason: reason)
            }
            guard !Task.isCancelled, !self.isTerminating, let report else { return nil }

            let latestRecord = MediaLibraryService.shared.downloadRecord(for: itemID) ?? record
            let isStaticPosterOnly = !isWeb && (latestRecord.sceneBakeEligibility?.isStaticScene == true)
            let bundle = TimeBakeBundle.fromProbeReport(
                report,
                isStaticPosterOnly: isStaticPosterOnly,
                preserving: latestRecord.timeBakeBundle
            )
            MediaLibraryService.shared.updateTimeBakeBundle(itemID: itemID, bundle: bundle)
            self.logger.info("probe-time finished item=\(itemID, privacy: .public) timeDependent=\(bundle.isTimeDependent) variants=\(bundle.variants.count) maxMAE=\(report.maxPairwiseMAE)")
            self.reconcileActiveWallpapers(reason: "probeComplete:\(itemID)")
            // 用户在详情页手动探测或切到自动识别后，若命中多时段且当前时段变体尚未生成，
            // 立即触发当前时段（P0）的变体生成（自动烘焙开启或已有烘焙 MP4 时烘视频，关闭时走轻量抽帧）。
            let refreshedRecord = MediaLibraryService.shared.downloadRecord(for: itemID) ?? latestRecord
            let posterOnly = self.shouldUsePosterOnlyVariants(for: refreshedRecord, bundle: bundle)
            if bundle.isEnabledAndActive,
               reason == "detailSheet" || reason == "modeAuto" || reason == "manual",
               let target = bundle.targetVariant(at: .now),
               !self.isVariantPlayable(target, bundle: bundle, posterOnly: posterOnly) {
                self.bakeMissingVariants(
                    itemID: itemID,
                    onlyVariantID: target.id,
                    respectBatteryGate: false
                )
            }
            return bundle
        }
        probeTasks[itemID] = task
        return await task.value
    }

    /// 切换指定壁纸的多变体模式或手动分档（保留已存在的同 ID 变体产物，不覆盖磁盘文件）。
    func setMode(itemID: String, mode: TimeBakeMode, preset: TimeBakePreset? = nil) {
        guard batchProgress[itemID] == nil else { return }
        if BackgroundRuntimeRole.isRemoteUI {
            var args: [String: Any] = ["itemID": itemID, "mode": mode.rawValue]
            if let preset { args["preset"] = preset.rawValue }
            BackgroundRuntimeBridge.send("timeVariant.setMode", args)
            return
        }

        guard let record = MediaLibraryService.shared.downloadRecord(for: itemID), record.isActive else { return }
        let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: record.localFileURL)
        let isStaticPosterOnly = !WebOfflineBakeService.isWebProject(at: contentRoot)
            && (record.sceneBakeEligibility?.isStaticScene == true)

        switch mode {
        case .disabled:
            var bundle = record.timeBakeBundle ?? TimeBakeBundle(mode: .disabled)
            bundle.mode = .disabled
            bundle.lockedVariantID = nil
            MediaLibraryService.shared.updateTimeBakeBundle(itemID: itemID, bundle: bundle)
            cancelVariantBake(for: itemID)
            scheduleNextBoundaryTimer()

        case .custom:
            let resolvedPreset = preset ?? record.timeBakeBundle?.preset ?? .fourPhase
            let bundle = TimeBakeBundle.fromPreset(
                resolvedPreset,
                mode: .custom,
                isStaticPosterOnly: isStaticPosterOnly,
                preserving: record.timeBakeBundle
            )
            MediaLibraryService.shared.updateTimeBakeBundle(itemID: itemID, bundle: bundle)
            reconcileActiveWallpapers(reason: "setMode.custom:\(resolvedPreset.rawValue)")

        case .auto:
            var bundle = record.timeBakeBundle ?? TimeBakeBundle(mode: .auto)
            bundle.mode = .auto
            MediaLibraryService.shared.updateTimeBakeBundle(itemID: itemID, bundle: bundle)
            Task { @MainActor [weak self] in
                _ = await self?.probeAndConfigure(itemID: itemID, reason: "modeAuto")
            }
        }
    }

    /// 详情先预览，串行提交到 Helper，失败时让界面撤回尚未确认的选择。
    func requestLock(itemID: String, variantID: String?, requestID: UUID) async throws {
        if BackgroundRuntimeRole.isRemoteUI {
            var args: [String: Any] = ["itemID": itemID, "requestID": requestID.uuidString]
            if let variantID { args["variantID"] = variantID }
            _ = try await BackgroundRuntimeBridge.request("timeVariant.setLockedVariant", args)
            return
        }

        guard let record = MediaLibraryService.shared.downloadRecord(for: itemID),
              var bundle = record.timeBakeBundle, bundle.isEnabledAndActive,
              variantID.map({ bundle.variant(id: $0) != nil }) ?? true else {
            throw SceneOfflineBakeError.ineligible
        }
        bundle.lockedVariantID = variantID
        bundle.lockRequestID = requestID
        MediaLibraryService.shared.updateTimeBakeBundle(itemID: itemID, bundle: bundle)
        reconcileActiveWallpapers(reason: "lockVariant:\(variantID ?? "auto")")
        if let variantID, let variant = bundle.variant(id: variantID),
           !isVariantPlayable(variant, bundle: bundle, posterOnly: shouldUsePosterOnlyVariants(for: record, bundle: bundle)) {
            bakeMissingVariants(itemID: itemID, onlyVariantID: variantID)
        }
    }

    /// 手动整组重烘与自动补缺共用单段队列。保留每段原产物，全部完成才回报成功。
    func rebakeAll(itemID: String, outputSize: OfflineBakePixelSize) async throws {
        if BackgroundRuntimeRole.isRemoteUI {
            _ = try await BackgroundRuntimeBridge.request("bake.variants.wait", [
                "itemID": itemID, "size": try JSONEncoder().encode(outputSize)
            ])
            return
        }
        let library = MediaLibraryService.shared
        guard let record = library.downloadRecord(for: itemID),
              let bundle = record.timeBakeBundle, bundle.isEnabledAndActive else { throw SceneOfflineBakeError.ineligible }
        guard !isTerminating, !activeVariantBakeItemIDs.contains(itemID), probeTasks[itemID] == nil,
              SceneOfflineBakeProgressTracker.shared.progress(for: itemID) == nil else {
            throw SceneOfflineBakeError.concurrentBakeInProgress
        }
        activeVariantBakeItemIDs.insert(itemID)
        defer {
            batchProgress.removeValue(forKey: itemID)
            activeVariantBakeItemIDs.remove(itemID)
        }
        let root = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: record.localFileURL)
        let web = WebOfflineBakeService.isWebProject(at: root)
        let plan = bundle.rebakePlan(at: .now)
        for (index, spec) in plan.enumerated() {
            try Task.checkCancellation()
            guard !isTerminating, let latest = library.downloadRecord(for: itemID),
                  latest.downloadedAt == record.downloadedAt, latest.localFilePath == record.localFilePath,
                  let current = latest.timeBakeBundle, current.isEnabledAndActive,
                  current.variant(id: spec.variantID) != nil else { throw CancellationError() }
            guard SystemMemoryPressure.hasRoomForSceneOfflineBake() else { throw SceneOfflineBakeError.insufficientMemory }
            if web && VideoWallpaperManager.shared.isScreenLocked {
                throw SceneOfflineBakeError.bakeProcessFailed(LocalizationService.shared.t("timeBake.lockedRetry"))
            }
            batchProgress[itemID] = TimeBakeBatchProgress(variantID: spec.variantID, index: index, count: plan.count)
            let progress: @MainActor (Double) -> Void = { [weak self] value in
                guard let self, var p = self.batchProgress[itemID], p.index == index else { return }
                let percent = Int(max(0, min(0.99, value)) * 100)
                guard percent > p.percent else { return }
                p.percent = percent
                self.batchProgress[itemID] = p
            }
            if web {
                _ = try await WebOfflineBakeService.bake(record: latest, outputSize: outputSize,
                    forceRebake: true, timeVariant: spec, progress: progress)
            } else if bundle.isStaticPosterOnly {
                guard let eligibility = await ensureEligibility(for: latest, contentRoot: root),
                      await SceneOfflineBakeService.generateStaticTimeVariantPoster(
                        contentRoot: root, eligibility: eligibility, itemID: itemID,
                        variant: spec, reason: "manualRebake", outputSize: outputSize) != nil else {
                    throw SceneOfflineBakeError.ineligible
                }
            } else {
                _ = try await SceneOfflineBakeService.bake(record: latest, outputSize: outputSize,
                    forceRebake: true, timeVariant: spec, progress: progress)
            }
        }
    }

    /// 按 P0 → P1 → P2 优先级烘焙指定壁纸缺失的时间变体（或仅烘焙指定的单个变体），互不覆盖。
    func bakeMissingVariants(
        itemID: String,
        onlyVariantID: String? = nil,
        forceRebake: Bool = false,
        respectBatteryGate: Bool = false
    ) {
        if BackgroundRuntimeRole.isRemoteUI {
            var args: [String: Any] = [
                "itemID": itemID,
                "forceRebake": forceRebake,
                "respectBatteryGate": respectBatteryGate
            ]
            if let onlyVariantID { args["variantID"] = onlyVariantID }
            BackgroundRuntimeBridge.send("timeVariant.bakeMissing", args)
            return
        }

        guard !isTerminating,
              let record = MediaLibraryService.shared.downloadRecord(for: itemID),
              record.isActive,
              let bundle = record.timeBakeBundle,
              bundle.isEnabledAndActive else {
            return
        }

        if activeVariantBakeItemIDs.contains(itemID) || variantBakeTasks[itemID] != nil {
            return
        }

        let initialPosterOnly = shouldUsePosterOnlyVariants(for: record, bundle: bundle)
        let orderedVariants = prioritizedVariants(
            in: bundle,
            now: .now,
            onlyVariantID: onlyVariantID,
            includeAlreadyReady: forceRebake,
            posterOnly: initialPosterOnly
        )
        guard !orderedVariants.isEmpty else { return }

        activeVariantBakeItemIDs.insert(itemID)
        let task = Task { @MainActor [weak self] in
            defer {
                self?.activeVariantBakeItemIDs.remove(itemID)
                self?.variantBakeTasks.removeValue(forKey: itemID)
            }
            guard let self else { return }

            let targetID = bundle.targetVariant(at: .now)?.id
            for variant in orderedVariants {
                guard !Task.isCancelled, !self.isTerminating else { return }
                guard let latestRecord = MediaLibraryService.shared.downloadRecord(for: itemID),
                      latestRecord.isActive,
                      let latestBundle = latestRecord.timeBakeBundle,
                      latestBundle.isEnabledAndActive else {
                    return
                }
                let posterOnly = self.shouldUsePosterOnlyVariants(for: latestRecord, bundle: latestBundle)
                if !forceRebake, self.isVariantPlayable(variant, bundle: latestBundle, posterOnly: posterOnly) {
                    continue
                }
                let isP0 = (variant.id == targetID) || (onlyVariantID == variant.id)
                if respectBatteryGate && !isP0 && PowerSourceMonitor.shared.isOnBatteryPower {
                    self.logger.info("battery gate: deferring non-P0 variant bake item=\(itemID, privacy: .public) variant=\(variant.id, privacy: .public)")
                    return
                }
                guard SystemMemoryPressure.hasRoomForSceneOfflineBake() else {
                    self.logger.info("memory gate: skipping variant bake item=\(itemID, privacy: .public) variant=\(variant.id, privacy: .public)")
                    return
                }

                let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: latestRecord.localFileURL)
                let isWeb = WebOfflineBakeService.isWebProject(at: contentRoot)
                if isWeb && VideoWallpaperManager.shared.isScreenLocked {
                    self.deferredWebBakeItemIDs.insert(itemID)
                    self.logger.info("lock-screen gate: deferring web variant bake item=\(itemID, privacy: .public)")
                    return
                }

                MediaLibraryService.shared.setTimeBakeVariantState(itemID: itemID, variantID: variant.id, state: .baking)
                do {
                    if posterOnly {
                        if isWeb {
                            let poster = await WebOfflineBakeService.generateTransientTimeVariantPoster(
                                contentRoot: contentRoot,
                                itemID: itemID,
                                variant: variant.spec,
                                reason: "timeVariant",
                                forceRegenerate: forceRebake
                            )
                            if poster == nil {
                                MediaLibraryService.shared.setTimeBakeVariantState(itemID: itemID, variantID: variant.id, state: .failed)
                            }
                        } else if latestBundle.isStaticPosterOnly {
                            guard let eligibility = await self.ensureEligibility(for: latestRecord, contentRoot: contentRoot) else {
                                MediaLibraryService.shared.setTimeBakeVariantState(itemID: itemID, variantID: variant.id, state: .failed)
                                continue
                            }
                            let poster = await SceneOfflineBakeService.generateStaticTimeVariantPoster(
                                contentRoot: contentRoot,
                                eligibility: eligibility,
                                itemID: itemID,
                                variant: variant.spec,
                                reason: "timeVariant"
                            )
                            if poster == nil {
                                MediaLibraryService.shared.setTimeBakeVariantState(itemID: itemID, variantID: variant.id, state: .failed)
                            }
                        } else {
                            // 自动烘焙关闭且无完整 MP4 时，动态 Scene 走 1s 临时抽帧（只留高清 JPEG，供锁屏和封面自适应）
                            guard let eligibility = await self.ensureEligibility(for: latestRecord, contentRoot: contentRoot) else {
                                MediaLibraryService.shared.setTimeBakeVariantState(itemID: itemID, variantID: variant.id, state: .failed)
                                continue
                            }
                            let poster = await SceneOfflineBakeService.generateRealtimeTimeVariantPoster(
                                contentRoot: contentRoot,
                                eligibility: eligibility,
                                itemID: itemID,
                                variant: variant.spec,
                                reason: "timeVariant",
                                forceRegenerate: forceRebake
                            )
                            if poster == nil {
                                MediaLibraryService.shared.setTimeBakeVariantState(itemID: itemID, variantID: variant.id, state: .failed)
                            }
                        }
                    } else if isWeb {
                        _ = try await WebOfflineBakeService.bake(
                            record: latestRecord,
                            forceRebake: forceRebake,
                            timeVariant: variant.spec
                        )
                    } else {
                        _ = try await SceneOfflineBakeService.bake(
                            record: latestRecord,
                            forceRebake: forceRebake,
                            timeVariant: variant.spec
                        )
                    }
                    self.reconcileActiveWallpapers(reason: "variantReady:\(itemID):\(variant.id)")
                } catch is CancellationError {
                    MediaLibraryService.shared.setTimeBakeVariantState(itemID: itemID, variantID: variant.id, state: .pending)
                    return
                } catch {
                    MediaLibraryService.shared.setTimeBakeVariantState(itemID: itemID, variantID: variant.id, state: .failed)
                    self.logger.error("variant bake failed item=\(itemID, privacy: .public) variant=\(variant.id, privacy: .public) err=\(error.localizedDescription, privacy: .public)")
                }
            }
        }
        variantBakeTasks[itemID] = task
    }

    func cancelVariantBake(for itemID: String) {
        variantBakeTasks[itemID]?.cancel()
        variantBakeTasks.removeValue(forKey: itemID)
        activeVariantBakeItemIDs.remove(itemID)
    }

    // MARK: - 核心智能调度与四端联动切换

    /// 立即按当前时间求值全部活跃壁纸与库内多变体封面指针，并重排下一次边界闹钟。
    func reconcileActiveWallpapers(reason: String) {
        guard BackgroundRuntimeRole.isHelper, !BackgroundRuntimeRole.isIsolatedTest, !isTerminating else {
            return
        }

        let now = Date()
        switchGeneration &+= 1
        let generation = switchGeneration

        let activeDisplaysByItemID = resolveActiveDisplayBindings()

        // 1. 活跃壁纸：四端（桌面烘焙视频 / 锁屏 / 屏保 / 封面）智能切换 + 缺失变体错峰补烘/抽帧
        for (itemID, binding) in activeDisplaysByItemID {
            if batchProgress[itemID] != nil && reason == "bakeCompleted" { continue }
            guard let record = MediaLibraryService.shared.downloadRecord(for: itemID),
                  record.isActive else {
                continue
            }

            // 实时 Scene/Web 壁纸从未探测过时，在后台做一次轻量自动探测（仅此一次，落盘 probedAt），
            // 即使关闭自动烘焙也能让锁屏抽帧自动跟随桌面昼夜切换。
            if record.timeBakeBundle == nil,
               binding.isRealtimeDesktop,
               !probingItemIDs.contains(itemID),
               !VideoWallpaperManager.shared.isScreenLocked,
               SystemMemoryPressure.hasRoomForSceneOfflineBake() {
                Task { @MainActor [weak self] in
                    _ = await self?.probeAndConfigure(itemID: itemID, reason: "realtimeActive")
                }
                continue
            }

            guard let bundle = record.timeBakeBundle,
                  bundle.isEnabledAndActive else {
                continue
            }

            let posterOnly = shouldUsePosterOnlyVariants(for: record, bundle: bundle)
            let target = bundle.targetVariant(at: now)
            let playable = bundle.resolvedPlayableVariant(at: now) { variant in
                self.isVariantPlayable(variant, bundle: bundle, posterOnly: posterOnly)
            }

            if let playable {
                let needsMirrorSwitch = (bundle.activeVariantID != playable.id)
                    || (!posterOnly && playable.artifact != nil && record.sceneBakeArtifact?.videoPath != playable.artifact?.videoPath)
                let resolvedPlayablePosterPath = VideoThumbnailCache.shared.timeVariantHDPoster(itemID: itemID, variant: playable)?.path
                let needsPosterPush = (posterOnly || (binding.isRealtimeDesktop && VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled))
                    && resolvedPlayablePosterPath != nil
                    && lastPushedPosterPathByItemID[itemID] != resolvedPlayablePosterPath
                let needsDesktopVideoSwitch = !posterOnly
                    && binding.isDesktopPlayingBakedVideo
                    && playable.artifact != nil
                    && !binding.desktopBakedVideoScreens.allSatisfy { screen in
                        VideoWallpaperManager.shared.assignedVideoURL(for: screen)?.standardizedFileURL.path
                            == playable.artifact.map { URL(fileURLWithPath: $0.videoPath).standardizedFileURL.path }
                    }

                if needsMirrorSwitch || needsPosterPush || needsDesktopVideoSwitch {
                    MediaLibraryService.shared.activateTimeBakeVariant(itemID: itemID, variantID: playable.id)
                    let displayIDs = binding.displayIDs
                    let desktopVideoScreens = binding.desktopBakedVideoScreens
                    let isRealtimeDesktop = binding.isRealtimeDesktop
                    Task { @MainActor [weak self] in
                        await self?.applySwitchedVariant(
                            itemID: itemID,
                            variant: playable,
                            bundle: bundle,
                            posterOnly: posterOnly,
                            displayIDs: displayIDs,
                            desktopVideoScreens: desktopVideoScreens,
                            isRealtimeDesktop: isRealtimeDesktop,
                            generation: generation,
                            reason: reason
                        )
                    }
                }
            }

            // 缺失当前变体（P0）或插电空闲预热下一变体（P1）
            if let target, !isVariantPlayable(target, bundle: bundle, posterOnly: posterOnly) {
                bakeMissingVariants(itemID: itemID, onlyVariantID: target.id, respectBatteryGate: false)
            } else if !PowerSourceMonitor.shared.isOnBatteryPower,
                      !VideoWallpaperManager.shared.isScreenLocked,
                      let upcoming = bundle.nextUpcomingVariant(after: now),
                      !isVariantPlayable(upcoming, bundle: bundle, posterOnly: posterOnly) {
                bakeMissingVariants(itemID: itemID, onlyVariantID: upcoming.id, respectBatteryGate: true)
            }
        }

        // 2. 非活跃库条目：零文件覆盖，仅刷新当前时间对应的已就绪封面/镜像指针，使资料库网格随昼夜同步
        let activeIDs = Set(activeDisplaysByItemID.keys)
        for record in MediaLibraryService.shared.downloadedItems where record.isActive && !activeIDs.contains(record.item.id) {
            guard let bundle = record.timeBakeBundle, bundle.isEnabledAndActive else { continue }
            let posterOnly = shouldUsePosterOnlyVariants(for: record, bundle: bundle)
            guard let playable = bundle.resolvedPlayableVariant(at: now, isPlayable: {
                self.isVariantPlayable($0, bundle: bundle, posterOnly: posterOnly)
            }) else { continue }
            if bundle.activeVariantID != playable.id {
                MediaLibraryService.shared.activateTimeBakeVariant(itemID: record.item.id, variantID: playable.id)
            }
        }

        // 3. 补跑锁屏期间推迟的 Web 变体任务
        if !VideoWallpaperManager.shared.isScreenLocked, !deferredWebBakeItemIDs.isEmpty {
            let pending = deferredWebBakeItemIDs
            deferredWebBakeItemIDs.removeAll()
            for itemID in pending where activeIDs.contains(itemID) {
                bakeMissingVariants(itemID: itemID, respectBatteryGate: true)
            }
        }

        scheduleNextBoundaryTimer()
    }

    /// 磁盘配额保护：释放长期未激活壁纸的次要时间变体 MP4（不碰当前活跃壁纸与收藏壁纸，状态回退为 `.pending` 以便下次再补）。
    func reclaimInactiveSecondaryVariantFiles(maxInactiveBytes: UInt64 = 4 * 1024 * 1024 * 1024) {
        guard BackgroundRuntimeRole.isHelper, !BackgroundRuntimeRole.isIsolatedTest else { return }
        let activeIDs = Set(resolveActiveDisplayBindings().keys)
        let favoriteIDs = Set(MediaLibraryService.shared.favoriteRecords.filter(\.isActive).map(\.item.id))
        let fm = FileManager.default

        struct EvictableVariant {
            let itemID: String
            let variantID: String
            let videoPath: String
            let bytes: UInt64
            let updatedAt: Date
        }

        var candidates: [EvictableVariant] = []
        var totalBytes: UInt64 = 0

        for record in MediaLibraryService.shared.downloadedItems where record.isActive {
            guard !activeIDs.contains(record.item.id),
                  !favoriteIDs.contains(record.item.id),
                  let bundle = record.timeBakeBundle,
                  bundle.isEnabledAndActive else { continue }
            let keepID = bundle.activeVariantID ?? bundle.targetVariant(at: .now)?.id
            for variant in bundle.variants where variant.id != keepID {
                guard let path = variant.artifact?.videoPath,
                      fm.fileExists(atPath: path),
                      let attrs = try? fm.attributesOfItem(atPath: path),
                      let size = (attrs[.size] as? NSNumber)?.uint64Value else { continue }
                totalBytes += size
                candidates.append(EvictableVariant(
                    itemID: record.item.id,
                    variantID: variant.id,
                    videoPath: path,
                    bytes: size,
                    updatedAt: variant.updatedAt ?? .distantPast
                ))
            }
        }

        guard totalBytes > maxInactiveBytes else { return }
        let sorted = candidates.sorted { $0.updatedAt < $1.updatedAt }
        var remaining = totalBytes
        for entry in sorted where remaining > maxInactiveBytes {
            try? fm.removeItem(atPath: entry.videoPath)
            FileExistenceCache.shared.invalidate(atPath: entry.videoPath)
            if let record = MediaLibraryService.shared.downloadRecord(for: entry.itemID),
               var bundle = record.timeBakeBundle,
               let idx = bundle.variants.firstIndex(where: { $0.id == entry.variantID }) {
                bundle.variants[idx].artifact = nil
                bundle.variants[idx].state = .pending
                MediaLibraryService.shared.updateTimeBakeBundle(itemID: entry.itemID, bundle: bundle)
            }
            remaining = remaining > entry.bytes ? remaining - entry.bytes : 0
        }
    }

    // MARK: - 四端联动执行

    private func applySwitchedVariant(
        itemID: String,
        variant: TimeBakeVariant,
        bundle: TimeBakeBundle,
        posterOnly: Bool,
        displayIDs: [UInt32],
        desktopVideoScreens: [NSScreen],
        isRealtimeDesktop: Bool,
        generation: UInt64,
        reason: String
    ) async {
        guard generation == switchGeneration, !isTerminating else { return }

        if posterOnly || bundle.isStaticPosterOnly || variant.artifact == nil {
            if let posterURL = VideoThumbnailCache.shared.timeVariantHDPoster(itemID: itemID, variant: variant) {
                await SceneOfflineBakeService.pushRealtimeStaticPosterToDisplays(
                    posterURL,
                    displayIDs: displayIDs,
                    reason: "timeVariantSwitch:\(variant.id):\(reason)"
                )
                lastPushedPosterPathByItemID[itemID] = posterURL.path
            }
            _ = ScreenSaverService.shared.syncFromDesktop(reason: "timeVariantSwitch:\(variant.id)", force: true)
            logger.info("switched poster time variant item=\(itemID, privacy: .public) variant=\(variant.id, privacy: .public) reason=\(reason, privacy: .public)")
            return
        }

        guard let artifact = variant.artifact else { return }
        let videoURL = URL(fileURLWithPath: artifact.videoPath)
        guard SceneOfflineBakeService.isUsableBakedVideo(at: videoURL) else { return }

        let posterURL = VideoThumbnailCache.shared.timeVariantHDPoster(itemID: itemID, variant: variant)

        let resolvedPosterURL: URL?
        if let posterURL {
            resolvedPosterURL = posterURL
        } else {
            resolvedPosterURL = await ensureSceneBakePosterAndNotify(
                itemID: itemID,
                videoURL: videoURL,
                variantID: variant.id
            )
        }

        guard generation == switchGeneration, !isTerminating else { return }
        // 1. 桌面端：实时渲染器本身跟随系统时间，绝不重启桌面进程；仅在桌面播放烘焙视频时平滑切源。
        if !isRealtimeDesktop, !desktopVideoScreens.isEmpty {
            do {
                try await VideoWallpaperManager.shared.applyVideoWallpaper(
                    from: videoURL,
                    posterURL: resolvedPosterURL,
                    muted: VideoWallpaperManager.shared.isMuted,
                    targetScreens: desktopVideoScreens,
                    animatedTransition: true
                )
            } catch {
                logger.error("desktop baked video variant switch failed item=\(itemID, privacy: .public) err=\(error.localizedDescription, privacy: .public)")
            }
        } else if isRealtimeDesktop,
                  let resolvedPosterURL,
                  !VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection,
                  VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled,
                  !displayIDs.isEmpty {
            // 实时渲染桌面且未由动态锁屏接管时，同步更新系统静态桌面底图，让 macOS 菜单栏采样跟随当前昼夜时段。
            await SceneOfflineBakeService.pushRealtimeStaticPosterToDisplays(
                resolvedPosterURL,
                displayIDs: displayIDs,
                reason: "timeVariantSwitch:\(variant.id):\(reason)"
            )
            lastPushedPosterPathByItemID[itemID] = resolvedPosterURL.path
        }

        guard generation == switchGeneration, !isTerminating else { return }

        // 2. 动态锁屏端：无缝切到本地解码源
        if #available(macOS 26.0, *),
           VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection,
           !displayIDs.isEmpty {
            _ = await LockScreenWallpaperService.shared.switchActiveInstancesToLocalDecode(
                videoURL: videoURL,
                videoID: "\(itemID)_\(variant.id)",
                displayIDs: displayIDs,
                waitForReady: true
            )
        }

        // 3. 动态屏保端：同步 screensaver.json
        _ = ScreenSaverService.shared.syncFromDesktop(reason: "timeVariantSwitch:\(variant.id)", force: true)
        logger.info("switched time variant item=\(itemID, privacy: .public) variant=\(variant.id, privacy: .public) realtimeDesktop=\(isRealtimeDesktop) reason=\(reason, privacy: .public)")
    }

    // MARK: - 活跃壁纸解析与优先级排序

    private struct ActiveDisplayBinding {
        var displayIDs: [UInt32] = []
        var desktopBakedVideoScreens: [NSScreen] = []
        var isRealtimeDesktop: Bool = false

        var isDesktopPlayingBakedVideo: Bool {
            !desktopBakedVideoScreens.isEmpty
        }
    }

    private func resolveActiveDisplayBindings() -> [String: ActiveDisplayBinding] {
        var map: [String: ActiveDisplayBinding] = [:]
        let records = MediaLibraryService.shared.downloadedItems.filter(\.isActive)
        guard !records.isEmpty else { return map }

        for screen in NSScreen.screens {
            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value

            // 路径 A：实时 Scene / Web 渲染器
            if let livePath = WallpaperEngineXBridge.shared.currentWallpaperPath(for: screen),
               !livePath.isEmpty {
                let liveRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: URL(fileURLWithPath: livePath))
                if let record = records.first(where: {
                    $0.hasSameLocalContent(as: liveRoot)
                        || WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: $0.localFileURL).path == liveRoot.path
                }) {
                    var binding = map[record.item.id] ?? ActiveDisplayBinding()
                    binding.isRealtimeDesktop = true
                    if let displayID, !binding.displayIDs.contains(displayID) {
                        binding.displayIDs.append(displayID)
                    }
                    map[record.item.id] = binding
                    continue
                }
            }

            // 路径 B：桌面正在播放该壁纸的任意一份烘焙 MP4
            if let videoURL = VideoWallpaperManager.shared.assignedVideoURL(for: screen) {
                let stdPath = videoURL.standardizedFileURL.path
                if let record = records.first(where: { rec in
                    rec.allProtectedBakeArtifactURLs.contains(where: { $0.standardizedFileURL.path == stdPath })
                }) {
                    var binding = map[record.item.id] ?? ActiveDisplayBinding()
                    binding.desktopBakedVideoScreens.append(screen)
                    if let displayID, !binding.displayIDs.contains(displayID) {
                        binding.displayIDs.append(displayID)
                    }
                    map[record.item.id] = binding
                }
            }
        }
        return map
    }

    /// 判断指定壁纸的多时段变体应走「轻量抽帧（JPEG）」还是「完整烘焙视频（MP4）」。
    /// 纯静态 Scene 始终走抽帧；关闭自动烘焙且用户尚未手动烘焙过任何完整 MP4 时，也走抽帧让锁屏与桌面自适应同步。
    private func shouldUsePosterOnlyVariants(for record: MediaDownloadRecord, bundle: TimeBakeBundle) -> Bool {
        if bundle.isStaticPosterOnly {
            return true
        }
        if WaifuXPreferences.shared.bool(forKey: "auto_bake_scene") {
            return false
        }
        let hasUsableVideoArtifact = (record.sceneBakeArtifact.map {
            SceneOfflineBakeService.isUsableBakedVideo(at: URL(fileURLWithPath: $0.videoPath))
        } ?? false) || bundle.variants.contains { variant in
            variant.artifact.map {
                SceneOfflineBakeService.isUsableBakedVideo(at: URL(fileURLWithPath: $0.videoPath))
            } ?? false
        }
        return !hasUsableVideoArtifact
    }

    private func ensureEligibility(
        for record: MediaDownloadRecord,
        contentRoot: URL
    ) async -> SceneBakeEligibilitySnapshot? {
        if let existing = record.sceneBakeEligibility,
           SceneBakeEligibilityAnalyzer.isSameContentRoot(existing.contentRootPath, contentRoot.path),
           existing.analysisId == SceneBakeEligibilityAnalyzer.stableAnalysisId(for: contentRoot) {
            return existing
        }
        guard let analyzed = try? await SceneBakeEligibilityAnalyzer.analyzeWithinGate(contentRoot: contentRoot) else {
            return nil
        }
        MediaLibraryService.shared.attachSceneBakeEligibility(
            itemID: record.item.id,
            snapshot: analyzed,
            triggerAutoBake: false
        )
        return analyzed
    }

    private func isVariantPlayable(_ variant: TimeBakeVariant, bundle: TimeBakeBundle, posterOnly: Bool) -> Bool {
        if posterOnly || bundle.isStaticPosterOnly {
            guard let path = variant.posterPath, !path.isEmpty else { return false }
            return FileManager.default.fileExists(atPath: path)
        }
        guard let artifact = variant.artifact else { return false }
        return SceneOfflineBakeService.isUsableBakedVideo(at: URL(fileURLWithPath: artifact.videoPath))
    }

    private func prioritizedVariants(
        in bundle: TimeBakeBundle,
        now: Date,
        onlyVariantID: String?,
        includeAlreadyReady: Bool,
        posterOnly: Bool
    ) -> [TimeBakeVariant] {
        if let onlyVariantID {
            guard let v = bundle.variant(id: onlyVariantID) else { return [] }
            if !includeAlreadyReady && isVariantPlayable(v, bundle: bundle, posterOnly: posterOnly) { return [] }
            return [v]
        }

        let candidates = bundle.variants.filter { includeAlreadyReady || !isVariantPlayable($0, bundle: bundle, posterOnly: posterOnly) }
        guard !candidates.isEmpty else { return [] }

        let targetID = bundle.targetVariant(at: now)?.id
        let upcomingID = bundle.nextUpcomingVariant(after: now)?.id
        let minute = TimeBakeClockFormatter.minuteOfDay(from: now)

        return candidates.sorted { lhs, rhs in
            func rank(_ v: TimeBakeVariant) -> Int {
                if v.id == targetID { return 0 }
                if v.id == upcomingID { return 1 }
                return 2
            }
            let rl = rank(lhs)
            let rr = rank(rhs)
            if rl != rr { return rl < rr }
            return lhs.circularDistanceMinutes(from: minute) < rhs.circularDistanceMinutes(from: minute)
        }
    }

    // MARK: - 精确单次边界闹钟与系统事件

    private func scheduleNextBoundaryTimer() {
        boundaryTimer?.cancel()
        boundaryTimer = nil
        guard isStarted, !isTerminating else { return }

        let now = Date()
        var earliest: Date?
        for record in MediaLibraryService.shared.downloadedItems where record.isActive {
            guard let bundle = record.timeBakeBundle,
                  bundle.isEnabledAndActive,
                  let next = bundle.nextBoundaryDate(after: now) else { continue }
            if earliest == nil || next < earliest! {
                earliest = next
            }
        }
        guard let nextFire = earliest else { return }

        let delay = max(1.0, nextFire.timeIntervalSince(now) + 0.5)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + delay, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.reconcileActiveWallpapers(reason: "boundaryTimer")
            }
        }
        timer.resume()
        boundaryTimer = timer
        logger.debug("scheduled next time-variant boundary in \(Int(delay))s")
    }

    private func registerSystemObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            observers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.reconcileActiveWallpapers(reason: "systemWake")
                }
            })
        }

        let nc = NotificationCenter.default
        for name in [Notification.Name.NSSystemClockDidChange, Notification.Name.NSSystemTimeZoneDidChange] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.reconcileActiveWallpapers(reason: "clockOrTimeZoneChanged")
                }
            })
        }

        observers.append(nc.addObserver(forName: .sceneOfflineBakeDidComplete, object: nil, queue: .main) { [weak self] note in
            guard note.userInfo?["manualVariantRebake"] as? Bool != true else { return }
            Task { @MainActor in
                self?.reconcileActiveWallpapers(reason: "bakeCompleted")
            }
        })

        observers.append(nc.addObserver(forName: .powerSourceDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                if !PowerSourceMonitor.shared.isOnBatteryPower {
                    self?.reconcileActiveWallpapers(reason: "acPowerRestored")
                }
            }
        })

        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reconcileActiveWallpapers(reason: "screenUnlocked")
            }
        })

        CurrentWallpaperService.shared.objectWillChange
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.reconcileActiveWallpapers(reason: "wallpaperChanged")
            }
            .store(in: &cancellables)
    }
}
