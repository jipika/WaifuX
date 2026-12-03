import AppKit
import Foundation

// MARK: - 图标工坊通知名

extension Notification.Name {
    static let openIconStudioSettings = Notification.Name("com.waifux.openIconStudioSettings")
    static let iconStudioConfigurationDidChange = Notification.Name("com.waifux.iconStudioConfigurationDidChange")
}

// MARK: - 写入权限分级

/// 目标应用或文件夹的图标写入能力分类。
enum IconTargetWriteCapability: String, Codable, Sendable {
    /// 当前用户对目标目录可写，可直接通过 `NSWorkspace.shared.setIcon` 静默写入。
    case directWritable
    /// 需要管理员权限（如 root 属主的第三方/App Store 应用），批量时合并单次授权提示。
    case requiresAdmin
    /// 系统完整性保护（SIP）只读卷受保护路径（如 `/System/Applications`）。
    case sipProtected
}

// MARK: - 本地应用与 Dock 快照

struct LocalAppTarget: Identifiable, Hashable, Sendable {
    let id: String
    let url: URL
    let name: String
    let bundleIdentifier: String?
    let bundleName: String?
    let bundleVersion: String?
    let isFolder: Bool
    let writeCapability: IconTargetWriteCapability
    var hasCustomIcon: Bool
    var isInDock: Bool
    var dockIndex: Int?
    var isRunning: Bool
    let searchNames: [String]

    var displayPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if id.hasPrefix(home) {
            return "~" + String(id.dropFirst(home.count))
        }
        return id
    }
}

struct DockLayoutSnapshot: Sendable {
    var pinnedPaths: [String] = []
    var runningOnlyPaths: [String] = []
    var allPaths: Set<String> = []
}

// MARK: - 列表筛选与来源页签

enum IconAppListFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case dock
    case customized
    case folders

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .all: return "iconStudio.filter.all"
        case .dock: return "iconStudio.filter.dock"
        case .customized: return "iconStudio.filter.customized"
        case .folders: return "iconStudio.filter.folders"
        }
    }
}

enum IconStudioSourceTab: String, CaseIterable, Identifiable, Sendable {
    case macOSIcons
    case bundled
    case favorites
    case history
    case localCreator

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .macOSIcons: return "iconStudio.source.macosicons"
        case .bundled: return "iconStudio.source.bundled"
        case .favorites: return "iconStudio.source.favorites"
        case .history: return "iconStudio.source.history"
        case .localCreator: return "iconStudio.source.creator"
        }
    }

    var systemImage: String {
        switch self {
        case .macOSIcons: return "sparkles"
        case .bundled: return "shippingbox"
        case .favorites: return "heart"
        case .history: return "clock.arrow.circlepath"
        case .localCreator: return "wand.and.stars"
        }
    }
}

enum IconStyleFilter: String, CaseIterable, Identifiable, Codable, Sendable {
    case all
    case liquidGlass
    case dark

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .all: return "iconStudio.style.all"
        case .liquidGlass: return "iconStudio.style.liquidGlass"
        case .dark: return "iconStudio.style.dark"
        }
    }

    var searchFilterQuery: String? {
        switch self {
        case .all: return nil
        case .liquidGlass: return "isLiquidGlass = true"
        case .dark: return nil
        }
    }
}

// MARK: - macOSicons 数据模型

