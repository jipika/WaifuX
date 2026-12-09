import Foundation

// MARK: - Pixiv 数据模型
// 基于实际 HTTP 请求验证的 JSON 结构

/// Pixiv 内容类型（细粒度分级）
struct PixivContentType: Decodable, Hashable {
    let sexual: Int
    let lo: Bool
    let grotesque: Bool
    let violent: Bool
    let homosexual: Bool
    let drug: Bool
    let thoughts: Bool
    let antisocial: Bool
    let religion: Bool
    let original: Bool
    let furry: Bool
    let bl: Bool
    let yuri: Bool

    /// 内容分级系统（3 级）
    /// Pixiv 分级：sexual 0=无, 1=轻度(擦边/Sketchy), 2=露骨(R18/NSFW)
    /// lo=R18标记, grotesque=R18G, violent=暴力
    
    /// 是否为 NSFW 内容（露骨色情）
    var isNSFW: Bool {
        sexual >= 2 || lo || grotesque || violent
    }
    
    /// 是否为 Sketchy 内容（轻度擦边/suggestive）
    var isSketchy: Bool {
        sexual == 1 && !isNSFW
    }
    
    /// 是否为 SFW 内容（完全安全）
    var isSFW: Bool {
        sexual == 0 && !isNSFW
    }
    
    /// 映射为 Wallhaven 风格的 purity 字符串
    var purityString: String {
        if isNSFW { return "nsfw" }
        if isSketchy { return "sketchy" }
        return "sfw"
    }
    
    /// 默认安全内容类型
    static let defaultSFW = PixivContentType(
        sexual: 0, lo: false, grotesque: false, violent: false,
        homosexual: false, drug: false, thoughts: false,
        antisocial: false, religion: false, original: false,
        furry: false, bl: false, yuri: false
    )
}

/// 排行榜响应（ranking.php?format=json）
struct PixivRankingResponse: Decodable {
    let contents: [PixivRankingItem]
    let mode: String
    let content: String
    let page: Int
    let prev: PixivIntOrBool?
    let next: PixivIntOrBool?
    let date: String
    let prevDate: PixivDateOrBool?
    let nextDate: PixivDateOrBool?
    let rankTotal: Int

    enum CodingKeys: String, CodingKey {
        case contents, mode, content, page, prev, next, date
        case prevDate = "prev_date"
        case nextDate = "next_date"
        case rankTotal = "rank_total"
    }
}

/// 整数或布尔值（prev/next 字段可以是 Int 或 false）
enum PixivIntOrBool: Decodable {
    case int(Int)
    case boolFalse

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
        } else {
            self = .boolFalse
        }
    }
}

/// 日期或布尔值（next_date/prev_date 可能是日期字符串或 false）
enum PixivDateOrBool: Decodable {
    case date(String)
    case boolFalse

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let dateString = try? container.decode(String.self) {
            self = .date(dateString)
        } else {
            self = .boolFalse
        }
    }
}

/// 排行榜项
struct PixivRankingItem: Decodable {
    let illustId: Int
    let title: String
    let date: String
    let tags: [String]
    let url: String
    let illustType: Int
    let illustBookStyle: Int
    let illustPageCount: Int
    let userName: String
    let profileImg: String
    let illustContentType: PixivContentType
    let illustSeries: Bool
    let width: Int
    let height: Int
    let userId: Int
    let rank: Int
    let yesRank: Int
    let ratingCount: Int
    let viewCount: Int
    let illustUploadTimestamp: Int
    let attr: String
    let isMasked: Bool

    enum CodingKeys: String, CodingKey {
        case illustId = "illust_id"
        case title, date, tags, url
        case illustType = "illust_type"
        case illustBookStyle = "illust_book_style"
        case illustPageCount = "illust_page_count"
        case userName = "user_name"
        case profileImg = "profile_img"
        case illustContentType = "illust_content_type"
        case illustSeries = "illust_series"
        case width, height
        case userId = "user_id"
        case rank
        case yesRank = "yes_rank"
        case ratingCount = "rating_count"
        case viewCount = "view_count"
        case illustUploadTimestamp = "illust_upload_timestamp"
        case attr
        case isMasked = "is_masked"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        illustId = try container.decode(Int.self, forKey: .illustId)
        title = try container.decode(String.self, forKey: .title)
        date = try container.decode(String.self, forKey: .date)
        tags = try container.decode([String].self, forKey: .tags)
        url = try container.decode(String.self, forKey: .url)
        // Pixiv API 返回字符串形式的整数（"0" / "1"）
        illustType = try Self.decodeIntOrString(container, forKey: .illustType)
        illustBookStyle = try Self.decodeIntOrString(container, forKey: .illustBookStyle)
        illustPageCount = try Self.decodeIntOrString(container, forKey: .illustPageCount)
        userName = try container.decode(String.self, forKey: .userName)
        profileImg = try container.decode(String.self, forKey: .profileImg)
        // illust_content_type 可能是数组或字典（API 行为不稳定，两者都兼容）
        if let contentTypes = try? container.decodeIfPresent([PixivContentType].self, forKey: .illustContentType) {
            illustContentType = contentTypes.first ?? PixivContentType.defaultSFW
        } else if let contentType = try? container.decodeIfPresent(PixivContentType.self, forKey: .illustContentType) {
            illustContentType = contentType
        } else {
            illustContentType = PixivContentType.defaultSFW
        }
        illustSeries = try Self.decodeBoolPolymorphic(container, forKey: .illustSeries)
        width = try Self.decodeIntOrString(container, forKey: .width)
        height = try Self.decodeIntOrString(container, forKey: .height)
        userId = try Self.decodeIntOrString(container, forKey: .userId)
        rank = try Self.decodeIntOrString(container, forKey: .rank)
        yesRank = try Self.decodeIntOrString(container, forKey: .yesRank)
        ratingCount = try Self.decodeIntOrString(container, forKey: .ratingCount)
        viewCount = try Self.decodeIntOrString(container, forKey: .viewCount)
        illustUploadTimestamp = try Self.decodeIntOrString(container, forKey: .illustUploadTimestamp)
        attr = try container.decode(String.self, forKey: .attr)
        isMasked = try Self.decodeBoolPolymorphic(container, forKey: .isMasked)
    }

