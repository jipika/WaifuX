import SwiftUI
import AppKit
import Combine

// MARK: - WaifuX GuideKit · 引擎
// 步进状态机 + 遮罩窗口 + 键盘推进 + 持久化。
// 遮罩窗 level = .modalPanel(8)：盖住主窗口/详情浮层，但**低于菜单栏(24)/状态项(25)**，
// 菜单栏步骤时菜单栏保持真实可见（有意为之，见 Docs/Guide-Kit-Design.md §3.2）。

@MainActor
final class GuideEngine: ObservableObject {
    static let shared = GuideEngine()
    private init() {}

    // MARK: 状态
    @Published private(set) var activeTour: GuideTour?
    @Published private(set) var stepIndex: Int = 0
    @Published private(set) var canGoPrevious: Bool = false
    @Published private(set) var isOnLastResolvableStep: Bool = false
    /// 遮罩窗口本地坐标（y 向下）。nil = 无锚点居中文字卡。
    @Published private(set) var currentHole: CGRect?
    /// 遮罩窗口本地的可用区（screen.visibleFrame：剔除菜单栏与 Dock）。
    /// 气泡定位必须夹取在此范围内，避免被 Dock 挡住。
    @Published private(set) var usableRect: CGRect?

    var isTourActive: Bool { activeTour != nil }

    /// 该窗口是否为本引擎的遮罩窗（锚点上报用它排除错误宿主）。
    func isOverlayWindow(_ window: NSWindow) -> Bool {
        window === overlayWindow
    }
    var currentStep: GuideStep? {
        guard let tour = activeTour, tour.steps.indices.contains(stepIndex) else { return nil }
        return tour.steps[stepIndex]
    }
    var stepCount: Int { activeTour?.steps.count ?? 0 }

    private var overlayWindow: NSWindow?
    private var hostScreen: NSScreen?
    private var keyboardMonitor: Any?
    private var cancellables = Set<AnyCancellable>()
    private var recordProgressOnFinish = true
    private let progressStore = GuideProgressStore()
    private var currentTab: MainTab = .home
    private var isDetailPresented = false
    private var pendingAutoplayToken = UUID()
    private var pendingAutoplayTourID: String?
    private var visitedIndices: [Int] = []
    private var didDisplayAnyStep = false

    // MARK: - 触达层入口

    /// 取消未开始的自动播放预约。tourID 为 nil 时取消任意预约。
    func cancelPendingAutoplay(tourID: String? = nil) {
        if let tourID, pendingAutoplayTourID != tourID { return }
        pendingAutoplayToken = UUID()
        pendingAutoplayTourID = nil
    }

    /// 页面/窗口关闭时，若对应导览正在播，立即收起且不记为已完成。
    func dismissActiveTourIfMatching(_ tourIDs: Set<String>) {
        guard let active = activeTour, tourIDs.contains(active.id) else { return }
        end(markCompleted: false)
    }

    /// 打开顶栏「?」操作指引弹窗时调用，避免未决自动导览盖在弹窗上面。
    func noteHelpPopoverOpened() {
        cancelPendingAutoplay()
    }

    /// ContentView 在 onAppear（isInitial: true，延迟更久等首帧/数据）与 tab 切换时调用。
    /// 每次调用都会取消未决的自动播放，再按需为当前 tab 重新调度——
    /// 保证「延迟期间切走 tab / 打开详情 / 切去设置窗」都不会在错页面开播。
    func noteTabActivated(_ tab: MainTab, isInitial: Bool = false, isDetailPresented: Bool = false) {
        currentTab = tab
        self.isDetailPresented = isDetailPresented
        cancelPendingAutoplay()
        guard !isTourActive, !isDetailPresented else { return }
        guard let tour = GuideTours.tour(for: tab) else { return }
        let delay: TimeInterval = isInitial ? 1.5 : 0.8
        scheduleAutoplay(tour, delay: delay) { [weak self] in
            guard let self else { return false }
            guard self.currentTab == tab, !self.isDetailPresented else { return false }
            return self.isMainWindowReadyForAutoplay()
        }
    }

