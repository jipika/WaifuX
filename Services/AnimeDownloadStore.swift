import Foundation
import Combine

// MARK: - 动漫下载记录
//
// 一条记录 = 一集已缓存的本地视频。ID 采用 "\(ruleId)__\(episodeId)"（与
// PlaybackProgressCache 的 progressId 拼法一致），保证同一集在不同源之间互不覆盖。
// 只存终态记录；未完成任务由引擎的独立去敏队列快照管理。

struct AnimeDownloadRecord: Identifiable, Codable, Equatable {
    let id: String
    /// 动漫 ID（Bangumi/搜索结果 ID），用于按番剧聚合
    let animeId: String
    let animeTitle: String
    let coverURL: String?
    let sourceId: String
    let sourceName: String
    let episodeId: String
    let episodeName: String?
    let episodeNumber: Int
    /// 本地缓存文件绝对路径
    var localFilePath: String
    var downloadedAt: Date
    /// 文件字节数（用于展示与完整性校验）
    var fileSizeBytes: Int64
    /// 旧记录兼容字段。新下载不保存媒体 URL，避免签名令牌落盘。
    var originalURL: String?
    /// 关联的下载文件夹（暂为 nil，保留与媒体库一致的结构）
    var folderID: String?
    /// 原始任务身份的不可逆哈希；恢复后的页面 URL 改签名时仍可命中原集任务。
    var taskIdentity: String?

    init(
        anime: AnimeSearchResult,
        source: AnimeRule,
        episode: AnimeDetail.AnimeEpisodeItem,
        localFilePath: String,
        fileSizeBytes: Int64,
        originalURL: String?
    ) {
        self.id = AnimeDownloadRecord.recordID(ruleId: source.id, episodeId: episode.id)
        self.animeId = anime.id
        self.animeTitle = anime.title
        self.coverURL = anime.coverURL
        self.sourceId = source.id
        self.sourceName = source.name
        self.episodeId = episode.id
        self.episodeName = episode.name
        self.episodeNumber = episode.episodeNumber
        self.localFilePath = localFilePath
        self.downloadedAt = .now
        self.fileSizeBytes = fileSizeBytes
        self.originalURL = nil // 保留初始化参数以兼容旧调用方；不持久化媒体签名 URL。
        self.folderID = nil
        self.taskIdentity = AnimeDownloadTaskDescriptor.identity(sourceID: source.id, episodeID: episode.id)
    }

    static func recordID(ruleId: String, episodeId: String) -> String {
        "\(ruleId)__\(episodeId)"
    }

    var localFileURL: URL { URL(fileURLWithPath: localFilePath) }

    /// 文件是否仍存在于磁盘
    var fileExists: Bool {
        FileManager.default.fileExists(atPath: localFilePath)
    }
}

// MARK: - 下载组条目（我的库下载 tab 按番剧聚合展示）

struct AnimeDownloadGroupItem: Identifiable {
    let animeId: String
    let searchResult: AnimeSearchResult
    let downloadedCount: Int
    let recordIDs: Set<String>

    var id: String { animeId }
}

// MARK: - 动漫下载存储

@MainActor
final class AnimeDownloadStore: ObservableObject {
    static let shared = AnimeDownloadStore()

    private let cache = CachePersistenceService.shared
    private let downloadCategory = "anime/downloads"

    @Published private(set) var records: [String: AnimeDownloadRecord] = [:]

    private init() {
        // ⚠️ 不在 init 中读 UserDefaults，避免 _CFXPreferences 递归栈溢出
    }

    /// 延迟恢复持久化数据（在 AppDelegate.restoreAllDataAsync 中调用）
    func restoreSavedData() {
        loadFromDisk()
    }

    private func loadFromDisk() {
        let decoder = JSONDecoder()

        // 1) 分类索引 → 记录
        let cached: [AnimeDownloadRecord] = cache.loadAll(category: downloadCategory)
        if !cached.isEmpty {
            var dict: [String: AnimeDownloadRecord] = [:]
            for record in cached {
                dict[record.id] = record
            }
            records = dict
        }

        // 2) 孤儿恢复：索引丢失但记录文件还在
        let orphanedData = cache.recoverOrphanedRecordData(for: [downloadCategory])
        if let orphans = orphanedData[downloadCategory], !orphans.isEmpty {
            let recovered = orphans.compactMap { try? decoder.decode(AnimeDownloadRecord.self, from: $0) }
            let newRecords = recovered.filter { records[$0.id] == nil }
            if !newRecords.isEmpty {
                for record in newRecords {
                    records[record.id] = record
                }
                rebuildCache()
                print("[AnimeDownloadStore] Recovered \(newRecords.count) orphaned download records from disk")
            }
        }
    }