    /// Pixiv API 字段多态解码：Bool / 整数(0|1) / 字符串("0"|"1") / 非空容器（字典或数组，视为 true）
    /// 用于 illust_series / is_masked 等在登录态下会升级为字典的字段
    /// 注：Pixiv 在登录态下会把 illust_series 升级为系列元数据字典（{ series_id, title, ... }），
    /// 导致原本 `Bool` 解码直接失败、整页排行榜白屏（见 Xcode console 日志 `DecodingError.typeMismatch`）。
    private static func decodeBoolPolymorphic(_ container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) throws -> Bool {
        // 优先 Bool
        if let b = try? container.decode(Bool.self, forKey: key) { return b }
        // 次选 Int（0/1）
        if let i = try? container.decode(Int.self, forKey: key) { return i != 0 }
        // 字符串形式 "0" / "1" / "true" / "false"
        if let s = try? container.decode(String.self, forKey: key) {
            switch s.lowercased() {
            case "1", "true", "yes": return true
            case "0", "false", "no", "": return false
            default: return true  // 非空未知字符串视为 true
            }
        }
        // 兜底：Pixiv 在登录态下把 illust_series 升级为系列元数据字典，
        // 此时该字段存在且非 null 即表示"属于某系列"，视为 true
        if container.contains(key),
           (try? container.decodeNil(forKey: key)) != true {
            return true
        }
        return false
    }

    private static func decodeIntOrString(_ container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) throws -> Int {
        if let intValue = try? container.decode(Int.self, forKey: key) {
            return intValue
        }
        let stringValue = try container.decode(String.self, forKey: key)
        guard let intValue = Int(stringValue) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Expected int or string-int, got '\(stringValue)'")
        }
        return intValue
    }
}

/// 作品详情响应（/ajax/illust/{id}）
struct PixivIllustDetailResponse: Decodable {
    let error: Bool
    let message: String
    let body: PixivIllustDetailBody
}

struct PixivIllustDetailBody: Decodable {
    let illustId: String
    let illustTitle: String
    let illustComment: String
    let description: String
    let illustType: Int
    let createDate: String
    let uploadDate: String
    let restrict: Int
    let xRestrict: Int
    let sl: Int
    let urls: PixivIllustURLs
    let tags: PixivTagContainer
    let userId: String
    let userName: String
    let userAccount: String
    let width: Int
    let height: Int
    let pageCount: Int
    let bookmarkCount: Int
    let likeCount: Int
    let viewCount: Int
    let commentCount: Int
    let aiType: Int
    let seriesNavData: PixivSeriesNavData?
}

struct PixivIllustURLs: Decodable {
    let mini: String?
    let thumb: String?
    let small: String?
    let regular: String?
    let original: String?
}

struct PixivTagContainer: Decodable {
    let authorId: String
    let isLocked: Bool
    let tags: [PixivTagItem]

    enum CodingKeys: String, CodingKey {
        case authorId = "authorId"
        case isLocked = "isLocked"
        case tags = "tags"
    }
}

struct PixivTagItem: Decodable {
    let tag: String
    let locked: Bool
    let deletable: Bool
    let userId: String?
    let userName: String?
}

struct PixivSeriesNavData: Decodable {
    let seriesId: String?
    let title: String?
    let order: Int?
}

/// /ajax/illust/{id}/pages 单页条目
/// - 真实返回：`{"urls":{"thumb_mini":..,"small":..,"regular":..,"original":..},"width":..,"height":..}`
struct PixivMangaPageEntry: Decodable {
    let urls: PixivMangaPageURLs
    let width: Int
    let height: Int
}

struct PixivMangaPageURLs: Decodable {
    let thumbMini: String?
    let small: String?
    let regular: String?
    let original: String?

    enum CodingKeys: String, CodingKey {
        case thumbMini = "thumb_mini"
        case small, regular, original
    }
}

/// /ajax/illust/{id}/pages 响应
struct PixivMangaPagesResponse: Decodable {
    let error: Bool
    let body: [PixivMangaPageEntry]
}

/// 系列作品条目（/ajax/series/{id} 列表项）
struct PixivSeriesIllustEntry: Decodable {
    let id: String
    let title: String
    let order: Int
    let coverUrl: String?
    let createDate: String?
    let pageCount: Int?

    /// 兼容 Pixiv 命名（驼峰 cover_url / coverUrl 都可能出现）
    enum CodingKeys: String, CodingKey {
        case id, title, order
        case coverUrl = "coverUrl"
        case createDate = "createDate"
        case pageCount = "pageCount"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        order = try c.decode(Int.self, forKey: .order)
        coverUrl = try c.decodeIfPresent(String.self, forKey: .coverUrl)
        createDate = try c.decodeIfPresent(String.self, forKey: .createDate)
        // pageCount 可能缺失，兜底 0
        pageCount = (try? c.decodeIfPresent(Int.self, forKey: .pageCount)) ?? 0
    }
}

