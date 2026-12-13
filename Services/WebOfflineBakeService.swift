import AppKit
import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation

/// Exports Wallpaper Engine Web projects through the bundled WebKit renderer.
///
/// The renderer runs in a dedicated CLI process with an offscreen WKWebView, so
/// baking neither replaces nor pauses the user's currently applied wallpaper.
///
/// Cache naming matches scene bake:
/// `{analysisId}_{title}_{w}x{h}_{duration}s.mp4`
enum WebOfflineBakeService {
    private struct VideoInspection {
        let duration: TimeInterval
        let width: Int
        let height: Int
        let fps: Int
    }

    /// Web projects own their animation cadence. The CLI records their actual compositor
    /// stream, so this deliberately ignores `scene_bake_fps`.
    private static let automaticFrameRateJobSentinel: Int32 = 0

    static func isWebProject(at localURL: URL) -> Bool {
        let root = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: localURL)
        let projectURL = root.appendingPathComponent("project.json")
        guard let data = try? Data(contentsOf: projectURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return false
        }
        return type.caseInsensitiveCompare("web") == .orderedSame
    }

    /// Stable id derived from project.json (+ mtime), same role as scene eligibility analysisId.
    static func stableAnalysisId(for contentRoot: URL) -> UUID {
        let projectURL = contentRoot.appendingPathComponent("project.json")
        var data = (try? Data(contentsOf: projectURL)) ?? Data(contentRoot.path.utf8)
        if let date = try? projectURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            data.append(Data(String(date.timeIntervalSince1970).utf8))
        }
        let digest = Array(SHA256.hash(data: data))
        return UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5],
            (digest[6] & 0x0f) | 0x50, digest[7],
            (digest[8] & 0x3f) | 0x80, digest[9],
            digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]
        ))
    }

    @MainActor
    static func usableCurrentArtifact(from record: MediaDownloadRecord) -> SceneBakeArtifact? {
        if let resolved = record.resolvedActiveBakeArtifact(at: .now),
           resolved.renderer == .wallpaperEngineWeb {
            return resolved
        }
        guard let artifact = record.sceneBakeArtifact, artifact.renderer == .wallpaperEngineWeb else { return nil }
        guard SceneOfflineBakeService.isUsableBakedVideo(at: URL(fileURLWithPath: artifact.videoPath)) else { return nil }
        return artifact
    }

    @MainActor
    static func isCurrentBakedVideo(at url: URL, contentRoot: URL) -> Bool {
        SceneOfflineBakeService.isUsableBakedVideo(at: url)
    }

    static func bake(
        record: MediaDownloadRecord,
        durationSeconds: Double? = nil,
        resumingJobID: UUID? = nil,
        outputSize: OfflineBakePixelSize? = nil,
        forceRebake: Bool = false,
        timeVariant: TimeBakeVariantSpec? = nil,
        progress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> SceneBakeArtifact {
        let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: record.localFileURL)
        guard isWebProject(at: contentRoot) else {
            throw SceneOfflineBakeError.ineligible
        }
        let analysisId = stableAnalysisId(for: contentRoot)
        let effectiveDuration = resolvedDuration(requested: durationSeconds)
        let targetSize: OfflineBakePixelSize
        if let outputSize { targetSize = outputSize }
        else { targetSize = await MainActor.run { .forDisplay(NSScreen.main ?? NSScreen.screens.first) } }
        let effectiveUserProperties = try await MainActor.run {
            try WebWallpaperDesignService.shared.effectivePropertiesJSON(for: contentRoot.path)
        }
        let displayTitle = record.item.title
        let canonicalURL = await MainActor.run {
            makeCacheURL(
                root: DownloadPathManager.shared.sceneBakesFolderURL,
                itemID: record.id,
                analysisId: analysisId,
                width: targetSize.width,
                height: targetSize.height,
                duration: effectiveDuration,
                displayTitle: displayTitle,
                timeVariant: timeVariant
            )
        }

        let reusableArtifact: SceneBakeArtifact? = await MainActor.run {
            if let timeVariant {
                if let existingVariantArt = record.timeBakeBundle?.variant(id: timeVariant.variantID)?.artifact,
                   existingVariantArt.renderer == .wallpaperEngineWeb,
                   SceneOfflineBakeService.isUsableBakedVideo(at: URL(fileURLWithPath: existingVariantArt.videoPath)) {
                    return existingVariantArt
                }
                return nil
            }
            return WebOfflineBakeService.usableCurrentArtifact(from: record)
        }
        if !forceRebake, let existing = reusableArtifact,
           existing.width == targetSize.width, existing.height == targetSize.height {
            _ = await ensureSceneBakePosterAndNotify(
                itemID: record.item.id,
                videoURL: URL(fileURLWithPath: existing.videoPath),
                variantID: timeVariant?.variantID ?? existing.timeVariantID
            )
            if let resumingJobID {
                await MainActor.run {
                    SceneOfflineBakeProgressTracker.shared.finish(
                        jobID: resumingJobID,
                        success: true
                    )
                }
            }
            return existing
        }

        let persistentJob = PersistentOfflineBakeJob.web(
            id: resumingJobID ?? UUID(),
            record: record,
            contentRoot: contentRoot,
            outputURL: canonicalURL,
            durationSeconds: effectiveDuration,
            fps: automaticFrameRateJobSentinel,
            outputSize: targetSize,
            forceRebake: forceRebake,
            timeVariant: timeVariant
        )
        let enqueueResult = await MainActor.run {
            SceneOfflineBakeProgressTracker.shared.enqueue(
                job: persistentJob,
                resumingJobID: resumingJobID
            )
        }
        guard enqueueResult.shouldExecute else {
            throw SceneOfflineBakeError.concurrentBakeInProgress
        }
        let jobID = enqueueResult.jobID
        let cacheURL = forceRebake ? SceneOfflineBakeService.rebakeOutputURL(for: canonicalURL, jobID: jobID) : canonicalURL

        await OfflineBakeSerialQueue.shared.waitForTurn(jobID: jobID)
        await MainActor.run {
            SceneOfflineBakeProgressTracker.shared.begin(jobID: jobID)
        }

        let trackedProgress: (@MainActor (Double) -> Void)? = { value in
            SceneOfflineBakeProgressTracker.shared.update(jobID: jobID, progress: value)
            progress?(value)
        }

        do {
            try FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            if let inspection = await inspectVideo(
                at: cacheURL,
                expectedWidth: targetSize.width,
                expectedHeight: targetSize.height
            ) {
                let artifact = SceneBakeArtifact(
                    analysisId: analysisId,
                    videoPath: cacheURL.path,
                    width: inspection.width,
                    height: inspection.height,
                    fps: inspection.fps,
                    durationSeconds: inspection.duration,
                    bakedAt: fileCreationDate(for: cacheURL) ?? .now,
                    renderer: .wallpaperEngineWeb,
                    timeVariantID: timeVariant?.variantID,
                    sampleMinuteOfDay: timeVariant?.sampleMinuteOfDay
                )
                try await complete(
                    artifact: artifact, record: record, contentRoot: contentRoot, jobID: jobID,
                    timeVariant: timeVariant, reusePoster: true, progress: trackedProgress
                )
                await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
                return artifact
            }

            guard let cli = WallpaperEngineXBridge.resolvedLegacyCLIExecutableURL() else {
                throw SceneOfflineBakeError.webCliNotFound
            }
            guard await ensureScreenCapturePermission() else {
                throw SceneOfflineBakeError.screenCapturePermissionRequired
            }
            guard SystemMemoryPressure.hasRoomForSceneOfflineBake() else {
                throw SceneOfflineBakeError.insufficientMemory
            }
            let temporaryURL = cacheURL.deletingLastPathComponent()
                .appendingPathComponent(".web-bake-\(UUID().uuidString).tmp.mp4")
            defer { try? FileManager.default.removeItem(at: temporaryURL) }

            var arguments = [
                "bake",
                contentRoot.path,
                "--size", "\(targetSize.width)x\(targetSize.height)",
                "--fps", "auto",
                "--duration", String(Int(effectiveDuration.rounded())),
                "--out", temporaryURL.path
            ]
            if let effectiveUserProperties,
               let data = effectiveUserProperties.data(using: .utf8) {
                arguments += ["--properties-base64", data.base64EncodedString()]
            }
            if let timeVariant {
                arguments += ["--override-time", timeVariant.overrideTimeHHMM]
            }
            try await runCLI(
                executableURL: cli,
                arguments: arguments,
                progress: trackedProgress
            )

            guard let inspection = await inspectVideo(
                at: temporaryURL,
                expectedWidth: targetSize.width,
                expectedHeight: targetSize.height
            ) else {
                try? FileManager.default.removeItem(at: temporaryURL)
                throw SceneOfflineBakeError.bakeProcessFailed(LocalizationService.shared.t("Web 烘焙完成后未找到有效 MP4"))
            }

            guard stableAnalysisId(for: contentRoot) == analysisId else {
                try? FileManager.default.removeItem(at: temporaryURL)
                throw CancellationError()
            }
            try SceneOfflineBakeService.publishVerifiedBake(at: temporaryURL, to: cacheURL)
            let artifact = SceneBakeArtifact(
                analysisId: analysisId,
                videoPath: cacheURL.path,
                width: inspection.width,
                height: inspection.height,
                fps: inspection.fps,
                durationSeconds: inspection.duration,
                bakedAt: .now,
                renderer: .wallpaperEngineWeb,
                timeVariantID: timeVariant?.variantID,
                sampleMinuteOfDay: timeVariant?.sampleMinuteOfDay
            )
            try await complete(
                artifact: artifact, record: record, contentRoot: contentRoot, jobID: jobID,
                timeVariant: timeVariant, reusePoster: false, progress: trackedProgress
            )
            await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
            return artifact
        } catch {
            await MainActor.run {
                SceneOfflineBakeProgressTracker.shared.finish(jobID: jobID, success: false)
                NotificationCenter.default.post(name: .sceneOfflineBakeDidComplete, object: nil,
                    userInfo: ["manualVariantRebake": forceRebake && timeVariant != nil])
            }
            await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
            throw error
        }
    }

    @MainActor
    static func resumePersistedBakeJob(
        _ job: PersistentOfflineBakeJob
    ) async throws -> SceneBakeArtifact {
        guard job.kind == .web else {
            throw SceneOfflineBakeError.ineligible
        }
        let record = MediaLibraryService.shared.downloadedItems.first { record in
            record.id == job.recordID || record.item.id == job.itemID
        }
        guard let record else {
            SceneOfflineBakeProgressTracker.shared.discardPersistedJob(
                id: job.id,
                reason: "download record no longer exists"
            )
            throw SceneOfflineBakeError.contentRootMissing
        }
        return try await bake(
            record: record,
            durationSeconds: job.durationSeconds,
            resumingJobID: job.id,
            outputSize: job.outputSize,
            forceRebake: job.forceRebake ?? false,
            timeVariant: job.timeVariant
        )
    }

    /// 详情页「重新抽帧」的无烘焙兜底（Web 侧）：现场烘一小段到临时目录，抽一帧写入
    /// `scene_realtime_*` 缓存，随后立刻删掉临时 MP4。
    ///
    /// 与 `bake(record:)` 的区别：不生成 `SceneBakeArtifact`、不写 `SceneBakes`、不登记持久化
    /// 作业与进度面板，只产详情 hero / 库列表共用的整屏 JPEG。已有烘焙成片的调用方走视频抽帧，
    /// 不要调这里。
    @MainActor
    static func regenerateDetailRealtimePoster(record: MediaDownloadRecord, reason: String) async throws -> URL? {
        let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: record.localFileURL)
        guard isWebProject(at: contentRoot) else { throw SceneOfflineBakeError.ineligible }
        guard let cli = WallpaperEngineXBridge.resolvedLegacyCLIExecutableURL() else {
            throw SceneOfflineBakeError.webCliNotFound
        }
        guard await ensureScreenCapturePermission() else {
            throw SceneOfflineBakeError.screenCapturePermissionRequired
        }
        guard SystemMemoryPressure.hasRoomForSceneOfflineBake() else {
            throw SceneOfflineBakeError.insufficientMemory
        }

        let targetSize = mainDisplayPixelSize()
        let analysisId = stableAnalysisId(for: contentRoot)
        let activeTimeVariant = (record.timeBakeBundle?.isEnabledAndActive == true)
            ? record.timeBakeBundle?.targetVariant(at: .now)
            : nil
        let variantKey = "web-\(analysisId.uuidString)-\(targetSize.width)x\(targetSize.height)"
            + (activeTimeVariant.map { "-tv-\($0.spec.sanitizedFileToken)" } ?? "")
        let itemID = record.item.id

        // 与整段烘焙共用一条串行队列：用户点抽帧时如果还有烘焙在跑，
        // 这里排到它后面，避免两个 WKWebView 烘焙进程同时抢 GPU / 内存。
        // 无论成功失败都要 leave，否则队列会被这条临时任务永久占住。
        let jobID = UUID()
        await OfflineBakeSerialQueue.shared.waitForTurn(jobID: jobID)
        do {
            let posterURL = try await bakeTransientDetailPoster(
                contentRoot: contentRoot,
                cli: cli,
                itemID: itemID,
                targetSize: targetSize,
                variantKey: variantKey,
                timeVariant: activeTimeVariant?.spec,
                reason: reason
            )
            await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
            if let posterURL, let activeTimeVariant {
                MediaLibraryService.shared.attachTimeBakeVariant(
                    itemID: itemID,
                    variantID: activeTimeVariant.id,
                    artifact: nil,
                    posterPath: posterURL.path
                )
            }
            return posterURL
        } catch {
            await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
            throw error
        }
    }

    /// 关闭自动烘焙时，为随时间变化的 Web 壁纸按时段做短录抽帧（只保留 JPEG，删除临时 MP4），
    /// 供锁屏与详情页随昼夜自适应切换。
    @MainActor
    static func generateTransientTimeVariantPoster(
        contentRoot: URL,
        itemID: String,
        variant: TimeBakeVariantSpec,
        reason: String,
        forceRegenerate: Bool = false
    ) async -> URL? {
        guard isWebProject(at: contentRoot),
              let cli = WallpaperEngineXBridge.resolvedLegacyCLIExecutableURL() else {
            return nil
        }
        let targetSize = mainDisplayPixelSize()
        let analysisId = stableAnalysisId(for: contentRoot)
        let variantKey = "web-\(analysisId.uuidString)-\(targetSize.width)x\(targetSize.height)-tv-\(variant.sanitizedFileToken)"

        if !forceRegenerate,
           let cached = VideoThumbnailCache.shared.cachedSceneRealtimePosterFileURLIfExists(
               itemID: itemID,
               variantKey: variantKey
           ) {
            MediaLibraryService.shared.attachTimeBakeVariant(
                itemID: itemID,
                variantID: variant.variantID,
                artifact: nil,
                posterPath: cached.path
            )
            return cached
        }

        guard await ensureScreenCapturePermission(),
              SystemMemoryPressure.hasRoomForSceneOfflineBake() else {
            return nil
        }

        let jobID = UUID()
        await OfflineBakeSerialQueue.shared.waitForTurn(jobID: jobID)
        let posterURL = try? await bakeTransientDetailPoster(
            contentRoot: contentRoot,
            cli: cli,
            itemID: itemID,
            targetSize: targetSize,
            variantKey: variantKey,
            timeVariant: variant,
            reason: "\(reason):variant-\(variant.variantID)"
        )
        await OfflineBakeSerialQueue.shared.leave(jobID: jobID)

        if let posterURL {
            MediaLibraryService.shared.attachTimeBakeVariant(
                itemID: itemID,
                variantID: variant.variantID,
                artifact: nil,
                posterPath: posterURL.path
            )
        }
        return posterURL
    }

    /// 只烘 `durationSeconds` 秒到临时文件，抽一帧后删源；不触碰任何持久化烘焙状态。
    private static func bakeTransientDetailPoster(
        contentRoot: URL,
        cli: URL,
        itemID: String,
        targetSize: (width: Int, height: Int),
        variantKey: String,
        timeVariant: TimeBakeVariantSpec? = nil,
        reason: String
    ) async throws -> URL? {
        // Web 项目要等页面加载 + 首帧 settle 才有内容，太短的片段可能整段是加载动画。
        let durationSeconds = 6.0
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("WaifuX", isDirectory: true)
            .appendingPathComponent("TransientWebPosters", isDirectory: true)
        let videoURL = directory.appendingPathComponent("\(UUID().uuidString).mp4")
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: videoURL) }

        let userProperties = try? await MainActor.run {
            try WebWallpaperDesignService.shared.effectivePropertiesJSON(for: contentRoot.path)
        }
        var arguments = [
            "bake",
            contentRoot.path,
            "--size", "\(targetSize.width)x\(targetSize.height)",
            "--fps", "auto",
            "--duration", String(Int(durationSeconds.rounded())),
            "--out", videoURL.path
        ]
        if let timeVariant {
            arguments += ["--override-time", timeVariant.overrideTimeHHMM]
        }
        if let userProperties,
           let data = userProperties.data(using: .utf8) {
            arguments += ["--properties-base64", data.base64EncodedString()]
        }

        do {
            try await runCLI(executableURL: cli, arguments: arguments, progress: nil)
        } catch {
            print("[WebOfflineBake] \(reason): transient detail bake failed: \(error.localizedDescription)")
            throw error
        }
        guard SceneOfflineBakeService.isUsableBakedVideo(at: videoURL) else { return nil }
        return await VideoThumbnailCache.shared.sceneRealtimePosterJPEGFileURL(
            forLocalVideo: videoURL,
            itemID: itemID,
            variantKey: variantKey,
            targetWidth: targetSize.width,
            targetHeight: targetSize.height,
            forceRegenerate: true
        )
    }

    static func scheduleAutoBakeAfterDownload(itemID: String, localFileURL: URL) {
        guard WaifuXPreferences.shared.bool(forKey: "auto_bake_scene"),
              isWebProject(at: localFileURL) else {
            return
        }

        Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 200_000_000)
            let record = await MainActor.run {
                MediaLibraryService.shared.downloadRecord(for: itemID)
            }
            guard let record else { return }
            let currentArtifact = await MainActor.run { usableCurrentArtifact(from: record) }
            guard currentArtifact == nil else {
                return
            }
            do {
                _ = try await bake(record: record)
                print("[WebOfflineBake] auto-bake finished \(itemID)")
            } catch {
                print("[WebOfflineBake] auto-bake failed \(itemID): \(error.localizedDescription)")
            }
        }
    }

    @MainActor
    private static func complete(
        artifact: SceneBakeArtifact,
        record: MediaDownloadRecord,
        contentRoot: URL,
        jobID: UUID,
        timeVariant: TimeBakeVariantSpec? = nil,
        reusePoster: Bool,
        progress: (@MainActor (Double) -> Void)?
    ) async throws {
        guard stableAnalysisId(for: contentRoot) == artifact.analysisId else {
            throw CancellationError()
        }
        let videoURL = URL(fileURLWithPath: artifact.videoPath)
        let variantID = timeVariant?.variantID ?? artifact.timeVariantID
        let posterURL: URL?
        if reusePoster {
            posterURL = await ensureSceneBakePosterAndNotify(
                itemID: record.item.id,
                videoURL: videoURL,
                variantID: variantID
            )
        } else {
            posterURL = await regenerateSceneBakePosterAndNotify(
                itemID: record.item.id,
                videoURL: videoURL,
                variantID: variantID
            )
            if variantID != nil, posterURL == nil { throw CocoaError(.fileWriteUnknown) }
        }
        try Task.checkCancellation()
        await MainActor.run {
            if let variantID {
                MediaLibraryService.shared.attachTimeBakeVariant(
                    itemID: record.id,
                    variantID: variantID,
                    artifact: artifact,
                    posterPath: posterURL?.path
                )
            } else {
                MediaLibraryService.shared.attachSceneBakeArtifact(
                    itemID: record.id,
                    artifact: artifact,
                    regeneratePoster: false
                )
            }
        }
        await MainActor.run {
            progress?(1)
            SceneOfflineBakeProgressTracker.shared.finish(jobID: jobID, success: true)
            VideoOptimizationQueueService.shared.registerBakedSource(
                videoURL: URL(fileURLWithPath: artifact.videoPath),
                sourcePath: contentRoot.path,
                artifact: artifact
            )
            _ = VideoOptimizationQueueService.shared.enqueueAfterBakeIfNeeded(
                videoURL: URL(fileURLWithPath: artifact.videoPath),
                title: record.item.title
            )
            NotificationCenter.default.post(name: .sceneOfflineBakeDidComplete, object: artifact,
                userInfo: ["manualVariantRebake": WallpaperTimeVariantScheduler.shared.batchProgress[record.id] != nil])
        }
    }

    private static func resolvedDuration(requested: Double?) -> Double {
        if let requested {
            return min(max(requested, 5), 60)
        }
        let saved = WaifuXPreferences.shared.double(forKey: "scene_bake_duration")
        return saved >= 5 ? min(max(saved, 5), 60) : 15
    }

    private static func mainDisplayPixelSize() -> (width: Int, height: Int) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let scale = screen?.backingScaleFactor ?? 1
        let width = max(64, Int((frame.width * scale).rounded()))
        let height = max(64, Int((frame.height * scale).rounded()))
        return (width - (width % 2), height - (height % 2))
    }

    /// 格式：`{UUID}[_title]_{WxH}_{duration}s[_v-{variant}].mp4`
    private static func makeCacheURL(
        root: URL,
        itemID: String,
        analysisId: UUID,
        width: Int,
        height: Int,
        duration: Double,
        displayTitle: String? = nil,
        timeVariant: TimeBakeVariantSpec? = nil
    ) -> URL {
        let safeItemID = itemID.replacingOccurrences(of: "/", with: "_")
        let dir = root.appendingPathComponent(safeItemID, isDirectory: true)
        let titleSegment = SceneOfflineBakeService.sanitizedBakeFileTitle(displayTitle).map { "_\($0)" } ?? ""
        let variantSegment = timeVariant.map { "_v-\($0.sanitizedFileToken)" } ?? ""
        let name = "\(analysisId.uuidString)\(titleSegment)_\(width)x\(height)_\(Int(duration.rounded()))s\(variantSegment).mp4"
        return dir.appendingPathComponent(name)
    }

    /// 调用 `wallpaperengine-cli probe-time` 对 Web 壁纸执行跨时段视觉差分探测。
    static func probeTimeVariants(
        contentRoot: URL,
        times: [String] = ["03:00", "07:00", "12:00", "18:00"],
        reason: String
    ) async -> TimeBakeProbeReport? {
        guard isWebProject(at: contentRoot),
              let cli = WallpaperEngineXBridge.resolvedLegacyCLIExecutableURL() else {
            return nil
        }
        let userProperties = try? await MainActor.run {
            try WebWallpaperDesignService.shared.effectivePropertiesJSON(for: contentRoot.path)
        }
        var args = [
            "probe-time",
            contentRoot.path,
            "--times", times.joined(separator: ","),
            "--size", "320x180",
            "--mae-threshold", "2.0"
        ]
        if let userProperties, let data = userProperties.data(using: .utf8) {
            args += ["--properties-base64", data.base64EncodedString()]
        }

        let jobID = UUID()
        await OfflineBakeSerialQueue.shared.waitForTurn(jobID: jobID)
        let report = await runProbeTimeProcess(executableURL: cli, arguments: args, reason: reason)
        await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
        return report
    }

    private static func runProbeTimeProcess(
        executableURL: URL,
        arguments: [String],
        reason: String
    ) async -> TimeBakeProbeReport? {
        final class BufferBox: @unchecked Sendable { var data = Data() }
        let stdoutBox = BufferBox()
        let process = Process()
        process.executableURL = executableURL
        process.currentDirectoryURL = executableURL.deletingLastPathComponent()
        process.arguments = arguments
        process.environment = SceneOfflineBakeService.rendererLaunchEnvironment(for: executableURL)
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            stdoutBox.data.append(handle.availableData)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            _ = handle.availableData
        }
        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            print("[WebTimeProbe] 启动失败 (\(reason)): \(error.localizedDescription)")
            return nil
        }
        let deadline = Date().addingTimeInterval(60)
        while process.isRunning && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if process.isRunning {
            process.terminate()
        }
        while process.isRunning {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        guard process.terminationStatus == 0,
              let text = String(data: stdoutBox.data, encoding: .utf8) else {
            return nil
        }
        return SceneOfflineBakeService.parseTimeProbeStdout(text)
    }

    private static func fileCreationDate(for url: URL) -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.creationDate] as? Date
    }

    private static func inspectVideo(
        at url: URL,
        expectedWidth: Int,
        expectedHeight: Int
    ) async -> VideoInspection? {
        guard SceneOfflineBakeService.isUsableBakedVideo(at: url) else {
            return nil
        }
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let track = tracks.first else {
            return nil
        }
        let naturalSize = (try? await track.load(.naturalSize)) ?? .zero
        let transform = (try? await track.load(.preferredTransform)) ?? .identity
        let transformed = naturalSize.applying(transform)
        let width = Int(abs(transformed.width).rounded())
        let height = Int(abs(transformed.height).rounded())
        let nominalFrameRate = (try? await track.load(.nominalFrameRate)) ?? 0
        let fps = nominalFrameRate.isFinite && nominalFrameRate >= 1
            ? Int(nominalFrameRate.rounded())
            : 60
        let assetDuration = (try? await asset.load(.duration)) ?? .zero
        let duration = CMTimeGetSeconds(assetDuration)
        guard width == expectedWidth,
              height == expectedHeight,
              duration > 0.2 else {
            return nil
        }
        return VideoInspection(duration: duration, width: width, height: height, fps: fps)
    }

    /// 屏幕录制权限预检：已授权直接放行；从未决定过时用 `CGRequestScreenCaptureAccess`
    /// 唤起系统对话框，仍未授权则交给调用方引导用户去系统设置（本机进程已授权但尚未重启时，
    /// preflight 也可能仍返回 false，所以文案里要写明「勾选后需重启应用」）。
    private static func ensureScreenCapturePermission() async -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume(returning: CGRequestScreenCaptureAccess())
            }
        }
    }

    private static func runCLI(
        executableURL: URL,
        arguments: [String],
        progress: (@MainActor (Double) -> Void)?
    ) async throws {
        let process = Process()
        process.executableURL = executableURL
        process.currentDirectoryURL = executableURL.deletingLastPathComponent()
        process.arguments = arguments
        // web bake 跑 wallpaperengine-cli（WKWebView/Metal 合成）——同样剥离 Xcode 调试注入。
        process.environment = WallpaperEngineXBridge.sanitizedRendererEnvironment(ProcessInfo.processInfo.environment)

        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = FileHandle.nullDevice
        try process.run()

        final class StderrCapture: @unchecked Sendable {
            private let maxTailBytes = 128 * 1024
            var tail = Data()

            func append(_ data: Data) {
                tail.append(data)
                if tail.count > maxTailBytes {
                    tail.removeFirst(tail.count - maxTailBytes)
                }
            }
        }
        let capture = StderrCapture()

        let progressTask = Task.detached(priority: .utility) {
            var remainder = ""
            var lastProgress = 0.0
            let handle = stderrPipe.fileHandleForReading
            while !Task.isCancelled {
                let data = handle.availableData
                if data.isEmpty { break }
                capture.append(data)
                guard let chunk = String(data: data, encoding: .utf8) else { continue }
                remainder += chunk
                let lines = remainder.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
                remainder = lines.last ?? ""
                for line in lines.dropLast() {
                    guard let value = parseProgress(from: line) else { continue }
                    let clamped = min(max(value, lastProgress), 0.99)
                    guard clamped > lastProgress else { continue }
                    lastProgress = clamped
                    await progress?(clamped)
                }
            }
        }

        while process.isRunning {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        await progressTask.value

        guard process.terminationStatus == 0 else {
            let tail = String(data: capture.tail, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let message = tail.isEmpty
                ? String(format: LocalizationService.shared.t("wallpaperengine-cli bake 执行失败 (exit=%@)"), String(describing: process.terminationStatus))
                : String(format: LocalizationService.shared.t("wallpaperengine-cli bake 执行失败 (exit=%@)\n%@"), String(describing: process.terminationStatus), String(describing: tail))
            throw SceneOfflineBakeError.bakeProcessFailed(message)
        }
    }

    private static func parseProgress(from line: String) -> Double? {
        guard line.contains("[web-bake]"),
              let percentStart = line.lastIndex(of: "["),
              let percentEnd = line[percentStart...].firstIndex(of: "%") else {
            return nil
        }
        let value = line[line.index(after: percentStart)..<percentEnd]
        return Double(value).map { $0 / 100 }
    }
}
