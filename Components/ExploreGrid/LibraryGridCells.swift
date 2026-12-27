import AppKit
import Kingfisher

// MARK: - 我的库网格 cell 公共定义
//
// 2026-09 我的库网格从 SwiftUI ScrollView + LazyVGrid 迁到 ExploreGridContainer
// （NSCollectionView 自滚动 + cell 真复用），视觉与交互 1:1 对齐旧 SwiftUI 卡片：
// - WallpaperEditCard → LibraryWallpaperGridCell
// - MediaVideoCard    → LibraryMediaGridCell（GIF hover 走 ExploreGridItem 覆盖播放：中间帧起播 + aspect-fill）
// - LibraryFolderCard → LibraryFolderGridCell（叠图 + 中央 drop 区 + 加密锁态）
// - AnimeLibraryCard  → LibraryAnimeGridCell（编辑多选 + 进度）
// 旧 SwiftUI 卡片组件保留不删，探索页/其他场景仍可复用。

// MARK: - 库封面专用缓存

/// 「我的库」网格封面专用缓存层。
///
/// 详情页 hero 大图（单张解码后 20-30MB）与探索页缩略图共享 `ImageCache.default` 时，
/// 进一次详情就会按 LRU 把整屏网格封面挤出内存池（全局内存缓存仅 128MB / 5 分钟过期），
/// 返回网格后所有封面只能逐张走磁盘解码，观感等同无缓存。这里做两层隔离：
/// 1. `imageCache`：独立 Kingfisher 缓存（内存 30 分钟过期），库 cell 的 kf.setImage
///    走 `.targetCache`，详情页大图不再挤掉库封面，内存条目也不再 5 分钟蒸发；
/// 2. `snapshotCache`：itemID → 已处理 NSImage 的进程级快照。详情往返会拆掉重建
///    AppKit 网格（这也是点击卡片时要保存/恢复滚动偏移的原因），新 cell 的
///    coverImageView 从 nil 起步；configure 时同步回填快照，即使 Kingfisher 异步
///    链路再慢也不会出现空白闪烁。
enum LibraryCoverImageCache {
    static let imageCache: ImageCache = {
        let cache = ImageCache(name: "library-covers")
        // 中间帧出图 768px（384pt@2x，≈2.3MB/张）：512px 在 Retina 网格卡上实测偏糊。
        // 256MB 可驻约 108 张（滚动往返不驱逐重载）。处理器 identifier 含尺寸，
        // 旧尺寸条目自然失效，无需迁移。
        cache.memoryStorage.config.totalCostLimit = 256 * 1024 * 1024 // 256MB
        cache.memoryStorage.config.countLimit = 800
        cache.memoryStorage.config.expiration = .seconds(30 * 60)    // 30 min
        cache.memoryStorage.config.cleanInterval = 60
        // 磁盘独立小缓存：512 降采样 JPEG 体积很小；远程 thumb 首次迁移会重下一次。
        cache.diskStorage.config.sizeLimit = 500 * 1024 * 1024
        cache.diskStorage.config.expiration = .days(30)
        return cache
    }()

    /// NSCache 本身线程安全；Swift 6 严格并发下用 nonisolated(unsafe) 标注
    /// 表示我们依赖 NSCache 的内部锁而不是编译器保护。
    private nonisolated(unsafe) static let snapshotCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 800
        cache.totalCostLimit = 256 * 1024 * 1024
        return cache
    }()

    static func snapshot(forKey key: String) -> NSImage? {
        snapshotCache.object(forKey: key as NSString)
    }

    static func storeSnapshot(_ image: NSImage, forKey key: String) {
        guard let rep = image.representations.max(
            by: { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }
        ) else { return }
        snapshotCache.setObject(image, forKey: key as NSString, cost: rep.pixelsWide * rep.pixelsHigh * 4)
    }

    // MARK: - 竖卡模糊底

    /// 竖图卡片的模糊填充底：同一张封面的超小模糊副本（48px 长边一次高斯模糊，放大铺满）。
    /// 走「预生成 + 缓存」而不是给图层挂 CIFilter —— 滚动时零滤镜合成成本。
    private nonisolated(unsafe) static let blurredSnapshotCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 400
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    static func blurredSnapshot(forKey key: String) -> NSImage? {
        blurredSnapshotCache.object(forKey: key as NSString)
    }

    static func storeBlurredSnapshot(_ image: NSImage, forKey key: String) {
        blurredSnapshotCache.setObject(image, forKey: key as NSString)
    }

    @MainActor private static var pendingBlurs: [String: Task<CGImage?, Never>] = [:]

    @MainActor static func backdrop(for image: NSImage, key: String) async -> NSImage? {
        if let cached = blurredSnapshot(forKey: key) { return cached }
        let task: Task<CGImage?, Never>
        if let pending = pendingBlurs[key] {
            task = pending
        } else {
            guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            task = Task(priority: .utility) { await LibraryBackdropRenderer.shared.makeBlurredSnapshot(from: source) }
            pendingBlurs[key] = task
        }
        let result = await task.value
        if pendingBlurs[key] == task { pendingBlurs[key] = nil }
        if let cached = blurredSnapshot(forKey: key) { return cached }
        guard let result else { return nil }
        let blurred = NSImage(cgImage: result, size: NSSize(width: result.width, height: result.height))
        storeBlurredSnapshot(blurred, forKey: key)
        return blurred
    }
}

/// 一次只处理一张，避免滚停时一批滤镜抢占主线程；只让不可变 CGImage 跨隔离域。
private actor LibraryBackdropRenderer {
    static let shared = LibraryBackdropRenderer()
    private lazy var context = CIContext(options: [.useSoftwareRenderer: false])

    /// 把图缩到 48px 长边再模糊，成本与原始尺寸无关。
    func makeBlurredSnapshot(from cgSource: CGImage) -> CGImage? {
        let input = CIImage(cgImage: cgSource)
        let longest = max(input.extent.width, input.extent.height)
        guard longest > 0 else { return nil }

        let scale = 48 / longest
        let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let blur = CIFilter(name: "CIGaussianBlur") else { return nil }
        blur.setValue(small.clampedToExtent(), forKey: kCIInputImageKey)
        blur.setValue(6, forKey: kCIInputRadiusKey)
        guard let output = blur.outputImage?.cropped(to: small.extent) else { return nil }

        return context.createCGImage(output, from: small.extent)
    }
}

@MainActor
private func revealNewLibraryCover(_ view: NSImageView, wasEmpty: Bool, cacheType: CacheType) {
    guard wasEmpty, cacheType == .none, !LibraryScrollHoverGate.shared.isScrolling,
          !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, view.window != nil else { return }
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 0.55
    fade.toValue = 1
    fade.duration = 0.12
    view.layer?.add(fade, forKey: "library.cover.reveal")
}

/// 我的库卡片统一布局度量
enum LibraryGridCellMetrics {
    /// 底部信息栏高度（壁纸/媒体/文件夹通用）
    static let infoBarHeight: CGFloat = 36
    /// 卡片外圆角
    static let cornerRadius: CGFloat = 9
    /// 卡片底色（固定深色底栏，保持原版视觉）
    static let cardBackground = NSColor(hexString: "1A1D24")
    static func cardBackground(isLightMode: Bool) -> NSColor {
        let _ = isLightMode
        return cardBackground
    }
    /// 动漫底部信息栏
    static let animeInfoBarHeight: CGFloat = 52

    /// 壁纸/媒体/文件夹卡的整卡宽高比（含信息栏）
    static func cardAspectRatio(columnWidth: CGFloat) -> CGFloat {
        guard columnWidth > 0 else { return 1.2 }
        return columnWidth / max(148, (columnWidth * 0.575).rounded())
    }

    /// 动漫卡整卡宽高比（10:14 封面 + 52pt 信息栏）
    static func animeAspectRatio(columnWidth: CGFloat) -> CGFloat {
        guard columnWidth > 0 else { return 0.7 }
        return columnWidth / (columnWidth * 1.4 + animeInfoBarHeight)
    }
}

// MARK: - 右键菜单负载

/// 我的库 cell 右键菜单条目（SwiftUI 侧构建，cell 转 NSMenu）
enum LibraryGridMenuEntry {
    case divider
    case item(title: String, icon: String?, destructive: Bool, handler: () -> Void)
    case submenu(title: String, icon: String?, entries: [LibraryGridMenuEntry])
}

/// NSMenuItem.target 是 weak 引用，用小对象包住 handler 并由 cell 持有存活。
final class LibraryMenuActionTarget: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
        super.init()
    }

    @objc func performAction() {
        handler()
    }
}

/// 我的库卡片强调色（与 LiquidGlassColors 同源 hex；AppKit cell 侧使用）
enum LibraryGridAccent {
    static let pink = NSColor(srgbRed: 1.0, green: 51 / 255.0, blue: 102 / 255.0, alpha: 1)      // FF3366
    static let cyan = NSColor(srgbRed: 0, green: 212 / 255.0, blue: 1, alpha: 1)                 // 00D4FF
    static let violet = NSColor(srgbRed: 139 / 255.0, green: 92 / 255.0, blue: 246 / 255.0, alpha: 1) // 8B5CF6
}

/// 我的库拖拽负载解析（与旧 SwiftUI 卡片的 "waifux:item:" / "waifux:items:" 协议一致）
enum LibraryDragPayload {
    static func ids(from strings: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for payload in strings {
            let parsed: [String]
            if payload.hasPrefix("waifux:items:") {
                parsed = String(payload.dropFirst(13))
                    .split(separator: "\n")
                    .map(String.init)
                    .filter { !$0.isEmpty }
            } else if payload.hasPrefix("waifux:item:") {
                parsed = [String(payload.dropFirst(12))]
            } else {
                parsed = []
            }
            for id in parsed where seen.insert(id).inserted {
                result.append(id)
            }
        }
        return result
    }

    static func ids(fromPasteboard pasteboard: NSPasteboard) -> [String] {
        var strings: [String] = []
        if let objects = pasteboard.readObjects(forClasses: [NSString.self], options: nil) as? [String] {
            strings = objects
        } else if let single = pasteboard.string(forType: .string) {
            strings = [single]
        }
        return ids(from: strings)
    }
}

// MARK: - Cell 配置模型

struct LibraryWallpaperCellModel {
    let wallpaper: Wallpaper
    let localFileURL: URL?
    let isEditing: Bool
    let isSelected: Bool
    let isCurrentWallpaper: Bool
    let accent: NSColor
    /// 右键时才求值：构建过程含 optimizableVideoURL 的同步 workshop 探测
    /// （fileExists + 最多 8 层 project.json 读取），不能进 configureCell 滚动热路径。
    let makeMenuEntries: () -> [LibraryGridMenuEntry]
    /// 点击与返回重新解析锚点时都核实祖先目录锁态。
    var isCardTransitionAllowed: (() -> Bool)? = nil
}

struct LibraryMediaCellModel {
    let itemID: String
    let mediaItem: MediaItem
    let localFileURL: URL?
    /// 父视图预计算的列表缩略图（libraryGridThumbnailURL 产物）
    let initialThumbnailURL: URL?
    let shouldProbeAnimatedThumbnail: Bool
    let resolvedVideoFileURL: URL?
    let badgeText: String
    let isEditing: Bool
    let isSelected: Bool
    let isCurrentWallpaper: Bool
    let accent: NSColor
    /// 右键时才求值（同 LibraryWallpaperCellModel，规避 configureCell 热路径磁盘探测）。
    let makeMenuEntries: () -> [LibraryGridMenuEntry]
    /// 点击与返回重新解析锚点时都核实祖先目录锁态。
    var isCardTransitionAllowed: (() -> Bool)? = nil
}

struct LibraryFolderCellModel {
    let folder: LibraryFolder
    let isEditing: Bool
    let isSelected: Bool
    let previewURLs: [URL]
    let itemCount: Int
    let isUnlocked: Bool
    let menuEntries: [LibraryGridMenuEntry]
    let onDrop: ([String]) -> Void
    let onRelock: () -> Void
}

struct LibraryAnimeCellModel {
    let anime: AnimeSearchResult
    let isEditing: Bool
    let isSelected: Bool
    let accent: NSColor
    /// 底部进度文案的替代（如「3 集已缓存」）；nil 时走观看进度/最新集数渲染
    var badgeText: String? = nil
}

// MARK: - 共享子视图

/// 胶囊元信息标签（monospaced 10 bold，黑底 0.3，高 20）
final class LibraryCapsuleBadgeView: NSView {
    private let label: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedSystemFont(ofSize: 10, weight: .bold)
        label.textColor = NSColor.white.withAlphaComponent(0.82)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        return label
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.3).cgColor
        layer?.cornerRadius = 10
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var preferredSize: CGSize {
        guard !label.stringValue.isEmpty else { return .zero }
        let textSize = label.fittingSize
        guard textSize.width.isFinite, textSize.width > 0 else { return .zero }
        return CGSize(
            width: ceil(textSize.width + 8 * 2),
            height: 20
        )
    }

    func configure(text: String?) {
        label.stringValue = text ?? ""
        isHidden = label.stringValue.isEmpty
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else {
            label.frame = .zero
            return
        }
        let textSize = label.fittingSize
        label.frame = CGRect(
            x: 8,
            y: floor((bounds.height - textSize.height) / 2),
            width: max(0, bounds.width - 16),
            height: max(textSize.height, 1)
        ).integral
    }
}

/// 「当前壁纸使用中」绿色胶囊（checkmark.circle.fill + 文案）
final class LibraryCurrentWallpaperBadgeView: NSView {
    private let label: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 10, weight: .bold)
        label.textColor = NSColor.white.withAlphaComponent(0.95)
        return label
    }()

    private let iconView: NSImageView = {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.contentTintColor = NSColor.white.withAlphaComponent(0.95)
        return view
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(hexString: "34D399").withAlphaComponent(0.78).cgColor
        layer?.cornerRadius = 11
        iconView.image = NSImage(
            systemSymbolName: "checkmark.circle.fill",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 10, weight: .bold))
        addSubview(iconView)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(text: String) {
        label.stringValue = text
        needsLayout = true
    }

    var preferredSize: CGSize {
        let textSize = label.fittingSize
        // 左右各 8 + 12pt 图标 + 图标与文字 4pt；旧计算少了 6pt，
        // 中文“正在使用”会在胶囊右侧被裁掉。
        return CGSize(width: ceil(8 + 12 + 4 + textSize.width + 8), height: 22)
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        iconView.frame = CGRect(x: 8, y: 5, width: 12, height: 12)
        let textSize = label.fittingSize
        label.frame = CGRect(
            x: iconView.frame.maxX + 4,
            y: floor((bounds.height - textSize.height) / 2),
            width: max(0, bounds.width - iconView.frame.maxX - 4 - 8),
            height: max(textSize.height, 1)
        ).integral
    }
}

/// 编辑态左上角复选框
final class LibraryEditCheckboxView: NSView {
    private let iconView: NSImageView = {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        return view
    }()

    private let circleBackground: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.cornerRadius = 10
        return view
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(circleBackground)
        addSubview(iconView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(isSelected: Bool, accent: NSColor) {
        let animate = isSelected && iconView.image != nil && !isHidden && window != nil && iconView.contentTintColor != accent
        let symbolName = isSelected ? "checkmark.circle.fill" : "circle"
        iconView.image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 22, weight: .semibold))
        iconView.contentTintColor = isSelected ? accent : NSColor.white.withAlphaComponent(0.8)
        if animate, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let pulse = CAKeyframeAnimation(keyPath: "transform.scale")
            pulse.values = [0.86, 1.07, 1.0]
            pulse.duration = 0.16
            layer?.add(pulse, forKey: "library.checked")
        } else {
            layer?.removeAnimation(forKey: "library.checked")
        }
        circleBackground.layer?.backgroundColor = (
            isSelected ? NSColor.white : NSColor.black.withAlphaComponent(0.4)
        ).cgColor
    }

    override func layout() {
        super.layout()
        circleBackground.frame = CGRect(x: 1, y: 1, width: 20, height: 20)
        iconView.frame = CGRect(x: 0, y: 0, width: 22, height: 22)
    }
}

// MARK: - 库转场可见性

/// 独立封面管线只登记实际显示的原图；模糊/保护层存在时不提供 seed。
@MainActor
private func libraryCardTransitionCoverIsUnfiltered(_ cell: ExploreGridItem) -> Bool {
    guard cell.isViewLoaded else { return false }
    var ancestor: NSView? = cell.coverImageView
    while let current = ancestor {
        guard current.layer?.filters?.isEmpty != false else { return false }
        ancestor = current.superview
    }
    return true
}

// MARK: - 壁纸卡 Cell

/// 静图铺满卡片，悬停、键盘焦点和选择时展示原作者与统计。
final class LibraryWallpaperGridCell: ExploreGridItem {
    static let newReuseIdentifier = NSUserInterfaceItemIdentifier("LibraryWallpaperGridCell")
    override class var gridReuseIdentifier: NSUserInterfaceItemIdentifier { newReuseIdentifier }

    private enum Layout {
        static let infoBarHeight = LibraryGridCellMetrics.infoBarHeight
        static let cornerRadius = LibraryGridCellMetrics.cornerRadius
        static let overlayPadding: CGFloat = 12
        static let horizontalPadding: CGFloat = 14
        static let verticalPadding: CGFloat = 12
    }

    private var currentModel: LibraryWallpaperCellModel?
    private var menuActionTargets: [LibraryMenuActionTarget] = []

    /// 本地静图 SSD 列表缩略图（生成后替换远程封面）
    private var localThumbEnsureTask: Task<Void, Never>?
    private var localThumbIdleToken: UUID?
    private var coverProbeTask: Task<Void, Never>?
    private var backdropTask: Task<Void, Never>?
    private var metadataVisible = false
    /// `.equatable()` 旧卡片不会在数据未变时重新挂载 KFImage；AppKit cell
    /// 需要自己记住当前源，避免详情返回/状态刷新时重复 setImage 造成闪屏。
    private var coverSourceKey: String?
    private var coverLoadGeneration = 0
    private var coverRetryCount = 0
    private var coverRetrySourceKey: String?
    private var coverRetryTask: Task<Void, Never>?

