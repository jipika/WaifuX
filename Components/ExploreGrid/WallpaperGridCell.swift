import AppKit

final class WallpaperGridCell: ExploreGridItem {

    private enum Layout {
        static let bottomBarHeight: CGFloat = 46
        static let topPadding: CGFloat = 12
        static let sidePadding: CGFloat = 12
        static let tagSpacing: CGFloat = 8
        static let bottomHPadding: CGFloat = 14
        static let trailingSpacing: CGFloat = 8
        static let titleSpacing: CGFloat = 12
        static let minTitleWidth: CGFloat = 42
        static let minColorChipWidth: CGFloat = 72
        static let minSecondaryBadgeWidth: CGFloat = 42
        static let outerCornerRadius: CGFloat = 22
        static let imageCornerRadius: CGFloat = 22
    }

    private let bottomBar: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        return view
    }()

    private let categoryBadge = WallpaperTagBadgeView()
    private let purityBadge = WallpaperTagBadgeView()
    private let resolutionBadge = WallpaperTagBadgeView()

    private let titleLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }()

    private let colorChip = WallpaperColorChipView()
    private let favoritesView = WallpaperStatView(symbolName: "heart.fill")
    private let viewsView = WallpaperStatView(symbolName: "eye.fill")
    private var wallpaperImageURLs: [URL] = []
    private var currentWallpaper: Wallpaper?
    private var currentIsFavorite = false
    /// 上次 loadImage 使用的目标点尺寸，bounds 从 0→真实值时用于判断是否要重载。
    private var lastImageTargetSize: CGSize = .zero

    /// layoutContentFrames 中 fittingSize 缓存；文本内容不变时结果不变，
    /// 在 configure() 中计算一次，避免每次 layout 重算。
    private var cachedCategoryBadgeSize: CGSize = .zero
    private var cachedPurityBadgeSize: CGSize = .zero
    private var cachedResolutionBadgeSize: CGSize = .zero
    private var cachedColorChipSize: CGSize = .zero
    private var cachedViewsViewSize: CGSize = .zero
    private var cachedFavoritesViewSize: CGSize = .zero

    // Hover 与我的库文件夹保持同一套内部弹簧放大手感：
    // - 卡片外框固定不动，仅封面图在槽位内 1.055x 居中弹簧放大
    // - 边框提亮保留（边框宽 1.0 → 1.5、alpha 0.08 → 0.18）
    override var cardTransitionItemID: String? { currentWallpaper?.id }
    override var hoverScaleFactor: CGFloat { 1.0 }
    override var shouldAnimateScaleOnHover: Bool { false }
    override var shouldAnimateCoverZoomOnHover: Bool { true }
    override var shouldAnimateBorderOnHover: Bool { true }

    override func setupContentLayout() {
        coverImageView.isHidden = false
        containerView.layer?.backgroundColor = NSColor(hexString: "1A1D24").withAlphaComponent(0.6).cgColor
        contentView.layer?.backgroundColor = NSColor.clear.cgColor
        setCardCornerRadius(Layout.outerCornerRadius)
        setNormalBorder(width: 1, color: NSColor.white.withAlphaComponent(0.08))

        contentView.translatesAutoresizingMaskIntoConstraints = true

        categoryBadge.translatesAutoresizingMaskIntoConstraints = true
        purityBadge.translatesAutoresizingMaskIntoConstraints = true
        resolutionBadge.translatesAutoresizingMaskIntoConstraints = true
        contentView.addSubview(resolutionBadge)
        contentView.addSubview(categoryBadge)
        contentView.addSubview(purityBadge)

        bottomBar.translatesAutoresizingMaskIntoConstraints = true
        contentView.addSubview(bottomBar)

        colorChip.translatesAutoresizingMaskIntoConstraints = true
        favoritesView.translatesAutoresizingMaskIntoConstraints = true
        viewsView.translatesAutoresizingMaskIntoConstraints = true
        titleLabel.translatesAutoresizingMaskIntoConstraints = true
        bottomBar.addSubview(titleLabel)
        bottomBar.addSubview(colorChip)
        bottomBar.addSubview(favoritesView)
        bottomBar.addSubview(viewsView)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        setNormalBorder(width: 1, color: NSColor.white.withAlphaComponent(0.08))
        titleLabel.stringValue = ""
        wallpaperImageURLs = []
        currentWallpaper = nil
        currentIsFavorite = false
        lastImageTargetSize = .zero
        setCoverContentsGravity(.resizeAspectFill)
        categoryBadge.isHidden = true
        purityBadge.isHidden = true
        resolutionBadge.isHidden = true
        colorChip.isHidden = true
        favoritesView.reset()
        viewsView.reset()
        // 清空 fittingSize 缓存，防止复用时残留旧尺寸
        cachedCategoryBadgeSize = .zero
        cachedPurityBadgeSize = .zero
        cachedResolutionBadgeSize = .zero
        cachedColorChipSize = .zero
        cachedViewsViewSize = .zero
        cachedFavoritesViewSize = .zero
    }

    override func configure(with item: Any, isFavorite: Bool) {
        guard let wallpaper = item as? Wallpaper else { return }
        currentWallpaper = wallpaper
        currentIsFavorite = isFavorite

        applyTheme()
        applyBorder(for: wallpaper)
        // 列表封面始终 fill：Wallhaven 缩略图只有 orig 保原图比例（长边 300px），
        // lg/small 恒为横裁图，比例与卡片不会完全一致，用 fit 会 letterbox 大块留白。
        // 配合 loadImage(preferredAspectRatio:) 的比例优先选图，竖卡会选中 orig（完整显示）。
        setCoverContentsGravity(.resizeAspectFill)

        titleLabel.stringValue = wallpaper.title ?? wallpaper.uploader?.username ?? wallpaper.categoryDisplayName
        categoryBadge.configure(text: wallpaper.categoryDisplayName)
        purityBadge.configure(text: wallpaper.purityDisplayName)
        resolutionBadge.configure(text: wallpaper.effectiveResolutionLabel.replacingOccurrences(of: "x", with: "×"))

        if let hex = wallpaper.primaryColorHex, !hex.isEmpty {
            colorChip.isHidden = false
            colorChip.configure(hex: hex)
        } else {
            colorChip.isHidden = true
        }

        favoritesView.configure(
            value: compactNumber(wallpaper.favorites),
            tint: isFavorite ? NSColor(hexString: "FF5A7D") : secondaryStatColor
        )
        viewsView.configure(
            value: compactNumber(wallpaper.views),
            tint: secondaryStatColor
        )

        let targetSize = preferredImageTargetSize()
        wallpaperImageURLs = preferredImageURLs(for: wallpaper, targetSize: targetSize)
        lastImageTargetSize = targetSize
        loadImage(
            urls: wallpaperImageURLs,
            targetSize: targetSize,
            preferredAspectRatio: coverAspectRatio(),
            imageIdentity: wallpaper.id
        )

        // 在文本确定后立即计算并缓存各子视图的 fittingSize；
        // 后续 layoutContentFrames/layout 中直接读取缓存，避免重复测量。
        cacheFittingSizes()

        // 手动 frame 布局的 cell 在复用时不会因文本变化自动重新排版；
        // 如果不在 configure 后立即重算，旧 cell 残留的 badge/chip 宽度会直接带到新数据上，
        // 表现为随机出现 "...".
        if containerView.bounds.width > 0, containerView.bounds.height > 0 {
            layoutContentFrames()
        } else {
            view.needsLayout = true
            containerView.needsLayout = true
            contentView.needsLayout = true
        }
    }

    private func cacheFittingSizes() {
        cachedCategoryBadgeSize = categoryBadge.hasContent ? fittingSize(for: categoryBadge) : .zero
        cachedPurityBadgeSize = purityBadge.hasContent ? fittingSize(for: purityBadge) : .zero
        cachedResolutionBadgeSize = resolutionBadge.hasContent ? fittingSize(for: resolutionBadge) : .zero
        cachedColorChipSize = colorChip.hasContent ? fittingSize(for: colorChip) : .zero
        cachedViewsViewSize = viewsView.isHidden ? .zero : fittingSize(for: viewsView)
        cachedFavoritesViewSize = favoritesView.isHidden ? .zero : fittingSize(for: favoritesView)
    }

    override func layoutContentFrames() {
        let bounds = containerView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        contentView.frame = bounds

        let imageHeight = max(0, bounds.height - Layout.bottomBarHeight)
        let maskedCorners: CACornerMask
        if #available(macOS 10.13, *) {
            maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        } else {
            maskedCorners = []
        }
        layoutCoverFrame(
            CGRect(
                x: 0,
                y: Layout.bottomBarHeight,
                width: bounds.width,
                height: imageHeight
            ),
            cornerRadius: Layout.imageCornerRadius,
            maskedCorners: maskedCorners
        )

        bottomBar.frame = CGRect(
            x: 0,
            y: 0,
            width: bounds.width,
            height: Layout.bottomBarHeight
        )

        layoutTopBadges(in: bounds)
        layoutBottomBar(in: bottomBar.bounds)
        if let currentWallpaper {
            setCoverContentsGravity(.resizeAspectFill)
            let targetSize = preferredImageTargetSize()
            let urls = preferredImageURLs(for: currentWallpaper, targetSize: targetSize)
            // URL 变了、bounds 真实尺寸明显变大、或此前加载失败仍空白时触发 loadImage；
            // 若同组 URL 正在下载，ExploreGridItem.loadImage 会直接跳过而不会中断在飞请求。
            let sizeChanged =
                abs(targetSize.width - lastImageTargetSize.width) > 24
                || abs(targetSize.height - lastImageTargetSize.height) > 24
            if urls != wallpaperImageURLs || sizeChanged || coverImageView.image == nil {
                wallpaperImageURLs = urls
                lastImageTargetSize = targetSize
                loadImage(
                    urls: wallpaperImageURLs,
                    targetSize: targetSize,
                    preferredAspectRatio: coverAspectRatio(),
                    imageIdentity: currentWallpaper.id
                )
            }
        }
    }

    /// 根据 Cell 列宽与当前壁纸自身宽高比计算**确定性**降采样目标（**点**，非像素）。
    ///
    /// ⚠️ 绝不能读取 `coverImageView.bounds.height`：复用 cell 在 `configure()` 时仍保留着
    /// 上一张不同比例壁纸的旧高度，若拿旧高度算 `DownsamplingImageProcessor(size:)`，
    /// 滚下去再滚回来必生成全新缓存键 → 内存/磁盘全 miss → 被迫重新联网拉图、卡片闪空。
    /// 这里按 64pt 列宽分桶 + 壁纸自身比例算出 32pt 对齐的稳定尺寸，保证同一壁纸往返滚动 100% 命中缓存。
    private func preferredImageTargetSize() -> CGSize {
        let rawWidth = containerView.bounds.width > 0
            ? containerView.bounds.width
            : (coverImageView.bounds.width > 0 ? coverImageView.bounds.width : 360)
        let bucketedWidth = max(64, ceil(rawWidth / 64) * 64)
        let aspectRatio = CGFloat(currentWallpaper?.effectiveAspectRatioValue ?? 1.0)
        let clampedRatio = min(max(aspectRatio, 0.35), 3.6)
        let rawHeight = bucketedWidth / clampedRatio

        var targetWidth = bucketedWidth
        var targetHeight = max(rawHeight, 64)

        let maxEdge: CGFloat = 640
        let currentMaxEdge = max(targetWidth, targetHeight)
        if currentMaxEdge > maxEdge {
            let reduction = maxEdge / currentMaxEdge
            targetWidth *= reduction
            targetHeight *= reduction
        }
        return CGSize(
            width: max(64, ceil(targetWidth / 32) * 32),
            height: max(64, ceil(targetHeight / 32) * 32)
        )
    }

    /// 封面显示区的期望宽高比（w/h），供 loadImage 做比例优先选图。
    /// 直接采用当前壁纸自身 clamp 后的比例（与 wallpaperCellAspectRatio 一致），
    /// 避免在 `configure()` 阶段读到复用 cell 上一张壁纸遗留的旧 `coverImageView.bounds`。
    private func coverAspectRatio() -> CGFloat {
        if let ratio = currentWallpaper?.effectiveAspectRatioValue, ratio > 0 {
            return min(max(CGFloat(ratio), 0.35), 3.6)
        }
        let bounds = coverImageView.bounds
        if bounds.width > 0, bounds.height > 0 {
            return bounds.width / bounds.height
        }
        return 1.0
    }

    /// 探索列表仅使用缩略图，严禁加载原图（path / img-original / Konachan imagePath / 4K original）：
    /// - Wallhaven：`thumbs.original` 是 th.wallhaven.cc/orig/（保比例缩略图，非原图），竖卡优先；
    /// - Konachan：`thumbs.large` 是 samplePath（~1500px 预览），`thumbs.original`/`path` 是数 MB~数十 MB 原图，绝不进列表；
    /// - 4KWallpapers：`thumbs.large` 是 2t 缩略图，`thumbs.original`/`path` 可能是 4K/8K 原图，绝不进列表；
    /// - Pixiv：榜单/搜索 `thumbs.large` 已是缩略图（480x960 / 250x250），仅在 480x960 失败时补 240x480 轻量兜底，排除 img-original。
    private func preferredImageURLs(for wallpaper: Wallpaper, targetSize: CGSize) -> [URL] {
        let pathURL = Wallpaper.normalizedImageURL(from: wallpaper.path)
        if wallpaper.id.hasPrefix("local_") || pathURL?.isFileURL == true {
            return Self.deduplicatedURLs([
                wallpaper.thumbURL,
                wallpaper.originalThumbURL,
                wallpaper.smallThumbURL,
                pathURL
            ])
        }

        let source = wallpaper.source?.lowercased()
        let isPixiv = source == "pixiv" || wallpaper.id.hasPrefix("pixiv_")

        if isPixiv {
            var raw: [URL?] = []
            if let large = wallpaper.thumbURL, !Self.isPixivOriginalURL(large) {
                raw.append(large)
            }
            if let small = wallpaper.smallThumbURL, !Self.isPixivOriginalURL(small) {
                raw.append(small)
            }
            // 慢代理下 480x960 (~210KB) 偶发超时时，用同比例 240x480 (~60KB) 兜底避免卡片长期空白。
            if let primary = raw.compactMap({ $0 }).first,
               let lighter = Self.pixivLighterThumbnailFallbackURL(from: primary) {
                raw.append(lighter)
            }
            if raw.compactMap({ $0 }).isEmpty {
                raw.append(wallpaper.thumbURL ?? wallpaper.smallThumbURL ?? wallpaper.originalThumbURL)
            }
            return Self.deduplicatedURLs(raw)
        }

        if source == "konachan" || source == "4kwallpapers" {
            let primary = Self.deduplicatedURLs([
                wallpaper.thumbURL,
                wallpaper.smallThumbURL
            ])
            if !primary.isEmpty {
                return primary
            }
            return Self.deduplicatedURLs([wallpaper.originalThumbURL])
        }

        // Wallhaven（及未标 source 的默认 Wallhaven 项）：thumbs.original 是 th.wallhaven.cc/orig/ 缩略图
        let aspectRatio = CGFloat(wallpaper.effectiveAspectRatioValue)
        let isPortraitCard = aspectRatio < 0.95 || targetSize.height > targetSize.width * 1.05
        let candidates: [URL?] = isPortraitCard
            ? [
                wallpaper.originalThumbURL,
                wallpaper.thumbURL,
                wallpaper.smallThumbURL
            ]
            : [
                wallpaper.thumbURL,
                wallpaper.originalThumbURL,
                wallpaper.smallThumbURL
            ]

        return Self.deduplicatedURLs(candidates)
    }

    private static func isPixivOriginalURL(_ url: URL) -> Bool {
        url.host?.lowercased() == "i.pximg.net" && url.path.contains("/img-original/")
    }

    private static func pixivLighterThumbnailFallbackURL(from url: URL) -> URL? {
        guard url.host?.lowercased() == "i.pximg.net",
              url.absoluteString.contains("/c/480x960/") else {
            return nil
        }
        return URL(string: url.absoluteString.replacingOccurrences(of: "/c/480x960/", with: "/c/240x480/"))
    }

    private static func deduplicatedURLs(_ candidates: [URL?]) -> [URL] {
        var seen: Set<String> = []
        return candidates.compactMap { url in
            guard let url else { return nil }
            guard seen.insert(url.absoluteString).inserted else { return nil }
            return url
        }
    }

    private func layoutTopBadges(in bounds: CGRect) {
        let totalTopWidth = max(0, bounds.width - Layout.sidePadding * 2)
        let topY = bounds.height - Layout.topPadding
        let hasCategory = categoryBadge.hasContent
        let hasPurity = purityBadge.hasContent
        let hasResolution = resolutionBadge.hasContent
        let categorySize = hasCategory ? cachedCategoryBadgeSize : .zero
        let puritySize = hasPurity ? cachedPurityBadgeSize : .zero
        let resolutionSize = hasResolution ? cachedResolutionBadgeSize : .zero
        let badgeHeight = max(categorySize.height, puritySize.height, resolutionSize.height)

        let categoryWidth = hasCategory ? ceil(categorySize.width) : 0
        let purityWidth = hasPurity ? ceil(puritySize.width) : 0
        var resolutionWidth = hasResolution ? ceil(resolutionSize.width) : 0
        let resolutionSpacing: CGFloat = hasResolution ? Layout.tagSpacing : 0

        var showCategory = hasCategory
        var showPurity = hasPurity

        func leftWidth(category: Bool, purity: Bool) -> CGFloat {
            var width: CGFloat = 0
            if category { width += categoryWidth }
            if purity {
                if width > 0 { width += Layout.tagSpacing }
                width += purityWidth
            }
            return width
        }

        let resolutionReservedWidth = resolutionWidth + resolutionSpacing
        let leftAvailableWidth = max(0, totalTopWidth - resolutionReservedWidth)

        if showCategory && showPurity && leftWidth(category: true, purity: true) > leftAvailableWidth {
            showCategory = false
        }

        if showPurity && leftWidth(category: showCategory, purity: true) > leftAvailableWidth {
            if showCategory {
                showCategory = false
            } else {
                showPurity = false
            }
        }

        let activeLeftWidth = leftWidth(category: showCategory, purity: showPurity)
        if resolutionWidth > 0 {
            let maxResolutionWidth = max(0, totalTopWidth - activeLeftWidth - (activeLeftWidth > 0 ? Layout.tagSpacing : 0))
            resolutionWidth = min(resolutionWidth, maxResolutionWidth)
        }

        var nextX = Layout.sidePadding
        if showCategory {
            categoryBadge.frame = CGRect(
                x: nextX,
                y: topY - badgeHeight,
                width: categoryWidth,
                height: categorySize.height
            ).integral
            nextX += categoryWidth + (showPurity ? Layout.tagSpacing : 0)
        } else {
            categoryBadge.frame = .zero
        }

        if showPurity {
            purityBadge.frame = CGRect(
                x: nextX,
                y: topY - badgeHeight,
                width: purityWidth,
                height: puritySize.height
            ).integral
        } else {
            purityBadge.frame = .zero
        }

        if hasResolution, resolutionWidth > 0 {
            resolutionBadge.frame = CGRect(
                x: bounds.width - Layout.sidePadding - resolutionWidth,
                y: topY - badgeHeight,
                width: resolutionWidth,
                height: resolutionSize.height
            ).integral
        } else {
            resolutionBadge.frame = .zero
        }
    }

    private func layoutBottomBar(in bounds: CGRect) {
        var trailingX = bounds.width - Layout.bottomHPadding
        let statHeight = max(
            cachedViewsViewSize.height,
            cachedFavoritesViewSize.height,
            titleLabel.intrinsicContentSize.height
        )
        let centerY = floor((bounds.height - statHeight) * 0.5)

        if !viewsView.isHidden, cachedViewsViewSize != .zero {
            trailingX -= cachedViewsViewSize.width
            viewsView.frame = CGRect(
                x: trailingX,
                y: centerY,
                width: cachedViewsViewSize.width,
                height: cachedViewsViewSize.height
            )
            trailingX -= Layout.trailingSpacing
        }

        if !favoritesView.isHidden, cachedFavoritesViewSize != .zero {
            trailingX -= cachedFavoritesViewSize.width
            favoritesView.frame = CGRect(
                x: trailingX,
                y: centerY,
                width: cachedFavoritesViewSize.width,
                height: cachedFavoritesViewSize.height
            )
            trailingX -= Layout.trailingSpacing
        }

        if colorChip.hasContent, cachedColorChipSize != .zero {
            let maxColorWidth = max(
                0,
                trailingX - Layout.titleSpacing - Layout.bottomHPadding - Layout.minTitleWidth
            )
            if maxColorWidth >= cachedColorChipSize.width {
                trailingX -= cachedColorChipSize.width
                colorChip.frame = CGRect(
                    x: trailingX,
                    y: floor((bounds.height - cachedColorChipSize.height) * 0.5),
                    width: cachedColorChipSize.width,
                    height: cachedColorChipSize.height
                ).integral
                trailingX -= Layout.trailingSpacing
            } else {
                colorChip.frame = .zero
            }
        } else {
            colorChip.frame = .zero
        }

        let titleMaxWidth = max(0, trailingX - Layout.titleSpacing - Layout.bottomHPadding)
        let titleFrame = CGRect(
            x: Layout.bottomHPadding,
            y: floor((bounds.height - titleLabel.intrinsicContentSize.height) * 0.5),
            width: titleMaxWidth,
            height: titleLabel.intrinsicContentSize.height
        )
        titleLabel.frame = titleFrame.integral
    }

    override func applyTheme(isLightMode: Bool) {
        // 卡片底部信息栏与封面标签保持原版深色半透明质感 + 白字，只按浅/深背景微调外描边
        containerView.layer?.backgroundColor = NSColor(hexString: "1A1D24").withAlphaComponent(0.6).cgColor
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.9)
        let statSecondary = NSColor.white.withAlphaComponent(0.5)
        favoritesView.updateTint(currentIsFavorite ? NSColor(hexString: "FF5A7D") : statSecondary)
        viewsView.updateTint(statSecondary)
        categoryBadge.applyTheme(isLightMode: false)
        purityBadge.applyTheme(isLightMode: false)
        resolutionBadge.applyTheme(isLightMode: false)
        colorChip.applyTheme(isLightMode: false)
        if let wp = currentWallpaper {
            applyBorder(for: wp)
        } else {
            setNormalBorder(
                width: 1,
                color: isLightMode ? NSColor.black.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.08)
            )
        }
    }

    private func applyTheme() {
        applyTheme(isLightMode: isLightMode)
    }

    private func applyBorder(for wallpaper: Wallpaper) {
        switch wallpaper.purity.lowercased() {
        case "nsfw":
            setNormalBorder(width: 1.5, color: NSColor(hexString: "FF3B30"))
        case "sketchy":
            setNormalBorder(width: 1.5, color: NSColor(hexString: "FFB347"))
        default:
            setNormalBorder(
                width: 1,
                color: isLightMode ? NSColor.black.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.08)
            )
        }
    }

    private func fittingSize(for view: NSView) -> CGSize {
        let intrinsic = view.intrinsicContentSize
        let width = intrinsic.width != NSView.noIntrinsicMetric ? intrinsic.width : view.fittingSize.width
        let height = intrinsic.height != NSView.noIntrinsicMetric ? intrinsic.height : view.fittingSize.height

        return CGSize(width: ceil(max(0, width)), height: ceil(max(0, height)))
    }

    private var isLightMode: Bool {
        ArcBackgroundSettings.shared.isLightMode
    }

    private var primaryTextColor: NSColor {
        NSColor.white.withAlphaComponent(0.9)
    }

    private var secondaryStatColor: NSColor {
        NSColor.white.withAlphaComponent(0.5)
    }

    private func compactNumber(_ value: Int) -> String {
        if value >= 1_000_000 {
            return String(format: "%.1fM", Double(value) / 1_000_000)
        }
        if value >= 1_000 {
            return String(format: "%.1fK", Double(value) / 1_000)
        }
        return "\(value)"
    }
}