    // MARK: - Cache 辅助

    private func saveRecordToCache(_ record: AnimeDownloadRecord) {
        cache.save(record, key: "\(downloadCategory)/\(record.id)")
    }

    private func syncIndex() {
        cache.saveIndex(Array(records.keys), key: "index/\(downloadCategory)")
    }

    private func rebuildCache() {
        for record in records.values {
            saveRecordToCache(record)
        }
        syncIndex()
    }

    // MARK: - 查询

    enum LocalCacheMatchKind: Equatable {
        /// 同源同集精确命中
        case exact
        /// 同源换线路或页面地址刷新，按集数命中
        case sameSourceEpisodeNumber
        /// 跨源按同番同集数命中
        case crossSource
    }

    struct LocalCacheMatch: Equatable {
        let record: AnimeDownloadRecord
        let kind: LocalCacheMatchKind
    }

    private static func normalizedAnimeID(_ id: String) -> String {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("bangumi_") {
            return String(trimmed.dropFirst("bangumi_".count))
        }
        return trimmed
    }

    private static func normalizedTitle(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func matchesAnime(_ record: AnimeDownloadRecord, animeId: String, animeTitle: String? = nil) -> Bool {
        if record.animeId == animeId { return true }
        let lhs = Self.normalizedAnimeID(record.animeId)
        let rhs = Self.normalizedAnimeID(animeId)
        if !lhs.isEmpty, lhs == rhs { return true }
        // 两者都是不同的数字 Bangumi 条目 ID 时视为不同番剧/季，不做标题兜底。
        if Int(lhs) != nil, Int(rhs) != nil { return false }
        if let animeTitle {
            let targetTitle = Self.normalizedTitle(animeTitle)
            if !targetTitle.isEmpty, Self.normalizedTitle(record.animeTitle) == targetTitle {
                return true
            }
        }
        return false
    }

    func record(for episodeId: String, sourceId: String) -> AnimeDownloadRecord? {
        if let exact = records[AnimeDownloadRecord.recordID(ruleId: sourceId, episodeId: episodeId)] { return exact }
        let identity = AnimeDownloadTaskDescriptor.identity(sourceID: sourceId, episodeID: episodeId)
        return records.values.first { $0.taskIdentity == identity }
    }

    /// 该集是否有可用缓存（记录存在且文件还在）
    func availableRecord(for episodeId: String, sourceId: String) -> AnimeDownloadRecord? {
        guard let record = record(for: episodeId, sourceId: sourceId), record.fileExists else { return nil }
        return record
    }

    /// 查找某集可用的本地缓存：
    /// 1) 同源精确命中（sourceId + episodeId / taskIdentity）
    /// 2) 同源同集数（换线路或页面地址签名变化时）
    /// 3) 跨源同番同集数（换源后仍可自动复用本地缓存，多份时优先最新下载）
    func bestAvailableRecord(
        animeId: String,
        animeTitle: String? = nil,
        episodeId: String,
        episodeNumber: Int,
        sourceId: String
    ) -> LocalCacheMatch? {
        if let exact = availableRecord(for: episodeId, sourceId: sourceId) {
            return LocalCacheMatch(record: exact, kind: .exact)
        }
        guard episodeNumber > 0 else { return nil }
        if let sameSource = records.values
            .filter({
                $0.sourceId == sourceId &&
                $0.episodeNumber == episodeNumber &&
                matchesAnime($0, animeId: animeId, animeTitle: animeTitle) &&
                $0.fileExists
            })
            .max(by: { $0.downloadedAt < $1.downloadedAt }) {
            return LocalCacheMatch(record: sameSource, kind: .sameSourceEpisodeNumber)
        }
        if let crossSource = records.values
            .filter({
                $0.episodeNumber == episodeNumber &&
                matchesAnime($0, animeId: animeId, animeTitle: animeTitle) &&
                $0.fileExists
            })
            .max(by: { $0.downloadedAt < $1.downloadedAt }) {
            return LocalCacheMatch(record: crossSource, kind: .crossSource)
        }
        return nil
    }

    func isDownloaded(episodeId: String, sourceId: String) -> Bool {
        availableRecord(for: episodeId, sourceId: sourceId) != nil
    }

    /// 某部番的全部下载记录（跨源），按集数升序
    func records(forAnime animeId: String, animeTitle: String? = nil) -> [AnimeDownloadRecord] {
        records.values
            .filter { matchesAnime($0, animeId: animeId, animeTitle: animeTitle) }
            .sorted {
                if $0.episodeNumber != $1.episodeNumber { return $0.episodeNumber < $1.episodeNumber }
                return $0.downloadedAt > $1.downloadedAt
            }
    }

    /// 某部番可用的本地缓存（按集数去重；同集优先指定源，其次最新下载）
    func availableRecords(
        forAnime animeId: String,
        animeTitle: String? = nil,
        preferredSourceId: String? = nil
    ) -> [AnimeDownloadRecord] {
        let valid = records.values.filter {
            matchesAnime($0, animeId: animeId, animeTitle: animeTitle) && $0.fileExists
        }
        let grouped = Dictionary(grouping: valid) { $0.episodeNumber }
        return grouped.keys.sorted().compactMap { epNumber in
            guard let candidates = grouped[epNumber] else { return nil }
            if let preferredSourceId,
               let preferred = candidates.filter({ $0.sourceId == preferredSourceId }).max(by: { $0.downloadedAt < $1.downloadedAt }) {
                return preferred
            }
            return candidates.max { $0.downloadedAt < $1.downloadedAt }
        }
    }

    /// 某部番有多少集已缓存
    func downloadedEpisodeCount(forAnime animeId: String) -> Int {
        records.values.filter { $0.animeId == animeId }.count
    }

    /// 全部记录（下载 tab 展示用），按下载时间倒序
    var allRecordsSortedByDate: [AnimeDownloadRecord] {
        records.values.sorted { $0.downloadedAt > $1.downloadedAt }
    }

    /// 下载 tab：按番剧聚合（每部番一组，组内取最新一条记录做封面/标题）
    var animeGroups: [AnimeDownloadGroupItem] {
        let byAnime = Dictionary(grouping: records.values) { $0.animeId }
        return byAnime.values
            .map { group -> AnimeDownloadGroupItem in
                let latest = group.max { $0.downloadedAt < $1.downloadedAt }!
                return AnimeDownloadGroupItem(
                    animeId: latest.animeId,
                    searchResult: AnimeSearchResult(
                        id: latest.animeId,
                        title: latest.animeTitle,
                        coverURL: latest.coverURL,
                        detailURL: "",
                        sourceId: "local",
                        sourceName: "Local",
                        latestEpisode: nil,
                        rating: nil
                    ),
                    downloadedCount: group.count,
                    recordIDs: Set(group.map(\.id))
                )
            }
            .sorted { $0.searchResult.title.localizedCompare($1.searchResult.title) == .orderedAscending }
    }

    // MARK: - 写入 / 删除

    func upsert(_ record: AnimeDownloadRecord) {
        records[record.id] = record
        saveRecordToCache(record)
        syncIndex()
    }

    func removeRecord(id: String, deleteFile: Bool) {
        guard let record = records.removeValue(forKey: id) else { return }
        cache.delete(key: "\(downloadCategory)/\(record.id)")
        syncIndex()
        if deleteFile {
            deletePhysicalFile(record)
        }
    }

    /// 删除某部番的全部缓存
    func removeRecords(forAnime animeId: String, deleteFiles: Bool) {
        let ids = records.values.filter { $0.animeId == animeId }.map(\.id)
        for id in ids {
            removeRecord(id: id, deleteFile: deleteFiles)
        }
    }

    private func deletePhysicalFile(_ record: AnimeDownloadRecord) {
        let fm = FileManager.default
        let file = record.localFileURL.standardizedFileURL
        // 同时接受旧记录文件名与新任务文件名；只删除 Anime 目录中的哈希产物。
        let legacyName = AnimeDownloadTaskDescriptor.digest(record.id) + ".mp4"
        let taskID = AnimeDownloadTaskDescriptor.identity(sourceID: record.sourceId, episodeID: record.episodeId)
        let currentName = AnimeDownloadTaskDescriptor.digest(record.taskIdentity ?? taskID) + ".mp4"
        guard [legacyName, currentName].contains(file.lastPathComponent),
              file.deletingLastPathComponent().lastPathComponent == "Anime",
              file.resolvingSymlinksInPath() == file,
              fm.fileExists(atPath: file.path), fm.isDeletableFile(atPath: file.path) else { return }
        try? fm.removeItem(at: file)
    }
}
