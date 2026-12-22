import SwiftUI
import AppKit

/// 同一份有序 ID 同时服务于拖放、视口恢复与键盘定位，不在视图更新时重扫。
final class LibraryGridIndex {
    let ids: [String]
    let positions: [String: Int]

    init(_ ids: [String]) {
        self.ids = ids
        positions = Dictionary(ids.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
    }

    func range(from anchor: String?, to target: String) -> Set<String> {
        guard let end = positions[target] else { return [] }
        let start = anchor.flatMap { positions[$0] } ?? end
        return Set(ids[min(start, end)...max(start, end)])
    }

    func destination(from focus: String?, firstVisible: Int, delta: Int) -> Int? {
        guard !ids.isEmpty else { return nil }
        let proposed = focus.flatMap { positions[$0] }.map { $0 + delta } ?? firstVisible
        return min(ids.count - 1, max(0, proposed))
    }
}

struct LibraryGridDensity {
    private static func baseline(width: CGFloat, anime: Bool) -> Int {
        anime ? (width > 1200 ? 5 : (width > 800 ? 4 : 3))
              : (width >= 1024 ? 4 : (width >= 750 ? 3 : 2))
    }

    /// 缩窗后原偏移可能已超出容量。由实际列数倒推下一档，反向捏合不必先消耗越界档位。
    static func nextAdjustment(width: CGFloat, current: Int, delta: Int, anime: Bool) -> Int? {
        let desired = current + delta
        let adjustment = desired - baseline(width: width, anime: anime)
        guard (-3...3).contains(adjustment),
              columns(width: width, adjustment: adjustment, anime: anime) == desired else { return nil }
        return adjustment
    }

    static func columns(width: CGFloat, adjustment: Int, anime: Bool) -> Int {
        let spacing: CGFloat = anime ? 12 : 9
        let minimum: CGFloat = anime ? 130 : 172
        let capacity = max(1, Int((width + spacing) / (minimum + spacing)))
        return min(capacity, max(1, baseline(width: width, anime: anime) + adjustment))
    }
}

struct LibraryGridPage: Hashable {
    var scope = ""
    var filter = ""
    var query = ""
}

/// 手指位移只参与合成，不出版面状态；只有松手才用短程速度预测选择目标列数。
struct LibraryPinch {
    let columns: Int
    let limits: ClosedRange<Int>
    let pivot: CGPoint
    private(set) var travel: CGFloat = 0
    private(set) var velocity: CGFloat = 0
    private(set) var sampledAt: TimeInterval = 0

    mutating func sample(_ delta: CGFloat, at time: TimeInterval) {
        guard delta.isFinite, time.isFinite else { return }
        let dt = time - sampledAt
        if sampledAt > 0, dt > 0, dt < 0.08 {
            let speed = min(3, max(-3, delta / dt))
            velocity = speed * 0.55 + (speed * velocity < 0 ? 0 : velocity * 0.45)
        } else { velocity = 0 }
        sampledAt = time
        // 饱和时不积累越界量，反向立即跟手。
        let lower = -CGFloat(limits.upperBound - columns) * 0.20 - 0.10
        let upper = CGFloat(columns - limits.lowerBound) * 0.20 + 0.10
        travel = min(upper, max(lower, travel + delta))
    }

    func destination(at time: TimeInterval) -> Int {
        let projected = time - sampledAt < 0.08 ? velocity * 0.024 : 0
        let steps = Int(((travel + projected) / 0.20).rounded())
        return min(limits.upperBound, max(limits.lowerBound, columns - steps))
    }

    var scale: CGFloat {
        let atEdge = travel > 0 ? columns == limits.lowerBound : columns == limits.upperBound
        let span: CGFloat = atEdge ? 0.055 : (travel < 0 ? 0.29 : 0.76)
        return 1 + span * tanh(travel / span)
    }

    func magnified(_ rect: CGRect, scale: CGFloat) -> CGRect {
        let x: CGFloat = pivot.x + (rect.origin.x - pivot.x) * scale
        let y: CGFloat = pivot.y + (rect.origin.y - pivot.y) * scale
        let size = CGSize(width: rect.size.width * scale, height: rect.size.height * scale)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
}

struct LibraryGridAnchor {
    let id: String
    let distance: CGFloat
    let offset: CGFloat

