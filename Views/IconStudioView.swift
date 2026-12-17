import AppKit
import Kingfisher
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 暗色玻璃自适应调色板（确保纯白/浅黄/亮绿/纯黑图标取色下始终保持高对比暗色玻璃）

struct IconStudioAdaptivePalette {
    /// 用于按钮/选中胶囊底部的暗调氛围色（亮度被强制钳制在暗色高对比区间，绝不出现白底白字）
    let darkAccentFill: Color
    /// 用于描边、指示条、勾选框的高辨识度点缀色（不会过黑看不见，也不会惨白刺眼）
    let accentBorder: Color
    /// 用于大面板极微弱氛围染色
    let subtlePanelTint: Color

    init(tint: Color) {
        let nsColor = NSColor(tint).usingColorSpace(.sRGB) ?? NSColor(srgbRed: 0.35, green: 0.48, blue: 0.68, alpha: 1)
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        nsColor.getHue(&h, saturation: &s, brightness: &b, alpha: &a)

        if s < 0.14 {
            // 白 / 灰 / 黑等无彩色图标：回落为沉稳冷灰蓝暗玻璃，避免白底白字或死灰一片
            self.darkAccentFill = Color(hue: 0.60, saturation: 0.14, brightness: 0.28)
            self.accentBorder = Color(hue: 0.60, saturation: 0.16, brightness: 0.68)
            self.subtlePanelTint = Color(hue: 0.60, saturation: 0.10, brightness: 0.42)
        } else {
            let clampedFillS = min(max(s, 0.32), 0.68)
            let clampedFillB = min(max(b * 0.42, 0.22), 0.36)
            let clampedBorderS = min(max(s, 0.28), 0.72)
            let clampedBorderB = min(max(b, 0.56), 0.76)

            self.darkAccentFill = Color(hue: Double(h), saturation: Double(clampedFillS), brightness: Double(clampedFillB))
            self.accentBorder = Color(hue: Double(h), saturation: Double(clampedBorderS), brightness: Double(clampedBorderB))
            self.subtlePanelTint = Color(hue: Double(h), saturation: Double(min(s, 0.55)), brightness: Double(min(b, 0.52)))
        }
    }
}

// MARK: - 图标工坊统一暗色液态玻璃样式（与顶部 TopNavigationBar 100% 同款原生 Liquid Glass 配方）

extension View {
    /// 大面积容器面板：与 TopNavigationBar 同款 `.liquidGlassSurface(.prominent, tint: Color.black.opacity(0.18))` 原生暗色液态玻璃。
    /// - 面板外框固定不动（列表/图标墙在框内滚动），既拥有真实 Apple Liquid Glass 质感，又不随滚动重采样拖慢帧率；
    /// - 先 `clipShape` 再 `strokeBorder`，保证圆角高光描边锐利无锯齿。
    func iconStudioDarkPanel(
        cornerRadius: CGFloat = 20,
        tint: Color,
        fillOpacity: Double = 0.18,
        shadowOpacity: Double = 0,
        shadowRadius: CGFloat = 14,
        shadowY: CGFloat = 6
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let _ = tint
        let blackTint = min(max(fillOpacity * 0.30, 0.18), 0.28)
        return self
            .clipShape(shape)
            .liquidGlassSurface(.prominent, tint: Color.black.opacity(blackTint), in: shape)
            .overlay(
                shape
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.22),
                                Color.white.opacity(0.06)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
                    .allowsHitTesting(false)
            )
            .shadow(
                color: Color.black.opacity(shadowOpacity > 0 ? shadowOpacity * 0.65 : 0),
                radius: shadowRadius,
                y: shadowY
            )
    }

    /// 暗色液态玻璃胶囊（与 TopNavigationBar.swift:697 同款：.prominent + Color.black.opacity(0.18)）
    func iconStudioDarkGlassCapsule(
        level: LiquidGlassLevel = .prominent,
        blackTintOpacity: Double = 0.18,
        lightweight: Bool = false
    ) -> some View {
        self.liquidGlassSurface(
            level,
            tint: Color.black.opacity(blackTintOpacity),
            in: Capsule(style: .continuous),
            lightweight: lightweight
        )
    }

    /// 暗色液态玻璃圆形按钮（与顶栏圆形按钮同款通透暗色玻璃）
    func iconStudioDarkGlassCircle(
        level: LiquidGlassLevel = .prominent,
        blackTintOpacity: Double = 0.18,
        lightweight: Bool = false
    ) -> some View {
        self.liquidGlassSurface(
            level,
            tint: Color.black.opacity(blackTintOpacity),
            in: Circle(),
            lightweight: lightweight
        )
    }

    /// 暗色液态玻璃控制胶囊（与顶部 Tabs 底轨同材质，不再使用平面假灰底）
    func iconStudioDarkControlCapsule(fillOpacity: Double = 0.18) -> some View {
        let _ = fillOpacity
        return self.liquidGlassSurface(
            .prominent,
            tint: Color.black.opacity(0.18),
            in: Capsule(style: .continuous)
        )
    }

    /// 暗色液态玻璃控制圆钮
    func iconStudioDarkControlCircle(fillOpacity: Double = 0.18) -> some View {
        let _ = fillOpacity
        return self.liquidGlassSurface(
            .prominent,
            tint: Color.black.opacity(0.18),
            in: Circle()
        )
    }

    /// 暗色液态玻璃搜索框胶囊（略沉半档方便输入，同属原生 Liquid Glass 材质）
    func iconStudioDarkInputCapsule(tint: Color) -> some View {
        let _ = tint
        let shape = Capsule(style: .continuous)
        return self
            .liquidGlassSurface(.regular, tint: Color.black.opacity(0.26), in: shape)
            .overlay(
                shape
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.7)
                    .allowsHitTesting(false)
            )
    }

    /// 自适应暗色液态玻璃点缀胶囊 / 圆角块（主操作按钮专用：原生 Liquid Glass + 暗调收敛氛围色 + 顶栏同款斜向亮边）
    func iconStudioAccentSurface(
        tint: Color,
        cornerRadius: CGFloat? = nil
    ) -> some View {
        let palette = IconStudioAdaptivePalette(tint: tint)
        return Group {
            if let cornerRadius {
                let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                self
                    .liquidGlassSurface(.max, tint: palette.darkAccentFill.opacity(0.62), in: shape)
                    .overlay(
                        shape
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.32), Color.white.opacity(0.08)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 0.8
                            )
                            .allowsHitTesting(false)
                    )
            } else {
                let shape = Capsule(style: .continuous)
                self
                    .liquidGlassSurface(.max, tint: palette.darkAccentFill.opacity(0.62), in: shape)
                    .overlay(
                        shape
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.34), Color.white.opacity(0.08)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 0.8
                            )
                            .allowsHitTesting(false)
                    )
            }
        }
    }

    /// 图标墙卡片 hover 专用轻量胶囊（高速滚动划过时不动态创建原生 .glassEffect()，保持 120fps）
    func iconStudioLightweightHoverAccentCapsule(tint: Color) -> some View {
        let shape = Capsule(style: .continuous)
        let palette = IconStudioAdaptivePalette(tint: tint)
        return self
            .background {
                ZStack {
                    shape.fill(Color(hex: "0C0F14").opacity(0.84))
                    shape.fill(palette.darkAccentFill.opacity(0.64))
                    shape.fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.10), Color.clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
            }
            .clipShape(shape)
            .overlay(
                shape
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.30), Color.white.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
                    .allowsHitTesting(false)
            )
    }
}

