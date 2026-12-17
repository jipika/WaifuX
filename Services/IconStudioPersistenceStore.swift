import AppKit
import Foundation

// MARK: - 自定义图标持久化、收藏、历史与更新丢失检测

final class IconStudioPersistenceStore: @unchecked Sendable {
    static let shared = IconStudioPersistenceStore()

    private static let maxHistoryCountPerApp = 30
    private static let maxTotalHistoryCount = 300

    private let rootURL: URL
    private let appliedIconsDir: URL
    private let favoritesDir: URL
    private let historyDir: URL
    private let appliedManifestURL: URL
    private let favoritesManifestURL: URL
    private let historyManifestURL: URL
    private let foldersManifestURL: URL

    private let lock = NSLock()
    private var appliedRecords: [String: CachedCustomIconRecord] = [:]
    private var favorites: [FavoriteIconRecord] = []
    private var history: [IconHistoryRecord] = []
    private var trackedFolders: [String] = []

    init(rootDirectory: URL? = nil) {
        let base = rootDirectory ?? {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            return appSupport
                .appendingPathComponent("WaifuX", isDirectory: true)
                .appendingPathComponent("IconStudio", isDirectory: true)
        }()

        self.rootURL = base
        self.appliedIconsDir = base.appendingPathComponent("AppliedIcons", isDirectory: true)
        self.favoritesDir = base.appendingPathComponent("Favorites", isDirectory: true)
        self.historyDir = base.appendingPathComponent("History", isDirectory: true)
        self.appliedManifestURL = base.appendingPathComponent("applied_manifest.json")
        self.favoritesManifestURL = base.appendingPathComponent("favorites.json")
        self.historyManifestURL = base.appendingPathComponent("history.json")
        self.foldersManifestURL = base.appendingPathComponent("tracked_folders.json")

        ensureDirectories()
        loadAll()
    }