    private let bottomBar: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = LibraryGridCellMetrics.cardBackground.cgColor
        return view
    }()

    private let titleLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = NSColor.white.withAlphaComponent(0.9)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        return label
    }()

    private let heartStat = LibraryStatLabelView()
    private let eyeStat = LibraryStatLabelView()
    private let fileStat = LibraryStatLabelView()

    private let categoryBadge = LibraryCapsuleBadgeView()
    private let purityBadge = LibraryCapsuleBadgeView()
    private let resolutionBadge = LibraryCapsuleBadgeView()
    private let checkboxView = LibraryEditCheckboxView()
    private let selectionMask: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.3).cgColor
        return view
    }()
    private let currentBadge = LibraryCurrentWallpaperBadgeView()

    override var hoverScaleFactor: CGFloat { 1.0 }
    override var shouldAnimateScaleOnHover: Bool { false }
    override var shouldAnimateCoverZoomOnHover: Bool { true }
    override var extraCoverZoomViews: [NSView] { [coverBackdropView] }
    override var shouldAnimateBorderOnHover: Bool { true }
    override var allowsHoverInteraction: Bool { currentModel?.isEditing != true }

    override var cardTransitionItemID: String? {
        guard let model = currentModel, !model.isEditing, !model.wallpaper.isPixivManga,
              model.isCardTransitionAllowed?() != false else { return nil }
        return model.wallpaper.id
    }

    override func cardTransitionSnapshot(for itemID: String) -> (image: NSImage, anchor: CardTransitionAnchor, window: NSWindow)? {
        guard libraryCardTransitionCoverIsUnfiltered(self) else { return nil }
        return super.cardTransitionSnapshot(for: itemID)
    }

    override func applyTheme(isLightMode: Bool) {
        containerView.layer?.backgroundColor = LibraryGridCellMetrics.cardBackground.cgColor
        setNormalBorder(
            width: 1,
            color: isLightMode ? NSColor.black.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.08)
        )
        bottomBar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.76).cgColor
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.9)
        if let model = currentModel {
            let secondaryTint = NSColor.white.withAlphaComponent(0.5)
            let statTextColor = NSColor.white.withAlphaComponent(0.7)
            heartStat.configure(icon: "heart.fill", value: compactNumber(model.wallpaper.favorites), tint: NSColor(hexString: "FF5A7D"), textColor: statTextColor)
            eyeStat.configure(icon: "eye.fill", value: compactNumber(model.wallpaper.views), tint: secondaryTint, textColor: statTextColor)
            fileStat.configure(icon: "doc.fill", value: model.wallpaper.fileSizeLabel, tint: secondaryTint, textColor: statTextColor)
        }
    }

    override func setupContentLayout() {
        containerView.layer?.backgroundColor = LibraryGridCellMetrics.cardBackground(isLightMode: ArcBackgroundSettings.shared.isLightMode).cgColor
        contentView.layer?.backgroundColor = NSColor.clear.cgColor
        setCardCornerRadius(Layout.cornerRadius)
        setNormalBorder(width: 1, color: NSColor.white.withAlphaComponent(0.08))

        contentView.addSubview(bottomBar)
        bottomBar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.76).cgColor
        bottomBar.addSubview(titleLabel)
        bottomBar.addSubview(heartStat)
        bottomBar.addSubview(eyeStat)
        bottomBar.addSubview(fileStat)

        // 竖图卡片的模糊填充底必须在 coverImageView 之下（封面 fit 后两侧露底），
        // 同在 coverClipView 内随封面同步缩放。
        coverClipView.addSubview(coverBackdropView, positioned: .below, relativeTo: coverImageView)

        contentView.addSubview(categoryBadge)
        contentView.addSubview(purityBadge)
        contentView.addSubview(resolutionBadge)
        contentView.addSubview(checkboxView)
        contentView.addSubview(selectionMask)
        contentView.addSubview(currentBadge)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        currentModel = nil
        titleLabel.stringValue = ""
        coverProbeTask?.cancel()
        coverProbeTask = nil
        coverImageView.kf.cancelDownloadTask()
        coverRetryTask?.cancel()
        coverRetryTask = nil
        backdropTask?.cancel()
        backdropTask = nil
        coverBackdropView.image = nil
        coverBackdropView.isHidden = true
        setCoverContentsGravity(.resizeAspectFill)
        coverImageView.layer?.removeAnimation(forKey: "library.cover.reveal")
        updateMetadataVisibility()
        coverSourceKey = nil
        coverLoadGeneration &+= 1
        coverRetryCount = 0
        coverRetrySourceKey = nil
        localThumbEnsureTask?.cancel()
        localThumbEnsureTask = nil
        if let token = localThumbIdleToken {
            LibraryScrollHoverGate.shared.cancelIdleWork(token: token)
            localThumbIdleToken = nil
        }
        menuActionTargets.removeAll()
        [categoryBadge, purityBadge, resolutionBadge].forEach { $0.configure(text: nil) }
        checkboxView.isHidden = true
        selectionMask.isHidden = true
        currentBadge.layer?.removeAnimation(forKey: "library.badgeLift")
        currentBadge.isHidden = true
    }

    override func configure(with item: Any, isFavorite: Bool) {
        guard let model = item as? LibraryWallpaperCellModel else { return }
        let sameSource = currentModel?.wallpaper.id == model.wallpaper.id && currentModel?.localFileURL == model.localFileURL
            && currentModel?.wallpaper.thumbURL == model.wallpaper.thumbURL
            && currentModel?.wallpaper.smallThumbURL == model.wallpaper.smallThumbURL
        if !sameSource {
            coverProbeTask?.cancel()
            coverProbeTask = nil
            backdropTask?.cancel()
            backdropTask = nil
            localThumbEnsureTask?.cancel()
            localThumbEnsureTask = nil
            if let token = localThumbIdleToken {
                LibraryScrollHoverGate.shared.cancelIdleWork(token: token)
                localThumbIdleToken = nil
            }
            coverImageView.kf.cancelDownloadTask()
            coverRetryTask?.cancel()
            coverRetryTask = nil
            coverSourceKey = nil
            coverLoadGeneration &+= 1
            coverRetryCount = 0
            coverRetrySourceKey = nil
            coverImageView.image = LibraryCoverImageCache.snapshot(forKey: model.wallpaper.id)
            recordDisplayedCardTransitionImage(coverImageView.image, itemID: model.wallpaper.id)
        }
        currentModel = model
        if model.isEditing {
            clearHover(animated: false)
        }

        titleLabel.stringValue = model.wallpaper.displayTitle ?? model.wallpaper.uploader?.username ?? model.wallpaper.categoryDisplayName
        categoryBadge.configure(text: model.wallpaper.categoryDisplayName)
        purityBadge.configure(text: model.wallpaper.purityDisplayName)
        resolutionBadge.configure(text: model.wallpaper.resolution)
        let statTextColor = NSColor.white.withAlphaComponent(0.7)
        heartStat.configure(icon: "heart.fill", value: compactNumber(model.wallpaper.favorites), tint: NSColor(hexString: "FF5A7D"), textColor: statTextColor)
        let secondaryTint = NSColor.white.withAlphaComponent(0.5)
        eyeStat.configure(icon: "eye.fill", value: compactNumber(model.wallpaper.views), tint: secondaryTint, textColor: statTextColor)
        fileStat.configure(icon: "doc.fill", value: model.wallpaper.fileSizeLabel, tint: secondaryTint, textColor: statTextColor)
        applyTheme(isLightMode: ArcBackgroundSettings.shared.isLightMode)
        view.setAccessibilityLabel([titleLabel.stringValue, model.wallpaper.categoryDisplayName,
            model.wallpaper.purityDisplayName, model.wallpaper.resolution, model.wallpaper.fileSizeLabel,
            "♥ \(model.wallpaper.favorites)", "◉ \(model.wallpaper.views)"].joined(separator: ", "))
        updateMetadataVisibility()

        checkboxView.configure(isSelected: model.isSelected, accent: model.accent)
        checkboxView.isHidden = !model.isEditing
        selectionMask.isHidden = !(model.isEditing && model.isSelected)
        if !model.isEditing, model.isCurrentWallpaper {
            currentBadge.configure(text: t("wallpaper.currentlyActive"))
            currentBadge.isHidden = false
        } else {
            currentBadge.isHidden = true
        }

        applyPortraitCoverLayout(for: model)
        if !sameSource || (coverSourceKey == nil && coverProbeTask == nil) {
            loadCoverImages(model: model)
        }

        if containerView.bounds.width > 0, containerView.bounds.height > 0 {
            layoutContentFrames()
        } else {
            view.needsLayout = true
            containerView.needsLayout = true
            contentView.needsLayout = true
        }
    }

    override func hoverStateDidChange(_ hovering: Bool) { updateMetadataVisibility(animated: true) }
    override func libraryFocusDidChange() { updateMetadataVisibility(animated: true) }

    private func updateMetadataVisibility(animated: Bool = false) {
        let editing = currentModel?.isEditing == true
        let show = currentModel != nil && (isHovered || hasLibraryFocus || editing)
        let animate = animated && view.window != nil && !editing && metadataVisible != show
        let duration = show ? 0.145 : 0.105
        metadataVisible = show
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for v: NSView in [bottomBar, categoryBadge, purityBadge, resolutionBadge] {
            let target: CGFloat = show && (v === bottomBar || !editing) ? 1 : 0
            let opacity = v.layer?.presentation()?.opacity ?? Float(v.alphaValue)
            v.layer?.removeAnimation(forKey: "library.metadata")
            v.alphaValue = target
            if animate {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = opacity
                fade.toValue = target
                fade.duration = duration
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                v.layer?.add(fade, forKey: "library.metadata")
            }
        }
        let oldY = currentBadge.layer?.presentation()?.position.y ?? currentBadge.layer?.position.y
        currentBadge.layer?.removeAnimation(forKey: "library.badgeLift")
        currentBadge.frame.origin.y = Layout.overlayPadding + (show ? Layout.infoBarHeight : 0)
        if animate, !currentBadge.isHidden, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let layer = currentBadge.layer, let oldY {
            let slide = CABasicAnimation(keyPath: "position.y")
            slide.fromValue = oldY
            slide.toValue = layer.position.y
            slide.duration = duration
            slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(slide, forKey: "library.badgeLift")
        }
    }

    override func layoutContentFrames() {
        let bounds = containerView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        contentView.frame = bounds
        let imageHeight = bounds.height
        layoutCoverFrame(bounds)
        // 暗/亮占位色由 containerView 提供，不能用不透明的前景遮掉竖图底层。
        coverClipView.layer?.backgroundColor = nil
        coverImageView.layer?.backgroundColor = nil

        bottomBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: Layout.infoBarHeight)
        titleLabel.frame = CGRect(
            x: Layout.horizontalPadding,
            y: floor((Layout.infoBarHeight - 16) / 2),
            width: max(40, bounds.width - Layout.horizontalPadding * 2 - 150),
            height: 16
        ).integral

        // 右侧统计：heart / eye / file 依次向左排
        var nextMaxX = bounds.width - Layout.horizontalPadding
        for stat in [fileStat, eyeStat, heartStat] {
            if stat.isHidden { continue }
            let size = stat.preferredSize
            stat.frame = CGRect(
                x: nextMaxX - size.width,
                y: floor((Layout.infoBarHeight - size.height) / 2),
                width: size.width,
                height: size.height
            ).integral
            nextMaxX = stat.frame.minX - 5
        }

        titleLabel.frame.size.width = max(0, nextMaxX - Layout.horizontalPadding)
        layoutTopBadges(in: bounds, imageHeight: imageHeight)
        layoutSelectionOverlay(in: bounds, imageHeight: imageHeight)
        syncGIFOverlayFrame()
    }

    private func layoutTopBadges(in bounds: CGRect, imageHeight: CGFloat) {
        let topEdge = imageHeight
        var nextX = Layout.overlayPadding
        for badge in [categoryBadge, purityBadge] where !badge.isHidden {
            let size = badge.preferredSize
            guard size.width > 0 else { continue }
            badge.frame = CGRect(
                x: nextX,
                y: topEdge - Layout.overlayPadding - size.height,
                width: size.width,
                height: size.height
            ).integral
            nextX = badge.frame.maxX + 8
        }
        if !resolutionBadge.isHidden {
            let size = resolutionBadge.preferredSize
            resolutionBadge.frame = CGRect(
                x: bounds.width - Layout.overlayPadding - size.width,
                y: topEdge - Layout.overlayPadding - size.height - (nextX > bounds.width - Layout.overlayPadding - size.width ? 24 : 0),
                width: size.width,
                height: size.height
            ).integral
        }
    }

    private func layoutSelectionOverlay(in bounds: CGRect, imageHeight: CGFloat) {
        checkboxView.frame = CGRect(x: Layout.overlayPadding, y: imageHeight - Layout.overlayPadding - 22, width: 22, height: 22)
        selectionMask.frame = bounds
        if !currentBadge.isHidden {
            let size = currentBadge.preferredSize
            currentBadge.frame = CGRect(
                x: Layout.overlayPadding,
                y: (metadataVisible ? Layout.infoBarHeight : 0) + Layout.overlayPadding,
                width: size.width,
                height: size.height
            ).integral
        }
        syncGIFOverlayFrame()
    }

    override func cellMenu(for event: NSEvent) -> NSMenu? {
        guard let model = currentModel else { return nil }
        let entries = model.makeMenuEntries()
        guard !entries.isEmpty else { return nil }
        return Self.buildMenu(from: entries, targets: &menuActionTargets)
    }

    static func buildMenu(
        from entries: [LibraryGridMenuEntry],
        targets: inout [LibraryMenuActionTarget]
    ) -> NSMenu {
        let menu = NSMenu()
        for entry in entries {
            switch entry {
            case .divider:
                menu.addItem(.separator())
            case let .item(title, icon, destructive, handler):
                let target = LibraryMenuActionTarget(handler)
                targets.append(target)
                let menuItem = NSMenuItem(
                    title: title,
                    action: #selector(LibraryMenuActionTarget.performAction),
                    keyEquivalent: ""
                )
                menuItem.target = target
                if let icon {
                    let symbolConfiguration = NSImage.SymbolConfiguration(
                        pointSize: 13,
                        weight: .regular
                    ).applying(
                        destructive
                            ? NSImage.SymbolConfiguration(hierarchicalColor: NSColor.systemRed)
                            : NSImage.SymbolConfiguration()
                    )
                    menuItem.image = NSImage(
                        systemSymbolName: icon,
                        accessibilityDescription: nil
                    )?.withSymbolConfiguration(symbolConfiguration)
                }
                if destructive {
                    menuItem.attributedTitle = NSAttributedString(
                        string: title,
                        attributes: [.foregroundColor: NSColor.systemRed]
                    )
                }
                menu.addItem(menuItem)
            case let .submenu(title, icon, subEntries):
                let menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                if let icon {
                    menuItem.image = NSImage(
                        systemSymbolName: icon,
                        accessibilityDescription: nil
                    )?.withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
                }
                menuItem.submenu = buildMenu(from: subEntries, targets: &targets)
                menu.addItem(menuItem)
            }
        }
        return menu
    }

    // MARK: 封面

    /// 封面加载选项：与旧 WallpaperEditCard 的 KFImage 同源
    /// （768px 降采样、disk 缓存，对齐 LocalImageThumbnailCache 的 SSD 缩略图），
    /// 但走库封面专用缓存 `LibraryCoverImageCache`：
    /// 30 分钟内存过期，且与详情页大图隔离。不走基类 loadImage 管线。
    private static let coverImageOptions: KingfisherOptionsInfo = [
        .processor(DownsamplingImageProcessor(size: CGSize(width: 384, height: 384))),
        .targetCache(LibraryCoverImageCache.imageCache),
        .backgroundDecode,
        .keepCurrentImageWhileLoading,
        .memoryCacheExpiration(.seconds(30 * 60)),
        .retryStrategy(DelayRetryStrategy(maxRetryCount: 1, retryInterval: .seconds(0.5)))
    ]

    /// 竖图卡片的模糊填充底：封面在竖图上改成 fit（完整显示）后，两侧露出的空白
    /// 由同一张图的模糊副本铺满，观感对齐壁纸详情页；横图这一层隐藏。
    private let coverBackdropView: ExploreGridCoverImageView = {
        let view = ExploreGridCoverImageView()
        view.wantsLayer = true
        view.alphaValue = 0.54
        view.preferredContentsGravity = .resizeAspectFill
        view.isHidden = true
        return view
    }()

    /// 竖图卡片完整显示原图 + 两侧模糊底。
    ///
    /// 只有**本地封面**（原图 / 本地缩略图，都保比例）才走 fit —— 远程站点 thumb
    /// 是横裁中心图，fit 出来只是更小的一条，还不如维持铺满裁切。
    private func applyPortraitCoverLayout(for model: LibraryWallpaperCellModel) {
        let isPortrait = model.wallpaper.dimensionY > model.wallpaper.dimensionX
        let hasLocalCover: Bool = {
            guard let local = model.localFileURL, local.isFileURL else { return false }
            return LocalImageThumbnailCache.isRasterImageFile(local)
        }()
        let useFittedCover = isPortrait && hasLocalCover

        setCoverContentsGravity(useFittedCover ? .resizeAspect : .resizeAspectFill)
        let fill = useFittedCover && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        coverBackdropView.isHidden = !fill
        coverBackdropView.image = fill ? LibraryCoverImageCache.blurredSnapshot(forKey: backdropKey(model)) : nil
        if fill, coverBackdropView.image == nil, backdropTask == nil, let image = coverImageView.image {
            updateBackdrop(with: image, model: model)
        }
    }

    private func backdropKey(_ model: LibraryWallpaperCellModel) -> String {
        model.wallpaper.id + "|" + (model.localFileURL?.path ?? "")
    }

    private func updateBackdrop(with image: NSImage, model: LibraryWallpaperCellModel) {
        guard !coverBackdropView.isHidden else { return }
        let key = backdropKey(model)
        if let cached = LibraryCoverImageCache.blurredSnapshot(forKey: key) {
            coverBackdropView.image = cached
            return
        }
        backdropTask?.cancel()
        let generation = coverLoadGeneration
        backdropTask = Task { @MainActor [weak self, weak image] in
            guard !Task.isCancelled, let image, self?.coverImageView.image === image else { return }
            let blurred = await LibraryCoverImageCache.backdrop(for: image, key: key)
            guard !Task.isCancelled, let self else { return }
            self.backdropTask = nil
            guard let blurred, let current = self.currentModel, self.backdropKey(current) == key,
                  self.coverLoadGeneration == generation, self.coverImageView.image === image,
                  current.isCardTransitionAllowed?() != false, !self.coverBackdropView.isHidden else { return }
            self.coverBackdropView.image = blurred
        }
    }

    /// 封面候选（与旧 WallpaperEditCard.resolvedThumbURL 同源）：
    /// SSD 列表缩略图 > 站点 thumb。两者都存在时本地优先，失败自动回退另一张。
    private func loadCoverImages(model: LibraryWallpaperCellModel) {
        let remote = model.wallpaper.thumbURL ?? model.wallpaper.smallThumbURL
        guard let local = model.localFileURL, LocalImageThumbnailCache.isRasterImageFile(local) else {
            loadCoverCandidates([remote].compactMap { $0 }, model: model)
            return
        }
        // 已有内存快照时不争用滚动帧；无图时立即在后台查询 SSD。只查一次，结果复用于生成决策。
        if coverImageView.image != nil, LibraryScrollHoverGate.shared.isScrolling {
            if let token = localThumbIdleToken { LibraryScrollHoverGate.shared.cancelIdleWork(token: token) }
            let token = UUID()
            localThumbIdleToken = token
            LibraryScrollHoverGate.shared.runWhenIdle(token: token) { [weak self] in
                guard let self, self.localThumbIdleToken == token, let current = self.currentModel else { return }
                self.localThumbIdleToken = nil
                self.loadCoverImages(model: current)
            }
            return
        }
        coverProbeTask?.cancel()
        let generation = coverLoadGeneration
        let id = model.wallpaper.id
        coverProbeTask = Task { @MainActor [weak self] in
            let cached = await LocalImageThumbnailCache.shared.checkedListThumbnail(forLocalFile: local)
            guard !Task.isCancelled, let self else { return }
            self.coverProbeTask = nil
            guard self.coverLoadGeneration == generation, let current = self.currentModel,
                  current.wallpaper.id == id, current.localFileURL == local,
                  current.isCardTransitionAllowed?() != false else { return }
            var candidates = [cached ?? local]
            if let remote, !candidates.contains(remote) { candidates.append(remote) }
            self.loadCoverCandidates(candidates, model: current)
            if cached == nil { self.ensureLocalListThumbnail(model: current) }
        }
    }

    private func loadCoverCandidates(_ candidates: [URL], model: LibraryWallpaperCellModel) {
        guard currentModel?.wallpaper.id == model.wallpaper.id else { return }
        let sourceKey = candidates.first?.absoluteString ?? "<empty>"
        guard sourceKey != coverSourceKey else { return }
        if sourceKey != coverRetrySourceKey {
            coverRetryTask?.cancel()
            coverRetryCount = 0
            coverRetrySourceKey = sourceKey
        }

        coverSourceKey = sourceKey
        coverLoadGeneration &+= 1
        let generation = coverLoadGeneration
        coverImageView.kf.cancelDownloadTask()
        loadCoverCandidate(
            at: 0,
            candidates: candidates,
            model: model,
            generation: generation
        )
    }

    /// 依次尝试候选：失败（文件缺失/下载失败）落到下一个；全部失败才留空。
    private func loadCoverCandidate(
        at index: Int,
        candidates: [URL],
        model: LibraryWallpaperCellModel,
        generation: Int
    ) {
        guard index < candidates.count, currentModel?.wallpaper.id == model.wallpaper.id else {
            if index == 0 {
                // 无任何候选：保留现有图，避免详情返回或后台刷新时出现黑闪。
                coverSourceKey = nil
            } else if coverLoadGeneration == generation {
                retryCoverAfterFailure(model: model)
            }
            return
        }
        // 网格重建后的新 cell 封面从 nil 起步：先同步回填快照再走异步加载，
        // 详情返回/整表 reload 时不出现空白闪烁。
        if coverImageView.image == nil {
            coverImageView.image = LibraryCoverImageCache.snapshot(forKey: model.wallpaper.id)
            recordDisplayedCardTransitionImage(coverImageView.image, itemID: model.wallpaper.id)
        }
        let wasEmpty = coverImageView.image == nil
        coverImageView.kf.setImage(
            with: candidates[index],
            options: Self.coverImageOptions + [.transition(.none)],
            completionHandler: { [weak self] result in
                switch result {
                case .success(let value):
                    LibraryCoverImageCache.storeSnapshot(value.image, forKey: model.wallpaper.id)
                    guard let self, self.coverLoadGeneration == generation,
                          self.currentModel?.wallpaper.id == model.wallpaper.id,
                          self.coverImageView.image === value.image else { return }
                    self.recordDisplayedCardTransitionImage(value.image, itemID: model.wallpaper.id)
                    revealNewLibraryCover(self.coverImageView, wasEmpty: wasEmpty, cacheType: value.cacheType)
                    self.updateBackdrop(with: value.image, model: model)
                    self.coverRetryTask?.cancel()
                    self.coverRetryTask = nil
                case .failure:
                    guard let self,
                          self.coverLoadGeneration == generation,
                          self.currentModel?.wallpaper.id == model.wallpaper.id else { return }
                    self.loadCoverCandidate(
                        at: index + 1,
                        candidates: candidates,
                        model: model,
                        generation: generation
                    )
                }
            }
        )
    }

    private func retryCoverAfterFailure(model: LibraryWallpaperCellModel) {
        guard coverRetryCount < 2 else { return }
        coverRetryCount += 1
        let generation = coverLoadGeneration
        let delay = coverRetryCount == 1 ? 1.0 : 3.0
        coverRetryTask?.cancel()
        coverRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self,
                  self.coverLoadGeneration == generation,
                  self.currentModel?.wallpaper.id == model.wallpaper.id else { return }
            self.coverSourceKey = nil
            self.loadCoverImages(model: model)
        }
    }

    /// 仅接收已确认缺少 SSD 列表图的本地静图。生成端在异步队列内再防一次并发写入。
    private func ensureLocalListThumbnail(model: LibraryWallpaperCellModel) {
        guard let local = model.localFileURL,
              local.isFileURL,
              LocalImageThumbnailCache.isRasterImageFile(local) else { return }
        guard currentModel?.wallpaper.id == model.wallpaper.id else { return }

        if let token = localThumbIdleToken {
            LibraryScrollHoverGate.shared.cancelIdleWork(token: token)
            localThumbIdleToken = nil
        }

        // 滚动中不生成：滚停后再写 SSD
        guard !LibraryScrollHoverGate.shared.isScrolling else {
            let token = UUID()
            localThumbIdleToken = token
            LibraryScrollHoverGate.shared.runWhenIdle(token: token) { [weak self] in
                guard let self, self.localThumbIdleToken == token else { return }
                self.localThumbIdleToken = nil
                self.startLocalThumbnailTask(local: local, wallpaperID: model.wallpaper.id)
            }
            return
        }
        startLocalThumbnailTask(local: local, wallpaperID: model.wallpaper.id)
    }

    private func startLocalThumbnailTask(local: URL, wallpaperID: String) {
        localThumbEnsureTask?.cancel()
        localThumbEnsureTask = Task { [weak self] in
            guard !LibraryScrollHoverGate.shared.isScrolling else { return }
            guard let thumb = await LocalImageThumbnailCache.shared.ensureThumbnail(forLocalFile: local) else {
                return
            }
            guard !Task.isCancelled else { return }
            guard let self, let model = self.currentModel,
                  model.wallpaper.id == wallpaperID, model.localFileURL == local,
                  model.isCardTransitionAllowed?() != false else { return }
            // SSD 小图就绪：替换（失败保持现有封面不动）
            self.loadCoverCandidates([thumb], model: model)
        }
    }

    private func compactNumber(_ number: Int) -> String {
        if number >= 1_000_000 {
            return String(format: "%.1fM", Double(number) / 1_000_000)
        } else if number >= 1_000 {
            return String(format: "%.1fK", Double(number) / 1_000)
        }
        return String(number)
    }
}

