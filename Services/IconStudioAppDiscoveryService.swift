import AppKit
import Darwin
import Foundation

// MARK: - 本地应用、Dock 布局与自定义图标状态探测

final class IconStudioAppDiscoveryService: @unchecked Sendable {
    static let shared = IconStudioAppDiscoveryService()

    private let customScanFoldersKey = "icon_studio_custom_scan_folders_v1"
    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = WaifuXPreferences.shared) {
        self.defaults = defaults
    }

    // MARK: - 自定义扫描目录管理

    func customScanFolders() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return defaults.stringArray(forKey: customScanFoldersKey) ?? []
    }

    func addCustomScanFolder(_ path: String) {
        let clean = URL(fileURLWithPath: path).standardizedFileURL.path
        lock.lock()
        var current = defaults.stringArray(forKey: customScanFoldersKey) ?? []
        if !current.contains(clean) {
            current.append(clean)
            defaults.set(current, forKey: customScanFoldersKey)
        }
        lock.unlock()
    }

    func removeCustomScanFolder(_ path: String) {
        lock.lock()
        var current = defaults.stringArray(forKey: customScanFoldersKey) ?? []
        current.removeAll { $0 == path }
        defaults.set(current, forKey: customScanFoldersKey)
        lock.unlock()
    }

    // MARK: - Dock 布局读取

    func loadDockLayout() -> DockLayoutSnapshot {
        var snapshot = DockLayoutSnapshot()
        var seenPinned = Set<String>()

        let plistPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/com.apple.dock.plist")
            .path

        if let dict = NSDictionary(contentsOfFile: plistPath),
           let persistentApps = dict["persistent-apps"] as? [[String: Any]] {
            for entry in persistentApps {
                guard let tileData = entry["tile-data"] as? [String: Any],
                      let fileData = tileData["file-data"] as? [String: Any],
                      let urlString = fileData["_CFURLString"] as? String else {
                    continue
                }
                let url = urlString.hasPrefix("/")
                    ? URL(fileURLWithPath: urlString)
                    : URL(string: urlString)
                guard let url, url.isFileURL else { continue }
                let normalized = Self.canonicalPath(for: url)
                if FileManager.default.fileExists(atPath: normalized),
                   seenPinned.insert(normalized).inserted {
                    snapshot.pinnedPaths.append(normalized)
                }
            }
        }

        var runningSet = Set<String>()
        for running in NSWorkspace.shared.runningApplications {
            guard running.activationPolicy == .regular,
                  let bundleURL = running.bundleURL else { continue }
            let normalized = Self.canonicalPath(for: bundleURL)
            if runningSet.insert(normalized).inserted && !seenPinned.contains(normalized) {
                snapshot.runningOnlyPaths.append(normalized)
            }
        }

        snapshot.allPaths = seenPinned.union(runningSet)
        return snapshot
    }

    // MARK: - 扫描本地应用 + 跟踪的文件夹

    func discoverTargets(trackedFolders: [String]) -> (targets: [LocalAppTarget], dock: DockLayoutSnapshot) {
        let dock = loadDockLayout()
        let dockIndexMap = Dictionary(
            uniqueKeysWithValues: dock.pinnedPaths.enumerated().map { ($1, $0) }
        )
        let runningPaths = Set(
            NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
                .compactMap { $0.bundleURL.map(Self.canonicalPath(for:)) }
        )

        let fm = FileManager.default
        let homeApps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        var roots = [
            "/Applications",
            homeApps,
        ]
        roots.append(contentsOf: customScanFolders())

        var uniqueRoots: [String] = []
        var rootSeen = Set<String>()
        for r in roots {
            let expanded = (r as NSString).expandingTildeInPath
            if rootSeen.insert(expanded).inserted && fm.fileExists(atPath: expanded) {
                uniqueRoots.append(expanded)
            }
        }

        var discoveredByPath: [String: LocalAppTarget] = [:]

        for root in uniqueRoots {
            let rootURL = URL(fileURLWithPath: root, isDirectory: true)
            guard let enumerator = fm.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for case let url as URL in enumerator {
                if enumerator.level >= 4 {
                    enumerator.skipDescendants()
                }
                guard url.pathExtension.lowercased() == "app" else { continue }
                enumerator.skipDescendants()
                if let target = buildAppTarget(
                    at: url,
                    isFolder: false,
                    dockIndexMap: dockIndexMap,
                    dockAllPaths: dock.allPaths,
                    runningPaths: runningPaths
                ) {
                    if discoveredByPath[target.id] == nil {
                        discoveredByPath[target.id] = target
                    }
                }
            }
        }

        // 确保 Dock 中固定但位于非标准路径的应用也被收录
        for dockPath in dock.pinnedPaths where discoveredByPath[dockPath] == nil {
            let url = URL(fileURLWithPath: dockPath)
            if url.pathExtension.lowercased() == "app",
               let target = buildAppTarget(
                   at: url,
                   isFolder: false,
                   dockIndexMap: dockIndexMap,
                   dockAllPaths: dock.allPaths,
                   runningPaths: runningPaths
               ) {
                discoveredByPath[target.id] = target
            }
        }

        // 合并用户添加的自定义文件夹
        for folderPath in trackedFolders {
            let url = URL(fileURLWithPath: folderPath, isDirectory: true)
            guard fm.fileExists(atPath: url.path) else { continue }
            if let folderTarget = buildAppTarget(
                at: url,
                isFolder: true,
                dockIndexMap: dockIndexMap,
                dockAllPaths: dock.allPaths,
                runningPaths: runningPaths
            ) {
                discoveredByPath[folderTarget.id] = folderTarget
            }
        }

        // 系统自带应用（SIP 只读卷）在 macOS 26/27 上无法用 setIcon 换图标，
        // 直接不展示：剔除受保护目标，Dock 快照同步剔除，避免「在 Dock 中」筛选残留。
        discoveredByPath = discoveredByPath.filter { $0.value.writeCapability != .sipProtected }
        let excludedPaths = Set(dock.allPaths).subtracting(discoveredByPath.keys)
        var filteredDock = dock
        filteredDock.pinnedPaths.removeAll { excludedPaths.contains($0) }
        filteredDock.runningOnlyPaths.removeAll { excludedPaths.contains($0) }
        filteredDock.allPaths.subtract(excludedPaths)

        let sorted = discoveredByPath.values.sorted { lhs, rhs in
            if lhs.isInDock != rhs.isInDock { return lhs.isInDock }
            if let li = lhs.dockIndex, let ri = rhs.dockIndex, li != ri { return li < ri }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        return (sorted, filteredDock)
    }

    func buildAppTarget(
        at url: URL,
        isFolder: Bool,
        dockIndexMap: [String: Int] = [:],
        dockAllPaths: Set<String> = [],
        runningPaths: Set<String> = []
    ) -> LocalAppTarget? {
        let fm = FileManager.default
        guard url.isFileURL, fm.fileExists(atPath: url.path) else { return nil }
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true,
              values.isSymbolicLink != true else {
            return nil
        }

        let canonical = Self.canonicalPath(for: url)
        let canonicalURL = URL(fileURLWithPath: canonical, isDirectory: true)

        if isFolder {
            let folderName = canonicalURL.lastPathComponent
            return LocalAppTarget(
                id: canonical,
                url: canonicalURL,
                name: folderName,
                bundleIdentifier: nil,
                bundleName: nil,
                bundleVersion: nil,
                isFolder: true,
                writeCapability: Self.writeCapability(for: canonicalURL, isFolder: true),
                hasCustomIcon: Self.hasCustomIcon(at: canonical),
                isInDock: false,
                dockIndex: nil,
                isRunning: false,
                searchNames: [folderName]
            )
        }

        guard canonicalURL.pathExtension.lowercased() == "app" else { return nil }
        let info = Self.readInfoPlist(at: canonicalURL)
        let bundleID = info?["CFBundleIdentifier"] as? String
        let bundleDisplayName = info?["CFBundleDisplayName"] as? String
        let bundleName = info?["CFBundleName"] as? String
        let fileStem = canonicalURL.deletingPathExtension().lastPathComponent
        let localizedDisplayName = fm.displayName(atPath: canonical)
            .replacingOccurrences(of: ".app", with: "", options: [.anchored, .backwards, .caseInsensitive])

        let primaryName = (!localizedDisplayName.isEmpty ? localizedDisplayName : nil)
            ?? bundleDisplayName
            ?? bundleName
            ?? fileStem

        let bundleVersion = Self.preferredVersion(from: info)
        var searchNames = [
            primaryName,
            fileStem,
            bundleDisplayName,
            bundleName,
            bundleID,
            canonicalURL.lastPathComponent,
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        searchNames = Array(NSOrderedSet(array: searchNames)) as? [String] ?? searchNames

        return LocalAppTarget(
            id: canonical,
            url: canonicalURL,
            name: primaryName,
            bundleIdentifier: bundleID,
            bundleName: bundleDisplayName ?? bundleName,
            bundleVersion: bundleVersion,
            isFolder: false,
            writeCapability: Self.writeCapability(for: canonicalURL, isFolder: false),
            hasCustomIcon: Self.hasCustomIcon(at: canonical),
            isInDock: dockAllPaths.contains(canonical),
            dockIndex: dockIndexMap[canonical],
            isRunning: runningPaths.contains(canonical),
            searchNames: searchNames
        )
    }

    // MARK: - 状态探测 & Bundle 信息

    static func canonicalPath(for url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// 检查 `com.apple.FinderInfo` 扩展属性第 8 字节 `kHasCustomIcon` (0x04) 标志位。
    static func hasCustomIcon(at path: String) -> Bool {
        var finderInfo = [UInt8](repeating: 0, count: 32)
        let size = getxattr(path, "com.apple.FinderInfo", &finderInfo, 32, 0, 0)
        return size >= 9 && (finderInfo[8] & 0x04 != 0)
    }

    static func writeCapability(for url: URL, isFolder: Bool) -> IconTargetWriteCapability {
        let path = url.path
        if path.hasPrefix("/System/") || path == "/System" {
            return .sipProtected
        }
        if let volumeValues = try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
           volumeValues.volumeIsReadOnly == true {
            return .sipProtected
        }

        let fm = FileManager.default
        if isFolder {
            return fm.isWritableFile(atPath: path) ? .directWritable : .requiresAdmin
        }

        // `.app` 的自定义图标实际写入 `<App>.app/Icon\r` + bundle 根 xattr
        let iconFilePath = url.appendingPathComponent("Icon\r").path
        let bundleWritable = fm.isWritableFile(atPath: path)
        let iconFileWritable = !fm.fileExists(atPath: iconFilePath) || fm.isWritableFile(atPath: iconFilePath)

        // root 属主即使权限位宽松也可能需要 TCC App Management / admin
        let uid = getuid()
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let ownerID = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value,
           ownerID != uid && !bundleWritable {
            return .requiresAdmin
        }

        return (bundleWritable && iconFileWritable) ? .directWritable : .requiresAdmin
    }

    /// 直接读取磁盘 `Info.plist`，避免 `Bundle` 缓存导致应用更新后版本号陈旧。
    static func readInfoPlist(at appURL: URL) -> [String: Any]? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        return dict
    }

    static func currentBundleVersion(for appPath: String) -> String? {
        preferredVersion(from: readInfoPlist(at: URL(fileURLWithPath: appPath)))
    }

    static func infoPlistModificationDate(for appPath: String) -> Date? {
        let plistPath = URL(fileURLWithPath: appPath)
            .appendingPathComponent("Contents/Info.plist")
            .path
        return (try? FileManager.default.attributesOfItem(atPath: plistPath)[.modificationDate]) as? Date
    }

    static func bundledIconURLs(for appURL: URL) -> [URL] {
        let resourcesURL = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: resourcesURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let icnsFiles = files.filter { $0.pathExtension.lowercased() == "icns" }
        var primaryFileName: String?
        if let info = readInfoPlist(at: appURL),
           var iconFile = info["CFBundleIconFile"] as? String {
            if !iconFile.lowercased().hasSuffix(".icns") {
                iconFile += ".icns"
            }
            primaryFileName = iconFile.lowercased()
        }

        return icnsFiles.sorted { lhs, rhs in
            let lhsPrimary = lhs.lastPathComponent.lowercased() == primaryFileName
            let rhsPrimary = rhs.lastPathComponent.lowercased() == primaryFileName
            if lhsPrimary != rhsPrimary { return lhsPrimary }
            return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
        }
    }

    private static func preferredVersion(from info: [String: Any]?) -> String? {
        guard let info else { return nil }
        let short = (info["CFBundleShortVersionString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let build = (info["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (short, build) {
        case let (.some(s), .some(b)) where !s.isEmpty && !b.isEmpty && s != b:
            return "\(s) (\(b))"
        case let (.some(s), _) where !s.isEmpty:
            return s
        case let (_, .some(b)) where !b.isEmpty:
            return b
        default:
            return nil
        }
    }
}
