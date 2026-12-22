import AppKit

/// 库的每一页（包括混排的文件夹）使用同一种尺寸。坐标仍使用原瀑布流的取整和间距，
/// 但只按请求范围创建 attributes，不为切换列数构建、排序整本图库。
struct LibraryGridRows {
    let count: Int
    let columns: Int
    let first: CGRect
    let stride: CGSize

    func frame(_ index: Int) -> CGRect {
        first.offsetBy(dx: CGFloat(index % columns) * stride.width,
                       dy: CGFloat(index / columns) * stride.height)
    }

    func candidates(in rect: CGRect) -> Range<Int> {
        guard count > 0, !rect.isEmpty, stride.height > 0 else { return 0..<0 }
        let lastRow = CGFloat((count - 1) / columns)
        // 在换算为 Int 前限位，兼容 AppKit 的超大探测矩形。
        let lower = min(lastRow, max(0, floor((rect.minY - first.maxY) / stride.height)))
        let upper = min(lastRow, max(0, floor((rect.maxY - first.minY) / stride.height)))
        return Int(lower) * columns ..< min(count, (Int(upper) + 1) * columns)
    }
}

/// 网格布局代理协议
@MainActor
protocol ExploreGridCollectionViewLayoutDelegate: AnyObject {
    func collectionView(_ collectionView: NSCollectionView, aspectRatioForItemAt indexPath: IndexPath) -> CGFloat
}

/// 网格/瀑布流布局
/// 支持多列自适应，根据图片比例动态计算 Cell 高度
/// 参考 FlowVision 的 WaterfallLayout
final class ExploreGridCollectionViewLayout: NSCollectionViewLayout {

    weak var delegate: ExploreGridCollectionViewLayoutDelegate?

    private var cache: [NSCollectionViewLayoutAttributes] = []
    private var attributesByMinY: [NSCollectionViewLayoutAttributes] = []
    private var contentHeight: CGFloat = 0
    private var maxItemHeight: CGFloat = 0
    private var needsCacheRebuild = true
    private var lastPreparedWidth: CGFloat = 0
    private var lastPreparedItemCount: Int = -1
    private var lastPreparedHoverAllowance: CGFloat = -1
    /// 每列下一张卡片的起始 y。分页追加时直接从这里继续排布，
    /// 避免把已经显示过的全部 item 重新计算一遍。
    private var columnEndY: [CGFloat] = []
    private var lastPreparedColumnCount: Int = 0
    var preferredColumnCount: Int?
    var usesLibraryRows = false {
        didSet { if oldValue != usesLibraryRows { needsCacheRebuild = true } }
    }
    private var libraryRows: LibraryGridRows?

    var cachedItemCount: Int {
        libraryRows?.count ?? cache.count
    }

    var preparedWidth: CGFloat {
        lastPreparedWidth
    }

    /// 列数（根据容器宽度自动计算）
    var numberOfColumns: Int {
        if let preferredColumnCount, preferredColumnCount > 0 {
            return preferredColumnCount
        }
        guard let collectionView = collectionView else { return 3 }
        let width = collectionView.bounds.width
        if width > 1200 { return 4 }
        if width > 800 { return 3 }
        return 2
    }

