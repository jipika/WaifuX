import AppKit
import Combine
import ImageIO
import Kingfisher
import SwiftUI

// MARK: - 窗口所在屏幕。切换显示器时不能沿用主屏或另一个窗口的壁纸。

private struct StudioScreenProbe: NSViewRepresentable {
    @Binding var screen: NSScreen?

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.target = $screen
        return probe
    }

    func updateNSView(_ view: Probe, context: Context) { view.target = $screen }

    final class Probe: NSView {
        var target: Binding<NSScreen?>?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(updateScreen),
                                   name: NSWindow.didChangeScreenNotification, object: window)
            }
            updateScreen()
        }

        @objc private func updateScreen() {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.target?.wrappedValue = self.window?.screen
            }
        }
    }
}

private struct StudioWallpaperRequest: Equatable, Sendable {
    let screenID: String
    let managed: URL?
    let poster: URL?
    let revision: Int
    let pixelLimit: Int

    func hasSameSource(as other: Self) -> Bool {
        screenID == other.screenID && managed == other.managed && poster == other.poster
    }

    // 只复用当前横幅持有的那一张图，不为每个桌面或窗口另建常驻缓存。
    struct Frame: Sendable {
        let url: URL
        let modified: Date?
        let byteCount: Int?
        let image: CGImage
    }

    @MainActor
    func load(on screen: NSScreen, reusing previous: Frame? = nil) async -> Frame? {
        guard !Task.isCancelled, screen.wallpaperScreenIdentifier == screenID else { return nil }
        if let poster, let frame = await decode(poster, reusing: previous) { return frame }
        // 仅在 WaifuX 没有接管该屏时读取系统桌面。接管中的失效路径不能回退到旧壁纸。
        guard let url = managed ?? NSWorkspace.shared.desktopImageURL(for: screen), url.isFileURL else { return nil }
        if managed == nil || LocalImageThumbnailCache.isRasterImageFile(url) {
            return await decode(url, reusing: previous)
        }
        guard !Task.isCancelled else { return nil }
        let record = MediaLibraryService.shared.downloadRecord(forLocalFilePath: url.path)
        let lookup = LibraryThumbnailLookupRequest(
            itemID: record?.item.id ?? url.path, localFileURL: url,
            bakedVideoURL: record?.sceneBakeArtifact.map { URL(fileURLWithPath: $0.videoPath) },
            bakedArtifact: record?.sceneBakeArtifact, posterURL: record?.item.posterURL,
            thumbnailURL: record?.item.thumbnailURL ?? url,
            context: VideoThumbnailCache.libraryLookupContext(), isFolderPreview: false
        )
        let result = await LibraryThumbnailDiskReader.shared.resolve(lookup, prioritizeVisible: true)
        for candidate in [result.thumbnailURL, result.localGIFURL].compactMap({ $0 }) {
            if let frame = await decode(candidate, reusing: previous) { return frame }
        }
        return nil
    }

    private func decode(_ url: URL, reusing previous: Frame?) async -> Frame? {
        guard url.isFileURL, !Task.isCancelled,
              !["mp4", "mov", "m4v", "mkv", "webm"].contains(url.pathExtension.lowercased()) else { return nil }
        let work = Task.detached(priority: .utility) { () -> Frame? in
            // 重新激活时系统可能返回同一 URL；同路径替换文件仍需重读。
            var file = url
            file.removeAllCachedResourceValues()
            guard !Task.isCancelled,
                  let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                  info.isRegularFile == true else { return nil }
            if let previous, previous.url == file, let date = info.contentModificationDate,
               previous.modified == date, let size = info.fileSize, previous.byteCount == size {
                return previous
            }
            guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  CGImageSourceGetCount(source) > 0 else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: pixelLimit
            ]
            guard !Task.isCancelled, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return Frame(url: file, modified: info.contentModificationDate, byteCount: info.fileSize, image: image)
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }
}

private struct StudioWallpaper: View {
    private struct Snapshot {
        let request: StudioWallpaperRequest
        let frame: StudioWallpaperRequest.Frame
        let layout: CropLayout
        let pixels: CGSize
    }

    @ObservedObject private var wallpaper = CurrentWallpaperService.shared
    @Environment(\.displayScale) private var scale
    @State private var screen: NSScreen?
    @State private var revision = 0
    @State private var loaded: Snapshot?