/// /ajax/series/{id} 响应
struct PixivSeriesResponse: Decodable {
    let error: Bool
    let body: PixivSeriesBody
}

struct PixivSeriesBody: Decodable {
    /// 系列元信息
    let series: PixivSeriesMeta?
    /// 章节列表（按 order 排序）
    let page: PixivSeriesPage
}

struct PixivSeriesMeta: Decodable {
    let id: String
    let title: String
    let caption: String?
    let coverImage: String?
    let userId: String
}

struct PixivSeriesPage: Decodable {
    let series: PixivSeriesIllustWrapper?
}

struct PixivSeriesIllustWrapper: Decodable {
    let data: [PixivSeriesIllustEntry]
}


/// 搜索响应（/ajax/search/artworks/{word}）
struct PixivSearchResponse: Decodable {
    let error: Bool
    let body: PixivSearchBody
}

struct PixivSearchBody: Decodable {
    /// 搜索结果数据块
    /// 注意：`/ajax/search/artworks/{word}` 返回键名为 `illustManga`，
    /// 而 `/ajax/search/manga/{word}` 返回键名为 `manga`；Pixiv Web 搜索 API 在不同 path
    /// 下键名不同，这里做兼容解码（优先 illustManga → 回退 manga）。
    let illustManga: PixivSearchResultBlock
    let relatedTags: [String]?

    private enum BodyKey: String, CodingKey {
        case illustManga, manga, relatedTags
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: BodyKey.self)
        // 优先 illustManga（artworks path），回退 manga（manga path）
        if let block = try c.decodeIfPresent(PixivSearchResultBlock.self, forKey: .illustManga) {
            illustManga = block
        } else if let block = try c.decodeIfPresent(PixivSearchResultBlock.self, forKey: .manga) {
            illustManga = block
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: c.codingPath,
                                      debugDescription: "Missing illustManga / manga block in Pixiv search body"))
        }
        relatedTags = try c.decodeIfPresent([String].self, forKey: .relatedTags)
    }
}

struct PixivSearchResultBlock: Decodable {
    let data: [PixivSearchItem]
    let total: Int
    let lastPage: Int
    let bookmarkRanges: [PixivBookmarkRange]?
}

struct PixivSearchItem: Decodable {
    let id: String
    let title: String
    let illustType: Int
    let xRestrict: Int
    let restrict: Int
    let sl: Int
    let url: String
    let tags: [String]
    let userId: String
    let userName: String
    let width: Int
    let height: Int
    let pageCount: Int
    let isBookmarkable: Bool
    let aiType: Int
    let profileImageUrl: String
    let isOriginal: Bool
    let createDate: String
    let isMasked: Bool
    let alt: String

    enum CodingKeys: String, CodingKey {
        case id, title
        case illustType = "illustType"
        case xRestrict = "xRestrict"
        case restrict = "restrict"
        case sl = "sl"
        case url = "url"
        case tags = "tags"
        case userId = "userId"
        case userName = "userName"
        case width, height
        case pageCount = "pageCount"
        case isBookmarkable = "isBookmarkable"
        case aiType = "aiType"
        case profileImageUrl = "profileImageUrl"
        case isOriginal = "isOriginal"
        case createDate = "createDate"
        case isMasked = "isMasked"
        case alt = "alt"
    }
    
    // 提供灵活的初始化器，处理 API 可能缺失的字段
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        id = Self.decodeLossyString(container, forKey: .id) ?? ""
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        illustType = try container.decodeIfPresent(Int.self, forKey: .illustType) ?? 0
        xRestrict = try container.decodeIfPresent(Int.self, forKey: .xRestrict) ?? 0
        restrict = try container.decodeIfPresent(Int.self, forKey: .restrict) ?? 0
        sl = try container.decodeIfPresent(Int.self, forKey: .sl) ?? 0
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        userId = Self.decodeLossyString(container, forKey: .userId) ?? ""
        userName = try container.decodeIfPresent(String.self, forKey: .userName) ?? ""
        width = try container.decodeIfPresent(Int.self, forKey: .width) ?? 0
        height = try container.decodeIfPresent(Int.self, forKey: .height) ?? 0
        pageCount = try container.decodeIfPresent(Int.self, forKey: .pageCount) ?? 1
        isBookmarkable = try container.decodeIfPresent(Bool.self, forKey: .isBookmarkable) ?? true
        aiType = try container.decodeIfPresent(Int.self, forKey: .aiType) ?? 0
        profileImageUrl = try container.decodeIfPresent(String.self, forKey: .profileImageUrl) ?? ""
        isOriginal = try container.decodeIfPresent(Bool.self, forKey: .isOriginal) ?? false
        createDate = try container.decodeIfPresent(String.self, forKey: .createDate) ?? ""
        isMasked = try container.decodeIfPresent(Bool.self, forKey: .isMasked) ?? false
        alt = try container.decodeIfPresent(String.self, forKey: .alt) ?? ""
    }

    private static func decodeLossyString(
        _ container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> String? {
        if let stringValue = try? container.decodeIfPresent(String.self, forKey: key) {
            return stringValue
        }
        if let intValue = try? container.decodeIfPresent(Int64.self, forKey: key) {
            return String(intValue)
        }
        return nil
    }
}

