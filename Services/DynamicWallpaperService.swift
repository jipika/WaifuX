import Foundation
import AppKit
import CommonCrypto
import os

// MARK: - RNCryptor v3 解密器（.cxy -> JSON）

enum DynamicWallpaperCXYError: LocalizedError, Sendable {
    case invalidHeader
    case keyDerivationFailed(Int32)
    case hmacMismatch
    case decryptionFailed(Int32)
    case invalidJSON(String)
    case emptyDataset

    var errorDescription: String? {
        switch self {
        case .invalidHeader:
            return "Invalid .cxy header (expected RNCryptor v3 password format)"
        case .keyDerivationFailed(let code):
            return "PBKDF2 key derivation failed (status: \(code))"
        case .hmacMismatch:
            return "HMAC-SHA256 verification failed"
        case .decryptionFailed(let code):
            return "AES-256-CBC decryption failed (status: \(code))"
        case .invalidJSON(let detail):
            return "Decrypted JSON decode failed: \(detail)"
        case .emptyDataset:
            return "Decrypted dataset is empty"
        }
    }
}

/// 纯 Swift（CommonCrypto）实现的 RNCryptor v3 解密器，用于直接解密动态桌面 CDN 下发的 `.cxy` 列表。
///
/// 格式布局：
/// `[1B version=0x03][1B options=0x01][8B encSalt][8B hmacSalt][16B iv][NB ciphertext][32B hmac-sha256]`
enum DynamicWallpaperCXYDecryptor {
    static let defaultPassword = "wen53656418"
    private static let pbkdf2Iterations: UInt32 = 10_000
    private static let keyLength = 32
    private static let headerLength = 34
    private static let hmacLength = 32

    static func decrypt(_ data: Data, password: String = defaultPassword) throws -> Data {
        guard data.count > headerLength + hmacLength else {
            throw DynamicWallpaperCXYError.invalidHeader
        }

        let base = data.startIndex
        let version = data[base]
        let options = data[base + 1]
        guard version == 0x03, options == 0x01 else {
            throw DynamicWallpaperCXYError.invalidHeader
        }

        let encSalt = Data(data[(base + 2)..<(base + 10)])
        let hmacSalt = Data(data[(base + 10)..<(base + 18)])
        let iv = Data(data[(base + 18)..<(base + 34)])
        let hmacBoundary = data.endIndex - hmacLength
        let hmacInput = data[base..<hmacBoundary]
        let ciphertext = data[(base + 34)..<hmacBoundary]
        let expectedHMAC = data[hmacBoundary..<data.endIndex]

        let passwordData = Data(password.utf8)
        let encKey = try deriveKey(password: passwordData, salt: encSalt)
        let hmacKey = try deriveKey(password: passwordData, salt: hmacSalt)

        var computedHMAC = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        hmacKey.withUnsafeBytes { keyBuf in
            hmacInput.withUnsafeBytes { msgBuf in
                CCHmac(
                    CCHmacAlgorithm(kCCHmacAlgSHA256),
                    keyBuf.baseAddress,
                    hmacKey.count,
                    msgBuf.baseAddress,
                    hmacInput.count,
                    &computedHMAC
                )
            }
        }

        guard constantTimeEquals(computedHMAC, expectedHMAC) else {
            throw DynamicWallpaperCXYError.hmacMismatch
        }

        let outputCapacity = ciphertext.count + kCCBlockSizeAES128
        var output = Data(count: outputCapacity)
        var decryptedLength: size_t = 0

        let status: CCCryptorStatus = output.withUnsafeMutableBytes { outBuf in
            ciphertext.withUnsafeBytes { inBuf in
                encKey.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress,
                            encKey.count,
                            ivBuf.baseAddress,
                            inBuf.baseAddress,
                            ciphertext.count,
                            outBuf.baseAddress,
                            outputCapacity,
                            &decryptedLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            throw DynamicWallpaperCXYError.decryptionFailed(status)
        }

        output.count = decryptedLength
        return output
    }

    private static func deriveKey(password: Data, salt: Data) throws -> Data {
        var derived = Data(count: keyLength)
        let status: Int32 = derived.withUnsafeMutableBytes { derivedBuf in
            password.withUnsafeBytes { passBuf in
                salt.withUnsafeBytes { saltBuf in
                    guard let passPtr = passBuf.baseAddress?.assumingMemoryBound(to: Int8.self),
                          let saltPtr = saltBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let outPtr = derivedBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return Int32(kCCParamError)
                    }
                    return CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passPtr,
                        password.count,
                        saltPtr,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                        pbkdf2Iterations,
                        outPtr,
                        keyLength
                    )
                }
            }
        }

        guard status == kCCSuccess else {
            throw DynamicWallpaperCXYError.keyDerivationFailed(status)
        }
        return derived
    }

    private static func constantTimeEquals(_ lhs: [UInt8], _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (index, byte) in rhs.enumerated() {
            diff |= lhs[index] ^ byte
        }
        return diff == 0
    }
}

// MARK: - 同步元数据与结果类型

struct DynamicWallpaperListManifest: Codable, Sendable, Equatable {
    var seq: Int
    var fileName: String
    var etag: String?
    var lastModified: String?
    var contentLength: Int64?
    var itemCount: Int
    var updatedAt: Date?
}

struct DynamicWallpaperSyncMetadata: Codable, Sendable {
    var schemaVersion: Int = 1
    var collection: DynamicWallpaperListManifest
    var exclusive: DynamicWallpaperListManifest
    var lastCheckedAt: Date?

    /// 代码内置兜底元信息，对应 2026-12-06 同步的内置快照。
    static let bundledFallback = DynamicWallpaperSyncMetadata(
        schemaVersion: 1,
        collection: DynamicWallpaperListManifest(
            seq: 247,
            fileName: "list247.json",
            etag: "\"9e1c5f7f0fd9523fe8637d53f83e4ff2\"",
            lastModified: "Thu, 03 Dec 2026 08:18:16 GMT",
            contentLength: 2_793_906,
            itemCount: 8_104,
            updatedAt: nil
        ),
        exclusive: DynamicWallpaperListManifest(
            seq: 112,
            fileName: "exclusive112.json",
            etag: "\"a0f5d3fef95102f71c8f99969f323b70\"",
            lastModified: "Fri, 16 Oct 2026 16:58:51 GMT",
            contentLength: 264_482,
            itemCount: 846,
            updatedAt: nil
        ),
        lastCheckedAt: nil
    )
}