    /// 详情路由变化时调用（ContentView 监听 detailPath）。
    /// - 退出详情：立刻取消未决 detail 预约，并收起正在播的 detail 导览。
    /// - 进入壁纸/动态详情：取消未决 tab 预约，延迟预约 detail 导览。
    /// - 进入动漫/漫画详情：仅取消未决 tab 预约，不触发 detail 导览也不记完成。
    func noteDetailVisibilityChanged(isPresented: Bool, isSupportedRoute: Bool) {
        let wasPresented = isDetailPresented
        isDetailPresented = isPresented

        if !isPresented {
            cancelPendingAutoplay(tourID: GuideTours.detail.id)
            dismissActiveTourIfMatching([GuideTours.detail.id])
            return
        }

        cancelPendingAutoplay()
        guard isSupportedRoute, !wasPresented else { return }
        scheduleAutoplay(GuideTours.detail, delay: 1.0) { [weak self] in
            guard let self else { return false }
            guard self.isDetailPresented else { return false }
            return self.isMainWindowReadyForAutoplay()
        }
    }

    /// 独立窗口/特定功能触发入口（如用户手动开启「动态锁屏」开关）。
    /// 与主窗口自动播放共享令牌，且在开播前校验宿主窗口仍可见。
    func noteSheetOpened(_ tour: GuideTour, requiredAnchor: GuideAnchorID? = nil) {
        cancelPendingAutoplay()
        scheduleAutoplay(tour, delay: 0.6) {
            guard NSApp.isActive else { return false }
            if let anchor = requiredAnchor {
                guard let window = GuideAnchorRegistry.shared.window(for: anchor),
                      window.isVisible, !window.isMiniaturized else {
                    return false
                }
            }
            return true
        }
    }

    /// 设置页底部「操作指引」按钮等入口：手动重播指定 tour（不写完成状态）。
    func replay(_ tour: GuideTour) {
        cancelPendingAutoplay()
        guard !isTourActive else { return }
        start(tour, recordProgress: false)
    }

    /// 「?」操作指引弹窗等入口手动重播（不写完成状态）。
    func replayTour(for tab: MainTab) {
        cancelPendingAutoplay()
        guard !isTourActive else { return }
        guard let tour = GuideTours.tour(for: tab) else { return }
        start(tour, recordProgress: false)
    }

    // MARK: - 自动播放调度与条件检查

