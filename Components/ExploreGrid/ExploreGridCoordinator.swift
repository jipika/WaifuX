import AppKit
import SwiftUI

/// 占位 scroller：不绘制、不响应命中，避免系统 overlay 滚动条闪现。
@MainActor
private final class ExploreGridInvisibleScroller: NSScroller {
    override func draw(_ dirtyRect: NSRect) {}
    override class var isCompatibleWithOverlayScrollers: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var usableParts: NSScroller.UsableParts {
        get { .noScrollerParts }
        set {}
    }
}

@MainActor
private final class ExploreGridScrollView: NSScrollView {
    weak var gridCoordinator: ExploreGridCoordinator?
    var allowsGridScrolling = true
    /// Escape 兜底：NSCollectionView / 内嵌 NSHostingView 抢占 first responder 后，
    /// SwiftUI 外层的 onKeyPress(.escape) 收不到事件，从这里转发。
    var onEscapeKey: (() -> Void)?
    private var lastReportedSize: CGSize = .zero

    override func magnify(with event: NSEvent) {
        guard let coordinator = gridCoordinator, coordinator.parent.library != nil else {
            super.magnify(with: event)
            return
        }
        coordinator.magnifyLibrary(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, let onEscapeKey {
            onEscapeKey()
            return
        }
        super.keyDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard allowsGridScrolling else {
            nextResponder?.scrollWheel(with: event)
            return
        }

        // 两阶段滚动：
        // 1) header 未收完时，向下滚只收 header，网格锁在顶部（避免“一起滚”的错位感）
        // 2) header 已收完才进入网格内部滚动；在顶部向上滚则先展开 header
        if let coordinator = gridCoordinator,
           coordinator.handleHeaderPhaseScrollWheel(event) {
            return
        }

        gridCoordinator?.scrollingWillBeginOrContinue()
        super.scrollWheel(with: event)
        // 短列表（内容未超出视口）或已在最底时继续用滚轮下滚，AppKit 可能不发 didLiveScrollNotification；
        // 统一补一次防抖检查，避免触底加载和 hover 恢复被静默吞掉。
        gridCoordinator?.scheduleHoverRestoreAfterScrollWheel()
    }

    override func layout() {
        super.layout()
        reportViewportIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { gridCoordinator?.cancelLibraryZoom() }
        lastReportedSize = .zero
        DispatchQueue.main.async { [weak self] in
            self?.gridCoordinator?.viewportDidResize()
            if self?.isHiddenOrHasHiddenAncestor == false {
                self?.gridCoordinator?.visibilityDidChange(isVisible: true)
            }
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        gridCoordinator?.visibilityDidChange(isVisible: false)
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        DispatchQueue.main.async { [weak self] in
            self?.gridCoordinator?.visibilityDidChange(isVisible: true)
        }
    }

    private func reportViewportIfNeeded() {
        let size = contentView.bounds.size
        guard size.width > 1, size.height > 1 else { return }
        guard abs(size.width - lastReportedSize.width) > 0.5 ||
              abs(size.height - lastReportedSize.height) > 0.5 else { return }

        lastReportedSize = size
        DispatchQueue.main.async { [weak self] in
            self?.gridCoordinator?.viewportDidResize()
        }
    }
}

/// 可拖拽网格的点击/拖拽判定。
///
/// NSCollectionView 在鼠标按下时就完成选中，`didSelectItemsAt` 立刻触发 `onSelect`：
/// 按住卡片准备拖动的那一刻，浏览态已经打开详情页、编辑态已经切换了勾选，拖拽还没开始界面就被换掉了。
/// 这里把选中结果暂存到「鼠标松开且本次按压没有发起拖拽」时才执行（和 Finder 的点击/拖动判定一致）。
/// 只对提供拖拽源的网格启用，其余网格行为不变。
@MainActor
final class ExploreGridCollectionView: NSCollectionView {
    var defersClickUntilMouseUp = false
    weak var libraryCoordinator: ExploreGridCoordinator?
    var onDeferredClick: ((IndexPath, String?, NSEvent.ModifierFlags) -> Void)?
    private var pressModifiers: NSEvent.ModifierFlags = []
    private var pressedID: String?
    private(set) var activationPointInWindow: CGPoint?
    private var activationTimestamp: TimeInterval = 0

    private(set) var isPressActive = false
    private var pressStartedDrag = false
    private var pendingClickIndexPath: IndexPath?
    private weak var pressedLibraryItem: ExploreGridItem?

    override func mouseDown(with event: NSEvent) {
        libraryCoordinator?.cancelLibraryZoom()
        activationPointInWindow = event.locationInWindow
        activationTimestamp = ProcessInfo.processInfo.systemUptime
        guard defersClickUntilMouseUp else {
            super.mouseDown(with: event)
            return
        }
        isPressActive = true
        pendingClickIndexPath = nil
        pressModifiers = event.modifierFlags.intersection([.command, .shift])
        pressedID = nil
        if let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)),
           let cell = item(at: path) as? ExploreGridItem, cell.isLibraryCard {
            pressedID = cell.representedLibraryID
            // AppKit 对组合键可能只发取消选择，仍以按下时的真实卡片为准。
            if !pressModifiers.isEmpty { pendingClickIndexPath = path }
            pressedLibraryItem = cell
            cell.setLibraryPressed(true)
        }
        pressStartedDrag = false
        super.mouseDown(with: event)
        // super 可能在内部跑完整段鼠标跟踪（含松开）才返回；按键已抬起就直接结算。
        if NSEvent.pressedMouseButtons & 1 == 0 {
            finishPress()
        }
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        finishPress()
    }

    override func keyDown(with event: NSEvent) {
        activationPointInWindow = nil
        super.keyDown(with: event)
    }

    /// Some AppKit selection callbacks arrive after mouseDown returns. Keep a single-use value
    /// briefly, while keyboard/accessibility selection always falls back to the card center.
    func consumeActivationPoint() -> CGPoint? {
        defer { activationPointInWindow = nil }
        if let event = NSApp.currentEvent, event.window === window {
            switch event.type {
            case .leftMouseDown, .leftMouseUp:
                return event.locationInWindow
            case .keyDown, .keyUp:
                return nil
            default:
                break
            }
        }
        guard isPressActive || ProcessInfo.processInfo.systemUptime - activationTimestamp < 0.35 else { return nil }
        return activationPointInWindow
    }

    /// 选中回调入口：按压进行中只暂存，返回 true；否则返回 false 由调用方立即执行。
    func deferClickIfPressing(_ indexPath: IndexPath) -> Bool {
        guard defersClickUntilMouseUp, isPressActive else { return false }
        if pressedID != nil, !pressModifiers.isEmpty { return true }
        pendingClickIndexPath = indexPath
        return true
    }

    func dragSessionDidBegin() {
        pressedLibraryItem?.setLibraryPressed(false)
        pressedLibraryItem = nil
        activationPointInWindow = nil
        pressStartedDrag = true
        pendingClickIndexPath = nil
    }

    /// 拖拽会话吞掉了 mouseUp，这里收尾，避免按压状态残留到下一次键盘选择。
    func dragSessionDidEnd() {
        activationPointInWindow = nil
        isPressActive = false
        pressStartedDrag = false
        pendingClickIndexPath = nil
    }

    private func finishPress() {
        guard isPressActive else { return }
        pressedLibraryItem?.setLibraryPressed(false)
        pressedLibraryItem = nil
        defer { activationPointInWindow = nil }
        isPressActive = false
        let indexPath = pressStartedDrag ? nil : pendingClickIndexPath
        pendingClickIndexPath = nil
        pressStartedDrag = false
        if let indexPath {
            onDeferredClick?(indexPath, pressedID, pressModifiers)
        }
    }
}

/// NSCollectionView 数据源/代理协调器
/// 管理数据更新、滚动检测、加载更多
@MainActor
final class ExploreGridCoordinator: NSObject {

    var parent: ExploreGridContainer
    let collectionView: NSCollectionView
    let scrollView: NSScrollView
    private let layout: ExploreGridCollectionViewLayout

    var lastItemCount: Int = 0
    var lastScrollToTopToken: Int = 0
    var lastRestoreScrollToken: Int = 0
    var lastReloadToken: Int = 0
    var lastLayoutRefreshToken: Int = 0
    var lastVisibilityRefreshToken: Int = 0
    var lastExternalScrollDownToken: Int = 0
    private var scrollDebounceWorkItem: DispatchWorkItem?
    private var restoreHoverWorkItem: DispatchWorkItem?
    private var pendingLibraryPage: LibraryGridPage?
    private final class LibraryZoom {
        struct Card {
            weak var item: ExploreGridItem?
            let slot: CGRect
            let initial: CGRect
        }
        var motion: LibraryPinch
        let cards: [String: Card]
        let anchor: String
        let fraction: CGFloat
        let viewport: CGRect
        let reduced: Bool
        var target: Int?
        var scale: CGFloat = 1

