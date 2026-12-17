import AppKit
import AVFoundation
import CryptoKit
import Darwin
import Foundation
import Kingfisher

enum SceneOfflineBakeError: LocalizedError {
    case cliNotFound
    case webCliNotFound
    case ineligible
    case contentRootMissing
    case insufficientMemory
    case concurrentBakeInProgress
    /// 屏幕录制权限未授予：Web 烘焙依赖 ScreenCaptureKit 抓合成器帧，缺权限时流能启动但收不到帧。
    case screenCapturePermissionRequired
    case bakeProcessFailed(String)

    var errorDescription: String? {
        switch self {
        case .cliNotFound: return t("未找到 wallpaper-wgpu")
        case .webCliNotFound: return t("未找到 wallpaperengine-cli")
        case .ineligible: return t("当前 Scene 不适合离线烘焙（资格不足）")
        case .contentRootMissing: return t("内容目录不存在，请重新下载")
        case .insufficientMemory: return LocalizationService.shared.t("sceneBake.error.insufficientMemory.bake")
        case .concurrentBakeInProgress: return LocalizationService.shared.t("sceneBake.error.concurrent")
        case .screenCapturePermissionRequired: return LocalizationService.shared.t("sceneBake.error.screenCapturePermission")
        case .bakeProcessFailed(let msg): return msg
        }
    }

    /// 屏幕录制权限类失败：UI 需要额外给「打开系统设置」入口。
    var isScreenCapturePermissionFailure: Bool {
        if case .screenCapturePermissionRequired = self { return true }
        return false
    }
}

enum SceneBakeRenderer: String, CaseIterable, Codable, Hashable, Sendable {
    case wallpaperWgpu
    case wallpaperEngineWeb

    var displayName: String {
        switch self {
        case .wallpaperWgpu: return "1. wallpaper-wgpu"
        case .wallpaperEngineWeb: return "2. wallpaperengine-cli Web"
        }
    }
}

extension Notification.Name {
    /// Scene 离线烘焙完成（成功或失败）。`object` 为 `SceneBakeArtifact?`，失败时为 `nil`。
    static let sceneOfflineBakeDidComplete = Notification.Name("sceneOfflineBakeDidComplete")
    /// 烘焙视频抽帧封面已生成。`object` 为 `String`（itemID），`userInfo["thumbnailURL"]` 为 `URL`。
    static let sceneOfflineBakeThumbnailDidUpdate = Notification.Name("sceneOfflineBakeThumbnailDidUpdate")
    /// 烘焙进度更新。`object` 为 `String`（itemID），`userInfo["progress"]` 为 `Double`（0.0 ~ 1.0）。
    static let sceneOfflineBakeProgressDidUpdate = Notification.Name("sceneOfflineBakeProgressDidUpdate")
}

@discardableResult
@MainActor
func regenerateSceneBakePosterAndNotify(
    itemID: String,
    videoURL: URL,
    variantID: String? = nil
) async -> URL? {
    guard SceneOfflineBakeService.isUsableBakedVideo(at: videoURL) else { return nil }

    let effectiveVariantID = variantID ?? VideoThumbnailCache.inferredTimeVariantID(fromBakedVideoURL: videoURL)

    // 重新烘焙时 MP4 路径通常不变（analysisId+分辨率+fps+时长）；必须先清列表帧，
    // 否则 library 优先 list_*.jpg 会一直显示旧画面。
    VideoThumbnailCache.shared.removeListThumbnail(forLocalVideo: videoURL)

    // 并行重生：高清 poster（锁屏/桌面/详情；多变体按 variantID 隔离，绝不覆盖兄弟变体）+ 列表完整画幅小图（我的库网格）
    async let posterTask = VideoThumbnailCache.shared.sceneBakePosterJPEGFileURL(
        forLocalVideo: videoURL,
        itemID: itemID,
        variantID: effectiveVariantID,
        forceRegenerate: true
    )
    async let listTask = VideoThumbnailCache.shared.regenerateListThumbnailJPEGFileURL(forLocalVideo: videoURL)
    let posterURL = await posterTask
    let listURL = await listTask

    // 库列表优先完整画幅 list 帧；无则退 poster
    let displayURL = listURL ?? posterURL
    guard let displayURL else { return nil }

    let processor = DownsamplingImageProcessor(size: CGSize(width: 512, height: 512))
    for url in [displayURL, posterURL, listURL].compactMap({ $0 }) {
        try? await ImageCache.default.removeImage(forKey: url.cacheKey)
        try? await ImageCache.default.removeImage(
            forKey: url.cacheKey,
            processorIdentifier: processor.identifier
        )
    }
    print("[BakeService] ✅ 已刷新烘焙封面 item=\(itemID) variant=\(effectiveVariantID ?? "default") list=\(listURL?.lastPathComponent ?? "nil") poster=\(posterURL?.lastPathComponent ?? "nil")")

    // 整组重烘在挂载完成后由媒体库发布当前档，避免最后完成的其它时段占用网格。
    if effectiveVariantID == nil || WallpaperTimeVariantScheduler.shared.batchProgress[itemID] == nil {
        NotificationCenter.default.post(
            name: .sceneOfflineBakeThumbnailDidUpdate,
            object: itemID,
            userInfo: ["thumbnailURL": displayURL]
        )
    }
    // 仅通知使用列表图。挂到变体的路径供详情、桌面与锁屏使用。
    return posterURL
}

/// 确保已有烘焙 MP4 具备高清 poster；命中缓存时不重复解码视频。
@discardableResult
@MainActor
func ensureSceneBakePosterAndNotify(
    itemID: String,
    videoURL: URL,
    variantID: String? = nil,
    notify: Bool = true
) async -> URL? {
    guard SceneOfflineBakeService.isUsableBakedVideo(at: videoURL) else { return nil }
    let effectiveVariantID = variantID ?? VideoThumbnailCache.inferredTimeVariantID(fromBakedVideoURL: videoURL)
    if let hit = VideoThumbnailCache.shared.cachedSceneBakePosterFileURLIfExists(
        itemID: itemID,
        forLocalVideo: videoURL,
        variantID: effectiveVariantID
    ) {
        return hit // 真正的幂等命中：不抽帧、不清 Kingfisher、不重复广播封面更新。
    }
    guard let posterURL = await VideoThumbnailCache.shared.sceneBakePosterJPEGFileURL(
        forLocalVideo: videoURL,
        itemID: itemID,
        variantID: effectiveVariantID
    ) else { return nil }

    let processor = DownsamplingImageProcessor(size: CGSize(width: 512, height: 512))
    try? await ImageCache.default.removeImage(forKey: posterURL.cacheKey)
    try? await ImageCache.default.removeImage(
        forKey: posterURL.cacheKey,
        processorIdentifier: processor.identifier
    )
    if notify {
        NotificationCenter.default.post(
            name: .sceneOfflineBakeThumbnailDidUpdate,
            object: itemID,
            userInfo: ["thumbnailURL": posterURL]
        )
    }
    return posterURL
}

/// Enough information to rebuild an unfinished Scene/Web bake after relaunch.
struct PersistentOfflineBakeJob: Codable, Hashable, Sendable, Identifiable {
    enum Kind: String, Codable, Hashable, Sendable {
        case scene
        case web
    }

    let id: UUID
    let key: String
    let kind: Kind
    let itemID: String?
    let recordID: String?
    let contentRootPath: String
    let eligibility: SceneBakeEligibilitySnapshot?
    let cacheItemID: String?
    let durationSeconds: Double
    let fps: Int
    let renderer: SceneBakeRenderer
    let persistArtifactToItemID: String?
    let progressItemID: String?
    /// Companion bakes are tied to the currently displayed realtime scene and can
    /// be cancelled when the user applies another wallpaper.
    let isCompanion: Bool?
    let outputSize: OfflineBakePixelSize?
    let forceRebake: Bool?
    let timeVariant: TimeBakeVariantSpec?
    let addedAt: Date

    static func scene(
        id: UUID = UUID(),
        eligibility: SceneBakeEligibilitySnapshot,
        contentRoot: URL,
        cacheItemID: String,
        durationSeconds: Double,
        fps: Int32,
        renderer: SceneBakeRenderer,
        persistArtifactToItemID: String?,
        progressItemID: String?,
        isCompanion: Bool = false,
        outputSize: OfflineBakePixelSize? = nil,
        forceRebake: Bool = false,
        timeVariant: TimeBakeVariantSpec? = nil
    ) -> PersistentOfflineBakeJob {
        let normalizedRoot = contentRoot.standardizedFileURL.path
        let key = [
            Kind.scene.rawValue,
            normalizedRoot,
            eligibility.analysisId.uuidString,
            cacheItemID,
            renderer.rawValue,
            String(fps),
            String(format: "%.3f", durationSeconds),
        ].joined(separator: "|")
            + (outputSize.map { "|\($0.width)x\($0.height)" } ?? "")
            + (timeVariant.map { "|v:\($0.sanitizedFileToken)" } ?? "")
        return PersistentOfflineBakeJob(
            id: id,
            key: key,
            kind: .scene,
            itemID: progressItemID ?? persistArtifactToItemID,
            recordID: persistArtifactToItemID,
            contentRootPath: normalizedRoot,
            eligibility: eligibility,
            cacheItemID: cacheItemID,
            durationSeconds: durationSeconds,
            fps: Int(fps),
            renderer: renderer,
            persistArtifactToItemID: persistArtifactToItemID,
            progressItemID: progressItemID,
            isCompanion: isCompanion,
            outputSize: outputSize,
            forceRebake: forceRebake,
            timeVariant: timeVariant,
            addedAt: .now
        )
    }

    static func web(
        id: UUID = UUID(),
        record: MediaDownloadRecord,
        contentRoot: URL,
        outputURL: URL,
        durationSeconds: Double,
        fps: Int32,
        outputSize: OfflineBakePixelSize? = nil,
        forceRebake: Bool = false,
        timeVariant: TimeBakeVariantSpec? = nil
    ) -> PersistentOfflineBakeJob {
        PersistentOfflineBakeJob(
            id: id,
            key: "\(Kind.web.rawValue)|\(outputURL.standardizedFileURL.path)"
                + (timeVariant.map { "|v:\($0.sanitizedFileToken)" } ?? ""),
            kind: .web,
            itemID: record.item.id,
            recordID: record.id,
            contentRootPath: contentRoot.standardizedFileURL.path,
            eligibility: nil,
            cacheItemID: record.id,
            durationSeconds: durationSeconds,
            fps: Int(fps),
            renderer: .wallpaperEngineWeb,
            persistArtifactToItemID: record.id,
            progressItemID: record.item.id,
            isCompanion: nil,
            outputSize: outputSize,
            forceRebake: forceRebake,
            timeVariant: timeVariant,
            addedAt: .now
        )
    }
}

private struct OfflineBakeQueueCheckpointStore {
    private struct Snapshot: Codable {
        let version: Int
        let jobs: [PersistentOfflineBakeJob]
    }

    static let shared = OfflineBakeQueueCheckpointStore()

    private var fileURL: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return support
            .appendingPathComponent("WaifuX", isDirectory: true)
            .appendingPathComponent("SceneBake", isDirectory: true)
            .appendingPathComponent("pending-queue.json")
    }

    func load() -> [PersistentOfflineBakeJob] {
        guard let data = try? Data(contentsOf: fileURL),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.version == 1 else {
            return []
        }
        var seen = Set<String>()
        return snapshot.jobs
            .sorted { $0.addedAt < $1.addedAt }
            .filter { seen.insert($0.key).inserted }
    }

    func save(_ jobs: [PersistentOfflineBakeJob]) {
        guard !jobs.isEmpty else {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            try encoder.encode(Snapshot(version: 1, jobs: jobs))
                .write(to: fileURL, options: .atomic)
        } catch {
            print("[OfflineBakeQueue] checkpoint write failed: \(error.localizedDescription)")
        }
    }
}

/// 所有离线烘焙共用的串行 FIFO 队列。
///
/// Scene / Web 烘焙都会占用大量 GPU、内存和编码资源。这里允许用户连续提交任务，
/// 但始终只放行一个实际子进程，避免重叠渲染导致内存成倍上涨。
actor OfflineBakeSerialQueue {
    static let shared = OfflineBakeSerialQueue()

    private struct Waiter {
        let jobID: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    private var activeJobID: UUID?
    private var waiters: [Waiter] = []

    func waitForTurn(jobID: UUID) async {
        if activeJobID == nil, waiters.isEmpty {
            activeJobID = jobID
            print("[ScenePosterDiag] 烘焙串行队列直接放行 job=\(jobID.uuidString.prefix(8))")
            return
        }

        print(
            "[ScenePosterDiag] 烘焙串行队列排队 job=\(jobID.uuidString.prefix(8)) "
                + "active=\(activeJobID?.uuidString.prefix(8) ?? "nil") waiters=\(waiters.count)"
        )
        await withCheckedContinuation { continuation in
            waiters.append(Waiter(jobID: jobID, continuation: continuation))
        }
        print("[ScenePosterDiag] 烘焙串行队列排队结束→放行 job=\(jobID.uuidString.prefix(8))")
    }

    func leave(jobID: UUID) {
        guard activeJobID == jobID else { return }
        activeJobID = nil

        guard !waiters.isEmpty else { return }
        let next = waiters.removeFirst()
        activeJobID = next.jobID
        next.continuation.resume()
    }
}

/// 跨详情页生命周期保留的烘焙进度。
/// 详情页关闭后 `@State` 会丢，重进时需要从这里恢复 UI。
@MainActor
final class SceneOfflineBakeProgressTracker {
    static let shared = SceneOfflineBakeProgressTracker()

    enum State: Equatable, Codable {
        case queued
        case running
    }

    struct Entry: Identifiable, Equatable, Codable {
        let id: UUID
        let itemID: String?
        let persistentJob: PersistentOfflineBakeJob?
        var state: State
        var progress: Double
    }

    struct EnqueueResult {
        let jobID: UUID
        let shouldExecute: Bool
    }

    private(set) var entries: [Entry]
    private var claimedRestoredJobIDs = Set<UUID>()

    private init() {
        if BackgroundRuntimeRole.isRemoteUI || BackgroundRuntimeRole.isIsolatedTest {
            entries = []
            if BackgroundRuntimeRole.isRemoteUI {
                BackgroundRuntimeBridge.observe { [weak self] snapshot in
                    guard let self, let bytes = snapshot["bakes"] as? Data, let entries = try? JSONDecoder().decode([Entry].self, from: bytes) else { return }
                    let oldEntries = self.entries
                    self.entries = entries
                    for entry in entries { self.notifyProgress(itemID: entry.itemID, progress: entry.progress) }
                    for entry in oldEntries where !entries.contains(where: { $0.id == entry.id }) { self.notifyProgress(itemID: entry.itemID, progress: 1) }
                }
            }
            return
        }

        let restoredJobs = OfflineBakeQueueCheckpointStore.shared.load()
        entries = restoredJobs.map {
            Entry(
                id: $0.id,
                itemID: $0.itemID,
                persistentJob: $0,
                state: .queued,
                progress: 0
            )
        }
        guard !restoredJobs.isEmpty else { return }
        print("[OfflineBakeQueue] restored \(restoredJobs.count) unfinished bake job(s)")
        Task { @MainActor in
            // MediaLibraryService finishes its own persisted-record load during app startup.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await SceneOfflineBakeService.resumePersistedBakeQueue()
        }
    }

    var activeItemID: String? {
        entries.first(where: { $0.state == .running })?.itemID
    }

    var progress: Double {
        entries.first(where: { $0.state == .running })?.progress ?? 0
    }

    var isBaking: Bool { !entries.isEmpty }

    func enqueue(
        job: PersistentOfflineBakeJob,
        resumingJobID: UUID? = nil
    ) -> EnqueueResult {
        if let resumingJobID,
           let existing = entries.first(where: { $0.id == resumingJobID }) {
            let claimed = claimedRestoredJobIDs.insert(resumingJobID).inserted
            return EnqueueResult(jobID: existing.id, shouldExecute: claimed)
        }
        if let existing = entries.first(where: { $0.persistentJob?.key == job.key }) {
            print("[OfflineBakeQueue] duplicate bake excluded: \(job.key)")
            return EnqueueResult(jobID: existing.id, shouldExecute: false)
        }

        entries.append(
            Entry(
                id: job.id,
                itemID: job.itemID,
                persistentJob: job,
                state: .queued,
                progress: 0
            )
        )
        persistPendingJobs()
        notifyProgress(itemID: job.itemID, progress: 0)
        return EnqueueResult(jobID: job.id, shouldExecute: true)
    }

    func begin(jobID: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == jobID }) else { return }
        entries[index].state = .running
        notifyProgress(itemID: entries[index].itemID, progress: entries[index].progress)
    }

    func update(jobID: UUID, progress value: Double) {
        guard let index = entries.firstIndex(where: { $0.id == jobID }) else { return }
        let clamped = min(max(value, 0.0), 0.99)
        entries[index].progress = max(entries[index].progress, clamped)
        notifyProgress(itemID: entries[index].itemID, progress: entries[index].progress)
    }

    func finish(jobID: UUID, success: Bool) {
        guard let index = entries.firstIndex(where: { $0.id == jobID }) else { return }
        let entry = entries[index]
        if success {
            notifyProgress(itemID: entry.itemID, progress: 1)
        }
        entries.remove(at: index)
        claimedRestoredJobIDs.remove(jobID)
        persistPendingJobs()
    }

    func progress(for itemID: String) -> Double? {
        entries.first(where: { $0.itemID == itemID })?.progress
    }

    var pendingPersistentJobs: [PersistentOfflineBakeJob] {
        entries.compactMap(\.persistentJob).sorted { $0.addedAt < $1.addedAt }
    }

    func discardPersistedJob(id: UUID, reason: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let itemID = entries[index].itemID
        entries.remove(at: index)
        claimedRestoredJobIDs.remove(id)
        persistPendingJobs()
        notifyProgress(itemID: itemID, progress: 0)
        print("[OfflineBakeQueue] dropped restored job \(id): \(reason)")
    }

    private func persistPendingJobs() {
        guard BackgroundRuntimeRole.isHelper else { return }
        OfflineBakeQueueCheckpointStore.shared.save(entries.compactMap(\.persistentJob))
    }

    private func notifyProgress(itemID: String?, progress: Double) {
        guard let itemID else { return }
        NotificationCenter.default.post(
            name: .sceneOfflineBakeProgressDidUpdate,
            object: itemID,
            userInfo: ["progress": progress]
        )
    }
}

@MainActor
private final class ScenePreviewProcessController {
    static let shared = ScenePreviewProcessController()
    private var process: Process?
    private var renderer: SceneBakeRenderer?
    private var memoryWatchdogTask: Task<Void, Never>?

    func stop(reason: String = "unspecified") {
        let oldPID = process?.processIdentifier
        let hadRunningProcess = process?.isRunning == true
        // 无进程的例行 stop 不写日志：每次壁纸应用/预览切换都会走到这里，
        // 实测 2.6 天刷了 240 条 ERROR 而其中绝大多数 hadRunningProcess=0。
        // 真正终止了进程、或内存看门狗强杀时仍保留 ERROR + 调用栈。
        if hadRunningProcess || reason.hasPrefix("memoryLimitExceeded") {
            AppLogger.error(.wallpaper, "[ScenePreview] stop requested", metadata: [
                "reason": reason, "pid": oldPID.map(String.init) ?? "nil",
                "hadRunningProcess": hadRunningProcess ? "1" : "0",
                "stack": Thread.callStackSymbols.prefix(14).joined(separator: " <- ")
            ])
        }
        memoryWatchdogTask?.cancel()
        memoryWatchdogTask = nil
        guard let process else { return }
        if process.isRunning {
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if kill(pid, 0) == 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
        self.process = nil
        self.renderer = nil
    }

    func launch(executableURL: URL, arguments: [String], renderer: SceneBakeRenderer, footprintLimitBytes: UInt64? = nil) throws {
        stop(reason: "replacePreviousPreview")
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        var env = SceneOfflineBakeService.rendererLaunchEnvironment(for: executableURL)
        // 预览黑屏取证：显式 INFO 级（App 内 spawn 时 RUST_LOG 继承自宿主环境，
        // Xcode 运行时常为空 → 渲染器默认 warn，启动日志全被吞）。
        env["RUST_LOG"] = env["RUST_LOG"] ?? "info"
        process.environment = env
        // stderr 落盘：渲染器 log 全走 stderr，App 内 spawn 时混入宿主控制台不可读。
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = Pipe()
        let stderrBox = PreviewLogBox()
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                stderrBox.append(data)
            }
        }
        process.terminationHandler = { [weak self] _ in
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            let logPath = NSTemporaryDirectory() + "waifux-scene-preview-\(process.processIdentifier).log"
            try? stderrBox.data.write(to: URL(fileURLWithPath: logPath), options: .atomic)
            print("[SceneOfflineBake] 预览进程退出 pid=\(process.processIdentifier) status=\(process.terminationStatus) reason=\(process.terminationReason) log=\(logPath)")
            Task { @MainActor in
                guard let self else { return }
                if self.process?.processIdentifier == process.processIdentifier {
                    self.process = nil
                    self.renderer = nil
                    self.memoryWatchdogTask?.cancel()
                    self.memoryWatchdogTask = nil
                }
            }
        }
        try process.run()
        print("[SceneOfflineBake] 预览进程已启动 pid=\(process.processIdentifier) exe=\(executableURL.path) args=\(arguments.joined(separator: " "))")
        self.process = process
        self.renderer = renderer
        startMemoryWatchdog(pid: process.processIdentifier, limitBytes: footprintLimitBytes ?? 1_500_000_000)
    }

    /// 线程安全的预览 stderr 缓冲（readabilityHandler 在任意队列回调）。
    private final class PreviewLogBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()
        var data: Data {
            lock.lock(); defer { lock.unlock() }
            return storage
        }
        func append(_ d: Data) {
            lock.lock()
            // 1MB 上限防 runaway（报错集中在启动阶段，足够）。
            if storage.count < 1_048_576 { storage.append(d) }
            lock.unlock()
        }
    }

    /// 预览子进程内存看门狗：phys_footprint 超过「分辨率自适应阈值」视为 runaway，
    /// 立即终止，避免用户打开异常项目时拖垮整个 App。
    /// 阈值与烘焙路径一致（原固定 1.5GB 会把正常 4K 实时预览在 ~20s 误杀，
    /// 实测 phys_footprint 含 Metal 分配可达 ~1.9GB 而 RSS 仅 ~0.5GB）。
    private func startMemoryWatchdog(pid: pid_t, limitBytes: UInt64) {
        memoryWatchdogTask?.cancel()
        memoryWatchdogTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self else { return }
                guard let process = self.process,
                      process.isRunning,
                      process.processIdentifier == pid else { return }
                var info = rusage_info_current()
                let status = withUnsafeMutablePointer(to: &info) { pointer in
                    pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                        proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0)
                    }
                }
                guard status == 0 else { continue }
                if info.ri_phys_footprint > limitBytes {
                    let footprintMB = info.ri_phys_footprint / 1_048_576
                    let limitMB = limitBytes / 1_048_576
                    print("[SceneOfflineBake] ⚠️ bake 进程内存超限 \(footprintMB)MB > \(limitMB)MB，强制终止（pid=\(pid)）")
                    self.stop(reason: "memoryLimitExceeded:\(footprintMB)MB")
                    return
                }
            }
        }
    }
}

/// 跟踪真正执行 `wallpaper-wgpu bake` 的子进程。
/// 预览进程和 bake 进程是两条独立的 Process 生命周期，不能共用预览 controller。
@MainActor
private final class SceneBakeProcessController {
    static let shared = SceneBakeProcessController()