struct PixivBookmarkRange: Decodable {
    let min: Int?
    let max: Int?
}

/// 关联作品响应（/ajax/illust/{id}/recommend/init）
struct PixivRelatedResponse: Decodable {
    let error: Bool
    let body: PixivRelatedBody
}

struct PixivRelatedBody: Decodable {
    let illusts: [PixivSearchItem]
}

/// 用户作品响应（/ajax/user/{id}/profile/all）
struct PixivUserProfileResponse: Decodable {
    let error: Bool
    let body: PixivUserProfileBody
}

struct PixivUserProfileBody: Decodable {
    let illusts: [String: PixivUserIllustMeta?]?
    let manga: [String: PixivUserIllustMeta?]?

    private enum CodingKeys: String, CodingKey {
        case illusts
        case manga
    }

    private struct DynamicCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?
        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = Int(stringValue)
        }
        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }

    /// Pixiv 后端为 PHP：作者没有漫画（或没有插画）时会返回空数组 `[]` 而非空对象 `{}`。
    /// 直接按 `[String: PixivUserIllustMeta?]` 解码会在 `[]` 处抛 `typeMismatch` 导致整页失败。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        illusts = Self.decodeIDMap(from: container, forKey: .illusts)
        manga = Self.decodeIDMap(from: container, forKey: .manga)
    }

    private static func decodeIDMap(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> [String: PixivUserIllustMeta?]? {
        guard container.contains(key),
              (try? container.decodeNil(forKey: key)) != true else {
            return nil
        }
        if let keyed = try? container.nestedContainer(keyedBy: DynamicCodingKey.self, forKey: key) {
            var result: [String: PixivUserIllustMeta?] = [:]
            result.reserveCapacity(keyed.allKeys.count)
            for itemKey in keyed.allKeys {
                let meta = try? keyed.decodeIfPresent(PixivUserIllustMeta.self, forKey: itemKey)
                result[itemKey.stringValue] = meta
            }
            return result
        }
        // PHP 空关联数组 `[]` 视为空字典
        if var unkeyed = try? container.nestedUnkeyedContainer(forKey: key) {
            while !unkeyed.isAtEnd {
                _ = try? unkeyed.decode(EmptyDecodable.self)
            }
            return [:]
        }
        return nil
    }

    private struct EmptyDecodable: Decodable {}
}

struct PixivUserIllustMeta: Decodable {
    let id: String
}

/// 用户作品详情响应（/ajax/user/{id}/profile/illusts）
struct PixivUserIllustsResponse: Decodable {
    let error: Bool
    let body: PixivUserIllustsBody
}

struct PixivUserIllustsBody: Decodable {
    let works: [String: PixivSearchItem]

    private enum CodingKeys: String, CodingKey {
        case works
    }

    private struct DynamicCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?
        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = Int(stringValue)
        }
        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }

    /// 容错逐条解码：兼容 PHP 空数组 `[]`，且单条 `null` / 被屏蔽（`isMasked`）作品不会拖垮同批次其余作品。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.works),
              (try? container.decodeNil(forKey: .works)) != true else {
            works = [:]
            return
        }
        if let keyed = try? container.nestedContainer(keyedBy: DynamicCodingKey.self, forKey: .works) {
            var decoded: [String: PixivSearchItem] = [:]
            decoded.reserveCapacity(keyed.allKeys.count)
            for itemKey in keyed.allKeys {
                if let item = try? keyed.decodeIfPresent(PixivSearchItem.self, forKey: itemKey),
                   !item.id.isEmpty {
                    decoded[itemKey.stringValue] = item
                }
            }
            works = decoded
            return
        }
        works = [:]
    }
}

// MARK: - Pixiv Ugoira（动图）元数据响应 (/ajax/illust/{id}/ugoira_meta)

struct PixivUgoiraMetaResponse: Decodable, Sendable {
    let error: Bool
    let message: String
    let body: PixivUgoiraMetaBody
}

struct PixivUgoiraMetaBody: Decodable, Sendable {
    /// 600px 预览帧压缩包 URL（适合详情页快速起播）
    let src: String
    /// 原画质帧压缩包 URL（最高 1920x1080，适合下载合成 MP4）
    let originalSrc: String
    let mimeType: String
    let frames: [PixivUgoiraFrame]

    enum CodingKeys: String, CodingKey {
        case src
        case originalSrc
        case mimeType = "mime_type"
        case frames
    }
}

struct PixivUgoiraFrame: Decodable, Hashable, Sendable {
    let file: String
    /// 帧停留时长（毫秒）
    let delay: Int

    var clampedDelayMs: Int {
        max(16, min(delay, 10_000))
    }

    var delaySeconds: Double {
        Double(clampedDelayMs) / 1000.0
    }
}

// MARK: - Pixiv App API / HibiAPI 响应模型（免登录 R-18 榜单/搜索/详情/分镜/动图兜底）

struct PixivAppIllustListResponse: Decodable, Sendable {
    let illusts: [PixivAppIllust]
    let nextUrl: String?

    enum CodingKeys: String, CodingKey {
        case illusts
        case nextUrl = "next_url"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        illusts = (try? c.decode([PixivAppIllust].self, forKey: .illusts)) ?? []
        nextUrl = try? c.decodeIfPresent(String.self, forKey: .nextUrl)
    }
}

struct PixivAppIllustResponse: Decodable, Sendable {
    let illust: PixivAppIllust
}