        init(motion: LibraryPinch, cards: [String: Card], anchor: String, viewport: CGRect, reduced: Bool) {
            self.motion = motion
            self.cards = cards
            self.anchor = anchor
            let rect = cards[anchor]?.initial ?? viewport
            fraction = min(1, max(0, (motion.pivot.y - rect.minY) / max(1, rect.height)))
            self.viewport = viewport
            self.reduced = reduced
        }
    }
    private var libraryZoom: LibraryZoom?
    private var zoomFallback: DispatchWorkItem?
    private var zoomSettlingUntil: CFTimeInterval = 0
    private var libraryFocus: String?
    private var selectionAnchor: String?
    private var lastLaidOutWidth: CGFloat = 0
    private var isLayoutingDocument = false
    /// 防止 layoutDocument() 执行期间 clipViewBoundsDidChange 再次触发新的 layoutDocument()
    private var isUpdatingDocumentLayout = false
    /// 合并延迟的 layoutDocument 调用
    private var pendingLayoutDocument: DispatchWorkItem?
    /// 延迟的 reloadData 调用
    private var pendingReload: DispatchWorkItem?
    /// 延迟的 batch updates 调用
    private var pendingBatchUpdate: DispatchWorkItem?
    /// SwiftUI 更新后主动补一次 AppKit 布局。切换页面/调整窗口时，clipView 的 bounds 通知
    /// 有时不会在可见前触发，导致 collection view 停在空布局，直到用户滚动才刷新。
    private var pendingViewUpdateLayout: DispatchWorkItem?
    private var pendingVisibilityRefreshWorkItems: [DispatchWorkItem] = []
    private var pendingRestoreScrollOffset: CGFloat?
    private var registeredCellClassIdentifiers: Set<NSUserInterfaceItemIdentifier> = []
    private var isRegisteredForReorderDrops = false
    /// 同一次拖拽（draggingSequenceNumber）内复用粘贴板负载与校验结果。
    private struct DropValidationCache {
        let sequence: Int
        let payloads: [String]
        let targetIndex: Int
        let accepted: Bool
    }
    private var dropValidationCache: DropValidationCache?
    /// 网格当前实际展示的 ID 顺序（提供 itemIdentifier 的网格才记录），用于把「同数量换序」做成移动动画。
    private var displayedItemIDs: [String]?
    /// 轻量 O(1) 展示指纹（首部最多 8 项 + 中位 + 尾项 ID），用于在不启用 O(N) 换序动画的探索页
    /// 准确区分「真正分页追加」与「重置/筛选/排序导致的整表替换」（含同数量 24→24 与增长 13→24）。
    private var displayedHeadSampleIDs: [String] = []
    private var displayedMidSampleID: String?
    private var displayedTailSampleID: String?
    private var pendingReorderAnimation: DispatchWorkItem?
    private var isHoverInteractionEnabled = true
    /// 仅当可见 item 索引范围变化时再回调，减轻 SwiftUI 侧与预取链路的无效触发
    private var lastReportedVisibleItemRange: (min: Int, max: Int)?
    /// 滚动偏移只在足够变化或跨越 UI 阈值时回调 SwiftUI，避免滚动中持续发布状态
    private var lastReportedScrollOffset: CGFloat?
    /// 细粒度 offset（用于可折叠 header 1:1 跟滚），与粗粒度 UI 阈值分离。
    private var lastFineReportedScrollOffset: CGFloat?
    private var lastReportedContentHeight: CGFloat = 0
    private var pendingFineScrollOffsetReport: DispatchWorkItem?
    /// 本地缓存的 header 剩余/已收高度。滚轮事件可能在 SwiftUI update 前连发，
    /// 必须立刻本地扣减，否则会把后续本该进入网格的滚动吞掉。
    private var localHeaderRemaining: CGFloat = 0
    private var localHeaderConsumed: CGFloat = 0

