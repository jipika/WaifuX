import AppKit
import Kingfisher
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 工坊内容区的轻量控件。窗口顶栏沿用所有列表页的公共样式。

extension View {
    func iconStudioControl<S: InsettableShape>(in shape: S, filled: Bool = false) -> some View {
        background(Color.primary.opacity(filled ? 0.055 : 0.015), in: shape)
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.105), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
    }

    func iconStudioAccentSurface(tint: Color) -> some View {
        background(tint.gradient, in: Capsule())
    }
}

/// 跟随系统主色调（含亮黄等高亮度强调色），常规主色用白字、极亮主色切黑字以保证对比度。
struct IconStudioAccentForeground: ShapeStyle {
    let tint: Color

    func resolve(in environment: EnvironmentValues) -> Color {
        let rgb = tint.resolve(in: environment)
        let luminance = 0.2126 * rgb.linearRed + 0.7152 * rgb.linearGreen + 0.0722 * rgb.linearBlue
        return luminance > 0.55 ? .black : .white
    }
}

/// 图标工坊共享的 Kingfisher 降采样处理器（Swift 6 主线程隔离，避免重复构造与全尺寸主线程解码）
@MainActor
enum IconStudioImageProcessors {
    static let wallTile = DownsamplingImageProcessor(size: CGSize(width: 224, height: 224))
    static let dockAndBatch = DownsamplingImageProcessor(size: CGSize(width: 128, height: 128))
}

// MARK: - 图标工坊主工作台

struct IconStudioView: View {
    @ObservedObject var viewModel: IconStudioViewModel
    var isVisible: Bool = true
    var onOpenSettings: () -> Void

    @Environment(\.mainTopBarContentPadding) private var topBarPadding
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Namespace private var appFilterNamespace
    @Namespace private var sourceTabNamespace
    @StateObject private var atmosphere = ExploreAtmosphereController(wallpaperMode: false)
    @State private var trial = StudioDockTrial()
    @State private var showsPermission = false
    @State private var isEditingAliasPopover = false
    @State private var aliasDraftText = ""
    @State private var isStageDropTargeted = false

    @Environment(\.arcIsLightMode) private var isLightMode
    private var txt: ArcTextColors { ArcTextColors(isLightMode: isLightMode) }
    private var accentTint: Color { .accentColor }
    private var sidebarColor: Color { isLightMode ? Color(hex: "EDF4FC") : Color(hex: "242830") }

    private var atmosphereIcon: NSImage? {
        guard isVisible, let app = viewModel.selectedApp ?? viewModel.dockApps.first ?? viewModel.allApps.first else { return nil }
        return viewModel.iconImage(for: app)
    }

    private let wallColumns = [
        GridItem(.adaptive(minimum: 112, maximum: 146), spacing: 10),
    ]