/// 专用于 `matchedGeometryEffect` 的原生暗色液态玻璃选中胶囊（与顶部 TopNavigationBar 选中「图标」胶囊 100% 同款）
struct IconStudioAccentCapsulePill: View {
    let tint: Color

    var body: some View {
        let shape = Capsule(style: .continuous)
        let _ = tint
        Color.clear
            .liquidGlassSurface(.max, tint: Color.black.opacity(0.18), in: shape)
            .overlay(
                shape
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.34),
                                Color.white.opacity(0.08)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
                    .allowsHitTesting(false)
            )
            .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
    }
}

private struct IconStudioAccentRoundedFill: View {
    let tint: Color
    let cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let _ = tint
        Color.clear
            .liquidGlassSurface(.max, tint: Color.black.opacity(0.18), in: shape)
            .overlay(
                shape
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.32),
                                Color.white.opacity(0.08)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
                    .allowsHitTesting(false)
            )
    }
}

/// 图标工坊共享的 Kingfisher 降采样处理器（Swift 6 主线程隔离，避免重复构造与全尺寸主线程解码）
@MainActor
enum IconStudioImageProcessors {
    static let wallTile = DownsamplingImageProcessor(size: CGSize(width: 224, height: 224))
    static let dockAndBatch = DownsamplingImageProcessor(size: CGSize(width: 128, height: 128))
}

// MARK: - 图标工坊主工作台（暗色液态玻璃 + 模糊取色氛围背景 + 内部滚动与渲染隔离优化）

struct IconStudioView: View {
    @ObservedObject var viewModel: IconStudioViewModel
    var isVisible: Bool = true
    var onOpenSettings: () -> Void

    @StateObject private var exploreAtmosphere = ExploreAtmosphereController(wallpaperMode: false)
    @Environment(\.mainTopBarContentPadding) private var topBarPadding

    @Namespace private var appFilterNamespace
    @Namespace private var sourceTabNamespace
    @State private var isEditingAliasPopover = false
    @State private var aliasDraftText = ""
    @State private var isStageDropTargeted = false

    private let txt = ArcTextColors(isLightMode: false)
    private var accentTint: Color { exploreAtmosphere.tint.primary }

    private let wallColumns = [
        GridItem(.adaptive(minimum: 112, maximum: 146), spacing: 10),
    ]