/// 信息栏右侧统计项（SF icon + monospaced 数字）
final class LibraryStatLabelView: NSView {
    private let iconView: NSImageView = {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        return view
    }()

    private let label: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        label.textColor = NSColor.white.withAlphaComponent(0.7)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        return label
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(iconView)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var preferredSize: CGSize {
        guard !label.stringValue.isEmpty else { return .zero }
        let textSize = label.fittingSize
        return CGSize(width: ceil(12 + 4 + textSize.width), height: max(14, textSize.height))
    }

    func configure(icon: String, value: String, tint: NSColor, textColor: NSColor = NSColor.white.withAlphaComponent(0.7)) {
        label.stringValue = value
        label.textColor = textColor
        iconView.image = NSImage(
            systemSymbolName: icon,
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 10, weight: .bold))
        iconView.contentTintColor = tint
        isHidden = value.isEmpty
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0, !isHidden else { return }
        iconView.frame = CGRect(x: 0, y: floor((bounds.height - 11) / 2), width: 12, height: 11)
        let textSize = label.fittingSize
        label.frame = CGRect(
            x: iconView.frame.maxX + 4,
            y: floor((bounds.height - textSize.height) / 2),
            width: max(0, bounds.width - iconView.frame.maxX - 4),
            height: max(textSize.height, 1)
        ).integral
    }
}

// MARK: - 媒体卡 Cell

/// 还原 MediaVideoCard 视觉，GIF hover 播放走 ExploreGridItem 覆盖播放管线
/// （中间帧起播 + 与静态封面同比例 aspect-fill）。
final class LibraryMediaGridCell: ExploreGridItem {
    static let newReuseIdentifier = NSUserInterfaceItemIdentifier("LibraryMediaGridCell")
    override class var gridReuseIdentifier: NSUserInterfaceItemIdentifier { newReuseIdentifier }

    private enum Layout {
        static let infoBarHeight = LibraryGridCellMetrics.infoBarHeight
        static let cornerRadius = LibraryGridCellMetrics.cornerRadius
        static let overlayPadding: CGFloat = 12
        static let horizontalPadding: CGFloat = 14
    }

    private static let videoExtensions: Set<String> = ["mp4", "mov", "webm", "m4v", "mkv"]

    private var currentModel: LibraryMediaCellModel?
    private var menuActionTargets: [LibraryMenuActionTarget] = []

    /// 异步解析出的更清晰列表封面（视频抽帧 / SSD 静图小图 / scene bake 帧）
    private var resolvedThumbnailURL: URL?
    private var thumbnailRefreshTask: Task<Void, Never>?
    private var thumbnailIdleToken: UUID?
    private var isThumbnailWorkSuspended = false
    private var backdropTask: Task<Void, Never>?
    private var metadataVisible = false

    // hover GIF
    private var hoverGIFFetchTask: Task<Void, Never>?
    private var resolvedGIFURL: URL?
    private var resolvedGIFItemID: String?
    private var resolvedGIFData: Data?
    /// `.equatable()` 旧卡片不会在数据未变时重挂 KFImage；AppKit cell
    /// 需要自己保持封面源，避免详情返回时静态封面短暂消失。
    private var coverSourceKey: String?
    private var coverLoadGeneration = 0
    private var shouldRestoreHoverAfterConfigure = false
    private let idleHoverToken = UUID()
    private var coverRetryCount = 0
    private var coverRetrySourceKey: String?
    private var coverRetryTask: Task<Void, Never>?