    private var request: StudioWallpaperRequest? {
        guard let screen else { return nil }
        let id = screen.wallpaperScreenIdentifier
        let managed = wallpaper.activeURL(for: id)
        // 同一视频的海报可能比播放状态晚一份快照到达；只响应本屏实际来源的变化。
        var poster: URL?
        if let managed, !LocalImageThumbnailCache.isRasterImageFile(managed),
           VideoWallpaperManager.shared.assignedVideoURL(for: screen)?.standardizedFileURL == managed.standardizedFileURL {
            poster = VideoWallpaperManager.shared.posterURL(for: screen)
        }
        return StudioWallpaperRequest(screenID: id, managed: managed, poster: poster,
                                      revision: revision, pixelLimit: min(2880, Int(1440 * scale)))
    }

    var body: some View {
        let key = request
        Color.clear
            .background(StudioScreenProbe(screen: $screen))
            .overlay {
                if let loaded, let key, key.hasSameSource(as: loaded.request) {
                    StudioDesktopStrip(image: loaded.frame.image, pixels: loaded.pixels, layout: loaded.layout)
                }
            }
            .clipped()
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)) { _ in
                loaded = nil
                revision &+= 1
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in revision &+= 1 }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in revision &+= 1 }
            .task(id: key) { await refresh(key) }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func refresh(_ key: StudioWallpaperRequest?) async {
        guard let key, let screen else { loaded = nil; return }
        let reusable = loaded?.request.screenID == key.screenID && loaded?.request.pixelLimit == key.pixelLimit
        let frame = await key.load(on: screen, reusing: reusable ? loaded?.frame : nil)
        guard !Task.isCancelled, key == request else { return }
        guard let frame else { loaded = nil; return }

        let pixels = CGSize(width: screen.frame.width * screen.backingScaleFactor,
                            height: screen.frame.height * screen.backingScaleFactor)
        let source = CGSize(width: frame.image.width, height: frame.image.height)
        let layout: CropLayout
        if key.managed != nil {
            // 裁剪由菜单栏 Helper 写入；返回工坊时即使位图没变，也要更新当前显示器的取景。
            let saved = await Task.detached(priority: .utility) {
                UInt32(key.screenID).flatMap { DisplayCropSettingsStore.readSharedCropPrefs()[$0] }
            }.value
            let settings = saved ?? DisplayCropSettingsStore.shared.settings(for: screen)
            layout = CropLayoutEngine.compute(wallpaperSize: source, screenSize: pixels, settings: settings)
        } else {
            layout = StudioDesktopStrip.systemLayout(source: source, pixels: pixels,
                options: NSWorkspace.shared.desktopImageOptions(for: screen))
        }
        guard !Task.isCancelled, key == request else { return }
        loaded = Snapshot(request: key, frame: frame, layout: layout, pixels: pixels)
    }
}

/// 先按真实桌面排版，再从底部居中取景。只绘制横幅，不创建全屏位图。
private struct StudioDesktopStrip: View {
    let image: CGImage
    let pixels: CGSize
    let layout: CropLayout

    static func systemLayout(source: CGSize, pixels: CGSize,
                             options: [NSWorkspace.DesktopImageOptionKey: Any]?) -> CropLayout {
        var settings = DisplayCropSettings.defaultSettings
        if let options, (options[.allowClipping] as? NSNumber)?.boolValue != true { settings.displayMode = .fit }
        var layout = CropLayoutEngine.compute(wallpaperSize: source, screenSize: pixels, settings: settings)
        if (options?[.imageScaling] as? NSNumber)?.uintValue == NSImageScaling.scaleAxesIndependently.rawValue {
            layout.wallpaperCropRect = .full
        }
        if let color = options?[.fillColor] as? NSColor { layout.letterboxColor = color.cgColor }
        return layout
    }

    var body: some View {
        if let desktop = WallpaperPresentationLayerTree.geometry(for: layout, in: CGRect(origin: .zero, size: pixels)) {
            Canvas { context, size in
                // 桌面图层以左下为原点，Canvas 以左上为原点。翻转矩形位置，图像本身保持正向。
                let scale = max(size.width / pixels.width, size.height / pixels.height)
                let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: -scale,
                    tx: (size.width - pixels.width * scale) / 2, ty: size.height)
                context.clip(to: Path(desktop.viewport.applying(transform)))
                context.draw(Image(decorative: image, scale: 1), in: desktop.sourceFrame.applying(transform))
            }
            .background(Color(cgColor: layout.letterboxColor))
        }
    }
}

// MARK: - 桌面 Dock 实景预览

/// 异步回调只更新所属格子的低清位图，不能覆盖后来进入的候选。
@MainActor @Observable
final class StudioArtwork {
    var image: NSImage?
}

@MainActor @Observable
final class StudioDockTrial {
    private var active: (appID: String, artwork: StudioArtwork)?
    @ObservationIgnored private(set) var visibleID: String?
    let reveal = PassthroughSubject<String, Never>()