    func target(in index: LibraryGridIndex, origin: (Int) -> CGFloat?) -> CGFloat {
        guard let position = index.positions[id], let y = origin(position) else { return offset }
        return max(0, y + distance)
    }
}

@MainActor
final class LibraryGridSession {
    weak var coordinator: ExploreGridCoordinator?
    weak var hostView: NSView?
    var isActive = false
    var anchors: [LibraryGridPage: LibraryGridAnchor] = [:]
    var paths: [String: [String]] = [:]
}

/// 空库没有 NSCollectionView，仍须将 ⌘F 限定在库所在的实际窗口。
struct LibraryWindowAnchor: NSViewRepresentable {
    let session: LibraryGridSession
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        session.hostView = view
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { session.hostView = nsView }
}

struct LibraryGridPresentation {
    let index: LibraryGridIndex
    let selection: Set<String>
    let page: LibraryGridPage
    let session: LibraryGridSession
    let acceptsInput: () -> Bool
    let select: (Set<String>, Bool, Bool) -> Void
    let densityLimits: (CGFloat) -> ClosedRange<Int>
    let allowsPinch: () -> Bool
    let changeDensity: (Int) -> Bool
}

/// 通用 NSCollectionView 桥接容器
/// 将 NSCollectionView + Cell 复用接入 SwiftUI，替换 LazyVGrid 实现 60fps 滚动
struct ExploreGridContainer: NSViewRepresentable {
    /// 数据项总数
    var itemCount: () -> Int
    /// 指定索引的宽高比（宽/高）
    var aspectRatio: (Int) -> CGFloat
    /// 配置 Cell（设置图片、标签、文字等）
    var configureCell: (ExploreGridItem, Int) -> Void
    /// Cell 类型（各页面自定义子类）
    var cellClass: ExploreGridItem.Type
    /// 混排网格：按 index 返回 cell 类（如我的库「文件夹 + 项目」混排），
    /// `cellClass` 作为兜底。可能返回的所有类都要列在 `additionalCellClasses` 中。
    var cellClassForItem: ((Int) -> ExploreGridItem.Type)? = nil
    /// `cellClassForItem` 可能返回的其余 cell 类；集合变化时整表 reloadData。
    var additionalCellClasses: [ExploreGridItem.Type] = []
    /// 统一列/行间距；nil 用布局默认 16（我的库动漫网格传 12）。
    var gridSpacing: CGFloat? = nil
    /// 点击回调
    var onSelect: ((Int) -> Void)?
    /// 点击前捕获当前已显示封面的共享转场源；nil 的页面完全沿用旧点击路径。
    var onSelectionSource: ((Int, CardTransitionSource?) -> Void)? = nil
    /// Selection-only identity must not activate the O(N) reorder reconciliation path in explore grids.
    var selectionItemIdentifier: ((Int) -> String)? = nil
    /// 可见区域变化回调
    var onVisibleItemsChange: ((Set<IndexPath>) -> Void)?
    /// 滚动偏移回调，用于 SwiftUI 外层显示返回顶部等轻量状态。
    var onScrollOffsetChange: ((CGFloat) -> Void)?
    /// 触底加载回调
    var onReachBottom: () -> Void
    /// 外部递增该值时滚回顶部。
    var scrollToTopToken: Int = 0
    /// 外部递增该值时恢复到指定滚动偏移。用于重建 NSCollectionView 后无跳动恢复原阅读位置。
    var restoreScrollToken: Int = 0
    var restoreScrollOffset: CGFloat = 0
    /// 数据内容变化但数量不变时，递增该值强制刷新可见 Cell。
    var reloadToken: Int = 0
    /// 外部视图重新变为可见时递增，强制刷新 AppKit header 与布局。
    var layoutRefreshToken: Int = 0
    /// 页面真正出现在窗口后递增，触发一次更强的 AppKit 刷新。
    var visibilityRefreshToken: Int = 0
    /// 当 false 时，网格只负责内容渲染与高度汇报，外层页面接管整体滚动。
    var allowsScrolling: Bool = true
    /// 汇报当前内容高度，供外层在单一滚动容器里布局。
    var onContentHeightChange: ((CGFloat) -> Void)? = nil
    /// 当前页面是否处于前台可见状态。用于 keep-alive tab 切回时显式触发 AppKit 网格刷新。
    var isVisible: Bool = true
    /// SwiftUI 外层确认后的容器宽度。切换 tab / 调整窗口时，直接把稳定宽度传给 AppKit，
    /// 避免仅依赖 NSScrollView 暂态 bounds 导致空布局。
    var layoutWidth: CGFloat = 0
    /// 允许不同页面显式指定列数，避免被共享布局的默认阈值覆盖。
    var gridColumnCount: Int? = nil
    /// 给 hover 预留在 item 内部的扩张空间。当前 hover 对齐我的库卡片，只做 1.01 中心缩放，
    /// 不再改变布局宽度，所以默认不预留，保持和媒体探索页相同的宽度/列数计算。
    var hoverExpansionAllowance: CGFloat = 0
    /// 网格内边距。`nil` 表示沿用 `ExploreGridCollectionViewLayout` 默认值
    /// `(top: 0, left: 2, bottom: 48, right: 2)`。壁纸探索页等需要紧贴上下边的场景显式传 `.zero`。
    var contentInsets: NSEdgeInsets? = nil
    /// 顶部 header 还剩多少高度未收起。>0 时向下滚优先收 header，网格锁在 y=0。
    var headerCollapseRemaining: CGFloat = 0
    /// 顶部 header 已收起高度。网格在顶部且此值>0 时，向上滚优先展开 header。
    var headerCollapseConsumed: CGFloat = 0
    /// 滚轮驱动的 header 收起增量：`>0` 收起，`<0` 展开。
    var onHeaderCollapseDelta: ((CGFloat) -> Void)? = nil
    /// 外部递增时，把 `pendingScrollDown` 应用到网格（header 区域滚轮余量）。
    var externalScrollDownToken: Int = 0
    var pendingScrollDown: CGFloat = 0
    /// 已消费 pending 后回调，供 SwiftUI 清零，避免重复应用。
    var onPendingScrollDownConsumed: (() -> Void)? = nil
    // MARK: 拖拽（可选，我的库网格使用；其余页面保持 nil 完全不受影响）
    /// 拖拽源：返回该 item 的粘贴板负载；返回 nil 表示该 item 不作为拖拽源。
    var pasteboardWriterForItem: ((Int) -> NSPasteboardWriting?)? = nil
    /// 编辑态拖拽排序：drop 校验。`targetIndex` = 插入到该 index 之前，
    /// `== itemCount` 表示追加到末尾。返回 false 表示当前不接受排序 drop。
    var onValidateReorderDrop: (([String], Int) -> Bool)? = nil
    /// 编辑态拖拽排序：drop 落地，返回是否消费。
    var onPerformReorderDrop: (([String], Int) -> Bool)? = nil
    /// 稳定 ID（可选）。提供后，数量不变但顺序变化（拖拽排序落地）会用移动动画把卡片滑到新位置，
    /// 而不是原地换内容。nil 的页面行为不变。
    var itemIdentifier: ((Int) -> String)? = nil
    /// 固定尺寸卡片（猜你喜欢 260×360 等）。非 nil 时布局忽略 aspectRatio，
    /// 卡片保持固定宽高且列块居中。见 `ExploreGridCollectionViewLayout.fixedCardSize`。
    var fixedCardSize: CGSize? = nil
    /// Escape 键回调。NSCollectionView 抢占 first responder 后 SwiftUI 的
    /// onKeyPress 不再收到事件，这里从 NSScrollView.keyDown 兜底转发。
    var onEscape: (() -> Void)? = nil
    var library: LibraryGridPresentation? = nil