    private func ensureDirectories() {
        let fm = FileManager.default
        for dir in [rootURL, appliedIconsDir, favoritesDir, historyDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    private func loadAll() {
        let decoder = JSONDecoder()
        if let data = try? Data(contentsOf: appliedManifestURL),
           let decoded = try? decoder.decode([String: CachedCustomIconRecord].self, from: data) {
            appliedRecords = decoded
        }
        if let data = try? Data(contentsOf: favoritesManifestURL),
           let decoded = try? decoder.decode([FavoriteIconRecord].self, from: data) {
            favorites = decoded
        }
        if let data = try? Data(contentsOf: historyManifestURL),
           let decoded = try? decoder.decode([IconHistoryRecord].self, from: data) {
            history = decoded
        }
        if let data = try? Data(contentsOf: foldersManifestURL),
           let decoded = try? decoder.decode([String].self, from: data) {
            trackedFolders = decoded
        }
    }

    // MARK: - 已应用图标备份记录（用于更新后一键恢复）

    func allAppliedRecords() -> [CachedCustomIconRecord] {
        lock.lock()
        defer { lock.unlock() }
        return appliedRecords.values.sorted { $0.appliedAt > $1.appliedAt }
    }

    func appliedRecord(for appPath: String) -> CachedCustomIconRecord? {
        lock.lock()
        defer { lock.unlock() }
        return appliedRecords[appPath]
    }

    func appliedIconURL(for record: CachedCustomIconRecord) -> URL {
        appliedIconsDir.appendingPathComponent(record.iconFileName)
    }

    @discardableResult
    func saveAppliedIcon(
        _ image: NSImage,
        for app: LocalAppTarget,
        sourceLabel: String,
        credit: String?,
        assetKey: String? = nil
    ) throws -> CachedCustomIconRecord {
        let fileName = "\(UUID().uuidString).png"
        let fileURL = appliedIconsDir.appendingPathComponent(fileName)
        try IconStudioImageEncoder.writePNG(image, maxDimension: 1024, to: fileURL)

        let record = CachedCustomIconRecord(
            appPath: app.id,
            appName: app.name,
            bundleIdentifier: app.bundleIdentifier,
            appVersion: IconStudioAppDiscoveryService.currentBundleVersion(for: app.id) ?? app.bundleVersion,
            infoPlistModifiedAt: IconStudioAppDiscoveryService.infoPlistModificationDate(for: app.id),
            iconFileName: fileName,
            sourceLabel: sourceLabel,
            credit: credit,
            appliedAt: Date(),
            assetKey: assetKey
        )

        lock.lock()
        let oldFileName = appliedRecords[app.id]?.iconFileName
        appliedRecords[app.id] = record
        persistAppliedLocked()
        lock.unlock()

        if let oldFileName, oldFileName != fileName {
            try? FileManager.default.removeItem(at: appliedIconsDir.appendingPathComponent(oldFileName))
        }

        try? appendHistory(image: image, for: app, sourceLabel: sourceLabel, credit: credit)
        return record
    }

    func removeAppliedRecord(for appPath: String) {
        lock.lock()
        let removed = appliedRecords.removeValue(forKey: appPath)
        persistAppliedLocked()
        lock.unlock()

        if let removed {
            try? FileManager.default.removeItem(at: appliedIconsDir.appendingPathComponent(removed.iconFileName))
        }
    }

    func clearAppliedCache() {
        lock.lock()
        let oldFiles = appliedRecords.values.map(\.iconFileName)
        appliedRecords.removeAll()
        persistAppliedLocked()
        lock.unlock()

        for file in oldFiles {
            try? FileManager.default.removeItem(at: appliedIconsDir.appendingPathComponent(file))
        }
    }

    /// 检测因为 App 更新导致自定义图标标志位丢失的条目。
    func detectOutdatedCustomIcons() -> [CachedCustomIconRecord] {
        let records = allAppliedRecords()
        let fm = FileManager.default
        return records.filter { record in
            guard fm.fileExists(atPath: record.appPath),
                  fm.fileExists(atPath: appliedIconURL(for: record).path) else {
                return false
            }
            return !IconStudioAppDiscoveryService.hasCustomIcon(at: record.appPath)
        }
    }

    // MARK: - 收藏

    func allFavorites() -> [FavoriteIconRecord] {
        lock.lock()
        defer { lock.unlock() }
        return favorites
    }

    func isFavorite(candidate: MacOSIconCandidate) -> Bool {
        let id = "remote:\(candidate.lowResPngURL.absoluteString)"
        lock.lock()
        defer { lock.unlock() }
        return favorites.contains { $0.id == id }
    }

    @discardableResult
    func toggleFavorite(candidate: MacOSIconCandidate) -> Bool {
        let record = FavoriteIconRecord(candidate: candidate)
        lock.lock()
        defer { lock.unlock() }
        if let idx = favorites.firstIndex(where: { $0.id == record.id }) {
            favorites.remove(at: idx)
            persistFavoritesLocked()
            return false
        }
        favorites.insert(record, at: 0)
        persistFavoritesLocked()
        return true
    }

    func saveLocalFavorite(_ image: NSImage, appName: String) throws -> FavoriteIconRecord {
        let fileName = "\(UUID().uuidString).png"
        let url = favoritesDir.appendingPathComponent(fileName)
        try IconStudioImageEncoder.writePNG(image, maxDimension: 1024, to: url)
        let record = FavoriteIconRecord(
            id: "local:\(fileName)",
            appName: appName,
            localFileName: fileName,
            credit: nil
        )
        lock.lock()
        favorites.insert(record, at: 0)
        persistFavoritesLocked()
        lock.unlock()
        return record
    }

    func removeFavorite(id: String) {
        lock.lock()
        let removed = favorites.first { $0.id == id }
        favorites.removeAll { $0.id == id }
        persistFavoritesLocked()
        lock.unlock()

        if let localFile = removed?.localFileName {
            try? FileManager.default.removeItem(at: favoritesDir.appendingPathComponent(localFile))
        }
    }

    func favoriteLocalFileURL(for record: FavoriteIconRecord) -> URL? {
        guard let name = record.localFileName else { return nil }
        return favoritesDir.appendingPathComponent(name)
    }

    // MARK: - 历史记录

    func allHistory() -> [IconHistoryRecord] {
        lock.lock()
        defer { lock.unlock() }
        return history
    }

    func history(for appPath: String) -> [IconHistoryRecord] {
        lock.lock()
        defer { lock.unlock() }
        return history.filter { $0.appPath == appPath }
    }

    func historyImageURL(for record: IconHistoryRecord) -> URL {
        historyDir.appendingPathComponent(record.iconFileName)
    }

    func appendHistory(
        image: NSImage,
        for app: LocalAppTarget,
        sourceLabel: String,
        credit: String?
    ) throws {
        let fileName = "\(UUID().uuidString).png"
        let url = historyDir.appendingPathComponent(fileName)
        try IconStudioImageEncoder.writePNG(image, maxDimension: 512, to: url)

        let entry = IconHistoryRecord(
            id: UUID(),
            appPath: app.id,
            appName: app.name,
            iconFileName: fileName,
            sourceLabel: sourceLabel,
            credit: credit,
            appliedAt: Date()
        )

        lock.lock()
        history.insert(entry, at: 0)
        var evicted: [IconHistoryRecord] = []
        var seenForApp = 0
        var kept: [IconHistoryRecord] = []
        kept.reserveCapacity(history.count)
        for item in history {
            if item.appPath == app.id {
                seenForApp += 1
                if seenForApp > Self.maxHistoryCountPerApp {
                    evicted.append(item)
                    continue
                }
            }
            kept.append(item)
        }
        if kept.count > Self.maxTotalHistoryCount {
            evicted.append(contentsOf: kept.dropFirst(Self.maxTotalHistoryCount))
            kept = Array(kept.prefix(Self.maxTotalHistoryCount))
        }
        history = kept
        persistHistoryLocked()
        lock.unlock()

        for old in evicted {
            try? FileManager.default.removeItem(at: historyDir.appendingPathComponent(old.iconFileName))
        }
    }

    func clearHistory() {
        lock.lock()
        let old = history
        history.removeAll()
        persistHistoryLocked()
        lock.unlock()

        for item in old {
            try? FileManager.default.removeItem(at: historyDir.appendingPathComponent(item.iconFileName))
        }
    }

    func clearHistory(for appPath: String) {
        lock.lock()
        let removed = history.filter { $0.appPath == appPath }
        history.removeAll { $0.appPath == appPath }
        persistHistoryLocked()
        lock.unlock()

        for item in removed {
            try? FileManager.default.removeItem(at: historyDir.appendingPathComponent(item.iconFileName))
        }
    }

    // MARK: - 自定义文件夹跟踪

    func allTrackedFolders() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return trackedFolders
    }

    func addTrackedFolder(_ path: String) {
        let clean = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
        lock.lock()
        if !trackedFolders.contains(clean) {
            trackedFolders.append(clean)
            persistFoldersLocked()
        }
        lock.unlock()
    }

    func removeTrackedFolder(_ path: String) {
        lock.lock()
        trackedFolders.removeAll { $0 == path }
        persistFoldersLocked()
        lock.unlock()
    }

    // MARK: - 导出本机图标包

    struct ExportedIconPackManifest: Codable {
        struct Entry: Codable {
            let appName: String
            let appPath: String
            let bundleIdentifier: String?
            let fileName: String
            let credit: String?
        }
        let exportedAt: Date
        let entries: [Entry]
    }

    @discardableResult
    func exportIconPack(to destinationFolder: URL, extraIcons: [(app: LocalAppTarget, image: NSImage, credit: String?)] = []) throws -> Int {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationFolder, withIntermediateDirectories: true)

        var manifestEntries: [ExportedIconPackManifest.Entry] = []
        var usedNames = Set<String>()

        func safeFileName(base: String) -> String {
            let clean = base.replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var candidate = clean.isEmpty ? "AppIcon" : clean
            var suffix = 2
            while !usedNames.insert(candidate.lowercased()).inserted {
                candidate = "\(clean)-\(suffix)"
                suffix += 1
            }
            return "\(candidate).png"
        }

        if !extraIcons.isEmpty {
            for item in extraIcons {
                let name = safeFileName(base: item.app.name)
                let dst = destinationFolder.appendingPathComponent(name)
                try IconStudioImageEncoder.writePNG(item.image, maxDimension: 1024, to: dst)
                manifestEntries.append(.init(
                    appName: item.app.name,
                    appPath: item.app.id,
                    bundleIdentifier: item.app.bundleIdentifier,
                    fileName: name,
                    credit: item.credit
                ))
            }
        } else {
            for record in allAppliedRecords() {
                let src = appliedIconURL(for: record)
                guard fm.fileExists(atPath: src.path) else { continue }
                let name = safeFileName(base: record.appName)
                let dst = destinationFolder.appendingPathComponent(name)
                if fm.fileExists(atPath: dst.path) {
                    try? fm.removeItem(at: dst)
                }
                try fm.copyItem(at: src, to: dst)
                manifestEntries.append(.init(
                    appName: record.appName,
                    appPath: record.appPath,
                    bundleIdentifier: record.bundleIdentifier,
                    fileName: name,
                    credit: record.credit
                ))
            }
        }

        let manifest = ExportedIconPackManifest(exportedAt: Date(), entries: manifestEntries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        try data.write(to: destinationFolder.appendingPathComponent("waifux-icon-pack.json"), options: .atomic)
        return manifestEntries.count
    }

    // MARK: - 落盘助手

    private func persistAppliedLocked() {
        guard let data = try? JSONEncoder().encode(appliedRecords) else { return }
        try? data.write(to: appliedManifestURL, options: .atomic)
    }

    private func persistFavoritesLocked() {
        guard let data = try? JSONEncoder().encode(favorites) else { return }
        try? data.write(to: favoritesManifestURL, options: .atomic)
    }

    private func persistHistoryLocked() {
        guard let data = try? JSONEncoder().encode(history) else { return }
        try? data.write(to: historyManifestURL, options: .atomic)
    }

    private func persistFoldersLocked() {
        guard let data = try? JSONEncoder().encode(trackedFolders) else { return }
        try? data.write(to: foldersManifestURL, options: .atomic)
    }
}