struct PixivAppImageURLs: Decodable, Hashable, Sendable {
    let squareMedium: String?
    let medium: String?
    let large: String?
    let original: String?

    enum CodingKeys: String, CodingKey {
        case squareMedium = "square_medium"
        case medium
        case large
        case original
    }
}

struct PixivAppUserProfileImageURLs: Decodable, Hashable, Sendable {
    let medium: String?
}

struct PixivAppUser: Decodable, Hashable, Sendable {
    let id: Int
    let name: String
    let account: String?
    let profileImageUrls: PixivAppUserProfileImageURLs?

    enum CodingKeys: String, CodingKey {
        case id, name, account
        case profileImageUrls = "profile_image_urls"
    }
}

struct PixivAppTag: Decodable, Hashable, Sendable {
    let name: String
    let translatedName: String?

    enum CodingKeys: String, CodingKey {
        case name
        case translatedName = "translated_name"
    }
}

struct PixivAppMetaSinglePage: Decodable, Hashable, Sendable {
    let originalImageUrl: String?

    enum CodingKeys: String, CodingKey {
        case originalImageUrl = "original_image_url"
    }
}

struct PixivAppMetaPage: Decodable, Hashable, Sendable {
    let imageUrls: PixivAppImageURLs

    enum CodingKeys: String, CodingKey {
        case imageUrls = "image_urls"
    }
}

struct PixivAppIllust: Decodable, Hashable, Sendable {
    let id: Int
    let title: String
    let type: String
    let imageUrls: PixivAppImageURLs
    let caption: String
    let restrict: Int
    let user: PixivAppUser
    let tags: [PixivAppTag]
    let createDate: String
    let pageCount: Int
    let width: Int
    let height: Int
    let sanityLevel: Int
    let xRestrict: Int
    let metaSinglePage: PixivAppMetaSinglePage?
    let metaPages: [PixivAppMetaPage]
    let totalView: Int
    let totalBookmarks: Int
    let totalComments: Int
    let illustAiType: Int

    enum CodingKeys: String, CodingKey {
        case id, title, type, caption, restrict, user, tags, width, height
        case imageUrls = "image_urls"
        case createDate = "create_date"
        case pageCount = "page_count"
        case sanityLevel = "sanity_level"
        case xRestrict = "x_restrict"
        case metaSinglePage = "meta_single_page"
        case metaPages = "meta_pages"
        case totalView = "total_view"
        case totalBookmarks = "total_bookmarks"
        case totalComments = "total_comments"
        case illustAiType = "illust_ai_type"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        type = (try? c.decode(String.self, forKey: .type)) ?? "illust"
        imageUrls = (try? c.decode(PixivAppImageURLs.self, forKey: .imageUrls))
            ?? PixivAppImageURLs(squareMedium: nil, medium: nil, large: nil, original: nil)
        caption = (try? c.decode(String.self, forKey: .caption)) ?? ""
        restrict = (try? c.decode(Int.self, forKey: .restrict)) ?? 0
        user = (try? c.decode(PixivAppUser.self, forKey: .user))
            ?? PixivAppUser(id: 0, name: "", account: nil, profileImageUrls: nil)
        tags = (try? c.decode([PixivAppTag].self, forKey: .tags)) ?? []
        createDate = (try? c.decode(String.self, forKey: .createDate)) ?? ""
        pageCount = (try? c.decode(Int.self, forKey: .pageCount)) ?? 1
        width = (try? c.decode(Int.self, forKey: .width)) ?? 0
        height = (try? c.decode(Int.self, forKey: .height)) ?? 0
        sanityLevel = (try? c.decode(Int.self, forKey: .sanityLevel)) ?? 2
        xRestrict = (try? c.decode(Int.self, forKey: .xRestrict)) ?? 0
        metaSinglePage = try? c.decodeIfPresent(PixivAppMetaSinglePage.self, forKey: .metaSinglePage)
        metaPages = (try? c.decode([PixivAppMetaPage].self, forKey: .metaPages)) ?? []
        totalView = (try? c.decode(Int.self, forKey: .totalView)) ?? 0
        totalBookmarks = (try? c.decode(Int.self, forKey: .totalBookmarks)) ?? 0
        totalComments = (try? c.decode(Int.self, forKey: .totalComments)) ?? 0
        illustAiType = (try? c.decode(Int.self, forKey: .illustAiType)) ?? 0
    }

    var illustTypeInt: Int {
        switch type.lowercased() {
        case "manga": return 1
        case "ugoira": return 2
        default: return 0
        }
    }

    var firstOriginalURL: String? {
        if let single = Self.nonEmptyURL(metaSinglePage?.originalImageUrl) {
            return single
        }
        if let firstPage = Self.nonEmptyURL(metaPages.first?.imageUrls.original) {
            return firstPage
        }
        return nil
    }