enum DynamicWallpaperSyncResult: Sendable, Equatable {
    case skippedRecentlyChecked
    case upToDate(totalCount: Int)
    case updated(addedCount: Int, totalCount: Int, collectionSeq: Int, exclusiveSeq: Int)
    case failed(String)
}

enum DynamicWallpaperSyncFeedback: Equatable, Sendable {
    case updated(addedCount: Int, totalCount: Int)
    case upToDate
    case failed(String)
}

// MARK: - 动态桌面（Dynamic Wallpaper）第三方源服务
///
/// 对接「Dynamic Wallpaper」（动态桌面）应用的加密视频壁纸数据。
/// 数据来源为 CDN（`cdn.dynamicwallpaperengine.com`）托管的 `.cxy`（RNCryptor v3 加密）文件，
/// 解密后为 JSON 格式的视频壁纸列表。
///
/// 支持本地快照加载与客户端自动增量动态更新：
/// 1. 启动/首次加载时自动比较 Application Support 缓存与 App Bundle 内置快照的新鲜度，优先使用较新的一份；
/// 2. 后台静默或手动触发检查远端 `.cxy` 更新（支持同编号原位更新 ETag/Last-Modified 检测与未来编号递增探测）；
/// 3. 发现更新后直接下载 `.cxy`、校验 HMAC-SHA256 并用 CommonCrypto 解密、解码校验后原子落盘至 Application Support 并热替换内存列表。
@MainActor
final class DynamicWallpaperService: ObservableObject {
    static let shared = DynamicWallpaperService()

    // MARK: - Published State

    @Published private(set) var isLoading = false
    @Published private(set) var isSyncing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var totalItemCount: Int = 0
    @Published private(set) var lastSyncDate: Date?
    @Published private(set) var lastSyncFeedback: DynamicWallpaperSyncFeedback?
    /// 每次底层数据完成热替换时自增，供 ViewModel 感知并刷新当前列表
    @Published private(set) var dataRevision: Int = 0

    // MARK: - 缓存

    /// 分别保存 Collection 与 Exclusive 原始数据，支持单侧热更新而不丢失另一侧
    private var collectionRawItems: [DynamicWallpaperRawItem] = []
    private var exclusiveRawItems: [DynamicWallpaperRawItem] = []
    /// 所有已加载的原始数据（Collection + Exclusive）
    private var allRawItems: [DynamicWallpaperRawItem] = []
    /// 每个项的 MediaItem 缓存
    private var mediaItemCache: [String: MediaItem] = [:]

    /// 数据就绪标记
    private(set) var isDataReady = false

    // MARK: - 配置

    /// 数据文件是否完全从 Bundle 加载（而非 Application Support 缓存）
    private(set) var isUsingBundledData = false

    /// 当前生效的元数据（用于下次远端比对与冷却控制）
    private var activeMetadata: DynamicWallpaperSyncMetadata?
    /// 飞行中的远端同步任务（并发去重）
    private var inflightSyncTask: Task<DynamicWallpaperSyncResult, Never>?
    /// 静默自动检查最小间隔（6 小时）
    private let autoCheckCooldown: TimeInterval = 6 * 3600

    /// OSS/CDN 基础 URL - Collection 视频
    /// 2026-10-06: 原 whbalzachome.oss-cn-hangzhou bucket 的 Collection 视频已全部 NoSuchKey，
    /// 开发者把资源整体迁到了 cdn.dynamicwallpaperengine.com（旧香港 bucket 也已被 referer 白名单锁死 403）
    private let collectionOSSBase = "https://cdn.dynamicwallpaperengine.com/"
    /// OSS/CDN 基础 URL - Exclusive 视频
    private let exclusiveOSSBase = "https://cdn.dynamicwallpaperengine.com/"

    // MARK: - 数据文件名

    private let collectionFileName = "list247.json"
    private let exclusiveFileName = "exclusive112.json"
    private let bundleManifestFileName = "manifest.json"
    private let syncMetadataFileName = "sync_metadata.json"
    /// 兼容旧快照文件名（仅读取，不再生成）
    private let legacyCollectionFileNames = ["list246.json", "list244.json"]
    private let legacyExclusiveFileNames = ["exclusive111.json", "exclusive109.json"]
    private let dataSubdirectory = "dongtai"

    private nonisolated static let logger = Logger(subsystem: "com.waifux.app", category: "DynamicWallpaperSync")
    private nonisolated static let cdnWallpaperEngineBase = "https://cdn.dynamicwallpaperengine.com/WallpaperEngine/"
    private nonisolated static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    private nonisolated static let maxForwardSequenceProbe = 3

    // MARK: - Init
    // ⚠️ 严禁在 init() 读取 UserDefaults 或执行同步磁盘/网络 IO（macOS 26+ _CFXPreferences 栈溢出约束）

    private init() {}

    // MARK: - 数据加载

