import Foundation
import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers

// MARK: - 桌搭工坊 ViewModel

@MainActor
final class DeskStudioViewModel: ObservableObject {
    nonisolated static let sampleArtworkName = "coast_letter"

    @Published var selectedProduct: DeskStudioProduct = .mat
    @Published var matSpec: DeskStudioMatSpec = .defaultMM
    @Published var keycapStyle: DeskStudioKeycapStyle = .fullSet
    @Published var ambient: DeskStudioAmbient = .evening
    @Published var roomTheme: DeskStudioRoomTheme = .walnutDusk
    @Published var composition: DeskStudioComposition = .defaultValue
    @Published var monitorComposition: DeskStudioComposition = .defaultValue
    @Published var keycapComposition: DeskStudioComposition = .defaultValue
    @Published var sourceMode: DeskStudioSourceMode = .followWallpaper
    @Published var paused: Bool = false
    @Published var viewingMode: DeskStudioViewingMode = .panorama
    @Published var hideMat: Bool = false
    @Published var hideKeyboard: Bool = false
    @Published var hideMouse: Bool = false
    @Published var hideFigurine: Bool = false
    /// 用户是否手动拖拽/缩放偏离了当前预设机位（用于显示轻量「复位视角」按钮）。
    @Published private(set) var isCameraOrbited: Bool = false
    /// 用户是否已经操作过 2.5D 视差视口（操作后淡出首次引导提示胶囊）。
    @Published private(set) var hasInteractedWith3D: Bool = false
    /// 实拍桌面 AI 深度平面与逐物体 Vision 精抠分析中状态。
    @Published private(set) var isAnalyzingRealPhoto: Bool = false
    /// 实拍桌面当前自动检出并精抠的前景物体数量（真键盘/真鼠标/水杯等）。
    @Published private(set) var realPhotoDetectedObjectCount: Int = 0

    /// 照片级 2.5D 深度视差舞台控制器（SceneKit Metal 驱动；内置实拍与路线 1 实拍共用）。
    let parallaxController = DeskStudioParallaxSceneController()

    @Published private(set) var sceneImage: NSImage?
    @Published private(set) var artworkTitle: String = t("desk.capsule.titleFallback")
    @Published private(set) var artworkIsSample: Bool = true
    @Published private(set) var artworkThumbnail: NSImage?
    @Published private(set) var flatPreview: NSImage?
    /// 显示器自适应平面预览（构图面板切到显示器时展示）。
    @Published private(set) var monitorFlatPreview: NSImage?
    /// 键帽实时预览（构图面板切到键帽时展示印图后的键盘）。
    @Published private(set) var keycapFlatPreview: NSImage?
    /// 键帽缩略图（全键帽或空格键已印上当前画作）；坞内键帽标签使用。
    @Published private(set) var keycapThumbnail: NSImage?
    /// 桌垫缩略图（平铺当前画作 + 当前构图的缩略预览）；坞内桌垫标签使用。
    @Published private(set) var matThumbnail: NSImage?
    /// 实拍桌面照片的显示器四角（归一化 0…1，TL/TR/BR/BL）；nil = 使用内置默认位置。
    @Published private(set) var customMonitorQuad: [CGPoint]?
    /// 实拍桌面照片的桌垫四角（归一化 0…1，TL/TR/BR/BL）；nil = 使用内置默认位置。
    @Published private(set) var customMatQuad: [CGPoint]?
    /// 是否正在校准实拍桌面（显示四角手柄，隐藏常规控件交互层）。
    @Published var isCalibratingScene: Bool = false
    @Published private(set) var isRendering: Bool = false
    @Published private(set) var isExporting: Bool = false
    @Published private(set) var customScenePath: String?
    @Published private(set) var customPrintPath: String?
    @Published private(set) var detailArtworkPath: String?
    @Published private(set) var detailArtworkTitle: String?
    @Published var toast: DeskStudioToast?

    /// 实时预览合成结果，同时是场景导出的数据源。
    private(set) var sceneCGImage: CGImage?

    private let store: DeskStudioStore
    private let wallpaperService: CurrentWallpaperService
    private var cancellables = Set<AnyCancellable>()
    private var started = false
    private var renderTask: Task<Void, Never>?
    private var artworkLoadGeneration = 0
    private var toastDismissTask: Task<Void, Never>?

    // 缓存解码后的 CGImage，避免每次交互重新读盘。
    private var cachedSceneCG: CGImage?
    private var cachedScenePath: String?
    private var cachedArtworkCG: CGImage?
    private var cachedArtworkKey: String?
    private var cachedFigurine: CGImage?
    private var cachedKeyboard: CGImage?
    private var cachedMouse: CGImage?
    private var cachedKeyboardShadow: CGImage?
    private var cachedMouseShadow: CGImage?
    private var cachedKeycapsMask: CGImage?
    private var cachedKeycapsShading: CGImage?
    /// 已印上当前画作的键盘图层（按画作 + 键帽规格 + 键帽构图缓存，避免每次合成重复着色）。
    private var cachedPrintedKeyboard: CGImage?
    private var cachedPrintedKeyboardKey: String?
    /// 内置写真场景平滑 2.5D 深度场缓存。
    private lazy var builtinDepthGrid: DeskStudioDepthGrid = DeskStudioPhotoTryOnEngine.makeBuiltinDepthGrid()
    /// 实拍桌面照片的一次性 AI 分析缓存（分析一次，后续换画/调构图/切规格毫秒级重绘）。
    private var analyzedRealPhoto: DeskStudioAnalyzedPhoto?
    private var analyzedRealPhotoPath: String?
    private var lastToastAnalyzedPath: String?

