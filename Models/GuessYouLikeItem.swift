import SwiftUI

// MARK: - 猜你喜欢卡片数据模型

struct GuessYouLikeItem: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let imageURL: String
    /// 封面候选 URL 列表（首图 404 时由网格 Cell 自动回退）
    let fallbackImageURLs: [String]
    let destination: String
    let contentType: ContentType
    let sourceName: String
    /// 面向用户的简短推荐理由（例如「与你下载的作品相似」「常下 · Anime」）
    let reason: String?
    /// 预览视频 URL（DongTai / Wallsflow 预填充，避免详情页重复请求）
    let previewVideoURL: String?
    /// 下载选项（DongTai / Wallsflow 预填充）
    let downloadOptions: [MediaDownloadOption]
    /// 原始壁纸完整快照（保留 source / 原图 path / thumbs / tags / colors / uploader）
    let wallpaperPayload: Wallpaper?
    /// 原始动态媒体完整快照（保留 slug / tags / collectionTitle / downloadOptions / author）
    let mediaPayload: MediaItem?

    /// 供网格 Cell 使用的去重封面候选 URL 列表
    var previewCandidateURLs: [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        for raw in [imageURL] + fallbackImageURLs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted, let url = URL(string: trimmed) else {
                continue
            }
            result.append(url)
        }
        return result
    }

    /// 跨批次稳定去重键（统一用于排重与最近展示避重）
    var deduplicationKey: String {
        if let wp = wallpaperPayload {
            let src = (wp.source ?? sourceName).lowercased()
            return "wp|\(src)|\(wp.id.lowercased())"
        }
        if let media = mediaPayload {
            return "media|\(media.id.lowercased())"
        }
        let destinationKey = destination.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !destinationKey.isEmpty {
            return destinationKey
        }
        return "\(sourceName.lowercased())|\(id.lowercased())"
    }

    /// 运行时生成的渐变色（不参与编解码）
    var gradientColors: [Color] {
        let palettes: [[Color]] = [
            [Color(hex: "7C3AED"), Color(hex: "C084FC"), Color(hex: "F472B6")],
            [Color(hex: "0EA5E9"), Color(hex: "38BDF8"), Color(hex: "7DD3FC")],
            [Color(hex: "F97316"), Color(hex: "FB923C"), Color(hex: "FBBF24")],
            [Color(hex: "1E1B4B"), Color(hex: "312E81"), Color(hex: "4338CA")],
            [Color(hex: "059669"), Color(hex: "34D399"), Color(hex: "6EE7B7")],
            [Color(hex: "DC2626"), Color(hex: "F97316"), Color(hex: "F59E0B")],
            [Color(hex: "4C1D95"), Color(hex: "6D28D9"), Color(hex: "8B5CF6")],
            [Color(hex: "0F766E"), Color(hex: "14B8A6"), Color(hex: "2DD4BF")],
            [Color(hex: "831843"), Color(hex: "BE185D"), Color(hex: "EC4899")],
            [Color(hex: "1E3A5F"), Color(hex: "1E4D8C"), Color(hex: "3B82F6")],
            [Color(hex: "365314"), Color(hex: "4D7C0F"), Color(hex: "65A30D")],
            [Color(hex: "7C2D12"), Color(hex: "9A3412"), Color(hex: "C2410C")],
        ]
        return palettes[abs(id.hashValue) % palettes.count]
    }

    init(
        id: String,
        title: String,
        subtitle: String,
        imageURL: String,
        fallbackImageURLs: [String] = [],
        destination: String,
        contentType: ContentType,
        sourceName: String,
        reason: String? = nil,
        previewVideoURL: String? = nil,
        downloadOptions: [MediaDownloadOption] = [],
        wallpaperPayload: Wallpaper? = nil,
        mediaPayload: MediaItem? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.imageURL = imageURL
        self.fallbackImageURLs = fallbackImageURLs
        self.destination = destination
        self.contentType = contentType
        self.sourceName = sourceName
        self.reason = reason
        self.previewVideoURL = previewVideoURL
        self.downloadOptions = downloadOptions
        self.wallpaperPayload = wallpaperPayload
        self.mediaPayload = mediaPayload
    }

    static func == (lhs: GuessYouLikeItem, rhs: GuessYouLikeItem) -> Bool {
        lhs.id == rhs.id
            && lhs.title == rhs.title
            && lhs.subtitle == rhs.subtitle
            && lhs.imageURL == rhs.imageURL
            && lhs.fallbackImageURLs == rhs.fallbackImageURLs
            && lhs.destination == rhs.destination
            && lhs.contentType == rhs.contentType
            && lhs.sourceName == rhs.sourceName
            && lhs.reason == rhs.reason
    }
}

// MARK: - Mock 数据（仅 SwiftUI Preview 使用）

extension GuessYouLikeItem {
    static func mockItems() -> [GuessYouLikeItem] {
        (1...12).map { i in
            GuessYouLikeItem(
                id: "mock-\(i)",
                title: "推荐 \(i)",
                subtitle: "猜你喜欢",
                imageURL: "",
                destination: "https://example.com/\(i)",
                contentType: .wallpaper,
                sourceName: "WallHaven",
                reason: "常下 · Anime"
            )
        }
    }
}

// MARK: - Codable（用于缓存持久化，兼容旧版缓存格式）

extension GuessYouLikeItem: Codable {
    enum CodingKeys: String, CodingKey {
        case id, title, subtitle, imageURL, fallbackImageURLs, destination, contentType
        case sourceName, reason, previewVideoURL, downloadOptions, wallpaperPayload, mediaPayload
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        subtitle = try container.decode(String.self, forKey: .subtitle)
        imageURL = try container.decode(String.self, forKey: .imageURL)
        fallbackImageURLs = try container.decodeIfPresent([String].self, forKey: .fallbackImageURLs) ?? []
        destination = try container.decode(String.self, forKey: .destination)
        contentType = try container.decode(ContentType.self, forKey: .contentType)
        sourceName = try container.decode(String.self, forKey: .sourceName)
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
        previewVideoURL = try container.decodeIfPresent(String.self, forKey: .previewVideoURL)
        downloadOptions = try container.decodeIfPresent([MediaDownloadOption].self, forKey: .downloadOptions) ?? []
        wallpaperPayload = try container.decodeIfPresent(Wallpaper.self, forKey: .wallpaperPayload)
        mediaPayload = try container.decodeIfPresent(MediaItem.self, forKey: .mediaPayload)
    }
}