    init(_ parent: ExploreGridContainer) {
        self.parent = parent
        self.layout = ExploreGridCollectionViewLayout()
        self.layout.hoverExpansionAllowance = parent.hoverExpansionAllowance
        self.layout.preferredColumnCount = parent.gridColumnCount
        self.layout.usesLibraryRows = parent.library != nil
        self.layout.fixedCardSize = parent.fixedCardSize
        if let insets = parent.contentInsets {
            self.layout.contentInsets = insets
        }

        // 配置 NSCollectionView
        self.collectionView = ExploreGridCollectionView()
        collectionView.wantsLayer = true
        collectionView.collectionViewLayout = layout
        collectionView.backgroundColors = [.clear]
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = false
        collectionView.allowsEmptySelection = true

        // 注册 Cell
        // 配置 NSScrollView
        self.scrollView = ExploreGridScrollView()
        scrollView.wantsLayer = true
        scrollView.documentView = collectionView
        // 彻底隐藏滚动条：自定义 InvisibleScroller + 关闭 scroller 开关
        let invisibleV = ExploreGridInvisibleScroller()
        invisibleV.scrollerStyle = .overlay
        let invisibleH = ExploreGridInvisibleScroller()
        invisibleH.scrollerStyle = .overlay
        scrollView.verticalScroller = invisibleV
        scrollView.horizontalScroller = invisibleH
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.scrollsDynamically = true
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none
        scrollView.usesPredominantAxisScrolling = true
        scrollView.contentView.postsBoundsChangedNotifications = true

        super.init()

        registerCellClassesIfNeeded(parent.cellClass, additional: parent.additionalCellClasses)

        (scrollView as? ExploreGridScrollView)?.gridCoordinator = self
        // 读取最新 parent（updateNSView 持续刷新），避免 init 时的闭包快照过期
        (scrollView as? ExploreGridScrollView)?.onEscapeKey = { [weak self] in
            self?.parent.onEscape?()
        }
        configureScrollingMode(parent.allowsScrolling)

        collectionView.dataSource = self
        collectionView.delegate = self
        layout.delegate = self
        (collectionView as? ExploreGridCollectionView)?.libraryCoordinator = self
        NotificationCenter.default.addObserver(self, selector: #selector(libraryWindowLostKey(_:)),
            name: NSWindow.didResignKeyNotification, object: nil)
        if let gridView = collectionView as? ExploreGridCollectionView {
            gridView.onDeferredClick = { [weak self] indexPath, pressedID, modifiers in
                guard let self else { return }
                if let library = self.parent.library {
                    guard let pressedID, library.index.positions[pressedID] == indexPath.item,
                          self.acceptsLibraryInput else { return }
                    if !modifiers.isEmpty {
                        self.setLibraryFocus(pressedID, modifiers: modifiers)
                        return
                    }
                    self.selectionAnchor = pressedID
                    self.libraryFocus = nil
                    self.syncLibraryFocus(reset: false)
                }
                self.performSelect(at: indexPath)
            }
        }
        syncClickDeferralIfNeeded()

        // 监听滚动事件
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollViewDidScroll(_:)),
            name: NSScrollView.didLiveScrollNotification,
            object: scrollView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollViewDidEndScroll(_:)),
            name: NSScrollView.didEndLiveScrollNotification,
            object: scrollView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipViewBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        // 显式 cancel 所有 pending work item，避免 view 频繁重建时遗留延后副作用。
        // 仅靠闭包内 [weak self] 的 no-op 不够——work item 仍会被主队列调度执行一次空 block，
        // 且部分 work item 通过闭包捕获了 parent / scrollView 等强引用。
        // 注：Coordinator 是 @MainActor 的，由 SwiftUI 主线程在 makeCoordinator/拆 view 时持有/释放，
        // 因此 deinit 实际运行在主线程。assumeIsolated 是为了让 Swift 6 strict concurrency
        // 允许从 nonisolated deinit 访问主 actor 隔离的 DispatchWorkItem 属性。
        MainActor.assumeIsolated {
            scrollDebounceWorkItem?.cancel()
            restoreHoverWorkItem?.cancel()
            pendingLayoutDocument?.cancel()
            pendingReload?.cancel()
            pendingBatchUpdate?.cancel()
            pendingViewUpdateLayout?.cancel()
            pendingFineScrollOffsetReport?.cancel()
            pendingVisibilityRefreshWorkItems.forEach { $0.cancel() }
            pendingVisibilityRefreshWorkItems.removeAll()
        }
    }

    // MARK: - 滚动处理

    func scrollingWillBeginOrContinue() {
        scrollDebounceWorkItem?.cancel()
        restoreHoverWorkItem?.cancel()
        if parent.library != nil {
            cancelLibraryZoom()
            pendingLibraryPage = nil
        }
        setHoverInteractionEnabledForVisibleItems(false)
    }

    /// 从 parent 同步 header 阶段状态（SwiftUI update 时调用）。
    func syncHeaderCollapseStateFromParent() {
        localHeaderRemaining = max(0, parent.headerCollapseRemaining)
        localHeaderConsumed = max(0, parent.headerCollapseConsumed)
    }

    /// 处理 header 收起/展开阶段的滚轮。返回 true 表示已消费事件，网格不应再滚。
    @discardableResult
    func handleHeaderPhaseScrollWheel(_ event: NSEvent) -> Bool {
        guard parent.allowsScrolling else { return false }
        guard parent.onHeaderCollapseDelta != nil else { return false }

        let rawDelta = event.hasPreciseScrollingDeltas
            ? event.scrollingDeltaY
            : event.deltaY * 16
        // 浏览向下（看更下面的内容）：scrollDown > 0
        // macOS 上手指上滑/滚轮下滚时 scrollingDeltaY 通常为负
        let scrollDown = -rawDelta
        // 本地缓存是两次 SwiftUI update 之间的权威状态（连发滚轮立刻扣减）
        let rem = max(0, localHeaderRemaining)
        let cons = max(0, localHeaderConsumed)
        let atTop = scrollView.contentView.bounds.origin.y <= 1.0

        if scrollDown > 0.5, rem > 0.5 {
            // 阶段 1：先收 header，网格强制锁顶
            let apply = min(rem, scrollDown)
            localHeaderRemaining = max(0, rem - apply)
            localHeaderConsumed = cons + apply
            lockGridToTop()
            parent.onHeaderCollapseDelta?(apply)
            scrollingWillBeginOrContinue()
            // 同一次事件把 header 收完后还有余量：手动推进网格 offset，
            // 不能 super.scrollWheel(完整 event)，否则会按整段 delta 跳。
            let leftover = scrollDown - apply
            if leftover > 0.5, localHeaderRemaining <= 0.5 {
                applyGridScrollDelta(leftover)
            }
            scheduleHoverRestoreAfterScrollWheel()
            return true
        }

        if scrollDown < -0.5, atTop, cons > 0.5 {
            // 阶段 0 反向：网格已在顶部，向上滚先展开 header
            let expand = min(cons, -scrollDown)
            localHeaderConsumed = max(0, cons - expand)
            localHeaderRemaining = rem + expand
            lockGridToTop()
            parent.onHeaderCollapseDelta?(-expand)
            scrollingWillBeginOrContinue()
            scheduleHoverRestoreAfterScrollWheel()
            return true
        }

        // header 未收完时禁止网格被其他输入带离顶部（保险）
        if rem > 0.5, !atTop {
            lockGridToTop()
        }
        return false
    }

    private func lockGridToTop() {
        let origin = NSPoint(x: 0, y: 0)
        guard abs(scrollView.contentView.bounds.origin.y) > 0.5 else { return }
        scrollView.contentView.scroll(to: origin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        lastReportedScrollOffset = 0
        lastFineReportedScrollOffset = 0
    }

    /// header 阶段结束后把同一次滚轮的余量应用到网格（单位：pt，向下为正）。
    private func applyGridScrollDelta(_ deltaDown: CGFloat) {
        guard deltaDown > 0.5 else { return }
        let visibleH = scrollView.contentView.bounds.height
        let contentH = max(collectionView.frame.height, layout.collectionViewContentSize.height)
        let maxY = max(0, contentH - visibleH)
        let current = scrollView.contentView.bounds.origin.y
        let newY = min(maxY, max(0, current + deltaDown))
        guard abs(newY - current) > 0.5 else { return }
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: newY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        scheduleFineScrollOffsetReport(newY)
    }

    /// header 区域滚轮在 header 已收完后推送的外部滚动。
    func applyExternalScrollDown(_ deltaDown: CGFloat) {
        applyGridScrollDelta(deltaDown)
        scrollingWillBeginOrContinue()
        scheduleHoverRestoreAfterScrollWheel()
    }

    func scheduleHoverRestoreAfterScrollWheel() {
        scrollDebounceWorkItem?.cancel()
        // ⚠️ 必须 [weak self]：这里把 workItem 存到 self.scrollDebounceWorkItem，
        // 若闭包强捕获 self（旧版 `let coordinator = self` 的写法）会形成
        // self → workItem → self 的临时循环引用。即便后续 cancel + 替换，
        // 老 workItem 仍要等主队列把待执行项收掉才能释放，会延迟 coordinator 的 deinit。
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.handleScrollUpdate()
            self.scheduleHoverRestore()
        }
        scrollDebounceWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: workItem)
    }

    @objc private func scrollViewDidScroll(_ notification: Notification) {
        scrollingWillBeginOrContinue()
        scheduleHoverRestoreAfterScrollWheel()
    }

    @objc private func scrollViewDidEndScroll(_ notification: Notification) {
        scrollDebounceWorkItem?.cancel()
        handleScrollUpdate()
        scheduleHoverRestore()
    }

    @objc private func clipViewBoundsDidChange(_ notification: Notification) {
        guard !isUpdatingDocumentLayout else { return }
        let bounds = scrollView.contentView.bounds
        let width = bounds.width
        if width > 0, abs(width - lastLaidOutWidth) > 0.5 {
            // 延迟布局，避免在窗口 display cycle 内触发布局循环
            scheduleDeferredLayout()
        }
        // header 收起阶段禁止网格离开顶部（键盘/惯性等非 scrollWheel 路径兜底）
        if parent.allowsScrolling,
           parent.headerCollapseRemaining > 0.5,
           bounds.origin.y > 1 {
            lockGridToTop()
            return
        }
        // live scroll 时 bounds.origin.y 连续变化：细粒度上报 offset。
        if parent.allowsScrolling {
            scheduleFineScrollOffsetReport(bounds.origin.y)
        }
    }

    private func handleScrollUpdate() {
        let visibleIndexPaths = Set(collectionView.indexPathsForVisibleItems())
        if parent.library != nil { captureLibraryAnchor(visible: visibleIndexPaths) }
        let offset = scrollView.contentView.bounds.origin.y
        let shouldReachBottom = isNearBottom()
        let indices = visibleIndexPaths.map(\.item)
        let minVisible = indices.min() ?? 0
        let maxVisible = indices.max() ?? 0
        let visibleRangeChanged: Bool
        if let last = lastReportedVisibleItemRange {
            visibleRangeChanged = last.min != minVisible || last.max != maxVisible
        } else {
            visibleRangeChanged = true
        }
        if visibleRangeChanged {
            lastReportedVisibleItemRange = (minVisible, maxVisible)
        }
        // 粗粒度：回顶按钮等 UI 阈值
        let shouldReportCoarseScrollOffset = shouldReportCoarseScrollOffset(offset)
        if shouldReportCoarseScrollOffset {
            lastReportedScrollOffset = offset
        }
        // 细粒度：header 折叠跟滚（与 coarse 分离，避免被 96pt 阈值拖成瞬变）
        let shouldReportFineScrollOffset = shouldReportFineScrollOffset(offset)
        if shouldReportFineScrollOffset {
            lastFineReportedScrollOffset = offset
        }

        // 避免在 AppKit 布局/滚动通知同步栈内触发 SwiftUI 状态发布。
        let parent = parent
        DispatchQueue.main.async { [weak self] in
            if let library = parent.library {
                guard self?.parent.isVisible == true, library.session.coordinator === self,
                      self?.parent.library?.page == library.page else { return }
            }
            if visibleRangeChanged {
                parent.onVisibleItemsChange?(visibleIndexPaths)
            }
            if shouldReportFineScrollOffset || shouldReportCoarseScrollOffset {
                parent.onScrollOffsetChange?(offset)
            }
            if parent.allowsScrolling && shouldReachBottom {
                parent.onReachBottom()
            }
        }
    }

    /// 细粒度 offset 上报：约每 2pt 一次，合并到下一 runloop，避免同步栈里狂刷 SwiftUI。
    private func scheduleFineScrollOffsetReport(_ offset: CGFloat) {
        guard shouldReportFineScrollOffset(offset) else { return }
        pendingFineScrollOffsetReport?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingFineScrollOffsetReport = nil
            self.captureLibraryAnchor()
            let current = self.scrollView.contentView.bounds.origin.y
            guard self.shouldReportFineScrollOffset(current) else { return }
            if let library = self.parent.library {
                guard self.parent.isVisible, library.session.coordinator === self else { return }
            }
            self.lastFineReportedScrollOffset = current
            // 同步粗粒度缓存，避免随后 coarse 路径重复跳变
            if self.shouldReportCoarseScrollOffset(current) {
                self.lastReportedScrollOffset = current
            }
            let parent = self.parent
            parent.onScrollOffsetChange?(current)
        }
        pendingFineScrollOffsetReport = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    private func shouldReportFineScrollOffset(_ offset: CGFloat) -> Bool {
        guard let last = lastFineReportedScrollOffset else { return true }
        if offset <= 0.5, last > 0.5 { return true }
        return abs(offset - last) >= 2
    }

    private func shouldReportCoarseScrollOffset(_ offset: CGFloat) -> Bool {
        guard let lastOffset = lastReportedScrollOffset else { return true }
        let threshold: CGFloat = 300
        if (lastOffset > threshold) != (offset > threshold) {
            return true
        }
        if offset <= 1, lastOffset > 1 {
            return true
        }
        return abs(offset - lastOffset) > 96
    }

    private func isNearBottom() -> Bool {
        let contentHeight = max(collectionView.frame.height, layout.collectionViewContentSize.height)
        let visibleRect = scrollView.contentView.bounds
        let scrollPos = visibleRect.origin.y
        let distanceToBottom = contentHeight - (scrollPos + visibleRect.height)

        return distanceToBottom < 800
    }

    // MARK: - 数据更新

    func reloadData() {
        // 延迟 collectionView.reloadData()，避免在窗口 display cycle 内同步触发布局循环。
        // collectionView.reloadData() 会触发内部布局，如果在 _layoutViewTree 期间执行，
        // 会导致 _postWindowNeedsLayout 崩溃。
        pendingReload?.cancel()
        pendingBatchUpdate?.cancel()
        pendingBatchUpdate = nil
        pendingReorderAnimation?.cancel()
        pendingReorderAnimation = nil
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingReload = nil
            let currentCount = self.parent.itemCount()
            self.lastItemCount = currentCount
            self.lastReportedVisibleItemRange = nil
            self.lastReportedScrollOffset = nil
            self.layout.hoverExpansionAllowance = self.parent.hoverExpansionAllowance
            self.layout.preferredColumnCount = self.parent.gridColumnCount
            // reloadData 会完全重建布局，不需要手动 invalidateLayout
            AppLogger.throttled(.error, .general, key: "tabtrace.grid.reload.exec", interval: 2,
                "[TabTrace] 6a.grid reloadData exec | items=\(currentCount)")
            self.collectionView.reloadData()
            AppLogger.throttled(.error, .general, key: "tabtrace.grid.reload.done", interval: 2,
                "[TabTrace] 6b.grid reloadData done | items=\(currentCount)")
            self.recordDisplayedItemIDs()
            self.recordDisplayedItemFingerprint(count: currentCount)
            self.layoutDocument()
            self.applyPendingRestoreScrollOffsetIfNeeded()
            self.restoreLibraryIfReady()
        }
        pendingReload = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    func refreshLibrarySelection(previous: Set<String>, current: LibraryGridPresentation) {
        guard pendingReorderAnimation == nil, canSafelyMutateVisibleItems,
              !previous.isEmpty || !current.selection.isEmpty else { return }
        // 只比较可见卡的成员关系；全选时同样不对大集合做差集。
        for path in collectionView.indexPathsForVisibleItems() where current.index.ids.indices.contains(path.item) {
            let id = current.index.ids[path.item]
            guard previous.contains(id) != current.selection.contains(id),
                  let item = collectionView.item(at: path) as? ExploreGridItem,
                  item.representedLibraryID == id else { continue }
            parent.configureCell(item, path.item)
        }
    }

    func refreshVisibleItems() {
        if parent.library != nil, pendingReload != nil || pendingBatchUpdate != nil { return }
        pendingReload?.cancel()
        pendingBatchUpdate?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lastReportedVisibleItemRange = nil
            self.reconfigureVisibleItems()
            self.recordDisplayedItemIDs()
            self.recordDisplayedItemFingerprint(count: self.parent.itemCount())
            self.handleScrollUpdate()
        }
        DispatchQueue.main.async(execute: workItem)
    }

    func registerCellClassesIfNeeded(
        _ cellClass: ExploreGridItem.Type,
        additional: [ExploreGridItem.Type]
    ) {
        var seen = Set<ObjectIdentifier>()
        for cls in [cellClass] + additional {
            guard seen.insert(ObjectIdentifier(cls)).inserted else { continue }
            let identifier = cls.gridReuseIdentifier
            collectionView.register(cls, forItemWithIdentifier: identifier)
            registeredCellClassIdentifiers.insert(identifier)
        }
    }

    /// SwiftUI update 时同步网格间距；变化时失效布局重排。
    func syncGridSpacingIfNeeded(_ spacing: CGFloat?) {
        let resolved = max(4, spacing ?? 16)
        guard abs(layout.columnSpacing - resolved) > 0.01
            || abs(layout.rowSpacing - resolved) > 0.01 else { return }
        layout.columnSpacing = resolved
        layout.rowSpacing = resolved
        layout.invalidateLayout()
        scheduleViewUpdateLayout()
    }

    /// SwiftUI update 时同步「拖放排序」的落点注册。
    ///
    /// NSCollectionView 必须先 `registerForDraggedTypes:` 才会把 drop 消息派给 delegate：
    /// 不注册时 `validateDrop` / `acceptDrop` 永远不会被调用 —— 拖拽能拖起来，松手毫无反应。
    /// 只对提供排序落点回调的页面（我的库网格）注册，探索页等只读网格保持不注册。
    /// 有拖拽源的网格才推迟点击到鼠标松开（见 `ExploreGridCollectionView`）。
    func syncClickDeferralIfNeeded() {
        (collectionView as? ExploreGridCollectionView)?.defersClickUntilMouseUp =
            parent.pasteboardWriterForItem != nil || parent.library != nil
    }

    func syncReorderDropRegistrationIfNeeded() {
        guard !isRegisteredForReorderDrops,
              parent.onValidateReorderDrop != nil,
              parent.onPerformReorderDrop != nil else { return }
        collectionView.registerForDraggedTypes([.string])
        isRegisteredForReorderDrops = true
    }

    // MARK: - 库内输入。焦点独立于 AppKit selection，方向键不打开详情。

    var libraryInteractionInProgress: Bool {
        if (collectionView as? ExploreGridCollectionView)?.isPressActive == true { return true }
        var ancestor: NSView? = scrollView
        while let view = ancestor {
            if let transition = view as? LibraryFolderTransitionView, transition.isTransitioning { return true }
            ancestor = view.superview
        }
        return false
    }

    private var acceptsLibraryInput: Bool {
        guard let state = parent.library, parent.isVisible, state.session.coordinator === self,
              state.session.isActive, let window = scrollView.window, window === state.session.hostView?.window,
              !libraryInteractionInProgress, state.acceptsInput() else { return false }
        return true
    }

    @objc private func libraryWindowLostKey(_ note: Notification) {
        if note.object as? NSWindow === scrollView.window { cancelLibraryZoom() }
    }

    func syncLibraryZoom(from previous: ExploreGridContainer, geometryChanged: Bool) {
        layout.usesLibraryRows = parent.library != nil
        guard libraryZoom != nil || CACurrentMediaTime() < zoomSettlingUntil else { return }
        guard !geometryChanged, let state = parent.library, let before = previous.library,
              state.page == before.page, parent.reloadToken == previous.reloadToken,
              state.index === before.index || state.index.ids == before.index.ids,
              parent.isVisible, state.acceptsInput(), state.allowsPinch(),
              parent.gridColumnCount == previous.gridColumnCount || libraryZoom?.target == parent.gridColumnCount
        else { cancelLibraryZoom(); return }
    }

    func cancelLibraryZoom() {
        guard libraryZoom != nil || CACurrentMediaTime() < zoomSettlingUntil else { return }
        zoomFallback?.cancel()
        zoomFallback = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let zoom = libraryZoom { for card in zoom.cards.values { card.item?.clearLibraryZoom() } }
        for case let item as ExploreGridItem in collectionView.visibleItems() { item.clearLibraryZoom() }
        CATransaction.commit()
        libraryZoom = nil
        zoomSettlingUntil = 0
        if parent.isVisible { setHoverInteractionEnabledForVisibleItems(true) }
    }

    private func beginLibraryZoom(at point: CGPoint, state: LibraryGridPresentation) -> LibraryZoom? {
        let viewport = scrollView.contentView.bounds
        guard acceptsLibraryInput, state.allowsPinch(), canSafelyMutateVisibleItems,
              pendingReorderAnimation == nil, pendingLibraryPage == nil,
              let columns = parent.gridColumnCount, viewport.contains(point) else { return nil }
        var cards: [String: LibraryZoom.Card] = [:]
        var closest: String?
        var distance = CGFloat.greatestFiniteMagnitude
        for path in collectionView.indexPathsForVisibleItems() where state.index.ids.indices.contains(path.item) {
            let id = state.index.ids[path.item]
            guard let item = collectionView.item(at: path) as? ExploreGridItem,
                  item.representedLibraryID == id, let slot = layout.layoutAttributesForItem(at: path)?.frame,
                  !slot.isEmpty else { continue }
            let rect = item.libraryVisibleFrame(in: slot)
            cards[id] = .init(item: item, slot: slot, initial: rect)
            let d = hypot(max(0, rect.minX - point.x, point.x - rect.maxX),
                          max(0, rect.minY - point.y, point.y - rect.maxY))
            if d < distance { closest = id; distance = d }
        }
        guard let closest else { return nil }
        scrollDebounceWorkItem?.cancel()
        restoreHoverWorkItem?.cancel()
        setHoverInteractionEnabledForVisibleItems(false)
        return LibraryZoom(motion: LibraryPinch(columns: columns, limits: state.densityLimits(parent.layoutWidth), pivot: point),
            cards: cards, anchor: closest, viewport: viewport, reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func magnifyLibrary(with event: NSEvent) {
        guard let state = parent.library, let window = scrollView.window, event.window === window,
              window.isKeyWindow, window.attachedSheet == nil, !(window.firstResponder is NSText),
              parent.isVisible, state.session.isActive, state.session.coordinator === self,
              !libraryInteractionInProgress else { cancelLibraryZoom(); return }
        if event.phase == .began, libraryZoom != nil { cancelLibraryZoom() }
        if libraryZoom == nil, event.phase != .ended, event.phase != .cancelled {
            libraryZoom = beginLibraryZoom(at: collectionView.convert(event.locationInWindow, from: nil), state: state)
        }
        guard let zoom = libraryZoom, zoom.target == nil else { return }
        zoomFallback?.cancel()
        if event.phase == .cancelled { settleLibraryZoom(zoom); return }
        if event.magnification != 0 || event.phase == .began {
            zoom.motion.sample(event.magnification, at: event.timestamp)
        }
        if !zoom.reduced {
            zoom.scale = zoom.motion.scale
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (id, card) in zoom.cards where card.item?.representedLibraryID == id {
                let rect = zoom.motion.magnified(card.initial, scale: zoom.scale)
                card.item?.showLibraryZoom(from: rect, slot: card.slot, settling: false)
            }
            CATransaction.commit()
        }
        if event.phase == .ended {
            finishLibraryPinch(zoom, time: event.timestamp)
        } else if event.phase.isEmpty {
            // 部分输入设备没有 began/ended，以短暂静止结束同一手势。
            let time = event.timestamp
            let fallback = DispatchWorkItem { [weak self, weak zoom] in
                guard let self, let zoom, self.libraryZoom === zoom else { return }
                self.finishLibraryPinch(zoom, time: time)
            }
            zoomFallback = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: fallback)
        }
    }

    private func finishLibraryPinch(_ zoom: LibraryZoom, time: TimeInterval) {
        let target = zoom.motion.destination(at: time)
        guard target != zoom.motion.columns, acceptsLibraryInput, let state = parent.library,
              state.allowsPinch() else { settleLibraryZoom(zoom); return }
        zoom.target = target
        guard state.changeDensity(target - zoom.motion.columns) else { settleLibraryZoom(zoom); return }
        // SwiftUI 合并或丢弃更新时，不能把临时姿态留在复用池里。
        let fallback = DispatchWorkItem { [weak self, weak zoom] in
            guard let self, let zoom, self.libraryZoom === zoom else { return }
            self.settleLibraryZoom(zoom)
        }
        zoomFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: fallback)
    }

    private func settleLibraryZoom(_ zoom: LibraryZoom) {
        guard libraryZoom === zoom else { return }
        zoomFallback?.cancel()
        zoomFallback = nil
        libraryZoom = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for (id, card) in zoom.cards where card.item?.representedLibraryID == id { card.item?.clearLibraryZoom() }
        let offset = scrollView.contentView.bounds.minY - zoom.viewport.minY
        if !zoom.reduced || zoom.target != nil {
            for path in collectionView.indexPathsForVisibleItems() {
                guard let item = collectionView.item(at: path) as? ExploreGridItem,
                      let id = item.representedLibraryID, parent.library?.index.positions[id] == path.item,
                      let slot = layout.layoutAttributesForItem(at: path)?.frame else { continue }
                let from = zoom.cards[id].map { zoom.motion.magnified($0.initial, scale: zoom.scale).offsetBy(dx: 0, dy: offset) }
                let speed = zoom.target == nil ? 0 : min(3, abs(zoom.motion.velocity))
                item.showLibraryZoom(from: zoom.reduced ? nil : from, slot: slot, settling: true, velocity: speed)
            }
        }
        zoomSettlingUntil = CACurrentMediaTime() + (zoom.reduced ? 0.15 : 0.34)
        scheduleHoverRestore()
    }

    func syncLibraryFocus(reset: Bool) {
        guard let library = parent.library else { return }
        if reset || libraryFocus.map({ library.index.positions[$0] == nil }) == true { libraryFocus = nil }
        if reset || selectionAnchor.map({ library.index.positions[$0] == nil }) == true { selectionAnchor = nil }
        for case let item as ExploreGridItem in collectionView.visibleItems() {
            item.hasLibraryFocus = libraryFocus != nil && item.representedLibraryID == libraryFocus
        }
    }

    func dismissLibraryFocus() -> Bool {
        let hadFocus = libraryFocus != nil
        syncLibraryFocus(reset: true)
        return hadFocus
    }

    private func setLibraryFocus(_ id: String, modifiers: NSEvent.ModifierFlags) {
        guard let state = parent.library else { return }
        let previous = libraryFocus
        libraryFocus = id
        syncLibraryFocus(reset: false)
        if modifiers.contains(.shift) {
            selectionAnchor = selectionAnchor ?? previous ?? id
            state.select(state.index.range(from: selectionAnchor, to: id), false, modifiers.contains(.command))
        } else {
            selectionAnchor = id
            if modifiers.contains(.command) { state.select([id], true, false) }
        }
    }

    func moveLibraryFocus(delta: Int, extending: Bool) -> Bool {
        guard acceptsLibraryInput, let state = parent.library, canSafelyMutateVisibleItems,
              let first = collectionView.indexPathsForVisibleItems().map(\.item).min(),
              let position = state.index.destination(from: libraryFocus, firstVisible: first, delta: delta) else { return false }
        let path = IndexPath(item: position, section: 0)
        setLibraryFocus(state.index.ids[position], modifiers: extending ? [.shift] : [])
        if let frame = layout.layoutAttributesForItem(at: path)?.frame { collectionView.scrollToVisible(frame) }
        return true
    }

    private func focusedLibraryPath() -> IndexPath? {
        guard acceptsLibraryInput, let state = parent.library, let id = libraryFocus,
              let position = state.index.positions[id] else { return nil }
        let path = IndexPath(item: position, section: 0)
        guard (collectionView.item(at: path) as? ExploreGridItem)?.representedLibraryID == id else { return nil }
        return path
    }

    func openLibraryFocus() -> Bool {
        guard let path = focusedLibraryPath() else { return false }
        performSelect(at: path)
        return true
    }

    private func hoveredLibraryPath() -> IndexPath? {
        guard acceptsLibraryInput, let state = parent.library,
              let window = scrollView.window, window.isKeyWindow else { return nil }
        let locationInWindow = window.mouseLocationOutsideOfEventStream
        let clipPoint = scrollView.contentView.convert(locationInWindow, from: nil)
        guard scrollView.contentView.bounds.contains(clipPoint) else { return nil }
        let point = collectionView.convert(locationInWindow, from: nil)
        guard let path = collectionView.indexPathForItem(at: point),
              state.index.ids.indices.contains(path.item),
              let item = collectionView.item(at: path) as? ExploreGridItem,
              item.representedLibraryID == state.index.ids[path.item] else { return nil }
        return path
    }

    func libraryPreview() -> CardTransitionSource? {
        if let path = hoveredLibraryPath() {
            let source = selectionSource(at: path)
            if source != nil, libraryFocus != nil {
                syncLibraryFocus(reset: true)
            }
            return source
        }
        guard let path = focusedLibraryPath() else { return nil }
        return selectionSource(at: path)
    }

    private func configureLibraryIdentity(_ item: ExploreGridItem, at path: IndexPath) {
        guard let library = parent.library, library.index.ids.indices.contains(path.item) else { return }
        item.representedLibraryID = library.index.ids[path.item]
        item.hasLibraryFocus = item.representedLibraryID == libraryFocus
    }

    // MARK: - 封面共享转场源（可选）

    private func selectionSource(at indexPath: IndexPath) -> CardTransitionSource? {
        // A queued reload does not invalidate a read of an already displayed, identity-checked cell.
        guard parent.isVisible,
              let identify = parent.selectionItemIdentifier ?? parent.itemIdentifier,
              collectionView.indexPathsForVisibleItems().contains(indexPath) else { return nil }
        let itemID = identify(indexPath.item)
        guard !itemID.isEmpty,
              let cell = collectionView.item(at: indexPath) as? ExploreGridItem,
              let snapshot = cell.cardTransitionSnapshot(for: itemID),
              snapshot.window === collectionView.window,
              snapshot.window === scrollView.window else { return nil }
        let window = snapshot.window
        return CardTransitionSource(
            itemID: itemID,
            image: snapshot.image,
            anchor: snapshot.anchor,
            window: window,
            activationPointInWindow: (collectionView as? ExploreGridCollectionView)?.consumeActivationPoint()
        ) { [weak self, weak window] in
            guard let self, let window else { return nil }
            return self.returnSelectionAnchor(for: itemID, in: window)
        }
    }

    /// 根列表恢复可见并完成布局后，只在当前可见项里按稳定 ID 重找，不保留旧 indexPath/cell。
    private func returnSelectionAnchor(for itemID: String, in window: NSWindow) -> CardTransitionAnchor? {
        guard !itemID.isEmpty, parent.isVisible,
              collectionView.window === window, scrollView.window === window,
              let identify = parent.selectionItemIdentifier ?? parent.itemIdentifier else { return nil }
        let count = parent.itemCount()
        var anchor: CardTransitionAnchor?
        for indexPath in collectionView.indexPathsForVisibleItems() {
            guard indexPath.section == 0, indexPath.item >= 0, indexPath.item < count,
                  identify(indexPath.item) == itemID else { continue }
            // ID 重复、模型/已显示图片失配时回退；部分可见的封面仍可作为液滴锚点。
            guard anchor == nil,
                  let cell = collectionView.item(at: indexPath) as? ExploreGridItem,
                  let snapshot = cell.cardTransitionSnapshot(for: itemID),
                  snapshot.window === window else { return nil }
            anchor = snapshot.anchor
        }
        return anchor
    }

    // MARK: - 换序移动动画（拖拽排序落地）

    /// 单次动画允许的最大移动数；超过就退回原地重配，避免大库一次挪几千个 item。
    private static let maxAnimatedMoves = 600

    private func currentParentItemIDs() -> [String]? {
        guard let identify = parent.itemIdentifier else { return nil }
        if let library = parent.library { return library.index.ids }
        let count = parent.itemCount()
        var ids: [String] = []
        ids.reserveCapacity(count)
        for index in 0..<count { ids.append(identify(index)) }
        return ids
    }

    fileprivate func recordDisplayedItemIDs() {
        displayedItemIDs = currentParentItemIDs()
    }

    private func activeIdentityProvider() -> ((Int) -> String)? {
        parent.selectionItemIdentifier ?? parent.itemIdentifier
    }

    /// O(1) 记录当前网格已上屏的轻量身份指纹（最多采样首部 8 项 + 中位 + 尾项）。
    func recordDisplayedItemFingerprint(count: Int) {
        guard count > 0, let identify = activeIdentityProvider() else {
            displayedHeadSampleIDs = []
            displayedMidSampleID = nil
            displayedTailSampleID = nil
            return
        }
        let headCount = min(count, 8)
        var head: [String] = []
        head.reserveCapacity(headCount)
        for idx in 0..<headCount {
            head.append(identify(idx))
        }
        displayedHeadSampleIDs = head
        displayedMidSampleID = identify(count / 2)
        displayedTailSampleID = identify(count - 1)
    }

    /// 数量增长时判断是否确为「前缀不变的分页追加」，避免把 13→24 的重置/切分类误走 `performBatchUpdates`
    /// 而让前 13 张旧卡片残留不刷新。
    func isAppendOnlyPrefixPreserved(oldCount: Int, newCount: Int) -> Bool {
        guard newCount > oldCount, oldCount > 0 else { return false }
        guard let identify = activeIdentityProvider() else { return true }
        guard !displayedHeadSampleIDs.isEmpty else { return false }
        let checkCount = min(oldCount, displayedHeadSampleIDs.count)
        for idx in 0..<checkCount {
            if identify(idx) != displayedHeadSampleIDs[idx] {
                return false
            }
        }
        if let oldTail = displayedTailSampleID, identify(oldCount - 1) != oldTail {
            return false
        }
        return true
    }

    /// 同数量场景（如 24→24、20→20）O(1) 检测列表内容是否已被整表替换。
    func hasContentFingerprintChanged(count: Int) -> Bool {
        guard count > 0, let identify = activeIdentityProvider() else { return false }
        let headCount = min(count, 8)
        guard displayedHeadSampleIDs.count == headCount else { return true }
        for idx in 0..<headCount {
            if identify(idx) != displayedHeadSampleIDs[idx] {
                return true
            }
        }
        if displayedMidSampleID != identify(count / 2) {
            return true
        }
        if displayedTailSampleID != identify(count - 1) {
            return true
        }
        return false
    }

    /// 数量不变时比对展示顺序与最新顺序。
    /// 返回 true 表示已处理（安排了移动动画，或内容整体换了已安排重配），调用方不必再走 reloadToken 分支。
    func reconcileItemOrderIfNeeded() -> Bool {
        guard parent.itemIdentifier != nil,
              let displayed = displayedItemIDs,
              let latest = currentParentItemIDs(),
              displayed.count == latest.count,
              displayed != latest else { return false }

        if Self.permutationMoves(from: displayed, to: latest) != nil {
            scheduleReorderAnimation()
        } else {
            // 同数量但不是同一批 ID（换目录等）：原地重配即可。
            refreshVisibleItems()
        }
        return true
    }

    private func scheduleReorderAnimation() {
        pendingReorderAnimation?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingReorderAnimation = nil
            self.performReorderAnimation()
        }
        pendingReorderAnimation = workItem
        // 和 reloadData / batch updates 一样延到下一轮 run loop，避开 SwiftUI update 期间改 AppKit 布局。
        DispatchQueue.main.async(execute: workItem)
    }

    private func performReorderAnimation() {
        guard canSafelyMutateVisibleItems,
              let displayed = displayedItemIDs,
              let latest = currentParentItemIDs(),
              displayed.count == latest.count else {
            reloadData()
            return
        }
        guard displayed != latest else { return }

        guard let moves = Self.permutationMoves(from: displayed, to: latest),
              !moves.isEmpty,
              moves.count <= Self.maxAnimatedMoves,
              parent.isVisible,
              collectionView.window != nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            reconfigureVisibleItems()
            return
        }

        displayedItemIDs = latest
        recordDisplayedItemFingerprint(count: latest.count)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1.0)
            context.allowsImplicitAnimation = true
            self.collectionView.animator().performBatchUpdates {
                for move in moves {
                    self.collectionView.moveItem(
                        at: IndexPath(item: move.from, section: 0),
                        to: IndexPath(item: move.to, section: 0)
                    )
                }
            } completionHandler: { [weak self] _ in
                guard let self else { return }
                // 卡片跟着 item 移动，内容本来就对；这里补一次重配同步勾选/编辑态等非顺序状态。
                self.reconfigureVisibleItems()
                self.handleScrollUpdate()
            }
        }
    }

    /// old → new 是同一批 ID 的重排时，返回需要移动的 (from, to)；否则 nil。
    static func permutationMoves(from old: [String], to new: [String]) -> [(from: Int, to: Int)]? {
        guard old.count == new.count else { return nil }
        var oldIndexByID: [String: Int] = [:]
        oldIndexByID.reserveCapacity(old.count)
        for (index, id) in old.enumerated() {
            guard oldIndexByID.updateValue(index, forKey: id) == nil else { return nil }
        }
        var used = [Bool](repeating: false, count: old.count)
        var moves: [(from: Int, to: Int)] = []
        for (newIndex, id) in new.enumerated() {
            guard let oldIndex = oldIndexByID[id], !used[oldIndex] else { return nil }
            used[oldIndex] = true
            if oldIndex != newIndex {
                moves.append((from: oldIndex, to: newIndex))
            }
        }
        return moves
    }

    func performBatchUpdates(insertedCount: Int, oldCount: Int) {
        // 延迟 batch updates，避免在窗口 display cycle 内同步触发布局循环
        pendingReload?.cancel()
        pendingBatchUpdate?.cancel()
        pendingReorderAnimation?.cancel()
        pendingReorderAnimation = nil
        let newTotal = oldCount + insertedCount
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingBatchUpdate = nil
            self.lastItemCount = newTotal
            let currentCount = self.collectionView.numberOfItems(inSection: 0)

            guard newTotal > currentCount else {
                self.lastReportedVisibleItemRange = nil
                self.layout.hoverExpansionAllowance = self.parent.hoverExpansionAllowance
                self.layout.preferredColumnCount = self.parent.gridColumnCount
                // reloadData 会完全重建布局，不需要手动 invalidateLayout
                self.collectionView.reloadData()
                self.recordDisplayedItemIDs()
                self.recordDisplayedItemFingerprint(count: newTotal)
                self.layoutDocument()
                return
            }

            let newIndexPaths = (currentCount..<newTotal).map {
                IndexPath(item: $0, section: 0)
            }

            self.layout.hoverExpansionAllowance = self.parent.hoverExpansionAllowance
            self.layout.preferredColumnCount = self.parent.gridColumnCount
            // performBatchUpdates 内部会自动重新计算布局，
            // 在 insertItems 之前 invalidateLayout 会清除旧布局缓存，
            // 导致 NSCollectionView 无法计算插入动画的起点/终点，触发崩溃
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.collectionView.performBatchUpdates {
                    self.collectionView.insertItems(at: Set(newIndexPaths))
                } completionHandler: { [weak self] _ in
                    self?.recordDisplayedItemIDs()
                    self?.recordDisplayedItemFingerprint(count: newTotal)
                    self?.layoutDocument()
                    self?.applyPendingRestoreScrollOffsetIfNeeded()
                }
                CATransaction.commit()
            }
        }
        pendingBatchUpdate = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    /// 只记录稳定 ID 和行内偏移；不持有图片或复用中的 cell。
    func captureLibraryAnchor(visible: Set<IndexPath>? = nil) {
        guard let library = parent.library, parent.isVisible, library.session.coordinator === self,
              pendingLibraryPage == nil, pendingReload == nil, pendingReorderAnimation == nil,
              scrollView.window != nil, scrollView.contentView.bounds.height > 1 else { return }
        let rect = scrollView.contentView.bounds
        guard let path = (visible ?? Set(collectionView.indexPathsForVisibleItems())).min(by: { $0.item < $1.item }),
              library.index.ids.indices.contains(path.item),
              (collectionView.item(at: path) as? ExploreGridItem)?.representedLibraryID == library.index.ids[path.item],
              let first = layout.layoutAttributesForItem(at: path), first.frame.intersects(rect) else { return }
        let idx = path.item
        let offset = max(0, rect.minY)
        if library.session.anchors.count > 96 {
            library.session.anchors = library.session.anchors.filter { $0.key.query.isEmpty }
        }
        library.session.anchors[library.page] = LibraryGridAnchor(id: library.index.ids[idx],
            distance: offset - first.frame.minY, offset: offset)
    }

    func scheduleLibraryRestore() {
        pendingLibraryPage = parent.library?.page
        DispatchQueue.main.async { [weak self] in self?.restoreLibraryIfReady() }
    }

    private func restoreLibraryIfReady() {
        guard let page = pendingLibraryPage, let library = parent.library,
              page == library.page, parent.isVisible, library.session.coordinator === self,
              pendingReload == nil, lastItemCount == library.index.ids.count,
              scrollView.contentView.bounds.height > 1 else { return }
        if let zoom = libraryZoom, let target = zoom.target, target == parent.gridColumnCount,
           let position = library.index.positions[zoom.anchor], acceptsLibraryInput {
            // 直接恢复卡内相对位置，不能先展示旧首行再跳到指针下的一行。
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            layoutDocument()
            if let frame = layout.layoutAttributesForItem(at: IndexPath(item: position, section: 0))?.frame {
                let y = frame.minY + zoom.fraction * frame.height - (zoom.motion.pivot.y - zoom.viewport.minY)
                pendingLibraryPage = nil
                applyRestoredScrollOffset(y)
                collectionView.needsLayout = true
                collectionView.layoutSubtreeIfNeeded()
                settleLibraryZoom(zoom)
                captureLibraryAnchor()
                return
            }
        }
        cancelLibraryZoom()
        layoutDocument()
        let y = library.session.anchors[page]?.target(in: library.index) { idx in
            layout.layoutAttributesForItem(at: IndexPath(item: idx, section: 0))?.frame.minY
        } ?? 0
        pendingLibraryPage = nil
        applyRestoredScrollOffset(y)
    }

    func scrollToTop() {
        lastReportedVisibleItemRange = nil
        lastReportedScrollOffset = 0
        lastFineReportedScrollOffset = 0
        pendingFineScrollOffsetReport?.cancel()
        pendingFineScrollOffsetReport = nil
        let origin = NSPoint(x: 0, y: 0)
        scrollView.contentView.scroll(to: origin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        DispatchQueue.main.async { [weak self] in
            self?.parent.onScrollOffsetChange?(0)
        }
    }

    func restoreScrollOffset(_ offset: CGFloat) {
        pendingRestoreScrollOffset = max(0, offset)
        DispatchQueue.main.async { [weak self] in
            self?.applyPendingRestoreScrollOffsetIfNeeded()
        }
        DispatchQueue.main.async { [weak self] in
            self?.applyPendingRestoreScrollOffsetIfNeeded()
        }
    }

    private func applyRestoredScrollOffset(_ targetOffset: CGFloat) {
        layoutDocument()
        let visibleBounds = scrollView.contentView.bounds
        let maxOriginY = max(0, collectionView.frame.height - visibleBounds.height)
        let clampedY = min(max(0, targetOffset), maxOriginY)
        let origin = NSPoint(x: 0, y: clampedY)
        scrollView.contentView.scroll(to: origin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        lastReportedVisibleItemRange = nil
        lastReportedScrollOffset = clampedY
        handleScrollUpdate()
    }

    private func applyPendingRestoreScrollOffsetIfNeeded() {
        guard let targetOffset = pendingRestoreScrollOffset else { return }
        pendingRestoreScrollOffset = nil
        applyRestoredScrollOffset(targetOffset)
    }

    /// 当前数据源范围内的可见 indexPath。
    /// 布局缓存 / 已挂载 item 都可能短暂持有过期路径；这里统一裁剪到合法区间。
    private func targetVisibleIndexPaths(itemCount: Int) -> Set<IndexPath> {
        guard itemCount > 0 else { return [] }

        var targetIndexPaths = Set(collectionView.indexPathsForVisibleItems())
        if let layout = collectionView.collectionViewLayout {
            // 切换 tab 返回时，NSCollectionView 偶尔只保留下半部分现存 item，
            // 这时 indexPathsForVisibleItems() 会变成“不完整但非空”的脏状态。
            // 不能只信任当前已挂载的 item，必须结合当前 viewport 的 layout attributes
            // 重新推导整块可见区应当存在的 indexPath，才能把顶部缺失的 cell 补回来。
            let visibleRectInCollection = collectionView.convert(
                scrollView.contentView.bounds.insetBy(dx: 0, dy: -160),
                from: scrollView.contentView
            )
            let layoutIndexPaths = layout.layoutAttributesForElements(in: visibleRectInCollection)
                .compactMap(\.indexPath)
            targetIndexPaths.formUnion(layoutIndexPaths)
        }

        return Set(targetIndexPaths.filter { indexPath in
            indexPath.section == 0 && indexPath.item >= 0 && indexPath.item < itemCount
        })
    }

    /// 数据源与 collection view 是否已对齐，且没有尚未落地的整表/批量更新。
    /// 未对齐时调用 `reloadItems(at:)` 极易触发 AppKit 内部断言/SIGSEGV。
    private var canSafelyMutateVisibleItems: Bool {
        guard pendingReload == nil, pendingBatchUpdate == nil else { return false }
        let dataCount = parent.itemCount()
        guard dataCount == lastItemCount else { return false }
        // numberOfItems 在 section 尚未建立时可能不可用；单 section 网格且 dataCount==0 时直接视为安全对齐。
        if dataCount == 0 { return true }
        return collectionView.numberOfItems(inSection: 0) == dataCount
    }

    private func reconfigureVisibleItems() {
        guard canSafelyMutateVisibleItems else { return }
        // 重配后可见 cell 都按最新数据显示，展示顺序即最新顺序。
        recordDisplayedItemIDs()

        let itemCount = parent.itemCount()
        let visibleIndexPaths = targetVisibleIndexPaths(itemCount: itemCount)
        guard !visibleIndexPaths.isEmpty else { return }

        var missingIndexPaths = Set<IndexPath>()
        for indexPath in visibleIndexPaths {
            guard let item = collectionView.item(at: indexPath) as? ExploreGridItem else {
                missingIndexPaths.insert(indexPath)
                continue
            }

            // 混排网格：现挂 cell 类与该 index 期望类不符（同数量内容替换后文件夹↔项目互换），
            // configure 的 as? 转型会静默失败留下旧内容；这里转 missing 走 reloadItems 重建。
            let expectedType = parent.cellClassForItem?(indexPath.item) ?? parent.cellClass
            if type(of: item) != expectedType {
                missingIndexPaths.insert(indexPath)
                continue
            }

            item.hoverExpansionAllowance = parent.hoverExpansionAllowance
            item.setHoverInteractionEnabled(isHoverInteractionEnabled)
            configureLibraryIdentity(item, at: indexPath)
            parent.configureCell(item, indexPath.item)
        }

        guard !missingIndexPaths.isEmpty else { return }
        // 二次校验：reload 前再确认路径仍在当前数据源范围内，且未插入新的批量更新。
        guard canSafelyMutateVisibleItems else { return }
        let latestCount = parent.itemCount()
        let safeMissing = Set(missingIndexPaths.filter {
            $0.section == 0 && $0.item >= 0 && $0.item < latestCount
        })
        guard !safeMissing.isEmpty else { return }

        // 局部 reload 期间禁用隐式动画，避免与布局恢复叠在一起。
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            collectionView.reloadItems(at: safeMissing)
            CATransaction.commit()
        }
    }

    func visibilityDidChange(isVisible: Bool) {
        cancelPendingVisibilityRefreshes()

        guard isVisible else {
            cancelLibraryZoom()
            scrollDebounceWorkItem?.cancel()
            restoreHoverWorkItem?.cancel()
            setHoverInteractionEnabledForVisibleItems(false)
            return
        }

        setHoverInteractionEnabledForVisibleItems(true)
        scheduleNonDestructiveVisibilityRestore()
        if pendingLibraryPage != nil { scheduleLibraryRestore() }
    }

    func viewportDidResize() {
        if let zoom = libraryZoom {
            if let target = zoom.target, target == parent.gridColumnCount, zoom.viewport.size == scrollView.contentView.bounds.size {
                // 只有列数变化。由随后 scheduleLibraryRestore 的同一轮完成内容尺寸、锚点与转场。
                if layout.preferredColumnCount != target {
                    layout.preferredColumnCount = target
                    layout.invalidateLayout()
                }
                return
            }
            cancelLibraryZoom()
        }
        lastLaidOutWidth = 0
        layout.hoverExpansionAllowance = parent.hoverExpansionAllowance
        layout.preferredColumnCount = parent.gridColumnCount
        if let insets = parent.contentInsets {
            layout.contentInsets = insets
        }
        syncHoverAllowanceForVisibleItems()
        layout.invalidateLayout()
        scheduleViewUpdateLayout()
        if pendingLibraryPage != nil { scheduleLibraryRestore() }
    }

    func configureScrollingMode(_ allowsScrolling: Bool) {
        guard let scrollView = scrollView as? ExploreGridScrollView else { return }
        // #130/#132/#133：updateNSView 每次 SwiftUI 更新都会调这里。稳态下
        // 反复给 scroller 赋 has*/nil（即使值相同）会触发 AppKit 内部 tile/
        // 约束标脏，等于每轮渲染都把窗口标脏一次，喂大约束循环。只在滚动
        // 模式真正变化时才重配；scroller 被 AppKit 自动重挂时也必须重配，
        // 保证挂上的始终是隐形占位类（见 ExploreGridLayoutRegression 断言）。
        let modeChanged = scrollView.allowsGridScrolling != allowsScrolling
        let scrollerReattached = !(scrollView.verticalScroller is ExploreGridInvisibleScroller)
            || !(scrollView.horizontalScroller is ExploreGridInvisibleScroller)
            || scrollView.hasVerticalScroller
            || scrollView.hasHorizontalScroller
        scrollView.allowsGridScrolling = allowsScrolling
        guard modeChanged || scrollerReattached else { return }
        self.scrollView.verticalScrollElasticity = allowsScrolling ? .allowed : .none
        // Scroller 只在初始化/此配置入口修改，绝不在 tile()/layout() 里改。
        // AppKit 的 NSCollectionView resize-to-fit 会嵌套触发 tile；在 tile 内
        // 改 scroller 会再次调整 clipView bounds，形成主线程栈溢出。
        self.scrollView.hasVerticalScroller = false
        self.scrollView.hasHorizontalScroller = false
        if !(scrollView.verticalScroller is ExploreGridInvisibleScroller) {
            let invisibleV = ExploreGridInvisibleScroller()
            invisibleV.scrollerStyle = .overlay
            self.scrollView.verticalScroller = invisibleV
        }
        if !(scrollView.horizontalScroller is ExploreGridInvisibleScroller) {
            let invisibleH = ExploreGridInvisibleScroller()
            invisibleH.scrollerStyle = .overlay
            self.scrollView.horizontalScroller = invisibleH
        }

        // `allowsScrolling=false` 时本 NSScrollView 不内部滚动（外层 SwiftUI ScrollView 总滚动），
        // 默认 NSClipView.masksToBounds=true 会把 cell hover 1.02 缩放在网格四角溢出的部分裁掉。
        // 在非滚动模式下解除该裁切（cell 自带 zPosition=100 抬层，不会被邻居/父级遮挡）。
        // 仍滚动模式下保持默认裁切，避免滚动出可视区的内容溢出可见。
        applyClipMaskingForScrollingMode(allowsScrolling)
    }

    /// 根据是否允许滚动调整 clipView / collectionView 层的裁切。
    /// 仅在非滚动模式下解除裁切，确保 hover 缩放在网格边缘不被切。
    private func applyClipMaskingForScrollingMode(_ allowsScrolling: Bool) {
        scrollView.contentView.wantsLayer = true
        scrollView.contentView.layer?.masksToBounds = allowsScrolling
        collectionView.layer?.masksToBounds = allowsScrolling
    }

    /// 父端 `contentInsets` 变化时由 container 触发，写回 layout 并强制重排。
    /// 写 nil 时保持现有值不变（container 不会调本方法），由 container 侧的 equality 判断决定。
    func applyContentInsetsIfNeeded() {
        guard let insets = parent.contentInsets else { return }
        layout.contentInsets = insets
        layout.invalidateLayout()
        scheduleViewUpdateLayout()
    }

    func forceVisibilityRefresh() {
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.parent.isVisible else { return }

            let expectedCount = self.parent.itemCount()
            let currentCount = self.collectionView.numberOfItems(inSection: 0)

            self.lastReportedVisibleItemRange = nil
            self.lastReportedScrollOffset = nil
            self.lastLaidOutWidth = 0
            self.layout.hoverExpansionAllowance = self.parent.hoverExpansionAllowance
            self.layout.preferredColumnCount = self.parent.gridColumnCount

            if expectedCount != currentCount {
                // 数据数量真变化时才整表 reloadData。
                self.lastItemCount = expectedCount
                self.layout.invalidateLayout()
                self.collectionView.reloadData()
                self.recordDisplayedItemIDs()
            } else {
                // 数量未变 → 只重配可视 cell，保留图片，不重启下载。
                // 历史上这里曾用双层 reloadData 作"切回 tab 双保险"，会强制重建可视 cell
                // 并重启 Kingfisher 任务，触发不必要的下载和解码——已由
                // scheduleNonDestructiveVisibilityRestore() 路径覆盖。
                self.layout.invalidateLayout()
                self.reconfigureVisibleItems()
            }

            self.collectionView.needsLayout = true
            self.collectionView.layoutSubtreeIfNeeded()
            self.layoutDocument()
            self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
            self.handleScrollUpdate()
        }
        pendingVisibilityRefreshWorkItems.append(workItem)
        DispatchQueue.main.async(execute: workItem)
    }

    /// 延迟合并布局调用，避免在窗口 display cycle 内重复触发。
    private func scheduleDeferredLayout() {
        pendingLayoutDocument?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.pendingLayoutDocument = nil
            self?.layoutDocument()
        }
        pendingLayoutDocument = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    func scheduleViewUpdateLayout() {
        pendingViewUpdateLayout?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingViewUpdateLayout = nil
            self.layout.hoverExpansionAllowance = self.parent.hoverExpansionAllowance
            self.layout.preferredColumnCount = self.parent.gridColumnCount
            self.layout.invalidateLayout()
            self.syncHoverAllowanceForVisibleItems()
            self.layoutDocument()
            self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.layoutDocument()
                self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
            }
        }
        pendingViewUpdateLayout = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    private func scheduleNonDestructiveVisibilityRestore() {
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.parent.isVisible else { return }

            self.setHoverInteractionEnabledForVisibleItems(true)
            self.layout.hoverExpansionAllowance = self.parent.hoverExpansionAllowance
            self.layout.preferredColumnCount = self.parent.gridColumnCount
            self.syncHoverAllowanceForVisibleItems()
            // isHidden 切换时 AppKit 会跳过 NSCollectionView 的 layout pass，
            // 导致上半部分 items 丢失 prepare 状态。必须显式 invalidateLayout
            // + layoutSubtreeIfNeeded 强制重新 prepare，否则 layoutDocument()
            // 内部的条件判断（widthChanged 等）可能全为 false，跳过重建。
            self.lastLaidOutWidth = 0
            self.layout.invalidateLayout()
            self.collectionView.needsLayout = true
            self.collectionView.layoutSubtreeIfNeeded()
            self.layoutDocument()
            self.scrollView.reflectScrolledClipView(self.scrollView.contentView)

            // 切页恢复时不要整表 reloadData()。
            // 整表 reload 会先拆掉当前可视 item，再等下一轮布局重建，
            // 用户就会看到切 tab 的瞬间空白。这里仅重配当前可视 items，
            // 既能恢复顶部 cell 的内容/layer，又不会把整块网格清空。
            self.reconfigureVisibleItems()

            DispatchQueue.main.async { [weak self] in
                guard let self, self.parent.isVisible else { return }
                self.setHoverInteractionEnabledForVisibleItems(true)
                self.collectionView.needsLayout = true
                self.collectionView.layoutSubtreeIfNeeded()
                self.layoutDocument()
                self.reconfigureVisibleItems()
                self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
                self.handleScrollUpdate()
                self.restoreHoverForCurrentMouseLocation()
            }
        }
        pendingVisibilityRefreshWorkItems.append(workItem)
        DispatchQueue.main.async(execute: workItem)
    }

    private func cancelPendingVisibilityRefreshes() {
        pendingVisibilityRefreshWorkItems.forEach { $0.cancel() }
        pendingVisibilityRefreshWorkItems.removeAll()
    }

    private func setHoverInteractionEnabledForVisibleItems(_ enabled: Bool) {
        guard isHoverInteractionEnabled != enabled else { return }
        isHoverInteractionEnabled = enabled
        for item in collectionView.visibleItems() {
            (item as? ExploreGridItem)?.setHoverInteractionEnabled(enabled)
        }
    }

    private func syncHoverAllowanceForVisibleItems() {
        let allowance = parent.hoverExpansionAllowance
        for item in collectionView.visibleItems() {
            (item as? ExploreGridItem)?.hoverExpansionAllowance = allowance
        }
    }

    private func scheduleHoverRestore() {
        restoreHoverWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.restoreHoverWorkItem = nil
            if self.parent.library != nil {
                self.restoreHoverForCurrentMouseLocation()
                return
            }
            self.setHoverInteractionEnabledForVisibleItems(true)
            self.restoreHoverForCurrentMouseLocation()
        }
        restoreHoverWorkItem = workItem
        let delay = parent.library == nil ? 0.18 : max(0.065, zoomSettlingUntil - CACurrentMediaTime())
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func restoreHoverForCurrentMouseLocation() {
        if let library = parent.library {
            guard libraryZoom == nil, parent.isVisible, library.session.coordinator === self,
                  let window = scrollView.window else { return }
            setHoverInteractionEnabledForVisibleItems(true)
            // 轻量悬停先反馈，媒体卡自己的 idle 闸门负责延后 GIF 和预热。
            let point = collectionView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            guard window.isKeyWindow, scrollView.contentView.bounds.contains(point),
                  let path = collectionView.indexPathForItem(at: point),
                  library.index.ids.indices.contains(path.item),
                  let item = collectionView.item(at: path) as? ExploreGridItem,
                  item.representedLibraryID == library.index.ids[path.item] else { return }
            _ = item.updateHoverStateFromCurrentMouseLocation(animated: true)
            return
        }
        let visibleItems = collectionView.visibleItems().compactMap { $0 as? ExploreGridItem }
        for item in visibleItems {
            item.clearHover(animated: false)
        }

        for item in visibleItems {
            if item.updateHoverStateFromCurrentMouseLocation(animated: false) {
                break
            }
        }
    }

    func layoutDocument() {
        guard !isLayoutingDocument else { return }
        isLayoutingDocument = true
        isUpdatingDocumentLayout = true
        defer {
            isLayoutingDocument = false
            isUpdatingDocumentLayout = false
        }

        let requestedWidth = max(parent.layoutWidth, scrollView.contentView.bounds.width)
        let width = max(1, requestedWidth)
        let widthChanged = abs(width - lastLaidOutWidth) > 0.5
        lastLaidOutWidth = width

        // NSCollectionViewLayout 依赖 collectionView.bounds.width 计算列数与内容高度。
        // 初次布局时 collectionView 仍可能是 .zero，必须先给它正确宽度，再读取 contentSize。
        let provisionalGridHeight = max(1, collectionView.frame.height, layout.collectionViewContentSize.height)
        let provisionalCollectionFrame = CGRect(x: 0, y: 0, width: width, height: provisionalGridHeight)
        if collectionView.frame != provisionalCollectionFrame {
            collectionView.frame = provisionalCollectionFrame
        }

        let expectedItemCount = parent.itemCount()
        let layoutNeedsRebuild = expectedItemCount > 0 && layout.cachedItemCount != expectedItemCount
        let collectionWidthMismatch = abs(collectionView.bounds.width - width) > 0.5
        let preparedWidthMismatch = abs(layout.preparedWidth - width) > 0.5

        // 宽度变化或缓存缺失时让 layout 失效；否则 collection view 可能保留空布局，
        // 表现为切回页面/调整宽度后空白，直到滚动事件触发下一次布局。
        if widthChanged || layoutNeedsRebuild || collectionWidthMismatch || preparedWidthMismatch {
            layout.hoverExpansionAllowance = parent.hoverExpansionAllowance
            layout.preferredColumnCount = parent.gridColumnCount
            layout.invalidateLayout()
            collectionView.needsLayout = true
            collectionView.layoutSubtreeIfNeeded()
        }

        // 读取内容高度；此时 collectionView 已有正确宽度，contentSize 才可靠。
        let gridHeight = max(1, layout.collectionViewContentSize.height)
        let newCollectionFrame = CGRect(x: 0, y: 0, width: width, height: gridHeight)

        // 只在 frame 真正变化时才设置，避免无意义地标记 needsLayout
        if collectionView.frame != newCollectionFrame {
            collectionView.frame = newCollectionFrame
        }

        reportContentHeightIfNeeded(newCollectionFrame.height)

        let visibleBounds = scrollView.contentView.bounds
        let maxOriginY = max(0, newCollectionFrame.height - visibleBounds.height)
        let clampedOrigin = NSPoint(
            x: 0,
            y: min(max(visibleBounds.origin.y, 0), maxOriginY)
        )
        if abs(clampedOrigin.y - visibleBounds.origin.y) > 0.5 || abs(visibleBounds.origin.x) > 0.5 {
            scrollView.contentView.scroll(to: clampedOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func reportContentHeightIfNeeded(_ height: CGFloat) {
        let normalizedHeight = max(1, ceil(height))
        guard abs(normalizedHeight - lastReportedContentHeight) > 0.5 else { return }
        lastReportedContentHeight = normalizedHeight
        guard let onContentHeightChange = parent.onContentHeightChange else { return }
        DispatchQueue.main.async {
            onContentHeightChange(normalizedHeight)
        }
    }
}

// MARK: - NSCollectionViewDataSource

extension ExploreGridCoordinator: NSCollectionViewDataSource {

    func numberOfSections(in collectionView: NSCollectionView) -> Int {
        1
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        parent.itemCount()
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        itemForRepresentedObjectAt indexPath: IndexPath
    ) -> NSCollectionViewItem {
        let cellType = parent.cellClassForItem?(indexPath.item) ?? parent.cellClass
        let item = collectionView.makeItem(
            withIdentifier: cellType.gridReuseIdentifier,
            for: indexPath
        ) as! ExploreGridItem

        item.isLibraryCard = parent.library != nil
        configureLibraryIdentity(item, at: indexPath)
        item.hoverExpansionAllowance = parent.hoverExpansionAllowance
        item.setHoverInteractionEnabled(isHoverInteractionEnabled)
        parent.configureCell(item, indexPath.item)
        return item
    }

    // MARK: 拖拽源（可选；pasteboardWriterForItem 为 nil 的页面不触发）

    func collectionView(
        _ collectionView: NSCollectionView,
        pasteboardWriterForItemAt indexPath: IndexPath
    ) -> NSPasteboardWriting? {
        parent.pasteboardWriterForItem?(indexPath.item)
    }
}

// MARK: - NSCollectionViewDelegate

extension ExploreGridCoordinator: NSCollectionViewDelegate {

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        guard let indexPath = indexPaths.first else { return }
        collectionView.deselectItems(at: indexPaths)
        // 可拖拽网格：按压期间只暂存，松开且没拖动才算点击（见 ExploreGridCollectionView）。
        if let gridView = collectionView as? ExploreGridCollectionView,
           gridView.deferClickIfPressing(indexPath) {
            return
        }
        performSelect(at: indexPath)
    }

    fileprivate func performSelect(at indexPath: IndexPath) {
        guard indexPath.section == 0,
              indexPath.item >= 0,
              indexPath.item < parent.itemCount() else { return }
        if let library = parent.library {
            guard acceptsLibraryInput, library.index.ids.indices.contains(indexPath.item),
                  let item = collectionView.item(at: indexPath) as? ExploreGridItem,
                  item.representedLibraryID == library.index.ids[indexPath.item] else { return }
        }
        if let onSelectionSource = parent.onSelectionSource {
            onSelectionSource(indexPath.item, selectionSource(at: indexPath))
        }
        parent.onSelect?(indexPath.item)
    }

    // MARK: 拖拽排序落点（可选；onValidateReorderDrop 为 nil 的页面完全不走这些分支）

    /// 从粘贴板读出全部拖拽字符串负载（多选拖拽时有多条）。
    nonisolated private static func dropPayloadStrings(from pasteboard: NSPasteboard) -> [String] {
        if let objects = pasteboard.readObjects(forClasses: [NSString.self], options: nil) as? [String],
           !objects.isEmpty {
            return objects
        }
        if let single = pasteboard.string(forType: .string) {
            return [single]
        }
        return []
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        validateDrop draggingInfo: NSDraggingInfo,
        proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
        dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>
    ) -> NSDragOperation {
        guard parent.onValidateReorderDrop != nil, parent.onPerformReorderDrop != nil else {
            return []
        }
        let itemCount = collectionView.numberOfItems(inSection: 0)
        guard itemCount > 0 else { return [] }

        // 统一改写为 .before 插入语义：targetIndex = 插入到该 index 之前；
        // 系统对网格在末尾空隙提出的 .on last → 追加到末尾（targetIndex == itemCount）。
        let targetIndex: Int
        switch proposedDropOperation.pointee {
        case .before:
            targetIndex = min(max(0, proposedDropIndexPath.pointee.item), itemCount)
        case .on:
            targetIndex = proposedDropIndexPath.pointee.item >= itemCount - 1 ? itemCount : proposedDropIndexPath.pointee.item
        @unknown default:
            targetIndex = min(max(0, proposedDropIndexPath.pointee.item), itemCount)
        }

        // hover 期间每次鼠标移动都会进来：同一次拖拽只读一次粘贴板，
        // 落点没变就直接复用上一次的校验结果。
        let sequence = draggingInfo.draggingSequenceNumber
        let accepted: Bool
        if let cache = dropValidationCache, cache.sequence == sequence {
            if cache.targetIndex == targetIndex {
                accepted = cache.accepted
            } else {
                accepted = parent.onValidateReorderDrop?(cache.payloads, targetIndex) ?? false
                dropValidationCache = DropValidationCache(
                    sequence: sequence, payloads: cache.payloads,
                    targetIndex: targetIndex, accepted: accepted
                )
            }
        } else {
            let payloads = Self.dropPayloadStrings(from: draggingInfo.draggingPasteboard)
            accepted = parent.onValidateReorderDrop?(payloads, targetIndex) ?? false
            dropValidationCache = DropValidationCache(
                sequence: sequence, payloads: payloads,
                targetIndex: targetIndex, accepted: accepted
            )
        }
        guard accepted else { return [] }

        proposedDropIndexPath.pointee = NSIndexPath(forItem: min(targetIndex, itemCount), inSection: 0)
        proposedDropOperation.pointee = .before
        return .move
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        acceptDrop draggingInfo: NSDraggingInfo,
        indexPath: IndexPath,
        dropOperation: NSCollectionView.DropOperation
    ) -> Bool {
        guard let onPerform = parent.onPerformReorderDrop else { return false }
        let itemCount = collectionView.numberOfItems(inSection: 0)
        // validateDrop 已统一改写为 .before；这里再做一次防御性归一。
        // .on last 视为追加到末尾（targetIndex == itemCount）。
        var targetIndex: Int
        if dropOperation == .on, indexPath.item >= itemCount - 1 {
            targetIndex = itemCount
        } else {
            targetIndex = min(max(0, indexPath.item), itemCount)
        }
        dropValidationCache = nil
        let payloads = Self.dropPayloadStrings(from: draggingInfo.draggingPasteboard)
        let consumed = onPerform(payloads, targetIndex)
        AppLogger.debug(.grid, "[DragDiag] 排序落点落地", metadata: [
            "targetIndex": targetIndex,
            "itemCount": itemCount,
            "payloadStrings": payloads.count,
            "consumed": consumed
        ])
        return consumed
    }

    // MARK: 拖拽诊断（每次拖拽一条，便于从 waifux.log 复盘「拖了但没落地」）

    func collectionView(
        _ collectionView: NSCollectionView,
        draggingSession session: NSDraggingSession,
        willBeginAt screenPoint: NSPoint,
        forItemsAt indexPaths: Set<IndexPath>
    ) {
        (collectionView as? ExploreGridCollectionView)?.dragSessionDidBegin()
        dropValidationCache = nil
        AppLogger.debug(.grid, "[DragDiag] 拖拽开始", metadata: [
            "draggedItems": indexPaths.count,
            "payloadStrings": Self.dropPayloadStrings(from: session.draggingPasteboard).count
        ])
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        draggingSession session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        dragOperation operation: NSDragOperation
    ) {
        (collectionView as? ExploreGridCollectionView)?.dragSessionDidEnd()
        dropValidationCache = nil
    }
}

// MARK: - ExploreGridCollectionViewLayoutDelegate

extension ExploreGridCoordinator: ExploreGridCollectionViewLayoutDelegate {

    func collectionView(_ collectionView: NSCollectionView, aspectRatioForItemAt indexPath: IndexPath) -> CGFloat {
        parent.aspectRatio(indexPath.item)
    }
}