    init(store: DeskStudioStore = .shared, wallpaperService: CurrentWallpaperService = .shared) {
        self.store = store
        self.wallpaperService = wallpaperService
        let state = store.loadState()
        self.selectedProduct = state.selectedProduct == .monitor ? .mat : state.selectedProduct
        self.matSpec = state.matSpec
        self.keycapStyle = state.keycapStyle
        self.ambient = state.ambient
        self.roomTheme = state.roomTheme
        self.composition = state.composition
        self.monitorComposition = state.monitorComposition
        self.keycapComposition = state.keycapComposition
        self.sourceMode = state.sourceMode
        self.paused = state.paused
        self.customScenePath = state.customScenePath
        self.customPrintPath = state.customPrintPath
        self.viewingMode = state.viewingMode
        self.hideMat = state.hideMat
        self.hideKeyboard = state.hideKeyboard
        self.hideMouse = state.hideMouse
        self.hideFigurine = state.hideFigurine
        self.detailArtworkPath = state.detailArtworkPath
        self.detailArtworkTitle = state.detailArtworkTitle
        self.customMonitorQuad = state.customMonitorQuad
        self.customMatQuad = state.customMatQuad
        self.parallaxController.onUserInteracted = { [weak self] isUser in
            guard let self else { return }
            self.isCameraOrbited = isUser
            if isUser && !self.hasInteractedWith3D {
                self.hasInteractedWith3D = true
            }
        }
        parallaxController.setPreset(mode: viewingMode, product: selectedProduct, matSpec: matSpec, animated: false)
    }

    // MARK: 生命周期