private final class WallpaperTagBadgeView: NSView {
    private let label: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedSystemFont(ofSize: 10, weight: .bold)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = true
        return label
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(label)

        applyTheme(isLightMode: ArcBackgroundSettings.shared.isLightMode)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(text: String) {
        label.stringValue = text
        isHidden = text.isEmpty
        label.invalidateIntrinsicContentSize()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func applyTheme(isLightMode: Bool) {
        label.textColor = isLightMode
            ? NSColor(hexString: "3A3E47")
            : NSColor.white.withAlphaComponent(0.82)
        layer?.backgroundColor = (isLightMode
            ? NSColor.white.withAlphaComponent(0.78)
            : NSColor.black.withAlphaComponent(0.3)).cgColor
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
    }

    override var intrinsicContentSize: NSSize {
        let labelSize = label.measuredTextSize()
        return NSSize(width: ceil(labelSize.width) + 16, height: 20)
    }

    override func layout() {
        super.layout()
        let labelSize = label.measuredTextSize()
        label.frame = CGRect(
            x: 8,
            y: floor((bounds.height - labelSize.height) * 0.5),
            width: max(0, bounds.width - 16),
            height: labelSize.height
        ).integral
    }

    var hasContent: Bool {
        !label.stringValue.isEmpty
    }
}

private final class WallpaperColorChipView: NSView {
    private let dotView: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.translatesAutoresizingMaskIntoConstraints = true
        return view
    }()