    func toWallpaper() -> Wallpaper {
        let resolution = "\(width)x\(height)"
        let ratio = Self.calculateAspectRatio(width: width, height: height)
        let purity = xRestrict > 0 ? "nsfw" : (sanityLevel >= 4 ? "sketchy" : "sfw")
        let illustType = illustTypeInt

        let thumbLarge = Self.nonEmptyURL(imageUrls.large)
            ?? Self.nonEmptyURL(imageUrls.medium)
            ?? Self.nonEmptyURL(imageUrls.squareMedium)
            ?? firstOriginalURL
            ?? ""
        let thumbSmall = Self.nonEmptyURL(imageUrls.medium)
            ?? Self.nonEmptyURL(imageUrls.squareMedium)
            ?? thumbLarge
        let originalURL = firstOriginalURL ?? thumbLarge
        let inferredFileType = Self.inferMIMEType(from: originalURL)

        return Wallpaper(
            id: "pixiv_\(id)",
            title: title,
            url: "https://www.pixiv.net/artworks/\(id)",
            shortUrl: nil,
            views: totalView,
            favorites: totalBookmarks,
            downloads: nil,
            source: "pixiv",
            purity: purity,
            category: illustType == 1 ? "manga" : (illustType == 2 ? "anime" : "general"),
            dimensionX: width,
            dimensionY: height,
            resolution: resolution,
            ratio: ratio,
            fileSize: nil,
            fileType: inferredFileType,
            createdAt: createDate.isEmpty ? nil : createDate,
            colors: [],
            path: originalURL,
            thumbs: Wallpaper.Thumbs(
                large: thumbLarge,
                original: originalURL,
                small: thumbSmall
            ),
            tags: tags.map { Wallpaper.Tag(id: 0, name: $0.name, alias: $0.translatedName) },
            uploader: pixivUploader(userName: user.name, profileImageURL: user.profileImageUrls?.medium ?? ""),
            pixivAuthorID: user.id > 0 ? String(user.id) : nil,
            pixivIllustType: illustType
        )
    }

    func toMangaPages() -> [PixivMangaPageEntry] {
        if !metaPages.isEmpty {
            return metaPages.map { page in
                PixivMangaPageEntry(
                    urls: PixivMangaPageURLs(
                        thumbMini: page.imageUrls.squareMedium,
                        small: page.imageUrls.medium,
                        regular: page.imageUrls.large,
                        original: page.imageUrls.original
                    ),
                    width: width,
                    height: height
                )
            }
        }
        if let original = firstOriginalURL ?? Self.nonEmptyURL(imageUrls.large) {
            return [
                PixivMangaPageEntry(
                    urls: PixivMangaPageURLs(
                        thumbMini: imageUrls.squareMedium,
                        small: imageUrls.medium,
                        regular: imageUrls.large ?? original,
                        original: original
                    ),
                    width: width,
                    height: height
                )
            ]
        }
        return []
    }

    func toIllustDetailBody() -> PixivIllustDetailBody {
        let original = firstOriginalURL
        let regular = Self.nonEmptyURL(imageUrls.large) ?? original
        return PixivIllustDetailBody(
            illustId: String(id),
            illustTitle: title,
            illustComment: caption,
            description: caption,
            illustType: illustTypeInt,
            createDate: createDate,
            uploadDate: createDate,
            restrict: restrict,
            xRestrict: xRestrict,
            sl: sanityLevel,
            urls: PixivIllustURLs(
                mini: imageUrls.squareMedium,
                thumb: imageUrls.squareMedium ?? imageUrls.medium,
                small: imageUrls.medium,
                regular: regular,
                original: original
            ),
            tags: PixivTagContainer(
                authorId: String(user.id),
                isLocked: false,
                tags: tags.map {
                    PixivTagItem(
                        tag: $0.name,
                        locked: false,
                        deletable: false,
                        userId: nil,
                        userName: nil
                    )
                }
            ),
            userId: String(user.id),
            userName: user.name,
            userAccount: user.account ?? "",
            width: width,
            height: height,
            pageCount: pageCount,
            bookmarkCount: totalBookmarks,
            likeCount: totalBookmarks,
            viewCount: totalView,
            commentCount: totalComments,
            aiType: illustAiType,
            seriesNavData: nil
        )
    }

    private static func nonEmptyURL(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func inferMIMEType(from urlString: String) -> String {
        switch (urlString as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        default: return "image/jpeg"
        }
    }

    private static func calculateAspectRatio(width: Int, height: Int) -> String {
        guard width > 0, height > 0 else { return "16:9" }
        let g = gcd(width, height)
        return "\(width / g):\(height / g)"
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        b == 0 ? a : gcd(b, a % b)
    }
}

struct PixivAppUgoiraMetadataResponse: Decodable, Sendable {
    let ugoiraMetadata: PixivAppUgoiraMetadata

    enum CodingKeys: String, CodingKey {
        case ugoiraMetadata = "ugoira_metadata"
    }
}

struct PixivAppUgoiraMetadata: Decodable, Sendable {
    let zipUrls: [String: String]
    let frames: [PixivUgoiraFrame]

    enum CodingKeys: String, CodingKey {
        case zipUrls = "zip_urls"
        case frames
    }