    private func scheduleAutoplay(
        _ tour: GuideTour,
        delay: TimeInterval,
        shouldStart: @escaping @MainActor () -> Bool
    ) {
        guard !isTourActive else { return }
        guard progressStore.needsAutoplay(tour) else { return }
        let token = UUID()
        pendingAutoplayToken = token
        pendingAutoplayTourID = tour.id
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard token == self.pendingAutoplayToken else { return }
                self.pendingAutoplayTourID = nil
                guard !self.isTourActive else { return }
                guard self.progressStore.needsAutoplay(tour) else { return }
                guard shouldStart() else { return }
                self.start(tour, recordProgress: true)
            }
        }
    }

    /// 确认 App 在前台、主窗口可见且没有被设置窗/弹窗盖住。
    private func isMainWindowReadyForAutoplay() -> Bool {
        guard NSApp.isActive else { return false }
        guard let main = NSApp.mainWindow, main.isVisible, !main.isMiniaturized else {
            return false
        }
        if let key = NSApp.keyWindow, key !== main, !isOverlayWindow(key) {
            return false
        }
        return true
    }

    // MARK: - 状态机

    private func start(_ tour: GuideTour, recordProgress: Bool) {
        guard !isTourActive else { return }
        // 锚点可能在独立窗口（如设置窗）：取第一个已登记且可见锚点所在的屏。
        let anchorScreen = tour.steps.compactMap(\.anchor).compactMap { anchor -> NSScreen? in
            guard let window = GuideAnchorRegistry.shared.window(for: anchor),
                  window.isVisible else { return nil }
            return window.screen
        }.first
        guard let fallbackWindow = NSApp.mainWindow ?? NSApp.keyWindow,
              let screen = anchorScreen ?? fallbackWindow.screen ?? NSScreen.main else {
            AppLogger.error(.general, "[GuideKit] no host window/screen, tour \(tour.id) aborted")
            return
        }

        // 启动前预检：若导览包含带锚点的步骤，至少要有一个锚点在当前屏可解析；
        // 避免页面已关闭或内容未就绪时，闪黑幕或把居中卡错弹到别的页面上。
        let anchoredSteps = tour.steps.compactMap(\.anchor)
        if !anchoredSteps.isEmpty {
            let hasAnyResolvableAnchor = anchoredSteps.contains {
                resolveHole($0, on: screen) != nil
            }
            guard hasAnyResolvableAnchor else {
                AppLogger.info(.general, "[GuideKit] tour \(tour.id) skipped preflight: no anchor ready")
                return
            }
        }

        activeTour = tour
        stepIndex = 0
        visitedIndices = []
        didDisplayAnyStep = false
        canGoPrevious = false
        isOnLastResolvableStep = false
        recordProgressOnFinish = recordProgress
        hostScreen = screen
        computeUsableRect()
        if let screen = hostScreen, let usable = usableRect {
            AppLogger.info(.general, "[GuideKit] tour \(tour.id) screen=\(screen.frame) usable=\(usable)")
        }

        installOverlay(on: screen)
        installKeyboardMonitor()
        observeWindowGeometry()

        // 等遮罩窗上屏后再解析第一步锚点，避免拿到旧帧。
        DispatchQueue.main.async { [weak self] in
            self?.showStep(at: 0)
        }
    }

    private func showStep(at index: Int) {
        guard let tour = activeTour else { return }
        guard tour.steps.indices.contains(index) else {
            end(markCompleted: didDisplayAnyStep)
            return
        }
        stepIndex = index
        guard let step = currentStep else { return }
        updateOverlayLevel(for: step)

        guard let anchor = step.anchor else {
            // 无锚点：居中文字卡
            didDisplayAnyStep = true
            recordVisited(index)
            currentHole = nil
            return
        }

        if let hole = resolveHole(anchor) {
            didDisplayAnyStep = true
            recordVisited(index)
            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                currentHole = hole
            }
        } else {
            // 锚点缺失（条件控件未显示）：跳过该步，不中断导览
            AppLogger.info(.general, "[GuideKit] anchor \(anchor) missing, skip step \(index) of \(tour.id)")
            showStep(at: index + 1)
        }
    }

    private func recordVisited(_ index: Int) {
        if visitedIndices.last != index {
            visitedIndices.append(index)
        }
        canGoPrevious = visitedIndices.count > 1
        if let tour = activeTour {
            isOnLastResolvableStep = !hasNextResolvableStep(after: index, in: tour)
        } else {
            isOnLastResolvableStep = true
        }
    }

    private func hasNextResolvableStep(after index: Int, in tour: GuideTour) -> Bool {
        guard let screen = hostScreen else { return false }
        let nextStart = index + 1
        guard nextStart < tour.steps.count else { return false }
        for candidate in tour.steps[nextStart...] {
            guard let anchor = candidate.anchor else { return true }
            if resolveHole(anchor, on: screen) != nil { return true }
        }
        return false
    }

    /// 可用区（visibleFrame）换算成遮罩窗本地矩形。
    private func computeUsableRect() {
        guard let screen = hostScreen else {
            usableRect = nil
            return
        }
        let vf = screen.visibleFrame
        usableRect = CGRect(
            x: vf.minX - screen.frame.minX,
            y: screen.frame.maxY - vf.maxY,
            width: vf.width,
            height: vf.height
        )
    }

    /// 遮罩层级自适应：锚点在独立浮层窗口时，把遮罩抬到该层级之上。
    private func updateOverlayLevel(for step: GuideStep) {
        guard let overlay = overlayWindow else { return }
        var target = NSWindow.Level.modalPanel
        if let anchor = step.anchor,
           let anchorLevel = GuideAnchorRegistry.shared.windowLevel(for: anchor) {
            target = max(target, NSWindow.Level(rawValue: anchorLevel.rawValue + 1))
        }
        overlay.level = target
    }

    /// 解析锚点为遮罩窗本地矩形；菜单栏兜底锚点在这里特殊处理。
    private func resolveHole(_ anchor: GuideAnchorID) -> CGRect? {
        guard let screen = hostScreen else { return nil }
        return resolveHole(anchor, on: screen)
    }

    private func resolveHole(_ anchor: GuideAnchorID, on screen: NSScreen) -> CGRect? {
        if anchor == .menubarStatusItem {
            // 兜底区域：主屏菜单栏右侧（状态项+时钟一带）。
            let f = screen.frame
            let global = CGRect(x: f.maxX - 330, y: f.maxY - 26, width: 220, height: 24)
            return CGRect(
                x: global.minX - f.minX,
                y: f.maxY - global.maxY,
                width: global.width,
                height: global.height
            )
        }
        return GuideAnchorRegistry.shared.localFrame(on: screen, for: anchor)
    }

    func next() {
        guard isTourActive else { return }
        showStep(at: stepIndex + 1)
    }

    func previous() {
        guard isTourActive, let tour = activeTour, visitedIndices.count > 1 else { return }
        // 弹出当前步，回退到最近一个仍然可显示的已访问步骤
        visitedIndices.removeLast()
        while let targetIndex = visitedIndices.last {
            guard tour.steps.indices.contains(targetIndex) else {
                visitedIndices.removeLast()
                continue
            }
            let step = tour.steps[targetIndex]
            if let anchor = step.anchor {
                if let hole = resolveHole(anchor) {
                    stepIndex = targetIndex
                    updateOverlayLevel(for: step)
                    canGoPrevious = visitedIndices.count > 1
                    isOnLastResolvableStep = !hasNextResolvableStep(after: targetIndex, in: tour)
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                        currentHole = hole
                    }
                    return
                }
                visitedIndices.removeLast()
            } else {
                stepIndex = targetIndex
                updateOverlayLevel(for: step)
                canGoPrevious = visitedIndices.count > 1
                isOnLastResolvableStep = !hasNextResolvableStep(after: targetIndex, in: tour)
                currentHole = nil
                return
            }
        }
    }

    /// 遮罩点击（洞外）= 下一步；最后一步 = 完成。
    func advanceFromMaskTap() {
        guard isTourActive else { return }
        next()
    }

    /// Esc / 跳过导览：标记完成（不再自动播放）并收尾。
    /// flag 必须在 teardown 之前取出——teardown 会把它复位为 true，
    /// 否则手动重播（recordProgress: false）按 Esc/跳过也会误写完成状态。
    func end(markCompleted: Bool) {
        guard let tour = activeTour else { return }
        let shouldRecord = recordProgressOnFinish
        teardown()
        if markCompleted, shouldRecord {
            progressStore.markCompleted(tour)
        }
    }

    // MARK: - 遮罩窗口

    private func installOverlay(on screen: NSScreen) {
        let window = NSWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = .modalPanel
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let hostingView = NSHostingView(rootView: GuideOverlayView(engine: self))
        // #130/#132：全屏遮罩尺寸由屏幕决定，禁止 SwiftUI 内容反推窗口尺寸。
        hostingView.sizingOptions = []
        hostingView.frame = NSRect(origin: .zero, size: screen.frame.size)
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        overlayWindow = window
    }

    private func teardown() {
        activeTour = nil
        currentHole = nil
        visitedIndices.removeAll()
        didDisplayAnyStep = false
        canGoPrevious = false
        isOnLastResolvableStep = false
        if let monitor = keyboardMonitor {
            NSEvent.removeMonitor(monitor)
            keyboardMonitor = nil
        }
        cancellables.removeAll()
        overlayWindow?.orderOut(nil)
        overlayWindow = nil
        hostScreen = nil
        recordProgressOnFinish = true
    }

    // MARK: - 键盘推进（项目惯例：NSEvent local monitor）

    private func installKeyboardMonitor() {
        keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let handled = MainActor.assumeIsolated {
                self.handleKeyDown(event)
            }
            return handled ? nil : event
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard isTourActive else { return false }
        // 文本编辑中（搜索框等 NSTextField / field editor）：Space/Esc/方向键放行，
        // 否则打字里的空格会被吞成「下一步」，Esc 也关不掉输入焦点。
        if let responder = event.window?.firstResponder,
           responder is NSTextView || responder is NSTextField {
            return false
        }
        switch event.keyCode {
        case 53: // Esc：结束整段导览
            if authorSheetIsOpen { return false }
            end(markCompleted: true)
            return true
        case 124, 49: // → / Space：下一步
            next()
            return true
        case 123: // ←：上一步
            previous()
            return true
        default:
            return false
        }
    }

    /// 作者滑出面板是主窗内 overlay，无法从窗口层级判断；锚点已上报即视为开着。
    private var authorSheetIsOpen: Bool {
        GuideAnchorRegistry.shared.window(for: .authorSheetHeader) != nil
    }

    // MARK: - 窗口几何跟随

    private func observeWindowGeometry() {
        let center = NotificationCenter.default
        cancellables.insert(
            center.publisher(for: NSWindow.didMoveNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshCurrentHole() }
                }
        )
        cancellables.insert(
            center.publisher(for: NSWindow.didEndLiveResizeNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshCurrentHole() }
                }
        )
    }

    /// 窗口移动/缩放后按登记的窗口本地矩形重新换算当前洞。
    private func refreshCurrentHole() {
        guard isTourActive else { return }
        computeUsableRect()
        guard let step = currentStep, let anchor = step.anchor else { return }
        guard let hole = resolveHole(anchor) else { return }
        currentHole = hole
    }
}