    /// 烘焙进程内存看门狗阈值：按画布分辨率自适应。
    ///
    /// phys_footprint 会把 Metal/IOKit 显存分配（画布 + GPU readback + VideoToolbox
    /// 编码器缓冲）计入，RSS 看似很小 footprint 却很大——固定 1500MB 阈值会把
    /// 3200x1800 这类高分辨率但完全合法的烘焙在录制阶段误杀（实测 1531MB 时被杀）。
    /// 基准 1500MB @ 1080p，每像素 ~1KB，封顶 6GB；失控保护语义保留。
    nonisolated static func footprintLimitBytes(width: Int, height: Int) -> UInt64 {
        let base: UInt64 = 1_500_000_000
        let ceiling: UInt64 = 6_000_000_000
        let pixels = UInt64(max(1, width)) * UInt64(max(1, height))
        return max(base, min(ceiling, pixels * 1024))
    }

    enum TerminationCause: Equatable {
        case memoryLimitExceeded(footprintMB: UInt64, limitMB: UInt64)
    }

    private var process: Process?
    private var processID: pid_t?
    private var isCompanionProcess = false
    private var memoryWatchdogTask: Task<Void, Never>?
    private var terminationSerial: UInt64 = 0
    private var footprintLimitBytes: UInt64 = 1_500_000_000
    private var didWarnNearLimit = false
    private var terminationCausesByPID: [pid_t: TerminationCause] = [:]

    func attach(process: Process, isCompanion: Bool, footprintLimitBytes: UInt64 = 1_500_000_000) {
        if self.process != nil {
            print("[ScenePosterDiag] ⚠️ attach: 旧 bake 进程(pid=\(processID ?? -1))仍在运行，被新 attach 强制终止（双重烘焙并发!）")
            terminateCurrentProcess()
        }
        terminationSerial &+= 1
        self.process = process
        processID = process.processIdentifier
        isCompanionProcess = isCompanion
        self.footprintLimitBytes = max(footprintLimitBytes, 1_500_000_000)
        didWarnNearLimit = false
        if terminationCausesByPID.count > 16 {
            terminationCausesByPID.removeAll()
        }
        terminationCausesByPID.removeValue(forKey: process.processIdentifier)
        print("[ScenePosterDiag] attach: bake 进程已挂接 pid=\(processID ?? -1) isCompanion=\(isCompanion) 内存阈值=\(self.footprintLimitBytes / 1_048_576)MB")
        startMemoryWatchdog(process: process)
    }

    func consumeTerminationCause(pid: pid_t) -> TerminationCause? {
        terminationCausesByPID.removeValue(forKey: pid)
    }

    func finish(pid: pid_t) {
        guard process?.processIdentifier == pid else { return }
        memoryWatchdogTask?.cancel()
        memoryWatchdogTask = nil
        process = nil
        processID = nil
        isCompanionProcess = false
        didWarnNearLimit = false
        terminationSerial &+= 1
    }

    func stopCompanion() {
        guard isCompanionProcess else { return }
        terminateCurrentProcess()
    }

    func stop(pid: pid_t) {
        guard processID == pid else { return }
        terminateCurrentProcess()
    }

    private func terminateCurrentProcess() {
        guard let process,
              let pid = processID,
              process.processIdentifier == pid else {
            return
        }
        print("[ScenePosterDiag] 终止 bake 进程 pid=\(pid)（SIGTERM，2s 后 SIGKILL 兜底）")

        memoryWatchdogTask?.cancel()
        memoryWatchdogTask = nil
        self.process = nil
        processID = nil
        isCompanionProcess = false
        terminationSerial &+= 1
        let serial = terminationSerial

        if process.isRunning {
            process.terminate()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, process] in
            guard let self else { return }
            guard self.terminationSerial == serial else { return }
            guard process.isRunning,
                  process.processIdentifier == pid else {
                return
            }
            kill(pid, SIGKILL)
        }
    }

    private func startMemoryWatchdog(process: Process) {
        let pid = process.processIdentifier
        memoryWatchdogTask?.cancel()
        memoryWatchdogTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                } catch {
                    return
                }

                guard let self,
                      self.process === process,
                      process.isRunning,
                      self.processID == pid else {
                    return
                }

                var info = rusage_info_current()
                let status = withUnsafeMutablePointer(to: &info) { pointer in
                    pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                        proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0)
                    }
                }
                guard status == 0 else { continue }
                let footprintMB = info.ri_phys_footprint / 1_048_576
                let limitMB = self.footprintLimitBytes / 1_048_576
                if !self.didWarnNearLimit, footprintMB > limitMB * 4 / 5 {
                    self.didWarnNearLimit = true
                    print("[ScenePosterDiag] bake 进程内存接近上限 \(footprintMB)MB / \(limitMB)MB（pid=\(pid)）")
                }
                if info.ri_phys_footprint > self.footprintLimitBytes {
                    print("[SceneOfflineBake] bake 进程内存超限 \(footprintMB)MB > \(limitMB)MB，强制终止（pid=\(pid)）")
                    self.terminationCausesByPID[pid] = .memoryLimitExceeded(
                        footprintMB: footprintMB,
                        limitMB: limitMB
                    )
                    self.stop(pid: pid)
                    return
                }
            }
        }
    }
}

/// 将 Workshop Scene 预渲染为循环 MP4，并写入下载记录。
enum SceneOfflineBakeService {
    private struct BakedVideoInspection {
        let duration: TimeInterval
        let width: Int
        let height: Int
    }

    private struct RealtimePosterTarget: Sendable {
        let displayID: UInt32
        let size: WallpaperPosterPixelSize
    }

    /// 已连接显示器中的最高刷新率，用作离线烘焙输出的帧率上限。
    private static var maximumBakeFPS: Double {
        Double(NSScreen.screens.map(\.maxRefreshRate).max() ?? 60)
    }

    /// 将显式请求或用户偏好规范为烘焙器可用的帧率。
    ///
    /// 统一在服务层限制，确保自动烘焙和旧版保存的偏好也不会超过显示器最高刷新率。
    private static func resolvedBakeFPS(requestedFPS: Int32?) -> Int32 {
        let selectedFPS: Double
        if let requestedFPS {
            selectedFPS = Double(requestedFPS)
        } else {
            let savedFPS = WaifuXPreferences.shared.double(forKey: "scene_bake_fps")
            selectedFPS = savedFPS >= 15 ? savedFPS : 30
        }
        return Int32(min(max(selectedFPS, 15), maximumBakeFPS))
    }

    @MainActor
    private static func realtimePosterTargets(for screens: [NSScreen]?) -> [RealtimePosterTarget] {
        let targetScreens = (screens?.isEmpty == false) ? screens! : NSScreen.screens
        var seenDisplayIDs = Set<UInt32>()
        return targetScreens.compactMap { screen in
            guard let screenNumber = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? NSNumber else {
                return nil
            }
            let displayID = screenNumber.uint32Value
            guard seenDisplayIDs.insert(displayID).inserted else { return nil }

            let frame = screen.frame
            return RealtimePosterTarget(
                displayID: displayID,
                size: WallpaperPosterGeometry.evenPixelSize(
                    widthPoints: frame.width,
                    heightPoints: frame.height,
                    scale: screen.backingScaleFactor
                )
            )
        }
    }

    @MainActor
    private static func effectiveSceneProperties(contentRoot: URL) -> String? {
        SceneConfigOverrideService.mergedPropertiesJSON(
            userPropertiesJSON: SceneWallpaperPropertiesService.propertiesOverrideJSON(for: contentRoot.path),
            for: contentRoot.path)
    }

    @MainActor
    private static func realtimePosterVariantKey(
        eligibility: SceneBakeEligibilitySnapshot,
        size: WallpaperPosterPixelSize,
        userProperties: String? = nil
    ) -> String {
        _ = userProperties
        return "\(eligibility.analysisId.uuidString.lowercased())-\(size.width)x\(size.height)"
    }

    /// 显式 bakedVideoPath 存在即应用，不再读内容/属性侧车。
    @MainActor
    static func isCurrentBakedSceneVideo(at url: URL, contentRoot: URL) -> Bool {
        guard isUsableBakedVideo(at: url) else { return false }
        if WebOfflineBakeService.isWebProject(at: contentRoot) {
            return WebOfflineBakeService.isCurrentBakedVideo(at: url, contentRoot: contentRoot)
        }
        return true
    }

    /// 交接同步直接复用当前工程的已有视频，不经临时抽帧或重新烘焙。
    /// 多时段壁纸启用时仅复用**当前时段**对应的 MP4（并带独立变体 videoID），
    /// 绝不在白天借用夜晚 MP4 覆盖当前时段的过渡静帧。
    @MainActor
    static func existingBakedSource(for contentRoot: URL) -> (videoURL: URL, videoID: String)? {
        guard let record = downloadedRecord(forResolvedContentRoot: contentRoot) else { return nil }
        if let bundle = record.timeBakeBundle, bundle.isEnabledAndActive {
            guard let target = bundle.targetVariant(at: .now),
                  let artifact = target.artifact,
                  isUsableBakedVideo(at: URL(fileURLWithPath: artifact.videoPath)) else {
                return nil
            }
            return (URL(fileURLWithPath: artifact.videoPath), "\(record.item.id)_\(target.id)")
        }
        guard let artifact = usableCurrentArtifact(from: record) else { return nil }
        return (URL(fileURLWithPath: artifact.videoPath), record.item.id)
    }

    /// 桌面/锁屏入口：有可用烘焙产物就返回，不再做身份校验。
    @MainActor
    static func usableCurrentArtifact(from record: MediaDownloadRecord?) -> SceneBakeArtifact? {
        usableArtifact(from: record)
    }

    static func usableArtifact(from record: MediaDownloadRecord?, expectedContentDigest: String? = nil,
                               expectedPropertiesDigest: String? = nil) -> SceneBakeArtifact? {
        _ = expectedContentDigest
        _ = expectedPropertiesDigest
        guard let record else { return nil }
        if let resolved = record.resolvedActiveBakeArtifact(at: .now) {
            return resolved
        }
        guard let artifact = record.sceneBakeArtifact,
              isUsableBakedVideo(at: URL(fileURLWithPath: artifact.videoPath)) else {
            return nil
        }
        return artifact
    }

