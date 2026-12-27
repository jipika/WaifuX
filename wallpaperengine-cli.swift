import CoreFoundation
import Darwin
import Foundation
import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import IOKit
import CryptoKit
import ScreenCaptureKit
import WebKit
import QuartzCore
import ApplicationServices
import os

// MARK: - NSScreen Extension
extension NSScreen {
    /// 返回稳定的屏幕标识符，用于跨模块的屏幕级状态字典 key。
    var wallpaperScreenIdentifier: String {
        if let screenNumber = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return screenNumber.stringValue
        }
        return localizedName + ":\(frame.origin.x):\(frame.origin.y)"
    }

    /// 与主 App `WallpaperScreenIdentity.orderedScreens` 保持一致：
    /// 主屏优先、从左到右、从上到下。CLI 索引必须与 App 侧一致，
    /// 否则 sleep/wake 后 `NSScreen.screens` 打乱会导致 Web 壁纸落到错误显示器。
    static var screensOrderedForDisplay: [NSScreen] {
        let screens = NSScreen.screens
        let mainID = NSScreen.main?.wallpaperScreenIdentifier
        return screens.sorted { lhs, rhs in
            let lhsIsMain = lhs.wallpaperScreenIdentifier == mainID
            let rhsIsMain = rhs.wallpaperScreenIdentifier == mainID
            if lhsIsMain != rhsIsMain {
                return lhsIsMain
            }
            let lx = lhs.frame.origin.x
            let rx = rhs.frame.origin.x
            if abs(lx - rx) > 0.5 {
                return lx < rx
            }
            let ly = lhs.frame.origin.y
            let ry = rhs.frame.origin.y
            if abs(ly - ry) > 0.5 {
                return lhs.frame.maxY > rhs.frame.maxY
            }
            return lhs.wallpaperScreenIdentifier < rhs.wallpaperScreenIdentifier
        }
    }
}

// MARK: - Constants
private let SOCKET_PATH = "/tmp/wallpaperengine-cli.sock"
private let PID_PATH = "/tmp/wallpaperengine-cli.pid"
private let DEBUG_LOG_PATH = "/tmp/wallpaperengine-cli-debug.log"
/// Scene/Web 截图写入；Host 会将 Web capture 转码为 canonical poster 后再同步静态目标。
private let PRIMARY_CAPTURE_PATH = "/tmp/wallpaperengine-cli-capture.png"

/// Per-screen capture paths（多屏并行壁纸避免共享文件竞争）
private func primaryCapturePath(for screen: Int) -> String {
    return "/tmp/wallpaperengine-cli-capture-s\(screen).png"
}

private func isDynamicLockScreenEnabledForCurrentLaunch() -> Bool {
    let rawValue = ProcessInfo.processInfo.environment["WAIFUX_DYNAMIC_LOCK_SCREEN_ENABLED"]?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
    return rawValue == "1" || rawValue == "true" || rawValue == "yes"
}

/// 与 App「系统壁纸同步」开关对齐。
/// 优先读热更新控制文件（App 改开关后立刻生效），再回退到启动环境变量；都没有则默认开启。
private let systemWallpaperSyncControlPath = "/tmp/waifux-system-wallpaper-sync.json"

private func isSystemWallpaperSyncEnabledForCurrentLaunch() -> Bool {
    if let data = try? Data(contentsOf: URL(fileURLWithPath: systemWallpaperSyncControlPath)),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        if let enabled = obj["enabled"] as? Bool {
            return enabled
        }
        if let n = obj["enabled"] as? NSNumber {
            return n.boolValue
        }
        if let s = obj["enabled"] as? String {
            let v = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return v == "1" || v == "true" || v == "yes"
        }
    }
    let rawValue = ProcessInfo.processInfo.environment["WAIFUX_SYSTEM_WALLPAPER_SYNC_ENABLED"]?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
    if rawValue == nil || rawValue?.isEmpty == true { return true }
    return rawValue == "1" || rawValue == "true" || rawValue == "yes"
}

/// CLI 调试日志：追加到 `/tmp/wallpaperengine-cli-debug.log`。
///
/// daemon 会长期运行，这里保留 1MB 上限并在超限时截尾，避免日志无限增长。
/// 单进程写（daemon 独占），用 O_APPEND 原子追加 + 计数触发 fstat，避免热路径反复 syscall。
private let DEBUG_LOG_MAX_BYTES: Int64 = 1_000_000
private let DEBUG_LOG_KEEP_BYTES: Int64 = 256 * 1024
private let dlogWriteCounter = OSAllocatedUnfairLock(initialState: UInt64(0))

private func dlog(_ msg: String) {
    let line = "[\(Date())] \(msg)\n"
    guard let data = line.data(using: .utf8) else { return }

    let fd = open(DEBUG_LOG_PATH, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    guard fd >= 0 else { return }
    defer { close(fd) }

    let count = dlogWriteCounter.withLock { value -> UInt64 in
        value &+= 1
        return value
    }
    if count % 64 == 0 {
        trimDebugLogIfNeeded(fd: fd)
    }
    data.withUnsafeBytes { raw in
        _ = write(fd, raw.baseAddress, data.count)
    }
}

private func trimDebugLogIfNeeded(fd: Int32) {
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_size > DEBUG_LOG_MAX_BYTES else { return }
    guard flock(fd, LOCK_EX) == 0 else { return }
    defer { flock(fd, LOCK_UN) }
    guard fstat(fd, &info) == 0, info.st_size > DEBUG_LOG_MAX_BYTES else { return }

    let readStart = Int64(info.st_size) - DEBUG_LOG_KEEP_BYTES
    let readFD = open(DEBUG_LOG_PATH, O_RDONLY)
    guard readFD >= 0 else { return }
    defer { close(readFD) }
    guard lseek(readFD, readStart, SEEK_SET) >= 0 else { return }

    var tail = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while tail.count < Int(DEBUG_LOG_KEEP_BYTES) {
        let n = read(readFD, &buffer, buffer.count)
        guard n > 0 else { break }
        tail.append(contentsOf: buffer[0..<n])
    }

    // 回退到换行之后，避免截出半个 UTF-8 字符。
    guard var start = tail.firstIndex(of: 0x0A) else { return }
    start = tail.index(after: start)
    guard start < tail.endIndex else { return }

    let header = "\n--- LOG TRUNCATED \(ISO8601DateFormatter().string(from: Date())) ---\n"
    var output = Data(header.utf8)
    output.append(contentsOf: tail[start...])

    guard ftruncate(fd, 0) == 0 else { return }
    output.withUnsafeBytes { raw in
        _ = write(fd, raw.baseAddress, output.count)
    }
}

/// Scene 首帧缩略图比较（与 Web 侧逻辑一致）
private func waifuXMeanAbsDiffGrayscale(_ a: [UInt8], _ b: [UInt8]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 1 }
    var sum: Int = 0
    for i in 0..<a.count {
        sum += abs(Int(a[i]) - Int(b[i]))
    }
    return Double(sum) / Double(a.count * 255)
}

private func waifuXGrayscaleThumb(from cgImage: CGImage, dimension: Int) -> [UInt8]? {
    guard dimension > 0 else { return nil }
    let cw = dimension
    let ch = dimension
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    guard let ctx = CGContext(
        data: nil,
        width: cw,
        height: ch,
        bitsPerComponent: 8,
        bytesPerRow: cw * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo.rawValue
    ) else { return nil }
    ctx.interpolationQuality = .low
    ctx.translateBy(x: 0, y: CGFloat(ch))
    ctx.scaleBy(x: 1, y: -1)
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(cw), height: CGFloat(ch)))
    guard let data = ctx.data else { return nil }
    let ptr = data.bindMemory(to: UInt8.self, capacity: cw * ch * 4)
    var out = [UInt8](repeating: 0, count: cw * ch)
    for y in 0..<ch {
        for x in 0..<cw {
            let i = (y * cw + x) * 4
            let r = Float(ptr[i])
            let g = Float(ptr[i + 1])
            let b = Float(ptr[i + 2])
            let gry = UInt8(min(255, max(0, 0.299 * r + 0.587 * g + 0.114 * b)))
            out[y * cw + x] = gry
        }
    }
    return out
}

// MARK: - IPC
private enum IPCCommand: String, Codable {
    case set, pause, resume, stop, capture, applyProperties, crop, audioControl, audioData
    /// Host → daemon：海报抽帧已落桌面，目标屏窗口可转不透明（退出持续合成）。
    case goOpaque
    /// Host → daemon：沉浸模式切换（窗口层级在 screenSaver 与 desktopWindow 间热切换）。
    case setImmersion
    /// Host → daemon：系统 Now Playing 元数据（低频）
    case mediaUpdate, mediaThumbnail
    /// Host → daemon：Apple Music 歌词（整首 / 当前行）；Web 只收 JSON
    case mediaLyrics, mediaLyricsLine
}

private struct IPCLyricLine: Codable {
    let start: Double
    let end: Double?
    let text: String
}

/// App 在首次 set 时把初始裁切编码为 base64 JSON 传给 CLI client。
private struct InitialWebCropPayload: Codable {
    let crop: [Double]?
    let viewport: [Double]?
    let cropTiled: Bool?
    let letterboxColorHex: String?
    let cropRevision: UInt64
}

private struct IPCMessage: Codable {
    let command: IPCCommand
    let path: String?
    let screen: Int?
    let propertiesJSON: String?
    /// Live Web frame-rate limit. Offline bake uses its own virtual clock.
    let fps: Int?
    /// Percent of native Web canvas pixel density; nil preserves original quality.
    let renderScalePercent: Int?
    /// viewport → 整屏 CSS 点源的 UV 矩形 [x, y, w, h]，原点左上、y 向下。
    /// crop 允许负 origin / extent > 1；viewport 始终限制在单位范围。
    let crop: [Double]?
    let viewport: [Double]?
    /// 重复同一个 WebView 的宿主输出；缺省 false，不创建额外网页实例。
    let cropTiled: Bool?
    let letterboxColorHex: String?
    /// 每屏单调递增；乱序 crop 消息会被 daemon 丢弃。
    let cropRevision: UInt64?
    /// crop 命令可选择等待响应；拖拽中的高频更新不响应，避免 socket 堆积。
    let expectsResponse: Bool?
    let muted: Bool?
    let volume: Double?
    /// WE 音频频谱（128 floats; 0..63 = L, 64..127 = R）；仅 `.audioData` 命令使用。
    let spectrum: [Float]?
    // MARK: mediaUpdate / mediaThumbnail（可选字段，其它命令忽略）
    let enabled: Bool?
    let title: String?
    let artist: String?
    let albumTitle: String?
    /// WE playback state: 0=STOPPED, 1=PLAYING, 2=PAUSED
    let state: Int?
    let position: Double?
    let duration: Double?
    let rate: Double?
    /// data URL 或空字符串
    let thumbnail: String?
    // MARK: mediaLyrics / mediaLyricsLine
    let hasLyrics: Bool?
    let songId: String?
    let storefront: String?
    let source: String?
    let lineCount: Int?
    let lines: [IPCLyricLine]?
    let index: Int?
    let text: String?
    let nextText: String?
    let previousText: String?
    let start: Double?
    let end: Double?
    let progress: Double?
    let elapsedTime: Double?
    let hasLine: Bool?

    init(
        command: IPCCommand,
        path: String?,
        screen: Int?,
        propertiesJSON: String? = nil,
        fps: Int? = nil,
        renderScalePercent: Int? = nil,
        crop: [Double]? = nil,
        viewport: [Double]? = nil,
        cropTiled: Bool? = nil,
        letterboxColorHex: String? = nil,
        cropRevision: UInt64? = nil,
        expectsResponse: Bool? = nil,
        muted: Bool? = nil,
        volume: Double? = nil,
        spectrum: [Float]? = nil,
        enabled: Bool? = nil,
        title: String? = nil,
        artist: String? = nil,
        albumTitle: String? = nil,
        state: Int? = nil,
        position: Double? = nil,
        duration: Double? = nil,
        rate: Double? = nil,
        thumbnail: String? = nil,
        hasLyrics: Bool? = nil,
        songId: String? = nil,
        storefront: String? = nil,
        source: String? = nil,
        lineCount: Int? = nil,
        lines: [IPCLyricLine]? = nil,
        index: Int? = nil,
        text: String? = nil,
        nextText: String? = nil,
        previousText: String? = nil,
        start: Double? = nil,
        end: Double? = nil,
        progress: Double? = nil,
        elapsedTime: Double? = nil,
        hasLine: Bool? = nil
    ) {
        self.command = command
        self.path = path
        self.screen = screen
        self.propertiesJSON = propertiesJSON
        self.fps = fps
        self.renderScalePercent = renderScalePercent
        self.crop = crop
        self.viewport = viewport
        self.cropTiled = cropTiled
        self.letterboxColorHex = letterboxColorHex
        self.cropRevision = cropRevision
        self.expectsResponse = expectsResponse
        self.muted = muted
        self.volume = volume
        self.spectrum = spectrum
        self.enabled = enabled
        self.title = title
        self.artist = artist
        self.albumTitle = albumTitle
        self.state = state
        self.position = position
        self.duration = duration
        self.rate = rate
        self.thumbnail = thumbnail
        self.hasLyrics = hasLyrics
        self.songId = songId
        self.storefront = storefront
        self.source = source
        self.lineCount = lineCount
        self.lines = lines
        self.index = index
        self.text = text
        self.nextText = nextText
        self.previousText = previousText
        self.start = start
        self.end = end
        self.progress = progress
        self.elapsedTime = elapsedTime
        self.hasLine = hasLine
    }
}


// MARK: - Original Wallpaper Persistence Models
private struct SavedOriginalWallpaperState: Codable {
    let configs: [ScreenWallpaperConfig]
    let savedAt: Date
    let appVersion: String
}

private struct ScreenWallpaperConfig: Codable {
    let screenID: String
    let screenName: String
    let wallpaperURL: String
    let isMainScreen: Bool
}

// MARK: - Wallpaper Type Detection & PKG Extraction
private func isWebWallpaper(path: String) -> Bool {
    let type = detectWallpaperProjectType(path: path)
    return type?.lowercased() == "web"
}

private func detectWallpaperProjectType(path: String) -> String? {
    let fm = FileManager.default
    let url = URL(fileURLWithPath: path)
    var contentDir = url

    // 1. 如果是 .pkg，先解压到临时目录再检查
    if url.pathExtension.lowercased() == "pkg" {
        guard let extracted = extractPKG(at: url) else { return nil }
        contentDir = extracted
    } else {
        contentDir = URL(fileURLWithPath: resolveSteamWorkshopDirectoryIfNeeded(path))
    }

    // 2. 读取 project.json
    let projectJSON = contentDir.appendingPathComponent("project.json")
    if fm.fileExists(atPath: projectJSON.path),
       let data = try? Data(contentsOf: projectJSON),
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        // 优先使用显式 type
        if let type = json["type"] as? String, !type.isEmpty {
            return type
        }
        // 启发式推断：通过 file 字段扩展名
        if let file = json["file"] as? String {
            let ext = (file as NSString).pathExtension.lowercased()
            if ext == "html" || ext == "htm" { return "web" }
            if ext == "json" {
                let lower = file.lowercased()
                if lower.contains("scene") { return "scene" }
            }
            if ["mp4", "mov", "webm", "avi"].contains(ext) { return "video" }
        }
        // 有 project.json 但无明确 type/file → 按目录内容推断
        if let entries = try? fm.contentsOfDirectory(at: contentDir, includingPropertiesForKeys: nil) {
            let names = entries.map { $0.lastPathComponent.lowercased() }
            let exts = entries.map { $0.pathExtension.lowercased() }
            if exts.contains("html") || exts.contains("htm") { return "web" }
            if names.contains(where: { $0.hasSuffix(".scene.pkg") || $0 == "scene.pkg" }) { return "scene" }
            if exts.contains("mp4") || exts.contains("mov") || exts.contains("webm") { return "video" }
            if exts.contains("pkg") {
                // 进一步检查 pkg 内容（不解压，只看文件名是否含 scene）
                if let pkgEntry = entries.first(where: { $0.pathExtension.lowercased() == "pkg" }),
                   let pkgEntries = try? fm.contentsOfDirectory(at: pkgEntry, includingPropertiesForKeys: nil) {
                    let pkgNames = pkgEntries.map { $0.lastPathComponent.lowercased() }
                    if pkgNames.contains(where: { $0.contains("scene") }) { return "scene" }
                }
            }
        }
        return nil
    }

    // 3. 无 project.json：按目录内容推断
    if let entries = try? fm.contentsOfDirectory(at: contentDir, includingPropertiesForKeys: nil) {
        let exts = entries.map { $0.pathExtension.lowercased() }
        if exts.contains("html") || exts.contains("htm") { return "web" }
        if exts.contains("mp4") || exts.contains("mov") || exts.contains("webm") { return "video" }
        if exts.contains("pkg") { return "scene" }
        if exts.contains("json") {
            if entries.contains(where: { $0.lastPathComponent.lowercased().contains("scene") }) {
                return "scene"
            }
        }
    }
    return nil
}

private func extractPKG(at url: URL) -> URL? {
    let fm = FileManager.default
    let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("wallpaperengine_pkg_\(url.deletingPathExtension().lastPathComponent)")
    try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    process.arguments = ["-o", "-q", url.path, "-d", tempDir.path]

    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus == 0 {
            return tempDir
        }
        let err = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        print("[extractPKG] unzip failed: \(err)")
    } catch {
        print("[extractPKG] Exception: \(error)")
    }
    return nil
}

/// Workshop 解压目录常见为 `.../431960/<id>/`，真实 `project.json` 可能在唯一子目录内；与 App 内 `WorkshopService.resolveWallpaperEngineProjectRoot` 行为对齐。
private func resolveSteamWorkshopDirectoryIfNeeded(_ path: String) -> String {
    let url = URL(fileURLWithPath: path)
    var isDir: ObjCBool = false
    let fm = FileManager.default
    guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
        return path
    }
    return resolveWEWorkshopNestedRoot(url, depthLeft: 8, fm: fm).path
}

private func resolveWEWorkshopNestedRoot(_ url: URL, depthLeft: UInt, fm: FileManager) -> URL {
    if depthLeft == 0 { return url }
    if fm.fileExists(atPath: url.appendingPathComponent("project.json").path) { return url }
    guard let entries = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
        return url
    }
    if entries.contains(where: { $0.pathExtension.lowercased() == "pkg" }) { return url }
    if entries.contains(where: { ["mp4", "mov", "webm"].contains($0.pathExtension.lowercased()) }) { return url }
    var childDirs: [URL] = []
    for entry in entries {
        var d: ObjCBool = false
        guard fm.fileExists(atPath: entry.path, isDirectory: &d), d.boolValue else { continue }
        childDirs.append(entry)
    }
    if childDirs.count == 1 {
        return resolveWEWorkshopNestedRoot(childDirs[0], depthLeft: depthLeft - 1, fm: fm)
    }
    if childDirs.count > 1 {
        let withProject = childDirs
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("project.json").path) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        if let first = withProject.first {
            return resolveWEWorkshopNestedRoot(first, depthLeft: depthLeft - 1, fm: fm)
        }
    }
    return url
}


/// Steam 布局：`.../steamapps/workshop/content/431960/<workshopId>/.../project.json`。
/// Web 壁纸的 HTML 常在子目录，但用 `../` 引用与 `<workshopId>` 同级的资源；`loadFileURL` 的 readAccess 仅设 project 目录会导致 WebKit 拒读，表现为贴图/脚本缺失、画面残缺。
private func steamWorkshopContentInstallRootIfApplicable(forProjectDir projectDir: URL) -> URL? {
    let comps = projectDir.standardizedFileURL.pathComponents
    guard let idx = comps.firstIndex(of: "431960"), idx + 1 < comps.count else {
        return nil
    }
    let prefix = comps.prefix(through: idx + 1)
    let path = "/" + prefix.dropFirst().joined(separator: "/")
    var isDir: ObjCBool = false
    let url = URL(fileURLWithPath: path, isDirectory: true)
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
        return nil
    }
    return url
}

/// Web 本地文件可读范围：Workshop 解压根目录，否则退化为工程目录（本地 .pkg 解压或扁平导入）。
private func webWallpaperFileReadAccessURL(projectContentDir: URL, cliWallpaperPath: String) -> URL {
    if cliWallpaperPath.contains("/steamapps/workshop/content/"),
       let root = steamWorkshopContentInstallRootIfApplicable(forProjectDir: projectContentDir) {
        return root
    }
    return projectContentDir
}

/// Find an installed dependency in either Steam or WaifuX's per-item download layout.
/// Never treat a download container (or .staging contents) as a ready project.
private func resolveWallpaperDependencyPath(from contentDir: URL, dependencyID: String) -> URL? {
    guard !dependencyID.isEmpty,
          dependencyID.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
    let fm = FileManager.default
    var visitedRelaxed: Set<String> = []
    var visitedStrict: Set<String> = []

    func workshopURLMatchesDependencyID(_ rawURL: String) -> Bool {
        if let components = URLComponents(string: rawURL),
           let items = components.queryItems,
           items.contains(where: { $0.name.lowercased() == "id" && $0.value == dependencyID }) {
            return true
        }
        let needle = "id=\(dependencyID)"
        var searchStart = rawURL.startIndex
        while let range = rawURL.range(of: needle, range: searchStart..<rawURL.endIndex) {
            let after = range.upperBound
            let boundaryAfter: Bool = {
                if after == rawURL.endIndex { return true }
                let ch = rawURL[after]
                return !(ch >= "0" && ch <= "9")
            }()
            let boundaryBefore: Bool = {
                if range.lowerBound == rawURL.startIndex { return true }
                let prev = rawURL[rawURL.index(before: range.lowerBound)]
                return prev == "?" || prev == "&" || prev == "#"
            }()
            if boundaryBefore && boundaryAfter {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    func extractedWorkshopID(from json: [String: Any]) -> String? {
        if let str = json["workshopid"] as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        } else if let num = json["workshopid"] as? NSNumber,
                  CFGetTypeID(num) != CFBooleanGetTypeID() {
            return num.stringValue
        } else if let intVal = json["workshopid"] as? Int {
            return String(intVal)
        }
        return nil
    }

    func projectMatchesDependencyID(_ json: [String: Any], requireExplicitMatch: Bool) -> Bool {
        if let projectID = extractedWorkshopID(from: json) {
            return projectID == dependencyID
        }
        if let urlStr = json["workshopurl"] as? String,
           workshopURLMatchesDependencyID(urlStr) {
            return true
        }
        return !requireExplicitMatch
    }

    func nameMatchesDependencySuffix(_ name: String) -> Bool {
        if name.hasSuffix(" [\(dependencyID)]")
            || name.contains(" [\(dependencyID)] (")
            || name.hasSuffix(" [workshop_\(dependencyID)]")
            || name.contains(" [workshop_\(dependencyID)] (") {
            return true
        }
        return false
    }

    func installedProject(at candidate: URL, requireExplicitMatch: Bool = false) -> URL? {
        var root = candidate.standardizedFileURL
        // Only descend an unambiguous wrapper chain, never pick another project's
        // alphabetically first directory out of a shared download container.
        for _ in 0..<8 {
            guard !root.pathComponents.contains(".staging"),
                  !root.resolvingSymlinksInPath().pathComponents.contains(".staging") else { return nil }
            let inserted = requireExplicitMatch
                ? visitedStrict.insert(root.path).inserted
                : visitedRelaxed.insert(root.path).inserted
            guard inserted,
                  (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            let project = root.appendingPathComponent("project.json")
            if fm.fileExists(atPath: project.path) {
                guard !project.resolvingSymlinksInPath().pathComponents.contains(".staging"),
                      (try? project.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      let data = try? Data(contentsOf: project),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                guard projectMatchesDependencyID(json, requireExplicitMatch: requireExplicitMatch) else { return nil }
                return root
            }
            guard let entries = try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else { return nil }
            let directories = entries.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            guard directories.count == 1 else { return nil }
            root = directories[0]
        }
        return nil
    }

    func resolveInContainer(_ container: URL, requireExplicitMatch: Bool) -> URL? {
        let candidates = [
            container.appendingPathComponent(dependencyID),
            container.appendingPathComponent("steamapps/workshop/content/431960/\(dependencyID)"),
            container
        ]
        for candidate in candidates {
            if let project = installedProject(at: candidate, requireExplicitMatch: requireExplicitMatch) {
                return project
            }
        }
        return nil
    }

    let standardizedContentDir = contentDir.standardizedFileURL
    guard !standardizedContentDir.pathComponents.contains(".staging"),
          !standardizedContentDir.resolvingSymlinksInPath().pathComponents.contains(".staging") else { return nil }

    var ancestors: [URL] = []
    var cursor = standardizedContentDir
    for _ in 0..<10 {
        let parent = cursor.deletingLastPathComponent()
        if parent == cursor { break }
        cursor = parent
        ancestors.append(cursor)
    }

    // Pass 1: Fast exact name checks (`<id>`, `workshop_<id>`, Steam layout)
    for ancestor in ancestors {
        let container = ancestor.appendingPathComponent("workshop_\(dependencyID)")
        // Exact roots before wrappers. Covers Media/workshop_ID/ID, legacy Steam
        // downloads, direct numeric siblings, and flattened local imports.
        let candidates = [
            ancestor.appendingPathComponent(dependencyID),
            container.appendingPathComponent(dependencyID),
            container.appendingPathComponent("steamapps/workshop/content/431960/\(dependencyID)"),
            ancestor.appendingPathComponent("steamapps/workshop/content/431960/\(dependencyID)"),
            container
        ]
        for candidate in candidates {
            if let project = installedProject(at: candidate, requireExplicitMatch: false) { return project }
        }
    }

    // Pass 2: Fast sibling directory suffix checks (`... [ID]`, `... [ID] (2)`, `... [workshop_ID]`)
    for ancestor in ancestors {
        guard let entries = try? fm.contentsOfDirectory(
            at: ancestor, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { continue }
        let matchedSiblings = entries
            .filter { entry in
                guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    return false
                }
                return nameMatchesDependencySuffix(entry.lastPathComponent)
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        for sibling in matchedSiblings {
            if let project = resolveInContainer(sibling, requireExplicitMatch: false) {
                return project
            }
        }
    }

    // Pass 3: Secondary fallback — scan sibling directories' project.json metadata
    // (`workshopid` string/int or `workshopurl` containing `id=<dependencyID>`).
    let skippedSystemRoots: Set<String> = ["/", "/Volumes", "/Users", "/System", "/Applications", "/Library", "/private"]
    for ancestor in ancestors {
        guard !skippedSystemRoots.contains(ancestor.path) else { continue }
        guard let entries = try? fm.contentsOfDirectory(
            at: ancestor, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { continue }
        let siblingDirs = entries
            .filter { entry in
                guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    return false
                }
                let name = entry.lastPathComponent
                return name != ".staging" && !name.hasPrefix(".")
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        for sibling in siblingDirs {
            // Fast direct Steam subpath check before generic wrapper descent
            let steamSubdir = sibling.appendingPathComponent("steamapps/workshop/content/431960/\(dependencyID)")
            if fm.fileExists(atPath: steamSubdir.path),
               let project = installedProject(at: steamSubdir, requireExplicitMatch: true) {
                return project
            }
            let directNumericSubdir = sibling.appendingPathComponent(dependencyID)
            if fm.fileExists(atPath: directNumericSubdir.path),
               let project = installedProject(at: directNumericSubdir, requireExplicitMatch: true) {
                return project
            }
            if let project = installedProject(at: sibling, requireExplicitMatch: true) {
                return project
            }
        }
    }

    return nil
}

/// 将主壁纸目录与依赖目录合并到临时目录（主壁纸文件覆盖依赖）。
/// 返回临时目录 URL；失败时返回 nil。
private func mergeWallpaperWithDependency(contentDir: URL, dependencyDir: URL) -> URL? {
    let fm = FileManager.default
    let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("wallpaperengine_merged_\(contentDir.lastPathComponent)_\(dependencyDir.lastPathComponent)_\(UUID().uuidString.prefix(8))")
    do {
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let tempRoot = tempDir.resolvingSymlinksInPath()
        func overlay(_ source: URL, onto destination: URL) throws {
            // All replacement targets belong to this newly created temporary tree.
            // Never recurse through a dependency's directory symlink into its source.
            let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath()
            guard parent.path == tempRoot.path || parent.path.hasPrefix(tempRoot.path + "/") else {
                throw NSError(domain: "WallpaperDependencyMerge", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Merge destination escaped temporary directory"])
            }
            let sourceType = try fm.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType
            let destinationType = (try? fm.attributesOfItem(atPath: destination.path)[.type]) as? FileAttributeType
            if sourceType == .typeDirectory, destinationType == .typeDirectory {
                for entry in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                    try overlay(entry, onto: destination.appendingPathComponent(entry.lastPathComponent))
                }
            } else {
                if destinationType != nil { try fm.removeItem(at: destination) }
                try fm.copyItem(at: source, to: destination)
            }
        }
        // Shared directories combine recursively; the preset wins only colliding
        // files or file/directory conflicts, preserving unrelated dependency assets.
        for directory in [dependencyDir, contentDir] {
            for entry in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                try overlay(entry, onto: tempDir.appendingPathComponent(entry.lastPathComponent))
            }
        }
        dlog("[mergeWallpaperWithDependency] Merged to \(tempDir.path)")
        return tempDir
    } catch {
        dlog("[mergeWallpaperWithDependency] Failed: \(error)")
        return nil
    }
}

private func webWallpaperIndexFile(in directory: URL, preferredFile: String) -> String? {
    for file in [preferredFile, "index.html"] where !file.isEmpty {
        let url = directory.appendingPathComponent(file)
        if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            return file
        }
    }
    return nil
}

private func resolveWebWallpaperEntry(path: String) -> (baseURL: URL, indexFile: String)? {
    let url = URL(fileURLWithPath: path)
    var contentDir = url
    if url.pathExtension.lowercased() == "pkg" {
        guard let extracted = extractPKG(at: url) else { return nil }
        contentDir = extracted
    } else {
        contentDir = URL(fileURLWithPath: resolveSteamWorkshopDirectoryIfNeeded(path))
    }
    let projectJSON = contentDir.appendingPathComponent("project.json")
    guard FileManager.default.fileExists(atPath: projectJSON.path),
          let data = try? Data(contentsOf: projectJSON),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    let file = json["file"] as? String ?? "index.html"
    let dependency = json["dependency"] as? String
    if let localIndex = webWallpaperIndexFile(in: contentDir, preferredFile: file) {
        // Only our explicitly standalone template can bypass a declared dependency.
        // Author pages may exist locally yet still need scripts/assets from it.
        let localHTML = try? String(contentsOf: contentDir.appendingPathComponent(localIndex), encoding: .utf8)
        let standalone = [2, 3].contains { version in
            localHTML?.contains("<meta name=\"waifux-generated\" content=\"preset-slideshow-v\(version)\">") == true
        }
        if dependency?.isEmpty != false || standalone {
            return (contentDir, localIndex)
        }
    }

    // 处理依赖：Web 预设（preset）常引用另一个壁纸作为依赖
    if let dependency, !dependency.isEmpty {
        if let depDir = resolveWallpaperDependencyPath(from: contentDir, dependencyID: dependency) {
            if let merged = mergeWallpaperWithDependency(contentDir: contentDir, dependencyDir: depDir) {
                if let mergedIndex = webWallpaperIndexFile(in: merged, preferredFile: file) {
                    return (merged, mergedIndex)
                }
                // fallback 失败，返回原始目录（至少主壁纸自己的文件存在）
                dlog("[resolveWebWallpaperEntry] Merged dir missing \(file) and index.html, falling back to original dir")
                try? FileManager.default.removeItem(at: merged)
            }
        } else {
            dlog("[resolveWebWallpaperEntry] Dependency \(dependency) not found for \(contentDir.path)")
        }
    }

    return (contentDir, file)
}

/// 读取 Wallpaper Engine `project.json` 中 `general.properties`，供 `wallpaperPropertyListener.applyUserProperties` 注入（背景 schemecolor、滑块 x/y/z 等）。
private func readWebWallpaperUserPropertiesJSON(contentDir: URL) -> String? {
    let projectURL = contentDir.appendingPathComponent("project.json")
    guard let data = try? Data(contentsOf: projectURL),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let general = json["general"] as? [String: Any],
          let props = general["properties"] as? [String: Any],
          !props.isEmpty,
          let out = try? JSONSerialization.data(withJSONObject: props, options: []),
          let str = String(data: out, encoding: .utf8) else {
        return nil
    }
    return str
}

// MARK: - Pure Web presentation geometry (no views, media or desktop state)

private struct WebPresentationRect {
    var x: CGFloat
    var y: CGFloat
    var w: CGFloat
    var h: CGFloat

    static let full = WebPresentationRect(x: 0, y: 0, w: 1, h: 1)

    /// Source UVs may leave the page to expose a border or repeat a tile.
    static func source(from values: [Double]?) -> WebPresentationRect {
        guard let values, values.count == 4, values.allSatisfy(\.isFinite),
              abs(values[0]) <= 1_000_000, abs(values[1]) <= 1_000_000,
              values[2] >= 0.0001, values[2] <= 1_000_000,
              values[3] >= 0.0001, values[3] <= 1_000_000 else { return .full }
        return WebPresentationRect(
            x: CGFloat(values[0]), y: CGFloat(values[1]),
            w: CGFloat(values[2]), h: CGFloat(values[3])
        )
    }

    static func validSource(_ values: [Double]?) -> Bool {
        guard let values else { return true }
        return values.count == 4 && values.allSatisfy(\.isFinite)
            && abs(values[0]) <= 1_000_000 && abs(values[1]) <= 1_000_000
            && values[2] >= 0.0001 && values[2] <= 1_000_000
            && values[3] >= 0.0001 && values[3] <= 1_000_000
    }

    static func validViewport(_ values: [Double]?) -> Bool {
        guard let values else { return true }
        return values.count == 4 && values.allSatisfy(\.isFinite)
            && values[0] >= 0 && values[1] >= 0 && values[2] > 0 && values[3] > 0
            && values[0] + values[2] <= 1.000001 && values[1] + values[3] <= 1.000001
    }

    /// Only source UVs may exceed the unit square; a destination never does.
    static func viewport(from values: [Double]?) -> WebPresentationRect {
        guard let values, validViewport(values) else { return .full }
        return WebPresentationRect(x: CGFloat(values[0]), y: CGFloat(values[1]),
                                   w: CGFloat(values[2]), h: CGFloat(values[3]))
    }
}

private struct WebPresentationGeometry {
    static let maximumInstancesPerAxis = 65_536
    static let maximumTotalInstances = 65_536

    let sourceSize: CGSize
    let viewportFrame: CGRect // top-left logical points in the destination
    let scaleX: CGFloat
    let scaleY: CGFloat
    let translation: CGPoint // unwrapped page origin in the destination
    let firstTileOrigin: CGPoint // viewport-local, top-left logical points
    let columns: Int
    let rows: Int
    let tiled: Bool

    static func make(
        sourceSize: CGSize,
        targetSize: CGSize,
        crop: WebPresentationRect,
        viewport: WebPresentationRect,
        tiled: Bool
    ) -> WebPresentationGeometry? {
        guard sourceSize.width.isFinite, sourceSize.height.isFinite,
              targetSize.width.isFinite, targetSize.height.isFinite,
              sourceSize.width > 0, sourceSize.height > 0,
              targetSize.width > 0, targetSize.height > 0 else { return nil }
        let frame = CGRect(
            x: viewport.x * targetSize.width, y: viewport.y * targetSize.height,
            width: viewport.w * targetSize.width, height: viewport.h * targetSize.height
        )
        let scaleX = frame.width / (sourceSize.width * crop.w)
        let scaleY = frame.height / (sourceSize.height * crop.h)
        let translation = CGPoint(
            x: frame.minX - crop.x * sourceSize.width * scaleX,
            y: frame.minY - crop.y * sourceSize.height * scaleY
        )
        guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0,
              translation.x.isFinite, translation.y.isFinite else { return nil }
        let tileSize = CGSize(width: sourceSize.width * scaleX, height: sourceSize.height * scaleY)
        var first = CGPoint(x: translation.x - frame.minX, y: translation.y - frame.minY)
        var columns = 1
        var rows = 1
        if tiled {
            // The first copy starts at/before the viewport. Only forward copies
            // are needed, regardless of negative source origins or large pans.
            first.x = -positiveModulo(-first.x, period: tileSize.width)
            first.y = -positiveModulo(-first.y, period: tileSize.height)
            let countX = ceil((frame.width - first.x) / tileSize.width)
            let countY = ceil((frame.height - first.y) / tileSize.height)
            // Reject pathological IPC rather than ask the compositor to expand
            // millions of instances. The ordinary 25% scale needs 4×4 copies.
            guard countX.isFinite, countY.isFinite, countX >= 1, countY >= 1,
                  countX <= CGFloat(maximumInstancesPerAxis),
                  countY <= CGFloat(maximumInstancesPerAxis),
                  countX * countY <= CGFloat(maximumTotalInstances) else { return nil }
            columns = Int(countX)
            rows = Int(countY)
        }
        return WebPresentationGeometry(
            sourceSize: sourceSize, viewportFrame: frame,
            scaleX: scaleX, scaleY: scaleY, translation: translation,
            firstTileOrigin: first, columns: columns, rows: rows, tiled: tiled
        )
    }

    static func positiveModulo(_ value: CGFloat, period: CGFloat) -> CGFloat {
        let remainder = value.truncatingRemainder(dividingBy: period)
        return remainder < 0 ? remainder + period : remainder
    }

    /// Inverse host transform, followed by source-period wrapping for tiles.
    /// A point on a border is rejected before the JavaScript bridge can see it.
    func sourcePoint(at point: CGPoint) -> CGPoint? {
        let frame = viewportFrame
        guard point.x.isFinite, point.y.isFinite,
              point.x >= frame.minX, point.x < frame.maxX,
              point.y >= frame.minY, point.y < frame.maxY else { return nil }
        var x = (point.x - translation.x) / scaleX
        var y = (point.y - translation.y) / scaleY
        if tiled {
            x = Self.positiveModulo(x, period: sourceSize.width)
            y = Self.positiveModulo(y, period: sourceSize.height)
        }
        guard x >= 0, x < sourceSize.width, y >= 0, y < sourceSize.height else { return nil }
        return CGPoint(x: x, y: y)
    }
}

/// AppKit owns the one page view. Only its native ancestor layers are transformed
/// and replicated, so window.innerWidth / innerHeight and page CSS stay intact.
private final class WebPresentationView: NSView {
    private final class ReplicatorView: NSView {
        override func makeBackingLayer() -> CALayer { CAReplicatorLayer() }
        var replicator: CAReplicatorLayer { layer as! CAReplicatorLayer }
    }

    private let verticalCopies = ReplicatorView(frame: .zero)
    private let horizontalCopies = ReplicatorView(frame: .zero)
    private let sourceView = NSView(frame: .zero)
    var geometry: WebPresentationGeometry?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        verticalCopies.wantsLayer = true
        horizontalCopies.wantsLayer = true
        verticalCopies.layer?.masksToBounds = false
        horizontalCopies.layer?.masksToBounds = false
        sourceView.wantsLayer = true
        sourceView.layer?.masksToBounds = true
        addSubview(verticalCopies)
        verticalCopies.addSubview(horizontalCopies)
        horizontalCopies.addSubview(sourceView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func install(_ webView: WKWebView) { sourceView.addSubview(webView) }

    func apply(_ geometry: WebPresentationGeometry) {
        self.geometry = geometry
        let size = geometry.sourceSize
        let tileWidth = size.width * geometry.scaleX
        let tileHeight = size.height * geometry.scaleY
        let origin = geometry.firstTileOrigin
        // AppKit ancestor layers use bottom-left coordinates. The first copy is
        // the top-left visible tile, with vertical instances extending downward.
        let bottom = bounds.height - origin.y - tileHeight
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        verticalCopies.frame = bounds
        horizontalCopies.frame = verticalCopies.bounds
        // Scale the ancestor's coordinate space, keeping its WebView child at
        // the original logical size. AppKit owns both frame and backing-layer
        // geometry, so a later layout pass cannot undo a manual layer transform.
        sourceView.frame = CGRect(x: origin.x, y: bottom, width: tileWidth, height: tileHeight)
        sourceView.bounds = CGRect(origin: .zero, size: size)
        let xCopies = horizontalCopies.replicator
        let yCopies = verticalCopies.replicator
        xCopies.instanceCount = geometry.columns
        yCopies.instanceCount = geometry.rows
        xCopies.instanceDelay = 0
        yCopies.instanceDelay = 0
        xCopies.instanceTransform = CATransform3DMakeTranslation(tileWidth, 0, 0)
        yCopies.instanceTransform = CATransform3DMakeTranslation(0, -tileHeight, 0)
        CATransaction.commit()
    }

    /// Native events are injected once through the existing desktop/Finder
    /// bridge. Replicated layers have no AppKit view and cannot receive events.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard let geometry,
              geometry.sourcePoint(at: CGPoint(
                x: geometry.viewportFrame.minX + local.x,
                y: geometry.viewportFrame.minY + bounds.height - local.y
              )) != nil else { return nil }
        return self
    }
}

// MARK: - Web Renderer Bridge (WKWebView-based HTML wallpaper)
private final class WebRendererBridge: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    static let shared = WebRendererBridge()
    static let offlineBakeScreen = -1

    /// 对齐 Wallpaper Engine Web 文档：`wallpaperRegisterAudioListener`、Media Integration
    /// 注册函数与 `wallpaperMediaIntegration` 命名空间。
    /// 音频由 Host `__wxUpdateAudioBuf` 注入；媒体元数据由 `__wxPushMediaUpdate` / `__wxPushMediaThumbnail` 注入。
    /// 注册 listener 时回放最近一次状态，避免壁纸晚于推送注册而丢首帧。
    private static let wallpaperEngineWebAPIShim = WKUserScript(
        source: """
        (function() {
          try {
            window.wallpaperMediaIntegration = {
              playback: { PLAYING: 1, PAUSED: 2, STOPPED: 0 }
            };
            var __wxAudioCbs = [];
            var __wxAudioBuf = new Float32Array(128);
            var __wxAudioEnabled = false;
            var __wxLastAudioAt = 0;
            var __wxAudioTimer = null;
            window.wallpaperRegisterAudioListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxAudioCbs.push(cb);
              if (__wxAudioTimer !== null) return;
              __wxAudioTimer = setInterval(function() {
                if (!__wxAudioEnabled || Date.now() - __wxLastAudioAt > 500) {
                  for (var i = 0; i < __wxAudioBuf.length; i++) __wxAudioBuf[i] = 0;
                }
                for (var j = 0; j < __wxAudioCbs.length; j++) {
                  try { __wxAudioCbs[j](__wxAudioBuf); } catch (e) {}
                }
              }, 33);
            };
            window.__wxUpdateAudioBuf = function(arr) {
              if (arr && arr.length) {
                __wxAudioEnabled = true;
                __wxLastAudioAt = Date.now();
                for (var i = 0; i < __wxAudioBuf.length && i < arr.length; i++) {
                  __wxAudioBuf[i] = arr[i];
                }
                for (var j = 0; j < __wxAudioCbs.length; j++) {
                  try { __wxAudioCbs[j](__wxAudioBuf); } catch (e) {}
                }
              }
            };
            // ---- Media Integration ----
            var __wxMedia = {
              status: [], properties: [], thumbnail: [], playback: [], timeline: [], lyrics: [], lyricsLine: []
            };
            var __wxMediaState = {
              enabled: false,
              title: "",
              artist: "",
              albumTitle: "",
              state: 0,
              position: 0,
              duration: 0,
              rate: 1,
              thumbnail: "",
              lyrics: null,
              lyricsLine: null
            };
            function __wxFire(list, payload) {
              for (var i = 0; i < list.length; i++) {
                try { list[i](payload); } catch (e) {}
              }
            }
            window.wallpaperRegisterMediaStatusListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.status.push(cb);
              try { cb({ enabled: !!__wxMediaState.enabled }); } catch (e) {}
            };
            window.wallpaperRegisterMediaPropertiesListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.properties.push(cb);
              try {
                cb({
                  title: __wxMediaState.title || "",
                  artist: __wxMediaState.artist || "",
                  albumTitle: __wxMediaState.albumTitle || "",
                  subTitle: __wxMediaState.artist || ""
                });
              } catch (e) {}
            };
            window.wallpaperRegisterMediaThumbnailListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.thumbnail.push(cb);
              try { cb({ thumbnail: __wxMediaState.thumbnail || "" }); } catch (e) {}
            };
            window.wallpaperRegisterMediaPlaybackListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.playback.push(cb);
              try { cb({ state: __wxMediaState.state|0 }); } catch (e) {}
            };
            window.wallpaperRegisterMediaTimelineListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.timeline.push(cb);
              try {
                cb({
                  position: __wxMediaState.position||0,
                  duration: __wxMediaState.duration||0
                });
              } catch (e) {}
            };
            window.wallpaperRegisterMediaLyricsListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.lyrics.push(cb);
              try { if (__wxMediaState.lyrics) cb(__wxMediaState.lyrics); } catch (e) {}
            };
            window.wallpaperRegisterMediaLyricsLineListener = function(cb) {
              if (typeof cb !== 'function') return;
              __wxMedia.lyricsLine.push(cb);
              try { if (__wxMediaState.lyricsLine) cb(__wxMediaState.lyricsLine); } catch (e) {}
            };
            // UTF-8 安全：JSON.parse(atob(b64)) 会把多字节中文解成 Latin-1 乱码。
            // 正确：atob → 字节数组 → TextDecoder('utf-8') → JSON.parse
            window.__wxParseB64JSON = function(b64) {
              if (!b64) return null;
              try {
                var bin = atob(b64);
                var bytes = new Uint8Array(bin.length);
                for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i) & 0xff;
                var text = (typeof TextDecoder !== 'undefined')
                  ? new TextDecoder('utf-8').decode(bytes)
                  : decodeURIComponent(escape(bin));
                return JSON.parse(text);
              } catch (e) {
                try { return JSON.parse(atob(b64)); } catch (e2) { return null; }
              }
            };
            // Host 注入：整包媒体状态
            window.__wxPushMediaUpdate = function(obj) {
              if (!obj || typeof obj !== 'object') return;
              if (typeof obj.enabled === 'boolean') __wxMediaState.enabled = obj.enabled;
              if (typeof obj.title === 'string') __wxMediaState.title = obj.title;
              if (typeof obj.artist === 'string') __wxMediaState.artist = obj.artist;
              if (typeof obj.albumTitle === 'string') __wxMediaState.albumTitle = obj.albumTitle;
              if (typeof obj.state === 'number') __wxMediaState.state = obj.state;
              if (typeof obj.position === 'number') __wxMediaState.position = obj.position;
              if (typeof obj.duration === 'number') __wxMediaState.duration = obj.duration;
              if (typeof obj.rate === 'number') __wxMediaState.rate = obj.rate;
              __wxFire(__wxMedia.status, { enabled: !!__wxMediaState.enabled });
              __wxFire(__wxMedia.properties, {
                title: __wxMediaState.title || "",
                artist: __wxMediaState.artist || "",
                albumTitle: __wxMediaState.albumTitle || "",
                subTitle: __wxMediaState.artist || ""
              });
              __wxFire(__wxMedia.playback, { state: __wxMediaState.state|0 });
              __wxFire(__wxMedia.timeline, {
                position: __wxMediaState.position||0,
                duration: __wxMediaState.duration||0
              });
            };
            window.__wxPushMediaThumbnail = function(obj) {
              if (!obj || typeof obj !== 'object') return;
              __wxMediaState.thumbnail = (typeof obj.thumbnail === 'string') ? obj.thumbnail : "";
              __wxFire(__wxMedia.thumbnail, { thumbnail: __wxMediaState.thumbnail });
            };
            window.__wxPushMediaLyrics = function(obj) {
              if (!obj || typeof obj !== 'object') return;
              __wxMediaState.lyrics = obj;
              __wxFire(__wxMedia.lyrics, obj);
            };
            window.__wxPushMediaLyricsLine = function(obj) {
              if (!obj || typeof obj !== 'object') return;
              __wxMediaState.lyricsLine = obj;
              __wxFire(__wxMedia.lyricsLine, obj);
            };
          } catch (e) {}
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    /// `file://` 壁纸常见兼容问题：
    /// 1) Spine 等库对 `HTMLImageElement` 设置 `crossOrigin = "anonymous"`，WebKit 在本地文件场景下会拒绝加载同目录纹理 → 画面空白。
    /// 2) 部分 Workshop 脚本用 `XMLHttpRequest` / `fetch()` 读相对路径 atlas、JSON、`.splat` 等资源；
    ///    WebKit 成功读取 `file://` 时常返回 status=0，部分脚本会将其误判为加载失败。
    ///    尤其是 `fetch(new URL("test.splat", location.href))` 传入的是 URL 对象：
    ///    旧兼容层只识别 string / Request.url，漏掉了 URL.href，导致仍走原生 fetch。
    ///    对原生 XHR 及 fetch 回退路径都将成功的本地 status=0 规范成 200。
    private static let localFileCompatScript = WKUserScript(
        source: """
        (function() {
          try {
            if (location.protocol !== "file:") return;

            function resolveFetchURL(input) {
              if (typeof input === "string") return input;
              if (!input) return "";
              // URL 用 .href；Request 用 .url
              if (typeof input.href === "string" && input.href) return input.href;
              if (typeof input.url === "string" && input.url) return input.url;
              try { return String(input); } catch (e) { return ""; }
            }

            function isLocalNonHTTPURL(url) {
              if (!url) return false;
              var lower = String(url).toLowerCase();
              if (lower.indexOf("http:") === 0 || lower.indexOf("https:") === 0) return false;
              if (lower.indexOf("data:") === 0 || lower.indexOf("blob:") === 0) return false;
              // 相对路径 / file:// / 其他本地 scheme
              return true;
            }

            // WebKit 对「文件不存在」和「文件是 0 字节」都表现为 status=0 + 空响应，
            // JS 侧无法区分。真实的 skel / atlas / json / 脚本不会是 0 字节，因此把
            // 空响应视为失败是安全的一侧。
            // 反例（实测 Wallpaper Engine Spine 壁纸黑屏的根因）：把空响应也规范成
            // 200，spine-player 的 Downloader 会因 status==200 把空内容当成功，留下
            // 半初始化的 asset；随后壁纸切换角色时 dispose() → assetManager
            // .removeAll() → asset.dispose() 抛 TypeError，changeCharacter 的 async
            // 链路整条中断，新角色永远不加载（画面上只剩背景色）。
            function wxLocalFileResponseIsEmpty(xhr) {
              try {
                var rt = xhr.responseType;
                if (rt === "arraybuffer") {
                  return !xhr.response || xhr.response.byteLength === 0;
                }
                if (rt === "blob") {
                  return !xhr.response || xhr.response.size === 0;
                }
                if (rt === "json") {
                  return xhr.response == null;
                }
                if (rt === "" || rt === "text") {
                  var text = xhr.responseText;
                  return !text || text.length === 0;
                }
                return false;
              } catch (e) {
                return false;
              }
            }

            var proto = HTMLImageElement.prototype;
            var srcDesc = Object.getOwnPropertyDescriptor(proto, "src");
            if (srcDesc && srcDesc.set) {
              Object.defineProperty(proto, "src", {
                set: function(value) {
                  try {
                    var s = String(value || "");
                    if (isLocalNonHTTPURL(s)) {
                      this.removeAttribute("crossorigin");
                    }
                  } catch (e) {}
                  srcDesc.set.call(this, value);
                },
                get: srcDesc.get,
                configurable: true
                });
            }

            // WebKit 会让成功的 file:// XMLHttpRequest 保持 status=0。Spine 等
            // Workshop runtime 常直接判断 `xhr.status !== 200`，导致存在的 atlas
            // 被误报为缺失。记录 open() 的本地地址，再仅在请求完成时规范该状态。
            var xhrProto = window.XMLHttpRequest && window.XMLHttpRequest.prototype;
            if (xhrProto) {
              var originalOpen = xhrProto.open;
              if (typeof originalOpen === "function") {
                xhrProto.open = function(method, url) {
                  try {
                    this.__wxLocalFileRequest = isLocalNonHTTPURL(resolveFetchURL(url));
                  } catch (e) {}
                  return originalOpen.apply(this, arguments);
                };
              }
              var statusDesc = Object.getOwnPropertyDescriptor(xhrProto, "status");
              if (statusDesc && statusDesc.get) {
                Object.defineProperty(xhrProto, "status", {
                  get: function() {
                    var status = statusDesc.get.call(this);
                    try {
                      if (status === 0
                        && this.__wxLocalFileRequest
                        && this.readyState === XMLHttpRequest.DONE) {
                        // 存在的文件 → 200（兼容只看 status 的 runtime）；
                        // 空响应 → 保持失败语义，别把缺失文件伪装成成功。
                        return wxLocalFileResponseIsEmpty(this) ? 404 : 200;
                      }
                    } catch (e) {}
                    return status;
                  },
                  configurable: true
                });
              }
            }

            var origFetch = window.fetch;
            if (typeof origFetch === "function") {
              window.fetch = function(input, init) {
                var url = resolveFetchURL(input);
                if (isLocalNonHTTPURL(url)) {
                  return new Promise(function(resolve, reject) {
                    try {
                      var xhr = new XMLHttpRequest();
                      // 显式串化，避免某些 WebKit 对 URL 对象 open 行为不一致
                      xhr.open("GET", String(url), true);
                      xhr.responseType = "arraybuffer";
                      xhr.onload = function() {
                        // file:// 成功时常为 status 0；部分环境也可能给 200。
                        // 空 body 必须当失败（见 wxLocalFileResponseIsEmpty 注释），
                        // 否则依赖 fetch 的 runtime 会把缺失资源当成功。
                        var loadedBody = xhr.response;
                        var loadedBodyEmpty = !loadedBody || loadedBody.byteLength === 0;
                        if ((xhr.status === 200 || xhr.status === 0) && !loadedBodyEmpty) {
                          var headers = new Headers();
                          try {
                            var contentType = xhr.getResponseHeader("Content-Type");
                            if (contentType) headers.set("Content-Type", contentType);
                            var contentLength = xhr.getResponseHeader("Content-Length");
                            if (contentLength) headers.set("Content-Length", contentLength);
                          } catch (e) {}
                          // 无 Content-Type 时给二进制默认值，避免部分库误判
                          if (!headers.has("Content-Type")) {
                            headers.set("Content-Type", "application/octet-stream");
                          }
                          var body = xhr.response || new ArrayBuffer(0);
                          if (!headers.has("Content-Length") && body && typeof body.byteLength === "number") {
                            headers.set("Content-Length", String(body.byteLength));
                          }
                          resolve(new Response(body, {
                            status: 200,
                            statusText: "OK",
                            headers: headers
                          }));
                        } else {
                          reject(new Error("HTTP " + xhr.status + " Unable to load " + url));
                        }
                      };
                      xhr.onerror = function() {
                        reject(new Error("0 Unable to load " + url));
                      };
                      xhr.onabort = function() {
                        reject(new Error("Aborted loading " + url));
                      };
                      xhr.send();
                    } catch (e) {
                      reject(e);
                    }
                  });
                }
                return origFetch.call(this, input, init);
              };
            }
          } catch (e) {}
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    /// 旧 Spine 4.0 在 loading logo 尚未创建时直接 dispose()，会先释放着色器，
    /// 再因 null.dispose() 中断播放器清理，下一帧即向 WebGL 传入已清空的 program。
    /// 仅替换已知的无空值检查实现；资源与作者脚本不落盘修改，也不吞 WebGL 错误。
    private static let spineLifecycleCompatScript = WKUserScript(
        source: """
        (function() {
          var patched = new WeakSet();
          function patchRuntime(runtime) {
            if (!runtime || !runtime.SpinePlayer || !runtime.LoadingScreen) return;
            var proto = runtime.LoadingScreen.prototype;
            if (!proto || patched.has(proto) || typeof proto.dispose !== 'function') return;
            var source = Function.prototype.toString.call(proto.dispose).replace(/\\s+/g, '');
            if (source !== 'dispose(){this.logo.dispose();this.spinner.dispose();}'
              && source !== 'function(){this.logo.dispose();this.spinner.dispose();}') return;
            proto.dispose = function() {
              if (this.logo) this.logo.dispose();
              if (this.spinner) this.spinner.dispose();
            };
            patched.add(proto);
          }
          function install() {
            patchRuntime(window.spine);
            patchRuntime(window.spine40);
            patchRuntime(window.spine41);
          }
          window.__wxInstallSpineLifecycleCompat = install;
          // 外部 runtime 执行后、后续 main.js / 用户属性切换角色之前完成修补。
          document.addEventListener('load', function(event) {
            if (event.target && event.target.tagName === 'SCRIPT') install();
          }, true);
          document.addEventListener('DOMContentLoaded', install, { once: true });
          install();
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    /// 生成 document-start 用户属性 shim：拦截页面对
    /// `window.wallpaperPropertyListener` 的赋值，在页面 init() 定义监听器的
    /// 同一同步上下文里先应用 pending 属性，确保 init 期读取的属性已就位。
    /// 页面未定义监听器时 shim 无副作用；didFinish 的 bootstrap 仍保留作兜底。
    static func makePropertyListenerShimUserScript(propertiesJSON: String) -> WKUserScript? {
        guard let data = propertiesJSON.data(using: .utf8) else { return nil }
        let encoded = data.base64EncodedString()
        let source = """
        (function(){
          try {
            var __propsJSON = atob("\(encoded)");
            Object.defineProperty(window, 'wallpaperPropertyListener', {
              configurable: true,
              enumerable: true,
              get: function() { return window.__wxPendingListener || null; },
              set: function(v) {
                window.__wxPendingListener = v;
                try {
                  var props = JSON.parse(__propsJSON);
                  if (typeof window.__wxInstallSpineLifecycleCompat === 'function') {
                    window.__wxInstallSpineLifecycleCompat();
                  }
                  if (v && typeof v.applyUserProperties === 'function') {
                    v.applyUserProperties(props);
                  }
                } catch(e) {}
              }
            });
          } catch(e) {}
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    /// 鼠标事件桥：Swift 侧通过全局事件监听捕获鼠标，再经 JS 注入模拟进 WebView。
    /// 解决 macOS Finder 桌面图标层遮挡 desktopWindow 层级窗口导致点击/移动无法到达 WKWebView 的问题。
    private static let mouseEventBridgeScript = WKUserScript(
        source: """
        (function() {
          if (!window.__wxEventLog) {
            window.__wxEventLog = [];
            ['pointerdown','mousedown','mouseup','click'].forEach(function(t) {
              document.addEventListener(t, function(e) {
                var el = e.target;
                window.__wxEventLog.push(t + '|' + (e.isTrusted ? 'T' : 'S') + '|' + ((el && (el.id || el.className)) || '?') + '|' + Math.round(e.clientX) + ',' + Math.round(e.clientY));
                if (window.__wxEventLog.length > 80) window.__wxEventLog.shift();
              }, true);
            });
          }
          // 命中兼容层：runtime5 导出包把姿势卡美术挂在 camera 骨骼上，比 interaction
          // JSON 热区低约 50px（实测美术 y135–230 vs 热区 y80–192）；卡片点亮期间倒立
          // 角色的大热区仍启用并罩住卡片下半截，裸 hitCfg 会把下半截点击判给角色。
          // 不改工坊包：卡片启用时，桥合成事件在卡片屏幕带（热区+下方 64px）内强制
          // 钳进卡片热区；真实光标事件只读坐标不改写。页面 API 缺失时原样放行。
          var wxClampMemo = null;
          function wxCardClampY(x, y, isDown) {
            var why = '';
            var oy = y;
            try {
              if (!isDown && wxClampMemo && Math.hypot(x - wxClampMemo.x, y - wxClampMemo.y) < 16) {
                why = 'memo'; y = wxClampMemo.ny;
              } else {
                var rt = window.__rt5;
                if (!rt || !rt.touch || !rt.hitTest || !rt.quad) { why = 'noapi'; }
                else {
                  var ts = rt.touch(), best = null, bestD = 1e9;
                  for (var i = 0; i < ts.length; i++) {
                    var t = ts[i];
                    if (!t.enabled || t.sName !== 'click7' || t.changerole || t.drag) continue;
                    var q = rt.quad(t.index);
                    if (!q || q.length !== 4) continue;
                    var x0 = 1e9, x1 = -1e9, y0 = 1e9, y1 = -1e9;
                    for (var k = 0; k < 4; k++) {
                      x0 = Math.min(x0, q[k].x); x1 = Math.max(x1, q[k].x);
                      y0 = Math.min(y0, q[k].y); y1 = Math.max(y1, q[k].y);
                    }
                    if (x < x0 - 2 || x > x1 + 2 || y < y0 || y > y1 + 64) continue;
                    var d = Math.abs(y - y1);
                    if (d < bestD) { bestD = d; best = { y0: y0, y1: y1 }; }
                  }
                  if (!best) { why = 'nobest'; }
                  else {
                    var ny = Math.min(Math.max(y, best.y0 + 10), best.y1 - 10);
                    if (rt.hitTest(x, ny) === null) { why = 'nohit'; }
                    else { why = 'clamp'; y = ny; }
                  }
                }
              }
            } catch (e) { why = 'err:' + e; }
            if (isDown) wxClampMemo = (why === 'clamp') ? { x: x, y: oy, ny: y } : null;
            (window.__wxClampLog = window.__wxClampLog || []).push([Math.round(x), Math.round(y), why]);
            if (window.__wxClampLog.length > 20) window.__wxClampLog.shift();
            return y;
          }
          if (window.__wxMouseBridge) return;
          window.__wxMouseBridge = {
            lastDownTarget: null,
            cancel: function() { this.lastDownTarget = null; },
            probe: function(x, y) { this.dispatch('mousedown', x, y, 0, 0, 0); this.dispatch('mouseup', x, y, 0, 0, 0); },
            dispatch: function(type, x, y, button, deltaX, deltaY) {
              if (type === 'mousedown') y = wxCardClampY(x, y, true);
              else if (type === 'mouseup') y = wxCardClampY(x, y, false);
              var el = document.elementFromPoint(x, y);
              if (!el) el = document.documentElement;
              if (type === 'wheel') {
                var event = new WheelEvent('wheel', {
                  clientX: x, clientY: y,
                  deltaX: deltaX || 0, deltaY: deltaY || 0,
                  bubbles: true, cancelable: true, view: window
                });
                el.dispatchEvent(event);
                return;
              }
              var mouseInit = {
                clientX: x,
                clientY: y,
                screenX: x,
                screenY: y,
                bubbles: true,
                cancelable: true,
                button: button || 0,
                buttons: type === 'mouseup' ? 0 : 1,
                view: window
              };
              var pointerMap = {
                mousemove: 'pointermove',
                mousedown: 'pointerdown',
                mouseup: 'pointerup'
              };
              var pointerType = pointerMap[type];
              if (pointerType && typeof PointerEvent === 'function') {
                var pointerEvent = new PointerEvent(pointerType, Object.assign({}, mouseInit, {
                  pointerId: 1,
                  pointerType: 'mouse',
                  isPrimary: true,
                  width: 1,
                  height: 1,
                  pressure: type === 'mouseup' ? 0 : (type === 'mousedown' ? 0.5 : 0),
                  tangentialPressure: 0,
                  tiltX: 0,
                  tiltY: 0,
                  twist: 0
                }));
                el.dispatchEvent(pointerEvent);
              }
              var event = new MouseEvent(type, mouseInit);
              el.dispatchEvent(event);
              window.__wxLastMouseTarget = (el.id || el.className || el.tagName) + '@' + Math.round(x) + ',' + Math.round(y);
              if (type === 'mousedown') { this.lastDownTarget = el; }
              if (type === 'mouseup' && this.lastDownTarget) {
                // click 派发到 mousedown 的目标：真实光标在 down/up 之间移动时
                // mouseup 的 elementFromPoint 会落在别的元素上，旧实现把 click
                // 派发到 up 元素导致按钮的 click 监听器永远收不到事件。
                var downRect = this.lastDownTarget.getBoundingClientRect();
                var clickEvent = new MouseEvent('click', {
                  clientX: downRect.left + downRect.width / 2,
                  clientY: downRect.top + downRect.height / 2,
                  bubbles: true, cancelable: true,
                  button: button || 0, view: window
                });
                this.lastDownTarget.dispatchEvent(clickEvent);
                this.lastDownTarget = null;
              }
            }
          };
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    /// Page scripts can request frames at the display's refresh rate (144 Hz here).
    /// Keep a single native rAF pending and deliver callbacks at the configured rate.
    /// This preserves callback timestamps and cancelAnimationFrame semantics while
    /// leaving offline baking's virtual clock untouched.
    private static func liveFrameRateScript(fps: Int) -> WKUserScript {
        let limit = max(60, min(240, fps))
        return WKUserScript(
            source: """
            (function() {
              var interval = 1000 / \(limit);
              var nativeRequest = window.requestAnimationFrame.bind(window);
              var pending = new Map();
              var nextId = 1;
              var scheduled = false;
              var nextDue = 0;
              var paused = !!window.__waifuxPagePaused;
              function schedule() {
                if (paused || scheduled || !pending.size) return;
                scheduled = true;
                nativeRequest(pump);
              }
              function pump(timestamp) {
                scheduled = false;
                if (paused || !pending.size) return;
                if (timestamp + 0.5 < nextDue) { schedule(); return; }
                nextDue = timestamp - nextDue > interval ? timestamp + interval : nextDue + interval;
                var callbacks = Array.from(pending.entries());
                for (var i = 0; i < callbacks.length; i++) {
                  var id = callbacks[i][0];
                  if (!pending.has(id)) continue;
                  pending.delete(id);
                  try { callbacks[i][1].call(window, timestamp); } catch (error) {
                    setTimeout(function() { throw error; }, 0);
                  }
                }
                schedule();
              }
              window.__waifuxSetAnimationPaused = function(flag) {
                var next = !!flag;
                if (paused === next) return;
                paused = next;
                if (!paused) {
                  nextDue = 0;
                  schedule();
                }
              };
              window.requestAnimationFrame = function(callback) {
                if (typeof callback !== 'function') throw new TypeError('Callback must be a function');
                var id = nextId++;
                pending.set(id, callback);
                schedule();
                return id;
              };
              window.cancelAnimationFrame = function(id) { pending.delete(id); };
            })();
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }

    /// WebGL players commonly size their drawing buffer from devicePixelRatio.
    /// Override only the page-visible value, leaving WKWebView layout unchanged.
    private static func liveRenderScaleScript(percent: Int) -> WKUserScript {
        let scale = max(50, min(100, percent))
        return WKUserScript(
            source: """
            (function() {
              try {
                var nativeRatio = window.devicePixelRatio || 1;
                var scaledRatio = nativeRatio * \(scale) / 100;
                Object.defineProperty(window, 'devicePixelRatio', {
                  configurable: true,
                  get: function() { return scaledRatio; }
                });
              } catch (error) {}
            })();
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }

    /// 虚拟本地墙钟注入：覆盖 `window.Date` 构造器与 `Date.now()`，使 Web 壁纸在烘焙或探测时
    /// 读取到指定 `HH:MM` 本地时间，同时保持加载后的相对时间流逝（不破坏依赖 `Date.now()` 增量的动画）。
    private static func makeWallClockOverrideUserScript(minuteOfDay: Int) -> WKUserScript {
        let normalized = ((minuteOfDay % 1440) + 1440) % 1440
        let hour = normalized / 60
        let minute = normalized % 60
        return WKUserScript(
            source: """
            (function() {
              'use strict';
              if (window.__wxWallClockOverrideApplied) return;
              window.__wxWallClockOverrideApplied = true;
              try {
                var RealDate = window.Date;
                var bootRealNow = RealDate.now();
                var baseLocal = new RealDate(bootRealNow);
                baseLocal.setHours(\(hour), \(minute), 0, 0);
                var baseEpoch = baseLocal.getTime();
                function virtualNow() {
                  return baseEpoch + (RealDate.now() - bootRealNow);
                }
                function OverriddenDate() {
                  if (!(this instanceof OverriddenDate)) {
                    return new RealDate(virtualNow()).toString();
                  }
                  if (arguments.length === 0) {
                    return new RealDate(virtualNow());
                  }
                  if (arguments.length === 1) {
                    return new RealDate(arguments[0]);
                  }
                  var args = Array.prototype.slice.call(arguments);
                  return new (Function.prototype.bind.apply(RealDate, [null].concat(args)))();
                }
                OverriddenDate.prototype = RealDate.prototype;
                if (typeof Object.setPrototypeOf === 'function') {
                  Object.setPrototypeOf(OverriddenDate, RealDate);
                }
                OverriddenDate.now = virtualNow;
                OverriddenDate.parse = RealDate.parse ? RealDate.parse.bind(RealDate) : undefined;
                OverriddenDate.UTC = RealDate.UTC ? RealDate.UTC.bind(RealDate) : undefined;
                window.Date = OverriddenDate;
              } catch (e) {}
            })();
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }

    /// Offline bake 虚拟时钟：把动画时间与墙钟解耦。
    ///
    /// 关键：Spine 等用 **rAF 回调参数 timestamp**（不是 performance.now）算 delta。
    /// 因此 documentStart 即包装 rAF：仍走浏览器调度，但回调拿到的是虚拟 contentMs。
    /// - setContentTime 推进 contentMs 后，下一次真实 rAF 看到非零 dt → 动画前进一步
    /// - 抓帧等待期间 contentMs 不变 → 多次 rAF 的 dt=0 → 动画冻结，不会超速
    /// - 同时对齐 performance.now / Date.now / timer / media
    private static let offlineBakeClockScript = WKUserScript(
        source: """
        (function() {
          'use strict';
          if (window.__wxBakeClock) return;
          var contentMs = 0;
          var startMs = 0;
          /// Real wall epoch ms corresponding to contentMs==startMs (Date.now must stay epoch-based).
          var epochAtStart = 0;
          var running = false;
          var timerId = 1;
          var timers = Object.create(null);
          var origRAF = window.requestAnimationFrame ? window.requestAnimationFrame.bind(window) : null;
          var origCAF = window.cancelAnimationFrame ? window.cancelAnimationFrame.bind(window) : null;
          var origSTO = window.setTimeout.bind(window);
          var origCTO = window.clearTimeout.bind(window);
          var origDateNow = Date.now.bind(Date);
          var origPerfNow = (window.performance && performance.now)
            ? performance.now.bind(performance) : function() { return origDateNow(); };
          var videoTargets = typeof WeakMap === 'function' ? new WeakMap() : null;

          function nowMs() {
            return running ? contentMs : origPerfNow();
          }

          function epochNowMs() {
            return running ? (epochAtStart + (contentMs - startMs)) : origDateNow();
          }

          function flushTimers() {
            var ids = Object.keys(timers);
            for (var i = 0; i < ids.length; i++) {
              var id = ids[i];
              var t = timers[id];
              if (!t) continue;
              if (contentMs + 1e-6 < t.fireAt) continue;
              try { t.fn.apply(null, t.args || []); } catch (e) {}
              if (t.interval > 0) {
                t.fireAt = contentMs + t.interval;
                while (t.fireAt <= contentMs) t.fireAt += t.interval;
              } else {
                delete timers[id];
              }
            }
          }

          function waitForVideoFrame(el) {
            return new Promise(function(resolve) {
              var finished = false;
              var timeout = origSTO(finish, 800);
              function finish() {
                if (finished) return;
                finished = true;
                try { origCTO(timeout); } catch (e) {}
                resolve();
              }
              try {
                if (typeof el.requestVideoFrameCallback === 'function') {
                  el.requestVideoFrameCallback(function() { finish(); });
                  return;
                }
              } catch (e) {}
              if (origRAF) {
                origRAF(function() { finish(); });
              } else {
                origSTO(finish, 0);
              }
            });
          }

          function seekVideo(el, target) {
            return new Promise(function(resolve) {
              var finished = false;
              var timeout = origSTO(finish, 1200);
              function finish() {
                if (finished) return;
                finished = true;
                try { origCTO(timeout); } catch (e) {}
                try { el.removeEventListener('seeked', onSeeked); } catch (e) {}
                waitForVideoFrame(el).then(resolve, resolve);
              }
              function onSeeked() { finish(); }
              try {
                el.pause();
                if (!isFinite(el.duration) || el.duration <= 0) {
                  resolve();
                  return;
                }
                if (isFinite(el.currentTime)
                    && Math.abs(el.currentTime - target) <= 0.0005
                    && !el.seeking) {
                  finish();
                  return;
                }
                el.addEventListener('seeked', onSeeked, { once: true });
                el.currentTime = target;
                if (!el.seeking
                    && isFinite(el.currentTime)
                    && Math.abs(el.currentTime - target) <= 0.0005) {
                  finish();
                }
              } catch (e) {
                resolve();
              }
            });
          }

          function lastVideoTarget(el) {
            try {
              return videoTargets ? videoTargets.get(el) : el.__wxBakeLastTarget;
            } catch (e) {
              return undefined;
            }
          }

          function rememberVideoTarget(el, target) {
            try {
              if (videoTargets) videoTargets.set(el, target);
              else el.__wxBakeLastTarget = target;
            } catch (e) {}
          }

          function playVideoUntil(el, target) {
            return new Promise(function(resolve) {
              var finished = false;
              var timeout = origSTO(finish, 1800);
              function finish() {
                if (finished) return;
                finished = true;
                try { origCTO(timeout); } catch (e) {}
                try { el.pause(); } catch (e) {}
                rememberVideoTarget(el, target);
                waitForVideoFrame(el).then(resolve, resolve);
              }
              function poll() {
                if (finished) return;
                try {
                  if (isFinite(el.currentTime) && el.currentTime + 0.0005 >= target) {
                    finish();
                    return;
                  }
                } catch (e) {}
                if (origRAF) origRAF(poll);
                else origSTO(poll, 8);
              }
              try {
                el.playbackRate = 1;
                var p = el.play();
                if (p && typeof p.catch === 'function') p.catch(function(){});
              } catch (e) {}
              poll();
            });
          }

          function synchronizeVideo(el, target) {
            var prior = lastVideoTarget(el);
            var current = NaN;
            try { current = el.currentTime; } catch (e) {}
            // Seek only for the first capture, a loop/source reset, or a large drift.
            // Every regular next frame stays on the decoder's sequential playback path.
            var needsSeek = !isFinite(prior)
              || target + 0.001 < prior
              || !isFinite(current)
              || Math.abs(current - prior) > 0.12;
            if (needsSeek) {
              return seekVideo(el, target).then(function() {
                rememberVideoTarget(el, target);
              });
            }
            return playVideoUntil(el, target);
          }

          function syncMedia() {
            var sec = (contentMs - startMs) / 1000.0;
            var waits = [];
            try {
              var nodes = document.querySelectorAll('video,audio');
              for (var i = 0; i < nodes.length; i++) {
                var el = nodes[i];
                try {
                  var target = (isFinite(el.duration) && el.duration > 0)
                    ? sec % el.duration
                    : sec;
                  if (el.tagName === 'VIDEO') {
                    waits.push(synchronizeVideo(el, target));
                  } else {
                    el.pause();
                    if (!isFinite(el.currentTime) || Math.abs(el.currentTime - target) > 0.0005) {
                      el.currentTime = target;
                    }
                  }
                } catch (e) {}
              }
            } catch (e) {}
            return Promise.all(waits);
          }

          // Always wrap rAF so bake mode can inject virtual timestamps.
          // Before enable: pass browser timestamp through. After: pass contentMs.
          if (origRAF) {
            window.requestAnimationFrame = function(cb) {
              return origRAF(function(realT) {
                var t = running ? contentMs : realT;
                try { cb(t); } catch (e) {}
              });
            };
          }
          if (origCAF) {
            window.cancelAnimationFrame = function(id) {
              try { origCAF(id); } catch (e) {}
            };
          }

          window.__wxBakeClock = {
            enable: function() {
              if (running) return true;
              // Freeze content timeline at current wall time; subsequent setContentTime advances both.
              contentMs = origPerfNow();
              startMs = contentMs;
              epochAtStart = origDateNow();
              running = true;
              try {
                if (window.performance && typeof Object.defineProperty === 'function') {
                  Object.defineProperty(window.performance, 'now', {
                    configurable: true,
                    writable: true,
                    value: function() { return nowMs(); }
                  });
                }
              } catch (e) {
                try { performance.now = function() { return nowMs(); }; } catch (e2) {}
              }
              // Spine TimeKeeper uses Date.now()/1e3 — must remain epoch milliseconds.
              try { Date.now = function() { return Math.floor(epochNowMs()); }; } catch (e) {}
              window.setTimeout = function(fn, delay) {
                var id = timerId++;
                var ms = (typeof delay === 'number' && isFinite(delay)) ? Math.max(0, delay) : 0;
                var args = [].slice.call(arguments, 2);
                timers[id] = { fn: fn, fireAt: contentMs + ms, interval: 0, args: args };
                return id;
              };
              window.clearTimeout = function(id) { delete timers[id]; };
              window.setInterval = function(fn, delay) {
                var id = timerId++;
                var ms = (typeof delay === 'number' && isFinite(delay) && delay > 0) ? delay : 1;
                var args = [].slice.call(arguments, 2);
                timers[id] = { fn: fn, fireAt: contentMs + ms, interval: ms, args: args };
                return id;
              };
              window.clearInterval = function(id) { delete timers[id]; };
              return true;
            },
            /// Absolute content timeline offset from enable (ms). Frame N → N * (1000/fps).
            setContentTime: function(ms) {
              if (!running) this.enable();
              var offset = Math.max(0, Number(ms) || 0);
              contentMs = startMs + offset;
              flushTimers();
              return syncMedia().then(function() {
                return contentMs - startMs;
              }, function() {
                return contentMs - startMs;
              });
            },
            /// Wait for `count` real animation frames after time advance (lets Spine/WebGL paint).
            afterFrames: function(count, token) {
              count = Math.max(1, count | 0);
              return new Promise(function(resolve) {
                if (!origRAF) {
                  origSTO(function() { resolve(token || 0); }, 16);
                  return;
                }
                var left = count;
                function step() {
                  left -= 1;
                  if (left <= 0) {
                    resolve(token || 0);
                    return;
                  }
                  origRAF(step);
                }
                origRAF(step);
              });
            },
            /// Completes only after media seek and the requested real paints. Native polls
            /// `lastReadyToken` because WKWebView does not consistently await Promises.
            advanceAndPaint: function(ms, count, token) {
              var self = this;
              return Promise.resolve(self.setContentTime(ms))
                .then(function() {
                  return self.afterFrames(count, token);
                })
                .then(function() {
                  self.lastReadyToken = String(token || '');
                  return true;
                }, function() {
                  self.lastReadyToken = String(token || '');
                  return false;
                });
            },
            /// Probe the active video cadence before the virtual clock freezes media.
            probeMediaFrameRate: function() {
              return new Promise(function(resolve) {
                var videos = [];
                try {
                  videos = Array.prototype.slice.call(document.querySelectorAll('video'))
                    .filter(function(el) {
                      return el.readyState >= 2 && isFinite(el.duration) && el.duration > 0;
                    })
                    .sort(function(a, b) {
                      var scoreA = (a.paused ? 0 : 1000000) + a.videoWidth * a.videoHeight;
                      var scoreB = (b.paused ? 0 : 1000000) + b.videoWidth * b.videoHeight;
                      return scoreB - scoreA;
                    });
                } catch (e) {}
                var video = videos[0];
                if (!video || typeof video.requestVideoFrameCallback !== 'function') {
                  resolve(null);
                  return;
                }

                var done = false;
                var first = null;
                var last = null;
                var timeout = origSTO(function() { finish(null); }, 2200);
                function finish(rate) {
                  if (done) return;
                  done = true;
                  try { origCTO(timeout); } catch (e) {}
                  resolve(rate);
                }
                function sample(_, metadata) {
                  if (done) return;
                  var mediaTime = Number(metadata && metadata.mediaTime);
                  var presented = Number(metadata && metadata.presentedFrames);
                  if (isFinite(mediaTime) && isFinite(presented)) {
                    if (!first) first = { mediaTime: mediaTime, presented: presented };
                    last = { mediaTime: mediaTime, presented: presented };
                    var dt = last.mediaTime - first.mediaTime;
                    var frames = last.presented - first.presented;
                    if (dt >= 0.45 && frames >= 12) {
                      var rate = frames / dt;
                      finish(isFinite(rate) && rate >= 10 ? rate : null);
                      return;
                    }
                  }
                  try { video.requestVideoFrameCallback(sample); } catch (e) { finish(null); }
                }
                try {
                  if (video.paused) {
                    var p = video.play();
                    if (p && typeof p.catch === 'function') p.catch(function(){});
                  }
                  video.requestVideoFrameCallback(sample);
                } catch (e) {
                  finish(null);
                }
              });
            },
            lastReadyToken: '',
            getContentTime: function() { return contentMs - startMs; },
            isEnabled: function() { return running; }
          };
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    /// Offline bake must never route Web audio to the user's output device. The companion
    /// capture script taps media-element PCM before the zero-output processor branch.
    private static let offlineBakeAudioSilenceStateScript = WKUserScript(
        source: """
        (function() {
          window.__waifuxAudioMuted = true;
          window.__waifuxAudioVolume = 1.0;
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    /// Records media-element audio into a Web Audio stream that has no hardware output.
    /// After bake, WebKit decodes the recorded Blob back to PCM for the native AAC writer.
    /// MediaRecorder pause/resume excludes the slow snapshot intervals from the audio timeline.
    private static let offlineBakeAudioCaptureScript = WKUserScript(
        source: """
        (function() {
          'use strict';
          if (window.__wxBakeAudio) return;

          var context = null;
          var streamDestination = null;
          var recorder = null;
          var recorderChunks = [];
          var captureEnabled = false;
          var observer = null;
          var installed = false;
          var originalPlay = null;
          var originalPause = null;
          var attachedMediaCount = 0;
          var failedMediaCount = 0;
          var realSetTimeout = window.setTimeout.bind(window);

          function post(message) {
            try {
              var bridge = window.webkit && window.webkit.messageHandlers
                && window.webkit.messageHandlers.waifuxOfflineBakeAudio;
              if (bridge && typeof bridge.postMessage === 'function') bridge.postMessage(message);
            } catch (e) {}
          }

          function postPCM(buffer) {
            try {
              var frames = buffer.length | 0;
              if (frames <= 0) return;
              var left = buffer.getChannelData(0);
              var right = buffer.numberOfChannels > 1 ? buffer.getChannelData(1) : left;
              var packetFrames = 16384;
              for (var start = 0; start < frames; start += packetFrames) {
                var count = Math.min(packetFrames, frames - start);
                var bytes = new Uint8Array(count * 4);
                var view = new DataView(bytes.buffer);
                for (var i = 0; i < count; i++) {
                  var l = Math.max(-1, Math.min(1, Number(left[start + i]) || 0));
                  var r = Math.max(-1, Math.min(1, Number(right[start + i]) || 0));
                  view.setInt16(i * 4, l < 0 ? Math.round(l * 32768) : Math.round(l * 32767), true);
                  view.setInt16(i * 4 + 2, r < 0 ? Math.round(r * 32768) : Math.round(r * 32767), true);
                }
                var binary = '';
                var stringChunk = 0x8000;
                for (var offset = 0; offset < bytes.length; offset += stringChunk) {
                  binary += String.fromCharCode.apply(
                    null,
                    bytes.subarray(offset, Math.min(bytes.length, offset + stringChunk))
                  );
                }
                post({
                  type: 'pcm',
                  sampleRate: Number(buffer.sampleRate) || 48000,
                  channels: 2,
                  data: btoa(binary)
                });
              }
            } catch (e) {}
          }

          function ensureContext() {
            if (context) return context;
            var Ctor = window.__waifuxOriginalAudioContext
              || window.AudioContext || window.webkitAudioContext;
            if (!Ctor) return null;
            try {
              context = new Ctor({ sampleRate: 48000 });
            } catch (e) {
              try { context = new Ctor(); } catch (e2) { context = null; }
            }
            if (!context) return null;

            try {
              streamDestination = context.createMediaStreamDestination();
            } catch (e) {
              context = null;
              streamDestination = null;
              return null;
            }
            return context;
          }

          function ensureRecorder() {
            var ctx = ensureContext();
            if (!ctx || !streamDestination || typeof MediaRecorder !== 'function') return null;
            if (recorder) return recorder;
            try {
              recorder = new MediaRecorder(streamDestination.stream);
              recorder.addEventListener('dataavailable', function(event) {
                if (event.data && event.data.size > 0) recorderChunks.push(event.data);
              });
              recorder.addEventListener('stop', function() {
                var blob = new Blob(recorderChunks, {
                  type: recorder.mimeType || 'audio/webm'
                });
                recorderChunks = [];
                if (!blob || blob.size <= 0) {
                  post({ type: 'end', sampleRate: Number(ctx.sampleRate) || 48000, channels: 2 });
                  return;
                }
                blob.arrayBuffer()
                  .then(function(bytes) {
                    var DecodeCtor = window.__waifuxOriginalAudioContext
                      || window.AudioContext || window.webkitAudioContext;
                    var decoder = new DecodeCtor({ sampleRate: 48000 });
                    return decoder.decodeAudioData(bytes).then(function(buffer) {
                      try { if (decoder && decoder.close) decoder.close(); } catch (e) {}
                      return buffer;
                    }, function(error) {
                      try { if (decoder && decoder.close) decoder.close(); } catch (e) {}
                      throw error;
                    });
                  })
                  .then(function(buffer) {
                    postPCM(buffer);
                    post({
                      type: 'end',
                      sampleRate: Number(buffer.sampleRate) || 48000,
                      channels: 2
                    });
                  })
                  .catch(function() {
                    post({ type: 'end', sampleRate: Number(ctx.sampleRate) || 48000, channels: 2 });
                  });
              });
            } catch (e) {
              recorder = null;
            }
            return recorder;
          }

          function anyMediaPlaying() {
            try {
              return Array.prototype.some.call(
                document.querySelectorAll('video,audio'),
                function(el) { return !!el.__wxBakeAudioSource && !el.paused; }
              );
            } catch (e) {
              return false;
            }
          }

          function updateRecorderState() {
            if (!captureEnabled) return;
            var activeRecorder = ensureRecorder();
            if (!activeRecorder) return;
            var shouldRecord = anyMediaPlaying();
            try {
              if (shouldRecord && activeRecorder.state === 'inactive') {
                activeRecorder.start();
              } else if (shouldRecord && activeRecorder.state === 'paused') {
                activeRecorder.resume();
              } else if (!shouldRecord && activeRecorder.state === 'recording') {
                activeRecorder.pause();
              }
            } catch (e) {}
          }

          function attachMediaElement(el) {
            if (!el || el.__wxBakeAudioSource) return;
            var ctx = ensureContext();
            if (!ctx || !streamDestination) {
              try { el.muted = true; } catch (e) {}
              return;
            }
            try {
              var source = ctx.createMediaElementSource(el);
              source.connect(streamDestination);
              Object.defineProperty(el, '__wxBakeAudioSource', {
                value: source, configurable: false
              });
              attachedMediaCount += 1;
              el.addEventListener('play', function() { realSetTimeout(updateRecorderState, 0); });
              el.addEventListener('pause', function() { realSetTimeout(updateRecorderState, 0); });
              el.addEventListener('ended', function() { realSetTimeout(updateRecorderState, 0); });
            } catch (e) {
              // A page may already own this media element's source node. Silence it rather
              // than risking speaker leakage; the bake remains valid but has no PCM for it.
              try { el.muted = true; } catch (e2) {}
              failedMediaCount += 1;
            }
          }

          function attachTree(root) {
            try {
              if (root && root instanceof HTMLMediaElement) attachMediaElement(root);
              var nodes = root && root.querySelectorAll
                ? root.querySelectorAll('video,audio') : document.querySelectorAll('video,audio');
              for (var i = 0; nodes && i < nodes.length; i++) attachMediaElement(nodes[i]);
            } catch (e) {}
          }

          function install() {
            if (installed) return;
            installed = true;
            originalPlay = HTMLMediaElement.prototype.play;
            originalPause = HTMLMediaElement.prototype.pause;
            HTMLMediaElement.prototype.play = function() {
              attachMediaElement(this);
              var ctx = ensureContext();
              try {
                if (ctx && ctx.state === 'suspended') {
                  var p = ctx.resume();
                  if (p && typeof p.catch === 'function') p.catch(function(){});
                }
              } catch (e) {}
              var result = originalPlay.apply(this, arguments);
              realSetTimeout(updateRecorderState, 0);
              return result;
            };
            HTMLMediaElement.prototype.pause = function() {
              var result = originalPause.apply(this, arguments);
              realSetTimeout(updateRecorderState, 0);
              return result;
            };

            var srcDesc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
            if (srcDesc && srcDesc.set) {
              Object.defineProperty(HTMLMediaElement.prototype, 'src', {
                get: srcDesc.get,
                set: function(value) {
                  srcDesc.set.call(this, value);
                  attachMediaElement(this);
                },
                configurable: true
              });
            }

            var originalSetAttribute = Element.prototype.setAttribute;
            Element.prototype.setAttribute = function(name, value) {
              var result = originalSetAttribute.apply(this, arguments);
              if (this instanceof HTMLMediaElement && String(name).toLowerCase() === 'src') {
                attachMediaElement(this);
              }
              return result;
            };

            function beginObservation() {
              attachTree(document);
              try {
                observer = new MutationObserver(function(records) {
                  for (var i = 0; i < records.length; i++) {
                    for (var j = 0; j < records[i].addedNodes.length; j++) {
                      attachTree(records[i].addedNodes[j]);
                    }
                  }
                });
                observer.observe(document.documentElement || document, { childList: true, subtree: true });
              } catch (e) {}
            }
            if (document.readyState === 'loading') {
              document.addEventListener('DOMContentLoaded', beginObservation, { once: true });
            } else {
              beginObservation();
            }
          }

          window.__wxBakeAudio = {
            isOfflineBake: true,
            prepare: function() {
              install();
              attachTree(document);
              var ctx = ensureContext();
              try {
                if (ctx && ctx.state === 'suspended') {
                  var p = ctx.resume();
                  if (p && typeof p.catch === 'function') p.catch(function(){});
                }
              } catch (e) {}
              return ctx ? (Number(ctx.sampleRate) || 48000) : 48000;
            },
            start: function() {
              var rate = this.prepare();
              captureEnabled = true;
              updateRecorderState();
              post({ type: 'start', sampleRate: rate, channels: 2 });
              try {
                var media = Array.prototype.slice.call(document.querySelectorAll('video,audio')).map(function(el) {
                  return {
                    id: String(el.id || ''),
                    muted: !!el.muted,
                    volume: Number(el.volume || 0),
                    readyState: Number(el.readyState || 0),
                    attached: !!el.__wxBakeAudioSource
                  };
                });
                post({
                  type: 'debug',
                  attachedMediaCount: attachedMediaCount,
                  failedMediaCount: failedMediaCount,
                  mediaJSON: JSON.stringify(media)
                });
              } catch (e) {}
              return rate;
            },
            stop: function() {
              captureEnabled = false;
              try {
                if (recorder && recorder.state !== 'inactive') {
                  recorder.stop();
                } else {
                  post({
                    type: 'end',
                    sampleRate: context ? (Number(context.sampleRate) || 48000) : 48000,
                    channels: 2
                  });
                }
              } catch (e) {
                post({
                  type: 'end',
                  sampleRate: context ? (Number(context.sampleRate) || 48000) : 48000,
                  channels: 2
                });
              }
              return true;
            }
          };

          install();
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    /// Silences physical HTML media output from document start, while preserving the media
    /// element's original muted state and volume for native-side audio mux planning.
    private static let offlineBakeSilentMediaScript = WKUserScript(
        source: """
        (function() {
          'use strict';
          if (window.__wxBakeSilentMediaInstalled) return;
          window.__wxBakeSilentMediaInstalled = true;

          function silence(el) {
            try {
              if (typeof el.__wxBakeOriginalMuted !== 'boolean') {
                el.__wxBakeOriginalMuted = !!el.muted;
              }
              el.defaultMuted = true;
              el.muted = true;
            } catch (e) {}
          }

          function silenceAll() {
            try { document.querySelectorAll('video,audio').forEach(silence); } catch (e) {}
          }

          var originalPlay = HTMLMediaElement.prototype.play;
          HTMLMediaElement.prototype.play = function() {
            silence(this);
            return originalPlay.apply(this, arguments);
          };

          var srcDesc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
          if (srcDesc && srcDesc.set) {
            Object.defineProperty(HTMLMediaElement.prototype, 'src', {
              get: srcDesc.get,
              set: function(value) {
                srcDesc.set.call(this, value);
                silence(this);
              },
              configurable: true
            });
          }

          function observe() {
            silenceAll();
            try {
              var observer = new MutationObserver(silenceAll);
              observer.observe(document.documentElement || document, { childList: true, subtree: true });
            } catch (e) {}
          }
          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', observe, { once: true });
          } else {
            observe();
          }
          window.__wxBakeSilenceAllMedia = silenceAll;
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    /// documentStart 注入：包装 AudioContext / webkitAudioContext（路由到 master GainNode）
    /// 与 HTMLMediaElement / window.Audio（追踪含游离 `new Audio()` 在内的全部媒体元素）。
    /// 静音时对纯音频元素（HTMLAudioElement）直接拦截原生 `play()` 并暂停已播实例，
    /// 避免仅靠 `_setPageMuted:` 消音时 `com.apple.WebKit.GPU` 仍拉起 CoreAudio 输出流与
    /// `coreaudiod` 音频占用断言；带 `loop` 的背景音轨记下播放意图，解除静音后恢复。
    /// `<video>` 仍允许静音播放以保画面；离线烘焙阶段放行，不干扰烘焙采音/静默管线。
    private static let audioWrapperScript = WKUserScript(
        source: """
        (function() {
            'use strict';
            if (typeof window.__waifuxAudioVolume !== 'number') {
                window.__waifuxAudioVolume = 1.0;
            }
            if (typeof window.__waifuxAudioMuted !== 'boolean') {
                // 新文档先关闭音频总闸门，直到宿主显式同步；与 ScreenState 默认值一致。
                window.__waifuxAudioMuted = true;
            }
            if (typeof window.__waifuxPagePaused !== 'boolean') {
                window.__waifuxPagePaused = false;
            }

            var wrappedRefs = [];
            var pausedAudioContexts = new WeakSet();
            var hostMutedElements = new WeakMap();
            var trackedMedia = [];
            var trackedMediaSet = new WeakSet();
            var deferredLoopAudio = new WeakSet();
            var unloadedLoopAudio = new WeakMap();
            var hasNativePlayed = new WeakSet();
            var origMediaPlay = HTMLMediaElement && HTMLMediaElement.prototype
                ? HTMLMediaElement.prototype.play : null;
            var origMediaPause = HTMLMediaElement && HTMLMediaElement.prototype
                ? HTMLMediaElement.prototype.pause : null;

            function isOfflineBake() {
                return !!(window.__wxBakeSilentMediaInstalled
                    || (window.__wxBakeAudio && window.__wxBakeAudio.isOfflineBake));
            }

            function effectiveVolume() {
                if (isOfflineBake()) {
                    return 0;
                }
                return window.__waifuxAudioMuted ? 0 : window.__waifuxAudioVolume;
            }

            function isPureAudioElement(el) {
                if (!el) return false;
                if (typeof HTMLAudioElement === 'function' && el instanceof HTMLAudioElement) {
                    return true;
                }
                return !!(el.tagName && String(el.tagName).toUpperCase() === 'AUDIO');
            }

            function trackMedia(el) {
                if (!el || trackedMediaSet.has(el)) return;
                trackedMediaSet.add(el);
                if (typeof WeakRef === 'function') {
                    trackedMedia.push(new WeakRef(el));
                }
            }

            function allTrackedMedia() {
                var out = [];
                var seen = new Set();
                try {
                    document.querySelectorAll('video,audio').forEach(function(e) {
                        trackMedia(e);
                        if (!seen.has(e)) {
                            seen.add(e);
                            out.push(e);
                        }
                    });
                } catch (_) {}
                var alive = [];
                for (var i = 0; i < trackedMedia.length; i++) {
                    var ref = trackedMedia[i];
                    var el = ref && typeof ref.deref === 'function' ? ref.deref() : null;
                    if (el) {
                        alive.push(ref);
                        if (!seen.has(el)) {
                            seen.add(el);
                            out.push(el);
                        }
                    }
                }
                trackedMedia = alive;
                return out;
            }

            function pauseElementQuietly(el) {
                try {
                    if (origMediaPause) {
                        origMediaPause.call(el);
                    } else if (typeof el.pause === 'function') {
                        el.pause();
                    }
                } catch (_) {}
            }

            function canSafelyUnloadAudioSrc(el) {
                if (!el || el.srcObject) return false;
                try {
                    if (el.querySelector && el.querySelector('source')) return false;
                } catch (_) {}
                return true;
            }

            function releaseAudioPipelineIfLoaded(el, preserveForLoopResume) {
                if (!canSafelyUnloadAudioSrc(el)) return;
                var hasLoaded = false;
                var src = '';
                try {
                    src = el.getAttribute('src') || el.currentSrc || '';
                    hasLoaded = el.readyState > 0 || !!src;
                } catch (_) {}
                if (!hasLoaded) return;
                if (preserveForLoopResume) {
                    if (!src) return;
                    if (!unloadedLoopAudio.has(el)) {
                        var t = 0;
                        try { t = Number.isFinite(el.currentTime) ? el.currentTime : 0; } catch (_) {}
                        unloadedLoopAudio.set(el, { src: src, time: t });
                    }
                }
                try {
                    el.removeAttribute('src');
                    el.load();
                    hasNativePlayed.delete(el);
                } catch (_) {}
            }

            function restoreLoopAudioIfUnloaded(el) {
                var saved = unloadedLoopAudio.get(el);
                if (!saved) return;
                unloadedLoopAudio.delete(el);
                try {
                    if (!el.getAttribute('src') && saved.src) {
                        el.setAttribute('src', saved.src);
                        if (saved.time > 0) {
                            var targetTime = saved.time;
                            el.addEventListener('loadedmetadata', function() {
                                try {
                                    if (Number.isFinite(el.duration) && targetTime < el.duration) {
                                        el.currentTime = targetTime;
                                    }
                                } catch (_) {}
                            }, { once: true });
                        }
                    }
                } catch (_) {}
            }

            function applyMediaElementPolicy(e) {
                if (!e || isOfflineBake()) return;
                try {
                    if (window.__waifuxAudioMuted) {
                        if (!hostMutedElements.has(e)) hostMutedElements.set(e, e.muted);
                        if (!e.muted || e.volume !== 0) {
                            e.muted = true;
                            e.volume = 0;
                        }
                        if (isPureAudioElement(e)) {
                            var wasPlaying = !e.paused;
                            if (wasPlaying) {
                                if (e.loop) deferredLoopAudio.add(e);
                                pauseElementQuietly(e);
                            }
                            // 仅 pause() 不会让 WebKit.GPU 释放 CoreAudio 输出流；
                            // 仅对实际进过原生 play() 的音轨执行卸载，避免误清尚未设 loop 的预加载 Audio。
                            if (hasNativePlayed.has(e)) {
                                if (!e.loop && !e.isConnected) {
                                    releaseAudioPipelineIfLoaded(e, false);
                                } else if (e.loop && (wasPlaying || deferredLoopAudio.has(e))) {
                                    releaseAudioPipelineIfLoaded(e, true);
                                }
                            }
                        }
                    } else {
                        if (hostMutedElements.has(e)) {
                            e.muted = hostMutedElements.get(e);
                            hostMutedElements.delete(e);
                        }
                        var v = window.__waifuxAudioVolume;
                        if (e.volume !== v) e.volume = v;
                        if (isPureAudioElement(e) && deferredLoopAudio.has(e)) {
                            deferredLoopAudio.delete(e);
                            restoreLoopAudioIfUnloaded(e);
                            if (e.paused && e.loop && !window.__waifuxPagePaused && origMediaPlay) {
                                hasNativePlayed.add(e);
                                var p = origMediaPlay.call(e);
                                if (p && typeof p.catch === 'function') p.catch(function() {});
                            }
                        }
                    }
                } catch (_) {}
            }

            // 页面自己的静音按钮只控制页面偏好，不得覆盖宿主音频总闸门。
            // 每次换装、重建音轨、暂停恢复都重新落到同一份宿主状态。
            function enforceAudio() {
                var media = allTrackedMedia();
                for (var m = 0; m < media.length; m++) {
                    applyMediaElementPolicy(media[m]);
                }
                var v = effectiveVolume();
                for (var i = 0; i < wrappedRefs.length; i++) {
                    try {
                        var g = wrappedRefs[i].__waifuxGain;
                        if (g && g.gain) g.gain.value = v;
                    } catch (_) {}
                }
            }

            if (origMediaPlay && !window.__waifuxMediaPatched) {
                window.__waifuxMediaPatched = true;
                HTMLMediaElement.prototype.play = function() {
                    trackMedia(this);
                    if (!isOfflineBake()) {
                        if (isPureAudioElement(this)) {
                            if (window.__waifuxAudioMuted) {
                                // 循环 BGM 保留恢复意图；点击语音/一次性音效直接拦截，不拉起 CoreAudio。
                                if (this.loop) deferredLoopAudio.add(this);
                                try {
                                    if (!hostMutedElements.has(this)) hostMutedElements.set(this, this.muted);
                                    this.muted = true;
                                    this.volume = 0;
                                    if (!this.paused) pauseElementQuietly(this);
                                } catch (_) {}
                                return Promise.resolve();
                            }
                            deferredLoopAudio.delete(this);
                            restoreLoopAudioIfUnloaded(this);
                        }
                        applyMediaElementPolicy(this);
                    }
                    if (isPureAudioElement(this)) hasNativePlayed.add(this);
                    return origMediaPlay.apply(this, arguments);
                };
                if (origMediaPause) {
                    HTMLMediaElement.prototype.pause = function() {
                        deferredLoopAudio.delete(this);
                        restoreLoopAudioIfUnloaded(this);
                        return origMediaPause.apply(this, arguments);
                    };
                }
                if (typeof window.Audio === 'function') {
                    var OrigAudio = window.Audio;
                    var WrappedAudio = function() {
                        var inst = arguments.length > 0 ? new OrigAudio(arguments[0]) : new OrigAudio();
                        trackMedia(inst);
                        applyMediaElementPolicy(inst);
                        return inst;
                    };
                    WrappedAudio.prototype = OrigAudio.prototype;
                    try { Object.setPrototypeOf(WrappedAudio, OrigAudio); } catch (_) {}
                    window.Audio = WrappedAudio;
                }
                document.addEventListener('play', function(ev) {
                    var el = ev && ev.target;
                    if (!el) return;
                    trackMedia(el);
                    if (isPureAudioElement(el)) hasNativePlayed.add(el);
                    applyMediaElementPolicy(el);
                }, true);
            }

            var ACtor = window.AudioContext || window.webkitAudioContext;
            if (ACtor) {
                try {
                    if (!window.__waifuxOriginalAudioContext) {
                        window.__waifuxOriginalAudioContext = ACtor;
                    }
                } catch (_) {}

                function wrapContext(ctx) {
                    try {
                        var origDest = ctx.destination;
                        var gain = ctx.createGain();
                        gain.connect(origDest);
                        gain.gain.value = effectiveVolume();
                        Object.defineProperty(ctx, '__waifuxGain', {
                            value: gain, writable: false, configurable: false
                        });
                        Object.defineProperty(ctx, '__waifuxOrigDestination', {
                            value: origDest, writable: false, configurable: false
                        });
                        Object.defineProperty(ctx, 'destination', {
                            get: function() { return gain; },
                            configurable: true
                        });
                        wrappedRefs.push(ctx);
                    } catch (e) {
                        try { console.warn('[waifux] wrap AudioContext failed:', e); } catch (_) {}
                    }
                }

                function makeWrapped(Original) {
                    var Wrapped = function() {
                        var inst;
                        switch (arguments.length) {
                            case 0: inst = new Original(); break;
                            case 1: inst = new Original(arguments[0]); break;
                            default: inst = new (Function.prototype.bind.apply(
                                Original, [null].concat(Array.prototype.slice.call(arguments))
                            ))();
                        }
                        wrapContext(inst);
                        return inst;
                    };
                    Wrapped.prototype = Original.prototype;
                    try { Object.setPrototypeOf(Wrapped, Original); } catch (_) {}
                    return Wrapped;
                }

                if (window.AudioContext) {
                    window.AudioContext = makeWrapped(window.AudioContext);
                }
                if (window.webkitAudioContext) {
                    window.webkitAudioContext = makeWrapped(window.webkitAudioContext);
                }
            }

            window.__waifuxSetAudio = function(opts) {
                if (!opts) return;
                if (typeof opts.muted === 'boolean') {
                    window.__waifuxAudioMuted = opts.muted;
                }
                if (typeof opts.volume === 'number') {
                    window.__waifuxAudioVolume = Math.max(0, Math.min(1, opts.volume));
                }
                enforceAudio();
            };
            window.__waifuxPauseAllMedia = function() {
                window.__waifuxPagePaused = true;
                var media = allTrackedMedia();
                for (var i = 0; i < media.length; i++) {
                    var el = media[i];
                    if (isPureAudioElement(el) && el.loop && !el.paused) {
                        deferredLoopAudio.add(el);
                    }
                    pauseElementQuietly(el);
                }
                for (var j = 0; j < wrappedRefs.length; j++) {
                    try {
                        var ctx = wrappedRefs[j];
                        if (ctx && ctx.state === 'running' && typeof ctx.suspend === 'function') {
                            pausedAudioContexts.add(ctx);
                            var sp = ctx.suspend();
                            if (sp && typeof sp.catch === 'function') sp.catch(function() {});
                        }
                    } catch (_) {}
                }
            };
            window.__waifuxResumeAllMedia = function() {
                window.__waifuxPagePaused = false;
                var media = allTrackedMedia();
                for (var i = 0; i < media.length; i++) {
                    var el = media[i];
                    if (isPureAudioElement(el)) {
                        if (!window.__waifuxAudioMuted && deferredLoopAudio.has(el) && el.paused && el.loop && origMediaPlay) {
                            deferredLoopAudio.delete(el);
                            restoreLoopAudioIfUnloaded(el);
                            hasNativePlayed.add(el);
                            var p = origMediaPlay.call(el);
                            if (p && typeof p.catch === 'function') p.catch(function() {});
                        }
                    } else if (el.paused) {
                        try {
                            var vp = el.play();
                            if (vp && typeof vp.catch === 'function') vp.catch(function() {});
                        } catch (_) {}
                    }
                }
                for (var j = 0; j < wrappedRefs.length; j++) {
                    try {
                        var ctx = wrappedRefs[j];
                        if (ctx && pausedAudioContexts.has(ctx)) {
                            pausedAudioContexts.delete(ctx);
                            if (ctx.state === 'suspended' && typeof ctx.resume === 'function') {
                                var rp = ctx.resume();
                                if (rp && typeof rp.catch === 'function') rp.catch(function() {});
                            }
                        }
                    } catch (_) {}
                }
                enforceAudio();
            };

            if (typeof MutationObserver === 'function') {
                var audioObserver = new MutationObserver(enforceAudio);
                function observeAudio() {
                    try {
                        audioObserver.observe(document.documentElement || document,
                            { childList: true, subtree: true });
                    } catch (_) {}
                }
                // documentStart 时即可观察 Document，不能等 DOMContentLoaded 才拦截 autoplay。
                observeAudio();
            }
            enforceAudio();
            window.__waifuxEnforceAudio = enforceAudio;
            window.setInterval(enforceAudio, 1000);
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    /// Dock 安全区只约束交互控件，不改变 Web 页面尺寸或视频铺满策略。
    /// 自动隐藏的 Dock 也保留空间：系统恢复出的可见工作区不能作为“无 Dock”证据。
    /// 只作用于 Dock 所在的活动屏；副屏不白留边缘。
    private func dockSafeArea(for screen: NSScreen) -> (edge: String, points: CGFloat) {
        let dockDefaults = UserDefaults(suiteName: "com.apple.dock")
        let orientation = dockDefaults?.string(forKey: "orientation") ?? "bottom"
        let autohide = dockDefaults?.bool(forKey: "autohide") == true
        let configuredSize = dockDefaults?.double(forKey: "tilesize") ?? 48
        let magnifiedSize = dockDefaults?.double(forKey: "largesize") ?? 0
        let magnification = dockDefaults?.bool(forKey: "magnification") == true
        let iconSize = max(32, min(160, configuredSize > 0 ? configuredSize : 48))
        let visibleIconSize = magnification ? max(iconSize, min(160, magnifiedSize)) : iconSize
        // 图标本身 + 上下/左右内边距；与系统底部 Dock 实测 80pt 基本一致。
        let estimatedThickness = min(200, max(56, visibleIconSize + 12))

        let frame = screen.frame
        let visible = screen.visibleFrame
        let bottom = max(0, visible.minY - frame.minY)
        let left = max(0, visible.minX - frame.minX)
        let right = max(0, frame.maxX - visible.maxX)

        // daemon 没有普通前台窗口，不能用 NSScreen.main 判断 Dock 屏；
        // screens.first 是菜单栏主屏，也是单屏/关闭独立 Spaces 时的 Dock 屏。
        guard screen.wallpaperScreenIdentifier == NSScreen.screens.first?.wallpaperScreenIdentifier else {
            return ("none", 0)
        }
        // 非自动隐藏时 visibleFrame 是精确值；自动隐藏时它通常恢复整屏，
        // 改用 Dock 配置估算，保证 Dock 唤出前后控件位置不跳。
        switch orientation {
        case "left":
            return ("left", autohide ? estimatedThickness : max(left, estimatedThickness))
        case "right":
            return ("right", autohide ? estimatedThickness : max(right, estimatedThickness))
        default:
            return ("bottom", autohide ? estimatedThickness : max(bottom, estimatedThickness))
        }
    }

    private var dockDefaultsObserver: NSObjectProtocol?
    private var screenGeometryObserver: NSObjectProtocol?
    private var dockGeometryRefreshScheduled = false

    private func installDockSafeAreaObserverIfNeeded() {
        guard dockDefaultsObserver == nil else { return }
        // Dock 偏好在另一个进程里修改；UserDefaults.didChangeNotification 收不到。
        dockDefaultsObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.dock.prefchanged"),
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.scheduleDockSafeAreaUpdate() }
        screenGeometryObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in self?.scheduleDockSafeAreaUpdate() }
    }

    private func scheduleDockSafeAreaUpdate() {
        guard !dockGeometryRefreshScheduled else { return }
        dockGeometryRefreshScheduled = true
        // Dock 配置、显示器工作区和窗口合成可能分几步更新，短轮询覆盖这个过渡。
        for attempt in 0..<4 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(attempt) * 0.15) { [weak self] in
                guard let self else { return }
                self.refreshHostPresentationGeometry()
                self.updateDockSafeAreas()
                if attempt == 3 { self.dockGeometryRefreshScheduled = false }
            }
        }
    }

    private func refreshHostPresentationGeometry() {
        // Match the stored physical display identity, including while paused.
        // A page gets a new CSS viewport only when that screen's size changes.
        for (screen, state) in screenStates where !state.isOffscreen {
            guard let stored = state.targetScreen, let window = state.window,
                  let target = NSScreen.screens.first(where: {
                    $0.wallpaperScreenIdentifier == stored.wallpaperScreenIdentifier
                  }) else { continue }
            screenStates[screen]?.targetScreen = target
            if window.frame != target.frame { window.setFrame(target.frame, display: false) }
            state.webView?.layer?.contentsScale = target.backingScaleFactor
            applyCropLayout(for: screen)
        }
    }

    private func updateDockSafeAreas() {
        var updates: [(screen: Int, webView: WKWebView, edge: String, points: CGFloat)] = []
        for (screen, state) in screenStates where !state.isOffscreen {
            guard let stored = state.targetScreen, let webView = state.webView else { continue }
            let target = NSScreen.screens.first {
                $0.wallpaperScreenIdentifier == stored.wallpaperScreenIdentifier
            } ?? stored
            if target.wallpaperScreenIdentifier != stored.wallpaperScreenIdentifier {
                screenStates[screen]?.targetScreen = target
            }
            let area = dockSafeArea(for: target)
            guard area.edge != state.dockEdge || abs(area.points - state.dockPoints) > 0.5 else { continue }
            updates.append((screen, webView, area.edge, area.points))
        }
        for update in updates {
            guard let data = try? JSONSerialization.data(
                withJSONObject: ["edge": update.edge, "points": Double(update.points)]
            ), let json = String(data: data, encoding: .utf8) else { continue }
            screenStates[update.screen]?.dockEdge = update.edge
            screenStates[update.screen]?.dockPoints = update.points
            update.webView.evaluateJavaScript(
                "window.__wxApplyDockSafeArea && window.__wxApplyDockSafeArea(\(json));"
            ) { result, error in
                if let error {
                    dlog("[WebRendererBridge] Dock safe area JS error screen=\(update.screen): \(error)")
                    return
                }
                let moved = (result as? [String: Any])?["moved"] as? [[String: Any]]
                dlog("[WebRendererBridge] Dock safe area screen=\(update.screen) edge=\(update.edge) points=\(Int(update.points)) moved=\(moved?.count ?? 0)")
            }
        }
    }

    private static let dockSafeAreaScript = WKUserScript(
        source: #"""
        (function() {
          if (window.__wxDockSafeArea) return;
          var config = { edge: 'none', points: 0 };
          var managed = [];
          var scanTimer = 0;
          var margin = 8;
          window.__wxDockSafeArea = config;
          var knownSelector = [
            '.bottom-bar', '#wakeButton', '.wake-button', '.credit', '.wardrobe',
            '.brand', '.topbar', '.top-right', '.look-caption', '.now-playing',
            '.view-tools', '.playback', '.panel', '.toast'
          ].join(',');

          function installStyle() {
            if (document.getElementById('__wx-dock-safe-area')) return;
            var style = document.createElement('style');
            style.id = '__wx-dock-safe-area';
            style.textContent =
              '.wx-dock-avoid-bottom{translate:0 calc(-1 * var(--waifux-element-shift,0px)) !important;transition:translate .2s ease-out !important}' +
              '.wx-dock-avoid-left{translate:var(--waifux-element-shift,0px) 0 !important;transition:translate .2s ease-out !important}' +
              '.wx-dock-avoid-right{translate:calc(-1 * var(--waifux-element-shift,0px)) 0 !important;transition:translate .2s ease-out !important}';
            (document.head || document.documentElement).appendChild(style);
          }

          function unmanage(el) {
            el.classList.remove('wx-dock-avoid-bottom', 'wx-dock-avoid-left', 'wx-dock-avoid-right');
            el.style.removeProperty('--waifux-element-shift');
            el.removeAttribute('data-wx-dock-moved');
          }

          function isExcluded(el) {
            var tag = el.tagName;
            return tag === 'HTML' || tag === 'BODY' || tag === 'VIDEO' || tag === 'CANVAS' ||
              tag === 'IMG' || tag === 'PICTURE' || tag === 'SVG' || tag === 'OBJECT' ||
              tag === 'EMBED' || tag === 'IFRAME' || tag === 'SCRIPT' || tag === 'STYLE' ||
              tag === 'LINK' || tag === 'META';
          }

          function isInteractive(el) {
            return el.matches('button,a,input,select,textarea,[role="button"],[role="menu"],[role="dialog"]') ||
              !!el.querySelector('button,a,input,select,textarea,[role="button"],[role="menu"],[role="dialog"]');
          }

          function collect(vw, vh) {
            var result = [];
            var seen = new Set();
            var candidates = Array.prototype.slice.call(document.querySelectorAll(knownSelector))
              .concat(Array.prototype.slice.call(document.querySelectorAll('body *')));
            for (var i = 0; i < candidates.length; i++) {
              var el = candidates[i];
              if (!el || seen.has(el) || isExcluded(el)) continue;
              seen.add(el);
              var style = window.getComputedStyle(el);
              if (style.display === 'none' || style.visibility === 'hidden') continue;
              var isKnown = el.matches(knownSelector);
              if (!isKnown) {
                var position = style.position;
                if (position !== 'fixed' && position !== 'sticky' && position !== 'absolute') continue;
                if (!isInteractive(el)) continue;
              }
              /* 已避让的元素量到的是平移后的 rect；换算回未平移位置再过滤/算偏移，
                 扫描才是幂等的，不会在「已平移」坐标上二次决策。 */
              var live = el.getBoundingClientRect();
              var applied = el.getAttribute('data-wx-dock-moved') ? (parseFloat(el.style.getPropertyValue('--waifux-element-shift')) || 0) : 0;
              var rect = {
                left: live.left + (config.edge === 'left' ? applied : config.edge === 'right' ? -applied : 0),
                right: live.right + (config.edge === 'left' ? applied : config.edge === 'right' ? -applied : 0),
                top: live.top + (config.edge === 'bottom' ? applied : 0),
                bottom: live.bottom + (config.edge === 'bottom' ? applied : 0),
                width: live.width, height: live.height
              };
              if (rect.width < 24 || rect.height < 8) continue;
              if (rect.width * rect.height > vw * vh * 0.55) continue;
              if (config.edge !== 'bottom' && rect.width > vw * 0.72) continue;
              if (config.edge === 'bottom' && rect.height > vh * 0.45) continue;
              result.push({ el: el, rect: rect });
            }
            return result;
          }

          function scan() {
            /* 幂等扫描：先算目标状态，再与现状 diff，只写真正变化的属性。
               旧实现每轮先摘后加避让 class/偏移，配合注入样式的 translate 过渡，
               页面任何持续 DOM 变化（每帧 dataset 写入、秒级文本刷新）都会让控件
               「落回原位→弹起」无限抖动；这里稳态零 DOM 写入，断开自激循环。 */
            var vw = window.innerWidth, vh = window.innerHeight;
            var desired = new Map();
            if (config.edge !== 'none' && config.points > 0) {
              installStyle();
              var candidates = collect(vw, vh);
              var selected = [];
              var limit = config.points + margin;
              for (var i = 0; i < candidates.length; i++) {
                var el = candidates[i].el;
                var nested = false;
                for (var j = 0; j < selected.length; j++) {
                  if (selected[j].contains(el)) { nested = true; break; }
                }
                if (nested) continue;
                var rect = candidates[i].rect;
                var shift = 0;
                var cls = '';
                if (config.edge === 'bottom') {
                  var bottomThreshold = vh - config.points - margin;
                  if (rect.bottom > bottomThreshold) {
                    shift = Math.min(limit, rect.bottom - bottomThreshold);
                    cls = 'wx-dock-avoid-bottom';
                  }
                } else if (config.edge === 'left') {
                  var leftThreshold = config.points + margin;
                  if (rect.left < leftThreshold) {
                    shift = Math.min(limit, leftThreshold - rect.left);
                    cls = 'wx-dock-avoid-left';
                  }
                } else if (config.edge === 'right') {
                  var rightThreshold = vw - config.points - margin;
                  if (rect.right > rightThreshold) {
                    shift = Math.min(limit, rect.right - rightThreshold);
                    cls = 'wx-dock-avoid-right';
                  }
                }
                if (!cls || shift < 0.5) continue;
                desired.set(el, { cls: cls, shift: shift.toFixed(1) + 'px' });
                selected.push(el);
              }
            }
            for (var m = 0; m < managed.length; m++) {
              if (!desired.has(managed[m])) unmanage(managed[m]);
            }
            desired.forEach(function(want, el) {
              if (el.style.getPropertyValue('--waifux-element-shift') !== want.shift) {
                el.style.setProperty('--waifux-element-shift', want.shift);
              }
              if (!el.classList.contains(want.cls)) {
                el.classList.remove('wx-dock-avoid-bottom', 'wx-dock-avoid-left', 'wx-dock-avoid-right');
                el.classList.add(want.cls);
              }
              if (el.getAttribute('data-wx-dock-moved') !== config.edge) {
                el.setAttribute('data-wx-dock-moved', config.edge);
              }
            });
            managed = Array.from(desired.keys());
            return managed.map(function(el) {
              var rect = el.getBoundingClientRect();
              return {
                tag: el.tagName,
                cls: el.className,
                shift: el.style.getPropertyValue('--waifux-element-shift'),
                rect: [rect.left, rect.top, rect.right, rect.bottom]
              };
            });
          }

          window.__wxApplyDockSafeArea = function(next) {
            config.edge = ['bottom', 'left', 'right'].includes(next.edge) ? next.edge : 'none';
            config.points = Math.max(0, Math.min(240, Number(next.points) || 0));
            var root = document.documentElement;
            installStyle();
            root.dataset.wxDockEdge = config.edge;
            var setVar = function(name, value) {
              if (root.style.getPropertyValue(name) !== value) root.style.setProperty(name, value);
            };
            setVar('--waifux-dock-inset', config.points + 'px');
            setVar('--waifux-dock-bottom', (config.edge === 'bottom' ? config.points : 0) + 'px');
            setVar('--waifux-dock-left', (config.edge === 'left' ? config.points : 0) + 'px');
            setVar('--waifux-dock-right', (config.edge === 'right' ? config.points : 0) + 'px');
            // 页面可直接使用这些变量做精确布局；固定控件由宿主按实际重叠量平移。
            root.style.setProperty('--safe-area-inset-bottom', 'var(--waifux-dock-bottom)');
            root.style.setProperty('--safe-area-inset-left', 'var(--waifux-dock-left)');
            root.style.setProperty('--safe-area-inset-right', 'var(--waifux-dock-right)');
            return { edge: config.edge, points: config.points, moved: scan() };
          };
          window.__wxRefreshDockSafeArea = scan;

          window.addEventListener('resize', function() {
            clearTimeout(scanTimer);
            scanTimer = setTimeout(scan, 120);
          });
          if (typeof MutationObserver === 'function') {
            var scheduleScan = function() {
              if (config.edge === 'none') return;
              clearTimeout(scanTimer);
              scanTimer = setTimeout(scan, 180);
            };
            var observer = new MutationObserver(scheduleScan);
            // 沉浸/自动收起只改 body/parent class，没有 childList 变化；
            // 监听这一层让「打开衣橱」等动态控件出现时也能重新避让。
            var visibilityObserver = new MutationObserver(scheduleScan);
            function observe() {
              try {
                observer.observe(document.documentElement || document, { childList: true, subtree: true });
                if (document.body) {
                  visibilityObserver.observe(document.body, { attributes: true, attributeFilter: ['class', 'style'] });
                }
              } catch (e) {}
            }
            if (document.readyState === 'loading') {
              document.addEventListener('DOMContentLoaded', observe, { once: true });
            } else {
              observe();
            }
          }
        })();
        """#,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true
    )

    private struct WebCropLayout {
        var crop: WebPresentationRect
        var viewport: WebPresentationRect
        var tiled: Bool
        var letterboxColor: NSColor

        static let full = WebCropLayout(crop: .full, viewport: .full, tiled: false, letterboxColor: .black)

        static func make(
            crop: [Double]?,
            viewport: [Double]?,
            cropTiled: Bool?,
            letterboxColorHex: String?
        ) -> WebCropLayout {
            WebCropLayout(
                crop: WebPresentationRect.source(from: crop),
                viewport: WebPresentationRect.viewport(from: viewport),
                tiled: cropTiled ?? false,
                letterboxColor: color(from: letterboxColorHex)
            )
        }

        private static func color(from hex: String?) -> NSColor {
            var value = (hex ?? "000000")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .uppercased()
            if value.hasPrefix("#") { value.removeFirst() }
            guard value.count == 6, let rgb = UInt32(value, radix: 16) else {
                return .black
            }
            return NSColor(
                red: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255,
                alpha: 1
            )
        }
    }

    /// UI 淡出、video 复用后，WebKit 的远端媒体 surface 可能仍保留旧尺寸。
    /// DOM / WKSnapshot 正常而 WindowServer 抓窗出现缩小视频，需重新提交远端尺寸。
    private static let videoGeometryHandler = "wxVideoGeometry"
    private static let liveVideoGeometryScript = WKUserScript(
        source: """
        (function() {
          var timer = 0;
          function schedule() {
            clearTimeout(timer);
            timer = setTimeout(function() {
              if (!document.querySelector('video')) return;
              window.webkit.messageHandlers.wxVideoGeometry.postMessage('settled');
            }, 160);
          }
          ['loadeddata','seeked','playing','pause','emptied','transitionend','animationend']
            .forEach(function(name) { document.addEventListener(name, schedule, true); });
          window.addEventListener('resize', schedule);
          function observe() {
            new MutationObserver(schedule).observe(document.body, {
              attributes: true, attributeFilter: ['class']
            });
            schedule();
          }
          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', observe, {once:true});
          } else { observe(); }
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true
    )

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.videoGeometryHandler,
              message.frameInfo.isMainFrame,
              let webView = message.webView,
              let screen = screenIndex(for: webView),
              screenStates[screen]?.isOffscreen == false else { return }
        screenStates[screen]?.videoGeometryWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak webView] in
            guard let self, let webView,
                  self.screenStates[screen]?.webView === webView,
                  self.screenStates[screen]?.isOffscreen == false else { return }
            self.screenStates[screen]?.videoGeometryWork = nil
            self.resubmitVideoGeometry(in: webView, screen: screen)
        }
        screenStates[screen]?.videoGeometryWork = work
        // The CSS transition and remote media-layer commit can arrive separately.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func resubmitVideoGeometry(in webView: WKWebView, screen: Int) {
        guard let root = webView.layer else { return }
        let resolve = NSSelectorFromString("resolveBounds")
        var count = 0
        var visited = 0
        func walk(_ layer: CALayer) {
            visited += 1
            guard visited <= 2048 else { return }
            // This private WebKit layer owns a remote CALayerHost. Guard every
            // selector, and never alter other page layers or the WebView geometry.
            if NSStringFromClass(type(of: layer)) == "WebAVPlayerLayer",
               layer.responds(to: NSSelectorFromString("videoSublayer")),
               layer.responds(to: resolve),
               let video = layer.value(forKey: "videoSublayer") as? CALayer,
               video.superlayer === layer,
               layer.bounds.width > 2, layer.bounds.height > 2 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                // resolveBounds otherwise early-returns for the correct outer
                // frame, even when the remotely hosted video still has old bounds.
                video.frame = layer.bounds.insetBy(dx: 1, dy: 1)
                _ = layer.perform(resolve)
                CATransaction.commit()
                count += 1
            }
            for child in layer.sublayers ?? [] { walk(child) }
        }
        walk(root)
        if count > 0 {
            CATransaction.flush()
            dlog("[WebRendererBridge] video geometry resubmitted screen=\(screen) layers=\(count)")
        }
    }

    /// 每个屏幕独立的 Web 渲染状态
    private struct ScreenState {
        var window: NSWindow?
        /// 宿主原生层负责裁切、变换与平铺，WebView 始终保留整屏 CSS 点尺寸。
        var cropContainer: WebPresentationView?
        var webView: WKWebView?
        var videoGeometryWork: DispatchWorkItem?
        var isPaused: Bool = false
        var pauseGeneration: UInt64 = 0
        /// 宿主的音频总闸门；页面自己的声音设置不能绕过此状态。
        var audioMuted = true
        var audioVolume = 1.0
        var targetScreen: NSScreen?
        var dockEdge = "none"
        var dockPoints: CGFloat = 0
        var cropLayout: WebCropLayout = .full
        /// 乱序 socket 消息只允许前进，避免拖拽结束后被旧位置覆盖。
        var lastCropRevision: UInt64 = 0
        var pendingCompletion: ((Bool) -> Void)?
        var extractedPKGDir: URL?
        var mergedDependencyDir: URL?
        var projectContentDir: URL?
        var injectedPropertiesJSON: String?
        /// 每次 load/stop 递增。离线烘焙 settle 与 30s 超时回调必须比对 generation，
        /// 否则旧 load 的 asyncAfter 会误杀后续 set 的 pendingCompletion（exit=1 竞态）。
        var firstFrameSettleGeneration: UInt64 = 0
        var isLoaded: Bool = false
        var isOffscreen: Bool = false
        /// 在线静帧 capture 期间暂停该屏的鼠标注入，避免视差/交互效果在 snapshot 中途跳动。
        var mouseCaptureSuppressionDepth: Int = 0
        var mouseEventMonitors: [Any] = []
        var lastMouseMoveTime: TimeInterval = 0
    }

    private var screenStates: [Int: ScreenState] = [:]
    private var isImmersionModeActive: Bool = false
    private let mouseMoveThrottle: TimeInterval = 1.0 / 30.0
    private var spaceChangeObserver: NSObjectProtocol?
    private var pendingSpaceReassertWorkItem: DispatchWorkItem?

    /// 监听 macOS Space 切换：macOS 27 WindowManager 切桌面时可能把 `.desktopWindow` 级窗口
    /// 留在原 Space，daemon 进程自身需要在切 Space 后立刻与动画落定后重新声明归属并置前。
    func installSpaceChangeObserverIfNeeded() {
        guard spaceChangeObserver == nil else { return }
        spaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.reassertLiveWindowsOnCurrentSpace(reason: "spaceChange")
            self.pendingSpaceReassertWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                self?.reassertLiveWindowsOnCurrentSpace(reason: "spaceChangeSettle")
            }
            self.pendingSpaceReassertWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: workItem)
        }
    }

    func reassertLiveWindowsOnCurrentSpace(reason: String) {
        let targetLevel = liveWindowLevel
        var count = 0
        for (_, state) in screenStates {
            guard !state.isOffscreen, let window = state.window else { continue }
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            window.level = targetLevel
            window.orderFrontRegardless()
            window.displayIfNeeded()
            count += 1
        }
        if count > 0 {
            CATransaction.flush()
            dlog("[WebRendererBridge] reassertLiveWindowsOnCurrentSpace reason=\(reason) windows=\(count)")
        }
    }

    private var liveWindowLevel: NSWindow.Level {
        if isImmersionModeActive {
            return .init(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        }
        return .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
    }

    private enum OfflineBakeFirstFramePolicy {
        /// 至少经历此时长后才允许「稳定」判真，避免白屏/首帧未绘制误判
        static let minElapsed: TimeInterval = 3.0
        /// 含加载动画时最长等到此时长，取最后一帧作为首帧
        static let maxElapsed: TimeInterval = 24
        static let pollInterval: TimeInterval = 0.5
        /// 48×48 灰度缩略图平均通道差，低于此认为两帧近似
        static let diffThreshold: Double = 0.014
        /// 连续多少次「近似」后认为加载动画结束
        static let stablePassesRequired: Int = 2
        static let thumbDimension: Int = 48
    }

    func loadWallpaper(
        path: String,
        width: Int,
        height: Int,
        screen: Int? = nil,
        offscreen: Bool = false,
        /// 是否允许桌面窗口接收鼠标事件。默认 false = 点击穿透，避免盖住
        /// Finder 桌面背景窗口的点击（详见窗口创建处注释）。
        allowsMouseInput: Bool = false,
        fps: Int = 60,
        renderScalePercent: Int = 100,
        userPropertiesJSON: String? = nil,
        initialCrop: [Double]? = nil,
        initialViewport: [Double]? = nil,
        initialCropTiled: Bool? = nil,
        initialLetterboxColorHex: String? = nil,
        initialCropRevision: UInt64? = nil,
        overrideMinuteOfDay: Int? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        // 解析目标屏幕索引（与 App 共用稳定顺序，禁止依赖系统枚举）
        let screens = NSScreen.screensOrderedForDisplay
        let screenIdx: Int
        if offscreen {
            screenIdx = Self.offlineBakeScreen
        } else if let s = screen, s >= 0, s < screens.count {
            screenIdx = s
        } else if let main = NSScreen.main,
                  let mainIdx = screens.firstIndex(where: {
                      $0.wallpaperScreenIdentifier == main.wallpaperScreenIdentifier
                  }) {
            screenIdx = mainIdx
        } else {
            screenIdx = 0
        }

        let requestedLayout = WebCropLayout.make(
            crop: initialCrop, viewport: initialViewport, cropTiled: initialCropTiled,
            letterboxColorHex: initialLetterboxColorHex
        )
        guard WebPresentationGeometry.make(
            sourceSize: CGSize(width: width, height: height),
            targetSize: CGSize(width: width, height: height),
            crop: requestedLayout.crop, viewport: requestedLayout.viewport, tiled: requestedLayout.tiled
        ) != nil else {
            dlog("[WebRendererBridge] Rejected initial crop geometry / tile budget screen=\(screenIdx); preserving prior page")
            completion?(false)
            return
        }

        // 先保留旧 generation 再 stop：stop 会 fail 旧 pendingCompletion 并 +1 generation
        let previousGeneration = screenStates[screenIdx]?.firstFrameSettleGeneration ?? 0
        stop(screen: screenIdx) // 只清理目标屏幕的旧状态
        // stop 后可能仍留下空 state；统一重建，并分配本代 loadGeneration
        let loadGeneration = max(previousGeneration, screenStates[screenIdx]?.firstFrameSettleGeneration ?? 0) &+ 1
        screenStates[screenIdx] = ScreenState()
        screenStates[screenIdx]?.firstFrameSettleGeneration = loadGeneration
        screenStates[screenIdx]?.pendingCompletion = completion
        screenStates[screenIdx]?.isOffscreen = offscreen
        screenStates[screenIdx]?.cropLayout = requestedLayout
        screenStates[screenIdx]?.lastCropRevision = initialCropRevision ?? 0

        // 超时安全网：30 秒后如果本代 load 的 pendingCompletion 仍在，强制回调防止 IPC 卡死。
        // 必须比对 firstFrameSettleGeneration：否则前一次 set 的 30s 定时器会误杀下一次 set。
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self else { return }
            guard let state = self.screenStates[screenIdx],
                  state.firstFrameSettleGeneration == loadGeneration,
                  let pending = state.pendingCompletion else { return }
            let alreadyLoaded = state.isLoaded
            dlog("[WebRendererBridge] ⚠️ loadWallpaper 30s timeout screen=\(screenIdx) gen=\(loadGeneration) isLoaded=\(alreadyLoaded)")
            // 在线壁纸会在 didFinish 后立即完成；走到这里说明导航未完成。
            pending(alreadyLoaded)
            self.screenStates[screenIdx]?.pendingCompletion = nil
            if !alreadyLoaded {
                self.screenStates[screenIdx]?.firstFrameSettleGeneration &+= 1
            }
        }

        guard let (baseURL, indexFile) = resolveWebWallpaperEntry(path: path) else {
            dlog("[WebRendererBridge] Failed to resolve web wallpaper entry for \(path)")
            screenStates[screenIdx]?.pendingCompletion = nil
            completion?(false)
            return
        }

        screenStates[screenIdx]?.injectedPropertiesJSON = userPropertiesJSON
            ?? readWebWallpaperUserPropertiesJSON(contentDir: baseURL)
        screenStates[screenIdx]?.projectContentDir = baseURL
        if screenStates[screenIdx]?.injectedPropertiesJSON != nil {
            dlog("[WebRendererBridge] Loaded user properties for injection")
        }

        // 记录临时目录以便 stop 时清理
        if URL(fileURLWithPath: path).pathExtension.lowercased() == "pkg" {
            screenStates[screenIdx]?.extractedPKGDir = baseURL
        } else if baseURL.path.contains("wallpaperengine_merged_") {
            screenStates[screenIdx]?.mergedDependencyDir = baseURL
        }

        let targetScreen: NSScreen
        if screenIdx >= 0 && screenIdx < screens.count {
            targetScreen = screens[screenIdx]
        } else if let main = NSScreen.main {
            targetScreen = main
        } else {
            screenStates[screenIdx]?.pendingCompletion = nil
            completion?(false)
            return
        }
        // 创建无边框窗口
        // 离屏/烘焙窗口永远穿透，不允许被偏好开关放行。
        let effectiveAllowsMouseInput = allowsMouseInput && !offscreen
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        w.level = offscreen ? .normal : liveWindowLevel
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        // 保留同一套 Web 内容层；实时窗口只在新底图采样期间非不透明，
        // 宿主完成有限采样窗口后通过既有 goOpaque 收口。离屏烘焙不参与。
        w.isOpaque = offscreen
        w.backgroundColor = .black
        w.hasShadow = false
        if offscreen {
            // `orderOut`, transparent, and fully occluded windows make WebKit throttle
            // media decode. Leave one physical pixel on-screen so the surface remains
            // compositor-participating; ScreenCaptureKit ignores the global clip and
            // captures the complete window.
            let scale = max(1, targetScreen.backingScaleFactor)
            let logicalSize = NSSize(
                width: max(2, (CGFloat(width) / scale).rounded(.up)),
                height: max(2, (CGFloat(height) / scale).rounded(.up))
            )
            let visibleEdge = 1.0 / scale
            let candidates = [
                NSRect(
                    x: targetScreen.frame.maxX - visibleEdge,
                    y: targetScreen.frame.maxY - visibleEdge,
                    width: logicalSize.width,
                    height: logicalSize.height
                ),
                NSRect(
                    x: targetScreen.frame.minX - logicalSize.width + visibleEdge,
                    y: targetScreen.frame.maxY - visibleEdge,
                    width: logicalSize.width,
                    height: logicalSize.height
                ),
                NSRect(
                    x: targetScreen.frame.maxX - visibleEdge,
                    y: targetScreen.frame.minY - logicalSize.height + visibleEdge,
                    width: logicalSize.width,
                    height: logicalSize.height
                ),
                NSRect(
                    x: targetScreen.frame.minX - logicalSize.width + visibleEdge,
                    y: targetScreen.frame.minY - logicalSize.height + visibleEdge,
                    width: logicalSize.width,
                    height: logicalSize.height
                )
            ]
            // A neighbouring display may sit directly outside one edge. Choose the
            // corner whose bake window overlaps the least visible desktop area.
            let frame = candidates.min { lhs, rhs in
                let lhsArea = screens.reduce(CGFloat.zero) { partial, screen in
                    partial + lhs.intersection(screen.frame).width * lhs.intersection(screen.frame).height
                }
                let rhsArea = screens.reduce(CGFloat.zero) { partial, screen in
                    partial + rhs.intersection(screen.frame).width * rhs.intersection(screen.frame).height
                }
                return lhsArea < rhsArea
            } ?? candidates[0]
            w.setFrame(frame, display: false)
            w.alphaValue = 1
        } else {
            // 采样期视觉上仍接近完全不透明，但保持底下的新壁纸参与合成。
            w.alphaValue = 0.99999
            w.setFrame(targetScreen.frame, display: true)
        }
        // 桌面点击穿透。
        //
        // 本窗口位于 kCGDesktopWindowLevel（见上面 `w.level`），但同一层级上
        // Finder 的桌面背景窗口负责接收「点击桌面空白处」——不取消图标选中、
        // 弹右键菜单、点中新图标。窗口一旦接收鼠标事件就叠在它上面，把桌面
        // 点击整片吃掉，用户看到的现象就是「壁纸设置了，点桌面没任何反应」。
        //
        // App 内其它所有桌面级窗口都是 ignoresMouseEvents = true：
        // VideoWallpaperManager、StaticImageWallpaperOverlayManager、
        // LiquidGlassClockOverlayManager、StaticWallpaperGrainManager、
        // NotchOverlayManager。这里必须与之保持一致；烘焙窗口（offscreen）
        // 本来就该穿透。
        //
        // 少数依赖 hover/点击的网页壁纸需要例外，由 `--mouse-input` 显式放行
        // （App 侧按偏好 web_wallpaper_mouse_input 传入，默认关闭）。
        w.acceptsMouseMovedEvents = effectiveAllowsMouseInput
        w.ignoresMouseEvents = !effectiveAllowsMouseInput
        w.isReleasedWhenClosed = false
        dlog("[WebRendererBridge] window screen=\(screenIdx) offscreen=\(offscreen) allowsMouseInput=\(allowsMouseInput) effective=\(effectiveAllowsMouseInput) ignoresMouse=\(w.ignoresMouseEvents) level=\(w.level.rawValue) frame=\(w.frame) ax=\(AXIsProcessTrusted())")

        guard let contentView = w.contentView else {
            screenStates[screenIdx]?.pendingCompletion = nil
            completion?(false)
            return
        }
        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = NSColor.black.cgColor

        // 外层仅负责 viewport 裁切。WebView 保持完整屏幕尺寸，避免固定定位/WebGL
        // 壁纸因 crop 而重排或收到错误的 window.innerWidth/window.innerHeight。
        let cropContainer = WebPresentationView(frame: contentView.bounds)
        cropContainer.wantsLayer = true
        cropContainer.layer?.masksToBounds = true
        cropContainer.layer?.backgroundColor = NSColor.clear.cgColor
        cropContainer.autoresizingMask = []

        // 配置 WKWebView
        let config = WKWebViewConfiguration()
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        let ucc = WKUserContentController()
        if let overrideMinuteOfDay {
            ucc.addUserScript(Self.makeWallClockOverrideUserScript(minuteOfDay: overrideMinuteOfDay))
        }
        if !offscreen {
            if renderScalePercent < 100 {
                ucc.addUserScript(Self.liveRenderScaleScript(percent: renderScalePercent))
            }
            ucc.addUserScript(Self.liveFrameRateScript(fps: fps))
            dlog("[WebRendererBridge] live Web frame limit=\(max(60, min(240, fps))) fps renderScale=\(max(50, min(100, renderScalePercent)))% screen=\(screenIdx)")
        }
        ucc.addUserScript(Self.wallpaperEngineWebAPIShim)
        ucc.addUserScript(Self.localFileCompatScript)
        ucc.addUserScript(Self.spineLifecycleCompatScript)
        ucc.addUserScript(Self.mouseEventBridgeScript)
        if !offscreen {
            ucc.addUserScript(Self.dockSafeAreaScript)
            ucc.addUserScript(Self.liveVideoGeometryScript)
            ucc.add(self, name: Self.videoGeometryHandler)
        }
        // 用户属性必须在页面脚本运行前就位：WE 网页壁纸常在 init() 期
        // （如同步监听赋值后紧接的场景选择）读取 forcedTime/bonuschar 等属性
        // 决定内容；didFinish 之后再 evaluateJavaScript 投递为时已晚，
        // 表现为「按时间切换场景/选项」不生效。
        if let propsJSON = screenStates[screenIdx]?.injectedPropertiesJSON,
           let shim = Self.makePropertyListenerShimUserScript(propertiesJSON: propsJSON) {
            ucc.addUserScript(shim)
        }
        if offscreen {
            ucc.addUserScript(Self.offlineBakeAudioSilenceStateScript)
            ucc.addUserScript(Self.offlineBakeSilentMediaScript)
        }
        ucc.addUserScript(Self.audioWrapperScript)
        config.userContentController = ucc
        if #available(macOS 14.0, *) {
            config.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        config.mediaTypesRequiringUserActionForPlayback = []

        let web = WKWebView(frame: cropContainer.bounds, configuration: config)
        web.autoresizingMask = []
        web.navigationDelegate = self
        web.wantsLayer = true
        // 消除帧提交间隙的 WebKit 默认白底（详情页 WebWallpaperPreviewView 同款做法；
        // 页面自身有背景色，透明底不影响观感，但能避免合成空帧露出白色）。
        // KVC 键存在性保护：drawsBackground 非 API 属性，键不存在时裸 setValue 会抛
        // NSUnknownKeyException 且 Swift 捕不住，直接崩掉 daemon。
        if web.responds(to: NSSelectorFromString("drawsBackground")) {
            web.setValue(false, forKey: "drawsBackground")
        }
        web.layer?.backgroundColor = NSColor.clear.cgColor
        web.layer?.contentsScale = targetScreen.backingScaleFactor

        cropContainer.install(web)
        contentView.addSubview(cropContainer)

        screenStates[screenIdx]?.window = w
        screenStates[screenIdx]?.cropContainer = cropContainer
        screenStates[screenIdx]?.webView = web
        screenStates[screenIdx]?.targetScreen = targetScreen
        guard applyCropLayout(for: screenIdx) else {
            dlog("[WebRendererBridge] Initial host geometry unavailable screen=\(screenIdx)")
            stop(screen: screenIdx)
            return
        }
        if !offscreen {
            installDockSafeAreaObserverIfNeeded()
            installSpaceChangeObserverIfNeeded()
        }

        let fileURL = baseURL.appendingPathComponent(indexFile)
        let readAccessURL = webWallpaperFileReadAccessURL(projectContentDir: baseURL, cliWallpaperPath: path)
        if readAccessURL.path != baseURL.path {
            dlog("[WebRendererBridge] file read access expanded to workshop root: \(readAccessURL.path)")
        }
        autoFixSpineConfigIfNeeded(projectContentDir: baseURL)
        // 先落原生页级静音，再开始导航；新文档的 JS 总闸门也默认关闭。
        if !offscreen { applyAudioControl(for: screenIdx) }
        web.loadFileURL(fileURL, allowingReadAccessTo: readAccessURL)
        if offscreen {
            w.orderFrontRegardless()
        } else {
            // `desktopWindow` 层本身低于普通 App 窗口；在 `.prohibited` 激活策略下
            // `orderFront(nil)` 可能不会把窗口挂进当前 Space（macOS 27 回归），
            // 必须使用 `orderFrontRegardless()`，同时避免 WindowServer 停止合成。
            w.orderFrontRegardless()
        }

        let destination = offscreen ? "offscreen bake surface" : "screen \(screenIdx) (\(targetScreen.localizedName))"
        dlog("[WebRendererBridge] Loading web wallpaper: \(fileURL.path) on \(destination)")
    }

    /// 自动检测并修复 Spine 动画壁纸缺失的 .config.json。
    /// 部分 Workshop 作者本地有配置文件，打包时遗漏，导致 JS fallback 到不存在的 hardcode 文件名。
    private func autoFixSpineConfigIfNeeded(projectContentDir: URL) {
        let fm = FileManager.default
        let imageDir = projectContentDir.appendingPathComponent("image")
        let configURL = imageDir.appendingPathComponent(".config.json")

        // 已有配置则跳过
        guard fm.fileExists(atPath: imageDir.path),
              !fm.fileExists(atPath: configURL.path) else { return }

        // 查找 .skel 文件
        let skelFiles: [URL]
        do {
            skelFiles = try fm.contentsOfDirectory(at: imageDir, includingPropertiesForKeys: [.fileSizeKey])
                .filter { $0.pathExtension.lowercased() == "skel" }
        } catch {
            return
        }

        guard !skelFiles.isEmpty else { return }

        // 多个 skel 时选最大的（通常是最完整的角色模型）
        let targetSkel: URL
        if skelFiles.count == 1 {
            targetSkel = skelFiles[0]
        } else {
            targetSkel = skelFiles.max { a, b in
                let sizeA = (try? fm.attributesOfItem(atPath: a.path)[.size] as? Int) ?? 0
                let sizeB = (try? fm.attributesOfItem(atPath: b.path)[.size] as? Int) ?? 0
                return sizeA < sizeB
            } ?? skelFiles[0]
        }

        let skelName = targetSkel.lastPathComponent
        let config: [String: String] = ["skeleton": skelName]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: []) else { return }

        do {
            try data.write(to: configURL, options: .atomic)
            dlog("[WebRendererBridge] Auto-created Spine config: \(skelName)")
        } catch {
            dlog("[WebRendererBridge] Failed to auto-create Spine config: \(error)")
        }
    }

    /// 根据 webView 实例查找所属屏幕索引
    private func screenIndex(for webView: WKWebView) -> Int? {
        for (idx, state) in screenStates {
            if state.webView === webView { return idx }
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let s = screenIndex(for: webView) else { return }
        dlog("[WebRendererBridge] didFinish screen=\(s)")
        screenStates[s]?.isLoaded = true
        applyAudioControl(for: s)
        updateDockSafeAreas()
        runWebWallpaperBootstrap(screen: s) { [weak self] in
            guard let self = self else { return }
            self.applyCropLayout(for: s)
            if self.screenStates[s]?.isOffscreen == true {
                // Compositor recording does not need a stable WKWebView snapshot.
                // Snapshot settling pauses/seeks video and is the source of judder.
                self.completeOfflineBakeLoad(screen: s)
            } else {
                self.completeLiveWallpaperLoad(screen: s)
            }
            // Offline bake surfaces are full-screen transparent windows; never bridge
            // mouse into them or the bake will follow the cursor / parallax props.
            if self.screenStates[s]?.isOffscreen != true {
                self.startMouseEventBridge(for: s)
            }
            // 诊断（纯观测，不改任何窗口）：枚举本进程全部 NSWindow，
            // 记录 WebKit 可能为 WebGL/离屏 surface 创建的宿主窗口。
            // 背景：实测 daemon 名下存在一个 500×500 停在屏幕左下角 (0,580)
            // 的 layer 0 窗口（非本代码创建），帧交换间隙会闪现——
            // 用户报告的「web 壁纸左下角白色疯狂闪」。先收集真实清单再决定处置。
            self.logOwnedWindowsOnce(reason: "didFinish screen=\(s)")
            // WebGL 首帧提交晚于 didFinish；2s 后再枚举一次，抓 surface 窗成型后的形态。
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.logOwnedWindowsOnce(reason: "didFinish+2s screen=\(s)")
            }
        }
        NSApp.setActivationPolicy(.prohibited)
    }

    /// 纯观测：打印本进程所有 NSWindow 的关键属性（类名/windowNumber/标题/frame/
    /// alpha/可见性/层级）。绝不做任何修改；供白闪问题的窗口归属取证。
    private func logOwnedWindowsOnce(reason: String) {
        let windows = NSApp.windows
        var lines: [String] = []
        lines.reserveCapacity(windows.count + 1)
        lines.append("count=\(windows.count)")
        for (i, w) in windows.enumerated() {
            let f = w.frame
            lines.append(
                "[\(i)] class=\(String(describing: type(of: w)))"
                + " num=\(w.windowNumber)"
                + " title=\"\(w.title)\""
                + String(format: " frame=(%.0f,%.0f,%.0f×%.0f)", f.origin.x, f.origin.y, f.width, f.height)
                + String(format: " alpha=%.3f", w.alphaValue)
                + " visible=\(w.isVisible)"
                + " level=\(w.level.rawValue)"
                + " opaque=\(w.isOpaque)"
            )
        }
        dlog("[WebRendererBridge] ownedWindows \(reason): " + lines.joined(separator: " | "))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard let s = screenIndex(for: webView) else { return }
        dlog("[WebRendererBridge] didFail screen=\(s): \(error)")
        screenStates[s]?.firstFrameSettleGeneration &+= 1
        screenStates[s]?.pendingCompletion?(false)
        screenStates[s]?.pendingCompletion = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard let s = screenIndex(for: webView) else { return }
        dlog("[WebRendererBridge] didFailProvisional screen=\(s): \(error)")
        screenStates[s]?.firstFrameSettleGeneration &+= 1
        screenStates[s]?.pendingCompletion?(false)
        screenStates[s]?.pendingCompletion = nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let s = screenIndex(for: webView) else { return }
        dlog("[WebRendererBridge] WebContent terminated screen=\(s)")
        screenStates[s]?.firstFrameSettleGeneration &+= 1
        screenStates[s]?.pendingCompletion?(false)
        screenStates[s]?.pendingCompletion = nil
        screenStates[s]?.isLoaded = false
    }

    func pause(screen: Int = 0) {
        guard let state = screenStates[screen], !state.isPaused else { return }
        screenStates[screen]?.isPaused = true
        screenStates[screen]?.pauseGeneration &+= 1
        applyAudioControl(for: screen)
        state.webView?.evaluateJavaScript("""
            window.__waifuxPagePaused = true;
            if (window.__waifuxSetAnimationPaused) {
                window.__waifuxSetAnimationPaused(true);
            }
            if (window.__waifuxPauseAllMedia) {
                window.__waifuxPauseAllMedia();
            } else {
                document.querySelectorAll('video, audio').forEach(m => m.pause());
            }
            document.querySelectorAll('*').forEach(el => {
                const st = window.getComputedStyle(el);
                if (st.animationName !== 'none') el.style.animationPlayState = 'paused';
            });
            try {
                if (typeof document.getAnimations === 'function') {
                    window.__waifuxPausedWebAnimations = [];
                    document.getAnimations().forEach(anim => {
                        if (anim.playState === 'running') {
                            anim.pause();
                            window.__waifuxPausedWebAnimations.push(anim);
                        }
                    });
                }
            } catch (_) {}
            try {
                if (window.wallpaperPropertyListener && typeof window.wallpaperPropertyListener.setPaused === 'function') {
                    window.wallpaperPropertyListener.setPaused(true);
                }
            } catch (_) {}
        """) { _, _ in }
        // 保持在当前 WebView 的最后一帧。暂停时叠加 NSImageView 再隐藏
        // WebView 会多出一层不同生命周期的内容，换人/恢复时可能把旧帧
        // 留在新内容旁边；不拆、不藏、不覆盖当前渲染表面。
    }

    func pauseAll() { for s in screenStates.keys { pause(screen: s) } }

    func resume(screen: Int = 0) {
        guard let state = screenStates[screen] else { return }
        screenStates[screen]?.isPaused = false
        screenStates[screen]?.pauseGeneration &+= 1
        guard state.isLoaded else { return }
        applyAudioControl(for: screen)
        // 与首次加载保持一致：`.prohibited` 策略下用 orderFrontRegardless 确保留在当前 Space 并持续合成。
        state.window?.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        state.window?.orderFrontRegardless()
        state.webView?.evaluateJavaScript("""
            window.__waifuxPagePaused = false;
            if (window.__waifuxSetAnimationPaused) {
                window.__waifuxSetAnimationPaused(false);
            }
            if (window.__waifuxResumeAllMedia) {
                window.__waifuxResumeAllMedia();
            } else {
                document.querySelectorAll('video, audio').forEach(m => { if(m.paused) m.play().catch(()=>{}); });
            }
            document.querySelectorAll('*').forEach(el => {
                if (el.style.animationPlayState === 'paused') el.style.animationPlayState = 'running';
            });
            try {
                if (Array.isArray(window.__waifuxPausedWebAnimations)) {
                    window.__waifuxPausedWebAnimations.forEach(anim => {
                        try { if (anim.playState === 'paused') anim.play(); } catch (_) {}
                    });
                    window.__waifuxPausedWebAnimations = [];
                }
            } catch (_) {}
            try {
                if (window.wallpaperPropertyListener && typeof window.wallpaperPropertyListener.setPaused === 'function') {
                    window.wallpaperPropertyListener.setPaused(false);
                }
            } catch (_) {}
            window.dispatchEvent(new Event('resize'));
        """) { _, _ in }
        if state.isOffscreen != true {
            startMouseEventBridge(for: screen)
        }
        NSApp.setActivationPolicy(.prohibited)
    }

    func resumeAll() { for s in screenStates.keys { resume(screen: s) } }

    private func applyAudioControl(for screen: Int) {
        guard let state = screenStates[screen], let webView = state.webView else { return }
        let muted = state.audioMuted
        let volume = state.audioVolume
        let js = """
        (function(){
          if (window.__waifuxSetAudio) {
            window.__waifuxSetAudio({muted:\(muted),volume:\(volume)});
          }
          if (window.__waifuxEnforceAudio) window.__waifuxEnforceAudio();
          return {muted:\(muted),volume:\(volume)};
        })();
        """
        webView.evaluateJavaScript(js) { _, error in
            if let error { dlog("[WebRendererBridge] audio control JS error screen=\(screen): \(error)") }
        }
        // WebKit 的页级静音覆盖所有 HTMLMediaElement，包括页面自行更换 src 的
        // 主备视频。同步双向状态，取消静音必须解除先前的页级静音。
        let sel = NSSelectorFromString("_setPageMuted:")
        guard let method = class_getInstanceMethod(type(of: webView), sel) else { return }
        typealias SetPageMutedFn = @convention(c) (NSObject, Selector, UInt) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: SetPageMutedFn.self)
        let muteFlags: UInt = muted ? 1 : 0
        fn(webView, sel, muteFlags)
    }

    func setAudioControl(muted: Bool?, volume: Double?, screen: Int = 0) {
        guard screenStates[screen] != nil else { return }
        if let muted { screenStates[screen]?.audioMuted = muted }
        if let volume { screenStates[screen]?.audioVolume = max(0.0, min(1.0, volume)) }
        applyAudioControl(for: screen)
    }

    func pushAudioFrame(_ floats: [Float]) {
        // 诊断哨兵：全 1.0 频谱帧触发页面事件日志回传（临时调试通道）。
        // 首值 0.999 + 后续 1..16 编码 = 经 __rt5.clickIndex 走真实 Lua 回调的点击序列（间隔 0.8s，避开 0.5s 全局节流）。
        // 首值 0.998 + [x, y] = 经真实桥 dispatch（含命中兼容层）合成一次点击（临时调试通道）。
        if floats.count >= 3 && floats[0] == 0.998 {
            let px = Int(floats[1]), py = Int(floats[2])
            for (screen, state) in screenStates where state.isLoaded {
                guard let webView = state.webView else { continue }
                DispatchQueue.main.async { [weak webView] in
                    webView?.evaluateJavaScript("window.__wxMouseBridge && window.__wxMouseBridge.probe(\(px),\(py));") { _, error in
                        dlog("[WebRendererBridge] BRIDGEPROBE screen=\(screen) at=\(px),\(py) error=\(String(describing: error))")
                    }
                }
            }
            return
        }
        if floats.count >= 2 && floats[0] == 0.999 && floats[1...].allSatisfy({ $0 >= 1 && $0 <= 16 && $0 == $0.rounded() }) {
            let idxs = floats[1...].map { Int($0) }
            let seq = idxs.map { String($0) }.joined(separator: ",")
            for (screen, state) in screenStates where state.isLoaded {
                guard let webView = state.webView else { continue }
                DispatchQueue.main.async { [weak webView] in
                    webView?.evaluateJavaScript("(function(){var s=[\(seq)];var k=0;function n(){if(k>=s.length)return;try{window.__rt5.clickIndex(s[k]);}catch(e){}k++;setTimeout(n,800);}n();return s.join(',');})()") { result, error in
                        dlog("[WebRendererBridge] CLICKSEQ screen=\(screen) result=\(String(describing: result)) error=\(String(describing: error))")
                    }
                }
            }
            return
        }
        if floats.allSatisfy({ $0 == 1.0 }) {
            for (screen, state) in screenStates where state.isLoaded {
                guard let webView = state.webView else { continue }
                DispatchQueue.main.async { [weak webView] in
                    webView?.evaluateJavaScript("JSON.stringify({log: window.__wxEventLog || [], last: window.__wxLastMouseTarget, vp: [innerWidth, innerHeight, devicePixelRatio], rt5: (window.__rt5logs || []).slice(-30), uiOpen: (window.__rt5 && window.__rt5.ui) ? window.__rt5.ui().open : null, uiTrace: (window.__rt5 && window.__rt5.ui) ? window.__rt5.ui().trace : null, domTop: Array.from(document.body.children).map(function(e){var r=e.getBoundingClientRect();return [e.id || e.tagName, Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height), e.children.length];}), touchN: (window.__touch || []).length, ready: !!(window.__rt5 && window.__rt5.ready && window.__rt5.ready()), touchPos: (window.__rt5 && window.__rt5.touch) ? window.__rt5.touch().map(function(t){return [t.index, t.sName, Math.round(t.x), Math.round(t.y), t.enabled];}) : null, hit941_50: (window.__rt5 && window.__rt5.hitTest) ? window.__rt5.hitTest(941,50) : null, hit935_48: (window.__rt5 && window.__rt5.hitTest) ? window.__rt5.hitTest(935,48) : null, hit815_44: (window.__rt5 && window.__rt5.hitTest) ? window.__rt5.hitTest(815,44) : null, hit776_44: (window.__rt5 && window.__rt5.hitTest) ? window.__rt5.hitTest(776,44) : null, hud: (document.getElementById('hud') || {}).textContent ? (document.getElementById('hud').textContent || '').slice(-400) : null, pomo: (document.getElementById('gp-pomo-label') || {}).textContent, ring: (function(){var e=document.getElementById('gp-pomo-ring');if(!e)return null;var r=e.getBoundingClientRect();return [r.x,r.y,r.width,r.height];})(), corner: (function(){var e=document.querySelector('.corner-se');if(!e)return null;var r=e.getBoundingClientRect();return [r.x,r.y,r.width,r.height];})(), zoom: getComputedStyle(document.documentElement).zoom, at779: (function(){var e=document.elementFromPoint(714,779);return e&&(e.id||e.className);})(), at862: (function(){var e=document.elementFromPoint(714,862);return e&&(e.id||e.className);})(), card: (function(){var e=document.getElementById('gp-pomo');if(!e)return null;var r=e.getBoundingClientRect();return [r.x,r.y,r.width,r.height];})(), quads: (window.__rt5 && window.__rt5.quad) ? [2,3,4,5,6,7,8,9,10,11,12].map(function(i){var q=window.__rt5.quad(i);return q?[i,q.map(function(p){return [Math.round(p.x),Math.round(p.y)];})]:null;}).filter(Boolean) : null, hits: (window.__rt5 && window.__rt5.hitTest) ? [[716,453],[700,450],[660,450],[620,470],[560,600],[520,650],[600,700],[480,600],[760,300],[700,250],[941,137],[1386,178]].map(function(p){return [p[0],p[1],window.__rt5.hitTest(p[0],p[1])];}) : null, tracks: (window.__rt5 && window.__rt5.tracks) ? window.__rt5.tracks() : null, pos: (window.__rt5 && window.__rt5.posXform) ? window.__rt5.posXform() : null, clampLog: window.__wxClampLog || []})") { result, error in
                        dlog("[WebRendererBridge] EVENTLOG screen=\(screen) result=\(String(describing: result)) error=\(String(describing: error))")
                    }
                }
            }
            return
        }
        guard floats.count == 128 else { return }
        var sb = "if(window.__wxUpdateAudioBuf)window.__wxUpdateAudioBuf(["
        sb.reserveCapacity(1200)
        for i in 0..<128 { if i > 0 { sb.append(",") }; sb.append(String(format: "%.4f", floats[i])) }
        sb.append("]);")
        let js = sb
        for (_, state) in screenStates where state.isLoaded {
            guard let webView = state.webView else { continue }
            DispatchQueue.main.async { [weak webView] in
                webView?.evaluateJavaScript(js) { _, error in
                    if let error { dlog("[WebRendererBridge] pushAudioFrame JS error: \(error)") }
                }
            }
        }
    }

    /// 推送 Now Playing 元数据到所有已加载的 Web 壁纸。
    /// 参数与 WE Media Integration 对齐；JSON 经 base64 注入避免转义问题。
    func pushMediaUpdate(
        enabled: Bool,
        title: String,
        artist: String,
        albumTitle: String,
        state: Int,
        position: Double,
        duration: Double,
        rate: Double
    ) {
        let payload: [String: Any] = [
            "enabled": enabled,
            "title": title,
            "artist": artist,
            "albumTitle": albumTitle,
            "state": state,
            "position": position,
            "duration": duration,
            "rate": rate
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              case let b64 = data.base64EncodedString() else { return }
        // 必须走 __wxParseB64JSON：裸 atob+JSON.parse 会把中文 title 解成 Latin-1 乱码
        let js = "(function(){try{var o=(window.__wxParseB64JSON?window.__wxParseB64JSON('\(b64)'):JSON.parse(atob('\(b64)')));if(o&&window.__wxPushMediaUpdate)window.__wxPushMediaUpdate(o);}catch(e){}})();"
        for (_, st) in screenStates where st.isLoaded {
            guard let webView = st.webView else { continue }
            DispatchQueue.main.async { [weak webView] in
                webView?.evaluateJavaScript(js, completionHandler: nil)
            }
        }
    }

    func pushMediaThumbnail(_ thumbnail: String) {
        let payload: [String: Any] = ["thumbnail": thumbnail]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              case let b64 = data.base64EncodedString() else { return }
        let js = "(function(){try{var o=(window.__wxParseB64JSON?window.__wxParseB64JSON('\(b64)'):JSON.parse(atob('\(b64)')));if(o&&window.__wxPushMediaThumbnail)window.__wxPushMediaThumbnail(o);}catch(e){}})();"
        for (_, st) in screenStates where st.isLoaded {
            guard let webView = st.webView else { continue }
            DispatchQueue.main.async { [weak webView] in
                webView?.evaluateJavaScript(js, completionHandler: nil)
            }
        }
    }


    func pushMediaLyrics(
        hasLyrics: Bool,
        title: String,
        artist: String,
        songId: String,
        storefront: String,
        source: String,
        lines: [IPCLyricLine]
    ) {
        var lineArr: [[String: Any]] = []
        lineArr.reserveCapacity(lines.count)
        for ln in lines {
            var d: [String: Any] = ["start": ln.start, "text": ln.text]
            if let end = ln.end { d["end"] = end }
            lineArr.append(d)
        }
        let payload: [String: Any] = [
            "hasLyrics": hasLyrics,
            "title": title,
            "artist": artist,
            "songId": songId,
            "storefront": storefront,
            "source": source,
            "lineCount": lines.count,
            "lines": lineArr
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              case let b64 = data.base64EncodedString() else { return }
        let js = "(function(){try{var o=(window.__wxParseB64JSON?window.__wxParseB64JSON('\(b64)'):JSON.parse(atob('\(b64)')));if(o&&window.__wxPushMediaLyrics)window.__wxPushMediaLyrics(o);}catch(e){}})();"
        for (_, st) in screenStates where st.isLoaded {
            guard let webView = st.webView else { continue }
            DispatchQueue.main.async { [weak webView] in
                webView?.evaluateJavaScript(js, completionHandler: nil)
            }
        }
    }

    func pushMediaLyricsLine(
        index: Int,
        text: String,
        nextText: String,
        previousText: String,
        start: Double,
        end: Double?,
        progress: Double,
        elapsedTime: Double,
        hasLine: Bool
    ) {
        var payload: [String: Any] = [
            "index": index,
            "text": text,
            "nextText": nextText,
            "previousText": previousText,
            "start": start,
            "progress": progress,
            "elapsedTime": elapsedTime,
            "hasLine": hasLine
        ]
        if let end { payload["end"] = end }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              case let b64 = data.base64EncodedString() else { return }
        let js = "(function(){try{var o=(window.__wxParseB64JSON?window.__wxParseB64JSON('\(b64)'):JSON.parse(atob('\(b64)')));if(o&&window.__wxPushMediaLyricsLine)window.__wxPushMediaLyricsLine(o);}catch(e){}})();"
        for (_, st) in screenStates where st.isLoaded {
            guard let webView = st.webView else { continue }
            DispatchQueue.main.async { [weak webView] in
                webView?.evaluateJavaScript(js, completionHandler: nil)
            }
        }
    }

    @discardableResult
    func applyUserProperties(jsonString: String, screen: Int = 0) -> Bool {
        screenStates[screen]?.injectedPropertiesJSON = jsonString
        guard let state = screenStates[screen], state.isLoaded, let webView = state.webView else { return false }
        let encoded = Data(jsonString.utf8).base64EncodedString()
        let source = "(function(){try{var props=JSON.parse(atob(\"\(encoded)\"));if(window.wallpaperPropertyListener&&typeof window.wallpaperPropertyListener.applyUserProperties==='function'){window.wallpaperPropertyListener.applyUserProperties(props);return true;}}catch(e){}return false;})();"
        webView.evaluateJavaScript(source) { result, _ in
            dlog("[WebRendererBridge] applyUserProperties screen=\(screen) result=\(String(describing: result))")
        }
        return true
    }

    /// Host-only presentation updates still work while the page is paused.
    @discardableResult
    func applyCrop(
        crop: [Double]?,
        viewport: [Double]?,
        cropTiled: Bool?,
        letterboxColorHex: String?,
        cropRevision: UInt64?,
        screen: Int = 0
    ) -> Bool {
        guard var state = screenStates[screen],
              let contentView = state.window?.contentView,
              state.cropContainer != nil, state.webView != nil else { return false }
        if let cropRevision, cropRevision < state.lastCropRevision {
            dlog("[WebRendererBridge] Ignored stale crop screen=\(screen) revision=\(cropRevision) latest=\(state.lastCropRevision)")
            return true
        }
        let tiled = cropTiled ?? false
        guard WebPresentationRect.validSource(crop),
              WebPresentationRect.validViewport(viewport),
              (!tiled || (crop != nil && viewport != nil)) else {
            dlog("[WebRendererBridge] Rejected malformed crop payload screen=\(screen) revision=\(cropRevision ?? 0); preserving prior layout")
            return false
        }
        let layout = WebCropLayout.make(
            crop: crop, viewport: viewport, cropTiled: cropTiled,
            letterboxColorHex: letterboxColorHex
        )
        guard WebPresentationGeometry.make(
            sourceSize: contentView.bounds.size, targetSize: contentView.bounds.size,
            crop: layout.crop, viewport: layout.viewport, tiled: layout.tiled
        ) != nil else {
            dlog("[WebRendererBridge] Rejected crop geometry / tile budget screen=\(screen) revision=\(cropRevision ?? 0); preserving prior layout (maxAxis=256 maxTotal=65536)")
            return false
        }
        if bridgedMouseDownScreen == screen { cancelBridgedMouseDown() }
        state.cropLayout = layout
        if let cropRevision { state.lastCropRevision = cropRevision }
        screenStates[screen] = state
        return applyCropLayout(for: screen)
    }

    @discardableResult
    private func applyCropLayout(for screen: Int) -> Bool {
        guard let state = screenStates[screen],
              let contentView = state.window?.contentView,
              let cropContainer = state.cropContainer,
              let webView = state.webView else { return false }
        let targetSize = contentView.bounds.size
        let layout = state.cropLayout
        // The whole screen's logical points define the Web document viewport.
        // Never infer source dimensions from a video, image or canvas element.
        guard let geometry = WebPresentationGeometry.make(
            sourceSize: targetSize, targetSize: targetSize,
            crop: layout.crop, viewport: layout.viewport, tiled: layout.tiled
        ) else {
            dlog("[WebRendererBridge] Rejected crop geometry / tile budget screen=\(screen); preserving prior host layout")
            return false
        }
        let viewport = geometry.viewportFrame
        contentView.layer?.backgroundColor = layout.letterboxColor.cgColor
        cropContainer.frame = CGRect(
            x: viewport.minX, y: targetSize.height - viewport.maxY,
            width: viewport.width, height: viewport.height
        )
        let sourceFrame = CGRect(origin: .zero, size: targetSize)
        if webView.frame != sourceFrame { webView.frame = sourceFrame }
        cropContainer.apply(geometry)
        let crop = layout.crop
        let cropText = String(format: "%.4f,%.4f,%.4f,%.4f", crop.x, crop.y, crop.w, crop.h)
        dlog("[WebRendererBridge] crop geometry screen=\(screen) revision=\(state.lastCropRevision) host=native source=\(Int(targetSize.width))x\(Int(targetSize.height)) crop=\(cropText) tiled=\(layout.tiled) copies=\(geometry.columns)x\(geometry.rows)")
        return true
    }

    func stop(screen: Int = 0) {
        guard var state = screenStates[screen] else { return }
        if bridgedMouseDownScreen == screen { cancelBridgedMouseDown() }
        state.firstFrameSettleGeneration &+= 1
        state.isPaused = false
        // 必须先调用 pendingCompletion 再置 nil，否则 IPC 响应永远不会发回给 CLI client
        // （CLI client 的 recv() 会一直阻塞直到 35s 超时）
        state.pendingCompletion?(false)
        state.pendingCompletion = nil
        state.videoGeometryWork?.cancel()
        state.videoGeometryWork = nil
        state.webView?.configuration.userContentController.removeScriptMessageHandler(forName: Self.videoGeometryHandler)
        state.webView?.stopLoading()
        state.webView?.navigationDelegate = nil
        state.webView?.removeFromSuperview()
        state.webView = nil
        state.cropContainer?.removeFromSuperview()
        state.cropContainer = nil
        state.window?.close()
        state.window = nil
        state.isLoaded = false
        if let dir = state.extractedPKGDir { try? FileManager.default.removeItem(at: dir); state.extractedPKGDir = nil }
        if let dir = state.mergedDependencyDir { try? FileManager.default.removeItem(at: dir); state.mergedDependencyDir = nil }
        state.projectContentDir = nil
        state.injectedPropertiesJSON = nil
        screenStates[screen] = state
    }

    func stopAll() {
        for s in Array(screenStates.keys) { stop(screen: s) }
        stopMouseEventBridge()
        screenStates.removeAll()
        if let dockDefaultsObserver {
            DistributedNotificationCenter.default().removeObserver(dockDefaultsObserver)
            self.dockDefaultsObserver = nil
        }
        if let screenGeometryObserver {
            NotificationCenter.default.removeObserver(screenGeometryObserver)
            self.screenGeometryObserver = nil
        }
    }

    var loadedScreens: [Int] { screenStates.filter { $0.value.isLoaded }.map { $0.key } }

    // MARK: - Mouse Event Bridge (全局一组 monitor，分发到所有屏幕的 webView)

    private var globalMouseMonitors: [Any] = []
    private var windowlessDesktopEventTap: CFMachPort?
    private var windowlessDesktopEventSource: CFRunLoopSource?

    private func startWindowlessDesktopEventTap() {
        let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .mouseMoved, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap,
            options: .listenOnly, eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let bridge = Unmanaged<WebRendererBridge>.fromOpaque(context).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = bridge.windowlessDesktopEventTap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }
                // Unlike NSEvent's reconstructed CGEvent, this is the original
                // system event: its target PID still identifies the real receiver.
                // 隐藏桌面图标后空白桌面点击可能完全无接收窗，目标进程也不一定是
                // Finder（27.x 实测）。放行无接收窗事件，除非目标是普通 App
                // （其透明/无边框窗不报接收窗）；系统进程（Finder/Dock/
                // WindowManager 等）即桌面本体，放行。
                let targetPID = event.getIntegerValueField(.eventTargetUnixProcessID)
                let targetIsRegularApp: Bool = {
                    guard targetPID > 0,
                          let app = NSRunningApplication(processIdentifier: pid_t(targetPID)) else { return false }
                    return app.activationPolicy == .regular
                }()
                // 透明/无边框全屏窗（驱动 overlay、启动器面板等）不报接收窗，
                // 目标进程也可能是普通 App；几何上指针不在任何普通 App 在屏窗口
                // 上时仍视为桌面空白，否则这类覆盖层会永久挡住壁纸交互。
                let geometricDesktop = !WebRendererBridge.windowlessPointHitsRegularApp(event.location)
                guard event.getIntegerValueField(.mouseEventWindowUnderMousePointer) == 0,
                      event.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent) == 0,
                      !targetIsRegularApp || geometricDesktop,
                      let mouseEvent = NSEvent(cgEvent: event) else {
                    return Unmanaged.passUnretained(event)
                }
                let name: String
                switch type {
                case .leftMouseDown: name = "mousedown"
                case .leftMouseUp: name = "mouseup"
                case .mouseMoved: name = "mousemove"
                case .scrollWheel: name = "wheel"
                default: return Unmanaged.passUnretained(event)
                }
                bridge.dispatchMouseEvent(mouseEvent, type: name, windowlessDesktopTarget: true)
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            dlog("[WebRendererBridge] windowless desktop event tap unavailable ax=\(AXIsProcessTrusted())")
            return
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return
        }
        windowlessDesktopEventTap = tap
        windowlessDesktopEventSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        dlog("[WebRendererBridge] windowless desktop event tap installed (listen-only)")
    }
    private var lastGlobalMouseMoveTime: TimeInterval = 0
    private var finderDesktopWindowIDs: Set<Int> = []
    /// 「隐藏桌面图标」期间，点击落在 WindowManager 的 Wallpaper 全屏层。
    private var wallpaperLayerDesktopWindowIDs: Set<Int> = []
    /// 部分 macOS 版本桌面点击由 Dock 进程的全屏窗口接收（隐藏图标后实测）。
    private var dockDesktopWindowIDs: Set<Int> = []
    /// 壁纸扩展当选后，桌面点击由 WallpaperAgent 的全屏宿主窗接收
    /// （Offscreen Wallpaper Window，2026-11-24 实测）。
    private var wallpaperAgentDesktopWindowIDs: Set<Int> = []
    private var bridgedMouseDownScreen: Int?
    private var loggedFinderHitTestFailure = false
    /// AX 未授权时的降级只报告一次，避免每次点击刷日志。
    private var loggedAccessibilityFallback = false
    // MARK: 点击/权限诊断（2026-10-28）：权限变化追踪 + 高频事件聚合，避免 mousemove 刷爆 1MB 日志预算。
    private var lastAXTrustedForLog: Bool?
    private var mouseForwardedCounts: [String: Int] = [:]
    private var mouseDroppedCounts: [String: Int] = [:]
    private var lastMouseSummaryTime: TimeInterval = 0
    /// 最近一次 Finder hit-test 的细节，供 mousedown 丢弃日志归因（AX error / subrole），避免重复打 AX 调用。
    private var lastFinderHitDetail: String = "n/a"

    private func startMouseEventBridge(for screen: Int) {
        guard screenStates[screen]?.window != nil, screenStates[screen]?.webView != nil else {
            dlog("[WebRendererBridge] mouse bridge NOT started screen=\(screen) reason=no-window-or-webview")
            return
        }
        // Bake / offscreen surfaces must not receive cursor parallax or click injection.
        guard screenStates[screen]?.isOffscreen != true else {
            dlog("[WebRendererBridge] mouse bridge NOT started screen=\(screen) reason=offscreen")
            return
        }
        if !globalMouseMonitors.isEmpty {
            dlog("[WebRendererBridge] mouse bridge already running, screen=\(screen) joined ax=\(AXIsProcessTrusted()) monitors=\(globalMouseMonitors.count)")
            return
        }
        refreshFinderDesktopWindowIDs()
        startWindowlessDesktopEventTap()
        let ax = AXIsProcessTrusted()
        lastAXTrustedForLog = ax
        lastMouseSummaryTime = CFAbsoluteTimeGetCurrent()
        dlog("[WebRendererBridge] mouse bridge START screen=\(screen) accessibility=\(ax) FinderDesktopWindows=\(finderDesktopWindowIDs.sorted()) wallpaperLayer=\(wallpaperLayerDesktopWindowIDs.sorted()) dockDesktop=\(dockDesktopWindowIDs.sorted()) agentDesktop=\(wallpaperAgentDesktopWindowIDs.sorted()) loadedScreens=\(loadedScreens.sorted())")
        let eventTypes: [(NSEvent.EventTypeMask, String)] = [
            (.leftMouseDown, "mousedown"), (.leftMouseUp, "mouseup"),
            (.mouseMoved, "mousemove"), (.scrollWheel, "wheel")
        ]
        var installedGlobal = 0
        var installedLocal = 0
        for (eventType, type) in eventTypes {
            let gmon = NSEvent.addGlobalMonitorForEvents(matching: eventType, handler: { [weak self] event in
                guard let self else { return }
                // The raw tap exclusively owns windowless desktop events (system
                // receiver). Letting this duplicate down through would cancel the
                // already bridged press. Windowless events aimed at regular apps
                // are not tap-owned; they fall through and get dropped by the gate.
                if self.windowlessDesktopEventTap != nil, event.windowNumber == 0,
                   event.cgEvent?.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent) == 0,
                   !Self.isRegularAppTarget(event) {
                    return
                }
                self.dispatchMouseEvent(event, type: type)
            })
            if let gmon { globalMouseMonitors.append(gmon); installedGlobal += 1 }
            else {
                dlog("[WebRendererBridge] mouse bridge global monitor FAILED type=\(type) ax=\(AXIsProcessTrusted())")
            }
            let lmon = NSEvent.addLocalMonitorForEvents(matching: eventType, handler: { [weak self] event -> NSEvent? in
                self?.dispatchMouseEvent(event, type: type)
                return event
            })
            if let lmon { globalMouseMonitors.append(lmon); installedLocal += 1 }
            else {
                dlog("[WebRendererBridge] mouse bridge local monitor FAILED type=\(type)")
            }
        }
        dlog("[WebRendererBridge] mouse bridge monitors installed global=\(installedGlobal)/4 local=\(installedLocal)/4 ax=\(ax)")
        // JS 桥存在性探针：区分“事件没进来”与“进来但页面没桥”。只打一次，不进热路径。
        if let webView = screenStates[screen]?.webView {
            webView.evaluateJavaScript("String(typeof window.__wxMouseBridge)") { result, error in
                if let error {
                    dlog("[WebRendererBridge] mouse JS bridge probe screen=\(screen) error=\(error)")
                } else {
                    dlog("[WebRendererBridge] mouse JS bridge probe screen=\(screen) typeof=\(String(describing: result))")
                }
            }
        }
    }

    private func flushMouseSummary(force: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        guard force || now - lastMouseSummaryTime >= 10 else { return }
        lastMouseSummaryTime = now
        if mouseForwardedCounts.isEmpty && mouseDroppedCounts.isEmpty { return }
        let fwd = mouseForwardedCounts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        let drop = mouseDroppedCounts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        dlog("[WebRendererBridge] mouse summary 10s fwd{\(fwd)} drop{\(drop)} ax=\(AXIsProcessTrusted()) finder=\(finderDesktopWindowIDs.sorted()) wallpaperLayer=\(wallpaperLayerDesktopWindowIDs.sorted()) dock=\(dockDesktopWindowIDs.sorted()) agent=\(wallpaperAgentDesktopWindowIDs.sorted())")
        mouseForwardedCounts.removeAll()
        mouseDroppedCounts.removeAll()
    }

    private func stopMouseEventBridge() {
        cancelBridgedMouseDown()
        if let source = windowlessDesktopEventSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap = windowlessDesktopEventTap { CFMachPortInvalidate(tap) }
        windowlessDesktopEventSource = nil
        windowlessDesktopEventTap = nil
        for monitor in globalMouseMonitors { NSEvent.removeMonitor(monitor) }
        globalMouseMonitors.removeAll()
        finderDesktopWindowIDs.removeAll()
        wallpaperLayerDesktopWindowIDs.removeAll()
        dockDesktopWindowIDs.removeAll()
        wallpaperAgentDesktopWindowIDs.removeAll()
        lastGlobalMouseMoveTime = 0
        loggedFinderHitTestFailure = false
        loggedAccessibilityFallback = false
        lastAXTrustedForLog = nil
        flushMouseSummary(force: true)
    }

    private func refreshFinderDesktopWindowIDs() {
        let desktopIconLevel = Int(CGWindowLevelForKey(.desktopIconWindow))
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
            as? [[String: Any]] ?? []
        var finderIDs: Set<Int> = []
        var wallpaperIDs: Set<Int> = []
        var dockIDs: Set<Int> = []
        var agentIDs: Set<Int> = []
        for info in windows {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int,
                  let app = NSRunningApplication(processIdentifier: pid_t(pid)),
                  let windowID = info[kCGWindowNumber as String] as? Int else { continue }
            // Finder 图标层：桌面图标显示时点击落在这里（现有逻辑）。
            if app.bundleIdentifier == "com.apple.finder",
               info[kCGWindowLayer as String] as? Int == desktopIconLevel {
                finderIDs.insert(windowID)
            }
            // 「隐藏桌面图标」会把 Finder CreateDesktop 关掉，Finder 不再创建桌面窗口，
            // 点击落到 WindowManager 的全屏 Wallpaper 层。接受这一层，Web 壁纸才能继续收到点击；
            // 普通 App 窗口不在此列，行为不变。
            if app.bundleIdentifier == "com.apple.WindowManager",
               (info[kCGWindowName as String] as? String) == "Wallpaper",
               info[kCGWindowLayer as String] as? Int ?? 0 < desktopIconLevel {
                wallpaperIDs.insert(windowID)
            }
            // 隐藏桌面图标后部分 macOS 版本由 Dock 进程的全屏窗口接收桌面点击
            // （27.x 实测：Finder 无桌面窗、WindowManager Wallpaper 层不收事件）。
            // 只认覆盖整屏的 Dock 窗口；普通 App 窗口不在此列，行为不变。
            if app.bundleIdentifier == "com.apple.dock",
               let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
               let bx = bounds["X"], let by = bounds["Y"],
               let bw = bounds["Width"], let bh = bounds["Height"],
               NSScreen.screens.contains(where: {
                   abs($0.frame.minX - bx) < 1 && abs($0.frame.minY - by) < 1 &&
                   abs($0.frame.width - bw) < 1 && abs($0.frame.height - bh) < 1
               }) {
                dockIDs.insert(windowID)
            }
            // 壁纸扩展被系统选中后，桌面点击改落 WallpaperAgent 的全屏宿主窗
            // （Offscreen Wallpaper Window，layer 比 Wallpaper 层还低一级；
            // 2026-11-24 实测：扩展当选后整屏 mousedown target 都是它）。
            // 该窗是桌面本体，只认覆盖整屏的窗口；普通 App 窗口不在此列。
            if app.bundleIdentifier == "com.apple.wallpaper.agent",
               let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
               let bx = bounds["X"], let by = bounds["Y"],
               let bw = bounds["Width"], let bh = bounds["Height"],
               NSScreen.screens.contains(where: {
                   abs($0.frame.minX - bx) < 1 && abs($0.frame.minY - by) < 1 &&
                   abs($0.frame.width - bw) < 1 && abs($0.frame.height - bh) < 1
               }) {
                agentIDs.insert(windowID)
            }
        }
        finderDesktopWindowIDs = finderIDs
        wallpaperLayerDesktopWindowIDs = wallpaperIDs
        dockDesktopWindowIDs = dockIDs
        wallpaperAgentDesktopWindowIDs = agentIDs
    }

    private func isBlankFinderDesktop(at event: NSEvent) -> Bool {
        guard let finderPID = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.finder"
        ).first?.processIdentifier else {
            lastFinderHitDetail = "no-finder-pid"
            return false
        }
        let point: CGPoint
        if let cgEvent = event.cgEvent {
            point = cgEvent.location
        } else {
            let mouse = NSEvent.mouseLocation
            point = CGPoint(x: mouse.x, y: (NSScreen.main?.frame.maxY ?? 0) - mouse.y)
        }
        let finder = AXUIElementCreateApplication(finderPID)
        AXUIElementSetMessagingTimeout(finder, 0.25)
        var hit: AXUIElement?
        let error = AXUIElementCopyElementAtPosition(
            finder, Float(point.x), Float(point.y), &hit
        )
        guard error == .success, let hit else {
            // 目标窗口已由 CGWindowList 确认是 Finder 桌面层，AX 只用来区分图标。
            // AX 失败（如 -25204 超时）时与未授权分支同样降级放行，不再整批丢点击。
            lastFinderHitDetail = "ax-error=\(error.rawValue)"
            if !loggedFinderHitTestFailure {
                dlog("[WebRendererBridge] Finder desktop hit test unavailable (AX error=\(error.rawValue)); forwarding desktop clicks without blank-area check")
                loggedFinderHitTestFailure = true
            }
            return true
        }
        var roleValue: CFTypeRef?
        var subroleValue: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(hit, kAXRoleAttribute as CFString, &roleValue)
        _ = AXUIElementCopyAttributeValue(hit, kAXSubroleAttribute as CFString, &subroleValue)
        let role = (roleValue as? String) ?? "nil"
        let subrole = (subroleValue as? String) ?? "nil"
        lastFinderHitDetail = "role=\(role) subrole=\(subrole)"
        if subrole == "AXDesktop" { return true }
        // 只排除桌面图标及其标签。旧逻辑要求 subrole == AXDesktop，
        // macOS 26.x 上空白桌面命中的元素没有 subrole，导致所有点击被当成点在图标上丢弃。
        return !Self.finderDesktopIconRoles.contains(role)
    }

    /// Finder 桌面图标（AXImage）与图标名（AXTextField / AXStaticText）等可交互元素。
    private static let finderDesktopIconRoles: Set<String> = [
        "AXImage", "AXTextField", "AXStaticText", "AXButton"
    ]

    /// 事件的原始目标进程是否为普通 App。NSEvent 会把目标 PID 改写成本进程，
    /// 故由调用方从原始 CGEvent 取 PID 传入；nil 表示无法判定。
    private static func isRegularAppTarget(_ event: NSEvent) -> Bool {
        guard let cg = event.cgEvent else { return false }
        let pid = cg.getIntegerValueField(.eventTargetUnixProcessID)
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid_t(pid)) else { return false }
        return app.activationPolicy == .regular
    }

    /// 无接收窗事件的几何兜底：指针不在任何普通 App 的在屏窗口上，即视为桌面空白。
    /// CGWindowList 顺序为前后序，首个命中即最上层；系统进程窗口（Dock 条、菜单栏、
    /// 通知中心等）不算遮挡——它们要么自己接收事件（target != 0 走白名单），
    /// 要么不拦截点击。App 的透明/无边框窗不报接收窗，靠这里排除。
    private static func windowlessPointHitsRegularApp(_ point: CGPoint) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
            as? [[String: Any]] ?? []
        for info in windows {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? Int,
                  let app = NSRunningApplication(processIdentifier: pid_t(pid)),
                  app.activationPolicy == .regular,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let bx = bounds["X"], let by = bounds["Y"],
                  let bw = bounds["Width"], let bh = bounds["Height"] else { continue }
            if CGRect(x: bx, y: by, width: bw, height: bh).contains(point) { return true }
        }
        return false
    }

    /// 返回 (命中, 原因, targetWindow)。原因供点击丢弃日志归因，调用方热路径外只打 click 类型。
    private func eventTargetCheck(_ event: NSEvent, window: NSWindow, requireBlank: Bool, windowlessDesktopTarget: Bool = false, originalTargetPID: Int64? = nil) -> (Bool, String, Int) {
        let target = event.windowNumber != 0
            ? event.windowNumber
            : Int(event.cgEvent?.getIntegerValueField(
                .mouseEventWindowUnderMousePointerThatCanHandleThisEvent
            ) ?? 0)
        if target == window.windowNumber { return (true, "self-window", target) }
        if isImmersionModeActive {
            // 沉浸模式下壁纸处于 screenSaver 层：若鼠标命中更高层（如浮动控制条 / HUD），不穿透给 Web 壁纸；
            // 其余区域直接转发交互，保证全屏纯享期间仍可点按 Web 交互元素。
            if target > 0,
               let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(target)) as? [[String: Any]],
               let info = list.first,
               let layer = info[kCGWindowLayer as String] as? Int,
               layer > Int(CGWindowLevelForKey(.screenSaverWindow)) {
                return (false, "immersion-above-overlay", target)
            }
            return (true, "immersion-desktop", target)
        }
        if target == 0 {
            // NSEvent rewrites the original receiver PID to this observer's PID.
            // Only the listen-only raw event tap may attest this windowless path.
            guard windowlessDesktopTarget else { return (false, "windowless-not-desktop", target) }
            if let pid = originalTargetPID, pid > 0,
               let app = NSRunningApplication(processIdentifier: pid_t(pid)),
               app.activationPolicy == .regular,
               Self.windowlessPointHitsRegularApp(event.cgEvent?.location ?? NSEvent.mouseLocation) {
                return (false, "windowless-app-target", target)
            }
            return (true, "windowless-desktop", target)
        }
        if !finderDesktopWindowIDs.contains(target),
           !wallpaperLayerDesktopWindowIDs.contains(target),
           !dockDesktopWindowIDs.contains(target),
           !wallpaperAgentDesktopWindowIDs.contains(target),
           requireBlank {
            // Finder 可能在壁纸加载后重建桌面窗，或用户刚切换隐藏桌面图标。
            let beforeFinder = finderDesktopWindowIDs
            let beforeWallpaper = wallpaperLayerDesktopWindowIDs
            let beforeDock = dockDesktopWindowIDs
            let beforeAgent = wallpaperAgentDesktopWindowIDs
            refreshFinderDesktopWindowIDs()
            if finderDesktopWindowIDs != beforeFinder || wallpaperLayerDesktopWindowIDs != beforeWallpaper || dockDesktopWindowIDs != beforeDock || wallpaperAgentDesktopWindowIDs != beforeAgent {
                dlog("[WebRendererBridge] mouse desktop windows changed finder=\(beforeFinder.sorted())->\(finderDesktopWindowIDs.sorted()) wallpaperLayer=\(beforeWallpaper.sorted())->\(wallpaperLayerDesktopWindowIDs.sorted()) dock=\(beforeDock.sorted())->\(dockDesktopWindowIDs.sorted()) agent=\(beforeAgent.sorted())->\(wallpaperAgentDesktopWindowIDs.sorted()) ax=\(AXIsProcessTrusted())")
            }
        }
        guard target > 0 else { return (false, "invalid-window", target) }
        let isFinderDesktop = finderDesktopWindowIDs.contains(target)
        let isWallpaperLayer = wallpaperLayerDesktopWindowIDs.contains(target)
        let isDockDesktop = dockDesktopWindowIDs.contains(target)
        let isAgentDesktop = wallpaperAgentDesktopWindowIDs.contains(target)
        guard isFinderDesktop || isWallpaperLayer || isDockDesktop || isAgentDesktop else {
            return (false, "target-not-finder-desktop", target)
        }
        // 隐藏桌面图标后 Finder 没有桌面窗口，点击落在 WindowManager 的
        // Wallpaper 全屏层、Dock 全屏接收窗或 WallpaperAgent 宿主窗。这几层
        // 不存在桌面图标，空白检查没有意义，直接转发。
        if (isWallpaperLayer || isDockDesktop || isAgentDesktop) && !isFinderDesktop {
            return (true, isDockDesktop ? "dock-desktop" : (isAgentDesktop ? "wallpaper-agent-desktop" : "wallpaper-layer-desktop"), target)
        }
        if !requireBlank { return (true, "finder-desktop", target) }
        // 目标已确认是 Finder 的桌面层窗口（此判定只依赖 CGWindowList，不看 AX）。
        // 但 `isBlankFinderDesktop` 需要辅助功能授权：daemon 由短命 client 进程 spawn 后
        // reparent 到 launchd，TCC 不把 App 的授权归给它，实测恒为 AX error=-25211 →
        // 点击会被全部丢弃，壁纸自身的 click 交互（角色动作 / 语音 / 音效）完全失效。
        // 降级：仍只在 Finder 桌面窗口上转发，只是不再区分「空白处」与「桌面图标」。
        // 点到图标时图标本身照常响应（monitor 不吞事件），壁纸只是多播一次动作。
        if !AXIsProcessTrusted() {
            if !loggedAccessibilityFallback {
                loggedAccessibilityFallback = true
                dlog("[WebRendererBridge] ⚠️ accessibility not granted; forwarding Finder-desktop clicks without blank-area check")
            }
            return (true, "finder-desktop-ax-fallback", target)
        }
        if isBlankFinderDesktop(at: event) {
            return (true, "finder-blank", target)
        } else {
            return (false, "finder-not-blank(\(lastFinderHitDetail))", target)
        }
    }

    private func eventTargetsDesktop(_ event: NSEvent, window: NSWindow, requireBlank: Bool) -> Bool {
        eventTargetCheck(event, window: window, requireBlank: requireBlank).0
    }

    private func cancelBridgedMouseDown() {
        guard let screen = bridgedMouseDownScreen else { return }
        bridgedMouseDownScreen = nil
        screenStates[screen]?.webView?.evaluateJavaScript("window.__wxMouseBridge && window.__wxMouseBridge.cancel();")
    }

    private func dispatchMouseEvent(_ event: NSEvent, type: String, windowlessDesktopTarget: Bool = false) {
        let originalTargetPID = event.cgEvent?.getIntegerValueField(.eventTargetUnixProcessID)
        // monitor 路径的无接收窗兜底：tap 只放行系统目标，这里补几何判定
        // （指针不在任何普通 App 在屏窗口上＝桌面空白），tap 已放行的不重复判。
        var windowlessAttest = windowlessDesktopTarget
        if !windowlessAttest, event.windowNumber == 0,
           event.cgEvent?.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent) == 0,
           !Self.windowlessPointHitsRegularApp(event.cgEvent?.location ?? NSEvent.mouseLocation) {
            windowlessAttest = true
        }
        if type == "mousedown" { cancelBridgedMouseDown() }
        if type == "mousemove" {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastGlobalMouseMoveTime < mouseMoveThrottle {
                mouseDroppedCounts["throttled-move", default: 0] += 1
                flushMouseSummary()
                return
            }
            lastGlobalMouseMoveTime = now
        }
        let isClick = (type == "mousedown" || type == "mouseup")
        // 权限变化检测：只在 click 路径查，mousemove 高频不查。变化必打一行，这是“权限失效”判读的主依据。
        if isClick {
            let ax = AXIsProcessTrusted()
            if let last = lastAXTrustedForLog, last != ax {
                dlog("[WebRendererBridge] mouse ⚠️ AX permission changed \(last)->\(ax) type=\(type)")
                // 授权状态翻转后允许降级/hit-test 日志重打一次，否则恢复授权也看不到。
                loggedAccessibilityFallback = false
                loggedFinderHitTestFailure = false
            }
            lastAXTrustedForLog = ax
        }
        let mouseLocation = NSEvent.mouseLocation
        var delivered = false
        // 逐屏失败只保留最后一条（click 直接打，高频只计数），避免多屏时日志翻倍。
        var dropReason = "no-active-screen"
        var dropTarget = -1
        var dropDetail = ""
        for (screen, state) in screenStates {
            // Offline bake uses a full-screen transparent window; never inject into it.
            guard !state.isOffscreen, !state.isPaused,
                  state.mouseCaptureSuppressionDepth == 0 else {
                dropReason = "suppressed"
                dropDetail = "offscreen=\(state.isOffscreen) paused=\(state.isPaused) suppress=\(state.mouseCaptureSuppressionDepth)"
                continue
            }
            guard state.isLoaded, let window = state.window, let webView = state.webView else {
                dropReason = "not-loaded"
                dropDetail = "loaded=\(state.isLoaded) hasWindow=\(state.window != nil) hasWebView=\(state.webView != nil)"
                continue
            }
            guard window.frame.contains(mouseLocation) else {
                dropReason = "outside-window"
                dropDetail = "screen=\(screen)"
                continue
            }
            if type == "mouseup" && bridgedMouseDownScreen != screen {
                dropReason = "mouseup-no-matching-mousedown"
                dropDetail = "bridgedDown=\(bridgedMouseDownScreen.map(String.init) ?? "nil") screen=\(screen)"
                continue
            }
            let (hit, reason, target) = eventTargetCheck(event, window: window, requireBlank: type != "mousemove", windowlessDesktopTarget: windowlessAttest, originalTargetPID: originalTargetPID)
            dropTarget = target
            guard hit else {
                dropReason = "target-not-desktop(\(reason))"
                dropDetail = "target=\(target) finder=\(finderDesktopWindowIDs.sorted()) screen=\(screen)"
                continue
            }
            let relX = mouseLocation.x - window.frame.origin.x
            let relY = mouseLocation.y - window.frame.origin.y
            // Keep Finder / desktop hit-test gates above this mapping. The host
            // geometry also rejects letterbox points before JavaScript dispatch.
            guard let geometry = state.cropContainer?.geometry,
                  let sourcePoint = geometry.sourcePoint(at: CGPoint(
                    x: relX, y: window.frame.height - relY
                  )) else {
                dropReason = "presentation-outside"
                dropDetail = "screen=\(screen)"
                continue
            }
            let webViewX = sourcePoint.x
            let webViewY = sourcePoint.y
            let xStr = String(Double(webViewX))
            let yStr = String(Double(webViewY))
            var script = "if(window.__wxMouseBridge){window.__wxMouseBridge.dispatch('" + type + "'," + xStr + "," + yStr + ",0"
            if type == "wheel" {
                let dxStr = String(Double(event.scrollingDeltaX))
                let dyStr = String(Double(event.scrollingDeltaY))
                script += "," + dxStr + "," + dyStr
            } else {
                script += ",0,0"
            }
            script += ");}else{('missing-bridge');}"
            if isClick {
                DispatchQueue.main.async { [weak webView] in
                    guard let webView else {
                        dlog("[WebRendererBridge] mouse \(type) JS-DROPPED reason=webview-released screen=\(screen)")
                        return
                    }
                    webView.evaluateJavaScript(script) { result, error in
                        if let error {
                            dlog("[WebRendererBridge] mouse \(type) JS error screen=\(screen): \(error)")
                        } else if (result as? String) == "missing-bridge" {
                            dlog("[WebRendererBridge] mouse \(type) DROPPED reason=js-bridge-missing screen=\(screen) web=(\(Int(webViewX)),\(Int(webViewY)))")
                        } else {
                            dlog("[WebRendererBridge] mouse \(type) JS-OK screen=\(screen) web=(\(Int(webViewX)),\(Int(webViewY))) result=\(String(describing: result))")
                        }
                    }
                }
            } else {
                DispatchQueue.main.async { [weak self, weak webView] in
                    webView?.evaluateJavaScript(script) { result, error in
                        guard let self else { return }
                        if let error {
                            self.mouseDroppedCounts["js-error", default: 0] += 1
                            // 错误文案只在首错打一行，避免 mousemove 每帧刷日志。
                            if self.mouseDroppedCounts["js-error"] == 1 {
                                dlog("[WebRendererBridge] mouse \(type) JS error screen=\(screen): \(error)")
                            }
                        } else if (result as? String) == "missing-bridge" {
                            self.mouseDroppedCounts["js-bridge-missing", default: 0] += 1
                        }
                    }
                }
            }
            if type == "mousedown" {
                bridgedMouseDownScreen = screen
                dlog("[WebRendererBridge] mouse mousedown forwarded screen=\(screen) web=(\(Int(webViewX)),\(Int(webViewY))) desktop=\(NSEvent.mouseLocation) target=\(target)(\(reason)) ax=\(AXIsProcessTrusted()) hit=\(lastFinderHitDetail)")
            } else if type == "mouseup" {
                bridgedMouseDownScreen = nil
                dlog("[WebRendererBridge] mouse mouseup forwarded screen=\(screen) web=(\(Int(webViewX)),\(Int(webViewY))) target=\(target)(\(reason)) ax=\(AXIsProcessTrusted())")
            } else if type == "wheel" {
                dlog("[WebRendererBridge] mouse wheel forwarded screen=\(screen) web=(\(Int(webViewX)),\(Int(webViewY))) dx=\(event.scrollingDeltaX) dy=\(event.scrollingDeltaY) ax=\(AXIsProcessTrusted())")
                // wheel 低频，直接打不计数，避免“滚轮不动”无据可查。
            } else {
                mouseForwardedCounts[type, default: 0] += 1
                flushMouseSummary()
            }
            delivered = true
            break
        }
        if !delivered {
            if isClick {
                dlog("[WebRendererBridge] mouse \(type) DROPPED reason=\(dropReason) \(dropDetail) desktop=\(mouseLocation) target=\(dropTarget) ax=\(AXIsProcessTrusted()) hit=\(lastFinderHitDetail) finder=\(finderDesktopWindowIDs.sorted()) loaded=\(loadedScreens.sorted())")
            } else if type == "wheel" {
                // wheel 同 click 处理：低频逐条，丢了也要看得见。
                dlog("[WebRendererBridge] mouse wheel DROPPED reason=\(dropReason) \(dropDetail) desktop=\(mouseLocation) target=\(dropTarget) ax=\(AXIsProcessTrusted())")
            } else {
                mouseDroppedCounts[dropReason, default: 0] += 1
                flushMouseSummary()
            }
        }
        if type == "mouseup" && !delivered { cancelBridgedMouseDown() }
    }

    private func applyUserPropertiesJSBody(b64EncodedJSON: String) -> String {
        "var props=JSON.parse(atob(\"\(b64EncodedJSON)\"));if(window.wallpaperPropertyListener&&typeof window.wallpaperPropertyListener.applyUserProperties==='function'){window.wallpaperPropertyListener.applyUserProperties(props);}"
    }

    private func makeApplyUserPropertiesScript(json: String) -> String? {
        guard let data = json.data(using: .utf8) else { return nil }
        let encoded = data.base64EncodedString()
        return "(function(){try{\(applyUserPropertiesJSBody(b64EncodedJSON: encoded))}catch(e){}})();"
    }

    private func runWebWallpaperBootstrap(screen: Int, completion: (() -> Void)? = nil) {
        guard let state = screenStates[screen], let webView = state.webView else { completion?(); return }
        var propsBlock = ""
        if let json = state.injectedPropertiesJSON,
           let data = json.data(using: .utf8) {
            let encoded = data.base64EncodedString()
            propsBlock = "try{\(applyUserPropertiesJSBody(b64EncodedJSON: encoded))}catch(e){}"
        }
        // Presentation belongs to native ancestor layers. Leave the host
        // document's layout, transforms, backgrounds and CSS dimensions alone.
        let source = """
        (function() {
          \(propsBlock)
          return true;
        })();
        """
        webView.evaluateJavaScript(source) { [weak self] _, _ in
            // Re-read current properties after async wallpaper initialization:
            // a design.json update may have arrived after the initial bootstrap.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self,
                      let webView = self.screenStates[screen]?.webView,
                      let json = self.screenStates[screen]?.injectedPropertiesJSON,
                      let reapply = self.makeApplyUserPropertiesScript(json: json) else {
                    return
                }
                webView.evaluateJavaScript(reapply) { _, _ in }
            }
            DispatchQueue.main.async { completion?() }
        }
    }

    /// 宿主确认新底图并等待有限采样窗口后，收口为不透明。
    /// 只更新现有窗口，不替换 WebView、不增加截图或内容叠层。
    func goOpaque(screen: Int) {
        guard let state = screenStates[screen],
              !state.isOffscreen,
              let window = state.window else {
            dlog("[WebRendererBridge] goOpaque screen=\(screen) no live window")
            return
        }
        guard window.alphaValue < 1 || !window.isOpaque else { return }
        window.alphaValue = 1
        window.isOpaque = true
        window.displayIfNeeded()
        CATransaction.flush()
        dlog("[WebRendererBridge] goOpaque applied screen=\(screen)（有限采样结束）")
    }

    /// 沉浸模式热切换：调整在线 Web 窗口层级（screenSaver ↔ desktopWindow），并记录状态供后续 loadWallpaper 继承。
    func setImmersionMode(_ enabled: Bool, screen: Int? = nil) {
        isImmersionModeActive = enabled
        let targetLevel = liveWindowLevel
        let targets: [Int]
        if let screen {
            targets = [screen]
        } else {
            targets = Array(screenStates.keys)
        }
        for idx in targets {
            guard let state = screenStates[idx],
                  !state.isOffscreen,
                  let window = state.window else { continue }
            window.level = targetLevel
            window.orderFrontRegardless()
        }
        dlog("[WebRendererBridge] setImmersionMode enabled=\(enabled) screens=\(targets)")
    }

    private func completeLiveWallpaperLoad(screen: Int) {
        guard let state = screenStates[screen],
              state.isLoaded,
              state.webView != nil else {
            return
        }
        state.pendingCompletion?(true)
        screenStates[screen]?.pendingCompletion = nil
        dlog("[WebRendererBridge] live Web load complete screen=\(screen)")
    }

    private func completeOfflineBakeLoad(screen: Int) {
        guard let state = screenStates[screen],
              state.isLoaded,
              state.webView != nil else {
            return
        }
        state.pendingCompletion?(true)
        screenStates[screen]?.pendingCompletion = nil
        dlog("[WebRendererBridge] offline Web load complete screen=\(screen)")
    }

    private func beginSettlingOfflineBakeFirstFrame(screen: Int) {
        // 不递增 generation：loadWallpaper 已为本次 set 分配 loadGeneration；
        // settle 复用同一 gen，便于 30s 超时与 stop 统一取消。
        let gen = screenStates[screen]?.firstFrameSettleGeneration ?? 0
        let t0 = Date()
        final class SettleState { var lastThumb: [UInt8]?; var stablePasses = 0; var lastImage: NSImage? }
        let ss = SettleState()
        func finish(_ image: NSImage?, reason: String) {
            guard self.screenStates[screen]?.firstFrameSettleGeneration == gen else { return }
            // 离线烘焙只需在内存中判断首帧稳定；不能写入在线 poster 的 /tmp capture 路径。
            let ok = image != nil
            // 页面已加载但截图失败/始终空白：仍返回成功，后续烘焙帧会在虚拟时钟下重新截图。
            if !ok, self.screenStates[screen]?.isLoaded == true {
                dlog("[WebRendererBridge] offline first-frame weak path screen=\(screen) reason=\(reason); treating as success")
            } else {
                dlog("[WebRendererBridge] offline first-frame settle screen=\(screen) reason=\(reason) hasImage=\(ok)")
            }
            self.screenStates[screen]?.pendingCompletion?(ok || self.screenStates[screen]?.isLoaded == true)
            self.screenStates[screen]?.pendingCompletion = nil
        }
        func scheduleStep() {
            guard self.screenStates[screen]?.firstFrameSettleGeneration == gen,
                  self.screenStates[screen]?.webView != nil else { return }
            let elapsed = Date().timeIntervalSince(t0)
            if elapsed >= OfflineBakeFirstFramePolicy.maxElapsed { finish(ss.lastImage, reason: "timeout"); return }
            self.snapshotWebView(screen: screen) { image in
                guard self.screenStates[screen]?.firstFrameSettleGeneration == gen else { return }
                guard let image = image else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + OfflineBakeFirstFramePolicy.pollInterval) { scheduleStep() }; return
                }
                ss.lastImage = image
                let thumb = self.grayscaleThumb(from: image, dimension: OfflineBakeFirstFramePolicy.thumbDimension)
                defer { if let t = thumb { ss.lastThumb = t } }
                if let prev = ss.lastThumb, let curr = thumb {
                    let diff = Self.meanAbsDiffGrayscale(prev, curr)
                    if diff < OfflineBakeFirstFramePolicy.diffThreshold, elapsed >= OfflineBakeFirstFramePolicy.minElapsed { ss.stablePasses += 1 }
                    else { ss.stablePasses = 0 }
                    if ss.stablePasses >= OfflineBakeFirstFramePolicy.stablePassesRequired { finish(image, reason: "stable"); return }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + OfflineBakeFirstFramePolicy.pollInterval) { scheduleStep() }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { scheduleStep() }
    }

    func snapshotWebView(screen: Int, completion: @escaping (NSImage?) -> Void) {
        guard let webView = screenStates[screen]?.webView else {
            completion(nil)
            return
        }
        if #available(macOS 11.0, *) {
            let config = WKSnapshotConfiguration()
            config.rect = CGRect(origin: .zero, size: webView.bounds.size)
            // 海报、锁屏和暂停静态帧保持 Web 壁纸的原始全画面，不跟随实时 crop 改动。
            webView.takeSnapshot(with: config) { image, _ in DispatchQueue.main.async { completion(image) } }
        } else {
            completion(nil)
        }
    }

    private func grayscaleThumb(from image: NSImage, dimension: Int) -> [UInt8]? {
        guard dimension > 0 else { return nil }
        let target = NSSize(width: dimension, height: dimension)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: dimension, pixelsHigh: dimension,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.clear.set(); NSRect(origin: .zero, size: target).fill()
        image.draw(in: NSRect(origin: .zero, size: target), from: NSRect(origin: .zero, size: image.size),
                   operation: .copy, fraction: 1.0, respectFlipped: false, hints: [.interpolation: NSImageInterpolation.low])
        NSGraphicsContext.restoreGraphicsState()
        var out = [UInt8](repeating: 0, count: dimension * dimension)
        for y in 0..<dimension { for x in 0..<dimension {
            guard let c = rep.colorAt(x: x, y: y) else { continue }
            out[y * dimension + x] = UInt8(min(255, max(0, (c.redComponent * 0.299 + c.greenComponent * 0.587 + c.blueComponent * 0.114) * 255.0)))
        } }
        return out
    }

    private static func meanAbsDiffGrayscale(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var sum = 0; for i in 0..<a.count { sum += abs(Int(a[i]) - Int(b[i])) }
        return Double(sum) / Double(a.count * 255)
    }

    private func saveImage(_ image: NSImage, screen: Int = 0) -> Bool {
        guard screen >= 0 else {
            dlog("[WebRendererBridge] refusing to write capture for invalid screen=\(screen)")
            return false
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        let path = primaryCapturePath(for: screen)
        do { try png.write(to: URL(fileURLWithPath: path), options: .atomic); return true }
        catch { return false }
    }

    private func saveBitmap(_ bitmap: NSBitmapImageRep, screen: Int = 0) -> Bool {
        guard screen >= 0 else {
            dlog("[WebRendererBridge] refusing to write bitmap capture for invalid screen=\(screen)")
            return false
        }
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        let path = primaryCapturePath(for: screen)
        do { try png.write(to: URL(fileURLWithPath: path), options: .atomic); return true }
        catch { return false }
    }

    func captureFrame(screen: Int = 0, completion: ((Bool) -> Void)? = nil) {
        guard screen >= 0 else {
            dlog("[WebRendererBridge] refusing capture request for invalid screen=\(screen)")
            completion?(false)
            return
        }
        guard let state = screenStates[screen], state.webView != nil else {
            completion?(false)
            return
        }
        let generation = state.firstFrameSettleGeneration
        let suppressMouse = !state.isOffscreen
        if suppressMouse {
            screenStates[screen]?.mouseCaptureSuppressionDepth += 1
        }
        snapshotWebView(screen: screen) { [weak self] image in
            guard let self,
                  var currentState = self.screenStates[screen],
                  currentState.firstFrameSettleGeneration == generation else {
                completion?(false)
                return
            }
            if suppressMouse {
                currentState.mouseCaptureSuppressionDepth = max(0, currentState.mouseCaptureSuppressionDepth - 1)
                self.screenStates[screen] = currentState
            }
            guard let image else {
                completion?(false)
                return
            }
            completion?(self.saveImage(image, screen: screen))
        }
    }

    func captureImage(screen: Int, completion: @escaping (NSImage?) -> Void) {
        snapshotWebView(screen: screen, completion: completion)
    }

    func windowID(for screen: Int) -> CGWindowID? {
        guard let window = screenStates[screen]?.window,
              window.windowNumber > 0 else {
            return nil
        }
        return CGWindowID(window.windowNumber)
    }

    func resolveOfflineBakeMediaAudioPlan(
        screen: Int,
        fallbackStartOffset: TimeInterval = 0,
        completion: @escaping (WebOfflineBakeMediaAudioPlan?) -> Void
    ) {
        guard let state = screenStates[screen],
              let webView = state.webView else {
            completion(nil)
            return
        }
        let projectContentDir = state.projectContentDir
        let js = """
        (function() {
          try {
            var candidates = Array.prototype.slice.call(document.querySelectorAll('video,audio'))
              .map(function(el) {
                return {
                  source: String(el.currentSrc || el.src || ''),
                  originalMuted: el.__wxBakeOriginalMuted === true,
                  volume: Number(el.volume || 0),
                  paused: !!el.paused,
                  ended: !!el.ended,
                  loop: !!el.loop,
                  currentTime: Number(el.currentTime || 0),
                  videoWidth: Number(el.videoWidth || 0),
                  videoHeight: Number(el.videoHeight || 0),
                  readyState: Number(el.readyState || 0)
                };
              })
              .filter(function(el) {
                return !!el.source
                  && !el.originalMuted
                  && el.volume > 0
                  && el.readyState >= 2
                  && !el.paused
                  && !el.ended;
              })
              .sort(function(a, b) {
                var scoreA = (a.paused ? 0 : 1000000) + a.videoWidth * a.videoHeight;
                var scoreB = (b.paused ? 0 : 1000000) + b.videoWidth * b.videoHeight;
                return scoreB - scoreA;
              });
            return JSON.stringify(candidates.length ? candidates[0] : null);
          } catch (e) {
            return 'null';
          }
        })();
        """
        webView.evaluateJavaScript(js) { result, _ in
            guard let text = result as? String,
                  let data = text.data(using: .utf8),
                  let probe = try? JSONDecoder().decode(WebOfflineBakeMediaAudioProbe.self, from: data),
                  let url = URL(string: probe.source),
                  url.isFileURL,
                  FileManager.default.fileExists(atPath: url.path) else {
                let fallback = projectContentDir.flatMap {
                    Self.resolveProjectBackgroundAudioPlan(
                        contentDir: $0,
                        startOffset: fallbackStartOffset
                    )
                }
                DispatchQueue.main.async { completion(fallback) }
                return
            }
            let plan = WebOfflineBakeMediaAudioPlan(
                sourceURL: url,
                volume: max(0, min(1, probe.volume)),
                loops: probe.loop,
                startOffset: max(0, probe.currentTime.isFinite ? probe.currentTime : 0)
            )
            DispatchQueue.main.async { completion(plan) }
        }
    }

    /// Some Workshop authors create BGM through script-managed `Audio` objects.
    /// If their initialization fails before a DOM media element exists, recover the
    /// intended looping background track from the authored script and property defaults.
    private static func resolveProjectBackgroundAudioPlan(
        contentDir: URL,
        startOffset: TimeInterval = 0
    ) -> WebOfflineBakeMediaAudioPlan? {
        let projectURL = contentDir.appendingPathComponent("project.json")
        guard let projectData = try? Data(contentsOf: projectURL),
              let project = try? JSONSerialization.jsonObject(with: projectData) as? [String: Any],
              let general = project["general"] as? [String: Any],
              let properties = general["properties"] as? [String: Any] else {
            return nil
        }

        let backgroundVolume = properties.reduce(into: Double?.none) { result, item in
            let key = item.key.lowercased()
            guard key.contains("bgm") || key.contains("music") else { return }
            guard key.contains("volume"),
                  let descriptor = item.value as? [String: Any],
                  let value = Self.numericPropertyValue(descriptor["value"]) else {
                return
            }
            result = value > 1 ? value / 100 : value
        }
        guard let backgroundVolume, backgroundVolume > 0 else {
            return nil
        }

        let ignoredScriptNames = Set(["spine-player.js", "spine-player4.1.js"])
        let scriptURLs = (try? FileManager.default.contentsOfDirectory(
            at: contentDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ))?.filter {
            $0.pathExtension.lowercased() == "js"
                && !ignoredScriptNames.contains($0.lastPathComponent.lowercased())
        } ?? []

        let expression = try? NSRegularExpression(
            pattern: #"new\s+Audio\s*\(\s*["']([^"']+\.(?:aac|flac|m4a|mp3|ogg|opus|wav))["']\s*\)"#,
            options: [.caseInsensitive]
        )
        guard let expression else { return nil }

        var best: (url: URL, score: Int, loops: Bool)?
        for scriptURL in scriptURLs {
            guard let scriptData = try? Data(contentsOf: scriptURL),
                  let source = String(data: scriptData, encoding: .utf8)
                    ?? String(data: scriptData, encoding: .isoLatin1) else {
                continue
            }
            let nsSource = source as NSString
            let fullRange = NSRange(location: 0, length: nsSource.length)
            for match in expression.matches(in: source, options: [], range: fullRange) {
                guard match.numberOfRanges >= 2 else { continue }
                let relativePath = nsSource.substring(with: match.range(at: 1))
                let candidateURL: URL
                if let absoluteURL = URL(string: relativePath), absoluteURL.isFileURL {
                    candidateURL = absoluteURL
                } else {
                    candidateURL = contentDir.appendingPathComponent(relativePath)
                }
                guard FileManager.default.fileExists(atPath: candidateURL.path) else {
                    continue
                }

                let before = max(0, match.range.location - 240)
                let after = min(nsSource.length, NSMaxRange(match.range) + 360)
                let context = nsSource.substring(with: NSRange(location: before, length: after - before))
                    .lowercased()
                var score = 0
                if context.range(of: #"\bbgm\b|\bbackground\s*music\b"#, options: .regularExpression) != nil {
                    score += 160
                }
                if context.range(of: #"\bloop\s*=\s*true\b"#, options: .regularExpression) != nil {
                    score += 80
                }
                let fileName = candidateURL.lastPathComponent.lowercased()
                if fileName.range(of: #"bgm|music|soundtrack|ost"#, options: .regularExpression) != nil {
                    score += 60
                }
                if fileName.range(of: #"click|voice|idle|clicked|_se|soundeffect"#, options: .regularExpression) != nil {
                    score -= 240
                }
                guard score >= 160 else { continue }

                let loops = context.range(of: #"\bloop\s*=\s*true\b"#, options: .regularExpression) != nil
                if best == nil || score > best!.score {
                    best = (candidateURL, score, loops)
                }
            }
        }

        guard let best else { return nil }
        dlog(
            "[WebRendererBridge] offline bake recovered script BGM: \(best.url.lastPathComponent) score=\(best.score)"
        )
        return WebOfflineBakeMediaAudioPlan(
            sourceURL: best.url,
            volume: max(0, min(1, backgroundVolume)),
            loops: best.loops,
            startOffset: max(0, startOffset)
        )
    }

    private static func numericPropertyValue(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber:
            return number.doubleValue
        case let string as String:
            return Double(string.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    /// Freeze the page's current media state before the capture stream begins.
    ///
    /// Only media that the wallpaper itself had already started are resumed later.
    /// This avoids accidentally playing click / idle voice tracks during a bake.
    func prepareOfflineBakeRealtimeMedia(
        screen: Int,
        completion: @escaping (Bool) -> Void
    ) {
        guard let webView = screenStates[screen]?.webView else {
            completion(false)
            return
        }
        let token = UUID().uuidString
        let js = """
        (function() {
          try {
            var token = '\(token)';
            var media = Array.prototype.slice.call(document.querySelectorAll('video,audio'));
            var loopVideos = media.filter(function(el) {
              return el instanceof HTMLVideoElement
                && !!el.loop
                && !!String(el.currentSrc || el.src || '');
            });
            var openingCandidates = media.filter(function(el) {
              return el instanceof HTMLVideoElement
                && !el.loop
                && (!el.paused || !!el.autoplay)
                && !!String(el.currentSrc || el.src || '')
                && el.readyState >= 2
                && isFinite(el.duration)
                && el.duration > 0;
            }).sort(function(a, b) {
              return (b.videoWidth * b.videoHeight) - (a.videoWidth * a.videoHeight);
            });
            // Skip an opening only when the page has a concrete looping video to
            // transition into. A single non-looping video may be the actual wallpaper.
            var opening = loopVideos.length && openingCandidates.length
              ? openingCandidates[0] : null;
            window.__wxBakeRealtimeState = {
              token: token,
              openingIndex: opening ? media.indexOf(opening) : -1,
              loopVideoIndexes: loopVideos.map(function(el) { return media.indexOf(el); })
            };
            var waits = media.map(function(el) {
              return new Promise(function(resolve) {
                try {
                  el.__wxBakeShouldResume = !el.paused || !!el.autoplay;
                  el.pause();
                  if (!isFinite(el.duration) || el.duration <= 0
                    || (isFinite(el.currentTime) && Math.abs(el.currentTime) <= 0.0005)) {
                    resolve();
                    return;
                  }
                  var done = false;
                  var timer = setTimeout(finish, 1200);
                  function finish() {
                    if (done) return;
                    done = true;
                    clearTimeout(timer);
                    try { el.removeEventListener('seeked', finish); } catch (e) {}
                    resolve();
                  }
                  el.addEventListener('seeked', finish, { once: true });
                  el.currentTime = 0;
                  if (!el.seeking && isFinite(el.currentTime)
                    && Math.abs(el.currentTime) <= 0.0005) {
                    finish();
                  }
                } catch (e) {
                  resolve();
                }
              });
            });
            Promise.all(waits).then(function() {
              window.__wxBakeRealtimeReadyToken = token;
            }, function() {
              window.__wxBakeRealtimeReadyToken = token;
            });
            return true;
          } catch (e) {
            return false;
          }
        })();
        """
        webView.evaluateJavaScript(js) { result, _ in
            guard (result as? Bool) == true else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            self.waitForOfflineBakeRealtimeToken(
                webView: webView,
                token: token,
                completion: completion
            )
        }
    }

    func startOfflineBakeRealtimeMedia(
        screen: Int,
        warmup: TimeInterval,
        completion: @escaping (Bool) -> Void
    ) {
        guard let webView = screenStates[screen]?.webView else {
            completion(false)
            return
        }
        let token = UUID().uuidString
        let js = """
        (function() {
          try {
            var token = '\(token)';
            var warmupMS = \(Int(max(0, warmup * 1_000).rounded()));
            var media = Array.prototype.slice.call(document.querySelectorAll('video,audio'));
            var state = window.__wxBakeRealtimeState || {};
            var opening = state.openingIndex >= 0 ? media[state.openingIndex] : null;
            var loopVideos = Array.isArray(state.loopVideoIndexes)
              ? state.loopVideoIndexes.map(function(index) { return media[index]; }).filter(Boolean)
              : [];

            function play(el) {
              try {
                var p = el.play();
                if (p && typeof p.catch === 'function') p.catch(function(){});
              } catch (e) {}
            }

            // The page owns the media topology. Resume only the elements that were
            // active at the stable load point; script event handlers can start their
            // own successor media (for example, opening.onended -> loop.play()).
            media.forEach(function(el) {
              if (el !== opening && el.__wxBakeShouldResume) play(el);
            });

            if (opening && isFinite(opening.duration) && opening.duration > 0) {
              try {
                opening.currentTime = Math.max(
                  0,
                  opening.duration - Math.min(0.08, opening.duration * 0.1)
                );
              } catch (e) {}
              play(opening);
            }

            var settled = false;
            var startedAt = Date.now();
            var transitionDeadlineMS = 2500;
            function finish() {
              if (settled) return;
              settled = true;
              setTimeout(function() {
                window.__wxBakeRealtimeStartedToken = token;
              }, warmupMS);
            }
            function loopIsRunning() {
              return loopVideos.some(function(el) {
                return el && el.readyState >= 2 && !el.paused && !el.ended;
              });
            }
            function waitForStableLoop() {
              if (!opening || loopIsRunning() || Date.now() - startedAt >= transitionDeadlineMS) {
                finish();
                return;
              }
              setTimeout(waitForStableLoop, 25);
            }
            waitForStableLoop();
          } catch (e) {}
          return true;
        })();
        """
        webView.evaluateJavaScript(js) { _, _ in
            self.waitForOfflineBakeRealtimeStartToken(
                webView: webView,
                token: token,
                completion: completion
            )
        }
    }

    private func waitForOfflineBakeRealtimeToken(
        webView: WKWebView,
        token: String,
        attempt: Int = 0,
        completion: @escaping (Bool) -> Void
    ) {
        let escapedToken = token.replacingOccurrences(of: "'", with: "\\'")
        let js = "window.__wxBakeRealtimeReadyToken === '\(escapedToken)';"
        webView.evaluateJavaScript(js) { result, _ in
            if (result as? Bool) == true {
                DispatchQueue.main.async { completion(true) }
                return
            }
            if attempt >= 240 {
                DispatchQueue.main.async { completion(false) }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self, weak webView] in
                guard let self, let webView else {
                    completion(false)
                    return
                }
                self.waitForOfflineBakeRealtimeToken(
                    webView: webView,
                    token: token,
                    attempt: attempt + 1,
                    completion: completion
                )
            }
        }
    }

    private func waitForOfflineBakeRealtimeStartToken(
        webView: WKWebView,
        token: String,
        attempt: Int = 0,
        completion: @escaping (Bool) -> Void
    ) {
        let escapedToken = token.replacingOccurrences(of: "'", with: "\\'")
        let js = "window.__wxBakeRealtimeStartedToken === '\(escapedToken)';"
        webView.evaluateJavaScript(js) { result, _ in
            if (result as? Bool) == true {
                DispatchQueue.main.async { completion(true) }
                return
            }
            // Opening transition (up to 2.5s) + the steady-state warmup can exceed
            // the old 8s limit before the recorder is intentionally armed.
            if attempt >= 750 {
                DispatchQueue.main.async { completion(false) }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self, weak webView] in
                guard let self, let webView else {
                    completion(false)
                    return
                }
                self.waitForOfflineBakeRealtimeStartToken(
                    webView: webView,
                    token: token,
                    attempt: attempt + 1,
                    completion: completion
                )
            }
        }
    }

    /// Enable offline-bake virtual clock (no-op if script missing).
    func enableOfflineBakeClock(screen: Int, completion: (() -> Void)? = nil) {
        guard let webView = screenStates[screen]?.webView else {
            completion?()
            return
        }
        webView.evaluateJavaScript(
            "(function(){try{if(window.__wxBakeClock){window.__wxBakeClock.enable();return true;}return false;}catch(e){return false;}})();"
        ) { _, _ in
            DispatchQueue.main.async { completion?() }
        }
    }

    /// Samples the active HTML video's presented-frame cadence before bake mode freezes media.
    func probeOfflineBakeMediaFrameRate(
        screen: Int,
        completion: @escaping (Double?) -> Void
    ) {
        guard let webView = screenStates[screen]?.webView else {
            completion(nil)
            return
        }
        let js = """
        (function() {
          try {
            if (!window.__wxBakeClock
                || typeof window.__wxBakeClock.probeMediaFrameRate !== 'function') {
              return Promise.resolve(null);
            }
            return window.__wxBakeClock.probeMediaFrameRate();
          } catch (e) {
            return Promise.resolve(null);
          }
        })();
        """
        webView.evaluateJavaScript(js) { result, _ in
            let value = (result as? NSNumber)?.doubleValue
            DispatchQueue.main.async {
                completion(value?.isFinite == true && (value ?? 0) >= 10 ? value : nil)
            }
        }
    }

    /// Advance wallpaper content time to `seconds`, then wait for real rAF paints.
    /// Real rAF keeps Spine/WebGL loops alive. This also awaits media seek/present before
    /// returning, so the snapshot corresponds to the requested virtual content timestamp.
    func setOfflineBakeContentTime(
        screen: Int,
        seconds: Double,
        paintFrames: Int = 2,
        completion: (() -> Void)? = nil
    ) {
        guard let webView = screenStates[screen]?.webView else {
            completion?()
            return
        }
        let ms = max(0, seconds) * 1000.0
        let frames = max(1, paintFrames)
        let token = UUID().uuidString
        // `evaluateJavaScript` does not reliably await a returned JavaScript Promise.
        // Start the async page work, then poll a token written only after media seek + paint.
        let js = String(
            format: """
            (function(){
              try {
                if (!window.__wxBakeClock
                    || typeof window.__wxBakeClock.advanceAndPaint !== 'function') return false;
                window.__wxBakeClock.advanceAndPaint(%.3f, %d, '%@');
                return true;
              } catch (e) { return false; }
            })();
            """,
            ms,
            frames,
            token
        )
        webView.evaluateJavaScript(js) { result, _ in
            guard (result as? Bool) == true else {
                DispatchQueue.main.async { completion?() }
                return
            }
            self.waitForOfflineBakeFrameReady(
                webView: webView,
                token: token,
                completion: completion
            )
        }
    }

    private func waitForOfflineBakeFrameReady(
        webView: WKWebView,
        token: String,
        attempt: Int = 0,
        completion: (() -> Void)?
    ) {
        let escapedToken = token.replacingOccurrences(of: "'", with: "\\'")
        let js = """
        Boolean(window.__wxBakeClock
          && window.__wxBakeClock.lastReadyToken === '\(escapedToken)');
        """
        webView.evaluateJavaScript(js) { result, _ in
            if (result as? Bool) == true || attempt >= 240 {
                DispatchQueue.main.async { completion?() }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self, weak webView] in
                guard let self, let webView else {
                    completion?()
                    return
                }
                self.waitForOfflineBakeFrameReady(
                    webView: webView,
                    token: token,
                    attempt: attempt + 1,
                    completion: completion
                )
            }
        }
    }

}

// MARK: - Offline Web Bake

private enum WebOfflineBakeError: LocalizedError {
    case invalidArguments(String)
    case rendererFailed(String)
    case writerFailed(String)
    case captureFailed
    case streamCaptureFailed(String)
    case screenCapturePermissionDenied

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let message): return message
        case .rendererFailed(let message): return message
        case .writerFailed(let message): return message
        case .captureFailed: return "无法从 Web 渲染器捕获画面"
        case .streamCaptureFailed(let message): return message
        case .screenCapturePermissionDenied:
            return "需要「屏幕录制」权限才能烘焙 Web 壁纸：请到「系统设置 → 隐私与安全性 → 屏幕录制」中勾选 WaifuX，勾选后重启应用再试"
        }
    }
}

private struct WebOfflineBakeMediaAudioProbe: Decodable {
    let source: String
    let volume: Double
    let loop: Bool
    let currentTime: Double
}

private struct WebOfflineBakeMediaAudioPlan {
    let sourceURL: URL
    let volume: Double
    let loops: Bool
    var startOffset: TimeInterval = 0
}

/// Records a display-backed Web window at its actual compositor cadence. Unlike
/// `WKWebView.takeSnapshot`, SCStream delivers new WindowServer frames only when
/// the page has genuinely presented them, so Web videos are not converted into
/// a fixed-FPS sequence of stale snapshots.
private final class WebRealtimeStreamRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct Options {
        let windowID: CGWindowID
        let width: Int
        let height: Int
        let duration: TimeInterval
        let maximumFrameRate: Double
        let outputURL: URL
        let captureReady: () -> Void
    }

    private let options: Options
    private let progress: (Int, TimeInterval) -> Void
    private let completion: (Result<Void, Error>) -> Void
    private let sampleQueue = DispatchQueue(label: "com.waifux.web-bake.stream")

    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var firstPresentationTime: CMTime?
    /// 首帧记录一次 SCK 交付尺寸，用于判断是否发生了隐式缩放。
    private var loggedCaptureBufferSize = false
    private var lastPresentationTimeValue: CMTimeValue?
    private var writtenFrameCount = 0
    private var writerBackpressureDropCount = 0
    private var isFinishing = false
    private var didComplete = false
    private var isRecording = false

    init(
        options: Options,
        progress: @escaping (Int, TimeInterval) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        self.options = options
        self.progress = progress
        self.completion = completion
    }

    func start() {
        Task {
            do {
                try FileManager.default.createDirectory(
                    at: options.outputURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? FileManager.default.removeItem(at: options.outputURL)

                let writer = try AVAssetWriter(outputURL: options.outputURL, fileType: .mp4)
                let input = AVAssetWriterInput(
                    mediaType: .video,
                    outputSettings: [
                        AVVideoCodecKey: AVVideoCodecType.h264,
                        AVVideoWidthKey: options.width,
                        AVVideoHeightKey: options.height,
                        AVVideoCompressionPropertiesKey: [
                            AVVideoAverageBitRateKey: Self.averageBitRate(
                                width: options.width,
                                height: options.height,
                                fps: 60
                            ),
                            AVVideoExpectedSourceFrameRateKey: 60,
                            AVVideoMaxKeyFrameIntervalKey: 120,
                            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                            AVVideoAllowFrameReorderingKey: false
                        ] as [String: Any]
                    ]
                )
                // ScreenCaptureKit supplies the source at compositor cadence. Treat it as
                // real time so AVAssetWriter keeps its hardware encode path draining instead
                // of accumulating a large offline backlog.
                input.expectsMediaDataInRealTime = true
                let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                    assetWriterInput: input,
                    sourcePixelBufferAttributes: [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                        kCVPixelBufferWidthKey as String: options.width,
                        kCVPixelBufferHeightKey as String: options.height
                    ]
                )
                guard writer.canAdd(input) else {
                    throw WebOfflineBakeError.writerFailed("无法添加 Web 流视频编码输入")
                }
                writer.add(input)
                guard writer.startWriting() else {
                    throw WebOfflineBakeError.writerFailed(writer.error?.localizedDescription ?? "无法启动 Web 流视频编码")
                }
                writer.startSession(atSourceTime: .zero)
                self.writer = writer
                self.videoInput = input
                self.adaptor = adaptor

                let content = try await SCShareableContent.current
                guard let window = content.windows.first(where: { $0.windowID == options.windowID }) else {
                    throw WebOfflineBakeError.streamCaptureFailed("ScreenCaptureKit 未找到 Web 烘焙窗口")
                }
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let configuration = SCStreamConfiguration()
                configuration.width = options.width
                configuration.height = options.height
                // Keep the output at standard display/video cadence. The source PTS
                // remain intact, so 59.56fps workshop media is not forced through
                // a seek/pause resampling loop.
                let rate = max(1, min(120, options.maximumFrameRate))
                configuration.minimumFrameInterval = CMTime(
                    value: 1,
                    timescale: CMTimeScale(rate.rounded())
                )
                configuration.pixelFormat = kCVPixelFormatType_32BGRA
                configuration.queueDepth = 8
                configuration.scalesToFit = true
                configuration.showsCursor = false
                configuration.ignoreShadowsSingleWindow = true
                configuration.ignoreGlobalClipSingleWindow = true
                // `.nominal` 按内容的「名义分辨率」抓（窗口点尺寸 = 1x），再被
                // scalesToFit 放大到配置里的 2x 目标尺寸，等于先降采样再插值放大。
                // 实测同构图对比：实时渲染 lapMean=2.12 / lapVar=171，
                // 烘焙成片只有 1.08 / 15（边缘能量差一个数量级），成片明显发虚。
                // `.best` 按原生 backing 像素抓，2x 屏下窗口正好是目标尺寸，无需二次缩放。
                configuration.captureResolution = .best
                // 显示器是 Display P3 时，SCK 默认按显示器色彩空间交付像素；成片不带
                // 色域标记，播放端按 BT.709 解释 → P3 数值被当 709 显示，彩色内容
                // （人物肤色、发丝、裙摆高光）整体掉饱和度。
                // 实测同构图平均饱和度：实时 0.1777 / 烘焙 0.1372（低 23%）；
                // 而把同一张实时截图走一遍 H.264 4:2:0 编码只损失 1.7%（0.1747），
                // 说明降饱和来自采集色域而不是编码压缩。
                // 网页内容本身是 sRGB，这里让 SCK 直接交付 sRGB，与编码端的 709 假设对齐。
                configuration.colorSpaceName = CGColorSpace.sRGB

                let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
                self.stream = stream
                DispatchQueue.main.async {
                    self.options.captureReady()
                }
                try await stream.startCapture()
            } catch {
                finish(.failure(error))
            }
        }
    }

    func beginRecording() {
        sampleQueue.async { [weak self] in
            guard let self, !self.isFinishing else { return }
            self.firstPresentationTime = nil
            self.lastPresentationTimeValue = nil
            self.isRecording = true
        }
    }

    func failIfNoFirstFrame(after timeout: TimeInterval) {
        sampleQueue.asyncAfter(deadline: .now() + max(1, timeout)) { [weak self] in
            guard let self,
                  !self.isFinishing,
                  self.writtenFrameCount == 0 else {
                return
            }
            self.finish(.failure(
                WebOfflineBakeError.streamCaptureFailed(
                    "ScreenCaptureKit 未在限定时间内返回 Web 烘焙画面"
                        + "（可能是屏幕录制权限未生效，或烘焙窗口未被系统合成；windowID=\(self.options.windowID)）"
                )
            ))
        }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen,
              CMSampleBufferIsValid(sampleBuffer),
              let pixelBuffer = sampleBuffer.imageBuffer else {
            return
        }
        guard !isFinishing,
              isRecording,
              let writer,
              let videoInput,
              let adaptor,
              writer.status == .writing else {
            return
        }

        let sourceTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard sourceTime.isValid else { return }
        // 一次性记录 SCK 实际交付的像素尺寸：与 writer 目标尺寸不一致即代表
        // 中间发生了缩放（.nominal 曾导致 1x 抓取再放大，成片发虚）。
        if !loggedCaptureBufferSize, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            loggedCaptureBufferSize = true
            let bw = CVPixelBufferGetWidth(buffer)
            let bh = CVPixelBufferGetHeight(buffer)
            let attachments = CVBufferCopyAttachments(buffer, .shouldNotPropagate) as? [String: Any]
            let cs = attachments.flatMap { $0[kCVImageBufferCGColorSpaceKey as String] }.map { "\($0)" } ?? "none"
            fputs(
                "[web-bake] capture buffer=\(bw)x\(bh) target=\(options.width)x\(options.height) colospace=\(cs)\n",
                stderr
            )
        }
        if firstPresentationTime == nil {
            firstPresentationTime = sourceTime
        }
        guard let firstPresentationTime else { return }
        let elapsed = CMTimeGetSeconds(CMTimeSubtract(sourceTime, firstPresentationTime))
        guard elapsed.isFinite else { return }

        if elapsed >= options.duration {
            finishWriting()
            return
        }
        guard videoInput.isReadyForMoreMediaData else {
            writerBackpressureDropCount += 1
            return
        }
        // Preserve the compositor's real cadence. ScreenCaptureKit occasionally emits
        // repeated timestamps around transactions, so normalize only those collisions.
        let relativeSourceTime = CMTimeSubtract(sourceTime, firstPresentationTime)
        let scaledSourceTime = CMTimeConvertScale(
            relativeSourceTime,
            timescale: 600,
            method: .roundHalfAwayFromZero
        )
        let presentationTimeValue = max(
            scaledSourceTime.value,
            (lastPresentationTimeValue ?? -1) + 1
        )
        let presentationTime = CMTime(
            value: presentationTimeValue,
            timescale: 600
        )
        guard adaptor.append(pixelBuffer, withPresentationTime: presentationTime) else {
            finish(.failure(
                WebOfflineBakeError.writerFailed(
                    writer.error?.localizedDescription ?? "写入 Web 流视频帧失败"
                )
            ))
            return
        }

        writtenFrameCount += 1
        lastPresentationTimeValue = presentationTimeValue
        progress(writtenFrameCount, elapsed)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard !isFinishing else { return }
        finish(.failure(WebOfflineBakeError.streamCaptureFailed(error.localizedDescription)))
    }

    private func finishWriting() {
        guard !isFinishing else { return }
        isFinishing = true
        let stream = stream
        Task {
            try? await stream?.stopCapture()
            guard let writer, let videoInput else {
                finish(.failure(WebOfflineBakeError.writerFailed("Web 流视频编码器未初始化")))
                return
            }
            videoInput.markAsFinished()
            nonisolated(unsafe) let completedWriter = writer
            writer.finishWriting { [weak self] in
                guard let self else { return }
                if completedWriter.status == .completed, self.writtenFrameCount > 0 {
                    fputs(
                        "[web-bake] compositor stream writer-backpressure-drops=\(self.writerBackpressureDropCount)\n",
                        stderr
                    )
                    fflush(stderr)
                    self.finish(.success(()))
                } else {
                    self.finish(.failure(
                        WebOfflineBakeError.writerFailed(
                            completedWriter.error?.localizedDescription ?? "Web 流视频编码完成失败"
                        )
                    ))
                }
            }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        guard !didComplete else { return }
        didComplete = true
        isFinishing = true
        if case .failure = result {
            let activeStream = stream
            Task {
                try? await activeStream?.stopCapture()
            }
            writer?.cancelWriting()
            try? FileManager.default.removeItem(at: options.outputURL)
        }
        completion(result)
    }

    private static func averageBitRate(width: Int, height: Int, fps: Double) -> Int {
        let raw = Double(max(1, width) * max(1, height)) * max(15, fps) * 0.10
        return Int(min(max(raw, 8_000_000), 100_000_000))
    }
}

/// Receives interleaved stereo Int16 PCM from the offline WKWebView and writes it as
/// AAC through the same `AVAssetWriter` used for the baked video.
private final class WebOfflineBakeAudioRecorder {
    private static let channels = 2
    private static let bytesPerSample = MemoryLayout<Int16>.size
    private static let bytesPerFrame = channels * bytesPerSample
    private static let silenceChunkFrames = 4_096

    private let sampleRate: Double
    private let timescale: CMTimeScale
    private let maximumFrameCount: Int64

    private weak var audioInput: AVAssetWriterInput?
    private var formatDescription: CMAudioFormatDescription?
    private var pendingPCM: [Data] = []
    private var acceptedFrameCount: Int64 = 0
    private var writtenFrameCount: Int64 = 0
    private var capturedPCMChunkCount = 0
    private var capturedPCMFrameCount: Int64 = 0
    private var isCaptureOpen = false
    private var finishRequested = false
    private var endReceived = false
    private var inputMarkedFinished = false
    private var retryScheduled = false
    private var finishCompletion: (() -> Void)?

    init(sampleRate: Double, duration: TimeInterval) {
        let normalizedRate = sampleRate.isFinite && sampleRate >= 8_000
            ? sampleRate
            : 48_000
        self.sampleRate = normalizedRate
        self.timescale = CMTimeScale(max(8_000, min(192_000, normalizedRate.rounded())))
        self.maximumFrameCount = Int64(
            max(0, (max(0, duration) * normalizedRate).rounded(.toNearestOrAwayFromZero))
        )
    }

    func makeWriterInput() -> AVAssetWriterInput {
        let input = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: Self.channels,
                AVEncoderBitRateKey: 192_000
            ]
        )
        input.expectsMediaDataInRealTime = false
        audioInput = input
        return input
    }

    func beginCapture() {
        isCaptureOpen = true
        finishRequested = false
        endReceived = false
    }

    func receiveStart() {
        isCaptureOpen = true
    }

    func receivePCM(sampleRate: Double, channels: Int, base64PCM: String) {
        guard isCaptureOpen,
              !inputMarkedFinished,
              channels == Self.channels,
              abs(sampleRate - self.sampleRate) < 100,
              let decoded = Data(base64Encoded: base64PCM),
              !decoded.isEmpty else {
            return
        }
        let completeFrames = decoded.count / Self.bytesPerFrame
        guard completeFrames > 0 else { return }

        let remaining = maximumFrameCount - acceptedFrameCount
        guard remaining > 0 else { return }
        let acceptedFrames = min(Int64(completeFrames), remaining)
        let acceptedBytes = Int(acceptedFrames) * Self.bytesPerFrame
        let data = acceptedBytes == decoded.count ? decoded : decoded.prefix(acceptedBytes)

        pendingPCM.append(Data(data))
        acceptedFrameCount += acceptedFrames
        capturedPCMChunkCount += 1
        capturedPCMFrameCount += acceptedFrames
        drainPendingPCM()
    }

    func receiveEnd() {
        endReceived = true
        finishIfReady()
    }

    func finishCapture(completion: @escaping () -> Void) {
        guard !inputMarkedFinished else {
            completion()
            return
        }
        finishRequested = true
        finishCompletion = completion
        // A malformed page may never send `end`; preserve a valid file rather than
        // blocking the bake forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.finishIfReady(force: true)
        }
        finishIfReady()
    }

    func cancel() {
        isCaptureOpen = false
        pendingPCM.removeAll()
        finishCompletion = nil
    }

    private func finishIfReady(force: Bool = false) {
        guard finishRequested, !inputMarkedFinished,
              endReceived || force else {
            return
        }
        isCaptureOpen = false
        appendSilenceToDuration()
        drainPendingPCM()
    }

    private func appendSilenceToDuration() {
        let missing = maximumFrameCount - acceptedFrameCount
        guard missing > 0 else { return }
        var remaining = missing
        while remaining > 0 {
            let frames = min(Int64(Self.silenceChunkFrames), remaining)
            pendingPCM.append(Data(repeating: 0, count: Int(frames) * Self.bytesPerFrame))
            acceptedFrameCount += frames
            remaining -= frames
        }
    }

    private func drainPendingPCM() {
        guard let audioInput else {
            markFinished()
            return
        }
        while !pendingPCM.isEmpty, audioInput.isReadyForMoreMediaData {
            let data = pendingPCM.removeFirst()
            guard appendPCM(data) else {
                dlog("[WebOfflineBakeAudioRecorder] Failed to append PCM sample buffer")
                pendingPCM.removeAll()
                markFinished()
                return
            }
        }
        if !pendingPCM.isEmpty {
            scheduleDrainRetry()
        } else if finishRequested && (endReceived || !isCaptureOpen) {
            markFinished()
        }
    }

    private func scheduleDrainRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.retryScheduled = false
            self.drainPendingPCM()
        }
    }

    private func markFinished() {
        guard !inputMarkedFinished else { return }
        inputMarkedFinished = true
        audioInput?.markAsFinished()
        fputs(
            "[web-bake] audio pcm chunks=\(capturedPCMChunkCount) frames=\(capturedPCMFrameCount) padded=\(max(0, acceptedFrameCount - capturedPCMFrameCount))\n",
            stderr
        )
        fflush(stderr)
        let completion = finishCompletion
        finishCompletion = nil
        completion?()
    }

    private func appendPCM(_ data: Data) -> Bool {
        guard let audioInput,
              let formatDescription = makeFormatDescription() else {
            return false
        }
        let frames = data.count / Self.bytesPerFrame
        guard frames > 0 else { return true }

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else {
            return false
        }
        let replaceStatus = data.withUnsafeBytes { bytes -> OSStatus in
            guard let baseAddress = bytes.baseAddress else {
                return kCMBlockBufferBadPointerParameterErr
            }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: data.count
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else {
            return false
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: timescale),
            presentationTimeStamp: CMTime(value: writtenFrameCount, timescale: timescale),
            decodeTimeStamp: .invalid
        )
        var sampleSize = Self.bytesPerFrame
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: frames,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr,
              let sampleBuffer,
              audioInput.append(sampleBuffer) else {
            return false
        }
        writtenFrameCount += Int64(frames)
        return true
    }

    private func makeFormatDescription() -> CMAudioFormatDescription? {
        if let formatDescription { return formatDescription }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(timescale),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(Self.bytesPerFrame),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(Self.bytesPerFrame),
            mChannelsPerFrame: UInt32(Self.channels),
            mBitsPerChannel: UInt32(Self.bytesPerSample * 8),
            mReserved: 0
        )
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &description
        )
        guard status == noErr else { return nil }
        formatDescription = description
        return description
    }
}

private final class WebOfflineBakeRunner {
    struct Options {
        let path: String
        let width: Int
        let height: Int
        /// `nil` means profile the loaded wallpaper's active video cadence.
        let requestedFPS: Double?
        let duration: TimeInterval
        let outputURL: URL
        let userPropertiesJSON: String?
        let overrideMinuteOfDay: Int?
    }

    private let options: Options
    private let completion: (Result<Void, Error>) -> Void
    private let renderer = WebRendererBridge.shared
    /// 目标进度帧数（以 60fps 近似显示进度；实际成片保留合成器 PTS）。
    private var totalFrameCount = 0
    /// 旧快照烘焙的内容时间步长；保留仅为兼容旧实现。
    private var contentFrameInterval: TimeInterval = 1.0 / 60.0
    private var effectiveFPS: Double = 60

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var mediaAudioPlan: WebOfflineBakeMediaAudioPlan?
    private var temporaryOutputURL: URL?
    private var captureStartedAt: Date?
    private var nextFrameIndex = 0
    private var writtenFrameCount = 0
    private var isFinishing = false
    private var didComplete = false
    private var bakeClockEnabled = false
    private var realtimeRecorder: WebRealtimeStreamRecorder?
    private var lastProgressEmissionDate: Date?

    private static let fallbackFrameRate = 60.0
    private static let minimumAutomaticFrameRate = 15.0
    private static let maximumAutomaticFrameRate = 120.0
    private static let presentationTimescale: CMTimeScale = 1_000_000
    /// Match the live Web poster sampler: complex Web/Spine wallpapers often create
    /// their steady animation and BGM several seconds after the document first loads.
    private static let realtimeCaptureWarmup: TimeInterval = 7.0

    /// ~0.10 bit/pixel/frame，并按分辨率夹紧，避免 1080p 过低或 5K 失控。
    /// 实测把系数提高到 0.16（3200x1800 下 ~32Mbps）对锐度没有可测收益
    /// （lapMean 1.65 → 1.65），瓶颈在窗口合成而不是量化，因此保持原系数。
    private static func averageBitRate(width: Int, height: Int, fps: Double) -> Int {
        let pixels = max(1, width) * max(1, height)
        let safeFPS = max(minimumAutomaticFrameRate, fps)
        let raw = Double(pixels) * safeFPS * 0.10
        return Int(min(max(raw, 8_000_000), 100_000_000))
    }

    init(options: Options, completion: @escaping (Result<Void, Error>) -> Void) {
        self.options = options
        self.completion = completion
    }

    func start() {
        let requestedFPSIsValid = options.requestedFPS.map {
            $0.isFinite && $0 >= Self.minimumAutomaticFrameRate
        } ?? true
        guard options.width >= 2,
              options.height >= 2,
              options.duration > 0,
              requestedFPSIsValid else {
            finish(.failure(WebOfflineBakeError.invalidArguments("烘焙尺寸、帧率或时长无效")))
            return
        }

        // 缺「屏幕录制」权限时 SCStream 仍能建起来，但一帧都收不到，最终只会报「未在限定
        // 时间内返回 Web 烘焙画面」这种误导性文案；这里提前查，直接给可操作的错误。
        // 本进程不做 CGRequestScreenCaptureAccess：CLI 没有 UI，系统弹窗会归因到宿主进程。
        guard CGPreflightScreenCaptureAccess() else {
            finish(.failure(WebOfflineBakeError.screenCapturePermissionDenied))
            return
        }

        // 旧版本的首帧稳定逻辑可能误写离线 screen=-1 的 PNG；本次烘焙先清理残留。
        try? FileManager.default.removeItem(
            atPath: primaryCapturePath(for: WebRendererBridge.offlineBakeScreen)
        )
        renderer.loadWallpaper(
            path: options.path,
            width: options.width,
            height: options.height,
            screen: nil,
            offscreen: true,
            userPropertiesJSON: options.userPropertiesJSON,
            overrideMinuteOfDay: options.overrideMinuteOfDay
        ) { [weak self] success in
            guard let self else { return }
            guard success else {
                self.finish(.failure(WebOfflineBakeError.rendererFailed("Web 壁纸加载失败")))
                return
            }
            // Let the page create its default media nodes, then record the actual
            // compositor output instead of sampling a virtual clock frame by frame.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, !self.isFinishing else { return }
                self.prepareAndBeginRealtimeStreamCapture()
            }
        }
    }

    private func prepareAndBeginRealtimeStreamCapture() {
        renderer.prepareOfflineBakeRealtimeMedia(
            screen: WebRendererBridge.offlineBakeScreen
        ) { [weak self] ready in
            guard let self, !self.isFinishing else { return }
            guard ready else {
                self.finish(.failure(
                    WebOfflineBakeError.rendererFailed("Web 壁纸媒体未能准备为实时烘焙")
                ))
                return
            }
            guard let windowID = self.renderer.windowID(for: WebRendererBridge.offlineBakeScreen) else {
                self.finish(.failure(
                    WebOfflineBakeError.streamCaptureFailed("未找到 Web 烘焙窗口")
                ))
                return
            }
            self.beginRealtimeStreamCapture(windowID: windowID)
        }
    }

    private func resolveFrameRateAndStartEncoding() {
        if let requestedFPS = options.requestedFPS {
            beginEncoding(frameRate: normalizedFrameRate(requestedFPS), source: "requested")
            return
        }
        renderer.probeOfflineBakeMediaFrameRate(screen: WebRendererBridge.offlineBakeScreen) { [weak self] probedFPS in
            guard let self, !self.isFinishing else { return }
            let frameRate = probedFPS.map(self.normalizedFrameRate) ?? Self.fallbackFrameRate
            self.beginEncoding(frameRate: frameRate, source: probedFPS == nil ? "snapshot-fallback" : "media-probe")
        }
    }

    private func beginRealtimeStreamCapture(windowID: CGWindowID) {
        guard !isFinishing else { return }

        effectiveFPS = normalizedFrameRate(options.requestedFPS ?? Self.fallbackFrameRate)
        totalFrameCount = max(1, Int((options.duration * effectiveFPS).rounded(.up)))
        nextFrameIndex = 0
        writtenFrameCount = 0
        captureStartedAt = nil
        let temporaryURL = options.outputURL.deletingLastPathComponent()
            .appendingPathComponent(".web-bake-\(UUID().uuidString).stream.mp4")
        try? FileManager.default.removeItem(at: temporaryURL)
        temporaryOutputURL = temporaryURL
        emitProgress(phase: "准备", progress: 0)
        fputs(
            String(
                format: "[web-bake] compositor stream target=%dx%d duration=%.1fs max-fps=%.3f cadence=wallpaper\n",
                options.width,
                options.height,
                options.duration,
                effectiveFPS
            ),
            stderr
        )
        fflush(stderr)

        let recorder = WebRealtimeStreamRecorder(
            options: .init(
                windowID: windowID,
                width: options.width,
                height: options.height,
                duration: options.duration,
                maximumFrameRate: effectiveFPS,
                outputURL: temporaryURL,
                captureReady: { [weak self] in
                    guard let self, !self.isFinishing else { return }
                    self.emitProgress(phase: "预热", progress: 0)
                    self.renderer.startOfflineBakeRealtimeMedia(
                        screen: WebRendererBridge.offlineBakeScreen,
                        warmup: Self.realtimeCaptureWarmup
                    ) { [weak self] ready in
                        guard let self, !self.isFinishing else { return }
                        guard ready else {
                            self.finish(.failure(
                                WebOfflineBakeError.rendererFailed("Web 壁纸媒体未能完成预热")
                            ))
                            return
                        }
                        self.renderer.resolveOfflineBakeMediaAudioPlan(
                            screen: WebRendererBridge.offlineBakeScreen,
                            fallbackStartOffset: Self.realtimeCaptureWarmup
                        ) { [weak self] plan in
                            guard let self, !self.isFinishing else { return }
                            self.mediaAudioPlan = plan
                            let audioSource = plan?.sourceURL.lastPathComponent ?? "none"
                            fputs(
                                String(
                                    format: "[web-bake] media stabilized warmup=%.1fs audio=%@\n",
                                    Self.realtimeCaptureWarmup,
                                    audioSource
                                ),
                                stderr
                            )
                            fflush(stderr)
                            self.emitProgress(phase: "预热", progress: 0.15)
                            self.captureStartedAt = Date()
                            self.realtimeRecorder?.beginRecording()
                        }
                    }
                }
            ),
            progress: { [weak self] frameCount, elapsed in
                DispatchQueue.main.async {
                    guard let self, !self.isFinishing else { return }
                    self.writtenFrameCount = frameCount
                    self.nextFrameIndex = frameCount
                    self.emitProgress(
                        phase: "录制",
                        progress: min(
                            0.99,
                            max(0.15, 0.15 + 0.84 * elapsed / self.options.duration)
                        )
                    )
                }
            },
            completion: { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.realtimeRecorder = nil
                    if case .success = result {
                        let wall = self.captureStartedAt.map { Date().timeIntervalSince($0) } ?? 0
                        fputs(
                            String(
                                format: "[web-bake] compositor stream finished frames=%d wall=%.1fs\n",
                                self.writtenFrameCount,
                                wall
                            ),
                            stderr
                        )
                        fflush(stderr)
                    }
                    self.finish(result)
                }
            }
        )
        realtimeRecorder = recorder
        recorder.start()
        recorder.failIfNoFirstFrame(after: Self.realtimeCaptureWarmup + 6)
    }

    private func normalizedFrameRate(_ candidate: Double) -> Double {
        let clamped = min(
            max(candidate, Self.minimumAutomaticFrameRate),
            Self.maximumAutomaticFrameRate
        )
        // Preserve non-integer video cadences such as 59.94/62.5 without propagating
        // browser timing noise into the MP4 timescale.
        return (clamped * 1000).rounded() / 1000
    }

    private func beginEncoding(frameRate: Double, source: String) {
        guard !isFinishing else { return }

        do {
            effectiveFPS = frameRate
            totalFrameCount = max(1, Int((options.duration * frameRate).rounded(.up)))
            contentFrameInterval = 1.0 / frameRate
            nextFrameIndex = 0
            writtenFrameCount = 0

            try FileManager.default.createDirectory(
                at: options.outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let temporaryURL = options.outputURL.deletingLastPathComponent()
                .appendingPathComponent(".web-bake-\(UUID().uuidString).tmp.mp4")
            try? FileManager.default.removeItem(at: temporaryURL)
            temporaryOutputURL = temporaryURL

            let bitrate = Self.averageBitRate(
                width: options.width,
                height: options.height,
                fps: frameRate
            )
            let writer = try AVAssetWriter(outputURL: temporaryURL, fileType: .mp4)
            let input = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: options.width,
                    AVVideoHeightKey: options.height,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: bitrate,
                        AVVideoExpectedSourceFrameRateKey: frameRate,
                        AVVideoMaxKeyFrameIntervalKey: max(1, Int((frameRate * 2).rounded())),
                        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                        AVVideoAllowFrameReorderingKey: false
                    ] as [String: Any]
                ]
            )
            // Offline bake is not a live capture pipeline: accept frames as soon as
            // snapshots are ready. Content timing is driven by the virtual clock.
            input.expectsMediaDataInRealTime = false
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: options.width,
                    kCVPixelBufferHeightKey as String: options.height
                ]
            )
            guard writer.canAdd(input) else {
                throw WebOfflineBakeError.writerFailed("无法添加视频编码输入")
            }
            writer.add(input)
            guard writer.startWriting() else {
                throw WebOfflineBakeError.writerFailed(writer.error?.localizedDescription ?? "无法启动视频编码")
            }
            writer.startSession(atSourceTime: .zero)

            self.writer = writer
            videoInput = input
            pixelBufferAdaptor = adaptor
            emitProgress(phase: "准备", progress: 0)
            fputs(
                String(
                    format: "[web-bake] encoder bitrate=%d target=%dx%d@%.3ffps duration=%.1fs source=%@ precise-media-seek\n",
                    bitrate,
                    options.width,
                    options.height,
                    frameRate,
                    options.duration,
                    source
                ),
                stderr
            )
            fflush(stderr)

            renderer.enableOfflineBakeClock(screen: WebRendererBridge.offlineBakeScreen) { [weak self] in
                guard let self, !self.isFinishing else { return }
                self.bakeClockEnabled = true
                fputs("[web-bake] virtual clock enabled; waiting for loop rebind\n", stderr)
                fflush(stderr)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self, !self.isFinishing else { return }
                    self.renderer.setOfflineBakeContentTime(
                        screen: WebRendererBridge.offlineBakeScreen,
                        seconds: 0
                    ) { [weak self] in
                        guard let self, !self.isFinishing else { return }
                        self.captureStartedAt = Date()
                        let audioSource = self.mediaAudioPlan?.sourceURL.lastPathComponent ?? "none"
                        fputs("[web-bake] capturing dense frames (virtual clock + silent media, audio=\(audioSource))\n", stderr)
                        fflush(stderr)
                        self.captureNextFrame()
                    }
                }
            }
        } catch {
            finish(.failure(error))
        }
    }

    private func captureNextFrame() {
        guard !isFinishing else { return }
        if nextFrameIndex >= totalFrameCount {
            finishWriting()
            return
        }

        let contentSeconds = Double(nextFrameIndex) * contentFrameInterval
        // Advance virtual clock, wait for real rAF paints, then snapshot.
        // paintFrames=2: one frame consumes the content dt, second ensures GL presents.
        renderer.setOfflineBakeContentTime(
            screen: WebRendererBridge.offlineBakeScreen,
            seconds: contentSeconds,
            paintFrames: 2
        ) { [weak self] in
            guard let self, !self.isFinishing else { return }
            self.renderer.captureImage(screen: WebRendererBridge.offlineBakeScreen) { [weak self] image in
                guard let self, !self.isFinishing else { return }
                guard let image else {
                    self.finish(.failure(WebOfflineBakeError.captureFailed))
                    return
                }
                self.append(image: image)
            }
        }
    }

    private func append(image: NSImage) {
        guard let writer,
              let videoInput,
              let pixelBufferAdaptor,
              let pool = pixelBufferAdaptor.pixelBufferPool else {
            finish(.failure(WebOfflineBakeError.writerFailed("视频编码器未准备好")))
            return
        }
        guard writer.status == .writing else {
            finish(.failure(WebOfflineBakeError.writerFailed(writer.error?.localizedDescription ?? "视频编码器异常退出")))
            return
        }

        guard videoInput.isReadyForMoreMediaData else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
                self?.append(image: image)
            }
            return
        }

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        guard status == kCVReturnSuccess, let pixelBuffer,
              draw(image: image, into: pixelBuffer) else {
            finish(.failure(WebOfflineBakeError.writerFailed("无法转换 Web 帧为视频像素缓冲区")))
            return
        }

        // Dense capture: every index is written. Content time is virtual-clock driven,
        // so wall-clock snapshot lag no longer drops intermediate frames.
        let writtenIndex = nextFrameIndex
        let presentationTime = CMTime(
            value: CMTimeValue(
                (Double(writtenIndex) * contentFrameInterval * Double(Self.presentationTimescale))
                    .rounded()
            ),
            timescale: Self.presentationTimescale
        )
        guard pixelBufferAdaptor.append(pixelBuffer, withPresentationTime: presentationTime) else {
            finish(.failure(WebOfflineBakeError.writerFailed(writer.error?.localizedDescription ?? "写入视频帧失败")))
            return
        }

        writtenFrameCount += 1
        nextFrameIndex = writtenIndex + 1

        let wallElapsed = captureStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        emitProgress(
            phase: "录制",
            progress: min(0.99, Double(nextFrameIndex) / Double(totalFrameCount))
        )
        if writtenFrameCount == 1
            || writtenFrameCount % max(1, Int(effectiveFPS.rounded())) == 0
            || nextFrameIndex >= totalFrameCount {
            fputs(
                String(
                    format: "[web-bake] dense frame %d/%d content=%.3fs wall=%.1fs\n",
                    writtenFrameCount,
                    totalFrameCount,
                    Double(writtenIndex) * contentFrameInterval,
                    wallElapsed
                ),
                stderr
            )
            fflush(stderr)
        }
        captureNextFrame()
    }

    private func draw(image: NSImage, into pixelBuffer: CVPixelBuffer) -> Bool {
        guard let cgImage = image.cgImage(
            forProposedRect: nil,
            context: nil,
            hints: nil
        ) else {
            return false
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
              let context = CGContext(
                data: baseAddress,
                width: options.width,
                height: options.height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            return false
        }

        context.setFillColor(NSColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: options.width, height: options.height))
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: options.width, height: options.height))
        return true
    }

    private func finishWriting() {
        guard !isFinishing else { return }
        isFinishing = true
        emitProgress(phase: "编码", progress: 0.99)
        guard let writer, let videoInput else {
            finish(.failure(WebOfflineBakeError.writerFailed("视频编码器未初始化")))
            return
        }
        videoInput.markAsFinished()
        writer.finishWriting { [weak self] in
            guard let self else { return }
            let result: Result<Void, Error>
            if writer.status == .completed {
                let wall = self.captureStartedAt.map { Date().timeIntervalSince($0) } ?? 0
                fputs(
                    String(
                        format: "[web-bake] finished frames=%d expected=%d wall=%.1fs\n",
                        self.writtenFrameCount,
                        self.totalFrameCount,
                        wall
                    ),
                    stderr
                )
                fflush(stderr)
                result = .success(())
            } else {
                result = .failure(
                    WebOfflineBakeError.writerFailed(
                        writer.error?.localizedDescription ?? "完成视频编码失败"
                    )
                )
            }
            DispatchQueue.main.async {
                self.finish(result)
            }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        guard !didComplete else { return }
        didComplete = true
        isFinishing = true
        renderer.stop(screen: WebRendererBridge.offlineBakeScreen)
        try? FileManager.default.removeItem(
            atPath: primaryCapturePath(for: WebRendererBridge.offlineBakeScreen)
        )

        switch result {
        case .success:
            guard let temporaryOutputURL else {
                completion(.failure(WebOfflineBakeError.writerFailed("烘焙临时文件丢失")))
                return
            }
            do {
                let completedURL = try muxMediaAudioIfNeeded(videoURL: temporaryOutputURL)
                try? FileManager.default.removeItem(at: options.outputURL)
                try FileManager.default.moveItem(at: completedURL, to: options.outputURL)
                if completedURL != temporaryOutputURL {
                    try? FileManager.default.removeItem(at: temporaryOutputURL)
                }
                emitProgress(phase: "完成", progress: 1)
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        case .failure(let error):
            writer?.cancelWriting()
            if let temporaryOutputURL {
                try? FileManager.default.removeItem(at: temporaryOutputURL)
            }
            completion(.failure(error))
        }
    }

    private func muxMediaAudioIfNeeded(videoURL: URL) throws -> URL {
        guard let mediaAudioPlan else { return videoURL }
        guard let ffmpegURL = resolvedBundledFFmpegURL() else {
            throw WebOfflineBakeError.writerFailed("未找到打包的 ffmpeg，无法写入 Web 壁纸音轨")
        }

        let muxedURL = videoURL.deletingLastPathComponent().appendingPathComponent(
            ".web-bake-\(UUID().uuidString).audio.mp4"
        )
        try? FileManager.default.removeItem(at: muxedURL)

        let filter = String(
            format: "[1:a]volume=%.6f,apad[a]",
            mediaAudioPlan.volume
        )
        let process = Process()
        process.executableURL = ffmpegURL
        var arguments = [
            "-y",
            "-i", videoURL.path
        ]
        if mediaAudioPlan.loops {
            arguments += ["-stream_loop", "-1"]
        }
        if mediaAudioPlan.startOffset > 0 {
            arguments += [
                "-ss", String(format: "%.3f", mediaAudioPlan.startOffset)
            ]
        }
        arguments += [
            "-i", mediaAudioPlan.sourceURL.path,
            "-filter_complex", filter,
            "-map", "0:v:0",
            "-map", "[a]",
            "-c:v", "copy",
            "-c:a", "aac",
            "-t", String(format: "%.3f", options.duration),
            muxedURL.path
        ]
        process.arguments = arguments
        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0,
              FileManager.default.fileExists(atPath: muxedURL.path) else {
            let stderr = String(
                data: errorPipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown ffmpeg failure"
            try? FileManager.default.removeItem(at: muxedURL)
            throw WebOfflineBakeError.writerFailed("Web 音频 mux 失败: \(stderr)")
        }
        fputs(
            "[web-bake] muxed media audio=\(mediaAudioPlan.sourceURL.lastPathComponent) volume=\(String(format: "%.3f", mediaAudioPlan.volume)) loop=\(mediaAudioPlan.loops) offset=\(String(format: "%.3f", mediaAudioPlan.startOffset))\n",
            stderr
        )
        fflush(stderr)
        return muxedURL
    }

    private func resolvedBundledFFmpegURL() -> URL? {
        let executableURL = URL(fileURLWithPath: CommandLine.arguments.first ?? "")
            .standardizedFileURL
        let executableDirectory = executableURL.deletingLastPathComponent()
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "ffmpeg", withExtension: nil),
            executableDirectory.appendingPathComponent("ffmpeg"),
            executableDirectory.appendingPathComponent("Resources/ffmpeg"),
            executableDirectory.deletingLastPathComponent()
                .appendingPathComponent("Resources/ffmpeg"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Resources/ffmpeg")
        ]
        return candidates.compactMap { $0 }.first {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }
    }

    private func emitProgress(phase: String, progress: Double) {
        let now = Date()
        if phase == "录制",
           let lastProgressEmissionDate,
           now.timeIntervalSince(lastProgressEmissionDate) < (1.0 / 12.0) {
            return
        }
        lastProgressEmissionDate = now
        let currentFrame = min(totalFrameCount, max(0, nextFrameIndex))
        let line = String(
            format: "[web-bake] %@ %d/%d [%.1f%%]\n",
            phase,
            currentFrame,
            totalFrameCount,
            min(100, max(0, progress * 100))
        )
        fputs(line, stderr)
        fflush(stderr)
    }
}

// MARK: - Desktop Wallpaper Manager (Web renderer)
private final class DesktopWallpaperManager {
    static let shared = DesktopWallpaperManager()

    /// 每个屏幕独立的壁纸状态
    private struct ScreenState {
        var wallpaperPath: String?
        var isWebMode: Bool = false
        var isRunning: Bool = false
        var isPaused: Bool = false
    }

    private var screenStates: [Int: ScreenState] = [:]

    /// 所有屏幕共享的原始壁纸备份（首次设置时保存，全部停止后恢复）
    private var activeScreenCount: Int = 0


    private let originalWallpaperKey = "renderer_original_wallpaper_v1"
    private(set) var lastErrorMessage: String?
    private var screenChangeObserver: NSObjectProtocol?

    private init() {
        // 外接屏拔插：回收 index 已越界 / 窗口 frame 不再对应任何屏的 web 渲染
        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.cleanupOrphanedScreensAfterDisplayChange()
        }
    }

    deinit {
        if let screenChangeObserver {
            NotificationCenter.default.removeObserver(screenChangeObserver)
        }
    }

    /// 停掉已不对应任何 NSScreen 的 web 槽位（断线后 index 越界，或窗口落在虚空）。
    private func cleanupOrphanedScreensAfterDisplayChange() {
        let screens = NSScreen.screensOrderedForDisplay
        let screenCount = screens.count
        let orphanIndices = screenStates.keys.filter { idx in
            if idx < 0 { return true }
            if idx >= screenCount { return true }
            // 索引仍合法但窗口 frame 已不与该屏匹配（排列变化 / 短暂错位）时不主动停，
            // 由后续 set/resize 路径处理；此处只清明确越界的槽。
            return false
        }
        guard !orphanIndices.isEmpty else { return }
        dlog("[DesktopWallpaperManager] cleaning orphaned web screens after display change: \(orphanIndices.sorted()) (screenCount=\(screenCount))")
        for idx in orphanIndices.sorted(by: >) {
            stopWallpaper(screen: idx)
        }
    }

    func setWallpaper(
        path: String,
        width: Int = 1920,
        height: Int = 1080,
        screen: Int? = nil,
        fps: Int = 60,
        renderScalePercent: Int = 100,
        initialCrop: [Double]? = nil,
        initialViewport: [Double]? = nil,
        initialCropTiled: Bool? = nil,
        initialLetterboxColorHex: String? = nil,
        initialCropRevision: UInt64? = nil,
        overrideMinuteOfDay: Int? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        let path = resolveSteamWorkshopDirectoryIfNeeded(path)
        let screenIdx = screen ?? 0
        dlog("[DesktopWallpaperManager] setWallpaper path=\(path) width=\(width) height=\(height) screen=\(screenIdx)")

        // Reject an excessive initial replication request before stopping the
        // current screen. A rejected set must retain the last valid wallpaper.
        let tiled = initialCropTiled ?? false
        guard WebPresentationRect.validSource(initialCrop),
              WebPresentationRect.validViewport(initialViewport),
              (!tiled || (initialCrop != nil && initialViewport != nil)),
              WebPresentationGeometry.make(
                sourceSize: CGSize(width: width, height: height),
                targetSize: CGSize(width: width, height: height),
                crop: WebPresentationRect.source(from: initialCrop),
                viewport: WebPresentationRect.viewport(from: initialViewport),
                tiled: tiled
              ) != nil else {
            lastErrorMessage = "Web 壁纸平铺数量超过限制或显示几何无效"
            dlog("[DesktopWallpaperManager] Rejected initial crop geometry / tile budget screen=\(screenIdx); preserving prior wallpaper")
            completion?(false)
            return
        }
        lastErrorMessage = nil

        // 提前检测并拦截不支持的类型
        let webMode = isWebWallpaper(path: path)
        if !webMode {
            if let type = detectWallpaperProjectType(path: path) {
                let lower = type.lowercased()
                if !["web", "scene", "video"].contains(lower) {
                    let msg = "检测到该文件类型为 \(type.capitalized)，暂不支持设置此类型壁纸"
                    dlog("[DesktopWallpaperManager] Blocked unsupported type: \(type)")
                    lastErrorMessage = msg
                    completion?(false)
                    return
                }
            }
        }

        // 先停掉该屏幕上已有的壁纸（不影响其它屏幕）
        if screenStates[screenIdx]?.isRunning == true {
            stopWallpaper(screen: screenIdx)
        }

        // Save original desktop wallpaper once (first wallpaper across all screens)
        if activeScreenCount == 0 {
            saveOriginalWallpaper()
        }

        // 清掉该屏幕的旧截图
        let capPath = primaryCapturePath(for: screenIdx)
        try? FileManager.default.removeItem(atPath: capPath)

        // 初始化该屏幕的壁纸状态
        var state = ScreenState()
        state.wallpaperPath = path
        state.isWebMode = webMode
        state.isRunning = true
        state.isPaused = false
        screenStates[screenIdx] = state
        activeScreenCount += 1

        if webMode {
            WebRendererBridge.shared.loadWallpaper(
                path: path,
                width: width,
                height: height,
                screen: screenIdx,
                fps: fps,
                renderScalePercent: renderScalePercent,
                initialCrop: initialCrop,
                initialViewport: initialViewport,
                initialCropTiled: initialCropTiled,
                initialLetterboxColorHex: initialLetterboxColorHex,
                initialCropRevision: initialCropRevision
            ) { [weak self] success in
                guard let self = self else { return }
                print("[DesktopWallpaperManager] Web wallpaper load result: \(success) screen=\(screenIdx)")
                if !success {
                    let msg = "Web 壁纸渲染引擎加载失败，可能因资源不完整或浏览器引擎初始化错误"
                    dlog("[DesktopWallpaperManager] Web wallpaper load failed: \(msg)")
                    self.lastErrorMessage = msg
                    self.screenStates[screenIdx] = nil
                    self.activeScreenCount -= 1
                    if self.activeScreenCount == 0 {
                        self.restoreOriginalWallpaper()
                    }
                }
                NSApp.setActivationPolicy(.prohibited)
                completion?(success)
            }
            return
        }

    }


    func pauseWallpaper(screen: Int = 0) {
        guard let state = screenStates[screen], state.isRunning, !state.isPaused else { return }
        WebRendererBridge.shared.pause(screen: screen)
        // 系统桌面/锁屏已由 Host 的 canonical poster 同步；暂停不再把 raw capture 写成另一套壁纸源。
        screenStates[screen]?.isPaused = true
    }

    func resumeWallpaper(screen: Int = 0) {
        guard let state = screenStates[screen], state.isRunning, state.isPaused else { return }
        WebRendererBridge.shared.resume(screen: screen)
        screenStates[screen]?.isPaused = false
    }

    /// Capture the currently rendered WebView without changing playback or desktop state.
    func captureWallpaperFrame(screen: Int = 0, completion: @escaping (Bool) -> Void) {
        guard let state = screenStates[screen], state.isRunning, state.isWebMode else {
            completion(false)
            return
        }
        WebRendererBridge.shared.captureFrame(screen: screen, completion: completion)
    }

    /// 海报抽帧已落桌面 → 目标屏 Web 窗口转不透明（退出持续合成）。
    /// screen 为 nil 时广播到所有运行中的 web 壁纸屏幕。
    func goOpaque(screen: Int? = nil) {
        if let screen {
            guard let state = screenStates[screen], state.isRunning, state.isWebMode else { return }
            WebRendererBridge.shared.goOpaque(screen: screen)
        } else {
            for (screenIdx, state) in screenStates where state.isRunning && state.isWebMode {
                WebRendererBridge.shared.goOpaque(screen: screenIdx)
            }
        }
    }

    func setImmersionMode(_ enabled: Bool, screen: Int? = nil) {
        WebRendererBridge.shared.setImmersionMode(enabled, screen: screen)
    }

    @discardableResult
    func applyWebWallpaperProperties(_ jsonString: String, screen: Int = 0) -> Bool {
        guard let state = screenStates[screen], state.isRunning, state.isWebMode else { return false }
        return WebRendererBridge.shared.applyUserProperties(jsonString: jsonString, screen: screen)
    }

    @discardableResult
    func applyWebWallpaperCrop(
        crop: [Double]?,
        viewport: [Double]?,
        cropTiled: Bool?,
        letterboxColorHex: String?,
        cropRevision: UInt64?,
        screen: Int = 0
    ) -> Bool {
        guard let state = screenStates[screen], state.isRunning, state.isWebMode else { return false }
        return WebRendererBridge.shared.applyCrop(
            crop: crop,
            viewport: viewport,
            cropTiled: cropTiled,
            letterboxColorHex: letterboxColorHex,
            cropRevision: cropRevision,
            screen: screen
        )
    }

    /// 设置 Web 壁纸的音频控制（静音/音量）
    /// screen 为 nil 时广播到所有正在运行 web 壁纸的屏幕
    func setWebAudioControl(muted: Bool?, volume: Double?, screen: Int? = nil) {
        if let screen = screen {
            guard let state = screenStates[screen], state.isRunning, state.isWebMode else { return }
            WebRendererBridge.shared.setAudioControl(muted: muted, volume: volume, screen: screen)
        } else {
            // 广播到所有 web 壁纸屏幕
            for (screenIdx, state) in screenStates where state.isRunning && state.isWebMode {
                WebRendererBridge.shared.setAudioControl(muted: muted, volume: volume, screen: screenIdx)
            }
        }
    }

    /// 透传 WE 音频频谱给 web renderer。推送到所有正在运行的 web 壁纸屏幕。
    /// 参数为 WE 标准 128 frame：0..63 = L, 64..127 = R。
    func pushWebAudioFrame(_ spectrum: [Float]) {
        guard spectrum.count == 128 else { return }
        // 推送到所有已加载的 web 壁纸屏幕（WebRendererBridge 内部会过滤）
        WebRendererBridge.shared.pushAudioFrame(spectrum)
    }

    /// 透传系统 Now Playing 元数据到 Web Media Integration。
    func pushWebMediaUpdate(
        enabled: Bool,
        title: String,
        artist: String,
        albumTitle: String,
        state: Int,
        position: Double,
        duration: Double,
        rate: Double
    ) {
        WebRendererBridge.shared.pushMediaUpdate(
            enabled: enabled,
            title: title,
            artist: artist,
            albumTitle: albumTitle,
            state: state,
            position: position,
            duration: duration,
            rate: rate
        )
    }

    func pushWebMediaThumbnail(_ thumbnail: String) {
        WebRendererBridge.shared.pushMediaThumbnail(thumbnail)
    }


    func pushWebMediaLyrics(
        hasLyrics: Bool,
        title: String,
        artist: String,
        songId: String,
        storefront: String,
        source: String,
        lines: [IPCLyricLine]
    ) {
        WebRendererBridge.shared.pushMediaLyrics(
            hasLyrics: hasLyrics,
            title: title,
            artist: artist,
            songId: songId,
            storefront: storefront,
            source: source,
            lines: lines
        )
    }

    func pushWebMediaLyricsLine(
        index: Int,
        text: String,
        nextText: String,
        previousText: String,
        start: Double,
        end: Double?,
        progress: Double,
        elapsedTime: Double,
        hasLine: Bool
    ) {
        WebRendererBridge.shared.pushMediaLyricsLine(
            index: index,
            text: text,
            nextText: nextText,
            previousText: previousText,
            start: start,
            end: end,
            progress: progress,
            elapsedTime: elapsedTime,
            hasLine: hasLine
        )
    }

    func stopWallpaper(screen: Int = 0) {
        guard screenStates[screen] != nil else { return }
        WebRendererBridge.shared.stop(screen: screen)
        // 清理该屏幕的截图文件
        try? FileManager.default.removeItem(atPath: primaryCapturePath(for: screen))
        screenStates[screen] = nil
        activeScreenCount -= 1
        if activeScreenCount == 0 {
            restoreOriginalWallpaper()
        }
    }

    /// 停止所有屏幕上的壁纸
    func stopAllWallpapers() {
        for screenIdx in Array(screenStates.keys) {
            stopWallpaper(screen: screenIdx)
        }
    }

    // MARK: - Original Wallpaper Management

    private func saveOriginalWallpaper() {
        let workspace = NSWorkspace.shared
        var screenConfigs: [ScreenWallpaperConfig] = []

        for screen in NSScreen.screens {
            if let desktopURL = workspace.desktopImageURL(for: screen) {
                if isOurPosterImage(desktopURL) {
                    print("[DesktopWallpaperManager] Skipping our own poster image: \(desktopURL.lastPathComponent)")
                    continue
                }
                let config = ScreenWallpaperConfig(
                    screenID: screen.wallpaperScreenIdentifier,
                    screenName: screen.localizedName,
                    wallpaperURL: desktopURL.absoluteString,
                    isMainScreen: screen == NSScreen.main
                )
                screenConfigs.append(config)
            }
        }

        guard !screenConfigs.isEmpty else {
            print("[DesktopWallpaperManager] No valid original wallpaper to save")
            return
        }

        let savedState = SavedOriginalWallpaperState(
            configs: screenConfigs,
            savedAt: Date(),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        )

        if let data = try? JSONEncoder().encode(savedState) {
            UserDefaults.standard.set(data, forKey: originalWallpaperKey)
            print("[DesktopWallpaperManager] Saved original wallpaper for \(screenConfigs.count) screen(s)")
        }
    }

    /// 停止、切换或加载失败时只清理旧快照，保留当前系统壁纸与扩展选择。
    private func restoreOriginalWallpaper() {
        UserDefaults.standard.removeObject(forKey: originalWallpaperKey)
        dlog("[DesktopWallpaperManager] Discarded original wallpaper snapshot; current system wallpaper unchanged")
    }

    private func isOurPosterImage(_ url: URL) -> Bool {
        let path = url.path
        return path.contains("WallpaperPosters") && path.contains("poster_")
    }
}


// MARK: - IPC Helpers
private func writePID(_ pid: Int32) {
    try? String(pid).write(toFile: PID_PATH, atomically: true, encoding: .utf8)
}

private func readPID() -> Int32? {
    OwnedDaemonPIDFile.readPID(at: URL(fileURLWithPath: PID_PATH))
}

private func daemonIdentity() -> OwnedProcessIdentity? {
    OwnedDaemonPIDFile.identity(at: URL(fileURLWithPath: PID_PATH),
                               expectedExecutables: [URL(fileURLWithPath: CommandLine.arguments[0])])
}

private func isDaemonRunning() -> Bool {
    daemonIdentity()?.stillMatches() == true
}

private func stopDaemonIfRunning() {
    let pidFile = URL(fileURLWithPath: PID_PATH)
    let priorPID = readPID()
    let identity = daemonIdentity()
    // 1. 尝试通过 socket 发送优雅停止命令
    if identity != nil, FileManager.default.fileExists(atPath: SOCKET_PATH) {
        _ = Client.send(IPCMessage(command: .stop, path: nil, screen: nil))
        Thread.sleep(forTimeInterval: 0.2)
    }
    // 2. 只结束相同 UID、出生时间、执行文件与 daemon 参数的进程。
    // 数字 PID 文件可能已过期，不能向复用了该 PID 的其他软件发信号。
    if let identity, identity.stillMatches() {
        identity.signal(SIGCONT)
        identity.signal(SIGTERM)
        // 轮询等待旧进程退出，最多 1.5 秒
        for _ in 0..<15 {
            Thread.sleep(forTimeInterval: 0.1)
            if !identity.stillMatches() { break }
        }
        // 如果还在，再 SIGKILL
        if identity.signal(SIGKILL) {
            Thread.sleep(forTimeInterval: 0.2)
        }
    }
    // 3. 不使用全局同名 pkill，也不删除刚刚被新 daemon 替换的文件。
    if let priorPID, readPID() == priorPID {
        removeSocket()
        OwnedDaemonPIDFile.remove(at: pidFile, ifPIDMatches: priorPID)
    } else if priorPID == nil, readPID() == nil {
        removeSocket()
    }
}

private func removeSocket() {
    let fm = FileManager.default
    if fm.fileExists(atPath: SOCKET_PATH) {
        try? fm.removeItem(atPath: SOCKET_PATH)
    }
}

// MARK: - Client
private enum Client {
    static func send(_ message: IPCMessage) -> Bool {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        strncpy(&addr.sun_path, SOCKET_PATH, MemoryLayout.size(ofValue: addr.sun_path) - 1)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let size = MemoryLayout<sockaddr_un>.size
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(size))
            }
        }
        guard connected == 0 else { return false }

        guard let data = try? JSONEncoder().encode(message) else { return false }
        var length = UInt32(data.count)
        let payload = Data(bytes: &length, count: MemoryLayout<UInt32>.size) + data
        let sent = payload.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, payload.count, 0) }
        return sent == payload.count
    }

    static func sendAndWaitForOK(_ message: IPCMessage, timeout: TimeInterval = 5.0) -> String? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        strncpy(&addr.sun_path, SOCKET_PATH, MemoryLayout.size(ofValue: addr.sun_path) - 1)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return "Failed to create socket" }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let size = MemoryLayout<sockaddr_un>.size
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(size))
            }
        }
        guard connected == 0 else { return "Daemon not responding" }

        guard let data = try? JSONEncoder().encode(message) else { return "Encode failed" }
        var length = UInt32(data.count)
        let payload = Data(bytes: &length, count: MemoryLayout<UInt32>.size) + data
        let sent = payload.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, payload.count, 0) }
        guard sent == payload.count else { return "Send failed" }

        var responseBuf = Data(repeating: 0, count: 1024)
        let received = responseBuf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, 1024, 0) }
        guard received > 0 else { return "Daemon communication timed out" }
        return String(data: responseBuf.prefix(received), encoding: .utf8)
    }
}

// MARK: - Daemon
private final class Daemon: NSObject, NSApplicationDelegate {
    static let shared = Daemon()
    private var serverSocket: Int32 = -1
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        writePID(getpid())
        removeSocket()
        // Re-enforce no-dock-icon policy after NSApplication run loop starts
        NSApp.setActivationPolicy(.prohibited)
        startServer()
        WebRendererBridge.shared.installSpaceChangeObserverIfNeeded()
        startProhibitionTimer()
        installDaemonSignalHandlers()
        dlog("[Daemon] Started, pid=\(getpid())")
    }

    private var prohibitionTimer: Timer?

    private func startProhibitionTimer() {
        prohibitionTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            if NSApp.activationPolicy() != .prohibited {
                dlog("[Daemon] Re-enforcing prohibited activation policy")
                NSApp.setActivationPolicy(.prohibited)
            }
        }
    }

    /// 主程序退出时会同步 `kill(daemonPID, SIGTERM)` 让 web 壁纸落地；
    /// 默认 AppKit run loop 不响应 SIGTERM，所以这里用 DispatchSource 接管。
    /// 收到信号后直接 `_exit(0)`，避免走 NSApp.terminate 触发 C++ 静态析构（glslang/SDL 与 AppKit
    /// 子线程交叉收尾时会在 libc++ 里 abort，触发系统"意外退出"弹窗。bake 那边也是同款处理）。
    private func installDaemonSignalHandlers() {
        // 忽略 SIGPIPE：daemon 的 IPC server 在 sendResponse 时若对端已 close（例如 fire-and-forget
        // 的 audioControl 调用），写入会触发 EPIPE → SIGPIPE。默认动作是终止进程，会把整个 daemon
        // 连同正在渲染的 Web 壁纸窗口一起带走。App 一侧已经 signal(SIGPIPE, SIG_IGN)，daemon 这边
        // 是独立子进程，必须独立设置一次。
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        for sig in [SIGTERM, SIGINT] {
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [unowned self] in
                dlog("[Daemon] Received signal \(sig), exiting...")
                // 同步清掉壁纸窗口、socket、PID 文件（这是 applicationWillTerminate 的核心逻辑），
                // 然后 _exit 跳过会崩溃的 C++ 静态析构。
                DesktopWallpaperManager.shared.stopAllWallpapers()
                if self.serverSocket >= 0 {
                    close(self.serverSocket)
                    self.serverSocket = -1
                }
                removeSocket()
                if FileManager.default.fileExists(atPath: PID_PATH) {
                    try? FileManager.default.removeItem(atPath: PID_PATH)
                }
                fflush(stdout)
                fflush(stderr)
                _exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        prohibitionTimer?.invalidate()
        prohibitionTimer = nil
        for src in signalSources { src.cancel() }
        signalSources.removeAll()
        DesktopWallpaperManager.shared.stopAllWallpapers()
        if serverSocket >= 0 {
            close(serverSocket)
        }
        removeSocket()
        if FileManager.default.fileExists(atPath: PID_PATH) {
            try? FileManager.default.removeItem(atPath: PID_PATH)
        }
    }

    private func startServer() {
        serverSocket = socket(AF_UNIX, SOCK_STREAM, 0)
        guard serverSocket >= 0 else {
            dlog("[Daemon] Failed to create socket")
            NSApp.terminate(nil)
            return
        }

        var value: Int32 = 1
        setsockopt(serverSocket, SOL_SOCKET, SO_REUSEADDR, &value, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        strncpy(&addr.sun_path, SOCKET_PATH, MemoryLayout.size(ofValue: addr.sun_path) - 1)

        let size = MemoryLayout<sockaddr_un>.size
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverSocket, $0, socklen_t(size))
            }
        }
        guard bound == 0 else {
            dlog("[Daemon] Failed to bind socket")
            NSApp.terminate(nil)
            return
        }

        listen(serverSocket, 5)

        DispatchQueue.global(qos: .utility).async { [weak self] in
            while let self = self, self.serverSocket >= 0 {
                let client = accept(self.serverSocket, nil, nil)
                guard client >= 0 else { continue }
                self.handleClient(client)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        DispatchQueue.global(qos: .userInitiated).async {
            var lengthBuf = Data(repeating: 0, count: MemoryLayout<UInt32>.size)
            let lenRead = lengthBuf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, MemoryLayout<UInt32>.size, 0) }
            guard lenRead == MemoryLayout<UInt32>.size else { close(fd); return }

            let length = lengthBuf.withUnsafeBytes { $0.load(as: UInt32.self) }
            // mediaThumbnail 可能带 data URL，放宽到 8MB
            guard length > 0, length < 8 * 1024 * 1024 else {
                dlog("[Daemon] IPC length rejected: \(length)")
                close(fd)
                return
            }

            var data = Data()
            while data.count < Int(length) {
                var chunk = Data(repeating: 0, count: Int(length) - data.count)
                let chunkSize = chunk.count
                let n = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, chunkSize, 0) }
                guard n > 0 else { close(fd); return }
                data.append(chunk.prefix(n))
            }

            let msg: IPCMessage
            do {
                msg = try JSONDecoder().decode(IPCMessage.self, from: data)
            } catch {
                let preview = String(data: data.prefix(200), encoding: .utf8) ?? "<bin>"
                dlog("[Daemon] IPC decode failed: \(error) body=\(preview)")
                _ = "INVALID".data(using: .utf8)?.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
                close(fd)
                return
            }

            let sendResponse = { (response: String) in
                _ = response.data(using: .utf8)?.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
                close(fd)
            }

            DispatchQueue.main.async {
                dlog("[Daemon] Received command: \(msg.command) path=\(msg.path ?? "nil") screen=\(msg.screen.map(String.init) ?? "nil")")
                switch msg.command {
                case .set:
                    if let path = msg.path {
                        let targetSize: (Int, Int)
                        let screens = NSScreen.screensOrderedForDisplay
                        if let s = msg.screen, s >= 0, s < screens.count {
                            let frame = screens[s].frame
                            targetSize = (Int(frame.width), Int(frame.height))
                        } else if let main = NSScreen.main {
                            targetSize = (Int(main.frame.width), Int(main.frame.height))
                        } else {
                            targetSize = (1920, 1080)
                        }
                        DesktopWallpaperManager.shared.setWallpaper(
                            path: path,
                            width: targetSize.0,
                            height: targetSize.1,
                            screen: msg.screen,
                            fps: msg.fps ?? 60,
                            renderScalePercent: msg.renderScalePercent ?? 100,
                            initialCrop: msg.crop,
                            initialViewport: msg.viewport,
                            initialCropTiled: msg.cropTiled,
                            initialLetterboxColorHex: msg.letterboxColorHex,
                            initialCropRevision: msg.cropRevision
                        ) { success in
                            dlog("[Daemon] setWallpaper completion: \(success)")
                            if success {
                                sendResponse("OK")
                            } else if let err = DesktopWallpaperManager.shared.lastErrorMessage {
                                sendResponse("ERROR:\(err)")
                            } else {
                                sendResponse("ERROR:壁纸渲染失败，请尝试其他壁纸（查看 /tmp/wallpaperengine-cli-daemon.log 获取详情）")
                            }
                        }
                    } else {
                        sendResponse("NO_PATH")
                    }
                case .pause:
                    DesktopWallpaperManager.shared.pauseWallpaper(screen: msg.screen ?? 0)
                    sendResponse("OK")
                case .resume:
                    DesktopWallpaperManager.shared.resumeWallpaper(screen: msg.screen ?? 0)
                    sendResponse("OK")
                case .stop:
                    if let screen = msg.screen {
                        DesktopWallpaperManager.shared.stopWallpaper(screen: screen)
                    } else {
                        DesktopWallpaperManager.shared.stopAllWallpapers()
                    }
                    sendResponse("OK")
                case .capture:
                    let screen = msg.screen ?? 0
                    guard screen >= 0 else {
                        sendResponse("ERROR:无效的屏幕索引")
                        return
                    }
                    DesktopWallpaperManager.shared.captureWallpaperFrame(screen: screen) { success in
                        if success {
                            sendResponse("OK")
                        } else {
                            sendResponse("ERROR:当前屏幕没有可捕获的 Web 壁纸画面")
                        }
                    }
                case .applyProperties:
                    if let propertiesJSON = msg.propertiesJSON {
                        let applied = DesktopWallpaperManager.shared.applyWebWallpaperProperties(propertiesJSON, screen: msg.screen ?? 0)
                        dlog("[Daemon] applyProperties applied=\(applied) screen=\(msg.screen ?? 0)")
                        if applied {
                            sendResponse("OK")
                        } else {
                            sendResponse("ERROR:当前屏幕没有运行中的 Web 壁纸可应用属性")
                        }
                    } else {
                        sendResponse("ERROR:缺少 propertiesJSON")
                    }
                case .goOpaque:
                    let screen = msg.screen ?? 0
                    DesktopWallpaperManager.shared.goOpaque(screen: screen)
                    sendResponse("OK")
                case .setImmersion:
                    DesktopWallpaperManager.shared.setImmersionMode(msg.enabled ?? false, screen: msg.screen)
                    if msg.expectsResponse == false {
                        close(fd)
                    } else {
                        sendResponse("OK")
                    }
                case .crop:
                    let applied = DesktopWallpaperManager.shared.applyWebWallpaperCrop(
                        crop: msg.crop,
                        viewport: msg.viewport,
                        cropTiled: msg.cropTiled,
                        letterboxColorHex: msg.letterboxColorHex,
                        cropRevision: msg.cropRevision,
                        screen: msg.screen ?? 0
                    )
                    dlog("[Daemon] crop applied=\(applied) screen=\(msg.screen ?? 0)")
                    if msg.expectsResponse == true {
                        sendResponse(applied ? "OK" : "ERROR:当前屏幕没有运行中的 Web 壁纸可应用裁切")
                    } else {
                        // 拖拽时的高频更新不回响应，Host 也不会 recv，避免 socket 堆积。
                        close(fd)
                    }
                case .audioControl:
                    DesktopWallpaperManager.shared.setWebAudioControl(muted: msg.muted, volume: msg.volume, screen: msg.screen)
                    sendResponse("OK")
                case .audioData:
                    if let spec = msg.spectrum, spec.count == 128 {
                        DesktopWallpaperManager.shared.pushWebAudioFrame(spec)
                    }
                    // 不发响应：30fps 高频命令，sendResponse 会塞爆缓冲且让 App 侧每帧都要 recv。
                    // 必须显式关闭 fd，否则每帧泄漏一个文件描述符，~8s 后耗尽（256/30fps）导致 daemon 完全停止接收 IPC。
                    close(fd)
                case .mediaUpdate:
                    dlog("[Daemon] mediaUpdate enabled=\(msg.enabled ?? false) title=\(msg.title ?? "") state=\(msg.state ?? 0)")
                    DesktopWallpaperManager.shared.pushWebMediaUpdate(
                        enabled: msg.enabled ?? false,
                        title: msg.title ?? "",
                        artist: msg.artist ?? "",
                        albumTitle: msg.albumTitle ?? "",
                        state: msg.state ?? 0,
                        position: msg.position ?? 0,
                        duration: msg.duration ?? 0,
                        rate: msg.rate ?? 1
                    )
                    // 低频；仍 fire-and-forget，避免阻塞 Host 主线程
                    close(fd)
                case .mediaThumbnail:
                    let thumbLen = (msg.thumbnail ?? "").count
                    dlog("[Daemon] mediaThumbnail len=\(thumbLen)")
                    DesktopWallpaperManager.shared.pushWebMediaThumbnail(msg.thumbnail ?? "")
                    close(fd)
                case .mediaLyrics:
                    let n = msg.lines?.count ?? 0
                    dlog("[Daemon] mediaLyrics has=\(msg.hasLyrics ?? false) lines=\(n) songId=\(msg.songId ?? "")")
                    DesktopWallpaperManager.shared.pushWebMediaLyrics(
                        hasLyrics: msg.hasLyrics ?? false,
                        title: msg.title ?? "",
                        artist: msg.artist ?? "",
                        songId: msg.songId ?? "",
                        storefront: msg.storefront ?? "",
                        source: msg.source ?? "",
                        lines: msg.lines ?? []
                    )
                    close(fd)
                case .mediaLyricsLine:
                    DesktopWallpaperManager.shared.pushWebMediaLyricsLine(
                        index: msg.index ?? -1,
                        text: msg.text ?? "",
                        nextText: msg.nextText ?? "",
                        previousText: msg.previousText ?? "",
                        start: msg.start ?? 0,
                        end: msg.end,
                        progress: msg.progress ?? 0,
                        elapsedTime: msg.elapsedTime ?? 0,
                        hasLine: msg.hasLine ?? false
                    )
                    close(fd)
                }
            }
        }
    }
}


// MARK: - Web 跨时段视觉差分探针（probe-time）

final class WebTimeProbeRunner {
    struct Options {
        let path: String
        let width: Int
        let height: Int
        let samples: [(time: String, minuteOfDay: Int)]
        let userPropertiesJSON: String?
        let maeThreshold: Double
        let forceRender: Bool
    }

    private let options: Options
    private let staticSignals: [String]
    private let completion: (Int32) -> Void
    private let renderer = WebRendererBridge.shared
    private var bitmaps: [[UInt8]] = []
    private var currentIndex = 0

    init(options: Options, staticSignals: [String], completion: @escaping (Int32) -> Void) {
        self.options = options
        self.staticSignals = staticSignals
        self.completion = completion
    }

    static func scanStaticWallClockSignals(at path: String) -> [String] {
        let fm = FileManager.default
        let rootURL: URL
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir) {
            rootURL = isDir.boolValue ? URL(fileURLWithPath: path) : URL(fileURLWithPath: path).deletingLastPathComponent()
        } else {
            return []
        }

        let patterns: [(label: String, needle: String)] = [
            ("js:new Date", "new Date"),
            ("js:Date.now", "Date.now"),
            ("js:getHours", ".getHours("),
            ("js:getMinutes", ".getMinutes("),
            ("js:toLocaleTimeString", "toLocaleTimeString"),
            ("js:Intl.DateTimeFormat", "DateTimeFormat")
        ]

        var matched = Set<String>()
        var budget = 4_000_000
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        while let fileURL = enumerator.nextObject() as? URL {
            if budget <= 0 || matched.count == patterns.count { break }
            let ext = fileURL.pathExtension.lowercased()
            guard ext == "html" || ext == "htm" || ext == "js" || ext == "mjs" else { continue }
            guard let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
                  let size = vals.fileSize, size > 0, size <= 1_500_000 else { continue }
            guard let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]),
                  let text = String(data: data, encoding: .utf8) else { continue }
            budget -= data.count
            for (label, needle) in patterns where !matched.contains(label) {
                if text.contains(needle) {
                    matched.insert(label)
                }
            }
        }
        return Array(matched).sorted()
    }

    static func emitResult(
        timeDependent: Bool,
        staticSignals: [String],
        samples: [(time: String, minuteOfDay: Int)],
        clusters: [[Int]],
        maxPairwiseMAE: Double
    ) {
        let sampleDicts: [[String: Any]] = samples.map {
            ["time": $0.time, "minuteOfDay": $0.minuteOfDay]
        }
        let payload: [String: Any] = [
            "timeDependent": timeDependent,
            "staticSignals": staticSignals,
            "samples": sampleDicts,
            "clusters": clusters,
            "maxPairwiseMAE": (maxPairwiseMAE * 100.0).rounded() / 100.0
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            print("TIME_PROBE:\(json)")
            fflush(stdout)
        }
    }

    func start() {
        runNextSample()
    }

    private func runNextSample() {
        guard currentIndex < options.samples.count else {
            finishProbe()
            return
        }
        let sample = options.samples[currentIndex]
        renderer.loadWallpaper(
            path: options.path,
            width: options.width,
            height: options.height,
            screen: nil,
            offscreen: true,
            userPropertiesJSON: options.userPropertiesJSON,
            overrideMinuteOfDay: sample.minuteOfDay
        ) { [weak self] success in
            guard let self else { return }
            guard success else {
                self.renderer.stop(screen: WebRendererBridge.offlineBakeScreen)
                fputs("[probe-time] Web 壁纸加载失败 (sample=\(sample.time))\n", stderr)
                self.completion(1)
                return
            }
            // 等待 1.5s 让页面脚本基于虚拟时刻完成首帧渲染与过渡
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                self.renderer.snapshotWebView(screen: WebRendererBridge.offlineBakeScreen) { [weak self] image in
                    guard let self else { return }
                    let pixels = image.flatMap { self.rgbaPixels(from: $0, width: self.options.width, height: self.options.height) }
                        ?? [UInt8](repeating: 0, count: self.options.width * self.options.height * 4)
                    self.bitmaps.append(pixels)
                    self.currentIndex += 1
                    self.runNextSample()
                }
            }
        }
    }

    private func finishProbe() {
        renderer.stop(screen: WebRendererBridge.offlineBakeScreen)
        let n = bitmaps.count
        var matrix = Array(repeating: Array(repeating: 0.0, count: n), count: n)
        var maxMAE = 0.0
        for i in 0..<n {
            for j in (i + 1)..<n {
                let mae = Self.rgbMAE255(bitmaps[i], bitmaps[j])
                matrix[i][j] = mae
                matrix[j][i] = mae
                if mae > maxMAE { maxMAE = mae }
            }
        }
        let clusters = Self.clusterByMAE(count: n, matrix: matrix, threshold: options.maeThreshold)
        let timeDependent = clusters.count > 1
        Self.emitResult(
            timeDependent: timeDependent,
            staticSignals: staticSignals,
            samples: options.samples,
            clusters: clusters,
            maxPairwiseMAE: maxMAE
        )
        completion(0)
    }

    private func rgbaPixels(from image: NSImage, width: Int, height: Int) -> [UInt8]? {
        guard width > 0, height > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            ctx.draw(cgImage, in: rect)
            return bytes
        }
        return nil
    }

    private static func rgbMAE255(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255.0 }
        var sum: UInt64 = 0
        var count: UInt64 = 0
        var i = 0
        while i + 3 < a.count {
            sum += UInt64(abs(Int(a[i]) - Int(b[i])))
            sum += UInt64(abs(Int(a[i + 1]) - Int(b[i + 1])))
            sum += UInt64(abs(Int(a[i + 2]) - Int(b[i + 2])))
            count += 3
            i += 4
        }
        return count == 0 ? 255.0 : Double(sum) / Double(count)
    }

    private static func clusterByMAE(count n: Int, matrix: [[Double]], threshold: Double) -> [[Int]] {
        var clusters: [[Int]] = []
        for i in 0..<n {
            var placed = false
            for cIdx in 0..<clusters.count {
                if clusters[cIdx].allSatisfy({ matrix[i][$0] <= threshold }) {
                    clusters[cIdx].append(i)
                    placed = true
                    break
                }
            }
            if !placed {
                clusters.append([i])
            }
        }
        return clusters
    }
}

// MARK: - Main
@main
struct WallpaperEngineCLI {
    static func main() {
        let allArgs = CommandLine.arguments
        let isDaemon = allArgs.count > 1 && allArgs[1] == "daemon"

        if isDaemon {
            runDaemon()
            return
        }

        // Client mode
        // 忽略 SIGPIPE：client 向旧 daemon 发送 stop 命令时，若旧 daemon 已卡死（如 fd 泄漏导致
        // accept 循环阻塞），socket 写入端不可读会触发 SIGPIPE。默认动作是终止进程（exit 13），
        // 导致后续 startDaemonProcess() 根本不执行，新 daemon 无法启动。
        signal(SIGPIPE, SIG_IGN)

        let args = Array(allArgs.dropFirst())
        let remainingArgs = args

        guard let command = remainingArgs.first else {
            printUsage()
            exit(1)
        }

        switch command {
        case "bake":
            runOfflineBake(arguments: Array(remainingArgs.dropFirst()))

        case "probe-time":
            runTimeProbe(arguments: Array(remainingArgs.dropFirst()))

        case "set", "pause", "resume", "stop", "stop-screen", "exit", "capture", "apply-properties":
            if command == "stop" || command == "exit" {
                stopDaemonIfRunning()
                exit(0)
            }

            if command == "set" {
                // 复用已有 daemon（支持多屏各自独立壁纸）；仅在 daemon 未运行时启动新的
                if !isDaemonRunning() {
                    startDaemonProcess()
                    var attempts = 0
                    while !isDaemonRunning() && attempts < 30 {
                        Thread.sleep(forTimeInterval: 0.1)
                        attempts += 1
                    }
                    guard isDaemonRunning() else {
                        print("Failed to start daemon.")
                        exit(1)
                    }
                }
            } else if !isDaemonRunning() {
                // Per-screen stop is idempotent: the target daemon may already
                // have exited while the App was completing a display switch.
                if command == "stop-screen" {
                    exit(0)
                }
                guard isDaemonRunning() else {
                    print("Daemon not responding")
                    exit(1)
                }
            }

            let msg: IPCMessage
            switch command {
            case "set":
                var setArgs = Array(remainingArgs.dropFirst())
                guard !setArgs.isEmpty else {
                    print("Usage: wallpaperengine-cli set <path> [screen_index] [--fps 60...240] [--render-scale 50...100] [--initial-crop <base64-json>]")
                    exit(1)
                }
                var initialCrop: InitialWebCropPayload?
                if let cropFlagIndex = setArgs.lastIndex(of: "--initial-crop") {
                    guard cropFlagIndex + 2 == setArgs.count,
                          let cropData = Data(base64Encoded: setArgs[cropFlagIndex + 1]),
                          let decoded = try? JSONDecoder().decode(InitialWebCropPayload.self, from: cropData) else {
                        print("Invalid --initial-crop payload")
                        exit(1)
                    }
                    initialCrop = decoded
                    setArgs.removeSubrange(cropFlagIndex...)
                }
                var fps = 60
                if let fpsFlagIndex = setArgs.lastIndex(of: "--fps") {
                    guard fpsFlagIndex + 1 < setArgs.count,
                          let parsed = Int(setArgs[fpsFlagIndex + 1]),
                          (60...240).contains(parsed) else {
                        print("Invalid --fps value (expected 60...240)")
                        exit(1)
                    }
                    fps = parsed
                    setArgs.removeSubrange(fpsFlagIndex...fpsFlagIndex + 1)
                }
                var renderScalePercent = 100
                if let scaleFlagIndex = setArgs.lastIndex(of: "--render-scale") {
                    guard scaleFlagIndex + 1 < setArgs.count,
                          let parsed = Int(setArgs[scaleFlagIndex + 1]),
                          (50...100).contains(parsed) else {
                        print("Invalid --render-scale value (expected 50...100)")
                        exit(1)
                    }
                    renderScalePercent = parsed
                    setArgs.removeSubrange(scaleFlagIndex...scaleFlagIndex + 1)
                }
                guard !setArgs.isEmpty else {
                    print("Usage: wallpaperengine-cli set <path> [screen_index] [--fps 60...240] [--render-scale 50...100] [--initial-crop <base64-json>]")
                    exit(1)
                }
                var path = setArgs.joined(separator: " ")
                var screen: Int? = nil
                if setArgs.count > 1, let s = Int(setArgs.last!) {
                    screen = s
                    path = setArgs.dropLast().joined(separator: " ")
                }
                msg = IPCMessage(
                    command: .set,
                    path: path,
                    screen: screen,
                    fps: fps,
                    renderScalePercent: renderScalePercent,
                    crop: initialCrop?.crop,
                    viewport: initialCrop?.viewport,
                    cropTiled: initialCrop?.cropTiled,
                    letterboxColorHex: initialCrop?.letterboxColorHex,
                    cropRevision: initialCrop?.cropRevision
                )
            case "apply-properties":
                let applyArgs = Array(remainingArgs.dropFirst())
                guard !applyArgs.isEmpty else {
                    print("Usage: wallpaperengine-cli apply-properties <json> [screen_index]")
                    exit(1)
                }
                var jsonStr = applyArgs.joined(separator: " ")
                var applyScreen: Int? = nil
                if applyArgs.count > 1, let s = Int(applyArgs.last!) {
                    applyScreen = s
                    jsonStr = applyArgs.dropLast().joined(separator: " ")
                }
                msg = IPCMessage(command: .applyProperties, path: nil, screen: applyScreen, propertiesJSON: jsonStr)
            case "pause":
                let pauseArgs = Array(remainingArgs.dropFirst())
                var pauseScreen: Int? = nil
                if let s = pauseArgs.first, let screenIdx = Int(s) {
                    pauseScreen = screenIdx
                }
                msg = IPCMessage(command: .pause, path: nil, screen: pauseScreen)
            case "resume":
                let resumeArgs = Array(remainingArgs.dropFirst())
                var resumeScreen: Int? = nil
                if let s = resumeArgs.first, let screenIdx = Int(s) {
                    resumeScreen = screenIdx
                }
                msg = IPCMessage(command: .resume, path: nil, screen: resumeScreen)
            case "capture":
                let captureArgs = Array(remainingArgs.dropFirst())
                guard captureArgs.count <= 1,
                      let captureScreen = captureArgs.first.flatMap(Int.init),
                      captureScreen >= 0 else {
                    print("Usage: wallpaperengine-cli capture <screen_index>")
                    exit(1)
                }
                msg = IPCMessage(command: .capture, path: nil, screen: captureScreen)
            case "stop-screen":
                let stopArgs = Array(remainingArgs.dropFirst())
                guard stopArgs.count == 1,
                      let stopScreen = Int(stopArgs[0]),
                      stopScreen >= 0 else {
                    print("Usage: wallpaperengine-cli stop-screen <screen_index>")
                    exit(1)
                }
                msg = IPCMessage(command: .stop, path: nil, screen: stopScreen)
            case "stop", "exit":
                let stopArgs = Array(remainingArgs.dropFirst())
                var stopScreen: Int? = nil
                if let s = stopArgs.first, let screenIdx = Int(s) {
                    stopScreen = screenIdx
                }
                msg = IPCMessage(command: .stop, path: nil, screen: stopScreen)
            default:
                print("Unknown command: \(command)")
                exit(1)
            }

            let responseTimeout: TimeInterval = command == "set" ? 35.0 : (command == "capture" ? 10.0 : 5.0)
            if let err = Client.sendAndWaitForOK(msg, timeout: responseTimeout) {
                if err == "OK" {
                    // success
                } else if err.hasPrefix("ERROR:") {
                    let message = String(err.dropFirst("ERROR:".count))
                    print(message)
                    exit(1)
                } else {
                    print(err)
                    exit(1)
                }
            } else {
                print("Daemon communication failed")
                exit(1)
            }

        default:
            print("Unknown command: \(command)")
            printUsage()
            exit(1)
        }
    }

    private static func runDaemon() {
        let app = NSApplication.shared
        // 作为后台 daemon，不显示 Dock 图标、不占用菜单栏、不 stealing focus
        app.setActivationPolicy(.prohibited)
        // 防御性阻止窗口框架改变 activation policy 或抢焦点
        swizzleActivateIgnoringOtherApps()
        swizzleSetActivationPolicy()
        let delegate = Daemon.shared
        app.delegate = delegate
        app.run()
    }

    private static var offlineBakeRunner: WebOfflineBakeRunner?
    private static var timeProbeRunner: WebTimeProbeRunner?

    private static func parseHHMMToMinutes(_ spec: String) -> Int? {
        let parts = spec.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count == 2 || parts.count == 3,
              let hour = Int(parts[0]),
              let minute = Int(parts[1]),
              (0..<24).contains(hour),
              (0..<60).contains(minute) else {
            return nil
        }
        return hour * 60 + minute
    }

    private static func formatMinutesHHMM(_ minuteOfDay: Int) -> String {
        let m = ((minuteOfDay % 1440) + 1440) % 1440
        return String(format: "%02d:%02d", m / 60, m % 60)
    }

    private static func runTimeProbe(arguments: [String]) {
        if arguments.contains("--help") || arguments.contains("-h") {
            print("Usage: wallpaperengine-cli probe-time <path> [--times 03:00,07:00,12:00,18:00] [--size 320x180] [--properties-base64 <b64>] [--mae-threshold 2.0] [--force-render]")
            exit(0)
        }
        guard let options = parseTimeProbeOptions(arguments) else {
            fputs("Usage: wallpaperengine-cli probe-time <path> [--times 03:00,07:00,12:00,18:00] [--size 320x180] [--properties-base64 <b64>] [--mae-threshold 2.0] [--force-render]\n", stderr)
            exit(1)
        }

        let signals = WebTimeProbeRunner.scanStaticWallClockSignals(at: options.path)
        if !options.forceRender && signals.isEmpty {
            WebTimeProbeRunner.emitResult(
                timeDependent: false,
                staticSignals: [],
                samples: options.samples,
                clusters: [],
                maxPairwiseMAE: 0.0
            )
            exit(0)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        timeProbeRunner = WebTimeProbeRunner(options: options, staticSignals: signals) { exitCode in
            exit(exitCode)
        }
        timeProbeRunner?.start()
        app.run()
    }

    private static func parseTimeProbeOptions(_ arguments: [String]) -> WebTimeProbeRunner.Options? {
        guard let path = arguments.first, !path.hasPrefix("--") else { return nil }
        var width = 320
        var height = 180
        var timesRaw = "03:00,07:00,12:00,18:00"
        var userPropertiesJSON: String?
        var maeThreshold = 2.0
        var forceRender = false

        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--force-render" {
                forceRender = true
                index += 1
                continue
            }
            guard index + 1 < arguments.count else { return nil }
            let value = arguments[index + 1]
            switch arg {
            case "--times":
                timesRaw = value
            case "--size":
                let parts = value.lowercased().split(separator: "x")
                guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return nil }
                width = max(64, min(1920, w))
                height = max(64, min(1080, h))
            case "--properties-base64":
                guard let data = Data(base64Encoded: value),
                      let json = String(data: data, encoding: .utf8) else { return nil }
                userPropertiesJSON = json
            case "--mae-threshold":
                guard let parsed = Double(value), parsed.isFinite else { return nil }
                maeThreshold = max(0.1, min(255.0, parsed))
            default:
                fputs("Unknown probe-time option: \(arg)\n", stderr)
                return nil
            }
            index += 2
        }

        var samples: [(time: String, minuteOfDay: Int)] = []
        for token in timesRaw.split(separator: ",") {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard let minute = parseHHMMToMinutes(trimmed) else { return nil }
            samples.append((formatMinutesHHMM(minute), minute))
        }
        guard samples.count >= 2 else { return nil }
        return WebTimeProbeRunner.Options(
            path: path,
            width: width,
            height: height,
            samples: samples,
            userPropertiesJSON: userPropertiesJSON,
            maeThreshold: maeThreshold,
            forceRender: forceRender
        )
    }

    private static func runOfflineBake(arguments: [String]) {
        guard let options = parseOfflineBakeOptions(arguments) else {
            printUsage()
            exit(1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        offlineBakeRunner = WebOfflineBakeRunner(options: options) { result in
            switch result {
            case .success:
                exit(0)
            case .failure(let error):
                fputs("Web bake failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        offlineBakeRunner?.start()
        app.run()
    }

    private static func parseOfflineBakeOptions(_ arguments: [String]) -> WebOfflineBakeRunner.Options? {
        guard let path = arguments.first, !path.hasPrefix("--") else {
            fputs("Usage: wallpaperengine-cli bake <path> --size WxH --fps auto|N --duration S --out <path> [--properties-base64 <base64>]\n", stderr)
            return nil
        }

        var width: Int?
        var height: Int?
        var requestedFPS: Double?
        var hasFrameRateOption = false
        var duration: TimeInterval?
        var outputPath: String?
        var userPropertiesJSON: String?
        var overrideMinuteOfDay: Int?
        var index = 1

        while index < arguments.count {
            let argument = arguments[index]
            guard index + 1 < arguments.count else {
                fputs("Missing value for \(argument)\n", stderr)
                return nil
            }
            let value = arguments[index + 1]
            switch argument {
            case "--size":
                let parts = value.lowercased().split(separator: "x")
                guard parts.count == 2,
                      let parsedWidth = Int(parts[0]),
                      let parsedHeight = Int(parts[1]) else {
                    fputs("Invalid --size value: \(value)\n", stderr)
                    return nil
                }
                width = max(2, parsedWidth - (parsedWidth % 2))
                height = max(2, parsedHeight - (parsedHeight % 2))
            case "--fps":
                hasFrameRateOption = true
                if value.lowercased() == "auto" {
                    requestedFPS = nil
                } else if let parsedFPS = Double(value),
                          parsedFPS.isFinite,
                          parsedFPS > 0 {
                    requestedFPS = parsedFPS
                } else {
                    fputs("Invalid --fps value: \(value)\n", stderr)
                    return nil
                }
            case "--duration":
                duration = Double(value)
            case "--out":
                outputPath = value
            case "--properties-base64":
                guard let data = Data(base64Encoded: value),
                      let json = String(data: data, encoding: .utf8) else {
                    fputs("Invalid --properties-base64 value\n", stderr)
                    return nil
                }
                userPropertiesJSON = json
            case "--override-time":
                guard let minute = parseHHMMToMinutes(value) else {
                    fputs("Invalid --override-time value: \(value) (expected HH:MM)\n", stderr)
                    return nil
                }
                overrideMinuteOfDay = minute
            default:
                fputs("Unknown bake option: \(argument)\n", stderr)
                return nil
            }
            index += 2
        }

        guard let width, let height, hasFrameRateOption,
              let duration, duration > 0,
              let outputPath, !outputPath.isEmpty else {
            fputs("Usage: wallpaperengine-cli bake <path> --size WxH --fps auto|N --duration S --out <path> [--properties-base64 <base64>]\n", stderr)
            return nil
        }
        return WebOfflineBakeRunner.Options(
            path: path,
            width: width,
            height: height,
            requestedFPS: requestedFPS,
            duration: duration,
            outputURL: URL(fileURLWithPath: outputPath),
            userPropertiesJSON: userPropertiesJSON,
            overrideMinuteOfDay: overrideMinuteOfDay
        )
    }

    private static func swizzleActivateIgnoringOtherApps() {
        let sel = #selector(NSApplication.activate(ignoringOtherApps:))
        guard let method = class_getInstanceMethod(NSApplication.self, sel) else { return }
        let originalImp = method_getImplementation(method)
        let block: @convention(block) (NSApplication, Bool) -> Void = { _, _ in
            // no-op: daemon must never steal focus from the main app
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
        // Keep original IMP reachable? Not needed for simple no-op.
        _ = originalImp
    }

    private static func swizzleSetActivationPolicy() {
        let sel = #selector(NSApplication.setActivationPolicy(_:))
        guard let method = class_getInstanceMethod(NSApplication.self, sel) else { return }
        let originalImp = method_getImplementation(method)
        let block: @convention(block) (NSApplication, NSApplication.ActivationPolicy) -> Bool = { app, policy in
            if policy != .prohibited {
                dlog("[Daemon] Blocked attempt to set activation policy to \(policy)")
                return true
            }
            typealias Fn = @convention(c) (NSApplication, Selector, NSApplication.ActivationPolicy) -> Bool
            let casted = unsafeBitCast(originalImp, to: Fn.self)
            return casted(app, sel, policy)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func startDaemonProcess() {
        // 清理可能残留的旧 daemon 进程和文件
        stopDaemonIfRunning()

        let executable = CommandLine.arguments[0]
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = ["daemon"]
        let logURL = URL(fileURLWithPath: "/tmp/wallpaperengine-cli-daemon.log")
        // FileHandle(forWritingTo:) requires the file to exist; otherwise logging is silently disabled.
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: nil)
        }
        task.standardOutput = try? FileHandle(forWritingTo: logURL)
        task.standardError = task.standardOutput
        var env = ProcessInfo.processInfo.environment
        env["LSUIElement"] = "1"

        task.environment = env
        try? task.run()
    }

    private static func printUsage() {
        print("""
        Usage: wallpaperengine-cli <command>
        Commands:
          set <path> [screen_index] [--fps 60...240] [--render-scale 50...100]
                                     Set a live Web wallpaper
          bake <path> --size WxH --fps auto|N --duration S --out <path> [--override-time HH:MM]
                                     Export a Web wallpaper as dense H.264 MP4
                                     (auto profiles active video cadence; precise media seek)
          probe-time <path> [--times 03:00,07:00,12:00,18:00] [--size 320x180] [--mae-threshold 2.0]
                                     Probe time-of-day visual differences and cluster time variants
          capture <screen_index>    Capture the current Web wallpaper frame
          pause                       Pause wallpaper
          resume                      Resume wallpaper
          stop-screen <screen_index>  Stop wallpaper on one display
          stop                        Stop wallpaper
          exit                        Alias for stop
        """)
    }
}


// MARK: - NSWorkspace 扩展：设置壁纸到所有 Spaces

extension NSWorkspace {
    func setDesktopImageURLForAllSpaces(_ url: URL, for screen: NSScreen, options: [DesktopImageOptionKey: Any] = [:]) throws {
        var merged = options
        merged[DesktopImageOptionKey(rawValue: "NSWorkspaceDesktopImageAllSpacesKey")] = NSNumber(value: true)
        try setDesktopImageURL(url, for: screen, options: merged)
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("com.apple.desktop"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}