    /// 加载数据（自动比较 App Support 缓存与 Bundle 内置快照的新鲜度，优先取较新的一份）
    /// - Returns: 是否成功加载
    func loadData() async -> Bool {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        let bundleDir = findBundleDataDirectory()
        let appSupportDir = applicationSupportDataDirectory()
        let defaultColName = collectionFileName
        let defaultExcName = exclusiveFileName
        let legacyCols = legacyCollectionFileNames
        let legacyExcs = legacyExclusiveFileNames
        let bundleManifestName = bundleManifestFileName
        let syncMetaName = syncMetadataFileName

        let outcome = await Task.detached(priority: .userInitiated) { () -> LocalLoadOutcome in
            Self.loadBestLocalDataset(
                bundleDir: bundleDir,
                appSupportDir: appSupportDir,
                defaultCollectionFileName: defaultColName,
                defaultExclusiveFileName: defaultExcName,
                legacyCollectionFileNames: legacyCols,
                legacyExclusiveFileNames: legacyExcs,
                bundleManifestFileName: bundleManifestName,
                syncMetadataFileName: syncMetaName
            )
        }.value

        guard outcome.hasAnyData else {
            errorMessage = t("未找到动态桌面数据文件，请将解密后的 JSON 文件放入应用支持目录")
            isDataReady = false
            return false
        }

        applyLoadedItems(
            collection: outcome.collectionItems,
            exclusive: outcome.exclusiveItems,
            metadata: outcome.metadata,
            usingBundledOnly: outcome.usingBundledOnly,
            bumpRevision: false
        )
        return true
    }

    /// 从指定目录加载数据
    /// - Parameter directory: 包含 JSON 文件的目录 URL
    /// - Returns: 是否成功加载
    func loadData(from directory: URL) async -> Bool {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        let collectionURL = directory.appendingPathComponent(collectionFileName)
        let exclusiveURL = directory.appendingPathComponent(exclusiveFileName)

        let (colItems, excItems) = await Task.detached(priority: .userInitiated) { () -> ([DynamicWallpaperRawItem], [DynamicWallpaperRawItem]) in
            let col = Self.decodeListFile(at: collectionURL, listType: .collection) ?? []
            let exc = Self.decodeListFile(at: exclusiveURL, listType: .exclusive) ?? []
            return (col, exc)
        }.value

        guard !colItems.isEmpty || !excItems.isEmpty else {
            errorMessage = String(format: t("在 %@ 中未找到有效的 JSON 数据文件"), String(describing: directory.path))
            isDataReady = false
            return false
        }

        applyLoadedItems(
            collection: colItems,
            exclusive: excItems,
            metadata: activeMetadata,
            usingBundledOnly: false,
            bumpRevision: true
        )
        return true
    }