    /// 列间距
    var columnSpacing: CGFloat = 16
    /// 行间距
    var rowSpacing: CGFloat = 16
    /// 内边距
    var contentInsets: NSEdgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 48, right: 2)
    /// item 内部预留给 hover 扩张的空间。视觉卡片不会被边缘裁切，常态间距保持不变。
    var hoverExpansionAllowance: CGFloat = 0
    /// 固定尺寸卡片（猜你喜欢 260×360 等）。非 nil 时忽略 delegate 比例，卡片保持
    /// 固定宽高，列块整体水平居中（还原 LazyVGrid 默认 .center + GridItem(.fixed)）；
    /// 容器宽度不足整块时按比例缩小避免裁切。该模式下数据总是整表替换，
    /// 不走分页追加路径（canAppend 由下方早退分支天然屏蔽）。
    var fixedCardSize: CGSize? = nil

    override func prepare() {
        rebuildCacheIfNeeded()
    }

    override func invalidateLayout() {
        needsCacheRebuild = true
        super.invalidateLayout()
    }

    private func rebuildCacheIfNeeded() {
        guard let collectionView = collectionView,
              let delegate = delegate else { return }

        let totalWidth = collectionView.bounds.width
        let itemCount = collectionView.numberOfItems(inSection: 0)
        let hoverAllowance = max(0, hoverExpansionAllowance)

        guard totalWidth > 0 else {
            libraryRows = nil
            cache.removeAll()
            attributesByMinY.removeAll()
            contentHeight = 0
            maxItemHeight = 0
            needsCacheRebuild = true
            return
        }

        let widthChanged = abs(totalWidth - lastPreparedWidth) > 0.5
        let hoverChanged = abs(hoverAllowance - lastPreparedHoverAllowance) > 0.5
        guard needsCacheRebuild ||
              widthChanged ||
              itemCount != lastPreparedItemCount ||
              hoverChanged else { return }

        libraryRows = nil
        if let fixedCardSize {
            rebuildFixedGridCache(
                fixedCardSize: fixedCardSize,
                totalWidth: totalWidth,
                itemCount: itemCount,
                hoverAllowance: hoverAllowance
            )
            return
        }

        let columnCount = numberOfColumns
        let availableWidth = totalWidth - contentInsets.left - contentInsets.right
        let rawCardWidth = floor(
            (availableWidth - columnSpacing * CGFloat(columnCount - 1) - hoverAllowance * 2) / CGFloat(columnCount)
        )
        let cardWidth = max(1, rawCardWidth)
        let itemWidth = cardWidth + hoverAllowance * 2

        if usesLibraryRows {
            let ratio = itemCount > 0 ? delegate.collectionView(collectionView,
                aspectRatioForItemAt: IndexPath(item: 0, section: 0)) : 1
            let height = round(cardWidth / (ratio > 0 ? ratio : 1))
            let rows = LibraryGridRows(count: itemCount, columns: columnCount,
                first: CGRect(x: contentInsets.left, y: contentInsets.top,
                              width: itemWidth, height: height + hoverAllowance * 2),
                stride: CGSize(width: cardWidth + columnSpacing, height: height + rowSpacing))
            libraryRows = rows
            cache.removeAll()
            attributesByMinY.removeAll()
            columnEndY.removeAll()
            contentHeight = (itemCount > 0 ? rows.frame(itemCount - 1).maxY : 0) + contentInsets.bottom
            lastPreparedColumnCount = columnCount
            lastPreparedWidth = totalWidth
            lastPreparedItemCount = itemCount
            lastPreparedHoverAllowance = hoverAllowance
            needsCacheRebuild = false
            return
        }

        // 每列的 x 偏移
        var xOffset: [CGFloat] = []
        for column in 0..<columnCount {
            xOffset.append(contentInsets.left + CGFloat(column) * (cardWidth + columnSpacing))
        }

        // NSCollectionView 的分页插入只增加尾部 item。保留旧属性和列尾，
        // 只为新 item 计算 frame；这段路径是滚动到底部时的关键帧优化。
        let canAppend = !needsCacheRebuild
            && !widthChanged
            && !hoverChanged
            && itemCount > lastPreparedItemCount
            && cache.count == lastPreparedItemCount
            && columnEndY.count == columnCount
            && lastPreparedColumnCount == columnCount

        if canAppend {
            let newAttributes = appendAttributes(
                from: lastPreparedItemCount,
                to: itemCount,
                xOffset: xOffset,
                cardWidth: cardWidth,
                itemWidth: itemWidth,
                columnCount: columnCount,
                hoverAllowance: hoverAllowance
            )
            cache.append(contentsOf: newAttributes)
            mergeAttributesByMinY(newAttributes)
            lastPreparedItemCount = itemCount
            lastPreparedWidth = totalWidth
            lastPreparedHoverAllowance = hoverAllowance
            return
        }

        cache.removeAll(keepingCapacity: true)
        attributesByMinY.removeAll(keepingCapacity: true)
        contentHeight = 0
        maxItemHeight = 0

        // 每列的 y 偏移
        var yOffset: [CGFloat] = .init(repeating: contentInsets.top, count: columnCount)

        for item in 0..<itemCount {
            let indexPath = IndexPath(item: item, section: 0)

            // 根据图片比例计算高度
            let aspectRatio = delegate.collectionView(collectionView, aspectRatioForItemAt: indexPath)
            let safeAspectRatio = aspectRatio > 0 ? aspectRatio : 1.0
            let cardHeight = round(cardWidth / safeAspectRatio)
            let itemHeight = cardHeight + hoverAllowance * 2
            maxItemHeight = max(maxItemHeight, itemHeight)

            // 找到最短的列
            let minYOffset = yOffset.min() ?? 0
            let column = yOffset.firstIndex(of: minYOffset) ?? 0

            let frame = CGRect(
                x: xOffset[column],
                y: yOffset[column],
                width: itemWidth,
                height: itemHeight
            )

            let attributes = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
            attributes.frame = frame
            cache.append(attributes)

            contentHeight = max(contentHeight, frame.maxY)
            yOffset[column] += cardHeight + rowSpacing
        }

        columnEndY = yOffset
        lastPreparedColumnCount = columnCount
        contentHeight += contentInsets.bottom
        attributesByMinY = cache.sorted {
            if abs($0.frame.minY - $1.frame.minY) > 0.5 {
                return $0.frame.minY < $1.frame.minY
            }
            return $0.frame.minX < $1.frame.minX
        }
        lastPreparedWidth = totalWidth
        lastPreparedItemCount = itemCount
        lastPreparedHoverAllowance = hoverAllowance
        needsCacheRebuild = false
    }

    /// 固定尺寸卡片网格：所有卡片同宽同高、按行铺满、整块水平居中。
    private func rebuildFixedGridCache(
        fixedCardSize: CGSize,
        totalWidth: CGFloat,
        itemCount: Int,
        hoverAllowance: CGFloat
    ) {
        let columnCount = max(1, numberOfColumns)
        let interColumnSpacing = columnSpacing * CGFloat(max(0, columnCount - 1))
        let availableWidth = totalWidth - contentInsets.left - contentInsets.right

        let blockWidth = fixedCardSize.width * CGFloat(columnCount) + interColumnSpacing
        let cardWidth: CGFloat
        let cardHeight: CGFloat
        let leadingX: CGFloat
        if availableWidth >= blockWidth {
            // 容器装得下整块：保持固定卡片尺寸，列块居中（LazyVGrid .center 对齐）
            cardWidth = fixedCardSize.width
            cardHeight = fixedCardSize.height
            leadingX = contentInsets.left + (availableWidth - blockWidth) / 2
        } else {
            // 容器过窄：按比例缩小铺满，避免横向裁切（退化场景）
            cardWidth = max(1, floor((availableWidth - interColumnSpacing) / CGFloat(columnCount)))
            cardHeight = round(cardWidth * fixedCardSize.height / max(1, fixedCardSize.width))
            leadingX = contentInsets.left
        }

        let itemWidth = cardWidth + hoverAllowance * 2
        let itemHeight = cardHeight + hoverAllowance * 2
        maxItemHeight = itemHeight

        cache.removeAll(keepingCapacity: true)
        attributesByMinY.removeAll(keepingCapacity: true)
        contentHeight = 0

        for item in 0..<itemCount {
            let column = item % columnCount
            let row = item / columnCount
            let frame = CGRect(
                x: leadingX + CGFloat(column) * (cardWidth + columnSpacing),
                y: contentInsets.top + CGFloat(row) * (cardHeight + rowSpacing),
                width: itemWidth,
                height: itemHeight
            )
            let attributes = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: item, section: 0))
            attributes.frame = frame
            cache.append(attributes)
            contentHeight = max(contentHeight, frame.maxY)
        }

        contentHeight += contentInsets.bottom
        attributesByMinY = cache.sorted {
            if abs($0.frame.minY - $1.frame.minY) > 0.5 {
                return $0.frame.minY < $1.frame.minY
            }
            return $0.frame.minX < $1.frame.minX
        }
        columnEndY = []
        lastPreparedColumnCount = columnCount
        lastPreparedWidth = totalWidth
        lastPreparedItemCount = itemCount
        lastPreparedHoverAllowance = hoverAllowance
        needsCacheRebuild = false
    }

    /// 仅计算分页追加的尾部 item。`columnEndY` 保存的是上一轮布局每列的
    /// 下一起始 y，因此不会改变既有卡片位置，也不会造成滚动位置跳动。
    private func appendAttributes(
        from startIndex: Int,
        to endIndex: Int,
        xOffset: [CGFloat],
        cardWidth: CGFloat,
        itemWidth: CGFloat,
        columnCount: Int,
        hoverAllowance: CGFloat
    ) -> [NSCollectionViewLayoutAttributes] {
        guard startIndex < endIndex,
              columnEndY.count == columnCount,
              let collectionView,
              let delegate else {
            return []
        }

        var newAttributes: [NSCollectionViewLayoutAttributes] = []
        newAttributes.reserveCapacity(endIndex - startIndex)

        // contentHeight 已包含 bottom inset；追加前先还原到最后一张卡片的底部。
        var contentHeightWithoutBottomInset = max(0, contentHeight - contentInsets.bottom)

        for item in startIndex..<endIndex {
            let indexPath = IndexPath(item: item, section: 0)
            let aspectRatio = delegate.collectionView(collectionView, aspectRatioForItemAt: indexPath)
            let safeAspectRatio = aspectRatio > 0 ? aspectRatio : 1.0
            let cardHeight = round(cardWidth / safeAspectRatio)
            let itemHeight = cardHeight + hoverAllowance * 2

            let minYOffset = columnEndY.min() ?? contentInsets.top
            let column = columnEndY.firstIndex(of: minYOffset) ?? 0
            let frame = CGRect(
                x: xOffset[column],
                y: columnEndY[column],
                width: itemWidth,
                height: itemHeight
            )

            let attributes = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
            attributes.frame = frame
            newAttributes.append(attributes)

            columnEndY[column] += cardHeight + rowSpacing
            contentHeightWithoutBottomInset = max(contentHeightWithoutBottomInset, frame.maxY)
            maxItemHeight = max(maxItemHeight, itemHeight)
        }

        contentHeight = contentHeightWithoutBottomInset + contentInsets.bottom
        return newAttributes
    }

    /// `layoutAttributesForElements(in:)` 依赖按 y 排序的索引。追加项可能落在
    /// 不同列的旧项之间，所以做线性 merge，避免对整个数组再次 O(n log n) 排序。
    private func mergeAttributesByMinY(_ newAttributes: [NSCollectionViewLayoutAttributes]) {
        guard !newAttributes.isEmpty else { return }

        let sortedNew = newAttributes.sorted {
            if abs($0.frame.minY - $1.frame.minY) > 0.5 {
                return $0.frame.minY < $1.frame.minY
            }
            return $0.frame.minX < $1.frame.minX
        }

        var merged: [NSCollectionViewLayoutAttributes] = []
        merged.reserveCapacity(attributesByMinY.count + sortedNew.count)

        var oldIndex = 0
        var newIndex = 0
        while oldIndex < attributesByMinY.count || newIndex < sortedNew.count {
            if newIndex == sortedNew.count {
                merged.append(contentsOf: attributesByMinY[oldIndex...])
                break
            }
            if oldIndex == attributesByMinY.count {
                merged.append(contentsOf: sortedNew[newIndex...])
                break
            }

            let old = attributesByMinY[oldIndex]
            let new = sortedNew[newIndex]
            let newComesFirst: Bool
            if abs(old.frame.minY - new.frame.minY) > 0.5 {
                newComesFirst = new.frame.minY < old.frame.minY
            } else {
                newComesFirst = new.frame.minX < old.frame.minX
            }
            if newComesFirst {
                merged.append(new)
                newIndex += 1
            } else {
                merged.append(old)
                oldIndex += 1
            }
        }
        attributesByMinY = merged
    }

    override var collectionViewContentSize: NSSize {
        rebuildCacheIfNeeded()
        guard let collectionView = collectionView else {
            return NSSize(width: 100, height: 100)
        }
        return NSSize(width: collectionView.bounds.width, height: contentHeight)
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        rebuildCacheIfNeeded()
        if let libraryRows {
            return libraryRows.candidates(in: rect).compactMap { item in
                let frame = libraryRows.frame(item)
                guard frame.intersects(rect) else { return nil }
                let attr = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: item, section: 0))
                attr.frame = frame
                return attr
            }
        }
        guard !attributesByMinY.isEmpty else { return [] }

        var visibleAttributes: [NSCollectionViewLayoutAttributes] = []
        visibleAttributes.reserveCapacity(32)
        let searchStartY = rect.minY - maxItemHeight - rowSpacing
        let startIndex = lowerBoundForMinY(searchStartY)

        for index in startIndex..<attributesByMinY.count {
            let attributes = attributesByMinY[index]
            let frame = attributes.frame

            if frame.minY > rect.maxY {
                break
            }
            if frame.intersects(rect) {
                visibleAttributes.append(attributes)
            }
        }

        return visibleAttributes
    }

    private func lowerBoundForMinY(_ targetMinY: CGFloat) -> Int {
        var low = 0
        var high = attributesByMinY.count

        while low < high {
            let mid = (low + high) / 2
            if attributesByMinY[mid].frame.minY < targetMinY {
                low = mid + 1
            } else {
                high = mid
            }
        }

        return low
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        rebuildCacheIfNeeded()
        if let libraryRows {
            guard indexPath.section == 0, (0..<libraryRows.count).contains(indexPath.item) else { return nil }
            let attr = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
            attr.frame = libraryRows.frame(indexPath.item)
            return attr
        }
        guard indexPath.item < cache.count else { return nil }
        return cache[indexPath.item]
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        guard let collectionView = collectionView else { return false }
        return newBounds.width != collectionView.bounds.width
    }

    // MARK: - 拖拽落点（我的库「编辑态拖拽排序」依赖）

    /// 把 hover 点换算成「插入到第 index 张之前」的 inter-item gap 落点。
    /// NSCollectionView 只有在布局给出落点属性后才会向 delegate 提出 drop 提案
    /// （`validateDrop`）；自定义布局不实现本方法时恒为 nil，collection view 推断不出落点，
    /// drop 永远不会发生 —— 表现为卡片能拖起来、松手毫无反应。
    override func layoutAttributesForDropTarget(at pointInCollectionView: NSPoint) -> NSCollectionViewLayoutAttributes? {
        rebuildCacheIfNeeded()
        guard cachedItemCount > 0 else { return nil }
        let item = insertionIndex(for: pointInCollectionView)
        let attributes = NSCollectionViewLayoutAttributes(
            forInterItemGapBefore: IndexPath(item: item, section: 0)
        )
        // 指示器直接按这里返回的 frame 绘制，必须一并带上（默认是 .zero，会看不见）。
        attributes.frame = insertionIndicatorFrame(before: item)
        return attributes
    }

    /// 插入指示条位置：贴在目标卡片左缘的一道竖条；追加到末尾时贴最后一张卡片右缘。
    /// collection view 用这个 frame 绘制内置的 inter-item gap 指示器。
    override func layoutAttributesForInterItemGap(before indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        rebuildCacheIfNeeded()
        guard cachedItemCount > 0 else { return nil }
        let attributes = NSCollectionViewLayoutAttributes(forInterItemGapBefore: indexPath)
        attributes.frame = insertionIndicatorFrame(before: indexPath.item)
        return attributes
    }

    /// 卡片左半 → 插到它前面；右半 → 插到它后面（等价于下一张之前）。
    /// 点落在所有卡片下方（网格空白/底部留白）→ 追加到末尾；
    /// 其余情况取视口内最近的一张做左右半判定。
    private func insertionIndex(for point: NSPoint) -> Int {
        let itemCount = cachedItemCount
        guard let collectionView else { return itemCount }
        // 只扫视口附近：bounds 是整个文档高度，大库 hover 每帧都会遍历全部 item 的布局属性。
        let visible = collectionView.visibleRect
        let probeBase = visible.isEmpty ? collectionView.bounds : visible
        let probeRect = probeBase.insetBy(dx: -columnSpacing, dy: -rowSpacing)
        var nearest: NSCollectionViewLayoutAttributes?
        var nearestDistance = CGFloat.greatestFiniteMagnitude
        var lowestMaxY = -CGFloat.greatestFiniteMagnitude

        for attributes in layoutAttributesForElements(in: probeRect) {
            let frame = attributes.frame
            lowestMaxY = max(lowestMaxY, frame.maxY)
            if frame.contains(point) {
                let item = attributes.indexPath?.item ?? 0
                return point.x > frame.midX ? item + 1 : item
            }
            let dx = max(max(frame.minX - point.x, point.x - frame.maxX), 0)
            let dy = max(max(frame.minY - point.y, point.y - frame.maxY), 0)
            let distance = dx * dx + dy * dy
            if distance < nearestDistance {
                nearestDistance = distance
                nearest = attributes
            }
        }

        // 拖到所有卡片下方 = 排到最后
        if point.y > lowestMaxY { return itemCount }
        guard let nearest, let item = nearest.indexPath?.item else { return itemCount }
        return point.x > nearest.frame.midX ? item + 1 : item
    }

    private func insertionIndicatorFrame(before item: Int) -> NSRect {
        let thickness: CGFloat = 3
        let verticalInset: CGFloat = 6

        let cardFrame: NSRect
        if item < cachedItemCount {
            cardFrame = libraryRows?.frame(item) ?? cache[item].frame
            return NSRect(
                x: cardFrame.minX - thickness - 2,
                y: cardFrame.minY + verticalInset,
                width: thickness,
                height: max(1, cardFrame.height - verticalInset * 2)
            )
        }

        // 追加到末尾：贴最后一张卡片右缘（瀑布流里最后一张所在列就是新卡片会落下的列）
        guard let last = libraryRows?.frame(cachedItemCount - 1) ?? cache.last?.frame else { return .zero }
        return NSRect(
            x: last.maxX + 2,
            y: last.minY + verticalInset,
            width: thickness,
            height: max(1, last.height - verticalInset * 2)
        )
    }

}