    private let label: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedSystemFont(ofSize: 10, weight: .bold)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = true
        return label
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(dotView)
        addSubview(label)

        applyTheme(isLightMode: ArcBackgroundSettings.shared.isLightMode)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(hex: String) {
        let normalized = hex.replacingOccurrences(of: "#", with: "").uppercased()
        label.stringValue = "#\(normalized)"
        dotView.layer?.backgroundColor = NSColor(hexString: normalized).cgColor
        dotView.layer?.cornerRadius = 4
        isHidden = normalized.isEmpty
        label.invalidateIntrinsicContentSize()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func applyTheme(isLightMode: Bool) {
        label.textColor = isLightMode
            ? NSColor(hexString: "3A3E47")
            : NSColor.white.withAlphaComponent(0.82)
        layer?.backgroundColor = (isLightMode
            ? NSColor.black.withAlphaComponent(0.06)
            : NSColor.black.withAlphaComponent(0.22)).cgColor
        layer?.cornerRadius = 11
        layer?.masksToBounds = true
        dotView.layer?.borderWidth = 0.5
        dotView.layer?.borderColor = (isLightMode
            ? NSColor.black.withAlphaComponent(0.18)
            : NSColor.white.withAlphaComponent(0.22)).cgColor
    }

    override var intrinsicContentSize: NSSize {
        let labelSize = label.measuredTextSize()
        let width = 8 + 8 + 6 + ceil(labelSize.width) + 12
        return NSSize(width: width, height: 22)
    }

    override func layout() {
        super.layout()
        let labelSize = label.measuredTextSize()
        let dotSize: CGFloat = 8
        let contentHeight = max(dotSize, labelSize.height)
        let contentOriginY = floor((bounds.height - contentHeight) * 0.5)
        dotView.frame = CGRect(
            x: 8,
            y: contentOriginY + floor((contentHeight - dotSize) * 0.5),
            width: dotSize,
            height: dotSize
        ).integral
        label.frame = CGRect(
            x: dotView.frame.maxX + 6,
            y: floor((bounds.height - labelSize.height) * 0.5),
            width: max(0, bounds.width - dotView.frame.maxX - 18),
            height: labelSize.height
        ).integral
    }

    var hasContent: Bool {
        !label.stringValue.isEmpty
    }
}

private final class WallpaperStatView: NSView {
    private let imageView = NSImageView()
    private let valueLabel: NSTextField = {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        return label
    }()