    private let bottomBar: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = LibraryGridCellMetrics.cardBackground.cgColor
        return view
    }()

    private let titleLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = NSColor.white.withAlphaComponent(0.9)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        return label
    }()

    /// 竖图卡片的模糊填充底：封面在竖图上改成 fit（完整显示）后，两侧露出的空白
    /// 由同一张图的模糊副本铺满，观感与壁纸卡片一致；横图与方图隐藏。
    private let coverBackdropView: ExploreGridCoverImageView = {
        let view = ExploreGridCoverImageView()
        view.wantsLayer = true
        view.alphaValue = 0.54
        view.preferredContentsGravity = .resizeAspectFill
        view.isHidden = true
        return view
    }()

    private let subtitleBadge = LibraryCapsuleBadgeView()
    private let trailingBadge = LibraryCapsuleBadgeView()
    private let checkboxView = LibraryEditCheckboxView()
    private let selectionMask: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.3).cgColor
        return view
    }()
    private let currentBadge = LibraryCurrentWallpaperBadgeView()

    override var hoverScaleFactor: CGFloat { 1.0 }
    override var shouldAnimateScaleOnHover: Bool { false }
    override var shouldAnimateCoverZoomOnHover: Bool { true }
    override var extraCoverZoomViews: [NSView] { [coverBackdropView] }
    override var shouldAnimateBorderOnHover: Bool { true }
    override var usesGIFOverlay: Bool { true }
    override var allowsHoverInteraction: Bool { currentModel?.isEditing != true }

    override var cardTransitionItemID: String? {
        guard let model = currentModel, !model.isEditing,
              model.isCardTransitionAllowed?() != false else { return nil }
        return model.mediaItem.id
    }

    override func cardTransitionSnapshot(for itemID: String) -> (image: NSImage, anchor: CardTransitionAnchor, window: NSWindow)? {
        guard libraryCardTransitionCoverIsUnfiltered(self) else { return nil }
        return super.cardTransitionSnapshot(for: itemID)
    }

    override func applyTheme(isLightMode: Bool) {
        containerView.layer?.backgroundColor = LibraryGridCellMetrics.cardBackground.cgColor
        setNormalBorder(
            width: 1,
            color: isLightMode ? NSColor.black.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.08)
        )
        bottomBar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.76).cgColor
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.9)
    }

    override func setupContentLayout() {
        containerView.layer?.backgroundColor = LibraryGridCellMetrics.cardBackground(isLightMode: ArcBackgroundSettings.shared.isLightMode).cgColor
        contentView.layer?.backgroundColor = NSColor.clear.cgColor
        setCardCornerRadius(Layout.cornerRadius)
        setNormalBorder(width: 1, color: NSColor.white.withAlphaComponent(0.08))

        contentView.addSubview(bottomBar)
        bottomBar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.76).cgColor
        bottomBar.addSubview(titleLabel)

        // 竖图卡片的模糊填充底必须在 coverImageView 之下（封面 fit 后两侧露底），
        // 同在 coverClipView 内随封面同步缩放。
        coverClipView.addSubview(coverBackdropView, positioned: .below, relativeTo: coverImageView)

        contentView.addSubview(subtitleBadge)
        contentView.addSubview(trailingBadge)
        contentView.addSubview(checkboxView)
        contentView.addSubview(selectionMask)
        contentView.addSubview(currentBadge)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // selector 版观察者：观察者是 self（cell 复用生命周期），无需保存 token
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sceneBakeThumbnailDidUpdate(_:)),
            name: .sceneOfflineBakeThumbnailDidUpdate,
            object: nil
        )
        NotificationCenter.default.addObserver(self,
            selector: #selector(libraryThumbnailsDidChange(_:)), name: .libraryMediaThumbnailsDidChange, object: nil)
        NotificationCenter.default.addObserver(self,
            selector: #selector(suspendThumbnailWork(_:)), name: .libraryMediaThumbnailWorkDidSuspend, object: nil)
        NotificationCenter.default.addObserver(self,
            selector: #selector(resumeThumbnailWork(_:)), name: .libraryMediaThumbnailWorkDidResume, object: nil)
    }

    @objc private func suspendThumbnailWork(_ notification: Notification) {
        if notification.userInfo?["untilVisible"] as? Bool == true { isThumbnailWorkSuspended = true }
        thumbnailRefreshTask?.cancel()
        thumbnailRefreshTask = nil
        if let token = thumbnailIdleToken {
            LibraryScrollHoverGate.shared.cancelIdleWork(token: token)
            thumbnailIdleToken = nil
        }
    }

    @objc private func resumeThumbnailWork(_ notification: Notification) {
        isThumbnailWorkSuspended = false
        if currentModel != nil { scheduleThumbnailRefresh() }
    }

    /// 后台一批结果只更新对应的可见 cell，不推动 SwiftUI 重新 map/filter 全库。
    @objc private func libraryThumbnailsDidChange(_ notification: Notification) {
        guard !isThumbnailWorkSuspended, let model = currentModel,
              let itemIDs = notification.userInfo?["itemIDs"] as? [String],
              itemIDs.contains(model.itemID) else { return }
        if let resolved = LibraryMediaThumbnailCache.shared.cachedResolution(
            for: model.mediaItem, localFileURL: model.localFileURL), let url = resolved.thumbnailURL {
            applyResolvedThumbnail(url)
            if isHovered { startHoverGIFPlaybackIfNeeded() }
        } else {
            scheduleThumbnailRefresh()
        }
    }

    @objc private func sceneBakeThumbnailDidUpdate(_ notification: Notification) {
        guard let updatedItemID = notification.object as? String,
              let model = currentModel,
              updatedItemID == model.itemID else { return }
        // 同 path 的 list_*.jpg / scene_bake_*.jpg 可能仍吃旧内存图：清缓存强制重载
        resolvedThumbnailURL = nil
        coverSourceKey = nil
        backdropTask?.cancel()
        backdropTask = nil
        coverBackdropView.image = nil
        coverBackdropView.isHidden = true
        setCoverContentsGravity(.resizeAspectFill)
        // 媒体封面走库专用缓存（targetCache），重烘焙后必须连同默认缓存一起清，
        // 否则 30 分钟内存过期前会一直命中旧帧。
        let caches = [KingfisherManager.shared.cache, LibraryCoverImageCache.imageCache]
        let processorIdentifier = GIFAwareMiddleFrameImageProcessor(
            targetSize: CGSize(width: 384, height: 384),
            scaleFactor: 2
        ).identifier
        let cacheKeys = [
            model.initialThumbnailURL?.cacheKey,
            (notification.userInfo?["thumbnailURL"] as? URL)?.cacheKey
        ].compactMap { $0 }
        for cache in caches {
            for key in Set(cacheKeys) {
                cache.removeImage(forKey: key)
                cache.removeImage(forKey: key, processorIdentifier: processorIdentifier)
            }
        }
        guard !isThumbnailWorkSuspended else { return }
        if let newURL = notification.userInfo?["thumbnailURL"] as? URL {
            resolvedThumbnailURL = newURL
            loadCoverImages(preferredURL: newURL, model: model)
        } else {
            loadCoverImages(preferredURL: nil, model: model)
            scheduleThumbnailRefresh()
        }
    }

    deinit {
        MainActor.assumeIsolated {
            NotificationCenter.default.removeObserver(self)
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        if let id = currentModel?.mediaItem.id { WallpaperTransitionImageLoader.cancelPrewarm(itemID: id) }
        currentModel = nil
        titleLabel.stringValue = ""
        coverImageView.kf.cancelDownloadTask()
        coverRetryTask?.cancel()
        coverRetryTask = nil
        backdropTask?.cancel()
        backdropTask = nil
        coverBackdropView.image = nil
        coverBackdropView.isHidden = true
        setCoverContentsGravity(.resizeAspectFill)
        coverImageView.layer?.removeAnimation(forKey: "library.cover.reveal")
        updateMetadataVisibility()
        coverSourceKey = nil
        coverLoadGeneration &+= 1
        coverRetryCount = 0
        coverRetrySourceKey = nil
        resolvedThumbnailURL = nil
        thumbnailRefreshTask?.cancel()
        thumbnailRefreshTask = nil
        if let token = thumbnailIdleToken {
            LibraryScrollHoverGate.shared.cancelIdleWork(token: token)
            thumbnailIdleToken = nil
        }
        teardownHoverGIFPlayback()
        resolvedGIFURL = nil
        resolvedGIFItemID = nil
        resolvedGIFData = nil
        menuActionTargets.removeAll()
        subtitleBadge.configure(text: nil)
        trailingBadge.configure(text: nil)
        checkboxView.isHidden = true
        selectionMask.isHidden = true
        currentBadge.layer?.removeAnimation(forKey: "library.badgeLift")
        currentBadge.isHidden = true
    }

    override func configure(with item: Any, isFavorite: Bool) {
        guard let model = item as? LibraryMediaCellModel else { return }
        let isDifferentItem = currentModel?.itemID != model.itemID || currentModel?.mediaItem.id != model.mediaItem.id
        let localURLChanged = currentModel?.localFileURL != model.localFileURL
        if isDifferentItem {
            if let id = currentModel?.mediaItem.id { WallpaperTransitionImageLoader.cancelPrewarm(itemID: id) }
            // 复用时不能把旧卡的 hover 直接带给新项目；滚动中的 hover
            // 由 coordinator 在滚停后根据真实鼠标位置统一恢复。
            shouldRestoreHoverAfterConfigure = isHovered
            clearHover(animated: false)
            coverImageView.kf.cancelDownloadTask()
            coverRetryTask?.cancel()
            coverRetryTask = nil
            backdropTask?.cancel()
            backdropTask = nil
            coverBackdropView.image = nil
            coverBackdropView.isHidden = true
            setCoverContentsGravity(.resizeAspectFill)
            coverSourceKey = nil
            coverLoadGeneration &+= 1
            coverRetryCount = 0
            coverRetrySourceKey = nil
            coverImageView.image = LibraryCoverImageCache.snapshot(forKey: model.itemID)
            recordDisplayedCardTransitionImage(coverImageView.image, itemID: model.mediaItem.id)
            thumbnailRefreshTask?.cancel()
            thumbnailRefreshTask = nil
            if let token = thumbnailIdleToken {
                LibraryScrollHoverGate.shared.cancelIdleWork(token: token)
                thumbnailIdleToken = nil
            }
            teardownHoverGIFPlayback()
            resolvedGIFURL = nil
            resolvedGIFItemID = nil
            resolvedGIFData = nil
            resolvedThumbnailURL = nil
        } else if localURLChanged {
            coverImageView.kf.cancelDownloadTask()
            coverRetryTask?.cancel()
            coverRetryTask = nil
            coverSourceKey = nil
            coverLoadGeneration &+= 1
            coverRetryCount = 0
            coverRetrySourceKey = nil
            thumbnailRefreshTask?.cancel()
            thumbnailRefreshTask = nil
            if let token = thumbnailIdleToken {
                LibraryScrollHoverGate.shared.cancelIdleWork(token: token)
                thumbnailIdleToken = nil
            }
            teardownHoverGIFPlayback()
            resolvedGIFURL = nil
            resolvedGIFItemID = nil
            resolvedGIFData = nil
            resolvedThumbnailURL = nil
        }
        currentModel = model

        titleLabel.stringValue = model.mediaItem.displayTitle
        subtitleBadge.configure(text: model.mediaItem.subtitle)
        let showTrailing = !model.badgeText.isEmpty && model.badgeText != model.mediaItem.subtitle
        trailingBadge.configure(text: showTrailing ? model.badgeText : nil)
        applyTheme(isLightMode: ArcBackgroundSettings.shared.isLightMode)
        view.setAccessibilityLabel([titleLabel.stringValue, model.mediaItem.subtitle,
            showTrailing ? model.badgeText : nil]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))

        checkboxView.configure(isSelected: model.isSelected, accent: model.accent)
        checkboxView.isHidden = !model.isEditing
        selectionMask.isHidden = !(model.isEditing && model.isSelected)
        if !model.isEditing, model.isCurrentWallpaper {
            currentBadge.configure(text: t("wallpaper.currentlyActive"))
            currentBadge.isHidden = false
        } else {
            currentBadge.isHidden = true
        }

        applyPortraitCoverLayout(for: model, image: coverImageView.image)
        loadCoverImages(preferredURL: resolvedThumbnailURL, model: model)
        scheduleThumbnailRefresh()

        if containerView.bounds.width > 0, containerView.bounds.height > 0 {
            layoutContentFrames()
        } else {
            view.needsLayout = true
            containerView.needsLayout = true
            contentView.needsLayout = true
        }

        if model.isEditing {
            clearHover(animated: false)
            shouldRestoreHoverAfterConfigure = false
        } else if shouldRestoreHoverAfterConfigure {
            shouldRestoreHoverAfterConfigure = false
            _ = updateHoverStateFromCurrentMouseLocation(animated: false)
        }
        updateMetadataVisibility()
    }

    override func libraryFocusDidChange() { updateMetadataVisibility(animated: true) }

    private func updateMetadataVisibility(animated: Bool = false) {
        let editing = currentModel?.isEditing == true
        let show = currentModel != nil && (isHovered || hasLibraryFocus || editing)
        let animate = animated && view.window != nil && !editing && metadataVisible != show
        let duration = show ? 0.145 : 0.105
        metadataVisible = show
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for v: NSView in [bottomBar, subtitleBadge, trailingBadge] {
            let target: CGFloat = show && (v === bottomBar || !editing) ? 1 : 0
            let opacity = v.layer?.presentation()?.opacity ?? Float(v.alphaValue)
            v.layer?.removeAnimation(forKey: "library.metadata")
            v.alphaValue = target
            if animate {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = opacity
                fade.toValue = target
                fade.duration = duration
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                v.layer?.add(fade, forKey: "library.metadata")
            }
        }
        let oldY = currentBadge.layer?.presentation()?.position.y ?? currentBadge.layer?.position.y
        currentBadge.layer?.removeAnimation(forKey: "library.badgeLift")
        currentBadge.frame.origin.y = Layout.overlayPadding + (show ? Layout.infoBarHeight : 0)
        if animate, !currentBadge.isHidden, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let layer = currentBadge.layer, let oldY {
            let slide = CABasicAnimation(keyPath: "position.y")
            slide.fromValue = oldY
            slide.toValue = layer.position.y
            slide.duration = duration
            slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(slide, forKey: "library.badgeLift")
        }
    }

    override func layoutContentFrames() {
        let bounds = containerView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        contentView.frame = bounds
        let imageHeight = bounds.height
        layoutCoverFrame(bounds)
        // 暗/亮占位色由 containerView 提供，不能用不透明的前景遮掉竖图底层。
        coverClipView.layer?.backgroundColor = nil
        coverImageView.layer?.backgroundColor = nil

        bottomBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: Layout.infoBarHeight)
        titleLabel.frame = CGRect(
            x: Layout.horizontalPadding,
            y: floor((Layout.infoBarHeight - 16) / 2),
            width: max(40, bounds.width - Layout.horizontalPadding * 2),
            height: 16
        ).integral

        let topEdge = imageHeight
        var nextX = Layout.overlayPadding
        if !subtitleBadge.isHidden {
            let size = subtitleBadge.preferredSize
            if size.width > 0 {
                subtitleBadge.frame = CGRect(
                    x: nextX,
                    y: topEdge - Layout.overlayPadding - size.height,
                    width: size.width,
                    height: size.height
                ).integral
                nextX = subtitleBadge.frame.maxX + 8
            }
        }
        if !trailingBadge.isHidden {
            let size = trailingBadge.preferredSize
            trailingBadge.frame = CGRect(
                x: bounds.width - Layout.overlayPadding - size.width,
                y: topEdge - Layout.overlayPadding - size.height - (nextX > bounds.width - Layout.overlayPadding - size.width ? 24 : 0),
                width: size.width,
                height: size.height
            ).integral
        }

        checkboxView.frame = CGRect(x: Layout.overlayPadding, y: imageHeight - Layout.overlayPadding - 22, width: 22, height: 22)
        selectionMask.frame = bounds
        if !currentBadge.isHidden {
            let size = currentBadge.preferredSize
            currentBadge.frame = CGRect(
                x: Layout.overlayPadding,
                y: (metadataVisible ? Layout.infoBarHeight : 0) + Layout.overlayPadding,
                width: size.width,
                height: size.height
            ).integral
        }
        syncGIFOverlayFrame()
    }

    override func cellMenu(for event: NSEvent) -> NSMenu? {
        guard let model = currentModel else { return nil }
        let entries = model.makeMenuEntries()
        guard !entries.isEmpty else { return nil }
        return LibraryWallpaperGridCell.buildMenu(from: entries, targets: &menuActionTargets)
    }

    // MARK: 封面

    private func backdropKey(_ model: LibraryMediaCellModel) -> String {
        "media|" + model.itemID + "|" + (coverSourceKey ?? model.localFileURL?.path ?? "")
    }

    /// 竖图封面完整显示原图 + 两侧柔和模糊底；1:1 创意工坊方图与横图保持铺满裁切。
    private func applyPortraitCoverLayout(for model: LibraryMediaCellModel, image: NSImage? = nil) {
        let isPortrait = (image ?? coverImageView.image).map { $0.size.height > $0.size.width * 1.05 } ?? false
        setCoverContentsGravity(isPortrait ? .resizeAspect : .resizeAspectFill)
        let fill = isPortrait && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        coverBackdropView.isHidden = !fill
        coverBackdropView.image = fill ? LibraryCoverImageCache.blurredSnapshot(forKey: backdropKey(model)) : nil
        if fill, coverBackdropView.image == nil, backdropTask == nil, let image = image ?? coverImageView.image {
            updateBackdrop(with: image, model: model)
        }
    }

    private func updateBackdrop(with image: NSImage, model: LibraryMediaCellModel) {
        guard !coverBackdropView.isHidden else { return }
        let key = backdropKey(model)
        if let cached = LibraryCoverImageCache.blurredSnapshot(forKey: key) {
            coverBackdropView.image = cached
            return
        }
        backdropTask?.cancel()
        let generation = coverLoadGeneration
        backdropTask = Task { @MainActor [weak self, weak image] in
            guard !Task.isCancelled, let image, self?.coverImageView.image === image else { return }
            let blurred = await LibraryCoverImageCache.backdrop(for: image, key: key)
            guard !Task.isCancelled, let self else { return }
            self.backdropTask = nil
            guard let blurred, let current = self.currentModel, self.backdropKey(current) == key,
                  self.coverLoadGeneration == generation, self.coverImageView.image === image,
                  current.isCardTransitionAllowed?() != false, !self.coverBackdropView.isHidden else { return }
            self.coverBackdropView.image = blurred
        }
    }

    private func loadCoverImages(preferredURL: URL?, model: LibraryMediaCellModel) {
        var rawCandidates: [URL] = []
        for url in [preferredURL, model.initialThumbnailURL, Optional(model.mediaItem.coverImageURL)] {
            guard let url, !rawCandidates.contains(url) else { continue }
            rawCandidates.append(url)
        }
        // 本地 GIF / Workshop preview.gif 兜底：纯 GIF 卡片没有任何静态抽帧时，
        // 静态封面用中间帧（GIFAwareMiddleFrameImageProcessor），不再是空白卡。
        // 存在性走 FileExistenceCache 正负缓存——列表构建时 libraryGridThumbnailURL
        // 已对同一文件 stat 过，此处命中缓存，滚动热路径不新增磁盘 IO。
        if let local = model.localFileURL, local.isFileURL,
           LocalImageThumbnailCache.isGIFFile(local),
           !rawCandidates.contains(local) {
            rawCandidates.append(local)
        }
        // 静态抽帧 / 普通 poster 始终优先。GIF 只能在没有静态候选或所有静态候选
        // 加载失败时接手，避免滚动期间看到 GIF 的中间帧替代正式封面。
        let candidates = rawCandidates.filter { !Self.isGIFStaticFallback($0, model: model) }
            + rawCandidates.filter { Self.isGIFStaticFallback($0, model: model) }
        loadCoverCandidates(candidates, model: model)
    }

    private static func isGIFStaticFallback(_ url: URL, model: LibraryMediaCellModel) -> Bool {
        if MediaItem.urlLooksLikeGIF(url) {
            return true
        }
        let staticImageExtensions: Set<String> = [
            "jpg", "jpeg", "png", "webp", "heic", "heif", "avif", "bmp", "tiff", "tif"
        ]
        if staticImageExtensions.contains(url.pathExtension.lowercased()) {
            return false
        }
        // 有些站点 URL 没有 .gif 后缀；抓取时已有动画元数据时，将原始封面
        // 视作 GIF fallback，不能让它压过本地的静态抽帧。
        guard model.mediaItem.isAnimatedImage == true else { return false }
        return url == model.mediaItem.posterURL
            || url == model.mediaItem.thumbnailURL
            || url == model.mediaItem.coverImageURL
    }

    private func loadCoverCandidates(_ candidates: [URL], model: LibraryMediaCellModel) {
        guard currentModel?.itemID == model.itemID else { return }
        let sourceKey = candidates.first?.absoluteString ?? "<empty>"
        guard sourceKey != coverSourceKey else { return }
        if sourceKey != coverRetrySourceKey {
            coverRetryTask?.cancel()
            coverRetryCount = 0
            coverRetrySourceKey = sourceKey
        }

        coverSourceKey = sourceKey
        coverLoadGeneration &+= 1
        let generation = coverLoadGeneration
        coverImageView.kf.cancelDownloadTask()
        loadCoverCandidate(
            at: 0,
            candidates: candidates,
            model: model,
            generation: generation
        )
    }

    /// 与旧 MediaVideoCard 的 KFImage 同源：512 固定降采样直连加载。
    /// GIF 候选（本地 .gif / preview.gif / 站点动图）用中间帧处理器避免黑色开场帧；
    /// 其余（视频抽帧 jpg / SSD 小图 / 普通远端图）走原版 Downsampling。
    /// 失败自动落到下一个候选；全部失败才留空。
    private func loadCoverCandidate(
        at index: Int,
        candidates: [URL],
        model: LibraryMediaCellModel,
        generation: Int
    ) {
        guard index < candidates.count, currentModel?.itemID == model.itemID else {
            if index == 0 {
                // 保留已有封面，失败时不要在详情返回/后台刷新期间闪成空白。
                coverSourceKey = nil
            } else if coverLoadGeneration == generation {
                retryCoverAfterFailure(model: model)
            }
            return
        }
        // 网格重建后的新 cell 封面从 nil 起步：先同步回填快照再走异步加载。
        if coverImageView.image == nil {
            coverImageView.image = LibraryCoverImageCache.snapshot(forKey: model.itemID)
            recordDisplayedCardTransitionImage(coverImageView.image, itemID: model.mediaItem.id)
        }
        let url = candidates[index]
        // 512pt@2x 的中间帧出图 1024×1024 ≈ 4MB/张会挤爆内存缓存；512px 又实测
        // 偏糊。768px（384pt@2x ≈ 2.3MB/张）配合 256MB 限额，滚动往返不重载。
        let target = CGSize(width: 384, height: 384)
        // 处理器会按数据格式分流，普通图片仍走 Downsampling；GIF 不论 URL
        // 是否带 .gif 后缀都取中间帧，保证默认静态封面不是首帧黑图。
        let processor: ImageProcessor = GIFAwareMiddleFrameImageProcessor(
            targetSize: target,
            scaleFactor: 2
        )
        let wasEmpty = coverImageView.image == nil
        coverImageView.kf.setImage(
            with: url,
            options: [
                .processor(processor),
                .targetCache(LibraryCoverImageCache.imageCache),
                .backgroundDecode,
                .keepCurrentImageWhileLoading,
                .memoryCacheExpiration(.seconds(30 * 60)),
                .transition(.none),
                .retryStrategy(DelayRetryStrategy(maxRetryCount: 1, retryInterval: .seconds(0.5)))
            ],
            completionHandler: { [weak self] result in
                switch result {
                case .success(let value):
                    LibraryCoverImageCache.storeSnapshot(value.image, forKey: model.itemID)
                    guard let self, self.coverLoadGeneration == generation,
                          self.currentModel?.itemID == model.itemID,
                          self.currentModel?.mediaItem.id == model.mediaItem.id,
                          self.coverImageView.image === value.image else { return }
                    self.recordDisplayedCardTransitionImage(value.image, itemID: model.mediaItem.id)
                    revealNewLibraryCover(self.coverImageView, wasEmpty: wasEmpty, cacheType: value.cacheType)
                    self.applyPortraitCoverLayout(for: model, image: value.image)
                    self.coverRetryTask?.cancel()
                    self.coverRetryTask = nil
                case .failure:
                    guard let self,
                          self.coverLoadGeneration == generation,
                          self.currentModel?.itemID == model.itemID else { return }
                    self.loadCoverCandidate(
                        at: index + 1,
                        candidates: candidates,
                        model: model,
                        generation: generation
                    )
                }
            }
        )
    }

    private func retryCoverAfterFailure(model: LibraryMediaCellModel) {
        guard coverRetryCount < 2 else { return }
        coverRetryCount += 1
        let generation = coverLoadGeneration
        let delay = coverRetryCount == 1 ? 1.0 : 3.0
        coverRetryTask?.cancel()
        coverRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self,
                  self.coverLoadGeneration == generation,
                  self.currentModel?.itemID == model.itemID else { return }
            self.coverSourceKey = nil
            self.loadCoverImages(preferredURL: self.resolvedThumbnailURL, model: model)
        }
    }

    // MARK: hover GIF

    override func hoverStateDidChange(_ hovering: Bool) {
        updateMetadataVisibility(animated: true)
        LibraryScrollHoverGate.shared.cancelIdleWork(token: idleHoverToken)
        if !hovering, let id = currentModel?.mediaItem.id {
            WallpaperTransitionImageLoader.cancelPrewarm(itemID: id)
        }
        guard !LibraryScrollHoverGate.shared.isScrolling else {
            if !hovering {
                teardownHoverGIFPlayback()
            } else if let id = currentModel?.itemID {
                LibraryScrollHoverGate.shared.runWhenIdle(token: idleHoverToken) { [weak self] in
                    guard let self, self.currentModel?.itemID == id, self.isHovered,
                          self.view.window != nil, self.currentModel?.isEditing == false,
                          self.currentModel?.isCardTransitionAllowed?() != false,
                          self.updateHoverStateFromCurrentMouseLocation(animated: false) else { return }
                    self.hoverStateDidChange(true)
                }
            }
            return
        }
        if hovering {
            if let model = currentModel, model.isCardTransitionAllowed?() != false,
               let window = view.window, let content = window.contentView {
                WallpaperTransitionImageLoader.prewarmMedia(item: model.mediaItem, viewportSize: content.bounds.size,
                                                            displayScale: window.backingScaleFactor)
            }
            startHoverGIFPlaybackIfNeeded()
        } else {
            teardownHoverGIFPlayback()
        }
    }

    /// 动画源候选：本地 gif > workshop preview.gif > 列表缩略图 gif；
    /// 与旧 MediaVideoCard.animatedGIFSourceURL 同一优先级。
    private var animatedGIFCandidates: [URL] {
        guard let model = currentModel else { return [] }
        var urls: [URL] = []
        var seen = Set<String>()

        func append(_ url: URL?) {
            guard let url else { return }
            guard seen.insert(url.absoluteString).inserted else { return }
            urls.append(url)
        }

        if let local = model.localFileURL, LocalImageThumbnailCache.isGIFFile(local) {
            append(local)
        }
        append(LibraryMediaThumbnailCache.shared.cachedResolution(
            for: model.mediaItem, localFileURL: model.localFileURL)?.localGIFURL)
        // 与旧 MediaVideoCard.animatedProbeCandidates 对齐：不能只探测当前列表
        // 封面，否则本地静态抽帧存在时会漏掉 MediaItem.posterURL 里的真实 GIF。
        for candidate in [
            resolvedThumbnailURL,
            model.initialThumbnailURL,
            model.mediaItem.posterURL,
            model.mediaItem.thumbnailURL,
            model.mediaItem.coverImageURL
        ] {
            guard let candidate else { continue }
            let path = candidate.standardizedFileURL.path
            let isGeneratedStatic = candidate.isFileURL
                && VideoThumbnailCache.isGeneratedStaticImagePath(path)
            if !isGeneratedStatic || LocalImageThumbnailCache.isGIFFile(candidate) {
                append(candidate)
            }
        }
        return urls
    }

    private func startHoverGIFPlaybackIfNeeded() {
        guard !LibraryScrollHoverGate.shared.isScrolling,
              isHovered, view.window != nil,
              let model = currentModel, !model.isEditing, model.isCardTransitionAllowed?() != false else { return }
        let itemID = model.itemID

        if isPlayingGIFOverlay, resolvedGIFItemID == itemID { return }

        let candidates = animatedGIFCandidates
        guard !candidates.isEmpty else { return }
        guard model.shouldProbeAnimatedThumbnail
            || candidates.contains(where: { $0.isFileURL && LocalImageThumbnailCache.isGIFFile($0) })
            || candidates.contains(where: { $0.pathExtension.lowercased() == "gif" }) else {
            return
        }

        if let cachedData = resolvedGIFData, resolvedGIFItemID == itemID {
            hoverGIFFetchTask?.cancel()
            hoverGIFFetchTask = Task { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      !LibraryScrollHoverGate.shared.isScrolling,
                      self.isHovered,
                      self.currentModel?.itemID == itemID else { return }
                _ = await self.playGIFOverlayAsync(data: cachedData)
            }
            return
        }

        hoverGIFFetchTask?.cancel()
        hoverGIFFetchTask = Task { [weak self] in
            for url in candidates {
                guard !Task.isCancelled,
                      let self,
                      let data = await self.retrieveAnimatedGIFData(from: url) else {
                    continue
                }
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self,
                          self.isHovered,
                          !LibraryScrollHoverGate.shared.isScrolling,
                          self.currentModel?.itemID == itemID else { return }
                    self.resolvedGIFURL = url
                    self.resolvedGIFItemID = itemID
                    self.resolvedGIFData = data
                }
                guard !Task.isCancelled else { return }
                guard !LibraryScrollHoverGate.shared.isScrolling,
                      self.isHovered,
                      self.currentModel?.itemID == itemID else { return }
                _ = await self.playGIFOverlayAsync(data: data)
                return
            }
        }
    }

    private func teardownHoverGIFPlayback() {
        LibraryScrollHoverGate.shared.cancelIdleWork(token: idleHoverToken)
        hoverGIFFetchTask?.cancel()
        hoverGIFFetchTask = nil
        stopGIFOverlayPlayback()
        // hover 结束即释放 GIF 原始数据（大 GIF 可达数十 MB，连续 hover 多卡会累积）；
        // 已探测的 URL 保留，再次 hover 命中 Kingfisher 磁盘缓存
        resolvedGIFData = nil
    }

    // MARK: 列表缩略图异步解析（抽帧 / SSD 小图 / scene bake，对齐 MediaVideoCard.triggerThumbnailIfNeeded）

    private func scheduleThumbnailRefresh() {
        guard !isThumbnailWorkSuspended, let model = currentModel else { return }
        if let token = thumbnailIdleToken {
            LibraryScrollHoverGate.shared.cancelIdleWork(token: token)
            thumbnailIdleToken = nil
        }
        guard !LibraryScrollHoverGate.shared.isScrolling else {
            let token = UUID()
            thumbnailIdleToken = token
            LibraryScrollHoverGate.shared.runWhenIdle(token: token) { [weak self] in
                guard let self, self.thumbnailIdleToken == token else { return }
                self.thumbnailIdleToken = nil
                self.refreshListThumbnailSource(model: model)
            }
            return
        }
        refreshListThumbnailSource(model: model)
    }

    private func applyResolvedThumbnail(_ url: URL) {
        guard let model = currentModel, resolvedThumbnailURL != url else { return }
        if Self.isGIFStaticFallback(url, model: model),
           hasStaticCoverCandidate(model: model),
           !Self.hasLocalGIFSource(model) {
            // 本地确有 GIF 时不再让「不确定的远程无扩展名候选」拦住本地中间帧——
            // 纯 GIF 卡片此前因此默认空白。
            return
        }
        resolvedThumbnailURL = url
        loadCoverImages(preferredURL: url, model: model)
    }

    private func hasStaticCoverCandidate(model: LibraryMediaCellModel) -> Bool {
        [resolvedThumbnailURL, model.initialThumbnailURL, model.mediaItem.coverImageURL]
            .compactMap { $0 }
            .contains { !Self.isGIFStaticFallback($0, model: model) }
    }

    /// 无扩展名的远程 URL（如 Steam preview_url，实为目录形式）内容不确定——
    /// 可能是 GIF 甚至是 MP4。只有确认静态（显式图片扩展名 / 已生成的列表缓存 /
    /// 非 GIF 元数据）才算静态候选；此类 URL 不再阻止本地 GIF 中间帧上封面。
    /// 仅当本地确有 GIF 文件时才需要这个放宽，避免影响纯远程卡片的兜底语义。
    private static func hasLocalGIFSource(_ model: LibraryMediaCellModel) -> Bool {
        guard let local = model.localFileURL, local.isFileURL else { return false }
        if LocalImageThumbnailCache.isGIFFile(local) {
            return true
        }
        // Workshop GIF 已在后台解析；hover/configure 不再同步打开 project.json。
        return LibraryMediaThumbnailCache.shared.cachedResolution(
            for: model.mediaItem, localFileURL: local)?.localGIFURL != nil
    }

    private func refreshListThumbnailSource(model: LibraryMediaCellModel) {
        thumbnailRefreshTask?.cancel()
        thumbnailRefreshTask = Task { [weak self] in
            await self?.refreshListThumbnailSourceStep(model: model)
        }
    }

    private func refreshListThumbnailSourceStep(model: LibraryMediaCellModel) async {
        let resolved = await LibraryMediaThumbnailCache.shared.resolve(
            for: model.mediaItem, localFileURL: model.localFileURL
        )
        guard !Task.isCancelled, currentModel?.itemID == model.itemID,
              currentModel?.localFileURL == model.localFileURL,
              LibraryMediaThumbnailCache.shared.isCurrent(resolved, for: model.mediaItem, localFileURL: model.localFileURL) else { return }
        if let thumbnail = resolved.thumbnailURL { applyResolvedThumbnail(thumbnail) }
        guard !resolved.hasListThumbnail, !LibraryScrollHoverGate.shared.isScrolling,
              let video = resolved.videoURL else { return }
        await applyVideoListThumbnail(for: video, model: model, lookup: resolved)
    }

    /// 缺视频列表帧时才生成；复用/换目录后旧任务不得给新卡片套上旧封面。
    private func applyVideoListThumbnail(for videoURL: URL, model: LibraryMediaCellModel, lookup: LibraryThumbnailResolution) async {
        let videoCache = VideoThumbnailCache.shared
        let thumbnail = await videoCache.listThumbnailJPEGFileURL(forLocalVideo: videoURL)
        guard !Task.isCancelled, currentModel?.itemID == model.itemID,
              currentModel?.localFileURL == model.localFileURL,
              LibraryMediaThumbnailCache.shared.isCurrent(lookup, for: model.mediaItem, localFileURL: model.localFileURL) else { return }
        if let thumbnail {
            applyResolvedThumbnail(thumbnail)
            FileExistenceCache.shared.markExisting(atPath: videoURL.path)
            LibraryMediaThumbnailCache.shared.invalidate(itemID: model.itemID, realtimeIndexChanged: false)
            return
        }
        let poster = await videoCache.posterJPEGFileURL(forLocalVideo: videoURL)
        guard !Task.isCancelled, currentModel?.itemID == model.itemID,
              currentModel?.localFileURL == model.localFileURL,
              LibraryMediaThumbnailCache.shared.isCurrent(lookup, for: model.mediaItem, localFileURL: model.localFileURL) else { return }
        if let poster { applyResolvedThumbnail(poster) }
    }

}