    func makeNSView(context: Context) -> NSScrollView {
        AppLogger.throttled(.error, .general, key: "tabtrace.grid.makeNSView", interval: 2,
            "[TabTrace] 5.grid makeNSView | items=\(itemCount()) scrolling=\(allowsScrolling ? 1 : 0)")
        return context.coordinator.scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let previousParent = coordinator.parent
        let layoutWidthChanged = abs(layoutWidth - previousParent.layoutWidth) > 0.5
        let hoverAllowanceChanged = abs(hoverExpansionAllowance - previousParent.hoverExpansionAllowance) > 0.5
        let columnCountChanged = gridColumnCount != previousParent.gridColumnCount
        let contentInsetsChanged = !insetsEqual(contentInsets, previousParent.contentInsets)
        let visibilityChanged = isVisible != previousParent.isVisible
        let cellClassChanged = previousParent.cellClass != cellClass
            || previousParent.additionalCellClasses.map(ObjectIdentifier.init)
                != additionalCellClasses.map(ObjectIdentifier.init)
        let scrollingModeChanged = allowsScrolling != previousParent.allowsScrolling
        if visibilityChanged {
            AppLogger.throttled(.error, .general, key: "tabtrace.grid.visibility", interval: 2,
                "[TabTrace] 5.grid visibility | visible=\(isVisible ? 1 : 0) items=\(itemCount()) width=\(Int(layoutWidth))")
        }
        let restoreLibrary = library.map { state in
            isVisible && (state.session.coordinator !== coordinator || visibilityChanged || columnCountChanged
                || previousParent.library?.page != state.page || restoreScrollToken != coordinator.lastRestoreScrollToken)
        } ?? false
        if library != nil, restoreLibrary || visibilityChanged { coordinator.captureLibraryAnchor() }
        coordinator.parent = self
        if library != nil || previousParent.library != nil {
            coordinator.syncLibraryZoom(from: previousParent, geometryChanged: layoutWidthChanged ||
                hoverAllowanceChanged || contentInsetsChanged || cellClassChanged || visibilityChanged)
        }
        if isVisible { library?.session.coordinator = coordinator }
        if let library, previousParent.library?.page != library.page || visibilityChanged ||
            previousParent.library?.index !== library.index {
            coordinator.syncLibraryFocus(reset: previousParent.library?.page != library.page || !isVisible)
        }
        coordinator.syncHeaderCollapseStateFromParent()
        coordinator.syncGridSpacingIfNeeded(gridSpacing)
        coordinator.syncReorderDropRegistrationIfNeeded()
        coordinator.syncClickDeferralIfNeeded()
        let layoutRefreshChanged = layoutRefreshToken != coordinator.lastLayoutRefreshToken
        let visibilityRefreshChanged = visibilityRefreshToken != coordinator.lastVisibilityRefreshToken

        if contentInsetsChanged {
            coordinator.applyContentInsetsIfNeeded()
        }

        if cellClassChanged {
            coordinator.registerCellClassesIfNeeded(cellClass, additional: additionalCellClasses)
        }

        coordinator.configureScrollingMode(allowsScrolling)

        // 不再用 isHidden 驱动可见性恢复。
        // SwiftUI keep-alive 只是把整页 opacity 设为 0；这里如果再同步到 AppKit isHidden，
        // NSCollectionView 在 hide/unhide 期间更容易丢失顶部可视 item 的布局/显示状态。
        // 改为直接把可见性变化通知 coordinator，由它决定暂停与恢复时机。
        if scrollView.isHidden {
            scrollView.isHidden = false
        }
        if visibilityChanged {
            coordinator.visibilityDidChange(isVisible: isVisible)
        }

        if layoutRefreshChanged {
            coordinator.lastLayoutRefreshToken = layoutRefreshToken
            coordinator.viewportDidResize()
        } else if layoutWidthChanged || hoverAllowanceChanged || columnCountChanged || scrollingModeChanged {
            if layoutWidthChanged || hoverAllowanceChanged || columnCountChanged {
                coordinator.viewportDidResize()
            }
            if scrollingModeChanged {
                coordinator.viewportDidResize()
            }
        }

        if visibilityRefreshChanged {
            coordinator.lastVisibilityRefreshToken = visibilityRefreshToken
            coordinator.forceVisibilityRefresh()
        }

        let newCount = itemCount()
        let reloadRequested = reloadToken != coordinator.lastReloadToken

        // 注意：reloadData / performBatchUpdates 是延迟到下一个 run loop 执行的。
        // lastItemCount 在延迟块实际执行时才更新，确保后续 updateNSView 调用能正确触发 reload。
        if cellClassChanged {
            AppLogger.throttled(.error, .general, key: "tabtrace.grid.reload", interval: 2,
                "[TabTrace] 6.grid reload | reason=cellClass items=\(newCount)")
            coordinator.reloadData()
        } else if newCount != coordinator.lastItemCount {
            let oldCount = coordinator.lastItemCount
            let isAppendOnly = library == nil && cellClassForItem == nil
                && !reloadRequested
                && coordinator.isAppendOnlyPrefixPreserved(oldCount: oldCount, newCount: newCount)
            AppLogger.throttled(.error, .general, key: "tabtrace.grid.reload", interval: 2,
                "[TabTrace] 6.grid reload | reason=count \(oldCount)->\(newCount) append=\(isAppendOnly ? 1 : 0)")

            // 仅在确认前缀未变（真正分页追加）且非混排网格时走增量插入；
            // 重置/筛选/搜索导致 13→24 增长时前缀已换，必须整表 reloadData，否则前 13 张旧卡片残留不刷新。
            if isAppendOnly {
                coordinator.performBatchUpdates(insertedCount: newCount - oldCount, oldCount: oldCount)
            } else {
                coordinator.reloadData()
            }
        } else if let library, let previous = previousParent.library,
                  library.index === previous.index, !reloadRequested {
            coordinator.refreshLibrarySelection(previous: previous.selection, current: library)
        } else if coordinator.reconcileItemOrderIfNeeded() {
            // 已按 ID 顺序差异安排了移动动画或整屏重配，动画结束会顺带重配可见 cell。
        } else if coordinator.hasContentFingerprintChanged(count: newCount) {
            // 同数量整表替换（如 24→24 重置/切分类/切排序）：必须 reloadData 刷新全表内容与布局。
            AppLogger.throttled(.error, .general, key: "tabtrace.grid.reload", interval: 2,
                "[TabTrace] 6.grid reload | reason=fingerprint items=\(newCount)")
            coordinator.reloadData()
        } else if reloadRequested || (library != nil && library?.index.ids != previousParent.library?.index.ids) {
            coordinator.refreshVisibleItems()
        } else if let library, let previous = previousParent.library {
            coordinator.refreshLibrarySelection(previous: previous.selection, current: library)
        }

        coordinator.lastReloadToken = reloadToken

        if restoreLibrary { coordinator.scheduleLibraryRestore() }
        if library == nil, scrollToTopToken != coordinator.lastScrollToTopToken {
            coordinator.lastScrollToTopToken = scrollToTopToken
            coordinator.scrollToTop()
        }

        if restoreScrollToken != coordinator.lastRestoreScrollToken {
            coordinator.lastRestoreScrollToken = restoreScrollToken
            if library == nil { coordinator.restoreScrollOffset(restoreScrollOffset) }
        }

        if externalScrollDownToken != coordinator.lastExternalScrollDownToken {
            coordinator.lastExternalScrollDownToken = externalScrollDownToken
            let delta = pendingScrollDown
            if delta > 0.5 {
                coordinator.applyExternalScrollDown(delta)
            }
            // 无论 delta 大小都清零，防止 token 重复触发时叠加旧值
            onPendingScrollDownConsumed?()
        }
    }

    func makeCoordinator() -> ExploreGridCoordinator {
        ExploreGridCoordinator(self)
    }

    /// `NSEdgeInsets` 不是 `Equatable`，手动比较。
    private func insetsEqual(_ lhs: NSEdgeInsets?, _ rhs: NSEdgeInsets?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (l?, r?):
            return abs(l.top - r.top) < 0.5
                && abs(l.left - r.left) < 0.5
                && abs(l.bottom - r.bottom) < 0.5
                && abs(l.right - r.right) < 0.5
        default: return false
        }
    }
}