    var body: some View {
        let icon = atmosphereIcon
        ZStack {
            if isVisible {
                IconStudioAtmosphereBackground(tint: atmosphere.tint, referenceImage: atmosphere.referenceImage)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            Group {
                if viewModel.isBatchMode {
                    IconStudioBatchView(
                        viewModel: viewModel,
                        isVisible: isVisible
                    )
                    .transition(.opacity)
                } else {
                    mainStudioContent
                        .transition(.opacity)
                }
            }
            .padding(.top, topBarPadding)
        }
        .animation(reduceMotion ? nil : AppFluidMotion.contentCrossfade, value: viewModel.isBatchMode)
        .overlay(alignment: .bottom) {
            // 进度文案更新不应反复触发进场，也不能给下层图标墙附加动画。
            ZStack {
                if let banner = viewModel.statusBannerMessage {
                    statusToastBanner(
                        message: banner,
                        isError: viewModel.statusBannerIsError,
                        isBusy: viewModel.isProgressBannerActive
                    )
                    .padding(.bottom, viewModel.isBatchMode ? 88 : 24)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : AppFluidMotion.contentCrossfade, value: viewModel.statusBannerMessage != nil)
        }
        .environment(\.colorScheme, isLightMode ? .light : .dark)
        .onChange(of: isVisible, initial: true) { _, visible in
            if visible { viewModel.activateIfNeeded() }
            else { trial.reset() }
        }
        // 只响应当前图标本身的替换，不让其它行的异步加载、图库悬停反复取色。
        .onChange(of: icon.map(ObjectIdentifier.init), initial: true) { _, _ in
            if isVisible { updateAtmosphere(icon) }
            else { atmosphere.clearMemory() }
        }
        .onChange(of: viewModel.selectedAppID) { trial.reset(); showsPermission = false }
        .onChange(of: viewModel.sourceTab) { trial.reset() }
        .onChange(of: viewModel.isBatchMode) { trial.reset() }
        .onChange(of: viewModel.isApplyingSingle) { trial.reset() }
        .onDisappear { trial.reset() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            trial.reset()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if isVisible {
                viewModel.refreshAppManagementPermissionStatus(silent: true)
                if atmosphere.referenceImage == nil { updateAtmosphere(icon) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .iconStudioConfigurationDidChange)) { notification in
            viewModel.refreshQuotaSnapshot()
            if (notification.userInfo?["rescanApps"] as? Bool) == true {
                viewModel.refreshLocalApps()
            }
        }
    }

    private func updateAtmosphere(_ icon: NSImage?) {
        guard let icon else { atmosphere.resetToFallback(); return }
        atmosphere.updateFromNSImage(icon, key: "icon:\(ObjectIdentifier(icon))")
    }

    // MARK: - 固定侧栏与独立滚动的图标库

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

    // MARK: - 应用侧栏（顶区固定 + 分割线 + 列表安全裁切渐隐）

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
                .iconStudioControl(in: Capsule(), filled: true)

                Button {
                    viewModel.toggleMultiSelectMode()
                } label: {
                    Image(systemName: viewModel.isMultiSelectMode ? "checkmark.circle.fill" : "checkmark.circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(viewModel.isMultiSelectMode ? AnyShapeStyle(IconStudioAccentForeground(tint: accentTint)) : AnyShapeStyle(txt.secondary))
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                        .background(viewModel.isMultiSelectMode ? accentTint : Color.clear, in: Circle())
                        .animation(reduceMotion ? nil : AppFluidMotion.hoverEase, value: viewModel.isMultiSelectMode)
                }
                .buttonStyle(.plain)
                .help(t("iconStudio.action.multiSelect"))
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)

            // 分段筛选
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
                        .iconStudioControl(in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }

            Rectangle()
                .fill(txt.border)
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
        .background(sidebarColor)
        .clipShape(.rect(cornerRadius: 19))
    }

    private var sidebarFilterControl: some View {
        HStack(spacing: 2) {
            ForEach(IconAppListFilter.allCases) { filter in
                let isSelected = viewModel.appFilter == filter
                Button {
                    if !isSelected { viewModel.appFilter = filter }
                } label: {
                    Text(t(filter.titleKey))
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? accentTint : txt.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .background {
                            if isSelected {
                                Capsule().fill(txt.surfaceFill)
                                    .shadow(color: .black.opacity(0.09), radius: 2, y: 1)
                                    .matchedGeometryEffect(id: "iconStudioSidebarFilter", in: appFilterNamespace)
                            }
                        }
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .help(t(filter.titleKey))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(txt.controlFill.opacity(0.55), in: Capsule())
        .animation(reduceMotion ? nil : AppFluidMotion.interactiveSpring, value: viewModel.appFilter)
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
                    .iconStudioControl(in: Capsule())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            Button {
                viewModel.enterBatchMode()
            } label: {
                Text(String(format: t("iconStudio.action.batchSelected"), viewModel.multiSelectedAppIDs.count))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(IconStudioAccentForeground(tint: accentTint))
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
                .fill(txt.controlFill)
                .frame(height: 0.5)
        }
    }

    // MARK: - 右侧主列（顶部区域固定，底部图标墙面板内部滚动）

    private var mainColumn: some View {
        VStack(spacing: 0) {
            toolbarRow

            VStack(alignment: .leading, spacing: 0) {
                IconStudioDockPreviewBar(
                    viewModel: viewModel,
                    isVisible: isVisible,
                    trial: isVisible ? trial : nil
                )

                if let app = viewModel.selectedApp {
                    selectedAppHeader(app)
                        .animation(reduceMotion ? nil : AppFluidMotion.contentCrossfade, value: viewModel.needsAppManagementBanner)
                    sourceAndStyleBar(app)
                    stageBodyContent(app)
                        .id(app.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    if viewModel.needsAppManagementBanner {
                        permissionButton.padding(.top, 12)
                    }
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
    }

    // MARK: - 标题与工具栏

    private var toolbarRow: some View {
        HStack(spacing: 10) {
            Text(t("settings.iconStudio"))
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(txt.primary)
                .lineLimit(1)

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
                        .foregroundStyle(txt.primary)
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .iconStudioControl(in: Capsule())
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
                        .iconStudioControl(in: Circle())
                }
                .buttonStyle(.plain)
                .help(t("iconStudio.action.refreshDock"))
                .accessibilityLabel(t("iconStudio.action.refreshDock"))

                Button(action: onOpenSettings) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(txt.primary.opacity(0.92))
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                        .iconStudioControl(in: Circle())
                }
                .buttonStyle(.plain)
                .help(t("iconStudio.dockPreview.openApiSettings") + " · " + quotaBadgeText)
                .accessibilityLabel(t("iconStudio.dockPreview.openApiSettings"))
                .accessibilityValue(quotaBadgeText)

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
                    .foregroundStyle(IconStudioAccentForeground(tint: accentTint))
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .iconStudioAccentSurface(tint: accentTint)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    // MARK: - App 管理权限（保留申请、系统设置和重检）

    private var permissionButton: some View {
        Button { showsPermission.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "lock").foregroundStyle(.orange)
                Text(t("iconStudio.permission.requestButton"))
            }
        }
        .buttonStyle(.plain)
        .help(t("iconStudio.permission.appManagementTitle"))
        .popover(isPresented: $showsPermission, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Label(t("iconStudio.permission.appManagementTitle"), systemImage: "lock.shield")
                    .font(.headline)
                Text(t("iconStudio.permission.appManagementSubtitle"))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if viewModel.appManagementStatus == .notDetermined {
                    Button(t("iconStudio.permission.requestButton")) {
                        showsPermission = false
                        viewModel.requestAppManagementPermission()
                    }
                    .buttonStyle(.borderedProminent)
                }
                HStack {
                    Button(t("iconStudio.permission.openSettingsButton")) {
                        showsPermission = false
                        viewModel.openAppManagementSettings()
                    }
                    Button(t("iconStudio.permission.recheckButton")) {
                        showsPermission = false
                        viewModel.refreshAppManagementPermissionStatus(silent: false)
                    }
                }
                .buttonStyle(.bordered)
            }
            .frame(width: 340, alignment: .leading)
            .padding(18)
        }
    }

    private func selectedAppHeader(_ app: LocalAppTarget) -> some View {
        HStack(spacing: 12) {
            Image(nsImage: viewModel.iconImage(for: app))
                .resizable().scaledToFit()
                .frame(width: 54, height: 54)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(app.name)
                        .font(.title3.bold())
                        .lineLimit(1)
                        .help(app.name)
                    if app.hasCustomIcon && app.writeCapability != .sipProtected {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(t("iconStudio.tag.customized"))
                            .font(.caption).foregroundStyle(txt.secondary)
                    }
                    if app.writeCapability == .sipProtected ||
                        (app.writeCapability == .requiresAdmin && !viewModel.needsAppManagementBanner) {
                        capabilityMetadataLabel(for: app.writeCapability)
                    }
                }
                HStack(spacing: 6) {
                    Text(app.displayPath)
                        .lineLimit(1).truncationMode(.middle)
                        .help(app.displayPath)
                    Button {
                        aliasDraftText = viewModel.currentAlias ?? ""
                        isEditingAliasPopover = true
                    } label: {
                        Image(systemName: "pencil").frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(t("iconStudio.alias.set"))
                    .help(viewModel.currentAlias.map { String(format: t("iconStudio.alias.label"), $0) }
                          ?? t("iconStudio.alias.set"))
                    .popover(isPresented: $isEditingAliasPopover, arrowEdge: .bottom) {
                        aliasEditorPopover(for: app)
                    }
                }
                .font(.callout).foregroundStyle(txt.secondary)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 16) {
                if viewModel.needsAppManagementBanner && !app.isFolder && app.writeCapability != .sipProtected {
                    permissionButton
                    Divider().frame(height: 16)
                }
                Button { viewModel.openCreatorWithFilePicker() } label: {
                    Label(t("iconStudio.action.localCreator"), systemImage: "wand.and.stars")
                }
                .help(t("iconStudio.action.localCreator"))
                if app.writeCapability != .sipProtected {
                    Divider().frame(height: 16)
                    Button { viewModel.restoreDefaultIcon(for: app) } label: {
                        Label(t("iconStudio.action.restoreDefault"), systemImage: "arrow.uturn.backward")
                    }
                    .disabled(!app.hasCustomIcon || viewModel.isApplyingSingle)
                    .help(t("iconStudio.action.restoreDefault"))
                }
            }
            .font(.callout.weight(.medium))
            .buttonStyle(.plain)
            .lineLimit(1)
            .layoutPriority(1)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 4)
        .overlay(alignment: .bottom) { Divider() }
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

    // MARK: - 来源标签和搜索。窄窗口或长译文下把搜索移到下一行。

    private func sourceAndStyleBar(_ app: LocalAppTarget) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                sourceTabs(app).fixedSize()
                Spacer(minLength: 0)
                if viewModel.sourceTab == .macOSIcons { remoteSearch }
            }
            VStack(alignment: .leading, spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) { sourceTabs(app) }
                if viewModel.sourceTab == .macOSIcons { remoteSearch }
            }
            .padding(.bottom, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Divider() }
        .onChange(of: viewModel.sourceTab) { _, tab in
            if tab == .macOSIcons && viewModel.remoteIcons.isEmpty && viewModel.remoteErrorMessage == nil && !viewModel.isLoadingRemote {
                viewModel.loadContextForSelectedApp(allowRemoteFetch: viewModel.autoFetchEnabled)
            }
        }
    }

    private func sourceTabs(_ app: LocalAppTarget) -> some View {
        HStack(spacing: 22) {
            ForEach(IconStudioSourceTab.allCases.filter { !app.isFolder || $0 != .bundled }) { tab in
                let selected = viewModel.sourceTab == tab
                Button {
                    if !selected { viewModel.sourceTab = tab }
                } label: {
                    Text(t(tab.titleKey))
                        .font(.system(size: 14, weight: selected ? .bold : .medium))
                        .foregroundStyle(selected ? txt.primary : txt.secondary)
                        .frame(height: 46)
                        .padding(.horizontal, 3)
                        .contentShape(Rectangle())
                        .overlay(alignment: .bottom) {
                            if selected {
                                Capsule().fill(accentTint).frame(height: 3)
                                    .matchedGeometryEffect(id: "iconStudioSourceTab", in: sourceTabNamespace)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .animation(reduceMotion ? nil : AppFluidMotion.interactiveSpring, value: viewModel.sourceTab)
    }

    private var remoteSearch: some View {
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
            .frame(minWidth: 120, idealWidth: 190, maxWidth: 240)
            .frame(height: 34)
            .iconStudioControl(in: Capsule(), filled: true)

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
            }
            .buttonStyle(.plain)
            .help(refreshDetails)
            .accessibilityLabel(t("iconStudio.action.forceRefresh"))
        }
    }

    private var refreshDetails: String {
        var details = [t("iconStudio.action.forceRefresh"), "macosicons.com · \(viewModel.remoteIcons.count)"]
        if viewModel.usedCacheForCurrentRemote { details.append(t("iconStudio.cacheHitBadge")) }
        return details.joined(separator: "\n")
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
        } else if let errorMsg = viewModel.remoteErrorMessage {
            let isKeyOrQuotaError = errorMsg == t("iconStudio.error.apiKeyMissing")
            remoteEmptyOrErrorCard(message: errorMsg, isMissingKey: isKeyOrQuotaError, app: app)
        } else if viewModel.remoteIcons.isEmpty {
            remoteEmptyOrErrorCard(message: t("iconStudio.empty.noRemoteResults"), isMissingKey: false, app: app)
        } else {
            scrollableWallPanel {
                EmptyView()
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
                    .modifier(StudioTryOn(trial: trial, appID: app.id))
                    .id(candidate)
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
                    .modifier(StudioTryOn(trial: trial, appID: app.id))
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
                    .modifier(StudioTryOn(trial: trial, appID: app.id))
                    .id(fav)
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
                            .iconStudioControl(in: Capsule())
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
                    .modifier(StudioTryOn(trial: trial, appID: app.id))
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

    /// 图标直接排列在中性画布上，保留历史等本地来源的操作行。
    private func scrollableWallPanel<Header: View, GridContent: View>(
        @ViewBuilder header: () -> Header,
        @ViewBuilder gridContent: () -> GridContent
    ) -> some View {
        VStack(spacing: 0) {
            if Header.self != EmptyView.self {
                header().padding(.vertical, 8).padding(.horizontal, 4)
            }
            ScrollView(.vertical, showsIndicators: true) {
                LazyVGrid(columns: wallColumns, spacing: 10) {
                    gridContent()
                }
                .padding(.horizontal, 6)
                .padding(.top, 18)
                .padding(.bottom, 16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
    }

    private func remoteEmptyOrErrorCard(message: String, isMissingKey: Bool, app: LocalAppTarget) -> some View {
        ViewThatFits(in: .vertical) {
            remoteRecoveryActions(message: message, isMissingKey: isMissingKey, app: app)
            ScrollView {
                remoteRecoveryActions(message: message, isMissingKey: isMissingKey, app: app)
                    .padding(.vertical, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func remoteRecoveryActions(message: String, isMissingKey: Bool, app: LocalAppTarget) -> some View {
        VStack(spacing: 14) {
            Image(systemName: isMissingKey ? "key.viewfinder" : "magnifyingglass")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(accentTint)
                .frame(width: 54, height: 54)
                .iconStudioControl(in: Circle())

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
                        .foregroundStyle(IconStudioAccentForeground(tint: accentTint))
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
                            .iconStudioControl(in: Capsule())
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
                            .iconStudioControl(in: Capsule())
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
                        .iconStudioControl(in: Capsule())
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
                                    .iconStudioControl(in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
    }

    // MARK: - 操作反馈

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
                        .foregroundStyle(txt.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .iconStudioControl(in: Capsule())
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
                        .iconStudioControl(in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(txt.border, lineWidth: 0.75).allowsHitTesting(false))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
    }

    private var quotaBadgeText: String {
        let q = viewModel.quotaSnapshot
        if q.configuredKeyCount == 0 {
            return t("iconStudio.quota.unconfigured")
        }
        return "API \(q.remaining)/\(q.monthlyLimitTotal)"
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

// MARK: - 与静态、动态列表共用的氛围背景。只模糊取色底图，不影响预览和图标。

private struct IconStudioAtmosphereBackground: View {
    let tint: ExploreAtmosphereTint
    let referenceImage: NSImage?

    @ObservedObject private var settings = ArcBackgroundSettings.shared
    @ObservedObject private var video = VideoWallpaperManager.shared
    @ObservedObject private var engine = WallpaperEngineXBridge.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if settings.compactMode {
            settings.compactBackground
        } else {
            let light = settings.isLightMode
            let lightweight = reduceTransparency || (video.isVideoWallpaperActive && !video.isPaused)
                || (engine.isControllingExternalEngine && !engine.isExternalPaused)
            ArcAtmosphereBackground(
                tint: tint,
                referenceImage: lightweight ? nil : referenceImage,
                isLightMode: light,
                dotGridOpacity: settings.dotGridOpacity,
                useNoise: true,
                grainIntensity: settings.exploreGrainIconStudio,
                lightweight: lightweight
            )
            .overlay(light ? Color(hex: "FCFDFF").opacity(0.46) : Color(hex: "191B20").opacity(0.56))
            .drawingGroup(opaque: true)
            .transaction { $0.animation = nil }
        }
    }
}

// MARK: - 侧栏应用行

private struct SidebarAppRowView: View, @MainActor Equatable {
    let app: LocalAppTarget
    let icon: NSImage
    let isSelected: Bool
    let isMultiSelectMode: Bool
    let isChecked: Bool
    let accentTint: Color
    let onTap: () -> Void

    @State private var isHovered = false
    @Environment(\.arcIsLightMode) private var isLightMode
    private var txt: ArcTextColors { ArcTextColors(isLightMode: isLightMode) }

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
                    .foregroundStyle(txt.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if app.hasCustomIcon && app.writeCapability != .sipProtected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(Color.green)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(accentTint.opacity(isLightMode ? 0.14 : 0.28))
                } else if isHovered {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(txt.controlFill)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .help(app.name)
        .accessibilityAddTraits((isMultiSelectMode ? isChecked : isSelected) ? .isSelected : [])
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - 高性能图标墙卡片（图片层与悬停层彻底解耦，hover 不重算 KFImage）

private struct StudioTryOn: ViewModifier {
    let trial: StudioDockTrial
    let appID: String
    @State private var artwork = StudioArtwork()

    func body(content: Content) -> some View {
        content
            .environment(artwork)
            .onHover { inside in
                if inside { trial.begin(artwork, for: appID) }
                else { trial.end(artwork) }
            }
            .onDisappear { trial.end(artwork) }
    }
}

private struct DownsampledRemoteIconImage: View, @MainActor Equatable {
    let url: URL
    @Environment(StudioArtwork.self) private var artwork

    @MainActor static func == (lhs: DownsampledRemoteIconImage, rhs: DownsampledRemoteIconImage) -> Bool {
        lhs.url == rhs.url
    }

    var body: some View {
        KFImage(url)
            .setProcessor(IconStudioImageProcessors.wallTile)
            .memoryCacheExpiration(.seconds(300))
            .diskCacheExpiration(.days(7))
            .onSuccess { [artwork] result in
                let image = result.image
                Task { @MainActor in artwork.image = image }
            }
            .placeholder {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            }
            .resizable()
            .scaledToFit()
    }
}

private struct EquatableLocalIconImage: View, @MainActor Equatable {
    let url: URL?
    let placeholderSystemName: String
    @Environment(StudioArtwork.self) private var artwork

    @MainActor static func == (lhs: EquatableLocalIconImage, rhs: EquatableLocalIconImage) -> Bool {
        lhs.url == rhs.url && lhs.placeholderSystemName == rhs.placeholderSystemName
    }

    var body: some View {
        Group {
            if let image = artwork.image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: placeholderSystemName).font(.title).foregroundStyle(.tertiary)
            }
        }
        .task(id: url) { [artwork] in
            guard let url else { return }
            IconStudioThumbnailLoader.shared.load(url: url, maxPixel: 224) { [weak artwork] image in
                artwork?.image = image
            }
        }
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
        ZStack(alignment: .bottom) {
            if isCurrent || isHovered || isApplying {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isCurrent ? accentTint.opacity(0.035) : Color.primary.opacity(0.045))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(
                                isCurrent ? accentTint : Color.primary.opacity(0.09),
                                lineWidth: isCurrent ? 1.75 : 0.7
                            )
                    )
                    .allowsHitTesting(false)
            }

            iconContent()
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .padding(9)
                .shadow(color: .black.opacity(0.105), radius: 2, y: 1)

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
                    .foregroundStyle(IconStudioAccentForeground(tint: accentTint))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .iconStudioAccentSurface(tint: accentTint)
                }
                .buttonStyle(.plain)
                .disabled(isAnyApplying || isSipProtected)
                .padding(.bottom, 9)
            }

            if let onToggleFavorite, isHovered || isFavorite {
                Button(action: onToggleFavorite) {
                    Image(systemName: isFavorite ? "heart.fill" : "heart")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isFavorite ? LiquidGlassColors.primaryPink : Color.primary)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(Color(nsColor: .windowBackgroundColor))
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6))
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
                        .foregroundStyle(Color.primary)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(Color(nsColor: .windowBackgroundColor))
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.6))
                        )
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(7)
            }

            if isCurrent && !isHovered && !isApplying {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(IconStudioAccentForeground(tint: accentTint), accentTint)
                    .background(Color(nsColor: .windowBackgroundColor), in: Circle())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(4)
                    .accessibilityHidden(true)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .help(helpText)
    }
}