struct MacOSIconCandidate: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let appName: String
    let icnsURL: URL
    let lowResPngURL: URL
    let credit: String?
    let downloads: Int
    let isLiquidGlass: Bool
    let isDarkMode: Bool
    let category: String?

    init?(
        id: String? = nil,
        appName: String,
        icnsURL: URL,
        lowResPngURL: URL,
        credit: String? = nil,
        downloads: Int = 0,
        isLiquidGlass: Bool = false,
        isDarkMode: Bool = false,
        category: String? = nil
    ) {
        let trimmedName = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              Self.isSafeHTTPSURL(icnsURL),
              Self.isSafeHTTPSURL(lowResPngURL),
              downloads >= 0 else {
            return nil
        }
        self.id = (id?.isEmpty == false ? id! : lowResPngURL.absoluteString)
        self.appName = trimmedName
        self.icnsURL = icnsURL
        self.lowResPngURL = lowResPngURL
        let cleanCredit = credit?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.credit = cleanCredit?.isEmpty == false ? cleanCredit : nil
        self.downloads = downloads
        self.isLiquidGlass = isLiquidGlass
        self.isDarkMode = isDarkMode
        let cleanCat = category?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.category = cleanCat?.isEmpty == false ? cleanCat : nil
    }

    static func isSafeHTTPSURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.user == nil && url.password == nil
    }

    var formattedDownloads: String {
        if downloads >= 1000 {
            return String(format: "%.1fk", Double(downloads) / 1000.0)
        }
        return "\(downloads)"
    }
}

struct MacOSIconsPickSuggestion: Identifiable, Hashable, Codable, Sendable {
    var id: String { slug }
    let name: String
    let slug: String
    let iconCount: Int
    let thumbnailURL: URL?
    let developer: String?
}

// MARK: - 持久化记录

struct CachedCustomIconRecord: Codable, Identifiable, Equatable, Sendable {
    var id: String { appPath }
    let appPath: String
    let appName: String
    let bundleIdentifier: String?
    var appVersion: String?
    var infoPlistModifiedAt: Date?
    let iconFileName: String
    let sourceLabel: String
    let credit: String?
    var appliedAt: Date
    /// 记录最近一次应用所使用的资产 key（如 `remote:<id>` / `local:<path>` / `fav:<id>`），用于在图标墙标注当前选中项。
    var assetKey: String?
}

struct FavoriteIconRecord: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let appName: String
    let icnsURL: URL?
    let lowResPngURL: URL?
    let localFileName: String?
    let credit: String?
    let downloads: Int
    let isLiquidGlass: Bool
    let isDarkMode: Bool
    let savedAt: Date

    init(candidate: MacOSIconCandidate) {
        self.id = "remote:\(candidate.lowResPngURL.absoluteString)"
        self.appName = candidate.appName
        self.icnsURL = candidate.icnsURL
        self.lowResPngURL = candidate.lowResPngURL
        self.localFileName = nil
        self.credit = candidate.credit
        self.downloads = candidate.downloads
        self.isLiquidGlass = candidate.isLiquidGlass
        self.isDarkMode = candidate.isDarkMode
        self.savedAt = Date()
    }

    init(id: String, appName: String, localFileName: String, credit: String? = nil) {
        self.id = id
        self.appName = appName
        self.icnsURL = nil
        self.lowResPngURL = nil
        self.localFileName = localFileName
        self.credit = credit
        self.downloads = 0
        self.isLiquidGlass = false
        self.isDarkMode = false
        self.savedAt = Date()
    }
}

struct IconHistoryRecord: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let appPath: String
    let appName: String
    let iconFileName: String
    let sourceLabel: String
    let credit: String?
    let appliedAt: Date
}

// MARK: - 批量换肤模型

enum BatchIconSourceMode: String, CaseIterable, Identifiable, Sendable {
    case macOSIcons
    case localPack

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .macOSIcons: return "iconStudio.batch.mode.macosicons"
        case .localPack: return "iconStudio.batch.mode.localPack"
        }
    }
}

enum BatchMatchState: Equatable, Sendable {
    case idle
    case loading
    case matched
    case noMatch
    case failed(String)
}

struct BatchIconPlanItem: Identifiable, Sendable {
    var id: String { app.id }
    let app: LocalAppTarget
    var isSelected: Bool
    var candidates: [MacOSIconCandidate] = []
    var selectedCandidateIndex: Int = 0
    var localPackImageURL: URL?
    var fromCache: Bool = false
    var matchState: BatchMatchState = .idle