    private let symbolName: String

    init(symbolName: String) {
        self.symbolName = symbolName
        super.init(frame: .zero)
        wantsLayer = true
        imageView.translatesAutoresizingMaskIntoConstraints = true
        imageView.imageScaling = .scaleProportionallyDown
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            imageView.image = image.withSymbolConfiguration(.init(pointSize: 10, weight: .bold))
        }

        valueLabel.translatesAutoresizingMaskIntoConstraints = true
        addSubview(imageView)
        addSubview(valueLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(value: String, tint: NSColor) {
        valueLabel.stringValue = value
        valueLabel.textColor = tint
        imageView.contentTintColor = tint
        valueLabel.invalidateIntrinsicContentSize()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func updateTint(_ tint: NSColor) {
        valueLabel.textColor = tint
        imageView.contentTintColor = tint
    }

    func reset() {
        valueLabel.stringValue = ""
        let tint = NSColor.white.withAlphaComponent(0.5)
        valueLabel.textColor = tint
        imageView.contentTintColor = tint
        valueLabel.invalidateIntrinsicContentSize()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        let labelSize = valueLabel.measuredTextSize()
        return NSSize(width: 10 + 4 + ceil(labelSize.width) + 2, height: max(10, ceil(labelSize.height)))
    }

    override func layout() {
        super.layout()
        let labelSize = valueLabel.measuredTextSize()
        imageView.frame = CGRect(
            x: 0,
            y: floor((bounds.height - 10) * 0.5),
            width: 10,
            height: 10
        ).integral
        valueLabel.frame = CGRect(
            x: 14,
            y: floor((bounds.height - labelSize.height) * 0.5),
            width: max(0, bounds.width - 14),
            height: labelSize.height
        ).integral
    }
}

private extension NSTextField {
    func measuredTextSize() -> CGSize {
        let bounds = NSRect(
            x: 0,
            y: 0,
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        if let cell {
            let measured = cell.cellSize(forBounds: bounds)
            return CGSize(width: ceil(measured.width), height: ceil(measured.height))
        }
        let measured = attributedStringValue.size()
        return CGSize(width: ceil(measured.width), height: ceil(measured.height))
    }
}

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
