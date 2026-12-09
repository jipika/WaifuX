import Foundation

// MARK: - VSThemes 镜像包解包（纯逻辑，可离线单测）

/// 把 VSThemes 镜像 zip 解成 Workshop 本地库布局（`workshop_{id}/`）。
///
/// 站点 zip 与 Steam 包差异（调研 v2 §8.3 实测）：
/// - `project.json` 不含 `workshopid` 字段 → 回写；
/// - 夹带宣传件（`EN.pdf` / `RU.pdf` / `source.url`）→ 白名单过滤丢弃。
enum VSThemesPackageExtractor {
    enum ExtractError: Error, LocalizedError {
        case unzipFailed(Int32)
        case missingProjectJSON
        case invalidWorkshopID
        case unsafeArchiveEntry(String)

        var errorDescription: String? {
            switch self {
            case .unzipFailed(let code): return "VSThemes 包解压失败（unzip exit \(code)）"
            case .missingProjectJSON: return "VSThemes 包缺少 project.json，无法识别壁纸类型"
            case .invalidWorkshopID: return "VSThemes 包 workshop id 无效"
            case .unsafeArchiveEntry(let name): return "VSThemes 包含不安全路径：\(name)"
            }
        }
    }

    /// 保留的媒体/工程扩展名（白名单）。
    static let allowedExtensions: Set<String> = [
        "json", "pkg", "dxs", "mp4", "mov", "webm", "avi", "mkv",
        "jpg", "jpeg", "png", "webp", "gif", "bmp",
        "html", "htm", "js", "css", "woff", "woff2", "ttf", "otf",
        "mp3", "wav", "ogg", "m4a", "txt",
    ]

    /// 明确丢弃的夹带宣传件。
    static let droppedNames: Set<String> = ["en.pdf", "ru.pdf", "source.url"]

    /// 判断相对路径是否保留（白名单 + 防穿越）。
    static func shouldKeep(relativePath: String) -> Bool {
        let normalized = relativePath.replacingOccurrences(of: "\\", with: "/")
        guard !normalized.isEmpty,
              !normalized.hasPrefix("/"),
              !normalized.split(separator: "/").contains("..") else { return false }
        let name = (normalized as NSString).lastPathComponent.lowercased()
        if droppedNames.contains(name) { return false }
        if name == "project.json" { return true }
        let ext = (name as NSString).pathExtension
        return allowedExtensions.contains(ext)
    }

    /// 校验解包目录标识：接受纯数字 Steam Workshop ID，或站内原创/无 ID 条目的合成标识 `vsthemes_<newsID>`。
    static func isValidPackageID(_ workshopID: String) -> Bool {
        guard !workshopID.isEmpty else { return false }
        if workshopID.allSatisfy(\.isNumber) {
            return true
        }
        if workshopID.hasPrefix("vsthemes_") {
            let suffix = workshopID.dropFirst("vsthemes_".count)
            return !suffix.isEmpty && suffix.allSatisfy(\.isNumber)
        }
        return false
    }

    /// 解包 zip 到 `destination/workshop_{workshopID}`，回写 workshopid，返回内容目录。
    @discardableResult
    static func extract(zipURL: URL, workshopID: String, destinationRoot: URL) throws -> URL {
        guard isValidPackageID(workshopID) else {
            throw ExtractError.invalidWorkshopID
        }
        let fm = FileManager.default
        let staging = fm.temporaryDirectory
            .appendingPathComponent("vsthemes_extract_\(workshopID)_\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-o", "-q", zipURL.path, "-d", staging.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ExtractError.unzipFailed(process.terminationStatus)
        }

        // 站点 zip 可能套一层目录：定位 project.json 所在根。
        let contentRoot = try locateProjectRoot(in: staging)
        let projectJSON = contentRoot.appendingPathComponent("project.json")
        guard fm.fileExists(atPath: projectJSON.path) else { throw ExtractError.missingProjectJSON }

        // 回写 workshopid（镜像包缺该字段）。
        try backfillWorkshopID(workshopID, projectJSON: projectJSON)

        let target = destinationRoot.appendingPathComponent("workshop_\(workshopID)", isDirectory: true)
        if fm.fileExists(atPath: target.path) {
            try fm.removeItem(at: target)
        }
        try fm.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
        try fm.copyItem(at: contentRoot, to: target)

        // 白名单清理：丢弃宣传件与不在白名单的文件。
        try pruneWhitelist(in: target)
        return target
    }

    /// 回写 `workshopid` 字段（保留其余键；若包内已有真实纯数字 workshopid，不被合成 `vsthemes_*` 覆盖）。
    static func backfillWorkshopID(_ workshopID: String, projectJSON: URL) throws {
        let data = try Data(contentsOf: projectJSON)
        guard var json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ExtractError.missingProjectJSON
        }
        let existing = (json["workshopid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !workshopID.allSatisfy(\.isNumber), !existing.isEmpty, existing.allSatisfy(\.isNumber) {
            return
        }
        if existing != workshopID {
            json["workshopid"] = workshopID
            let out = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            try out.write(to: projectJSON, options: .atomic)
        }
    }

    /// 递归删除不在白名单的文件（空目录一并清理）。
    static func pruneWhitelist(in root: URL) throws {
        let fm = FileManager.default
        // enumerator 返回解析 symlink 后的路径（/tmp → /private/tmp），root 必须同形态。
        let rootPath = root.resolvingSymlinksInPath().path
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        var dirs: [URL] = []
        for case let url as URL in enumerator {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                dirs.append(url)
                continue
            }
            let rel = url.resolvingSymlinksInPath().path
                .replacingOccurrences(of: rootPath + "/", with: "")
            if !shouldKeep(relativePath: rel) {
                try? fm.removeItem(at: url)
            }
        }
        for dir in dirs.reversed() {
            if ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).isEmpty {
                try? fm.removeItem(at: dir)
            }
        }
    }

    private static func locateProjectRoot(in staging: URL) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: staging.appendingPathComponent("project.json").path) {
            return staging
        }
        guard let entries = try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey]) else {
            throw ExtractError.missingProjectJSON
        }
        for entry in entries {
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir, fm.fileExists(atPath: entry.appendingPathComponent("project.json").path) {
                return entry
            }
        }
        throw ExtractError.missingProjectJSON
    }
}