    @MainActor
    static func downloadedRecord(forResolvedContentRoot contentRoot: URL) -> MediaDownloadRecord? {
        let resolvedContentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: contentRoot)
        let resolvedPath = resolvedContentRoot.path
        if let exact = MediaLibraryService.shared.downloadRecord(forLocalFilePath: resolvedPath) {
            return exact
        }
        return MediaLibraryService.shared.downloadedItems.first { record in
            // A Workshop download lives at its outer `workshop_<id>` directory,
            // whose sibling content/downloads/temp folders prevent a generic root walk from
            // reaching the actual project. Use the record's canonical path comparison first.
            record.hasSameLocalContent(as: resolvedContentRoot)
                || WorkshopService.resolveWallpaperEngineProjectRoot(
                    startingAt: URL(fileURLWithPath: record.localFilePath)
                ).path == resolvedPath
        }
    }

    /// 先把桌面静态壁纸设好（必要时现场抽帧），供 `setWallpaper` 在**启动渲染器之前**
    /// 串行等待。语义要求（用户 2026-10-28）：桌面静态图必须先真正出现，渲染器才允许
    /// 启动；渲染器预渲染/延迟显示那套并行预热会让人看到长时间卡住，已废弃。
    ///
    /// 顺序：
    /// 1. 已有可用烘焙产物 → 取它的 poster；
    /// 2. 有实时抽帧缓存 → 直接用；
    /// 3. 都没有 → 现场烘焙 1s 抽帧（这一步会慢，但必须等它完成）。
    /// 拿到 poster 后写系统桌面并等待系统状态读回一致。
    ///
    /// - Returns: 已写入系统桌面的 poster URL；nil 表示没写（同步关闭 / 锁屏接管 / 失败）。
    @MainActor
    static func prepareDesktopStaticWallpaper(
        path: String,
        targetScreens: [NSScreen],
        reason: String
    ) async -> URL? {
        guard BackgroundRuntimeRole.isHelper else { return nil }
        guard !targetScreens.isEmpty else { return nil }
        guard VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled else {
            print("[ScenePosterDiag] 前置静态底图跳过(\(reason)): 系统壁纸同步关闭")
            return nil
        }
        if #available(macOS 26.0, *),
           VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection {
            print("[ScenePosterDiag] 前置静态底图跳过(\(reason)): 动态锁屏接管")
            return nil
        }

        let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(
            startingAt: URL(fileURLWithPath: path)
        )
        guard SceneBakeEligibilityAnalyzer.sceneContentRootIfEligibleForAnalysis(localFileURL: contentRoot) != nil else {
            print("[ScenePosterDiag] 前置静态底图跳过(\(reason)): 非 scene 工程 \(contentRoot.path)")
            return nil
        }

        let targets = realtimePosterTargets(for: targetScreens)
        guard !targets.isEmpty else {
            print("[ScenePosterDiag] 前置静态底图跳过(\(reason)): 无有效显示器几何")
            return nil
        }

        let startedAt = Date()
        let generation = companionBakeGeneration
        let record = await MainActor.run { downloadedRecord(forResolvedContentRoot: contentRoot) }
        let itemID = record?.item.id
        let posterCacheID = itemID ?? stableOrphanCacheItemID(contentRootPath: contentRoot.path)

        let activeTimeVariant = (record?.timeBakeBundle?.isEnabledAndActive == true)
            ? record?.timeBakeBundle?.targetVariant(at: .now)
            : nil

        // 1. 已有烘焙产物或当前时段独立抽帧：严格按当前时段取值，不跨时段借用其它时段的 MP4/封面。
        if let activeTimeVariant {
            if let itemID, let posterURL = VideoThumbnailCache.shared.timeVariantHDPoster(itemID: itemID, variant: activeTimeVariant) {
                if let applied = await applyPreparedDesktopPoster(
                    posterURL,
                    targets: targets,
                    reason: "\(reason), timeVariant poster (\(activeTimeVariant.id))"
                ) {
                    AppLogger.error(.wallpaper, "前置静态底图已就绪（当前时段封面）", metadata: [
                        "reason": reason,
                        "variant": activeTimeVariant.id,
                        "poster": posterURL.lastPathComponent,
                        "elapsedMS": String(Int(Date().timeIntervalSince(startedAt) * 1000))
                    ])
                    return applied
                }
            }
            if let itemID,
               let variantArt = activeTimeVariant.artifact,
               isUsableBakedVideo(at: URL(fileURLWithPath: variantArt.videoPath)) {
                let bakedVideoURL = URL(fileURLWithPath: variantArt.videoPath)
                if let poster = await ensureSceneBakePosterAndNotify(
                    itemID: itemID,
                    videoURL: bakedVideoURL,
                    variantID: activeTimeVariant.id
                ) {
                    if let applied = await applyPreparedDesktopPoster(
                        poster,
                        targets: targets,
                        reason: "\(reason), baked timeVariant artifact (\(activeTimeVariant.id))"
                    ) {
                        AppLogger.error(.wallpaper, "前置静态底图已就绪（当前时段烘焙产物）", metadata: [
                            "reason": reason,
                            "variant": activeTimeVariant.id,
                            "poster": poster.lastPathComponent,
                            "elapsedMS": String(Int(Date().timeIntervalSince(startedAt) * 1000))
                        ])
                        return applied
                    }
                }
            }
        } else if let itemID, let artifact = usableCurrentArtifact(from: record) {
            let bakedVideoURL = URL(fileURLWithPath: artifact.videoPath)
            if let poster = await ensureSceneBakePosterAndNotify(itemID: itemID, videoURL: bakedVideoURL) {
                if let applied = await applyPreparedDesktopPoster(
                    poster,
                    targets: targets,
                    reason: "\(reason), baked artifact"
                ) {
                    AppLogger.error(.wallpaper, "前置静态底图已就绪（烘焙产物）", metadata: [
                        "reason": reason,
                        "poster": poster.lastPathComponent,
                        "elapsedMS": String(Int(Date().timeIntervalSince(startedAt) * 1000))
                    ])
                    return applied
                }
            }
        }

        // 2/3. 抽帧（优先命中缓存，未命中则现场烘焙 1s）。
        let eligibility: SceneBakeEligibilitySnapshot
        if let existing = record?.sceneBakeEligibility,
           SceneBakeEligibilityAnalyzer.isSameContentRoot(existing.contentRootPath, contentRoot.path),
               existing.analysisId == SceneBakeEligibilityAnalyzer.stableAnalysisId(for: contentRoot) {
            eligibility = existing
        } else {
            do {
                guard let analyzed = try await SceneBakeEligibilityAnalyzer.analyzeWithinGate(contentRoot: contentRoot) else {
                    print("[ScenePosterDiag] 前置静态底图跳过(\(reason)): 内存不足无法分析")
                    return nil
                }
                eligibility = analyzed
                if let itemID {
                    MediaLibraryService.shared.attachSceneBakeEligibility(
                        itemID: itemID,
                        snapshot: analyzed,
                        triggerAutoBake: false
                    )
                }
            } catch {
                print("[ScenePosterDiag] 前置静态底图分析失败(\(reason)): \(error.localizedDescription)")
                return nil
            }
        }

        let posterProperties = effectiveSceneProperties(contentRoot: contentRoot)
        let timeVariantSuffix = activeTimeVariant.map { "-tv-\($0.spec.sanitizedFileToken)" } ?? ""
        let groupedTargets = Dictionary(grouping: targets, by: \.size)
        let variantKeys = Dictionary(uniqueKeysWithValues: groupedTargets.keys.map { size in
            (size, realtimePosterVariantKey(eligibility: eligibility, size: size, userProperties: posterProperties) + timeVariantSuffix)
        })
        let orderedSizes = groupedTargets.keys.sorted {
            if $0.width != $1.width { return $0.width < $1.width }
            return $0.height < $1.height
        }
        var firstApplied: URL?
        var missingSizes: [WallpaperPosterPixelSize] = []

        for size in orderedSizes {
            let variantKey = variantKeys[size]!
            if let cachedPoster = VideoThumbnailCache.shared
                .cachedSceneRealtimePosterFileURLIfExists(itemID: posterCacheID, variantKey: variantKey) {
                print("[ScenePosterDiag] 前置底图缓存命中 size=\(size.width)x\(size.height): \(cachedPoster.lastPathComponent)")
                if let applied = await applyPreparedDesktopPoster(
                    cachedPoster,
                    targets: groupedTargets[size, default: []],
                    reason: "\(reason), cached \(size.width)x\(size.height)"
                ), firstApplied == nil {
                    firstApplied = applied
                }
            } else {
                missingSizes.append(size)
            }
        }

        if !missingSizes.isEmpty {
            let userProperties = posterProperties
            let jobID = UUID()
            print("[ScenePosterDiag] 前置底图等待离线烘焙串行队列 job=\(jobID.uuidString.prefix(8))")
            await OfflineBakeSerialQueue.shared.waitForTurn(jobID: jobID)
            for size in missingSizes {
                guard generation == companionBakeGeneration else {
                    print("[ScenePosterDiag] 前置底图中止(stale): 被新应用取代")
                    await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
                    return firstApplied
                }
                let variantKey = variantKeys[size]!
                if let cachedPoster = VideoThumbnailCache.shared
                    .cachedSceneRealtimePosterFileURLIfExists(itemID: posterCacheID, variantKey: variantKey),
                   let applied = await applyPreparedDesktopPoster(
                    cachedPoster,
                    targets: groupedTargets[size, default: []],
                    reason: "\(reason), shared \(size.width)x\(size.height)"
                   ), firstApplied == nil {
                    firstApplied = applied
                    continue
                }
                guard let posterURL = await bakeTransientRealtimePoster(
                    contentRoot: contentRoot,
                    eligibility: eligibility,
                    posterCacheID: posterCacheID,
                    variantKey: variantKey,
                    size: size,
                    userProperties: userProperties,
                    timeVariant: activeTimeVariant?.spec,
                    reason: reason,
                    generation: generation
                ) else {
                    print("[ScenePosterDiag] 前置底图抽帧失败 size=\(size.width)x\(size.height)")
                    continue
                }
                if let itemID, let activeTimeVariant {
                    MediaLibraryService.shared.attachTimeBakeVariant(
                        itemID: itemID,
                        variantID: activeTimeVariant.id,
                        artifact: nil,
                        posterPath: posterURL.path
                    )
                }
                if let applied = await applyPreparedDesktopPoster(
                    posterURL,
                    targets: groupedTargets[size, default: []],
                    reason: "\(reason), fresh 1s bake \(size.width)x\(size.height)"
                ), firstApplied == nil {
                    firstApplied = applied
                }
            }
            await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
        }

        if let firstApplied {
            AppLogger.error(.wallpaper, "前置静态底图已就绪（抽帧）", metadata: [
                "reason": reason,
                "poster": firstApplied.lastPathComponent,
                "elapsedMS": String(Int(Date().timeIntervalSince(startedAt) * 1000))
            ])
        } else {
            print("[ScenePosterDiag] ⚠️ 前置静态底图未取得可用 poster(\(reason))，桌面保持原样")
        }
        return firstApplied
    }

    // MARK: - Scene 交接：过渡图写系统桌面

    /// 过渡图能否直接写成系统桌面（让菜单栏 backdrop 在渲染器出现前采样到新图）。
    /// 与 `prepareDesktopStaticWallpaper` 同一套语义闸门：同步关闭 / 动态锁屏接管时不写桌面。
    @MainActor
    static var canUseSystemDesktopForSceneTransition: Bool {
        guard BackgroundRuntimeRole.isHelper else { return false }
        guard VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled else { return false }
        if #available(macOS 26.0, *),
           VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection {
            return false
        }
        return true
    }

    /// 把一张过渡图写成指定屏的系统桌面，并等系统读回一致。返回 true = 已确认生效。
    @MainActor
    static func applyTransitionPosterAsSystemDesktop(
        _ posterURL: URL,
        screens: [NSScreen],
        reason: String
    ) async -> Bool {
        let targets: [RealtimePosterTarget] = screens.compactMap { screen in
            guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            return RealtimePosterTarget(
                displayID: n.uint32Value,
                size: WallpaperPosterGeometry.evenPixelSize(
                    widthPoints: screen.frame.width,
                    heightPoints: screen.frame.height,
                    scale: screen.backingScaleFactor
                )
            )
        }
        guard targets.count == screens.count, !targets.isEmpty else { return false }
        return await applyPreparedDesktopPoster(posterURL, targets: targets, reason: reason) != nil
    }

    // MARK: - Scene 交接精确过渡图（逐屏结果）

    /// 一块屏的过渡图需求。`cropArguments` 与实时启动传给渲染器的初始裁剪一致。
    struct TransitionPosterTarget: Sendable {
        let screenID: String
        let pixelSize: WallpaperPosterPixelSize
        let backingScale: Double
        let cropSignature: String
        let cropArguments: [String]
    }

    /// 为 Scene 交接准备逐屏精确过渡图。
    ///
    /// 与 `prepareDesktopStaticWallpaper` 的区别：不看系统壁纸同步 / 锁屏选择，不写桌面；
    /// 缓存按壁纸、几何、scale、裁剪区分；结果逐屏返回，不写来源侧车。
    /// 不依赖全局 companion generation，取消只由调用方的 `isCurrent` 决定，
    /// 因此不相交显示器上的请求不会互相作废。
    @MainActor
    static func prepareTransitionPosters(
        contentRoot: URL,
        effectiveProperties: String?,
        targets: [TransitionPosterTarget],
        reason: String,
        isCurrent: @escaping @MainActor () -> Bool
    ) async -> [String: SceneTransitionPosterOutcome] {
        var outcomes: [String: SceneTransitionPosterOutcome] = [:]
        guard !targets.isEmpty else { return outcomes }
        guard isCurrent(), !Task.isCancelled else {
            for t in targets { outcomes[t.screenID] = .cancelled }
            return outcomes
        }
        let startedAt = Date()

        guard SceneBakeEligibilityAnalyzer.sceneContentRootIfEligibleForAnalysis(localFileURL: contentRoot) != nil else {
            for t in targets { outcomes[t.screenID] = .failed(LocalizationService.shared.t("非 scene 工程")) }
            return outcomes
        }

        let record = downloadedRecord(forResolvedContentRoot: contentRoot)
        let cache = VideoThumbnailCache.shared
        let itemID = record?.item.id ?? stableOrphanCacheItemID(contentRootPath: contentRoot.path)
        let activeTimeVariant = (record?.timeBakeBundle?.isEnabledAndActive == true)
            ? record?.timeBakeBundle?.targetVariant(at: .now)
            : nil
        func spec(for t: TransitionPosterTarget) -> SceneTransitionPosterSpec {
            SceneTransitionPosterSpec(
                itemID: itemID,
                pixelWidth: t.pixelSize.width,
                pixelHeight: t.pixelSize.height,
                backingScale: t.backingScale,
                cropSignature: t.cropSignature,
                timeVariantID: activeTimeVariant?.id,
                timeVariantSourceVersion: activeTimeVariant?.transitionSourceVersion
            )
        }

        // 同一输出几何的屏共享一张图，每组只生成一次。
        var groups: [String: (spec: SceneTransitionPosterSpec, target: TransitionPosterTarget, screenIDs: [String])] = [:]
        for t in targets {
            guard t.cropSignature == (t.cropArguments.isEmpty ? "none" : t.cropArguments.joined(separator: " ")) else {
                outcomes[t.screenID] = .failed(LocalizationService.shared.t("crop 签名与当前渲染参数不一致"))
                continue
            }
            let value = spec(for: t)
            if groups[value.cacheKey] == nil {
                groups[value.cacheKey] = (value, t, [t.screenID])
            } else {
                groups[value.cacheKey]!.screenIDs.append(t.screenID)
            }
        }

        var missing: [String] = []
        for (key, group) in groups {
            if let hit = VideoThumbnailCache.shared.cachedSceneTransitionPoster(expected: group.spec) {
                for id in group.screenIDs { outcomes[id] = .cacheHit(hit) }
            } else {
                missing.append(key)
            }
        }
        guard !missing.isEmpty else {
            logTransitionPosterTiming(reason: reason, startedAt: startedAt, outcomes: outcomes)
            return outcomes
        }

        guard isCurrent(), !Task.isCancelled else {
            for key in missing { for id in groups[key]!.screenIDs { outcomes[id] = .cancelled } }
            return outcomes
        }

        var fullFramePosters: [URL] = []
        if let activeTimeVariant {
            if let poster = cache.timeVariantHDPoster(itemID: itemID, variant: activeTimeVariant) {
                fullFramePosters.append(poster)
            }
            if activeTimeVariant.artifact == nil, let existingEligibility = record?.sceneBakeEligibility,
               SceneBakeEligibilityAnalyzer.isSameContentRoot(existingEligibility.contentRootPath, contentRoot.path),
               existingEligibility.analysisId == SceneBakeEligibilityAnalyzer.stableAnalysisId(for: contentRoot) {
                let timeSuffix = "-tv-\(activeTimeVariant.spec.sanitizedFileToken)"
                for key in missing {
                    let size = groups[key]!.target.pixelSize
                    let rtKey = realtimePosterVariantKey(
                        eligibility: existingEligibility,
                        size: size,
                        userProperties: effectiveProperties
                    ) + timeSuffix
                    if let rtPoster = cache.cachedSceneRealtimePosterFileURLIfExists(itemID: itemID, variantKey: rtKey),
                       !fullFramePosters.contains(rtPoster) {
                        fullFramePosters.append(rtPoster)
                    }
                }
            }
        }
        for candidate in cache.reusableSceneHDPosters(itemID: itemID, timeVariantID: activeTimeVariant?.id) {
            if !fullFramePosters.contains(candidate) {
                fullFramePosters.append(candidate)
            }
        }
        missing = missing.filter { key in
            let group = groups[key]!
            for source in fullFramePosters {
                if let adopted = cache.adoptSceneTransitionPoster(
                    fromExistingPoster: source, spec: group.spec,
                    sourceCropSignature: "none"
                ) {
                    for id in group.screenIDs { outcomes[id] = .cacheHit(adopted) }
                    return false
                }
            }
            return true
        }
        guard !missing.isEmpty else {
            logTransitionPosterTiming(reason: reason, startedAt: startedAt, outcomes: outcomes)
            return outcomes
        }

        // 已有有效 MP4 时直接抽一次完整帧，再按目标几何适配。
        // 多时段壁纸启用时，只允许复用**当前时段**对应的 MP4；若当前时段尚未烘焙 MP4，
        // 绝不借用夜晚/黄昏等其它时段的视频，而是走下方 1 秒 --override-time 实时抽帧。
        if let artifact = usableArtifact(from: record) {
            let bakedURL = URL(fileURLWithPath: artifact.videoPath)
            let inferredVariantID = VideoThumbnailCache.inferredTimeVariantID(fromBakedVideoURL: bakedURL)
            let artifactMatchesCurrentTimeSlot: Bool = {
                guard let activeTimeVariant else { return true }
                if let exact = activeTimeVariant.artifact,
                   URL(fileURLWithPath: exact.videoPath).standardizedFileURL == bakedURL.standardizedFileURL {
                    return true
                }
                return inferredVariantID == activeTimeVariant.id
            }()
            if artifactMatchesCurrentTimeSlot {
                let effectiveVariantID = activeTimeVariant?.id ?? inferredVariantID
                if let poster = await cache.sceneBakePosterJPEGFileURL(
                    forLocalVideo: bakedURL,
                    itemID: itemID,
                    variantID: effectiveVariantID
                ) {
                    for key in missing {
                        let group = groups[key]!
                        guard isCurrent(), !Task.isCancelled else { break }
                        if let adapted = cache.adoptSceneTransitionPoster(
                            fromExistingPoster: poster, spec: group.spec
                        ) {
                            for id in group.screenIDs { outcomes[id] = .cacheHit(adapted) }
                        }
                    }
                }
                for key in missing where groups[key]!.screenIDs.contains(where: { outcomes[$0] == nil }) {
                    for id in groups[key]!.screenIDs {
                        outcomes[id] = isCurrent() ? .failed(LocalizationService.shared.t("已有烘焙视频无法安全适配当前画布/crop，已保留原壁纸")) : .cancelled
                    }
                }
                logTransitionPosterTiming(reason: reason, startedAt: startedAt, outcomes: outcomes)
                return outcomes
            }
        }

        // 2. 确实没有有效 HD/MP4 才允许 1 秒烘焙；此时再探测渲染器与分析资格。
        guard let wgpuBinary = WallpaperEngineXBridge.resolvedCLIExecutableURL() else {
            for identity in missing { for id in groups[identity]!.screenIDs { outcomes[id] = .failed(LocalizationService.shared.t("渲染器不存在")) } }
            return outcomes
        }
        let bakeSupportsCrop = SceneHandoffProtocol.binaryContains(SceneHandoffProtocol.bakeCropMarker, at: wgpuBinary)
        let eligibility: SceneBakeEligibilitySnapshot
        do {
            if let existing = record?.sceneBakeEligibility,
               SceneBakeEligibilityAnalyzer.isSameContentRoot(existing.contentRootPath, contentRoot.path),
               existing.analysisId == SceneBakeEligibilityAnalyzer.stableAnalysisId(for: contentRoot) {
                eligibility = existing
            } else if let analyzed = try await SceneBakeEligibilityAnalyzer.analyzeWithinGate(contentRoot: contentRoot) {
                eligibility = analyzed
            } else {
                for identity in missing { for id in groups[identity]!.screenIDs { outcomes[id] = .failed(LocalizationService.shared.t("内存不足无法分析")) } }
                return outcomes
            }
        } catch {
            for identity in missing { for id in groups[identity]!.screenIDs { outcomes[id] = .failed(String(format: LocalizationService.shared.t("分析失败: %@"), String(describing: error.localizedDescription))) } }
            return outcomes
        }
        let jobID = UUID()
        let queueStartedAt = Date()
        await OfflineBakeSerialQueue.shared.waitForTurn(jobID: jobID)
        let queueWaitMS = Int(Date().timeIntervalSince(queueStartedAt) * 1000)
        defer { Task { await OfflineBakeSerialQueue.shared.leave(jobID: jobID) } }

        for identity in missing {
            let group = groups[identity]!
            guard isCurrent(), !Task.isCancelled else {
                for id in group.screenIDs { outcomes[id] = .cancelled }
                continue
            }
            // 排队期间可能已被别的请求生成。
            if let hit = VideoThumbnailCache.shared.cachedSceneTransitionPoster(expected: group.spec) {
                for id in group.screenIDs { outcomes[id] = .cacheHit(hit) }
                continue
            }
            if !group.target.cropArguments.isEmpty && !bakeSupportsCrop {
                for id in group.screenIDs { outcomes[id] = .failed(LocalizationService.shared.t("渲染器 bake 不支持 --crop，无法生成与实时首帧一致的过渡图")) }
                continue
            }
            let bakeStartedAt = Date()
            let outcome = await bakeTransitionPoster(
                contentRoot: contentRoot,
                eligibility: eligibility,
                spec: group.spec,
                target: group.target,
                userProperties: effectiveProperties,
                timeVariant: activeTimeVariant?.spec,
                reason: reason
            )
            if let activeTimeVariant,
               let recordItemID = record?.item.id,
               group.target.cropArguments.isEmpty,
               let generatedPoster = outcome.imageURL {
                MediaLibraryService.shared.attachTimeBakeVariant(
                    itemID: recordItemID,
                    variantID: activeTimeVariant.id,
                    artifact: nil,
                    posterPath: generatedPoster.path
                )
            }
            AppLogger.error(.wallpaper, "[SceneHandoff] 过渡图生成", metadata: [
                "reason": reason,
                "size": "\(group.spec.pixelWidth)x\(group.spec.pixelHeight)",
                "queueWaitMS": String(queueWaitMS),
                "bakeMS": String(Int(Date().timeIntervalSince(bakeStartedAt) * 1000)),
                "result": outcome.imageURL == nil ? "failed" : "generated"
            ])
            for id in group.screenIDs {
                outcomes[id] = isCurrent() ? outcome : .cancelled
            }
        }
        logTransitionPosterTiming(reason: reason, startedAt: startedAt, outcomes: outcomes)
        return outcomes
    }

    private static func bakeTransitionPoster(
        contentRoot: URL,
        eligibility: SceneBakeEligibilitySnapshot,
        spec: SceneTransitionPosterSpec,
        target: TransitionPosterTarget,
        userProperties: String?,
        timeVariant: TimeBakeVariantSpec? = nil,
        reason: String
    ) async -> SceneTransitionPosterOutcome {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WaifuX", isDirectory: true)
            .appendingPathComponent("TransitionScenePosters", isDirectory: true)
        let videoURL = directory.appendingPathComponent("\(UUID().uuidString).mp4")
        let sidecarURL = videoURL.deletingPathExtension().appendingPathExtension("json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return .failed(String(format: LocalizationService.shared.t("临时目录创建失败: %@"), String(describing: error.localizedDescription)))
        }
        defer {
            try? FileManager.default.removeItem(at: videoURL)
            try? FileManager.default.removeItem(at: sidecarURL)
        }
        let artifact: SceneBakeArtifact
        do {
            artifact = try await bakeWithWallpaperWgpu(
                contentRoot: contentRoot,
                outURL: videoURL,
                eligibility: eligibility,
                width: spec.pixelWidth,
                height: spec.pixelHeight,
                fps: min(resolvedBakeFPS(requestedFPS: nil), 30),
                durationSeconds: 1,
                userProperties: userProperties,
                progress: nil,
                isCompanion: false,
                companionGeneration: nil,
                timeVariant: timeVariant,
                extraArguments: target.cropArguments
            )
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed(String(format: LocalizationService.shared.t("1 秒烘焙失败: %@"), String(describing: error.localizedDescription)))
        }
        let bakedURL = URL(fileURLWithPath: artifact.videoPath)
        guard isUsableBakedVideo(at: bakedURL) else { return .failed(LocalizationService.shared.t("烘焙产物不可用")) }
        guard let poster = await VideoThumbnailCache.shared.storeSceneTransitionPoster(
            forLocalVideo: bakedURL,
            spec: spec
        ) else {
            return .failed(LocalizationService.shared.t("抽帧失败"))
        }
        print("[SceneHandoff] 过渡图已生成(\(reason)): \(poster.lastPathComponent)")
        return .generated(poster)
    }

    private static func logTransitionPosterTiming(
        reason: String,
        startedAt: Date,
        outcomes: [String: SceneTransitionPosterOutcome]
    ) {
        let summary = outcomes.keys.sorted().map { id -> String in
            switch outcomes[id]! {
            case .cacheHit: return "\(id)=hit"
            case .generated: return "\(id)=generated"
            case .failed(let m): return "\(id)=failed(\(m))"
            case .cancelled: return "\(id)=cancelled"
            case .displayInvalid: return "\(id)=displayInvalid"
            }
        }.joined(separator: ",")
        AppLogger.error(.wallpaper, "[SceneHandoff] 过渡图准备完成", metadata: [
            "reason": reason,
            "elapsedMS": String(Int(Date().timeIntervalSince(startedAt) * 1000)),
            "outcomes": summary
        ])
    }

    /// 写系统桌面并等待状态读回一致。与 `syncRealtimeStaticPoster` 的差别：
    /// 不做锁屏/开关的分支判断（调用方已判过），且**返回前确认系统真的切过去**。
    @MainActor
    private static func applyPreparedDesktopPoster(
        _ posterURL: URL,
        targets: [RealtimePosterTarget],
        reason: String
    ) async -> URL? {
        let displayIDs = Set(targets.map(\.displayID))
        let screens = NSScreen.screens.filter { screen in
            guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return displayIDs.contains(n.uint32Value)
        }
        // An unplug during preparation must never turn a targeted write into an all-screen write.
        let targetScreens = displayIDs.isEmpty ? NSScreen.screens : screens
        guard !targetScreens.isEmpty, displayIDs.isEmpty || targetScreens.count == displayIDs.count else { return nil }

        let fillOptions: [NSWorkspace.DesktopImageOptionKey: Any] = [
            .imageScaling: NSNumber(value: NSImageScaling.scaleProportionallyUpOrDown.rawValue),
            .allowClipping: true
        ]
        let beforeSnapshot = targetScreens.map { screen in
            let current = NSWorkspace.shared.desktopImageURL(for: screen)?
                .resolvingSymlinksInPath().standardizedFileURL.path ?? "nil"
            return "\(screen.wallpaperScreenIdentifier)=\(current)"
        }.joined(separator: ",")
        var applied = false
        for screen in targetScreens {
            do {
                try NSWorkspace.shared.setDesktopImageURLForAllSpaces(
                    posterURL,
                    for: screen,
                    options: fillOptions
                )
                DesktopWallpaperSyncManager.shared.registerWallpaperSet(
                    posterURL,
                    for: screen,
                    options: fillOptions
                )
                applied = true
            } catch {
                AppLogger.error(.wallpaper, "[ScenePosterDiag] 前置底图写桌面抛错", metadata: [
                    "reason": reason,
                    "screen": screen.localizedName,
                    "poster": posterURL.lastPathComponent,
                    "error": error.localizedDescription
                ])
                print("[ScenePosterDiag] 前置底图写桌面失败(\(reason)) \(screen.localizedName): \(error.localizedDescription)")
            }
        }
        guard applied else { return nil }

        // 等系统状态读回一致：桌面壁纸真正切过去才算「设置完成」。
        let expectedURL = posterURL.resolvingSymlinksInPath().standardizedFileURL
        let expected = expectedURL.path
        let deadline = Date().addingTimeInterval(2.0)
        let fallbackDeadline = Date().addingTimeInterval(0.6)
        var didFallbackSingleSpaceWrite = false
        while Date() < deadline {
            guard !Task.isCancelled else { return nil }
            let mismatchedScreens = targetScreens.filter { screen in
                guard let current = NSWorkspace.shared.desktopImageURL(for: screen) else { return true }
                return current.resolvingSymlinksInPath().standardizedFileURL.path != expected
            }
            if mismatchedScreens.isEmpty {
                // 再等一个合成节拍，让 WindowServer 真正画出来。
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled, targetScreens.allSatisfy({
                    NSWorkspace.shared.desktopImageURL(for: $0)?.resolvingSymlinksInPath().standardizedFileURL.path == expected
                }) else { return nil }
                print("[ScenePosterDiag] 前置底图已确认生效(\(reason)): \(posterURL.lastPathComponent)")
                return posterURL
            }
            if !didFallbackSingleSpaceWrite, Date() >= fallbackDeadline {
                didFallbackSingleSpaceWrite = true
                for screen in mismatchedScreens {
                    try? NSWorkspace.shared.setDesktopImageURL(expectedURL, for: screen, options: fillOptions)
                }
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        let actualSnapshot = targetScreens.map { screen in
            let current = NSWorkspace.shared.desktopImageURL(for: screen)?
                .resolvingSymlinksInPath().standardizedFileURL.path ?? "nil"
            return "\(screen.wallpaperScreenIdentifier)=\(current)"
        }.joined(separator: ",")
        AppLogger.error(.wallpaper, "[ScenePosterDiag] 前置底图写入后读回超时", metadata: [
            "reason": reason,
            "expected": expected,
            "before": beforeSnapshot,
            "actual": actualSnapshot,
            "singleSpaceFallback": didFallbackSingleSpaceWrite ? "1" : "0"
        ])
        print("[ScenePosterDiag] ⚠️ 前置底图写入后状态未确认(\(reason)): \(posterURL.lastPathComponent)")
        return nil
    }

    /// 实时渲染桌面后配套生成离线 MP4。
    /// 该 MP4 不会反向替换桌面实时渲染；如果动态锁屏开启，则烘焙完成后推送给对应显示器实例。
    /// 关闭自动烘焙时，缓存未命中会改为临时烘焙 1 秒，仅保留抽出的 poster。
    /// 伴生烘焙代数：任何新的壁纸应用都会使上一轮伴生烘焙失效
    /// （被替换的壁纸不再显示，继续烘焙只浪费资源，失控时还会拖垮系统）。
    private static let companionBakeGenerationLock = NSLock()
    private nonisolated(unsafe) static var _companionBakeGeneration: UInt = 0

    /// 递增代数并终止 in-flight bake 进程。在每次壁纸应用入口调用。
    @MainActor
    static func cancelRealtimeCompanionBake(reason: String) {
        guard BackgroundRuntimeRole.isHelper else { return }
        companionBakeGenerationLock.lock()
        _companionBakeGeneration &+= 1
        companionBakeGenerationLock.unlock()
        SceneBakeProcessController.shared.stopCompanion()
        ScenePreviewProcessController.shared.stop()
        print("[SceneOfflineBake] realtime companion bake cancelled (\(reason))")
    }

    private static var companionBakeGeneration: UInt {
        companionBakeGenerationLock.lock()
        defer { companionBakeGenerationLock.unlock() }
        return _companionBakeGeneration
    }

    @MainActor
    static func scheduleRealtimeCompanionBake(
        path: String, targetScreens: [NSScreen]? = nil, reason: String,
        desktopSourceAlreadyCommitted: Bool = false,
        preservingDesktopDisplayIDs: Set<UInt32> = []
    ) {
        guard BackgroundRuntimeRole.isHelper else { return }
        let autoBakeEnabled = WaifuXPreferences.shared.bool(forKey: "auto_bake_scene")
        let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: URL(fileURLWithPath: path))
        guard SceneBakeEligibilityAnalyzer.sceneContentRootIfEligibleForAnalysis(localFileURL: contentRoot) != nil else {
            print("[SceneOfflineBake] realtime companion bake skipped (\(reason)): not a scene project \(contentRoot.path)")
            return
        }

        let posterTargets = realtimePosterTargets(for: targetScreens)
        let displayIDs = posterTargets.map(\.displayID)
        let targetSizes = Set(posterTargets.map(\.size))
        let outputSize = targetSizes.count == 1 ? targetSizes.first.flatMap {
            OfflineBakePixelSize(width: $0.width, height: $0.height)
        } : nil
        let generation = companionBakeGeneration
        AppLogger.error(.wallpaper, "Scene companion poster scheduled", metadata: [
            "reason": reason,
            "autoBake": autoBakeEnabled,
            "contentRoot": contentRoot.path,
            "targetCount": posterTargets.count,
            "displayIDs": displayIDs.map(String.init).joined(separator: ","),
            "generation": generation
        ])

        Task(priority: .utility) {
            do {
                let record = await MainActor.run {
                    downloadedRecord(forResolvedContentRoot: contentRoot)
                }
                print(
                    "[ScenePosterDiag] record 查找: \(record?.item.id ?? "nil(将使用孤儿缓存ID, UI不会收到封面通知)") "
                        + "recordPath=\(record?.localFilePath ?? "nil") contentRoot=\(contentRoot.path)"
                )

                guard generation == companionBakeGeneration else {
                    print("[ScenePosterDiag] 中止(stale): record 查找后已被新应用取代 reason=\(reason)")
                    return
                }

                let activeTimeVariant = (record?.timeBakeBundle?.isEnabledAndActive == true)
                    ? record?.timeBakeBundle?.targetVariant(at: .now)
                    : nil
                let matchedArtifact: SceneBakeArtifact? = {
                    if let activeTimeVariant {
                        if let exact = activeTimeVariant.artifact,
                           isUsableBakedVideo(at: URL(fileURLWithPath: exact.videoPath)) {
                            return exact
                        }
                        return nil
                    }
                    return usableCurrentArtifact(from: record)
                }()
                if let artifact = matchedArtifact {
                    guard generation == companionBakeGeneration else { return }
                    if !desktopSourceAlreadyCommitted {
                        await syncRealtimeBakeToLockScreen(
                            artifact: artifact,
                            itemID: record?.item.id,
                            displayIDs: displayIDs,
                            reason: reason,
                            generation: generation,
                            preservingDesktopDisplayIDs: preservingDesktopDisplayIDs
                        )
                    }
                    print("[SceneOfflineBake] realtime companion bake cache hit (\(reason)): \(artifact.videoPath)")
                    return
                }

                guard autoBakeEnabled else {
                    // The common pre-render handoff already selected, extracted
                    // and published this Scene's exact frame. Do not replace it
                    // with a second post-render extraction and reset sampling.
                    guard !desktopSourceAlreadyCommitted else { return }
                    print(
                        "[ScenePosterDiag] 自动烘焙=off → 进入临时抽帧路径 reason=\(reason) "
                            + "targets=\(posterTargets.count) generation=\(generation)"
                    )
                    await generateTransientRealtimePosters(
                        contentRoot: contentRoot,
                        record: record,
                        targets: posterTargets,
                        reason: reason,
                        generation: generation,
                        preservingDesktopDisplayIDs: preservingDesktopDisplayIDs
                    )
                    return
                }

                guard generation == companionBakeGeneration else {
                    print("[SceneOfflineBake] realtime companion bake stale (\(reason)): superseded by newer apply")
                    return
                }

                let eligibility: SceneBakeEligibilitySnapshot
                if let existing = record?.sceneBakeEligibility,
                   SceneBakeEligibilityAnalyzer.isSameContentRoot(existing.contentRootPath, contentRoot.path),
               existing.analysisId == SceneBakeEligibilityAnalyzer.stableAnalysisId(for: contentRoot) {
                    eligibility = existing
                } else {
                    guard let analyzed = try await SceneBakeEligibilityAnalyzer.analyzeWithinGate(contentRoot: contentRoot) else {
                        print("[SceneOfflineBake] realtime companion bake skipped (\(reason)): insufficient memory for analysis")
                        return
                    }
                    eligibility = analyzed
                    guard generation == companionBakeGeneration else {
                        print("[SceneOfflineBake] realtime companion bake stale (\(reason)): superseded after analysis")
                        return
                    }
                    if let itemID = record?.item.id {
                        await MainActor.run {
                            MediaLibraryService.shared.attachSceneBakeEligibility(
                                itemID: itemID,
                                snapshot: eligibility,
                                triggerAutoBake: false
                            )
                        }
                    }
                }

                guard generation == companionBakeGeneration else { return }

                // 纯静态壁纸：跳过烘焙，改走渲染器抽帧封面
                if eligibility.isStaticScene == true {
                    print("[ScenePosterDiag] 自动烘焙=on 但场景纯静态 → 静态抽帧路径 reason=\(reason)")
                    await generateStaticScenePosters(
                        contentRoot: contentRoot,
                        eligibility: eligibility,
                        record: record,
                        targets: posterTargets,
                        reason: reason,
                        generation: generation,
                        syncToDisplays: !desktopSourceAlreadyCommitted,
                        preservingDesktopDisplayIDs: preservingDesktopDisplayIDs
                    )
                    return
                }
                if eligibility.isStaticScene == nil {
                    // 首次遇到该内容：先让渲染器判定是否纯静态，静态则抽帧并回写标记
                    let userProperties = SceneConfigOverrideService.mergedPropertiesJSON(
                        userPropertiesJSON: SceneWallpaperPropertiesService.propertiesOverrideJSON(
                            for: contentRoot.path
                        ),
                        for: contentRoot.path
                    )
                    let detectSize = posterTargets.map(\.size).max {
                        $0.width * $0.height < $1.width * $1.height
                    } ?? WallpaperPosterPixelSize(width: 1280, height: 720)
                    let detection = await runStaticDetection(
                        contentRoot: contentRoot,
                        size: detectSize,
                        userProperties: userProperties,
                        reason: reason
                    )
                    if detection.isStatic {
                        print("[ScenePosterDiag] 渲染器判定纯静态 → 静态抽帧路径 reason=\(reason)")
                        if let itemID = record?.item.id {
                            await MainActor.run {
                                MediaLibraryService.shared.attachSceneBakeEligibility(
                                    itemID: itemID,
                                    snapshot: eligibility.withStaticScene(
                                        true,
                                        reasons: Array(detection.reasons.prefix(8))
                                    ),
                                    triggerAutoBake: false
                                )
                            }
                        }
                        await generateStaticScenePosters(
                            contentRoot: contentRoot,
                            eligibility: eligibility,
                            record: record,
                            targets: posterTargets,
                            reason: reason,
                            generation: generation,
                            syncToDisplays: !desktopSourceAlreadyCommitted,
                            preservingDesktopDisplayIDs: preservingDesktopDisplayIDs,
                            detection: detection
                        )
                        return
                    }
                    print("[ScenePosterDiag] 渲染器判定动态 → 继续常规烘焙 reason=\(reason)")
                }

                let itemID = record?.item.id
                let displayTitle = record?.item.title
                let cacheItemID = itemID ?? stableOrphanCacheItemID(contentRootPath: contentRoot.path)
                let artifact = try await bake(
                    eligibility: eligibility,
                    contentRoot: contentRoot,
                    cacheItemID: cacheItemID,
                    renderer: .wallpaperWgpu,
                    persistArtifactToItemID: itemID,
                    progressItemID: itemID,
                    displayTitle: displayTitle,
                    isCompanion: true,
                    companionGeneration: generation,
                    outputSize: outputSize
                )
                guard generation == companionBakeGeneration else {
                    print("[SceneOfflineBake] realtime companion bake stale (\(reason)): superseded after bake")
                    return
                }
                print("[SceneOfflineBake] realtime companion bake finished (\(reason)): \(artifact.videoPath)")
                await syncRealtimeBakeToLockScreen(
                    artifact: artifact,
                    itemID: itemID,
                    displayIDs: displayIDs,
                    reason: reason,
                    generation: generation,
                    preservingDesktopDisplayIDs: preservingDesktopDisplayIDs
                )
            } catch {
                print("[SceneOfflineBake] realtime companion bake failed (\(reason)): \(error.localizedDescription)")
            }
        }
    }

    /// 自动烘焙关闭时的 Scene 静帧兜底。
    ///
    /// 临时 MP4 仅用于给 `AVAssetImageGenerator` 提供抽帧源：不会进入 SceneBakes、
    /// 不写 `sceneBakeArtifact`、不持久化任务，也不会进入视频优化队列。
    @MainActor
    private static func generateTransientRealtimePosters(
        contentRoot: URL,
        record: MediaDownloadRecord?,
        targets: [RealtimePosterTarget],
        reason: String,
        generation: UInt,
        preservingDesktopDisplayIDs: Set<UInt32> = []
    ) async {
        guard generation == companionBakeGeneration else {
            print("[ScenePosterDiag] 中止(stale): 进入临时抽帧前已被新应用取代 reason=\(reason)")
            return
        }
        // 抽帧缓存也供详情页/媒体库使用，与是否需要把静帧写回系统桌面无关。
        // `syncRealtimeStaticPoster` 会在系统壁纸同步关闭时自行跳过桌面写入。
        guard !targets.isEmpty else {
            print("[SceneOfflineBake] transient poster skipped (\(reason)): no target display geometry")
            return
        }

        let itemID = record?.item.id
        let posterCacheID = itemID ?? stableOrphanCacheItemID(contentRootPath: contentRoot.path)
        print(
            "[ScenePosterDiag] 临时抽帧开始: itemID=\(itemID ?? "nil") posterCacheID=\(posterCacheID) "
                + "targets=\(targets.map { "d\(String($0.displayID)):\($0.size.width)x\($0.size.height)" }.joined(separator: ","))"
        )

        let eligibility: SceneBakeEligibilitySnapshot
        if let existing = record?.sceneBakeEligibility,
           SceneBakeEligibilityAnalyzer.isSameContentRoot(existing.contentRootPath, contentRoot.path),
               existing.analysisId == SceneBakeEligibilityAnalyzer.stableAnalysisId(for: contentRoot) {
            eligibility = existing
            print("[ScenePosterDiag] 复用已有 eligibility analysisId=\(existing.analysisId.uuidString)")
        } else {
            do {
                guard let analyzed = try await SceneBakeEligibilityAnalyzer.analyzeWithinGate(contentRoot: contentRoot) else {
                    print("[SceneOfflineBake] transient poster skipped (\(reason)): insufficient memory for analysis")
                    return
                }
                eligibility = analyzed
                print("[ScenePosterDiag] 新分析 eligibility analysisId=\(analyzed.analysisId.uuidString)")
            } catch {
                print("[SceneOfflineBake] transient poster analysis failed (\(reason)): \(error.localizedDescription)")
                return
            }

            guard generation == companionBakeGeneration else {
                print("[ScenePosterDiag] 中止(stale): eligibility 分析后已被新应用取代 reason=\(reason)")
                return
            }
            if let itemID {
                MediaLibraryService.shared.attachSceneBakeEligibility(
                    itemID: itemID,
                    snapshot: eligibility,
                    triggerAutoBake: false
                )
            }
        }

        let posterProperties = effectiveSceneProperties(contentRoot: contentRoot)
        let activeTimeVariant = (record?.timeBakeBundle?.isEnabledAndActive == true)
            ? record?.timeBakeBundle?.targetVariant(at: .now)
            : nil
        let timeVariantSuffix = activeTimeVariant.map { "-tv-\($0.spec.sanitizedFileToken)" } ?? ""
        let groupedTargets = Dictionary(grouping: targets, by: \.size)
        let variantKeys = Dictionary(uniqueKeysWithValues: groupedTargets.keys.map { size in
            (size, realtimePosterVariantKey(eligibility: eligibility, size: size, userProperties: posterProperties) + timeVariantSuffix)
        })
        let orderedSizes = groupedTargets.keys.sorted {
            if $0.width != $1.width { return $0.width < $1.width }
            return $0.height < $1.height
        }
        let primarySize = targets.first?.size
        var postersBySize: [WallpaperPosterPixelSize: URL] = [:]
        var missingSizes: [WallpaperPosterPixelSize] = []

        for size in orderedSizes {
            guard generation == companionBakeGeneration else {
                print("[ScenePosterDiag] 中止(stale): 缓存检查循环中被新应用取代 reason=\(reason)")
                return
            }
            let variantKey = variantKeys[size]!
            if let cachedPoster = VideoThumbnailCache.shared
                .cachedSceneRealtimePosterFileURLIfExists(
                    itemID: posterCacheID,
                    variantKey: variantKey
                ) {
                print("[ScenePosterDiag] 抽帧缓存命中 size=\(size.width)x\(size.height): \(cachedPoster.lastPathComponent)")
                postersBySize[size] = cachedPoster
                await syncRealtimeStaticPoster(
                    cachedPoster,
                    displayIDs: groupedTargets[size, default: []].map(\.displayID),
                    reason: "\(reason), cached \(size.width)x\(size.height) transient poster",
                    generation: generation,
                    preservingDesktopDisplayIDs: preservingDesktopDisplayIDs
                )
            } else {
                missingSizes.append(size)
            }
        }

        if !missingSizes.isEmpty {
            print("[ScenePosterDiag] 待生成 poster 尺寸: \(missingSizes.map { "\($0.width)x\($0.height)" }.joined(separator: ","))")
            let userProperties = posterProperties
            let jobID = UUID()
            print("[ScenePosterDiag] 等待离线烘焙串行队列 job=\(jobID.uuidString.prefix(8))")
            await OfflineBakeSerialQueue.shared.waitForTurn(jobID: jobID)
            print("[ScenePosterDiag] 串行队列已放行 job=\(jobID.uuidString.prefix(8))")

            guard generation == companionBakeGeneration else {
                print("[ScenePosterDiag] 中止(stale): 串行队列等待期间被新应用取代 reason=\(reason)")
                await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
                return
            }

            for size in missingSizes {
                guard generation == companionBakeGeneration else {
                    print("[ScenePosterDiag] 中止(stale): 逐尺寸生成循环中被新应用取代 reason=\(reason)")
                    await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
                    return
                }
                let variantKey = variantKeys[size]!
                let displayIDs = groupedTargets[size, default: []].map(\.displayID)

                // 在等待 GPU 队列期间，另一个同场景请求可能已经写好了同尺寸 poster。
                if let cachedPoster = VideoThumbnailCache.shared
                    .cachedSceneRealtimePosterFileURLIfExists(
                        itemID: posterCacheID,
                        variantKey: variantKey
                    ) {
                    print("[ScenePosterDiag] 排队期间他请求已写好同尺寸 poster size=\(size.width)x\(size.height)")
                    postersBySize[size] = cachedPoster
                    await syncRealtimeStaticPoster(
                        cachedPoster,
                        displayIDs: displayIDs,
                        reason: "\(reason), shared \(size.width)x\(size.height) transient poster",
                        generation: generation,
                        preservingDesktopDisplayIDs: preservingDesktopDisplayIDs
                    )
                    continue
                }

        guard let posterURL = await bakeTransientRealtimePoster(
                    contentRoot: contentRoot,
                    eligibility: eligibility,
                    posterCacheID: posterCacheID,
                    variantKey: variantKey,
                    size: size,
                    userProperties: userProperties,
                    timeVariant: activeTimeVariant?.spec,
                    reason: reason,
                    generation: generation
                ) else {
                    print("[ScenePosterDiag] ⚠️ 单尺寸 poster 生成失败 size=\(size.width)x\(size.height)（上方应有具体失败日志）")
                    continue
                }

                guard generation == companionBakeGeneration else {
                    print("[ScenePosterDiag] 中止(stale): poster 已生成但随后被新应用取代，丢弃 size=\(size.width)x\(size.height)")
                    await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
                    return
                }
                postersBySize[size] = posterURL
                await syncRealtimeStaticPoster(
                    posterURL,
                    displayIDs: displayIDs,
                    reason: "\(reason), temporary 1s bake \(size.width)x\(size.height)",
                    generation: generation,
                    preservingDesktopDisplayIDs: preservingDesktopDisplayIDs
                )
                print(
                    "[SceneOfflineBake] transient poster finished (\(reason)) "
                        + "size=\(size.width)x\(size.height): \(posterURL.path)"
                )
            }

            await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
        }

        guard generation == companionBakeGeneration else {
            print("[ScenePosterDiag] 中止(stale): poster 全部就绪但被新应用取代，跳过 UI 封面通知 reason=\(reason)")
            return
        }
        if let itemID,
           let primarySize,
           let primaryPoster = postersBySize[primarySize] {
            if let activeTimeVariant {
                MediaLibraryService.shared.attachTimeBakeVariant(
                    itemID: itemID,
                    variantID: activeTimeVariant.id,
                    artifact: nil,
                    posterPath: primaryPoster.path
                )
            }
            // 同路径覆盖写入后必须清 Kingfisher 缓存，否则详情页/列表继续命中旧帧。
            let processor = DownsamplingImageProcessor(size: CGSize(width: 512, height: 512))
            try? await ImageCache.default.removeImage(forKey: primaryPoster.cacheKey)
            try? await ImageCache.default.removeImage(
                forKey: primaryPoster.cacheKey,
                processorIdentifier: processor.identifier
            )
            NotificationCenter.default.post(
                name: .sceneOfflineBakeThumbnailDidUpdate,
                object: itemID,
                userInfo: ["thumbnailURL": primaryPoster]
            )
            print("[ScenePosterDiag] ✅ 已发送封面更新通知 item=\(itemID) poster=\(primaryPoster.lastPathComponent)")
        } else {
            print(
                "[ScenePosterDiag] ⚠️ poster 生成完成但未发送 UI 通知: itemID=\(itemID ?? "nil") "
                    + "primarySize=\(primarySize.map { "\($0.width)x\($0.height)" } ?? "nil") "
                    + "postersBySize=\(postersBySize.map { "\($0.key.width)x\($0.key.height)" }.sorted().joined(separator: ",")) "
                    + "(itemID=nil 时封面文件写入孤儿缓存, 网格/详情页按 itemID 查不到)"
            )
        }
    }

    @MainActor
    private static func bakeTransientRealtimePoster(
        contentRoot: URL,
        eligibility: SceneBakeEligibilitySnapshot,
        posterCacheID: String,
        variantKey: String,
        size: WallpaperPosterPixelSize,
        userProperties: String?,
        timeVariant: TimeBakeVariantSpec? = nil,
        reason: String,
        generation: UInt?
    ) async -> URL? {
        if let generation {
            guard generation == companionBakeGeneration else {
                print("[ScenePosterDiag] 中止(stale): 临时烘焙启动前被新应用取代 size=\(size.width)x\(size.height)")
                return nil
            }
        }
        print(
            "[ScenePosterDiag] 开始临时烘焙 1s: posterCacheID=\(posterCacheID) size=\(size.width)x\(size.height) "
                + "contentRoot=\(contentRoot.lastPathComponent) generation=\(generation.map(String.init) ?? "none")"
                + (timeVariant.map { " timeVariant=\($0.variantID)@\($0.overrideTimeHHMM)" } ?? "")
        )
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WaifuX", isDirectory: true)
            .appendingPathComponent("TransientScenePosters", isDirectory: true)
        let temporaryVideoURL = temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).mp4")
        let temporarySidecarURL = temporaryVideoURL
            .deletingPathExtension()
            .appendingPathExtension("json")
        do {
            try FileManager.default.createDirectory(
                at: temporaryDirectory,
                withIntermediateDirectories: true
            )
        } catch {
            print("[SceneOfflineBake] transient poster setup failed (\(reason)): \(error.localizedDescription)")
            return nil
        }
        defer {
            try? FileManager.default.removeItem(at: temporaryVideoURL)
            try? FileManager.default.removeItem(at: temporarySidecarURL)
        }

        let artifact: SceneBakeArtifact
        do {
            artifact = try await bakeWithWallpaperWgpu(
                contentRoot: contentRoot,
                outURL: temporaryVideoURL,
                eligibility: eligibility,
                width: size.width,
                height: size.height,
                fps: min(resolvedBakeFPS(requestedFPS: nil), 30),
                durationSeconds: 1,
                userProperties: userProperties,
                progress: nil,
                isCompanion: generation != nil,
                companionGeneration: generation,
                timeVariant: timeVariant
            )
        } catch {
            print(
                "[SceneOfflineBake] transient poster bake failed (\(reason)) "
                    + "size=\(size.width)x\(size.height): \(error.localizedDescription)"
            )
            return nil
        }

        if let generation {
            guard generation == companionBakeGeneration else {
                print("[ScenePosterDiag] 中止(stale): 临时烘焙 1s 完成但被新应用取代，不抽帧 size=\(size.width)x\(size.height)")
                return nil
            }
        }
        let videoURL = URL(fileURLWithPath: artifact.videoPath)
        guard isUsableBakedVideo(at: videoURL),
              let posterURL = await VideoThumbnailCache.shared.sceneRealtimePosterJPEGFileURL(
                  forLocalVideo: videoURL,
                  itemID: posterCacheID,
                  variantKey: variantKey,
                  targetWidth: size.width,
                  targetHeight: size.height
              ) else {
            print(
                "[SceneOfflineBake] transient poster extraction failed (\(reason)) "
                    + "size=\(size.width)x\(size.height): \(temporaryVideoURL.path)"
            )
            return nil
        }
        return posterURL
    }

    // MARK: - 纯静态 scene 检测（detect-static）与静态抽帧

    /// `wallpaper-wgpu detect-static` 的解析结果。
    struct SceneStaticDetectionResult: Sendable {
        let isStatic: Bool
        /// 渲染器发现的动态来源（isStatic == false 时用于诊断日志）。
        let reasons: [String]
        /// 静态时渲染器输出的整屏 PNG（临时文件）。**调用方负责用完后删除。**
        let frameURL: URL?
        /// `--clean` 之后可见对象是否读取了 `engine.timeOfDay` 或 `g_Daytime`。
        let usesTimeOfDay: Bool
        /// `--clean` 之后可见对象是否读取了墙钟 `Date` 或 AM/PM 精灵帧。
        let usesWallClock: Bool

        init(
            isStatic: Bool,
            reasons: [String],
            frameURL: URL?,
            usesTimeOfDay: Bool = false,
            usesWallClock: Bool = false
        ) {
            self.isStatic = isStatic
            self.reasons = reasons
            self.frameURL = frameURL
            self.usesTimeOfDay = usesTimeOfDay
            self.usesWallClock = usesWallClock
        }
    }

    /// 静态检测使用的渲染尺寸：主屏像素尺寸（影响单帧输出分辨率与检测开销）。
    static func preferredStaticDetectionSize() -> WallpaperPosterPixelSize {
        let (width, height) = mainDisplayPixelSize()
        return WallpaperPosterPixelSize(width: width, height: height)
    }

    /// 调用渲染器 `detect-static` 判断 scene 是否纯静态。
    ///
    /// 检测在 wallpaper-wgpu materialize 之后进行（shader uniform/动画/粒子分析 +
    /// 两帧像素验证），比 App 侧 JSON 关键词启发式准确。子进程失败或超时一律按
    /// 「非静态」保守回退，保证最坏情况只是退化为现有烘焙路径。
    static func runStaticDetection(
        contentRoot: URL,
        size: WallpaperPosterPixelSize,
        userProperties: String?,
        overrideTimeHHMM: String? = nil,
        reason: String
    ) async -> SceneStaticDetectionResult {
        guard let wgpuBinary = WallpaperEngineXBridge.resolvedCLIExecutableURL() else {
            print("[SceneStaticDetect] 跳过 (\(reason)): 未找到 wallpaper-wgpu")
            return SceneStaticDetectionResult(isStatic: false, reasons: [], frameURL: nil)
        }

        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WaifuX", isDirectory: true)
            .appendingPathComponent("StaticSceneDetection", isDirectory: true)
        let frameOutURL = temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        try? FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)

        var args = [
            "detect-static",
            contentRoot.path,
            "--size", "\(size.width)x\(size.height)",
            "--clean",
            "--frame-out", frameOutURL.path,
        ]
        if let assets = await WallpaperEngineEmbeddedAssets.awaitAssetsReady(), !assets.isEmpty {
            args += ["--assets", assets]
        }
        if let userProperties, !userProperties.isEmpty {
            args += ["--user-properties", userProperties]
        }
        if let overrideTimeHHMM, !overrideTimeHHMM.isEmpty {
            args += ["--override-time", overrideTimeHHMM]
        }

        // 检测与烘焙共用 GPU 串行队列，避免与 in-flight bake 并发抢 GPU
        let queueJobID = UUID()
        await OfflineBakeSerialQueue.shared.waitForTurn(jobID: queueJobID)
        let result = await runDetectStaticProcess(
            wgpuBinary: wgpuBinary,
            args: args,
            frameOutURL: frameOutURL,
            reason: reason
        )
        await OfflineBakeSerialQueue.shared.leave(jobID: queueJobID)
        return result
    }

    /// 调用 `wallpaper-wgpu probe-time` 对 Scene 壁纸执行跨时段视觉差分探测（自动聚类 1/2/3/4 变体）。
    static func probeTimeVariants(
        contentRoot: URL,
        userProperties: String? = nil,
        times: [String] = ["03:00", "07:00", "12:00", "18:00"],
        reason: String
    ) async -> TimeBakeProbeReport? {
        guard let wgpuBinary = WallpaperEngineXBridge.resolvedCLIExecutableURL() else {
            print("[SceneTimeProbe] 跳过 (\(reason)): 未找到 wallpaper-wgpu")
            return nil
        }
        let effectiveProps: String?
        if let userProperties {
            effectiveProps = userProperties
        } else {
            effectiveProps = await MainActor.run {
                SceneConfigOverrideService.mergedPropertiesJSON(
                    userPropertiesJSON: SceneWallpaperPropertiesService.propertiesOverrideJSON(
                        for: contentRoot.path
                    ),
                    for: contentRoot.path
                )
            }
        }

        var args = [
            "probe-time",
            contentRoot.path,
            "--times", times.joined(separator: ","),
            "--size", "320x180",
            "--clean",
            "--mae-threshold", "2.0"
        ]
        if let assets = await WallpaperEngineEmbeddedAssets.awaitAssetsReady(), !assets.isEmpty {
            args += ["--assets", assets]
        }
        if let effectiveProps, !effectiveProps.isEmpty {
            args += ["--user-properties", effectiveProps]
        }

        let queueJobID = UUID()
        await OfflineBakeSerialQueue.shared.waitForTurn(jobID: queueJobID)
        let report = await runProbeTimeProcess(wgpuBinary: wgpuBinary, args: args, reason: reason)
        await OfflineBakeSerialQueue.shared.leave(jobID: queueJobID)
        return report
    }

    /// 解析渲染器 `probe-time` 输出的 `TIME_PROBE:{...}` 行（Scene 与 Web 共用）。
    static func parseTimeProbeStdout(_ text: String) -> TimeBakeProbeReport? {
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("TIME_PROBE:") else { continue }
            let jsonStr = String(trimmed.dropFirst("TIME_PROBE:".count))
            guard let data = jsonStr.data(using: .utf8),
                  let report = try? JSONDecoder().decode(TimeBakeProbeReport.self, from: data) else {
                continue
            }
            return report
        }
        return nil
    }

    private static func runProbeTimeProcess(
        wgpuBinary: URL,
        args: [String],
        reason: String
    ) async -> TimeBakeProbeReport? {
        final class BufferBox: @unchecked Sendable { var data = Data() }
        let stdoutBox = BufferBox()
        let stderrBox = BufferBox()
        let process = Process()
        process.executableURL = wgpuBinary
        process.currentDirectoryURL = wgpuBinary.deletingLastPathComponent()
        process.arguments = args
        var env = rendererLaunchEnvironment(for: wgpuBinary)
        env["RUST_LOG"] = env["RUST_LOG"] ?? "warn"
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            stdoutBox.data.append(handle.availableData)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            stderrBox.data.append(handle.availableData)
        }
        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            print("[SceneTimeProbe] 启动失败 (\(reason)): \(error.localizedDescription)")
            return nil
        }
        let pid = process.processIdentifier
        await MainActor.run {
            SceneBakeProcessController.shared.attach(
                process: process,
                isCompanion: true,
                footprintLimitBytes: SceneBakeProcessController.footprintLimitBytes(width: 1280, height: 720)
            )
        }
        let deadline = Date().addingTimeInterval(120)
        while process.isRunning && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if process.isRunning {
            process.terminate()
        }
        while process.isRunning {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        await MainActor.run { SceneBakeProcessController.shared.finish(pid: pid) }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil

        guard process.terminationStatus == 0,
              let text = String(data: stdoutBox.data, encoding: .utf8) else {
            let tail = String(data: stderrBox.data.suffix(300), encoding: .utf8) ?? ""
            print("[SceneTimeProbe] 探测失败 exit=\(process.terminationStatus) (\(reason)) stderr=\(tail)")
            return nil
        }
        return parseTimeProbeStdout(text)
    }

    /// 为纯静态但随时间切图的 Scene 壁纸生成某个独立变体的抽帧 JPEG（绝不覆盖其它变体封面）。
    @MainActor
    static func generateStaticTimeVariantPoster(
        contentRoot: URL,
        eligibility: SceneBakeEligibilitySnapshot,
        itemID: String,
        variant: TimeBakeVariantSpec,
        reason: String,
        outputSize: OfflineBakePixelSize? = nil
    ) async -> URL? {
        let size = outputSize.map { WallpaperPosterPixelSize(width: $0.width, height: $0.height) } ?? preferredStaticDetectionSize()
        let userProperties = SceneConfigOverrideService.mergedPropertiesJSON(
            userPropertiesJSON: SceneWallpaperPropertiesService.propertiesOverrideJSON(
                for: contentRoot.path
            ),
            for: contentRoot.path
        )
        let detection = await runStaticDetection(
            contentRoot: contentRoot,
            size: size,
            userProperties: userProperties,
            overrideTimeHHMM: variant.overrideTimeHHMM,
            reason: "\(reason):variant-\(variant.variantID)"
        )
        guard let frameURL = detection.frameURL else { return nil }
        defer { try? FileManager.default.removeItem(at: frameURL) }

        let variantKey = "\(realtimePosterVariantKey(eligibility: eligibility, size: size))-tv-\(variant.sanitizedFileToken)"
        let posterURL = await VideoThumbnailCache.shared.sceneRealtimePosterJPEGFileURL(
            forImageFile: frameURL,
            itemID: itemID,
            variantKey: variantKey,
            targetWidth: size.width,
            targetHeight: size.height,
            forceRegenerate: true
        )
        if let posterURL {
            MediaLibraryService.shared.attachTimeBakeVariant(
                itemID: itemID,
                variantID: variant.variantID,
                artifact: nil,
                posterPath: posterURL.path,
                posterSampleMinute: variant.sampleMinuteOfDay
            )
        }
        return posterURL
    }

    /// 为关闭自动烘焙的动态 Scene 壁纸按指定时间变体做 1s 临时抽帧（只留高清 JPEG，删临时 MP4），
    /// 供锁屏、详情页封面和媒体库在无完整烘焙 MP4 时也能随昼夜自适应切换。
    @MainActor
    static func generateRealtimeTimeVariantPoster(
        contentRoot: URL,
        eligibility: SceneBakeEligibilitySnapshot,
        itemID: String,
        variant: TimeBakeVariantSpec,
        reason: String,
        forceRegenerate: Bool = false
    ) async -> URL? {
        let size = realtimePosterTargets(for: nil).first?.size ?? preferredStaticDetectionSize()
        let userProperties = effectiveSceneProperties(contentRoot: contentRoot)
        let variantKey = "\(realtimePosterVariantKey(eligibility: eligibility, size: size, userProperties: userProperties))-tv-\(variant.sanitizedFileToken)"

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

        guard SystemMemoryPressure.hasRoomForSceneOfflineBake() else { return nil }
        let queueJobID = UUID()
        await OfflineBakeSerialQueue.shared.waitForTurn(jobID: queueJobID)
        let posterURL = await bakeTransientRealtimePoster(
            contentRoot: contentRoot,
            eligibility: eligibility,
            posterCacheID: itemID,
            variantKey: variantKey,
            size: size,
            userProperties: userProperties,
            timeVariant: variant,
            reason: "\(reason):variant-\(variant.variantID)",
            generation: nil
        )
        await OfflineBakeSerialQueue.shared.leave(jobID: queueJobID)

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

    /// 静态检测判定 + 结果回写 + 抽帧封面的组合入口（详情页等非伴生上下文使用）。
    /// 返回检测结果；静态时已回写 `isStaticScene` 标记。
    @MainActor
    static func detectStaticScene(
        contentRoot: URL,
        eligibility: SceneBakeEligibilitySnapshot,
        itemID: String?,
        reason: String
    ) async -> SceneStaticDetectionResult {
        let userProperties = SceneConfigOverrideService.mergedPropertiesJSON(
            userPropertiesJSON: SceneWallpaperPropertiesService.propertiesOverrideJSON(
                for: contentRoot.path
            ),
            for: contentRoot.path
        )
        let detection = await runStaticDetection(
            contentRoot: contentRoot,
            size: preferredStaticDetectionSize(),
            userProperties: userProperties,
            reason: reason
        )
        if detection.isStatic, let itemID {
            persistStaticSceneFlag(itemID: itemID, eligibility: eligibility, reasons: detection.reasons)
        }
        return detection
    }

    @MainActor
    private static func persistStaticSceneFlag(
        itemID: String,
        eligibility: SceneBakeEligibilitySnapshot,
        reasons: [String]
    ) {
        MediaLibraryService.shared.attachSceneBakeEligibility(
            itemID: itemID,
            snapshot: eligibility.withStaticScene(true, reasons: Array(reasons.prefix(8))),
            triggerAutoBake: false
        )
        print("[SceneStaticDetect] 已回写 isStaticScene=true item=\(itemID)")
    }

    /// 纯静态 scene 的抽帧封面路径：渲染器 `detect-static` 直接产出整屏 PNG，
    /// 不烘 1 秒 MP4。缓存键与临时抽帧一致（`scene_realtime_<id>_<analysisId_尺寸>`），
    /// UI/锁屏消费方无感。
    ///
    /// - Parameters:
    ///   - generation: 伴生代数；`nil` 表示非伴生上下文（下载后自动抽帧），不做代数失效检查。
    ///   - syncToDisplays: 是否把静帧推送回系统桌面/锁屏（仅伴生上下文为 true）。
    ///   - detection: 调用方已持有的检测结果；为 nil 且存在缺失尺寸时现场检测并回写标记。
    @MainActor
    private static func generateStaticScenePosters(
        contentRoot: URL,
        eligibility: SceneBakeEligibilitySnapshot,
        record: MediaDownloadRecord?,
        targets: [RealtimePosterTarget],
        reason: String,
        generation: UInt?,
        syncToDisplays: Bool,
        preservingDesktopDisplayIDs: Set<UInt32> = [],
        detection precomputed: SceneStaticDetectionResult? = nil
    ) async {
        guard generation.map({ $0 == companionBakeGeneration }) ?? true else {
            print("[ScenePosterDiag] 中止(stale): 静态抽帧启动前被新应用取代 reason=\(reason)")
            return
        }
        guard !targets.isEmpty else {
            print("[SceneOfflineBake] static poster skipped (\(reason)): no target display geometry")
            return
        }

        let itemID = record?.item.id
        let posterCacheID = itemID ?? stableOrphanCacheItemID(contentRootPath: contentRoot.path)
        print(
            "[ScenePosterDiag] 静态抽帧开始: itemID=\(itemID ?? "nil") posterCacheID=\(posterCacheID) "
                + "targets=\(targets.count) reason=\(reason)"
        )

        let posterProperties = effectiveSceneProperties(contentRoot: contentRoot)
        let activeTimeVariant = (record?.timeBakeBundle?.isEnabledAndActive == true)
            ? record?.timeBakeBundle?.targetVariant(at: .now)
            : nil
        let timeVariantSuffix = activeTimeVariant.map { "-tv-\($0.spec.sanitizedFileToken)" } ?? ""
        let groupedTargets = Dictionary(grouping: targets, by: \.size)
        let variantKeys = Dictionary(uniqueKeysWithValues: groupedTargets.keys.map { size in
            (size, realtimePosterVariantKey(eligibility: eligibility, size: size, userProperties: posterProperties) + timeVariantSuffix)
        })
        let orderedSizes = groupedTargets.keys.sorted {
            if $0.width != $1.width { return $0.width < $1.width }
            return $0.height < $1.height
        }
        let primarySize = targets.first?.size
        var postersBySize: [WallpaperPosterPixelSize: URL] = [:]
        var missingSizes: [WallpaperPosterPixelSize] = []

        for size in orderedSizes {
            guard generation.map({ $0 == companionBakeGeneration }) ?? true else { return }
            let variantKey = variantKeys[size]!
            if let cachedPoster = VideoThumbnailCache.shared
                .cachedSceneRealtimePosterFileURLIfExists(
                    itemID: posterCacheID,
                    variantKey: variantKey
                ) {
                print("[ScenePosterDiag] 静态抽帧缓存命中 size=\(size.width)x\(size.height): \(cachedPoster.lastPathComponent)")
                postersBySize[size] = cachedPoster
                if syncToDisplays {
                    await syncRealtimeStaticPoster(
                        cachedPoster,
                        displayIDs: groupedTargets[size, default: []].map(\.displayID),
                        reason: "\(reason), cached \(size.width)x\(size.height) static poster",
                        generation: generation ?? 0,
                        preservingDesktopDisplayIDs: preservingDesktopDisplayIDs
                    )
                }
            } else {
                missingSizes.append(size)
            }
        }

        guard !missingSizes.isEmpty else {
            finishStaticScenePosters(
                itemID: itemID,
                postersBySize: postersBySize,
                primarySize: primarySize,
                reason: reason,
                generation: generation
            )
            return
        }

        // 需要产出单帧：优先复用调用方检测结果，否则现场检测（largest 尺寸一次成型）
        var detection = precomputed
        if detection == nil {
            let detectSize = missingSizes.last ?? preferredStaticDetectionSize()
            let userProperties = posterProperties
            let result = await runStaticDetection(
                contentRoot: contentRoot,
                size: detectSize,
                userProperties: userProperties,
                reason: reason
            )
            detection = result
            if result.isStatic, let itemID {
                persistStaticSceneFlag(itemID: itemID, eligibility: eligibility, reasons: result.reasons)
            }
        }
        guard let detection, detection.isStatic, let frameURL = detection.frameURL else {
            print("[ScenePosterDiag] ⚠️ 静态抽帧中止 (\(reason)): 检测结果非静态或缺少单帧（标记与实际不一致，回退常规路径）")
            return
        }
        defer { try? FileManager.default.removeItem(at: frameURL) }

        for size in missingSizes {
            guard generation.map({ $0 == companionBakeGeneration }) ?? true else { return }
            let variantKey = variantKeys[size]!

            // 排队/检测期间，另一个同场景请求可能已经写好了同尺寸 poster
            if let cachedPoster = VideoThumbnailCache.shared
                .cachedSceneRealtimePosterFileURLIfExists(
                    itemID: posterCacheID,
                    variantKey: variantKey
                ) {
                print("[ScenePosterDiag] 检测期间他请求已写好同尺寸 poster size=\(size.width)x\(size.height)")
                postersBySize[size] = cachedPoster
                if syncToDisplays {
                    await syncRealtimeStaticPoster(
                        cachedPoster,
                        displayIDs: groupedTargets[size, default: []].map(\.displayID),
                        reason: "\(reason), shared \(size.width)x\(size.height) static poster",
                        generation: generation ?? 0,
                        preservingDesktopDisplayIDs: preservingDesktopDisplayIDs
                    )
                }
                continue
            }

            guard let posterURL = await VideoThumbnailCache.shared.sceneRealtimePosterJPEGFileURL(
                forImageFile: frameURL,
                itemID: posterCacheID,
                variantKey: variantKey,
                targetWidth: size.width,
                targetHeight: size.height
            ) else {
                print("[ScenePosterDiag] ⚠️ 静态单帧 JPEG 落盘失败 size=\(size.width)x\(size.height) (\(reason))")
                continue
            }
            postersBySize[size] = posterURL
            if syncToDisplays {
                await syncRealtimeStaticPoster(
                    posterURL,
                    displayIDs: groupedTargets[size, default: []].map(\.displayID),
                    reason: "\(reason), renderer static frame \(size.width)x\(size.height)",
                    generation: generation ?? 0,
                    preservingDesktopDisplayIDs: preservingDesktopDisplayIDs
                )
            }
            print("[SceneOfflineBake] static poster finished (\(reason)) size=\(size.width)x\(size.height): \(posterURL.path)")
        }

        finishStaticScenePosters(
            itemID: itemID,
            postersBySize: postersBySize,
            primarySize: primarySize,
            activeTimeVariant: activeTimeVariant,
            reason: reason,
            generation: generation
        )
    }

    /// 静态抽帧收尾：清 Kingfisher 缓存并发送封面更新通知（与临时抽帧一致）。
    @MainActor
    private static func finishStaticScenePosters(
        itemID: String?,
        postersBySize: [WallpaperPosterPixelSize: URL],
        primarySize: WallpaperPosterPixelSize?,
        activeTimeVariant: TimeBakeVariant? = nil,
        reason: String,
        generation: UInt?
    ) {
        guard generation.map({ $0 == companionBakeGeneration }) ?? true else {
            print("[ScenePosterDiag] 中止(stale): poster 全部就绪但被新应用取代，跳过 UI 封面通知 reason=\(reason)")
            return
        }
        if let itemID,
           let primarySize,
           let primaryPoster = postersBySize[primarySize] {
            if let activeTimeVariant {
                MediaLibraryService.shared.attachTimeBakeVariant(
                    itemID: itemID,
                    variantID: activeTimeVariant.id,
                    artifact: nil,
                    posterPath: primaryPoster.path
                )
            }
            // 同路径覆盖写入后必须清 Kingfisher 缓存，否则详情页/列表继续命中旧帧。
            let processor = DownsamplingImageProcessor(size: CGSize(width: 512, height: 512))
            Task {
                try? await ImageCache.default.removeImage(forKey: primaryPoster.cacheKey)
                try? await ImageCache.default.removeImage(
                    forKey: primaryPoster.cacheKey,
                    processorIdentifier: processor.identifier
                )
                NotificationCenter.default.post(
                    name: .sceneOfflineBakeThumbnailDidUpdate,
                    object: itemID,
                    userInfo: ["thumbnailURL": primaryPoster]
                )
            }
            print("[ScenePosterDiag] ✅ 静态抽帧完成 item=\(itemID) poster=\(primaryPoster.lastPathComponent)")
        } else {
            print(
                "[ScenePosterDiag] ⚠️ 静态抽帧完成但未发送 UI 通知: itemID=\(itemID ?? "nil") "
                    + "primarySize=\(primarySize.map { "\($0.width)x\($0.height)" } ?? "nil") (\(reason))"
            )
        }
    }

    /// 运行 detect-static 子进程并解析 stdout 的 `STATIC_SCENE:` 结果行。
    private static func runDetectStaticProcess(
        wgpuBinary: URL,
        args: [String],
        frameOutURL: URL,
        reason: String
    ) async -> SceneStaticDetectionResult {
        final class BufferBox: @unchecked Sendable {
            var data = Data()
        }
        let stdoutBox = BufferBox()
        let stderrBox = BufferBox()

        let process = Process()
        process.executableURL = wgpuBinary
        process.currentDirectoryURL = wgpuBinary.deletingLastPathComponent()
        process.arguments = args
        var env = rendererLaunchEnvironment(for: wgpuBinary)
        env["RUST_LOG"] = env["RUST_LOG"] ?? "warn"
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            stdoutBox.data.append(handle.availableData)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            stderrBox.data.append(handle.availableData)
            if stderrBox.data.count > 256 * 1024 {
                stderrBox.data.removeFirst(stderrBox.data.count - 256 * 1024)
            }
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            print("[SceneStaticDetect] 启动失败 (\(reason)): \(error.localizedDescription)")
            return SceneStaticDetectionResult(isStatic: false, reasons: [], frameURL: nil)
        }
        let processID = process.processIdentifier
        let detectFootprint = SceneBakeProcessController.footprintLimitBytes(width: 1920, height: 1080)
        await MainActor.run {
            SceneBakeProcessController.shared.attach(
                process: process,
                isCompanion: true,
                footprintLimitBytes: detectFootprint
            )
        }
        print("[SceneOfflineBake] 启动 wallpaper-wgpu detect-static (\(reason)): \(args.joined(separator: " "))")

        // 轮询等待退出（与 bake 相同模式，规避 waitUntilExit 阻塞协作线程），180s 超时
        let deadline = Date().addingTimeInterval(180)
        while process.isRunning && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if process.isRunning {
            print("[SceneStaticDetect] 检测超时 (180s)，终止 (\(reason))")
            process.terminate()
            var gracefulDeadline = Date().addingTimeInterval(10)
            while process.isRunning && Date() < gracefulDeadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if process.isRunning { process.interrupt() }
        }
        while process.isRunning {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        await MainActor.run { SceneBakeProcessController.shared.finish(pid: processID) }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil

        let exitStatus = process.terminationStatus
        let conservativeFailure = SceneStaticDetectionResult(isStatic: false, reasons: [], frameURL: nil)
        guard exitStatus == 0 else {
            let tail = String(data: stderrBox.data.suffix(400), encoding: .utf8) ?? ""
            print("[SceneStaticDetect] 检测失败 exit=\(exitStatus) (\(reason)) stderr=\(tail)")
            return conservativeFailure
        }
        guard let text = String(data: stdoutBox.data, encoding: .utf8) else {
            print("[SceneStaticDetect] stdout 非 UTF-8 (\(reason))，按非静态处理")
            return conservativeFailure
        }

        var isStatic: Bool?
        var reasons: [String] = []
        var usesTimeOfDay = false
        var usesWallClock = false
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("STATIC_SCENE:") else { continue }
            let jsonStr = String(trimmed.dropFirst("STATIC_SCENE:".count))
            guard let jsonData = jsonStr.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  let staticFlag = dict["static"] as? Bool else {
                continue
            }
            isStatic = staticFlag
            reasons = (dict["reasons"] as? [String]) ?? []
            usesTimeOfDay = (dict["usesTimeOfDay"] as? Bool) ?? false
            usesWallClock = (dict["usesWallClock"] as? Bool) ?? false
            break
        }
        guard let staticFlag = isStatic else {
            print("[SceneStaticDetect] 未找到 STATIC_SCENE 结果行 (\(reason))，按非静态处理")
            return conservativeFailure
        }

        if staticFlag {
            let hasFrame = FileManager.default.fileExists(atPath: frameOutURL.path)
            if !hasFrame {
                print("[SceneStaticDetect] ⚠️ 判定静态但未产出单帧 (\(reason))，按非静态处理")
                return conservativeFailure
            }
            print("[SceneStaticDetect] 结果 (\(reason)): 纯静态 ✓ frame=\(frameOutURL.lastPathComponent)")
            return SceneStaticDetectionResult(
                isStatic: true,
                reasons: [],
                frameURL: frameOutURL,
                usesTimeOfDay: usesTimeOfDay,
                usesWallClock: usesWallClock
            )
        }
        print(
            "[SceneStaticDetect] 结果 (\(reason)): 动态（\(reasons.count) 项来源） "
                + "\(reasons.prefix(6).joined(separator: " | "))"
        )
        return SceneStaticDetectionResult(
            isStatic: false,
            reasons: reasons,
            frameURL: nil,
            usesTimeOfDay: usesTimeOfDay,
            usesWallClock: usesWallClock
        )
    }

    @MainActor
    private static func syncRealtimeBakeToLockScreen(
        artifact: SceneBakeArtifact,
        itemID: String?,
        displayIDs: [UInt32],
        reason: String,
        generation: UInt? = nil,
        preservingDesktopDisplayIDs: Set<UInt32> = []
    ) async {
        guard generation.map({ $0 == companionBakeGeneration }) ?? true else { return }
        let videoURL = URL(fileURLWithPath: artifact.videoPath)
        guard isUsableBakedVideo(at: videoURL) else { return }

        if #available(macOS 26.0, *), VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection {
            // 动态锁屏开启：推送烘焙视频到锁屏实例
            guard !displayIDs.isEmpty else { return }
            let videoID = itemID ?? URL(fileURLWithPath: artifact.videoPath).deletingPathExtension().lastPathComponent
            _ = await LockScreenWallpaperService.shared.switchActiveInstancesToLocalDecode(
                videoURL: videoURL,
                videoID: videoID,
                displayIDs: displayIDs,
                waitForReady: true
            )
            guard generation.map({ $0 == companionBakeGeneration }) ?? true else { return }
            print("[SceneOfflineBake] realtime companion bake synced lock screen (\(reason)): display=\(displayIDs) video=\(videoID)")
        } else {
            let inferredVariantID = VideoThumbnailCache.inferredTimeVariantID(fromBakedVideoURL: videoURL)
            let resolvedPosterURL: URL?
            if let itemID {
                resolvedPosterURL = await ensureSceneBakePosterAndNotify(
                    itemID: itemID,
                    videoURL: videoURL,
                    variantID: inferredVariantID
                )
            } else {
                resolvedPosterURL = await VideoThumbnailCache.shared.lockScreenPosterURL(
                    forLocalVideo: videoURL,
                    fallbackPosterURL: nil
                )
            }
            guard let posterURL = resolvedPosterURL else {
                print("[SceneOfflineBake] realtime companion bake could not generate desktop poster (\(reason)): \(videoURL.path)")
                return
            }
            guard generation.map({ $0 == companionBakeGeneration }) ?? true else { return }
            await syncRealtimeStaticPoster(
                posterURL,
                displayIDs: displayIDs,
                reason: reason,
                generation: generation,
                preservingDesktopDisplayIDs: preservingDesktopDisplayIDs
            )
        }
    }

    /// 将已抽出的静帧推送到当前可用的静态承载层。
    ///
    /// 将实时抽帧静图推送至目标显示器的锁屏（动态锁屏开启时）或系统静态壁纸（系统同步开启时）。
    @MainActor
    static func pushRealtimeStaticPosterToDisplays(
        _ posterURL: URL,
        displayIDs: [UInt32],
        reason: String
    ) async {
        await syncRealtimeStaticPoster(
            posterURL,
            displayIDs: displayIDs,
            reason: reason,
            generation: nil
        )
    }

    /// 动态锁屏开启时使用静态图片源，避免短暂的 1 秒 MP4 被删除后仍被扩展引用。
    @MainActor
    private static func syncRealtimeStaticPoster(
        _ posterURL: URL,
        displayIDs: [UInt32],
        reason: String,
        generation: UInt? = nil,
        preservingDesktopDisplayIDs: Set<UInt32> = []
    ) async {
        guard generation.map({ $0 == companionBakeGeneration }) ?? true else { return }
        if #available(macOS 26.0, *), VideoWallpaperManager.shared.shouldPreserveLockScreenWallpaperSelection {
            guard !displayIDs.isEmpty else {
                print("[SceneOfflineBake] static poster skipped (\(reason)): no lock-screen display IDs")
                return
            }
            do {
                try await LockScreenWallpaperService.shared.cacheStaticImageSource(
                    imageURL: posterURL,
                    displayIDs: displayIDs,
                    waitForReady: true
                )
                guard generation.map({ $0 == companionBakeGeneration }) ?? true else { return }
                print("[SceneOfflineBake] set lock-screen static poster (\(reason)): display=\(displayIDs) poster=\(posterURL.path)")
            } catch {
                print("[SceneOfflineBake] failed to set lock-screen static poster (\(reason)): \(error.localizedDescription)")
            }
            return
        }

        // 系统壁纸同步关闭时桌面由实时 scene 渲染，不得偷偷改系统壁纸。
        guard VideoWallpaperManager.shared.isSystemWallpaperSyncEnabled else {
            print("[SceneOfflineBake] system wallpaper sync disabled; skipped static poster (\(reason))")
            return
        }

        let candidateScreens: [NSScreen]
        if displayIDs.isEmpty {
            // 调用方未指定 → 退回历史行为（兼容无显示器信息的路径）
            candidateScreens = NSScreen.screens
        } else {
            let idSet = Set(displayIDs)
            candidateScreens = NSScreen.screens.filter { screen in
                guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return false
                }
                return idSet.contains(n.uint32Value)
            }
        }
        // Only ordinary system-desktop writes are filtered. The lock-screen
        // branch above must retain its complete source-push target list.
        // Keep generation/cache work for every screen, but never replace a
        // pre-show desktop frame under an already opaque Scene window.
        let targetScreens = candidateScreens.filter { screen in
            guard !preservingDesktopDisplayIDs.isEmpty else { return true }
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return !preservingDesktopDisplayIDs.contains(number.uint32Value)
        }
        guard !targetScreens.isEmpty else {
            print("[SceneOfflineBake] static poster has no matching display (\(reason)): display=\(displayIDs)")
            return
        }

        let fillOptions: [NSWorkspace.DesktopImageOptionKey: Any] = [
            .imageScaling: NSNumber(value: NSImageScaling.scaleProportionallyUpOrDown.rawValue),
            .allowClipping: true
        ]
        var appliedScreens = 0
        var appliedTargetScreens: [NSScreen] = []
        for screen in targetScreens {
            do {
                try NSWorkspace.shared.setDesktopImageURLForAllSpaces(posterURL, for: screen, options: fillOptions)
                DesktopWallpaperSyncManager.shared.registerWallpaperSet(posterURL, for: screen, options: fillOptions)
                appliedScreens += 1
                appliedTargetScreens.append(screen)
            } catch {
                print("[SceneOfflineBake] failed to set desktop poster (\(reason)) on \(screen.localizedName): \(error.localizedDescription)")
            }
        }
        print("[SceneOfflineBake] set desktop static poster (\(reason)) on \(appliedScreens)/\(targetScreens.count) screen(s) display=\(displayIDs): \(posterURL.path)")
        if !appliedTargetScreens.isEmpty {
            // Scene 窗口在 wgpu 进程（宿主无法 orderOut）：暂无可靠的菜单栏
            // 重采样触发手段（Finder update / 通知 / 私有 API 均已实测无效）。
            // 菜单栏 backdrop 有 ~10s 懒重采样兜底，或用户切换 App 时自然更新。
        }
    }

    @MainActor
    static func isRendererAvailable(_ renderer: SceneBakeRenderer) -> Bool {
        switch renderer {
        case .wallpaperWgpu:
            return WallpaperEngineXBridge.resolvedCLIExecutableURL() != nil
        case .wallpaperEngineWeb:
            return WallpaperEngineXBridge.resolvedLegacyCLIExecutableURL() != nil
        }
    }

    @MainActor
    static func stopPreview(reason: String = "unspecified") {
        ScenePreviewProcessController.shared.stop(reason: reason)
    }

    @MainActor
    static func preview(record: MediaDownloadRecord, renderer: SceneBakeRenderer) throws {
        guard let eligibility = record.sceneBakeEligibility else {
            throw SceneOfflineBakeError.ineligible
        }
        let contentRoot = URL(fileURLWithPath: eligibility.contentRootPath)
        try preview(
            eligibility: eligibility,
            contentRoot: contentRoot,
            renderer: renderer
        )
    }

    @MainActor
    static func preview(
        eligibility: SceneBakeEligibilitySnapshot,
        contentRoot: URL,
        renderer: SceneBakeRenderer
    ) throws {
        guard FileManager.default.fileExists(atPath: contentRoot.path) else {
            throw SceneOfflineBakeError.contentRootMissing
        }

        switch renderer {
        case .wallpaperWgpu:
            guard let cli = WallpaperEngineXBridge.resolvedCLIExecutableURL() else {
                throw SceneOfflineBakeError.cliNotFound
            }
            // 预览不传 `--wallpaper` / `--background`：保留一个普通可见窗口供用户查看，
            // 不要把窗口贴成桌面壁纸层级（壁纸层级会被其他窗口遮住，且鼠标事件全部穿透）。
            var args = [contentRoot.path]
            if let assets = WallpaperEngineEmbeddedAssets.materializedAssetsRootIfPresent(),
               !assets.isEmpty {
                args += ["--assets", assets]
            }
            // 与烘焙同一套自适应内存阈值：预览和烘焙都是主屏像素级的实时渲染，
            // Metal 分配的 phys_footprint 会超过固定 1.5GB（实测 4K 预览 ~1.9GB）。
            let displaySize = mainDisplayPixelSize()
            let footprintLimit = SceneBakeProcessController.footprintLimitBytes(
                width: displaySize.width,
                height: displaySize.height
            )
            try ScenePreviewProcessController.shared.launch(
                executableURL: cli,
                arguments: args,
                renderer: renderer,
                footprintLimitBytes: footprintLimit
            )
            AppLogger.error(.wallpaper, "[ScenePreview] launch requested", metadata: [
                "renderer": renderer.rawValue, "contentRoot": contentRoot.path
            ])
        case .wallpaperEngineWeb:
            throw SceneOfflineBakeError.ineligible
        }
    }

    /// 缓存文件路径：`analysisId + 可选标题 + 分辨率 + fps + 时长`
    ///（根目录为 `DownloadPathManager.sceneBakesFolderURL`）。
    ///
    /// **当前 Scene 格式（无 renderer 段）：**
    /// `{UUID}[_title]_{WxH}_{fps}fps_{duration}s.mp4`
    ///
    /// 历史格式仍可通过 `legacyCacheCandidateURLs` 命中并迁移：
    /// - `{UUID}_wallpaperWgpu_{WxH}_…`
    /// - `{UUID}_{title}_wallpaperWgpu_{WxH}_…`
    private static func cacheVideoURL(
        baseDir: URL,
        itemID: String,
        analysisId: UUID,
        renderer: SceneBakeRenderer,
        width: Int,
        height: Int,
        fps: Int,
        durationSeconds: Double,
        displayTitle: String?,
        timeVariant: TimeBakeVariantSpec? = nil
    ) -> URL {
        let dir = bakeDirectory(baseDir: baseDir, itemID: itemID)
        let titleSegment = sanitizedBakeFileTitle(displayTitle).map { "_\($0)" } ?? ""
        let variantSegment = timeVariant.map { "_v-\($0.sanitizedFileToken)" } ?? ""
        // Scene 成片不再写入 wallpaperWgpu 段；Web 走 WebOfflineBakeService 自己的命名。
        let name: String
        switch renderer {
        case .wallpaperWgpu:
            name =
                "\(analysisId.uuidString)\(titleSegment)_\(width)x\(height)_\(fps)fps_\(Int(durationSeconds))s\(variantSegment).mp4"
        case .wallpaperEngineWeb:
            name =
                "\(analysisId.uuidString)\(titleSegment)_\(renderer.rawValue)_\(width)x\(height)_\(fps)fps_\(Int(durationSeconds))s\(variantSegment).mp4"
        }
        return dir.appendingPathComponent(name)
    }

    private static func bakeDirectory(baseDir: URL, itemID: String) -> URL {
        let safeID = itemID.replacingOccurrences(of: "/", with: "_")
        return baseDir.appendingPathComponent(safeID, isDirectory: true)
    }

    /// 历史 Scene 文件名候选（含 renderer 段、属性哈希或无标题段），用于 cache hit / 迁移。
    private static func legacyCacheCandidateURLs(
        baseDir: URL,
        itemID: String,
        analysisId: UUID,
        renderer: SceneBakeRenderer,
        width: Int,
        height: Int,
        fps: Int,
        durationSeconds: Double,
        propertiesCacheKey: String?,
        displayTitle: String?
    ) -> [URL] {
        guard renderer == .wallpaperWgpu else { return [] }
        let dir = bakeDirectory(baseDir: baseDir, itemID: itemID)
        let propertiesSuffix = propertiesCacheKey.map { "_props-\($0)" } ?? ""
        let legacyDims = "\(width)x\(height)_\(fps)fps_\(Int(durationSeconds))s\(propertiesSuffix).mp4"
        let uuid = analysisId.uuidString
        let title = sanitizedBakeFileTitle(displayTitle)
        var names: [String] = []
        // 上一版当前格式：带标题、无 renderer、带属性哈希。
        if let title {
            names.append("\(uuid)_\(title)_\(legacyDims)")
        }
        // 上一版：带标题 + wallpaperWgpu
        if let title {
            names.append("\(uuid)_\(title)_wallpaperWgpu_\(legacyDims)")
        }
        // 最早：无标题 + wallpaperWgpu
        names.append("\(uuid)_wallpaperWgpu_\(legacyDims)")
        // 无标题、无 renderer、带属性哈希。
        names.append("\(uuid)_\(legacyDims)")
        // 带标题但无 wallpaperWgpu 已是当前 canonical，不在 legacy 列表里

        var seen = Set<String>()
        return names.compactMap { name in
            guard seen.insert(name).inserted else { return nil }
            return dir.appendingPathComponent(name)
        }
    }

    /// 是否像 bake 产物文件名（新旧格式均认）。恢复扫描 / 清理时用。
    static func looksLikeBakeProductFilename(_ name: String) -> Bool {
        if name.contains("_wallpaperWgpu_")
            || name.contains("_wallpaperEngineWeb_")
            || name.hasPrefix("web_v") {
            return true
        }
        // 新 Scene 格式：UUID 开头 + `{W}x{H}_{fps}fps_{duration}s`
        guard parseLeadingAnalysisId(from: name) != nil else { return false }
        return name.range(of: #"_\d+x\d+_\d+fps_\d+s"#, options: .regularExpression) != nil
    }

    /// Current Web products omit the renderer marker and FPS from their names.
    static func isNamedWebBakeProduct(_ name: String) -> Bool {
        parseLeadingAnalysisId(from: name) != nil
            && name.range(of: #"_\d+x\d+_\d+s(?:_v-[A-Za-z0-9_-]+)?(?:_rebake-[0-9A-Fa-f-]{36})?\.(?:mp4|json)(?:\.reuse\.json)?$"#,
                          options: .regularExpression) != nil
    }

    /// 从 bake 文件名解析前缀 UUID（兼容 `UUID_…` 与纯 UUID 段）。
    static func parseLeadingAnalysisId(from name: String) -> UUID? {
        let stem = (name as NSString).deletingPathExtension
        // UUID 标准串 36 字符（含连字符）
        let prefix = String(stem.prefix(36))
        if prefix.count == 36, UUID(uuidString: prefix) != nil {
            // 确保第 37 字符是分隔或结束，避免误吃
            if stem.count == 36 { return UUID(uuidString: prefix) }
            let next = stem[stem.index(stem.startIndex, offsetBy: 36)]
            if next == "_" { return UUID(uuidString: prefix) }
        }
        let head = stem.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: true).first
            .map(String.init) ?? ""
        return UUID(uuidString: head)
    }

    /// 文件名安全标题：保留中英文与数字，空白/非法字符压成 `_`，限制长度。
    static func sanitizedBakeFileTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var result = ""
        result.reserveCapacity(min(trimmed.count, 48))
        var lastWasSeparator = false
        for scalar in trimmed.unicodeScalars {
            let isAllowed =
                CharacterSet.alphanumerics.contains(scalar)
                || scalar == "_"
                || scalar == "-"
                || (scalar.value >= 0x4E00 && scalar.value <= 0x9FFF) // CJK Unified
                || (scalar.value >= 0x3400 && scalar.value <= 0x4DBF) // CJK Extension A
                || (scalar.value >= 0x3040 && scalar.value <= 0x30FF) // Hiragana/Katakana
                || (scalar.value >= 0xAC00 && scalar.value <= 0xD7AF) // Hangul
            if isAllowed {
                result.unicodeScalars.append(scalar)
                lastWasSeparator = false
            } else if !lastWasSeparator {
                result.append("_")
                lastWasSeparator = true
            }
            if result.count >= 48 { break }
        }
        while result.hasPrefix("_") { result.removeFirst() }
        while result.hasSuffix("_") { result.removeLast() }
        return result.isEmpty ? nil : result
    }

    /// 从媒体库记录解析展示标题（须在主线程调用）。
    @MainActor
    static func resolveBakeDisplayTitle(contentRoot: URL, itemID: String?) -> String? {
        if let itemID,
           let title = MediaLibraryService.shared.downloadedItems
            .first(where: { $0.item.id == itemID && $0.isActive })?
            .item.title
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            return title
        }
        return projectTitle(at: contentRoot)
    }

    /// 仅读 `project.json`，可在任意线程调用。
    static func projectTitle(at contentRoot: URL) -> String? {
        let projectURL = contentRoot.appendingPathComponent("project.json")
        guard let data = try? Data(contentsOf: projectURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        for key in ["title", "name"] {
            if let value = json[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    /// 单文件保留入口（向后兼容）；内部委托至多变体零覆盖集合版本。
    static func cleanupStaleBakeFiles(
        inDirectory directory: URL,
        keeping keptURL: URL,
        preserving protectedPaths: Set<String> = []
    ) {
        cleanupStaleBakeFiles(inDirectory: directory, keeping: [keptURL], preserving: protectedPaths)
    }

    /// 新产物落地后清理同 item 目录下其它过期 bake mp4 / sidecar，同时保留整套有效多变体文件（绝不互相覆盖或误删）。
    static func cleanupStaleBakeFiles(
        inDirectory directory: URL,
        keeping keptURLs: Set<URL>,
        preserving protectedPaths: Set<String> = []
    ) {
        let fm = FileManager.default
        let directoryPath = directory.standardizedFileURL.path
        var keptPaths = Set(keptURLs.map { $0.standardizedFileURL.path })
        var keptStems = Set(keptURLs.map { $0.deletingPathExtension().lastPathComponent })
        for path in protectedPaths {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            keptPaths.insert(url.path)
            if url.deletingLastPathComponent().path == directoryPath {
                keptStems.insert(url.deletingPathExtension().lastPathComponent)
            }
        }
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for url in entries {
            let path = url.standardizedFileURL.path
            if keptPaths.contains(path) || protectedPaths.contains(path) { continue }

            let name = url.lastPathComponent
            // Retain the metadata of the current output and any previous output still in use.
            if keptStems.contains(where: { name == "\($0).json" || name == "\($0).mp4.reuse.json" }) { continue }

            // 历史遗留：媒体旁的 optimization 元数据一律清掉（新路径在 App Support）
            if name.hasSuffix(".waifux-optimization.json") {
                try? fm.removeItem(at: url)
                print("[SceneOfflineBake] cleaned legacy optimization sidecar: \(name)")
                continue
            }

            guard looksLikeBakeProductFilename(name) || isNamedWebBakeProduct(name) else { continue }

            let ext = url.pathExtension.lowercased()
            let isVideo = ext == "mp4"
            let isSidecar = ext == "json"
            guard isVideo || isSidecar else { continue }

            // 旧 bake 成片被替换时，同步丢掉其 App Support 履历，避免孤儿记录
            if isVideo {
                Task { @MainActor in
                    VideoOptimizationRecordStore.shared.reset(for: url)
                }
            }

            do {
                try fm.removeItem(at: url)
                print("[SceneOfflineBake] cleaned stale bake file: \(name)")
            } catch {
                print("[SceneOfflineBake] failed to clean stale bake file \(name): \(error.localizedDescription)")
            }
        }
    }

    /// 设计面板属性会改变输出画面，必须参与缓存区分。
    private static func propertiesCacheKey(for userProperties: String?) -> String? {
        guard let userProperties,
              !userProperties.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let data: Data
        if let source = userProperties.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: source),
           let canonical = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            data = canonical
        } else {
            data = Data(userProperties.utf8)
        }
        return SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func rendererLaunchEnvironment(for executableURL: URL) -> [String: String] {
        let rendererDirectory = executableURL.deletingLastPathComponent()
        // 先白名单过滤宿主环境（杜绝 Xcode/宿主图形调试键继承），再重建路径。
        var env = WallpaperEngineXBridge.sanitizedRendererEnvironment(ProcessInfo.processInfo.environment)
        env["PATH"] = WallpaperEngineXBridge.rendererExecutableSearchPath(directories: [
            rendererDirectory,
            rendererDirectory.deletingLastPathComponent()
        ])

        let libraryPaths = [
            rendererDirectory.appendingPathComponent("lib").path,
            rendererDirectory.deletingLastPathComponent().appendingPathComponent("lib").path,
            rendererDirectory.appendingPathComponent("Resources").appendingPathComponent("lib").path,
            rendererDirectory.deletingLastPathComponent().appendingPathComponent("Resources/lib").path
        ].filter { !$0.isEmpty }
        env["DYLD_LIBRARY_PATH"] = libraryPaths.joined(separator: ":")
        // 宿主环境已在上面过滤；这里保留刚重建的工具路径和随包库路径。
        return env
    }

    /// 无媒体库记录时（例如仅能从 Steam 目录解析到工程）用于缓存目录名的稳定 ID。
    static func stableOrphanCacheItemID(contentRootPath: String) -> String {
        var hash: UInt64 = 1469598103934665603
        for b in contentRootPath.utf8 {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return "orphan_\(hash)"
    }

    /// 与资格快照配套；`cacheItemID` 通常等于 `MediaItem.id`，无记录时用 `stableOrphanCacheItemID`。
    /// - Parameter persistArtifactToItemID: 非 nil 时将成品写回对应下载记录。
    /// - Parameter progressItemID: 用于跨详情页恢复的进度追踪 item id；默认取 `persistArtifactToItemID`。
    /// - Parameter displayTitle: 写入缓存文件名的壁纸标题；nil 时尝试从库/project.json 解析。
    static func bake(
        eligibility: SceneBakeEligibilitySnapshot,
        contentRoot: URL,
        cacheItemID: String,
        durationSeconds: Double? = nil,
        fps: Int32? = nil,
        renderer: SceneBakeRenderer = .wallpaperWgpu,
        persistArtifactToItemID: String? = nil,
        progressItemID: String? = nil,
        resumingJobID: UUID? = nil,
        displayTitle: String? = nil,
        isCompanion: Bool = false,
        companionGeneration: UInt? = nil,
        outputSize: OfflineBakePixelSize? = nil,
        forceRebake: Bool = false,
        timeVariant: TimeBakeVariantSpec? = nil,
        progress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> SceneBakeArtifact {
        if BackgroundRuntimeRole.isRemoteUI {
            var values: [String: Any] = ["eligibility": try JSONEncoder().encode(eligibility), "root": contentRoot.absoluteString, "cacheID": cacheItemID, "renderer": renderer.rawValue, "companion": isCompanion]
            values["duration"] = durationSeconds
            values["fps"] = fps.map { Int($0) }
            values["itemID"] = persistArtifactToItemID
            values["progressItemID"] = progressItemID
            values["title"] = displayTitle
            values["width"] = outputSize?.width
            values["height"] = outputSize?.height
            values["forceRebake"] = forceRebake
            if let timeVariant {
                values["timeVariant"] = try JSONEncoder().encode(timeVariant)
            }
            let artifact = try await BackgroundRuntimeBridge.requestCodable("bake.scene.wait", arguments: BackgroundPropertyList.encode(values), resultKey: "artifact", as: SceneBakeArtifact.self)
            await progress?(1)
            return artifact
        }

        let effectiveFPS = resolvedBakeFPS(requestedFPS: fps)
        let effectiveDuration: Double
        if let durationSeconds {
            effectiveDuration = durationSeconds
        } else {
            let saved = WaifuXPreferences.shared.double(forKey: "scene_bake_duration")
            effectiveDuration = saved >= 5 ? min(max(saved, 5), 60) : 15
        }
        let trackedItemID = progressItemID ?? persistArtifactToItemID
        let resolvedTitle = await MainActor.run {
            displayTitle ?? resolveBakeDisplayTitle(
                contentRoot: contentRoot,
                itemID: trackedItemID ?? persistArtifactToItemID
            )
        }
        let targetSize: OfflineBakePixelSize
        if let outputSize { targetSize = outputSize }
        else { targetSize = await MainActor.run { .forDisplay(NSScreen.main ?? NSScreen.screens.first) } }
        let persistentJob = PersistentOfflineBakeJob.scene(
            id: resumingJobID ?? UUID(),
            eligibility: eligibility,
            contentRoot: contentRoot,
            cacheItemID: cacheItemID,
            durationSeconds: effectiveDuration,
            fps: effectiveFPS,
            renderer: renderer,
            persistArtifactToItemID: persistArtifactToItemID,
            progressItemID: trackedItemID,
            isCompanion: isCompanion,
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

        await OfflineBakeSerialQueue.shared.waitForTurn(jobID: jobID)
        guard companionGeneration.map({ $0 == companionBakeGeneration }) ?? true else {
            await MainActor.run {
                SceneOfflineBakeProgressTracker.shared.finish(jobID: jobID, success: false)
            }
            await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
            throw CancellationError()
        }
        await MainActor.run {
            SceneOfflineBakeProgressTracker.shared.begin(jobID: jobID)
        }
        let trackedProgress: (@MainActor (Double) -> Void)? = { value in
            SceneOfflineBakeProgressTracker.shared.update(jobID: jobID, progress: value)
            progress?(value)
        }
        do {
            let result = try await bakeCore(
                eligibility: eligibility,
                contentRoot: contentRoot,
                cacheItemID: cacheItemID,
                durationSeconds: effectiveDuration,
                fps: effectiveFPS,
                renderer: renderer,
                persistArtifactToItemID: persistArtifactToItemID,
                displayTitle: resolvedTitle,
                isCompanion: isCompanion,
                companionGeneration: companionGeneration,
                outputSize: targetSize,
                rebakeID: forceRebake ? jobID : nil,
                timeVariant: timeVariant,
                progress: trackedProgress
            )
            guard companionGeneration.map({ $0 == companionBakeGeneration }) ?? true else {
                throw CancellationError()
            }
            await MainActor.run {
                SceneOfflineBakeProgressTracker.shared.finish(jobID: jobID, success: true)
                let bakedURL = URL(fileURLWithPath: result.videoPath)
                let title = persistArtifactToItemID.flatMap {
                    MediaLibraryService.shared.downloadRecord(for: $0)?.item.title
                } ?? bakedURL.deletingPathExtension().lastPathComponent
                VideoOptimizationQueueService.shared.registerBakedSource(
                    videoURL: bakedURL,
                    sourcePath: contentRoot.path,
                    artifact: result
                )
                _ = VideoOptimizationQueueService.shared.enqueueAfterBakeIfNeeded(
                    videoURL: bakedURL,
                    title: title
                )
                NotificationCenter.default.post(name: .sceneOfflineBakeDidComplete, object: result,
                    userInfo: ["manualVariantRebake": forceRebake && timeVariant != nil])
            }
            await OfflineBakeSerialQueue.shared.leave(jobID: jobID)
            return result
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

    /// Re-enqueues unfinished checkpoint entries after relaunch. The original
    /// UUID is reused so recovery does not create a second visible queue item.
    @MainActor
    static func resumePersistedBakeQueue() async {
        guard BackgroundRuntimeRole.isHelper else { return }
        let jobs = SceneOfflineBakeProgressTracker.shared.pendingPersistentJobs
        guard !jobs.isEmpty else { return }

        for job in jobs {
            switch job.kind {
            case .scene:
                guard let eligibility = job.eligibility,
                      let cacheItemID = job.cacheItemID else {
                    SceneOfflineBakeProgressTracker.shared.discardPersistedJob(
                        id: job.id,
                        reason: "scene checkpoint is incomplete"
                    )
                    continue
                }
                do {
                    let isCompanion = job.isCompanion ?? false
                    _ = try await bake(
                        eligibility: eligibility,
                        contentRoot: URL(fileURLWithPath: job.contentRootPath),
                        cacheItemID: cacheItemID,
                        durationSeconds: job.durationSeconds,
                        fps: Int32(job.fps),
                        renderer: job.renderer,
                        persistArtifactToItemID: job.persistArtifactToItemID,
                        progressItemID: job.progressItemID,
                        resumingJobID: job.id,
                        isCompanion: isCompanion,
                        companionGeneration: isCompanion ? companionBakeGeneration : nil,
                        outputSize: job.outputSize,
                        forceRebake: job.forceRebake ?? false,
                        timeVariant: job.timeVariant
                    )
                } catch {
                    SceneOfflineBakeProgressTracker.shared.discardPersistedJob(
                        id: job.id,
                        reason: error.localizedDescription
                    )
                    print("[OfflineBakeQueue] restored scene bake failed: \(error.localizedDescription)")
                }

            case .web:
                do {
                    _ = try await WebOfflineBakeService.resumePersistedBakeJob(job)
                } catch {
                    SceneOfflineBakeProgressTracker.shared.discardPersistedJob(
                        id: job.id,
                        reason: error.localizedDescription
                    )
                    print("[OfflineBakeQueue] restored web bake failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private static func bakeCore(
        eligibility: SceneBakeEligibilitySnapshot,
        contentRoot: URL,
        cacheItemID: String,
        durationSeconds: Double,
        fps: Int32,
        renderer: SceneBakeRenderer,
        persistArtifactToItemID: String?,
        displayTitle: String?,
        isCompanion: Bool,
        companionGeneration: UInt?,
        outputSize: OfflineBakePixelSize,
        rebakeID: UUID?,
        timeVariant: TimeBakeVariantSpec? = nil,
        progress: (@MainActor (Double) -> Void)?
    ) async throws -> SceneBakeArtifact {
        guard FileManager.default.fileExists(atPath: contentRoot.path) else {
            throw SceneOfflineBakeError.contentRootMissing
        }
        let evenW = outputSize.width
        let evenH = outputSize.height
        let effectiveUserProperties = await MainActor.run {
            SceneConfigOverrideService.mergedPropertiesJSON(
                userPropertiesJSON: SceneWallpaperPropertiesService.propertiesOverrideJSON(for: contentRoot.path),
                for: contentRoot.path
            )
        }

        let sceneBakesRoot = await MainActor.run {
            DownloadPathManager.shared.sceneBakesFolderURL
        }
        let cacheDurationSeconds = durationSeconds
        // displayTitle 已在 bake() 主线程解析；此处仅回退 project.json，避免碰 @MainActor 媒体库
        let titleForName = displayTitle ?? projectTitle(at: contentRoot)
        let canonicalURL = cacheVideoURL(
            baseDir: sceneBakesRoot,
            itemID: cacheItemID,
            analysisId: eligibility.analysisId,
            renderer: renderer,
            width: evenW,
            height: evenH,
            fps: Int(fps),
            durationSeconds: cacheDurationSeconds,
            displayTitle: titleForName,
            timeVariant: timeVariant
        )
        let outURL = rebakeID.map { rebakeOutputURL(for: canonicalURL, jobID: $0) } ?? canonicalURL

        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        // 兼容历史命名（含 `_wallpaperWgpu_` / 无标题段）：多变体模式不复用无变体后缀的历史旧片，避免把旧白天片误挂到夜晚变体。
        let legacyCandidates = timeVariant == nil ? legacyCacheCandidateURLs(
            baseDir: sceneBakesRoot,
            itemID: cacheItemID,
            analysisId: eligibility.analysisId,
            renderer: renderer,
            width: evenW,
            height: evenH,
            fps: Int(fps),
            durationSeconds: cacheDurationSeconds,
            propertiesCacheKey: propertiesCacheKey(for: effectiveUserProperties),
            displayTitle: titleForName
        ).filter { $0.path != outURL.path } : []

        func matchingBake(_ url: URL) -> Bool {
            FileManager.default.fileExists(atPath: url.path)
        }
        let cacheResolution: (inspection: BakedVideoInspection?, url: URL) = await {
            switch renderer {
            case .wallpaperWgpu:
                if matchingBake(outURL),
                   let hit = await inspectBakedVideo(at: outURL, expectedWidth: evenW, expectedHeight: evenH) {
                    return (hit, outURL)
                }
                // A forced job may reuse only its own validated output after a checkpoint restore.
                guard rebakeID == nil else { return (nil, outURL) }
                for legacyOutURL in legacyCandidates {
                    guard matchingBake(legacyOutURL), let hit = await inspectBakedVideo(
                        at: legacyOutURL,
                        expectedWidth: evenW,
                        expectedHeight: evenH
                    ) else { continue }
                    // Preserve the exact validated path. An old properties
                    // suffix may be the only origin proof; renaming loses it.
                    return (hit, legacyOutURL)
                }
                return (nil, outURL)
            case .wallpaperEngineWeb:
                return (nil, outURL)
            }
        }()
        let resolvedCacheURL = cacheResolution.url

        if let cachedInspection = cacheResolution.inspection,
           let attrs = try? FileManager.default.attributesOfItem(atPath: resolvedCacheURL.path) {
            let artifact = SceneBakeArtifact(
                analysisId: eligibility.analysisId,
                videoPath: resolvedCacheURL.path,
                width: cachedInspection.width,
                height: cachedInspection.height,
                fps: Int(fps),
                durationSeconds: durationSeconds,
                bakedAt: (attrs[.creationDate] as? Date) ?? .now,
                renderer: renderer,
                timeVariantID: timeVariant?.variantID,
                sampleMinuteOfDay: timeVariant?.sampleMinuteOfDay
            )
            guard companionGeneration.map({ $0 == companionBakeGeneration }) ?? true else {
                return artifact
            }
            if let itemID = persistArtifactToItemID {
                let posterURL = await ensureSceneBakePosterAndNotify(
                    itemID: itemID,
                    videoURL: URL(fileURLWithPath: artifact.videoPath),
                    variantID: timeVariant?.variantID
                )
                await MainActor.run {
                    if let timeVariant {
                        MediaLibraryService.shared.attachTimeBakeVariant(
                            itemID: itemID,
                            variantID: timeVariant.variantID,
                            artifact: artifact,
                            posterPath: posterURL?.path
                        )
                    } else {
                        MediaLibraryService.shared.attachSceneBakeArtifact(
                            itemID: itemID,
                            artifact: artifact,
                            regeneratePoster: false
                        )
                    }
                }
            } else {
                cleanupStaleBakeFiles(inDirectory: resolvedCacheURL.deletingLastPathComponent(), keeping: resolvedCacheURL)
            }
            return artifact
        }
        if FileManager.default.fileExists(atPath: outURL.path) {
            // 旧缓存不满足当前身份也先保留；新烘焙成功才在原子交接处替换，内存不足不丢旧成片。
            print("[SceneOfflineBake] cached MP4 needs replacement: \(outURL.path)")
        }

        guard SystemMemoryPressure.hasRoomForSceneOfflineBake() else {
            throw SceneOfflineBakeError.insufficientMemory
        }
        let artifact: SceneBakeArtifact
        switch renderer {
        case .wallpaperWgpu:
            artifact = try await bakeWithWallpaperWgpu(
                contentRoot: contentRoot,
                outURL: outURL,
                eligibility: eligibility,
                width: evenW,
                height: evenH,
                fps: fps,
                durationSeconds: durationSeconds,
                userProperties: effectiveUserProperties,
                progress: progress,
                isCompanion: isCompanion,
                companionGeneration: companionGeneration,
                timeVariant: timeVariant
            )
        case .wallpaperEngineWeb:
            throw SceneOfflineBakeError.ineligible
        }
        guard companionGeneration.map({ $0 == companionBakeGeneration }) ?? true else {
            return artifact
        }
        if let itemID = persistArtifactToItemID {
            let posterURL = await regenerateSceneBakePosterAndNotify(
                itemID: itemID,
                videoURL: URL(fileURLWithPath: artifact.videoPath),
                variantID: timeVariant?.variantID
            )
            if timeVariant != nil, rebakeID != nil, posterURL == nil { throw CocoaError(.fileWriteUnknown) }
            try Task.checkCancellation()
            await MainActor.run {
                if let timeVariant {
                    MediaLibraryService.shared.attachTimeBakeVariant(
                        itemID: itemID,
                        variantID: timeVariant.variantID,
                        artifact: artifact,
                        posterPath: posterURL?.path
                    )
                } else {
                    MediaLibraryService.shared.attachSceneBakeArtifact(
                        itemID: itemID,
                        artifact: artifact,
                        regeneratePoster: false
                    )
                }
            }
        } else {
            cleanupStaleBakeFiles(inDirectory: outURL.deletingLastPathComponent(), keeping: outURL)
        }

        return artifact
    }

    static func rebakeOutputURL(for canonicalURL: URL, jobID: UUID) -> URL {
        canonicalURL.deletingLastPathComponent().appendingPathComponent(
            "\(canonicalURL.deletingPathExtension().lastPathComponent)_rebake-\(jobID.uuidString).mp4"
        )
    }

    /// A verified temporary video is in the same directory as the destination.
    /// A failed rename must never unlink the existing output.
    static func publishVerifiedBake(at temporaryURL: URL, to outputURL: URL) throws {
        try Task.checkCancellation()
        guard Darwin.rename(temporaryURL.path, outputURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func bakeWithWallpaperWgpu(
        contentRoot: URL,
        outURL: URL,
        eligibility: SceneBakeEligibilitySnapshot,
        width: Int,
        height: Int,
        fps: Int32,
        durationSeconds: Double,
        userProperties: String?,
        progress: (@MainActor (Double) -> Void)?,
        isCompanion: Bool,
        companionGeneration: UInt?,
        timeVariant: TimeBakeVariantSpec? = nil,
        extraArguments: [String] = []
    ) async throws -> SceneBakeArtifact {
        // 使用 wallpaper-wgpu bake 子命令（GPU readback 直接编码，不需要屏幕录制）
        guard let wgpuBinary = WallpaperEngineXBridge.resolvedCLIExecutableURL() else {
            throw SceneOfflineBakeError.cliNotFound
        }

        let tempURL = outURL.deletingLastPathComponent()
            .appendingPathComponent(".\(outURL.deletingPathExtension().lastPathComponent).\(UUID().uuidString).tmp.mp4")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        // wallpaper-wgpu bake <path> --size WxH --fps N --duration S --out <path> [--assets <path>] [--clean]
        var args: [String] = [
            "bake",
            contentRoot.path,
            "--size", "\(width)x\(height)",
            "--fps", String(fps),
            "--clean",
            "--out", tempURL.path,
        ]

        // assets 路径（异步等待解压完成）
        if let assets = await WallpaperEngineEmbeddedAssets.awaitAssetsReady(), !assets.isEmpty {
            args += ["--assets", assets]
        }

        if let userProperties, !userProperties.isEmpty {
            args += ["--user-properties", userProperties]
        }
        if let timeVariant {
            args += ["--override-time", timeVariant.overrideTimeHHMM]
        }

        // 自动检测周期时不需要传 --duration，让 bake 自己检测
        if durationSeconds > 0 {
            args += ["--duration", String(Int(durationSeconds))]
            // 短时长 = 临时抽帧封面：只取一帧亮图，不做无缝循环分析
            //（实测该项占抽帧 bake 约 3s / 一半 wall time）。
            // 注：旧版渲染器也认此 flag，只是 duration 仍会被抬到 3s，不报错。
            if durationSeconds <= 1 {
                args += ["--no-loop-analyze"]
            }
        }

        // 过渡静态图：与实时启动相同的初始 --crop / --crop-viewport，保证画面同构。
        args += extraArguments

        guard companionGeneration.map({ $0 == companionBakeGeneration }) ?? true else {
            throw CancellationError()
        }
        print("[SceneOfflineBake] 启动 wallpaper-wgpu bake: \(wgpuBinary.lastPathComponent) \(args.joined(separator: " "))")

        let process = Process()
        process.executableURL = wgpuBinary
        process.currentDirectoryURL = wgpuBinary.deletingLastPathComponent()
        process.arguments = args
        var env = SceneOfflineBakeService.rendererLaunchEnvironment(for: wgpuBinary)
        env["RUST_LOG"] = env["RUST_LOG"] ?? "warn"
        process.environment = env

        let stderrPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = stdoutPipe

        try process.run()
        let processID = process.processIdentifier
        let bakeFootprintLimit = SceneBakeProcessController.footprintLimitBytes(width: width, height: height)
        await MainActor.run {
            SceneBakeProcessController.shared.attach(
                process: process,
                isCompanion: isCompanion,
                footprintLimitBytes: bakeFootprintLimit
            )
        }
        guard companionGeneration.map({ $0 == companionBakeGeneration }) ?? true else {
            await MainActor.run {
                SceneBakeProcessController.shared.stop(pid: processID)
            }
            throw CancellationError()
        }
        defer {
            Task { @MainActor in
                SceneBakeProcessController.shared.finish(pid: processID)
            }
        }

        final class StderrCapture: @unchecked Sendable {
            private let maxTailBytes = 256 * 1024
            var tail = Data()
            let logURL: URL
            let logHandle: FileHandle?

            init() {
                // 每次烘焙都会生成一个 UUID 日志；失败时错误信息会引用它的路径用于排障，
                // 所以不能删本次文件，改为按数量保留最近 10 个，避免 /tmp 无限累积。
                Self.pruneOldLogs(keep: 10)
                logURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("waifux-wallpaper-wgpu-bake-\(UUID().uuidString).log")
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
                logHandle = try? FileHandle(forWritingTo: logURL)
            }

            private static func pruneOldLogs(keep: Int) {
                let fm = FileManager.default
                let dir = fm.temporaryDirectory
                guard let files = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                ) else { return }
                let logs = files
                    .filter {
                        $0.lastPathComponent.hasPrefix("waifux-wallpaper-wgpu-bake-")
                            && $0.pathExtension == "log"
                    }
                    .sorted { lhs, rhs in
                        let left = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                            .contentModificationDate ?? .distantPast
                        let right = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                            .contentModificationDate ?? .distantPast
                        return left > right
                    }
                for url in logs.dropFirst(keep) {
                    try? fm.removeItem(at: url)
                }
            }

            func append(_ data: Data) {
                logHandle?.write(data)
                tail.append(data)
                if tail.count > maxTailBytes {
                    tail.removeFirst(tail.count - maxTailBytes)
                }
            }

            func close() {
                try? logHandle?.close()
            }
        }
        let stderrCapture = StderrCapture()

        // stdout 捕获：收集 DYNAMIC_TEXTS / IMAGES / AUDIO_SPECTRUM / AUDIO_VISUALIZERS JSON
        final class StdoutCapture: @unchecked Sendable {
            var data = Data()
            func append(_ chunk: Data) {
                data.append(chunk)
            }
            /// 解析 DYNAMIC_TEXTS: 行并返回 JSON Data
            func dynamicTextsJSON() -> Data? {
                guard let text = String(data: data, encoding: .utf8) else { return nil }
                for line in text.components(separatedBy: "\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.hasPrefix("DYNAMIC_TEXTS:") {
                        let jsonStr = String(trimmed.dropFirst(14))
                        return jsonStr.data(using: .utf8)
                    }
                }
                return nil
            }
            /// 解析 IMAGES: 行并返回 JSON Data
            func imagesJSON() -> Data? {
                guard let text = String(data: data, encoding: .utf8) else { return nil }
                for line in text.components(separatedBy: "\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.hasPrefix("IMAGES:") {
                        let jsonStr = String(trimmed.dropFirst(7))
                        return jsonStr.data(using: .utf8)
                    }
                }
                return nil
            }
        }
        let stdoutCapture = StdoutCapture()

        final class WallpaperWgpuBakeProgressParser: @unchecked Sendable {
            private let phaseFramePattern = try? NSRegularExpression(
                pattern: #"^\s*\[bake\]\s*(预热|录制|编码|完成)\s+(\d+)/(\d+)\s+\[(\d+(?:\.\d+)?)%\]"#
            )
            private let phaseTotalPattern = try? NSRegularExpression(
                pattern: #"^\s*\[bake\]\s*(预热|录制)\s+(\d+)\s+帧"#
            )
            private let percentPattern = try? NSRegularExpression(pattern: #"\[(\d+(?:\.\d+)?)%\]"#)

            private var warmupFrames: Double?
            private var recordingFrames: Double?
            private var lastProgress: Double = 0

            func progress(from line: String) -> Double? {
                updatePhaseTotals(from: line)

                if let progress = progressFromPhaseFrameLine(line) {
                    return publish(progress)
                }

                guard let pct = progressPercent(in: line) else {
                    return nil
                }
                let phaseProgress = pct / 100.0
                if line.contains("预热") {
                    return publish(mapPhaseProgress(phase: "预热", current: phaseProgress, total: 1))
                }
                if line.contains("录制") {
                    return publish(mapPhaseProgress(phase: "录制", current: phaseProgress, total: 1))
                }
                if line.contains("编码") {
                    return publish(0.98)
                }
                return publish(phaseProgress)
            }

            private func updatePhaseTotals(from line: String) {
                guard let match = phaseTotalPattern?.firstMatch(
                    in: line,
                    range: NSRange(location: 0, length: line.utf16.count)
                ), let phaseRange = Range(match.range(at: 1), in: line),
                   let totalRange = Range(match.range(at: 2), in: line),
                   let total = Double(line[totalRange]) else {
                    return
                }

                switch String(line[phaseRange]) {
                case "预热":
                    warmupFrames = total
                case "录制":
                    recordingFrames = total
                default:
                    break
                }
            }

            private func progressFromPhaseFrameLine(_ line: String) -> Double? {
                guard let match = phaseFramePattern?.firstMatch(
                    in: line,
                    range: NSRange(location: 0, length: line.utf16.count)
                ), let phaseRange = Range(match.range(at: 1), in: line),
                   let currentRange = Range(match.range(at: 2), in: line),
                   let totalRange = Range(match.range(at: 3), in: line),
                   let pctRange = Range(match.range(at: 4), in: line),
                   let current = Double(line[currentRange]),
                   let total = Double(line[totalRange]),
                   let pct = Double(line[pctRange]) else {
                    return nil
                }

                let phase = String(line[phaseRange])
                if isGlobalProgress(phase: phase, total: total) {
                    return pct / 100.0
                }
                return mapPhaseProgress(phase: phase, current: current, total: total)
            }

            private func isGlobalProgress(phase: String, total: Double) -> Bool {
                switch phase {
                case "预热":
                    if let warmupFrames {
                        return abs(total - warmupFrames) > 0.5
                    }
                case "录制":
                    if let recordingFrames {
                        return abs(total - recordingFrames) > 0.5
                    }
                default:
                    break
                }
                return false
            }

            private func mapPhaseProgress(phase: String, current: Double, total: Double) -> Double {
                let warmupWeight = 0.20
                let recordingCeiling = 0.98
                let phaseProgress = total > 0 ? min(max(current / total, 0), 1) : 0

                switch phase {
                case "预热":
                    return phaseProgress * warmupWeight
                case "录制":
                    return warmupWeight + phaseProgress * (recordingCeiling - warmupWeight)
                case "编码":
                    return recordingCeiling
                case "完成":
                    return 1.0
                default:
                    return phaseProgress
                }
            }

            private func progressPercent(in line: String) -> Double? {
                guard let match = percentPattern?.firstMatch(
                    in: line,
                    range: NSRange(location: 0, length: line.utf16.count)
                ), let range = Range(match.range(at: 1), in: line) else {
                    return nil
                }
                return Double(line[range])
            }

            private func publish(_ progress: Double) -> Double? {
                let clamped = min(max(progress, 0.0), 0.99)
                guard clamped >= lastProgress || clamped >= 0.99 else {
                    return nil
                }
                lastProgress = max(lastProgress, clamped)
                return lastProgress
            }
        }

        // 监控 stderr 中的进度信息。兼容旧版阶段内百分比和新版全局百分比。
        let stderrHandle = stderrPipe.fileHandleForReading
        let stdoutHandle = stdoutPipe.fileHandleForReading
        let progressTask = Task.detached(priority: .utility) {
            let progressParser = WallpaperWgpuBakeProgressParser()
            var buffer = ""
            while !Task.isCancelled {
                let data = stderrHandle.availableData
                if data.isEmpty { break }
                stderrCapture.append(data)
                if let chunk = String(data: data, encoding: .utf8) {
                    buffer += chunk
                    let lines = buffer.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
                    buffer = lines.last ?? ""
                    for line in lines.dropLast() where !line.isEmpty {
                        if let parsedProgress = progressParser.progress(from: line) {
                            await progress?(parsedProgress)
                        }
                    }
                }
            }
            // 处理缓冲区中剩余内容
            if !buffer.isEmpty, let parsedProgress = progressParser.progress(from: buffer) {
                await progress?(parsedProgress)
            }
        }

        // 读取 stdout（DYNAMIC_TEXTS 等 JSON 数据）
        let stdoutTask = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                let data = stdoutHandle.availableData
                if data.isEmpty { break }
                stdoutCapture.append(data)
            }
        }

        // 用轮询替代 waitUntilExit，避免阻塞 cooperative thread pool
        var cancelledByTask = false
        while process.isRunning {
            if Task.isCancelled {
                cancelledByTask = true
                await MainActor.run {
                    SceneBakeProcessController.shared.stop(pid: processID)
                }
                break
            }
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                continue
            }
        }
        await progressTask.value
        await stdoutTask.value
        stderrCapture.close()
        let exitStatus = process.terminationStatus
        let exitReason = process.terminationReason
        print(
            "[ScenePosterDiag] bake 进程退出: status=\(exitStatus) reason=\(exitReason) "
                + "（.exit=自身退出, .uncaughtSignal=被信号杀死; status 9/15=SIGKILL/SIGTERM）"
        )
        let terminationCause = await MainActor.run { () -> SceneBakeProcessController.TerminationCause? in
            SceneBakeProcessController.shared.finish(pid: processID)
            return SceneBakeProcessController.shared.consumeTerminationCause(pid: processID)
        }

        if cancelledByTask || Task.isCancelled {
            try? FileManager.default.removeItem(at: tempURL)
            throw CancellationError()
        }
        guard companionGeneration.map({ $0 == companionBakeGeneration }) ?? true else {
            try? FileManager.default.removeItem(at: tempURL)
            throw CancellationError()
        }
        guard process.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            let stderrString = String(data: stderrCapture.tail, encoding: .utf8) ?? ""
            let cleanStderr = stderrString
                .replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter {
                    !$0.isEmpty
                    && !$0.contains(" INFO ")
                    && !$0.hasPrefix("[bake] 预热 ")
                    && !$0.hasPrefix("[bake] 烘焙 ")
                }
                .suffix(20)
                .joined(separator: "\n")
            let headerMessage: String
            switch terminationCause {
            case .memoryLimitExceeded(let footprintMB, let limitMB):
                headerMessage = String(
                    format: LocalizationService.shared.t("烘焙进程内存超限（%@MB > %@MB），已被安全终止 (exit=%@)"),
                    String(footprintMB),
                    String(limitMB),
                    String(describing: process.terminationStatus)
                )
            case nil:
                headerMessage = String(
                    format: LocalizationService.shared.t("wallpaper-wgpu bake 执行失败 (exit=%@)"),
                    String(describing: process.terminationStatus)
                )
            }
            let message = cleanStderr.isEmpty
                ? String(format: LocalizationService.shared.t("%@\n完整日志: %@"), headerMessage, String(describing: stderrCapture.logURL.path))
                : String(format: LocalizationService.shared.t("%@\n%@\n完整日志: %@"), headerMessage, String(describing: cleanStderr), String(describing: stderrCapture.logURL.path))
            throw SceneOfflineBakeError.bakeProcessFailed(message)
        }

        guard await inspectBakedVideo(at: tempURL, expectedWidth: width, expectedHeight: height) != nil else {
            throw SceneOfflineBakeError.bakeProcessFailed(LocalizationService.shared.t("bake 完成后未找到输出文件"))
        }
        try publishVerifiedBake(at: tempURL, to: outURL)

        // 写入 sidecar JSON（动态文本 + 图片数据）
        let sidecarURL = outURL.deletingPathExtension().appendingPathExtension("json")
        if var sidecarDict = stdoutCapture.dynamicTextsJSON().flatMap({
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }) {
            // 合并 IMAGES 数据到 sidecar
            if let imagesData = stdoutCapture.imagesJSON(),
               let imagesDict = try? JSONSerialization.jsonObject(with: imagesData) as? [String: Any],
               let images = imagesDict["images"] {
                sidecarDict["images"] = images
            }
            if let mergedData = try? JSONSerialization.data(withJSONObject: sidecarDict, options: [.sortedKeys, .withoutEscapingSlashes]) {
                try? mergedData.write(to: sidecarURL, options: .atomic)
                print("[SceneOfflineBake] wallpaper-wgpu sidecar JSON 已写入: \(sidecarURL.lastPathComponent)")
            }
        }

        await MainActor.run { progress?(1.0) }

        return SceneBakeArtifact(
            analysisId: eligibility.analysisId,
            videoPath: outURL.path,
            width: width,
            height: height,
            fps: Int(fps),
            durationSeconds: durationSeconds,
            bakedAt: .now,
            renderer: .wallpaperWgpu,
            timeVariantID: timeVariant?.variantID,
            sampleMinuteOfDay: timeVariant?.sampleMinuteOfDay
        )
    }

    /// 检查是否有缓存（不触发实际烘焙）
    @MainActor
    static func hasCachedArtifact(record: MediaDownloadRecord, renderer: SceneBakeRenderer? = nil) -> Bool {
        guard let art = usableCurrentArtifact(from: record) else { return false }
        if let renderer {
            return art.renderer == renderer
        }
        return true
    }

    /// 优先使用 `MediaDownloadRecord.sceneBakeEligibility`；缺失时在实际烘焙前现场分析。
    /// 使用请求提交时指定的像素尺寸；无窗口的后台调用保留默认屏幕兜底。
    /// FPS 默认值取自用户设置 `scene_bake_fps`（回退 30），且不超过显示器最高刷新率。
    static func bake(
        record: MediaDownloadRecord,
        durationSeconds: Double? = nil,
        fps: Int32? = nil,
        renderer: SceneBakeRenderer = .wallpaperWgpu,
        outputSize: OfflineBakePixelSize? = nil,
        forceRebake: Bool = false,
        timeVariant: TimeBakeVariantSpec? = nil,
        progress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> SceneBakeArtifact {
        if BackgroundRuntimeRole.isRemoteUI {
            var values: [String: Any] = ["record": try JSONEncoder().encode(record), "renderer": renderer.rawValue]
            values["duration"] = durationSeconds
            values["fps"] = fps.map { Int($0) }
            values["width"] = outputSize?.width
            values["height"] = outputSize?.height
            values["forceRebake"] = forceRebake
            if let timeVariant {
                values["timeVariant"] = try JSONEncoder().encode(timeVariant)
            }
            let artifact = try await BackgroundRuntimeBridge.requestCodable("bake.record.wait", arguments: BackgroundPropertyList.encode(values), resultKey: "artifact", as: SceneBakeArtifact.self)
            await progress?(1)
            return artifact
        }

        let effectiveFPS = resolvedBakeFPS(requestedFPS: fps)
        let effectiveDuration: Double
        if let durationSeconds {
            effectiveDuration = durationSeconds
        } else {
            let saved = WaifuXPreferences.shared.double(forKey: "scene_bake_duration")
            effectiveDuration = saved >= 5 ? min(max(saved, 5), 60) : 15
        }
        let eligibility: SceneBakeEligibilitySnapshot
        let contentRoot: URL
        if let existing = record.sceneBakeEligibility {
            eligibility = existing
            contentRoot = URL(fileURLWithPath: existing.contentRootPath)
        } else {
            let resolvedRoot = WorkshopService.resolveWallpaperEngineProjectRoot(
                startingAt: record.localFileURL
            )
            guard SceneBakeEligibilityAnalyzer.sceneContentRootIfEligibleForAnalysis(
                localFileURL: resolvedRoot
            ) != nil else {
                throw SceneOfflineBakeError.ineligible
            }
            guard SystemMemoryPressure.hasRoomForSceneOfflineBake() else {
                throw SceneOfflineBakeError.insufficientMemory
            }

            guard let analyzed = try await SceneBakeEligibilityAnalyzer.analyzeWithinGate(contentRoot: resolvedRoot) else {
                throw SceneOfflineBakeError.insufficientMemory
            }
            eligibility = analyzed
            contentRoot = resolvedRoot

            await MainActor.run {
                MediaLibraryService.shared.attachSceneBakeEligibility(
                    itemID: record.item.id,
                    snapshot: eligibility,
                    triggerAutoBake: false
                )
            }
        }
        return try await bake(
            eligibility: eligibility,
            contentRoot: contentRoot,
            cacheItemID: record.id,
            durationSeconds: effectiveDuration,
            fps: effectiveFPS,
            renderer: renderer,
            persistArtifactToItemID: record.id,
            progressItemID: record.item.id,
            displayTitle: record.item.title,
            outputSize: outputSize,
            forceRebake: forceRebake,
            timeVariant: timeVariant,
            progress: progress
        )
    }

    @MainActor
    private static var postDownloadPosterKeys = Set<String>()

    /// 下载完成、资格就绪后的独立抽帧：只补封面，不改桌面/锁屏，不登记视频成片。
    @MainActor
    static func schedulePosterAfterEligibility(itemID: String) {
        guard BackgroundRuntimeRole.isHelper,
              !WaifuXPreferences.shared.bool(forKey: "auto_bake_scene"),
              let record = MediaLibraryService.shared.downloadRecord(for: itemID), record.isActive,
              let eligibility = record.sceneBakeEligibility else { return }
        let contentRoot = URL(fileURLWithPath: eligibility.contentRootPath)
        guard record.hasSameLocalContent(as: contentRoot) else { return }
        let key = "\(itemID):\(eligibility.analysisId.uuidString)"
        guard postDownloadPosterKeys.insert(key).inserted else { return }

        Task(priority: .utility) { @MainActor in
            defer { postDownloadPosterKeys.remove(key) }
            // 排队后重新读取，不能为已删除、替换或切换策略的记录继续工作。
            guard !Task.isCancelled,
                  !WaifuXPreferences.shared.bool(forKey: "auto_bake_scene"),
                  let current = MediaLibraryService.shared.downloadRecord(for: itemID), current.isActive,
                  current.sceneBakeEligibility?.analysisId == eligibility.analysisId,
                  current.hasSameLocalContent(as: contentRoot) else { return }

            let posterURL: URL?
            if let artifact = usableCurrentArtifact(from: current) {
                posterURL = await ensureSceneBakePosterAndNotify(
                    itemID: itemID, videoURL: URL(fileURLWithPath: artifact.videoPath), notify: false
                )
            } else {
                posterURL = await regenerateDetailRealtimePoster(
                    record: current, reason: "download", forceRegenerate: false
                )
            }
            guard let posterURL, !Task.isCancelled,
                  let latest = MediaLibraryService.shared.downloadRecord(for: itemID), latest.isActive,
                  latest.sceneBakeEligibility?.analysisId == eligibility.analysisId,
                  latest.hasSameLocalContent(as: contentRoot) else { return }
            NotificationCenter.default.post(
                name: .sceneOfflineBakeThumbnailDidUpdate,
                object: itemID,
                userInfo: ["thumbnailURL": posterURL]
            )
            print("[SceneOfflineBake] download poster finished \(itemID): \(posterURL.lastPathComponent)")
        }
    }

    /// 资格写入后后台自动烘焙（推荐/边缘档位）；已有同 `analysisId` 成品则跳过。
    static func scheduleAutoBakeAfterEligibility(itemID: String) {
        Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 200_000_000)
            let record = await MainActor.run { () -> MediaDownloadRecord? in
                MediaLibraryService.shared.downloadedItems.first { $0.item.id == itemID }
            }
            guard let record,
                  let eligibility = record.sceneBakeEligibility else { return }
            if let art = record.sceneBakeArtifact,
               art.analysisId == eligibility.analysisId,
               (art.renderer == nil || art.renderer == .wallpaperWgpu),
               isUsableBakedVideo(at: URL(fileURLWithPath: art.videoPath)) {
                return
            }
            // 纯静态壁纸（渲染器 detect-static 已判定）：不烘焙视频，改走抽帧封面
            if eligibility.isStaticScene == true {
                print("[SceneOfflineBake] auto-bake skipped (static scene) \(itemID) → 静态抽帧")
                let targets = await MainActor.run { realtimePosterTargets(for: nil) }
                await generateStaticScenePosters(
                    contentRoot: URL(fileURLWithPath: eligibility.contentRootPath),
                    eligibility: eligibility,
                    record: record,
                    targets: targets,
                    reason: "auto-bake static",
                    generation: nil,
                    syncToDisplays: false
                )
                return
            }
            if eligibility.isStaticScene == nil {
                // 首次遇到该内容：先让渲染器判定是否纯静态，静态则抽帧并回写标记
                let detection = await detectStaticScene(
                    contentRoot: URL(fileURLWithPath: eligibility.contentRootPath),
                    eligibility: eligibility,
                    itemID: itemID,
                    reason: "auto-bake detect"
                )
                if detection.isStatic {
                    print("[SceneOfflineBake] 渲染器判定纯静态 \(itemID) → 静态抽帧")
                    let targets = await MainActor.run { realtimePosterTargets(for: nil) }
                    await generateStaticScenePosters(
                        contentRoot: URL(fileURLWithPath: eligibility.contentRootPath),
                        eligibility: eligibility,
                        record: record,
                        targets: targets,
                        reason: "auto-bake static",
                        generation: nil,
                        syncToDisplays: false,
                        detection: detection
                    )
                    return
                }
                print("[SceneOfflineBake] 渲染器判定动态 \(itemID) → 继续常规烘焙")
            }
            do {
                // 进度由 SceneOfflineBakeProgressTracker 统一广播
                _ = try await bake(record: record)
                print("[SceneOfflineBake] auto-bake finished \(itemID)")
            } catch {
                print("[SceneOfflineBake] auto-bake failed \(itemID): \(error.localizedDescription)")
            }
        }
    }

    /// 启动时补回丢失的纯静态 scene 封面（无烘焙 MP4，封面只有 detect-static 抽帧这一份）。
    /// 有烘焙 MP4 的条目不在这里处理：卡片 / 详情页缺封面时会从 MP4 现抽。
    /// 串行执行、每次启动最多 `limit` 条，避免与用户操作抢渲染器。
    @MainActor
    static func restoreMissingStaticSceneCovers(limit: Int = 40) async {
        guard BackgroundRuntimeRole.isHelper, !BackgroundRuntimeRole.isIsolatedTest else { return }
        let cache = VideoThumbnailCache.shared
        let candidates = MediaLibraryService.shared.downloadedItems.filter { record in
            guard let eligibility = record.sceneBakeEligibility,
                  eligibility.isStaticScene == true,
                  usableCurrentArtifact(from: record) == nil else { return false }
            if !cache.reusableSceneHDPosters(itemID: record.item.id).isEmpty { return false }
            let targets = realtimePosterTargets(for: nil)
            return !targets.contains { target in
                cache.cachedSceneRealtimePosterFileURLIfExists(
                    itemID: record.item.id,
                    variantKey: realtimePosterVariantKey(eligibility: eligibility, size: target.size)
                ) != nil
            }
        }
        guard !candidates.isEmpty else { return }
        AppLogger.error(.wallpaper, "[SceneCovers] 补回缺失的静态封面", metadata: [
            "missing": String(candidates.count),
            "thisRun": String(min(candidates.count, limit))
        ])
        let targets = realtimePosterTargets(for: nil)
        for record in candidates.prefix(limit) {
            guard !Task.isCancelled, let eligibility = record.sceneBakeEligibility else { return }
            await generateStaticScenePosters(
                contentRoot: URL(fileURLWithPath: eligibility.contentRootPath),
                eligibility: eligibility,
                record: record,
                targets: targets,
                reason: "restore missing cover",
                generation: nil,
                syncToDisplays: false
            )
        }
    }

    /// 详情页「重新抽帧」无烘焙兜底：无 bake MP4 / 本地视频时走渲染器现场抽。
    /// 有烘焙的调用方走视频路径，不要调这里。
    /// 静态 → `detect-static` 直接出 PNG；动态 → 1s 临时烘焙抽一帧。
    /// 只产主屏尺寸的 `scene_realtime_*`（详情 hero + 列表共用），不写屏、不触发整片烘焙。
    /// 下载后补封面传 `forceRegenerate: false` 复用缓存；手动「重新抽帧」默认强制刷新。
    @MainActor
    static func regenerateDetailRealtimePoster(
        record: MediaDownloadRecord, reason: String, forceRegenerate: Bool = true
    ) async -> URL? {
        let itemID = record.item.id
        let contentRoot = WorkshopService.resolveWallpaperEngineProjectRoot(startingAt: record.localFileURL)
        guard FileManager.default.fileExists(atPath: contentRoot.path) else { return nil }

        let eligibility: SceneBakeEligibilitySnapshot
        if let existing = record.sceneBakeEligibility,
           SceneBakeEligibilityAnalyzer.isSameContentRoot(existing.contentRootPath, contentRoot.path),
               existing.analysisId == SceneBakeEligibilityAnalyzer.stableAnalysisId(for: contentRoot) {
            eligibility = existing
        } else {
            guard let analyzed = try? await SceneBakeEligibilityAnalyzer.analyzeWithinGate(contentRoot: contentRoot) else {
                return nil
            }
            eligibility = analyzed
            MediaLibraryService.shared.attachSceneBakeEligibility(
                itemID: itemID,
                snapshot: analyzed,
                triggerAutoBake: false
            )
        }

        let targets = realtimePosterTargets(for: nil)
        guard let primary = targets.first else { return nil }
        let size = primary.size
        let posterCacheID = itemID
        let activeTimeVariant = (record.timeBakeBundle?.isEnabledAndActive == true)
            ? record.timeBakeBundle?.targetVariant(at: .now)
            : nil
        let variantKey = realtimePosterVariantKey(eligibility: eligibility, size: size)
            + (activeTimeVariant.map { "-tv-\($0.spec.sanitizedFileToken)" } ?? "")
        if !forceRegenerate {
            if let cached = VideoThumbnailCache.shared.cachedSceneRealtimePosterFileURLIfExists(
                itemID: posterCacheID, variantKey: variantKey
            ) {
                return cached
            }
        }
        guard !Task.isCancelled, SystemMemoryPressure.hasRoomForSceneOfflineBake() else { return nil }
        let userProperties = SceneConfigOverrideService.mergedPropertiesJSON(
            userPropertiesJSON: SceneWallpaperPropertiesService.propertiesOverrideJSON(
                for: contentRoot.path
            ),
            for: contentRoot.path
        )

        // 先判定静态：静态直接用单帧 PNG 落盘，不烘 1 秒视频。
        let detection = await detectStaticScene(
            contentRoot: contentRoot,
            eligibility: eligibility,
            itemID: itemID,
            reason: reason
        )
        if detection.isStatic, let frameURL = detection.frameURL {
            defer { try? FileManager.default.removeItem(at: frameURL) }
            return await VideoThumbnailCache.shared.sceneRealtimePosterJPEGFileURL(
                forImageFile: frameURL,
                itemID: posterCacheID,
                variantKey: variantKey,
                targetWidth: size.width,
                targetHeight: size.height,
                forceRegenerate: forceRegenerate
            )
        }

        // 检测自己持有串行队列；等检测归还后再为动态抽帧排队，不能嵌套持有。
        let queueJobID = UUID()
        await OfflineBakeSerialQueue.shared.waitForTurn(jobID: queueJobID)
        let posterURL = await { () async -> URL? in
            // 等待期间可能由设壁纸/另一个详情页补好了同一封面。
            if !forceRegenerate {
                guard !WaifuXPreferences.shared.bool(forKey: "auto_bake_scene"),
                      let current = MediaLibraryService.shared.downloadRecord(for: itemID), current.isActive,
                      current.sceneBakeEligibility?.analysisId == eligibility.analysisId,
                      current.hasSameLocalContent(as: contentRoot) else { return nil }
                if let cached = VideoThumbnailCache.shared.cachedSceneRealtimePosterFileURLIfExists(
                    itemID: posterCacheID, variantKey: variantKey
                ) {
                    return cached
                }
            }
            guard !Task.isCancelled, SystemMemoryPressure.hasRoomForSceneOfflineBake() else { return nil }

            // 动态无烘焙：1s 临时烘焙抽一帧（只为出封面，不进 SceneBakes）。
            let temporaryDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("WaifuX", isDirectory: true)
                .appendingPathComponent("TransientScenePosters", isDirectory: true)
            let temporaryVideoURL = temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).mp4")
            let temporarySidecarURL = temporaryVideoURL
                .deletingPathExtension()
                .appendingPathExtension("json")
            try? FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: temporaryVideoURL)
                try? FileManager.default.removeItem(at: temporarySidecarURL)
            }
            guard let artifact = try? await bakeWithWallpaperWgpu(
                contentRoot: contentRoot,
                outURL: temporaryVideoURL,
                eligibility: eligibility,
                width: size.width,
                height: size.height,
                fps: min(resolvedBakeFPS(requestedFPS: nil), 30),
                durationSeconds: 1,
                userProperties: userProperties,
                progress: nil,
                isCompanion: false,
                companionGeneration: nil,
                timeVariant: activeTimeVariant?.spec
            ) else {
                return nil
            }
            let videoURL = URL(fileURLWithPath: artifact.videoPath)
            guard isUsableBakedVideo(at: videoURL) else { return nil }
            return await VideoThumbnailCache.shared.sceneRealtimePosterJPEGFileURL(
                forLocalVideo: videoURL,
                itemID: posterCacheID,
                variantKey: variantKey,
                targetWidth: size.width,
                targetHeight: size.height,
                forceRegenerate: forceRegenerate
            )
        }()
        await OfflineBakeSerialQueue.shared.leave(jobID: queueJobID)
        if let posterURL, let activeTimeVariant {
            MediaLibraryService.shared.attachTimeBakeVariant(
                itemID: itemID,
                variantID: activeTimeVariant.id,
                artifact: nil,
                posterPath: posterURL.path
            )
        }
        return posterURL
    }

    /// Lightweight, main-thread-safe gate: file exists and is non-trivial.
    /// Avoids AVAsset + semaphore on the main actor (that path deadlocked /
    /// starved set-wallpaper when a bake product was present).
    static func isUsableBakedVideo(at url: URL) -> Bool {
        guard url.isFileURL,
              FileManager.default.fileExists(atPath: url.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value > 10_000 else {
            return false
        }
        // 轻量 ISO-BMFF 结构校验：只 seek 顶层 box，拒绝大于 10KB 的垃圾/半成品。
        // 不创建 AVAsset、不解码、不进入真实渲染或 IPC。
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        let length = size.uint64Value
        var offset: UInt64 = 0
        var foundType = false, foundMovie = false, foundMedia = false
        do {
            for _ in 0..<4096 {
                guard offset + 8 <= length else { break }
                try file.seek(toOffset: offset)
                let header = try file.read(upToCount: 16) ?? Data()
                guard header.count >= 8 else { return false }
                func uint(_ range: Range<Int>) -> UInt64 {
                    range.reduce(UInt64(0)) { ($0 << 8) | UInt64(header[$1]) }
                }
                var boxSize = uint(0..<4)
                let type = String(bytes: header[4..<8], encoding: .ascii) ?? ""
                var headerSize: UInt64 = 8
                if boxSize == 1 {
                    guard header.count >= 16 else { return false }
                    boxSize = uint(8..<16); headerSize = 16
                } else if boxSize == 0 { boxSize = length - offset }
                guard boxSize >= headerSize, boxSize <= length - offset else { return false }
                if type == "ftyp" && boxSize >= 16 { foundType = true }
                if type == "moov" && boxSize > headerSize { foundMovie = true }
                if type == "mdat" && boxSize > headerSize { foundMedia = true }
                offset += boxSize
                if offset == length { return foundType && foundMovie && foundMedia }
            }
        } catch { return false }
        return false
    }

    private static func mainDisplayPixelSize() -> (width: Int, height: Int) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let scale = screen?.backingScaleFactor ?? 1
        let width = max(64, Int((frame.width * scale).rounded()))
        let height = max(64, Int((frame.height * scale).rounded()))
        print("[SceneOfflineBake] main display pixels: \(width)x\(height) (frame=\(Int(frame.width))x\(Int(frame.height)), scale=\(scale))")
        return (width, height)
    }

    private static func inspectBakedVideo(at url: URL, expectedWidth: Int? = nil, expectedHeight: Int? = nil) async -> BakedVideoInspection? {
        guard isUsableBakedVideo(at: url) else { return nil }

        let asset = AVURLAsset(url: url)
        let duration = try? await asset.load(.duration)
        guard let durationSec = duration?.seconds, durationSec.isFinite, durationSec > 0.5 else { return nil }
        guard let track = (try? await asset.loadTracks(withMediaType: .video))?.first else { return nil }
        let naturalSize = (try? await track.load(.naturalSize)) ?? .zero
        let preferredTransform = (try? await track.load(.preferredTransform)) ?? .identity
        let transformedSize = naturalSize.applying(preferredTransform)
        let width = abs(Int(transformedSize.width.rounded()))
        let height = abs(Int(transformedSize.height.rounded()))
        guard width > 0, height > 0 else { return nil }
        if let expectedWidth, let expectedHeight, (width != expectedWidth || height != expectedHeight) {
            print("[SceneOfflineBake] invalid cached MP4 size: actual=\(width)x\(height) expected=\(expectedWidth)x\(expectedHeight) url=\(url.path)")
            return nil
        }
        return BakedVideoInspection(duration: durationSec, width: width, height: height)
    }
}