    var body: some View {
        ZStack {
            // 与壁纸/媒体/动漫/我的列表同构：暗色氛围背景延伸至顶部导航栏下方
            IconStudioAtmosphereBackground(tint: exploreAtmosphere.tint)

            Group {
                if viewModel.isBatchMode {
                    IconStudioBatchView(
                        viewModel: viewModel,
                        onOpenSettings: onOpenSettings
                    )
                    .transition(.opacity)
                } else {
                    mainStudioContent
                        .transition(.opacity)
                }
            }
            .padding(.top, topBarPadding)

            if let banner = viewModel.statusBannerMessage {
                VStack {
                    Spacer()
                    statusToastBanner(
                        message: banner,
                        isError: viewModel.statusBannerIsError,
                        isBusy: viewModel.isProgressBannerActive
                    )
                    .padding(.bottom, viewModel.isBatchMode ? 88 : 24)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(20)
            }
        }
        .environment(\.explorePageAtmosphereTint, exploreAtmosphere.tint)
        .environment(\.arcIsLightMode, false)
        .preferredColorScheme(.dark)
        .animation(AppFluidMotion.contentCrossfade, value: viewModel.isBatchMode)
        .animation(AppFluidMotion.contentCrossfade, value: viewModel.statusBannerMessage)
        .onAppear {
            if isVisible {
                viewModel.activateIfNeeded()
                syncAtmosphereToSelectedApp()
            }
        }
        .onChange(of: isVisible) { _, visible in
            if visible {
                viewModel.activateIfNeeded()
                syncAtmosphereToSelectedApp()
            } else {
                exploreAtmosphere.pause()
            }
        }
        .onChange(of: viewModel.selectedAppID) { _, _ in
            if isVisible {
                syncAtmosphereToSelectedApp()
            }
        }
        .onChange(of: viewModel.iconRevision) { _, _ in
            if isVisible {
                syncAtmosphereToSelectedApp()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if isVisible {
                viewModel.refreshAppManagementPermissionStatus(silent: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .iconStudioConfigurationDidChange)) { notification in
            viewModel.refreshQuotaSnapshot()
            if (notification.userInfo?["rescanApps"] as? Bool) == true {
                viewModel.refreshLocalApps()
            }
        }
    }

    // MARK: - 氛围取色同步

    private func syncAtmosphereToSelectedApp() {
        if let app = viewModel.selectedApp {
            let icon = viewModel.iconImage(for: app)
            exploreAtmosphere.updateFromNSImage(
                icon,
                key: "app:\(app.id):\(viewModel.iconRevision.uuidString)"
            )
            return
        }
        if let fallback = viewModel.dockApps.first ?? viewModel.allApps.first {
            let icon = viewModel.iconImage(for: fallback)
            exploreAtmosphere.updateFromNSImage(
                icon,
                key: "app:\(fallback.id):\(viewModel.iconRevision.uuidString)"
            )
        }
    }

    // MARK: - 主布局：暗色悬浮侧栏 + 固定上区与内部滚动图标墙

    private var mainStudioContent: some View {
        HStack(spacing: 14) {
            sidebarPanel
                .frame(width: 246)
                .padding(.leading, 14)
                .padding(.top, 8)
                .padding(.bottom, 14)

            mainColumn
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 左侧暗色玻璃侧栏（顶区固定 + 分割线 + 列表安全裁切渐隐）

    private var sidebarPanel: some View {
        VStack(spacing: 0) {
            // 搜索框 + 多选切换
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(txt.secondary.opacity(0.8))

                    TextField(t("iconStudio.searchAppsPlaceholder"), text: $viewModel.searchText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .foregroundStyle(txt.primary)

                    if !viewModel.searchText.isEmpty {
                        Button {
                            viewModel.searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.callout)
                                .foregroundStyle(txt.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .iconStudioDarkInputCapsule(tint: accentTint)

                Button {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                        viewModel.toggleMultiSelectMode()
                    }
                } label: {
                    Image(systemName: viewModel.isMultiSelectMode ? "checkmark.circle.fill" : "checkmark.circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(viewModel.isMultiSelectMode ? Color.white : txt.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                        .background {
                            if viewModel.isMultiSelectMode {
                                Circle()
                                    .fill(accentTint.opacity(0.32))
                                    .overlay(Circle().strokeBorder(accentTint.opacity(0.65), lineWidth: 0.8))
                            } else {
                                Circle()
                                    .fill(Color.black.opacity(0.34))
                                    .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.7))
                            }
                        }
                }
                .buttonStyle(.plain)
                .help(t("iconStudio.action.multiSelect"))
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)

            // 暗色分段筛选
            sidebarFilterControl
                .padding(.horizontal, 12)
                .padding(.top, 10)

            if viewModel.appFilter == .folders {
                Button {
                    viewModel.addFolderViaPanel()
                } label: {
                    Label(t("iconStudio.action.addFolder"), systemImage: "folder.badge.plus")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(txt.primary.opacity(0.92))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .iconStudioDarkControlCapsule(fillOpacity: 0.44)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }

            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(height: 0.5)
                .padding(.top, 10)

            if viewModel.isDiscoveringApps && viewModel.allApps.isEmpty {
                Spacer()
                ProgressView()
                    .controlSize(.regular)
                Spacer()
            } else if viewModel.filteredApps.isEmpty {
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: viewModel.appFilter == .folders ? "folder.badge.plus" : "magnifyingglass")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(txt.tertiary)
                    Text(t("iconStudio.empty.selectApp"))
                        .font(.caption)
                        .foregroundStyle(txt.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
                Spacer()
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 2) {
                        ForEach(viewModel.filteredApps) { app in
                            localAppRowView(for: app)
                        }
                    }
                    .padding(.top, 6)
                    .padding(.bottom, 12)
                }
                // 顶部和底部柔和淡出，避免最后一行在圆角边缘被硬切腰斩
                .mask {
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                            .frame(height: 6)
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 12)
                    }
                }
            }

            if viewModel.isMultiSelectMode {
                multiSelectFooterBar
            }
        }
        .iconStudioDarkPanel(
            cornerRadius: 20,
            tint: accentTint,
            fillOpacity: 0.66,
            shadowOpacity: 0.28,
            shadowRadius: 14,
            shadowY: 6
        )
    }

    private var sidebarFilterControl: some View {
        HStack(spacing: 2) {
            ForEach(IconAppListFilter.allCases) { filter in
                let isSelected = viewModel.appFilter == filter
                Button {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                        viewModel.appFilter = filter
                    }
                } label: {
                    Text(t(filter.titleKey))
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.white : txt.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .background {
                            if isSelected {
                                IconStudioAccentCapsulePill(tint: accentTint)
                                    .matchedGeometryEffect(id: "iconStudioSidebarFilter", in: appFilterNamespace)
                            }
                        }
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .iconStudioDarkGlassCapsule(level: .prominent, blackTintOpacity: 0.18)
    }

    @ViewBuilder
    private func localAppRowView(for app: LocalAppTarget) -> some View {
        let isSelected = viewModel.selectedAppID == app.id
        let isChecked = viewModel.multiSelectedAppIDs.contains(app.id)

        SidebarAppRowView(
            app: app,
            icon: viewModel.iconImage(for: app),
            isSelected: isSelected,
            isMultiSelectMode: viewModel.isMultiSelectMode,
            isChecked: isChecked,
            accentTint: accentTint,
            onTap: {
                if viewModel.isMultiSelectMode {
                    viewModel.toggleMultiSelectApp(app)
                } else {
                    viewModel.selectApp(app)
                }
            }
        )
        .equatable()
        .contextMenu {
            Button(t("iconStudio.menu.copyName")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(app.name, forType: .string)
            }
            Button(t("iconStudio.menu.copyPath")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(app.id, forType: .string)
            }
            Button(t("iconStudio.menu.revealFinder")) {
                NSWorkspace.shared.activateFileViewerSelecting([app.url])
            }
            Button(t("iconStudio.menu.editAlias")) {
                viewModel.selectApp(app)
                aliasDraftText = IconStudioAliasStore.shared.effectiveDisplayAlias(for: app) ?? ""
                isEditingAliasPopover = true
            }
            if app.hasCustomIcon && app.writeCapability != .sipProtected {
                Divider()
                Button(t("iconStudio.action.restoreDefault")) {
                    viewModel.restoreDefaultIcon(for: app)
                }
            }
            if app.isFolder {
                Divider()
                Button(t("iconStudio.menu.removeFolder"), role: .destructive) {
                    viewModel.removeTrackedFolder(app)
                }
            }
        }
    }

    private var multiSelectFooterBar: some View {
        HStack(spacing: 8) {
            Button {
                viewModel.selectAllDockAppsForMultiSelect()
            } label: {
                Text(t("iconStudio.action.selectAllDock"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(txt.primary.opacity(0.9))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .iconStudioDarkControlCapsule(fillOpacity: 0.44)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            Button {
                viewModel.enterBatchMode()
            } label: {
                Text(String(format: t("iconStudio.action.batchSelected"), viewModel.multiSelectedAppIDs.count))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .iconStudioAccentSurface(tint: accentTint)
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(viewModel.multiSelectedAppIDs.isEmpty)
            .opacity(viewModel.multiSelectedAppIDs.isEmpty ? 0.45 : 1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 0.5)
        }
    }

    // MARK: - 右侧主列（顶部区域固定，底部图标墙面板内部滚动）

    private var mainColumn: some View {
        VStack(spacing: 0) {
            toolbarRow

            if viewModel.needsAppManagementBanner {
                appManagementPermissionBanner
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            VStack(alignment: .leading, spacing: 12) {
                IconStudioDockPreviewBar(
                    viewModel: viewModel,
                    isBatchPreviewMode: false,
                    onOpenSettings: onOpenSettings
                )

                if let app = viewModel.selectedApp {
                    selectedAppHeader(app)
                    sourceAndStyleBar(app)
                    stageBodyContent(app)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    emptyHint(t("iconStudio.empty.selectApp"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .onDrop(of: [.fileURL, .image], isTargeted: $isStageDropTargeted) { providers in
                handleStageDrop(providers: providers)
            }
            .overlay {
                if isStageDropTargeted {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(accentTint.opacity(0.85), lineWidth: 2)
                        .background(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .fill(accentTint.opacity(0.08))
                        )
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(AppFluidMotion.contentCrossfade, value: viewModel.needsAppManagementBanner)
    }

    // MARK: - 顶部暗色液态玻璃工具栏行

    private var toolbarRow: some View {
        HStack(spacing: 10) {
            Text(t("settings.iconStudio"))
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(txt.primary)
                .lineLimit(1)

            Button(action: onOpenSettings) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(quotaDotColor)
                        .frame(width: 6, height: 6)
                    Text(quotaBadgeText)
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(txt.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .iconStudioDarkControlCapsule(fillOpacity: 0.44)
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .help(t("iconStudio.dockPreview.openApiSettings"))

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                if !viewModel.outdatedRecords.isEmpty {
                    Button {
                        viewModel.restoreAllOutdatedIcons()
                    } label: {
                        Label(
                            String(format: t("iconStudio.action.restoreOutdated"), viewModel.outdatedRecords.count),
                            systemImage: "arrow.uturn.backward.circle"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.orange)
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .iconStudioAccentSurface(tint: .orange)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    viewModel.triggerManualDockRefresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(txt.primary.opacity(0.92))
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                        .iconStudioDarkGlassCircle(level: .prominent, blackTintOpacity: 0.18)
                }
                .buttonStyle(.plain)
                .help(t("iconStudio.action.refreshDock"))

                Button(action: onOpenSettings) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(txt.primary.opacity(0.92))
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                        .iconStudioDarkGlassCircle(level: .prominent, blackTintOpacity: 0.18)
                }
                .buttonStyle(.plain)
                .help(t("iconStudio.dockPreview.openApiSettings"))

                Button {
                    viewModel.enterBatchMode()
                } label: {
                    Label(
                        viewModel.isMultiSelectMode && !viewModel.multiSelectedAppIDs.isEmpty
                            ? String(format: t("iconStudio.action.batchModeCount"), viewModel.multiSelectedAppIDs.count)
                            : t("iconStudio.action.batchMode"),
                        systemImage: "square.grid.2x2"
                    )
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .iconStudioAccentSurface(tint: accentTint)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            }
            .glassContainer(spacing: 8)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    // MARK: - App 管理（TCC）权限引导条

    private var appManagementPermissionBanner: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "app.badge.checkmark")
                .font(.title3)
                .foregroundStyle(.orange)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.orange.opacity(0.16)))

            VStack(alignment: .leading, spacing: 2) {
                Text(t("iconStudio.permission.appManagementTitle"))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(txt.primary)

                Text(t("iconStudio.permission.appManagementSubtitle"))
                    .font(.caption)
                    .foregroundStyle(txt.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                if viewModel.appManagementStatus == .notDetermined {
                    Button {
                        viewModel.requestAppManagementPermission()
                    } label: {
                        Label(t("iconStudio.permission.requestButton"), systemImage: "lock.open")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .iconStudioAccentSurface(tint: .orange)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    viewModel.openAppManagementSettings()
                } label: {
                    Label(t("iconStudio.permission.openSettingsButton"), systemImage: "gearshape")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(txt.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .iconStudioDarkControlCapsule(fillOpacity: 0.46)
                }
                .buttonStyle(.plain)

                Button {
                    viewModel.refreshAppManagementPermissionStatus(silent: false)
                } label: {
                    Text(t("iconStudio.permission.recheckButton"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(txt.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .iconStudioDarkControlCapsule(fillOpacity: 0.46)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .iconStudioDarkPanel(cornerRadius: 16, tint: .orange, fillOpacity: 0.70)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.8)
                .allowsHitTesting(false)
        )
    }

    // MARK: - 选中应用的头部信息卡（固定不随图标墙滚动，零 blur 开销）

    @ViewBuilder
    private func selectedAppHeader(_ app: LocalAppTarget) -> some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [accentTint.opacity(0.24), Color.clear],
                            center: .center,
                            startRadius: 4,
                            endRadius: 28
                        )
                    )
                    .frame(width: 54, height: 54)

                Image(nsImage: viewModel.iconImage(for: app))
                    .resizable()
                    .scaledToFit()
                    .frame(width: 46, height: 46)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(app.name)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(txt.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(spacing: 6) {
                    Text(app.displayPath)
                        .font(.caption)
                        .foregroundStyle(txt.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text("·")
                        .font(.caption)
                        .foregroundStyle(txt.tertiary)

                    capabilityMetadataLabel(for: app.writeCapability)
                        .fixedSize(horizontal: true, vertical: false)

                    if app.hasCustomIcon && app.writeCapability != .sipProtected {
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(txt.tertiary)

                        HStack(spacing: 4) {
                            Circle()
                                .fill(LiquidGlassColors.onlineGreen)
                                .frame(width: 5, height: 5)
                            Text(t("iconStudio.tag.customized"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(txt.secondary)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    Text("·")
                        .font(.caption)
                        .foregroundStyle(txt.tertiary)

                    Button {
                        aliasDraftText = viewModel.currentAlias ?? ""
                        isEditingAliasPopover = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(
                                viewModel.currentAlias.map { String(format: t("iconStudio.alias.label"), $0) }
                                    ?? t("iconStudio.alias.set")
                            )
                            Image(systemName: "pencil")
                                .font(.caption2)
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(txt.primary.opacity(0.84))
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.white.opacity(0.08))
                        )
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .popover(isPresented: $isEditingAliasPopover, arrowEdge: .bottom) {
                        aliasEditorPopover(for: app)
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                Button {
                    viewModel.openCreatorWithFilePicker()
                } label: {
                    Label(t("iconStudio.action.localCreator"), systemImage: "wand.and.stars")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(txt.primary.opacity(0.92))
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .iconStudioDarkControlCapsule(fillOpacity: 0.46)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)

                if app.writeCapability != .sipProtected {
                    Button {
                        viewModel.restoreDefaultIcon(for: app)
                    } label: {
                        Label(t("iconStudio.action.restoreDefault"), systemImage: "arrow.uturn.backward")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(txt.primary.opacity(0.92))
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .iconStudioDarkControlCapsule(fillOpacity: 0.46)
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(!app.hasCustomIcon || viewModel.isApplyingSingle)
                    .opacity((!app.hasCustomIcon || viewModel.isApplyingSingle) ? 0.42 : 1)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .iconStudioDarkPanel(cornerRadius: 18, tint: accentTint, fillOpacity: 0.64)
    }

    @ViewBuilder
    private func capabilityMetadataLabel(for capability: IconTargetWriteCapability) -> some View {
        let (icon, title): (String, String) = {
            switch capability {
            case .directWritable: return ("checkmark.circle", t("iconStudio.badge.direct"))
            case .requiresAdmin: return ("key", t("iconStudio.badge.admin"))
            case .sipProtected: return ("lock.fill", t("iconStudio.badge.sipProtected"))
            }
        }()

        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.caption2)
            Text(title)
                .font(.caption)
        }
        .foregroundStyle(txt.secondary)
    }

    private func aliasEditorPopover(for app: LocalAppTarget) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("iconStudio.alias.popoverTitle"))
                .font(.callout.weight(.semibold))
            Text(t("iconStudio.alias.popoverSubtitle"))
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(t("iconStudio.alias.placeholder"), text: $aliasDraftText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 240)
                .onSubmit {
                    viewModel.saveCustomAlias(aliasDraftText, for: app, refetchIfSelected: true)
                    isEditingAliasPopover = false
                }
            HStack {
                Button(t("iconStudio.alias.clear")) {
                    viewModel.saveCustomAlias("", for: app, refetchIfSelected: true)
                    isEditingAliasPopover = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
                Button(t("save")) {
                    viewModel.saveCustomAlias(aliasDraftText, for: app, refetchIfSelected: true)
                    isEditingAliasPopover = false
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
    }

    // MARK: - 来源分段与风格筛选（轻量暗色胶囊，零实时折射开销）

    private func sourceAndStyleBar(_ app: LocalAppTarget) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 3) {
                ForEach(IconStudioSourceTab.allCases) { tab in
                    if !(tab == .bundled && app.isFolder) {
                        let isSelected = viewModel.sourceTab == tab
                        Button {
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                                viewModel.sourceTab = tab
                            }
                        } label: {
                            Text(t(tab.titleKey))
                                .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? Color.white : txt.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .frame(height: 28)
                                .background {
                                    if isSelected {
                                        IconStudioAccentCapsulePill(tint: accentTint)
                                            .matchedGeometryEffect(id: "iconStudioSourceTab", in: sourceTabNamespace)
                                    }
                                }
                                .contentShape(Capsule(style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(3)
            .iconStudioDarkControlCapsule(fillOpacity: 0.50)
            .onChange(of: viewModel.sourceTab) { _, tab in
                if tab == .macOSIcons && viewModel.remoteIcons.isEmpty && viewModel.remoteErrorMessage == nil && !viewModel.isLoadingRemote {
                    viewModel.loadContextForSelectedApp(allowRemoteFetch: viewModel.autoFetchEnabled)
                }
            }

            Spacer(minLength: 8)

            if viewModel.sourceTab == .macOSIcons {
                HStack(spacing: 8) {
                    Menu {
                        ForEach(IconStyleFilter.allCases) { style in
                            Button {
                                viewModel.updateStyleFilter(style)
                            } label: {
                                HStack {
                                    Text(t(style.titleKey))
                                    if viewModel.styleFilter == style {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "line.3.horizontal.decrease.circle")
                                .font(.system(size: 12, weight: .semibold))
                            Text(t(viewModel.styleFilter.titleKey))
                                .font(.system(size: 12.5, weight: .semibold))
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(txt.secondary)
                        }
                        .foregroundStyle(txt.primary.opacity(0.92))
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .iconStudioDarkControlCapsule(fillOpacity: 0.50)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()

                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(txt.secondary.opacity(0.8))

                        TextField(t("iconStudio.queryPlaceholder"), text: $viewModel.customQueryText)
                            .textFieldStyle(.plain)
                            .font(.callout)
                            .foregroundStyle(txt.primary)
                            .onSubmit {
                                viewModel.fetchRemoteIconsForSelectedApp(
                                    customQuery: viewModel.customQueryText,
                                    forceRefresh: false
                                )
                            }

                        if !viewModel.customQueryText.isEmpty {
                            Button {
                                viewModel.customQueryText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.callout)
                                    .foregroundStyle(txt.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(minWidth: 160, idealWidth: 210, maxWidth: 250)
                    .frame(height: 34)
                    .iconStudioDarkInputCapsule(tint: accentTint)

                    Button {
                        viewModel.fetchRemoteIconsForSelectedApp(
                            customQuery: viewModel.customQueryText,
                            forceRefresh: true
                        )
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(txt.primary.opacity(0.92))
                            .frame(width: 34, height: 34)
                            .contentShape(Circle())
                            .iconStudioDarkControlCircle(fillOpacity: 0.50)
                    }
                    .buttonStyle(.plain)
                    .help(t("iconStudio.action.forceRefresh"))
                }
            }
        }
    }

    // MARK: - 右侧内部滚动内容面板

    @ViewBuilder
    private func stageBodyContent(_ app: LocalAppTarget) -> some View {
        switch viewModel.sourceTab {
        case .macOSIcons:
            macOSIconsGridContent(app)
        case .bundled:
            bundledIconsContent(app)
        case .favorites:
            favoritesGridContent(app)
        case .history:
            historyGridContent(app)
        case .localCreator:
            ScrollView(.vertical, showsIndicators: true) {
                IconStudioLocalCreatorView(viewModel: viewModel, selectedApp: app)
                    .padding(18)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .iconStudioDarkPanel(cornerRadius: 20, tint: accentTint, fillOpacity: 0.64)
        }
    }

    @ViewBuilder
    private func macOSIconsGridContent(_ app: LocalAppTarget) -> some View {
        if viewModel.isLoadingRemote {
            VStack(spacing: 12) {
                ProgressView()
                Text(t("iconStudio.loadingRemote"))
                    .font(.callout)
                    .foregroundStyle(txt.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .iconStudioDarkPanel(cornerRadius: 20, tint: accentTint, fillOpacity: 0.64)
        } else if let errorMsg = viewModel.remoteErrorMessage {
            let isKeyOrQuotaError = errorMsg == t("iconStudio.error.apiKeyMissing")
            remoteEmptyOrErrorCard(message: errorMsg, isMissingKey: isKeyOrQuotaError, app: app)
        } else if viewModel.remoteIcons.isEmpty {
            remoteEmptyOrErrorCard(message: t("iconStudio.empty.noRemoteResults"), isMissingKey: false, app: app)
        } else {
            scrollableWallPanel {
                HStack(spacing: 8) {
                    sourceHeader(label: "macosicons.com", count: viewModel.remoteIcons.count)
                    if viewModel.usedCacheForCurrentRemote {
                        Text(t("iconStudio.cacheHitBadge"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(txt.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color.white.opacity(0.08))
                            )
                    }
                    Spacer()
                }
            } gridContent: {
                ForEach(viewModel.remoteIcons) { candidate in
                    let key = "remote:\(candidate.id)"
                    let isFav = viewModel.isFavorite(candidate)
                    RemoteIconWallTile(
                        candidate: candidate,
                        isApplying: viewModel.applyingAssetKey == key,
                        isAnyApplying: viewModel.isApplyingSingle,
                        isSipProtected: app.writeCapability == .sipProtected,
                        isCurrent: viewModel.isCurrentAsset(key, for: app),
                        isFavorite: isFav,
                        accentTint: accentTint,
                        helpText: candidateHelpText(candidate, isSipProtected: app.writeCapability == .sipProtected),
                        onApply: { viewModel.applyRemoteCandidate(candidate, to: app, assetKey: key) },
                        onToggleFavorite: { viewModel.toggleFavorite(candidate) }
                    )
                    .equatable()
                    .contextMenu {
                        Button(t("iconStudio.action.apply")) {
                            viewModel.applyRemoteCandidate(candidate, to: app, assetKey: key)
                        }
                        .disabled(viewModel.isApplyingSingle || app.writeCapability == .sipProtected)

                        Button(isFav ? t("iconStudio.toast.unfavorited") : t("iconStudio.creator.saveFavorite")) {
                            viewModel.toggleFavorite(candidate)
                        }
                    }
                }
            }
        }
    }

    private func candidateHelpText(_ candidate: MacOSIconCandidate, isSipProtected: Bool) -> String {
        if isSipProtected {
            return t("iconStudio.badge.sipProtected")
        }
        var parts = [candidate.appName]
        if let credit = candidate.credit {
            parts.append("by \(credit)")
        }
        if candidate.downloads > 0 {
            parts.append("↓ \(candidate.formattedDownloads)")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func bundledIconsContent(_ app: LocalAppTarget) -> some View {
        if viewModel.bundledIconURLs.isEmpty {
            emptyHint(t("iconStudio.empty.noBundled"))
        } else {
            scrollableWallPanel {
                HStack {
                    sourceHeader(label: t("iconStudio.source.bundled"), count: viewModel.bundledIconURLs.count)
                    Spacer()
                }
            } gridContent: {
                ForEach(viewModel.bundledIconURLs, id: \.self) { url in
                    let key = "local:\(url.path)"
                    LocalIconWallTile(
                        url: url,
                        placeholderSystemName: "app.dashed",
                        isApplying: viewModel.applyingAssetKey == key,
                        isAnyApplying: viewModel.isApplyingSingle,
                        isSipProtected: app.writeCapability == .sipProtected,
                        isCurrent: viewModel.isCurrentAsset(key, for: app),
                        accentTint: accentTint,
                        helpText: url.lastPathComponent,
                        onApply: { viewModel.applyLocalFile(url, to: app, sourceLabel: "bundled", assetKey: key) }
                    )
                    .equatable()
                }
            }
        }
    }

    @ViewBuilder
    private func favoritesGridContent(_ app: LocalAppTarget) -> some View {
        if viewModel.favorites.isEmpty {
            emptyHint(t("iconStudio.empty.noFavorites"))
        } else {
            scrollableWallPanel {
                HStack {
                    sourceHeader(label: t("iconStudio.source.favorites"), count: viewModel.favorites.count)
                    Spacer()
                }
            } gridContent: {
                ForEach(viewModel.favorites) { fav in
                    let key = "fav:\(fav.id)"
                    FavoriteIconWallTile(
                        favorite: fav,
                        localFileURL: IconStudioPersistenceStore.shared.favoriteLocalFileURL(for: fav),
                        isApplying: viewModel.applyingAssetKey == key,
                        isAnyApplying: viewModel.isApplyingSingle,
                        isSipProtected: app.writeCapability == .sipProtected,
                        isCurrent: viewModel.isCurrentAsset(key, for: app),
                        accentTint: accentTint,
                        onApply: { viewModel.applyFavorite(fav) },
                        onRemove: { viewModel.removeFavorite(id: fav.id) }
                    )
                    .equatable()
                }
            }
        }
    }

    @ViewBuilder
    private func historyGridContent(_ app: LocalAppTarget) -> some View {
        let appHistory = viewModel.history(for: app)
        if appHistory.isEmpty {
            emptyHint(t("iconStudio.empty.noHistory"))
        } else {
            scrollableWallPanel {
                HStack {
                    sourceHeader(label: t("iconStudio.source.history"), count: appHistory.count)
                    Spacer()
                    Button {
                        viewModel.clearHistory(for: app)
                    } label: {
                        Text(t("iconStudio.action.clearHistory"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(txt.primary.opacity(0.9))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .iconStudioDarkControlCapsule(fillOpacity: 0.44)
                    }
                    .buttonStyle(.plain)
                }
            } gridContent: {
                ForEach(appHistory) { record in
                    let fileURL = IconStudioPersistenceStore.shared.historyImageURL(for: record)
                    let key = "history:\(record.id.uuidString)"
                    LocalIconWallTile(
                        url: fileURL,
                        placeholderSystemName: "clock.arrow.circlepath",
                        isApplying: viewModel.applyingAssetKey == key,
                        isAnyApplying: viewModel.isApplyingSingle,
                        isSipProtected: app.writeCapability == .sipProtected,
                        isCurrent: viewModel.isCurrentAsset(key, for: app),
                        accentTint: accentTint,
                        helpText: historyRecordHelpText(record),
                        onApply: { viewModel.applyHistoryRecord(record, to: app) }
                    )
                    .equatable()
                }
            }
        }
    }

    private func historyRecordHelpText(_ record: IconHistoryRecord) -> String {
        var parts = [record.appName]
        if let credit = record.credit, !credit.isEmpty {
            parts.append("by \(credit)")
        }
        parts.append(record.appliedAt.formatted(date: .abbreviated, time: .shortened))
        return parts.joined(separator: " · ")
    }

    /// 固定面板外框 + 固定顶栏 + 内部丝滑滚动 `LazyVGrid`
    private func scrollableWallPanel<Header: View, GridContent: View>(
        @ViewBuilder header: () -> Header,
        @ViewBuilder gridContent: () -> GridContent
    ) -> some View {
        VStack(spacing: 0) {
            header()
                .padding(.horizontal, 16)
                .padding(.top, 11)
                .padding(.bottom, 10)

            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(height: 0.5)

            ScrollView(.vertical, showsIndicators: true) {
                LazyVGrid(columns: wallColumns, spacing: 10) {
                    gridContent()
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .iconStudioDarkPanel(cornerRadius: 20, tint: accentTint, fillOpacity: 0.64)
    }

    private func sourceHeader(label: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(txt.secondary)
            Text("· \(count)")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(txt.tertiary)
        }
    }

    private func emptyHint(_ text: String) -> some View {
        VStack {
            Text(text)
                .font(.callout)
                .foregroundStyle(txt.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .iconStudioDarkPanel(cornerRadius: 20, tint: accentTint, fillOpacity: 0.64)
    }

    private func remoteEmptyOrErrorCard(message: String, isMissingKey: Bool, app: LocalAppTarget) -> some View {
        VStack(spacing: 14) {
            Image(systemName: isMissingKey ? "key.viewfinder" : "magnifyingglass")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(accentTint)
                .frame(width: 54, height: 54)
                .iconStudioDarkControlCircle(fillOpacity: 0.48)

            Text(message)
                .font(.body)
                .foregroundStyle(txt.primary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)

            HStack(spacing: 10) {
                Button {
                    viewModel.fetchRemoteIconsForSelectedApp(
                        customQuery: viewModel.customQueryText,
                        forceRefresh: true
                    )
                } label: {
                    Label(t("iconStudio.action.forceRefresh"), systemImage: "arrow.clockwise")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .iconStudioAccentSurface(tint: accentTint)
                }
                .buttonStyle(.plain)

                if isMissingKey {
                    Button(action: onOpenSettings) {
                        Text(t("iconStudio.action.configureApiKey"))
                            .font(.callout.weight(.medium))
                            .foregroundStyle(txt.primary)
                            .padding(.horizontal, 14)
                            .frame(height: 34)
                            .iconStudioDarkControlCapsule(fillOpacity: 0.48)
                    }
                    .buttonStyle(.plain)
                }

                if !app.isFolder {
                    Button {
                        viewModel.sourceTab = .bundled
                    } label: {
                        Text(t("iconStudio.action.useBundled"))
                            .font(.callout.weight(.medium))
                            .foregroundStyle(txt.primary)
                            .padding(.horizontal, 14)
                            .frame(height: 34)
                            .iconStudioDarkControlCapsule(fillOpacity: 0.48)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    viewModel.sourceTab = .localCreator
                } label: {
                    Text(t("iconStudio.action.localCreator"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(txt.primary)
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .iconStudioDarkControlCapsule(fillOpacity: 0.48)
                }
                .buttonStyle(.plain)
            }

            if !viewModel.pickSuggestions.isEmpty {
                VStack(alignment: .center, spacing: 8) {
                    Text(t("iconStudio.suggestions.title"))
                        .font(.caption)
                        .foregroundStyle(txt.secondary)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(viewModel.pickSuggestions) { suggestion in
                                Button {
                                    viewModel.customQueryText = suggestion.name
                                    viewModel.fetchRemoteIconsForSelectedApp(customQuery: suggestion.name)
                                } label: {
                                    HStack(spacing: 6) {
                                        if let url = suggestion.thumbnailURL {
                                            KFImage(url)
                                                .setProcessor(IconStudioImageProcessors.dockAndBatch)
                                                .resizable()
                                                .scaledToFit()
                                                .frame(width: 18, height: 18)
                                        }
                                        Text("\(suggestion.name) (\(suggestion.iconCount))")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(txt.primary)
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .iconStudioDarkControlCapsule(fillOpacity: 0.44)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
        .iconStudioDarkPanel(cornerRadius: 20, tint: accentTint, fillOpacity: 0.64)
    }

    // MARK: - 底部暗色液态玻璃 Toast

    private func statusToastBanner(message: String, isError: Bool, isBusy: Bool) -> some View {
        HStack(spacing: 10) {
            if isBusy {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(isError ? Color.orange : LiquidGlassColors.onlineGreen)
            }
            Text(message)
                .font(.callout.weight(.medium))
                .foregroundStyle(txt.primary)

            if viewModel.statusBannerNeedsAppManagement && isError && !isBusy {
                Button {
                    viewModel.openAppManagementSettings()
                } label: {
                    Text(t("iconStudio.permission.openSettingsButton"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.orange)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .iconStudioAccentSurface(tint: .orange)
                }
                .buttonStyle(.plain)
            }

            if viewModel.canUndoLastApply && !isError && !isBusy {
                Button {
                    viewModel.undoLastApply()
                } label: {
                    Text(t("iconStudio.action.undo"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(txt.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .iconStudioDarkControlCapsule(fillOpacity: 0.50)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .iconStudioDarkGlassCapsule(level: .prominent, blackTintOpacity: 0.22)
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8)
                .allowsHitTesting(false)
        )
        .shadow(color: Color.black.opacity(0.24), radius: 14, y: 6)
    }

    private var quotaBadgeText: String {
        let q = viewModel.quotaSnapshot
        if q.configuredKeyCount == 0 {
            return t("iconStudio.quota.unconfigured")
        }
        return "API \(q.remaining)/\(q.monthlyLimitTotal)"
    }

    private var quotaDotColor: Color {
        let q = viewModel.quotaSnapshot
        if q.configuredKeyCount == 0 {
            return LiquidGlassColors.accentCyan
        }
        if q.remaining == 0 {
            return .orange
        }
        return LiquidGlassColors.onlineGreen
    }

    private func handleStageDrop(providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let resolvedURL: URL?
                    if let data = item as? Data {
                        resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
                    } else {
                        resolvedURL = item as? URL
                    }
                    if let url = resolvedURL {
                        Task { @MainActor in
                            viewModel.loadCreatorImage(from: url, openTab: true)
                        }
                    }
                }
                return true
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    if let data, let img = NSImage(data: data) {
                        Task { @MainActor in
                            viewModel.loadCreatorImage(img, openTab: true)
                        }
                    }
                }
                return true
            }
        }
        return false
    }
}

// MARK: - 图标工坊暗色氛围背景（单层静态 Metal 合成，避免切应用 54 帧重光栅化）

private struct IconStudioAtmosphereBackground: View {
    let tint: ExploreAtmosphereTint

    @ObservedObject private var arcSettings = ArcBackgroundSettings.shared
    @ObservedObject private var videoWallpaperManager = VideoWallpaperManager.shared
    @ObservedObject private var wallpaperEngineBridge = WallpaperEngineXBridge.shared

    private var shouldUseLightweightEffects: Bool {
        (videoWallpaperManager.isVideoWallpaperActive && !videoWallpaperManager.isPaused) ||
        (wallpaperEngineBridge.isControllingExternalEngine && !wallpaperEngineBridge.isExternalPaused)
    }

    var body: some View {
        Group {
            if arcSettings.compactMode {
                arcSettings.compactBackground
            } else {
                ZStack {
                    ArcAtmosphereBackground(
                        tint: tint,
                        referenceImage: nil,
                        isLightMode: false,
                        dotGridOpacity: arcSettings.dotGridOpacity,
                        useNoise: true,
                        grainIntensity: arcSettings.exploreGrainIconStudio,
                        lightweight: shouldUseLightweightEffects
                    )

                    // 深炭压暗罩：把高饱和应用图标采样压成克制的暗色氛围微光
                    LinearGradient(
                        colors: [
                            Color(hex: "090B0F").opacity(0.48),
                            Color(hex: "090B0F").opacity(0.64),
                            Color(hex: "080A0D").opacity(0.78)
                        ],
                        startPoint: .topTrailing,
                        endPoint: .bottomLeading
                    )
                }
                // 合并为单张静态 Metal 纹理；不对此层做连续逐帧颜色动画，消除切应用时的全屏 GPU 重绘峰值
                .drawingGroup(opaque: true)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

// MARK: - 侧栏应用行（轻量暗色高亮，Equatable 跳过未变化行）

private struct SidebarAppRowView: View, @MainActor Equatable {
    let app: LocalAppTarget
    let icon: NSImage
    let isSelected: Bool
    let isMultiSelectMode: Bool
    let isChecked: Bool
    let accentTint: Color
    let onTap: () -> Void

    @State private var isHovered = false
    private let txt = ArcTextColors(isLightMode: false)

    @MainActor static func == (lhs: SidebarAppRowView, rhs: SidebarAppRowView) -> Bool {
        lhs.app == rhs.app
            && lhs.isSelected == rhs.isSelected
            && lhs.isMultiSelectMode == rhs.isMultiSelectMode
            && lhs.isChecked == rhs.isChecked
            && lhs.accentTint == rhs.accentTint
            && lhs.icon === rhs.icon
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                if isMultiSelectMode {
                    Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                        .font(.body)
                        .foregroundStyle(isChecked ? accentTint : txt.secondary)
                }

                Image(nsImage: icon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 24, height: 24)

                Text(app.name)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.white : txt.primary.opacity(0.88))
                    .lineLimit(1)

                Spacer(minLength: 4)

                if app.hasCustomIcon && app.writeCapability != .sipProtected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(isSelected ? Color.white.opacity(0.92) : LiquidGlassColors.onlineGreen)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background {
                if isSelected {
                    IconStudioAccentRoundedFill(tint: accentTint, cornerRadius: 10)
                } else if isHovered {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - 高性能图标墙卡片（图片层与悬停层彻底解耦，hover 不重算 KFImage）

private struct DownsampledRemoteIconImage: View, @MainActor Equatable {
    let url: URL

    @MainActor static func == (lhs: DownsampledRemoteIconImage, rhs: DownsampledRemoteIconImage) -> Bool {
        lhs.url == rhs.url
    }

    var body: some View {
        KFImage(url)
            .setProcessor(IconStudioImageProcessors.wallTile)
            .memoryCacheExpiration(.seconds(300))
            .diskCacheExpiration(.days(7))
            .placeholder {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(0.04))
            }
            .resizable()
            .scaledToFit()
    }
}

private struct EquatableLocalIconImage: View, @MainActor Equatable {
    let url: URL?
    let placeholderSystemName: String

    @MainActor static func == (lhs: EquatableLocalIconImage, rhs: EquatableLocalIconImage) -> Bool {
        lhs.url == rhs.url && lhs.placeholderSystemName == rhs.placeholderSystemName
    }

    var body: some View {
        IconStudioFileIconImage(url: url, maxPixel: 224, placeholderSystemName: placeholderSystemName)
    }
}

private struct RemoteIconWallTile: View, @MainActor Equatable {
    let candidate: MacOSIconCandidate
    let isApplying: Bool
    let isAnyApplying: Bool
    let isSipProtected: Bool
    let isCurrent: Bool
    let isFavorite: Bool
    let accentTint: Color
    let helpText: String
    let onApply: () -> Void
    let onToggleFavorite: () -> Void

    @MainActor static func == (lhs: RemoteIconWallTile, rhs: RemoteIconWallTile) -> Bool {
        lhs.candidate.id == rhs.candidate.id
            && lhs.candidate.lowResPngURL == rhs.candidate.lowResPngURL
            && lhs.isApplying == rhs.isApplying
            && lhs.isAnyApplying == rhs.isAnyApplying
            && lhs.isSipProtected == rhs.isSipProtected
            && lhs.isCurrent == rhs.isCurrent
            && lhs.isFavorite == rhs.isFavorite
            && lhs.accentTint == rhs.accentTint
    }

    var body: some View {
        IconWallTileShell(
            isApplying: isApplying,
            isAnyApplying: isAnyApplying,
            isSipProtected: isSipProtected,
            isCurrent: isCurrent,
            isFavorite: isFavorite,
            accentTint: accentTint,
            helpText: helpText,
            onApply: onApply,
            onToggleFavorite: onToggleFavorite
        ) {
            DownsampledRemoteIconImage(url: candidate.lowResPngURL)
                .equatable()
        }
    }
}

private struct LocalIconWallTile: View, @MainActor Equatable {
    let url: URL
    let placeholderSystemName: String
    let isApplying: Bool
    let isAnyApplying: Bool
    let isSipProtected: Bool
    let isCurrent: Bool
    let accentTint: Color
    let helpText: String
    let onApply: () -> Void

    @MainActor static func == (lhs: LocalIconWallTile, rhs: LocalIconWallTile) -> Bool {
        lhs.url == rhs.url
            && lhs.isApplying == rhs.isApplying
            && lhs.isAnyApplying == rhs.isAnyApplying
            && lhs.isSipProtected == rhs.isSipProtected
            && lhs.isCurrent == rhs.isCurrent
            && lhs.accentTint == rhs.accentTint
    }

    var body: some View {
        IconWallTileShell(
            isApplying: isApplying,
            isAnyApplying: isAnyApplying,
            isSipProtected: isSipProtected,
            isCurrent: isCurrent,
            accentTint: accentTint,
            helpText: helpText,
            onApply: onApply
        ) {
            EquatableLocalIconImage(url: url, placeholderSystemName: placeholderSystemName)
                .equatable()
        }
    }
}

private struct FavoriteIconWallTile: View, @MainActor Equatable {
    let favorite: FavoriteIconRecord
    let localFileURL: URL?
    let isApplying: Bool
    let isAnyApplying: Bool
    let isSipProtected: Bool
    let isCurrent: Bool
    let accentTint: Color
    let onApply: () -> Void
    let onRemove: () -> Void

    @MainActor static func == (lhs: FavoriteIconWallTile, rhs: FavoriteIconWallTile) -> Bool {
        lhs.favorite.id == rhs.favorite.id
            && lhs.favorite.lowResPngURL == rhs.favorite.lowResPngURL
            && lhs.localFileURL == rhs.localFileURL
            && lhs.isApplying == rhs.isApplying
            && lhs.isAnyApplying == rhs.isAnyApplying
            && lhs.isSipProtected == rhs.isSipProtected
            && lhs.isCurrent == rhs.isCurrent
            && lhs.accentTint == rhs.accentTint
    }

    var body: some View {
        IconWallTileShell(
            isApplying: isApplying,
            isAnyApplying: isAnyApplying,
            isSipProtected: isSipProtected,
            isCurrent: isCurrent,
            accentTint: accentTint,
            helpText: favorite.appName,
            onApply: onApply,
            onRemove: onRemove
        ) {
            if let url = favorite.lowResPngURL {
                DownsampledRemoteIconImage(url: url)
                    .equatable()
            } else {
                EquatableLocalIconImage(url: localFileURL, placeholderSystemName: "heart")
                    .equatable()
            }
        }
    }
}

/// 轻量图标卡片壳：滚动划过时不动态创建原生 `.glassEffect()`、不重绘图标本体，保持满帧丝滑。
private struct IconWallTileShell<ActionContent: View>: View {
    let isApplying: Bool
    let isAnyApplying: Bool
    let isSipProtected: Bool
    let isCurrent: Bool
    var isFavorite: Bool = false
    let accentTint: Color
    let helpText: String
    let onApply: () -> Void
    var onToggleFavorite: (() -> Void)? = nil
    var onRemove: (() -> Void)? = nil
    @ViewBuilder let iconContent: () -> ActionContent

    @State private var isHovered = false

    var body: some View {
        let palette = IconStudioAdaptivePalette(tint: accentTint)
        ZStack(alignment: .bottom) {
            if isCurrent || isHovered || isApplying {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isCurrent ? palette.darkAccentFill.opacity(0.45) : Color.white.opacity(0.07))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(
                                isCurrent ? palette.accentBorder.opacity(0.65) : Color.white.opacity(0.16),
                                lineWidth: isCurrent ? 1.1 : 0.7
                            )
                    )
                    .allowsHitTesting(false)
            }

            iconContent()
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .padding(10)

            if isHovered || isApplying {
                Button(action: onApply) {
                    HStack(spacing: 5) {
                        if isApplying {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "checkmark")
                                .font(.caption2.weight(.bold))
                        }
                        Text(isApplying ? t("iconStudio.action.applying") : t("iconStudio.action.apply"))
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .iconStudioLightweightHoverAccentCapsule(tint: accentTint)
                }
                .buttonStyle(.plain)
                .disabled(isAnyApplying || isSipProtected)
                .padding(.bottom, 9)
            }

            if let onToggleFavorite, isHovered || isFavorite {
                Button(action: onToggleFavorite) {
                    Image(systemName: isFavorite ? "heart.fill" : "heart")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isFavorite ? LiquidGlassColors.primaryPink : Color.white.opacity(0.86))
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(Color(hex: "101318").opacity(0.82))
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6))
                        )
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(7)
            }

            if let onRemove, isHovered {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.86))
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(Color(hex: "101318").opacity(0.82))
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6))
                        )
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(7)
            }

            if isCurrent && !isHovered && !isApplying {
                Capsule(style: .continuous)
                    .fill(palette.accentBorder)
                    .frame(width: 18, height: 3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 4)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .help(helpText)
    }
}