    func setVisible(_ visible: Bool, for appID: String) {
        if visible { visibleID = appID }
        else if visibleID == appID { visibleID = nil }
    }

    func begin(_ artwork: StudioArtwork, for appID: String) {
        guard active?.artwork !== artwork || active?.appID != appID else { return }
        if visibleID != appID && active?.appID != appID { reveal.send(appID) }
        active = (appID, artwork)
    }

    func end(_ artwork: StudioArtwork) {
        if active?.artwork === artwork { reset() }
    }

    func reset() {
        if active != nil { active = nil }
    }

    func image(for appID: String) -> NSImage? {
        guard let active, active.appID == appID else { return nil }
        return active.artwork.image
    }
}

enum StudioDockLayout {
    static func apps(dock: [LocalAppTarget], selected: LocalAppTarget?, batch: [BatchIconPlanItem]?) -> [LocalAppTarget] {
        if let batch {
            let choices = batch.filter(\.isSelected).map(\.app)
            return choices.isEmpty ? dock : choices
        }
        // 预览位不写回应用列表或真实 Dock。空 Dock 也只展示当前目标。
        if let selected, !dock.contains(where: { $0.id == selected.id }) {
            return [selected] + dock
        }
        return dock
    }

    static func height(window: CGFloat, batch: Bool) -> CGFloat {
        min(batch ? 182 : 298, max(136, window * 0.42 - 118))
    }
}

struct IconStudioDockPreviewBar: View {
    @ObservedObject var viewModel: IconStudioViewModel
    let isVisible: Bool
    var isBatchPreviewMode = false
    var trial: StudioDockTrial? = nil