// MARK: - 文件夹卡 Cell

/// 文件夹卡中央 drop 区：浏览态也允许把壁纸/媒体拖入文件夹（协议与旧 SwiftUI dropDestination 一致）
final class LibraryFolderDropView: NSView {
    var onDrop: (([String]) -> Void)?
    var onTargetChanged: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.string])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let acceptsDrop = !LibraryDragPayload.ids(fromPasteboard: sender.draggingPasteboard).isEmpty
        onTargetChanged?(acceptsDrop)
        return acceptsDrop ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onTargetChanged?(false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        onTargetChanged?(false)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !LibraryDragPayload.ids(fromPasteboard: sender.draggingPasteboard).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let ids = LibraryDragPayload.ids(fromPasteboard: sender.draggingPasteboard)
        guard !ids.isEmpty else { return false }
        onDrop?(ids)
        onTargetChanged?(false)
        return true
    }
}

/// 文件夹未加载态的纯流光圆环（零张数提示、不暴露内部拼贴格数）：
/// 仅用 CoreAnimation conic 渐变弧 + 旋转动画，遵循减少动态效果。
private final class LibraryFolderLoadingRingView: NSView {
    private let trackLayer: CAShapeLayer = {
        let layer = CAShapeLayer()
        layer.fillColor = nil
        layer.lineWidth = 2.6
        return layer
    }()

    private let rotatorLayer: CALayer = {
        let layer = CALayer()
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.shadowOffset = .zero
        layer.shadowRadius = 7
        layer.shadowOpacity = 0.55
        return layer
    }()

    private let conicGradientLayer: CAGradientLayer = {
        let layer = CAGradientLayer()
        layer.type = .conic
        layer.startPoint = CGPoint(x: 0.5, y: 0.5)
        layer.endPoint = CGPoint(x: 0.5, y: 1.0)
        layer.locations = [0.0, 0.35, 0.80, 1.0]
        return layer
    }()

    private let arcMaskLayer: CAShapeLayer = {
        let layer = CAShapeLayer()
        layer.fillColor = nil
        layer.strokeColor = NSColor.white.cgColor
        layer.lineWidth = 3.0
        layer.lineCap = .round
        layer.strokeStart = 0.08
        layer.strokeEnd = 0.96
        return layer
    }()

    private var isAnimating = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(trackLayer)
        conicGradientLayer.mask = arcMaskLayer
        rotatorLayer.addSublayer(conicGradientLayer)
        layer?.addSublayer(rotatorLayer)
        applyTheme(isLightMode: ArcBackgroundSettings.shared.isLightMode)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let ringRect = bounds.insetBy(dx: 2, dy: 2)
        let circlePath = CGPath(ellipseIn: ringRect, transform: nil)
        trackLayer.frame = bounds
        trackLayer.path = circlePath
        rotatorLayer.bounds = bounds
        rotatorLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        conicGradientLayer.frame = bounds
        arcMaskLayer.frame = bounds
        arcMaskLayer.path = circlePath
        CATransaction.commit()
    }

    func applyTheme(isLightMode: Bool) {
        if isLightMode {
            trackLayer.strokeColor = NSColor.black.withAlphaComponent(0.08).cgColor
            conicGradientLayer.colors = [
                NSColor.clear.cgColor,
                NSColor(hexString: "0EA5E9").withAlphaComponent(0.22).cgColor,
                NSColor(hexString: "0284C7").withAlphaComponent(0.86).cgColor,
                NSColor(hexString: "0369A1").cgColor
            ]
            rotatorLayer.shadowColor = NSColor(hexString: "0284C7").cgColor
            rotatorLayer.shadowOpacity = 0.24
        } else {
            trackLayer.strokeColor = NSColor.white.withAlphaComponent(0.10).cgColor
            conicGradientLayer.colors = [
                NSColor.clear.cgColor,
                NSColor(hexString: "38BDF8").withAlphaComponent(0.28).cgColor,
                NSColor(hexString: "67E8F9").withAlphaComponent(0.92).cgColor,
                NSColor(hexString: "E0F2FE").cgColor
            ]
            rotatorLayer.shadowColor = NSColor(hexString: "67E8F9").cgColor
            rotatorLayer.shadowOpacity = 0.55
        }
    }

    func setAnimating(_ active: Bool) {
        let shouldAnimate = active && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard shouldAnimate else {
            isAnimating = false
            rotatorLayer.removeAnimation(forKey: "folder.loadingRing.spin")
            return
        }
        if !isAnimating || rotatorLayer.animation(forKey: "folder.loadingRing.spin") == nil {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -CGFloat.pi * 2
            spin.duration = 1.25
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            rotatorLayer.add(spin, forKey: "folder.loadingRing.spin")
        }
        isAnimating = true
    }
}

/// 还原 LibraryFolderCard（方案 A）：全幅无折角 16:9 满铺编排拼贴 + 悬浮左下角原生 NSGlassEffectView 胶囊
/// + 悬停错频视差缩放 + 零张数纯流光圆环加载态 + 加密锁态模糊与重锁按钮
final class LibraryFolderGridCell: ExploreGridItem {
    static let newReuseIdentifier = NSUserInterfaceItemIdentifier("LibraryFolderGridCell")
    override class var gridReuseIdentifier: NSUserInterfaceItemIdentifier { newReuseIdentifier }

    private enum Layout {
        static let cornerRadius = LibraryGridCellMetrics.cornerRadius
        static let bentoGap: CGFloat = 2.5
        static let capsuleHeight: CGFloat = 28
        static let capsuleInset: CGFloat = 10
        static let maxTiles = 3
    }

    private var currentModel: LibraryFolderCellModel?
    private let checkboxView = LibraryEditCheckboxView()
    private var menuActionTargets: [LibraryMenuActionTarget] = []
    private(set) var isDropTarget = false {
        didSet {
            refreshDropVisual()
        }
    }

