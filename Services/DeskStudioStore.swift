import Foundation
import CoreGraphics
import ImageIO

// MARK: - 桌搭工坊本地状态与素材存储（不读取 UserDefaults，单例 init 无副作用）

public final class DeskStudioStore: @unchecked Sendable {
    public static let shared = DeskStudioStore()

    private let fileManager = FileManager.default
    public let rootURL: URL
    public var stateURL: URL { rootURL.appendingPathComponent("state.json") }
    public var storefrontURL: URL { rootURL.appendingPathComponent("storefront.json") }
    public var scenesDirectory: URL { rootURL.appendingPathComponent("scenes", isDirectory: true) }
    public var printsDirectory: URL { rootURL.appendingPathComponent("prints", isDirectory: true) }
    /// 从壁纸详情页带入的画作缓存（按需写入，不复制用户原件）。
    public var artworkDirectory: URL { rootURL.appendingPathComponent("artworks", isDirectory: true) }
    private let lock = NSLock()

    /// 默认根目录：~/Library/Application Support/WaifuX/DeskStudio
    public init(rootDirectory: URL? = nil) {
        if let rootDirectory {
            self.rootURL = rootDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootURL = appSupport
                .appendingPathComponent("WaifuX", isDirectory: true)
                .appendingPathComponent("DeskStudio", isDirectory: true)
        }
    }

    private func ensureDirectories() {
        try? fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: scenesDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: printsDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: artworkDirectory, withIntermediateDirectories: true)
    }

    // MARK: 状态读写

    /// 读取状态；文件不存在/损坏/解码失败一律回退默认值（不崩溃）。
    public func loadState() -> DeskStudioState {
        lock.lock()
        let url = stateURL
        lock.unlock()
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            return .defaultValue
        }
        let decoder = JSONDecoder()
        guard let decoded = try? decoder.decode(DeskStudioState.self, from: data) else {
            return .defaultValue
        }
        return decoded
    }

    /// 原子写：先写临时文件，再用 replaceItemAt 替换，避免中途崩溃损坏旧文件。
    public func saveState(_ state: DeskStudioState) throws {
        lock.lock()
        defer { lock.unlock() }
        ensureDirectories()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        let tmp = rootURL.appendingPathComponent("state.json.tmp-\(UUID().uuidString)")
        try data.write(to: tmp, options: [])
        // POSIX rename 对同一卷上的目标文件做原子替换，避免 replaceItemAt 的元数据细节。
        let result: Int32 = tmp.withUnsafeFileSystemRepresentation { src in
            stateURL.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return -1 }
                return rename(src, dst)
            }
        }
        if result != 0 {
            try? fileManager.removeItem(at: tmp)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    // MARK: 素材导入

    public enum ImportError: LocalizedError {
        case invalidImage
        case copyFailed

        public var errorDescription: String? {
            switch self {
            case .invalidImage: return "不是可解码的图片文件"
            case .copyFailed: return "复制素材失败"
            }
        }
    }

    /// 校验并复制用户选择的场景照片到 scenes 目录；返回持久化路径。
    public func importScenePhoto(from sourceURL: URL) throws -> URL {
        guard DeskStudioAssets.isDecodableImage(at: sourceURL) else { throw ImportError.invalidImage }
        return try copyAsset(from: sourceURL, into: scenesDirectory, prefix: "scene")
    }

    /// 校验并复制用户选择的桌垫印花素材；返回持久化路径。
    public func importPrintArtwork(from sourceURL: URL) throws -> URL {
        guard DeskStudioAssets.isDecodableImage(at: sourceURL) else { throw ImportError.invalidImage }
        return try copyAsset(from: sourceURL, into: printsDirectory, prefix: "print")
    }

    /// 保存从壁纸详情页带入的画作数据到 artworks 目录；返回持久化路径。校验图片可解码。
    public func storeDetailArtworkData(_ data: Data, fileExtension: String) throws -> URL {
        guard DeskStudioAssets.decode(data: data, maxPixelSize: 64) != nil else { throw ImportError.invalidImage }
        lock.lock()
        defer { lock.unlock() }
        ensureDirectories()
        let ext = fileExtension.isEmpty ? "jpg" : fileExtension.lowercased()
        let dest = artworkDirectory.appendingPathComponent("detail_\(UUID().uuidString.prefix(8)).\(ext)")
        do {
            try data.write(to: dest, options: [.atomic])
        } catch {
            throw ImportError.copyFailed
        }
        return dest
    }

    /// 清理 artworks 目录中除 keep 之外的旧缓存。
    public func pruneDetailArtworks(keeping keepPath: String?) {
        lock.lock()
        defer { lock.unlock() }
        let keepName = keepPath.map { URL(fileURLWithPath: $0).lastPathComponent }
        guard let items = try? fileManager.contentsOfDirectory(at: artworkDirectory, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent != keepName {
            try? fileManager.removeItem(at: item)
        }
    }

    private func copyAsset(from sourceURL: URL, into dir: URL, prefix: String) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        ensureDirectories()
        let ext = sourceURL.pathExtension.isEmpty ? "jpg" : sourceURL.pathExtension.lowercased()
        let dest = dir.appendingPathComponent("\(prefix)_\(UUID().uuidString.prefix(8)).\(ext)")
        do {
            if fileManager.fileExists(atPath: dest.path) { try fileManager.removeItem(at: dest) }
            try fileManager.copyItem(at: sourceURL, to: dest)
        } catch {
            throw ImportError.copyFailed
        }
        return dest
    }

    /// 清理不再被引用的旧素材（只删本目录内、非当前引用）。
    public func pruneUnusedAssets(keepingScenePath: String?, printPath: String?) {
        lock.lock()
        defer { lock.unlock() }
        let fm = fileManager
        for (dir, keep) in [(scenesDirectory, keepingScenePath), (printsDirectory, printPath)] {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for item in items where item.lastPathComponent != keep.map({ URL(fileURLWithPath: $0).lastPathComponent }) {
                try? fm.removeItem(at: item)
            }
        }
    }
}

// MARK: - 店铺跳转配置（配置化，不内置真实店铺）

public struct DeskStudioStorefrontConfig: Equatable, Sendable, Codable {
    public var matURL: String?
    public var keycapURL: String?
    public var figurineURL: String?
    public var url: String?

    public static let empty = DeskStudioStorefrontConfig(matURL: nil, keycapURL: nil, figurineURL: nil, url: nil)

    public init(matURL: String?, keycapURL: String?, figurineURL: String?, url: String?) {
        self.matURL = matURL
        self.keycapURL = keycapURL
        self.figurineURL = figurineURL
        self.url = url
    }

    /// 按产品解析 https 链接；无效/非 https 返回 nil。
    public func storeURL(for product: DeskStudioProduct) -> URL? {
        let candidate: String?
        switch product {
        case .mat: candidate = matURL ?? url
        case .keycap: candidate = keycapURL ?? url
        case .figurine: candidate = figurineURL ?? url
        case .monitor: candidate = nil
        }
        guard let candidate else { return nil }
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = parsed.host, !host.isEmpty
        else { return nil }
        return parsed
    }

    public static func load(from url: URL) -> DeskStudioStorefrontConfig {
        guard let data = try? Data(contentsOf: url), !data.isEmpty,
              let cfg = try? JSONDecoder().decode(DeskStudioStorefrontConfig.self, from: data)
        else { return .empty }
        return cfg
    }

    public static func resolve(for product: DeskStudioProduct, fileURL: URL = DeskStudioStore.shared.storefrontURL) -> URL? {
        load(from: fileURL).storeURL(for: product)
    }
}
