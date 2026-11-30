import Foundation

// MARK: - 应用别名表与搜索排序

final class IconStudioAliasStore: @unchecked Sendable {
    static let shared = IconStudioAliasStore()

    private let customAliasesKey = "icon_studio_custom_aliases_v1"
    private let lock = NSLock()
    private let defaults: UserDefaults

    /// 常见中英文桌面应用映射，提升 macOSicons 搜索命中率。
    static let builtInAliases: [String: String] = [
        "微信": "WeChat",
        "wechat": "WeChat",
        "企业微信": "WeCom",
        "钉钉": "DingTalk",
        "飞书": "Lark",
        "lark": "Lark",
        "qq": "QQ",
        "腾讯会议": "Tencent Meeting",
        "网易云音乐": "NetEase Cloud Music",
        "qq音乐": "QQ Music",
        "酷狗音乐": "KuGou",
        "百度网盘": "Baidu Netdisk",
        "阿里云盘": "Aliyun Drive",
        "夸克网盘": "Quark",
        "哔哩哔哩": "Bilibili",
        "爱奇艺": "iQIYI",
        "腾讯视频": "Tencent Video",
        "优酷": "Youku",
        "剪映专业版": "CapCut",
        "剪映": "CapCut",
        "wpsoffice": "WPS Office",
        "wps office": "WPS Office",
        "有道词典": "Youdao Dictionary",
        "有道云笔记": "Youdao Note",
        "印象笔记": "Evernote",
        "语雀": "Yuque",
        "讯飞输入法": "iFlytek",
        "搜狗输入法": "Sogou",
        "百度输入法": "Baidu Input",
        "visual studio code": "VS Code",
        "vscode": "VS Code",
        "google chrome": "Chrome",
        "microsoft edge": "Edge",
        "microsoft word": "Word",
        "microsoft excel": "Excel",
        "microsoft powerpoint": "PowerPoint",
        "microsoft outlook": "Outlook",
        "microsoft teams": "Teams",
        "microsoft onedrive": "OneDrive",
        "microsoft to do": "Microsoft To Do",
        "iterm": "iTerm2",
        "intellij idea ce": "IntelliJ IDEA",
        "intellij idea ultimate": "IntelliJ IDEA",
        "pycharm ce": "PyCharm",
        "clashx pro": "ClashX",
        "clash verge": "Clash Verge",
        "sublime text": "Sublime Text",
        "telegram desktop": "Telegram",
        "obs studio": "OBS",
        "android studio": "Android Studio",
        "docker desktop": "Docker",
        "postman": "Postman",
        "raycast": "Raycast",
        "orbstack": "OrbStack",
        "iina": "IINA",
        "keka": "Keka",
        "bob": "Bob",
        "微信输入法": "WeType",
        "豆包": "Doubao",
        "kimi": "Kimi",
        "元宝": "Yuanbao",
        "deepseek": "DeepSeek",
        "chatgpt": "ChatGPT",
        "claude": "Claude",
    ]

    init(defaults: UserDefaults = WaifuXPreferences.shared) {
        self.defaults = defaults
    }

    func allCustomAliases() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return readCustomAliasesLocked()
    }

    func customAlias(for appPath: String) -> String? {
        let map = allCustomAliases()
        guard let value = map[appPath]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    func setCustomAlias(_ alias: String?, for appPath: String) {
        lock.lock()
        defer { lock.unlock() }
        var map = readCustomAliasesLocked()
        let trimmed = alias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            map.removeValue(forKey: appPath)
        } else {
            map[appPath] = trimmed
        }
        if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: customAliasesKey)
        }
    }

    func builtInAlias(for app: LocalAppTarget) -> String? {
        let candidates = [app.name, app.bundleName, app.url.deletingPathExtension().lastPathComponent]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        for candidate in candidates {
            if let hit = Self.builtInAliases[candidate] {
                return hit
            }
        }
        return nil
    }

    func effectiveDisplayAlias(for app: LocalAppTarget) -> String? {
        customAlias(for: app.id) ?? builtInAlias(for: app)
    }

    /// 按优先级生成查询关键词序列，首项最可能一次命中以节省 API 配额。
    func resolvedQueries(for app: LocalAppTarget) -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()

        func appendQuery(_ raw: String?) {
            guard let raw else { return }
            let clean = IconSearchRanker.normalizedQuery(raw)
            let key = clean.lowercased()
            guard !clean.isEmpty, seen.insert(key).inserted else { return }
            ordered.append(clean)
        }

        appendQuery(customAlias(for: app.id))
        appendQuery(builtInAlias(for: app))

        let fileStem = app.url.deletingPathExtension().lastPathComponent
        appendQuery(fileStem)
        appendQuery(app.bundleName)
        appendQuery(app.name)

        // 剥离尾部年份/版本词（如 "Adobe Photoshop 2025" -> "Adobe Photoshop"）
        for base in [fileStem, app.name] {
            let stripped = Self.stripTrailingEditionTokens(base)
            appendQuery(stripped)
            if stripped.lowercased().hasPrefix("adobe ") {
                appendQuery(String(stripped.dropFirst("adobe ".count)))
            }
        }

        return ordered
    }

    static func stripTrailingEditionTokens(_ text: String) -> String {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count > 1 else { return text }
        let trailingTokens: Set<String> = [
            "pro", "plus", "ce", "community", "ultimate", "desktop", "studio",
            "edition", "mac", "macos", "app", "2023", "2024", "2025", "2026", "2027"
        ]
        var trimmed = tokens
        while trimmed.count > 1, let last = trimmed.last?.lowercased(), trailingTokens.contains(last) {
            trimmed.removeLast()
        }
        return trimmed.joined(separator: " ")
    }

    private func readCustomAliasesLocked() -> [String: String] {
        guard let data = defaults.data(forKey: customAliasesKey),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded
    }
}