    @Environment(\.arcIsLightMode) private var isLightMode
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var previewModeNamespace

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(t("iconStudio.dockPreview.title"), systemImage: "desktopcomputer")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(.regularMaterial, in: Capsule())
                Spacer()
                if isBatchPreviewMode { batchPreviewModeSwitch }
            }
            Spacer(minLength: 4)
            dockShowcaseStrip
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .containerRelativeFrame(.vertical) { length, _ in
            StudioDockLayout.height(window: length, batch: isBatchPreviewMode)
        }
        .background {
            LinearGradient(colors: isLightMode
                           ? [Color(hex: "DAE9FC"), Color(hex: "A3D4E3"), Color(hex: "86AADD")]
                           : [Color(hex: "293850"), Color(hex: "284662"), Color(hex: "282C47")],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay { if isVisible { StudioWallpaper() } }
        }
        .clipShape(.rect(cornerRadius: 18))
    }

    private var batchPreviewModeSwitch: some View {
        HStack(spacing: 2) {
            compareButton(t("iconStudio.batch.compareOriginal"), showNew: false)
            compareButton(t("iconStudio.batch.previewNew"), showNew: true)
        }
        .padding(3)
        .background(.regularMaterial, in: Capsule())
        .animation(reduceMotion ? nil : AppFluidMotion.hoverEase, value: viewModel.previewBatchOnDock)
    }

    private func compareButton(_ title: String, showNew: Bool) -> some View {
        let active = viewModel.previewBatchOnDock == showNew
        return Button {
            if !active { viewModel.previewBatchOnDock = showNew }
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(active ? Color.white : .primary)
                .padding(.horizontal, 10).frame(height: 24)
                .background {
                    if active {
                        Capsule().fill(Color.blue)
                            .matchedGeometryEffect(id: "dockBatchPreviewPill", in: previewModeNamespace)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder
    private var dockShowcaseStrip: some View {
        let batch = isBatchPreviewMode ? viewModel.batchItems : nil
        let apps = StudioDockLayout.apps(dock: viewModel.dockApps, selected: viewModel.selectedApp, batch: batch)
        let selection = isBatchPreviewMode ? nil : viewModel.selectedAppID
        let previews = viewModel.previewBatchOnDock ? batch : nil
        let plans = Dictionary((previews ?? []).lazy.filter(\.isSelected).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if !apps.isEmpty {
            GeometryReader { geometry in
                let contentWidth = CGFloat(apps.count) * 68 + 16
                let width = min(geometry.size.width, contentWidth)
                ScrollViewReader { reader in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 0) {
                            ForEach(apps) { app in
                                let plan = plans[app.id]
                                DockPreviewItemView(
                                    app: app,
                                    appIcon: viewModel.iconImage(for: app),
                                    previewLocalURL: plan?.localPackImageURL,
                                    previewRemoteURL: plan?.activeCandidate?.lowResPngURL,
                                    isSelected: selection == app.id,
                                    trial: selection == app.id ? trial : nil,
                                    onSelect: isBatchPreviewMode ? nil : { viewModel.selectApp(app) }
                                )
                                .equatable()
                                .id(app.id)
                            }
                        }
                        .padding(.horizontal, 8)
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .background {
                        if let trial, width < contentWidth {
                            // 用户手动滚走后再次试换，仅在目标已滚出视口时挪到可见范围。
                            Color.clear.onReceive(trial.reveal) { appID in
                                if appID == selection { reader.scrollTo(appID) }
                            }
                        }
                    }
                    .onChange(of: selection, initial: true) { old, appID in
                        guard width < contentWidth, let appID else { return }
                        // 初次定位居中，点可见图标时不再把整条 Dock 拉到指针下方。
                        reader.scrollTo(appID, anchor: old == appID ? .center : nil)
                    }
                    .onChange(of: width) {
                        if width < contentWidth, let selection, trial?.visibleID != selection {
                            reader.scrollTo(selection)
                        }
                    }
                }
                .frame(width: width, height: 76)
                .clipShape(.rect(cornerRadius: 24))
                .background { dockMaterial }
                .frame(maxWidth: .infinity)
            }
            .frame(height: 76)
        }
    }

    @ViewBuilder
    private var dockMaterial: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        if reduceTransparency {
            shape.fill(isLightMode ? Color(hex: "E7EFF8") : Color(hex: "292F39"))
        } else if #available(macOS 26, *) {
            Color.clear.glassEffect(.regular, in: shape)
        } else {
            shape.fill(.thinMaterial)
                .overlay(shape.strokeBorder(.white.opacity(0.4), lineWidth: 0.8))
                .shadow(color: .black.opacity(0.13), radius: 8, y: 3)
        }
    }
}

private struct DockPreviewItemView: View, @MainActor Equatable {
    let app: LocalAppTarget
    let appIcon: NSImage
    let previewLocalURL: URL?
    let previewRemoteURL: URL?
    let isSelected: Bool
    let trial: StudioDockTrial?
    let onSelect: (() -> Void)?

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @MainActor static func == (lhs: DockPreviewItemView, rhs: DockPreviewItemView) -> Bool {
        lhs.app == rhs.app && lhs.appIcon === rhs.appIcon
            && lhs.previewLocalURL == rhs.previewLocalURL && lhs.previewRemoteURL == rhs.previewRemoteURL
            && lhs.isSelected == rhs.isSelected && lhs.trial === rhs.trial
            && (lhs.onSelect == nil) == (rhs.onSelect == nil)
    }

    var body: some View {
        Group {
            if let onSelect {
                Button(action: onSelect) { iconWithIndicator }
                    .buttonStyle(.plain)
            } else {
                iconWithIndicator.accessibilityElement(children: .ignore)
            }
        }
        .accessibilityLabel(app.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(app.name)
        .background {
            // 仅选中项监听是否完整可见，不逐帧发布滚动坐标或观察每个图标。
            if let trial {
                Color.clear
                    .onGeometryChange(for: Bool.self) { proxy in
                        guard let viewport = proxy.bounds(of: .scrollView(axis: .horizontal)) else { return false }
                        return viewport.minX <= 0.5 && viewport.maxX >= proxy.size.width - 0.5
                    } action: { visible in
                        trial.setVisible(visible, for: app.id)
                    }
                    .onDisappear { trial.setVisible(false, for: app.id) }
            }
        }
        .onHover { isHovered = $0 && !reduceMotion }
    }

    private var iconWithIndicator: some View {
        VStack(spacing: 2) {
            iconView
                .frame(width: 54, height: 54)
                .shadow(color: .black.opacity(0.16), radius: 1.8, y: 1)
                .animation(reduceMotion ? nil : AppFluidMotion.cardHoverEase) { icon in
                    icon.scaleEffect(isHovered && !reduceMotion ? 1.08 : 1)
                }
            Capsule()
                .fill(isSelected ? Color.primary : (app.isRunning ? Color.primary.opacity(0.65) : .clear))
                .frame(width: isSelected ? 14 : 4, height: 3.5)
        }
        .frame(width: 68, height: 76)
        .contentShape(Rectangle())
    }

    private var originalIcon: some View {
        Image(nsImage: appIcon).resizable().scaledToFit()
    }

    @ViewBuilder
    private var iconView: some View {
        if let image = trial?.image(for: app.id) {
            Image(nsImage: image).resizable().scaledToFit()
        } else if let local = previewLocalURL {
            IconStudioFileIconImage(url: local, maxPixel: 128).id(local)
        } else if let remote = previewRemoteURL {
            KFImage(remote)
                .setProcessor(IconStudioImageProcessors.dockAndBatch)
                .placeholder { originalIcon }
                .resizable().scaledToFit()
                .id(remote)
        } else {
            originalIcon
        }
    }
}