    func toMetaBody() -> PixivUgoiraMetaBody? {
        guard !frames.isEmpty,
              let medium = zipUrls["medium"], !medium.isEmpty else {
            return nil
        }
        let original = zipUrls["original"]
            ?? medium.replacingOccurrences(of: "_ugoira600x600.zip", with: "_ugoira1920x1080.zip")
        return PixivUgoiraMetaBody(
            src: medium,
            originalSrc: original,
            mimeType: "image/jpeg",
            frames: frames
        )
    }
}

// MARK: - Pixiv → Wallpaper 转换扩展

extension PixivRankingItem {
    /// 转换为标准 Wallpaper 模型
    /// 注意：path/thumbs 使用预览图 URL（i.pximg.net），下载时会通过 illustDetail 解析原图。
    func toWallpaper() -> Wallpaper {
        let resolution = "\(width)x\(height)"
        let ratio = Self.calculateAspectRatio(width: width, height: height)

        return Wallpaper(
            id: "pixiv_\(illustId)",
            title: title,
            url: "https://www.pixiv.net/artworks/\(illustId)",
            shortUrl: nil,
            views: viewCount,
            favorites: ratingCount,
            downloads: nil,
            source: "pixiv",
            purity: illustContentType.purityString,
            // Pixiv illustType: 0=illust（插画）/ 1=manga（漫画）/ 2=ugoira（动图）
            // 映射到 Wallhaven 风格 category 以走各自详情分支：
            //   0 → general, 1 → manga（命中 MangaDetailSheet 分流）, 2 → anime
            category: illustType == 1 ? "manga" : (illustType == 2 ? "anime" : "general"),
            dimensionX: width,
            dimensionY: height,
            resolution: resolution,
            ratio: ratio,
            fileSize: nil,
            fileType: "image/jpeg",
            createdAt: nil,
            colors: [],
            path: url,
            thumbs: Wallpaper.Thumbs(
                large: url,
                original: url,
                small: url
            ),
            tags: tags.map { Wallpaper.Tag(id: 0, name: $0, alias: nil) },
            uploader: pixivUploader(userName: userName, profileImageURL: profileImg),
            pixivAuthorID: String(userId),
            pixivIllustType: illustType
        )
    }

    private static func calculateAspectRatio(width: Int, height: Int) -> String {
        guard width > 0, height > 0 else { return "16:9" }
        let gcd = Self.gcd(width, height)
        return "\(width / gcd):\(height / gcd)"
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        return b == 0 ? a : gcd(b, a % b)
    }
}

extension PixivSearchItem {
    /// 转换为标准 Wallpaper 模型
    func toWallpaper() -> Wallpaper {
        let resolution = "\(width)x\(height)"
        let ratio = Self.calculateAspectRatio(width: width, height: height)
        
        // xRestrict: 0=SFW, 1=R18(NSFW)
        // 注意：搜索 API 不返回详细的 sexual 分级，只能区分 SFW/NSFW
        let purity = xRestrict > 0 ? "nsfw" : "sfw"

        return Wallpaper(
            id: "pixiv_\(id)",
            title: title,
            url: "https://www.pixiv.net/artworks/\(id)",
            shortUrl: nil,
            views: 0,
            favorites: 0,
            downloads: nil,
            source: "pixiv",
            purity: purity,
            // Pixiv illustType: 0=illust（插画）/ 1=manga（漫画）/ 2=ugoira（动图）
            // 映射到 Wallhaven 风格 category 以走各自详情分支：
            //   0 → general, 1 → manga（命中 MangaDetailSheet 分流）, 2 → anime
            category: illustType == 1 ? "manga" : (illustType == 2 ? "anime" : "general"),
            dimensionX: width,
            dimensionY: height,
            resolution: resolution,
            ratio: ratio,
            fileSize: nil,
            fileType: "image/jpeg",
            createdAt: createDate,
            colors: [],
            path: url,
            thumbs: Wallpaper.Thumbs(
                large: url,
                original: url,
                small: url
            ),
            tags: tags.map { Wallpaper.Tag(id: 0, name: $0, alias: nil) },
            uploader: pixivUploader(userName: userName, profileImageURL: profileImageUrl),
            pixivAuthorID: userId,
            pixivIllustType: illustType
        )
    }

    private static func calculateAspectRatio(width: Int, height: Int) -> String {
        guard width > 0, height > 0 else { return "16:9" }
        let gcd = Self.gcd(width, height)
        return "\(width / gcd):\(height / gcd)"
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        return b == 0 ? a : gcd(b, a % b)
    }
}

extension PixivIllustDetailBody {
    /// 转换为标准 Wallpaper 模型。
    /// - Parameter resolvedPages: 可选，`/ajax/illust/{id}/pages` 返回的分镜页列表。
    ///   匿名访问 `sl >= 4` / 受限作品时，`/ajax/illust/{id}` 的 `urls` 五个字段会全部为 `null`，
    ///   但 `/pages` 仍可拿到真实的 `original` / `regular` 原图 URL。
    func toWallpaper(resolvedPages: [PixivMangaPageEntry]? = nil) -> Wallpaper {
        let resolution = "\(width)x\(height)"
        let ratio = Self.calculateAspectRatio(width: width, height: height)
        
        // xRestrict: 0=SFW, 1=R18(NSFW)
        // 注意：详情 API 不返回详细的 sexual 分级，只能区分 SFW/NSFW
        let purity = xRestrict > 0 ? "nsfw" : "sfw"

        let firstPageURLs = resolvedPages?.first?.urls
        let originalURL = Self.nonEmptyURL(urls.original) ?? Self.nonEmptyURL(firstPageURLs?.original)
        let regularURL = Self.nonEmptyURL(urls.regular) ?? Self.nonEmptyURL(firstPageURLs?.regular) ?? originalURL
        let thumbURL = Self.nonEmptyURL(urls.thumb)
            ?? Self.nonEmptyURL(urls.small)
            ?? Self.nonEmptyURL(firstPageURLs?.small)
            ?? Self.nonEmptyURL(firstPageURLs?.thumbMini)
            ?? regularURL
        let bestPath = originalURL ?? regularURL ?? thumbURL ?? ""
        let inferredFileType = Self.inferMIMEType(from: originalURL ?? bestPath)

        return Wallpaper(
            id: "pixiv_\(illustId)",
            title: illustTitle,
            url: "https://www.pixiv.net/artworks/\(illustId)",
            shortUrl: nil,
            views: viewCount,
            favorites: bookmarkCount,
            downloads: nil,
            source: "pixiv",
            purity: purity,
            // Pixiv illustType: 0=illust（插画）/ 1=manga（漫画）/ 2=ugoira（动图）
            // 映射到 Wallhaven 风格 category 以走各自详情分支：
            //   0 → general, 1 → manga（命中 MangaDetailSheet 分流）, 2 → anime
            category: illustType == 1 ? "manga" : (illustType == 2 ? "anime" : "general"),
            dimensionX: width,
            dimensionY: height,
            resolution: resolution,
            ratio: ratio,
            fileSize: nil,
            fileType: inferredFileType,
            createdAt: createDate,
            colors: [],
            path: bestPath,
            thumbs: Wallpaper.Thumbs(
                large: regularURL ?? bestPath,
                original: originalURL ?? bestPath,
                small: thumbURL ?? bestPath
            ),
            tags: tags.tags.map { Wallpaper.Tag(id: 0, name: $0.tag, alias: nil) },
            uploader: pixivUploader(userName: userName, profileImageURL: ""),
            pixivAuthorID: userId,
            pixivIllustType: illustType
        )
    }