    /// 拼贴裁剪容器（masksToBounds = true），确保单格悬停视差缩放不越界侵入细暗缝。
    private let bentoTileContainers: [NSView] = (0..<Layout.maxTiles).map { _ in
        let view = NSView()
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        view.layer?.backgroundColor = NSColor(hexString: "20242E").cgColor
        view.isHidden = true
        return view
    }

    /// 拼贴封面视图（最多 3 格：左 62% 主图 + 右 38% 上下双副图）。
    private let bentoImageViews: [ExploreGridCoverImageView] = (0..<Layout.maxTiles).map { _ in
        let view = ExploreGridCoverImageView()
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        view.layer?.contentsGravity = .resizeAspectFill
        view.layer?.minificationFilter = .trilinear
        view.layer?.magnificationFilter = .trilinear
        view.layer?.allowsEdgeAntialiasing = true
        view.isHidden = true
        return view
    }

    /// 布局与悬停状态缓存，防止 viewDidLayout 稳态重复覆盖运行中的弹簧动画。
    private var lastActiveBentoCount = 0
    private var lastBentoLayoutBounds: CGRect = .zero
    private var lastBentoHoverActive = false

    /// 各拼贴槽位当前已加载的 URL key：reload token 变化会高频 reconfigure 可见 cell，
    /// 重复 kf.setImage（即使命中内存缓存也会异步重设图层）是文件夹卡闪动的主因。
    private var previewLoadedKeys: [String?] = [nil, nil, nil]
    private var previewRetryKeys: [String?] = [nil, nil, nil]
    private var previewRetryCounts = [0, 0, 0]
    private var previewRetryTasks: [Task<Void, Never>?] = [nil, nil, nil]
    private var previewTargetSize: CGSize = .zero
    /// 拼贴齐显代数：同一批冷加载全部回齐后一起淡出 loading，避免逐格蹦出。
    /// reconfigure / 复用 / retry 会递增，旧批次的 completion 直接丢弃。
    private var stackRevealGeneration = 0
    /// 本批次还在等 Kingfisher 回调的冷加载槽位。
    private var stackLoadingIndices: Set<Int> = []
    /// 当前是否处于无张数纯流光圆环加载态。
    private var isLoadingCovers = false

    /// 当前是否处于「锁定且未解锁」的模糊展示态
    private var isPreviewBlurred = false {
        didSet {
            guard isPreviewBlurred != oldValue else { return }
            applyPreviewBlurFilters()
            updateCapsuleIcon()
            if isLoadingCovers {
                loadingRingView.isHidden = isPreviewBlurred
                loadingRingView.setAnimating(!isPreviewBlurred)
            }
        }
    }

    /// 加锁未解锁时的拼贴滤镜：高斯模糊 18 + 降饱和/压暗
    /// （对齐旧 SwiftUI `.blur(radius: 18).saturation(0.82).brightness(-0.04)`）。
    /// 每次创建独立 CIFilter，避免多个复用 cell 共享可变滤镜对象。
    private static func makeLockedPreviewFilters() -> [CIFilter]? {
        guard let blur = CIFilter(name: "CIGaussianBlur") else { return nil }
        blur.setValue(18, forKey: kCIInputRadiusKey)
        guard let color = CIFilter(name: "CIColorControls") else { return [blur] }
        color.setValue(0.82, forKey: kCIInputSaturationKey)
        color.setValue(-0.04, forKey: kCIInputBrightnessKey)
        return [blur, color]
    }

    /// 空文件夹或全部加载失败时的克制细线图标
    private let placeholderIconView: NSImageView = {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyDown
        view.contentTintColor = NSColor.white.withAlphaComponent(0.30)
        view.isHidden = true
        return view
    }()