// MARK: - 搜索排序与本地图标包配对

enum IconSearchRanker {
    private static let foldingLocale = Locale(identifier: "en_US_POSIX")

    static func normalizedQuery(_ query: String) -> String {
        query
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func rankAndDeduplicate(
        _ icons: [MacOSIconCandidate],
        queries: [String],
        preferDark: Bool = false
    ) -> [MacOSIconCandidate] {
        let normalizedQueries = queries
            .map(SearchTerm.init)
            .filter { !$0.text.isEmpty }

        guard !normalizedQueries.isEmpty else {
            return deduplicate(icons).sorted { $0.downloads > $1.downloads }
        }

        var ranked: [(icon: MacOSIconCandidate, score: MatchScore)] = []
        var unmatched: [MacOSIconCandidate] = []

        for icon in icons {
            let term = SearchTerm(icon.appName)
            let best = normalizedQueries.enumerated().compactMap { index, query -> MatchScore? in
                guard let relevance = term.relevance(to: query) else { return nil }
                return MatchScore(
                    relevance: relevance.rawValue,
                    queryIndex: index,
                    darkBonus: preferDark ? (icon.isDarkMode ? 0 : 1) : 0
                )
            }.min()

            if let best {
                ranked.append((icon, best))
            } else {
                unmatched.append(icon)
            }
        }

        ranked.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            if lhs.icon.downloads != rhs.icon.downloads { return lhs.icon.downloads > rhs.icon.downloads }
            return lhs.icon.id < rhs.icon.id
        }

        let sortedUnmatched = unmatched.sorted { lhs, rhs in
            if preferDark && lhs.isDarkMode != rhs.isDarkMode { return lhs.isDarkMode }
            if lhs.downloads != rhs.downloads { return lhs.downloads > rhs.downloads }
            return lhs.id < rhs.id
        }

        return deduplicate(ranked.map(\.icon) + sortedUnmatched)
    }

    static func hasStrongMatch(_ icons: [MacOSIconCandidate], query: String) -> Bool {
        let q = SearchTerm(query)
        guard !q.text.isEmpty else { return false }
        return icons.contains { icon in
            switch SearchTerm(icon.appName).relevance(to: q) {
            case .exact, .words: return true
            default: return false
            }
        }
    }