    var activeCandidate: MacOSIconCandidate? {
        guard candidates.indices.contains(selectedCandidateIndex) else { return nil }
        return candidates[selectedCandidateIndex]
    }

    var isReadyToApply: Bool {
        guard isSelected, app.writeCapability != .sipProtected else { return false }
        return activeCandidate != nil || localPackImageURL != nil
    }
}

// MARK: - 写入与配额

enum IconApplyAction: String, Codable, Sendable {
    case set
    case remove
}

struct IconApplyOperation: Codable, Sendable {
    let appPath: String
    let appName: String
    let action: IconApplyAction
    let imagePath: String?
}

enum AppManagementPermissionStatus: String, Equatable, Sendable {
    case authorized
    case denied
    case notDetermined
    case unknown

    /// macOS 不提供可靠的全局 App Management 状态 API：TCCAccessPreflight 即使已授权也常返回 notDetermined (2)。
    /// 因此只有显式 denied (1) 才在预检阶段主动挂横幅，其余交给真实写入 EPERM 探测触发引导。
    var needsGuidance: Bool {
        self == .denied
    }
}

struct IconApplyItemResult: Codable, Sendable {
    let appPath: String
    let appName: String
    let succeeded: Bool
    let usedAdmin: Bool
    let errorMessage: String?
    let needsAppManagementPermission: Bool
    let rawErrorDetail: String?

    init(
        appPath: String,
        appName: String,
        succeeded: Bool,
        usedAdmin: Bool,
        errorMessage: String?,
        needsAppManagementPermission: Bool = false,
        rawErrorDetail: String? = nil
    ) {
        self.appPath = appPath
        self.appName = appName
        self.succeeded = succeeded
        self.usedAdmin = usedAdmin
        self.errorMessage = errorMessage
        self.needsAppManagementPermission = needsAppManagementPermission
        self.rawErrorDetail = rawErrorDetail
    }

    private enum CodingKeys: String, CodingKey {
        case appPath, appName, succeeded, usedAdmin, errorMessage, needsAppManagementPermission, rawErrorDetail
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        appPath = try container.decode(String.self, forKey: .appPath)
        appName = try container.decode(String.self, forKey: .appName)
        succeeded = try container.decode(Bool.self, forKey: .succeeded)
        usedAdmin = try container.decode(Bool.self, forKey: .usedAdmin)
        errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
        needsAppManagementPermission = try container.decodeIfPresent(Bool.self, forKey: .needsAppManagementPermission) ?? false
        rawErrorDetail = try container.decodeIfPresent(String.self, forKey: .rawErrorDetail)
    }
}

struct IconApplyBatchResult: Sendable {
    let results: [IconApplyItemResult]

    var succeededCount: Int {
        results.filter(\.succeeded).count
    }

    var failedItems: [IconApplyItemResult] {
        results.filter { !$0.succeeded }
    }

    var usedAdminElevation: Bool {
        results.contains(where: \.usedAdmin)
    }

    var needsAppManagementPermission: Bool {
        results.contains(where: \.needsAppManagementPermission)
    }
}

struct IconAPIQuotaSnapshot: Equatable, Sendable {
    let configuredKeyCount: Int
    let usedThisMonth: Int
    let monthlyLimitTotal: Int

    var remaining: Int {
        max(0, monthlyLimitTotal - usedThisMonth)
    }
}

// MARK: - 本地 Squircle 制标配置

enum SquircleBackgroundMode: Equatable, Hashable, Sendable {
    case transparent
    case autoDominant
    case darkGlass
    case customHex(String)
}

struct SquircleComposerSettings: Equatable, Sendable {
    var scale: CGFloat = 1.0
    var paddingRatio: CGFloat = 0.095
    var applySquircleMask: Bool = true
    var liquidGlassRim: Bool = true
    var dropShadow: Bool = true
    var backgroundMode: SquircleBackgroundMode = .transparent
}