    /// 全幅圆角裁切画布：底色同时充当 2.5pt 拼贴细暗缝。
    private let previewCanvasView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.cornerRadius = Layout.cornerRadius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        view.layer?.backgroundColor = NSColor(hexString: "111319").cgColor
        view.layerUsesCoreImageFilters = true
        return view
    }()

    /// 无张数纯流光圆环加载遮罩（覆盖整卡，彻底隐藏内部拼贴格数与轮廓）
    private let loadingOverlayView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.cornerRadius = Layout.cornerRadius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        view.layer?.backgroundColor = NSColor(hexString: "1A1E28").withAlphaComponent(0.94).cgColor
        view.isHidden = true
        return view
    }()
    private let loadingRingView = LibraryFolderLoadingRingView()

    /// 加密锁态轻遮罩（保留底层 `previewCanvasView` 模糊滤镜透色）
    private let lockOverlayView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.cornerRadius = Layout.cornerRadius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        view.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.16).cgColor
        view.isHidden = true
        return view
    }()

    private let lockBadgeContentView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        return view
    }()
    private lazy var lockBadgeSurfaceView: NSView = Self.makeNativeGlassSurface(
        cornerRadius: 22,
        contentView: lockBadgeContentView,
        fallbackMaterial: .hudWindow
    )
    private let lockBadgeShadowView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.masksToBounds = false
        view.layer?.shadowColor = NSColor.black.cgColor
        view.layer?.shadowOpacity = 0.30
        view.layer?.shadowRadius = 10
        view.layer?.shadowOffset = CGSize(width: 0, height: -3)
        view.isHidden = true
        return view
    }()
    private let lockIconView: NSImageView = {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyDown
        view.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        return view
    }()

    /// 解锁后的「重新锁定」原生液态玻璃圆形按钮
    private let relockContentView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        return view
    }()
    private lazy var relockSurfaceView: NSView = Self.makeNativeGlassSurface(
        cornerRadius: 14,
        contentView: relockContentView,
        fallbackMaterial: .hudWindow
    )
    private let relockButton: NSButton = {
        let button = NSButton(image: NSImage(
            systemSymbolName: "lock.fill",
            accessibilityDescription: nil
        ) ?? NSImage(), target: nil, action: nil)
        button.bezelStyle = .inline
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.backgroundColor = NSColor.clear.cgColor
        button.imageScaling = .scaleProportionallyDown
        button.contentTintColor = NSColor.white.withAlphaComponent(0.90)
        button.image = button.image?.withSymbolConfiguration(
            .init(pointSize: 11, weight: .semibold)
        )
        button.toolTip = t("folder.relock")
        return button
    }()

    private let dropView = LibraryFolderDropView()

    /// 悬浮左下角纯圆角原生 Apple Liquid Glass 胶囊（macOS 26+ `NSGlassEffectView`，零异形遮罩）
    private let titleCapsuleShadowView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.masksToBounds = false
        view.layer?.shadowColor = NSColor.black.cgColor
        view.layer?.shadowOpacity = 0.24
        view.layer?.shadowRadius = 8
        view.layer?.shadowOffset = CGSize(width: 0, height: -2)
        return view
    }()
    private let titleCapsuleContentView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        return view
    }()
    private lazy var titleCapsuleSurfaceView: NSView = Self.makeNativeGlassSurface(
        cornerRadius: Layout.capsuleHeight / 2,
        contentView: titleCapsuleContentView,
        fallbackMaterial: .hudWindow
    )
    private let capsuleIconView: NSImageView = {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyDown
        view.contentTintColor = NSColor.white.withAlphaComponent(0.90)
        return view
    }()
    private let nameLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 12.5, weight: .semibold)
        label.textColor = NSColor.white.withAlphaComponent(0.95)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        return label
    }()
    private let countLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        label.textColor = NSColor.white.withAlphaComponent(0.72)
        label.lineBreakMode = .byClipping
        label.maximumNumberOfLines = 1
        return label
    }()

    /// 统一挂载苹果原生 Liquid Glass（macOS 26+ `NSGlassEffectView`），仅在旧系统回退 `NSVisualEffectView`。
    private static func makeNativeGlassSurface(
        cornerRadius: CGFloat,
        contentView: NSView,
        fallbackMaterial: NSVisualEffectView.Material
    ) -> NSView {
        let darkAppearance = NSAppearance(named: .darkAqua)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: .zero)
            glass.style = .regular
            glass.tintColor = nil
            glass.cornerRadius = cornerRadius
            glass.appearance = darkAppearance
            glass.wantsLayer = true
            glass.contentView = contentView
            return glass
        } else {
            let effect = NSVisualEffectView(frame: .zero)
            effect.material = fallbackMaterial
            effect.blendingMode = .withinWindow
            effect.state = .active
            effect.appearance = darkAppearance
            effect.wantsLayer = true
            effect.layer?.cornerRadius = cornerRadius
            effect.layer?.cornerCurve = .continuous
            effect.layer?.masksToBounds = true
            effect.addSubview(contentView)
            return effect
        }
    }

    override var hoverScaleFactor: CGFloat { 1.0 }
    override var shouldAnimateScaleOnHover: Bool { false }
    override var shouldAnimateBorderOnHover: Bool { true }

    private func updateCapsuleIcon() {
        let symbolName = isPreviewBlurred ? "lock.fill" : "folder.fill"
        capsuleIconView.image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
    }

    override func applyTheme(isLightMode: Bool) {
        let seamColor = (isLightMode ? NSColor(hexString: "F2F4F8") : NSColor(hexString: "111319")).cgColor
        let tileFallbackColor = (isLightMode ? NSColor(hexString: "E5E9F0") : NSColor(hexString: "20242E")).cgColor
        containerView.layer?.backgroundColor = NSColor.clear.cgColor
        coverImageView.layer?.backgroundColor = nil
        previewCanvasView.layer?.backgroundColor = seamColor
        for tile in bentoTileContainers {
            tile.layer?.backgroundColor = tileFallbackColor
        }
        loadingOverlayView.layer?.backgroundColor = (isLightMode
            ? NSColor(hexString: "EFF2F7").withAlphaComponent(0.96)
            : NSColor(hexString: "1A1E28").withAlphaComponent(0.94)).cgColor
        loadingRingView.applyTheme(isLightMode: isLightMode)

        // 封面上的玻璃锁徽章与锁定遮罩始终维持暗色通透玻璃配白图标
        lockOverlayView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.16).cgColor
        lockIconView.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        relockButton.contentTintColor = NSColor.white.withAlphaComponent(0.90)

        // 左下角悬浮玻璃胶囊：玻璃本身不变，文字按背后内容深浅自适应（有封面图用白字，浅色空文件夹用深字）
        let usesLightEmptyBackdrop = isLightMode && (currentModel?.previewURLs.isEmpty ?? true)
        capsuleIconView.contentTintColor = usesLightEmptyBackdrop
            ? NSColor(hexString: "1D2028").withAlphaComponent(0.84)
            : NSColor.white.withAlphaComponent(0.92)
        nameLabel.textColor = usesLightEmptyBackdrop
            ? NSColor(hexString: "16171A").withAlphaComponent(0.95)
            : NSColor.white.withAlphaComponent(0.95)
        countLabel.textColor = usesLightEmptyBackdrop
            ? NSColor(hexString: "4B4F58").withAlphaComponent(0.82)
            : NSColor.white.withAlphaComponent(0.74)
        placeholderIconView.contentTintColor = isLightMode
            ? NSColor.black.withAlphaComponent(0.28)
            : NSColor.white.withAlphaComponent(0.30)
        titleCapsuleShadowView.layer?.shadowOpacity = isLightMode ? 0.16 : 0.24
        refreshDropVisual()
    }

    override func setupContentLayout() {
        containerView.layer?.backgroundColor = NSColor.clear.cgColor
        contentView.layer?.backgroundColor = NSColor.clear.cgColor
        setCardCornerRadius(Layout.cornerRadius)
        setNormalBorder(width: 1, color: NSColor.white.withAlphaComponent(0.08))

        contentView.addSubview(previewCanvasView)
        for index in 0..<Layout.maxTiles {
            let tile = bentoTileContainers[index]
            tile.addSubview(bentoImageViews[index])
            previewCanvasView.addSubview(tile)
        }
        contentView.addSubview(placeholderIconView)

        loadingOverlayView.addSubview(loadingRingView)
        contentView.addSubview(loadingOverlayView)
        contentView.addSubview(lockOverlayView)

        titleCapsuleContentView.addSubview(capsuleIconView)
        titleCapsuleContentView.addSubview(nameLabel)
        titleCapsuleContentView.addSubview(countLabel)
        titleCapsuleShadowView.addSubview(titleCapsuleSurfaceView)
        contentView.addSubview(titleCapsuleShadowView)

        lockBadgeContentView.addSubview(lockIconView)
        lockBadgeShadowView.addSubview(lockBadgeSurfaceView)
        contentView.addSubview(lockBadgeShadowView)

        relockContentView.addSubview(relockButton)
        contentView.addSubview(relockSurfaceView)
        contentView.addSubview(checkboxView)
        contentView.addSubview(dropView)

        relockButton.target = self
        relockButton.action = #selector(relockTapped)

        updateCapsuleIcon()
        lockIconView.image = NSImage(
            systemSymbolName: "lock.fill",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 19, weight: .semibold))
        placeholderIconView.image = NSImage(
            systemSymbolName: "folder",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 22, weight: .regular))
    }

    /// 按当前锁态挂/摘拼贴模糊滤镜
    private func applyPreviewBlurFilters() {
        previewCanvasView.layer?.filters = isPreviewBlurred
            ? Self.makeLockedPreviewFilters()
            : nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        currentModel = nil
        menuActionTargets.removeAll()
        nameLabel.stringValue = ""
        countLabel.stringValue = ""
        countLabel.isHidden = false
        isDropTarget = false
        isLoadingCovers = false
        loadingRingView.setAnimating(false)
        loadingRingView.isHidden = false
        loadingOverlayView.layer?.removeAllAnimations()
        loadingOverlayView.alphaValue = 1
        loadingOverlayView.isHidden = true
        previewCanvasView.alphaValue = 1

        for index in 0..<Layout.maxTiles {
            let tile = bentoTileContainers[index]
            tile.isHidden = true
            let imageView = bentoImageViews[index]
            imageView.layer?.removeAnimation(forKey: "folder.bentoHover")
            imageView.layer?.transform = CATransform3DIdentity
            imageView.kf.cancelDownloadTask()
            imageView.image = nil
            imageView.alphaValue = 1
            imageView.isHidden = true
        }
        lastActiveBentoCount = 0
        lastBentoLayoutBounds = .zero
        lastBentoHoverActive = false
        for index in previewLoadedKeys.indices {
            previewLoadedKeys[index] = nil
            previewRetryKeys[index] = nil
            previewRetryCounts[index] = 0
            previewRetryTasks[index]?.cancel()
            previewRetryTasks[index] = nil
        }
        stackRevealGeneration &+= 1
        stackLoadingIndices.removeAll()
        previewCanvasView.layer?.filters = nil
        previewTargetSize = .zero
        placeholderIconView.isHidden = true
        lockOverlayView.isHidden = true
        lockBadgeShadowView.isHidden = true
        relockSurfaceView.isHidden = true
        isPreviewBlurred = false
        updateCapsuleIcon()
        dropView.onDrop = nil
        dropView.onTargetChanged = nil
    }

    override func configure(with item: Any, isFavorite: Bool) {
        guard let model = item as? LibraryFolderCellModel else { return }
        currentModel = model

        nameLabel.stringValue = model.folder.name
        countLabel.stringValue = "\(model.itemCount)"
        view.setAccessibilityLabel("\(model.folder.name), \(model.itemCount)")
        checkboxView.isHidden = !model.isEditing
        checkboxView.configure(isSelected: model.isSelected,
                               accent: model.folder.collection == .favorites ? LibraryGridAccent.pink : LibraryGridAccent.cyan)

        let isLockedAndHidden = model.folder.isLocked && !model.isUnlocked
        lockOverlayView.isHidden = !isLockedAndHidden
        lockBadgeShadowView.isHidden = !isLockedAndHidden
        relockSurfaceView.isHidden = !(model.folder.isLocked && model.isUnlocked)
        isPreviewBlurred = isLockedAndHidden
        updateCapsuleIcon()
        applyTheme(isLightMode: ArcBackgroundSettings.shared.isLightMode)

        dropView.onDrop = { [weak self] ids in
            self?.currentModel?.onDrop(ids)
        }
        dropView.onTargetChanged = { [weak self] isTargeted in
            self?.isDropTarget = isTargeted
        }

        if containerView.bounds.width > 0, containerView.bounds.height > 0 {
            layoutContentFrames(reconfigurePreviewsIfTargetChanged: false)
            configureStackPreviews(urls: model.previewURLs)
        } else {
            view.needsLayout = true
            containerView.needsLayout = true
            contentView.needsLayout = true
        }
    }

    // MARK: - 方案 A：满铺编排拼贴几何与悬停错频视差

    struct BentoHoverMotion {
        let scale: CGFloat
        let dxFraction: CGFloat
        let dyFraction: CGFloat
        let stiffness: CGFloat
        let damping: CGFloat
    }

    static func bentoFrames(forCount count: Int, in size: CGSize, gap: CGFloat = Layout.bentoGap) -> [CGRect] {
        guard size.width > 0, size.height > 0 else { return [] }
        let clamped = min(max(count, 1), Layout.maxTiles)
        switch clamped {
        case 1:
            return [CGRect(origin: .zero, size: size)]
        case 2:
            let leftW = floor((size.width - gap) * 0.58)
            let rightX = leftW + gap
            let rightW = max(0, size.width - rightX)
            return [
                CGRect(x: 0, y: 0, width: leftW, height: size.height),
                CGRect(x: rightX, y: 0, width: rightW, height: size.height)
            ]
        default:
            let leftW = floor((size.width - gap) * 0.62)
            let rightX = leftW + gap
            let rightW = max(0, size.width - rightX)
            let topH = floor((size.height - gap) * 0.50)
            let bottomH = max(0, size.height - gap - topH)
            return [
                CGRect(x: 0, y: 0, width: leftW, height: size.height),
                CGRect(x: rightX, y: bottomH + gap, width: rightW, height: topH),
                CGRect(x: rightX, y: 0, width: rightW, height: bottomH)
            ]
        }
    }

    static func bentoHoverMotion(forIndex index: Int) -> BentoHoverMotion {
        switch index {
        case 0:
            return BentoHoverMotion(scale: 1.055, dxFraction: -0.28, dyFraction: 0.18, stiffness: 240, damping: 24)
        case 1:
            return BentoHoverMotion(scale: 1.075, dxFraction: 0.30, dyFraction: 0.25, stiffness: 265, damping: 23)
        default:
            return BentoHoverMotion(scale: 1.075, dxFraction: 0.30, dyFraction: -0.25, stiffness: 290, damping: 22)
        }
    }

    static func centeredScaleTransform(
        width: CGFloat,
        height: CGFloat,
        tx: CGFloat,
        ty: CGFloat,
        scale: CGFloat
    ) -> CATransform3D {
        var transform = CATransform3DIdentity
        transform = CATransform3DTranslate(transform, width / 2 + tx, height / 2 + ty, 0)
        transform = CATransform3DScale(transform, scale, scale, 1)
        transform = CATransform3DTranslate(transform, -width / 2, -height / 2, 0)
        return transform
    }

    static func bentoTileTransform(
        tileSize: CGSize,
        index: Int,
        hoverActive: Bool,
        isPreviewBlurred: Bool
    ) -> CATransform3D {
        let blurScale: CGFloat = isPreviewBlurred ? 1.05 : 1.0
        guard hoverActive else {
            guard blurScale != 1.0 else { return CATransform3DIdentity }
            return centeredScaleTransform(width: tileSize.width, height: tileSize.height, tx: 0, ty: 0, scale: blurScale)
        }
        let motion = bentoHoverMotion(forIndex: index)
        let scale = motion.scale * blurScale
        let maxShiftX = tileSize.width * (scale - 1) * 0.5
        let maxShiftY = tileSize.height * (scale - 1) * 0.5
        return centeredScaleTransform(
            width: tileSize.width,
            height: tileSize.height,
            tx: maxShiftX * motion.dxFraction,
            ty: maxShiftY * motion.dyFraction,
            scale: scale
        )
    }

    static let previewBucketSides: [CGFloat] = [480, 640, 768]

    private static func quantizedPreviewSide(for rawSide: CGFloat) -> CGFloat {
        previewBucketSides.first { $0 >= rawSide } ?? 768
    }

    private var hasAnyLoadedTile: Bool {
        bentoImageViews.enumerated().contains { index, imageView in
            !bentoTileContainers[index].isHidden && imageView.image != nil
        }
    }

    private var isBentoHoverActive: Bool {
        isHovered
            && !isPreviewBlurred
            && !isLoadingCovers
            && currentModel?.isEditing != true
            && hasAnyLoadedTile
    }

    private func layoutBentoTiles(in canvasBounds: CGRect, activeCount: Int, force: Bool = false) {
        guard canvasBounds.width > 0, canvasBounds.height > 0, activeCount > 0 else {
            lastActiveBentoCount = activeCount
            lastBentoLayoutBounds = activeCount > 0 ? .zero : canvasBounds
            return
        }
        let count = min(activeCount, Layout.maxTiles)
        let hoverActive = isBentoHoverActive
        if !force,
           lastActiveBentoCount == count,
           lastBentoLayoutBounds == canvasBounds,
           lastBentoHoverActive == hoverActive {
            return
        }

        let frames = Self.bentoFrames(forCount: count, in: canvasBounds.size, gap: Layout.bentoGap)
        for index in 0..<Layout.maxTiles {
            let tile = bentoTileContainers[index]
            let imageView = bentoImageViews[index]
            guard index < frames.count else {
                tile.isHidden = true
                imageView.isHidden = true
                imageView.layer?.removeAnimation(forKey: "folder.bentoHover")
                imageView.layer?.transform = CATransform3DIdentity
                continue
            }
            let frame = frames[index]
            tile.isHidden = false
            tile.frame = frame
            imageView.isHidden = false
            imageView.layer?.removeAnimation(forKey: "folder.bentoHover")
            imageView.layer?.transform = CATransform3DIdentity
            imageView.frame = tile.bounds
            imageView.layer?.transform = Self.bentoTileTransform(
                tileSize: tile.bounds.size,
                index: index,
                hoverActive: hoverActive,
                isPreviewBlurred: isPreviewBlurred
            )
        }
        lastActiveBentoCount = count
        lastBentoLayoutBounds = canvasBounds
        lastBentoHoverActive = hoverActive
    }

    override func hoverStateDidChange(_ hovering: Bool) {
        refreshDropVisual()
        applyBentoHoverParallax(animated: view.window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func applyBentoHoverParallax(animated: Bool) {
        let activeCount = min(currentModel?.previewURLs.count ?? 0, Layout.maxTiles)
        let canvasBounds = previewCanvasView.bounds
        let hoverActive = isBentoHoverActive
        guard activeCount > 0, canvasBounds.width > 0, canvasBounds.height > 0 else {
            lastBentoHoverActive = false
            return
        }
        lastBentoHoverActive = hoverActive
        for index in 0..<activeCount {
            let tile = bentoTileContainers[index]
            let imageView = bentoImageViews[index]
            guard !tile.isHidden, let layer = imageView.layer else { continue }
            let target = Self.bentoTileTransform(
                tileSize: tile.bounds.size,
                index: index,
                hoverActive: hoverActive,
                isPreviewBlurred: isPreviewBlurred
            )
            if animated {
                let current = layer.presentation()?.transform ?? layer.transform
                layer.removeAnimation(forKey: "folder.bentoHover")
                layer.transform = target
                let motion = Self.bentoHoverMotion(forIndex: index)
                let spring = CASpringAnimation(keyPath: "transform")
                spring.fromValue = current
                spring.toValue = target
                spring.mass = 1.0
                spring.stiffness = hoverActive ? motion.stiffness : 300
                spring.damping = hoverActive ? motion.damping : 26
                spring.duration = spring.settlingDuration
                layer.add(spring, forKey: "folder.bentoHover")
            } else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.removeAnimation(forKey: "folder.bentoHover")
                layer.transform = target
                CATransaction.commit()
            }
        }
    }

    private func setLoadingOverlayVisible(_ visible: Bool, animated: Bool = false, generation: Int? = nil) {
        let bounds = containerView.bounds
        if visible {
            isLoadingCovers = true
            loadingOverlayView.layer?.removeAllAnimations()
            loadingOverlayView.alphaValue = 1
            loadingOverlayView.isHidden = false
            loadingRingView.isHidden = isPreviewBlurred
            loadingRingView.setAnimating(!isPreviewBlurred)
            previewCanvasView.alphaValue = 0
            placeholderIconView.isHidden = true
            countLabel.isHidden = true
            if bounds.width > 0, bounds.height > 0 {
                layoutTitleCapsule(in: bounds)
            }
            return
        }

        isLoadingCovers = false
        countLabel.isHidden = false
        if bounds.width > 0, bounds.height > 0 {
            layoutTitleCapsule(in: bounds)
        }
        guard animated, view.window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              !loadingOverlayView.isHidden else {
            loadingOverlayView.layer?.removeAllAnimations()
            loadingRingView.setAnimating(false)
            loadingOverlayView.isHidden = true
            loadingOverlayView.alphaValue = 1
            return
        }
        let targetGeneration = generation ?? stackRevealGeneration
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            loadingOverlayView.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.stackRevealGeneration == targetGeneration, !self.isLoadingCovers else { return }
                self.loadingRingView.setAnimating(false)
                self.loadingOverlayView.isHidden = true
                self.loadingOverlayView.alphaValue = 1
            }
        })
    }

    private func configureStackPreviews(urls: [URL]) {
        let activeURLs = Array(urls.prefix(Layout.maxTiles))
        let countChanged = activeURLs.count != lastActiveBentoCount
        stackRevealGeneration &+= 1
        let generation = stackRevealGeneration

        guard !activeURLs.isEmpty else {
            stackLoadingIndices.removeAll()
            for index in 0..<Layout.maxTiles {
                previewRetryTasks[index]?.cancel()
                previewRetryTasks[index] = nil
                previewRetryKeys[index] = nil
                previewRetryCounts[index] = 0
                previewLoadedKeys[index] = nil
                let imageView = bentoImageViews[index]
                imageView.kf.cancelDownloadTask()
                imageView.image = nil
                imageView.alphaValue = 1
                imageView.isHidden = true
                bentoTileContainers[index].isHidden = true
            }
            lastActiveBentoCount = 0
            if (currentModel?.itemCount ?? 0) > 0 {
                // 有内容但高清/预览 URL 尚在预热：显示无张数纯流光圆环加载动画
                setLoadingOverlayVisible(true)
            } else {
                setLoadingOverlayVisible(false)
                previewCanvasView.alphaValue = 1
                placeholderIconView.isHidden = false
            }
            return
        }

        let backingScale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let fallbackSide = min(768, max(480, ceil(240 * backingScale)))
        let targetSize = previewTargetSize.width > 0
            ? previewTargetSize
            : CGSize(width: fallbackSide, height: fallbackSide)

        // 先筛选本批需要加载的槽位；命中内存快照时立即显示，不进入 loading。
        var pending: [Int] = []
        var coldPending: [Int] = []
        var anyLoaded = false
        for index in 0..<Layout.maxTiles {
            let tile = bentoTileContainers[index]
            let imageView = bentoImageViews[index]
            guard index < activeURLs.count else {
                previewRetryTasks[index]?.cancel()
                previewRetryTasks[index] = nil
                previewRetryKeys[index] = nil
                previewRetryCounts[index] = 0
                previewLoadedKeys[index] = nil
                stackLoadingIndices.remove(index)
                tile.isHidden = true
                imageView.kf.cancelDownloadTask()
                imageView.image = nil
                imageView.alphaValue = 1
                imageView.isHidden = true
                continue
            }
            tile.isHidden = false
            imageView.isHidden = false

            let key = "\(activeURLs[index].absoluteString)|\(Int(targetSize.width))x\(Int(targetSize.height))"
            guard previewLoadedKeys[index] != key else {
                stackLoadingIndices.remove(index)
                if imageView.image != nil {
                    imageView.alphaValue = 1
                    anyLoaded = true
                }
                continue
            }
            let snapshotKey = "folder|\(activeURLs[index].absoluteString)"
            if imageView.image == nil, let snapshot = LibraryCoverImageCache.snapshot(forKey: snapshotKey) {
                imageView.image = snapshot
            }
            pending.append(index)
            if imageView.image == nil {
                coldPending.append(index)
                imageView.alphaValue = 0
            } else {
                imageView.alphaValue = 1
                anyLoaded = true
            }
        }
        if countChanged, previewCanvasView.bounds.width > 0, previewCanvasView.bounds.height > 0 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layoutBentoTiles(in: previewCanvasView.bounds, activeCount: activeURLs.count, force: true)
            CATransaction.commit()
        }
        stackLoadingIndices = Set(coldPending)

        if anyLoaded || coldPending.isEmpty {
            previewCanvasView.alphaValue = 1
            placeholderIconView.isHidden = true
            setLoadingOverlayVisible(false)
        } else {
            // 全部槽位都是冷加载：隐藏拼贴细缝与张数，只展示纯流光圆环。
            setLoadingOverlayVisible(true)
        }

        guard !pending.isEmpty else { return }

        let processor = GIFAwareMiddleFrameImageProcessor(targetSize: targetSize, scaleFactor: 1)
        for index in pending {
            let imageView = bentoImageViews[index]
            let snapshotKey = "folder|\(activeURLs[index].absoluteString)"
            let key = "\(activeURLs[index].absoluteString)|\(Int(targetSize.width))x\(Int(targetSize.height))"
            if previewRetryKeys[index] != key {
                previewRetryTasks[index]?.cancel()
                previewRetryTasks[index] = nil
                previewRetryCounts[index] = 0
                previewRetryKeys[index] = key
            }
            previewLoadedKeys[index] = key
            imageView.kf.setImage(
                with: activeURLs[index],
                options: [
                    .processor(processor),
                    .targetCache(LibraryCoverImageCache.imageCache),
                    .backgroundDecode,
                    .keepCurrentImageWhileLoading,
                    .retryStrategy(DelayRetryStrategy(maxRetryCount: 1, retryInterval: .seconds(0.5))),
                    .transition(.none)
                ],
                completionHandler: { [weak self] result in
                    switch result {
                    case .success(let value):
                        LibraryCoverImageCache.storeSnapshot(value.image, forKey: snapshotKey)
                    case .failure:
                        self?.retryPreviewAfterFailure(index: index, key: key)
                    }
                    self?.stackPreviewDidSettle(index: index, generation: generation)
                }
            )
        }
    }

    /// 单格加载结算：冷加载批次全部回齐后统一揭示满铺拼贴并淡出纯圆环加载态。
    private func stackPreviewDidSettle(index: Int, generation: Int) {
        guard generation == stackRevealGeneration else { return }
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.stackPreviewDidSettle(index: index, generation: generation)
            }
            return
        }
        guard stackLoadingIndices.remove(index) != nil else { return }
        guard stackLoadingIndices.isEmpty else { return }
        let activeCount = min(currentModel?.previewURLs.count ?? 0, Layout.maxTiles)
        let revealIndices = (0..<activeCount).filter {
            previewLoadedKeys[$0] != nil && !bentoTileContainers[$0].isHidden && bentoImageViews[$0].image != nil
        }
        for i in revealIndices {
            bentoImageViews[i].alphaValue = 1
        }
        guard !revealIndices.isEmpty else {
            placeholderIconView.isHidden = false
            previewCanvasView.alphaValue = 1
            setLoadingOverlayVisible(false, animated: false, generation: generation)
            return
        }
        placeholderIconView.isHidden = true
        previewCanvasView.alphaValue = 1
        setLoadingOverlayVisible(false, animated: true, generation: generation)
    }

    private func retryPreviewAfterFailure(index: Int, key: String) {
        guard previewLoadedKeys[index] == key,
              previewRetryCounts[index] < 2 else { return }
        previewRetryCounts[index] += 1
        let delay = previewRetryCounts[index] == 1 ? 1.0 : 3.0
        previewRetryTasks[index]?.cancel()
        previewRetryTasks[index] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self,
                  self.previewLoadedKeys[index] == key,
                  let urls = self.currentModel?.previewURLs,
                  urls.indices.contains(index) else { return }
            self.previewLoadedKeys[index] = nil
            self.configureStackPreviews(urls: urls)
        }
    }

    override func layoutContentFrames() {
        layoutContentFrames(reconfigurePreviewsIfTargetChanged: true)
    }

    private func layoutTitleCapsule(in bounds: CGRect) {
        let h = Layout.capsuleHeight
        let inset = Layout.capsuleInset
        let iconSide: CGFloat = 14
        let leftPad: CGFloat = 10
        let rightPad: CGFloat = 11
        let gap: CGFloat = 6
        let maxCapsuleWidth = max(56, bounds.width - inset * 2)

        nameLabel.sizeToFit()
        let naturalTitleWidth = ceil(nameLabel.frame.width)
        let showCount = !countLabel.isHidden && !countLabel.stringValue.isEmpty
        var countWidth: CGFloat = 0
        if showCount {
            countLabel.sizeToFit()
            countWidth = ceil(countLabel.frame.width)
        }
        let chromeWidth = leftPad + iconSide + gap + rightPad + (showCount ? gap + countWidth : 0)
        let capsuleWidth = min(maxCapsuleWidth, max(chromeWidth + 24, chromeWidth + naturalTitleWidth))
        let capsuleFrame = CGRect(x: inset, y: inset, width: capsuleWidth, height: h).integral

        titleCapsuleShadowView.frame = capsuleFrame
        titleCapsuleShadowView.layer?.shadowPath = CGPath(
            roundedRect: titleCapsuleShadowView.bounds,
            cornerWidth: h / 2,
            cornerHeight: h / 2,
            transform: nil
        )
        titleCapsuleSurfaceView.frame = titleCapsuleShadowView.bounds
        if #available(macOS 26.0, *), let glass = titleCapsuleSurfaceView as? NSGlassEffectView {
            glass.cornerRadius = h / 2
        } else {
            titleCapsuleSurfaceView.layer?.cornerRadius = h / 2
        }
        titleCapsuleContentView.frame = titleCapsuleSurfaceView.bounds

        capsuleIconView.frame = CGRect(
            x: leftPad,
            y: floor((h - iconSide) / 2),
            width: iconSide,
            height: iconSide
        ).integral

        let titleX = leftPad + iconSide + gap
        let availableTitleWidth = max(12, capsuleFrame.width - chromeWidth)
        let titleHeight = max(15, ceil(nameLabel.frame.height))
        nameLabel.frame = CGRect(
            x: titleX,
            y: floor((h - titleHeight) / 2),
            width: availableTitleWidth,
            height: titleHeight
        ).integral

        if showCount {
            let countHeight = max(14, ceil(countLabel.frame.height))
            countLabel.frame = CGRect(
                x: capsuleFrame.width - rightPad - countWidth,
                y: floor((h - countHeight) / 2),
                width: countWidth,
                height: countHeight
            ).integral
        }
    }

    private func layoutContentFrames(reconfigurePreviewsIfTargetChanged: Bool) {
        let bounds = containerView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        // 布局期间关闭隐式动画：frame/transform/alpha 的隐式 CA 动画是闪动来源
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        contentView.frame = bounds
        coverImageView.frame = bounds
        coverImageView.layer?.backgroundColor = nil
        coverImageView.layer?.cornerRadius = Layout.cornerRadius

        previewCanvasView.frame = bounds
        previewCanvasView.layer?.cornerRadius = Layout.cornerRadius

        let activeCount = min(currentModel?.previewURLs.count ?? 0, Layout.maxTiles)
        let backingScale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let heroMaxEdge = max(bounds.width * 0.62, bounds.height)
        let rawSide = ceil(heroMaxEdge * backingScale * 1.5)
        let side = Self.quantizedPreviewSide(for: rawSide)
        let nextPreviewTargetSize = CGSize(width: side, height: side)
        let targetChanged = nextPreviewTargetSize != previewTargetSize
        previewTargetSize = nextPreviewTargetSize
        if reconfigurePreviewsIfTargetChanged, targetChanged, let urls = currentModel?.previewURLs {
            configureStackPreviews(urls: urls)
        }
        layoutBentoTiles(in: previewCanvasView.bounds, activeCount: activeCount)

        // 纯流光圆环加载遮罩
        loadingOverlayView.frame = bounds
        loadingOverlayView.layer?.cornerRadius = Layout.cornerRadius
        let ringSide = min(42, max(30, round(bounds.height * 0.25)))
        loadingRingView.frame = CGRect(
            x: floor((bounds.width - ringSide) / 2),
            y: floor((bounds.height - ringSide) / 2),
            width: ringSide,
            height: ringSide
        )

        // 空文件夹克制细线图标
        let iconSide: CGFloat = 24
        placeholderIconView.frame = CGRect(
            x: floor((bounds.width - iconSide) / 2),
            y: floor((bounds.height - iconSide) / 2 + 6),
            width: iconSide,
            height: iconSide
        )

        // 左下角原生 Liquid Glass 悬浮胶囊
        layoutTitleCapsule(in: bounds)

        // 锁态轻遮罩与圆形原生玻璃锁徽章
        lockOverlayView.frame = bounds
        lockOverlayView.layer?.cornerRadius = Layout.cornerRadius
        let badgeSide: CGFloat = 44
        lockBadgeShadowView.frame = CGRect(
            x: floor((bounds.width - badgeSide) / 2),
            y: floor((bounds.height - badgeSide) / 2 + 6),
            width: badgeSide,
            height: badgeSide
        )
        lockBadgeShadowView.layer?.shadowPath = CGPath(
            ellipseIn: lockBadgeShadowView.bounds,
            transform: nil
        )
        lockBadgeSurfaceView.frame = lockBadgeShadowView.bounds
        if #available(macOS 26.0, *), let glass = lockBadgeSurfaceView as? NSGlassEffectView {
            glass.cornerRadius = badgeSide / 2
        } else {
            lockBadgeSurfaceView.layer?.cornerRadius = badgeSide / 2
        }
        lockBadgeContentView.frame = lockBadgeSurfaceView.bounds
        lockIconView.frame = lockBadgeContentView.bounds.insetBy(dx: 10, dy: 10)

        // 解锁后的「重新锁定」圆形原生玻璃按钮位于左上内侧
        let relockSide: CGFloat = 28
        relockSurfaceView.frame = CGRect(
            x: 10,
            y: bounds.height - 38,
            width: relockSide,
            height: relockSide
        )
        if #available(macOS 26.0, *), let glass = relockSurfaceView as? NSGlassEffectView {
            glass.cornerRadius = relockSide / 2
        } else {
            relockSurfaceView.layer?.cornerRadius = relockSide / 2
        }
        relockContentView.frame = relockSurfaceView.bounds
        relockButton.frame = relockContentView.bounds

        checkboxView.frame = CGRect(
            x: bounds.width - 30,
            y: bounds.height - 30,
            width: 22,
            height: 22
        )

        dropView.frame = bounds.insetBy(dx: bounds.width * 0.14, dy: bounds.height * 0.14)
        syncGIFOverlayFrame()
    }

    override func cellMenu(for event: NSEvent) -> NSMenu? {
        guard let model = currentModel, !model.menuEntries.isEmpty else { return nil }
        return LibraryWallpaperGridCell.buildMenu(from: model.menuEntries, targets: &menuActionTargets)
    }

    override func effectiveHoverBorderWidth(for hovering: Bool) -> CGFloat {
        isDropTarget ? 2.5 : (hovering ? 1.2 : 1.0)
    }

    override func effectiveHoverBorderColor(for hovering: Bool) -> NSColor {
        if isDropTarget {
            return NSColor.controlAccentColor.withAlphaComponent(0.85)
        }
        let isLightMode = ArcBackgroundSettings.shared.isLightMode
        if isLightMode {
            return NSColor.black.withAlphaComponent(hovering ? 0.18 : 0.08)
        }
        return NSColor.white.withAlphaComponent(hovering ? 0.28 : 0.10)
    }

    @objc private func relockTapped() {
        currentModel?.onRelock()
    }

    private func refreshDropVisual() {
        setNormalBorder(
            width: effectiveHoverBorderWidth(for: isHovered),
            color: effectiveHoverBorderColor(for: isHovered)
        )
    }
}