    /// 本地图标包文件名与本机 App 批量自动配对（无需 API Key）。
    static func matchLocalIconFiles(
        _ files: [URL],
        to apps: [LocalAppTarget],
        aliasStore: IconStudioAliasStore = .shared
    ) -> [String: URL] {
        let supportedExts: Set<String> = ["icns", "png", "jpg", "jpeg", "webp", "tiff", "heic"]
        let candidateFiles: [(url: URL, stem: String, extPriority: Int)] = files.compactMap { url in
            let ext = url.pathExtension.lowercased()
            guard supportedExts.contains(ext) else { return nil }
            let stem = normalizeMatchToken(url.deletingPathExtension().lastPathComponent)
            guard !stem.isEmpty else { return nil }
            let extPriority = ext == "icns" ? 0 : (ext == "png" ? 1 : 2)
            return (url, stem, extPriority)
        }

        var matched: [String: URL] = [:]

        for app in apps {
            var keys: [String] = []
            if let custom = aliasStore.customAlias(for: app.id) {
                keys.append(normalizeMatchToken(custom))
            }
            if let builtIn = aliasStore.builtInAlias(for: app) {
                keys.append(normalizeMatchToken(builtIn))
            }
            for name in app.searchNames {
                let normalized = normalizeMatchToken(name)
                if !normalized.isEmpty { keys.append(normalized) }
            }
            if let bundleID = app.bundleIdentifier {
                keys.append(normalizeMatchToken(bundleID))
                if let lastPart = bundleID.split(separator: ".").last {
                    keys.append(normalizeMatchToken(String(lastPart)))
                }
            }

            let orderedKeys = Array(NSOrderedSet(array: keys.filter { !$0.isEmpty })) as? [String] ?? []

            var bestMatch: (url: URL, rank: Int, extPriority: Int)?
            for file in candidateFiles {
                for (keyIdx, key) in orderedKeys.enumerated() {
                    if file.stem == key {
                        let candidate = (file.url, keyIdx * 2, file.extPriority)
                        if bestMatch == nil || (candidate.1, candidate.2) < (bestMatch!.rank, bestMatch!.extPriority) {
                            bestMatch = candidate
                        }
                    } else if key.count >= 4, (file.stem.contains(key) || key.contains(file.stem)), file.stem.count >= 4 {
                        let candidate = (file.url, keyIdx * 2 + 1, file.extPriority)
                        if bestMatch == nil || (candidate.1, candidate.2) < (bestMatch!.rank, bestMatch!.extPriority) {
                            bestMatch = candidate
                        }
                    }
                }
            }
            if let bestMatch {
                matched[app.id] = bestMatch.url
            }
        }

        return matched
    }

    static func normalizeMatchToken(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: ".app", with: "", options: .caseInsensitive)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: foldingLocale)
        return String(cleaned.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func deduplicate(_ icons: [MacOSIconCandidate]) -> [MacOSIconCandidate] {
        var seenID = Set<String>()
        var seenICNS = Set<String>()
        return icons.filter { icon in
            let idNew = seenID.insert(icon.id).inserted
            let icnsNew = seenICNS.insert(icon.icnsURL.absoluteString).inserted
            return idNew && icnsNew
        }
    }

    private enum Relevance: Int {
        case exact = 0
        case words = 1
        case prefix = 2
        case typo = 3
    }

    private struct MatchScore: Comparable {
        let relevance: Int
        let queryIndex: Int
        let darkBonus: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.darkBonus, lhs.relevance, lhs.queryIndex) < (rhs.darkBonus, rhs.relevance, rhs.queryIndex)
        }
    }

    private struct SearchTerm {
        let text: String
        let words: [Substring]

        init(_ name: String) {
            text = IconSearchRanker.normalizedQuery(name)
                .folding(options: .diacriticInsensitive, locale: IconSearchRanker.foldingLocale)
                .lowercased()
            words = text.split { character in
                !character.isLetter && !character.isNumber && character != "+" && character != "#"
            }
        }

        func relevance(to query: SearchTerm) -> Relevance? {
            if text == query.text { return .exact }
            guard let finalWord = query.words.last else { return nil }
            if let remaining = remainingWords(afterMatching: query.words.dropLast()) {
                if remaining.contains(finalWord) { return .words }
                if finalWord.count >= 4, remaining.contains(where: { $0.hasPrefix(finalWord) }) {
                    return .prefix
                }
            }
            guard words.count == query.words.count else { return nil }
            let diffs = zip(query.words, words).filter { $0.0 != $0.1 }
            guard diffs.count == 1, let (expected, actual) = diffs.first,
                  expected.count >= 4, Self.isSingleEdit(expected, actual) else {
                return nil
            }
            return .typo
        }

        private func remainingWords(afterMatching expectedWords: ArraySlice<Substring>) -> [Substring]? {
            var remaining = words
            for word in expectedWords {
                guard let index = remaining.firstIndex(of: word) else { return nil }
                remaining.remove(at: index)
            }
            return remaining
        }

        private static func isSingleEdit(_ expected: Substring, _ actual: Substring) -> Bool {
            let left = Array(expected)
            let right = Array(actual)
            guard abs(left.count - right.count) <= 1 else { return false }
            if left.count == right.count {
                let diffs = left.indices.filter { left[$0] != right[$0] }
                if diffs.count == 1 { return true }
                guard diffs.count == 2, let first = diffs.first, let second = diffs.last, first + 1 == second else {
                    return false
                }
                return left[first] == right[second] && left[second] == right[first]
            }
            let shorter = left.count < right.count ? left : right
            let longer = left.count < right.count ? right : left
            let firstDiff = shorter.indices.first { shorter[$0] != longer[$0] } ?? shorter.count
            return shorter.dropFirst(firstDiff).elementsEqual(longer.dropFirst(firstDiff + 1))
        }
    }
}