    /// 从指定 URL 下载并加载 JSON 数据
    /// - Parameters:
    ///   - collectionURL: Collection 列表 JSON URL
    ///   - exclusiveURL: Exclusive 列表 JSON URL
    /// - Returns: 是否成功加载
    func loadDataFromRemote(collectionURL: URL, exclusiveURL: URL) async -> Bool {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            async let collectionData = URLSession.shared.data(from: collectionURL).0
            async let exclusiveData = URLSession.shared.data(from: exclusiveURL).0

            let (colData, excData) = try await (collectionData, exclusiveData)

            guard let colItems = Self.decodeListData(colData, listType: .collection),
                  let excItems = Self.decodeListData(excData, listType: .exclusive),
                  (!colItems.isEmpty || !excItems.isEmpty) else {
                errorMessage = t("远程 JSON 数据解析失败")
                isDataReady = false
                return false
            }

            applyLoadedItems(
                collection: colItems,
                exclusive: excItems,
                metadata: activeMetadata,
                usingBundledOnly: false,
                bumpRevision: true
            )
            return true
        } catch {
            errorMessage = String(format: t("远程数据加载失败: %@"), String(describing: error.localizedDescription))
            isDataReady = false
            return false
        }
    }

    // MARK: - 远端动态同步（.cxy 增量检查 + 客户端解密落盘）

    /// 在不阻塞浏览的情况下，按冷却间隔触发一次后台静默更新检查。
    func scheduleBackgroundSyncIfNeeded() {
        guard !isSyncing else { return }
        if let lastChecked = activeMetadata?.lastCheckedAt,
           Date().timeIntervalSince(lastChecked) < autoCheckCooldown {
            return
        }
        Task { [weak self] in
            guard let self else { return }
            _ = await self.checkAndSyncRemoteUpdates(force: false)
        }
    }

    /// 检查并同步远端 CDN 最新动态桌面数据源。
    /// - Parameter force: `true` 跳过 6 小时冷却立即检查（用户手动点击）；`false` 遵守冷却间隔。
    /// - Returns: 同步结果
    @discardableResult
    func checkAndSyncRemoteUpdates(force: Bool = false) async -> DynamicWallpaperSyncResult {
        if let existingTask = inflightSyncTask {
            return await existingTask.value
        }

        // 确保基线数据与元数据已加载
        if !isDataReady {
            _ = await loadData()
        }

        let currentMeta = activeMetadata ?? loadBaselineMetadata()
        if !force, let lastChecked = currentMeta.lastCheckedAt,
           Date().timeIntervalSince(lastChecked) < autoCheckCooldown {
            return .skippedRecentlyChecked
        }

        isSyncing = true
        if force {
            lastSyncFeedback = nil
        }

        let previousCount = allRawItems.count
        let appSupportDir = applicationSupportDataDirectory()
        let syncMetaName = syncMetadataFileName

        let task = Task<DynamicWallpaperSyncResult, Never> { [weak self] in
            let syncOutcome = await Task.detached(priority: .utility) { () -> RemoteSyncWorkerOutcome in
                await Self.performRemoteSync(
                    baseline: currentMeta,
                    appSupportDir: appSupportDir,
                    syncMetadataFileName: syncMetaName
                )
            }.value

            guard let self else { return .failed("Service deallocated") }

            self.isSyncing = false
            self.inflightSyncTask = nil

            switch syncOutcome {
            case .upToDate(let updatedMeta):
                self.activeMetadata = updatedMeta
                self.lastSyncDate = updatedMeta.lastCheckedAt ?? Date()
                if force {
                    self.lastSyncFeedback = .upToDate
                }
                Self.logger.info("DongTai remote sync: up to date (col=\(updatedMeta.collection.seq), exc=\(updatedMeta.exclusive.seq), total=\(self.allRawItems.count))")
                return .upToDate(totalCount: self.allRawItems.count)

            case .updated(let newCollection, let newExclusive, let updatedMeta):
                let mergedCollection = newCollection ?? self.collectionRawItems
                let mergedExclusive = newExclusive ?? self.exclusiveRawItems
                let newTotal = mergedCollection.count + mergedExclusive.count
                let addedCount = max(0, newTotal - previousCount)

                self.applyLoadedItems(
                    collection: mergedCollection,
                    exclusive: mergedExclusive,
                    metadata: updatedMeta,
                    usingBundledOnly: false,
                    bumpRevision: true
                )
                self.lastSyncDate = updatedMeta.lastCheckedAt ?? Date()
                self.lastSyncFeedback = .updated(addedCount: addedCount, totalCount: newTotal)

                Self.logger.notice("DongTai remote sync updated: +\(addedCount) items, total=\(newTotal) (col=list\(updatedMeta.collection.seq), exc=exclusive\(updatedMeta.exclusive.seq))")
                return .updated(
                    addedCount: addedCount,
                    totalCount: newTotal,
                    collectionSeq: updatedMeta.collection.seq,
                    exclusiveSeq: updatedMeta.exclusive.seq
                )

            case .failed(let message):
                if force {
                    self.lastSyncFeedback = .failed(message)
                }
                Self.logger.error("DongTai remote sync failed: \(message, privacy: .public)")
                return .failed(message)
            }
        }

        inflightSyncTask = task
        return await task.value
    }

    func clearSyncFeedback() {
        lastSyncFeedback = nil
    }

    // MARK: - 数据查询

    /// 查询媒体项
    /// - Parameters:
    ///   - params: 搜索/筛选参数
    /// - Returns: 查询结果
    func queryItems(params: DynamicWallpaperSearchParams) -> DynamicWallpaperQueryResult {
        guard isDataReady else {
            return DynamicWallpaperQueryResult(items: [], hasMore: false, totalCount: 0)
        }

        var filtered = allRawItems

        // 按列表类型筛选
        if params.listType != .all {
            filtered = filtered.filter { isMatchingListType($0, type: params.listType) }
        }

        // 按分类筛选
        if !params.categories.isEmpty {
            filtered = filtered.filter { item in
                params.categories.contains { $0.rawValue == item.category }
            }
        }

        // 按音频筛选
        if let hasAudio = params.hasAudio {
            filtered = filtered.filter { $0.hasAudioFlag == hasAudio }
        }

        // 按 4K 筛选
        if let isFourK = params.isFourK {
            filtered = filtered.filter { $0.isFourKFlag == isFourK }
        }

        // 搜索
        if !params.query.isEmpty {
            let query = params.query.lowercased()
            filtered = filtered.filter { item in
                item.engTag.lowercased().contains(query) ||
                item.chinaTag.lowercased().contains(query) ||
                item.videoName.lowercased().contains(query)
            }
        }

        // 排序（归一化二值标记 + 跨表相对进度 + 原始索引/文件名兜底，确保每次结果顺序确定）
        switch params.sortBy {
        case .newest:
            filtered.sort { Self.isNewer($0, $1) }
        case .popular:
            filtered.sort {
                if $0.sortPopularity != $1.sortPopularity { return $0.sortPopularity > $1.sortPopularity }
                return Self.isNewer($0, $1)
            }
        case .audio:
            filtered.sort {
                if $0.sortAudio != $1.sortAudio { return $0.sortAudio > $1.sortAudio }
                if $0.sortPopularity != $1.sortPopularity { return $0.sortPopularity > $1.sortPopularity }
                return Self.isNewer($0, $1)
            }
        case .fourK:
            filtered.sort {
                if $0.sortFourK != $1.sortFourK { return $0.sortFourK > $1.sortFourK }
                if $0.sortPopularity != $1.sortPopularity { return $0.sortPopularity > $1.sortPopularity }
                return Self.isNewer($0, $1)
            }
        }

        totalItemCount = filtered.count

        // 分页
        let startIndex = (params.page - 1) * params.pageSize
        guard startIndex < filtered.count else {
            return DynamicWallpaperQueryResult(items: [], hasMore: false, totalCount: filtered.count)
        }

        let endIndex = min(startIndex + params.pageSize, filtered.count)
        let pageItems = Array(filtered[startIndex..<endIndex])

        // 转换为 MediaItem（使用稳定 ID 缓存，不依赖排序位置）
        let mediaItems = pageItems.enumerated().map { offset, rawItem in
            let cacheKey = rawItem.stableItemID
            if let cached = mediaItemCache[cacheKey] {
                return cached
            }
            let item = rawItem.toMediaItem(index: startIndex + offset)
            mediaItemCache[cacheKey] = item
            return item
        }

        return DynamicWallpaperQueryResult(
            items: mediaItems,
            hasMore: endIndex < filtered.count,
            totalCount: filtered.count
        )
    }

    // MARK: - 获取分类统计

    /// 获取各分类的统计数据
    var categoryStatistics: [(DynamicWallpaperCategory, Int)] {
        guard isDataReady else { return [] }

        var counts: [DynamicWallpaperCategory: Int] = [:]
        for item in allRawItems {
            if let cat = DynamicWallpaperCategory(rawValue: item.category) {
                counts[cat, default: 0] += 1
            }
        }

        return DynamicWallpaperCategory.allCases.compactMap { cat in
            guard let count = counts[cat], count > 0 else { return nil }
            return (cat, count)
        }.sorted { $0.1 > $1.1 }
    }

    /// 含音频和 4K 的统计数据
    var audioItemCount: Int {
        allRawItems.filter(\.hasAudioFlag).count
    }

    var fourKItemCount: Int {
        allRawItems.filter(\.isFourKFlag).count
    }

    var popularItemCount: Int {
        allRawItems.filter(\.isPopularFlag).count
    }

    /// 跨列表按相对进度（0..1）降序比较新旧；同进度时按原始索引、文件名确定性排序。
    private static func isNewer(_ lhs: DynamicWallpaperRawItem, _ rhs: DynamicWallpaperRawItem) -> Bool {
        if lhs.newestRelativeProgress != rhs.newestRelativeProgress {
            return lhs.newestRelativeProgress > rhs.newestRelativeProgress
        }
        if lhs.newestSortIndex != rhs.newestSortIndex {
            return lhs.newestSortIndex > rhs.newestSortIndex
        }
        return lhs.videoName > rhs.videoName
    }

    /// 当前已加载的总条目数（不受筛选条件影响）
    var loadedDatasetCount: Int {
        allRawItems.count
    }

    // MARK: - URL 解析

    /// 判断给定的 URL 字符串是否为本服务可处理的 OSS/CDN 视频链接
    func canHandleOSSURL(_ urlString: String) -> Bool {
        urlString.contains("cdn.dynamicwallpaperengine.com") ||
        urlString.contains("whbalzachome.oss-cn-hangzhou.aliyuncs.com") ||
        urlString.contains("hongkongossofwhbalzac.oss-accelerate.aliyuncs.com")
    }

    /// 通过 OSS 视频 URL 查找对应的 MediaItem
    /// - Parameter urlString: OSS 视频完整 URL
    /// - Throws: 未找到时抛出错误
    /// - Returns: 匹配的 MediaItem
    func resolveItemByOSSURL(_ urlString: String) async throws -> MediaItem {
        if !isDataReady {
            _ = await loadData()
        }
        guard isDataReady else {
            throw NSError(domain: "DynamicWallpaperService", code: -1,
                         userInfo: [NSLocalizedDescriptionKey: t("动态桌面数据尚未加载")])
        }

        // 从 URL 中提取 videoName（最后一段路径）
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "DynamicWallpaperService", code: -2,
                         userInfo: [NSLocalizedDescriptionKey: t("无效的 URL")])
        }
        let videoName = url.lastPathComponent
        guard !videoName.isEmpty else {
            throw NSError(domain: "DynamicWallpaperService", code: -3,
                         userInfo: [NSLocalizedDescriptionKey: t("无法从 URL 中提取视频文件名")])
        }

        // 在原始数据中查找匹配的 videoName
        guard let rawItem = allRawItems.first(where: { $0.videoName == videoName }) else {
            throw NSError(domain: "DynamicWallpaperService", code: -4,
                         userInfo: [NSLocalizedDescriptionKey: t("未找到与链接匹配的动态桌面视频")])
        }

        // 检查缓存
        let cacheKey = rawItem.stableItemID
        if let cached = mediaItemCache[cacheKey] {
            return cached
        }

        // 找到该 item 在过滤前全列表中的索引（用于保持稳定 ID）
        let index = allRawItems.firstIndex(where: { $0.videoName == videoName }) ?? 0
        let item = rawItem.toMediaItem(index: index)
        mediaItemCache[cacheKey] = item
        return item
    }

    // MARK: - 资源释放

    func clearData() {
        collectionRawItems.removeAll()
        exclusiveRawItems.removeAll()
        allRawItems.removeAll()
        mediaItemCache.removeAll()
        isDataReady = false
        totalItemCount = 0
    }

    // MARK: - 内部状态应用

    private func applyLoadedItems(
        collection: [DynamicWallpaperRawItem],
        exclusive: [DynamicWallpaperRawItem],
        metadata: DynamicWallpaperSyncMetadata?,
        usingBundledOnly: Bool,
        bumpRevision: Bool
    ) {
        collectionRawItems = collection
        exclusiveRawItems = exclusive
        allRawItems = collection + exclusive
        mediaItemCache.removeAll()
        isUsingBundledData = usingBundledOnly
        isDataReady = !allRawItems.isEmpty
        totalItemCount = allRawItems.count
        if let metadata {
            activeMetadata = metadata
            if let checked = metadata.lastCheckedAt {
                lastSyncDate = checked
            }
        }
        if bumpRevision {
            dataRevision &+= 1
        }
    }

    // MARK: - 目录定位

    private func findBundleDataDirectory() -> URL? {
        guard let bundleRes = Bundle.main.resourceURL else { return nil }
        let fm = FileManager.default
        // 兼容两种 Bundle 布局：
        // 1. Resources/ 作为 folder reference → dongtai/ 在 Resources/Resources/dongtai/
        // 2. 扁平布局 → dongtai/ 在 Resources/dongtai/
        let candidates = [
            bundleRes.appendingPathComponent("Resources").appendingPathComponent(dataSubdirectory),
            bundleRes.appendingPathComponent(dataSubdirectory)
        ]
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    private func applicationSupportDataDirectory() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("com.waifux.app", isDirectory: true)
            .appendingPathComponent(dataSubdirectory, isDirectory: true)
    }

    private func loadBaselineMetadata() -> DynamicWallpaperSyncMetadata {
        let appSupportDir = applicationSupportDataDirectory()
        let bundleDir = findBundleDataDirectory()
        return Self.resolveEffectiveMetadata(
            bundleDir: bundleDir,
            appSupportDir: appSupportDir,
            bundleManifestFileName: bundleManifestFileName,
            syncMetadataFileName: syncMetadataFileName
        )
    }

    // MARK: - 后台本地加载（新鲜度优先）

    private struct LocalLoadOutcome: Sendable {
        let collectionItems: [DynamicWallpaperRawItem]
        let exclusiveItems: [DynamicWallpaperRawItem]
        let metadata: DynamicWallpaperSyncMetadata
        let usingBundledOnly: Bool

        var hasAnyData: Bool {
            !collectionItems.isEmpty || !exclusiveItems.isEmpty
        }
    }

    private nonisolated static func loadBestLocalDataset(
        bundleDir: URL?,
        appSupportDir: URL?,
        defaultCollectionFileName: String,
        defaultExclusiveFileName: String,
        legacyCollectionFileNames: [String],
        legacyExclusiveFileNames: [String],
        bundleManifestFileName: String,
        syncMetadataFileName: String
    ) -> LocalLoadOutcome {
        let bundleMeta = readMetadata(in: bundleDir, fileName: bundleManifestFileName) ?? .bundledFallback
        let appSupportMeta = readMetadata(in: appSupportDir, fileName: syncMetadataFileName)

        let colPreferAppSupport = shouldPreferAppSupport(
            appSupportManifest: appSupportMeta?.collection,
            bundleManifest: bundleMeta.collection,
            appSupportDir: appSupportDir,
            bundleDir: bundleDir,
            defaultFileName: defaultCollectionFileName
        )
        let excPreferAppSupport = shouldPreferAppSupport(
            appSupportManifest: appSupportMeta?.exclusive,
            bundleManifest: bundleMeta.exclusive,
            appSupportDir: appSupportDir,
            bundleDir: bundleDir,
            defaultFileName: defaultExclusiveFileName
        )

        let colCandidateNames = uniqueStrings(
            [appSupportMeta?.collection.fileName, bundleMeta.collection.fileName, defaultCollectionFileName]
            + legacyCollectionFileNames
        )
        let excCandidateNames = uniqueStrings(
            [appSupportMeta?.exclusive.fileName, bundleMeta.exclusive.fileName, defaultExclusiveFileName]
            + legacyExclusiveFileNames
        )

        let colLoaded = loadSingleListWithFallback(
            preferAppSupport: colPreferAppSupport,
            appSupportDir: appSupportDir,
            bundleDir: bundleDir,
            candidateFileNames: colCandidateNames,
            listType: .collection
        )
        let excLoaded = loadSingleListWithFallback(
            preferAppSupport: excPreferAppSupport,
            appSupportDir: appSupportDir,
            bundleDir: bundleDir,
            candidateFileNames: excCandidateNames,
            listType: .exclusive
        )

        var resolvedMeta = resolveEffectiveMetadata(
            bundleDir: bundleDir,
            appSupportDir: appSupportDir,
            bundleManifestFileName: bundleManifestFileName,
            syncMetadataFileName: syncMetadataFileName
        )
        if !colLoaded.items.isEmpty {
            resolvedMeta.collection.itemCount = colLoaded.items.count
        }
        if !excLoaded.items.isEmpty {
            resolvedMeta.exclusive.itemCount = excLoaded.items.count
        }

        let usingBundledOnly = !colLoaded.fromAppSupport && !excLoaded.fromAppSupport
        return LocalLoadOutcome(
            collectionItems: colLoaded.items,
            exclusiveItems: excLoaded.items,
            metadata: resolvedMeta,
            usingBundledOnly: usingBundledOnly
        )
    }

    private nonisolated static func resolveEffectiveMetadata(
        bundleDir: URL?,
        appSupportDir: URL?,
        bundleManifestFileName: String,
        syncMetadataFileName: String
    ) -> DynamicWallpaperSyncMetadata {
        let bundleMeta = readMetadata(in: bundleDir, fileName: bundleManifestFileName) ?? .bundledFallback
        guard let appMeta = readMetadata(in: appSupportDir, fileName: syncMetadataFileName) else {
            return bundleMeta
        }

        let colChoice = shouldPreferAppSupport(
            appSupportManifest: appMeta.collection,
            bundleManifest: bundleMeta.collection,
            appSupportDir: appSupportDir,
            bundleDir: bundleDir,
            defaultFileName: bundleMeta.collection.fileName
        ) ? appMeta.collection : bundleMeta.collection

        let excChoice = shouldPreferAppSupport(
            appSupportManifest: appMeta.exclusive,
            bundleManifest: bundleMeta.exclusive,
            appSupportDir: appSupportDir,
            bundleDir: bundleDir,
            defaultFileName: bundleMeta.exclusive.fileName
        ) ? appMeta.exclusive : bundleMeta.exclusive

        return DynamicWallpaperSyncMetadata(
            schemaVersion: max(appMeta.schemaVersion, bundleMeta.schemaVersion),
            collection: colChoice,
            exclusive: excChoice,
            lastCheckedAt: appMeta.lastCheckedAt
        )
    }

    /// 判断同一列表是否应优先读取 Application Support 缓存（而非 App Bundle 内置快照）。
    private nonisolated static func shouldPreferAppSupport(
        appSupportManifest: DynamicWallpaperListManifest?,
        bundleManifest: DynamicWallpaperListManifest,
        appSupportDir: URL?,
        bundleDir: URL?,
        defaultFileName: String
    ) -> Bool {
        guard let appSupportDir else { return false }
        let fm = FileManager.default

        let appFileName = appSupportManifest?.fileName ?? defaultFileName
        let appURL = appSupportDir.appendingPathComponent(appFileName)
        guard fm.fileExists(atPath: appURL.path) else { return false }

        // Bundle 不可用时只能用 App Support
        guard let bundleDir else { return true }
        let bundleURL = bundleDir.appendingPathComponent(bundleManifest.fileName)
        guard fm.fileExists(atPath: bundleURL.path) else { return true }

        // 1. 有同步元数据时优先按 seq 比较；同 seq 下若 ETag / Last-Modified 已更新且缓存文件不旧于 Bundle，
        //    即使远端未来发生过条目下架（itemCount 略减）也优先使用新缓存；新装新版 App 时 Bundle 文件 mtime 更新会自动胜出。
        if let appManifest = appSupportManifest {
            if appManifest.seq != bundleManifest.seq {
                return appManifest.seq > bundleManifest.seq
            }
            let sameToken = normalizedToken(appManifest.etag) == normalizedToken(bundleManifest.etag)
                && appManifest.lastModified == bundleManifest.lastModified
            if !sameToken {
                if isFile(appURL, newerThanOrEqualTo: bundleURL) {
                    return true
                }
                return appManifest.itemCount > bundleManifest.itemCount
            }
            if appManifest.itemCount != bundleManifest.itemCount {
                return appManifest.itemCount > bundleManifest.itemCount
            }
            return true
        }

        // 2. 无同步元数据（如外部手动放置的 list247.json）：比较文件体积或修改时间
        let appSize = fileSize(of: appURL)
        let bundleSize = fileSize(of: bundleURL)
        if appSize != bundleSize {
            return appSize > bundleSize
        }
        return isFile(appURL, newerThanOrEqualTo: bundleURL)
    }

    private nonisolated static func loadSingleListWithFallback(
        preferAppSupport: Bool,
        appSupportDir: URL?,
        bundleDir: URL?,
        candidateFileNames: [String],
        listType: DynamicWallpaperListType
    ) -> (items: [DynamicWallpaperRawItem], fromAppSupport: Bool) {
        let primaryDir = preferAppSupport ? appSupportDir : bundleDir
        let fallbackDir = preferAppSupport ? bundleDir : appSupportDir

        if let dir = primaryDir,
           let items = decodeFirstMatchingFile(in: dir, fileNames: candidateFileNames, listType: listType) {
            return (items, preferAppSupport)
        }
        if let dir = fallbackDir,
           let items = decodeFirstMatchingFile(in: dir, fileNames: candidateFileNames, listType: listType) {
            return (items, !preferAppSupport)
        }
        return ([], false)
    }

    private nonisolated static func decodeFirstMatchingFile(
        in directory: URL,
        fileNames: [String],
        listType: DynamicWallpaperListType
    ) -> [DynamicWallpaperRawItem]? {
        let fm = FileManager.default
        for name in fileNames {
            let url = directory.appendingPathComponent(name)
            guard fm.fileExists(atPath: url.path) else { continue }
            if let items = decodeListFile(at: url, listType: listType), !items.isEmpty {
                return items
            }
        }
        return nil
    }

    private nonisolated static func decodeListFile(
        at url: URL,
        listType: DynamicWallpaperListType? = nil
    ) -> [DynamicWallpaperRawItem]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decodeListData(data, listType: listType)
    }

    private nonisolated static func decodeListData(
        _ data: Data,
        listType: DynamicWallpaperListType? = nil
    ) -> [DynamicWallpaperRawItem]? {
        do {
            var items = try JSONDecoder().decode([DynamicWallpaperRawItem].self, from: data)
            let totalCount = items.count
            for i in items.indices {
                items[i].category = items[i].category.trimmingCharacters(in: .whitespaces)
                // 记录列表内位置与总长（collection/exclusive 各自独立计数），供单表与跨表相对进度排序使用
                items[i].listIndex = i
                items[i].listTotalCount = totalCount
                items[i].sourceListType = listType
            }
            return items
        } catch {
            logger.error("DynamicWallpaper JSON decode failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - 后台远端同步实现

    private enum RemoteListKind: Sendable {
        case collection
        case exclusive

        func remoteCXYURL(seq: Int) -> URL {
            let fileName: String
            switch self {
            case .collection:
                fileName = "wallpaperenginelist\(seq).cxy"
            case .exclusive:
                fileName = "wallpaperengine_exclusive\(seq).cxy"
            }
            return URL(string: "\(DynamicWallpaperService.cdnWallpaperEngineBase)\(fileName)")!
        }

        func localJSONFileName(seq: Int) -> String {
            switch self {
            case .collection:
                return "list\(seq).json"
            case .exclusive:
                return "exclusive\(seq).json"
            }
        }
    }

    private struct RemoteHeadInfo: Sendable {
        let statusCode: Int
        let etag: String?
        let lastModified: String?
        let contentLength: Int64?
    }

    private enum SingleListSyncOutcome: Sendable {
        case upToDate(DynamicWallpaperListManifest)
        case updated(items: [DynamicWallpaperRawItem], manifest: DynamicWallpaperListManifest)
        case failed(String)
    }

    private enum RemoteSyncWorkerOutcome: Sendable {
        case upToDate(DynamicWallpaperSyncMetadata)
        case updated(
            collection: [DynamicWallpaperRawItem]?,
            exclusive: [DynamicWallpaperRawItem]?,
            metadata: DynamicWallpaperSyncMetadata
        )
        case failed(String)
    }

    private nonisolated static func performRemoteSync(
        baseline: DynamicWallpaperSyncMetadata,
        appSupportDir: URL?,
        syncMetadataFileName: String
    ) async -> RemoteSyncWorkerOutcome {
        guard let appSupportDir else {
            return .failed("Application Support directory unavailable")
        }

        async let colOutcomeTask = syncSingleRemoteList(
            kind: .collection,
            baseline: baseline.collection,
            appSupportDir: appSupportDir
        )
        async let excOutcomeTask = syncSingleRemoteList(
            kind: .exclusive,
            baseline: baseline.exclusive,
            appSupportDir: appSupportDir
        )

        let (colOutcome, excOutcome) = await (colOutcomeTask, excOutcomeTask)

        var newCollectionItems: [DynamicWallpaperRawItem]?
        var newExclusiveItems: [DynamicWallpaperRawItem]?
        var newColManifest = baseline.collection
        var newExcManifest = baseline.exclusive
        var errors: [String] = []
        var anySucceeded = false

        switch colOutcome {
        case .upToDate(let m):
            newColManifest = m
            anySucceeded = true
        case .updated(let items, let m):
            newCollectionItems = items
            newColManifest = m
            anySucceeded = true
        case .failed(let err):
            errors.append("collection: \(err)")
        }

        switch excOutcome {
        case .upToDate(let m):
            newExcManifest = m
            anySucceeded = true
        case .updated(let items, let m):
            newExclusiveItems = items
            newExcManifest = m
            anySucceeded = true
        case .failed(let err):
            errors.append("exclusive: \(err)")
        }

        guard anySucceeded else {
            return .failed(errors.joined(separator: "; "))
        }

        let updatedMeta = DynamicWallpaperSyncMetadata(
            schemaVersion: 1,
            collection: newColManifest,
            exclusive: newExcManifest,
            lastCheckedAt: Date()
        )
        try? writeMetadataAtomically(updatedMeta, to: appSupportDir, fileName: syncMetadataFileName)

        if newCollectionItems != nil || newExclusiveItems != nil {
            return .updated(
                collection: newCollectionItems,
                exclusive: newExclusiveItems,
                metadata: updatedMeta
            )
        }

        return .upToDate(updatedMeta)
    }

    private nonisolated static func syncSingleRemoteList(
        kind: RemoteListKind,
        baseline: DynamicWallpaperListManifest,
        appSupportDir: URL
    ) async -> SingleListSyncOutcome {
        // 1. 先探测是否存在更高编号（例如 list248.cxy / exclusive113.cxy）
        var targetSeq = baseline.seq
        var headForTarget: RemoteHeadInfo?

        for step in 1...maxForwardSequenceProbe {
            let candidateSeq = baseline.seq + step
            let probeURL = kind.remoteCXYURL(seq: candidateSeq)
            guard let probeHead = try? await fetchHeadInfo(url: probeURL) else {
                break
            }
            if probeHead.statusCode == 200 {
                targetSeq = candidateSeq
                headForTarget = probeHead
            } else {
                break
            }
        }

        // 2. 若未发现更高编号，检查当前编号是否发生了同文件名原位更新
        let isSequenceUpgraded = targetSeq > baseline.seq
        if !isSequenceUpgraded {
            let currentURL = kind.remoteCXYURL(seq: targetSeq)
            do {
                let head = try await fetchHeadInfo(url: currentURL)
                guard head.statusCode == 200 else {
                    return .failed("HTTP \(head.statusCode) for \(currentURL.lastPathComponent)")
                }
                headForTarget = head

                if isRemoteUnchanged(head: head, baseline: baseline) {
                    return .upToDate(baseline)
                }
            } catch {
                return .failed(error.localizedDescription)
            }
        }

        // 3. 下载最新 .cxy 并解密 + JSON 校验
        let downloadURL = kind.remoteCXYURL(seq: targetSeq)
        do {
            let (cxyData, response) = try await fetchData(url: downloadURL, timeout: 45)
            guard response.statusCode == 200 else {
                return .failed("HTTP \(response.statusCode) downloading \(downloadURL.lastPathComponent)")
            }

            let plaintext = try DynamicWallpaperCXYDecryptor.decrypt(cxyData)
            let listType: DynamicWallpaperListType = kind == .collection ? .collection : .exclusive
            guard let items = decodeListData(plaintext, listType: listType) else {
                throw DynamicWallpaperCXYError.invalidJSON("decode returned nil")
            }
            guard !items.isEmpty else {
                throw DynamicWallpaperCXYError.emptyDataset
            }

            // 4. 原子写入 Application Support（原样落盘解密 JSON，不改变数组顺序）
            let localFileName = kind.localJSONFileName(seq: targetSeq)
            let destinationURL = appSupportDir.appendingPathComponent(localFileName)
            try writeDataAtomically(plaintext, to: destinationURL)

            let finalETag = response.value(forHTTPHeaderField: "ETag") ?? headForTarget?.etag
            let finalLastModified = response.value(forHTTPHeaderField: "Last-Modified") ?? headForTarget?.lastModified
            let finalContentLength = Int64(cxyData.count)

            let updatedManifest = DynamicWallpaperListManifest(
                seq: targetSeq,
                fileName: localFileName,
                etag: finalETag,
                lastModified: finalLastModified,
                contentLength: finalContentLength,
                itemCount: items.count,
                updatedAt: Date()
            )
            return .updated(items: items, manifest: updatedManifest)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private nonisolated static func isRemoteUnchanged(
        head: RemoteHeadInfo,
        baseline: DynamicWallpaperListManifest
    ) -> Bool {
        if let remoteETag = normalizedToken(head.etag),
           let localETag = normalizedToken(baseline.etag) {
            return remoteETag == localETag
        }

        if let remoteLM = head.lastModified, !remoteLM.isEmpty,
           let localLM = baseline.lastModified, !localLM.isEmpty,
           let remoteLen = head.contentLength, remoteLen > 0,
           let localLen = baseline.contentLength, localLen > 0 {
            return remoteLM == localLM && remoteLen == localLen
        }

        return false
    }

    private nonisolated static func fetchHeadInfo(url: URL) async throws -> RemoteHeadInfo {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "HEAD"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        let lengthHeader = http.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) }
        return RemoteHeadInfo(
            statusCode: http.statusCode,
            etag: http.value(forHTTPHeaderField: "ETag"),
            lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
            contentLength: lengthHeader
        )
    }

    private nonisolated static func fetchData(url: URL, timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    // MARK: - 文件与元数据工具

    private nonisolated static func readMetadata(in directory: URL?, fileName: String) -> DynamicWallpaperSyncMetadata? {
        guard let directory else { return nil }
        let url = directory.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(DynamicWallpaperSyncMetadata.self, from: data)
    }

    private nonisolated static func writeMetadataAtomically(
        _ metadata: DynamicWallpaperSyncMetadata,
        to directory: URL,
        fileName: String
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(metadata)
        try writeDataAtomically(data, to: directory.appendingPathComponent(fileName))
    }

    private nonisolated static func writeDataAtomically(_ data: Data, to destinationURL: URL) throws {
        let fm = FileManager.default
        let dir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let tempURL = dir.appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        defer {
            if fm.fileExists(atPath: tempURL.path) {
                try? fm.removeItem(at: tempURL)
            }
        }
        try data.write(to: tempURL, options: .atomic)
        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: destinationURL)
        }
    }

    private nonisolated static func normalizedToken(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed.hasPrefix("W/") ? String(trimmed.dropFirst(2)) : trimmed
    }

    private nonisolated static func fileSize(of url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    }

    private nonisolated static func isFile(_ lhs: URL, newerThanOrEqualTo rhs: URL) -> Bool {
        let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return lDate >= rDate
    }

    private nonisolated static func uniqueStrings(_ candidates: [String?]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for candidate in candidates {
            guard let value = candidate, !value.isEmpty, seen.insert(value).inserted else { continue }
            result.append(value)
        }
        return result
    }

    /// 判断原始项是否匹配指定列表类型
    private func isMatchingListType(_ item: DynamicWallpaperRawItem, type: DynamicWallpaperListType) -> Bool {
        switch type {
        case .all:
            return true
        case .collection:
            return item.detectedListType == "collection"
        case .exclusive:
            return item.detectedListType == "exclusive"
        }
    }
}

// MARK: - 查询结果

struct DynamicWallpaperQueryResult {
    let items: [MediaItem]
    let hasMore: Bool
    let totalCount: Int
}