// MARK: - 动漫卡 Cell

/// 还原 AnimeLibraryCard：10:14 封面 + 52pt 信息栏（标题 + 观看进度）+ 编辑多选
final class LibraryAnimeGridCell: ExploreGridItem {
    static let newReuseIdentifier = NSUserInterfaceItemIdentifier("LibraryAnimeGridCell")
    override class var gridReuseIdentifier: NSUserInterfaceItemIdentifier { newReuseIdentifier }

    private enum Layout {
        static let infoBarHeight = LibraryGridCellMetrics.animeInfoBarHeight
        static let cornerRadius = LibraryGridCellMetrics.cornerRadius
        static let horizontalPadding: CGFloat = 12
        static let overlayPadding: CGFloat = 12
    }

    private var currentModel: LibraryAnimeCellModel?

    private let bottomBar: NSView = {
        let view = NSView()
        view.wantsLayer = true
        // 与旧 AnimeLibraryCard 外层背景一致，避免 AppKit 底栏过黑。
        view.layer?.backgroundColor = LibraryGridCellMetrics.cardBackground
            .withAlphaComponent(0.6)
            .cgColor
        return view
    }()

    private let titleLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = NSColor.white.withAlphaComponent(0.95)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        return label
    }()

    private let progressIconView: NSImageView = {
        let view = NSImageView()
        view.image = NSImage(
            systemSymbolName: "play.fill",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 8, weight: .regular))
        view.contentTintColor = NSColor.white.withAlphaComponent(0.5)
        view.imageScaling = .scaleProportionallyUpOrDown
        return view
    }()

    private let progressLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = NSColor.white.withAlphaComponent(0.6)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        return label
    }()

    /// 进度条（track + fill）
    private let progressTrack: CALayer = {
        let layer = CALayer()
        layer.cornerRadius = 2
        layer.backgroundColor = NSColor.white.withAlphaComponent(0.15).cgColor
        return layer
    }()
    private let progressFill: CALayer = {
        let layer = CALayer()
        layer.cornerRadius = 2
        layer.backgroundColor = NSColor(hexString: "3B8BFF").withAlphaComponent(0.8).cgColor
        return layer
    }()

    private let ratingBadgeView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        view.layer?.cornerRadius = 12
        return view
    }()
    private let ratingStarView: NSImageView = {
        let view = NSImageView()
        view.image = NSImage(
            systemSymbolName: "star.fill",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 10, weight: .bold))
        view.contentTintColor = .systemYellow
        view.imageScaling = .scaleProportionallyUpOrDown
        return view
    }()
    private let ratingLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedSystemFont(ofSize: 11, weight: .bold)
        label.textColor = NSColor.white.withAlphaComponent(0.95)
        return label
    }()

    private let checkboxView = LibraryEditCheckboxView()
    private let selectionMask: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.3).cgColor
        return view
    }()

    override var hoverScaleFactor: CGFloat { 1.0 }
    override var shouldAnimateScaleOnHover: Bool { false }
    override var shouldAnimateCoverZoomOnHover: Bool { true }
    override var shouldAnimateBorderOnHover: Bool { true }
    override var allowsHoverInteraction: Bool { currentModel?.isEditing != true }

    override var cardTransitionItemID: String? {
        guard let model = currentModel, !model.isEditing else { return nil }
        return model.anime.id
    }

    override func applyTheme(isLightMode: Bool) {
        containerView.layer?.backgroundColor = LibraryGridCellMetrics.cardBackground.withAlphaComponent(0.6).cgColor
        bottomBar.layer?.backgroundColor = LibraryGridCellMetrics.cardBackground.withAlphaComponent(0.6).cgColor
        coverClipView.layer?.backgroundColor = LibraryGridCellMetrics.cardBackground.cgColor
        coverImageView.layer?.backgroundColor = nil
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        progressIconView.contentTintColor = NSColor.white.withAlphaComponent(0.5)
        progressLabel.textColor = NSColor.white.withAlphaComponent(0.6)
        progressTrack.backgroundColor = NSColor.white.withAlphaComponent(0.15).cgColor
        setNormalBorder(
            width: 1,
            color: isLightMode ? NSColor.black.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.08)
        )
    }

    override func setupContentLayout() {
        containerView.layer?.backgroundColor = LibraryGridCellMetrics.cardBackground.withAlphaComponent(0.6).cgColor
        contentView.layer?.backgroundColor = NSColor.clear.cgColor
        setCardCornerRadius(Layout.cornerRadius)
        setNormalBorder(width: 1, color: NSColor.white.withAlphaComponent(0.08))

        contentView.addSubview(bottomBar)
        bottomBar.addSubview(titleLabel)
        bottomBar.addSubview(progressIconView)
        bottomBar.addSubview(progressLabel)
        bottomBar.layer?.addSublayer(progressTrack)
        bottomBar.layer?.addSublayer(progressFill)

        contentView.addSubview(ratingBadgeView)
        ratingBadgeView.addSubview(ratingStarView)
        ratingBadgeView.addSubview(ratingLabel)
        contentView.addSubview(checkboxView)
        contentView.addSubview(selectionMask)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        currentModel = nil
        titleLabel.stringValue = ""
        progressLabel.stringValue = ""
        progressIconView.isHidden = true
        progressLabel.isHidden = true
        // 轨道必须随复用隐藏：常驻的通栏细条会被看成"滚动条"
        progressTrack.isHidden = true
        progressFill.isHidden = true
        progressFillRatio = 0
        ratingBadgeView.isHidden = true
        checkboxView.isHidden = true
        selectionMask.isHidden = true
    }

    override func configure(with item: Any, isFavorite: Bool) {
        guard let model = item as? LibraryAnimeCellModel else { return }
        currentModel = model
        if model.isEditing {
            clearHover(animated: false)
        }

        titleLabel.stringValue = model.anime.title

        // 进度（对齐 AnimeLibraryCard.loadProgress）
        var progressText: String?
        var progressValue: Double?
        // 下载组的徽标文案优先（如「3 集已缓存」）
        if let badge = model.badgeText {
            progressText = badge
        }
        if progressText == nil, let summary = AnimeProgressStore.shared.animeSummaries[model.anime.id] {
            if summary.watchedEpisodes > 0 {
                progressText = summary.continueWatchingText
            } else {
                progressText = t("animeDetail.startWatching")
            }
            if summary.totalEpisodes > 0 {
                progressValue = summary.overallProgress
            } else if let lastEp = summary.lastEpisodeNumber {
                progressText = String(format: t("episode.watchedThrough"), lastEp)
            }
        }
        if progressText == nil,
           let episode = model.anime.latestEpisode?.trimmingCharacters(in: .whitespacesAndNewlines),
           !episode.isEmpty {
            progressText = episode
        }
        if let progressText {
            progressLabel.stringValue = progressText
            progressIconView.isHidden = false
            progressLabel.isHidden = false
        } else {
            progressLabel.stringValue = ""
            progressIconView.isHidden = true
            progressLabel.isHidden = true
        }
        progressFill.isHidden = progressValue == nil
        // 轨道与填充一致：仅真正有观看进度时显示（对齐旧 AnimeLibraryCard）
        progressTrack.isHidden = progressValue == nil
        if let progressValue {
            DispatchQueue.main.async { [weak self] in
                self?.updateProgressFill(ratio: min(max(progressValue, 0), 1))
            }
        }
        applyTheme(isLightMode: ArcBackgroundSettings.shared.isLightMode)

        // 右上角评分（非编辑态）
        if !model.isEditing,
           let rating = model.anime.rating,
           let score = Double(rating), score > 0 {
            ratingLabel.stringValue = String(format: "%.1f", score)
            ratingStarView.isHidden = false
            ratingBadgeView.isHidden = false
        } else if !model.isEditing, let rank = model.anime.rank {
            ratingLabel.stringValue = "#\(rank)"
            ratingStarView.isHidden = true
            ratingBadgeView.isHidden = false
        } else {
            ratingLabel.stringValue = ""
            ratingStarView.isHidden = true
            ratingBadgeView.isHidden = true
        }

        checkboxView.configure(isSelected: model.isSelected, accent: model.accent)
        checkboxView.isHidden = !model.isEditing
        selectionMask.isHidden = !(model.isEditing && model.isSelected)

        let coverURLs = model.anime.coverURL.flatMap(URL.init(string:)).map { [$0] } ?? []
        loadImage(
            urls: coverURLs,
            targetSize: preferredImageTargetSize(),
            imageIdentity: model.anime.id
        )

        if containerView.bounds.width > 0, containerView.bounds.height > 0 {
            layoutContentFrames()
        } else {
            view.needsLayout = true
            containerView.needsLayout = true
            contentView.needsLayout = true
        }
    }

    override func layoutContentFrames() {
        let bounds = containerView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        contentView.frame = bounds
        let imageHeight = max(0, bounds.height - Layout.infoBarHeight)
        layoutCoverFrame(CGRect(x: 0, y: Layout.infoBarHeight, width: bounds.width, height: imageHeight))
        coverClipView.layer?.backgroundColor = LibraryGridCellMetrics.cardBackground(isLightMode: ArcBackgroundSettings.shared.isLightMode).cgColor
        coverImageView.layer?.backgroundColor = nil

        bottomBar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: Layout.infoBarHeight)
        let contentWidth = bounds.width - Layout.horizontalPadding * 2

        // 文本（集数/观看进度）：只要有文本就显示（旧 AnimeLibraryCard 行为）
        let showsText = !progressLabel.isHidden
        if showsText {
            progressIconView.frame = CGRect(
                x: Layout.horizontalPadding,
                y: 11,
                width: 9,
                height: 10
            )
            progressLabel.frame = CGRect(
                x: progressIconView.frame.maxX + 4,
                y: 10,
                width: max(0, contentWidth - progressIconView.frame.maxX - 4),
                height: 14
            ).integral
            // 对齐旧 SwiftUI VStack(spacing: 3).padding(.vertical, 10)：
            // 标题在上、副标题在下，二者固定留 3pt，避免两行 frame 互相压住。
            titleLabel.frame = CGRect(
                x: Layout.horizontalPadding,
                y: progressLabel.frame.maxY + 3,
                width: contentWidth,
                height: 16
            ).integral
        } else {
            progressIconView.frame = .zero
            progressLabel.frame = .zero
            // 没有副标题时，旧卡片的 HStack 会在 52pt 底栏中垂直居中。
            titleLabel.frame = CGRect(
                x: Layout.horizontalPadding,
                y: floor((Layout.infoBarHeight - 16) / 2),
                width: contentWidth,
                height: 16
            ).integral
        }

        // 进度条：仅真正有观看进度（progressValue 非空）时显示
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if progressTrack.isHidden {
            progressTrack.frame = .zero
            progressFill.frame = .zero
        } else {
            progressTrack.frame = CGRect(
                x: Layout.horizontalPadding,
                y: 5,
                width: contentWidth,
                height: 3
            )
            progressFill.frame = CGRect(
                x: Layout.horizontalPadding,
                y: 5,
                width: contentWidth * progressFillRatio,
                height: 3
            )
        }
        CATransaction.commit()

        // 右上角评分胶囊
        if !ratingBadgeView.isHidden {
            let textSize = ratingLabel.fittingSize
            let starWidth: CGFloat = ratingStarView.isHidden ? 0 : 10
            let spacing: CGFloat = ratingStarView.isHidden ? 0 : 4
            let badgeWidth = 10 * 2 + starWidth + spacing + textSize.width
            let badgeHeight: CGFloat = 24
            ratingBadgeView.frame = CGRect(
                x: bounds.width - Layout.overlayPadding - badgeWidth,
                y: Layout.infoBarHeight + imageHeight - Layout.overlayPadding - badgeHeight,
                width: badgeWidth,
                height: badgeHeight
            ).integral
            ratingStarView.frame = CGRect(
                x: 10,
                y: 6,
                width: 10,
                height: 12
            ).integral
            ratingLabel.frame = CGRect(
                x: ratingStarView.isHidden ? 10 : ratingStarView.frame.maxX + 4,
                y: floor((badgeHeight - textSize.height) / 2),
                width: textSize.width,
                height: max(textSize.height, 1)
            ).integral
        } else {
            ratingBadgeView.frame = .zero
        }

        checkboxView.frame = CGRect(
            x: Layout.overlayPadding,
            y: Layout.infoBarHeight + imageHeight - Layout.overlayPadding - 22,
            width: 22,
            height: 22
        )
        selectionMask.frame = CGRect(x: 0, y: Layout.infoBarHeight, width: bounds.width, height: imageHeight)
        syncGIFOverlayFrame()
    }

    private var progressFillRatio: CGFloat = 0

    private func updateProgressFill(ratio: CGFloat) {
        progressFillRatio = ratio
        guard !progressFill.isHidden, progressTrack.frame.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progressFill.frame = CGRect(
            x: progressTrack.frame.minX,
            y: progressTrack.frame.minY,
            width: progressTrack.frame.width * ratio,
            height: 3
        )
        CATransaction.commit()
    }

    private func preferredImageTargetSize() -> CGSize {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let width = max(coverImageView.bounds.width, 180) * scale
        let height = max(coverImageView.bounds.height, 252) * scale
        let edge = min(max(width, height), 1200)
        return CGSize(width: edge, height: edge)
    }
}

// MARK: - NSColor hex 便捷构造（与 ExploreGrid 其他 cell 私有实现同款，fileprivate 隔离互不冲突）

private extension NSColor {
    convenience init(hexString: String) {
        let hex = hexString.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch hex.count {
        case 3:
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6:
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8:
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (255, 0, 0, 0)
        }
        self.init(
            red: CGFloat(r) / 255,
            green: CGFloat(g) / 255,
            blue: CGFloat(b) / 255,
            alpha: CGFloat(a) / 255
        )
    }
}