    func start() {
        guard !started else { return }
        started = true
        wallpaperService.$activeURLByScreenID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] map in
                self?.handleActiveWallpaperChange(map)
            }
            .store(in: &cancellables)
        Task { await reloadArtworkForCurrentSource() }
    }

    func stop() {
        renderTask?.cancel()
        toastDismissTask?.cancel()
    }

    private func persistState() {
        let state = DeskStudioState(
            selectedProduct: selectedProduct,
            matSpec: matSpec,
            keycapStyle: keycapStyle,
            ambient: ambient,
            roomTheme: roomTheme,
            composition: composition,
            monitorComposition: monitorComposition,
            keycapComposition: keycapComposition,
            sourceMode: sourceMode,
            paused: paused,
            customScenePath: customScenePath,
            customPrintPath: customPrintPath,
            viewingMode: viewingMode,
            hideMat: hideMat,
            hideKeyboard: hideKeyboard,
            hideMouse: hideMouse,
            hideFigurine: hideFigurine,
            detailArtworkPath: detailArtworkPath,
            detailArtworkTitle: detailArtworkTitle,
            customMonitorQuad: customMonitorQuad,
            customMatQuad: customMatQuad
        )
        do {
            try store.saveState(state)
        } catch {
            AppLogger.error(.general, "DeskStudio state save failed: \(error.localizedDescription)")
        }
    }

    // MARK: 用户操作

    func selectProduct(_ product: DeskStudioProduct) {
        guard selectedProduct != product else { return }
        selectedProduct = product
        if viewingMode == .closeup {
            parallaxController.setPreset(mode: viewingMode, product: selectedProduct, matSpec: matSpec, animated: true)
        }
        persistState()
    }

    func selectMatSpec(_ spec: DeskStudioMatSpec) {
        guard matSpec != spec else { return }
        matSpec = spec
        if viewingMode == .overhead || (viewingMode == .closeup && selectedProduct == .mat) {
            parallaxController.setPreset(mode: viewingMode, product: selectedProduct, matSpec: matSpec, animated: true)
        }
        scheduleRender(immediate: true)
        persistState()
    }

    func selectKeycapStyle(_ style: DeskStudioKeycapStyle) {
        guard keycapStyle != style else { return }
        keycapStyle = style
        cachedPrintedKeyboard = nil
        cachedPrintedKeyboardKey = nil
        scheduleRender(immediate: true)
        persistState()
    }

    func selectRoomTheme(_ theme: DeskStudioRoomTheme) {
        guard roomTheme != theme else { return }
        roomTheme = theme
        persistState()
    }

    func toggleAmbient() {
        ambient.toggle()
        scheduleRender(immediate: true)
        persistState()
    }

    var hasHiddenDeskItems: Bool {
        if hasCustomScene { return hideMat }
        return hideMat || hideKeyboard || hideMouse || hideFigurine
    }

    func toggleHideMat() {
        hideMat.toggle()
        scheduleRender(immediate: true)
        persistState()
    }

    func toggleHideKeyboard() {
        hideKeyboard.toggle()
        scheduleRender(immediate: true)
        persistState()
    }

    func toggleHideMouse() {
        hideMouse.toggle()
        scheduleRender(immediate: true)
        persistState()
    }

    func toggleHideFigurine() {
        hideFigurine.toggle()
        scheduleRender(immediate: true)
        persistState()
    }

    func showAllDeskItems() {
        hideMat = false
        hideKeyboard = false
        hideMouse = false
        hideFigurine = false
        scheduleRender(immediate: true)
        persistState()
    }

    /// 隐藏键盘与鼠标并显示桌垫，完整查看桌布/桌垫图案。
    func clearDeskItemsForMat() {
        hideMat = false
        hideKeyboard = true
        hideMouse = true
        scheduleRender(immediate: true)
        persistState()
    }

    func setViewingMode(_ mode: DeskStudioViewingMode) {
        if isCalibratingScene {
            isCalibratingScene = false
        }
        viewingMode = mode
        parallaxController.setPreset(mode: mode, product: selectedProduct, matSpec: matSpec, animated: true)
        persistState()
    }

    func resetCameraToPreset() {
        parallaxController.setPreset(mode: viewingMode, product: selectedProduct, matSpec: matSpec, animated: true)
    }

    func composition(for target: DeskStudioCompositionTarget) -> DeskStudioComposition {
        switch target {
        case .mat: return composition
        case .monitor: return monitorComposition
        case .keycap: return keycapComposition
        }
    }

    func updateComposition(for target: DeskStudioCompositionTarget, _ transform: (inout DeskStudioComposition) -> Void) {
        var next = composition(for: target)
        transform(&next)
        let clamped = next.clamped()
        switch target {
        case .mat: composition = clamped
        case .monitor: monitorComposition = clamped
        case .keycap: keycapComposition = clamped
        }
        scheduleRender(immediate: false)
        persistState()
    }

    func setFitMode(_ mode: DeskStudioFitMode, for target: DeskStudioCompositionTarget) {
        var next = composition(for: target)
        guard next.fitMode != mode else { return }
        next.fitMode = mode
        switch target {
        case .mat: composition = next
        case .monitor: monitorComposition = next
        case .keycap: keycapComposition = next
        }
        scheduleRender(immediate: true)
        persistState()
    }

    func resetComposition(for target: DeskStudioCompositionTarget) {
        switch target {
        case .mat: composition = .defaultValue
        case .monitor: monitorComposition = .defaultValue
        case .keycap: keycapComposition = .defaultValue
        }
        scheduleRender(immediate: true)
        persistState()
    }

    func fitCompositionToCanvas(for target: DeskStudioCompositionTarget) {
        var next = composition(for: target)
        next.zoom = 1.0
        next.offsetX = 0
        next.offsetY = 0
        next.rotationDegrees = 0
        switch target {
        case .mat: composition = next
        case .monitor: monitorComposition = next
        case .keycap: keycapComposition = next
        }
        scheduleRender(immediate: true)
        persistState()
    }

    func updateComposition(_ transform: (inout DeskStudioComposition) -> Void) {
        updateComposition(for: .mat, transform)
    }

    func resetComposition() {
        resetComposition(for: .mat)
    }

    func fitCompositionToCanvas() {
        fitCompositionToCanvas(for: .mat)
    }

    func togglePaused() {
        paused.toggle()
        persistState()
        if !paused {
            Task { await reloadArtworkForCurrentSource() }
        }
    }

    func selectFollowWallpaper() {
        sourceMode = .followWallpaper
        paused = false
        persistState()
        Task { await reloadArtworkForCurrentSource() }
    }

    func selectSampleArtwork() {
        sourceMode = .sample
        paused = false
        persistState()
        Task { await reloadArtworkForCurrentSource() }
    }

    // MARK: 详情页带入的单张画作

    /// 把用户文件 URL 读入工坊并作为当前画作（显示器 + 桌垫同画）。
    /// 已是本地可读文件时直接引用原路径；远程/临时数据由调用方先落盘再传入。
    func adoptDetailArtwork(localFileURL: URL, title: String) {
        guard FileManager.default.fileExists(atPath: localFileURL.path),
              DeskStudioAssets.isDecodableImage(at: localFileURL) else {
            showToast(symbol: "exclamationmark.triangle", title: t("desk.detail.artworkFailed"))
            return
        }
        // 新图是工坊缓存时，清理 artworks 目录中除新图外的旧缓存；直接引用用户原文件则不触碰。
        let newPath = localFileURL.path
        if newPath.contains("/artworks/") {
            store.pruneDetailArtworks(keeping: newPath)
        }
        detailArtworkPath = newPath
        detailArtworkTitle = title
        sourceMode = .detailArtwork
        paused = false
        persistState()
        Task { await loadDetailArtwork() }
        showToast(symbol: "lamp.desk", title: t("desk.capsule.detail"), detail: title)
    }

    private func loadDetailArtwork() async {
        let generation = nextArtworkGeneration()
        guard let path = detailArtworkPath, FileManager.default.fileExists(atPath: path) else {
            await recoverFromMissingDetailArtwork()
            return
        }
        let url = URL(fileURLWithPath: path)
        let loaded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard DeskStudioAssets.isDecodableImage(at: url) else { return nil }
            return DeskStudioAssets.loadCGImage(at: url, maxPixelSize: 2400)
        }.value
        guard generation == artworkLoadGeneration else { return }
        if let loaded {
            let title = (detailArtworkTitle?.isEmpty == false) ? detailArtworkTitle! : t("desk.capsule.titleFallback")
            installedArtwork(cg: loaded, title: title, isSample: false, key: "detail:" + path)
        } else {
            await recoverFromMissingDetailArtwork()
        }
    }

    private func recoverFromMissingDetailArtwork() async {
        detailArtworkPath = nil
        detailArtworkTitle = nil
        if sourceMode == .detailArtwork {
            sourceMode = .followWallpaper
            persistState()
        }
        await reloadArtworkForCurrentSource()
    }

    // MARK: 壁纸同步

    private func handleActiveWallpaperChange(_ map: [String: URL]) {
        guard !paused, sourceMode == .followWallpaper else { return }
        if let url = preferredActiveWallpaperURL(from: map) {
            Task { await applyFollowedWallpaper(url) }
        } else {
            Task { await applySampleArtwork(reason: nil) }
        }
    }

    private func preferredActiveWallpaperURL(from map: [String: URL]) -> URL? {
        if let main = NSScreen.main {
            let id = main.wallpaperScreenIdentifier
            if let url = map[id], Self.isSupportedStillImageExtension(url) { return url }
        }
        for id in map.keys.sorted() {
            if let url = map[id], Self.isSupportedStillImageExtension(url) { return url }
        }
        return nil
    }

    static func isSupportedStillImageExtension(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "heic", "heif", "webp", "tif", "tiff", "bmp"].contains(ext)
    }

    @MainActor
    private func reloadArtworkForCurrentSource() async {
        switch sourceMode {
        case .followWallpaper:
            guard !paused else { return }
            if let url = preferredActiveWallpaperURL(from: wallpaperService.activeURLByScreenID) {
                await applyFollowedWallpaper(url)
            } else {
                await applySampleArtwork(reason: nil)
            }
        case .sample:
            await applySampleArtwork(reason: nil)
        case .customPrint:
            await applyCustomPrintArtwork()
        case .detailArtwork:
            await loadDetailArtwork()
        }
    }

    private func applyFollowedWallpaper(_ url: URL) async {
        let generation = nextArtworkGeneration()
        guard let url = preferredActiveWallpaperURL(from: wallpaperService.activeURLByScreenID) ?? Optional(url),
              Self.isSupportedStillImageExtension(url) else {
            await applySampleArtwork(reason: nil)
            return
        }
        let loaded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard DeskStudioAssets.isDecodableImage(at: url) else { return nil }
            return DeskStudioAssets.loadCGImage(at: url, maxPixelSize: 2400)
        }.value
        guard generation == artworkLoadGeneration else { return }
        if let loaded {
            installedArtwork(cg: loaded, title: url.deletingPathExtension().lastPathComponent, isSample: false, key: url.path)
        } else {
            // 活跃壁纸不是可解码静图（视频/Scene/Web 目录/损坏）：回退内置示例，不崩溃。
            await applySampleArtwork(reason: nil)
        }
    }

    private func applySampleArtwork(reason: String?) async {
        let generation = nextArtworkGeneration()
        let loaded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let url = DeskStudioAssets.url(forResource: Self.sampleArtworkName) else { return nil }
            return DeskStudioAssets.loadCGImage(at: url, maxPixelSize: 2400)
        }.value
        guard generation == artworkLoadGeneration else { return }
        if let loaded {
            installedArtwork(cg: loaded, title: t("desk.capsule.titleFallback"), isSample: true, key: "sample")
        }
    }

    private func applyCustomPrintArtwork() async {
        let generation = nextArtworkGeneration()
        guard let path = customPrintPath, FileManager.default.fileExists(atPath: path) else {
            sourceMode = .followWallpaper
            await applySampleArtwork(reason: nil)
            return
        }
        let url = URL(fileURLWithPath: path)
        let loaded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            DeskStudioAssets.loadCGImage(at: url, maxPixelSize: 2400)
        }.value
        guard generation == artworkLoadGeneration else { return }
        if let loaded {
            installedArtwork(cg: loaded, title: url.deletingPathExtension().lastPathComponent, isSample: false, key: path)
        } else {
            sourceMode = .followWallpaper
            await applySampleArtwork(reason: nil)
        }
    }

    private func nextArtworkGeneration() -> Int {
        artworkLoadGeneration += 1
        return artworkLoadGeneration
    }

    private func installedArtwork(cg: CGImage, title: String, isSample: Bool, key: String) {
        cachedArtworkCG = cg
        cachedArtworkKey = key
        artworkTitle = title
        artworkIsSample = isSample
        artworkThumbnail = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        scheduleRender(immediate: true)
    }

    // MARK: 场景照片导入与恢复

    func presentScenePhotoImporter() {
        let panel = NSOpenPanel()
        panel.title = t("desk.action.importPhoto")
        panel.message = t("desk.import.panelMessage")
        panel.prompt = t("desk.action.importPhoto")
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            importScenePhoto(from: url)
        }
    }

    @discardableResult
    func importScenePhoto(from url: URL) -> Bool {
        do {
            let dest = try store.importScenePhoto(from: url)
            customScenePath = dest.path
            // 路线 1：自动用 CoreML Depth + RANSAC + 逐物体 Vision 精抠完成铺垫，无需强制弹出手工拖四角；
            // 如用户想微调位置，可随时点顶部「校准」按钮。
            customMonitorQuad = nil
            customMatQuad = nil
            cachedSceneCG = nil
            cachedScenePath = nil
            analyzedRealPhoto = nil
            analyzedRealPhotoPath = nil
            lastToastAnalyzedPath = nil
            realPhotoDetectedObjectCount = 0
            isCalibratingScene = false
            viewingMode = .panorama
            parallaxController.setPreset(mode: .panorama, product: selectedProduct, matSpec: matSpec, animated: false)
            persistState()
            scheduleRender(immediate: true)
            return true
        } catch {
            showToast(symbol: "exclamationmark.triangle", title: String(format: t("desk.import.failed"), error.localizedDescription))
            return false
        }
    }

    func restoreBuiltinScene() {
        customScenePath = nil
        customMonitorQuad = nil
        customMatQuad = nil
        isCalibratingScene = false
        cachedSceneCG = nil
        cachedScenePath = nil
        analyzedRealPhoto = nil
        analyzedRealPhotoPath = nil
        lastToastAnalyzedPath = nil
        realPhotoDetectedObjectCount = 0
        isAnalyzingRealPhoto = false
        viewingMode = .panorama
        parallaxController.setPreset(mode: .panorama, product: selectedProduct, matSpec: matSpec, animated: true)
        scheduleRender(immediate: true)
        persistState()
        showToast(symbol: "arrow.counterclockwise", title: t("desk.import.restored"))
    }

    // MARK: 实拍桌面校准

    /// 是否正在使用用户导入的实拍桌面照片。
    var hasCustomScene: Bool { customScenePath != nil }

    /// 实拍照片上套用内置键鼠抠图会与照片里的真实键鼠重影，因此自定义场景不叠键盘/鼠标/摆件抠图。
    private var shouldOverlayDeskProps: Bool { customScenePath == nil }

    /// 进入实拍校准：优先沿用 AI 自动拟合出的桌垫/显示器四角作为起点，供用户微调。
    func beginSceneCalibration() {
        guard customScenePath != nil else { return }
        if customMonitorQuad == nil {
            customMonitorQuad = analyzedRealPhoto?.autoMonitorQuadNormalized ?? DeskStudioGeometry.defaultMonitorQuadNormalized
        }
        if customMatQuad == nil {
            customMatQuad = analyzedRealPhoto?.autoMatBaseQuadNormalized ?? DeskStudioGeometry.defaultMatQuadNormalized
        }
        // 校准只支持全景：相机在俯视/特写会缩放偏移画面，手柄坐标就对不上了。
        viewingMode = .panorama
        parallaxController.setPreset(mode: .panorama, product: selectedProduct, matSpec: matSpec, animated: false)
        isCalibratingScene = true
        scheduleRender(immediate: true)
        persistState()
    }

    func endSceneCalibration() {
        guard isCalibratingScene else { return }
        isCalibratingScene = false
        persistState()
    }

    /// 更新实拍照片上的显示器四角（归一化坐标，TL/TR/BR/BL）。
    func updateCustomMonitorQuad(_ quad: [CGPoint]) {
        guard customScenePath != nil, let sanitized = DeskStudioGeometry.sanitizedNormalizedQuad(quad) else { return }
        customMonitorQuad = sanitized
        scheduleRender(immediate: false)
        persistState()
    }

    /// 更新实拍照片上的桌垫四角（归一化坐标，TL/TR/BR/BL）。
    func updateCustomMatQuad(_ quad: [CGPoint]) {
        guard customScenePath != nil, let sanitized = DeskStudioGeometry.sanitizedNormalizedQuad(quad) else { return }
        customMatQuad = sanitized
        scheduleRender(immediate: false)
        persistState()
    }

    /// 把校准四角恢复成内置默认位置（保留实拍照片）。
    func resetSceneCalibration() {
        guard customScenePath != nil else { return }
        customMonitorQuad = nil
        customMatQuad = nil
        scheduleRender(immediate: true)
        persistState()
        showToast(symbol: "arrow.counterclockwise", title: t("desk.calibrate.resetDone"))
    }

    /// 移除实拍照片上的校准（回到未校准状态，继续显示默认四角）。
    func clearCustomQuadOverrides() {
        guard customScenePath != nil else { return }
        customMonitorQuad = nil
        customMatQuad = nil
        scheduleRender(immediate: true)
        persistState()
    }

    func presentPrintArtworkImporter() {
        let panel = NSOpenPanel()
        panel.title = t("desk.compose.useLocal")
        panel.message = t("desk.compose.chooseImageMessage")
        panel.prompt = t("desk.compose.useLocal")
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            importPrintArtwork(from: url)
        }
    }

    @discardableResult
    func importPrintArtwork(from url: URL) -> Bool {
        do {
            let dest = try store.importPrintArtwork(from: url)
            customPrintPath = dest.path
            sourceMode = .customPrint
            paused = false
            persistState()
            Task { await applyCustomPrintArtwork() }
            return true
        } catch {
            showToast(symbol: "exclamationmark.triangle", title: String(format: t("desk.import.failed"), error.localizedDescription))
            return false
        }
    }

    func clearCustomPrint() {
        if sourceMode == .customPrint {
            sourceMode = .followWallpaper
            persistState()
            Task { await reloadArtworkForCurrentSource() }
        }
    }

    // MARK: 合成调度

    private func scheduleRender(immediate: Bool) {
        renderTask?.cancel()
        renderTask = Task { [weak self] in
            if !immediate {
                // 拖拽滑杆期间做 ~33ms 去抖，保证最后一次值一定渲染。
                try? await Task.sleep(nanoseconds: 33_000_000)
            }
            guard !Task.isCancelled else { return }
            await self?.performRender()
        }
    }

    private struct LoadedDeskResources: Sendable {
        var scene: CGImage?
        var artwork: CGImage?
        var figurine: CGImage?
        var keyboard: CGImage?
        var mouse: CGImage?
        var keyboardShadow: CGImage?
        var mouseShadow: CGImage?
        var keycapsMask: CGImage?
        var keycapsShading: CGImage?
    }

    private func loadResourcesIfNeeded() async -> LoadedDeskResources {
        let scenePath = customScenePath
        // 内置场景统一使用干净无桌垫、无摆件、无键鼠的胡桃木桌底图，所有桌面物件均由合成器独立分层叠加。
        let sceneKey = scenePath ?? "builtin|clean"
        let needSceneReload = cachedSceneCG == nil || cachedScenePath != sceneKey
        let haveArtwork = cachedArtworkCG != nil

        return await Task.detached(priority: .userInitiated) { [cachedSceneCG, cachedScenePath, cachedArtworkCG, cachedFigurine, cachedKeyboard, cachedMouse, cachedKeyboardShadow, cachedMouseShadow, cachedKeycapsMask, cachedKeycapsShading] in
            var scene = (cachedScenePath == sceneKey) ? cachedSceneCG : nil
            if needSceneReload || scene == nil {
                if let path = scenePath, FileManager.default.fileExists(atPath: path),
                   let img = DeskStudioAssets.loadCGImage(at: URL(fileURLWithPath: path), maxPixelSize: 3200) {
                    scene = img
                } else if let url = DeskStudioAssets.url(forResource: "desk_scene_nomat.jpg")
                    ?? DeskStudioAssets.url(forResource: "desk_scene.jpg") {
                    scene = DeskStudioAssets.loadCGImage(at: url)
                }
            }
            var artwork = haveArtwork ? cachedArtworkCG : nil
            if artwork == nil {
                if let url = DeskStudioAssets.url(forResource: "coast_letter.jpg") {
                    artwork = DeskStudioAssets.loadCGImage(at: url, maxPixelSize: 2400)
                }
            }
            var fig = cachedFigurine
            var kb = cachedKeyboard, ms = cachedMouse, kbs = cachedKeyboardShadow, mss = cachedMouseShadow
            var kmask = cachedKeycapsMask, kshade = cachedKeycapsShading
            if fig == nil, let u = DeskStudioAssets.url(forResource: "figurine_cutout.png") { fig = DeskStudioAssets.loadCGImage(at: u) }
            if kb == nil, let u = DeskStudioAssets.url(forResource: "keyboard_cutout.png") { kb = DeskStudioAssets.loadCGImage(at: u) }
            if ms == nil, let u = DeskStudioAssets.url(forResource: "mouse_cutout.png") { ms = DeskStudioAssets.loadCGImage(at: u) }
            if kbs == nil, let u = DeskStudioAssets.url(forResource: "keyboard_shadow.png") { kbs = DeskStudioAssets.loadCGImage(at: u) }
            if mss == nil, let u = DeskStudioAssets.url(forResource: "mouse_shadow.png") { mss = DeskStudioAssets.loadCGImage(at: u) }
            if kmask == nil, let u = DeskStudioAssets.url(forResource: "keyboard_keycaps_mask.png") { kmask = DeskStudioAssets.loadCGImage(at: u) }
            if kshade == nil, let u = DeskStudioAssets.url(forResource: "keyboard_keycaps_shading.png") { kshade = DeskStudioAssets.loadCGImage(at: u) }
            return LoadedDeskResources(
                scene: scene, artwork: artwork, figurine: fig,
                keyboard: kb, mouse: ms, keyboardShadow: kbs, mouseShadow: mss,
                keycapsMask: kmask, keycapsShading: kshade
            )
        }.value
    }

    private func performRender() async {
        if sceneCGImage == nil { isRendering = true }
        let loaded = await loadResourcesIfNeeded()
        guard !Task.isCancelled else { return }
        // 回写缓存（主线程安全）
        let currentSceneKey = customScenePath ?? "builtin|clean"
        if cachedSceneCG == nil || cachedScenePath != currentSceneKey { cachedSceneCG = loaded.scene; cachedScenePath = currentSceneKey }
        if let a = loaded.artwork, cachedArtworkCG == nil { cachedArtworkCG = a }
        if let f = loaded.figurine { cachedFigurine = f }
        if let k = loaded.keyboard { cachedKeyboard = k }
        if let m = loaded.mouse { cachedMouse = m }
        if let ks = loaded.keyboardShadow { cachedKeyboardShadow = ks }
        if let ms = loaded.mouseShadow { cachedMouseShadow = ms }
        if let km = loaded.keycapsMask { cachedKeycapsMask = km }
        if let ks = loaded.keycapsShading { cachedKeycapsShading = ks }

        guard let scene = loaded.scene, let artwork = loaded.artwork else {
            isRendering = false
            return
        }
        let spec = matSpec
        let comp = composition
        let monComp = monitorComposition
        let kcComp = keycapComposition
        let kcStyle = keycapStyle
        // 1) 生成键帽预览与缩略图（内置场景中也会直接叠在桌面上）
        let artworkIdentity = cachedArtworkKey ?? "artwork-\(artwork.width)x\(artwork.height)"
        let printCacheKey = "\(artworkIdentity)|\(kcStyle.rawValue)|\(kcComp.fitMode.rawValue)|\(Int((kcComp.zoom * 100).rounded()))|\(Int((kcComp.offsetX * 100).rounded()))|\(Int((kcComp.offsetY * 100).rounded()))|\(Int(kcComp.rotationDegrees.rounded()))"
        var printedKeyboard = cachedPrintedKeyboard
        if printedKeyboard == nil || cachedPrintedKeyboardKey != printCacheKey, let baseKeyboard = loaded.keyboard {
            let kmask = loaded.keycapsMask
            let kshade = loaded.keycapsShading
            let printed = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                DeskStudioPrintComposer.applyKeycapPrint(
                    keyboard: baseKeyboard,
                    artwork: artwork,
                    style: kcStyle,
                    composition: kcComp,
                    keycapsMask: kmask,
                    keycapsShading: kshade
                )
            }.value
            guard !Task.isCancelled else { return }
            printedKeyboard = printed ?? baseKeyboard
            cachedPrintedKeyboard = printedKeyboard
            cachedPrintedKeyboardKey = printCacheKey
        }
        if let printedKeyboard {
            keycapThumbnail = makeKeycapThumbnail(from: printedKeyboard)
            keycapFlatPreview = NSImage(cgImage: printedKeyboard, size: NSSize(width: printedKeyboard.width, height: printedKeyboard.height))
        }

        // 2) 判断走「路线 1 实拍照片 AI 自动铺垫」还是「内置胡桃木写真实景合成」
        let activeCustomPath = customScenePath
        let isRealPhoto = activeCustomPath != nil && FileManager.default.fileExists(atPath: activeCustomPath!)
        let hideMatFlag = hideMat
        let hideKBFlag = hideKeyboard
        let hideMouseFlag = hideMouse
        let hideFigFlag = hideFigurine
        let activeAmbient = ambient
        let activeCustomMatQuad = customMatQuad
        let activeCustomMonQuad = customMonitorQuad

        var composedScene: CGImage?
        var activeDepthGrid: DeskStudioDepthGrid = builtinDepthGrid
        var activeDepthKey: String = "builtin"

        if isRealPhoto, let photoPath = activeCustomPath {
            var analyzed = (analyzedRealPhotoPath == photoPath) ? analyzedRealPhoto : nil
            if analyzed == nil {
                isAnalyzingRealPhoto = true
                // 先在分析期间展示原始照片，避免黑屏
                if sceneCGImage == nil || cachedScenePath != photoPath {
                    sceneCGImage = scene
                    sceneImage = NSImage(cgImage: scene, size: NSSize(width: scene.width, height: scene.height))
                    parallaxController.updateContent(image: scene, depthGrid: builtinDepthGrid, depthKey: "raw:\(photoPath)")
                }
                let result = await Task.detached(priority: .userInitiated) {
                    DeskStudioPhotoTryOnEngine.analyzeRealPhoto(scene)
                }.value
                guard !Task.isCancelled else {
                    isAnalyzingRealPhoto = false
                    return
                }
                isAnalyzingRealPhoto = false
                analyzed = result
                analyzedRealPhoto = result
                analyzedRealPhotoPath = photoPath
                realPhotoDetectedObjectCount = result?.detectedForegroundCount ?? 0

                if lastToastAnalyzedPath != photoPath {
                    lastToastAnalyzedPath = photoPath
                    if let res = result, res.detectedForegroundCount > 0 {
                        showToast(
                            symbol: "sparkles",
                            title: t("desk.import.success"),
                            detail: String(format: t("desk.tryon.autoAligned"), res.detectedForegroundCount)
                        )
                    } else {
                        showToast(
                            symbol: "photo.on.rectangle",
                            title: t("desk.import.success"),
                            detail: t("desk.tryon.fallbackAligned")
                        )
                    }
                }
            }

            if let analyzed {
                let tryOnCG = await Task.detached(priority: .userInitiated) {
                    DeskStudioPhotoTryOnEngine.renderTryOn(
                        analyzed: analyzed,
                        artwork: artwork,
                        matSpec: spec,
                        matComposition: comp,
                        monitorComposition: monComp,
                        hideMat: hideMatFlag,
                        ambient: activeAmbient,
                        customMatBaseQuadNormalized: activeCustomMatQuad,
                        customMonitorQuadNormalized: activeCustomMonQuad
                    )
                }.value
                guard !Task.isCancelled else { return }
                composedScene = tryOnCG ?? scene
                activeDepthGrid = analyzed.parallaxDepthGrid
                activeDepthKey = "real:\(photoPath)"
            }
        } else {
            isAnalyzingRealPhoto = false
            let kbForRender = hideKBFlag ? nil : printedKeyboard
            let msForRender = hideMouseFlag ? nil : loaded.mouse
            let kbShadowForRender = hideKBFlag ? nil : loaded.keyboardShadow
            let msShadowForRender = hideMouseFlag ? nil : loaded.mouseShadow
            let figForRender = hideFigFlag ? nil : loaded.figurine
            let matQuad = hideMatFlag ? [] : DeskStudioGeometry.matQuad(for: spec)

            let builtinCG = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                let texW = 1400
                let texH = max(256, Int((CGFloat(texW) / spec.aspect).rounded()))
                guard let matTex = DeskStudioPrintComposer.flatMatForScene(
                    artwork: artwork,
                    composition: comp,
                    width: texW,
                    height: min(texH, 1600)
                ) else { return nil }
                let req = DeskStudioRenderRequest(
                    scene: scene,
                    artwork: artwork,
                    matTexture: matTex,
                    matQuad: matQuad,
                    monitorQuad: DeskStudioGeometry.monitorQuad,
                    monitorComposition: monComp,
                    ambient: activeAmbient,
                    figurine: figForRender,
                    keyboard: kbForRender,
                    mouse: msForRender,
                    keyboardShadow: kbShadowForRender,
                    mouseShadow: msShadowForRender
                )
                return DeskStudioCompositor.render(req)
            }.value
            guard !Task.isCancelled else { return }
            composedScene = builtinCG
            activeDepthGrid = builtinDepthGrid
            activeDepthKey = "builtin"
        }

        // 3) 更新构图面板与底部控制坞缩略图（平面预览）
        let monitorQuadForAspect: [CGPoint]
        if let customMon = activeCustomMonQuad {
            monitorQuadForAspect = DeskStudioGeometry.pixelQuad(fromNormalized: customMon)
        } else if let autoMon = analyzedRealPhoto?.autoMonitorQuadNormalized, isRealPhoto {
            monitorQuadForAspect = DeskStudioGeometry.pixelQuad(fromNormalized: autoMon)
        } else {
            monitorQuadForAspect = DeskStudioGeometry.monitorQuad
        }
        let monitorAspect = DeskStudioGeometry.estimatedAspect(ofQuad: monitorQuadForAspect)

        let previews: (flat: CGImage?, monFlat: CGImage?, thumb: CGImage?) = await Task.detached(priority: .userInitiated) { () -> (CGImage?, CGImage?, CGImage?) in
            let flatW = 900
            let flatH = max(1, Int((CGFloat(flatW) / spec.aspect).rounded()))
            let flat = DeskStudioPrintComposer.flatMatTexture(artwork: artwork, composition: comp, width: flatW, height: flatH, includeEdgeFinish: true)
            let monW = 900
            let monH = max(64, Int((CGFloat(monW) / monitorAspect).rounded()))
            let monFlat = DeskStudioPrintComposer.monitorScreenTexture(artwork: artwork, composition: monComp, width: monW, height: monH)
            let thumb = DeskStudioPrintComposer.flatMatTexture(artwork: artwork, composition: comp, width: 160, height: 72, includeEdgeFinish: true)
            return (flat, monFlat, thumb)
        }.value
        guard !Task.isCancelled else { return }

        if let composedScene {
            sceneCGImage = composedScene
            sceneImage = NSImage(cgImage: composedScene, size: NSSize(width: composedScene.width, height: composedScene.height))
            parallaxController.updateContent(image: composedScene, depthGrid: activeDepthGrid, depthKey: activeDepthKey)
        }
        if let flat = previews.flat {
            flatPreview = NSImage(cgImage: flat, size: NSSize(width: flat.width, height: flat.height))
        }
        if let monFlat = previews.monFlat {
            monitorFlatPreview = NSImage(cgImage: monFlat, size: NSSize(width: monFlat.width, height: monFlat.height))
        }
        if let thumb = previews.thumb {
            matThumbnail = NSImage(cgImage: thumb, size: NSSize(width: thumb.width, height: thumb.height))
        }
        isRendering = false
    }

    /// 键帽缩略图裁到键盘主体（原图 471×130 直接缩到 34×22 时键盘只占中间一点点）。
    private func makeKeycapThumbnail(from printed: CGImage) -> NSImage {
        let cropRect = CGRect(x: 6, y: 8, width: printed.width - 12, height: printed.height - 22)
        let cropped = printed.cropping(to: cropRect.integral) ?? printed
        return NSImage(cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height))
    }

    // MARK: 导出与分享

    func presentExportPanel() {
        // 导出面板由视图层用 sheet 展示；这里只负责触发。
    }

    func shareText() -> String {
        let spec = matSpec
        let key: String
        switch selectedProduct {
        case .mat, .monitor: key = selectedProduct == .mat ? "desk.share.mat" : "desk.share.monitor"
        case .keycap: key = keycapStyle == .fullSet ? "desk.share.keycap.full" : "desk.share.keycap"
        case .figurine: key = "desk.share.figurine"
        }
        return String(format: t(key), artworkTitle, spec.widthMM, spec.heightMM)
    }

    func copyShareText() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(shareText(), forType: .string)
        showToast(symbol: "checkmark.circle", title: t("desk.export.copied"))
    }

    func presentPrintArtworkExporter() {
        let panel = NSSavePanel()
        panel.title = t("desk.export.print")
        panel.message = t("desk.export.savePrintMessage")
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = DeskStudioFileNaming.printArtworkName(spec: matSpec, artworkTitle: artworkTitle)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let spec = matSpec
        let comp = composition
        guard let artwork = cachedArtworkCG else {
            showToast(symbol: "exclamationmark.triangle", title: String(format: t("desk.export.failed"), t("desk.export.saving")))
            return
        }
        isExporting = true
        Task { [weak self] in
            let result: Result<(Int, Int, Double), Error> = await Task.detached(priority: .userInitiated) {
                do {
                    guard let rendered = DeskStudioPrintComposer.renderPrintArtwork(artwork: artwork, composition: comp, spec: spec) else {
                        return .failure(DeskStudioExportError.encodingFailed)
                    }
                    try DeskStudioPrintComposer.writePNG(image: rendered.image, dpi: rendered.effectiveDPI, to: url)
                    return .success((rendered.pixelWidth, rendered.pixelHeight, rendered.effectiveDPI))
                } catch {
                    return .failure(error)
                }
            }.value
            guard let self else { return }
            self.isExporting = false
            switch result {
            case .success(let px):
                self.showToast(symbol: "checkmark.circle", title: t("desk.export.success"), detail: "\(url.lastPathComponent) · \(px.0) × \(px.1) px @ \(Int(px.2.rounded())) DPI")
            case .failure(let error):
                self.showToast(symbol: "exclamationmark.triangle", title: String(format: t("desk.export.failed"), error.localizedDescription))
            }
        }
    }

    func presentScenePreviewExporter() {
        let panel = NSSavePanel()
        panel.title = t("desk.export.scene")
        panel.message = t("desk.export.saveSceneMessage")
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = String(format: t("desk.export.saveSceneName"), DeskStudioFileNaming.sanitize(artworkTitle))
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let image = (isCameraOrbited || viewingMode != .panorama)
            ? (parallaxController.renderSnapshot(width: 1920, height: 1080) ?? sceneCGImage)
            : (sceneCGImage ?? parallaxController.renderSnapshot(width: 1920, height: 1080)) else {
            showToast(symbol: "exclamationmark.triangle", title: String(format: t("desk.export.failed"), t("desk.export.saving")))
            return
        }
        isExporting = true
        Task { [weak self] in
            let error: Error? = await Task.detached(priority: .userInitiated) {
                do {
                    try DeskStudioPrintComposer.writePNG(image: image, dpi: nil, to: url)
                    return nil
                } catch { return error }
            }.value
            guard let self else { return }
            self.isExporting = false
            if let error {
                self.showToast(symbol: "exclamationmark.triangle", title: String(format: t("desk.export.failed"), error.localizedDescription))
            } else {
                self.showToast(symbol: "checkmark.circle", title: t("desk.export.success"), detail: "\(url.lastPathComponent) · \(image.width) × \(image.height) px")
            }
        }
    }

    /// 导出 1:1 物理毫米尺寸定制桌垫 AR 模型（.usdz），可直接用 macOS 快速查看或 AirDrop 至 iPhone AR 摆上真实书桌。
    func presentARModelExporter() {
        let panel = NSSavePanel()
        panel.title = t("desk.export.ar")
        panel.message = t("desk.export.saveARMessage")
        if let usdzType = UTType(filenameExtension: "usdz") {
            panel.allowedContentTypes = [usdzType]
        }
        panel.nameFieldStringValue = DeskStudioFileNaming.arModelName(spec: matSpec, artworkTitle: artworkTitle)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let artwork = cachedArtworkCG else {
            showToast(symbol: "exclamationmark.triangle", title: String(format: t("desk.export.failed"), t("desk.export.saving")))
            return
        }
        let spec = matSpec
        let comp = composition
        isExporting = true
        Task { [weak self] in
            let error: Error? = await Task.detached(priority: .userInitiated) {
                do {
                    try DeskStudio3DSceneController.exportMatARModel(
                        to: url,
                        spec: spec,
                        artwork: artwork,
                        composition: comp
                    )
                    return nil
                } catch {
                    return error
                }
            }.value
            guard let self else { return }
            self.isExporting = false
            if let error {
                self.showToast(symbol: "exclamationmark.triangle", title: String(format: t("desk.export.failed"), error.localizedDescription))
            } else {
                self.showToast(symbol: "arkit", title: t("desk.export.success"), detail: "\(url.lastPathComponent) · \(spec.title)")
            }
        }
    }

    // MARK: 定制店铺入口

    func openStorefront() {
        guard selectedProduct != .monitor else { return }
        if let url = DeskStudioStorefrontConfig.resolve(for: selectedProduct) {
            NSWorkspace.shared.open(url)
        } else {
            showToast(symbol: "bag", title: t("desk.storefront.title"), detail: t("desk.storefront.unconfigured"))
        }
    }

    // MARK: Toast

    func showToast(symbol: String, title: String, detail: String? = nil) {
        toastDismissTask?.cancel()
        let item = DeskStudioToast(symbol: symbol, title: title, detail: detail)
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            toast = item
        }
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            if self.toast?.id == item.id {
                withAnimation(.easeOut(duration: 0.25)) { self.toast = nil }
            }
        }
    }
}

struct DeskStudioToast: Identifiable, Equatable, Sendable {
    let id = UUID()
    let symbol: String
    let title: String
    let detail: String?
}
