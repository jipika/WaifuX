import SwiftUI
import AppKit

// MARK: - 桌搭工坊主视图

struct DeskStudioView: View {
    @ObservedObject var viewModel: DeskStudioViewModel
    @ObservedObject private var localization = LocalizationService.shared
    @Environment(\.themeColors) private var colors

    @Namespace private var glassNamespace
    @State private var showComposeSheet = false
    @State private var composeTarget: DeskStudioCompositionTarget = .mat
    @State private var showExportSheet = false
    @State private var showSourceMenu = false
    @State private var showSpecMenu = false
    @State private var showKeycapSpecMenu = false
    @State private var showVisibilityMenu = false
    @State private var hoveredHotspot: String?


    var body: some View {
        let _ = localization.currentLanguage
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                background
                sceneStage
                topBar
                    .padding(.horizontal, 18)
                    .padding(.top, 12)
                wallpaperCapsule
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.leading, 22)
                    .padding(.top, 66)
                if viewModel.isCalibratingScene {
                    calibrationHintBar
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 16)
                } else {
                    bottomDock
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 16)
                }
                toastOverlay
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .sheet(isPresented: $showComposeSheet) {
                DeskCompositionSheet(viewModel: viewModel, selectedTarget: $composeTarget)
                    .preferredColorScheme(.dark)
                    .environment(\.themeColors, ThemeColors(isDarkMode: true))
            }
            .sheet(isPresented: $showExportSheet) {
                DeskExportSheet(viewModel: viewModel)
                    .preferredColorScheme(.dark)
                    .environment(\.themeColors, ThemeColors(isDarkMode: true))
            }
        }
        .ignoresSafeArea()
        .onAppear { viewModel.start() }
    }

    // MARK: 背景与场景画框

    private var background: some View {
        ZStack {
            colors.isDarkMode ? Color(red: 0.065, green: 0.068, blue: 0.086) : Color(hex: "F1F3F7")
            // 圆角场景画框下的环境氛围渐变，衬托玻璃层
            RadialGradient(
                colors: colors.isDarkMode
                    ? [Color(red: 0.16, green: 0.19, blue: 0.29).opacity(0.55), Color(red: 0.05, green: 0.055, blue: 0.075).opacity(0.0)]
                    : [Color.white.opacity(0.75), Color(hex: "E4E8F0").opacity(0.0)],
                center: .center,
                startRadius: 120,
                endRadius: 760
            )
        }
    }

    private var sceneStage: some View {
        // 照片级 2.5D 深度视差实时交互舞台（内置胡桃木写真 + 路线 1 实拍桌面 AI 自动铺垫共用）。
        // 进入手动校准模式时切回无透视畸变的 2D 平面图 + 四角拖动手柄，确保精准对齐。
        GeometryReader { geo in
            ZStack {
                if viewModel.isCalibratingScene, let img = viewModel.sceneImage {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                    calibrationOverlay(in: geo.size, imageSize: img.size)
                } else {
                    DeskStudioParallaxViewport(
                        controller: viewModel.parallaxController,
                        onResetCamera: {
                            viewModel.resetCameraToPreset()
                        }
                    )
                }

                // 上下柔和渐变遮罩：保障顶栏与控制坞上的玻璃控件可读性，同时不拦截拖拽事件。
                VStack(spacing: 0) {
                    LinearGradient(colors: [Color.black.opacity(0.36), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 96)
                    Spacer()
                    LinearGradient(colors: [.clear, Color.black.opacity(0.44)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 136)
                }
                .allowsHitTesting(false)

                // 实拍照片 AI 深度平面与键鼠遮挡分析进度胶囊
                if viewModel.isAnalyzingRealPhoto {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text(t("desk.tryon.analyzing"))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.94))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .deskGlassSurface(
                        in: Capsule(style: .continuous),
                        tint: Color.black.opacity(0.42),
                        interactive: false,
                        strokeOpacity: 0.22
                    )
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                // 首次进入 2.5D 视差空间的轻量操作引导胶囊，拖拽/缩放后自然淡出。
                if !viewModel.hasInteractedWith3D && !viewModel.isCalibratingScene && !viewModel.isAnalyzingRealPhoto {
                    VStack {
                        Spacer()
                        HStack(spacing: 7) {
                            Image(systemName: "view.3d")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Color(red: 0.74, green: 0.89, blue: 1.0))
                            Text(t("desk.camera.hint"))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.88))
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 6)
                        .deskGlassSurface(
                            in: Capsule(style: .continuous),
                            tint: Color.black.opacity(0.26),
                            interactive: false,
                            strokeOpacity: 0.16
                        )
                        .padding(.bottom, 102)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                // 整窗细玻璃描边
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.9)
                    .allowsHitTesting(false)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .animation(.easeOut(duration: 0.35), value: viewModel.hasInteractedWith3D)
        .animation(.easeInOut(duration: 0.25), value: viewModel.isAnalyzingRealPhoto)
    }

    /// 坞内产品缩略图：桌垫 / 键帽都随当前画作与构图实时生成，摆件用内置抠图。
    private func dockThumbnail(for product: DeskStudioProduct) -> NSImage? {
        switch product {
        case .mat: return viewModel.matThumbnail
        case .keycap: return viewModel.keycapThumbnail
        case .figurine, .monitor: return nil
        }
    }

    // MARK: 实拍桌面校准浮层

    /// 在实拍照片上绘制显示器（蓝）与桌垫（橙）四角手柄；拖动更新对应四边形并实时重新合成。
    /// 坐标系：全窗口画框尺寸 × 归一化坐标（与合成器输出的 1672×941 基准一致）。
    /// 场景参考画布（1672×941）在画框内按 aspect-fill 显示后的实际矩形：可能比画框大（被裁剪），
    /// 校准手柄与四边形必须按这个矩形换算，才能和合成器里贴出的位置一致。
    /// 校准模式下照片按 aspect-fit 显示在画框中的实际矩形，确保不同比例实拍照片的四角手柄精准对齐。
    private func sceneReferenceRect(in size: CGSize, imageSize: CGSize) -> CGRect {
        let refAspect: CGFloat
        if imageSize.width > 1, imageSize.height > 1 {
            refAspect = imageSize.width / imageSize.height
        } else {
            refAspect = DeskStudioGeometry.referenceWidth / DeskStudioGeometry.referenceHeight
        }
        let viewAspect = size.width / max(size.height, 1)
        if viewAspect > refAspect {
            let w = size.height * refAspect
            return CGRect(x: (size.width - w) / 2, y: 0, width: w, height: size.height)
        } else {
            let h = size.width / refAspect
            return CGRect(x: 0, y: (size.height - h) / 2, width: size.width, height: h)
        }
    }

    @ViewBuilder
    private func calibrationOverlay(in size: CGSize, imageSize: CGSize) -> some View {
        let rect = sceneReferenceRect(in: size, imageSize: imageSize)
        let monitorQuad = viewModel.customMonitorQuad ?? DeskStudioGeometry.defaultMonitorQuadNormalized
        let matQuad = viewModel.customMatQuad ?? DeskStudioGeometry.defaultMatQuadNormalized
        ZStack(alignment: .topLeading) {
            quadPolyline(monitorQuad, rect: rect, color: Color(red: 0.42, green: 0.72, blue: 1.0))
            quadPolyline(matQuad, rect: rect, color: Color(red: 1.0, green: 0.62, blue: 0.28))
            ForEach(Array(monitorQuad.enumerated()), id: \.offset) { index, point in
                CalibrationHandle(
                    color: Color(red: 0.42, green: 0.72, blue: 1.0),
                    label: "\(t("desk.calibrate.monitorLabel"))\(index + 1)",
                    point: point,
                    size: rect.size
                ) { newPoint in
                    var next = monitorQuad
                    next[index] = newPoint
                    viewModel.updateCustomMonitorQuad(next)
                }
                .position(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
            }
            ForEach(Array(matQuad.enumerated()), id: \.offset) { index, point in
                CalibrationHandle(
                    color: Color(red: 1.0, green: 0.62, blue: 0.28),
                    label: "\(t("desk.calibrate.matLabel"))\(index + 1)",
                    point: point,
                    size: rect.size
                ) { newPoint in
                    var next = matQuad
                    next[index] = newPoint
                    viewModel.updateCustomMatQuad(next)
                }
                .position(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(true)
    }

    private func quadPolyline(_ quad: [CGPoint], rect: CGRect, color: Color) -> some View {
        Path { path in
            guard let first = quad.first else { return }
            path.move(to: CGPoint(x: rect.minX + first.x * rect.width, y: rect.minY + first.y * rect.height))
            for p in quad.dropFirst() {
                path.addLine(to: CGPoint(x: rect.minX + p.x * rect.width, y: rect.minY + p.y * rect.height))
            }
            path.closeSubpath()
        }
        .stroke(color.opacity(0.9), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
    }

    private var placeholderStage: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.10, green: 0.12, blue: 0.17), Color(red: 0.16, green: 0.12, blue: 0.13)], startPoint: .top, endPoint: .bottom)
            VStack(spacing: 10) {
                Image(systemName: "display")
                    .font(.system(size: 30, weight: .light))
                Text(t("desk.window.title"))
                    .font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(Color.white.opacity(0.42))
        }
    }

    /// 相机层：以景别焦点为锚点缩放（锚点始终填满画框，不露底色）。
    private func cameraLayer(image: NSImage, in size: CGSize) -> some View {
        let camera = DeskStudioCamera.camera(for: viewModel.viewingMode, product: viewModel.selectedProduct, matSpec: viewModel.matSpec)
        return Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fill)
            .frame(width: size.width, height: size.height)
            .scaleEffect(camera.zoom, anchor: UnitPoint(x: camera.focusX, y: camera.focusY))
            .animation(.spring(response: 0.55, dampingFraction: 0.86), value: camera)
            .frame(width: size.width, height: size.height)
            .clipped()
    }

    // MARK: 热点（摆件、键帽/鼠标）

    private var hotspots: some View {
        let camera = DeskStudioCamera.camera(for: viewModel.viewingMode, product: viewModel.selectedProduct, matSpec: viewModel.matSpec)
        return GeometryReader { geo in
            ZStack {
                hotspot(
                    id: "figurine",
                    point: DeskStudioGeometry.figurineHotspot,
                    isSelected: viewModel.selectedProduct == .figurine,
                    help: t("desk.hotspot.figurine"),
                    isVisible: !viewModel.hideFigurine && !viewModel.hasCustomScene
                ) { viewModel.selectProduct(.figurine) }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .scaleEffect(camera.zoom, anchor: UnitPoint(x: camera.focusX, y: camera.focusY))
            .animation(.spring(response: 0.55, dampingFraction: 0.86), value: camera)
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .opacity(viewModel.viewingMode == .panorama ? 1 : 0.0)
            .animation(.easeInOut(duration: 0.3), value: viewModel.viewingMode)
        }
        .allowsHitTesting(viewModel.viewingMode == .panorama)
    }

    private func hotspot(id: String, point: CGPoint, isSelected: Bool, help: String, isVisible: Bool = true, action: @escaping () -> Void) -> some View {
        GeometryReader { geo in
            let pos = DeskStudioGeometry.referencePoint(
                fromNormalized: point,
                canvas: DeskStudioCanvasSize(width: geo.size.width, height: geo.size.height)
            )
            Button(action: action) {
                Image(systemName: "plus")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 29, height: 29)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .deskGlassSurface(
                in: Circle(),
                tint: isSelected ? Color.accentColor.opacity(0.42) : Color.black.opacity(0.28),
                interactive: true,
                strokeOpacity: isSelected ? 0.5 : 0.5
            )
            .scaleEffect(isSelected ? 1.10 : (hoveredHotspot == id ? 1.08 : 1.0))
            .animation(.spring(response: 0.26, dampingFraction: 0.72), value: hoveredHotspot)
            .animation(.spring(response: 0.26, dampingFraction: 0.72), value: isSelected)
            .onHover { hoveredHotspot = $0 ? id : (hoveredHotspot == id ? nil : hoveredHotspot) }
            .position(pos)
            .help(help)
            .opacity(isVisible ? 1 : 0)
            .allowsHitTesting(isVisible)
        }
    }

    // MARK: 顶部栏

    private var topBar: some View {
        ZStack {
            // 左：品牌 + 自绘红绿灯（可拖拽区域）
            HStack(spacing: 0) {
                CustomWindowControls(
                    onClose: { DeskStudioWindowController.shared.performClose() },
                    onMinimize: { DeskStudioWindowController.shared.performMiniaturize() },
                    onMaximize: { DeskStudioWindowController.shared.toggleFullScreen() }
                )
                .frame(height: 34)
                Text("WaifuX")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.96))
                    .padding(.leading, 16)
                Rectangle()
                    .fill(Color.white.opacity(0.22))
                    .frame(width: 1, height: 17)
                    .padding(.horizontal, 12)
                Text(t("desk.window.title"))
                    .font(.system(size: 13.5, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.94))
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // 中：3D 预设运镜分段控件 + 自由旋转后的快速复位按钮
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    ForEach(DeskStudioViewingMode.allCases) { mode in
                        DeskGlassSegment(
                            item: mode,
                            isSelected: viewModel.viewingMode == mode && !viewModel.isCameraOrbited,
                            title: t(mode.localizationKey),
                            systemName: mode.symbolName
                        ) {
                            viewModel.setViewingMode(mode)
                        }
                    }
                }
                .padding(3)
                .deskGlassSurface(
                    in: Capsule(style: .continuous),
                    tint: Color.black.opacity(0.22),
                    interactive: false,
                    strokeOpacity: 0.14
                )
                .deskGlassGroup(spacing: 4)

                if viewModel.isCameraOrbited {
                    DeskGlassIconButton(
                        systemName: "arrow.counterclockwise",
                        help: t("desk.camera.reset")
                    ) { viewModel.resetCameraToPreset() }
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.8), value: viewModel.isCameraOrbited)

            // 右：导入实拍桌面 / 校准 / 桌面物件显隐 / 氛围 / 分享导出
            HStack(spacing: 8) {
                Spacer()
                if viewModel.isCalibratingScene {
                    DeskGlassLabelButton(
                        systemName: "checkmark",
                        title: t("desk.calibrate.done"),
                        help: t("desk.calibrate.done")
                    ) { viewModel.endSceneCalibration() }
                } else {
                    DeskGlassLabelButton(
                        systemName: viewModel.hasCustomScene ? "arrow.uturn.backward" : "photo.on.rectangle",
                        title: viewModel.hasCustomScene ? t("desk.import.restoreBuiltin") : t("desk.action.importPhoto"),
                        help: viewModel.hasCustomScene ? t("desk.import.restoreBuiltin") : t("desk.action.importPhoto")
                    ) {
                        if viewModel.hasCustomScene {
                            viewModel.restoreBuiltinScene()
                        } else {
                            viewModel.presentScenePhotoImporter()
                        }
                    }

                    if viewModel.hasCustomScene {
                        DeskGlassIconButton(
                            systemName: "viewfinder",
                            help: t("desk.calibrate.entry")
                        ) { viewModel.beginSceneCalibration() }
                    }

                    DeskGlassIconButton(
                        systemName: viewModel.hasHiddenDeskItems ? "eye.slash" : "square.3.layers.3d.top.filled",
                        help: t("desk.visibility.help"),
                        isActive: viewModel.hasHiddenDeskItems
                    ) { showVisibilityMenu.toggle() }
                    .popover(isPresented: $showVisibilityMenu, arrowEdge: .bottom) {
                        visibilityMenu
                            .preferredColorScheme(.dark)
                            .environment(\.themeColors, ThemeColors(isDarkMode: true))
                    }

                    DeskGlassIconButton(
                        systemName: viewModel.ambient.symbolName,
                        help: t("desk.action.ambientToggle"),
                        isActive: viewModel.ambient == .night
                    ) { viewModel.toggleAmbient() }

                    Rectangle()
                        .fill(Color.white.opacity(0.20))
                        .frame(width: 1, height: 18)
                        .padding(.horizontal, 2)

                    DeskGlassIconButton(
                        systemName: "square.and.arrow.up",
                        help: t("desk.action.share")
                    ) { showExportSheet = true }
                }
            }
        }
        .frame(height: 44)
        .contentShape(Rectangle())
    }

    // MARK: 左上壁纸胶囊

    private var wallpaperCapsule: some View {
        HStack(spacing: 0) {
            // 缩略图
            Group {
                if let thumb = viewModel.artworkThumbnail {
                    Image(nsImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.white.opacity(0.12))
                        .overlay { Image(systemName: "photo").foregroundStyle(.white.opacity(0.6)) }
                }
            }
            .frame(width: 66, height: 49)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.32), lineWidth: 0.8)
            }

            VStack(alignment: .leading, spacing: 3) {
                Button {
                    showSourceMenu.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Text(viewModel.artworkTitle)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.75))
                    }
                    .foregroundStyle(Color.white.opacity(0.95))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showSourceMenu, arrowEdge: .bottom) {
                    sourceMenu
                        .preferredColorScheme(.dark)
                        .environment(\.themeColors, ThemeColors(isDarkMode: true))
                }

                HStack(spacing: 5) {
                    if viewModel.paused {
                        Image(systemName: "pause.fill").font(.system(size: 8.5))
                    } else {
                        Image(systemName: "dot.radiowaves.left.and.right").font(.system(size: 9))
                    }
                    Text(capsuleStatusText)
                        .font(.system(size: 11))
                        .lineLimit(1)
                }
                .foregroundStyle(Color(red: 0.74, green: 0.88, blue: 1.0).opacity(0.95))
            }
            .padding(.leading, 11)
            .frame(minWidth: 112, alignment: .leading)

            Spacer(minLength: 6)

            // 暂停/播放
            Button {
                viewModel.togglePaused()
            } label: {
                Image(systemName: viewModel.paused ? "play.fill" : "pause.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.95))
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .background(Color.white.opacity(0.14), in: Circle())
            .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.7))
            .help(viewModel.paused ? t("desk.capsule.resume") : t("desk.capsule.pause"))
        }
        .padding(9)
        .frame(width: 250, height: 67)
        .deskGlassSurface(
            in: RoundedRectangle(cornerRadius: 22, style: .continuous),
            tint: Color(red: 0.07, green: 0.09, blue: 0.13).opacity(0.42),
            interactive: false,
            strokeOpacity: 0.16
        )
    }

    private var capsuleStatusText: String {
        if viewModel.sourceMode == .detailArtwork { return t("desk.capsule.detail") }
        if viewModel.paused { return t("desk.capsule.paused") }
        if viewModel.sourceMode == .customPrint { return t("desk.capsule.custom") }
        return viewModel.artworkIsSample ? t("desk.capsule.sample") : t("desk.capsule.syncing")
    }

    private var sourceMenu: some View {
        VStack(alignment: .leading, spacing: 4) {
            sourceMenuRow(symbol: "dot.radiowaves.left.and.right", title: t("desk.capsule.follow"), isOn: viewModel.sourceMode == .followWallpaper) {
                showSourceMenu = false
                viewModel.selectFollowWallpaper()
            }
            sourceMenuRow(symbol: "photo.artframe", title: t("desk.capsule.pickSample"), isOn: viewModel.sourceMode == .sample) {
                showSourceMenu = false
                viewModel.selectSampleArtwork()
            }
            if viewModel.sourceMode == .customPrint {
                sourceMenuRow(symbol: "paintbrush", title: t("desk.capsule.custom"), isOn: true) {
                    showSourceMenu = false
                }
            }
            if viewModel.sourceMode == .detailArtwork {
                sourceMenuRow(symbol: "photo", title: t("desk.capsule.detail"), isOn: true) {
                    showSourceMenu = false
                }
            }
            Divider().opacity(0.18)
            sourceMenuRow(symbol: "photo.on.rectangle", title: t("desk.action.importPhoto"), isOn: viewModel.hasCustomScene) {
                showSourceMenu = false
                viewModel.presentScenePhotoImporter()
            }
            if viewModel.hasCustomScene {
                sourceMenuRow(symbol: "arrow.triangle.turn.up.right.diamond", title: t("desk.import.restoreBuiltin"), isOn: false) {
                    showSourceMenu = false
                    viewModel.restoreBuiltinScene()
                }
            }
        }
        .padding(8)
        .frame(minWidth: 236)
        .background(Color(red: 0.11, green: 0.12, blue: 0.16).opacity(0.98))
    }

    private func sourceMenuRow(symbol: String, title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 12)).frame(width: 18)
                Text(title).font(.system(size: 12.5))
                Spacer(minLength: 8)
                if isOn { Image(systemName: "checkmark").font(.system(size: 10.5, weight: .bold)) }
            }
            .foregroundStyle(colors.textPrimary.opacity(isOn ? 1 : 0.85))
            .padding(.horizontal, 8)
            .frame(height: 30)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isOn ? colors.controlFillHover : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var visibilityMenu: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(t("desk.visibility.title"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(colors.textSecondary)
                .padding(.horizontal, 8)
                .padding(.top, 2)

            if !viewModel.hasCustomScene {
                visibilityToggleRow(
                    symbol: "keyboard",
                    title: t("desk.visibility.keyboard"),
                    isVisible: !viewModel.hideKeyboard
                ) { viewModel.toggleHideKeyboard() }

                visibilityToggleRow(
                    symbol: "computermouse",
                    title: t("desk.visibility.mouse"),
                    isVisible: !viewModel.hideMouse
                ) { viewModel.toggleHideMouse() }

                visibilityToggleRow(
                    symbol: "cube",
                    title: t("desk.visibility.figurine"),
                    isVisible: !viewModel.hideFigurine
                ) { viewModel.toggleHideFigurine() }
            } else {
                Text(t("desk.calibrate.customProps"))
                    .font(.system(size: 11))
                    .foregroundStyle(colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 2)
            }

            visibilityToggleRow(
                symbol: "rectangle.bottomthird.inset.filled",
                title: t("desk.visibility.mat"),
                isVisible: !viewModel.hideMat
            ) { viewModel.toggleHideMat() }

            if !viewModel.hasCustomScene {
                Divider().opacity(0.18).padding(.vertical, 2)
                HStack(spacing: 6) {
                    Button {
                        viewModel.clearDeskItemsForMat()
                    } label: {
                        Text(t("desk.visibility.clearForMat"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(colors.textPrimary.opacity(0.92))
                            .frame(maxWidth: .infinity)
                            .frame(height: 28)
                            .background(colors.controlFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        viewModel.showAllDeskItems()
                    } label: {
                        Text(t("desk.visibility.showAll"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(colors.textPrimary.opacity(0.92))
                            .frame(maxWidth: .infinity)
                            .frame(height: 28)
                            .background(colors.controlFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(10)
        .frame(width: 224)
        .background(colors.elevatedSurface.opacity(0.98))
    }

    private func visibilityToggleRow(symbol: String, title: String, isVisible: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 12.5))
                Spacer(minLength: 8)
                Image(systemName: isVisible ? "eye" : "eye.slash")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(isVisible ? (colors.isDarkMode ? Color(red: 0.72, green: 0.88, blue: 1.0) : Color.accentColor) : colors.textTertiary)
            }
            .foregroundStyle(colors.textPrimary.opacity(isVisible ? 0.96 : 0.56))
            .padding(.horizontal, 8)
            .frame(height: 30)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isVisible ? colors.controlFill : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: 实拍校准提示条

    private var calibrationHintBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "viewfinder")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(red: 0.72, green: 0.88, blue: 1.0))
            Text(t("desk.calibrate.hint"))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.92))
                .lineLimit(2)
            Spacer(minLength: 14)
            HeroGlassMiniButton(title: t("desk.calibrate.reset"), symbol: "arrow.counterclockwise") {
                viewModel.resetSceneCalibration()
            }
            HeroGlassMiniButton(title: t("desk.calibrate.done"), symbol: "checkmark", prominent: true) {
                viewModel.endSceneCalibration()
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: 760)
        .frame(height: 58)
        .deskGlassSurface(
            in: RoundedRectangle(cornerRadius: 29, style: .continuous),
            tint: Color(red: 0.09, green: 0.095, blue: 0.13).opacity(0.72),
            interactive: false,
            strokeOpacity: 0.2
        )
        .padding(.horizontal, 18)
    }

    // MARK: 底部玻璃控制坞

    private var bottomDock: some View {
        HStack(spacing: 0) {
            // 产品标签组
            HStack(spacing: 2) {
                ForEach(DeskStudioProduct.dockCases) { product in
                    DeskGlassSegment(
                        item: product,
                        isSelected: viewModel.selectedProduct == product,
                        title: t(product.localizationKey),
                        thumbnailName: product.thumbnailName,
                        thumbnailImage: dockThumbnail(for: product)
                    ) {
                        viewModel.selectProduct(product)
                    }
                }
            }
            .padding(3)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

            // 分隔线
            Rectangle()
                .fill(Color.white.opacity(0.18))
                .frame(width: 1, height: 34)
                .padding(.horizontal, 18)

            // 规格区
            specArea
                .frame(minWidth: 250, alignment: .leading)

            Spacer(minLength: 12)

            // 调整构图（系统玻璃次按钮，与主 CTA 同尺寸；按当前选中单品打开对应载体构图）
            DeskSecondaryCapsuleButton(title: t("desk.action.compose"), systemName: "slider.horizontal.3") {
                switch viewModel.selectedProduct {
                case .monitor: composeTarget = .monitor
                case .keycap: composeTarget = .keycap
                case .mat, .figurine: composeTarget = .mat
                }
                showComposeSheet = true
            }
            .help(t("desk.action.composeTitle"))
            .padding(.trailing, 10)

            // 主 CTA
            DeskPrimaryCapsuleButton(title: ctaTitle, symbolName: "arrow.up.right") {
                viewModel.openStorefront()
            }
            .disabled(viewModel.selectedProduct == .monitor)
            .opacity(viewModel.selectedProduct == .monitor ? 0.55 : 1)
            .padding(.leading, 8)
        }
        .padding(.leading, 12)
        .padding(.trailing, 12)
        .frame(height: 74)
        .fixedSize(horizontal: true, vertical: false)
        .deskGlassSurface(
            in: RoundedRectangle(cornerRadius: 35, style: .continuous),
            tint: Color(red: 0.09, green: 0.095, blue: 0.13).opacity(0.55),
            interactive: false,
            strokeOpacity: 0.18
        )
        .deskGlassGroup(spacing: 6)
    }

    @ViewBuilder
    private var specArea: some View {
        switch viewModel.selectedProduct {
        case .mat:
            Button {
                showSpecMenu.toggle()
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(viewModel.matSpec.title)
                            .font(.system(size: 14.5, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.96))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.75))
                    }
                    Text(specSubtitle(for: viewModel.matSpec))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.white.opacity(0.72))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .popover(isPresented: $showSpecMenu, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(DeskStudioMatSpec.all) { spec in
                        Button {
                            showSpecMenu = false
                            viewModel.selectMatSpec(spec)
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(spec.title)
                                        .font(.system(size: 13, weight: .semibold))
                                    Text(specSubtitle(for: spec))
                                        .font(.system(size: 11))
                                        .foregroundStyle(Color.white.opacity(0.62))
                                }
                                Spacer(minLength: 12)
                                if spec == viewModel.matSpec {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(Color(red: 0.72, green: 0.88, blue: 1.0))
                                }
                            }
                            .foregroundStyle(Color.white.opacity(0.95))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(minWidth: 220, alignment: .leading)
                            .background(spec == viewModel.matSpec ? Color.white.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(8)
                .background(Color(red: 0.11, green: 0.12, blue: 0.16).opacity(0.98))
                .preferredColorScheme(.dark)
                .environment(\.themeColors, ThemeColors(isDarkMode: true))
            }
        case .keycap:
            Button {
                showKeycapSpecMenu.toggle()
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(t(viewModel.keycapStyle.localizationKey))
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.96))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.75))
                    }
                    Text(t(viewModel.keycapStyle.subtitleKey))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.white.opacity(0.72))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .popover(isPresented: $showKeycapSpecMenu, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(DeskStudioKeycapStyle.allCases) { style in
                        Button {
                            showKeycapSpecMenu = false
                            viewModel.selectKeycapStyle(style)
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(t(style.localizationKey))
                                        .font(.system(size: 13, weight: .semibold))
                                    Text(t(style.subtitleKey))
                                        .font(.system(size: 11))
                                        .foregroundStyle(colors.textSecondary)
                                }
                                Spacer(minLength: 12)
                                if style == viewModel.keycapStyle {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(colors.isDarkMode ? Color(red: 0.72, green: 0.88, blue: 1.0) : Color.accentColor)
                                }
                            }
                            .foregroundStyle(colors.textPrimary.opacity(0.95))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(minWidth: 236, alignment: .leading)
                            .background(style == viewModel.keycapStyle ? colors.controlFillHover : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(8)
                .background(Color(red: 0.11, green: 0.12, blue: 0.16).opacity(0.98))
                .preferredColorScheme(.dark)
                .environment(\.themeColors, ThemeColors(isDarkMode: true))
            }
        case .figurine:
            specBlock(title: t("desk.spec.figurine"), subtitle: t("desk.spec.figurine.sub"))
        case .monitor:
            specBlock(title: t("desk.spec.monitor"), subtitle: t("desk.spec.monitor.sub"))
        }
    }

    private func specSubtitle(for spec: DeskStudioMatSpec) -> String {
        if spec.isMousePadOnly {
            return String(format: t("desk.spec.matMousepadSub"), spec.thicknessMM)
        }
        return String(format: t("desk.spec.matSubtitle"), spec.thicknessMM)
    }

    private func specBlock(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.96))
            Text(subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(Color.white.opacity(0.72))
                .lineLimit(1)
        }
    }

    private var ctaTitle: String {
        switch viewModel.selectedProduct {
        case .mat: return t("desk.cta.mat")
        case .keycap: return t("desk.cta.keycap")
        case .figurine: return t("desk.cta.figurine")
        case .monitor: return t("desk.cta.monitor")
        }
    }

    // MARK: Toast

    @ViewBuilder
    private var toastOverlay: some View {
        if let toast = viewModel.toast {
            VStack {
                Spacer()
                HStack(spacing: 9) {
                    Image(systemName: toast.symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(red: 0.72, green: 0.88, blue: 1.0))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(toast.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.96))
                        if let detail = toast.detail {
                            Text(detail)
                                .font(.system(size: 11))
                                .foregroundStyle(Color.white.opacity(0.72))
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .deskGlassSurface(
                    in: Capsule(style: .continuous),
                    tint: Color.black.opacity(0.35),
                    interactive: false,
                    strokeOpacity: 0.22
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .padding(.bottom, 102)
            }
            .allowsHitTesting(false)
        }
    }
}

// MARK: - 构图面板

struct DeskCompositionSheet: View {
    @ObservedObject var viewModel: DeskStudioViewModel
    @Binding var selectedTarget: DeskStudioCompositionTarget
    @Environment(\.themeColors) private var colors
    @ObservedObject private var localization = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss

    private var activeComposition: DeskStudioComposition {
        viewModel.composition(for: selectedTarget)
    }

    private var previewAspect: CGFloat {
        switch selectedTarget {
        case .mat: return viewModel.matSpec.aspect
        case .monitor:
            let quad = viewModel.customMonitorQuad.map { DeskStudioGeometry.pixelQuad(fromNormalized: $0) } ?? DeskStudioGeometry.monitorQuad
            return DeskStudioGeometry.estimatedAspect(ofQuad: quad)
        case .keycap:
            return DeskStudioGeometry.keyboardCutoutReferenceSize.width / DeskStudioGeometry.keyboardCutoutReferenceSize.height
        }
    }

    private var activePreviewImage: NSImage? {
        switch selectedTarget {
        case .mat: return viewModel.flatPreview
        case .monitor: return viewModel.monitorFlatPreview
        case .keycap: return viewModel.keycapFlatPreview
        }
    }

    var body: some View {
        let _ = localization.currentLanguage
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(t("desk.action.composeTitle"))
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                if selectedTarget == .mat {
                    Button {
                        viewModel.toggleHideMat()
                    } label: {
                        Label(viewModel.hideMat ? t("desk.action.showMat") : t("desk.action.hideMat"), systemImage: viewModel.hideMat ? "eye" : "eye.slash")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.88))
                            .padding(.horizontal, 12)
                            .frame(height: 30)
                            .background(Color.white.opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    dismiss()
                } label: {
                    Text(t("desk.action.done"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color(red: 0.09, green: 0.10, blue: 0.13))
                        .padding(.horizontal, 16)
                        .frame(height: 30)
                        .background(Color.white.opacity(0.92), in: Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
            }

            // 载体切换：桌垫 / 显示器 / 键帽，以及比例自适应模式切换（铺满画面 / 完整适配）
            HStack(spacing: 10) {
                HStack(spacing: 2) {
                    ForEach(DeskStudioCompositionTarget.allCases) { target in
                        Button {
                            selectedTarget = target
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: target.symbolName)
                                    .font(.system(size: 11, weight: .medium))
                                Text(t(target.localizationKey))
                                    .font(.system(size: 12, weight: selectedTarget == target ? .semibold : .regular))
                            }
                            .foregroundStyle(selectedTarget == target ? Color.white : Color.white.opacity(0.70))
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(selectedTarget == target ? Color.white.opacity(0.18) : Color.clear, in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(Color.white.opacity(0.08), in: Capsule())

                Spacer(minLength: 8)

                HStack(spacing: 2) {
                    ForEach(DeskStudioFitMode.allCases) { mode in
                        let selected = activeComposition.fitMode == mode
                        Button {
                            viewModel.setFitMode(mode, for: selectedTarget)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: mode.symbolName)
                                    .font(.system(size: 10.5, weight: .medium))
                                Text(t(mode.localizationKey))
                                    .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                            }
                            .foregroundStyle(selected ? Color.white : Color.white.opacity(0.70))
                            .padding(.horizontal, 9)
                            .frame(height: 28)
                            .background(selected ? Color.accentColor.opacity(0.55) : Color.clear, in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(Color.white.opacity(0.08), in: Capsule())
            }

            // 平面预览（按当前载体真实比例展示）
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.black.opacity(0.35))
                if let preview = activePreviewImage {
                    Image(nsImage: preview)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(previewAspect, contentMode: .fit)
                        .padding(selectedTarget == .keycap ? 10 : 0)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .aspectRatio(max(previewAspect, 1.3), contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: 240)
            .overlay(alignment: .bottomTrailing) {
                Text(specSummary)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.76))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.42), in: Capsule())
                    .padding(8)
            }

            VStack(spacing: 12) {
                DeskGlassSlider(
                    title: t("desk.compose.zoom"),
                    valueText: String(format: "%.2f×", activeComposition.zoom),
                    range: Double(DeskStudioComposition.zoomRange.lowerBound)...Double(DeskStudioComposition.zoomRange.upperBound),
                    value: Binding(
                        get: { Double(activeComposition.zoom) },
                        set: { newValue in viewModel.updateComposition(for: selectedTarget) { $0.zoom = CGFloat(newValue) } }
                    ),
                    defaultValue: 1.0
                )
                DeskGlassSlider(
                    title: t("desk.compose.offsetX"),
                    valueText: String(format: "%+.0f%%", activeComposition.offsetX * 100),
                    range: Double(DeskStudioComposition.offsetRange.lowerBound)...Double(DeskStudioComposition.offsetRange.upperBound),
                    value: Binding(
                        get: { Double(activeComposition.offsetX) },
                        set: { newValue in viewModel.updateComposition(for: selectedTarget) { $0.offsetX = CGFloat(newValue) } }
                    ),
                    defaultValue: 0
                )
                DeskGlassSlider(
                    title: t("desk.compose.offsetY"),
                    valueText: String(format: "%+.0f%%", activeComposition.offsetY * 100),
                    range: Double(DeskStudioComposition.offsetRange.lowerBound)...Double(DeskStudioComposition.offsetRange.upperBound),
                    value: Binding(
                        get: { Double(activeComposition.offsetY) },
                        set: { newValue in viewModel.updateComposition(for: selectedTarget) { $0.offsetY = CGFloat(newValue) } }
                    ),
                    defaultValue: 0
                )
                DeskGlassSlider(
                    title: t("desk.compose.rotation"),
                    valueText: String(format: "%+.0f°", activeComposition.rotationDegrees),
                    range: Double(DeskStudioComposition.rotationRange.lowerBound)...Double(DeskStudioComposition.rotationRange.upperBound),
                    value: Binding(
                        get: { Double(activeComposition.rotationDegrees) },
                        set: { newValue in viewModel.updateComposition(for: selectedTarget) { $0.rotationDegrees = CGFloat(newValue) } }
                    ),
                    defaultValue: 0
                )
            }

            HStack(spacing: 10) {
                Button {
                    viewModel.fitCompositionToCanvas(for: selectedTarget)
                } label: {
                    Label(t("desk.action.fit"), systemImage: "rectangle.and.arrow.up.right.and.arrow.down.left")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(Color.white.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                Button {
                    viewModel.resetComposition(for: selectedTarget)
                } label: {
                    Label(t("desk.action.reset"), systemImage: "arrow.counterclockwise")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(Color.white.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                Spacer()
                Button {
                    viewModel.presentPrintArtworkImporter()
                } label: {
                    Label(t("desk.compose.useLocal"), systemImage: "photo")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(Color.white.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                if viewModel.sourceMode == .customPrint {
                    Button {
                        viewModel.clearCustomPrint()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.85))
                            .frame(width: 28, height: 28)
                            .background(Color.white.opacity(0.10), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(t("desk.capsule.useWallpaper"))
                }
            }
        }
        .padding(22)
        .frame(width: 540)
        .background(colors.isDarkMode ? Color(red: 0.085, green: 0.09, blue: 0.12) : Color(hex: "F4F5F7"))
    }

    private var specSummary: String {
        switch selectedTarget {
        case .mat:
            let spec = viewModel.matSpec
            let px = spec.printPixels
            if abs(px.dpi - DeskStudioMatSpec.printDPI) > 0.5 {
                return String(format: t("desk.compose.dpiNoteCapped"), Int(px.dpi.rounded()), px.width, px.height)
            }
            return String(format: t("desk.compose.dpiNote"), px.width, px.height)
        case .monitor:
            return t("desk.compose.monitorHint")
        case .keycap:
            return t("desk.compose.keycapHint")
        }
    }
}

// MARK: - 导出面板

struct DeskExportSheet: View {
    @ObservedObject var viewModel: DeskStudioViewModel
    @ObservedObject private var localization = LocalizationService.shared
    @Environment(\.themeColors) private var colors
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(t("desk.export.title"))
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(colors.textPrimary)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(colors.textPrimary.opacity(0.88))
                        .frame(width: 28, height: 28)
                        .background(colors.controlFill, in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }

            exportRow(
                symbol: "printer",
                title: t("desk.export.print"),
                detail: String(format: t("desk.export.printDetail"), viewModel.matSpec.printPixels.width, viewModel.matSpec.printPixels.height, "PNG")
            ) { viewModel.presentPrintArtworkExporter() }

            exportRow(
                symbol: "photo.on.rectangle.angled",
                title: t("desk.export.scene"),
                detail: t("desk.export.scene3DDetail")
            ) { viewModel.presentScenePreviewExporter() }

            exportRow(
                symbol: "arkit",
                title: t("desk.export.ar"),
                detail: t("desk.export.arDetail")
            ) { viewModel.presentARModelExporter() }

            exportRow(
                symbol: "doc.on.doc",
                title: t("desk.export.copyText"),
                detail: t("desk.export.copyDetail")
            ) { viewModel.copyShareText() }

            if viewModel.isExporting {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(t("desk.export.saving"))
                        .font(.system(size: 12))
                        .foregroundStyle(colors.textSecondary)
                }
                .padding(.top, 2)
            }
        }
        .padding(22)
        .frame(width: 420)
        .background(colors.isDarkMode ? Color(red: 0.085, green: 0.09, blue: 0.12) : Color(hex: "F4F5F7"))
    }

    private func exportRow(symbol: String, title: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(colors.isDarkMode ? Color(red: 0.72, green: 0.88, blue: 1.0) : Color(hex: "0A84FF"))
                    .frame(width: 32, height: 32)
                    .background(colors.controlFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(colors.textPrimary.opacity(0.95))
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(colors.textSecondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(colors.textTertiary)
            }
            .padding(10)
            .background(colors.controlFill, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(colors.borderSubtle, lineWidth: 0.7)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(viewModel.isExporting)
    }
}


// MARK: - 实拍校准手柄与迷你按钮

/// 可拖动的校准手柄：拖动时把相对位移换算成归一化坐标（0…1）回调给父视图。
/// 拖动起点固定为按下时的位置，避免手柄跟着重绘位置时抖动。
struct CalibrationHandle: View {
    let color: Color
    let label: String
    let point: CGPoint
    let size: CGSize
    let onMove: (CGPoint) -> Void

    @State private var dragStart: CGPoint?

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 16, height: 16)
            .overlay(Circle().strokeBorder(Color.white.opacity(0.95), lineWidth: 1.6))
            .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
            .contentShape(Circle().inset(by: -10))
            .accessibilityLabel(Text(label))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let base = dragStart ?? point
                        if dragStart == nil { dragStart = base }
                        guard size.width > 1, size.height > 1 else { return }
                        let nx = min(1, max(0, base.x + value.translation.width / size.width))
                        let ny = min(1, max(0, base.y + value.translation.height / size.height))
                        onMove(CGPoint(x: nx, y: ny))
                    }
                    .onEnded { _ in dragStart = nil }
            )
    }
}

/// 校准提示条里的小号玻璃胶囊按钮。
struct HeroGlassMiniButton: View {
    let title: String
    var symbol: String = ""
    var prominent: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if !symbol.isEmpty {
                    Image(systemName: symbol).font(.system(size: 11.5, weight: .semibold))
                }
                Text(title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
            }
            .foregroundStyle(prominent ? Color(red: 0.08, green: 0.09, blue: 0.12) : Color.white.opacity(0.95))
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(
                Capsule(style: .continuous)
                    .fill(prominent ? Color.white.opacity(0.95) : Color.white.opacity(0.12))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