    private static func nonEmptyURL(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func inferMIMEType(from urlString: String) -> String {
        switch (urlString as NSString).pathExtension.lowercased() {
        case "png":
            return "image/png"
        case "webp":
            return "image/webp"
        case "gif":
            return "image/gif"
        default:
            return "image/jpeg"
        }
    }

    private static func calculateAspectRatio(width: Int, height: Int) -> String {
        guard width > 0, height > 0 else { return "16:9" }
        let gcd = Self.gcd(width, height)
        return "\(width / gcd):\(height / gcd)"
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        return b == 0 ? a : gcd(b, a % b)
    }
}

private func pixivUploader(userName: String, profileImageURL: String) -> Wallpaper.Uploader {
    Wallpaper.Uploader(
        username: userName,
        group: "pixiv",
        avatar: Wallpaper.Avatar(
            px200: profileImageURL,
            px128: profileImageURL,
            px32: profileImageURL,
            px20: profileImageURL
        )
    )
}

// MARK: - Pixiv 排行模式

/// Pixiv 排行榜模式（用于排序菜单）
enum PixivRankingMode: String, CaseIterable, Sendable {
    case daily = "daily"
    case weekly = "weekly"
    case monthly = "monthly"
    case rookie = "rookie"
    case original = "original"
    case male = "male"
    case female = "female"

    /// 显示名称
    var displayName: String {
        switch self {
        case .daily: return t("日榜")
        case .weekly: return t("周榜")
        case .monthly: return t("月榜")
        case .rookie: return t("新人")
        case .original: return t("animeTag.original")
        case .male: return t("男性人気")
        case .female: return t("女性人気")
        }
    }
}

// MARK: - Pixiv 作品类型筛选

/// Pixiv 作品类型（检索/排行时使用）
public enum PixivWorkType: String, CaseIterable, Sendable {
    case all = "illust_and_ugoira"
    case illust = "illust"
    case manga = "manga"
    case ugoira = "ugoira"

    var displayName: String {
        switch self {
        case .all: return t("ruleMarket.all")
        case .illust: return t("插画")
        case .manga: return t("漫画")
        case .ugoira: return t("动图")
        }
    }

    /// SF Symbols 图标
    var icon: String {
        switch self {
        case .all: return "sparkles"
        case .illust: return "photo.artframe"
        case .manga: return "book"
        case .ugoira: return "play.rectangle"
        }
    }

    /// 渐变色（HEX）
    var accentColors: [String] {
        switch self {
        case .all: return ["FF6B35", "F7931E"]     // 橙色
        case .illust: return ["00B4D8", "0077B6"]   // 蓝色
        case .manga: return ["E63946", "D62828"]    // 红色
        case .ugoira: return ["9B5DE5", "7B2CBF"]   // 紫色
        }
    }
}

// MARK: - Pixiv 搜索排序

/// Pixiv 搜索时的排序方式
/// 注意：Pixiv Web 搜索 API 实际只支持 `date` / `date_d` / `popular_d` / `popular_male_d`。
/// `popular_week_d` / `popular_month_d` 并不是 Pixiv 合法参数；保留是为了向后兼容已保存的用户偏好，
/// 实际发送请求前由 PixivService 映射为 `popular_d`（未登录时 Pixiv 也会静默降级为 `date_d`）。
enum PixivSearchSort: String, CaseIterable, Sendable {
    case dateD = "date_d"
    case popularD = "popular_d"
    case popularWeekD = "popular_week_d"
    case popularMonthD = "popular_month_d"

    var displayName: String {
        switch self {
        case .dateD: return t("anime.sortByNewest")
        case .popularD: return t("人气")
        case .popularWeekD: return t("周人气")
        case .popularMonthD: return t("月人气")
        }
    }

    /// 发送给 Pixiv Web API 的真实 `order` 参数值
    var apiValue: String {
        switch self {
        case .dateD: return "date_d"
        case .popularD, .popularWeekD, .popularMonthD:
            // Pixiv Web 只接受 popular_d；其余 popular_* 会被忽略
            return "popular_d"
        }
    }
}

// MARK: - Pixiv 热门标签

/// Pixiv 热门标签（从排行榜数据中提取）
struct PixivHotTag: Identifiable, Hashable {
    let name: String
    let count: Int
    
    var id: String { name }
}