// MARK: - 完成状态持久化
// UserDefaults 单 key JSON：{ "<tourID>": "<seenAppVersion>#<contentVersion>" }。
// 自动播放条件：从未看过，或该 tour 的 contentVersion 高于已看版本。
// 不再按 App 小版本号周期性全量重播；需要再次查看时可从顶栏「?」手动重播。
// 注意：只在触发/收尾时惰性读写（GuideEngine 是懒加载单例，不在 init 里碰 UserDefaults）。

struct GuideProgressStore {
    private let defaults: UserDefaults
    private let key = "guide.progress.v2"
    private let legacyKey = "guide.progress.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// 当前 App 版本（CFBundleShortVersionString，如 38.0.153）。
    private static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    private func load() -> [String: String] {
        if let data = defaults.data(forKey: key),
           let map = try? JSONDecoder().decode([String: String].self, from: data) {
            return map
        }
        guard let legacy = defaults.data(forKey: legacyKey),
              let old = try? JSONDecoder().decode([String: Int].self, from: legacy) else { return [:] }
        var migrated: [String: String] = [:]
        for (tourID, version) in old where version >= 0 {
            migrated[tourID] = "\(Self.currentVersion)#\(version)"
        }
        save(migrated)
        return migrated
    }

    private func save(_ map: [String: String]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: key)
    }

    /// 存储值 = "<seenAppVersion>#<contentVersion>"；旧值无 "#" 时 contentVersion 记 0，
    /// 因此把某 tour 的 contentVersion bump 到更高值就能让存量用户定向重播一次。
    private static func splitRecord(_ raw: String) -> (version: String, content: Int) {
        guard let hash = raw.lastIndex(of: "#") else { return (raw, 0) }
        let version = String(raw[..<hash])
        let content = Int(raw[raw.index(after: hash)...]) ?? 0
        return (version, content)
    }

    func needsAutoplay(_ tour: GuideTour) -> Bool {
        guard let seen = load()[tour.id] else { return true }
        let record = Self.splitRecord(seen)
        return tour.contentVersion > record.content
    }

    func markCompleted(_ tour: GuideTour) {
        var map = load()
        map[tour.id] = "\(Self.currentVersion)#\(tour.contentVersion)"
        save(map)
    }

    /// 设置页「全部重置」预留入口。
    func resetAll() {
        defaults.removeObject(forKey: key)
    }
}
